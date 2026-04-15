defmodule Memelex.Import do
  @moduledoc """
  Import tidbits (and their assets) from another memex into the currently
  loaded one. Designed to be safe, reusable, and fully traceable.

  ## What gets imported

  From the source memex's `wiki.db`:
    * Every non-deleted tidbit (text, agent, collection, project, todo, ...)
    * Every tag attached to those tidbits
    * All links between tidbits (second pass — only kept if both endpoints
      land in the target)
    * Agent `agent_history` rows
    * Agent chat messages (including their channel structure — channels are
      find-or-created in the target, messages get attached to the equivalent
      channel)

  From the source memex directory on disk:
    * Everything under `agents/` — copied recursively into `<target>/agents/`,
      preserving relative paths. This covers agent `.ex` source files AND
      their sidecars (`<agent>_prompt.md`, `<agent>_mission.md`,
      `<agent>_knowledge.md`, shared `prompts/` helpers, etc.). Two subtrees
      are deliberately skipped: `agents/logs/` (scratch run state, often
      hundreds of MB — manage manually if you need it) and noise backup
      files (`*.backup.*`, `*.pre-reconstruction`, `*.truncated_backup.*`).
    * Asset directories (`plugins`, `docs`, `images`, `textfiles`,
      `voice_memos`) — each file is copied into the matching target dir
      preserving relative paths.

  ## The source tag

  Every imported tidbit gets an extra tag added: the downcased basename of
  the source memex directory (e.g. `"telaranrhiod"`). The rest of the
  tidbit's data (UUID, content, existing tags, links, everything) is
  preserved. That tag is the one distinguishing feature of imported items —
  you can always pull them out later with:

      Memelex.My.Wiki.find_all(tagged: "telaranrhiod")

  UUIDs are kept verbatim from the source. UUIDv4 collision is
  astronomically improbable, so this keeps all references and backlinks
  working across the merge.

  ## Safety model — all-or-nothing

  Two phases with a hard gate between them:

  ### Phase 1: preflight (read-only, fails loudly)

  `preflight/1` scans the source for every type of conflict:

    * **Journal dir non-empty** → hard failure. Journal entries are keyed
      by date and collisions need human judgement. Resolve manually (merge
      what you want, delete what you don't) and re-run.
    * **Agent file collision** (anywhere under `agents/`, excluding the
      skipped subtrees) → hard failure. Agent code and prompt sidecars
      shouldn't silently overwrite one another.
    * **Asset file collision** anywhere in `plugins/docs/images/...` →
      hard failure. Same reason.
    * **Tidbit UUID collision** → SOFT — logged loudly as a warning but
      not a halt condition. Collisions here almost always mean the item is
      already in the target (you imported from the same memex before, or
      the tidbit was copied). Target's copy wins; source's copy is skipped.

  Preflight returns `{:ok, %{uuid_collisions: N}}` if it's safe to proceed,
  or raises with a detailed report listing every problem file.

  ### Phase 2: the real import (atomic)

  `import_all/2` runs preflight internally first. Only if preflight returns
  `:ok` does it proceed to the actual import:

    * All DB work (tidbits → tags → links → agent_history → chat) runs
      inside a single `Memelex.Repo.transaction`. Any unexpected insert
      failure rolls back the entire tidbit pass.
    * After the DB transaction commits, file copies happen. The per-file
      copy still checks for collisions and raises if it finds one (defense
      in depth — preflight should have caught it, but if the filesystem
      somehow changed between preflight and the copy pass, we still fail
      loudly rather than overwrite).

  No partial state. If anything unexpected happens, the DB rolls back and
  the function raises. The source memex is opened **read-only** and never
  modified regardless of outcome.

  ## Usage

  The recommended flow, from an iex session with the target memex loaded:

      # 1. (Optional) See what's in the source
      iex> Memelex.Import.preview("/home/luke/memex/Telaranrhiod")
      %{tidbits: 1040, tidbits_by_type: %{...}, ...}

      # 2. Run preflight — raises on any hard conflict, reports soft ones
      iex> Memelex.Import.preflight("/home/luke/memex/Telaranrhiod")
      {:ok, %{uuid_collisions: 0}}

      # 3. (Optional) Test on a single tidbit by UUID
      iex> Memelex.Import.import_one("/home/luke/memex/Telaranrhiod", "<uuid>")
      {:ok, %Memelex.TidBit{}}

      # 4. (Optional) Test a small batch first
      iex> Memelex.Import.import_all("/home/luke/memex/Telaranrhiod", limit: 3)

      # 5. Run the full import
      iex> Memelex.Import.import_all("/home/luke/memex/Telaranrhiod")

  If preflight surfaces hard conflicts, resolve them manually, then re-run
  preflight until it's clean, then run `import_all/2`.

  ## Rollback

  If you want belt-and-suspenders safety on top of the Repo transaction,
  back up `wiki.db` before running:

      File.cp!(
        "/home/luke/memex/JediLuke/wiki.db",
        "/home/luke/memex/JediLuke/wiki.db.before-import"
      )

  Then to roll back, stop the app (or `Memelex.Utils.EnviroTools.deactivate/0`),
  copy the backup back over `wiki.db`, and restart. File copies made during
  `import_all` aren't covered by the backup — they'd need to be removed
  manually (they're all in subdirs matching the source's layout).

  ## Options for `import_all/2`

    * `:limit` — only import the first N tidbits (useful for testing)
    * `:source_tag` — override the auto-derived source tag
    * `:include_links` — import the link second pass (default: `true`)
    * `:copy_files` — copy agent `.ex` files and asset dirs (default: `true`)
    * `:skip_preflight` — testing only; don't do this

  ## Reusable for any memex

  This module isn't Telaranrhiod-specific. Any other memex on disk can be
  imported the same way:

      Memelex.Import.import_all("/home/luke/memex/SomeOtherMemex")

  The source memex just needs to have been migrated to SQLite (have a
  `wiki.db` file at its root).
  """

  require Logger
  alias Memelex.WikiSqlite
  alias Memelex.TidBit
  alias Memelex.My.Chat

  # Asset directories merged as-is into the target. Files go directly into the
  # matching target dir; collisions are caught by preflight and raised.
  @asset_dirs ["plugins", "docs", "images", "textfiles", "voice_memos"]

  # Subdirectories of agents/ that are NOT walked during merge — scratch run
  # state that can run to hundreds of megabytes. Manage manually if needed.
  @agent_skip_dirs ["logs"]

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Scan the source memex and report counts of what would be imported. Read-only,
  zero writes. Returns a map with counts per table and a breakdown of tidbits
  by type. Useful as a sanity check before running preflight.

  ## Example

      iex> Memelex.Import.preview("/home/luke/memex/Telaranrhiod")
      %{
        source_db: "/home/luke/memex/Telaranrhiod/wiki.db",
        source_tag: "telaranrhiod",
        tidbits: 1040,
        tidbits_by_type: %{"text" => 1026, "agent" => 6, ...},
        tags: 3765,
        links: 307,
        agent_history: 1518,
        chat_messages: 24,
        chat_channels: 3
      }
  """
  def preview(source_memex_dir) do
    source_db = source_db_path!(source_memex_dir)
    source_tag = derive_source_tag(source_memex_dir)

    with_source(source_db, fn src ->
      %{
        source_db: source_db,
        source_tag: source_tag,
        tidbits: count_table(src, "tidbits WHERE deleted = 0"),
        tidbits_by_type: count_by_type(src),
        tags: count_table(src, "tags"),
        links: count_table(src, "links"),
        agent_history: count_table(src, "agent_history"),
        chat_messages: count_table(src, "chat_messages"),
        chat_channels: count_table(src, "chat_channels")
      }
    end)
  end

  @doc """
  Safety check before actually importing. Scans the source memex for every
  type of conflict and reports the result. Read-only, zero writes.

  ## Hard failures (raise loudly)

    * **Non-empty journal directory** in the source — journal entries are
      date-keyed and collisions need human judgement. Resolve manually.
    * **Agent .ex filename collision** — two agents with the same filename.
    * **Asset file collision** anywhere under `plugins/docs/images/textfiles/voice_memos`.

  Any of the above causes an exception with a detailed report of every
  problem file. Fix them in either memex, then re-run preflight.

  ## Soft conflicts (logged, not raised)

    * **Tidbit UUID collisions** — existing target tidbits with matching
      UUIDs. Reported as warnings and will be skipped during the real
      import. Target's copy wins.

  ## Returns

    * `{:ok, %{uuid_collisions: N}}` when it's safe to proceed.
    * Raises with a detailed message on any hard failure.

  ## Example

      iex> Memelex.Import.preflight("/home/luke/memex/Telaranrhiod")
      [info] [Preflight] OK — no hard failures
      {:ok, %{uuid_collisions: 0}}
  """
  def preflight(source_memex_dir) do
    source_dir = Path.expand(source_memex_dir)
    source_db = source_db_path!(source_dir)
    target_dir = current_memex_dir!()

    # Hard failure #1: non-empty journal dir
    source_journal = Path.join(source_dir, "journal")
    if File.dir?(source_journal) and not empty_dir?(source_journal) do
      raise """
      [Preflight] HARD FAILURE — source journal is not empty.

      Journal entries at #{source_journal} are date-keyed and may collide
      with existing ones in the target. Resolve manually:
        • Move/merge entries you want to keep into #{target_dir}/journal/
        • Delete or empty the source journal dir
      Then re-run preflight.
      """
    end

    # Hard failure #2: agent .ex file collisions
    agent_collisions = find_agent_file_collisions(source_dir, target_dir)

    # Hard failure #3: asset file collisions
    asset_collisions = find_asset_file_collisions(source_dir, target_dir)

    hard_failures = agent_collisions ++ asset_collisions

    if hard_failures != [] do
      formatted = Enum.map_join(hard_failures, "\n  ", fn {category, path} -> "#{category}: #{path}" end)

      raise """
      [Preflight] HARD FAILURE — #{length(hard_failures)} file collision(s) detected.

      The following files already exist in the target and would be overwritten:
        #{formatted}

      Resolve manually: rename/delete the conflicting files in either memex,
      then re-run preflight.
      """
    end

    # Soft conflicts: UUID collisions (tidbits that exist in both)
    uuid_collisions = with_source(source_db, fn src ->
      find_uuid_collisions(src)
    end)

    if uuid_collisions != [] do
      Logger.warning(
        "[Preflight] #{length(uuid_collisions)} UUID collision(s) — " <>
        "these will be SKIPPED during import (target copy kept)"
      )
      Enum.each(uuid_collisions, fn {uuid, src_title, tgt_title} ->
        Logger.warning(
          "  #{String.slice(uuid, 0, 8)}: target=\"#{tgt_title}\" vs source=\"#{src_title}\""
        )
      end)
    end

    Logger.info("[Preflight] OK — no hard failures")

    {:ok, %{uuid_collisions: length(uuid_collisions)}}
  end

  defp find_agent_file_collisions(source_dir, target_dir) do
    src_agents = Path.join(source_dir, "agents")
    tgt_agents = Path.join(target_dir, "agents")

    if File.dir?(src_agents) do
      walk_agent_tree(src_agents, fn rel_path ->
        tgt = Path.join(tgt_agents, rel_path)
        if File.exists?(tgt), do: [{"agent", "agents/#{rel_path}"}], else: []
      end)
    else
      []
    end
  end

  defp find_asset_file_collisions(source_dir, target_dir) do
    Enum.flat_map(@asset_dirs, fn subdir ->
      src = Path.join(source_dir, subdir)
      if File.dir?(src) do
        walk_dir_for_collisions(src, Path.join(target_dir, subdir), subdir)
      else
        []
      end
    end)
  end

  defp walk_dir_for_collisions(src, tgt, category) do
    if File.dir?(src) do
      src
      |> File.ls!()
      |> Enum.flat_map(fn name ->
        src_entry = Path.join(src, name)
        tgt_entry = Path.join(tgt, name)

        cond do
          File.dir?(src_entry) ->
            walk_dir_for_collisions(src_entry, tgt_entry, category)

          File.exists?(tgt_entry) ->
            [{category, Path.relative_to(src_entry, Path.dirname(Path.dirname(src_entry)))}]

          true ->
            []
        end
      end)
    else
      []
    end
  end

  defp find_uuid_collisions(src) do
    # For each source tidbit, check if target has a tidbit with that UUID.
    # Return tuples of {uuid, source_title, target_title} for reporting.
    rows = query_all(src, "SELECT uuid, title FROM tidbits WHERE deleted = 0", [])

    Enum.flat_map(rows, fn [uuid, src_title] ->
      case WikiSqlite.get(uuid) do
        {:ok, existing} -> [{uuid, src_title || "(no title)", existing.title || "(no title)"}]
        _ -> []
      end
    end)
  end

  @doc """
  Import a single tidbit by UUID. Useful for spot-testing before running a
  full import. Does NOT run preflight — use at your own risk.

  The tidbit is reconstructed from the source DB, tagged with the source
  memex name, and inserted via the normal WikiSqlite path. If the tidbit is
  an agent, its chat messages and history are also pulled across.

  ## Returns

    * `{:ok, %Memelex.TidBit{}}` — successful import
    * `{:skipped, :already_exists}` — target already has a tidbit with this
      UUID; nothing written
    * `{:error, reason}` — something went wrong

  ## Options

    * `:source_tag` — override the auto-derived source tag
  """
  def import_one(source_memex_dir, uuid, opts \\ []) do
    source_db = source_db_path!(source_memex_dir)
    source_tag = opts[:source_tag] || derive_source_tag(source_memex_dir)

    with_source(source_db, fn src ->
      do_import_tidbit(src, uuid, source_tag)
    end)
  end

  @doc """
  Import everything from the source memex: tidbits, tags, links, agent
  history, chat messages, agent `.ex` files, and asset directories.

  All-or-nothing, two-phase:

    1. **Preflight** — scans for any hard conflict (journal dir, file
       collisions). Raises loudly and aborts before touching anything if
       it finds any.
    2. **Real import** — DB work runs inside an Ecto transaction; any
       unexpected insert failure rolls the whole thing back. After the
       transaction commits, file copies happen.

  UUID collisions on tidbits are the only soft case — skipped with a
  warning instead of a halt (see module doc for rationale).

  Every imported tidbit gets the source memex's basename added as a tag
  (e.g. `"telaranrhiod"`) for later identification.

  ## Options

    * `:limit` — only import the first N tidbits (useful for smoke-testing)
    * `:source_tag` — override the auto-derived source tag
    * `:include_links` — import the links second pass (default: `true`)
    * `:copy_files` — copy agent `.ex` files and asset dirs (default: `true`)
    * `:skip_preflight` — bypass the preflight check (testing only, discouraged)

  ## Returns

  A stats map:

      %{
        imported: 1037,                # tidbits successfully imported
        skipped: 3,                    # UUID collisions
        failed: 0,
        errors: [],
        links: %{imported: 236, skipped: 71},
        files: %{
          agents_copied: 5,
          asset_dirs: %{"plugins" => %{copied: 12, skipped: 0}, ...}
        }
      }

  ## Examples

      # Full import, single call
      iex> Memelex.Import.import_all("/home/luke/memex/Telaranrhiod")

      # Test with first 3 tidbits
      iex> Memelex.Import.import_all("/home/luke/memex/Telaranrhiod", limit: 3)

      # Data only, skip file copies
      iex> Memelex.Import.import_all("/home/luke/memex/Telaranrhiod", copy_files: false)
  """
  def import_all(source_memex_dir, opts \\ []) do
    source_dir = Path.expand(source_memex_dir)
    source_db = source_db_path!(source_dir)
    source_tag = opts[:source_tag] || derive_source_tag(source_dir)
    limit = opts[:limit]
    do_copy_files = Keyword.get(opts, :copy_files, true)

    # ── Phase 1: Preflight ─────────────────────────────────────────────
    # Raises on any HARD failure. Returns :ok / {:ok, report} if safe.
    unless opts[:skip_preflight] do
      Logger.info("[Import] Running preflight...")
      {:ok, _} = preflight(source_dir)
      Logger.info("[Import] Preflight clean — proceeding with import")
    end

    # ── Phase 2: Actual import ─────────────────────────────────────────
    with_source(source_db, fn src ->
      uuids = list_tidbit_uuids(src, limit)
      total = length(uuids)

      Logger.info("[Import] Inserting #{total} tidbits with source tag '#{source_tag}'...")

      # DB work wrapped in a transaction — if any unexpected error happens
      # mid-import, the whole tidbit pass rolls back atomically.
      tx_result = Memelex.Repo.transaction(fn ->
        stats = %{imported: 0, skipped: 0, failed: 0, errors: []}

        stats = Enum.with_index(uuids) |> Enum.reduce(stats, fn {uuid, idx}, acc ->
          if rem(idx, 100) == 0 and idx > 0, do: Logger.info("  #{idx}/#{total}...")

          case do_import_tidbit(src, uuid, source_tag) do
            {:ok, _} -> %{acc | imported: acc.imported + 1}
            {:skipped, _} -> %{acc | skipped: acc.skipped + 1}
            {:error, reason} ->
              # Unexpected DB error — roll back everything and raise
              Memelex.Repo.rollback({:tidbit_insert_failed, uuid, reason})
              %{acc | failed: acc.failed + 1, errors: [{uuid, reason} | acc.errors]}
          end
        end)

        # Link pass (second pass, only valid when both endpoints exist)
        link_stats = if Keyword.get(opts, :include_links, true) do
          import_links(src, source_tag)
        else
          %{imported: 0, skipped: 0}
        end

        Map.merge(stats, %{links: link_stats})
      end, timeout: :infinity)

      stats = case tx_result do
        {:ok, stats} ->
          stats
        {:error, reason} ->
          raise "[Import] HARD FAILURE during tidbit insert pass — transaction rolled back. Reason: #{inspect(reason)}"
      end

      Logger.info(
        "[Import] Tidbits: #{stats.imported} imported, #{stats.skipped} skipped (UUID collisions), #{stats.failed} failed"
      )
      Logger.info("[Import] Links: #{stats.links.imported} imported, #{stats.links.skipped} skipped (dangling)")

      # ── Phase 3: File copy ─────────────────────────────────────────
      # Preflight guaranteed no collisions, but we still check per-file
      # and raise if anything unexpected appears.
      file_stats = if do_copy_files do
        target_dir = current_memex_dir!()
        agent_count = copy_agent_source_files(source_dir, target_dir)
        dir_stats = copy_asset_dirs(source_dir, target_dir, source_tag)
        %{agents_copied: agent_count, asset_dirs: dir_stats}
      else
        %{agents_copied: 0, asset_dirs: %{}}
      end

      Logger.info(
        "[Import] Files: #{file_stats.agents_copied} agent .ex files, asset dirs: #{inspect(file_stats.asset_dirs)}"
      )

      # Broadcast :wiki_loaded with the new total count. This propagates via
      # the event listener → PubSub → WS handler → browser, which re-fetches
      # the full store. Any connected UI picks up the merged state automatically.
      new_count = Memelex.Repo.aggregate(Memelex.Schemas.Tidbit, :count)
      Memelex.Fluxus.event({:wiki_loaded, new_count})
      Logger.info("[Import] Broadcast :wiki_loaded with #{new_count} tidbits — connected UIs will refresh")

      Logger.info("[Import] === Import complete ===")

      Map.merge(stats, %{files: file_stats})
    end)
  end

  @doc """
  Copy non-wiki file assets from the source memex directly into the target.

  Standalone entry point — `import_all/2` already calls this internally,
  so you only need this if you set `copy_files: false` on `import_all` and
  want to do it separately later.

  ## Behavior

    * **Agent `.ex` files** — copied directly into `<target>/agents/`.
      Reloading agents in the target will pick them up as local code.
    * **Asset dirs** (`plugins/docs/images/textfiles/voice_memos`) — each
      file is copied into the matching target directory preserving the
      relative path. No namespacing or archive subdirectories.
    * **Journal** — raises if the source's journal directory is non-empty,
      same as `preflight/1`.
    * **Any unexpected file collision** raises (defense in depth — the
      preflight check should have caught it beforehand).
  """
  def copy_files(source_memex_dir) do
    target_dir = current_memex_dir!()
    source_dir = Path.expand(source_memex_dir)
    source_tag = derive_source_tag(source_dir)

    source_journal = Path.join(source_dir, "journal")
    if File.dir?(source_journal) and not empty_dir?(source_journal) do
      raise """
      Source has a non-empty journal directory at #{source_journal}.
      Journal entries are date-keyed and may collide with existing ones.
      Resolve manually before running copy_files.
      """
    end

    agent_count = copy_agent_source_files(source_dir, target_dir)
    dir_stats = copy_asset_dirs(source_dir, target_dir, source_tag)

    %{agents_copied: agent_count, asset_dirs: dir_stats}
  end

  # ── Per-tidbit import ─────────────────────────────────────────────────

  defp do_import_tidbit(src, uuid, source_tag) do
    # Collision check — never overwrite existing target tidbits
    case WikiSqlite.get(uuid) do
      {:ok, existing} ->
        # Pull source title too so the warning shows what would've been imported
        source_title = case fetch_tidbit_row(src, uuid) do
          {:ok, {_, t, _, _, _, _, _, _, _, _, _}} -> t
          _ -> "?"
        end

        Logger.warning(
          "[Import] UUID collision, skipping #{String.slice(uuid, 0, 8)} " <>
          "— target has \"#{existing.title || "(no title)"}\", source has \"#{source_title}\""
        )
        {:skipped, :already_exists}

      {:error, :not_found} ->
        do_build_and_insert(src, uuid, source_tag)
    end
  end

  defp do_build_and_insert(src, uuid, source_tag) do
    try do
      with {:ok, row} <- fetch_tidbit_row(src, uuid),
           tags <- fetch_tags_for(src, uuid) do

        tidbit = row_to_tidbit(row, tags, source_tag)

        case WikiSqlite.create(tidbit) do
          {:ok, inserted} ->
            # For agent tidbits, also import chat messages and history
            if tidbit.type == ["agent"] do
              import_agent_extras(src, uuid, source_tag)
            end
            {:ok, inserted}

          {:error, reason} ->
            {:error, reason}
        end
      end
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  # ── Tidbit reconstruction ─────────────────────────────────────────────

  defp row_to_tidbit(row, tags, source_tag) do
    {uuid, title, type, data_json, meta_json, created, modified, creator, modifier, deleted, deleted_at} = row

    data = decode_data(type, data_json)

    # Add the source tag so imported items are identifiable later
    all_tags = (tags ++ [source_tag]) |> Enum.uniq()

    %TidBit{
      uuid: uuid,
      title: if(title == "", do: nil, else: title),
      type: [type],
      data: data,
      meta: decode_meta(meta_json),
      created: created,
      modified: modified,
      creator: creator,
      modifier: modifier,
      tags: all_tags,
      links: [],
      backlinks: [],
      deleted?: deleted == 1,
      deleted_at: deleted_at
    }
  end

  defp decode_data("agent", json) when is_binary(json) do
    # Reuse WikiSqlite's private rebuild via a fresh decode + type hint.
    # Simpler path: just decode to a map; WikiSqlite.create will encode
    # it back into JSON for the new row.
    case Jason.decode(json) do
      {:ok, map} when is_map(map) -> rebuild_agent_from_map(map)
      _ -> %Memelex.Lib.Structs.MemexConcepts.V01.Agent{}
    end
  end

  defp decode_data(_type, json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, decoded} -> decoded
      _ -> json
    end
  end

  defp decode_meta(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, [m]} when is_map(m) -> [m]
      {:ok, m} when is_map(m) -> [m]
      _ -> []
    end
  end

  # Rebuild the agent struct with the right atom fields.
  # Trusted input (our own wiki.db), so String.to_atom is safe here —
  # the set of possible atoms is bounded by the agent schema.
  defp rebuild_agent_from_map(map) do
    alias Memelex.Lib.Structs.MemexConcepts.V01.Agent
    fields = Enum.reduce(map, %{}, fn {k, v}, acc ->
      cond do
        k in ["status", "loop_phase"] and is_binary(v) and v != "" ->
          Map.put(acc, String.to_atom(k), String.to_atom(v))
        k in ["status", "loop_phase"] ->
          # nil or empty string — leave the field at its struct default
          acc
        k in ["percepts", "plans", "results", "evaluation", "history", "chat_history", "notes", "goals"] ->
          Map.put(acc, String.to_atom(k), List.wrap(v))
        k == "run_policy" ->
          Map.put(acc, :run_policy, atomize_policy(v))
        k == "config" ->
          Map.put(acc, :config, v || %{})
        k in ["plan_state", "chat_state"] ->
          Map.put(acc, String.to_atom(k), v || %{})
        k in ["name", "work_collection_uuid"] ->
          Map.put(acc, String.to_atom(k), v)
        k == "chat_read_index" ->
          Map.put(acc, :chat_read_index, v || 0)
        true -> acc
      end
    end)
    struct(Agent, fields)
  end

  defp atomize_policy(nil), do: %{}
  defp atomize_policy(m) when is_map(m) do
    Map.new(m, fn {k, v} ->
      k = if is_binary(k), do: String.to_atom(k), else: k
      v = if is_binary(v), do: String.to_atom(v), else: v
      {k, v}
    end)
  end

  # ── Agent extras (chat + history) ────────────────────────────────────

  defp import_agent_extras(src, agent_uuid, source_tag) do
    import_agent_history_rows(src, agent_uuid)
    import_agent_chat(src, agent_uuid, source_tag)
  end

  defp import_agent_history_rows(src, agent_uuid) do
    rows = query_all(src,
      "SELECT cycle_num, phase, summary, notes, input, output, steps, step_timings, run_id, timestamp
       FROM agent_history WHERE agent_uuid = ?1",
      [agent_uuid]
    )

    Enum.each(rows, fn [cycle_num, phase, summary, notes, input, output, steps, step_timings, run_id, timestamp] ->
      row = %{
        agent_uuid: agent_uuid,
        cycle_num: cycle_num,
        phase: phase,
        summary: summary,
        notes: notes,
        input: input || "{}",
        output: output || "{}",
        steps: steps || "[]",
        step_timings: step_timings || "{}",
        run_id: run_id,
        timestamp: timestamp
      }
      Memelex.Repo.insert_all(Memelex.Schemas.AgentHistory, [row])
    end)

    length(rows)
  end

  defp import_agent_chat(src, agent_uuid, _source_tag) do
    # Find the agent's tag in source (via title prefix strip) to match channel members
    [[title]] = query_all(src, "SELECT title FROM tidbits WHERE uuid = ?1", [agent_uuid])

    agent_tag = title
      |> String.replace(~r/^Agent[:\s]+/i, "")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9_]/, "")

    member_str = "agent:" <> agent_tag

    # Find source channels this agent is in
    channels = query_all(src, """
    SELECT DISTINCT c.id, c.name
    FROM chat_channels c
    JOIN chat_channel_members cm ON cm.channel_id = c.id
    WHERE cm.member = ?1 AND c.archived = 0
    """, [member_str])

    Enum.each(channels, fn [src_channel_id, _name] ->
      # Pull all members of this source channel
      members = query_all(src,
        "SELECT member FROM chat_channel_members WHERE channel_id = ?1",
        [src_channel_id]
      ) |> Enum.map(fn [m] -> m end)

      # Find-or-create the equivalent channel in target
      {:ok, target_channel_id} = Chat.find_or_create_dm(members)

      # Copy messages
      msgs = query_all(src, """
      SELECT sender, content, timestamp, metadata
      FROM chat_messages WHERE channel_id = ?1 ORDER BY timestamp ASC
      """, [src_channel_id])

      Enum.each(msgs, fn [sender, content, timestamp, metadata] ->
        meta = case Jason.decode(metadata || "{}") do
          {:ok, m} -> m
          _ -> %{}
        end
        Chat.post(target_channel_id, sender, content, timestamp: timestamp, metadata: meta)
      end)
    end)
  end

  # ── Link import (second pass, after all tidbits) ─────────────────────

  defp import_links(src, source_tag) do
    rows = query_all(src, "SELECT from_uuid, to_uuid, kind, created FROM links", [])

    Enum.reduce(rows, %{imported: 0, skipped: 0}, fn [from_uuid, to_uuid, kind, created], acc ->
      with {:ok, _} <- WikiSqlite.get(from_uuid),
           {:ok, _} <- WikiSqlite.get(to_uuid) do
        # Both endpoints exist in target — insert the link
        row = %{from_uuid: from_uuid, to_uuid: to_uuid, kind: kind || "", created: created || now_iso8601()}
        try do
          Memelex.Repo.insert_all(Memelex.Schemas.Link, [row], on_conflict: :nothing)
          %{acc | imported: acc.imported + 1}
        rescue
          _ -> %{acc | skipped: acc.skipped + 1}
        end
      else
        _ -> %{acc | skipped: acc.skipped + 1}
      end
    end)
    |> tap(fn _ -> source_tag end)  # silence unused warning
  end

  # ── Source DB access (read-only via Exqlite) ─────────────────────────

  defp with_source(source_db, fun) do
    {:ok, conn} = Exqlite.Sqlite3.open(source_db, mode: :readonly)
    try do
      fun.(conn)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp fetch_tidbit_row(src, uuid) do
    case query_all(src, """
    SELECT uuid, title, type, data, meta, created, modified, creator, modifier, deleted, deleted_at
    FROM tidbits WHERE uuid = ?1
    """, [uuid]) do
      [[u, t, ty, d, m, cr, mo, cer, mer, del, dat]] ->
        {:ok, {u, t, ty, d, m, cr, mo, cer, mer, del, dat}}
      [] ->
        {:error, :source_tidbit_not_found}
    end
  end

  defp fetch_tags_for(src, uuid) do
    query_all(src, "SELECT tag FROM tags WHERE tidbit_uuid = ?1", [uuid])
    |> Enum.map(fn [t] -> t end)
  end

  defp list_tidbit_uuids(src, limit) do
    sql = "SELECT uuid FROM tidbits WHERE deleted = 0 ORDER BY created ASC" <>
      if(limit, do: " LIMIT #{limit}", else: "")
    query_all(src, sql, []) |> Enum.map(fn [u] -> u end)
  end

  defp count_table(src, table_with_where) do
    [[n]] = query_all(src, "SELECT COUNT(*) FROM #{table_with_where}", [])
    n
  end

  defp count_by_type(src) do
    query_all(src, "SELECT type, COUNT(*) FROM tidbits WHERE deleted = 0 GROUP BY type", [])
    |> Map.new(fn [type, count] -> {type, count} end)
  end

  defp query_all(conn, sql, params) do
    {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, sql)
    if params != [], do: :ok = Exqlite.Sqlite3.bind(stmt, params)
    rows = collect_rows(conn, stmt, [])
    Exqlite.Sqlite3.release(conn, stmt)
    rows
  end

  defp collect_rows(conn, stmt, acc) do
    case Exqlite.Sqlite3.step(conn, stmt) do
      {:row, row} -> collect_rows(conn, stmt, [row | acc])
      :done -> Enum.reverse(acc)
    end
  end

  # ── File copying ───────────────────────────────────────────────────────

  defp copy_agent_source_files(source_dir, target_dir) do
    src_agents = Path.join(source_dir, "agents")
    tgt_agents = Path.join(target_dir, "agents")

    if File.dir?(src_agents) do
      File.mkdir_p!(tgt_agents)

      walk_agent_tree(src_agents, fn rel_path ->
        src_path = Path.join(src_agents, rel_path)
        tgt_path = Path.join(tgt_agents, rel_path)

        if File.exists?(tgt_path) do
          raise "[Import] Unexpected agent file collision after preflight: agents/#{rel_path}"
        end

        File.mkdir_p!(Path.dirname(tgt_path))
        File.cp!(src_path, tgt_path)
        Logger.info("  Copied agent file: agents/#{rel_path}")
        [rel_path]
      end)
      |> length()
    else
      0
    end
  end

  # Depth-first walk of the source agents/ tree. For each non-skipped file,
  # invoke `fun` with the path relative to agents/ and flat_map the results.
  # Skips `@agent_skip_dirs` at any depth and `agent_noise?/1` files (backups).
  defp walk_agent_tree(agents_root, fun) do
    do_walk_agent_tree(agents_root, "", fun)
  end

  defp do_walk_agent_tree(agents_root, rel_dir, fun) do
    abs_dir = if rel_dir == "", do: agents_root, else: Path.join(agents_root, rel_dir)

    abs_dir
    |> File.ls!()
    |> Enum.flat_map(fn entry ->
      rel = if rel_dir == "", do: entry, else: Path.join(rel_dir, entry)
      abs = Path.join(agents_root, rel)

      cond do
        File.dir?(abs) and entry in @agent_skip_dirs -> []
        File.dir?(abs) -> do_walk_agent_tree(agents_root, rel, fun)
        agent_noise?(entry) -> []
        true -> fun.(rel)
      end
    end)
  end

  # Backup/cruft files that pile up from prompt/code edits. These are noise
  # in a merged target; we never propagate them.
  defp agent_noise?(filename) do
    String.contains?(filename, ".backup.") or
      String.ends_with?(filename, ".pre-reconstruction") or
      String.contains?(filename, ".truncated_backup.")
  end

  defp copy_asset_dirs(source_dir, target_dir, _source_tag) do
    # Note: journal is handled by the preflight check. By the time we reach
    # here, the source journal dir is either absent or empty.
    Enum.reduce(@asset_dirs, %{}, fn subdir, acc ->
      src = Path.join(source_dir, subdir)
      if File.dir?(src) and not empty_dir?(src) do
        tgt = Path.join(target_dir, subdir)
        File.mkdir_p!(tgt)
        {copied, skipped} = merge_dir(src, tgt, "")
        if copied > 0 or skipped > 0 do
          Logger.info("  #{subdir}/: #{copied} copied, #{skipped} skipped (collisions)")
        end
        Map.put(acc, subdir, %{copied: copied, skipped: skipped})
      else
        acc
      end
    end)
  end

  # Recursively merge `src_root/rel_path` into `tgt_root/rel_path`.
  # Returns {copied, skipped} counts. Skips any file whose target already
  # exists (never overwrites).
  defp merge_dir(src_root, tgt_root, rel_path) do
    src = Path.join(src_root, rel_path)

    src
    |> File.ls!()
    |> Enum.reduce({0, 0}, fn name, {copied, skipped} ->
      src_entry = Path.join(src, name)
      tgt_rel = Path.join(rel_path, name)
      tgt_entry = Path.join(tgt_root, tgt_rel)

      cond do
        File.dir?(src_entry) ->
          File.mkdir_p!(tgt_entry)
          {c, s} = merge_dir(src_root, tgt_root, tgt_rel)
          {copied + c, skipped + s}

        File.exists?(tgt_entry) ->
          raise "[Import] Unexpected file collision after preflight: #{tgt_rel}"

        true ->
          File.cp!(src_entry, tgt_entry)
          {copied + 1, skipped}
      end
    end)
  end

  # A directory is considered "empty" if it contains no actual files,
  # recursively. Empty subdirectories (e.g. scaffolding like `journal/2026/January/`
  # with nothing inside) don't count as content.
  defp empty_dir?(path) do
    case File.ls(path) do
      {:ok, []} ->
        true

      {:ok, entries} ->
        Enum.all?(entries, fn entry ->
          full = Path.join(path, entry)
          File.dir?(full) and empty_dir?(full)
        end)

      _ ->
        true
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────

  defp source_db_path!(source_memex_dir) do
    path = Path.join(Path.expand(source_memex_dir), "wiki.db")
    unless File.exists?(path), do: raise("Source wiki.db not found: #{path}")
    path
  end

  defp derive_source_tag(source_memex_dir) do
    source_memex_dir |> Path.expand() |> Path.basename() |> String.downcase()
  end

  defp current_memex_dir! do
    case Memelex.Environment.get_environment() do
      %Memelex.Environment{memex_directory: dir} when is_binary(dir) -> dir
      _ -> raise "No active memex environment. Load a memex first."
    end
  end

  defp now_iso8601, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
