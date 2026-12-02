defmodule Memelex.WikiSqliteSearchPhraseTest do
  @moduledoc """
  A balanced `"…"` in a search query is one phrase (Merlinex F-130, Q-016
  A): `WikiSqlite.search/2` and `find_all/1` match the text between the
  quotes as one substring, quotes dropped, and AND it with the other words.
  A lone or unbalanced quote, or one inside a word, is still a character.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki
  alias Memelex.WikiSqlite

  defp note(title, body), do: Wiki.new(%{title: title, type: :text, data: body})

  defp found(text) do
    {tidbits, total} = WikiSqlite.search(text, 50)
    {tidbits |> Enum.map(& &1.title) |> Enum.filter(&String.starts_with?(&1, "phrase")), total}
  end

  test "a quoted phrase matches as one run of words, in the title or the body" do
    tag = "q#{System.unique_integer([:positive])}"
    note("phrase Project: garden shed #{tag}", "plain")
    note("phrase shed by the garden #{tag}", "plain")
    note("phrase body #{tag}", "we built the Garden Shed together")

    assert found(~s("garden shed" #{tag})) ==
             {["phrase Project: garden shed #{tag}", "phrase body #{tag}"], 2}

    assert found(~s(#{tag} "GARDEN SHED")) ==
             {["phrase Project: garden shed #{tag}", "phrase body #{tag}"], 2}

    assert found(~s(garden "shed" #{tag})) ==
             {["phrase Project: garden shed #{tag}", "phrase shed by the garden #{tag}", "phrase body #{tag}"], 3}

    assert found(~s("shed garden" #{tag})) == {[], 0}

    assert Enum.map(WikiSqlite.find_all(~s("garden shed" #{tag})), & &1.title) ==
             ["phrase Project: garden shed #{tag}", "phrase body #{tag}"]
  end

  test "a lone, unbalanced or in-word quote is still a character" do
    tag = "q#{System.unique_integer([:positive])}"
    note("phrase quoted #{tag}", ~s(she said "hello" and said"hi"))
    note("phrase plain #{tag}", "hello hi")

    assert found(~s(" #{tag})) == {["phrase quoted #{tag}"], 1}
    assert found(~s("hello #{tag})) == {["phrase quoted #{tag}"], 1}
    assert found(~s(said"hi" #{tag})) == {["phrase quoted #{tag}"], 1}
    assert found(~s("hello" #{tag})) == {["phrase plain #{tag}", "phrase quoted #{tag}"], 2}
    assert found(~s("" #{tag})) == {[], 0}
  end
end
