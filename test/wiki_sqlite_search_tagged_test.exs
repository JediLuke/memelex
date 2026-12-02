defmodule Memelex.WikiSqliteSearchTaggedTest do
  @moduledoc """
  `WikiSqlite.search_tagged/3` with a list of tags (Merlinex F-342): a
  tidbit must carry every tag of the list, and every word of the text, as
  each word narrows a search. One tag, as a binary, works as before.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki
  alias Memelex.WikiSqlite

  defp note(title, body, tags), do: Wiki.new(%{title: title, type: :text, data: body, tags: tags})

  defp titles({tidbits, total}), do: {Enum.map(tidbits, & &1.title), total}

  test "every tag of the list narrows, and the words narrow too" do
    a = "ta#{System.unique_integer([:positive])}"
    b = "tb#{System.unique_integer([:positive])}"
    note("tagged both shed", "roof", [a, b])
    note("tagged both fence", "posts", [b, a])
    note("tagged a only", "roof", [a])
    note("tagged b only", "roof", [b])

    assert titles(WikiSqlite.search_tagged([a, b], "", 50)) ==
             {["tagged both fence", "tagged both shed"], 2}

    assert titles(WikiSqlite.search_tagged([a, b], "roof", 50)) == {["tagged both shed"], 1}
    assert titles(WikiSqlite.search_tagged([a, b, "nobody#{a}"], "", 50)) == {[], 0}
    assert titles(WikiSqlite.search_tagged([a, a], "", 50)) |> elem(1) == 3
    assert titles(WikiSqlite.search_tagged(a, "", 50)) |> elem(1) == 3
    assert titles(WikiSqlite.search_tagged([a, b], "", 1)) == {["tagged both fence"], 2}
  end
end
