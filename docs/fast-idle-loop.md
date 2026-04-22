# Fast Idle Loop Architecture

## Overview

Agents can return `:noop` from phase finalizers to signal "nothing happened this phase." The behaviour skips history writing, wiki persistence, and LLM summary generation for noop phases, and uses a 50ms scheduling delay instead of the normal 500ms.

This lets agents spin idle loops in ~200ms (vs 2+ seconds), making them responsive to signals like chat messages, tool approval events, and background task completions without generating pointless history entries.

## How It Works

### The Loop

```
perceive ──50ms──► plan ──50ms──► act ──50ms──► adapt ──50ms──► perceive
   │                │               │              │
   ▼                ▼               ▼              ▼
 :noop            :noop           :noop          :noop
 (no signals)     (no plans)      (no tasks)     (no results)

 Total idle cycle: ~200ms. No history written. No wiki writes. No LLM calls.
```

When something happens (chat message, background task completes, scheduled work):

```
perceive ──500ms──► plan ──500ms──► act ──500ms──► adapt ──500ms──► perceive
   │                  │               │               │
   ▼                  ▼               ▼               ▼
 {:ok, percepts}    {:ok, tasks}    {:ok, results}  {:ok, eval}
 (chat detected)    (tasks created)  (work done)     (retro written)

 History written. State persisted. Summary generated. cycle_count incremented.
```

### What Noop Skips

| Action | Normal phase | Noop phase |
|--------|-------------|------------|
| `append_to_history` | Yes | **Skipped** |
| `save_state` (wiki persist) | Yes | **Skipped** |
| `generate_phase_summary` (LLM) | Yes | **Skipped** |
| `increment_cycle_count` (adapt) | Yes | **Skipped** |
| Phase transition | Yes | Yes |
| In-memory state update | Yes | Yes (fields set to `[]`) |
| `schedule_work_loop` | 500ms | **50ms** |

### Perceive Special Case: Chat Upgrade

Perceive gets special treatment. After the finalizer returns `:noop`, the behaviour ALWAYS runs `inject_chat_percepts` and `inject_background_task_percepts`. If either injects data, the noop is upgraded to `{:ok, percepts, notes}` and the full normal path runs.

This ensures chat messages and background task results are never dropped, even if all perceive steps found nothing.

## Migrating an Agent

### Step 1: Identify Idle Returns

Find every phase finalizer that returns `{:ok, [], "..."}` or wraps empty/skipped results. These are candidates for `:noop`.

Typical patterns to replace:

```elixir
# BEFORE
def plan(_state) do
  ctx = step_context()
  if has_tasks?(ctx) do
    {:ok, tasks, "Plan: #{length(tasks)} tasks"}
  else
    {:ok, [], "No tasks planned — skipping act phase."}  # <-- this
  end
end

# AFTER
def plan(_state) do
  ctx = step_context()
  if has_tasks?(ctx) do
    {:ok, tasks, "Plan: #{length(tasks)} tasks"}
  else
    :noop
  end
end
```

### Step 2: Decide What Counts as "Idle"

For each phase, define what "nothing happened" means:

| Phase | Noop when... |
|-------|-------------|
| **perceive** | No user chat, no goal changes, no background task results, no new signals |
| **plan** | No tasks created (empty percepts → nothing to plan) |
| **act** | No tasks to execute, no background work to spawn |
| **adapt** | No results to review, no retro to write, no knowledge to extract |
| **calibrate** | Generally always does real work (runs every Nth cycle). Could noop if metrics are unchanged. |

**Important**: perceive should be conservative about noop. If in doubt, return `{:ok, ...}`. The behaviour handles perceive noop specially (chat upgrade), but the agent's own steps should catch signals like:
- User chat messages (via `:_unread_chat_for_step` process dict)
- Goal bootstrapping (first run)
- Notes that need attention
- Background tasks completing

### Step 3: Verify Step Execution is Fast

Noop optimizes the finalizer/persistence layer, not step execution. Steps still run. For fast idle loops, each step should return quickly when there's nothing to do:

```elixir
# Good: fast no-op step
def execute_step(:check_user_chat, :perceive, _context, _tidbit) do
  unread = Process.get(:_unread_chat_for_step, [])
  if unread == [] do
    {:ok, %{unread_count: 0, messages: []},
     [%{type: :info, file: "—", details: "No chat"}]}
  else
    # ... handle messages ...
  end
end
```

Avoid steps that make LLM calls or do I/O when there's nothing to process.

### Step 4: Test the Idle Loop

1. Activate the agent with no pending work
2. Watch logs for rapid phase transitions (`~50ms` apart)
3. Verify `agent.history` length stays stable (no new entries)
4. Send a chat message → verify perceive upgrades from noop, full cycle runs
5. Verify `cycle_count` only increments on real cycles

## Cycle Timing

The behaviour tracks loop timing automatically:
- `cycle_start_time` (monotonic ms) is set when perceive begins
- When adapt or calibrate transitions to perceive, elapsed time is calculated and broadcast:

```elixir
{:cycle_timing, %{elapsed_ms: 187, cycle_count: 42}}
```

This broadcasts on topic `{:agent_update, uuid}`. GUI components can subscribe to display loop health.

Idle cycles will show ~200ms. Real work cycles will show seconds to minutes depending on LLM call duration.

## Reference Implementation

See `~/memex/JediLuke/agents/commodore_finley.ex` — the first agent built with this architecture. All five finalizers (perceive, plan, act, adapt, calibrate) return `:noop` when idle.

## Default Behaviour

The default finalizers in `agent_behaviour.ex` return `{:ok, []}` — they will NOT noop. Existing agents are completely unaffected. Noop is opt-in per agent, per phase.

## Architecture Notes

- `:noop` is handled by `handle_phase_result(:noop, ...)` → `handle_noop_transition/3` in `agent_behaviour.ex`
- Noop updates the agent struct in GenServer memory but does not persist to wiki
- `should_auto_continue?` still controls whether the loop advances (respects pause state)
- `should_calibrate?` still fires on cycle boundaries — but only real cycles increment the count
- The 50ms delay is in `schedule_work_loop_fast/1` — change this if you want faster/slower idle
