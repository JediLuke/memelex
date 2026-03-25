defmodule Memelex.Agents.Behaviour do
  @moduledoc """
  Agent Behaviour Module.

  Agents implementing this behaviour must go through the following activation workflow:
    1. Perceive:    Scan project state and update beliefs.
    2. Deliberate:  Identify tasks and prioritize work.
    3. Plan:        Break down tasks into actionable steps.
    4. Execute:     Perform work atomically and safely.
    5. Adapt:       Log results and adjust plans accordingly. For reflection & self-improvement.
  """
  alias Memelex.Lib.Structs.MemexConcepts.V01.Agent

  @callback perceive(state :: map()) :: {:ok, map()} | {:error, term()} | {:background, function(), term()}
  # @callback deliberate(state :: map()) :: {:ok, list()} | {:error, term()}
  @callback plan(state :: map()) :: {:ok, list()} | {:error, term()} | {:background, function(), term()}
  @callback act(state :: map()) :: {:ok, map()} | {:error, term()} | {:background, function(), term()}
  @callback adapt(state :: map()) :: {:ok, map()} | {:error, term()} | {:background, function(), term()}
  @callback calibrate(state :: map()) :: {:ok, map()} | {:error, term()} | {:background, function(), term()}
  @callback describe_phase(phase :: atom()) :: [%{id: atom(), label: String.t()}]

  @callback execute_step(step_id :: atom(), phase :: atom(), context :: map()) ::
    {:ok, result :: term()} | {:ok, result :: term(), findings :: list()} | {:error, term()} | {:fatal_error, term()} | :expand_substeps | {:expand_substeps, list()}

  @callback curate_context(step_id :: atom(), phase :: atom(), context :: map()) :: map()

  @callback handle_chat(message :: String.t(), state :: map()) ::
    {:reply, String.t(), map()} | {:background, function(), map()} | {:noreply, map()}

  # https://github.com/TypedLambda/eresye
  # https://github.com/gleber/exat

  @callback uuid() :: String.t()
  @callback tag() :: String.t()
  # TODO consistent agent state?? Agent Superstructs!?!?
  # @callback run_boot_sequence() :: map()
  # @callback do_work(map()) :: {:ok, map()}

  defmacro __using__(_opts) do
    quote location: :keep do
      use GenServer
      alias Memelex.Lib.Structs.MemexConcepts.V01.Agent
      alias Memelex.Utils.LLMs
      alias Memelex.Agents.PromptLib
      require Logger
      @behaviour Memelex.Agents.Behaviour

      def start_link(_opts) do
        # NOTE: agent process registration happens here
        GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
      end

      def init(_args) do
        Logger.debug("#{__MODULE__} booting up...")
        # Tag this process so all Logger calls carry agent identity.
        # Allows custom Logger handlers to route/filter agent logs.
        Logger.metadata(agent_uuid: uuid(), agent_name: tag())
        {:ok, %{}, {:continue, :boot_sequence}}
      end

      @doc """
      Return the TidBit for this Agent from the Memex.

      Uses the `uuid()` callback to get the uuid of the Agent.
      """
      def tidbit, do: Memelex.My.Wiki.get!(%{uuid: uuid()})

      @doc """
      Send a chat message to the agent.
      """
      def chat(message) when is_binary(message) do
        GenServer.cast(__MODULE__, {:chat_message, message})
      end

      @doc """
      Get the agent's chat history.
      """
      def chat_history do
        case GenServer.call(__MODULE__, :get_state) do
          %Memelex.TidBit{data: %Agent{chat_history: history}} -> history
          _ -> []
        end
      end

      def save do
        GenServer.cast(__MODULE__, :save)
      end

      def handle_continue(:boot_sequence, _init_state) do
        Logger.debug("#{__MODULE__} starting boot sequence...")

        # Reload agent module from source on every process start.
        # This ensures describe_phase/step definitions match the latest code,
        # even when resuming mid-phase after a restart.
        try do
          source = Path.join([Memelex.Utils.ToolBag.memex_directory(), "agents", "#{tag()}.ex"])
          if File.exists?(source), do: Code.compile_file(source)
        rescue
          e -> Logger.warning("Module reload on boot failed: #{Exception.message(e)}")
        end

        case run_boot_sequence() do
          {:ok, %Memelex.TidBit{data: %Agent{status: :active}} = agent_t} ->
            Logger.debug("#{__MODULE__} boot sequence complete. Agent is active.")
            # New execution model: boot into paused by default
            Process.put(:execution_status, :paused)
            Process.put(:run_speed, :run)

            agent_t = if resume_speed_on_boot?(agent_t) do
              restore_speed_from_config(agent_t)
              agent_t
            else
              Process.put(:slow_run, false)
              reset_speed_to_stopped(agent_t)
            end
            maybe_start_work_loop(agent_t)
            {:noreply, agent_t}

          {:ok, %Memelex.TidBit{data: %Agent{status: s}} = agent_t}  ->
            Logger.debug("#{__MODULE__} has status: #{inspect s}")
            {:noreply, agent_t}

          {:error, reason} ->
            Logger.error("Failed to boot #{__MODULE__}, #{reason}. Scheduling reboot...")
            schedule_reboot_attempt()
            {:noreply, {:boot_failed, retries: 0}}
        end
      end

      # Activate: set status to :active (process is running, run_policy controls phase advancement)
      def handle_call(:activate, _from, %Memelex.TidBit{data: %Agent{status: :inactive}} = t_state) do
        {:ok, new_t_state} = Memelex.My.Wiki.modify(t_state, %{agent_status: :active})
        # Restore speed setting from config
        restore_speed_from_config(new_t_state)
        maybe_start_work_loop(new_t_state)
        {:reply, {:ok, new_t_state}, new_t_state}
      end

      def handle_call(:activate, _from, %Memelex.TidBit{data: %Agent{status: :active}} = t_state) do
        # Already active, just return current state
        {:reply, {:ok, t_state}, t_state}
      end

      # Stop: set all phases to :await_approval (legacy wrapper)
      def handle_call(:stop, _from, %Memelex.TidBit{data: %Agent{status: :active}} = t_state) do
        # Kill any running step task immediately
        kill_running_step_task()
        {:ok, new_t_state} = Memelex.My.Wiki.modify(t_state, %{agent_run_policy: Agent.default_run_policy()})
        Logger.info("Agent stopped — killed running task, set all phases to await_approval")
        {:reply, {:ok, new_t_state}, new_t_state}
      end

      def handle_call(:stop, _from, %Memelex.TidBit{} = t_state) do
        {:reply, {:ok, t_state}, t_state}
      end

      # Run: set all phases to :auto (legacy wrapper)
      def handle_call(:run, _from, %Memelex.TidBit{data: %Agent{status: :active}} = t_state) do
        {:ok, new_t_state} = Memelex.My.Wiki.modify(t_state, %{agent_run_policy: Agent.all_auto_policy()})
        maybe_start_work_loop(new_t_state)
        {:reply, {:ok, new_t_state}, new_t_state}
      end

      def handle_call(:run, _from, %Memelex.TidBit{} = t_state) do
        {:reply, {:ok, t_state}, t_state}
      end

      # Set run policy: per-phase control
      def handle_call({:set_run_policy, policy}, _from, %Memelex.TidBit{data: %Agent{status: :active}} = t_state) when is_map(policy) do
        {:ok, new_t_state} = Memelex.My.Wiki.modify(t_state, %{agent_run_policy: policy})
        maybe_start_work_loop(new_t_state)
        {:reply, {:ok, new_t_state}, new_t_state}
      end

      def handle_call({:set_run_policy, _policy}, _from, %Memelex.TidBit{} = t_state) do
        {:reply, {:error, :not_active}, t_state}
      end

      def handle_call({:set_llm_backend, phase, backend}, _from, %Memelex.TidBit{} = t_state)
          when phase in [:perceive, :plan, :act, :adapt, :calibrate] and is_atom(backend) do
        current = get_in(t_state.data.config || %{}, ["llm_backends"]) || %{}
        new_backends = Map.put(current, to_string(phase), to_string(backend))
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: %{"llm_backends" => new_backends}})
        {:reply, :ok, new_t}
      end

      # Set speed: :stopped | :walk | :run | :sprint
      def handle_call({:set_speed, speed}, _from, %Memelex.TidBit{} = t_state)
          when speed in [:stopped, :walk, :run, :sprint] do
        config = t_state.data.config || %{}
        new_config = Map.put(config, "speed", to_string(speed))
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: new_config})

        case speed do
          :stopped ->
            Process.put(:slow_run, false)
          :walk ->
            # Walk = manual mode. Set slow_run true (so the pipeline is active)
            # but DON'T auto-advance — user clicks Go for each step.
            Process.put(:slow_run, true)
            if Process.get(:step_queue) == nil, do: GenServer.cast(self(), :nudge)
          s when s in [:run, :sprint] ->
            Process.put(:slow_run, true)
            if Process.get(:step_queue) == nil, do: GenServer.cast(self(), :nudge)
            maybe_schedule_slow_run_advance()
        end

        {:reply, :ok, new_t}
      end

      # Cast variants for non-blocking GUI calls (avoids deadlock when agent is blocked in LLM call)
      def handle_cast({:set_speed, speed}, %Memelex.TidBit{} = t_state)
          when speed in [:stopped, :walk, :run, :sprint] do
        config = t_state.data.config || %{}
        new_config = Map.put(config, "speed", to_string(speed))
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: new_config})

        case speed do
          :stopped ->
            Process.put(:slow_run, false)
          :walk ->
            Process.put(:slow_run, true)
            if Process.get(:step_queue) == nil, do: GenServer.cast(self(), :nudge)
          s when s in [:run, :sprint] ->
            Process.put(:slow_run, true)
            if Process.get(:step_queue) == nil, do: GenServer.cast(self(), :nudge)
            maybe_schedule_slow_run_advance()
        end

        {:noreply, new_t}
      end

      # ── New execution model: Step/Walk/Run/Pause ──

      # Pause: HARD STOP — kill in-flight LLM call, mark step as paused, stop immediately.
      # This is not "finish current work then stop" — it's an immediate halt.
      def handle_cast(:pause, %Memelex.TidBit{data: %Agent{} = ag_state} = t_state) do
        Logger.info("#{__MODULE__} execution: HARD PAUSE")
        Process.put(:execution_status, :paused)
        Process.put(:slow_run, false)

        # Kill any running step task immediately
        was_running = Process.get(:step_running_task) != nil
        kill_running_step_task()

        # If a step was running, broadcast it as :paused so the GUI shows the right state
        if was_running do
          step_queue = Process.get(:step_queue, [])
          step_index = Process.get(:step_index, 0)
          step_specs = Process.get(:step_specs, [])
          step_findings = Process.get(:step_findings, [])
          step_context = Process.get(:step_context, %{})
          phase = Process.get(:step_phase) || ag_state.loop_phase

          current_id = if step_queue != [], do: Enum.at(step_queue, step_index)
          Logger.info("#{__MODULE__} paused mid-step: #{current_id}")

          # Broadcast with the current step shown as :awaiting (ready to resume)
          broadcast_step_update(ag_state, %{
            phase: phase,
            status: :step_mode,
            steps: build_step_broadcast(step_specs, step_index,
              summaries: Process.get(:step_summaries, %{})),
            findings: step_findings,
            step_results: step_context
          })
        end

        # Persist to config
        config = Map.put(t_state.data.config || %{}, "speed", "stopped")
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: config})
        {:noreply, new_t}
      end

      # Walk: auto-advance with visibility delay (3s between steps)
      def handle_cast(:walk, %Memelex.TidBit{} = t_state) do
        Logger.info("#{__MODULE__} execution: WALK (auto with 3s delay)")
        Process.put(:execution_status, :running)
        Process.put(:run_speed, :walk)
        Process.put(:slow_run, true)
        config = Map.put(t_state.data.config || %{}, "speed", "walk")
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: config})
        # Start advancing if not already in a step
        if Process.get(:step_queue) == nil do
          GenServer.cast(self(), :nudge)
        else
          Process.send_after(self(), :slow_run_advance, 3_000)
        end
        {:noreply, new_t}
      end

      # Run: auto-advance at full speed
      def handle_cast(:run, %Memelex.TidBit{} = t_state) do
        Logger.info("#{__MODULE__} execution: RUN (full speed)")
        Process.put(:execution_status, :running)
        Process.put(:run_speed, :run)
        Process.put(:slow_run, true)
        config = Map.put(t_state.data.config || %{}, "speed", "run")
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: config})
        if Process.get(:step_queue) == nil do
          GenServer.cast(self(), :nudge)
        else
          Process.send_after(self(), :slow_run_advance, 0)
        end
        {:noreply, new_t}
      end

      def handle_cast({:set_llm_backend, phase, backend}, %Memelex.TidBit{} = t_state)
          when phase in [:perceive, :plan, :act, :adapt, :calibrate] and is_atom(backend) do
        current = get_in(t_state.data.config || %{}, ["llm_backends"]) || %{}
        new_backends = Map.put(current, to_string(phase), to_string(backend))
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: %{"llm_backends" => new_backends}})
        {:noreply, new_t}
      end

      # Deactivate: set status to :inactive
      def handle_call(:deactivate, _from, %Memelex.TidBit{data: %Agent{status: :active}} = t_state) do
        {:ok, new_t_state} = Memelex.My.Wiki.modify(t_state, %{agent_status: :inactive})
        {:reply, {:ok, new_t_state}, new_t_state}
      end

      def handle_call(:deactivate, _from, %Memelex.TidBit{data: %Agent{status: :inactive}} = t_state) do
        {:reply, {:ok, t_state}, t_state}
      end

      def handle_call(:get_state, _from, state) do
        {:reply, state, state}
      end

      @doc "Return current step pipeline progress for live UI sync."
      def handle_call(:get_step_progress, _from, state) do
        step_specs = Process.get(:step_specs)
        step_index = Process.get(:step_index)
        step_summaries = Process.get(:step_summaries, %{})

        steps = if step_specs && step_index do
          build_step_broadcast(step_specs, step_index, summaries: step_summaries)
        else
          nil
        end

        progress = %{
          phase: Process.get(:step_phase),
          steps: steps,
          step_results: Process.get(:step_context) || %{},
          step_timings: step_timings()
        }
        {:reply, progress, state}
      end

      # ── Goal CRUD (works from IEx, no step context needed) ──

      def handle_call(:get_goals, _from, %Memelex.TidBit{data: %Agent{goals: goals}} = state) do
        {:reply, goals || [], state}
      end

      def handle_call({:add_goal, text, horizon}, _from, %Memelex.TidBit{data: %Agent{} = agent} = state) do
        cycle = get_in((agent.config || %{}), ["cycle_count"]) || 0
        goal = %{
          "text" => text,
          "horizon" => horizon,
          "status" => "active",
          "added_cycle" => cycle,
          "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601()
        }
        new_goals = (agent.goals || []) ++ [goal]
        new_agent = %{agent | goals: new_goals}
        {:ok, new_state} = save_state(new_agent)
        {:reply, :ok, new_state}
      end

      def handle_call({:remove_goal, index}, _from, %Memelex.TidBit{data: %Agent{} = agent} = state) when is_integer(index) do
        goals = agent.goals || []
        if index >= 0 and index < length(goals) do
          new_goals = List.delete_at(goals, index)
          new_agent = %{agent | goals: new_goals}
          {:ok, new_state} = save_state(new_agent)
          {:reply, :ok, new_state}
        else
          {:reply, {:error, :out_of_range}, state}
        end
      end

      def handle_call({:set_goals, goals}, _from, %Memelex.TidBit{data: %Agent{} = agent} = state) when is_list(goals) do
        new_agent = %{agent | goals: goals}
        {:ok, new_state} = save_state(new_agent)
        {:reply, :ok, new_state}
      end

      @doc """
      Lean status snapshot — always responds fast, no heavy data.
      Returns a map with everything needed to understand what the agent is doing.
      """
      def handle_call(:status, _from, %Memelex.TidBit{data: %Agent{} = agent} = state) do
        step_queue = Process.get(:step_queue)
        step_index = Process.get(:step_index)
        step_specs = Process.get(:step_specs, [])
        substep_queue = Process.get(:substep_queue)
        substep_index = Process.get(:substep_index)

        current_step = if step_queue && step_index && step_index < length(step_queue) do
          Enum.at(step_queue, step_index)
        end

        current_substep = if substep_queue && substep_index && substep_index < length(substep_queue) do
          Enum.at(substep_queue, substep_index)
        end

        running_task = Process.get(:step_running_task)

        status = %{
          name: agent.name,
          status: agent.status,
          phase: agent.loop_phase,
          cycle_count: get_in(agent.config, ["cycle_count"]) || 0,
          speed: get_in(agent.config, ["speed"]) || "walk",

          # Step pipeline
          step: current_step,
          step_index: step_index,
          step_total: if(step_queue, do: length(step_queue), else: nil),
          substep: current_substep,
          substep_index: substep_index,
          substep_total: if(substep_queue, do: length(substep_queue), else: nil),

          # Is work happening right now?
          busy: running_task != nil,

          # Task queue summary (count, not the full list)
          task_count: if(is_list(agent.plans), do: length(agent.plans), else: 0),
          finding_count: length(Process.get(:step_findings, [])),

          # Timing
          step_timings: Process.get(:step_timings, %{}),

          # Last stream text (tail only)
          stream_tail: case Process.get(:step_stream_text) do
            nil -> nil
            text -> text |> String.split("\n") |> Enum.take(-3) |> Enum.join("\n")
          end
        }

        {:reply, status, state}
      end

      def handle_call(:get_pipeline_state, _from, state) do
        step_specs = Process.get(:step_specs)
        step_queue = Process.get(:step_queue)
        step_index = Process.get(:step_index)

        pipeline = %{
          step_queue: step_queue,
          step_index: step_index,
          step_context: Process.get(:step_context),
          step_summaries: Process.get(:step_summaries, %{}),
          step_specs: step_specs,
          substep_queue: Process.get(:substep_queue),
          substep_index: Process.get(:substep_index),
          substep_context: Process.get(:substep_context),
          step_findings: Process.get(:step_findings, []),
          step_timings: step_timings(),
          stream_text: Process.get(:step_stream_text)
        }

        # Build a phase_progress-style broadcast so the GUI can use it directly
        progress = if step_queue do
          running_index = step_index || 0
          is_done = running_index >= length(step_queue)
          %{
            status: if(is_done, do: :awaiting_review, else: :step_mode),
            steps: build_step_broadcast(step_specs || [], running_index,
              summaries: Process.get(:step_summaries, %{})),
            step_results: Process.get(:step_context, %{}),
            step_timings: step_timings()
          }
        else
          nil
        end

        {:reply, Map.put(pipeline, :phase_progress, progress), state}
      end

      def handle_call({:describe_phase, phase}, _from, state) do
        result = try do
          describe_phase(phase)
        rescue
          _ -> []
        catch
          _, _ -> []
        end
        {:reply, result, state}
      end

      # Catch-all: prevent crashes from unmatched calls (critical for long-running agents)
      def handle_call(msg, _from, state) do
        Logger.warning("#{__MODULE__} received unmatched call: #{inspect(msg, limit: 3, printable_limit: 200)}")
        {:reply, {:error, :unmatched_call}, state}
      end

      @doc false
      def handle_cast(
            {:chat_message, message},
            %Memelex.TidBit{data: %Agent{} = agent} = state
          ) when is_binary(message) do
        # Build the user message entry
        user_msg = %{
          "role" => "user",
          "content" => message,
          "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
        }

        # Add to chat history (newest last for chronological order)
        updated_history = (agent.chat_history || []) ++ [user_msg]

        # Update the agent state
        new_agent = %{agent | chat_history: updated_history}
        new_state = %{state | data: new_agent}

        # Broadcast the chat message
        broadcast_chat_message(new_agent, user_msg)

        # Save state to persist chat history
        save_state(new_agent)

        # Call the overridable handle_chat callback for agent-specific responses
        case handle_chat(message, new_state) do
          {:reply, response_text, final_state} ->
            # Agent wants to respond immediately
            agent_msg = %{
              "role" => "assistant",
              "content" => response_text,
              "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
            }
            final_agent = %{final_state.data | chat_history: final_state.data.chat_history ++ [agent_msg]}
            final_state = %{final_state | data: final_agent}
            broadcast_chat_message(final_agent, agent_msg)
            save_state(final_agent)
            {:noreply, final_state}

          {:background, task_fn, final_state} ->
            # Spawn async task — doesn't block the GenServer
            task = spawn_task_nolink(task_fn)
            tasks = Process.get(:background_tasks, %{})
            Process.put(:background_tasks, Map.put(tasks, task.ref, {:chat_response, message}))
            {:noreply, final_state}

          {:noreply, final_state} ->
            {:noreply, final_state}

          _ ->
            {:noreply, new_state}
        end
      end

      @doc """
      Called when the agent receives a chat message. Override to provide custom responses.

      Return `{:reply, response_text, state}` to send an automatic reply,
      or `{:noreply, state}` to just acknowledge receipt.
      """
      def handle_chat(_message, state) do
        {:noreply, state}
      end

      defoverridable handle_chat: 2

      @max_history_entries 500

      @doc false
      # opts: [input: term, output: term, notes: String.t | nil]
      defp append_to_history(%Agent{history: history} = agent, phase, opts) do
        entry = %{
          "phase" => to_string(phase),
          "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "input" => safe_inspect(opts[:input]),
          "output" => safe_inspect(opts[:output]),
          "notes" => opts[:notes] || "",
          "run_id" => Process.get(:cycle_run_id)
        }
        new_history = [entry | (history || [])] |> Enum.take(@max_history_entries)
        %{agent | history: new_history}
      end

      defp safe_inspect(nil), do: ""
      defp safe_inspect(term) do
        inspect(term, limit: 200, printable_limit: 500)
      rescue
        _ -> "<<uninspectable>>"
      end

      # Extract data and optional notes from callback results.
      # Callbacks can return {:ok, data} or {:ok, data, notes}
      defp extract_result({:ok, data, notes}) when is_binary(notes), do: {:ok, data, notes}
      defp extract_result({:ok, data}), do: {:ok, data, nil}
      defp extract_result({:error, _} = err), do: err

      # Handle phase callback results, including {:background, task_fn, partial_result}
      defp handle_phase_result({:background, task_fn, partial_result}, phase, ag_state, _state) do
        task_id = :"bg_#{phase}_#{System.unique_integer([:positive])}"
        agent_uuid = uuid()

        # Create stream callback the task can use for live output
        stream_cb = fn event ->
          Merlinex.Utils.PubSub.broadcast(
            topic: {:agent_update, agent_uuid},
            msg: {:background_task_stream, %{task_id: task_id, phase: phase, event: event}}
          )
        end

        # Support arity-1 (receives context map) or arity-0 (simple)
        wrapped_fn = if is_function(task_fn, 1) do
          fn -> task_fn.(%{stream_callback: stream_cb, task_id: task_id, phase: phase}) end
        else
          task_fn
        end

        task = spawn_task_nolink(wrapped_fn)

        # Store in unified :background_tasks process dict (alongside chat tasks)
        tasks = Process.get(:background_tasks, %{})
        task_info = {:phase_task, %{id: task_id, phase: phase, label: "Background #{phase}", spawned_at: DateTime.utc_now()}}
        Process.put(:background_tasks, Map.put(tasks, task.ref, task_info))

        # Broadcast for GUI
        broadcast_background_task_event(ag_state, %{type: :spawned, task_id: task_id, phase: phase, label: "Background #{phase}"})

        # Return partial_result as a normal success — loop advances
        {:ok, partial_result, "Background task #{task_id} spawned for #{phase}"}
      end

      defp handle_phase_result(other, _phase, _ag_state, _state), do: extract_result(other)

      defp next_phase(:perceive), do: :plan
      defp next_phase(:plan), do: :act
      defp next_phase(:act), do: :adapt
      defp next_phase(:adapt), do: :perceive
      defp next_phase(:calibrate), do: :perceive

      defp should_auto_continue?(%Agent{run_policy: rp}, completed_phase) do
        if get_agent_speed() == :stopped do
          false
        else
          Map.get(rp || %{}, next_phase(completed_phase), :await_approval) == :auto
        end
      end

      @max_consecutive_failures 5
      @max_step_retries 2
      @max_rate_limit_retries 2
      @rate_limit_base_delay_ms 60_000  # 1 minute base, doubles each retry

      # ── Sanity Check (local LLM review of step results) ──
      #
      # After a step returns {:ok, data}, we optionally pass it through a local
      # llama.cpp model to catch "suggestion-not-execution" and other false positives.
      # The local model is free (GPU), fast (<1s), and doesn't use API quota.
      #
      # Enable per-agent via config: %{"sanity_check" => true}
      # Override per-agent by implementing sanity_check_enabled?/0

      @sanity_check_prompt """
      You are a quality reviewer for an AI agent pipeline. An agent just completed a step and returned a result. Your job is to determine if the work was ACTUALLY DONE or merely SUGGESTED/DESCRIBED.

      Step ID: {{step_id}}

      Result returned:
      {{result}}

      Rules:
      - PASS if the result shows evidence of actual execution (test output, file changes, API responses, screenshots taken, concrete data returned)
      - FAIL if the result just describes/suggests what SHOULD be done, or says "I recommend..." / "You should..." / "suggestion" without doing it
      - FAIL if status is "suggestion" or the result is just a plan/description with no execution evidence
      - When in doubt, PASS — false negatives are worse than false positives

      IMPORTANT: Do NOT use <think> tags. Respond directly with exactly one line: PASS or FAIL: <brief reason>
      """

      def sanity_check_enabled? do
        case tidbit() do
          %Memelex.TidBit{data: %Agent{config: config}} ->
            Map.get(config || %{}, "sanity_check", false)
          _ -> false
        end
      end
      defoverridable sanity_check_enabled?: 0

      defp run_sanity_check(step_id, result) do
        if sanity_check_enabled?() do
          result_str = inspect(result, limit: 1000, printable_limit: 2000)

          prompt = @sanity_check_prompt
            |> String.replace("{{step_id}}", to_string(step_id))
            |> String.replace("{{result}}", result_str)

          # Call llama.cpp directly via HTTP — the backend's strip_thinking_tags
          # discards reasoning_content, and Qwen3.5 needs ~300 thinking tokens
          # before producing visible output, so we need max_tokens high enough.
          llama_port = Application.get_env(:quicksilver, Quicksilver.LlmEngine.Backends.LlamaCpp, [])
                       |> Keyword.get(:port, 8080)
          payload = Jason.encode!(%{
            "messages" => [%{"role" => "user", "content" => prompt}],
            "max_tokens" => 500,
            "temperature" => 0.1
          })

          case Req.post("http://127.0.0.1:#{llama_port}/v1/chat/completions",
                 body: payload, headers: [{"content-type", "application/json"}],
                 receive_timeout: 30_000) do
            {:ok, %{status: 200, body: body}} ->
              msg = get_in(body, ["choices", Access.at(0), "message"]) || %{}
              content = String.trim(msg["content"] || "")
              reasoning = String.trim(msg["reasoning_content"] || "")

              # Qwen3.5 puts thinking in reasoning_content, answer in content.
              # If content is empty (ran out of tokens), fall back to reasoning.
              text = if content != "", do: content, else: reasoning

              {verdict, reason} = cond do
                text == "" ->
                  {:fail, "empty response from reviewer"}
                String.starts_with?(String.upcase(text), "PASS") ->
                  {:pass, ""}
                String.starts_with?(String.upcase(text), "FAIL") ->
                  {:fail, String.slice(text, 0, 200)}
                # Content doesn't start with PASS/FAIL — check if reasoning has a verdict
                String.contains?(String.upcase(reasoning), "FAIL") and not String.contains?(String.upcase(reasoning), "PASS") ->
                  last_line = reasoning |> String.split("\n") |> Enum.reject(&(&1 == "")) |> List.last() || "no reason"
                  {:fail, String.slice(last_line, 0, 200)}
                true ->
                  # Ambiguous — pass through (false negatives worse than false positives)
                  {:pass, ""}
              end

              case verdict do
                :pass ->
                  Logger.info("Sanity check PASSED for #{step_id}")
                  :pass
                :fail ->
                  Logger.warning("Sanity check FAILED for #{step_id}: #{reason}")
                  {:fail, reason}
              end

            {:ok, %{status: status}} ->
              Logger.warning("Sanity check HTTP #{status} for #{step_id} — passing through")
              :pass

            {:error, reason} ->
              Logger.warning("Sanity check unavailable for #{step_id}: #{inspect(reason)} — passing through")
              :pass
          end
        else
          :pass
        end
      end

      defp record_phase_success(phase) do
        Process.put({:consecutive_failures, phase}, 0)
      end

      defp record_phase_failure(phase) do
        count = Process.get({:consecutive_failures, phase}, 0) + 1
        Process.put({:consecutive_failures, phase}, count)

        if count >= @max_consecutive_failures do
          Logger.error("#{__MODULE__} #{phase} failed #{count} times consecutively — halting pipeline")
          # Force speed to :stopped so no more auto-advance
          case tidbit() do
            %Memelex.TidBit{data: %Agent{config: config}} = t ->
              new_config = Map.put(config || %{}, "speed", "stopped")
              Memelex.My.Wiki.modify(t, %{agent_config: new_config})
            _ -> :ok
          end
          Process.put(:slow_run, false)
          true
        else
          Logger.warning("#{__MODULE__} #{phase} failed (#{count}/#{@max_consecutive_failures} before halt)")
          false
        end
      end

      def get_agent_speed do
        case tidbit() do
          %Memelex.TidBit{data: %Agent{config: config}} when is_map(config) ->
            case config["speed"] do
              "sprint" -> :sprint
              "run" -> :run
              "walk" -> :walk
              _ -> :stopped
            end
          _ -> :stopped
        end
      rescue
        _ -> :stopped
      end

      defp resume_speed_on_boot?(%Memelex.TidBit{data: %Agent{config: config}}) when is_map(config) do
        config["resume_speed_on_boot"] == true
      end
      defp resume_speed_on_boot?(_), do: false

      defp reset_speed_to_stopped(%Memelex.TidBit{data: %Agent{config: config}} = t) when is_map(config) do
        new_config = Map.put(config, "speed", "stopped")
        case Memelex.My.Wiki.modify(t, %{agent_config: new_config}) do
          {:ok, new_t} -> new_t
          _ -> t
        end
      end
      defp reset_speed_to_stopped(t), do: t

      defp restore_speed_from_config(%Memelex.TidBit{data: %Agent{config: config}}) when is_map(config) do
        case config["speed"] do
          "walk" ->
            # Walk = manual mode. Pipeline is active but waits for user to click Go.
            Process.put(:slow_run, true)
          s when s in ["run", "sprint"] ->
            Process.put(:slow_run, true)
            maybe_schedule_slow_run_advance()
          _ ->
            Process.put(:slow_run, false)
        end
      end
      defp restore_speed_from_config(_), do: Process.put(:slow_run, false)

      defp maybe_start_work_loop(%Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase, run_policy: rp}}) do
        if Map.get(rp || %{}, phase, :await_approval) == :auto, do: schedule_work_loop(nil)
      end
      defp maybe_start_work_loop(_), do: :ok

      # ── Step-mode nudge: if agent implements execute_step, set up step queue ──
      def handle_cast(:nudge, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase} = ag_state} = state)
          when phase in [:perceive, :plan, :act, :adapt, :calibrate] do
        if step_mode_for_phase?(phase) do
          # If steps are already done (all complete), finalize instead of restarting
          existing_queue = Process.get(:step_queue)
          existing_index = Process.get(:step_index)
          if existing_queue != nil and existing_index != nil and existing_index >= length(existing_queue) do
            Logger.info("#{__MODULE__} :nudge but all steps done — finalizing phase #{phase}")
            handle_cast(:finish_phase, state)
          else
          # Enter step mode: queue all steps, broadcast first as :awaiting
          steps = describe_phase(phase)
          step_ids = Enum.map(steps, & &1.id)

          Logger.info("Entering step mode for #{phase} — #{length(steps)} steps: #{inspect(step_ids)}")

          # Generate run ID for step logging — shared across all phases in a cycle
          run_id = Process.get(:cycle_run_id) || DateTime.utc_now() |> Calendar.strftime("%Y%m%d_%H%M%S")
          Process.put(:cycle_run_id, run_id)
          Process.put(:step_run_id, run_id)

          # Store step queue in process dictionary (lightweight, no TidBit schema change)
          Process.put(:step_queue, step_ids)
          Process.put(:step_specs, steps)
          Process.put(:step_index, 0)
          Process.put(:step_context, %{})
          Process.put(:step_findings, [])
          Process.put(:step_summaries, %{})
          Process.put(:step_timings, %{})
          Process.put(:step_phase, phase)
          Process.put(:step_tidbit_state, state)

          # Broadcast all steps: first is :awaiting, rest are :pending
          broadcast_step_update(ag_state, %{
            phase: phase,
            status: :step_mode,
            steps: build_step_broadcast(steps, 0),
            findings: [],
            step_results: %{}
          })

          Logger.info("Awaiting approval for step: #{hd(step_ids)}")

          maybe_schedule_slow_run_advance()
          {:noreply, state}
          end  # else: steps not done, enter step mode
        else
          # Atomic mode (backwards compatible)
          nudge_atomic(phase, ag_state, state)
        end
      end

      def handle_cast(:nudge, %Memelex.TidBit{data: %Agent{status: :inactive}} = state) do
        Logger.debug("#{__MODULE__} received :nudge but agent is inactive")
        {:noreply, state}
      end

      # ── Approve Step: run the next step in the queue (or delegate to substep handler) ──
      def handle_cast({:approve_step, step_id}, %Memelex.TidBit{data: %Agent{status: :active} = ag_state} = state) do
        # If we're in substep mode, route to substep handler
        if Process.get(:substep_parent_id) != nil do
          handle_substep_approval(step_id, ag_state, state)
        else
          handle_toplevel_step_approval(step_id, ag_state, state)
        end
      end

      defp handle_toplevel_step_approval(step_id, ag_state, state) do
        # Guard: don't start a new step if one is already running async
        if Process.get(:step_running_task) != nil do
          Logger.warning("#{__MODULE__} step task already running, ignoring approve_step for #{step_id}")
          {:noreply, state}
        else
          handle_toplevel_step_approval_inner(step_id, ag_state, state)
        end
      end

      defp handle_toplevel_step_approval_inner(step_id, ag_state, state) do
        step_queue = Process.get(:step_queue)
        step_index = Process.get(:step_index)
        step_context = Process.get(:step_context)
        step_findings = Process.get(:step_findings)
        phase = Process.get(:step_phase)
        step_specs = Process.get(:step_specs)

        if step_queue == nil or step_index == nil or step_index >= length(step_queue) do
          Logger.warning("#{__MODULE__} received :approve_step but not in step mode or already done")
          {:noreply, state}
        else
          current_step_id = Enum.at(step_queue, step_index)

          if current_step_id != step_id do
            Logger.warning("#{__MODULE__} step mismatch: expected #{current_step_id}, got #{step_id}")
            {:noreply, state}
          else
            # Broadcast step as :running
            broadcast_step_update(ag_state, %{
              phase: phase,
              status: :step_mode,
              steps: build_step_broadcast(step_specs, step_index, running: true, summaries: Process.get(:step_summaries, %{})),
              findings: step_findings,
              step_results: step_context
            })

            # Run the step
            Logger.info("Running step #{step_index + 1}/#{length(step_queue)}: #{step_id}")

            # Set up stream callback (built in GenServer, passed to Task)
            stream_cb = stream_callback_for_step(step_id, phase)

            curated_context = curate_context(step_id, phase, step_context)

            step_start_time = System.monotonic_time(:millisecond)

            # Snapshot process dict keys the Task will need
            pdict_snapshot = %{
              step_tidbit_state: Process.get(:step_tidbit_state),
              step_run_id: Process.get(:step_run_id),
              visual_capture_pid: Process.get(:visual_capture_pid)
            }

            meta = %{
              step_id: step_id, phase: phase, step_index: step_index,
              step_context: step_context, step_findings: step_findings,
              step_specs: step_specs, step_queue: step_queue, ag_state: ag_state,
              step_start_time: step_start_time
            }

            step_timeout = llm_timeout_for_step(step_id, phase)

            # Spawn the step execution in a Task so the GenServer stays responsive.
            # Inside the task, Wormhole enforces a hard timeout and crash isolation.
            task = spawn_task_nolink(fn ->
              # Seed the Task's process dict from snapshot
              for {k, v} <- pdict_snapshot, not is_nil(v), do: Process.put(k, v)
              Process.put(:step_stream_callback, stream_cb)

              pdict_setup = fn ->
                for {k, v} <- pdict_snapshot, not is_nil(v), do: Process.put(k, v)
                Process.put(:step_stream_callback, stream_cb)
              end

              result = case Wormhole.capture(fn ->
                pdict_setup.()
                execute_step(step_id, phase, curated_context)
              end, timeout: step_timeout, crush_report: false, skip_log: true) do
                {:ok, inner} -> inner
                {:error, {:timeout, _}} ->
                  Logger.error("Step #{step_id} timed out after #{div(step_timeout, 1000)}s")
                  {:error, :step_timeout}
                {:error, reason} ->
                  Logger.error("Step #{step_id} crashed in Wormhole: #{inspect(reason)}")
                  {:error, reason}
              end

              writeback = %{visual_capture_pid: Process.get(:visual_capture_pid)}
              {:step_result, result, writeback}
            end)

            # Track the task
            tasks = Process.get(:background_tasks, %{})
            Process.put(:background_tasks, Map.put(tasks, task.ref, {:step_task, meta}))
            Process.put(:step_running_task, task)

            # Broadcast waiting state so GUI knows agent is blocked on LLM
            broadcast_step_update(ag_state, %{
              phase: phase,
              status: :step_mode,
              steps: build_step_broadcast(step_specs, step_index, running: true, summaries: Process.get(:step_summaries, %{})),
              findings: step_findings,
              step_results: step_context,
              waiting_for: :llm
            })

            {:noreply, state}
          end
        end
      end

      # ── Handle step task result (extracted from inline case) ──
      defp handle_step_task_result(result, meta, state) do
        %{step_id: step_id, phase: phase, step_index: step_index,
          step_context: step_context, step_findings: step_findings,
          step_specs: step_specs, step_queue: step_queue, ag_state: ag_state,
          step_start_time: step_start_time} = meta

        # Record step duration
        step_elapsed_ms = System.monotonic_time(:millisecond) - step_start_time
        Process.put(:step_timings, Map.put(step_timings(), step_id, step_elapsed_ms))

        case result do
          :expand_substeps ->
            parent_spec = Enum.find(step_specs, &(&1.id == step_id))
            substep_specs = Map.get(parent_spec || %{}, :substeps, [])

            if substep_specs == [] do
              Logger.warning("Step #{step_id} returned :expand_substeps but has no substeps defined")
              {:noreply, state}
            else
              enter_substep_mode(step_id, substep_specs, ag_state, state,
                step_specs, step_index, step_context, step_findings, phase)
            end

          {:expand_substeps, dynamic_specs} when is_list(dynamic_specs) ->
            if dynamic_specs == [] do
              Logger.warning("Step #{step_id} returned {:expand_substeps, []} — empty substep list")
              {:noreply, state}
            else
              enter_substep_mode(step_id, dynamic_specs, ag_state, state,
                step_specs, step_index, step_context, step_findings, phase)
            end

          {:fatal_error, reason} ->
            Logger.error("FATAL step error #{step_id} in #{phase}: #{inspect(reason)} — aborting phase")

            # Stop visual capture if running
            case Process.get(:visual_capture_pid) do
              pid when is_pid(pid) -> send(pid, :stop); Process.delete(:visual_capture_pid)
              _ -> :ok
            end

            abort_findings = step_findings ++ [%{type: :error, file: "—",
              details: "FATAL: Step #{step_id} aborted phase #{phase}: #{String.slice(inspect(reason), 0, 200)}"}]

            broadcast_step_update(ag_state, %{
              phase: phase,
              status: :phase_aborted,
              steps: build_step_broadcast(step_specs, step_index, error: true, summaries: Process.get(:step_summaries, %{})),
              findings: abort_findings,
              step_results: step_context,
              abort_reason: inspect(reason),
              error_step: step_id
            })

            clear_step_state()
            Process.put(:slow_run, false)
            Process.put(:phase_abort_reason, reason)

            agent_state = ag_state
              |> append_to_history(phase, input: "fatal_error", output: inspect(reason),
                   notes: "Phase #{phase} aborted at step #{step_id}")
              |> Map.put(:loop_phase, :adapt)

            {:ok, new_state} = save_state(agent_state)
            GenServer.cast(self(), :nudge)
            {:noreply, new_state}

          {:error, {:rate_limited, resets_at} = reason} ->
            # Rate limit: exponential backoff, stop after max retries
            rl_key = {:rate_limit_retries, step_id}
            rl_count = Process.get(rl_key, 0)

            if rl_count < @max_rate_limit_retries do
              Process.put(rl_key, rl_count + 1)
              delay = @rate_limit_base_delay_ms * :math.pow(2, rl_count) |> round()
              delay_str = "#{div(delay, 60_000)}m#{rem(div(delay, 1000), 60)}s"
              Logger.warning("Rate limited on step #{step_id} (attempt #{rl_count + 1}/#{@max_rate_limit_retries + 1}), backing off #{delay_str}. Resets at: #{inspect(resets_at)}")

              rl_findings = step_findings ++ [%{type: :warning, file: "—",
                details: "Rate limited (attempt #{rl_count + 1}), backing off #{delay_str}"}]
              Process.put(:step_findings, rl_findings)
              Process.put(:step_summaries, Map.put(Process.get(:step_summaries, %{}), step_id,
                "Rate limited — retry in #{delay_str}"))

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, step_index, error: true, summaries: Process.get(:step_summaries, %{})),
                findings: rl_findings,
                step_results: step_context
              })

              Process.send_after(self(), {:auto_retry_step, step_id}, delay)
              {:noreply, state}
            else
              Logger.error("Rate limited #{rl_count + 1} times on #{step_id} — stopping agent loop")

              rl_findings = step_findings ++ [%{type: :error, file: "—",
                details: "Rate limited #{rl_count + 1} times — stopping loop. Resets at: #{inspect(resets_at)}"}]

              # Stop the loop to avoid burning credits
              case tidbit() do
                %Memelex.TidBit{data: %Agent{config: config}} = t ->
                  new_config = Map.put(config || %{}, "speed", "stopped")
                  Memelex.My.Wiki.modify(t, %{agent_config: new_config})
                _ -> :ok
              end
              Process.put(:slow_run, false)

              error_result = %{status: :rate_limited, resets_at: resets_at, attempts: rl_count + 1}
              maybe_persist_step(phase, step_id, step_index, error_result, rl_findings)
              Process.put(:step_findings, rl_findings)
              new_context = Map.put(step_context, step_id, error_result)
              Process.put(:step_context, new_context)
              Process.put(:step_summaries, Map.put(Process.get(:step_summaries, %{}), step_id, "Rate limited — loop stopped"))

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, step_index, error: true, summaries: Process.get(:step_summaries, %{})),
                findings: rl_findings,
                step_results: new_context
              })

              {:noreply, state}
            end

          {:error, reason} ->
            speed = get_agent_speed()
            retry_key = {:step_retries, step_id}
            retry_count = Process.get(retry_key, 0)

            error_findings = step_findings ++ [%{type: :error, file: "—",
              details: "Step #{step_id} failed: #{String.slice(inspect(reason), 0, 200)}"}]
            Process.put(:step_findings, error_findings)

            error_result = %{status: :error, error: inspect(reason), attempts: retry_count + 1}
            Process.put(:step_summaries, Map.put(Process.get(:step_summaries, %{}), step_id,
              "Error: #{String.slice(inspect(reason), 0, 80)}"))

            if speed == :stopped do
              # Step mode (manual): halt immediately, show Retry/Skip buttons.
              # User decides what to do next.
              Logger.error("Step #{step_id} failed in step mode — halting for user decision: #{inspect(reason)}")

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_error,
                steps: build_step_broadcast(step_specs, step_index, error: true, summaries: Process.get(:step_summaries, %{})),
                findings: error_findings,
                step_results: step_context,
                error_step: step_id
              })

              {:noreply, state}
            else
              # Walk/Run mode: auto-retry up to max, then skip and continue
              if retry_count < @max_step_retries do
                Process.put(retry_key, retry_count + 1)
                Logger.warning("Step #{step_id} failed (attempt #{retry_count + 1}/#{@max_step_retries + 1}), retrying in 3s: #{inspect(reason)}")

                Process.put(:step_summaries, Map.put(Process.get(:step_summaries, %{}), step_id,
                  "Retry #{retry_count + 1}/#{@max_step_retries + 1}"))

                broadcast_step_update(ag_state, %{
                  phase: phase,
                  status: :step_mode,
                  steps: build_step_broadcast(step_specs, step_index, error: true, summaries: Process.get(:step_summaries, %{})),
                  findings: error_findings,
                  step_results: step_context
                })

                Process.send_after(self(), {:auto_retry_step, step_id}, 3_000)
                {:noreply, state}
              else
                Logger.error("Step #{step_id} failed after #{retry_count + 1} attempts — skipping: #{inspect(reason)}")
                skip_result = %{status: :skipped, error: inspect(reason), attempts: retry_count + 1}

                maybe_persist_step(phase, step_id, step_index, skip_result, error_findings)
                new_context = Map.put(step_context, step_id, skip_result)
                Process.put(:step_context, new_context)
                Process.put(:step_summaries, Map.put(Process.get(:step_summaries, %{}), step_id, "Skipped (failed #{retry_count + 1}x)"))

                # Advance past the failed step
                new_index = step_index + 1
                Process.put(:step_index, new_index)

                if new_index >= length(step_queue) do
                  Logger.info("All steps complete (#{step_id} was skipped) — #{length(error_findings)} total findings.")
                  broadcast_step_update(ag_state, %{
                    phase: phase,
                    status: :reviewing_findings,
                    steps: build_step_broadcast(step_specs, new_index, summaries: Process.get(:step_summaries, %{})),
                    findings: error_findings,
                    step_results: new_context
                  })
                  maybe_schedule_slow_run_advance()
                else
                  next_step_id = Enum.at(step_queue, new_index)
                  Logger.info("Skipped #{step_id}, advancing to: #{next_step_id}")
                  broadcast_step_update(ag_state, %{
                    phase: phase,
                    status: :step_mode,
                    steps: build_step_broadcast(step_specs, new_index, summaries: Process.get(:step_summaries, %{})),
                    findings: error_findings,
                    step_results: new_context
                  })
                  maybe_schedule_slow_run_advance()
                end

                {:noreply, state}
              end
            end

          success ->
            {step_result, new_findings} = case success do
              {:ok, data, findings} when is_list(findings) ->
                Logger.info("Step #{step_id} complete — #{length(findings)} finding(s)")
                {data, findings}
              {:ok, data} ->
                Logger.info("Step #{step_id} complete — no findings")
                {data, []}
            end

            # Sanity check: local LLM reviews the result for false positives
            case run_sanity_check(step_id, step_result) do
              {:fail, review} ->
                # Convert to error — existing retry logic handles it
                handle_step_task_result(
                  {:error, "Sanity check failed: #{review}"},
                  meta, state)

              :pass ->

            for f <- new_findings do
              Logger.info("  #{f.type}: #{f.details}")
            end

            maybe_persist_step(phase, step_id, step_index, step_result, new_findings)

            new_context = Map.put(step_context, step_id, step_result)
            all_findings = step_findings ++ new_findings
            new_index = step_index + 1

            summary = summarize_step_findings(new_findings)
            if summary, do: Process.put(:step_summaries, Map.put(Process.get(:step_summaries, %{}), step_id, summary))

            Process.put(:step_context, new_context)
            Process.put(:step_findings, all_findings)
            Process.put(:step_index, new_index)

            if new_index >= length(step_queue) do
              Logger.info("All #{length(step_queue)} steps complete — #{length(all_findings)} total findings. Awaiting review.")
              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :reviewing_findings,
                steps: build_step_broadcast(step_specs, new_index, summaries: Process.get(:step_summaries, %{})),
                findings: all_findings,
                step_results: new_context
              })

              maybe_schedule_slow_run_advance()
              {:noreply, state}
            else
              next_step_id = Enum.at(step_queue, new_index)
              Logger.info("Awaiting approval for step: #{next_step_id}")

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, new_index, summaries: Process.get(:step_summaries, %{})),
                findings: all_findings,
                step_results: new_context
              })

              maybe_schedule_slow_run_advance()
              {:noreply, state}
            end

            end # case run_sanity_check :pass
        end
      end

      def handle_cast({:approve_step, _step_id}, state) do
        Logger.debug("#{__MODULE__} received :approve_step but agent not active")
        {:noreply, state}
      end

      # ── Substep approval: run the next substep within an expanded parent step ──
      defp handle_substep_approval(step_id, ag_state, state) do
        # Guard: don't start a new substep if one is already running async
        if Process.get(:step_running_task) != nil do
          Logger.warning("#{__MODULE__} step task already running, ignoring approve_step for substep #{step_id}")
          {:noreply, state}
        else
          handle_substep_approval_inner(step_id, ag_state, state)
        end
      end

      defp handle_substep_approval_inner(step_id, ag_state, state) do
        parent_id = Process.get(:substep_parent_id)
        substep_queue = Process.get(:substep_queue)
        substep_index = Process.get(:substep_index)
        substep_context = Process.get(:substep_context)
        substep_findings = Process.get(:substep_findings)
        substep_specs = Process.get(:substep_specs)

        # Top-level state
        step_queue = Process.get(:step_queue)
        step_index = Process.get(:step_index)
        step_context = Process.get(:step_context)
        step_findings = Process.get(:step_findings)
        phase = Process.get(:step_phase)
        step_specs = Process.get(:step_specs)

        current_substep_id = Enum.at(substep_queue, substep_index)

        if current_substep_id != step_id do
          Logger.warning("#{__MODULE__} substep mismatch: expected #{current_substep_id}, got #{step_id}")
          {:noreply, state}
        else
          # Check if any upstream substep was skipped — if so, auto-skip this one
          # to prevent cascading :badkey crashes when accessing previous results
          upstream_skipped = Enum.any?(substep_context, fn {_k, v} ->
            is_map(v) and Map.get(v, :status) == :skipped
          end)

          if upstream_skipped do
            Logger.warning("Substep #{step_id} auto-skipped: upstream substep was skipped")

            # Pre-set retry count to max so handle_substep_task_result skips immediately
            Process.put({:step_retries, step_id}, @max_step_retries)

            handle_substep_task_result({:error, "upstream substep failed"},
              %{step_id: step_id, phase: phase, parent_id: parent_id,
                substep_index: substep_index, substep_context: substep_context,
                substep_findings: substep_findings, substep_specs: substep_specs,
                substep_queue: substep_queue,
                step_queue: step_queue, step_index: step_index,
                step_context: step_context, step_findings: step_findings,
                step_specs: step_specs, ag_state: ag_state,
                step_start_time: System.monotonic_time(:millisecond)},
              state)
          else
          # Broadcast substep as :running
          broadcast_step_update(ag_state, %{
            phase: phase,
            status: :step_mode,
            steps: build_step_broadcast(step_specs, step_index,
              parent_id: parent_id, substep_specs: substep_specs,
              substep_index: substep_index, running: true, summaries: Process.get(:step_summaries, %{})),
            findings: step_findings,
            step_results: step_context
          })

          Logger.info("Running substep #{substep_index + 1}/#{length(substep_queue)}: #{step_id} (parent: #{parent_id})")

          # Set up stream callback (built in GenServer, passed to Task)
          stream_cb = stream_callback_for_step(step_id, phase)

          # Substeps receive merged context: top-level step_context + substep_context
          merged_context = Map.merge(step_context, substep_context)
          curated_context = curate_context(step_id, phase, merged_context)

          substep_start_time = System.monotonic_time(:millisecond)

          # Snapshot process dict keys the Task will need
          pdict_snapshot = %{
            step_tidbit_state: Process.get(:step_tidbit_state),
            step_run_id: Process.get(:step_run_id),
            visual_capture_pid: Process.get(:visual_capture_pid)
          }

          meta = %{
            step_id: step_id, phase: phase, parent_id: parent_id,
            substep_index: substep_index, substep_context: substep_context,
            substep_findings: substep_findings, substep_specs: substep_specs,
            substep_queue: substep_queue,
            step_queue: step_queue, step_index: step_index,
            step_context: step_context, step_findings: step_findings,
            step_specs: step_specs, ag_state: ag_state,
            step_start_time: substep_start_time
          }

          # Spawn the substep execution in a Task so the GenServer stays responsive
          task = spawn_task_nolink(fn ->
            # Seed the Task's process dict from snapshot
            for {k, v} <- pdict_snapshot, not is_nil(v), do: Process.put(k, v)
            Process.put(:step_stream_callback, stream_cb)

            result = try do
              execute_step(step_id, phase, curated_context)
            catch
              kind, reason ->
                Logger.error("Substep #{step_id} crashed: #{inspect(kind)} #{inspect(reason)}")
                {:error, {kind, reason}}
            end

            writeback = %{visual_capture_pid: Process.get(:visual_capture_pid)}
            {:step_result, result, writeback}
          end)

          # Track the task
          tasks = Process.get(:background_tasks, %{})
          Process.put(:background_tasks, Map.put(tasks, task.ref, {:substep_task, meta}))
          Process.put(:step_running_task, task)

          {:noreply, state}
          end # upstream_skipped else
        end
      end

      # ── Handle substep task result (extracted from inline case) ──
      defp handle_substep_task_result(result, meta, state) do
        %{step_id: step_id, phase: phase, parent_id: parent_id,
          substep_index: substep_index, substep_context: substep_context,
          substep_specs: substep_specs, substep_queue: substep_queue,
          step_queue: step_queue, step_index: step_index,
          step_context: step_context, step_findings: step_findings,
          step_specs: step_specs, ag_state: ag_state,
          step_start_time: step_start_time} = meta

        # Record substep duration
        substep_elapsed_ms = System.monotonic_time(:millisecond) - step_start_time
        Process.put(:step_timings, Map.put(step_timings(), step_id, substep_elapsed_ms))

        case result do
          {:fatal_error, reason} ->
            Logger.error("FATAL substep error #{step_id} (parent: #{parent_id}) in #{phase}: #{inspect(reason)} — aborting phase")

            # Stop visual capture if running
            case Process.get(:visual_capture_pid) do
              pid when is_pid(pid) -> send(pid, :stop); Process.delete(:visual_capture_pid)
              _ -> :ok
            end

            abort_findings = step_findings ++ [%{type: :error, file: "—",
              details: "FATAL: Substep #{step_id} aborted phase #{phase}: #{String.slice(inspect(reason), 0, 200)}"}]

            broadcast_step_update(ag_state, %{
              phase: phase,
              status: :phase_aborted,
              steps: build_step_broadcast(step_specs, step_index, error: true, summaries: Process.get(:step_summaries, %{})),
              findings: abort_findings,
              step_results: step_context,
              abort_reason: inspect(reason),
              error_step: step_id
            })

            clear_step_state()
            Process.put(:slow_run, false)
            Process.put(:phase_abort_reason, reason)

            agent_state = ag_state
              |> append_to_history(phase, input: "fatal_error", output: inspect(reason),
                   notes: "Phase #{phase} aborted at substep #{step_id} (parent: #{parent_id})")
              |> Map.put(:loop_phase, :adapt)

            {:ok, new_state} = save_state(agent_state)
            GenServer.cast(self(), :nudge)
            {:noreply, new_state}

          {:error, {:rate_limited, resets_at}} ->
            # Rate limit on substep: same backoff + stop logic as top-level steps
            rl_key = {:rate_limit_retries, step_id}
            rl_count = Process.get(rl_key, 0)

            if rl_count < @max_rate_limit_retries do
              Process.put(rl_key, rl_count + 1)
              delay = @rate_limit_base_delay_ms * :math.pow(2, rl_count) |> round()
              delay_str = "#{div(delay, 60_000)}m#{rem(div(delay, 1000), 60)}s"
              Logger.warning("Rate limited on substep #{step_id}, backing off #{delay_str}")

              rl_findings = step_findings ++ [%{type: :warning, file: "—",
                details: "Rate limited on substep (attempt #{rl_count + 1}), backing off #{delay_str}"}]
              Process.put(:step_findings, rl_findings)
              Process.put(:step_summaries, Map.put(Process.get(:step_summaries, %{}), step_id,
                "Rate limited — retry in #{delay_str}"))

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, step_index,
                  parent_id: parent_id, substep_specs: substep_specs,
                  substep_index: substep_index, running: true, summaries: Process.get(:step_summaries, %{})),
                findings: rl_findings,
                step_results: Map.put(step_context, parent_id, substep_context)
              })

              Process.send_after(self(), {:auto_retry_step, step_id}, delay)
              {:noreply, state}
            else
              Logger.error("Rate limited #{rl_count + 1} times on substep #{step_id} — stopping agent loop")
              case tidbit() do
                %Memelex.TidBit{data: %Agent{config: config}} = t ->
                  new_config = Map.put(config || %{}, "speed", "stopped")
                  Memelex.My.Wiki.modify(t, %{agent_config: new_config})
                _ -> :ok
              end
              Process.put(:slow_run, false)

              error_result = %{status: :rate_limited, resets_at: resets_at, attempts: rl_count + 1}
              maybe_persist_step(phase, step_id, substep_index, error_result, step_findings)
              {:noreply, state}
            end

          {:error, reason} ->
            retry_key = {:step_retries, step_id}
            retry_count = Process.get(retry_key, 0)

            if retry_count < @max_step_retries do
              Process.put(retry_key, retry_count + 1)
              Logger.warning("Substep #{step_id} failed (attempt #{retry_count + 1}/#{@max_step_retries + 1}), retrying in 3s: #{inspect(reason)}")

              retry_findings = step_findings ++ [%{type: :warning, file: "—",
                details: "Substep #{step_id} failed (attempt #{retry_count + 1}), retrying: #{String.slice(inspect(reason), 0, 100)}"}]
              Process.put(:step_findings, retry_findings)
              Process.put(:step_summaries, Map.put(Process.get(:step_summaries, %{}), step_id,
                "Retry #{retry_count + 1}/#{@max_step_retries + 1}"))

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, step_index,
                  parent_id: parent_id, substep_specs: substep_specs,
                  substep_index: substep_index, running: true, summaries: Process.get(:step_summaries, %{})),
                findings: retry_findings,
                step_results: Map.put(step_context, parent_id, substep_context)
              })

              Process.send_after(self(), {:auto_retry_step, step_id}, 3_000)
              {:noreply, state}
            else
              Logger.error("Substep #{step_id} failed after #{retry_count + 1} attempts — skipping: #{inspect(reason)}")
              error_findings = step_findings ++ [%{type: :error, file: "—", details: "Substep #{step_id} failed after #{retry_count + 1} attempts (skipped): #{String.slice(inspect(reason), 0, 200)}"}]
              error_result = %{status: :skipped, error: inspect(reason), attempts: retry_count + 1}

              maybe_persist_step(phase, step_id, substep_index, error_result, error_findings)
              Process.put(:step_findings, error_findings)
              Process.put(:step_summaries, Map.put(Process.get(:step_summaries, %{}), step_id, "Skipped (failed #{retry_count + 1}x)"))

              new_substep_ctx = Map.put(substep_context, step_id, error_result)
              Process.put(:substep_context, new_substep_ctx)

              # Advance past the failed substep instead of halting
              new_substep_index = substep_index + 1
              Process.put(:substep_index, new_substep_index)
              new_top_context = Map.put(step_context, parent_id, new_substep_ctx)
              Process.put(:step_context, new_top_context)

              if new_substep_index >= length(substep_queue) do
                Logger.info("All substeps of #{parent_id} complete (#{step_id} was skipped)")

                # Preserve substep specs for post-completion browsing
                completed_subs = Process.get(:completed_substeps_info, %{})
                Process.put(:completed_substeps_info, Map.put(completed_subs, parent_id, substep_specs))

                Process.delete(:substep_parent_id)
                Process.delete(:substep_queue)
                Process.delete(:substep_specs)
                Process.delete(:substep_index)
                Process.delete(:substep_context)
                Process.delete(:substep_findings)

                new_top_index = step_index + 1
                Process.put(:step_index, new_top_index)

                if new_top_index >= length(step_queue) do
                  broadcast_step_update(ag_state, %{
                    phase: phase,
                    status: :reviewing_findings,
                    steps: build_step_broadcast(step_specs, new_top_index, summaries: Process.get(:step_summaries, %{})),
                    findings: error_findings,
                    step_results: new_top_context
                  })
                  maybe_schedule_slow_run_advance()
                else
                  broadcast_step_update(ag_state, %{
                    phase: phase,
                    status: :step_mode,
                    steps: build_step_broadcast(step_specs, new_top_index, summaries: Process.get(:step_summaries, %{})),
                    findings: error_findings,
                    step_results: new_top_context
                  })
                  maybe_schedule_slow_run_advance()
                end
              else
                next_substep_id = Enum.at(substep_queue, new_substep_index)
                Logger.info("Skipped substep #{step_id}, advancing to: #{next_substep_id}")
                broadcast_step_update(ag_state, %{
                  phase: phase,
                  status: :step_mode,
                  steps: build_step_broadcast(step_specs, step_index,
                    parent_id: parent_id, substep_specs: substep_specs,
                    substep_index: new_substep_index, summaries: Process.get(:step_summaries, %{})),
                  findings: error_findings,
                  step_results: new_top_context
                })
                maybe_schedule_slow_run_advance()
              end

              {:noreply, state}
            end

          success ->
            {substep_result, new_findings} = case success do
              {:ok, data, findings} when is_list(findings) ->
                Logger.info("Substep #{step_id} complete — #{length(findings)} finding(s)")
                {data, findings}
              {:ok, data} ->
                Logger.info("Substep #{step_id} complete — no findings")
                {data, []}
            end

            # Sanity check: local LLM reviews the result for false positives
            case run_sanity_check(step_id, substep_result) do
              {:fail, review} ->
                handle_substep_task_result(
                  {:error, "Sanity check failed: #{review}"},
                  meta, state)

              :pass ->

            for f <- new_findings do
              Logger.info("  #{f.type}: #{f.details}")
            end

            maybe_persist_step(phase, step_id, substep_index, substep_result, new_findings)

            summary = summarize_step_findings(new_findings)
            if summary, do: Process.put(:step_summaries, Map.put(Process.get(:step_summaries, %{}), step_id, summary))

            new_substep_ctx = Map.put(substep_context, step_id, substep_result)
            all_findings = step_findings ++ new_findings
            new_substep_index = substep_index + 1

            Process.put(:substep_context, new_substep_ctx)
            Process.put(:substep_findings, new_findings)
            Process.put(:step_findings, all_findings)
            Process.put(:substep_index, new_substep_index)

            new_top_context = Map.put(step_context, parent_id, new_substep_ctx)
            Process.put(:step_context, new_top_context)

            if new_substep_index >= length(substep_queue) do
              Logger.info("All #{length(substep_queue)} substeps of #{parent_id} complete")

              # Preserve substep specs for post-completion browsing
              completed_subs = Process.get(:completed_substeps_info, %{})
              Process.put(:completed_substeps_info, Map.put(completed_subs, parent_id, substep_specs))

              Process.delete(:substep_parent_id)
              Process.delete(:substep_queue)
              Process.delete(:substep_specs)
              Process.delete(:substep_index)
              Process.delete(:substep_context)
              Process.delete(:substep_findings)

              new_top_index = step_index + 1
              Process.put(:step_index, new_top_index)

              if new_top_index >= length(step_queue) do
                Logger.info("All #{length(step_queue)} steps complete — #{length(all_findings)} total findings. Awaiting review.")
                broadcast_step_update(ag_state, %{
                  phase: phase,
                  status: :reviewing_findings,
                  steps: build_step_broadcast(step_specs, new_top_index, summaries: Process.get(:step_summaries, %{})),
                  findings: all_findings,
                  step_results: new_top_context
                })
                maybe_schedule_slow_run_advance()
              else
                next_step_id = Enum.at(step_queue, new_top_index)
                Logger.info("Parent #{parent_id} complete. Awaiting approval for step: #{next_step_id}")
                broadcast_step_update(ag_state, %{
                  phase: phase,
                  status: :step_mode,
                  steps: build_step_broadcast(step_specs, new_top_index, summaries: Process.get(:step_summaries, %{})),
                  findings: all_findings,
                  step_results: new_top_context
                })
                maybe_schedule_slow_run_advance()
              end

              {:noreply, state}
            else
              next_substep_id = Enum.at(substep_queue, new_substep_index)
              Logger.info("Awaiting approval for substep: #{next_substep_id}")

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, step_index,
                  parent_id: parent_id, substep_specs: substep_specs,
                  substep_index: new_substep_index, summaries: Process.get(:step_summaries, %{})),
                findings: all_findings,
                step_results: new_top_context
              })

              maybe_schedule_slow_run_advance()
              {:noreply, state}
            end

            end # case run_sanity_check :pass (substep)
        end
      end

      # Toggle slow-run mode: auto-advance steps with a delay
      def handle_cast(:toggle_slow_run, %Memelex.TidBit{data: %Agent{status: :active}} = state) do
        current = Process.get(:slow_run, false)
        new_val = !current
        Process.put(:slow_run, new_val)
        Logger.info("Slow-run mode #{if new_val, do: "enabled (5s delay)", else: "disabled"}")

        # If we just enabled it and there's a step awaiting, kick it off
        if new_val, do: maybe_schedule_slow_run_advance()
        {:noreply, state}
      end

      def handle_cast(:toggle_slow_run, state) do
        Logger.debug("#{__MODULE__} received :toggle_slow_run but agent not active")
        {:noreply, state}
      end

      def handle_info(:slow_run_advance, %Memelex.TidBit{data: %Agent{status: :active}} = state) do
        if Process.get(:slow_run, false) do
          # If a step task is currently running async, wait for it to finish
          if Process.get(:step_running_task) != nil do
            Process.send_after(self(), :slow_run_advance, 2_000)
            {:noreply, state}
          else
          step_queue = Process.get(:step_queue)
          step_index = Process.get(:step_index)
          substep_queue = Process.get(:substep_queue)
          substep_index = Process.get(:substep_index)

          cond do
            # In substep mode — advance substep
            substep_queue != nil and substep_index != nil and substep_index < length(substep_queue) ->
              next_id = Enum.at(substep_queue, substep_index)
              Logger.info("Slow-run: auto-approving substep #{next_id}")
              handle_cast({:approve_step, next_id}, state)

            # In step mode — advance step
            step_queue != nil and step_index != nil and step_index < length(step_queue) ->
              next_id = Enum.at(step_queue, step_index)
              Logger.info("Slow-run: auto-approving step #{next_id}")
              handle_cast({:approve_step, next_id}, state)

            # All steps done, reviewing findings — auto-finish
            step_queue != nil and step_index != nil and step_index >= length(step_queue) ->
              Logger.info("Slow-run: auto-finishing phase")
              handle_cast(:finish_phase, state)

            # Not in step mode yet — nudge to enter step mode, then schedule next advance
            step_queue == nil ->
              Logger.info("Slow-run: not in step mode, sending nudge")
              GenServer.cast(self(), :nudge)
              {:noreply, state}

            true ->
              {:noreply, state}
          end
          end # end of step_running_task guard else
        else
          {:noreply, state}
        end
      end

      def handle_info(:slow_run_advance, state), do: {:noreply, state}

      # Auto-retry: triggered by Process.send_after when a step fails with retries remaining
      def handle_info({:auto_retry_step, step_id}, %Memelex.TidBit{data: %Agent{status: :active}} = state) do
        Logger.info("Auto-retrying step: #{step_id}")
        handle_cast({:retry_step, step_id}, state)
      end

      def handle_info({:auto_retry_step, _step_id}, state), do: {:noreply, state}

      defp maybe_schedule_slow_run_advance do
        if Process.get(:slow_run, false) do
          # New model: check :run_speed process dict first, fall back to old config
          speed = Process.get(:run_speed) || get_agent_speed()
          case speed do
            # Walk = auto-advance with visibility delay
            :walk -> Process.send_after(self(), :slow_run_advance, 3_000)
            # Run = full speed auto-advance
            :run -> Process.send_after(self(), :slow_run_advance, 0)
            # Sprint = same as run (legacy compat)
            :sprint -> Process.send_after(self(), :slow_run_advance, 0)
            _ -> :ok
          end
        end
      end

      # Retry step: re-run the failed step (same index, same context)
      def handle_cast({:retry_step, step_id}, %Memelex.TidBit{data: %Agent{status: :active}} = state) do
        if Process.get(:substep_parent_id) do
          # Substep retry: check against current substep
          current = Enum.at(Process.get(:substep_queue) || [], Process.get(:substep_index) || 0)
          if current == step_id do
            Logger.info("Retrying substep: #{step_id}")
            handle_cast({:approve_step, step_id}, state)
          else
            Logger.warning("#{__MODULE__} substep retry mismatch: expected #{current}, got #{step_id}")
            {:noreply, state}
          end
        else
          current_step_id = Enum.at(Process.get(:step_queue) || [], Process.get(:step_index) || 0)
          if current_step_id == step_id do
            Logger.info("Retrying step: #{step_id}")
            handle_cast({:approve_step, step_id}, state)
          else
            Logger.warning("#{__MODULE__} retry mismatch: expected #{current_step_id}, got #{step_id}")
            {:noreply, state}
          end
        end
      end

      # Skip step: advance without executing (or kill running task and advance)
      def handle_cast({:skip_step, step_id}, %Memelex.TidBit{data: %Agent{status: :active} = ag_state} = state) do
        step_queue = Process.get(:step_queue)
        step_index = Process.get(:step_index)
        step_specs = Process.get(:step_specs)
        phase = Process.get(:step_phase)

        current_id = if step_queue, do: Enum.at(step_queue, step_index)

        if current_id == step_id do
          # If the step is currently running async, kill the task first
          kill_running_step_task()
          Logger.info("Skipping step: #{step_id}")
          step_context = Process.get(:step_context, %{})
          step_findings = Process.get(:step_findings, [])
          summaries = Process.get(:step_summaries, %{})
          new_summaries = Map.put(summaries, step_id, "(skipped)")
          new_index = step_index + 1

          Process.put(:step_index, new_index)
          Process.put(:step_summaries, new_summaries)
          Process.put(:step_context, Map.put(step_context, step_id, :skipped))

          if new_index >= length(step_queue) do
            broadcast_step_update(ag_state, %{
              phase: phase, status: :awaiting_review,
              steps: build_step_broadcast(step_specs, new_index, summaries: new_summaries),
              findings: step_findings,
              step_results: Process.get(:step_context, %{})
            })
          else
            broadcast_step_update(ag_state, %{
              phase: phase, status: :step_mode,
              steps: build_step_broadcast(step_specs, new_index, summaries: new_summaries),
              findings: step_findings,
              step_results: Process.get(:step_context, %{})
            })
            maybe_schedule_slow_run_advance()
          end
          {:noreply, state}
        else
          Logger.warning("#{__MODULE__} skip mismatch: expected #{current_id}, got #{step_id}")
          {:noreply, state}
        end
      end

      def handle_cast({:skip_step, _step_id}, state), do: {:noreply, state}

      # Restart from step: rewind to a previous step, clearing everything after it.
      # The step at the target index becomes :awaiting, all subsequent steps reset to :pending.
      # Context/findings/summaries for the target step and after are cleared.
      def handle_cast({:restart_from_step, target_step_id}, %Memelex.TidBit{data: %Agent{status: :active} = ag_state} = state) do
        step_queue = Process.get(:step_queue, [])
        step_specs = Process.get(:step_specs, [])
        phase = Process.get(:step_phase) || ag_state.loop_phase

        target_index = Enum.find_index(step_queue, &(&1 == target_step_id))

        if target_index == nil do
          Logger.warning("restart_from_step: #{target_step_id} not found in step queue")
          {:noreply, state}
        else
          # Kill any running task
          kill_running_step_task()

          # Clear substep state if we're rewinding past a substep parent
          if Process.get(:substep_parent_id) do
            Process.delete(:substep_parent_id)
            Process.delete(:substep_queue)
            Process.delete(:substep_specs)
            Process.delete(:substep_index)
            Process.delete(:substep_context)
            Process.delete(:substep_findings)
            Process.delete(:completed_substeps_info)
          end

          # Clear context/summaries/timings for target step and everything after
          steps_to_clear = Enum.drop(step_queue, target_index)
          step_context = Process.get(:step_context, %{})
          step_summaries = Process.get(:step_summaries, %{})
          step_timings = Process.get(:step_timings, %{})

          new_context = Map.drop(step_context, steps_to_clear)
          new_summaries = Map.drop(step_summaries, steps_to_clear)
          new_timings = Map.drop(step_timings, steps_to_clear)

          # Reset findings to only include findings from steps before target
          # (we can't easily separate per-step findings from the flat list, so keep all)

          Process.put(:step_index, target_index)
          Process.put(:step_context, new_context)
          Process.put(:step_summaries, new_summaries)
          Process.put(:step_timings, new_timings)

          Logger.info("Restarting from step #{target_index}: #{target_step_id} (cleared #{length(steps_to_clear)} steps)")

          # Broadcast — target step is :awaiting, everything after is :pending
          broadcast_step_update(ag_state, %{
            phase: phase,
            status: :step_mode,
            steps: build_step_broadcast(step_specs, target_index, summaries: new_summaries),
            findings: Process.get(:step_findings, []),
            step_results: new_context
          })

          {:noreply, state}
        end
      end

      # Finish phase: called after user reviews findings
      def handle_cast(:finish_phase, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase} = ag_state} = state) do
        step_context = Process.get(:step_context)
        step_findings = Process.get(:step_findings)

        if step_context == nil do
          Logger.warning("#{__MODULE__} received :finish_phase but not in step mode")
          {:noreply, state}
        else
          Logger.info("Findings reviewed — finalizing #{phase} phase")
          maybe_persist_phase_summary(phase, step_context, step_findings || [])
          finalize_phase_from_steps(phase, ag_state, state, step_context, step_findings || [])
        end
      end

      def handle_cast(:finish_phase, state) do
        Logger.debug("#{__MODULE__} received :finish_phase but agent not active")
        {:noreply, state}
      end

      # Start over: reset agent to perceive, clean up any in-progress step state.
      # Preserves goals, notes, config, and run_policy — only clears transient cycle state.
      def handle_cast(:start_over, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase} = ag_state} = state) do
        Logger.info("Start over requested — current phase: #{phase}")

        # Kill any running async step task
        kill_running_step_task()

        clear_step_state()
        Process.delete(:cycle_run_id)
        Process.delete(:slow_run)
        Process.delete(:completed_background_tasks)

        # Preserve goals, notes, config, run_policy. Clear transient cycle state + history.
        agent_state = %{ag_state |
          loop_phase: :perceive,
          percepts: [],
          plans: [],
          results: [],
          evaluation: [],
          history: [],
          chat_history: [],
          chat_read_index: 0,
          plan_state: Agent.gen_plan_state()
        }
        {:ok, new_t_state} = save_state(agent_state)

        Logger.info("Reset to perceive — goals/notes/config preserved, history cleared")
        {:noreply, new_t_state}
      end

      def handle_cast(:start_over, %Memelex.TidBit{data: %Agent{status: :inactive}} = state) do
        Logger.debug("#{__MODULE__} received :start_over but agent is inactive")
        {:noreply, state}
      end

      def handle_cast({:force_phase, phase}, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: current} = ag_state} = state)
          when phase in [:perceive, :plan, :act, :adapt, :calibrate] do
        Logger.info("Force phase requested: #{phase} (was: #{current})")
        kill_running_step_task()
        clear_step_state()
        agent_state = %{ag_state | loop_phase: phase}
        {:ok, new_state} = save_state(agent_state)
        GenServer.cast(self(), :nudge)
        {:noreply, new_state}
      end

      def handle_cast({:force_phase, _phase}, state) do
        Logger.debug("#{__MODULE__} received :force_phase but agent is not active")
        {:noreply, state}
      end

      # Force full replan: delete all plan files and go to plan phase.
      # This triggers the full executive → strategic → tactical cascade.
      def handle_cast(:force_replan, %Memelex.TidBit{data: %Agent{status: :active} = ag_state} = state) do
        Logger.info("Force replan requested — deleting plan files and entering plan phase")
        kill_running_step_task()
        clear_step_state()

        # Delete plan files so decide_plan_strategy triggers full cascade.
        # Agents define their own plan paths — use wildcard on the log dir.
        case step_log_dir() do
          nil -> :ok
          dir ->
            base = Path.dirname(dir)
            for pattern <- ["executive_plan*.md", "strategic_plan*.md", "tactical_plan*.md"] do
              Path.wildcard(Path.join(base, pattern))
              |> Enum.each(&File.rm/1)
            end
            Logger.info("Deleted plan files from #{base}")
        end

        agent_state = %{ag_state | loop_phase: :plan}
        {:ok, new_state} = save_state(agent_state)
        {:noreply, new_state}
      end

      def handle_cast(:force_replan, state) do
        Logger.debug("#{__MODULE__} received :force_replan but agent is not active")
        {:noreply, state}
      end

      def handle_cast(:skip_phase, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase} = ag_state} = state) do
        next = next_phase(phase)
        Logger.info("Skipping phase #{phase} → #{next}")
        kill_running_step_task()
        clear_step_state()
        agent_state = %{ag_state | loop_phase: next}
        {:ok, new_state} = save_state(agent_state)
        GenServer.cast(self(), :nudge)
        {:noreply, new_state}
      end

      def handle_cast(:skip_phase, state) do
        Logger.debug("#{__MODULE__} received :skip_phase but agent is not active")
        {:noreply, state}
      end

      # Atomic nudge for non-step-mode agents (original behaviour)
      defp nudge_atomic(:perceive, ag_state, state) do
        case handle_phase_result(perceive(state), :perceive, ag_state, state) do
          {:ok, percepts, notes} ->
            record_phase_success(:perceive)
            {percepts, ag_state} = inject_chat_percepts(percepts, ag_state)
            percepts = inject_background_task_percepts(percepts)
            Logger.info "finished perceiving... #{inspect percepts}"
            agent_state = %{ag_state|percepts: percepts, loop_phase: :plan}
              |> append_to_history(:perceive, input: ag_state.evaluation, output: percepts, notes: notes)
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(:perceive, ag_state.evaluation, percepts)
            if should_auto_continue?(ag_state, :perceive), do: schedule_work_loop(nil)
            {:noreply, new_t_state}

          {:error, reason} ->
            Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
            unless record_phase_failure(:perceive) do
              if should_auto_continue?(ag_state, :perceive), do: schedule_work_loop(nil)
            end
            {:noreply, state}
        end
      end

      defp nudge_atomic(:plan, ag_state, state) do
        case handle_phase_result(plan(state), :plan, ag_state, state) do
          {:ok, plans, notes} ->
            record_phase_success(:plan)
            agent_state = %{ag_state|plans: plans, loop_phase: :act}
              |> append_to_history(:plan, input: ag_state.percepts, output: plans, notes: notes)
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(:plan, ag_state.percepts, plans)
            if should_auto_continue?(ag_state, :plan), do: schedule_work_loop(nil)
            {:noreply, new_t_state}

          {:error, reason} ->
            Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
            unless record_phase_failure(:plan) do
              if should_auto_continue?(ag_state, :plan), do: schedule_work_loop(nil)
            end
            {:noreply, state}
        end
      end

      defp nudge_atomic(:act, ag_state, state) do
        case handle_phase_result(act(state), :act, ag_state, state) do
          {:ok, results, notes} ->
            record_phase_success(:act)
            agent_state = %{ag_state|results: results, loop_phase: :adapt}
              |> append_to_history(:act, input: ag_state.plans, output: results, notes: notes)
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(:act, ag_state.plans, results)
            if should_auto_continue?(ag_state, :act), do: schedule_work_loop(nil)
            {:noreply, new_t_state}

          {:error, reason} ->
            Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
            unless record_phase_failure(:act) do
              if should_auto_continue?(ag_state, :act), do: schedule_work_loop(nil)
            end
            {:noreply, state}
        end
      end

      defp nudge_atomic(:adapt, ag_state, state) do
        case handle_phase_result(adapt(state), :adapt, ag_state, state) do
          {:ok, evaluation, notes} ->
            record_phase_success(:adapt)
            new_config = increment_cycle_count(ag_state.config)
            ag_state = %{ag_state | config: new_config}
            next = if should_calibrate?(ag_state), do: :calibrate, else: :perceive
            agent_state = %{ag_state|evaluation: evaluation, loop_phase: next}
              |> append_to_history(:adapt, input: ag_state.results, output: evaluation, notes: notes)
            Process.delete(:cycle_run_id)
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(:adapt, ag_state.results, evaluation)
            if next == :calibrate do
              if Map.get(ag_state.run_policy || %{}, :calibrate, :auto) == :auto, do: schedule_work_loop(nil, :calibrate)
            else
              if should_auto_continue?(ag_state, :adapt), do: schedule_work_loop(nil, next)
            end
            {:noreply, new_t_state}

          {:error, reason} ->
            Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
            unless record_phase_failure(:adapt) do
              if should_auto_continue?(ag_state, :adapt), do: schedule_work_loop(nil, :perceive)
            end
            {:noreply, state}
        end
      end

      defp nudge_atomic(:calibrate, ag_state, state) do
        case handle_phase_result(calibrate(state), :calibrate, ag_state, state) do
          {:ok, evaluation, notes} ->
            record_phase_success(:calibrate)
            agent_state = %{ag_state|evaluation: evaluation, loop_phase: :perceive}
              |> append_to_history(:calibrate, input: ag_state.evaluation, output: evaluation, notes: notes)
            Process.delete(:cycle_run_id)
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(:calibrate, ag_state.evaluation, evaluation)
            if should_auto_continue?(ag_state, :calibrate), do: schedule_work_loop(nil, :perceive)
            {:noreply, new_t_state}

          {:error, reason} ->
            Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
            unless record_phase_failure(:calibrate) do
              if should_auto_continue?(ag_state, :calibrate), do: schedule_work_loop(nil, :perceive)
            end
            {:noreply, state}
        end
      end

      # Finalize a phase after all steps complete — calls the phase callback with step context
      defp finalize_phase_from_steps(phase, ag_state, tidbit_state, step_context, _step_findings) do
        # Store step_context in process dictionary so phase callback can access it
        Process.put(:finalize_step_context, step_context)

        # Call the standard phase callback (perceive/plan/act/adapt/calibrate) which serves as finalizer
        result = case phase do
          :perceive -> perceive(tidbit_state)
          :plan -> plan(tidbit_state)
          :act -> act(tidbit_state)
          :adapt -> adapt(tidbit_state)
          :calibrate -> calibrate(tidbit_state)
        end

        # Merge any state mutations that steps wrote to :step_tidbit_state
        # (e.g. update_plan_tier, add_note, set_goals) back into ag_state
        # before clear_step_state destroys it.
        ag_state = case Process.get(:step_tidbit_state) do
          %Memelex.TidBit{data: %Agent{} = updated} ->
            %{ag_state |
              plan_state: updated.plan_state,
              notes: updated.notes,
              goals: updated.goals,
              config: updated.config
            }
          _ -> ag_state
        end

        Process.delete(:finalize_step_context)
        clear_step_state()
        # Clear LLM probe cache on phase transition so the next phase gets a fresh probe
        Process.delete(:llm_probe_cache)

        case handle_phase_result(result, phase, ag_state, tidbit_state) do
          {:ok, output, notes} ->
            record_phase_success(phase)
            Logger.info("Phase #{phase} finalized — transitioning to next phase")

            {output, ag_state} = if phase == :perceive do
              {percepts, ag} = inject_chat_percepts(output, ag_state)
              {inject_background_task_percepts(percepts), ag}
            else
              {output, ag_state}
            end

            {agent_state, next} = case phase do
              :perceive -> {%{ag_state | percepts: output, loop_phase: :plan}, :plan}
              :plan -> {%{ag_state | plans: output, loop_phase: :act}, :act}
              :act -> {%{ag_state | results: output, loop_phase: :adapt}, :adapt}
              :adapt ->
                # Increment cycle_count in config
                new_config = increment_cycle_count(ag_state.config)
                ag_state = %{ag_state | config: new_config}
                # If adapt produced updated plans (e.g. completed tasks removed), carry them forward
                updated_plans = case output do
                  [%{updated_plans: plans}] when is_list(plans) -> plans
                  [%{"updated_plans" => plans}] when is_list(plans) -> plans
                  _ -> ag_state.plans
                end
                if should_calibrate?(ag_state) do
                  {%{ag_state | evaluation: output, plans: updated_plans, loop_phase: :calibrate}, :calibrate}
                else
                  {%{ag_state | evaluation: output, plans: updated_plans, loop_phase: :perceive}, :perceive}
                end
              :calibrate ->
                {%{ag_state | evaluation: output, loop_phase: :perceive}, :perceive}
            end

            input = case phase do
              :perceive -> ag_state.evaluation
              :plan -> ag_state.percepts
              :act -> ag_state.plans
              :adapt -> ag_state.results
              :calibrate -> ag_state.evaluation
            end

            agent_state = append_to_history(agent_state, phase, input: input, output: output, notes: notes)
            # Clear cycle_run_id AFTER recording it in history so adapt/calibrate entries get the run_id
            if phase in [:adapt, :calibrate], do: Process.delete(:cycle_run_id)
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(phase, input, output)
            # When adapt routes to calibrate, check calibrate's run_policy directly
            should_continue = if phase == :adapt and next == :calibrate do
              Map.get(ag_state.run_policy || %{}, :calibrate, :auto) == :auto
            else
              should_auto_continue?(ag_state, phase)
            end
            Logger.info("FINALIZE DECISION: should_continue=#{should_continue}, slow_run=#{Process.get(:slow_run, false)}, speed=#{get_agent_speed()}, next=#{next}")
            cond do
              should_continue -> schedule_work_loop(nil, next)
              Process.get(:slow_run, false) ->
                cooldown = get_cycle_cooldown()
                if next == :perceive and cooldown > 0 do
                  Logger.info("Cycle cooldown: waiting #{div(cooldown, 60_000)} minutes before next cycle")
                  Process.send_after(self(), :slow_run_advance, cooldown)
                else
                  maybe_schedule_slow_run_advance()
                end
              true -> :ok
            end
            {:noreply, new_t_state}

          {:error, reason} ->
            Logger.error("#{__MODULE__} finalize #{phase} from steps failed: #{inspect(reason)}")
            unless record_phase_failure(phase) do
              cond do
                should_auto_continue?(ag_state, phase) -> schedule_work_loop(nil, next_phase(phase))
                Process.get(:slow_run, false) -> maybe_schedule_slow_run_advance()
                true -> :ok
              end
            end
            {:noreply, tidbit_state}
        end
      rescue
        e ->
          Logger.error("#{__MODULE__} finalize #{phase} error: #{inspect(e)}")
          {:noreply, tidbit_state}
      end

      # Clean up all step/substep process dictionary keys.
      # Called from start_over and finalize_phase_from_steps.
      defp clear_step_state do
        Process.delete(:step_queue)
        Process.delete(:step_specs)
        Process.delete(:step_index)
        Process.delete(:step_context)
        Process.delete(:step_findings)
        Process.delete(:step_phase)
        Process.delete(:step_tidbit_state)
        Process.delete(:finalize_step_context)
        Process.delete(:step_run_id)
        Process.delete(:step_summaries)
        Process.delete(:step_stream_callback)
        Process.delete(:step_running_task)
        Process.delete(:substep_parent_id)
        Process.delete(:substep_queue)
        Process.delete(:substep_specs)
        Process.delete(:substep_index)
        Process.delete(:substep_context)
        Process.delete(:substep_findings)
        Process.delete(:completed_substeps_info)
        # NOTE: :cycle_run_id is NOT cleared here — it persists across all phases
        # in a cycle. It's cleared explicitly when the cycle ends (adapt→perceive)
        # or on start_over.
      end

      defp next_phase(:perceive), do: :plan
      defp next_phase(:plan), do: :act
      defp next_phase(:act), do: :adapt
      defp next_phase(:adapt), do: :calibrate
      defp next_phase(:calibrate), do: :perceive

      # Build the steps list for a step broadcast, handling both normal and substep cases.
      # opts keys: :parent_id, :substep_specs, :substep_index, :running, :error, :summaries
      defp build_step_broadcast(step_specs, current_index, opts \\ []) do
        parent_id = Keyword.get(opts, :parent_id)
        substep_specs = Keyword.get(opts, :substep_specs, [])
        substep_index = Keyword.get(opts, :substep_index, 0)
        is_running = Keyword.get(opts, :running, false)
        is_error = Keyword.get(opts, :error, false)
        summaries = Keyword.get(opts, :summaries, %{})
        completed_substeps_info = Process.get(:completed_substeps_info, %{})

        step_specs |> Enum.with_index() |> Enum.map(fn {s, i} ->
          status = cond do
            i < current_index and (Map.get(summaries, s.id) || "") |> String.starts_with?("Skipped") -> :skipped
            i < current_index and Map.get(summaries, s.id) == "(skipped)" -> :skipped
            i < current_index -> :complete
            i == current_index and parent_id != nil and s.id == parent_id -> :expanded
            i == current_index and is_running -> :running
            i == current_index and is_error -> :error
            i == current_index -> :awaiting
            true -> :pending
          end

          base = %{id: s.id, label: s.label, status: status}
          base = case Map.get(summaries, s.id) do
            nil ->
              case summarize_step_result(Map.get(Process.get(:step_context, %{}), s.id)) do
                nil -> base
                fallback -> Map.put(base, :summary, fallback)
              end
            summary -> Map.put(base, :summary, summary)
          end

          cond do
            # Active substep expansion (currently running substeps)
            s.id == parent_id and status == :expanded ->
              sub_list = substep_specs |> Enum.with_index() |> Enum.map(fn {ss, si} ->
                sub_status = cond do
                  si < substep_index -> :complete
                  si == substep_index and is_running -> :running
                  si == substep_index and is_error -> :error
                  si == substep_index -> :awaiting
                  true -> :pending
                end
                sub_base = %{id: ss.id, label: ss.label, status: sub_status}
                case Map.get(summaries, ss.id) do
                  nil ->
                    case summarize_step_result(Map.get(Process.get(:substep_context, %{}), ss.id)) do
                      nil -> sub_base
                      fallback -> Map.put(sub_base, :summary, fallback)
                    end
                  summary -> Map.put(sub_base, :summary, summary)
                end
              end)
              Map.put(base, :substeps, sub_list)

            # Completed parent with saved substep info — attach for post-completion browsing
            status in [:complete, :skipped] and Map.has_key?(completed_substeps_info, s.id) ->
              saved_specs = Map.get(completed_substeps_info, s.id)
              sub_list = Enum.map(saved_specs, fn ss ->
                sub_status = case Map.get(summaries, ss.id) do
                  "(skipped)" -> :skipped
                  _ -> :complete
                end
                sub_base = %{id: ss.id, label: ss.label, status: sub_status}
                case Map.get(summaries, ss.id) do
                  nil ->
                    ctx = Map.get(Process.get(:step_context, %{}), s.id)
                    sub_result = if is_map(ctx), do: Map.get(ctx, ss.id), else: nil
                    case summarize_step_result(sub_result) do
                      nil -> sub_base
                      fallback -> Map.put(sub_base, :summary, fallback)
                    end
                  summary -> Map.put(sub_base, :summary, summary)
                end
              end)
              Map.put(base, :substeps, sub_list)

            true ->
              base
          end
        end)
      end

      # Extract a short summary string from step findings for inline display.
      defp summarize_step_findings(findings) when is_list(findings) and findings != [] do
        detail = to_string(hd(findings).details)
        if String.length(detail) > 80, do: String.slice(detail, 0, 77) <> "...", else: detail
      end
      defp summarize_step_findings(_), do: nil

      # Extract a 1-line summary from a step's result value (fallback when no findings summary).
      defp summarize_step_result(nil), do: nil
      defp summarize_step_result(:skipped), do: nil
      defp summarize_step_result(result) when is_binary(result) do
        line = result |> String.split("\n") |> hd() |> String.trim()
        if line == "", do: nil, else: truncate_summary(line, 60)
      end
      defp summarize_step_result(result) when is_list(result) do
        "#{length(result)} items"
      end
      defp summarize_step_result(result) when is_map(result) do
        cond do
          Map.has_key?(result, :error) ->
            err = result.error |> to_string() |> String.split("\n") |> hd() |> String.trim()
            "Error: #{truncate_summary(err, 54)}"
          Map.has_key?(result, :user_prompt) or Map.has_key?(result, :system_prompt) ->
            size = result |> inspect() |> byte_size()
            "Prompt · #{format_byte_size(size)}"
          Map.has_key?(result, :tool_name) ->
            "Tool: #{result.tool_name}"
          Map.has_key?(result, :tool_use) ->
            "Tool: #{result.tool_use}"
          Map.has_key?(result, :output) ->
            result.output |> to_string() |> String.split("\n") |> hd() |> String.trim() |> truncate_summary(60)
          Map.has_key?(result, :result) ->
            result.result |> to_string() |> String.split("\n") |> hd() |> String.trim() |> truncate_summary(60)
          Map.has_key?(result, :response) ->
            result.response |> to_string() |> String.split("\n") |> hd() |> String.trim() |> truncate_summary(60)
          map_size(result) == 0 ->
            nil
          true ->
            inspect(result) |> truncate_summary(60)
        end
      end
      defp summarize_step_result(_result), do: nil

      defp truncate_summary(str, max) do
        if String.length(str) > max, do: String.slice(str, 0, max - 3) <> "...", else: str
      end

      defp format_byte_size(bytes) when bytes < 1024, do: "#{bytes} B"
      defp format_byte_size(bytes), do: "#{Float.round(bytes / 1024, 1)} KB"

      # Shared helper to enter substep mode (used by both :expand_substeps and {:expand_substeps, specs})
      defp enter_substep_mode(step_id, substep_specs, ag_state, state,
                              step_specs, step_index, step_context, step_findings, phase) do
        substep_ids = Enum.map(substep_specs, & &1.id)
        Logger.info("Expanding #{step_id} into #{length(substep_ids)} substeps: #{inspect(substep_ids)}")

        # Enter substep mode
        Process.put(:substep_parent_id, step_id)
        Process.put(:substep_queue, substep_ids)
        Process.put(:substep_specs, substep_specs)
        Process.put(:substep_index, 0)
        Process.put(:substep_context, %{})
        Process.put(:substep_findings, [])

        # Broadcast: parent :expanded, first substep :awaiting
        broadcast_step_update(ag_state, %{
          phase: phase,
          status: :step_mode,
          steps: build_step_broadcast(step_specs, step_index,
            parent_id: step_id, substep_specs: substep_specs, substep_index: 0, summaries: Process.get(:step_summaries, %{})),
          findings: step_findings,
          step_results: step_context
        })

        maybe_schedule_slow_run_advance()
        {:noreply, state}
      end

      defp broadcast_step_update(%Agent{} = ag_state, progress) do
        uuid = uuid()
        # Auto-include step timings and uuid in every step progress broadcast
        progress = progress
          |> Map.put_new(:step_timings, step_timings())
          |> Map.put_new(:uuid, uuid)
        Merlinex.Utils.PubSub.broadcast(
          topic: {:agent_update, uuid},
          msg: {:agent_phase_progress, progress}
        )
      end

      defp broadcast_chat_message(%Agent{} = _ag_state, message) do
        uuid = uuid()
        Merlinex.Utils.PubSub.broadcast(
          topic: {:agent_update, uuid},
          msg: {:agent_chat_message, message}
        )
      end

      defp broadcast_background_task_event(%Agent{}, event) do
        Merlinex.Utils.PubSub.broadcast(
          topic: {:agent_update, uuid()},
          msg: {:background_task_event, event}
        )
      end

      @doc """
      Returns unread chat messages for the agent. Useful for agents that want
      to check for new messages manually in their perceive/plan callbacks.
      """
      def unread_chat_messages(%Agent{} = agent) do
        history = agent.chat_history || []
        read_idx = agent.chat_read_index || 0
        Enum.drop(history, read_idx)
      end

      defp inject_chat_percepts(percepts, %Agent{} = agent) do
        history = agent.chat_history || []
        read_idx = agent.chat_read_index || 0
        unread = Enum.drop(history, read_idx)

        if unread == [] do
          # Store empty list so check_user_chat step can read fresh state without
          # falling back to stale percepts from the previous cycle
          Process.put(:_unread_chat_for_step, [])
          {percepts, agent}
        else
          # Store fresh unread messages before advancing read_index so the
          # check_user_chat perceive step can read them via process dict
          Process.put(:_unread_chat_for_step, unread)
          chat_percepts = Enum.map(unread, fn msg ->
            %{type: :chat_message, role: msg["role"], content: msg["content"], timestamp: msg["timestamp"]}
          end)
          {chat_percepts ++ percepts, %{agent | chat_read_index: length(history)}}
        end
      end

      defp inject_background_task_percepts(percepts) do
        completed = Process.get(:completed_background_tasks, [])
        if completed == [] do
          percepts
        else
          Process.put(:completed_background_tasks, [])
          task_percepts = Enum.map(completed, fn task ->
            %{type: :background_task_result, task_id: task.id, source_phase: task.phase,
              result: task.result, label: task.label}
          end)
          task_percepts ++ percepts
        end
      end

      def handle_cast(:save, %Memelex.TidBit{data: %Agent{} = agent_state} = state) do
        save_state(agent_state)
        {:noreply, state}
      end


      def handle_cast(:work, %Memelex.TidBit{data: %Agent{status: :inactive}} = state) do
        Logger.debug "#{__MODULE__} not running autonomously (status: inactive)"
        {:noreply, state}
      end

      # Core Activation Workflow - FIVE (Framework for Iterative Voluntas Execution)
      # Only runs when status is :active and current phase policy is :auto
      def handle_cast(:work, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: :perceive, run_policy: rp} = agent} = state) do
        if Map.get(rp || %{}, :perceive, :await_approval) != :auto do
          Logger.debug("#{__MODULE__} perceive phase awaits approval, ignoring :work")
          {:noreply, state}
        else
          case handle_phase_result(perceive(state), :perceive, agent, state) do
            {:ok, percepts, notes} ->
              record_phase_success(:perceive)
              {percepts, agent} = inject_chat_percepts(percepts, agent)
              percepts = inject_background_task_percepts(percepts)
              Logger.info "finished perceiving..."
              new_agent = %{agent | percepts: percepts, loop_phase: :plan}
                |> append_to_history(:perceive, input: agent.evaluation, output: percepts, notes: notes)
              new_state = %{state | data: new_agent}
              save_state(new_state)
              generate_phase_summary(:perceive, agent.evaluation, percepts)
              if should_auto_continue?(agent, :perceive), do: schedule_work_loop(nil)
              {:noreply, new_state}

            {:error, reason} ->
              Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
              unless record_phase_failure(:perceive) do
                if should_auto_continue?(agent, :perceive), do: schedule_work_loop(nil)
              end
              {:noreply, state}
          end
        end
      end

      def handle_cast(:work, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: :plan, run_policy: rp} = agent} = state) do
        if Map.get(rp || %{}, :plan, :await_approval) != :auto do
          Logger.debug("#{__MODULE__} plan phase awaits approval, ignoring :work")
          {:noreply, state}
        else
          case handle_phase_result(plan(state), :plan, agent, state) do
            {:ok, plans, notes} ->
              record_phase_success(:plan)
              Logger.info "finished planning..."
              new_agent = %{agent | plans: plans, loop_phase: :act}
                |> append_to_history(:plan, input: agent.percepts, output: plans, notes: notes)
              new_state = %{state | data: new_agent}
              save_state(new_state)
              generate_phase_summary(:plan, agent.percepts, plans)
              if should_auto_continue?(agent, :plan), do: schedule_work_loop(nil)
              {:noreply, new_state}

            {:error, reason} ->
              Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
              unless record_phase_failure(:plan) do
                if should_auto_continue?(agent, :plan), do: schedule_work_loop(nil)
              end
              {:noreply, state}
          end
        end
      end

      def handle_cast(:work, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: :act, run_policy: rp} = agent} = state) do
        if Map.get(rp || %{}, :act, :await_approval) != :auto do
          Logger.debug("#{__MODULE__} act phase awaits approval, ignoring :work")
          {:noreply, state}
        else
          case handle_phase_result(act(state), :act, agent, state) do
            {:ok, results, notes} ->
              record_phase_success(:act)
              Logger.info "finished acting..."
              new_agent = %{agent | results: results, loop_phase: :adapt}
                |> append_to_history(:act, input: agent.plans, output: results, notes: notes)
              new_state = %{state | data: new_agent}
              save_state(new_state)
              generate_phase_summary(:act, agent.plans, results)
              if should_auto_continue?(agent, :act), do: schedule_work_loop(nil)
              {:noreply, new_state}

            {:error, reason} ->
              Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
              unless record_phase_failure(:act) do
                if should_auto_continue?(agent, :act), do: schedule_work_loop(nil)
              end
              {:noreply, state}
          end
        end
      end

      def handle_cast(:work, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: :adapt, run_policy: rp} = agent} = state) do
        if Map.get(rp || %{}, :adapt, :await_approval) != :auto do
          Logger.debug("#{__MODULE__} adapt phase awaits approval, ignoring :work")
          {:noreply, state}
        else
          case handle_phase_result(adapt(state), :adapt, agent, state) do
            {:ok, evaluation, notes} ->
              record_phase_success(:adapt)
              Logger.info "finished adapting..."
              new_agent = %{agent | evaluation: evaluation, loop_phase: :perceive}
                |> append_to_history(:adapt, input: agent.results, output: evaluation, notes: notes)
              new_state = %{state | data: new_agent}
              save_state(new_state)
              generate_phase_summary(:adapt, agent.results, evaluation)
              if should_auto_continue?(agent, :adapt), do: schedule_work_loop(nil)
              {:noreply, new_state}

            {:error, reason} ->
              Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
              unless record_phase_failure(:adapt) do
                if should_auto_continue?(agent, :adapt), do: schedule_work_loop(nil)
              end
              {:noreply, state}
          end
        end
      end

      def handle_cast(:work, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: :calibrate, run_policy: rp} = agent} = state) do
        if Map.get(rp || %{}, :calibrate, :auto) != :auto do
          Logger.debug("#{__MODULE__} calibrate phase awaits approval, ignoring :work")
          {:noreply, state}
        else
          case handle_phase_result(calibrate(state), :calibrate, agent, state) do
            {:ok, evaluation, notes} ->
              record_phase_success(:calibrate)
              Logger.info "finished calibrating..."
              Process.delete(:cycle_run_id)
              new_agent = %{agent | evaluation: evaluation, loop_phase: :perceive}
                |> append_to_history(:calibrate, input: agent.evaluation, output: evaluation, notes: notes)
              new_state = %{state | data: new_agent}
              save_state(new_state)
              generate_phase_summary(:calibrate, agent.evaluation, evaluation)
              if should_auto_continue?(agent, :calibrate), do: schedule_work_loop(nil)
              {:noreply, new_state}

            {:error, reason} ->
              Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
              unless record_phase_failure(:calibrate) do
                if should_auto_continue?(agent, :calibrate), do: schedule_work_loop(nil)
              end
              {:noreply, state}
          end
        end
      end

      def handle_cast(:work, %Memelex.TidBit{data: %Agent{}} = state) do
        Logger.debug("#{__MODULE__} received :work but no matching clause (check status/phase)")
        {:noreply, state}
      end

      # :work arrives from schedule_work_loop (Process.send_after).
      # For step-mode phases, delegate to :nudge so the step pipeline runs
      # instead of calling the atomic finalizer with empty step_context.
      def handle_info(:work, %Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase}} = state) do
        if step_mode_for_phase?(phase) and Process.get(:step_queue) == nil do
          GenServer.cast(self(), :nudge)
          {:noreply, state}
        else
          handle_cast(:work, state)
        end
      end

      def handle_info(:work, state) do
        handle_cast(:work, state)
      end

      # Executive summary: async LLM call updates the most recent history entry
      def handle_cast({:update_history_summary, phase, summary}, %Memelex.TidBit{data: %Agent{} = agent} = t_state) do
        updated_history = update_latest_entry(agent.history, to_string(phase), fn entry ->
          Map.put(entry, "summary", summary)
        end)
        new_agent = %{agent | history: updated_history}
        new_state = %{t_state | data: new_agent}
        save_state(new_state)
        {:noreply, new_state}
      end

      def handle_cast({:update_history_summary, _phase, _summary}, state), do: {:noreply, state}

      # Catch-all: prevent crashes from unmatched casts (critical for long-running agents)
      def handle_cast(msg, state) do
        Logger.warning("#{__MODULE__} received unmatched cast: #{inspect(msg, limit: 3, printable_limit: 200)}")
        {:noreply, state}
      end

      defp generate_phase_summary(phase, input, output) do
        agent_name = __MODULE__ |> to_string() |> String.split(".") |> List.last()
        agent_pid = self()

        Task.start(fn ->
          prompt = """
          You are summarizing what an AI agent phase just did. Be concise (2-5 sentences).

          Agent: #{agent_name}
          Phase: #{phase}
          Input: #{safe_inspect_for_summary(input)}
          Output: #{safe_inspect_for_summary(output)}

          Write a brief executive summary of what happened in this phase. Focus on:
          what was done, what was found/decided/produced, and any notable side effects.
          """

          case Quicksilver.LlmEngine.complete(
            [%{role: "user", content: prompt}],
            backend: :claude_cli_server, max_tokens: 200
          ) do
            {:ok, summary} ->
              GenServer.cast(agent_pid, {:update_history_summary, phase, String.trim(summary)})
            {:error, _} -> :ok
          end
        end)
      end

      defp update_latest_entry(history, phase_str, update_fn) do
        case Enum.split_while(history, fn e -> e["phase"] != phase_str end) do
          {before, [target | rest]} -> before ++ [update_fn.(target) | rest]
          _ -> history
        end
      end

      defp safe_inspect_for_summary(nil), do: "(none)"
      defp safe_inspect_for_summary(term), do: inspect(term, limit: 100, printable_limit: 300)

      # Default Implementations for Workflow Steps
      def perceive(state) do
        Logger.debug("#{__MODULE__}: Perceiving environment...")
        # {:ok, Map.put(state, :beliefs, "default_belief")}
        {:ok, []}
      end

      # def deliberate(state, percepts) do
      #   Logger.debug("#{__MODULE__}: Deliberating tasks...")
      #   {:ok, ["default_task"]}
      # end

      def plan(state) do
        # Logger.debug("#{__MODULE__}: Planning tasks: #{inspect(tasks)}")
        # {:ok, Enum.map(tasks, &{"step_#{&1}", :default_action})}
        {:ok, _no_plans = []}
      end

      def act(state) do
        # Logger.debug("#{__MODULE__}: Executing plans: #{inspect(plans)}")
        {:ok, []}
      end

      def adapt(state) do
        Logger.debug("#{__MODULE__}: (SKIPPING) Adapting based on results...")
        #TODO update log
        {:ok, []}
      end

      def calibrate(_state) do
        Logger.warning("#{__MODULE__}: calibrate/1 not implemented — override this callback!")
        {:error, :not_implemented}
      end

      def describe_phase(:perceive), do: [%{id: :observe, label: "Gather observations"}]
      def describe_phase(:plan), do: [%{id: :analyze, label: "Analyze percepts and form plans"}]
      def describe_phase(:act), do: [%{id: :execute, label: "Execute plans"}]
      def describe_phase(:adapt), do: [%{id: :evaluate, label: "Evaluate results"}]
      def describe_phase(:calibrate), do: [%{id: :calibrate, label: "Calibrate"}]
      def describe_phase(_), do: []

      def execute_step(_step_id, _phase, _context), do: {:error, :not_implemented}

      @max_context_value_chars 4_000

      @doc """
      Curate the step context before passing it to a step.

      Called before each `execute_step/3` with the accumulated context.
      Override in your agent to filter, summarize, or reshape context per step.

      The default implementation auto-summarizes large values: any string or
      inspected value over #{@max_context_value_chars} chars gets truncated.
      Map values are recursively summarized.
      """
      def curate_context(_step_id, _phase, context) do
        summarize_context_values(context)
      end

      defp summarize_context_values(map) when is_map(map) do
        Map.new(map, fn {k, v} -> {k, summarize_value(v)} end)
      end

      defp summarize_value(v) when is_binary(v) and byte_size(v) > @max_context_value_chars do
        String.slice(v, 0, @max_context_value_chars) <> "\n[... truncated from #{byte_size(v)} bytes]"
      end
      defp summarize_value(v) when is_map(v) do
        Map.new(v, fn {k, inner} -> {k, summarize_value(inner)} end)
      end
      defp summarize_value(v) when is_list(v) do
        Enum.map(v, &summarize_value/1)
      end
      defp summarize_value(v), do: v

      @doc "List phases that support step-by-step execution. Override in agent."
      def step_phases, do: []

      @doc "Directory for persisting step data. Return nil to disable. Override in agent."
      def step_log_dir, do: nil

      @doc "Retrieve accumulated step context during phase finalization"
      def step_context do
        Process.get(:finalize_step_context, %{})
      end

      defp step_timings, do: Process.get(:step_timings, %{})

      @doc """
      Update the plan_state on the agent's tidbit for a specific tier.
      Called from within execute_step when a plan artifact is produced.

      ## Examples

          update_plan_tier(:executive, "/path/to/executive_plan.md", 42)
          update_plan_tier(:strategic, "/path/to/plan_document.md", 40)
          update_plan_tier(:tactical, "/path/to/tactical_plan.json", 44)
      """
      def update_plan_tier(tier, path, cycle) when tier in [:strategic, :executive, :tactical] do
        case Process.get(:step_tidbit_state) do
          %Memelex.TidBit{data: %Agent{} = agent} = tidbit ->
            current_plan_state = Agent.normalize_plan_state(agent.plan_state)
            new_entry = %{
              "path" => path,
              "cycle" => cycle,
              "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601()
            }
            new_plan_state = Map.put(current_plan_state, to_string(tier), new_entry)
            new_agent = %{agent | plan_state: new_plan_state}
            new_tidbit = %{tidbit | data: new_agent}
            Memelex.My.Wiki.update(new_tidbit, %{data: new_agent})
            Process.put(:step_tidbit_state, new_tidbit)
            :ok
          _ ->
            Logger.warning("update_plan_tier called but no :step_tidbit_state available")
            :error
        end
      end

      @doc """
      Add a note to the agent's scratch pad. Notes persist across cycles
      and are available to all phases. Use for working memory, reminders,
      hypotheses, or anything that should carry forward.

      ## Examples

          add_note("Try using llama for this step next cycle")
          add_note("The scenic scissor fix broke hit-testing in nested groups")
      """
      def add_note(text) when is_binary(text) do
        case Process.get(:step_tidbit_state) do
          %Memelex.TidBit{data: %Agent{} = agent} = tidbit ->
            cycle = get_in(agent.config || %{}, ["cycle_count"]) || 0
            note = %{
              "text" => text,
              "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
              "phase" => Process.get(:step_phase, :unknown) |> to_string(),
              "cycle" => cycle
            }
            new_notes = (agent.notes || []) ++ [note]
            new_agent = %{agent | notes: new_notes}
            new_tidbit = %{tidbit | data: new_agent}
            Memelex.My.Wiki.update(new_tidbit, %{data: new_agent})
            Process.put(:step_tidbit_state, new_tidbit)
            :ok
          _ ->
            Logger.warning("add_note called but no :step_tidbit_state available")
            :error
        end
      end

      @doc "Get all notes from the agent's scratch pad."
      def get_notes do
        case Process.get(:step_tidbit_state) do
          %Memelex.TidBit{data: %Agent{notes: notes}} when is_list(notes) -> notes
          _ -> []
        end
      end

      @doc "Clear all notes (e.g. after consolidating into knowledge)."
      def clear_notes do
        case Process.get(:step_tidbit_state) do
          %Memelex.TidBit{data: %Agent{} = agent} = tidbit ->
            new_agent = %{agent | notes: []}
            new_tidbit = %{tidbit | data: new_agent}
            Memelex.My.Wiki.update(new_tidbit, %{data: new_agent})
            Process.put(:step_tidbit_state, new_tidbit)
            :ok
          _ -> :error
        end
      end

      @doc "Get the agent's current goals."
      def get_goals do
        case Process.get(:step_tidbit_state) do
          %Memelex.TidBit{data: %Agent{goals: goals}} when is_list(goals) -> goals
          _ -> []
        end
      end

      @doc "Set the agent's goals (replaces entire list). Each goal: %{\"text\" => ..., \"horizon\" => \"short\"|\"long\", \"status\" => \"active\"|\"achieved\"|\"deferred\", \"added_cycle\" => N}"
      def set_goals(goals) when is_list(goals) do
        case Process.get(:step_tidbit_state) do
          %Memelex.TidBit{data: %Agent{} = agent} = tidbit ->
            new_agent = %{agent | goals: goals}
            new_tidbit = %{tidbit | data: new_agent}
            Memelex.My.Wiki.update(new_tidbit, %{data: new_agent})
            Process.put(:step_tidbit_state, new_tidbit)
            :ok
          _ -> :error
        end
      end

      @doc "Add a single goal to the agent's goals list."
      def add_goal(text, horizon \\ "short") when is_binary(text) and horizon in ["short", "long"] do
        case Process.get(:step_tidbit_state) do
          %Memelex.TidBit{data: %Agent{} = agent} = tidbit ->
            cycle = get_in((agent.config || %{}), ["cycle_count"]) || 0
            goal = %{
              "text" => text,
              "horizon" => horizon,
              "status" => "active",
              "added_cycle" => cycle,
              "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601()
            }
            new_goals = (agent.goals || []) ++ [goal]
            new_agent = %{agent | goals: new_goals}
            new_tidbit = %{tidbit | data: new_agent}
            Memelex.My.Wiki.update(new_tidbit, %{data: new_agent})
            Process.put(:step_tidbit_state, new_tidbit)
            :ok
          _ -> :error
        end
      end

      @doc "Get the stream callback for the currently running step (for passing to ClaudeCli)"
      def stream_callback do
        Process.get(:step_stream_callback, fn _ -> :ok end)
      end

      @doc "Stop a running CLI stream. Sends :stop_stream directly to the process mailbox
      so the collect_stream_output receive loop picks it up immediately."
      def stop_stream do
        send(self(), :stop_stream)
      end

      @doc "Return the configured LLM backend atom for a given phase, or the default."
      def llm_backend_for_phase(phase) when phase in [:perceive, :plan, :act, :adapt, :calibrate] do
        case tidbit() do
          %Memelex.TidBit{data: %Agent{config: config}} when is_map(config) ->
            case get_in(config, ["llm_backends", to_string(phase)]) do
              nil -> default_llm_backend()
              str -> String.to_existing_atom(str)
            end
          _ -> default_llm_backend()
        end
      end

      def default_llm_backend do
        Application.get_env(:merlinex, :agent_llm_backend, :claude_cli)
      end

      @doc "Default config values. Override in agent to set per-phase models, backends, etc."
      def default_config, do: %{}

      @doc "Return configured LLM model for a phase, or nil (uses backend default)."
      def llm_model_for_phase(phase) when phase in [:perceive, :plan, :act, :adapt, :calibrate] do
        case tidbit() do
          %Memelex.TidBit{data: %Agent{config: config}} when is_map(config) ->
            get_in(config, ["llm_models", to_string(phase)])
          _ -> nil
        end
      end

      @doc "Return configured LLM backend for a specific step, falling back to phase backend."
      def llm_backend_for_step(step_id, phase) do
        step_key = "#{phase}.#{step_id}"
        case tidbit() do
          %Memelex.TidBit{data: %Agent{config: config}} when is_map(config) ->
            case get_in(config, ["llm_backends", step_key]) do
              nil -> llm_backend_for_phase(phase)
              str -> String.to_existing_atom(str)
            end
          _ -> llm_backend_for_phase(phase)
        end
      end

      @doc "Return configured LLM model for a specific step, falling back to phase model."
      def llm_model_for_step(step_id, phase) do
        step_key = "#{phase}.#{step_id}"
        case tidbit() do
          %Memelex.TidBit{data: %Agent{config: config}} when is_map(config) ->
            get_in(config, ["llm_models", step_key]) || llm_model_for_phase(phase)
          _ -> llm_model_for_phase(phase)
        end
      end

      @probe_cache_ttl_ms 60_000

      @doc "Return configured LLM timeout for a specific step, falling back to phase-level or default (600s)."
      def llm_timeout_for_step(step_id, phase) do
        step_key = "#{phase}.#{step_id}"
        case tidbit() do
          %Memelex.TidBit{data: %Agent{config: config}} when is_map(config) ->
            case get_in(config, ["llm_timeouts", step_key]) do
              nil ->
                case get_in(config, ["llm_timeouts", to_string(phase)]) do
                  nil -> 900_000
                  ms -> ms
                end
              ms -> ms
            end
          _ -> 900_000
        end
      end

      @doc "Complete using per-step LLM backend/model/timeout configuration. Probes Claude CLI before committing."
      def llm_complete_for_step(messages, step_id, phase, opts \\ []) do
        backend = llm_backend_for_step(step_id, phase)
        model = llm_model_for_step(step_id, phase)
        timeout = llm_timeout_for_step(step_id, phase)
        opts = Keyword.put_new(opts, :backend, backend)
        opts = if model, do: Keyword.put_new(opts, :model, model), else: opts
        opts = Keyword.put_new(opts, :timeout, timeout)
        # Auto-inject stream callback from process dict if not already set
        opts = case Keyword.fetch(opts, :stream_callback) do
          {:ok, _} -> opts
          :error ->
            case Process.get(:step_stream_callback) do
              nil -> opts
              cb -> Keyword.put(opts, :stream_callback, cb)
            end
        end

        # Pre-flight probe for Claude CLI — cached for 60s
        if backend in [:claude_cli, :claude_cli_server] do
          case cached_probe() do
            :ok ->
              {messages, opts} = maybe_inject_system_message(messages, opts, backend)
              Quicksilver.LlmEngine.complete(messages, opts)
            {:error, reason} ->
              Logger.error("LLM probe failed for #{step_id}: #{inspect(reason)}")
              {:error, {:llm_unavailable, reason}}
          end
        else
          # For non-CLI backends with tools: route through Conversation
          has_tools? = Keyword.has_key?(opts, :allowed_tools) or Keyword.has_key?(opts, :tools)
          native? = has_tools? and backend_supports_native_tools?(backend)

          if native? do
            Logger.info("[LLM] #{phase}.#{step_id} → #{backend} (native tools) via Conversation")
            llm_complete_via_conversation(messages, phase, opts)
            |> case do
              {:ok, response, _state} -> {:ok, response}
              {:error, reason} -> {:error, reason}
            end
          else
            Logger.info("[LLM] #{phase}.#{step_id} → #{backend} direct")
            {messages, opts} = maybe_inject_system_message(messages, opts, backend)
            Quicksilver.LlmEngine.complete(messages, opts)
          end
        end
      end

      defp cached_probe do
        now = System.monotonic_time(:millisecond)
        case Process.get(:llm_probe_cache) do
          {result, ts} when now - ts < @probe_cache_ttl_ms -> result
          _ ->
            result = Quicksilver.LlmEngine.Backends.ClaudeCli.probe(timeout: 10_000)
            Process.put(:llm_probe_cache, {result, now})
            result
        end
      end

      @doc """
      Check if the configured LLM backend for a phase is available.
      Use instead of checking a specific backend module directly.
      """
      def llm_available?(phase) do
        backend = llm_backend_for_phase(phase)
        case Quicksilver.LlmEngine.health_check(backend: backend) do
          :ok -> true
          _ -> false
        end
      end

      @doc """
      Send a completion through LlmEngine using the configured backend for the given phase.
      Falls back to `complete/2` if the backend doesn't support stateful completions.

      Use this instead of calling backend modules directly so the control panel
      backend selection is respected.

      For non-CLI backends, `:system_prompt` option is auto-converted to a system message.
      """
      def llm_complete(messages, phase, opts \\ []) do
        backend = llm_backend_for_phase(phase)
        model = llm_model_for_phase(phase)
        opts = Keyword.put_new(opts, :backend, backend)
        opts = if model, do: Keyword.put_new(opts, :model, model), else: opts
        # Auto-inject stream callback from process dict if not already set.
        # Step execution puts the callback in :step_stream_callback — wire it
        # through so execute_step callers get streaming for free.
        opts = case Keyword.fetch(opts, :stream_callback) do
          {:ok, _} -> opts
          :error ->
            case Process.get(:step_stream_callback) do
              nil -> opts
              cb -> Keyword.put(opts, :stream_callback, cb)
            end
        end
        Logger.info("[LLM] #{phase} → #{backend} (stream=#{Keyword.has_key?(opts, :stream_callback)}) direct")
        {messages, opts} = maybe_inject_system_message(messages, opts, backend)
        Quicksilver.LlmEngine.complete(messages, opts)
      end

      def llm_complete_with_state(messages, state, phase, opts \\ []) do
        backend = llm_backend_for_phase(phase)
        model = llm_model_for_phase(phase)
        opts = Keyword.put_new(opts, :backend, backend)
        opts = if model, do: Keyword.put_new(opts, :model, model), else: opts
        # Auto-inject stream callback from process dict if not already set
        opts = case Keyword.fetch(opts, :stream_callback) do
          {:ok, _} -> opts
          :error ->
            case Process.get(:step_stream_callback) do
              nil -> opts
              cb -> Keyword.put(opts, :stream_callback, cb)
            end
        end

        # For non-CLI backends with native tool support: route through Conversation
        # which handles the tool-calling loop. CLI backends handle tools internally.
        has_tools? = Keyword.has_key?(opts, :allowed_tools) or Keyword.has_key?(opts, :tools)
        native? = backend not in [:claude_cli, :claude_cli_server] and has_tools? and
          backend_supports_native_tools?(backend)

        tool_count = case Keyword.get(opts, :allowed_tools) do
          l when is_list(l) -> length(l)
          :all -> :all
          _ -> 0
        end

        if native? do
          Logger.info("[LLM] #{phase} → #{backend} (native tools: #{tool_count}) via Conversation")
          llm_complete_via_conversation(messages, phase, opts)
        else
          Logger.info("[LLM] #{phase} → #{backend} (tools: #{tool_count}) direct")
          {messages, opts} = maybe_inject_system_message(messages, opts, backend)
          opts = sanitize_opts_for_backend(opts, backend)
          Quicksilver.LlmEngine.complete_with_state(messages, state, opts)
        end
      end

      # Route through Conversation for native-tool backends (llama_cpp, etc.)
      # Converts the messages + cli_options into a Conversation.send call
      defp llm_complete_via_conversation(messages, phase, opts) do
        backend = Keyword.get(opts, :backend, llm_backend_for_phase(phase))

        # Extract the user message (last message) and system prompt
        {system_prompt, user_message} = extract_conversation_parts(messages, opts)

        # Pass through tool names to Conversation for Registry filtering.
        # These should be Quicksilver Registry names (read_file, search_files, etc.)
        # or :all for unrestricted access.
        tools = case Keyword.get(opts, :allowed_tools) do
          list when is_list(list) -> list
          :all -> :all
          _ -> :all
        end

        conv = Quicksilver.Conversation.new(
          system_prompt: system_prompt,
          tools: tools,
          backend: backend,
          stream_callback: Keyword.get(opts, :stream_callback),
          max_iterations: Keyword.get(opts, :max_turns, 50),
          per_iteration_timeout: Keyword.get(opts, :timeout, 300_000)
        )

        case Quicksilver.Conversation.send(conv, user_message) do
          {:ok, response, _conv} -> {:ok, response, %{}}
          {:error, reason} -> {:error, reason}
        end
      end

      defp extract_conversation_parts(messages, opts) do
        system_prompt = Keyword.get(opts, :system_prompt)

        # If no explicit system prompt, check for system messages
        {system_prompt, messages} = if system_prompt do
          {system_prompt, messages}
        else
          case messages do
            [%{role: "system", content: sys} | rest] -> {sys, rest}
            [%{role: :system, content: sys} | rest] -> {sys, rest}
            _ -> {nil, messages}
          end
        end

        # The last user message becomes the conversation input
        user_content = messages
          |> Enum.filter(fn m -> m.role in ["user", :user] end)
          |> List.last()
          |> case do
            %{content: c} when is_binary(c) -> c
            nil ->
              # Fallback: concatenate all message contents
              Enum.map_join(messages, "\n\n", fn m ->
                "#{m.role}: #{m.content}"
              end)
          end

        {system_prompt, user_content}
      end

      defp backend_supports_native_tools?(backend_key) do
        backend_mod = Quicksilver.LlmEngine.resolve_backend(backend_key)
        function_exported?(backend_mod, :supports_native_tools?, 0) and
          backend_mod.supports_native_tools?()
      end

      @doc """
      Run a multi-turn conversation with tool calling via Quicksilver.Conversation.

      Use this for non-CLI backends that need a tool loop. Claude CLI has its own
      internal tool loop, so it should use `llm_complete_with_state/4` directly.

      Returns `{:ok, response_text, updated_conversation}` or `{:error, reason}`.
      """
      def llm_conversation(user_message, phase, opts \\ []) do
        backend = llm_backend_for_phase(phase)
        model = llm_model_for_phase(phase)
        opts = if model, do: Keyword.put_new(opts, :model, model), else: opts

        conv = Quicksilver.Conversation.new(
          system_prompt: Keyword.get(opts, :system_prompt),
          tools: Keyword.get(opts, :tools, :all),
          backend: backend,
          backend_state: Keyword.get(opts, :backend_state, %{}),
          stream_callback: Keyword.get(opts, :stream_callback),
          workspace_root: Keyword.get(opts, :workspace_root),
          max_iterations: Keyword.get(opts, :max_iterations, 50),
          per_iteration_timeout: Keyword.get(opts, :timeout, 300_000),
          approve: Keyword.get(opts, :approve)
        )

        Quicksilver.Conversation.send(conv, user_message)
      end

      # CLI backends handle system prompts natively — no injection needed
      defp maybe_inject_system_message(messages, opts, :claude_cli), do: {messages, opts}
      defp maybe_inject_system_message(messages, opts, :claude_cli_server), do: {messages, opts}
      defp maybe_inject_system_message(messages, opts, _backend) do
        case Keyword.pop(opts, :system_prompt) do
          {nil, opts} -> {messages, opts}
          {sys, opts} -> {[%{role: "system", content: sys} | messages], opts}
        end
      end

      # CLI-specific options that non-CLI backends don't understand
      @cli_only_keys [:max_turns, :cwd, :add_dirs, :disallowed_tools, :allowed_tools, :permission_mode]

      # Strip CLI-specific options for non-CLI backends and apply sensible defaults.
      # Local LLMs are much slower — enforce generous minimum timeout.
      defp sanitize_opts_for_backend(opts, :claude_cli), do: opts
      defp sanitize_opts_for_backend(opts, :claude_cli_server), do: opts
      defp sanitize_opts_for_backend(opts, _backend) do
        opts = Keyword.drop(opts, @cli_only_keys)

        # Local LLMs at ~40 tok/s need ~100s just for 4096 tokens of generation,
        # plus prompt processing. 5 minutes is a safe floor.
        min_timeout = 300_000
        case Keyword.get(opts, :timeout) do
          t when is_integer(t) and t < min_timeout ->
            Keyword.put(opts, :timeout, min_timeout)
          _ ->
            opts
        end
      end

      defp step_mode_for_phase?(phase) do
        phase in step_phases()
      end

      defp stream_callback_for_step(step_id, phase) do
        agent_uuid = uuid()

        # Open a stream log file alongside step logs
        stream_log_path = case step_log_dir() do
          nil -> nil
          dir ->
            run_id = Process.get(:step_run_id) || "unknown"
            phase_dir = Path.join([dir, run_id, to_string(phase)])
            File.mkdir_p!(phase_dir)
            path = Path.join(phase_dir, "#{step_id}_stream.log")
            File.write!(path, "# Stream log for #{step_id} (#{phase}) — #{DateTime.utc_now() |> DateTime.to_iso8601()}\n")
            Logger.info("Stream log: #{path}")
            path
        end

        fn event ->
          # Write to stream log file — any event with :text gets written directly
          if stream_log_path do
            line = case event do
              %{text: text} when is_binary(text) -> text
              %{type: :result} -> "\n[RESULT]\n"
              %{type: :error, message: msg} -> "\n[ERROR] #{msg}\n"
              other -> "[EVENT] #{inspect(other, limit: 3)}\n"
            end
            File.write!(stream_log_path, line, [:append])
          end

          # Broadcast to GUI
          Merlinex.Utils.PubSub.broadcast(
            topic: {:agent_update, agent_uuid},
            msg: {:agent_stream_event, %{step_id: step_id, phase: phase, event: event}}
          )
        end
      end

      defp maybe_persist_step(phase, step_id, step_index, result, findings) do
        case step_log_dir() do
          nil -> :ok
          dir ->
            run_id = Process.get(:step_run_id)
            phase_dir = Path.join([dir, run_id, to_string(phase)])
            File.mkdir_p!(phase_dir)

            filename = "#{step_index}_#{step_id}.json"
            path = Path.join(phase_dir, filename)

            data = %{
              step_id: step_id,
              phase: phase,
              index: step_index,
              timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
              result: result,
              findings: findings,
              summary: summarize_step_findings(findings)
            }

            case Jason.encode(data, pretty: true) do
              {:ok, json} -> File.write!(path, json)
              {:error, _} ->
                # Fallback for non-encodable data
                File.write!(path, inspect(data, pretty: true, limit: :infinity, printable_limit: :infinity))
            end
        end
      rescue
        e -> Logger.warning("Failed to persist step #{step_id}: #{inspect(e)}")
      end

      defp maybe_persist_phase_summary(phase, context, findings) do
        case step_log_dir() do
          nil -> :ok
          dir ->
            run_id = Process.get(:step_run_id)
            phase_dir = Path.join([dir, run_id, to_string(phase)])
            File.mkdir_p!(phase_dir)

            path = Path.join(phase_dir, "_summary.json")

            data = %{
              phase: phase,
              timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
              step_count: map_size(context),
              steps_completed: Map.keys(context),
              total_findings: length(findings)
            }

            case Jason.encode(data, pretty: true) do
              {:ok, json} -> File.write!(path, json)
              {:error, _} -> File.write!(path, inspect(data, pretty: true))
            end
        end
      rescue
        e -> Logger.warning("Failed to persist phase summary: #{inspect(e)}")
      end

      # ── Async step helpers ──

      # Replacement for Task.async_nolink/1 (removed in Elixir 1.18).
      # Spawns a monitored process that sends {ref, result} on completion,
      # matching the pattern expected by handle_info({ref, result}, state).
      # Uses the monitor ref as the result tag so both {ref, result} and
      # {:DOWN, ref, ...} use the same ref for lookup in :background_tasks.
      defp spawn_task_nolink(fun) do
        parent = self()
        owner_ref = make_ref()
        {pid, monitor_ref} = spawn_monitor(fn ->
          # Wait for parent to tell us the monitor ref to use as result tag
          ref = receive do
            {:task_ref, ^owner_ref, r} -> r
          after
            5_000 -> owner_ref  # fallback
          end
          result = fun.()
          send(parent, {ref, result})
        end)
        # Tell child which ref to use
        send(pid, {:task_ref, owner_ref, monitor_ref})
        %{pid: pid, ref: monitor_ref}
      end

      defp unwrap_step_result({:step_result, inner, writeback}), do: {inner, writeback}
      defp unwrap_step_result(other), do: {other, %{}}

      defp apply_pdict_writeback(wb) when is_map(wb) do
        for {k, v} <- wb, not is_nil(v), do: Process.put(k, v)
      end
      defp apply_pdict_writeback(_), do: :ok

      defp should_calibrate?(%Agent{config: config}) do
        count = get_in(config || %{}, ["cycle_count"]) || 0
        count > 0 and rem(count, 5) == 0
      end

      @doc "Return the calibrate tier based on cycle count: :calibrate_20 or :calibrate_5. Always returns a valid tier — if calibrate is running, it does real work."
      def calibrate_tier(%Agent{config: config}) do
        count = get_in(config || %{}, ["cycle_count"]) || 0
        cond do
          count > 0 and rem(count, 20) == 0 -> :calibrate_20
          true -> :calibrate_5
        end
      end

      defp increment_cycle_count(config) do
        config = config || %{}
        count = get_in(config, ["cycle_count"]) || 0
        put_in(config, ["cycle_count"], count + 1)
      end

      defp kill_running_step_task do
        case Process.get(:step_running_task) do
          %{ref: ref, pid: pid} ->
            Logger.info("#{__MODULE__} killing running step task #{inspect(pid)}")
            Process.demonitor(ref, [:flush])
            Process.exit(pid, :kill)
            tasks = Process.get(:background_tasks, %{})
            Process.put(:background_tasks, Map.delete(tasks, ref))
            Process.put(:step_running_task, nil)
          _ -> :ok
        end
      end

      defoverridable perceive: 1, plan: 1, act: 1, adapt: 1, calibrate: 1, describe_phase: 1, execute_step: 3, curate_context: 3, step_phases: 0, step_log_dir: 0, default_llm_backend: 0, default_config: 0, llm_backend_for_phase: 1

      @max_reboot_attempts 5
      def handle_info(:reboot, {:boot_failed, retries: x})
          when is_integer(x) and
                 x >= 0 and x < @max_reboot_attempts do
        Logger.debug("#{__MODULE__} rebooting...")

        case run_boot_sequence() do
          {:ok, agent_state} ->
            {:noreply, agent_state}

          {:error, reason} ->
            Logger.error("Failed to boot #{__MODULE__}, #{reason}. Scheduling reboot...")

            schedule_reboot_attempt()
            {:noreply, {:boot_failed, retries: x + 1}}
        end
      end

      def handle_info(:reboot, {:boot_failed, retries: x}) when is_integer(x) do
        Logger.error("#{__MODULE__} failed to boot after #{inspect(x)} retries...")

        {:noreply, :boot_failed}
      end
      # Background task completed successfully — {ref, result} is the standard Task pattern
      def handle_info({ref, result}, %Memelex.TidBit{data: %Agent{} = ag} = state) when is_reference(ref) do
        Process.demonitor(ref, [:flush])

        tasks = Process.get(:background_tasks, %{})
        case Map.pop(tasks, ref) do
          {{:step_task, meta}, remaining} ->
            Process.put(:background_tasks, remaining)
            Process.put(:step_running_task, nil)
            {actual_result, writeback} = unwrap_step_result(result)
            apply_pdict_writeback(writeback)
            handle_step_task_result(actual_result, meta, state)

          {{:substep_task, meta}, remaining} ->
            Process.put(:background_tasks, remaining)
            Process.put(:step_running_task, nil)
            {actual_result, writeback} = unwrap_step_result(result)
            apply_pdict_writeback(writeback)
            handle_substep_task_result(actual_result, meta, state)

          {{:chat_response, _original_message}, remaining} ->
            Process.put(:background_tasks, remaining)
            handle_background_chat_result(result, state)

          {{:phase_task, task_meta}, remaining} ->
            Process.put(:background_tasks, remaining)
            completed = Process.get(:completed_background_tasks, [])
            Process.put(:completed_background_tasks, completed ++ [%{
              id: task_meta.id, phase: task_meta.phase, label: task_meta.label,
              result: result, spawned_at: task_meta.spawned_at, completed_at: DateTime.utc_now()
            }])
            broadcast_background_task_event(ag, %{type: :completed, task_id: task_meta.id, phase: task_meta.phase, label: task_meta.label, result: result})
            {:noreply, state}

          {nil, _} ->
            {:noreply, state}
        end
      end

      # Background task crashed — {:DOWN, ref, :process, pid, reason}
      def handle_info({:DOWN, ref, :process, _pid, reason}, %Memelex.TidBit{data: %Agent{} = ag} = state) do
        tasks = Process.get(:background_tasks, %{})
        case Map.pop(tasks, ref) do
          {{:step_task, meta}, remaining} ->
            Process.put(:background_tasks, remaining)
            Process.put(:step_running_task, nil)
            Logger.error("#{__MODULE__} step task crashed: #{inspect(reason)}")
            handle_step_task_result({:error, {:task_crash, reason}}, meta, state)

          {{:substep_task, meta}, remaining} ->
            Process.put(:background_tasks, remaining)
            Process.put(:step_running_task, nil)
            Logger.error("#{__MODULE__} substep task crashed: #{inspect(reason)}")
            handle_substep_task_result({:error, {:task_crash, reason}}, meta, state)

          {{:chat_response, _msg}, remaining} ->
            Process.put(:background_tasks, remaining)
            Logger.warning("#{__MODULE__} background chat task failed: #{inspect(reason)}")
            {:noreply, state}

          {{:phase_task, task_meta}, remaining} ->
            Process.put(:background_tasks, remaining)
            Logger.warning("#{__MODULE__} background phase task #{task_meta.id} failed: #{inspect(reason)}")
            completed = Process.get(:completed_background_tasks, [])
            Process.put(:completed_background_tasks, completed ++ [%{
              id: task_meta.id, phase: task_meta.phase, label: task_meta.label,
              result: {:error, reason}, spawned_at: task_meta.spawned_at, completed_at: DateTime.utc_now()
            }])
            broadcast_background_task_event(ag, %{type: :failed, task_id: task_meta.id, phase: task_meta.phase, label: task_meta.label, reason: reason})
            {:noreply, state}

          {nil, _} ->
            {:noreply, state}
        end
      end

      defp handle_background_chat_result(result, %Memelex.TidBit{data: %Agent{} = agent} = state) do
        response_text = case result do
          {:ok, text} when is_binary(text) -> text
          {:ok, text, _meta} -> text
          text when is_binary(text) -> text
          other -> inspect(other)
        end

        agent_msg = %{
          "role" => "assistant",
          "content" => response_text,
          "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
        }

        new_agent = %{agent | chat_history: (agent.chat_history || []) ++ [agent_msg]}
        new_state = %{state | data: new_agent}
        broadcast_chat_message(new_agent, agent_msg)
        save_state(new_agent)
        {:noreply, new_state}
      end

      # Catch-all: handle late/orphaned port data from Claude CLI subprocess.
      # When the agent's execute_step spawns a Port (via ClaudeCli backend), the
      # port is owned by this GenServer. If any messages arrive after the
      # collect_stream_output/collect_port_output receive loop has returned,
      # they land here. Log and discard to prevent FunctionClauseError crashes.
      def handle_info({port, {:data, _data}}, state) when is_port(port) do
        Logger.debug("#{__MODULE__} ignoring late port data from #{inspect(port)}")
        {:noreply, state}
      end

      def handle_info({port, {:exit_status, _status}}, state) when is_port(port) do
        Logger.debug("#{__MODULE__} ignoring port exit status from #{inspect(port)}")
        {:noreply, state}
      end

      # Forward :stop_stream to the running Task so the CLI port receive loop gets it
      def handle_info(:stop_stream, %Memelex.TidBit{} = state) do
        case Process.get(:step_running_task) do
          %{pid: pid} -> send(pid, :stop_stream)
          _ -> :ok
        end
        {:noreply, state}
      end

      def handle_info(msg, state) do
        Logger.warning("#{__MODULE__} received unexpected message: #{inspect(msg, limit: 3, printable_limit: 200)}")
        {:noreply, state}
      end

      def run_boot_sequence do
        Logger.debug("#{__MODULE__} boot sequence running...")

        case Memelex.My.Wiki.get(%{uuid: uuid()}) do
          {:ok, %Memelex.TidBit{} = agent_t} ->
            Logger.debug("#{__MODULE__} found Agent TidBit: #{inspect(agent_t.title)}")
            agent_t = apply_default_config(agent_t)
            {updated_agent_t, _log_tidbit} = find_or_create_log_tidbit(agent_t)
            {:ok, updated_agent_t}

          # random note but - `is_binary` is a terrible name... is_binary should be is_bitstring and
          # is_bitsting should be just `is_bitstream` for what should be, `div8_
          # maybe `is_utf8_string` or `is_octet_bitstring` ? just unfortunate
          {:error, reason} when is_binary(reason) ->
            err = "#{__MODULE__} Boot failed! #{reason}"
            Logger.error(err)
            {:error, err}
        end
      end

      # Deep-merge default_config into agent config (defaults don't overwrite existing values)
      defp apply_default_config(%Memelex.TidBit{data: %Agent{config: config} = agent} = t) do
        defaults = default_config()
        if defaults == %{} do
          t
        else
          current = config || %{}
          merged = deep_merge_defaults(defaults, current)
          if merged != current do
            Logger.info("#{__MODULE__} applying default config: #{inspect(Map.keys(defaults))}")
            case Memelex.My.Wiki.modify(t, %{agent_config: merged}) do
              {:ok, new_t} -> new_t
              _ -> t
            end
          else
            t
          end
        end
      end

      # Merge defaults into existing — existing values always win.
      # For nested maps (like "llm_models"), merge at the inner level.
      defp deep_merge_defaults(defaults, existing) do
        Map.merge(defaults, existing, fn
          _k, default_v, existing_v when is_map(default_v) and is_map(existing_v) ->
            Map.merge(default_v, existing_v)
          _k, _default_v, existing_v -> existing_v
        end)
      end

      def save_state(%Memelex.TidBit{data: %Agent{} = agent_data} = tidbit) do
        Memelex.My.Wiki.update(tidbit, %{data: agent_data})
      end

      def save_state(%Agent{} = new_state) do
        # t = tidbit()
        # new_data = %{t.data | state: state}
        Memelex.My.Wiki.update(tidbit(), %{data: new_state})
      end

      @agent_logs_directory "/logs/agents"
      def agent_log_filepath(agent_t) do
        # get the directory we want to save the agent logs in
        directory =
          Memelex.Utils.ToolBag.memex_directory()
          |> Path.join(@agent_logs_directory)

        # create the directory if it doesn't exist yet
        if not File.exists?(directory) do
          File.mkdir_p(directory)
        end

        # get full filepath for the new file
        filename = tag() <> "_log.txt"
        external_filepath = directory |> Path.join("/#{filename}")

        # make a new text file if one hasn't been created yet
        if not File.exists?(external_filepath) do
          {:ok, file} = File.open(external_filepath, [:write])
          IO.binwrite(file, initial_log(agent_t) <> "\n\n")
          File.close(file)
        end

        external_filepath
      end

      def find_or_create_log_tidbit(%Memelex.TidBit{meta: []} = agent_t) do
        Logger.debug(
          "#{__MODULE__} no log found for agent #{inspect(agent_t.title)}, creating one now..."
        )

        create_new_log_tidbit(agent_t)
      end

      # TODO handle cases where there is more stuff in the meta for a particular tidbit, maybe shouldn't use meta for this at all...
      def find_or_create_log_tidbit(
            %Memelex.TidBit{meta: [%{"logfile_uuid" => logfile_uuid}]} = agent_t
          )
          when is_binary(logfile_uuid) do
        case Memelex.My.Wiki.get(logfile_uuid) do
          {:ok, %Memelex.TidBit{} = log_t} ->
            Logger.debug("#{__MODULE__} found #{log_t.title}")
            {agent_t, log_t}

          {:error, reason} ->
            raise "Expected #{agent_t.title} to have a log TidBit with uuid #{logfile_uuid}, but we couldn't find one.\n\n#{inspect(reason)}"
        end
      end

      def create_new_log_tidbit(%Memelex.TidBit{} = agent_t) do
        # TODO use linking here probably
        # this saves the new log tidbit in the DB, we also
        log_t =
          Memelex.My.Wiki.new(%{
            title: "Log for #{agent_t.title}",
            type: {:external, :textfile},
            tags: [tag()],
            # data: {:filepath, agent_log_filepath(agent_t)},
            data: %{"file_path" => agent_log_filepath(agent_t)},
            meta: [%{"agent_uuid" => agent_t.uuid}]
          })

        # now update the original agent TidBit
        # need to return the updated agent because when we make a new logfile we update this tidbit too
        # {updated_agent_t, log_t} = add_logfile_tidbit_to_meta(agent_t, log_t)
        updated_agent_t = add_logfile_tidbit_to_meta(agent_t, log_t)

        {updated_agent_t, log_t}
        # add_logfile_tidbit_to_meta(agent_t, log_t)
      end



def tag(%{name: name}) do
  String.downcase(name)
end

def initial_log(agent_t) do
  ~s|Initial log for #{agent_t.title}\n\n#{inspect(agent_t.data)}\n\n===\n\n|
end

@five_seconds :timer.seconds(5)
def schedule_reboot_attempt do
  schedule_reboot_attempt(@five_seconds)
end

def schedule_reboot_attempt(timer) do
  Process.send_after(self(), :reboot, timer)
end

def schedule_work_loop(agent_t, next_phase \\ nil)

def schedule_work_loop(_agent_t, next_phase) do
  base_delay = case get_agent_speed() do
    :run -> 500
    _ -> :timer.seconds(3)
  end

  # Apply cycle cooldown when starting a new cycle (transitioning to perceive)
  delay = if next_phase == :perceive do
    cooldown = get_cycle_cooldown()
    if cooldown > 0 do
      Logger.info("Cycle cooldown: waiting #{div(cooldown, 60_000)} minutes before next cycle")
      cooldown
    else
      base_delay
    end
  else
    base_delay
  end

  Process.send_after(self(), :work, delay)
end

defp get_cycle_cooldown do
  case tidbit() do
    %Memelex.TidBit{data: %Agent{config: config}} when is_map(config) ->
      config["cycle_cooldown_ms"] || 0
    _ -> 0
  end
rescue
  _ -> 0
end

def add_logfile_tidbit_to_meta(%Memelex.TidBit{} = agent_t, log_t) do
  # Wiki.update returns {:ok, updated_tidbit} — unwrap so callers get the tidbit directly.
  # Bug: previously returned the raw {:ok, tidbit} tuple, causing run_boot_sequence to
  # produce {:ok, {:ok, tidbit}} which crashed handle_continue with a CaseClauseError
  # on first boot of any newly-created agent.
  case Memelex.My.Wiki.update(agent_t, {:add_meta, %{"logfile_uuid" => log_t.uuid}}) do
    {:ok, updated_agent_t} -> updated_agent_t
    _ -> agent_t
  end
end

    end
  end
end
