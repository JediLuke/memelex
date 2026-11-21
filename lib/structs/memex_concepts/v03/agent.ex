defmodule Memelex.Lib.Structs.MemexConcepts.V03.Agent do
  @moduledoc """
  V03 Agent struct — the prune of V01.

  Spec: `merlinex/docs/v02_agent_struct_spec.md` (despite the filename, the
  module version we adopted is V03 — incremental rollout).

  V03 is being rolled out **per-agent**, not as a global migration. Currently
  used only by Moneypenny. Other agents continue to use V01.Agent.

  Why V03 — V01 accumulated 19 fields, several PPAA-specific, several
  feature-cruft, several conceptually duplicated. V03 is 11 fields, each
  earning its place. No more PPAA-hardcoded keys (loop_phase moved to the
  embedded Runtime struct). No more split state because features creeped
  (chat consolidated, sit_rep consolidated). The struct now reads as
  *what an agent is*, not *what every past feature needed state for*.

  ## Field overview

  - **Identity** — `name`, `status`, `config`
  - **Direction** — `goals`
  - **Working data** (output of phases, cleared/refreshed per cycle) —
    `percepts`, `plans`, `results`, `reflections` (was `:evaluation`)
  - **Persistent agent memory** — `history`, `working_memory` (typed
    entry list, replaces V01's `:notes`), `sit_rep` (now a map),
    `runtime` (persisted view of `%Memelex.Agents.Runtime{}`)
  - **Operator interaction** — `chat` (consolidates `chat_history` +
    `chat_read_index`)
  - **Behavior config** — `run_policy`

  ## Dropped from V01

  `work_collection_uuid`, `awaiting_user_reply`, `pending_question`,
  `loop_phase` (folded into `runtime`), `plan_state` (folded into `plans`).

  See spec for migration mapping V01 → V03 and standard `working_memory`
  kinds.
  """

  alias Memelex.Lib.Structs.MemexConcepts.V01.Agent, as: V01Agent

  @type status :: :active | :inactive
  @type run_policy_value :: :auto | :await_approval

  @type t :: %__MODULE__{
          name: String.t(),
          status: status(),
          config: map(),
          goals: list(map()),
          percepts: any(),
          plans: any(),
          results: any(),
          reflections: any(),
          history: list(map()),
          runtime: Memelex.Agents.Runtime.t(),
          chat: %{history: list(map()), read_index: non_neg_integer()},
          run_policy: %{
            perceive: run_policy_value(),
            plan: run_policy_value(),
            act: run_policy_value(),
            adapt: run_policy_value(),
            calibrate: run_policy_value()
          }
        }

  @derive Jason.Encoder
  use StructAccess

  @default_run_policy %{
    perceive: :await_approval,
    plan: :await_approval,
    act: :await_approval,
    adapt: :await_approval,
    calibrate: :auto
  }

  defstruct [
    # Identity
    :name,
    :status,
    :config,

    # Direction (long-horizon)
    goals: [],

    # Working data (output of phases — cleared/refreshed per cycle)
    percepts: nil,
    plans: nil,
    results: nil,
    reflections: nil,

    # Persistent agent memory
    history: [],
    runtime: %Memelex.Agents.Runtime{},

    # Operator interaction
    chat: %{history: [], read_index: 0},

    # Behavior config
    run_policy: @default_run_policy
  ]
  # NOTE: the agent's "working memory" / "sit_rep" / "notes" all live in a
  # dedicated tidbit, NOT on this struct. Find it by tag:
  # `Memelex.My.Wiki.find_all(tagged: "<agent_tag>_notebook")`. The notebook
  # tidbit's body is markdown the agent maintains; convention is to lead
  # with a `## Sit Rep` section that the GUI surfaces as the agent's anchor.
  # Created lazily by `curate_working_memory()` on first run.

  @doc """
  Convert a V01.Agent struct into a V03.Agent.

  Used as a one-shot migration when an agent's tidbit gets upgraded to V03.
  Defensive against missing fields — V01 agents in the wild may have any
  combination of nils.

  Mapping (per spec §"Migration mapping V01 → V02"):

    name, status, config, percepts, plans, results, history, goals,
    run_policy → unchanged
    evaluation → reflections
    notes → working_memory (each note becomes a `:note` kind entry)
    chat_history + chat_read_index → chat: %{history, read_index}
    sit_rep + sit_rep_updated_at → sit_rep: %{text, updated_at}
    loop_phase → runtime.step_phase (on a fresh Runtime)
    plan_state → folded into plans (preserves the data — no information loss)
    work_collection_uuid, awaiting_user_reply, pending_question → DROPPED
  """
  # Idempotent — if already V03, return unchanged. Lets the operator re-run
  # the migration safely (no-op the second time).
  def from_v01(%__MODULE__{} = already_v03), do: already_v03

  def from_v01(%V01Agent{} = v01) do
    %__MODULE__{
      name: v01.name,
      status: v01.status,
      config: v01.config,
      goals: v01.goals || [],
      percepts: v01.percepts,
      plans: fold_plan_state(v01.plans, v01.plan_state),
      results: v01.results,
      reflections: v01.evaluation,
      history: v01.history || [],
      runtime: %Memelex.Agents.Runtime{step_phase: v01.loop_phase},
      chat: %{history: v01.chat_history || [], read_index: v01.chat_read_index || 0},
      run_policy: v01.run_policy || @default_run_policy
    }
    # Note: V01 :notes, :sit_rep, :sit_rep_updated_at are intentionally
    # dropped. Their content (if any was important) lives only in V01
    # tidbit history. New V03 agents start with no notebook; the first
    # call to curate_working_memory creates one.
  end

  # plan_state held per-tier file paths (executive/strategic/tactical). plans
  # held the current cycle's plan output. V03 collapses both into one field;
  # if either has data, preserve it under a typed map shape.
  defp fold_plan_state(nil, nil), do: nil
  defp fold_plan_state(nil, plan_state), do: %{plan_state: plan_state}
  defp fold_plan_state(plans, nil), do: plans
  defp fold_plan_state(plans, plan_state) when is_list(plans),
    do: %{cycle_plans: plans, plan_state: plan_state}
  defp fold_plan_state(plans, plan_state),
    do: %{cycle_plans: plans, plan_state: plan_state}

  # ── Notebook discovery (tag-based, not struct-stored) ──
  #
  # The agent's "working memory" / "notes" / "sit_rep" all live in a single
  # tidbit tagged `<agent_tag>_notebook`. Multiple matches → most-recently
  # modified wins. None → caller creates the first one.

  @doc """
  Find the agent's notebook tidbit by tag. Returns the most-recently-modified
  match, or nil if none exists.
  """
  def find_notebook(agent_tag) when is_binary(agent_tag) do
    case Memelex.My.Wiki.find_all(tagged: "#{agent_tag}_notebook") do
      [] -> nil
      list when is_list(list) ->
        list
        |> Enum.sort_by(fn t -> t.modified || t.created end, :desc)
        |> List.first()
    end
  end

  @doc """
  Extract the `## Sit Rep` section from a notebook tidbit's body. Returns
  the section's text content (excluding the header), or empty string.

  Convention: agents maintain a `## Sit Rep` heading near the top of their
  notebook. The GUI surfaces this as the agent's anchor without the operator
  needing to read the full notebook.

  If no `## Sit Rep` heading exists, falls back to the first paragraph of
  the body (after any title heading).
  """
  def extract_sit_rep_from_notebook(%Memelex.TidBit{data: data}) when is_binary(data),
    do: extract_sit_rep_from_markdown(data)
  def extract_sit_rep_from_notebook(_), do: ""

  defp extract_sit_rep_from_markdown(md) do
    # Look for `## Sit Rep` (case-insensitive, allow variations like Sitrep).
    case Regex.run(~r/^##\s+sit[\s_]?rep\s*\n([\s\S]+?)(?=\n##\s|\z)/im, md) do
      [_, section] -> String.trim(section)
      nil -> first_prose_paragraph(md)
    end
  end

  # Find the first non-empty prose paragraph after any leading H1/H2.
  defp first_prose_paragraph(md) do
    md
    |> String.split("\n\n", trim: true)
    |> Enum.find("", fn block ->
      trimmed = String.trim(block)
      trimmed != "" and not String.starts_with?(trimmed, "#")
    end)
    |> String.trim()
  end
end
