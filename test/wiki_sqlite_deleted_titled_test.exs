defmodule Memelex.WikiSqliteDeletedTitledTest do
  @moduledoc """
  `WikiSqlite.deleted_titled/1` (Merlinex M-697): the deleted rows of one
  exact title, most recently deleted first, never a live one, never another
  title; the row keeps its body and tags for Restore.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki
  alias Memelex.WikiSqlite

  defp note(title, body), do: Wiki.new(%{title: title, type: :text, data: body, tags: ["project"]})

  test "only deleted rows of exactly that title, the last deleted first" do
    n = System.unique_integer([:positive])
    title = "dt#{n} shed roof"
    first = note(title, "first body")
    second = note(title, "second body")
    _live = note(title, "still live")
    other = note("dt#{n} shed roof 2", "another title")

    assert WikiSqlite.deleted_titled(title) == []

    {:ok, _} = Wiki.delete(first)
    Process.sleep(1100)
    {:ok, _} = Wiki.delete(second)
    {:ok, _} = Wiki.delete(other)

    assert [%{uuid: s, deleted?: true, data: "second body", tags: ["project"]}, %{uuid: f, data: "first body"}] =
             Wiki.deleted_titled(title)

    assert {s, f} == {second.uuid, first.uuid}
    assert WikiSqlite.deleted_titled("dt#{n} shed") == []
  end
end
