defmodule Memelex.WikiSqliteSearchNfdTest do
  @moduledoc """
  A decomposed accent (`e` + U+0301) and the composed letter (`é`) are the
  same text to a search (Merlinex F-336): a query pasted decomposed finds the
  composed word, and a composed query finds a word stored decomposed.
  `WikiSqlite.search/2` and `find_all/1` match a word in either form.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki
  alias Memelex.WikiSqlite

  defp note(title, body), do: Wiki.new(%{title: title, type: :text, data: body})

  defp found(text) do
    {tidbits, total} = WikiSqlite.search(text, 50)
    {tidbits |> Enum.map(& &1.title) |> Enum.filter(&String.starts_with?(&1, "nfd")), total}
  end

  test "a decomposed and a composed accent find each other, in either case" do
    tag = "n#{System.unique_integer([:positive])}"
    composed = "école"
    decomposed = "école"
    note("nfd composed #{tag}", "an #{composed} here")
    note("nfd decomposed #{tag}", "an #{decomposed} here")
    note("nfd title Café #{tag}", "plain")
    note("nfd plain #{tag}", "an ecole here")

    both = {["nfd composed #{tag}", "nfd decomposed #{tag}"], 2}
    assert found("#{composed} #{tag}") == both
    assert found("#{decomposed} #{tag}") == both
    assert found("ÉCOLE #{tag}") == both
    assert found("ÉCOLE #{tag}") == both
    assert found(~s("an école" #{tag})) == both
    assert found("café #{tag}") == {["nfd title Café #{tag}"], 1}

    assert Enum.map(WikiSqlite.find_all("#{decomposed} #{tag}"), & &1.title) ==
             ["nfd composed #{tag}", "nfd decomposed #{tag}"]
  end
end
