defmodule Memelex.Lib.Structs.MemexConcepts.V02.Project do
  @moduledoc """
  A project is an organized effort towards concrete deliverables. V02.

  Informed by Shape Up (budget), Linear (health, lifecycle status),
  and Agile DoD (done_when, not_doing).

  ## Key fields

  - `budget`: compute budget in cycles — how much this project is WORTH
  - `done_when`: checkable exit criteria (not fuzzy goals)
  - `not_doing`: explicit scope exclusions (anti-scope-creep)
  - `health`: separate from status — a project can be :active and :off_track simultaneously
  - `decisions`: append-only context log for cross-cycle continuity
  - `tasks`: list of task TidBit UUIDs (references, not data)
  """

  @derive Jason.Encoder

  defstruct name: nil,
            description: nil,
            status: :backlog,
            health: :on_track,
            priority: :normal,
            budget: nil,
            lead: nil,
            done_when: [],
            not_doing: [],
            decisions: [],
            tasks: [],
            cycles_consumed: 0,
            created_at: nil,
            updated_at: nil

  @type status :: :backlog | :planned | :active | :paused | :completed | :canceled
  @type health :: :on_track | :at_risk | :off_track
  @type priority :: :urgent | :high | :normal | :low

  @type t :: %__MODULE__{
          name: String.t() | nil,
          description: String.t() | nil,
          status: status(),
          health: health(),
          priority: priority(),
          budget: pos_integer() | nil,
          lead: String.t() | nil,
          done_when: [String.t()],
          not_doing: [String.t()],
          decisions: [%{timestamp: String.t(), entry: String.t()}],
          tasks: [String.t()],
          cycles_consumed: non_neg_integer(),
          created_at: String.t() | nil,
          updated_at: String.t() | nil
        }

  def new(%{"name" => name} = params) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    %__MODULE__{
      name: name,
      description: params["description"],
      status: parse_atom(params["status"], :backlog),
      health: parse_atom(params["health"], :on_track),
      priority: parse_atom(params["priority"], :normal),
      budget: params["budget"],
      lead: params["lead"],
      done_when: params["done_when"] || [],
      not_doing: params["not_doing"] || [],
      decisions: params["decisions"] || [],
      tasks: params["tasks"] || [],
      cycles_consumed: params["cycles_consumed"] || 0,
      created_at: params["created_at"] || now,
      updated_at: params["updated_at"] || now
    }
  end

  defp parse_atom(nil, default), do: default
  defp parse_atom(val, _default) when is_atom(val), do: val
  defp parse_atom(val, default) when is_binary(val) do
    try do
      String.to_existing_atom(val)
    rescue
      _ -> default
    end
  end
end
