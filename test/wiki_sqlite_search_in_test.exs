defmodule Memelex.WikiSqliteSearchInTest do
  @moduledoc """
  `WikiSqlite.search_in/3` (Merlinex M-678): a search within a set of
  tidbits (a List's members) finds only those of them that hold every
  word, never a tidbit outside the set, and a deleted one never.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki
  alias Memelex.WikiSqlite

  defp note(title, body), do: Wiki.new(%{title: title, type: :text, data: body})

  defp titles({tidbits, total}), do: {Enum.map(tidbits, & &1.title), total}

  test "only the given tidbits that hold every word, title matches first" do
    n = System.unique_integer([:positive])
    a = note("in#{n} shed roof", "tiles")
    b = note("in#{n} fence", "the shed roof leaks")
    c = note("in#{n} garden", "no match here")
    _outside = note("in#{n} outside shed roof", "roof")

    uuids = [c.uuid, b.uuid, a.uuid]

    assert titles(WikiSqlite.search_in(uuids, "shed roof", 50)) ==
             {["in#{n} shed roof", "in#{n} fence"], 2}

    assert titles(WikiSqlite.search_in(uuids, "", 50)) ==
             {["in#{n} fence", "in#{n} garden", "in#{n} shed roof"], 3}

    assert titles(WikiSqlite.search_in(uuids, "", 1)) == {["in#{n} fence"], 3}
    assert titles(WikiSqlite.search_in([], "", 50)) == {[], 0}
    assert titles(Wiki.search_in(uuids, "garden", 50)) == {["in#{n} garden"], 1}
  end
end
