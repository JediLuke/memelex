# Reset Ephemelex — clear history, clean config, preserve goals, restart from perceive
# Run from IEx: Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/reset_ephemelex.exs")

alias Memelex.My.Agents.Ephemelex

IO.puts("=== Ephemelex Surgical Reset ===\n")

# 1. Read current state
tidbit = Ephemelex.tidbit()
ag = tidbit.data
IO.puts("Current state: phase=#{ag.loop_phase}, history=#{length(ag.history)} entries, cycle=#{ag.config["cycle_count"]}")

# 2. Clean config — remove stale dead_letter_tasks and iced_tasks, keep everything else
config = ag.config
  |> Map.delete("dead_letter_tasks")
  |> Map.delete("iced_tasks")
IO.puts("Cleaned config: removed #{length(ag.config["dead_letter_tasks"] || [])} dead-letter, #{length(ag.config["iced_tasks"] || [])} iced tasks")

# 3. Preserve ALL existing goals, but update the short-term agent_huddle one
# to reflect the current architectural priorities
now = DateTime.utc_now() |> DateTime.to_iso8601()

updated_goals = Enum.map(ag.goals, fn goal ->
  text = goal["text"] || ""
  cond do
    String.contains?(text, "agent_huddle") and goal["horizon"] == "short" ->
      %{goal |
        "text" => "PRIORITY: Fix Agent Huddle UI to be fully responsive and robust. " <>
          "Architectural approach: (1) Verify Scenic input routing — this fork uses {:cont, scene} " <>
          "2-tuple for event propagation, NOT {:cont, input, scene}. " <>
          "(2) Audit all button handlers for double-delivery (refresh_agent during hover causes re-entry). " <>
          "(3) Verify every interactive element: toolbar buttons (Walk/Run/Sprint, Activate/Deactivate, " <>
          "Start Over, Skip Phase, Reload), all 7 tab clicks, pipeline node expand/collapse, " <>
          "step Go/Skip, chat send. " <>
          "(4) Profile render performance — validate timeline render cache. " <>
          "Success: every element responds on first click, no crashes, no dropped events.",
        "updated_at" => now
      }
    true -> goal
  end
end)

# Add new goal: test-driven development with spex + metrics
updated_goals = updated_goals ++ [
  %{
    "text" => "Use spex tests to drive development and the Scenic event loop. " <>
      "Write spex specs that exercise input handling, button clicks, tab switching, " <>
      "and pipeline interactions programmatically. Use PerfMonitor metrics " <>
      "(render time, handler time, FPS) to measure improvements and catch regressions. " <>
      "Every UI fix should have a corresponding spex test that proves it works, " <>
      "and metrics that confirm it doesn't degrade performance.",
    "horizon" => "short", "status" => "active", "added_cycle" => config["cycle_count"], "updated_at" => now
  }
]

IO.puts("Goals preserved: #{length(updated_goals)} (#{Enum.count(updated_goals, &(&1["status"] == "active"))} active)")
for g <- updated_goals do
  horizon = String.pad_trailing(g["horizon"] || "?", 6)
  text = String.slice(g["text"] || "", 0, 80)
  IO.puts("  [#{horizon}] #{text}...")
end

# 4. Build plan_state inline (avoid module name issues)
plan_state = %{
  "executive" => %{"path" => nil, "cycle" => nil, "updated_at" => nil},
  "strategic" => %{"path" => nil, "cycle" => nil, "updated_at" => nil},
  "tactical" => %{"path" => nil, "cycle" => nil, "updated_at" => nil}
}

# 5. Build new agent state — preserve goals, notes, config, run_policy
new_agent = %{ag |
  loop_phase: :perceive,
  percepts: [],
  plans: [],
  results: [],
  evaluation: [],
  history: [],
  chat_history: [],
  chat_read_index: 0,
  plan_state: plan_state,
  config: config,
  goals: updated_goals
}

# 6. Save
{:ok, _new_tidbit} = Memelex.My.Wiki.update(tidbit, %{data: new_agent})

IO.puts("\n=== Reset Complete ===")
IO.puts("Phase: perceive (ready to start)")
IO.puts("History: cleared (was #{length(ag.history)} entries)")
IO.puts("Goals: #{length(updated_goals)} preserved")
IO.puts("Config: cleaned, cycle_count=#{config["cycle_count"]}")
IO.puts("\nActivate ephemelex and nudge to begin.")
