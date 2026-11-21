# Update Ephemelex Goals — run from IEx:
# Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/update_ephemelex_goals.exs")

alias Memelex.My.Agents.Ephemelex

IO.puts("=== Updating Ephemelex Goals ===\n")

t = Ephemelex.tidbit()
now = DateTime.utc_now() |> DateTime.to_iso8601()
cycle = t.data.config["cycle_count"] || 220

goals = [
  # ── Long-term ──────────────────────────────────────────────────
  %{
    "text" => "Make Agent Huddle bulletproof — every interactive element works on first click, " <>
      "scroll is smooth, no rendering glitches, no viewport crashes. " <>
      "Extract components when touching code (toolbar first). " <>
      "GUI is a detached frontend that never freezes from backend issues.",
    "acceptance_criteria" => "All 54 interactive elements verified working via spex tests. " <>
      "Zero viewport crashes in 50 consecutive cycles. " <>
      "Toolbar extracted to separate component. " <>
      "render_graph avg under 16ms during streaming.",
    "horizon" => "long", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Build Story River into the main content browsing experience. " <>
      "Per-card scroll for long tidbits, responsive layout, smooth transitions. " <>
      "GUI is a detached frontend — wiki reads are async, UI renders immediately with loading states.",
    "acceptance_criteria" => "Per-card scroll working for tidbits over 600px. " <>
      "Opening 20+ tidbits doesn't degrade scroll performance. " <>
      "Search/filter responds within one frame. " <>
      "5+ spex tests covering Story River interactions.",
    "horizon" => "long", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Improve the Scenic widget ecosystem (scenic_diff, widgex, Frame.Grid, scroll) " <>
      "toward composable layout primitives. Building Scenic UIs should feel as fluid " <>
      "as building web UIs with Tailwind. Fix scroll widget issues, " <>
      "establish retained-mode patterns, document architectural decisions.",
    "acceptance_criteria" => "Scroll works reliably in all contexts (story river, agent huddle, history). " <>
      "Frame.Grid handles dynamic content without manual coordinate math. " <>
      "New component can be built in <100 lines following documented patterns. " <>
      "Architecture decisions documented in memex knowledge base.",
    "horizon" => "long", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },

  # ── Medium-term ────────────────────────────────────────────────
  %{
    "text" => "Achieve 20+ passing spex tests covering agent huddle, story river, and sidenav. " <>
      "Every bug fix starts with a failing test. Every UI change has visual verification. " <>
      "Use PerfMonitor metrics to catch render regressions.",
    "acceptance_criteria" => "20+ spex scenarios passing in mix spex. " <>
      "Agent huddle navigation + interaction specs exist. " <>
      "PerfMonitor baseline documented. " <>
      "No regressions in 10 consecutive cycles.",
    "horizon" => "medium", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Polish TODO page — apply best practices for performance (retained-mode rendering, " <>
      "coalesced updates), fix any bugs, ensure smooth scrolling and responsive interaction. " <>
      "Follows the detached-frontend architecture pattern. " <>
      "Eventually show agent tasks (ephemelex_tasks tidbits) alongside user TODOs.",
    "acceptance_criteria" => "TODO page renders without jank. " <>
      "Scroll is smooth with 50+ items. " <>
      "Click interactions respond on first click. " <>
      "3+ spex tests covering TODO page. " <>
      "Agent tasks from ephemelex_tasks tag visible alongside user TODOs.",
    "horizon" => "medium", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },

  # ── Short-term infrastructure ───────────────────────────────────
  %{
    "text" => "Crash recovery — when BEAM restarts mid-phase, detect and handle gracefully. " <>
      "Either persist step progress to disk and skip completed steps on resume, " <>
      "or reset to perceive cleanly. Stop re-doing work after crashes.",
    "acceptance_criteria" => "Agent survives 5 consecutive app restarts without re-executing completed tasks. " <>
      "Step progress persisted to disk or clean reset to perceive on crash detection.",
    "horizon" => "short", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Fix commit messages — replace generic 'act phase work' with task-specific descriptions. " <>
      "The infer_task_status fix is in but completed task titles aren't flowing to commit messages. " <>
      "Debug the commit_changes step to use actual task titles.",
    "acceptance_criteria" => "Git log shows task-specific commit messages (not 'act phase work') " <>
      "for at least 5 consecutive commits.",
    "horizon" => "short", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "History display — ensure the History tab in agent huddle shows all cycles since reset, " <>
      "not a stale count. Verify history entries are being appended correctly after each phase.",
    "acceptance_criteria" => "History tab shows entries matching actual cycle count. " <>
      "Cycle groupings update after each phase completion.",
    "horizon" => "short", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Task tidbit cleanup — add mechanism to archive/delete old completed task tidbits " <>
      "after N cycles. Prevent ephemelex_tasks from growing unbounded.",
    "acceptance_criteria" => "Calibrate phase removes task tidbits older than 10 cycles with status completed. " <>
      "ephemelex_tasks count stays under 30.",
    "horizon" => "short", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },

  # ── Achieved ───────────────────────────────────────────────────
  %{
    "text" => "Audit codebase for compilation warnings, dead code, and obvious bugs",
    "acceptance_criteria" => "0 own-code warnings in both merlinex and memelex.",
    "horizon" => "short", "status" => "achieved", "added_cycle" => 165, "updated_at" => now
  },
  %{
    "text" => "Clean up Memelex/Merlinex API boundary",
    "acceptance_criteria" => "Facade functions added, direct coupling removed.",
    "horizon" => "medium", "status" => "achieved", "added_cycle" => 165, "updated_at" => now
  },
  %{
    "text" => "Fix infer_task_status false-failure bug — replace ~w sigil with multi-word phrase matching",
    "acceptance_criteria" => "At least one task classified as :completed after a full cycle. " <>
      "Commit messages include task-specific descriptions.",
    "horizon" => "short", "status" => "achieved", "added_cycle" => 201, "updated_at" => now
  },
  %{
    "text" => "Fix kill_running_step_task pattern mismatch — %Task{} to %{} for plain maps",
    "acceptance_criteria" => "Deactivating agent kills running step task. No zombie claude processes.",
    "horizon" => "short", "status" => "achieved", "added_cycle" => 201, "updated_at" => now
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
  ac = String.slice(g["acceptance_criteria"] || "", 0, 60)
  IO.puts("  [#{horizon}] #{title}...")
  IO.puts("           done when: #{ac}...")
end
IO.puts("\nAchieved:")
for g <- achieved do
  IO.puts("  ✓ #{String.slice(g["text"], 0, 70)}")
end
