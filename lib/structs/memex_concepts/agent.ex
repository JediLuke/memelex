defmodule Memelex.Lib.Structs.MemexConcepts.V01.Agent do
  @moduledoc """
  Represents an Agent within the Memex framework.

  An Agent is an autonomous entity that can process, organize, or retrieve information
  within the Memex system. It might interact with low-level memory structures (LLMs)
  or other Agents, and can be tasked with various operations.

  ## Fields

  - `name`: A human-readable name or title for the Agent.
  - `status`: Indicates the current status of the Agent (e.g., active, dormant, error).
  - `last_activity`: Timestamp of the last activity performed by the Agent.
  - `config`: Configuration or settings specific to this Agent's operation.
  - `state`: The current state of the Agent.
  """

  @type status :: :active | :inactive

  @type execution_status :: :paused | :running | :waiting

  @type run_policy_value :: :auto | :await_approval

  # need to be able to captyure agents which are GenServers, and those which are powered by LLMs,
  # and for those types what the prompt is etc...

  @type loop_phase :: :perceive | :plan | :act | :adapt | :calibrate

  @type t :: %__MODULE__{
          name: String.t(),
          status: status(),
          run_policy: %{perceive: run_policy_value(), plan: run_policy_value(), act: run_policy_value(), adapt: run_policy_value(), calibrate: run_policy_value()},
          config: map(),
          loop_phase: loop_phase(),
          percepts: [],
          plans: [],
          results: [],
          evaluation: [],
          history: list(map()),
          chat_history: list(map()),
          chat_read_index: non_neg_integer(),
          plan_state: map(),
          notes: list(map()),
          goals: list(map()),
          work_collection_uuid: String.t() | nil,
          awaiting_user_reply: boolean(),
          pending_question: String.t() | nil,
          sit_rep: String.t(),
          sit_rep_updated_at: String.t() | nil
        }

  @derive Jason.Encoder
  use StructAccess
  require Logger

  @default_run_policy %{perceive: :await_approval, plan: :await_approval, act: :await_approval, adapt: :await_approval, calibrate: :auto}
  @all_auto_policy %{perceive: :auto, plan: :auto, act: :auto, adapt: :auto, calibrate: :auto}

  @plan_tier_template %{"path" => nil, "cycle" => nil, "updated_at" => nil}

  def default_run_policy, do: @default_run_policy
  def all_auto_policy, do: @all_auto_policy

  @doc "Generate a properly shaped plan_state with all tier keys present."
  def gen_plan_state do
    %{
      "executive" => @plan_tier_template,
      "strategic" => @plan_tier_template,
      "tactical"  => @plan_tier_template
    }
  end

  @doc "Ensure a plan_state map has all required tier keys with proper shape."
  def normalize_plan_state(nil), do: gen_plan_state()
  def normalize_plan_state(ps) when is_map(ps) do
    gen_plan_state()
    |> Map.merge(ps, fn _tier, default, existing ->
      if is_map(existing), do: Map.merge(default, existing), else: default
    end)
  end

  defstruct [
    :name,
    :status,
    :config,
    :loop_phase,
    :percepts,
    :plans,
    :results,
    :evaluation,
    run_policy: %{perceive: :await_approval, plan: :await_approval, act: :await_approval, adapt: :await_approval, calibrate: :auto},
    history: [],
    chat_history: [],
    chat_read_index: 0,
    plan_state: %{"executive" => %{"path" => nil, "cycle" => nil, "updated_at" => nil},
                   "strategic" => %{"path" => nil, "cycle" => nil, "updated_at" => nil},
                   "tactical"  => %{"path" => nil, "cycle" => nil, "updated_at" => nil}},
    notes: [],
    goals: [],
    work_collection_uuid: nil,
    awaiting_user_reply: false,
    pending_question: nil,
    sit_rep: "",
    sit_rep_updated_at: nil
  ]

  # NOTE this has to go *after* we've defined the struct
  use Memelex.Utils.JsonEncodable

  def new(%{"name" => name} = args) when is_binary(name) do
    {status, default_policy} = case args["status"] do
      nil -> {:inactive, @default_run_policy}
      "inactive" -> {:inactive, @default_run_policy}
      "stopped" -> {:active, @default_run_policy}
      "running" -> {:active, @all_auto_policy}
      "error" -> {:inactive, @default_run_policy}
      # Legacy mappings
      "active" -> {:active, @default_run_policy}
      "paused" -> {:active, @default_run_policy}
      "manual" -> {:active, @default_run_policy}
    end

    run_policy = case args["run_policy"] do
      %{} = rp -> parse_run_policy(rp)
      _ -> default_policy
    end

    loop_phase = case args["loop_phase"] do
      nil -> :perceive
      "perceive" -> :perceive
      "plan" -> :plan
      "act" -> :act
      "adapt" -> :adapt
      "calibrate" -> :calibrate
    end

    %__MODULE__{
      name: name,
      status: status,
      run_policy: run_policy,
      loop_phase: loop_phase,
      config: agent_config(args),
      percepts: args["percepts"] || [],
      plans: args["plans"] || [],
      results: args["results"] || [],
      evaluation: args["evaluation"] || [],
      history: args["history"] || [],
      chat_history: args["chat_history"] || [],
      chat_read_index: args["chat_read_index"] || 0,
      plan_state: normalize_plan_state(args["plan_state"]),
      notes: args["notes"] || [],
      goals: args["goals"] || [],
      work_collection_uuid: args["work_collection_uuid"],
    }
  end

  defp parse_run_policy(map) when is_map(map) do
    %{
      perceive: parse_policy_value(map["perceive"] || map[:perceive]),
      plan: parse_policy_value(map["plan"] || map[:plan]),
      act: parse_policy_value(map["act"] || map[:act]),
      adapt: parse_policy_value(map["adapt"] || map[:adapt]),
      calibrate: parse_policy_value(map["calibrate"] || map[:calibrate] || :auto)
    }
  end

  defp parse_policy_value(:auto), do: :auto
  defp parse_policy_value("auto"), do: :auto
  defp parse_policy_value(:await_approval), do: :await_approval
  defp parse_policy_value("await_approval"), do: :await_approval
  defp parse_policy_value(_), do: :await_approval

  defp agent_config(args) do
    case Map.get(args, "config") do
      nil ->
        %{}

      %{"mfa" => {mod, fun, args}} = config_with_mfa when is_atom(mod) and is_atom(fun) ->
        Map.put(config_with_mfa, "mfa", {mod, fun, args})

      %{"mfa" => [mod, fun, args]} = config_with_mfa ->
        # override the `mfa` list-of-strings with a normal MFA tuple

        Map.put(
          config_with_mfa,
          "mfa",
          # should be able to use `to_existing_atom` because Agent structs should have been loaded by now...
          # {String.to_existing_atom(mod), String.to_existing_atom(fun), args}
          {String.to_atom(mod), String.to_atom(fun), args}
        )

      config_without_mfa when is_map(config_without_mfa) ->
        config_without_mfa
    end
  end

  # defp to_camel_case(string) do
  #   string
  #   |> String.split(~r/[^a-zA-Z0-9]+/)
  #   |> Enum.map(&String.capitalize(&1))
  #   |> Enum.join("")
  # end
end
