defmodule Memelex.Utils.LinkSync do
  @moduledoc """
  Orchestration module for syncing memex:// links between tidbits.

  Parses links from tidbit data, maintains links/backlinks fields,
  and handles adding/removing backlinks on target tidbits.
  """

  alias Memelex.Utils.LinkParser
  alias Memelex.My.Wiki
  require Logger

  @doc """
  Sync the links field on a tidbit by parsing its data for memex:// links.

  1. Parse memex:// links from tidbit.data
  2. Diff against current tidbit.links
  3. Build new links list (resolved references + dangling)
  4. Save updated source tidbit
  5. Add backlinks on newly-linked targets
  6. Remove backlinks from un-linked targets
  """
  def sync_links(%Memelex.TidBit{} = tidbit) do
    new_uuids = LinkParser.parse_link_uuids(tidbit.data)
    old_uuids = Enum.map(tidbit.links || [], &normalize_uuid/1) |> Enum.reject(&is_nil/1)

    {added, removed} = LinkParser.diff_link_uuids(old_uuids, new_uuids)

    # Build the resolved links list from all current link UUIDs
    lookup_fn = fn uuid -> Wiki.get(uuid) end

    new_links =
      new_uuids
      |> Enum.uniq()
      |> Enum.map(&LinkParser.build_link_ref(&1, lookup_fn))

    # Save the source tidbit with updated links
    updated_source = %{tidbit | links: new_links}
    Wiki.save(updated_source)

    # Add backlinks on newly-linked targets
    source_ref = Memelex.TidBit.construct_reference(tidbit)

    for target_uuid <- MapSet.to_list(added) do
      add_backlink(target_uuid, source_ref)
    end

    # Remove backlinks from un-linked targets
    for target_uuid <- MapSet.to_list(removed) do
      remove_backlink(target_uuid, tidbit.uuid)
    end

    :ok
  end

  @doc """
  One-time migration: clears all backlinks, then syncs every tidbit.
  """
  def rebuild_all do
    Logger.info("LinkSync: rebuilding all links...")

    all_tidbits = Wiki.all()

    # Phase 1: clear all links and backlinks
    for t <- all_tidbits do
      if (t.links || []) != [] or (t.backlinks || []) != [] do
        Wiki.save(%{t | links: [], backlinks: []})
      end
    end

    # Phase 2: re-read and sync each tidbit (need fresh data after clearing)
    all_tidbits = Wiki.all()

    synced =
      for t <- all_tidbits, has_memex_links?(t.data), reduce: 0 do
        count ->
          sync_links(t)
          count + 1
      end

    Logger.info("LinkSync: rebuilt links for #{synced} tidbits")
    {:ok, %{total: length(all_tidbits), synced: synced}}
  end

  # ── Private ──────────────────────────────────────────────────────────

  defp add_backlink(target_uuid, source_ref) do
    case Wiki.get(target_uuid) do
      {:ok, %Memelex.TidBit{} = target} ->
        existing = target.backlinks || []

        already_linked? =
          Enum.any?(existing, fn bl ->
            normalize_uuid(bl) == source_ref.uuid
          end)

        unless already_linked? do
          Wiki.save(%{target | backlinks: existing ++ [source_ref]})
        end

      _ ->
        # Dangling link — target doesn't exist, nothing to do
        :ok
    end
  end

  defp remove_backlink(target_uuid, source_uuid) do
    case Wiki.get(target_uuid) do
      {:ok, %Memelex.TidBit{} = target} ->
        new_backlinks =
          (target.backlinks || [])
          |> Enum.reject(fn bl -> normalize_uuid(bl) == source_uuid end)

        Wiki.save(%{target | backlinks: new_backlinks})

      _ ->
        :ok
    end
  end

  defp normalize_uuid(%{uuid: uuid}), do: uuid
  defp normalize_uuid(%{"uuid" => uuid}), do: uuid
  defp normalize_uuid(_), do: nil

  defp has_memex_links?(nil), do: false
  defp has_memex_links?(data) when is_binary(data), do: String.contains?(data, "memex://")
  defp has_memex_links?(_), do: false
end
