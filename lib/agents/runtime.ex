defmodule Memelex.Agents.Runtime do
  @moduledoc """
  Transient execution state for agents. Never persisted to disk.

  This struct lives alongside the TidBit in the GenServer state:

      %{tidbit: %TidBit{data: %Agent{}}, runtime: %Runtime{}}

  Previously this state was scattered across the Erlang process dictionary.
  Moving it into proper GenServer state makes it visible to OTP tooling,
  ensures it's threaded through callbacks correctly, and eliminates stale
  state bugs.

  ## Task-only Process Dictionary Keys

  Four keys remain in the process dictionary for use ONLY inside spawned Tasks:
  - `:step_tidbit_state` — TidBit snapshot for task-callable functions
  - `:step_run_id` — run ID for logging
  - `:visual_capture_pid` — visual capture process handle
  - `:step_stream_callback` — LLM stream callback function

  These are seeded from Runtime values when spawning and written back via
  the writeback mechanism on task completion.

  Additional Task-context keys used by helper functions called from execute_step:
  - `:llm_probe_cache` — per-Task cached LLM probe result (60s TTL)
  - `:step_phase` — phase atom (read-only, seeded from pdict_snapshot)

  ## Bridge Keys (GenServer process dict)

  Two keys remain in the GenServer's process dictionary as bridges:
  - `:finalize_step_context` — set before calling phase callbacks so they can
    access step results via `step_context/0` without receiving state
  - `:_unread_chat_for_step` — set during perceive finalization so the
    check_user_chat step can read fresh unread messages
  """

  # Derive Jason encoder so this struct can be embedded in tidbits
  # (e.g. as `agent.runtime` on V03.Agent) and survive serialization to
  # SQLite. Skip fields that hold pids/fns/process-local references —
  # those can't be encoded and shouldn't survive a restart anyway.
  # See V03 spec §"Runtime struct cleanup" — eventually those fields
  # leave the struct entirely and live in the process dict.
  @derive {Jason.Encoder,
           except: [
             :step_running_task,        # pid
             :step_stream_callback,     # fn
             :step_tidbit_state,        # in-flight TidBit, re-derived per cycle
             :finalize_step_context,    # process-dict bridge
             :visual_capture_pid,       # pid
             :background_tasks,         # %{pid => ...}
             :llm_probe_cache,          # opaque cache
             :step_queue,               # may contain fn references
             :step_specs,               # may contain fn references
             :substep_queue,            # may contain fn references
             :substep_specs             # may contain fn references
           ]}

  defstruct [
    # ── Execution Control ──
    execution_status: :paused,   # :paused | :playing
    play_speed: nil,             # :slow | :fast | nil
    run_speed: :run,             # legacy speed field
    slow_run: false,             # true when walking/running (vs stopped)
    pause_after_phase: false,    # set by :next_phase to pause after completion
    brainstorm_queued: false,    # when true, schedule a brainstorm phase at next loop break

    # ── Cycle Tracking ──
    cycle_run_id: nil,           # shared across all phases in a cycle
    cycle_start_time: nil,       # monotonic time (ms) when perceive began, for loop timing

    # ── Step Execution ──
    step_queue: nil,             # ordered list of step IDs
    step_specs: nil,             # list of step spec maps
    step_index: nil,             # current position in step_queue
    step_context: %{},           # %{step_id => result} accumulated results
    step_findings: [],           # accumulated findings across steps
    step_summaries: %{},         # %{step_id => summary_string}
    step_timings: %{},           # %{step_id => elapsed_ms}
    step_phase: nil,             # phase atom for current step execution
    step_tidbit_state: nil,      # TidBit snapshot at step start
    step_run_id: nil,            # run ID for step logging
    step_running_task: nil,      # Task reference for currently executing step
    step_stream_callback: nil,   # LLM stream callback function
    step_stream_text: nil,       # accumulated stream text
    finalize_step_context: nil,  # step_context passed to phase finalizer

    # ── Substep Execution ──
    substep_parent_id: nil,      # parent step ID when in substep mode
    substep_queue: nil,          # ordered list of substep IDs
    substep_specs: nil,          # list of substep spec maps
    substep_index: nil,          # current position in substep_queue
    substep_context: nil,        # substep accumulated results
    substep_findings: nil,       # substep accumulated findings
    completed_substeps_info: %{},# %{parent_step_id => completed substeps}

    # ── Background Tasks ──
    background_tasks: %{},       # %{task_ref => task_info}

    # ── Failure Tracking ──
    consecutive_failures: %{},   # %{phase => count}
    phase_abort_reason: nil,     # reason for aborting current phase

    # ── External Process Handles ──
    visual_capture_pid: nil,     # PID of visual capture process

    # ── Rate Limiting / Retries ──
    rate_limits: %{},            # %{{step_id, attempt} => count}
    retries: %{},                # %{{step_id, attempt} => count}

    # ── Completed Background Tasks ──
    completed_background_tasks: [],  # list of completed background task info maps

    # ── Caching ──
    llm_probe_cache: nil         # cached LLM probe result
  ]
end
