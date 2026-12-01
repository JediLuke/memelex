defmodule Memelex.WikiSqliteOrderTest do
  @moduledoc """
  `Memelex.WikiSqlite.all/0` returns tidbits in the order they were made,
  whatever their status: a status change leaves a tidbit where it was.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki
  alias Memelex.WikiSqlite

  defp note(title), do: Wiki.new(%{title: title, type: :text, data: "body of #{title}"})

  defp order(tidbits) do
    uuids = Enum.map(tidbits, & &1.uuid)
    WikiSqlite.all() |> Enum.map(& &1.uuid) |> Enum.filter(&(&1 in uuids))
  end

  test "a status change keeps a tidbit in its place in all/0" do
    made = for title <- ~w(order-first order-second order-third), do: note(title)
    assert order(made) == Enum.map(made, & &1.uuid)

    [_first, second, _third] = made
    {:ok, _} = WikiSqlite.update(%{WikiSqlite.get!(second.uuid) | status: "done"})
    assert WikiSqlite.get!(second.uuid).status == "done"
    assert order(made) == Enum.map(made, & &1.uuid)

    [first | _] = made
    {:ok, _} = WikiSqlite.update(%{WikiSqlite.get!(first.uuid) | status: "blocked"})
    assert order(made) == Enum.map(made, & &1.uuid)
  end
end
