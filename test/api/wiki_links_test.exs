defmodule Memelex.WikiLinksTest do
  @moduledoc """
  Links are typed edges in the `links` table. A link's `kind` says what it
  means: `"mentions"` for a `[title](memex://uuid)` in the body (owned by
  `LinkSync`), anything else for a structural link (`"subtask_of"`, a
  comment's parent, `Wiki.link/3`), and `""` for a link nobody typed.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki
  alias Memelex.Utils.LinkSync

  defp new_tidbit(title, data \\ nil) do
    Wiki.new(%{title: title, type: :text, data: data || ""})
  end

  defp reload(%{uuid: uuid}), do: Wiki.get!(uuid)

  defp edges(links), do: links |> Enum.map(&{&1.uuid, &1.kind}) |> Enum.sort()

  defp mention(%{title: title, uuid: uuid}), do: "[#{title}](memex://#{uuid})"

  describe "a link's kind" do
    test "survives the load → save round trip" do
      parent = new_tidbit("parent")
      child = new_tidbit("child")

      {:ok, _} = Wiki.update(child, %{links: [%{uuid: parent.uuid, kind: "subtask_of"}]})
      assert edges(reload(child).links) == [{parent.uuid, "subtask_of"}]

      # An unrelated edit saves the hydrated links straight back.
      {:ok, _} = Wiki.update(reload(child), %{title: "child, renamed"})
      assert edges(reload(child).links) == [{parent.uuid, "subtask_of"}]
    end

    test "is on the backlinks too" do
      parent = new_tidbit("parent")
      child = new_tidbit("child")
      {:ok, _} = Wiki.update(child, %{links: [%{uuid: parent.uuid, kind: "subtask_of"}]})

      assert [%{uuid: uuid, title: "child", kind: "subtask_of"}] = reload(parent).backlinks
      assert uuid == child.uuid
    end

    test "is \"\" for a link nobody typed" do
      a = new_tidbit("a")
      b = new_tidbit("b")
      {:ok, _} = Wiki.update(a, %{links: [%{uuid: b.uuid}]})

      assert edges(reload(a).links) == [{b.uuid, ""}]
    end

    test "lets two kinds of link join the same pair" do
      parent = new_tidbit("parent")
      child = new_tidbit("child")

      links = [%{uuid: parent.uuid, kind: "subtask_of"}, %{uuid: parent.uuid, kind: "mentions"}]
      {:ok, _} = Wiki.update(child, %{links: links})

      assert edges(reload(child).links) == [{parent.uuid, "mentions"}, {parent.uuid, "subtask_of"}]
    end
  end

  describe "saving links" do
    test "keeps each link's created time" do
      a = new_tidbit("a")
      b = new_tidbit("b")
      {:ok, _} = Wiki.update(a, %{links: [%{uuid: b.uuid, kind: "subtask_of"}]})
      [%{created: created}] = reload(a).links
      assert is_binary(created)

      Process.sleep(1100)
      {:ok, _} = Wiki.update(reload(a), %{title: "a, renamed"})
      assert [%{created: ^created}] = reload(a).links
    end

    test "drops a repeated link instead of failing the save" do
      a = new_tidbit("a")
      b = new_tidbit("b")
      twice = [%{uuid: b.uuid, kind: "subtask_of"}, %{uuid: b.uuid, kind: "subtask_of"}]

      assert {:ok, _} = Wiki.update(a, %{links: twice})
      assert edges(reload(a).links) == [{b.uuid, "subtask_of"}]
    end

    test "drops a link to a tidbit that does not exist instead of failing the save" do
      a = new_tidbit("a")
      b = new_tidbit("b")
      ghost = UUID.uuid4()

      assert {:ok, _} = Wiki.update(a, %{links: [%{uuid: ghost}, %{uuid: b.uuid}]})
      assert edges(reload(a).links) == [{b.uuid, ""}]
    end
  end

  describe "LinkSync.sync_links/1" do
    test "types body links as mentions" do
      target = new_tidbit("target")
      source = new_tidbit("source", "see #{mention(target)}")

      :ok = LinkSync.sync_links(source)
      assert edges(reload(source).links) == [{target.uuid, "mentions"}]
      assert [%{kind: "mentions"}] = reload(target).backlinks
    end

    test "leaves structural links alone" do
      parent = new_tidbit("parent")
      target = new_tidbit("target")
      child = new_tidbit("child", "see #{mention(target)}")
      {:ok, _} = Wiki.update(child, %{links: [%{uuid: parent.uuid, kind: "subtask_of"}]})

      :ok = LinkSync.sync_links(reload(child))

      assert edges(reload(child).links) ==
               Enum.sort([{parent.uuid, "subtask_of"}, {target.uuid, "mentions"}])
    end

    test "replaces the mentions when the body changes" do
      parent = new_tidbit("parent")
      old = new_tidbit("old")
      new = new_tidbit("new")
      child = new_tidbit("child", "see #{mention(old)}")
      {:ok, _} = Wiki.update(child, %{links: [%{uuid: parent.uuid, kind: "subtask_of"}]})
      :ok = LinkSync.sync_links(reload(child))

      {:ok, _} = Wiki.update(reload(child), %{data: "now see #{mention(new)}"})
      :ok = LinkSync.sync_links(reload(child))

      assert edges(reload(child).links) ==
               Enum.sort([{parent.uuid, "subtask_of"}, {new.uuid, "mentions"}])

      assert reload(old).backlinks == []
    end

    test "removes every mention when the body has none left" do
      target = new_tidbit("target")
      source = new_tidbit("source", "see #{mention(target)}")
      :ok = LinkSync.sync_links(source)

      {:ok, _} = Wiki.update(reload(source), %{data: "no links any more"})
      :ok = LinkSync.sync_links(reload(source))

      assert reload(source).links == []
    end

    test "does not save the tidbits it links to" do
      target = new_tidbit("target")
      before = reload(target)
      source = new_tidbit("source", "see #{mention(target)}")

      Process.sleep(1100)
      :ok = LinkSync.sync_links(source)

      after_sync = reload(target)
      assert after_sync.modified == before.modified
      assert after_sync.history == before.history
    end

    test "turns an untyped link the body mentions into a mention" do
      target = new_tidbit("target")
      source = new_tidbit("source", "see #{mention(target)}")
      {:ok, _} = Wiki.update(source, %{links: [%{uuid: target.uuid}]})

      :ok = LinkSync.sync_links(reload(source))
      assert edges(reload(source).links) == [{target.uuid, "mentions"}]
    end

    test "keeps an untyped link the body does not mention" do
      # Before links were typed, sync was the only writer that rebuilt a
      # tidbit's links from its body, so an untyped link the body doesn't
      # mention was written some other way: a comment's parent, Wiki.link/2,
      # or a subtask_of link whose kind an older memelex lost.
      parent = new_tidbit("parent")
      comment = new_tidbit("comment", "no links in here")
      {:ok, _} = Wiki.update(comment, %{links: [%{uuid: parent.uuid}]})

      :ok = LinkSync.sync_links(reload(comment))
      assert edges(reload(comment).links) == [{parent.uuid, ""}]
    end

    test "survives a body link to a tidbit that does not exist" do
      target = new_tidbit("target")
      ghost = "[gone](memex://#{UUID.uuid4()})"
      source = new_tidbit("source", "#{ghost} and #{mention(target)}")

      assert :ok = LinkSync.sync_links(source)
      assert edges(reload(source).links) == [{target.uuid, "mentions"}]
    end

    test "types the links in a collection's note as mentions, its members kept" do
      target = new_tidbit("target")
      member = new_tidbit("member")
      {:ok, list} = Memelex.My.Collections.add(Memelex.My.Collections.new("a list"), member)
      {:ok, list} = Wiki.save(%{list | data: %{list.data | description: "for #{mention(target)}"}})

      :ok = LinkSync.sync_links(list)
      assert edges(reload(list).links) == [{target.uuid, "mentions"}]
      assert [%{kind: "mentions"}] = reload(target).backlinks
      assert [%{"uuid" => member_uuid}] = reload(list).data.items
      assert member_uuid == member.uuid
      assert reload(list).data.description == "for #{mention(target)}"

      {:ok, noteless} = Wiki.save(%{reload(list) | data: %{reload(list).data | description: nil}})
      :ok = LinkSync.sync_links(noteless)
      assert reload(list).links == []
      assert [%{"uuid" => ^member_uuid}] = reload(list).data.items
    end

    test "counts a target mentioned twice once" do
      target = new_tidbit("target")
      source = new_tidbit("source", "#{mention(target)} and again #{mention(target)}")

      :ok = LinkSync.sync_links(source)
      assert edges(reload(source).links) == [{target.uuid, "mentions"}]
    end
  end

  describe "LinkSync.rebuild_all/0" do
    test "rebuilds mentions without dropping structural links" do
      parent = new_tidbit("parent")
      target = new_tidbit("target")
      child = new_tidbit("child", "see #{mention(target)}")
      {:ok, _} = Wiki.update(child, %{links: [%{uuid: parent.uuid, kind: "subtask_of"}]})

      {:ok, _stats} = LinkSync.rebuild_all()

      assert edges(reload(child).links) ==
               Enum.sort([{parent.uuid, "subtask_of"}, {target.uuid, "mentions"}])
    end
  end

  describe "Wiki.link/3" do
    test "adds a typed link and leaves the target unsaved" do
      a = new_tidbit("a")
      b = new_tidbit("b")
      before = reload(b)

      Process.sleep(1100)
      :ok = Wiki.link(a, b, "see_also")

      assert edges(reload(a).links) == [{b.uuid, "see_also"}]
      assert reload(b).modified == before.modified
    end

    test "is untyped when no kind is given" do
      a = new_tidbit("a")
      b = new_tidbit("b")

      :ok = Wiki.link(a, b)
      assert edges(reload(a).links) == [{b.uuid, ""}]
    end
  end
end
