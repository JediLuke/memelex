defmodule Memelex.Agents.BehaviourTest do
  use ExUnit.Case, async: false

  alias Memelex.Lib.Structs.MemexConcepts.V01.Agent

  # A minimal test agent that tracks what callbacks were called
  defmodule TestAgent do
    use Memelex.Agents.Behaviour
    require Logger

    # Store in process dictionary for test inspection
    def uuid, do: "test-agent-#{:erlang.unique_integer([:positive])}"
    def tag, do: "test_agent"

    def perceive(_state) do
      {:ok,
        [%{observed: "test_percept", at: DateTime.utc_now()}],
        "Test perceive: scanned environment, found 1 item"}
    end

    def plan(_state) do
      {:ok,
        [%{action: "test_action", priority: :high}],
        "Test plan: created 1 action based on percepts"}
    end

    def act(_state) do
      {:ok,
        [%{result: "test_result", success: true}],
        "Test act: executed action successfully"}
    end

    def adapt(_state) do
      {:ok,
        [%{learning: "test_learning", confidence: 0.95}],
        "Test adapt: recorded learnings, cycle complete"}
    end
  end

  describe "Agent FIVE loop" do
    setup do
      now = DateTime.utc_now()

      # Create a test agent tidbit
      agent_data = %Agent{
        name: "TestAgent",
        status: :inactive,
        loop_phase: :perceive,
        config: %{},
        percepts: [],
        plans: [],
        results: [],
        evaluation: [],
        history: []
      }

      # Wrap in a TidBit-like structure for the handlers
      tidbit = %Memelex.TidBit{
        uuid: "test-agent-uuid",
        title: "Agent: TestAgent",
        data: agent_data,
        created: now,
        creator: "test",
        modified: now,
        modifier: "test"
      }

      {:ok, tidbit: tidbit, agent_data: agent_data}
    end

    test "nudging through perceive phase records history", %{tidbit: tidbit} do
      # Simulate what happens in handle_cast(:nudge, ...) for perceive
      ag_state = tidbit.data

      {:ok, percepts, notes} = extract_result(TestAgent.perceive(tidbit))

      agent_state = %{ag_state | percepts: percepts, loop_phase: :plan}
        |> append_to_history(:perceive, input: ag_state.evaluation, output: percepts, notes: notes)

      assert agent_state.loop_phase == :plan
      assert length(agent_state.percepts) == 1
      assert length(agent_state.history) == 1

      [entry] = agent_state.history
      assert entry["phase"] == "perceive"
      assert entry["notes"] == "Test perceive: scanned environment, found 1 item"
      assert entry["output"] =~ "observed"
    end

    test "full FIVE cycle accumulates history", %{tidbit: tidbit} do
      # Walk through all 4 phases manually
      state = tidbit.data

      # Phase 1: Perceive
      {:ok, percepts, notes1} = extract_result(TestAgent.perceive(tidbit))
      state = %{state | percepts: percepts, loop_phase: :plan}
        |> append_to_history(:perceive, input: state.evaluation, output: percepts, notes: notes1)

      assert state.loop_phase == :plan

      # Phase 2: Plan
      {:ok, plans, notes2} = extract_result(TestAgent.plan(tidbit))
      state = %{state | plans: plans, loop_phase: :act}
        |> append_to_history(:plan, input: state.percepts, output: plans, notes: notes2)

      assert state.loop_phase == :act

      # Phase 3: Act
      {:ok, results, notes3} = extract_result(TestAgent.act(tidbit))
      state = %{state | results: results, loop_phase: :adapt}
        |> append_to_history(:act, input: state.plans, output: results, notes: notes3)

      assert state.loop_phase == :adapt

      # Phase 4: Adapt
      {:ok, evaluation, notes4} = extract_result(TestAgent.adapt(tidbit))
      state = %{state | evaluation: evaluation, loop_phase: :perceive}
        |> append_to_history(:adapt, input: state.results, output: evaluation, notes: notes4)

      # Back to perceive, ready for next cycle
      assert state.loop_phase == :perceive

      # Should have 4 history entries (newest first)
      assert length(state.history) == 4

      phases = Enum.map(state.history, & &1["phase"])
      # History is prepended, so newest (adapt) is first
      assert phases == ["adapt", "act", "plan", "perceive"]

      # Each entry should have notes
      Enum.each(state.history, fn entry ->
        assert entry["notes"] != ""
        assert entry["timestamp"] != ""
        assert entry["input"] != nil
        assert entry["output"] != nil
      end)
    end

    test "history is capped at 50 entries", %{tidbit: tidbit} do
      state = tidbit.data

      # Add 60 entries
      state = Enum.reduce(1..60, state, fn i, acc ->
        append_to_history(acc, :perceive, input: [], output: [%{i: i}], notes: "entry #{i}")
      end)

      assert length(state.history) == 50
      # Most recent should be entry 60
      assert hd(state.history)["notes"] == "entry 60"
    end

    test "callbacks can return 2-tuple (backward compat) or 3-tuple" do
      # 2-tuple (no notes)
      {:ok, data, notes} = extract_result({:ok, [1, 2, 3]})
      assert data == [1, 2, 3]
      assert notes == nil

      # 3-tuple (with notes)
      {:ok, data2, notes2} = extract_result({:ok, [4, 5], "some notes"})
      assert data2 == [4, 5]
      assert notes2 == "some notes"

      # Error passthrough
      {:error, reason} = extract_result({:error, "something failed"})
      assert reason == "something failed"
    end
  end

  # Helper to access private functions for testing
  # These mirror the functions in agent_behaviour.ex
  defp extract_result({:ok, data, notes}) when is_binary(notes), do: {:ok, data, notes}
  defp extract_result({:ok, data}), do: {:ok, data, nil}
  defp extract_result({:error, _} = err), do: err

  defp append_to_history(%Agent{history: history} = agent, phase, opts) do
    entry = %{
      "phase" => to_string(phase),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "input" => inspect(opts[:input], limit: 50),
      "output" => inspect(opts[:output], limit: 50),
      "notes" => opts[:notes] || ""
    }
    new_history = [entry | (history || [])] |> Enum.take(50)
    %{agent | history: new_history}
  end
end
