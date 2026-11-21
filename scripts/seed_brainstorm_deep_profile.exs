# Seed the `brainstorm_deep` worker profile in `__system__:worker_profiles`.
#
# Run from IEx (merlinex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/seed_brainstorm_deep_profile.exs")
#
# Idempotent: merges into existing worker_profiles tidbit, preserving all
# other profiles. Re-running updates the brainstorm_deep entry in place.
#
# Profile intent (see ephemelex_reference ch 47 — "Brainstorm as a first-class phase"):
#   - Opus-class model (expensive, high-reasoning)
#   - Full tool allowlist (generative phase spanning memex, projects, books, web)
#   - Long-context posture (slow, deep, rare ceremony — not routine)

alias Memelex.My.Settings

IO.puts("=== Seeding brainstorm_deep worker profile ===\n")

existing = Settings.get_worker_profiles() || %{}

IO.puts("Existing profiles: #{Map.keys(existing) |> Enum.map(&to_string/1) |> Enum.join(", ")}")

brainstorm_deep_tools = [
  # Core — reading/searching for context gathering (no Edit/Write/Bash; brainstorming is generative not executive)
  "Read",
  "Glob",
  "Grep",

  # Web — external research fuels option generation
  "WebSearch",
  "WebFetch",

  # Agent MCP — read + write memex knowledge, tasks, links, graph traversal
  "mcp__memelex-agent-tools-mcp__agent_search",
  "mcp__memelex-agent-tools-mcp__agent_read",
  "mcp__memelex-agent-tools-mcp__agent_create_knowledge",
  "mcp__memelex-agent-tools-mcp__agent_update_knowledge",
  "mcp__memelex-agent-tools-mcp__agent_create_task",
  "mcp__memelex-agent-tools-mcp__agent_update_task",
  "mcp__memelex-agent-tools-mcp__agent_list_tasks",
  "mcp__memelex-agent-tools-mcp__agent_list_tags",
  "mcp__memelex-agent-tools-mcp__agent_link",
  "mcp__memelex-agent-tools-mcp__agent_backlinks",
  "mcp__memelex-agent-tools-mcp__agent_graph",
  "mcp__memelex-agent-tools-mcp__ask_user",
  "mcp__memelex-agent-tools-mcp__leave_comment",
  "mcp__memelex-agent-tools-mcp__journal_note",
  "mcp__memelex-agent-tools-mcp__update_sit_rep",
  "mcp__memelex-agent-tools-mcp__book_index",
  "mcp__memelex-agent-tools-mcp__book_chapter",
  "mcp__memelex-agent-tools-mcp__book_exec_summary",
  "mcp__memelex-agent-tools-mcp__book_logbook",

  # Memex MCP — raw memex access for cross-agent synthesis
  "mcp__memelex-mcp__memex_search",
  "mcp__memelex-mcp__memex_read",
  "mcp__memelex-mcp__memex_backlinks",
  "mcp__memelex-mcp__memex_graph",
  "mcp__memelex-mcp__memex_list_tags",
  "mcp__memelex-mcp__memex_count",

  # Project mgmt — propose new V02 projects as brainstorm output
  "mcp__memelex-project-mgmt-mcp__project_list",
  "mcp__memelex-project-mgmt-mcp__project_get",
  "mcp__memelex-project-mgmt-mcp__project_create",
  "mcp__memelex-project-mgmt-mcp__project_update",
  "mcp__memelex-project-mgmt-mcp__project_log_decision",
  "mcp__memelex-project-mgmt-mcp__project_add_task"
]

brainstorm_deep = %{
  "label" => "Brainstorm Deep",
  "description" =>
    "Rare-ceremony generative phase worker. Opus-class, long context. " <>
      "Fuels the Brainstorm phase: surveys current direction, generates candidate " <>
      "options, drafts project proposals, integrates cross-agent input. Read-only on " <>
      "the filesystem (no Edit/Write/Bash) — output lands as tidbits/tasks/projects via MCP.",
  "model" => "claude-opus-4-6",

  # Canonical key the Pool + atomize_profile_keys consume (→ :allowed_tools).
  "allowed_tools" => brainstorm_deep_tools,

  # Semantic alias surfaced in the book chapter ("Tool allowlist"). Round-trips as
  # :tool_allowlist via atomize_profile_keys. Kept in sync with allowed_tools.
  "tool_allowlist" => brainstorm_deep_tools,

  "disallowed_tools" => ["Edit", "Write", "Bash"],

  # Long-context posture markers — flags the profile's cadence intent. Not read by
  # the Pool today; surfaces to readers (GUI editor, future context-seeding).
  "context_strategy" => "long",
  "cadence" => "rare_ceremony"
}

merged = Map.put(existing, "brainstorm_deep", brainstorm_deep)

{:ok, _tidbit} = Settings.update_worker_profiles(merged)

IO.puts("\nSaved brainstorm_deep profile.")
IO.puts("Profiles now: #{Map.keys(merged) |> Enum.map(&to_string/1) |> Enum.sort() |> Enum.join(", ")}")

# Verify the evidence criterion: get_worker_profiles()["brainstorm_deep"] has :model and :tool_allowlist.
readback = Settings.get_worker_profiles()["brainstorm_deep"]
IO.puts("\nReadback keys: #{Map.keys(readback) |> Enum.map(&inspect/1) |> Enum.sort() |> Enum.join(", ")}")

true = is_map(readback)
true = Map.has_key?(readback, :model)
true = Map.has_key?(readback, :tool_allowlist)
IO.puts("Evidence check passed: :model=#{inspect(readback[:model])}, :tool_allowlist size=#{length(readback[:tool_allowlist])}")

IO.puts("\n=== Done ===")
