defmodule Memelex.Lib.Structs.MemexConcepts.V01.Agent.Drive do
  @moduledoc """
  Drive — the scheduling contract for an agent.

  Answers, once and for all, the question: *"should this agent run again,
  and if so when?"*

  Required at agent construction. An agent without a Drive has undefined
  re-run behaviour; that's the bug Drive exists to make impossible.

  ## Why a flat shape (for V1)

  Several orthogonal concerns live in here — cadence, operator checkpoints,
  resource budgets, permanent termination — but for the first cut they are
  flat fields, named explicitly, on one struct. Nest into sub-structs (e.g.
  a `%Cadence{}`) when patterns crystallize and the flat shape starts to hurt.

  ## Versioning

  Module path is versioned (this file is `V01.Agent.Drive`). The internal
  `:version` field is for non-breaking shape evolution within V01 — bump it
  when adding fields so the legacy shim and migrations can branch on it.

  ## How `next_action/2` decides

  Decisions are checked in priority order:

    1. **Termination** — is this agent *done*? → `{:done, reason}`
    2. **Budget** — has a resource cap been hit? → `{:pause, reason}` or `{:done, reason}`
       depending on `:on_budget_exceeded`
    3. **Checkpoint** — is this a gated moment for operator attention? → `{:pause, reason}`
    4. **Cadence** — otherwise schedule the next cycle → `{:run_again_in_ms, ms}`

  Operator manual control (pause/play/step) overrides everything; Drive is
  consulted only when the agent is otherwise free to continue.
  """

  @type t :: %__MODULE__{
          version: pos_integer(),
          mission: String.t(),

          # Cycle cadence
          cycle_cooldown_ms: non_neg_integer() | nil,

          # Operator checkpoints
          pause_after_calibrate: boolean(),
          pause_every_n_cycles: pos_integer() | nil,

          # Budget caps
          max_cycles: pos_integer() | nil,
          max_tokens: pos_integer() | nil,
          max_wall_clock_ms: pos_integer() | nil,
          on_budget_exceeded: :pause | :terminate,

          # Permanent done-ness
          done_when: :never | {:after_cycles, pos_integer()} | {:criterion, String.t()},
          on_done: :deactivate | :archive
        }

  @derive Jason.Encoder
  defstruct version: 1,
            mission: "unset",

            # Cycle cadence
            cycle_cooldown_ms: 60_000,

            # Operator checkpoints
            pause_after_calibrate: true,
            pause_every_n_cycles: nil,

            # Budget caps
            max_cycles: nil,
            max_tokens: nil,
            max_wall_clock_ms: nil,
            on_budget_exceeded: :pause,

            # Permanent done-ness
            done_when: :never,
            on_done: :deactivate

  @doc """
  Fleet default Drive — matches current production doctrine.

  Continuous cycling at 1 minute, auto-pause after every Calibrate (matching
  the fleet-wide doctrine in `agent_behaviour.ex`), no budget caps, never
  terminates. Mission is `"unset"` — agents constructed without an explicit
  Drive get this default but should override `:mission` immediately.
  """
  def default, do: %__MODULE__{}

  @doc """
  Reconstruct a `%Drive{}` struct from its serialized map form.

  Drive lives in agent config as a plain map (so it survives JSON round-trip
  through SQLite without protocol-consolidation games). Code that wants to
  call `next_action/2` must lift the map back into a struct via this helper.

  Accepts string-keyed (post-JSON) or atom-keyed maps.
  """
  def from_map(%__MODULE__{} = d), do: d
  def from_map(map) when is_map(map) do
    fields =
      map
      |> Enum.map(fn
        {k, v} when is_binary(k) -> {String.to_atom(k), normalize_value(k, v)}
        {k, v} when is_atom(k) -> {k, normalize_value(Atom.to_string(k), v)}
      end)
      |> Map.new()

    struct(__MODULE__, fields)
  end

  # JSON round-trip turns atoms into strings. Coerce known atom-valued fields
  # back to atoms here so pattern-matching in next_action/2 works.
  defp normalize_value("done_when", "never"), do: :never
  defp normalize_value("on_done", v) when is_binary(v), do: String.to_atom(v)
  defp normalize_value("on_budget_exceeded", v) when is_binary(v), do: String.to_atom(v)
  defp normalize_value(_k, v), do: v

  @doc """
  Reconstruct a Drive from a legacy agent's config map.

  Existing agents pre-Drive store these settings as scattered config keys.
  This shim lets `next_action/2` work on them without forcing a migration.
  Reads:

    * `"cycle_cooldown_ms"` → `:cycle_cooldown_ms`
    * Fleet `auto_pause_after_calibrate` doctrine → `:pause_after_calibrate = true`

  Everything else uses defaults.
  """
  def from_legacy_config(config) when is_map(config) do
    %__MODULE__{
      mission: "(legacy — drive reconstructed from config)",
      cycle_cooldown_ms: config["cycle_cooldown_ms"] || 60_000,
      pause_after_calibrate: true
    }
  end

  def from_legacy_config(_), do: default()

  @doc """
  Decide what the agent should do next.

  `state` is a map of runtime counters the caller knows — at minimum
  `:cycle_count`, optionally `:tokens_used`, `:elapsed_ms`,
  `:last_completed_phase`. Missing keys are treated as 0 / nil.

  Returns one of:

    * `{:run_again_in_ms, ms}` — schedule next cycle after `ms` ms.
    * `{:pause, reason}` — stop, await operator. `reason` is a short atom or string.
    * `{:done, reason}` — terminate permanently; caller should deactivate / archive.
  """
  def next_action(%__MODULE__{} = drive, state) when is_map(state) do
    cond do
      done_reason = termination_hit(drive, state) ->
        {:done, done_reason}

      budget_reason = budget_hit(drive, state) ->
        case drive.on_budget_exceeded do
          :terminate -> {:done, budget_reason}
          _ -> {:pause, budget_reason}
        end

      checkpoint_reason = checkpoint_hit(drive, state) ->
        {:pause, checkpoint_reason}

      true ->
        {:run_again_in_ms, drive.cycle_cooldown_ms || 0}
    end
  end

  # ── Decision helpers ─────────────────────────────────────────────

  defp termination_hit(%__MODULE__{done_when: :never}, _state), do: nil

  defp termination_hit(%__MODULE__{done_when: {:after_cycles, n}}, %{cycle_count: c})
       when is_integer(c) and c >= n,
       do: :max_cycles_reached

  defp termination_hit(%__MODULE__{done_when: {:criterion, _text}}, _state) do
    # Criterion-based termination is caller-evaluated (it requires reading
    # arbitrary external state). Drive only flags that one exists; the
    # behaviour layer / agent-specific code decides if it has been met.
    nil
  end

  defp termination_hit(_drive, _state), do: nil

  defp budget_hit(%__MODULE__{max_cycles: cap}, %{cycle_count: c})
       when is_integer(cap) and is_integer(c) and c >= cap,
       do: :budget_max_cycles

  defp budget_hit(%__MODULE__{max_tokens: cap}, %{tokens_used: t})
       when is_integer(cap) and is_integer(t) and t >= cap,
       do: :budget_max_tokens

  defp budget_hit(%__MODULE__{max_wall_clock_ms: cap}, %{elapsed_ms: e})
       when is_integer(cap) and is_integer(e) and e >= cap,
       do: :budget_max_wall_clock

  defp budget_hit(_drive, _state), do: nil

  defp checkpoint_hit(%__MODULE__{pause_after_calibrate: true}, %{last_completed_phase: :calibrate}),
    do: :checkpoint_after_calibrate

  defp checkpoint_hit(%__MODULE__{pause_every_n_cycles: n}, %{cycle_count: c})
       when is_integer(n) and is_integer(c) and n > 0 and rem(c, n) == 0 and c > 0,
       do: :checkpoint_every_n_cycles

  defp checkpoint_hit(_drive, _state), do: nil
end
