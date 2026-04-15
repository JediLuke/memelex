defmodule Memelex.Doctor do
  @moduledoc """
  Repairs lossy `type` columns in a memex's `wiki.db`.

  ## The bug being fixed

  Before `Memelex.WikiSqlite.encode_type/2` was introduced, both the runtime
  write path (`to_row/1`) and the JSON-to-SQLite migration tool
  (`Mix.Tasks.Memex.MigrateToSqlite.normalize_type/1`) collapsed compound
  type lists down to a single token:

      ["struct", V01.Agent]            → "agent"
      ["struct", V01.Project]          → "project"
      ["struct", V02.Project]          → "project"   (!! V01/V02 collision)
      ["struct", V01.Collection]       → "collection"
      ["struct", AnythingElse]         → "struct"    (!! module totally lost)
      ["external", "textfile"]         → "external"  (!! subtype lost)

  The hydration path only recognised `"agent"` specially, so every other
  struct-typed tidbit came back from SQLite as a string-keyed map, and API
  filters like `Projects.active/0` or `Collections.all/0` (which pattern
  match on atom fields or `["struct", Module]`) silently returned `[]`.

  After the fix, both write paths emit a canonical token that preserves the
  full struct module:

      "struct:Elixir.Memelex.Lib.Structs.MemexConcepts.V02.Project"
      "external:textfile"
      "text"

  `Memelex.Doctor` rewrites existing rows from the old format into the new
  format so the fixed hydration path can rebuild proper structs.

  ## Usage

      # Dry run — reports what would change, makes no writes.
      Memelex.Doctor.diagnose()

      # Apply fixes.
      Memelex.Doctor.treat()

  Both calls operate on the currently-loaded memex. Load one first via
  `Memelex.load_env/1` or the DevTools `load_memex` MCP tool.

  The Doctor is idempotent — rows already in the new format (or that
  never needed fixing) are left alone.
  """

  require Logger
  import Ecto.Query
  alias Memelex.Repo
  alias Memelex.Schemas.{Tidbit, Tag}

  alias Memelex.Lib.Structs.MemexConcepts.V01.Agent
  alias Memelex.Lib.Structs.MemexConcepts.V01.Collection, as: CollectionV1
  alias Memelex.Lib.Structs.MemexConcepts.V01.Project, as: ProjectV1
  alias Memelex.Lib.Structs.MemexConcepts.V02.Project, as: ProjectV2

  @doc """
  Scan every tidbit row and report what would be changed. No writes.

  Returns a map:

      %{
        total: 446,
        already_canonical: 392,
        will_fix: 50,
        skipped: 4,          # genuinely ambiguous — manual fixup required
        fixes_by_type: %{
          "struct:Elixir.Memelex.Lib.Structs.MemexConcepts.V01.Agent" => 26,
          "struct:Elixir.Memelex.Lib.Structs.MemexConcepts.V01.Project" => 9,
          ...
        },
        skipped_rows: [%{uuid: ..., old_type: ..., reason: ...}]
      }
  """
  def diagnose do
    scan() |> summarise()
  end

  @doc """
  Apply fixes: rewrite the `type` column for every row whose current value is
  a legacy token. Idempotent.

  Options:
    * `:dry_run` — if true (default: false), prints what would change but
       makes no writes. Equivalent to `diagnose/0` but logs each row.
  """
  def treat(opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, false)
    plan = scan()

    if plan.fixes == [] do
      Logger.info("[Doctor] Nothing to fix — all #{plan.total} rows are already canonical")
    end

    applied =
      Enum.reduce(plan.fixes, 0, fn %{uuid: uuid, old: old, new: new}, count ->
        if dry_run do
          Logger.info("[Doctor] WOULD UPDATE #{String.slice(uuid, 0, 8)}: #{inspect(old)} → #{inspect(new)}")
          count
        else
          {1, _} =
            from(t in Tidbit, where: t.uuid == ^uuid)
            |> Repo.update_all(set: [type: new])

          count + 1
        end
      end)

    if plan.skipped != [] do
      Logger.warning(
        "[Doctor] #{length(plan.skipped)} row(s) could not be auto-fixed — they need manual attention:"
      )

      Enum.each(plan.skipped, fn %{uuid: uuid, old: old, reason: reason} ->
        Logger.warning("  #{String.slice(uuid, 0, 8)} (type=#{inspect(old)}): #{reason}")
      end)
    end

    summary = summarise(plan)

    Logger.info(
      "[Doctor] Done: #{applied}/#{length(plan.fixes)} rows #{if dry_run, do: "would be", else: "were"} updated, " <>
        "#{summary.already_canonical} already canonical, #{length(plan.skipped)} skipped"
    )

    Map.put(summary, :applied, applied)
  end

  # ── Internal: scan + classification ──────────────────────────────────────

  defp scan do
    rows = Repo.all(from(t in Tidbit, select: %{uuid: t.uuid, type: t.type, data: t.data}))

    # Preload tag sets in one query to avoid N+1.
    tag_rows = Repo.all(from(tg in Tag, select: {tg.tidbit_uuid, tg.tag}))

    tags_by_uuid =
      Enum.reduce(tag_rows, %{}, fn {uuid, tag}, acc ->
        Map.update(acc, uuid, [tag], fn list -> [tag | list] end)
      end)

    {fixes, skipped, already} =
      Enum.reduce(rows, {[], [], 0}, fn row, {fixes, skipped, already} ->
        tags = Map.get(tags_by_uuid, row.uuid, [])

        case classify(row.type, tags, row.data) do
          {:canonical, _} ->
            {fixes, skipped, already + 1}

          {:fix, new_type} ->
            {[%{uuid: row.uuid, old: row.type, new: new_type} | fixes], skipped, already}

          {:skip, reason} ->
            {fixes, [%{uuid: row.uuid, old: row.type, reason: reason} | skipped], already}
        end
      end)

    %{total: length(rows), fixes: fixes, skipped: skipped, already_canonical: already}
  end

  # Return {:canonical, type} if the row is already in the new format,
  # {:fix, new_type} if we can determine the correct form,
  # {:skip, reason} if we can't.
  defp classify(type, tags, data_json)

  # Already canonical — new "struct:Module" form.
  defp classify("struct:" <> _ = t, _tags, _data), do: {:canonical, t}

  # Already canonical — new "external:subtype" form.
  defp classify("external:" <> _ = t, _tags, _data), do: {:canonical, t}

  # Plain text — canonical.
  defp classify("text", _tags, _data), do: {:canonical, "text"}

  # nil / empty — treat as text (matches encode_type behaviour).
  defp classify(nil, _tags, _data), do: {:fix, "text"}
  defp classify("", _tags, _data), do: {:fix, "text"}

  # Legacy migration tokens — rewrite to the canonical struct form.
  defp classify("agent", _tags, _data), do: {:fix, struct_token(Agent)}

  defp classify("collection", _tags, _data), do: {:fix, struct_token(CollectionV1)}

  defp classify("project", tags, _data) do
    if "project_v2" in tags do
      {:fix, struct_token(ProjectV2)}
    else
      {:fix, struct_token(ProjectV1)}
    end
  end

  # Runtime-write legacy: `to_row/1` previously dropped the module and just
  # wrote "struct". Recover via tags; if nothing matches, inspect the data
  # shape for an Agent fingerprint (percepts/loop_phase) as last resort.
  defp classify("struct", tags, data_json) do
    cond do
      "project_v2" in tags -> {:fix, struct_token(ProjectV2)}
      "my_projects" in tags -> {:fix, struct_token(ProjectV1)}
      "my_collections" in tags -> {:fix, struct_token(CollectionV1)}
      "my_agents" in tags -> {:fix, struct_token(Agent)}
      agent_shaped?(data_json) -> {:fix, struct_token(Agent)}
      true -> {:skip, "type=\"struct\" with no tag or data-shape hints"}
    end
  end

  # Legacy: old `normalize_type/1` collapsed `["external", "textfile"]` to
  # bare `"external"` via its `[first | _]` fallback. We can recover the
  # subtype from the data blob — either its explicit `file_type` field
  # (voice memos carry this) or by sniffing the file extension on the
  # stored path. If neither yields a known subtype, skip.
  defp classify("external", _tags, data_json) do
    case infer_external_subtype(data_json) do
      nil ->
        {:skip, "type=\"external\" — could not infer subtype from data (no file_type/path fields)"}

      subtype ->
        {:fix, "external:" <> subtype}
    end
  end

  # Anything else is a novel token we don't recognise — leave it alone.
  defp classify(other, _tags, _data) when is_binary(other),
    do: {:skip, "unrecognised type token: #{inspect(other)}"}

  defp struct_token(mod) when is_atom(mod), do: "struct:" <> Atom.to_string(mod)

  # Known file-extension → subtype mapping. Mirrors the set used at creation
  # sites across `Memelex.My.VoiceMemos`, `My.Snippets`, `My.Images`, etc.
  @ext_to_subtype %{
    "txt" => "textfile",
    "md" => "textfile",
    "markdown" => "textfile",
    "log" => "textfile",
    "mp3" => "audio/mpeg",
    "m4a" => "audio/mpeg",
    "ogg" => "audio/mpeg",
    "wav" => "wavfile",
    "jpg" => "image/jpeg",
    "jpeg" => "image/jpeg",
    "png" => "image/jpeg",
    "gif" => "image/jpeg"
  }

  defp infer_external_subtype(json) when is_binary(json) do
    with {:ok, %{} = data} <- Jason.decode(json) do
      # Trust explicit file_type if it's already one of the known subtypes.
      explicit = Map.get(data, "file_type")

      cond do
        is_binary(explicit) and explicit in Map.values(@ext_to_subtype) ->
          explicit

        true ->
          path =
            Map.get(data, "filepath") ||
              Map.get(data, "file_path") ||
              Map.get(data, "path") ||
              Map.get(data, "file_name") ||
              Map.get(data, "filename")

          case path_extension(path) do
            nil -> nil
            ext -> Map.get(@ext_to_subtype, ext)
          end
      end
    else
      _ -> nil
    end
  end

  defp infer_external_subtype(_), do: nil

  defp path_extension(path) when is_binary(path) do
    case Path.extname(path) do
      "" -> nil
      "." <> ext -> String.downcase(ext)
    end
  end

  defp path_extension(_), do: nil

  defp agent_shaped?(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = m} ->
        Map.has_key?(m, "loop_phase") or
          Map.has_key?(m, "percepts") or
          Map.has_key?(m, "chat_history")

      _ ->
        false
    end
  end

  defp agent_shaped?(_), do: false

  defp summarise(plan) do
    fixes_by_type =
      Enum.reduce(plan.fixes, %{}, fn %{new: new}, acc ->
        Map.update(acc, new, 1, &(&1 + 1))
      end)

    %{
      total: plan.total,
      already_canonical: plan.already_canonical,
      will_fix: length(plan.fixes),
      skipped: length(plan.skipped),
      fixes_by_type: fixes_by_type,
      skipped_rows: plan.skipped
    }
  end
end
