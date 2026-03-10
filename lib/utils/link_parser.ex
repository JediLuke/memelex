defmodule Memelex.Utils.LinkParser do
  @moduledoc """
  Pure-function module for parsing memex:// links from tidbit data.

  Link format: [display text](memex://uuid)
  """

  @link_regex ~r/\[([^\]]*)\]\(memex:\/\/([a-f0-9\-]{36})\)/

  @doc """
  Parse all memex:// links from text, returning a list of
  `%{display_text: "...", uuid: "..."}` maps.
  """
  def parse_links(nil), do: []
  def parse_links(text) when is_binary(text) do
    Regex.scan(@link_regex, text)
    |> Enum.map(fn [_full, display_text, uuid] ->
      %{display_text: display_text, uuid: uuid}
    end)
  end
  def parse_links(_), do: []

  @doc """
  Parse just the UUIDs from memex:// links in text.
  """
  def parse_link_uuids(text) do
    parse_links(text) |> Enum.map(& &1.uuid)
  end

  @doc """
  Diff two lists of UUIDs, returning `{added, removed}` as MapSets.
  """
  def diff_link_uuids(old_uuids, new_uuids) do
    old_set = MapSet.new(old_uuids)
    new_set = MapSet.new(new_uuids)

    added = MapSet.difference(new_set, old_set)
    removed = MapSet.difference(old_set, new_set)

    {added, removed}
  end

  @doc """
  Resolve a UUID to a link reference using the given lookup function.
  Returns `%{uuid: uuid, title: title}` or `%{uuid: uuid, title: nil, dangling: true}`.

  The lookup_fn should accept a UUID string and return
  `{:ok, %{title: title}}` or `{:error, _}`.
  """
  def build_link_ref(uuid, lookup_fn) when is_function(lookup_fn, 1) do
    case lookup_fn.(uuid) do
      {:ok, %{title: title}} ->
        %{uuid: uuid, title: title}

      _ ->
        %{uuid: uuid, title: nil, dangling: true}
    end
  end
end
