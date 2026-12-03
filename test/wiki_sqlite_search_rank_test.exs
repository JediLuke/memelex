defmodule Memelex.WikiSqliteSearchRankTest do
  @moduledoc """
  A search lists first the titles that match the whole query as typed
  (Merlinex F-439: "Shed: r" listed "Shed: frame" before "Shed: roof"): a
  title equal to it, then titles starting with it, then titles holding it as
  one run of text, then the rest as before (titles holding every word, then
  alphabetical). Only the order changes: what matches is as before.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki
  alias Memelex.WikiSqlite

  defp note(title, body \\ "plain"), do: Wiki.new(%{title: title, type: :text, data: body})

  defp titles(text, tag) do
    {tidbits, total} = WikiSqlite.search(text, 50)
    {tidbits |> Enum.map(& &1.title) |> Enum.filter(&String.contains?(&1, tag)), total}
  end

  test "a title starting with the query comes before an earlier title that only holds its words" do
    tag = "rk#{System.unique_integer([:positive])}"
    note("Shed#{tag}: frame")
    note("Shed#{tag}: roof")
    note("Shed#{tag}: footings", "corrugated")

    assert titles("Shed#{tag}: r", tag) ==
             {["Shed#{tag}: roof", "Shed#{tag}: frame", "Shed#{tag}: footings"], 3}

    assert Enum.map(WikiSqlite.find_all("shed#{tag}: R"), & &1.title) ==
             ["Shed#{tag}: roof", "Shed#{tag}: frame", "Shed#{tag}: footings"]
  end

  test "equal, then starting with, then holding the whole query, then every word, then by title" do
    tag = "rq#{System.unique_integer([:positive])}"
    note("a garden#{tag} shed and more")
    note("Garden#{tag} shed")
    note("garden#{tag} shed plans")
    note("shed garden#{tag}")
    note("about it #{tag}", "garden#{tag} shed in the body")

    assert titles("garden#{tag} shed", tag) ==
             {["Garden#{tag} shed", "garden#{tag} shed plans", "a garden#{tag} shed and more", "shed garden#{tag}",
               "about it #{tag}"], 5}
  end
end
