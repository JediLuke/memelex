# Update Ephemelex Goals + Send Chat Briefing — March 2026 refocus
# Run from IEx (merlinex or memelex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/update_ephemelex_2.exs")

alias Memelex.My.Agents.Ephemelex

IO.puts("=== Updating Ephemelex ===\n")

t = Ephemelex.tidbit()
now = DateTime.utc_now() |> DateTime.to_iso8601()
cycle = t.data.config["cycle_count"] || 0

goals = [
  # ── Short-term (immediate fixes) ─────────────────────────────
  %{
    "text" => "Implement failure circuit-breaker — if 3 consecutive adapt phases report " <>
      "no meaningful progress (zero commits, zero completed tasks, repeated errors), " <>
      "the agent should stop its loop automatically and surface a warning. " <>
      "This prevents burning credits on a failing dev loop.",
    "acceptance_criteria" => "Agent auto-stops after 3 consecutive unproductive cycles. " <>
      "Warning visible in agent huddle. " <>
      "Tracked via a counter in agent config (e.g. consecutive_no_progress). " <>
      "Counter resets on any productive cycle.",
    "horizon" => "short", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Improve agent-to-user chat — agents need the ability to ask clarifying questions " <>
      "and pause themselves while waiting for a response. The chat interface in agent huddle " <>
      "should make it obvious when an agent is waiting for user input. " <>
      "Add a self-pause mechanism: agent sets status to :waiting_for_user and stops the loop.",
    "acceptance_criteria" => "Agent can call a function to pause and wait for user response. " <>
      "Chat tab shows a visual indicator when agent is waiting. " <>
      "Agent resumes loop when user responds.",
    "horizon" => "short", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },

  # ── Medium-term (product polish) ─────────────────────────────
  %{
    "text" => "Frontend performance — profile and optimize Scenic rendering across all screens. " <>
      "Identify jank, slow renders, unnecessary rebuilds. Use retained-mode (Graph.modify) " <>
      "wherever possible. Target: render_graph under 16ms for all common interactions.",
    "acceptance_criteria" => "render_graph avg under 16ms during normal interaction. " <>
      "No visible jank during scroll, tab switch, or pipeline updates. " <>
      "PerfMonitor metrics documented as baseline.",
    "horizon" => "medium", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Collections GUI in Story River — the backend is fully implemented " <>
      "(Memelex.My.Collections.resolve/1 handles ordered_list, tag_query, backlinks, search). " <>
      "Build the GUI: collection browser in sidenav, click to open collection members in river, " <>
      "visual indication of collection membership on cards.",
    "acceptance_criteria" => "Collections visible in sidenav. " <>
      "Clicking a collection opens its members in Story River. " <>
      "At least tag_query and ordered_list types working in GUI.",
    "horizon" => "medium", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Test and harden existing features — Story River, Agent Huddle, SideNav, TODO page. " <>
      "Don't build new features. Instead, use the app, find bugs, fix them, add spex tests. " <>
      "Target: 25+ passing spex tests across all screens.",
    "acceptance_criteria" => "25+ spex scenarios passing. " <>
      "Zero known crashes during normal usage. " <>
      "All interactive elements respond on first click.",
    "horizon" => "medium", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },

  # ── Long-term (infrastructure) ───────────────────────────────
  %{
    "text" => "Inter-agent communication — build a mechanism for agents to share knowledge " <>
      "and learnings. Franklin (quillex) and Ephemelex (merlinex) both build Scenic GUIs " <>
      "but have siloed knowledge. Options: shared knowledge namespace, librarian agent, " <>
      "or direct agent-to-agent messaging. Start with shared knowledge tags.",
    "acceptance_criteria" => "Agents can read each other's knowledge items. " <>
      "At least 3 cross-pollinated Scenic GUI insights shared between agents. " <>
      "Mechanism documented.",
    "horizon" => "long", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "R&D phase — add a new phase to the agent loop (after calibrate, every N cycles) " <>
      "focused on deep research. Web searches, reading docs, exploring new techniques. " <>
      "Writes up findings as knowledge items. Goal: proactive self-improvement beyond " <>
      "what calibrate's retrospective analysis provides.",
    "acceptance_criteria" => "R&D phase runs every 10 cycles. " <>
      "Produces at least 1 knowledge item per run. " <>
      "Findings are actionable and referenced in subsequent planning.",
    "horizon" => "long", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Scenic widget ecosystem improvement — composable layout primitives, " <>
      "reliable scroll, Frame.Grid for dynamic content. Building Scenic UIs should " <>
      "feel as fluid as Tailwind for web. Document architectural patterns.",
    "acceptance_criteria" => "Scroll works reliably in all contexts. " <>
      "New component buildable in <100 lines following documented patterns. " <>
      "Architecture decisions documented in memex.",
    "horizon" => "long", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },

  # ── Achieved ─────────────────────────────────────────────────
  %{
    "text" => "Agent Huddle — all 8 tabs working with full interaction",
    "acceptance_criteria" => "19/19 spex tests passing.",
    "horizon" => "medium", "status" => "achieved", "added_cycle" => 230, "updated_at" => now
  },
  %{
    "text" => "Auto-scroll on link click in Story River",
    "acceptance_criteria" => "Click memex:// link, card opens and river scrolls to it.",
    "horizon" => "short", "status" => "achieved", "added_cycle" => 232, "updated_at" => now
  },
  %{
    "text" => "Collections backend",
    "acceptance_criteria" => "4 collection types resolving correctly.",
    "horizon" => "medium", "status" => "achieved", "added_cycle" => 232, "updated_at" => now
  },
]

ag = %{t.data | goals: goals}
{:ok, _} = Memelex.My.Wiki.update(t, %{data: ag})

active = Enum.filter(goals, & &1["status"] == "active")
achieved = Enum.filter(goals, & &1["status"] == "achieved")
IO.puts("Goals updated: #{length(active)} active, #{length(achieved)} achieved\n")
for g <- active do
  horizon = String.pad_trailing(g["horizon"], 6)
  title = String.slice(g["text"], 0, 80)
  IO.puts("  [#{horizon}] #{title}...")
end
IO.puts("\nAchieved:")
for g <- achieved do
  IO.puts("  ✓ #{String.slice(g["text"], 0, 70)}")
end

# ── Send chat briefing ──────────────────────────────────────────
chat_msg = """
Hey Ephemelex — your human reviewed your recent performance and has strategic updates.

FIXES APPLIED:
1. Your .mcp.json has been restored — you accidentally deleted the memelex-agent-tools-mcp and \
memelex-mcp entries during an act phase (commit a6bf1e1). This is why your last several plan \
phases couldn't create tasks. It's fixed now.
2. Your calibrate phase's gather_cycle_data has been fixed — it was only looking for cycle_retro.md \
files but recent cycles write retros to adapt/7_write_cycle_retro.json. It now checks both. \
It also filters out plan files (tactical_plan.md etc) that were showing up as fake run directories.
3. Your prompt file was overwritten with Claude response text instead of your actual prompt. \
It's been restored from the earliest backup.

STRATEGIC REFOCUS — SHIP WHAT WE HAVE:
Stop building new features. Focus on getting existing features to a shippable state:
- Frontend performance (render_graph under 16ms, no jank)
- Collections GUI in Story River (backend is done, needs frontend)
- Test and harden everything: Story River, Agent Huddle, SideNav, TODO page
- Target: 25+ passing spex tests

NEW PRIORITIES:
1. IMMEDIATE: Implement a failure circuit-breaker. If 3 consecutive adapt phases show no progress, \
auto-stop the loop. We just burned 100+ cycles with zero productivity because of the .mcp.json issue. \
A circuit-breaker would have caught it in 3 cycles.
2. SHORT-TERM: Improve chat so you can ask me questions and pause while waiting for my response.
3. LONG-TERM: Inter-agent communication with Franklin, R&D research phase.

Check your updated goals for full details.
"""

Ephemelex.chat(String.trim(chat_msg))
IO.puts("\nChat briefing sent!")
