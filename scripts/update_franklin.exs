# Update Franklin Goals + Send Chat Briefing
# Run from IEx (merlinex or memelex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/update_franklin.exs")

alias Memelex.My.Agents.Franklin

IO.puts("=== Updating Franklin ===\n")

t = Franklin.tidbit()
now = DateTime.utc_now() |> DateTime.to_iso8601()
cycle = t.data.config["cycle_count"] || 0

goals = [
  # ── Short-term (bugs — fix these first) ──────────────────────
  %{
    "text" => "Fix Ctrl+X (cut) error — when text is selected via mouse click-drag, " <>
      "pressing Ctrl+X throws an error instead of cutting the selected text. " <>
      "Likely a mismatch between mouse-selection state and the cut action handler.",
    "acceptance_criteria" => "Select text with mouse drag, Ctrl+X cuts it to clipboard without error. " <>
      "Verified via manual test or spex.",
    "horizon" => "short", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Fix menubar deselecting text — when text is selected and user clicks " <>
      "Edit > Cut (or Copy) in the menubar, the selection is cleared before the action fires. " <>
      "The menubar click handler is consuming the cursor_button event and clearing selection state.",
    "acceptance_criteria" => "Select text, click Edit > Cut from menubar, text is cut successfully. " <>
      "Selection persists through menubar interaction.",
    "horizon" => "short", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },

  # ── Medium-term (ship shape) ─────────────────────────────────
  %{
    "text" => "Get the QuillEx test suite green — fix failing tests, add coverage for " <>
      "core editing operations (insert, delete, cut, copy, paste, undo, redo). " <>
      "Every bug fix starts with a failing test.",
    "acceptance_criteria" => "mix test passes with 0 failures. " <>
      "Core editing operations each have at least one test.",
    "horizon" => "medium", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Ship-shape polish — work through GEDIT_CLONE_ROADMAP.md priorities in order. " <>
      "Core stability first, then file operations, then navigation & search. " <>
      "Each change is atomic: code + tests + docs together.",
    "acceptance_criteria" => "Roadmap Phase 1 (Core Stability) items all addressed. " <>
      "No known crashes during normal editing. " <>
      "File save/open works reliably.",
    "horizon" => "medium", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },

  # ── Long-term ────────────────────────────────────────────────
  %{
    "text" => "Build up reusable Scenic GUI knowledge — document patterns for performant " <>
      "text rendering, input handling, retained-mode updates, scroll behavior. " <>
      "Share findings via knowledge base so other Scenic projects can benefit.",
    "acceptance_criteria" => "At least 5 knowledge items about Scenic GUI patterns in memex. " <>
      "Patterns tested and verified in QuillEx context.",
    "horizon" => "long", "status" => "active", "added_cycle" => cycle, "updated_at" => now
  },
  %{
    "text" => "Investigate custom cursor support in Scenic — can we show an I-beam cursor " <>
      "over editable text instead of the default pointer? May require changes to " <>
      "scenic_driver_local or OS-level integration. Research feasibility and document findings.",
    "acceptance_criteria" => "Feasibility documented. If possible, prototype implemented. " <>
      "If not, documented why and what would need to change.",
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
Hey Franklin — your human has reviewed your work and has some updates.

GOOD NEWS: Your accumulated edits (dead code removal, tests, boundary setup) have been committed \
to main. 74 files, all compiling. The 100 empty branches are cleaned up. You now have Bash access \
in all phases — the tool was accidentally blocked, which is why you couldn't commit before. \
That's fixed now.

PRIORITY BUGS (fix these first):
1. Ctrl+X throws an error when text is selected via mouse. Reproduce: select text with mouse drag, \
press Ctrl+X. Debug the cut action handler — likely a mismatch with mouse-selection state.
2. Menubar deselects text — when you select text then click Edit > Cut in menubar, the selection \
clears before the action fires. The menubar click handler is clearing selection state.

MISSION: Get QuillEx ship-shape. Work the roadmap in priority order. Core stability first. \
Every change: code + tests together. Small, frequent commits.

BRANCHING: Your branching strategy has been updated. Branches are now reused if they already exist \
(no more one-branch-per-cycle). Branch names come from your task, not cycle timestamps.

The mouse interaction work you did is excellent — well done on that.
"""

Franklin.chat(String.trim(chat_msg))
IO.puts("\nChat briefing sent!")
