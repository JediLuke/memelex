defmodule Memelex.WikiSqliteSearchFoldTest do
  @moduledoc """
  `Memelex.WikiSqlite.search/2` and `find_all/1` fold case for every letter
  with a one-letter other case, not only A–Z (Merlinex F-131): `ünïcödé`
  and `ÜNÏCÖDÉ` find "Ünïcödé", in the title and in the body, counted and
  ordered as an ASCII word is.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki
  alias Memelex.WikiSqlite

  defp note(title, body), do: Wiki.new(%{title: title, type: :text, data: body})

  defp found(text) do
    {tidbits, total} = WikiSqlite.search(text, 50)
    {tidbits |> Enum.map(& &1.title) |> Enum.filter(&String.starts_with?(&1, "fold")), total}
  end

  test "a non-ASCII letter matches its other case in the title and the body" do
    tag = "q#{System.unique_integer([:positive])}"
    note("fold Ünïcödé #{tag}", "plain")
    note("fold plain #{tag}", "a body that says ÉCOLE and Ωmega")

    for query <- ["ünïcödé #{tag}", "ÜNÏCÖDÉ #{tag}", "Ünïcödé #{tag}", "üNïC #{tag}"] do
      assert found(query) == {["fold Ünïcödé #{tag}"], 1}, query
    end

    for query <- ["école #{tag}", "ÉCOLE #{tag}", "ωMEGA #{tag}"] do
      assert found(query) == {["fold plain #{tag}"], 1}, query
    end

    assert Enum.map(WikiSqlite.find_all("naïve-none ünï #{tag}"), & &1.title) == []
    assert [%{title: "fold Ünïcödé " <> _}] = WikiSqlite.find_all("ünï #{tag}")
  end

  test "title matches come first whatever the case of a non-ASCII word" do
    tag = "q#{System.unique_integer([:positive])}"
    note("fold body-only #{tag}", "über alles")
    note("fold Über title #{tag}", "plain")

    assert found("ÜBER #{tag}") == {["fold Über title #{tag}", "fold body-only #{tag}"], 2}
  end

  test "a letter whose other case is two letters still matches exactly, and ASCII is unchanged" do
    tag = "q#{System.unique_integer([:positive])}"
    note("fold Straße #{tag}", "plain")
    note("fold GLASS #{tag}", "plain")

    assert found("straße #{tag}") == {["fold Straße #{tag}"], 1}
    assert found("glass #{tag}") == {["fold GLASS #{tag}"], 1}
    assert found("100% #{tag}") == {[], 0}
  end
end
