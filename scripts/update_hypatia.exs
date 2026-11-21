# Update Hypatia Goals + Send Chat Briefing
# Run from IEx (merlinex or memelex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/update_hypatia.exs")

alias Memelex.My.Agents.Hypatia

IO.puts("=== Updating Hypatia ===\n")

t = Hypatia.tidbit()
now = DateTime.utc_now() |> DateTime.to_iso8601()
cycle = t.data.config["cycle_count"] || 0

goals = [
  # ── Short-term (bootstrap) ───────────────────────────────────
  %{
    "text" => "Bootstrap the Scenic Patterns Reference — write the first 3 foundational entries: " <>
      "retained-mode rendering, process vs function components, and input handling patterns. " <>
      "Verify each pattern against real code in merlinex and quillex.",
    "acceptance_criteria" => "3 tidbits tagged scenic_patterns exist in memex. " <>
      "Each includes code examples from actual codebases. " <>
      "Each references the agent/cycle where the pattern was discovered.",
    "horizon" => "short", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Read and catalog existing knowledge from Franklin and Ephemelex. " <>
      "Create an inventory of what each agent knows, identify overlaps and gaps.",
    "acceptance_criteria" => "Inventory note listing all knowledge items from both agents. " <>
      "At least 3 cross-agent patterns identified.",
    "horizon" => "short", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },

  # ── Medium-term (the book) ──────────────────────────────────
  %{
    "text" => "Reach 50% coverage of the Scenic Patterns Reference — at least 5 of 10 target " <>
      "topics covered with practical, verified entries. Topics: retained_mode_rendering, " <>
      "process_vs_function_components, input_handling_patterns, scenic_diff_declarative_rendering, " <>
      "frontend_data_caching, scroll_and_layout, performance_optimization, state_management, " <>
      "widget_composition, testing_scenic_apps.",
    "acceptance_criteria" => "5+ topics have at least one tidbit each. " <>
      "All entries verified against code. Calibrate reports 50%+ coverage.",
    "horizon" => "medium", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Establish cross-agent recommendations — identify at least 3 patterns that " <>
      "one agent knows but the other should adopt, and send recommendations via chat.",
    "acceptance_criteria" => "3+ recommendations sent to coding agents via chat. " <>
      "At least 1 recommendation acted on (visible in subsequent agent commits).",
    "horizon" => "medium", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },

  # ── Long-term ────────────────────────────────────────────────
  %{
    "text" => "Complete Scenic Patterns Reference — all 10 target topics covered with " <>
      "multiple entries each. The reference should be sufficient to bootstrap a new agent " <>
      "or developer working on any Scenic project.",
    "acceptance_criteria" => "10/10 topics covered. At least 20 total entries. " <>
      "New agent can reference the book and produce working Scenic code on first try.",
    "horizon" => "long", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Research and document LLM usage optimization for agent systems — " <>
      "which tasks can use local LLMs vs cloud, multi-provider strategies, " <>
      "rate limit mitigation, token efficiency patterns. Write up findings for all agents to use.",
    "acceptance_criteria" => "Knowledge entry on LLM optimization published. " <>
      "At least 2 concrete recommendations implemented across agents. " <>
      "Measurable reduction in Claude API usage per cycle.",
    "horizon" => "long", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
]

ag = %{t.data | goals: goals}
{:ok, _} = Memelex.My.Wiki.update(t, %{data: ag})

active = Enum.filter(goals, & &1["status"] == "active")
IO.puts("Goals updated: #{length(active)} active\n")
for g <- active do
  horizon = String.pad_trailing(g["horizon"], 6)
  title = String.slice(g["text"], 0, 80)
  IO.puts("  [#{horizon}] #{title}...")
end

# ── Send chat briefing ──────────────────────────────────────────
chat_msg = """
Welcome, Hypatia. You are the librarian agent for the Fluxus Scenic ecosystem.

Your two sibling agents are:
- **Franklin** — building QuillEx (a text editor) at /home/jedi/workbench/flx/quillex
- **Ephemelex** — building Merlinex (a knowledge browser) at /home/jedi/workbench/flx/merlinex

Both have been running for hundreds of cycles building Scenic GUIs, but their knowledge is siloed. \
Your job is to read what they've learned, verify it against real code, and synthesize it into \
the Scenic Patterns Reference — a collection of knowledge entries tagged "scenic_patterns" in memex.

IMMEDIATE PRIORITIES:
1. Read both agents' knowledge bases (tags: ephemelex_knowledge, franklin_knowledge)
2. Read their recent retrospectives in ~/memex/JediLuke/agents/logs/
3. Write your first 3 book entries: retained-mode rendering, process vs function components, \
and input handling patterns

KEY PATTERNS ALREADY DISCOVERED (start here):
- Retained-mode: Graph.modify on specific IDs is much faster than full graph rebuild
- Process components: expensive, use function components for stateless UI
- Input routing: never mix request_input(:cursor_button) with input: [:cursor_button] on primitives
- ScenicDiff: enables declarative Graph.build() per render instead of imperative modify
- Frontend caching: scenes should cache their own data, not re-fetch from backend every render
- Spex-driven development: BDD-style testing with scenic_mcp for automated UI interaction \
(feature/scenario/given/when/then DSL from sexy_spex library). Franklin has 14 spex test files. \
Boundary library used for module organization. Both quillex and merlinex use this pattern.

Also: one of your long-term goals is researching LLM usage optimization. We're hitting rate limits \
running multiple agents. Document patterns for using local LLMs vs cloud, multi-provider strategies, \
and token efficiency. This directly affects how all agents can run more effectively.

Check your goals for full details. Good luck!
"""

Hypatia.chat(String.trim(chat_msg))
IO.puts("\nChat briefing sent!")
