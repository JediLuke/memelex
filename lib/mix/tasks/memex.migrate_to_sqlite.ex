defmodule Mix.Tasks.Memex.MigrateToSqlite do
  use Boundary, classify_to: Memelex

  @moduledoc """
  Migrate a memex from tidbit-db.json to wiki.db (SQLite).

  ## Usage

      mix memex.migrate_to_sqlite <memex_dir>

  Example:

      mix memex.migrate_to_sqlite /path/to/source_memex

  Reads <memex_dir>/tidbit-db.json, creates <memex_dir>/wiki.db, populates all
  tables. Does NOT delete or modify the JSON file.

  Safe to re-run: fails fast if wiki.db already exists unless --force is passed.

  ## Options

    --force   Overwrite existing wiki.db
    --verify  After migration, re-read and compare counts
  """
  use Mix.Task

  @shortdoc "Migrate a memex from JSON to SQLite"

  alias Memelex.Repo
  alias Memelex.Schemas.{Tidbit, Tag, Link, AgentHistory}
  alias Memelex.My.Chat

  @impl Mix.Task
  def run(args) do
    {opts, [memex_dir]} = OptionParser.parse!(args,
      strict: [force: :boolean, verify: :boolean],
      aliases: [f: :force, v: :verify]
    )

    memex_dir = Path.expand(memex_dir)
    json_path = Path.join(memex_dir, "tidbit-db.json")
    db_path = Path.join(memex_dir, "wiki.db")

    unless File.exists?(json_path) do
      Mix.raise("No tidbit-db.json found at #{json_path}")
    end

    if File.exists?(db_path) and not opts[:force] do
      Mix.raise("wiki.db already exists at #{db_path}. Use --force to overwrite.")
    end

    if File.exists?(db_path), do: File.rm!(db_path)

    Mix.shell().info("Starting migration:")
    Mix.shell().info("  Source: #{json_path}")
    Mix.shell().info("  Target: #{db_path}")

    Application.ensure_all_started(:memelex)
    {:ok, _} = Repo.start_for_memex(memex_dir)

    tidbits = json_path |> File.read!() |> Jason.decode!()
    total = length(tidbits)
    Mix.shell().info("  Found #{total} tidbits in source")

    stats = %{
      total: 0,
      tidbits: 0,
      tags: 0,
      links: 0,
      dangling_links: 0,
      chat_messages: 0,
      history_entries: 0,
      agents: 0,
      dm_channels: 0,
      errors: []
    }

    # Pass 1: insert all tidbits + tags + agent extras (no links yet)
    Mix.shell().info("  Pass 1: tidbits, tags, agent data...")
    stats = Enum.reduce(tidbits, stats, fn raw_tidbit, acc ->
      try do
        migrate_tidbit(raw_tidbit, acc)
      rescue
        e ->
          uuid = raw_tidbit["uuid"] || "unknown"
          Mix.shell().error("  Failed to migrate #{uuid}: #{Exception.message(e)}")
          %{acc | errors: [{uuid, Exception.message(e)} | acc.errors]}
      end
    end)

    # Pass 2: insert links, filtering out dangling ones
    Mix.shell().info("  Pass 2: links (filtering dangling refs)...")
    stats = migrate_links(tidbits, stats)

    Mix.shell().info("")
    Mix.shell().info("Migration complete:")
    Mix.shell().info("  Tidbits:         #{stats.tidbits}")
    Mix.shell().info("  Tags:            #{stats.tags}")
    Mix.shell().info("  Links:           #{stats.links}")
    Mix.shell().info("  Dangling links:  #{stats.dangling_links} (skipped)")
    Mix.shell().info("  Agents:          #{stats.agents}")
    Mix.shell().info("  DM channels:     #{stats.dm_channels}")
    Mix.shell().info("  Chat messages:   #{stats.chat_messages}")
    Mix.shell().info("  History entries: #{stats.history_entries}")
    Mix.shell().info("  Errors:          #{length(stats.errors)}")

    if opts[:verify] do
      verify(stats, memex_dir)
    end

    Repo.shutdown()
    Mix.shell().info("")
    Mix.shell().info("Source JSON is untouched at #{json_path}")
  end

  # ── Per-tidbit migration ───────────────────────────────────────────────

  defp migrate_tidbit(raw, stats) do
    uuid = raw["uuid"]
    type = normalize_type(raw["type"])
    tags = raw["tags"] || []

    # Extract agent-specific heavy fields before encoding data
    {data_json, agent_extras} = extract_data(type, raw)


    tidbit_row = %{
      uuid: uuid,
      title: raw["title"] || "",
      type: type,
      data: data_json,
      meta: encode_meta(raw["meta"]),
      created: raw["created"] || now_iso8601(),
      modified: raw["modified"],
      creator: raw["creator"],
      modifier: raw["modifier"],
      deleted: raw["deleted?"] || false,
      deleted_at: raw["deleted_at"]
    }

    Repo.insert_all(Tidbit, [tidbit_row])

    tag_rows = Enum.map(tags, fn tag -> %{tidbit_uuid: uuid, tag: to_string(tag)} end)
    if tag_rows != [], do: Repo.insert_all(Tag, tag_rows)

    stats = %{stats |
      total: stats.total + 1,
      tidbits: stats.tidbits + 1,
      tags: stats.tags + length(tag_rows)
    }

    # Handle agent extras (chat_history, history)
    if agent_type?(type) and agent_extras do
      migrate_agent_extras(uuid, raw, agent_extras, stats)
    else
      stats
    end
  end

  defp agent_type?("struct:" <> mod_str), do: String.ends_with?(mod_str, ".Agent")
  defp agent_type?(_), do: false

  defp migrate_links(tidbits, stats) do
    # Build a set of all tidbit UUIDs so we can filter dangling links in O(1)
    uuid_set =
      tidbits
      |> Enum.map(& &1["uuid"])
      |> MapSet.new()

    # Collect all links across all tidbits, skipping dangling ones
    {valid_links, dangling} =
      Enum.reduce(tidbits, {[], 0}, fn raw, {valid, dangling_count} ->
        from_uuid = raw["uuid"]
        links = raw["links"] || []

        {good, bad} =
          Enum.reduce(links, {[], 0}, fn l, {good_acc, bad_acc} ->
            to = l["to_uuid"] || l["uuid"] || ""

            if to != "" and MapSet.member?(uuid_set, to) do
              row = %{
                from_uuid: from_uuid,
                to_uuid: to,
                kind: to_string(l["kind"] || ""),
                created: l["created"] || raw["created"] || now_iso8601()
              }
              {[row | good_acc], bad_acc}
            else
              {good_acc, bad_acc + 1}
            end
          end)

        {valid ++ good, dangling_count + bad}
      end)

    # Batch insert (SQLite has a limit on params per statement, so chunk it)
    valid_links
    |> Enum.chunk_every(500)
    |> Enum.each(fn batch ->
      Repo.insert_all(Link, batch, on_conflict: :nothing)
    end)

    %{stats | links: length(valid_links), dangling_links: dangling}
  end

  defp migrate_agent_extras(agent_uuid, raw, extras, stats) do
    agent_tag = agent_tag_from_tidbit(raw)

    # Migrate chat_history → chat_messages in a DM between owner and this agent
    {chat_count, dm_created?} =
      case extras.chat_history do
        [] -> {0, false}
        msgs when is_list(msgs) ->
          {:ok, dm_id} = Chat.find_or_create_dm(["owner", "agent:#{agent_tag}"])

          Enum.each(msgs, fn msg ->
            sender = sender_from_role(msg, agent_tag)
            Chat.post(dm_id, sender, msg["content"] || "",
              timestamp: msg["timestamp"] || now_iso8601(),
              metadata: %{"migrated_from_chat_history" => true}
            )
          end)

          {length(msgs), true}
        _ -> {0, false}
      end

    # Migrate history → agent_history
    history_rows = Enum.map(extras.history || [], fn h ->
      %{
        agent_uuid: agent_uuid,
        cycle_num: h["cycle_num"] || 0,
        phase: to_string(h["phase"] || ""),
        summary: h["summary"] || "",
        notes: h["notes"] || "",
        input: encode_json(h["input"]),
        output: encode_json(h["output"]),
        steps: encode_json(h["steps"]),
        step_timings: encode_json(h["step_timings"]),
        run_id: h["run_id"],
        timestamp: h["timestamp"] || now_iso8601()
      }
    end)

    if history_rows != [], do: Repo.insert_all(AgentHistory, history_rows)

    %{stats |
      agents: stats.agents + 1,
      dm_channels: stats.dm_channels + if(dm_created?, do: 1, else: 0),
      chat_messages: stats.chat_messages + chat_count,
      history_entries: stats.history_entries + length(history_rows)
    }
  end

  # ── Data encoding ──────────────────────────────────────────────────────

  # For agents: strip chat_history and history from the data, return both the
  # sanitized data JSON and the extracted heavy fields.
  defp extract_data(type, raw) do
    if agent_type?(type) do
      data = raw["data"] || %{}

      extras = %{
        chat_history: data["chat_history"] || [],
        history: data["history"] || []
      }

      sanitized = data |> Map.delete("chat_history") |> Map.delete("history")
      {Jason.encode!(sanitized), extras}
    else
      {encode_data(raw["data"]), nil}
    end
  end

  defp encode_data(nil), do: "{}"
  defp encode_data(s) when is_binary(s), do: Jason.encode!(s)
  defp encode_data(m) when is_map(m) or is_list(m), do: Jason.encode!(m)
  defp encode_data(other), do: Jason.encode!(inspect(other))

  defp encode_meta(nil), do: "{}"
  defp encode_meta([]), do: "{}"
  defp encode_meta([m]) when is_map(m), do: Jason.encode!(m)
  defp encode_meta(m) when is_map(m), do: Jason.encode!(m)
  defp encode_meta(other), do: Jason.encode!(other)

  defp encode_json(nil), do: "{}"
  defp encode_json(m) when is_map(m), do: Jason.encode!(m)
  defp encode_json(l) when is_list(l), do: Jason.encode!(l)
  defp encode_json(other), do: Jason.encode!(other)

  # ── Helpers ────────────────────────────────────────────────────────────

  # Normalize the type field into the canonical single-token form used by
  # `Memelex.WikiSqlite`. The JSON stores types like:
  #
  #   ["text"]
  #   ["struct", "Elixir.Memelex.Lib.Structs.MemexConcepts.V01.Agent"]
  #   ["struct", "Elixir.Memelex.Lib.Structs.MemexConcepts.V02.Project"]
  #   ["external", "textfile"]
  #
  # Output format (must stay in sync with WikiSqlite.encode_type/2 +
  # WikiSqlite.parse_type/2):
  #
  #   ["struct", "Elixir.Foo.Bar"] → "struct:Elixir.Foo.Bar"
  #   ["external", "textfile"]     → "external:textfile"
  #   ["text"]                      → "text"
  #
  # Pre-fix this function collapsed every struct subtype to a short token
  # ("agent", "project", "collection") which made V01 and V02 Project
  # indistinguishable and corrupted every non-Agent struct on read. If you
  # have a memex that was migrated with the old code, run `Memelex.Doctor`
  # to rewrite its type column.
  defp normalize_type(nil), do: "text"
  defp normalize_type(type) when is_list(type) do
    case type do
      ["struct", struct_name] when is_binary(struct_name) ->
        "struct:" <> struct_name

      ["external", subtype] when is_binary(subtype) ->
        "external:" <> subtype

      [first | _] when is_binary(first) ->
        first

      [] ->
        "text"
    end
  end
  defp normalize_type(type) when is_binary(type), do: type

  # Derive an agent's tag from its title. The title is capitalized ("Ephemelex", "Chalmers"),
  # the tag is lowercased with no special chars. Tags in the tidbit metadata aren't reliable
  # because agent tidbits often have generic tags like "my_agents" mixed in.
  defp agent_tag_from_tidbit(raw) do
    (raw["title"] || "agent")
    |> String.replace(~r/^Agent[:\s]+/i, "")
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_]/, "")
  end

  # "user" role → owner sent it
  # "assistant" role → the agent itself sent it
  # "agent" role with a from → another agent sent it
  defp sender_from_role(msg, agent_tag) do
    case msg["role"] do
      "user" -> "owner"
      "assistant" -> "agent:#{agent_tag}"
      "agent" ->
        from = msg["from"] || msg["from_agent"]
        if from, do: "agent:#{from}", else: "agent:unknown"
      _ -> "owner"
    end
  end

  defp now_iso8601, do: DateTime.utc_now() |> DateTime.to_iso8601()

  # ── Verification ───────────────────────────────────────────────────────

  defp verify(stats, memex_dir) do
    Mix.shell().info("")
    Mix.shell().info("Verification:")

    json_count = memex_dir
      |> Path.join("tidbit-db.json")
      |> File.read!()
      |> Jason.decode!()
      |> length()

    db_count = Repo.aggregate(Tidbit, :count)
    tag_count = Repo.aggregate(Tag, :count)
    chat_count = Repo.aggregate(Memelex.Schemas.ChatMessage, :count)
    history_count = Repo.aggregate(AgentHistory, :count)

    Mix.shell().info("  JSON tidbits:        #{json_count}")
    Mix.shell().info("  SQLite tidbits:      #{db_count}")
    Mix.shell().info("  Match:               #{if json_count == db_count, do: "YES", else: "NO (!)"}")
    Mix.shell().info("  SQLite tags:         #{tag_count}")
    Mix.shell().info("  SQLite chat msgs:    #{chat_count}")
    Mix.shell().info("  SQLite history rows: #{history_count}")

    if stats.errors != [] do
      Mix.shell().info("")
      Mix.shell().info("Errors:")
      Enum.each(stats.errors, fn {uuid, msg} ->
        Mix.shell().info("  #{uuid}: #{msg}")
      end)
    end
  end
end
