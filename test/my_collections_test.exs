defmodule Memelex.My.CollectionsTest do
  @moduledoc """
  `Memelex.My.Collections` on the test memex: every write is read back from
  sqlite, and adding a tidbit to a List writes the collection only.
  """
  use ExUnit.Case, async: false

  alias Memelex.Lib.Structs.MemexConcepts.V01.Collection
  alias Memelex.My.Collections
  alias Memelex.My.Wiki

  defp note(title), do: Wiki.new(%{title: title, type: :text, data: "body of #{title}"})
  defp reload(%{uuid: uuid}), do: Wiki.get!(uuid)
  defp uuids(tidbits), do: Enum.map(tidbits, & &1.uuid)
  defp item_uuids(%{data: %Collection{items: items}}), do: Enum.map(items, & &1["uuid"])

  test "new/2 saves a List tagged my_collections, and it reads back" do
    c = reload(Collections.new("Reading list"))

    assert %{title: "Reading list", type: ["struct", Collection], tags: ["my_collections"]} = c
    assert %Collection{name: "Reading list", type: "ordered_list", items: []} = c.data
    assert c.uuid in uuids(Collections.all())
  end

  test "new/2 with kind: {:tag, tag} saves a Tag collection whose members are the tagged tidbits" do
    c = reload(Collections.new("Fab", kind: {:tag, "fab"}))
    assert %Collection{type: "tag_query", items: %{"tags" => ["fab"], "match" => "any"}} = c.data

    tagged = note("wafer")
    {:ok, tagged} = Wiki.update(tagged, %{add_tags: ["fab"]})
    other = note("unrelated")

    {live, []} = Collections.members(c, [tagged, other])
    assert uuids(live) == [tagged.uuid]
    assert tagged.uuid in uuids(Collections.resolve(c))
  end

  test "rename/2 moves the title and data.name together" do
    c = Collections.new("Old name")
    {:ok, _} = Collections.rename(c, "New name")
    assert %{title: "New name", data: %Collection{name: "New name"}} = reload(c)
  end

  test "add/2 writes the collection only, once per member, and the member's modified is unchanged" do
    c = Collections.new("Picks")
    a = note("a")
    b = note("b")
    a_before = reload(a)

    {:ok, _} = Collections.add(reload(c), a)
    {:ok, _} = Collections.add(reload(c), b)
    {:ok, _} = Collections.add(reload(c), a)

    assert item_uuids(reload(c)) == [a.uuid, b.uuid]
    assert reload(c).data.items |> hd() == %{"uuid" => a.uuid, "title" => "a"}
    a_after = reload(a)
    assert a_after.modified == a_before.modified
    assert a_after.meta == a_before.meta
    assert uuids(Collections.resolve(reload(c))) == [a.uuid, b.uuid]
  end

  test "add_to/2 (the old name) works on a stored tidbit and returns the collection" do
    c = Collections.new("Old API")
    a = note("old api member")
    assert %Memelex.TidBit{} = Collections.add_to(reload(c), reload(a))
    assert item_uuids(reload(c)) == [a.uuid]
  end

  test "add/2 refuses a collection inside itself, directly or through a nested List" do
    outer = Collections.new("Outer")
    inner = Collections.new("Inner")

    assert {:error, :would_contain_itself} = Collections.add(reload(outer), reload(outer))

    {:ok, _} = Collections.add(reload(inner), reload(outer))
    assert {:error, :would_contain_itself} = Collections.add(reload(outer), reload(inner))
    assert item_uuids(reload(outer)) == []
  end

  test "add/2 to a Tag collection is an error and writes nothing" do
    c = Collections.new("Tagged", kind: {:tag, "x"})
    before = reload(c)
    assert {:error, {:not_a_list, "tag_query"}} = Collections.add(before, note("n"))
    assert reload(c) == before
  end

  test "remove/2 and move/3 change the order, and read back" do
    c = Collections.new("Order")
    [a, b, d] = Enum.map(~w(one two three), &note/1)
    Enum.each([a, b, d], fn t -> {:ok, _} = Collections.add(reload(c), t) end)

    {:ok, _} = Collections.move(reload(c), d.uuid, 0)
    assert item_uuids(reload(c)) == [d.uuid, a.uuid, b.uuid]

    {:ok, _} = Collections.move(reload(c), d.uuid, 2)
    assert item_uuids(reload(c)) == [a.uuid, b.uuid, d.uuid]

    {:ok, _} = Collections.remove(reload(c), a.uuid)
    assert item_uuids(reload(c)) == [b.uuid, d.uuid]
    assert {:ok, %{deleted?: false}} = Wiki.get(a.uuid)
  end

  test "members/2 reports a deleted member as missing, and containing/2 finds the Lists" do
    c = Collections.new("With a gone member")
    keep = note("kept")
    gone = note("gone")
    {:ok, _} = Collections.add(reload(c), keep)
    {:ok, _} = Collections.add(reload(c), gone)
    {:ok, _} = Wiki.delete(reload(gone))

    {live, missing} = Collections.members(reload(c), Wiki.all())
    assert uuids(live) == [keep.uuid]
    assert missing == [%{"uuid" => gone.uuid, "title" => "gone"}]

    other = Collections.new("Elsewhere")
    assert uuids(Collections.containing(keep, [reload(c), reload(other)])) == [c.uuid]
  end

  test "delete/1 soft-deletes the collection and leaves its members" do
    c = Collections.new("Doomed")
    m = note("survivor")
    {:ok, _} = Collections.add(reload(c), m)

    {:ok, _} = Collections.delete(reload(c))
    assert {:ok, %{deleted?: true}} = Wiki.get(c.uuid)
    refute c.uuid in uuids(Collections.all())
    assert {:ok, %{deleted?: false, title: "survivor"}} = Wiki.get(m.uuid)
  end

  test "an existing collection's stored form is read as before" do
    a = note("legacy member")

    legacy =
      Wiki.new(%{
        title: "Legacy",
        type: ["struct", Collection],
        data: %Collection{name: "Legacy", type: "ordered_list", items: [%{uuid: a.uuid, title: "legacy member", type: ["text"]}]}
      })

    stored = reload(legacy)
    assert [%{"uuid" => uuid, "title" => "legacy member", "type" => ["text"]}] = stored.data.items
    assert uuid == a.uuid
    assert uuids(Collections.resolve(stored)) == [a.uuid]
    assert {[%{uuid: ^uuid}], []} = Collections.members(stored, [reload(a)])
  end

  test "a stored collection reads back as a Collection when nothing has loaded the module yet (a fresh boot)" do
    c = Collections.new("After a restart")
    a = note("member")
    {:ok, _} = Collections.add(reload(c), a)

    # A fresh VM loads modules lazily: unload Collection so the read below is
    # the first thing to need it, as it is after Luke's app restarts.
    :code.purge(Collection)
    :code.delete(Collection)
    refute :code.is_loaded(Collection)

    stored = reload(c)
    assert %Collection{name: "After a restart"} = stored.data
    assert {:ok, _} = Collections.rename(stored, "Renamed")
    assert %{title: "Renamed", data: %Collection{name: "Renamed"}} = reload(c)
  end

  test "collection?/1 tells a stored collection from any other tidbit" do
    assert Collections.collection?(reload(Collections.new("A list")))
    assert Collections.collection?(reload(Collections.new("A tag", kind: {:tag, "t"})))
    refute Collections.collection?(reload(note("plain")))
  end
end
