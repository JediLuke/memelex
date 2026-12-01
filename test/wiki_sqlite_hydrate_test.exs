defmodule Memelex.WikiSqliteHydrateTest do
  @moduledoc """
  `Memelex.WikiSqlite.all/1` reads a tidbit's tags, links, backlinks and the
  titles at their other ends for the whole row set at once (Merlinex M-65): a
  fixed number of queries however many tidbits, not three or four per tidbit.
  What it returns is what `get/1` returns for each tidbit.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki
  alias Memelex.WikiSqlite

  defp note(title, tags \\ []),
    do: Wiki.new(%{title: title, type: :text, data: "body of #{title}", tags: tags})

  defp link_to(%{uuid: uuid}, kind), do: %{uuid: uuid, kind: kind}

  # Every query the calling process sends to the repo while `fun` runs.
  defp count_queries(fun) do
    me = self()
    handler = "hydrate-test-#{inspect(make_ref())}"

    :telemetry.attach(
      handler,
      [:memelex, :repo, :query],
      fn _event, _measurements, _meta, _config -> if self() == me, do: send(me, :repo_query) end,
      nil
    )

    try do
      fun.()
      count_received(0)
    after
      :telemetry.detach(handler)
    end
  end

  defp count_received(n) do
    receive do
      :repo_query -> count_received(n + 1)
    after
      0 -> n
    end
  end

  defp graph do
    hub = note("hydrate-hub", ["zeta", "alpha", "mid"])
    spokes = for name <- ~w(hydrate-c hydrate-a hydrate-b), do: note(name, ["spoke"])
    gone = note("hydrate-gone")

    [c, a, b] = spokes
    links = [link_to(c, ""), link_to(a, "subtask"), link_to(b, ""), link_to(a, ""), link_to(gone, "")]
    {:ok, _} = WikiSqlite.update(%{WikiSqlite.get!(hub.uuid) | links: links})
    {:ok, _} = WikiSqlite.update(%{WikiSqlite.get!(b.uuid) | links: [link_to(hub, "")]})
    {:ok, _} = WikiSqlite.delete(gone.uuid)

    {hub, spokes, gone}
  end

  test "all/1 returns for each tidbit what get/1 returns, tags, links, backlinks and titles included" do
    {hub, [c, a, b], gone} = graph()

    by_uuid = Map.new(WikiSqlite.all(), &{&1.uuid, &1})
    for uuid <- Map.keys(by_uuid), do: assert(by_uuid[uuid] == WikiSqlite.get!(uuid))

    refute Map.has_key?(by_uuid, gone.uuid)
    with_deleted = Map.new(WikiSqlite.all(include_deleted: true), &{&1.uuid, &1})
    assert with_deleted[gone.uuid] == WikiSqlite.get!(gone.uuid)

    stored = by_uuid[hub.uuid]
    assert stored.tags == ["alpha", "mid", "zeta"]

    assert Enum.map(stored.links, &{&1.title, &1.kind}) == [
             {"hydrate-c", ""},
             {"hydrate-a", "subtask"},
             {"hydrate-b", ""},
             {"hydrate-a", ""},
             {"hydrate-gone", ""}
           ]

    assert Enum.map(stored.backlinks, &{&1.uuid, &1.title}) == [{b.uuid, "hydrate-b"}]
    assert Enum.map(by_uuid[a.uuid].backlinks, & &1.uuid) == [hub.uuid, hub.uuid]
    assert by_uuid[c.uuid].links == []
  end

  test "all/1 reads a fixed number of queries, however many tidbits there are" do
    graph()
    before = count_queries(fn -> WikiSqlite.all() end)

    for n <- 1..20, do: note("hydrate-more-#{n}", ["more"])
    graph()
    later = count_queries(fn -> WikiSqlite.all() end)

    assert before <= 6
    assert later == before
  end
end
