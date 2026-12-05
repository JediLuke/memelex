defmodule Memelex.Utils.LinkSync do
  @moduledoc """
  Keeps a tidbit's `mentions` links in step with the memex:// links in its
  body.

  A link's `kind` says what it means. Body links are `"mentions"`, and this
  module owns them: it rebuilds them from the body and touches nothing else.
  Structural links (`"subtask_of"`, a comment's parent, `Wiki.link/3`) belong
  to whoever wrote them. Backlinks are not stored anywhere; the wiki derives
  them from the links table when it loads a tidbit, so linking never has to
  save the target.
  """

  alias Memelex.Lib.Structs.MemexConcepts.V01.Collection
  alias Memelex.Utils.LinkParser
  alias Memelex.My.Wiki
  require Logger

  @mention "mentions"

  @doc "The link kind for a memex:// link in a tidbit's body."
  def mention_kind, do: @mention

  @doc """
  Rebuild the `mentions` links on a tidbit from the memex:// links in its
  data, and save it if they changed.

  An untyped (`""`) link to a tidbit the body mentions becomes a mention;
  older versions of this module wrote body links untyped. An untyped link the
  body doesn't mention is kept: sync only ever wrote links the body mentioned,
  so it was written some other way, and may be structural. A mention of a
  tidbit that doesn't exist stays in the text but gets no link; the links
  table can only join tidbits that exist.
  """
  def sync_links(%Memelex.TidBit{} = tidbit) do
    mentioned =
      tidbit.data
      |> body_text()
      |> LinkParser.parse_link_uuids()
      |> Enum.uniq()
      |> Enum.filter(&match?({:ok, _}, Wiki.get(&1)))

    mentioned_set = MapSet.new(mentioned)
    old_links = tidbit.links || []

    kept =
      Enum.reject(old_links, fn link ->
        case kind(link) do
          @mention -> true
          "" -> MapSet.member?(mentioned_set, normalize_uuid(link))
          _structural -> false
        end
      end)

    new_links = kept ++ Enum.map(mentioned, &%{uuid: &1, kind: @mention})

    if edges(new_links) != edges(old_links) do
      Wiki.save(%{tidbit | links: new_links})
    end

    :ok
  end

  @doc """
  Sync every tidbit whose body has memex:// links or whose links include a
  mention. Safe to run at any time: structural links are left alone.
  """
  def rebuild_all do
    Logger.info("LinkSync: rebuilding all links...")

    all_tidbits = Wiki.all()

    synced =
      for t <- all_tidbits,
          has_memex_links?(body_text(t.data)) or Enum.any?(t.links || [], &(kind(&1) == @mention)),
          reduce: 0 do
        count ->
          sync_links(t)
          count + 1
      end

    Logger.info("LinkSync: rebuilt links for #{synced} tidbits")
    {:ok, %{total: length(all_tidbits), synced: synced}}
  end

  # ── Private ──────────────────────────────────────────────────────────

  # The text a tidbit's body links are written in: its data when that is
  # text, and a collection's note (its `description`, Merlinex M-661) when
  # it is a collection. Any other data holds no body links.
  defp body_text(%Collection{description: note}), do: note
  defp body_text(data), do: data

  defp edges(links) do
    links |> Enum.map(&{normalize_uuid(&1), kind(&1)}) |> MapSet.new()
  end

  defp kind(%{kind: k}) when not is_nil(k), do: to_string(k)
  defp kind(%{"kind" => k}) when not is_nil(k), do: to_string(k)
  defp kind(_), do: ""

  defp normalize_uuid(%{uuid: uuid}), do: uuid
  defp normalize_uuid(%{"uuid" => uuid}), do: uuid
  defp normalize_uuid(_), do: nil

  defp has_memex_links?(nil), do: false
  defp has_memex_links?(data) when is_binary(data), do: String.contains?(data, "memex://")
  defp has_memex_links?(_), do: false
end
