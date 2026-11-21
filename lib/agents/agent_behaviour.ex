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

  @type phase_result ::
          {:ok, term()}
          | {:error, term()}
          | {:background, function(), term()}
          | :noop

  @callback perceive(state :: map()) :: {:ok, map()} | {:error, term()} | {:background, function(), term()}
  # @callback deliberate(state :: map()) :: {:ok, list()} | {:error, term()}
  @callback plan(state :: map()) :: {:ok, list()} | {:error, term()} | {:background, function(), term()}
  @callback act(state :: map()) :: {:ok, map()} | {:error, term()} | {:background, function(), term()}
  @callback adapt(state :: map()) :: {:ok, map()} | {:error, term()} | {:background, function(), term()}
  @callback calibrate(state :: map()) :: {:ok, map()} | {:error, term()} | {:background, function(), term()}
  @callback brainstorm(tidbit :: Memelex.TidBit.t()) :: phase_result()
  @callback rare_phases() :: [atom()]
  @callback describe_phase(phase :: atom()) :: [%{id: atom(), label: String.t()}]

  @callback execute_step(step_id :: atom(), phase :: atom(), context :: map(), tidbit :: map()) ::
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

      alias Memelex.Agents.Runtime

      # ── State wrapping helpers ──
      defp wrap_state(%Memelex.TidBit{} = tidbit), do: %{tidbit: tidbit, runtime: %Runtime{}}
      defp wrap_state(%{tidbit: _, runtime: _} = already), do: already

      defp unwrap_tidbit(%{tidbit: t}), do: t
      defp unwrap_tidbit(%Memelex.TidBit{} = t), do: t

      defp update_tidbit(%{runtime: r}, new_t), do: %{tidbit: new_t, runtime: r}

      defp update_runtime(%{tidbit: t, runtime: r}, updates) when is_map(updates) do
        %{tidbit: t, runtime: struct(r, updates)}
      end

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

        # Only compile the source if the module isn't loaded yet. During bulk
        # startup the AgentHandler pre-compiles all agent modules in parallel,
        # so this should already be a no-op for auto-booted agents.
        try do
          case Code.ensure_loaded(__MODULE__) do
            {:module, _} ->
              :ok
            _ ->
              source = Memelex.Utils.AgentUtils.find_agent_source_file(Memelex.Utils.ToolBag.memex_directory(), tag())
              if File.exists?(source), do: Code.compile_file(source)
          end
        rescue
          e -> Logger.warning("Module reload on boot failed: #{Exception.message(e)}")
        end

        case run_boot_sequence() do
          {:ok, %Memelex.TidBit{data: %Agent{status: :active}} = agent_t} ->
            Logger.debug("#{__MODULE__} boot sequence complete. Agent is active.")

            # on_boot/0 is the agent's opportunity to run custom one-time init
            # — e.g. registering native Quicksilver tools, starting owned child
            # processes, warming caches. Default no-op (:ok). Failures are
            # logged but do NOT abort the boot — the agent still comes up.
            try do
              __MODULE__.on_boot()
            rescue
              e ->
                Logger.error("#{__MODULE__}.on_boot/0 raised: #{Exception.message(e)}")
            catch
              :exit, reason ->
                Logger.error("#{__MODULE__}.on_boot/0 exited: #{inspect(reason)}")
            end

            # New execution model: boot into paused by default
            state = wrap_state(agent_t)
            state = update_runtime(state, %{execution_status: :paused, run_speed: :run})

            {agent_t, state} = if resume_speed_on_boot?(agent_t) do
              state = restore_speed_from_config(agent_t, state)
              {agent_t, state}
            else
              state = update_runtime(state, %{slow_run: false})
              {reset_speed_to_stopped(agent_t), state}
            end
            state = update_tidbit(state, agent_t)
            maybe_start_work_loop(agent_t)
            {:noreply, state}

          {:ok, %Memelex.TidBit{data: %Agent{status: s}} = agent_t}  ->
            Logger.debug("#{__MODULE__} has status: #{inspect s}")
            {:noreply, wrap_state(agent_t)}

          {:error, reason} ->
            Logger.error("Failed to boot #{__MODULE__}, #{reason}. Scheduling reboot...")
            schedule_reboot_attempt()
            {:noreply, {:boot_failed, retries: 0}}
        end
      end

      # Activate: set status to :active (process is running, run_policy controls phase advancement)
      def handle_call(:activate, _from, %{tidbit: %Memelex.TidBit{data: %Agent{status: :inactive}} = t_state} = state) do
        {:ok, new_t_state} = Memelex.My.Wiki.modify(t_state, %{agent_status: :active})
        # Restore speed setting from config
        state = restore_speed_from_config(new_t_state, state)
        maybe_start_work_loop(new_t_state)
        {:reply, {:ok, new_t_state}, update_tidbit(state, new_t_state)}
      end

      def handle_call(:activate, _from, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active}} = t_state} = state) do
        # Already active, just return current state
        {:reply, {:ok, t_state}, state}
      end

      # Stop: set all phases to :await_approval (legacy wrapper)
      def handle_call(:stop, _from, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active}} = t_state} = state) do
        # Kill any running step task immediately
        state = kill_running_step_task(state)
        {:ok, new_t_state} = Memelex.My.Wiki.modify(t_state, %{agent_run_policy: Agent.default_run_policy()})
        Logger.info("Agent stopped — killed running task, set all phases to await_approval")
        {:reply, {:ok, new_t_state}, update_tidbit(state, new_t_state)}
      end

      def handle_call(:stop, _from, %{tidbit: %Memelex.TidBit{} = t_state} = state) do
        {:reply, {:ok, t_state}, state}
      end

      # Run: set all phases to :auto (legacy wrapper)
      def handle_call(:run, _from, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active}} = t_state} = state) do
        {:ok, new_t_state} = Memelex.My.Wiki.modify(t_state, %{agent_run_policy: Agent.all_auto_policy()})
        maybe_start_work_loop(new_t_state)
        {:reply, {:ok, new_t_state}, update_tidbit(state, new_t_state)}
      end

      def handle_call(:run, _from, %{tidbit: %Memelex.TidBit{} = t_state} = state) do
        {:reply, {:ok, t_state}, state}
      end

      # Set run policy: per-phase control
      def handle_call({:set_run_policy, policy}, _from, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active}} = t_state} = state) when is_map(policy) do
        {:ok, new_t_state} = Memelex.My.Wiki.modify(t_state, %{agent_run_policy: policy})
        maybe_start_work_loop(new_t_state)
        {:reply, {:ok, new_t_state}, update_tidbit(state, new_t_state)}
      end

      def handle_call({:set_run_policy, _policy}, _from, %{tidbit: %Memelex.TidBit{}} = state) do
        {:reply, {:error, :not_active}, state}
      end

      def handle_call({:set_llm_backend, phase, backend}, _from, %{tidbit: %Memelex.TidBit{} = t_state} = state)
          when phase in [:perceive, :plan, :act, :adapt, :calibrate] and is_atom(backend) do
        current = get_in(t_state.data.config || %{}, ["llm_backends"]) || %{}
        new_backends = Map.put(current, to_string(phase), to_string(backend))
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: %{"llm_backends" => new_backends}})
        {:reply, :ok, update_tidbit(state, new_t)}
      end

      # ══════════════════════════════════════════════════════════════
      # Execution Controls: Pause / Step / Next / Play
      #
      # Debugger-style model:
      #   Pause  — hard stop, kill in-flight work
      #   Step   — execute one substep, return to paused
      #   Next   — execute entire current phase, return to paused
      #   Play   — auto-advance continuously (slow = 3s delay, fast = 500ms)
      #
      # State: execution_status (:paused | :playing)
      #        play_speed (:slow | :fast)
      # ══════════════════════════════════════════════════════════════

      # Legacy set_speed compat — maps old atoms to new model
      def handle_call({:set_speed, speed}, _from, %{tidbit: %Memelex.TidBit{}} = state)
          when speed in [:stopped, :walk, :run, :sprint, :paused, :playing] do
        GenServer.cast(self(), speed_to_action(speed))
        {:reply, :ok, state}
      end

      def handle_cast({:set_speed, speed}, %{tidbit: %Memelex.TidBit{}} = state)
          when speed in [:stopped, :walk, :run, :sprint, :paused, :playing] do
        handle_cast(speed_to_action(speed), state)
      end

      defp speed_to_action(:stopped), do: :pause
      defp speed_to_action(:paused), do: :pause
      defp speed_to_action(:walk), do: {:play, :slow}
      defp speed_to_action(:run), do: {:play, :fast}
      defp speed_to_action(:sprint), do: {:play, :fast}
      defp speed_to_action(:playing), do: {:play, :fast}

      # ── Pause: HARD STOP ──
      # Kill in-flight LLM call, mark as paused, stop immediately.
      def handle_cast(:pause, %{tidbit: %Memelex.TidBit{data: %Agent{} = ag_state} = t_state} = state) do
        Logger.info("#{__MODULE__} PAUSE")
        state = update_runtime(state, %{execution_status: :paused, play_speed: nil})

        # Kill any running step task immediately
        was_running = state.runtime.step_running_task != nil
        state = kill_running_step_task(state)

        # If a step was running, broadcast it as :awaiting (ready to resume)
        if was_running do
          r = state.runtime
          phase = r.step_phase || ag_state.loop_phase

          broadcast_step_update(ag_state, %{
            phase: phase,
            status: :step_mode,
            steps: build_step_broadcast(r.step_specs || [], r.step_index || 0, r,
              summaries: r.step_summaries || %{}),
            findings: r.step_findings || [],
            step_results: r.step_context || %{}
          }, state)
        end

        config = Map.put(t_state.data.config || %{}, "speed", "paused")
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: config})
        {:noreply, update_tidbit(state, new_t)}
      end

      # ── Play: auto-advance continuously ──
      # :fast    = 500ms between steps, 500ms between phases (full speed)
      # :slow    = 3s between steps (visibility), 500ms between phases
      # :trickle = 500ms between steps, 8s between phases (human-readable
      #            pacing across phase boundaries — for watching cycles)
      def handle_cast({:play, play_speed}, %{tidbit: %Memelex.TidBit{} = t_state} = state)
          when play_speed in [:slow, :fast, :trickle] do
        Logger.info("#{__MODULE__} PLAY (#{play_speed})")
        state = update_runtime(state, %{execution_status: :playing, play_speed: play_speed})

        speed_str =
          case play_speed do
            :slow -> "playing_slow"
            :trickle -> "playing_trickle"
            _ -> "playing_fast"
          end

        config = Map.put(t_state.data.config || %{}, "speed", speed_str)
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: config})

        # Start advancing if not already in a step queue
        if state.runtime.step_queue == nil do
          GenServer.cast(self(), :nudge)
        else
          delay = if play_speed == :slow, do: 3_000, else: 500
          Process.send_after(self(), :slow_run_advance, delay)
        end
        {:noreply, update_tidbit(state, new_t)}
      end

      # ── Next: execute entire current phase, then pause ──
      def handle_cast(:next_phase, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active}} = t_state} = state) do
        Logger.info("#{__MODULE__} NEXT (run entire phase then pause)")
        # Temporarily play fast, but set a flag to pause after phase completes
        state = update_runtime(state, %{execution_status: :playing, play_speed: :fast, pause_after_phase: true})

        config = Map.put(t_state.data.config || %{}, "speed", "playing_fast")
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: config})

        if state.runtime.step_queue == nil do
          GenServer.cast(self(), :nudge)
        else
          Process.send_after(self(), :slow_run_advance, 0)
        end
        {:noreply, update_tidbit(state, new_t)}
      end

      def handle_cast(:next_phase, state), do: {:noreply, state}

      def handle_cast({:set_llm_backend, phase, backend}, %{tidbit: %Memelex.TidBit{} = t_state} = state)
          when phase in [:perceive, :plan, :act, :adapt, :calibrate] and is_atom(backend) do
        current = get_in(t_state.data.config || %{}, ["llm_backends"]) || %{}
        new_backends = Map.put(current, to_string(phase), to_string(backend))
        {:ok, new_t} = Memelex.My.Wiki.modify(t_state, %{agent_config: %{"llm_backends" => new_backends}})
        {:noreply, update_tidbit(state, new_t)}
      end

      # Deactivate: set status to :inactive
      def handle_call(:deactivate, _from, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active}} = t_state} = state) do
        {:ok, new_t_state} = Memelex.My.Wiki.modify(t_state, %{agent_status: :inactive})
        {:reply, {:ok, new_t_state}, update_tidbit(state, new_t_state)}
      end

      def handle_call(:deactivate, _from, %{tidbit: %Memelex.TidBit{data: %Agent{status: :inactive}} = t_state} = state) do
        {:reply, {:ok, t_state}, state}
      end

      def handle_call(:get_state, _from, state) do
        {:reply, unwrap_tidbit(state), state}
      end

      @doc "Return current step pipeline progress for live UI sync."
      def handle_call(:get_step_progress, _from, state) do
        r = state.runtime
        step_specs = r.step_specs
        step_index = r.step_index

        steps = if step_specs && step_index do
          build_step_broadcast(step_specs, step_index, r, summaries: r.step_summaries || %{})
        else
          nil
        end

        progress = %{
          phase: r.step_phase,
          steps: steps,
          step_results: r.step_context || %{},
          step_timings: step_timings(state)
        }
        {:reply, progress, state}
      end

      def handle_call(:get_step_queue, _from, state) do
        {:reply, state.runtime.step_queue, state}
      end

      def handle_call(:get_step_index, _from, state) do
        {:reply, state.runtime.step_index, state}
      end

      # ── Goal CRUD (works from IEx, no step context needed) ──

      def handle_call(:get_goals, _from, %{tidbit: %Memelex.TidBit{data: %Agent{goals: goals}}} = state) do
        {:reply, goals || [], state}
      end

      def handle_call({:add_goal, text, horizon}, _from, %{tidbit: %Memelex.TidBit{data: %Agent{} = agent}} = state) do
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
        {:ok, new_t} = save_state(new_agent)
        {:reply, :ok, update_tidbit(state, new_t)}
      end

      def handle_call({:remove_goal, index}, _from, %{tidbit: %Memelex.TidBit{data: %Agent{} = agent}} = state) when is_integer(index) do
        goals = agent.goals || []
        if index >= 0 and index < length(goals) do
          new_goals = List.delete_at(goals, index)
          new_agent = %{agent | goals: new_goals}
          {:ok, new_t} = save_state(new_agent)
          {:reply, :ok, update_tidbit(state, new_t)}
        else
          {:reply, {:error, :out_of_range}, state}
        end
      end

      def handle_call({:set_goals, goals}, _from, %{tidbit: %Memelex.TidBit{data: %Agent{} = agent}} = state) when is_list(goals) do
        new_agent = %{agent | goals: goals}
        {:ok, new_t} = save_state(new_agent)
        {:reply, :ok, update_tidbit(state, new_t)}
      end

      @doc """
      Lean status snapshot — always responds fast, no heavy data.
      Returns a map with everything needed to understand what the agent is doing.
      """
      def handle_call(:status, _from, %{tidbit: %Memelex.TidBit{data: %Agent{} = agent}} = state) do
        r = state.runtime
        step_queue = r.step_queue
        step_index = r.step_index
        substep_queue = r.substep_queue
        substep_index = r.substep_index

        current_step = if step_queue && step_index && step_index < length(step_queue) do
          Enum.at(step_queue, step_index)
        end

        current_substep = if substep_queue && substep_index && substep_index < length(substep_queue) do
          Enum.at(substep_queue, substep_index)
        end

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
          busy: r.step_running_task != nil,

          # Task queue summary (count, not the full list)
          task_count: if(is_list(agent.plans), do: length(agent.plans), else: 0),
          finding_count: length(r.step_findings || []),

          # Timing
          step_timings: r.step_timings || %{},

          # Last stream text (tail only)
          stream_tail: case r.step_stream_text do
            nil -> nil
            text -> text |> String.split("\n") |> Enum.take(-3) |> Enum.join("\n")
          end
        }

        {:reply, status, state}
      end

      def handle_call(:get_pipeline_state, _from, state) do
        r = state.runtime

        pipeline = %{
          step_queue: r.step_queue,
          step_index: r.step_index,
          step_context: r.step_context,
          step_summaries: r.step_summaries || %{},
          step_specs: r.step_specs,
          substep_queue: r.substep_queue,
          substep_index: r.substep_index,
          substep_context: r.substep_context,
          step_findings: r.step_findings || [],
          step_timings: step_timings(state),
          stream_text: r.step_stream_text
        }

        # Build a phase_progress-style broadcast so the GUI can use it directly
        progress = if r.step_queue do
          running_index = r.step_index || 0
          is_done = running_index >= length(r.step_queue)
          %{
            status: if(is_done, do: :awaiting_review, else: :step_mode),
            steps: build_step_broadcast(r.step_specs || [], running_index, r,
              summaries: r.step_summaries || %{}),
            step_results: r.step_context || %{},
            step_timings: step_timings(state)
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

      # Remove a task from this agent's queue — atomic side-effect chain:
      # prune from active project's tasks list, then delete the task tidbit.
      # Both mutations fire wiki events that downstream stores listen for,
      # so the GUI updates without direct poking.
      def handle_call({:remove_task, task_uuid}, _from, %{tidbit: tidbit} = state) when is_binary(task_uuid) do
        agent_tag =
          tidbit.data
          |> Map.get(:name, "")
          |> to_string()
          |> String.downcase()
          |> String.replace(~r/\s+/, "_")

        pruned =
          try do
            Memelex.My.Projects.active()
            |> Enum.filter(fn p ->
              is_map(p.data) and to_string(Map.get(p.data, :lead, "")) == agent_tag
            end)
            |> Enum.reduce(0, fn project, acc ->
              tasks = Map.get(project.data, :tasks, []) || []
              if task_uuid in tasks do
                new_tasks = List.delete(tasks, task_uuid)
                Memelex.My.Projects.update(project.uuid, %{tasks: new_tasks})
                acc + 1
              else
                acc
              end
            end)
          rescue
            _ -> 0
          end

        deleted? =
          case Memelex.My.Wiki.get(task_uuid) do
            {:ok, t} ->
              Memelex.My.Wiki.delete(t)
              true

            _ ->
              false
          end

        Logger.info("#{__MODULE__} remove_task #{task_uuid}: pruned from #{pruned} project(s), tidbit_deleted=#{deleted?}")
        {:reply, {:ok, %{pruned_from: pruned, tidbit_deleted: deleted?}}, state}
      end

      # Catch-all: prevent crashes from unmatched calls (critical for long-running agents)
      def handle_call(msg, _from, state) do
        Logger.warning("#{__MODULE__} received unmatched call: #{inspect(msg, limit: 3, printable_limit: 200)}")
        {:reply, {:error, :unmatched_call}, state}
      end

      # ── Update Sit Rep: overwrite agent's situation report ──
      def handle_cast(
            {:update_sit_rep, text},
            %{tidbit: %Memelex.TidBit{data: %Agent{} = agent} = t_state} = state
          ) when is_binary(text) do
        Logger.info("#{__MODULE__} UPDATE_SIT_REP (#{byte_size(text)} bytes)")

        timestamp = DateTime.utc_now() |> DateTime.to_iso8601()
        new_agent = %{agent | sit_rep: text, sit_rep_updated_at: timestamp}
        new_t_state = %{t_state | data: new_agent}

        save_state(new_t_state)

        # Broadcast so the UI picks up the change immediately
        Merlinex.Utils.PubSub.broadcast(
          topic: {:agent_update, t_state.uuid},
          msg: {:agent_sit_rep_updated, t_state.uuid, text, timestamp}
        )

        {:noreply, update_tidbit(state, new_t_state)}
      rescue
        _ -> {:noreply, state}
      end

      # ── Ask User: post question to chat, flag awaiting reply, pause ──
      def handle_cast(
            {:ask_user, question},
            %{tidbit: %Memelex.TidBit{data: %Agent{} = agent} = t_state} = state
          ) when is_binary(question) do
        Logger.info("#{__MODULE__} ASK_USER: #{String.slice(question, 0, 100)}")

        # Persist the question as a chat message from this agent
        agent_msg = persist_chat_message(t_state, agent_sender_tag(), question, %{
          "role" => "assistant",
          "question" => true
        })

        # Update agent struct: add to chat_history, set waiting flag
        new_agent = %{
          agent |
          chat_history: (agent.chat_history || []) ++ [agent_msg],
          awaiting_user_reply: true,
          pending_question: question
        }
        new_t_state = %{t_state | data: new_agent}

        broadcast_chat_message(new_agent, agent_msg)

        # Pause the loop so the autonomous cycle halts until user replies
        GenServer.cast(self(), :pause)

        {:noreply, update_tidbit(state, new_t_state)}
      end

      @doc false
      def handle_cast(
            {:chat_message_from, from_name, message},
            %{tidbit: %Memelex.TidBit{data: %Agent{} = agent} = t_state} = state
          ) when is_binary(from_name) and is_binary(message) do
        agent_msg = persist_chat_message(t_state, "agent:" <> from_name, message, %{"role" => "agent", "from" => from_name})

        updated_history = (agent.chat_history || []) ++ [agent_msg]
        new_agent = %{agent | chat_history: updated_history}
        new_t_state = %{t_state | data: new_agent}

        broadcast_chat_message(new_agent, agent_msg)

        Logger.info("#{__MODULE__} received message from #{from_name}: #{String.slice(message, 0, 80)}")
        {:noreply, update_tidbit(state, new_t_state)}
      end

      @doc false
      def handle_cast(
            {:chat_message, message},
            %{tidbit: %Memelex.TidBit{data: %Agent{} = agent} = t_state} = state
          ) when is_binary(message) do
        # Persist the owner message to chat_messages (SQLite) and get the in-memory shape
        user_msg = persist_chat_message(t_state, "owner", message, %{"role" => "user"})

        # If the agent was waiting for Luke's reply, clear the flag and auto-resume
        was_waiting = agent.awaiting_user_reply == true
        new_agent_base = if was_waiting do
          %{agent | awaiting_user_reply: false, pending_question: nil}
        else
          agent
        end

        # Add to in-memory chat_history so same-cycle reads (e.g. check_chat step) see it
        updated_history = (new_agent_base.chat_history || []) ++ [user_msg]
        new_agent = %{new_agent_base | chat_history: updated_history}
        new_t_state = %{t_state | data: new_agent}
        new_state = update_tidbit(state, new_t_state)

        broadcast_chat_message(new_agent, user_msg)

        if was_waiting do
          Logger.info("#{__MODULE__} auto-resuming from awaiting_user_reply")
          GenServer.cast(self(), {:play, :fast})
        end

        # Call the overridable handle_chat callback for agent-specific responses
        case handle_chat(message, new_t_state) do
          {:reply, response_text, final_t_state} ->
            # Agent wants to respond immediately
            agent_msg = persist_chat_message(final_t_state, agent_sender_tag(), response_text, %{"role" => "assistant"})
            final_agent = %{final_t_state.data | chat_history: final_t_state.data.chat_history ++ [agent_msg]}
            final_t_state = %{final_t_state | data: final_agent}
            broadcast_chat_message(final_agent, agent_msg)
            {:noreply, update_tidbit(state, final_t_state)}

          {:background, task_fn, final_t_state} ->
            # Spawn async task — doesn't block the GenServer
            task = spawn_task_nolink(task_fn)
            tasks = state.runtime.background_tasks
            state = update_runtime(state, %{background_tasks: Map.put(tasks, task.ref, {:chat_response, message})})
            {:noreply, update_tidbit(state, final_t_state)}

          {:noreply, final_t_state} ->
            {:noreply, update_tidbit(state, final_t_state)}

          _ ->
            {:noreply, new_state}
        end
      end

      # Persist a chat message through the dedicated chat tables.
      # Returns an in-memory map shape matching the legacy chat_history entry format
      # so existing callers (check_chat step, UI rendering) keep working unchanged.
      defp persist_chat_message(t_state, sender, content, extra_fields, extra_metadata \\ %{}) do
        timestamp = DateTime.utc_now() |> DateTime.to_iso8601()

        {:ok, channel_id} = Memelex.My.Agents.dm_channel_for(t_state)
        Memelex.My.Chat.post(channel_id, sender, content,
          timestamp: timestamp,
          metadata: extra_metadata
        )

        extra_fields
        |> Map.put("content", content)
        |> Map.put("timestamp", timestamp)
        |> Map.put("metadata", extra_metadata)
      end

      defp agent_sender_tag do
        "agent:" <> tag()
      end

      @doc """
      System prompt for chat responses. Default uses `description/0` if the
      agent exports it, plus a generic "you are an agent" fallback. Override
      to provide a richer prompt (e.g. read from a prompt file).
      """
      def chat_system_prompt do
        name = __MODULE__ |> Module.split() |> List.last()
        desc = if function_exported?(__MODULE__, :description, 0) do
          apply(__MODULE__, :description, [])
        else
          ""
        end
        "You are #{name}. #{desc}"
      end

      @doc """
      Called when the agent receives a chat message. Default implementation
      spawns an async background task that calls the LLM and replies — chat
      works even while the agent is paused mid-PPAA cycle. Agents can
      override for custom behavior.

      Return shapes:
        `{:background, task_fn, tidbit}` — spawn async task (default pattern)
        `{:reply, response_text, state}` — sync immediate reply
        `{:noreply, state}` — silent acknowledgment
      """
      def handle_chat(message, %Memelex.TidBit{data: %Agent{} = agent} = tidbit) do
        percepts = agent.percepts || []
        notes = agent.notes || []
        recent_chat = (agent.chat_history || []) |> Enum.take(-10)

        system = chat_system_prompt()

        chat_context = Enum.map_join(recent_chat, "\n", fn m ->
          role = Map.get(m, "role", Map.get(m, :role, "?"))
          content = Map.get(m, "content", Map.get(m, :content, ""))
          "#{role}: #{content}"
        end)

        notes_text = if length(notes) > 0 do
          "\nYour notes: #{Enum.map_join(Enum.take(notes, -5), ", ", &inspect/1)}"
        else
          ""
        end

        agent_uuid = uuid()
        task_fn = fn ->
          {:ok, collector} = Memelex.Agents.TraceCollector.start()

          chat_stream_cb = fn event ->
            Merlinex.Utils.PubSub.broadcast(
              topic: {:agent_update, agent_uuid},
              msg: {:chat_stream_event, event}
            )
            Memelex.Agents.TraceCollector.record(collector, event)
          end

          messages = [
            %{role: "system", content: """
            #{system}

            You are responding to a direct message from Luke. Be warm, helpful, and concise.
            You have context from your current observations and notes.

            Current observations: #{inspect(percepts, pretty: true, limit: 200)}
            #{notes_text}

            Recent conversation:
            #{chat_context}
            """},
            %{role: "user", content: message}
          ]

          case llm_complete(messages, :act, timeout: 180_000, stream_callback: chat_stream_cb) do
            {:ok, text} ->
              trace = Memelex.Agents.TraceCollector.drain(collector)
              {:ok, text, trace}
            other ->
              Memelex.Agents.TraceCollector.stop(collector)
              other
          end
        end

        {:background, task_fn, tidbit}
      end

      @doc """
      Whether this agent should bypass MCP write-scope enforcement. Default: false.

      Override in trusted agents (e.g. personal assistants) that need to update
      tidbits outside their own tag namespace. When true, `enforce_write_scope`
      in `MemelexMcp.Tools` skips the agent_tag-in-tags check for MCP writes
      originating from this agent.
      """
      def privileged_writes?, do: false

      @doc """
      One-time per-boot hook. Called from `handle_continue(:boot_sequence)` after
      the agent tidbit has loaded successfully but before the work loop starts.

      Override to run custom init — register Quicksilver native tools, start
      owned child GenServers (kind-2 sub-agents), warm caches, etc. Default
      is no-op.

      Failures are logged but do not abort the agent's boot.
      """
      def on_boot, do: :ok

      defoverridable handle_chat: 2, chat_system_prompt: 0, privileged_writes?: 0, on_boot: 0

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
          "run_id" => opts[:run_id]
        }

        # Include step details if provided
        entry = case opts[:steps] do
          steps when is_list(steps) and steps != [] ->
            Map.put(entry, "steps", Enum.map(steps, fn s ->
              %{
                "id" => to_string(s[:id] || s["id"] || "unknown"),
                "label" => to_string(s[:label] || s["label"] || ""),
                "summary" => to_string(Map.get(opts[:step_summaries] || %{}, s[:id] || s["id"], "")),
                "result" => safe_inspect(Map.get(opts[:step_results] || %{}, s[:id] || s["id"])),
                "timing_ms" => Map.get(opts[:step_timings] || %{}, s[:id] || s["id"])
              }
            end))
          _ -> entry
        end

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
      # Returns {result, state} where result is {:ok, data, notes} | {:error, reason}
      defp handle_phase_result({:background, task_fn, partial_result}, phase, ag_state, state) do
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

        # Store in background_tasks on runtime
        tasks = state.runtime.background_tasks
        task_info = {:phase_task, %{id: task_id, phase: phase, label: "Background #{phase}", spawned_at: DateTime.utc_now()}}
        state = update_runtime(state, %{background_tasks: Map.put(tasks, task.ref, task_info)})

        # Broadcast for GUI
        broadcast_background_task_event(ag_state, %{type: :spawned, task_id: task_id, phase: phase, label: "Background #{phase}"})

        # Return partial_result as a normal success — loop advances
        {{:ok, partial_result, "Background task #{task_id} spawned for #{phase}"}, state}
      end

      # Phase returned :noop — nothing happened, skip history/persist/summary
      defp handle_phase_result(:noop, _phase, _ag_state, state), do: {:noop, state}

      defp handle_phase_result(other, _phase, _ag_state, state), do: {extract_result(other), state}

      defp next_phase(:perceive), do: :plan
      defp next_phase(:plan), do: :act
      defp next_phase(:act), do: :adapt
      defp next_phase(:adapt), do: :perceive
      defp next_phase(:calibrate), do: :perceive

      # Fleet default: auto-pause after Calibrate. Cycles-then-rest rhythm — the operator
      # decides when to resume. Keeps agents from spamming compute unattended, makes
      # Calibrate a meaningful checkpoint where work is reviewed before the next burst.
      defp should_auto_continue?(%Agent{}, :calibrate, state) do
        state = update_runtime(state, %{execution_status: :paused, play_speed: nil})
        Logger.info("#{__MODULE__} auto-pausing after calibrate")
        {false, state}
      end

      defp should_auto_continue?(%Agent{}, _completed_phase, state) do
        # Check if we should pause after this phase (Step Phase / Next button)
        if state.runtime.pause_after_phase do
          state = update_runtime(state, %{pause_after_phase: false, execution_status: :paused, play_speed: nil})
          Logger.info("#{__MODULE__} pausing after phase (Next mode)")
          {false, state}
        else
          # Run mode = always continue. Step/Step Phase never reach here
          # (they set pause_after_phase which triggers above). Per-phase
          # run_policy is no longer consulted — Run means autonomous.
          result = state.runtime.execution_status == :playing
          {result, state}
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
      - PASS if the step is a planning, review, or preparation step (e.g., "review_plan", "prepare_action_plan", "update_tactical_plan", "check_user_chat") and the result is a plan, task list, review summary, or assessment — producing plans IS the work for these steps
      - FAIL if the step is an execution step (e.g., "execute_tasks", "commit_changes", "run_tests") and the result just describes/suggests what SHOULD be done without evidence of execution
      - FAIL if status is "suggestion" on an execution step
      - When in doubt, PASS — false negatives are worse than false positives

      Respond with EXACTLY one word: PASS or FAIL. Nothing else — no explanation, no newlines, no quotes.
      """

      def sanity_check_enabled? do
        # On by default — local LLM review is free (GPU), catches false positives.
        # Disable per-agent via config "sanity_check" => false
        true
      end
      defoverridable sanity_check_enabled?: 0

      @doc """
      Whether the agent should halt on step failure (after max retries) in Run mode.
      Default: false — record the failure and continue to the next step. Adapt phase
      can analyze failures and self-correct.
      Override to `true` for agents where any step failure is critical.
      Also configurable via agent config: `"halt_on_fail" => true`.
      """
      def halt_on_step_failure? do
        case tidbit() do
          %Memelex.TidBit{data: %Agent{config: config}} when is_map(config) ->
            config["halt_on_fail"] == true
          _ -> false
        end
      end
      defoverridable halt_on_step_failure?: 0

      defp run_sanity_check(step_id, result, state \\ nil) do
        if sanity_check_enabled?() do
          # printable_limit: 500 keeps the full prompt under Gemma 4 E4B's 4096
          # ctx window. Larger results (like full tactical plans in review_plan)
          # previously overflowed → 400 from llama-server → empty response
          # → UNCLEAR verdict. See ch 49 §Sanity-check context overflow.
          result_str = inspect(result, limit: 1000, printable_limit: 500)

          {run_id, phase} = case state do
            %{runtime: r} -> {r.step_run_id || r.cycle_run_id, r.step_phase}
            _ -> {nil, nil}
          end

          prompt = @sanity_check_prompt
            |> String.replace("{{step_id}}", to_string(step_id))
            |> String.replace("{{result}}", result_str)

          # Pure completion — the LLM responds with PASS or FAIL directly.
          # No tool use, no filesystem round-trip, no agentic harness needed.
          #
          # Ch 49 Stage 1.0 landed 2026-04-21: sanity checks route to the
          # Anthropic direct API (Haiku 4.5) instead of Claude CLI. This drops
          # sanity-check load off the Claude CLI rate-limit budget entirely —
          # independent pool. Per-token cost is ~$0.00005/call (Haiku pricing);
          # tracked via the cost framework in ch 49.
          #
          # If Anthropic API fails (network, quota, auth), response_text
          # becomes "" → parse_sanity_verdict returns {:inconclusive, ...} →
          # run_sanity_check returns :inconclusive → caller proceeds with a
          # warning log. Graceful degradation; no cascade failure.
          # max_tokens: 1024 because Gemma 4 is a reasoning model — it emits
          # chain-of-thought (~400 tokens) before the final PASS/FAIL lands in
          # `content`. Any budget under ~500 → content arrives empty → inconclusive.
          response_text =
            case Quicksilver.LlmEngine.complete(
                   [%{role: "user", content: prompt}],
                   backend: :llama_cpp,
                   max_tokens: 1024,
                   timeout: 60_000
                 ) do
              {:ok, text} when is_binary(text) -> text
              {:ok, text, _extras} when is_binary(text) -> text
              text when is_binary(text) -> text
              _ -> ""
            end

          verdict = parse_sanity_verdict(response_text)

          # Persist verdict to disk deterministically for audit (no LLM involved).
          verdict_path = sanity_check_verdict_path(step_id, run_id, phase)
          File.mkdir_p!(Path.dirname(verdict_path))
          verdict_word = case verdict do
            {:pass, _} -> "PASS"
            {:fail, _} -> "FAIL"
            {:inconclusive, _} -> "UNCLEAR"
          end
          File.write!(verdict_path, verdict_word)

          persist_sanity_check(step_id, verdict, result_str, run_id, phase)

          case verdict do
            {:pass, text} ->
              Logger.info("Sanity check PASSED for #{step_id}: #{String.slice(text, 0, 150)}")
              :pass
            {:fail, text} ->
              Logger.warning("Sanity check FAILED for #{step_id}: #{String.slice(text, 0, 200)}")
              {:fail, String.slice(text, 0, 200)}
            {:inconclusive, text} ->
              Logger.warning("Sanity check INCONCLUSIVE for #{step_id} — caller decides: #{String.slice(text, 0, 200)}")
              :inconclusive
          end
        else
          :pass
        end
      end

      defp parse_sanity_verdict(text) do
        trimmed = String.trim(text || "")
        upcased = String.upcase(trimmed)

        cond do
          String.starts_with?(upcased, "FAIL") -> {:fail, trimmed}
          String.starts_with?(upcased, "PASS") -> {:pass, trimmed}
          Regex.match?(~r/\bFAIL\b/, upcased) -> {:fail, trimmed}
          Regex.match?(~r/\bPASS\b/, upcased) -> {:pass, trimmed}
          true -> {:inconclusive, "LLM response unclear: #{String.slice(trimmed, 0, 100)}"}
        end
      end

      defp sanity_check_verdict_path(step_id, run_id, phase) do
        log_dir = step_log_dir()
        if log_dir do
          Path.join([log_dir, run_id || "current", to_string(phase || "unknown"), "#{step_id}_sanity_verdict.txt"])
        else
          Path.join([System.tmp_dir!(), "sanity_check_#{step_id}_#{System.monotonic_time()}.txt"])
        end
      end

      defp persist_sanity_check(step_id, {verdict_atom, response_text}, result_str, run_id, phase) do
        log_dir = step_log_dir()
        if log_dir do
          dir = Path.join([log_dir, run_id || "current", to_string(phase || "unknown")])
          File.mkdir_p!(dir)
          path = Path.join(dir, "#{step_id}_sanity_check.json")
          data = %{
            step_id: step_id,
            verdict: verdict_atom,
            response: response_text,
            timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
            result_preview: String.slice(result_str, 0, 500)
          }
          File.write!(path, Jason.encode!(data, pretty: true))
        end
      rescue
        _ -> :ok
      end

      defp record_phase_success(phase, state) do
        update_runtime(state, %{consecutive_failures: Map.put(state.runtime.consecutive_failures, phase, 0)})
      end

      defp record_phase_failure(phase, state) do
        count = Map.get(state.runtime.consecutive_failures, phase, 0) + 1
        state = update_runtime(state, %{consecutive_failures: Map.put(state.runtime.consecutive_failures, phase, count)})

        if count >= @max_consecutive_failures do
          Logger.error("#{__MODULE__} #{phase} failed #{count} times consecutively — halting pipeline")
          # Force speed to :stopped so no more auto-advance
          case tidbit() do
            %Memelex.TidBit{data: %Agent{config: config}} = t ->
              new_config = Map.put(config || %{}, "speed", "stopped")
              Memelex.My.Wiki.modify(t, %{agent_config: new_config})
            _ -> :ok
          end
          state = update_runtime(state, %{execution_status: :paused, play_speed: nil})
          {true, state}
        else
          Logger.warning("#{__MODULE__} #{phase} failed (#{count}/#{@max_consecutive_failures} before halt)")
          {false, state}
        end
      end

      def get_agent_speed(state) do
        case state.runtime.execution_status do
          :playing ->
            case state.runtime.play_speed do
              :fast -> :run
              :slow -> :walk
              _ -> :run
            end
          _ -> :stopped
        end
      rescue
        _ -> :stopped
      end

      def get_execution_status(state), do: state.runtime.execution_status
      def get_play_speed(state), do: state.runtime.play_speed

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

      defp restore_speed_from_config(%Memelex.TidBit{data: %Agent{config: config}}, state) when is_map(config) do
        case config["speed"] do
          "walk" ->
            # Walk = manual mode. Pipeline is active but waits for user to click Go.
            update_runtime(state, %{slow_run: true})
          s when s in ["run", "sprint"] ->
            state = update_runtime(state, %{slow_run: true})
            maybe_schedule_slow_run_advance(state)
            state
          # New execution model: `:play` handler writes "playing_slow" / "playing_fast".
          # Resume into the correct execution_status + play_speed so the agent
          # continues auto-advancing after a restart without user intervention.
          "playing_slow" ->
            state = update_runtime(state, %{execution_status: :playing, play_speed: :slow})
            Process.send_after(self(), :slow_run_advance, 3_000)
            state
          "playing_fast" ->
            state = update_runtime(state, %{execution_status: :playing, play_speed: :fast})
            Process.send_after(self(), :slow_run_advance, 500)
            state
          _ ->
            update_runtime(state, %{slow_run: false})
        end
      end
      defp restore_speed_from_config(_, state), do: update_runtime(state, %{slow_run: false})

      defp maybe_start_work_loop(%Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase, run_policy: rp}}) do
        if Map.get(rp || %{}, phase, :await_approval) == :auto, do: schedule_work_loop(nil)
      end
      defp maybe_start_work_loop(_), do: :ok

      # ── Step forward: smart single-step that approves the current awaiting step ──
      # If in step mode with an awaiting step, approve it. Otherwise fall through to nudge.
      # ALWAYS pauses first so auto-advance timers don't fire after the step completes.
      def handle_cast(:step_forward, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active} = ag_state}} = state) do
        # Pause execution so no auto-advance timer fires after this step
        state = update_runtime(state, %{execution_status: :paused, play_speed: nil})

        r = state.runtime
        step_queue = r.step_queue
        step_index = r.step_index

        cond do
          # In step mode with steps remaining — approve the current step
          step_queue != nil and step_index != nil and step_index < length(step_queue) ->
            step_id = Enum.at(step_queue, step_index)
            Logger.info("step_forward: approving step #{step_id} (#{step_index + 1}/#{length(step_queue)})")
            handle_cast({:approve_step, step_id}, state)

          # All steps done — finalize the phase
          step_queue != nil and step_index != nil and step_index >= length(step_queue) ->
            Logger.info("step_forward: all steps done, finalizing phase")
            handle_cast(:finish_phase, state)

          # Not in step mode — nudge to enter step mode (already paused above)
          true ->
            Logger.info("step_forward: not in step mode, nudging to enter step mode")
            handle_cast(:nudge, state)
        end
      end

      def handle_cast(:step_forward, state) do
        Logger.debug("step_forward: agent not active, ignoring")
        {:noreply, state}
      end

      # ── Step-mode nudge: if agent implements execute_step, set up step queue ──
      def handle_cast(:nudge, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase} = ag_state}} = state)
          when phase in [:perceive, :plan, :act, :adapt, :calibrate] do
        if step_mode_for_phase?(phase) do
          # If steps are already done (all complete), finalize instead of restarting
          r = state.runtime
          if r.step_queue != nil and r.step_index != nil and r.step_index >= length(r.step_queue) do
            Logger.info("#{__MODULE__} :nudge but all steps done — finalizing phase #{phase}")
            handle_cast(:finish_phase, state)
          else
          # Enter step mode: queue all steps, broadcast first as :awaiting
          steps = describe_phase(phase)
          step_ids = Enum.map(steps, & &1.id)

          Logger.info("Entering step mode for #{phase} — #{length(steps)} steps: #{inspect(step_ids)}")

          # Generate run ID for step logging — shared across all phases in a cycle
          run_id = state.runtime.cycle_run_id || DateTime.utc_now() |> Calendar.strftime("%Y%m%d_%H%M%S")

          # Store step queue in runtime state
          state = update_runtime(state, %{
            cycle_run_id: run_id,
            step_queue: step_ids,
            step_specs: steps,
            step_index: 0,
            step_context: %{},
            step_findings: [],
            step_summaries: %{},
            step_timings: %{},
            step_phase: phase,
            step_tidbit_state: unwrap_tidbit(state),
            step_run_id: run_id
          })

          # Broadcast all steps: first is :awaiting, rest are :pending
          broadcast_step_update(ag_state, %{
            phase: phase,
            status: :step_mode,
            steps: build_step_broadcast(steps, 0, state.runtime),
            findings: [],
            step_results: %{}
          }, state)

          Logger.info("Awaiting approval for step: #{hd(step_ids)}")

          # Don't auto-advance immediately — let the user see the step list first.
          # If playing, use a longer initial delay so the step list is visible.
          if state.runtime.execution_status == :playing do
            delay = case state.runtime.play_speed do
              :slow -> 5_000
              _ -> 2_000
            end
            Process.send_after(self(), :slow_run_advance, delay)
          end
          {:noreply, state}
          end  # else: steps not done, enter step mode
        else
          # Atomic mode (backwards compatible)
          nudge_atomic(phase, ag_state, state)
        end
      end

      def handle_cast(:nudge, %{tidbit: %Memelex.TidBit{data: %Agent{status: :inactive}}} = state) do
        Logger.debug("#{__MODULE__} received :nudge but agent is inactive")
        {:noreply, state}
      end

      # ── Approve Step: run the next step in the queue (or delegate to substep handler) ──
      def handle_cast({:approve_step, step_id}, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active} = ag_state}} = state) do
        # If we're in substep mode, route to substep handler
        if state.runtime.substep_parent_id != nil do
          handle_substep_approval(step_id, ag_state, state)
        else
          handle_toplevel_step_approval(step_id, ag_state, state)
        end
      end

      defp handle_toplevel_step_approval(step_id, ag_state, state) do
        # Guard: don't start a new step if one is already running async
        if state.runtime.step_running_task != nil do
          Logger.warning("#{__MODULE__} step task already running, ignoring approve_step for #{step_id}")
          {:noreply, state}
        else
          handle_toplevel_step_approval_inner(step_id, ag_state, state)
        end
      end

      defp handle_toplevel_step_approval_inner(step_id, ag_state, state) do
        r = state.runtime
        step_queue = r.step_queue
        step_index = r.step_index
        step_context = r.step_context
        step_findings = r.step_findings
        phase = r.step_phase
        step_specs = r.step_specs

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
              steps: build_step_broadcast(step_specs, step_index, r, running: true, summaries: r.step_summaries || %{}),
              findings: step_findings,
              step_results: step_context
            }, state)

            # Run the step
            Logger.info("Running step #{step_index + 1}/#{length(step_queue)}: #{step_id}")

            # Set up stream callback (built in GenServer, passed to Task)
            stream_cb = stream_callback_for_step(step_id, phase, state)

            curated_context = curate_context(step_id, phase, step_context)

            step_start_time = System.monotonic_time(:millisecond)

            # Snapshot runtime values the Task will need (Tasks can't access GenServer state)
            pdict_snapshot = %{
              step_tidbit_state: r.step_tidbit_state,
              step_run_id: r.step_run_id,
              step_phase: phase,
              visual_capture_pid: r.visual_capture_pid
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

              agent_uuid = uuid()
              pdict_setup = fn ->
                for {k, v} <- pdict_snapshot, not is_nil(v), do: Process.put(k, v)
                Process.put(:step_stream_callback, stream_cb)
                # Create approve callback that routes tool approvals to the UI.
                # self() here is the Wormhole process — the one that blocks on receive.
                Process.put(:step_approve_callback, fn action_type, details ->
                  approval_id = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
                  task_pid = self()
                  Merlinex.Utils.PubSub.broadcast(
                    topic: {:agent_update, agent_uuid},
                    msg: {:tool_approval_needed, %{
                      uuid: agent_uuid,
                      approval_id: approval_id,
                      task_pid: task_pid,
                      action: action_type,
                      details: details
                    }}
                  )
                  receive do
                    {:tool_decision, ^approval_id, decision} -> decision
                  after
                    300_000 -> :rejected
                  end
                end)
              end

              result = case Wormhole.capture(fn ->
                pdict_setup.()
                execute_step(step_id, phase, curated_context, pdict_snapshot.step_tidbit_state)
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
            tasks = state.runtime.background_tasks
            state = update_runtime(state, %{
              background_tasks: Map.put(tasks, task.ref, {:step_task, meta}),
              step_running_task: task
            })

            # Broadcast waiting state so GUI knows agent is blocked on LLM
            broadcast_step_update(ag_state, %{
              phase: phase,
              status: :step_mode,
              steps: build_step_broadcast(step_specs, step_index, state.runtime, running: true, summaries: r.step_summaries || %{}),
              findings: step_findings,
              step_results: step_context,
              waiting_for: :llm
            }, state)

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
        state = update_runtime(state, %{step_timings: Map.put(step_timings(state), step_id, step_elapsed_ms)})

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
            state = case state.runtime.visual_capture_pid do
              pid when is_pid(pid) -> send(pid, :stop); update_runtime(state, %{visual_capture_pid: nil})
              _ -> state
            end

            abort_findings = step_findings ++ [%{type: :error, file: "—",
              details: "FATAL: Step #{step_id} aborted phase #{phase}: #{String.slice(inspect(reason), 0, 200)}"}]

            broadcast_step_update(ag_state, %{
              phase: phase,
              status: :phase_aborted,
              steps: build_step_broadcast(step_specs, step_index, state.runtime, error: true, summaries: state.runtime.step_summaries || %{}),
              findings: abort_findings,
              step_results: step_context,
              abort_reason: inspect(reason),
              error_step: step_id
            }, state)

            run_id = state.runtime.cycle_run_id
            state = clear_step_state(state)
            state = update_runtime(state, %{slow_run: false, phase_abort_reason: reason})

            agent_state = ag_state
              |> append_to_history(phase, input: "fatal_error", output: inspect(reason),
                   notes: "Phase #{phase} aborted at step #{step_id}", run_id: run_id)
              |> Map.put(:loop_phase, :adapt)

            {:ok, new_t} = save_state(agent_state)
            GenServer.cast(self(), :nudge)
            {:noreply, update_tidbit(state, new_t)}

          {:error, {:rate_limited, resets_at} = reason} ->
            # Rate limit: exponential backoff, stop after max retries
            rl_key = {:rate_limit_retries, step_id}
            rl_count = Map.get(state.runtime.rate_limits, rl_key, 0)

            if rl_count < @max_rate_limit_retries do
              state = update_runtime(state, %{rate_limits: Map.put(state.runtime.rate_limits, rl_key, rl_count + 1)})
              delay = @rate_limit_base_delay_ms * :math.pow(2, rl_count) |> round()
              delay_str = "#{div(delay, 60_000)}m#{rem(div(delay, 1000), 60)}s"
              Logger.warning("Rate limited on step #{step_id} (attempt #{rl_count + 1}/#{@max_rate_limit_retries + 1}), backing off #{delay_str}. Resets at: #{inspect(resets_at)}")

              rl_findings = step_findings ++ [%{type: :warning, file: "—",
                details: "Rate limited (attempt #{rl_count + 1}), backing off #{delay_str}"}]
              new_summaries = Map.put(state.runtime.step_summaries || %{}, step_id,
                "Rate limited — retry in #{delay_str}")
              state = update_runtime(state, %{step_findings: rl_findings, step_summaries: new_summaries})

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, step_index, state.runtime, error: true, summaries: new_summaries),
                findings: rl_findings,
                step_results: step_context
              }, state)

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
              state = update_runtime(state, %{slow_run: false})

              error_result = %{status: :rate_limited, resets_at: resets_at, attempts: rl_count + 1}
              maybe_persist_step(phase, step_id, step_index, error_result, rl_findings, state)
              new_context = Map.put(step_context, step_id, error_result)
              new_summaries = Map.put(state.runtime.step_summaries || %{}, step_id, "Rate limited — loop stopped")
              state = update_runtime(state, %{step_findings: rl_findings, step_context: new_context, step_summaries: new_summaries})

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, step_index, state.runtime, error: true, summaries: new_summaries),
                findings: rl_findings,
                step_results: new_context
              }, state)

              {:noreply, state}
            end

          {:error, reason} ->
            speed = get_agent_speed(state)
            retry_key = {:step_retries, step_id}
            retry_count = Map.get(state.runtime.retries, retry_key, 0)

            error_findings = step_findings ++ [%{type: :error, file: "—",
              details: "Step #{step_id} failed: #{String.slice(inspect(reason), 0, 200)}"}]
            state = update_runtime(state, %{step_findings: error_findings})

            error_result = %{status: :error, error: inspect(reason), attempts: retry_count + 1}
            new_summaries = Map.put(state.runtime.step_summaries || %{}, step_id,
              "Error: #{String.slice(inspect(reason), 0, 80)}")
            state = update_runtime(state, %{step_summaries: new_summaries})

            if speed == :stopped do
              # Step mode (manual): halt immediately, show Retry/Skip buttons.
              # User decides what to do next.
              Logger.error("Step #{step_id} failed in step mode — halting for user decision: #{inspect(reason)}")

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_error,
                steps: build_step_broadcast(step_specs, step_index, state.runtime, error: true, summaries: new_summaries),
                findings: error_findings,
                step_results: step_context,
                error_step: step_id
              }, state)

              {:noreply, state}
            else
              # Walk/Run mode: handle failures based on error type.
              cond do
                # ── Resource contention (timeout): exponential backoff, unlimited retries ──
                # The work isn't wrong, the system is just busy. Back off and try again.
                is_timeout_error?(reason) ->
                  timeout_count = Map.get(state.runtime.retries, retry_key, 0) + 1
                  state = update_runtime(state, %{retries: Map.put(state.runtime.retries, retry_key, timeout_count)})

                  # Exponential backoff: 10s, 30s, 90s, 270s (capped at 5 min)
                  delay = min(10_000 * :math.pow(3, timeout_count - 1) |> round(), 300_000)
                  Logger.warning("Step #{step_id} timed out (attempt #{timeout_count}), backing off #{div(delay, 1000)}s")

                  retry_summaries = Map.put(state.runtime.step_summaries || %{}, step_id,
                    "Timeout — backoff #{div(delay, 1000)}s (attempt #{timeout_count})")
                  state = update_runtime(state, %{step_summaries: retry_summaries})

                  broadcast_step_update(ag_state, %{
                    phase: phase, status: :step_mode,
                    steps: build_step_broadcast(step_specs, step_index, state.runtime, error: true, summaries: retry_summaries),
                    findings: error_findings, step_results: step_context
                  }, state)

                  Process.send_after(self(), {:auto_retry_step, step_id}, delay)
                  {:noreply, state}

                # ── Regular error with retries remaining: retry quickly ──
                retry_count < @max_step_retries ->
                  state = update_runtime(state, %{retries: Map.put(state.runtime.retries, retry_key, retry_count + 1)})
                  Logger.warning("Step #{step_id} failed (attempt #{retry_count + 1}/#{@max_step_retries + 1}), retrying in 3s: #{inspect(reason)}")

                  retry_summaries = Map.put(state.runtime.step_summaries || %{}, step_id,
                    "Retry #{retry_count + 1}/#{@max_step_retries + 1}")
                  state = update_runtime(state, %{step_summaries: retry_summaries})

                  broadcast_step_update(ag_state, %{
                    phase: phase, status: :step_mode,
                    steps: build_step_broadcast(step_specs, step_index, state.runtime, error: true, summaries: retry_summaries),
                    findings: error_findings, step_results: step_context
                  }, state)

                  Process.send_after(self(), {:auto_retry_step, step_id}, 3_000)
                  {:noreply, state}

                # ── Max retries exhausted ──
                # Default: record failure and continue (adapt learns from it).
                # If halt_on_step_failure?() returns true, halt instead.
                true ->
                  if halt_on_step_failure?() do
                    Logger.error("Step #{step_id} failed after #{retry_count + 1} attempts — halting agent: #{inspect(reason)}")

                    halt_result = %{status: :error, error: inspect(reason), attempts: retry_count + 1}
                    maybe_persist_step(phase, step_id, step_index, halt_result, error_findings, state)
                    halt_summaries = Map.put(state.runtime.step_summaries || %{}, step_id,
                      "HALTED (failed #{retry_count + 1}x)")
                    state = update_runtime(state, %{step_summaries: halt_summaries})

                    case tidbit() do
                      %Memelex.TidBit{data: %Agent{config: config}} = t ->
                        new_config = Map.put(config || %{}, "speed", "stopped")
                        Memelex.My.Wiki.modify(t, %{agent_config: new_config})
                      _ -> :ok
                    end
                    state = update_runtime(state, %{slow_run: false})

                    broadcast_step_update(ag_state, %{
                      phase: phase, status: :step_error,
                      steps: build_step_broadcast(step_specs, step_index, state.runtime, error: true, summaries: halt_summaries),
                      findings: error_findings, step_results: step_context, error_step: step_id
                    }, state)

                    {:noreply, state}
                  else
                  Logger.warning("Step #{step_id} failed after #{retry_count + 1} attempts — recording failure and continuing: #{inspect(reason)}")

                  failed_result = %{status: :failed, error: inspect(reason), attempts: retry_count + 1}
                  maybe_persist_step(phase, step_id, step_index, failed_result, error_findings, state)

                  new_summaries = Map.put(state.runtime.step_summaries || %{}, step_id,
                    "FAILED (#{retry_count + 1}x) — continuing")
                  new_index = step_index + 1
                  new_context = Map.put(step_context, step_id, failed_result)

                  state = update_runtime(state, %{
                    step_index: new_index,
                    step_summaries: new_summaries,
                    step_context: new_context
                  })

                  if new_index >= length(step_queue) do
                    broadcast_step_update(ag_state, %{
                      phase: phase, status: :awaiting_review,
                      steps: build_step_broadcast(step_specs, new_index, state.runtime, summaries: new_summaries),
                      findings: error_findings, step_results: new_context
                    }, state)
                    maybe_schedule_slow_run_advance(state)
                  else
                    broadcast_step_update(ag_state, %{
                      phase: phase, status: :step_mode,
                      steps: build_step_broadcast(step_specs, new_index, state.runtime, summaries: new_summaries),
                      findings: error_findings, step_results: new_context
                    }, state)
                    maybe_schedule_slow_run_advance(state)
                  end
                  {:noreply, state}
                  end # halt_on_step_failure? if/else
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

            # Sanity check: local LLM reviews the result for false positives.
            # :pass      → proceed normally
            # :inconclusive → proceed, but log warning (caller policy: continue)
            # {:fail, _} → convert to error, retry logic kicks in
            case run_sanity_check(step_id, step_result, state) do
              {:fail, review} ->
                # Convert to error — existing retry logic handles it
                handle_step_task_result(
                  {:error, "Sanity check failed: #{review}"},
                  meta, state)

              verdict when verdict == :pass or verdict == :inconclusive ->
                if verdict == :inconclusive do
                  Logger.warning("Step #{step_id} proceeding despite INCONCLUSIVE sanity verdict — treating as pass for flow purposes.")
                end

            for f <- new_findings do
              Logger.info("  #{f.type}: #{f.details}")
            end

            maybe_persist_step(phase, step_id, step_index, step_result, new_findings, state)

            new_context = Map.put(step_context, step_id, step_result)
            all_findings = step_findings ++ new_findings
            new_index = step_index + 1

            summary = summarize_step_findings(new_findings)
            new_summaries = if summary do
              Map.put(state.runtime.step_summaries || %{}, step_id, summary)
            else
              state.runtime.step_summaries || %{}
            end

            state = update_runtime(state, %{
              step_context: new_context,
              step_findings: all_findings,
              step_index: new_index,
              step_summaries: new_summaries
            })

            if new_index >= length(step_queue) do
              Logger.info("All #{length(step_queue)} steps complete — #{length(all_findings)} total findings. Awaiting review.")
              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :reviewing_findings,
                steps: build_step_broadcast(step_specs, new_index, state.runtime, summaries: new_summaries),
                findings: all_findings,
                step_results: new_context
              }, state)

              maybe_schedule_slow_run_advance(state)
              {:noreply, state}
            else
              next_step_id = Enum.at(step_queue, new_index)
              Logger.info("Awaiting approval for step: #{next_step_id}")

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, new_index, state.runtime, summaries: new_summaries),
                findings: all_findings,
                step_results: new_context
              }, state)

              maybe_schedule_slow_run_advance(state)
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
        if state.runtime.step_running_task != nil do
          Logger.warning("#{__MODULE__} step task already running, ignoring approve_step for substep #{step_id}")
          {:noreply, state}
        else
          handle_substep_approval_inner(step_id, ag_state, state)
        end
      end

      defp handle_substep_approval_inner(step_id, ag_state, state) do
        r = state.runtime
        parent_id = r.substep_parent_id
        substep_queue = r.substep_queue
        substep_index = r.substep_index
        substep_context = r.substep_context
        substep_findings = r.substep_findings
        substep_specs = r.substep_specs

        # Top-level state from runtime
        step_queue = r.step_queue
        step_index = r.step_index
        step_context = r.step_context
        step_findings = r.step_findings
        phase = r.step_phase
        step_specs = r.step_specs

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
            state = update_runtime(state, %{retries: Map.put(state.runtime.retries, {:step_retries, step_id}, @max_step_retries)})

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
            steps: build_step_broadcast(step_specs, step_index, r,
              parent_id: parent_id, substep_specs: substep_specs,
              substep_index: substep_index, running: true, summaries: r.step_summaries || %{}),
            findings: step_findings,
            step_results: step_context
          }, state)

          Logger.info("Running substep #{substep_index + 1}/#{length(substep_queue)}: #{step_id} (parent: #{parent_id})")

          # Set up stream callback (built in GenServer, passed to Task)
          stream_cb = stream_callback_for_step(step_id, phase, state)

          # Substeps receive merged context: top-level step_context + substep_context
          merged_context = Map.merge(step_context, substep_context)
          curated_context = curate_context(step_id, phase, merged_context)

          substep_start_time = System.monotonic_time(:millisecond)

          # Snapshot runtime values the Task will need (Tasks can't access GenServer state)
          pdict_snapshot = %{
            step_tidbit_state: r.step_tidbit_state,
            step_run_id: r.step_run_id,
            step_phase: phase,
            visual_capture_pid: r.visual_capture_pid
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
              execute_step(step_id, phase, curated_context, pdict_snapshot.step_tidbit_state)
            catch
              kind, reason ->
                Logger.error("Substep #{step_id} crashed: #{inspect(kind)} #{inspect(reason)}")
                {:error, {kind, reason}}
            end

            writeback = %{visual_capture_pid: Process.get(:visual_capture_pid)}
            {:step_result, result, writeback}
          end)

          # Track the task
          tasks = state.runtime.background_tasks
          state = update_runtime(state, %{
            background_tasks: Map.put(tasks, task.ref, {:substep_task, meta}),
            step_running_task: task
          })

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
        state = update_runtime(state, %{step_timings: Map.put(step_timings(state), step_id, substep_elapsed_ms)})

        case result do
          {:fatal_error, reason} ->
            Logger.error("FATAL substep error #{step_id} (parent: #{parent_id}) in #{phase}: #{inspect(reason)} — aborting phase")

            # Stop visual capture if running
            state = case state.runtime.visual_capture_pid do
              pid when is_pid(pid) -> send(pid, :stop); update_runtime(state, %{visual_capture_pid: nil})
              _ -> state
            end

            abort_findings = step_findings ++ [%{type: :error, file: "—",
              details: "FATAL: Substep #{step_id} aborted phase #{phase}: #{String.slice(inspect(reason), 0, 200)}"}]

            broadcast_step_update(ag_state, %{
              phase: phase,
              status: :phase_aborted,
              steps: build_step_broadcast(step_specs, step_index, state.runtime, error: true, summaries: state.runtime.step_summaries || %{}),
              findings: abort_findings,
              step_results: step_context,
              abort_reason: inspect(reason),
              error_step: step_id
            }, state)

            run_id = state.runtime.cycle_run_id
            state = clear_step_state(state)
            state = update_runtime(state, %{slow_run: false, phase_abort_reason: reason})

            agent_state = ag_state
              |> append_to_history(phase, input: "fatal_error", output: inspect(reason),
                   notes: "Phase #{phase} aborted at substep #{step_id} (parent: #{parent_id})", run_id: run_id)
              |> Map.put(:loop_phase, :adapt)

            {:ok, new_t} = save_state(agent_state)
            GenServer.cast(self(), :nudge)
            {:noreply, update_tidbit(state, new_t)}

          {:error, {:rate_limited, resets_at}} ->
            # Rate limit on substep: same backoff + stop logic as top-level steps
            rl_key = {:rate_limit_retries, step_id}
            rl_count = Map.get(state.runtime.rate_limits, rl_key, 0)

            if rl_count < @max_rate_limit_retries do
              state = update_runtime(state, %{rate_limits: Map.put(state.runtime.rate_limits, rl_key, rl_count + 1)})
              delay = @rate_limit_base_delay_ms * :math.pow(2, rl_count) |> round()
              delay_str = "#{div(delay, 60_000)}m#{rem(div(delay, 1000), 60)}s"
              Logger.warning("Rate limited on substep #{step_id}, backing off #{delay_str}")

              rl_findings = step_findings ++ [%{type: :warning, file: "—",
                details: "Rate limited on substep (attempt #{rl_count + 1}), backing off #{delay_str}"}]
              new_summaries = Map.put(state.runtime.step_summaries || %{}, step_id,
                "Rate limited — retry in #{delay_str}")
              state = update_runtime(state, %{step_findings: rl_findings, step_summaries: new_summaries})

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, step_index, state.runtime,
                  parent_id: parent_id, substep_specs: substep_specs,
                  substep_index: substep_index, running: true, summaries: new_summaries),
                findings: rl_findings,
                step_results: Map.put(step_context, parent_id, substep_context)
              }, state)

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
              state = update_runtime(state, %{slow_run: false})

              error_result = %{status: :rate_limited, resets_at: resets_at, attempts: rl_count + 1}
              maybe_persist_step(phase, step_id, substep_index, error_result, step_findings, state)
              {:noreply, state}
            end

          {:error, reason} ->
            retry_key = {:step_retries, step_id}
            retry_count = Map.get(state.runtime.retries, retry_key, 0)

            if retry_count < @max_step_retries do
              state = update_runtime(state, %{retries: Map.put(state.runtime.retries, retry_key, retry_count + 1)})
              Logger.warning("Substep #{step_id} failed (attempt #{retry_count + 1}/#{@max_step_retries + 1}), retrying in 3s: #{inspect(reason)}")

              retry_findings = step_findings ++ [%{type: :warning, file: "—",
                details: "Substep #{step_id} failed (attempt #{retry_count + 1}), retrying: #{String.slice(inspect(reason), 0, 100)}"}]
              retry_summaries = Map.put(state.runtime.step_summaries || %{}, step_id,
                "Retry #{retry_count + 1}/#{@max_step_retries + 1}")
              state = update_runtime(state, %{step_findings: retry_findings, step_summaries: retry_summaries})

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, step_index, state.runtime,
                  parent_id: parent_id, substep_specs: substep_specs,
                  substep_index: substep_index, running: true, summaries: retry_summaries),
                findings: retry_findings,
                step_results: Map.put(step_context, parent_id, substep_context)
              }, state)

              Process.send_after(self(), {:auto_retry_step, step_id}, 3_000)
              {:noreply, state}
            else
              # Skip the failing substep — mark it failed, advance to next.
              # Changed 2026-04-21 from halting behavior: in practice halting
              # the whole agent because one of 12 substeps had a transient
              # error was too aggressive. Record the failure prominently, but
              # let the pipeline power on. The operator can review findings at
              # phase finalization. For truly-must-halt substeps, set
              # `halt_on_step_failure?/0 → true` on the specific agent.
              Logger.warning("Substep #{step_id} failed after #{retry_count + 1} attempts — SKIPPING (pipeline continues): #{inspect(reason)}")

              skip_findings = step_findings ++ [%{type: :error, file: "—",
                details: "Substep #{step_id} SKIPPED after #{retry_count + 1} failed attempts: #{String.slice(inspect(reason), 0, 200)}"}]
              error_result = %{status: :skipped_after_retries, error: inspect(reason), attempts: retry_count + 1}

              maybe_persist_step(phase, step_id, substep_index, error_result, skip_findings, state)

              skip_summaries = Map.put(state.runtime.step_summaries || %{}, step_id,
                "SKIPPED (failed #{retry_count + 1}x)")

              # Clear retry counter so next substep starts fresh
              cleared_retries = Map.delete(state.runtime.retries, retry_key)

              # Advance — mirror the success-path bookkeeping
              new_substep_ctx = Map.put(substep_context, step_id, error_result)
              new_substep_index = substep_index + 1
              new_top_context = Map.put(step_context, parent_id, new_substep_ctx)

              state = update_runtime(state, %{
                retries: cleared_retries,
                substep_context: new_substep_ctx,
                substep_findings: [],
                substep_index: new_substep_index,
                step_findings: skip_findings,
                step_context: new_top_context,
                step_summaries: skip_summaries
              })

              if new_substep_index >= length(substep_queue) do
                # Skipped substep was the last one — finalize parent step
                completed_subs = state.runtime.completed_substeps_info || %{}
                new_top_index = step_index + 1
                state = update_runtime(state, %{
                  completed_substeps_info: Map.put(completed_subs, parent_id, substep_specs),
                  substep_parent_id: nil,
                  substep_queue: nil,
                  substep_specs: nil,
                  substep_index: nil,
                  substep_context: nil,
                  substep_findings: nil,
                  step_index: new_top_index
                })

                if new_top_index >= length(step_queue) do
                  Logger.info("All steps complete (with 1+ skipped substeps). #{length(skip_findings)} findings.")
                  broadcast_step_update(ag_state, %{
                    phase: phase,
                    status: :reviewing_findings,
                    steps: build_step_broadcast(step_specs, new_top_index, state.runtime, summaries: skip_summaries),
                    findings: skip_findings,
                    step_results: new_top_context
                  }, state)
                else
                  next_step_id = Enum.at(step_queue, new_top_index)
                  Logger.info("Parent #{parent_id} complete (with skipped substep). Awaiting: #{next_step_id}")
                  broadcast_step_update(ag_state, %{
                    phase: phase,
                    status: :step_mode,
                    steps: build_step_broadcast(step_specs, new_top_index, state.runtime, summaries: skip_summaries),
                    findings: skip_findings,
                    step_results: new_top_context
                  }, state)
                end
                maybe_schedule_slow_run_advance(state)
              else
                next_substep_id = Enum.at(substep_queue, new_substep_index)
                Logger.info("Skipping past #{step_id}, advancing to substep: #{next_substep_id}")
                broadcast_step_update(ag_state, %{
                  phase: phase,
                  status: :step_mode,
                  steps: build_step_broadcast(step_specs, step_index, state.runtime,
                    parent_id: parent_id, substep_specs: substep_specs,
                    substep_index: new_substep_index, summaries: skip_summaries),
                  findings: skip_findings,
                  step_results: new_top_context
                }, state)
                maybe_schedule_slow_run_advance(state)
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

            # Sanity check: local LLM reviews the result for false positives.
            # :pass      → proceed normally
            # :inconclusive → proceed, but log warning (caller policy: continue)
            # {:fail, _} → convert to error, retry logic kicks in
            case run_sanity_check(step_id, substep_result, state) do
              {:fail, review} ->
                handle_substep_task_result(
                  {:error, "Sanity check failed: #{review}"},
                  meta, state)

              verdict when verdict == :pass or verdict == :inconclusive ->
                if verdict == :inconclusive do
                  Logger.warning("Substep #{step_id} proceeding despite INCONCLUSIVE sanity verdict — treating as pass for flow purposes.")
                end

            for f <- new_findings do
              Logger.info("  #{f.type}: #{f.details}")
            end

            maybe_persist_step(phase, step_id, substep_index, substep_result, new_findings, state)

            summary = summarize_step_findings(new_findings)
            new_summaries = if summary do
              Map.put(state.runtime.step_summaries || %{}, step_id, summary)
            else
              state.runtime.step_summaries || %{}
            end

            new_substep_ctx = Map.put(substep_context, step_id, substep_result)
            all_findings = step_findings ++ new_findings
            new_substep_index = substep_index + 1

            new_top_context = Map.put(step_context, parent_id, new_substep_ctx)
            state = update_runtime(state, %{
              substep_context: new_substep_ctx,
              substep_findings: new_findings,
              substep_index: new_substep_index,
              step_findings: all_findings,
              step_context: new_top_context,
              step_summaries: new_summaries
            })

            if new_substep_index >= length(substep_queue) do
              Logger.info("All #{length(substep_queue)} substeps of #{parent_id} complete")

              # Preserve substep specs for post-completion browsing, clear substep mode
              completed_subs = state.runtime.completed_substeps_info || %{}
              new_top_index = step_index + 1
              state = update_runtime(state, %{
                completed_substeps_info: Map.put(completed_subs, parent_id, substep_specs),
                substep_parent_id: nil,
                substep_queue: nil,
                substep_specs: nil,
                substep_index: nil,
                substep_context: nil,
                substep_findings: nil,
                step_index: new_top_index
              })

              if new_top_index >= length(step_queue) do
                Logger.info("All #{length(step_queue)} steps complete — #{length(all_findings)} total findings. Awaiting review.")
                broadcast_step_update(ag_state, %{
                  phase: phase,
                  status: :reviewing_findings,
                  steps: build_step_broadcast(step_specs, new_top_index, state.runtime, summaries: new_summaries),
                  findings: all_findings,
                  step_results: new_top_context
                }, state)
                maybe_schedule_slow_run_advance(state)
              else
                next_step_id = Enum.at(step_queue, new_top_index)
                Logger.info("Parent #{parent_id} complete. Awaiting approval for step: #{next_step_id}")
                broadcast_step_update(ag_state, %{
                  phase: phase,
                  status: :step_mode,
                  steps: build_step_broadcast(step_specs, new_top_index, state.runtime, summaries: new_summaries),
                  findings: all_findings,
                  step_results: new_top_context
                }, state)
                maybe_schedule_slow_run_advance(state)
              end

              {:noreply, state}
            else
              next_substep_id = Enum.at(substep_queue, new_substep_index)
              Logger.info("Awaiting approval for substep: #{next_substep_id}")

              broadcast_step_update(ag_state, %{
                phase: phase,
                status: :step_mode,
                steps: build_step_broadcast(step_specs, step_index, state.runtime,
                  parent_id: parent_id, substep_specs: substep_specs,
                  substep_index: new_substep_index, summaries: new_summaries),
                findings: all_findings,
                step_results: new_top_context
              }, state)

              maybe_schedule_slow_run_advance(state)
              {:noreply, state}
            end

            end # case run_sanity_check :pass (substep)
        end
      end

      # Queue a brainstorm cycle — flag is read by the phase loop at the next
      # natural break (e.g. end-of-cycle) to schedule the optional :brainstorm
      # phase. Flag gets cleared by whoever consumes it.
      def handle_cast(:trigger_brainstorm, state) do
        Logger.info("#{__MODULE__} brainstorm queued")
        {:noreply, update_runtime(state, %{brainstorm_queued: true})}
      end

      # Set the agent's pending_question + awaiting_user_reply flags
      # without going through the chat-question machinery. Used by
      # calibrate to park the agent in operator-review mode after
      # emitting proposal tidbits.
      def handle_cast(
            {:set_pending_question, question},
            %{tidbit: %Memelex.TidBit{data: %Agent{} = agent} = t_state} = state
          ) when is_binary(question) do
        new_agent = %{agent | awaiting_user_reply: true, pending_question: question}
        new_t_state = %{t_state | data: new_agent}
        Logger.info("#{__MODULE__} entering awaiting_user_reply: #{String.slice(question, 0, 100)}")
        {:noreply, update_tidbit(state, new_t_state)}
      end

      # Clear the pending question (used by proposal approve/reject paths
      # to release the agent without needing a chat reply).
      def handle_cast(
            :clear_pending_question,
            %{tidbit: %Memelex.TidBit{data: %Agent{} = agent} = t_state} = state
          ) do
        new_agent = %{agent | awaiting_user_reply: false, pending_question: nil}
        new_t_state = %{t_state | data: new_agent}
        Logger.info("#{__MODULE__} clearing awaiting_user_reply (operator decided)")
        {:noreply, update_tidbit(state, new_t_state)}
      end

      # Toggle slow-run mode: auto-advance steps with a delay
      def handle_cast(:toggle_slow_run, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active}}} = state) do
        current = state.runtime.slow_run
        new_val = !current
        state = update_runtime(state, %{slow_run: new_val})
        Logger.info("Slow-run mode #{if new_val, do: "enabled (5s delay)", else: "disabled"}")

        # If we just enabled it and there's a step awaiting, kick it off
        if new_val, do: maybe_schedule_slow_run_advance(state)
        {:noreply, state}
      end

      def handle_cast(:toggle_slow_run, state) do
        Logger.debug("#{__MODULE__} received :toggle_slow_run but agent not active")
        {:noreply, state}
      end

      def handle_info(:slow_run_advance, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active}}} = state) do
        if state.runtime.execution_status == :playing do
          # If a step task is currently running async, wait for it to finish
          if state.runtime.step_running_task != nil do
            Process.send_after(self(), :slow_run_advance, 2_000)
            {:noreply, state}
          else
          r = state.runtime
          step_queue = r.step_queue
          step_index = r.step_index
          substep_queue = r.substep_queue
          substep_index = r.substep_index

          cond do
            # In substep mode — advance substep
            substep_queue != nil and substep_index != nil and substep_index < length(substep_queue) ->
              next_id = Enum.at(substep_queue, substep_index)
              Logger.info("Play: auto-approving substep #{next_id}")
              handle_cast({:approve_step, next_id}, state)

            # In step mode — advance step
            step_queue != nil and step_index != nil and step_index < length(step_queue) ->
              next_id = Enum.at(step_queue, step_index)
              Logger.info("Play: auto-approving step #{next_id}")
              handle_cast({:approve_step, next_id}, state)

            # All steps done — finalize the phase and continue to the next one.
            # Run mode means autonomous — no human gate between phases.
            step_queue != nil and step_index != nil and step_index >= length(step_queue) ->
              Logger.info("Play: all steps done, finalizing phase and continuing")
              handle_cast(:finish_phase, state)

            # Not in step mode yet — nudge to enter
            step_queue == nil ->
              Logger.info("Play: not in step mode, sending nudge")
              GenServer.cast(self(), :nudge)
              {:noreply, state}

            true ->
              {:noreply, state}
          end
          end # end of step_running_task guard
        else
          {:noreply, state}
        end
      end

      def handle_info(:slow_run_advance, state), do: {:noreply, state}

      # Auto-retry: triggered by Process.send_after when a step fails with retries remaining
      def handle_info({:auto_retry_step, step_id}, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active}}} = state) do
        Logger.info("Auto-retrying step: #{step_id}")
        handle_cast({:retry_step, step_id}, state)
      end

      def handle_info({:auto_retry_step, _step_id}, state), do: {:noreply, state}

      defp maybe_schedule_slow_run_advance(state) do
        if state.runtime.execution_status == :playing do
          delay = case state.runtime.play_speed do
            :slow -> 3_000
            :fast -> 500
            _ -> 500
          end
          Process.send_after(self(), :slow_run_advance, delay)
        end
      end

      # Retry step: re-run the failed step (same index, same context)
      def handle_cast({:retry_step, step_id}, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active}}} = state) do
        if state.runtime.substep_parent_id do
          # Substep retry: check against current substep
          current = Enum.at(state.runtime.substep_queue || [], state.runtime.substep_index || 0)
          if current == step_id do
            Logger.info("Retrying substep: #{step_id}")
            handle_cast({:approve_step, step_id}, state)
          else
            Logger.warning("#{__MODULE__} substep retry mismatch: expected #{current}, got #{step_id}")
            {:noreply, state}
          end
        else
          r = state.runtime
          current_step_id = Enum.at(r.step_queue || [], r.step_index || 0)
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
      def handle_cast({:skip_step, step_id}, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active} = ag_state}} = state) do
        r = state.runtime
        step_queue = r.step_queue
        step_index = r.step_index
        step_specs = r.step_specs
        phase = r.step_phase

        current_id = if step_queue, do: Enum.at(step_queue, step_index)

        if current_id == step_id do
          # If the step is currently running async, kill the task first
          state = kill_running_step_task(state)
          Logger.info("Skipping step: #{step_id}")
          step_context = r.step_context || %{}
          step_findings = r.step_findings || []
          new_summaries = Map.put(r.step_summaries || %{}, step_id, "(skipped)")
          new_index = step_index + 1
          new_context = Map.put(step_context, step_id, %{status: :skipped})

          state = update_runtime(state, %{
            step_index: new_index,
            step_summaries: new_summaries,
            step_context: new_context
          })

          if new_index >= length(step_queue) do
            broadcast_step_update(ag_state, %{
              phase: phase, status: :awaiting_review,
              steps: build_step_broadcast(step_specs, new_index, state.runtime, summaries: new_summaries),
              findings: step_findings,
              step_results: new_context
            }, state)
            maybe_schedule_slow_run_advance(state)
          else
            broadcast_step_update(ag_state, %{
              phase: phase, status: :step_mode,
              steps: build_step_broadcast(step_specs, new_index, state.runtime, summaries: new_summaries),
              findings: step_findings,
              step_results: new_context
            }, state)
            maybe_schedule_slow_run_advance(state)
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
      def handle_cast({:restart_from_step, target_step_id}, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active} = ag_state}} = state) do
        r = state.runtime
        step_queue = r.step_queue || []
        step_specs = r.step_specs || []
        phase = r.step_phase || ag_state.loop_phase

        target_index = Enum.find_index(step_queue, &(&1 == target_step_id))

        if target_index == nil do
          Logger.warning("restart_from_step: #{target_step_id} not found in step queue")
          {:noreply, state}
        else
          # Kill any running task
          state = kill_running_step_task(state)

          # Clear substep state if we're rewinding past a substep parent
          state = if state.runtime.substep_parent_id do
            update_runtime(state, %{
              substep_parent_id: nil,
              substep_queue: nil,
              substep_specs: nil,
              substep_index: nil,
              substep_context: nil,
              substep_findings: nil,
              completed_substeps_info: %{}
            })
          else
            state
          end

          # Clear context/summaries/timings for target step and everything after
          steps_to_clear = Enum.drop(step_queue, target_index)

          new_context = Map.drop(r.step_context || %{}, steps_to_clear)
          new_summaries = Map.drop(r.step_summaries || %{}, steps_to_clear)
          new_timings = Map.drop(r.step_timings || %{}, steps_to_clear)

          # Reset findings to only include findings from steps before target
          # (we can't easily separate per-step findings from the flat list, so keep all)

          state = update_runtime(state, %{
            step_index: target_index,
            step_context: new_context,
            step_summaries: new_summaries,
            step_timings: new_timings
          })

          Logger.info("Restarting from step #{target_index}: #{target_step_id} (cleared #{length(steps_to_clear)} steps)")

          # Broadcast — target step is :awaiting, everything after is :pending
          broadcast_step_update(ag_state, %{
            phase: phase,
            status: :step_mode,
            steps: build_step_broadcast(step_specs, target_index, state.runtime, summaries: new_summaries),
            findings: state.runtime.step_findings || [],
            step_results: new_context
          }, state)

          {:noreply, state}
        end
      end

      # Finish phase: called after user reviews findings
      def handle_cast(:finish_phase, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase} = ag_state}} = state) do
        r = state.runtime
        step_context = r.step_context
        step_findings = r.step_findings

        if r.step_queue == nil do
          Logger.warning("#{__MODULE__} received :finish_phase but not in step mode")
          {:noreply, state}
        else
          Logger.info("Findings reviewed — finalizing #{phase} phase")
          maybe_persist_phase_summary(phase, step_context, step_findings || [], state)
          finalize_phase_from_steps(phase, ag_state, state, step_context, step_findings || [])
        end
      end

      def handle_cast(:finish_phase, state) do
        Logger.debug("#{__MODULE__} received :finish_phase but agent not active")
        {:noreply, state}
      end

      # Start over: reset agent to perceive, clean up any in-progress step state.
      # Preserves goals, notes, config, and run_policy — only clears transient cycle state.
      def handle_cast(:start_over, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase} = ag_state}} = state) do
        Logger.info("Start over requested — current phase: #{phase}")

        # Kill any running async step task
        state = kill_running_step_task(state)

        state = clear_step_state(state)
        state = update_runtime(state, %{cycle_run_id: nil, slow_run: false, completed_background_tasks: []})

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
        {:noreply, update_tidbit(state, new_t_state)}
      end

      def handle_cast(:start_over, %{tidbit: %Memelex.TidBit{data: %Agent{status: :inactive}}} = state) do
        Logger.debug("#{__MODULE__} received :start_over but agent is inactive")
        {:noreply, state}
      end

      def handle_cast({:force_phase, phase}, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: current} = ag_state}} = state)
          when phase in [:perceive, :plan, :act, :adapt, :calibrate] do
        Logger.info("Force phase requested: #{phase} (was: #{current})")
        state = kill_running_step_task(state)
        state = clear_step_state(state)
        agent_state = %{ag_state | loop_phase: phase}
        {:ok, new_t} = save_state(agent_state)

        # Push a cleared step broadcast so the frontend drops its stale pipeline
        # view immediately. Without this, a "reset current phase" request
        # (which keeps loop_phase the same) leaves the browser's pipelineState
        # untouched — the UI only refreshes on the next user action.
        broadcast_step_update(agent_state, %{
          phase: phase,
          status: :reset,
          steps: [],
          findings: [],
          step_results: %{}
        }, state)

        {:noreply, update_tidbit(state, new_t)}
      end

      def handle_cast({:force_phase, _phase}, state) do
        Logger.debug("#{__MODULE__} received :force_phase but agent is not active")
        {:noreply, state}
      end

      # Force full replan: delete all plan files and go to plan phase.
      # This triggers the full executive → strategic → tactical cascade.
      def handle_cast(:force_replan, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active} = ag_state}} = state) do
        Logger.info("Force replan requested — deleting plan files and entering plan phase")
        state = kill_running_step_task(state)
        state = clear_step_state(state)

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
        {:ok, new_t} = save_state(agent_state)
        {:noreply, update_tidbit(state, new_t)}
      end

      def handle_cast(:force_replan, state) do
        Logger.debug("#{__MODULE__} received :force_replan but agent is not active")
        {:noreply, state}
      end

      def handle_cast(:skip_phase, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase} = ag_state}} = state) do
        next = next_phase(phase)
        Logger.info("Skipping phase #{phase} → #{next}")
        state = kill_running_step_task(state)
        state = clear_step_state(state)
        agent_state = %{ag_state | loop_phase: next}
        {:ok, new_t} = save_state(agent_state)
        GenServer.cast(self(), :nudge)
        {:noreply, update_tidbit(state, new_t)}
      end

      def handle_cast(:skip_phase, state) do
        Logger.debug("#{__MODULE__} received :skip_phase but agent is not active")
        {:noreply, state}
      end

      # Atomic nudge for non-step-mode agents (original behaviour)
      defp nudge_atomic(:perceive, ag_state, state) do
        {result, state} = handle_phase_result(perceive(unwrap_tidbit(state)), :perceive, ag_state, state)
        case result do
          {:ok, percepts, notes} ->
            state = record_phase_success(:perceive, state)
            {percepts, ag_state} = inject_chat_percepts(percepts, ag_state)
            {percepts, state} = inject_background_task_percepts(percepts, state)
            Logger.info "finished perceiving... #{inspect percepts}"
            agent_state = %{ag_state|percepts: percepts, loop_phase: :plan}
              |> append_to_history(:perceive, input: ag_state.evaluation, output: percepts, notes: notes, run_id: state.runtime.cycle_run_id)
            {agent_state, state} = maybe_run_brainstorm(agent_state, state)
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(:perceive, ag_state.evaluation, percepts)
            {should_continue, state} = should_auto_continue?(ag_state, :perceive, state)
            if should_continue, do: schedule_work_loop(nil)
            {:noreply, update_tidbit(state, new_t_state)}

          {:error, reason} ->
            Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
            {halted, state} = record_phase_failure(:perceive, state)
            unless halted do
              {should_continue, _state} = should_auto_continue?(ag_state, :perceive, state)
              if should_continue, do: schedule_work_loop(nil)
            end
            {:noreply, state}
        end
      end

      defp nudge_atomic(:plan, ag_state, state) do
        {result, state} = handle_phase_result(plan(unwrap_tidbit(state)), :plan, ag_state, state)
        case result do
          {:ok, plans, notes} ->
            state = record_phase_success(:plan, state)
            agent_state = %{ag_state|plans: plans, loop_phase: :act}
              |> append_to_history(:plan, input: ag_state.percepts, output: plans, notes: notes, run_id: state.runtime.cycle_run_id)
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(:plan, ag_state.percepts, plans)
            {should_continue, state} = should_auto_continue?(ag_state, :plan, state)
            if should_continue, do: schedule_work_loop(nil)
            {:noreply, update_tidbit(state, new_t_state)}

          {:error, reason} ->
            Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
            {halted, state} = record_phase_failure(:plan, state)
            unless halted do
              {should_continue, _state} = should_auto_continue?(ag_state, :plan, state)
              if should_continue, do: schedule_work_loop(nil)
            end
            {:noreply, state}
        end
      end

      defp nudge_atomic(:act, ag_state, state) do
        {result, state} = handle_phase_result(act(unwrap_tidbit(state)), :act, ag_state, state)
        case result do
          {:ok, results, notes} ->
            state = record_phase_success(:act, state)
            agent_state = %{ag_state|results: results, loop_phase: :adapt}
              |> append_to_history(:act, input: ag_state.plans, output: results, notes: notes, run_id: state.runtime.cycle_run_id)
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(:act, ag_state.plans, results)
            {should_continue, state} = should_auto_continue?(ag_state, :act, state)
            if should_continue, do: schedule_work_loop(nil)
            {:noreply, update_tidbit(state, new_t_state)}

          {:error, reason} ->
            Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
            {halted, state} = record_phase_failure(:act, state)
            unless halted do
              {should_continue, _state} = should_auto_continue?(ag_state, :act, state)
              if should_continue, do: schedule_work_loop(nil)
            end
            {:noreply, state}
        end
      end

      defp nudge_atomic(:adapt, ag_state, state) do
        {result, state} = handle_phase_result(adapt(unwrap_tidbit(state)), :adapt, ag_state, state)
        case result do
          {:ok, evaluation, notes} ->
            state = record_phase_success(:adapt, state)
            new_config = increment_cycle_count(ag_state.config)
            ag_state = %{ag_state | config: new_config}
            next = if should_calibrate?(ag_state), do: :calibrate, else: :perceive
            agent_state = %{ag_state|evaluation: evaluation, loop_phase: next}
              |> append_to_history(:adapt, input: ag_state.results, output: evaluation, notes: notes, run_id: state.runtime.cycle_run_id)
            state = update_runtime(state, %{cycle_run_id: nil})
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(:adapt, ag_state.results, evaluation)
            if next == :calibrate do
              if Map.get(ag_state.run_policy || %{}, :calibrate, :auto) == :auto, do: schedule_work_loop(nil, :calibrate)
            else
              {should_continue, state} = should_auto_continue?(ag_state, :adapt, state)
              if should_continue, do: schedule_work_loop(nil, next)
            end
            {:noreply, update_tidbit(state, new_t_state)}

          {:error, reason} ->
            Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
            {halted, state} = record_phase_failure(:adapt, state)
            unless halted do
              {should_continue, _state} = should_auto_continue?(ag_state, :adapt, state)
              if should_continue, do: schedule_work_loop(nil, :perceive)
            end
            {:noreply, state}
        end
      end

      defp nudge_atomic(:calibrate, ag_state, state) do
        {result, state} = handle_phase_result(calibrate(unwrap_tidbit(state)), :calibrate, ag_state, state)
        case result do
          {:ok, evaluation, notes} ->
            state = record_phase_success(:calibrate, state)
            agent_state = %{ag_state|evaluation: evaluation, loop_phase: :perceive}
              |> append_to_history(:calibrate, input: ag_state.evaluation, output: evaluation, notes: notes, run_id: state.runtime.cycle_run_id)
            state = update_runtime(state, %{cycle_run_id: nil})
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(:calibrate, ag_state.evaluation, evaluation)
            {should_continue, state} = should_auto_continue?(ag_state, :calibrate, state)
            if should_continue, do: schedule_work_loop(nil, :perceive)
            {:noreply, update_tidbit(state, new_t_state)}

          {:error, reason} ->
            Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
            {halted, state} = record_phase_failure(:calibrate, state)
            unless halted do
              {should_continue, _state} = should_auto_continue?(ag_state, :calibrate, state)
              if should_continue, do: schedule_work_loop(nil, :perceive)
            end
            {:noreply, state}
        end
      end

      # Finalize a phase after all steps complete — calls the phase callback with step context
      defp finalize_phase_from_steps(phase, ag_state, state, step_context, _step_findings) do
        # Store step_context in process dictionary so phase callback can access it
        # (phase callbacks like perceive/plan/act/adapt/calibrate don't receive state directly)
        Process.put(:finalize_step_context, step_context)

        tidbit = unwrap_tidbit(state)

        # Call the standard phase callback (perceive/plan/act/adapt/calibrate) which serves as finalizer
        result = case phase do
          :perceive -> perceive(tidbit)
          :plan -> plan(tidbit)
          :act -> act(tidbit)
          :adapt -> adapt(tidbit)
          :calibrate -> calibrate(tidbit)
        end

        # Merge any state mutations that steps wrote to step_tidbit_state
        # (e.g. update_plan_tier, add_note, set_goals) back into ag_state
        # before clear_step_state destroys it.
        ag_state = case state.runtime.step_tidbit_state do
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
        state = clear_step_state(state)
        # Clear LLM probe cache on phase transition so the next phase gets a fresh probe
        state = update_runtime(state, %{llm_probe_cache: nil})

        {phase_result, state} = handle_phase_result(result, phase, ag_state, state)

        # Perceive: always inject chat/background task percepts before deciding noop vs ok.
        # This ensures late-arriving chats upgrade a noop to a real result.
        {phase_result, ag_state, state} = if phase == :perceive do
          {base_output, notes} = case phase_result do
            {:ok, output, notes} -> {output, notes}
            :noop -> {[], "idle"}
            _ -> {[], ""}
          end
          {percepts, ag} = inject_chat_percepts(base_output, ag_state)
          {percepts, state} = inject_background_task_percepts(percepts, state)
          if percepts == [] do
            {:noop, ag, state}
          else
            {{:ok, percepts, notes}, ag, state}
          end
        else
          {phase_result, ag_state, state}
        end

        case phase_result do
          # ── Noop: nothing happened, skip history/persist/summary ──
          :noop ->
            handle_noop_transition(phase, ag_state, state)

          {:ok, output, notes} ->
            state = record_phase_success(phase, state)
            Logger.info("Phase #{phase} finalized — transitioning to next phase")

            # Note: perceive chat injection already handled above (before case branch)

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

            # Cycle timing at boundary
            state = maybe_record_cycle_timing(phase, next, agent_state, state)

            input = case phase do
              :perceive -> ag_state.evaluation
              :plan -> ag_state.percepts
              :act -> ag_state.plans
              :adapt -> ag_state.results
              :calibrate -> ag_state.evaluation
            end

            agent_state = append_to_history(agent_state, phase,
              input: input, output: output, notes: notes, run_id: state.runtime.cycle_run_id,
              steps: state.runtime.step_specs, step_summaries: state.runtime.step_summaries,
              step_results: state.runtime.step_context, step_timings: state.runtime.step_timings)
            # Post-perceive / pre-plan brainstorm hook: run inline if queued or N-cycle gate fires
            {agent_state, state} = if phase == :perceive and next == :plan do
              maybe_run_brainstorm(agent_state, %{state | tidbit: %{state.tidbit | data: agent_state}})
            else
              {agent_state, state}
            end
            # Clear cycle_run_id AFTER recording it in history so adapt/calibrate entries get the run_id
            state = if phase in [:adapt, :calibrate], do: update_runtime(state, %{cycle_run_id: nil}), else: state
            {:ok, new_t_state} = save_state(agent_state)
            generate_phase_summary(phase, input, output)
            # When adapt routes to calibrate, check calibrate's run_policy directly
            {should_continue, state} = if phase == :adapt and next == :calibrate do
              {Map.get(ag_state.run_policy || %{}, :calibrate, :auto) == :auto, state}
            else
              should_auto_continue?(ag_state, phase, state)
            end
            Logger.info("FINALIZE DECISION: should_continue=#{should_continue}, slow_run=#{state.runtime.slow_run}, speed=#{get_agent_speed(state)}, next=#{next}")
            cond do
              should_continue -> schedule_work_loop(nil, next)
              state.runtime.slow_run ->
                cooldown = get_cycle_cooldown()
                if next == :perceive and cooldown > 0 do
                  Logger.info("Cycle cooldown: waiting #{div(cooldown, 60_000)} minutes before next cycle")
                  Process.send_after(self(), :slow_run_advance, cooldown)
                else
                  maybe_schedule_slow_run_advance(state)
                end
              true -> :ok
            end
            {:noreply, update_tidbit(state, new_t_state)}

          {:error, reason} ->
            Logger.error("#{__MODULE__} finalize #{phase} from steps failed: #{inspect(reason)}")
            {halted, state} = record_phase_failure(phase, state)
            unless halted do
              {should_continue, state} = should_auto_continue?(ag_state, phase, state)
              cond do
                should_continue -> schedule_work_loop(nil, next_phase(phase))
                state.runtime.slow_run -> maybe_schedule_slow_run_advance(state)
                true -> :ok
              end
            end
            {:noreply, state}
        end
      rescue
        e ->
          Logger.error("#{__MODULE__} finalize #{phase} error: #{inspect(e)}")
          {:noreply, state}
      end

      # Clean up all step/substep process dictionary keys.
      # Called from start_over and finalize_phase_from_steps.
      # Returns updated state with step_ runtime fields reset.
      defp clear_step_state(state) do
        # Reset step_ and substep_ keys on Runtime struct
        update_runtime(state, %{
          step_queue: nil, step_specs: nil, step_index: nil,
          step_context: %{}, step_findings: [], step_summaries: %{},
          step_timings: %{}, step_phase: nil, step_tidbit_state: nil,
          step_run_id: nil, step_running_task: nil, step_stream_callback: nil,
          step_stream_text: nil, finalize_step_context: nil,
          substep_parent_id: nil, substep_queue: nil, substep_specs: nil,
          substep_index: nil, substep_context: nil, substep_findings: nil,
          completed_substeps_info: %{}
        })
        # NOTE: :cycle_run_id is NOT cleared here — it persists across all phases
        # in a cycle. It's cleared explicitly when the cycle ends (adapt→perceive)
        # or on start_over.
      end

      defp is_timeout_error?(:request_timeout), do: true
      defp is_timeout_error?(:checkout_timeout), do: true
      defp is_timeout_error?(:pool_exhausted), do: true
      defp is_timeout_error?({:shutdown, :request_timeout}), do: true
      defp is_timeout_error?(reason) when is_binary(reason), do: String.contains?(reason, "timeout")
      defp is_timeout_error?(_), do: false

      defp next_phase(:perceive), do: :plan
      defp next_phase(:plan), do: :act
      defp next_phase(:act), do: :adapt
      defp next_phase(:adapt), do: :calibrate
      defp next_phase(:calibrate), do: :perceive

      # Build the steps list for a step broadcast, handling both normal and substep cases.
      # opts keys: :parent_id, :substep_specs, :substep_index, :running, :error, :summaries
      defp build_step_broadcast(step_specs, current_index, runtime, opts \\ [])

      defp build_step_broadcast(step_specs, current_index, %Runtime{} = runtime, opts) do
        parent_id = Keyword.get(opts, :parent_id)
        substep_specs = Keyword.get(opts, :substep_specs, [])
        substep_index = Keyword.get(opts, :substep_index, 0)
        is_running = Keyword.get(opts, :running, false)
        is_error = Keyword.get(opts, :error, false)
        summaries = Keyword.get(opts, :summaries, %{})
        completed_substeps_info = runtime.completed_substeps_info || %{}
        step_context = runtime.step_context || %{}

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
              case summarize_step_result(Map.get(step_context, s.id)) do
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
                    case summarize_step_result(Map.get(runtime.substep_context || %{}, ss.id)) do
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
                    ctx = Map.get(step_context, s.id)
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
        state = update_runtime(state, %{
          substep_parent_id: step_id,
          substep_queue: substep_ids,
          substep_specs: substep_specs,
          substep_index: 0,
          substep_context: %{},
          substep_findings: []
        })

        # Broadcast: parent :expanded, first substep :awaiting
        broadcast_step_update(ag_state, %{
          phase: phase,
          status: :step_mode,
          steps: build_step_broadcast(step_specs, step_index, state.runtime,
            parent_id: step_id, substep_specs: substep_specs, substep_index: 0, summaries: state.runtime.step_summaries || %{}),
          findings: step_findings,
          step_results: step_context
        }, state)

        maybe_schedule_slow_run_advance(state)
        {:noreply, state}
      end

      defp broadcast_step_update(%Agent{} = ag_state, progress, state) do
        uuid = uuid()
        # Auto-include step timings and uuid in every step progress broadcast
        progress = progress
          |> Map.put_new(:step_timings, step_timings(state))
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
          chat_percepts = Enum.flat_map(unread, fn msg ->
            base = %{type: :chat_message, role: msg["role"], content: msg["content"], timestamp: msg["timestamp"]}
            tool_percepts = extract_chat_tool_percepts(msg)
            [base | tool_percepts]
          end)
          {chat_percepts ++ percepts, %{agent | chat_read_index: length(history)}}
        end
      end

      # Pull tool-call trace out of a chat message's metadata so the autonomous
      # loop can see what work was already done via chat and avoid redoing it.
      defp extract_chat_tool_percepts(msg) do
        meta = msg["metadata"] || msg[:metadata] || %{}
        tool_calls = meta["tool_calls"] || meta[:tool_calls] || []
        timestamp = msg["timestamp"] || msg[:timestamp]

        Enum.map(tool_calls, fn call ->
          %{
            type: :chat_tool_call,
            tool_name: call["name"] || call[:name],
            tool_input: call["input"] || call[:input],
            timestamp: timestamp
          }
        end)
      end

      defp inject_background_task_percepts(percepts, state) do
        completed = state.runtime.completed_background_tasks
        if completed == [] do
          {percepts, state}
        else
          state = update_runtime(state, %{completed_background_tasks: []})
          task_percepts = Enum.map(completed, fn task ->
            %{type: :background_task_result, task_id: task.id, source_phase: task.phase,
              result: task.result, label: task.label}
          end)
          {task_percepts ++ percepts, state}
        end
      end

      def handle_cast(:save, %{tidbit: %Memelex.TidBit{data: %Agent{} = agent_state}} = state) do
        save_state(agent_state)
        {:noreply, state}
      end


      def handle_cast(:work, %{tidbit: %Memelex.TidBit{data: %Agent{status: :inactive}}} = state) do
        Logger.debug "#{__MODULE__} not running autonomously (status: inactive)"
        {:noreply, state}
      end

      # Core Activation Workflow - FIVE (Framework for Iterative Voluntas Execution)
      # Only runs when status is :active and current phase policy is :auto
      def handle_cast(:work, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: :perceive, run_policy: rp} = agent} = t_state} = state) do
        if Map.get(rp || %{}, :perceive, :await_approval) != :auto do
          Logger.debug("#{__MODULE__} perceive phase awaits approval, ignoring :work")
          {:noreply, state}
        else
          {result, state} = handle_phase_result(perceive(t_state), :perceive, agent, state)
          case result do
            {:ok, percepts, notes} ->
              state = record_phase_success(:perceive, state)
              {percepts, agent} = inject_chat_percepts(percepts, agent)
              {percepts, state} = inject_background_task_percepts(percepts, state)
              Logger.info "finished perceiving..."
              new_agent = %{agent | percepts: percepts, loop_phase: :plan}
                |> append_to_history(:perceive, input: agent.evaluation, output: percepts, notes: notes, run_id: state.runtime.cycle_run_id)
              new_t_state = %{t_state | data: new_agent}
              {new_agent, state} = maybe_run_brainstorm(new_agent, %{state | tidbit: new_t_state})
              new_t_state = %{new_t_state | data: new_agent}
              save_state(new_t_state)
              generate_phase_summary(:perceive, agent.evaluation, percepts)
              {should_continue, state} = should_auto_continue?(agent, :perceive, state)
              if should_continue, do: schedule_work_loop(nil)
              {:noreply, update_tidbit(state, new_t_state)}

            {:error, reason} ->
              Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
              {halted, state} = record_phase_failure(:perceive, state)
              unless halted do
                {should_continue, _state} = should_auto_continue?(agent, :perceive, state)
                if should_continue, do: schedule_work_loop(nil)
              end
              {:noreply, state}
          end
        end
      end

      def handle_cast(:work, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: :plan, run_policy: rp} = agent} = t_state} = state) do
        if Map.get(rp || %{}, :plan, :await_approval) != :auto do
          Logger.debug("#{__MODULE__} plan phase awaits approval, ignoring :work")
          {:noreply, state}
        else
          {result, state} = handle_phase_result(plan(t_state), :plan, agent, state)
          case result do
            {:ok, plans, notes} ->
              state = record_phase_success(:plan, state)
              Logger.info "finished planning..."
              new_agent = %{agent | plans: plans, loop_phase: :act}
                |> append_to_history(:plan, input: agent.percepts, output: plans, notes: notes, run_id: state.runtime.cycle_run_id)
              new_t_state = %{t_state | data: new_agent}
              save_state(new_t_state)
              generate_phase_summary(:plan, agent.percepts, plans)
              {should_continue, state} = should_auto_continue?(agent, :plan, state)
              if should_continue, do: schedule_work_loop(nil)
              {:noreply, update_tidbit(state, new_t_state)}

            {:error, reason} ->
              Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
              {halted, state} = record_phase_failure(:plan, state)
              unless halted do
                {should_continue, _state} = should_auto_continue?(agent, :plan, state)
                if should_continue, do: schedule_work_loop(nil)
              end
              {:noreply, state}
          end
        end
      end

      def handle_cast(:work, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: :act, run_policy: rp} = agent} = t_state} = state) do
        if Map.get(rp || %{}, :act, :await_approval) != :auto do
          Logger.debug("#{__MODULE__} act phase awaits approval, ignoring :work")
          {:noreply, state}
        else
          {result, state} = handle_phase_result(act(t_state), :act, agent, state)
          case result do
            {:ok, results, notes} ->
              state = record_phase_success(:act, state)
              Logger.info "finished acting..."
              new_agent = %{agent | results: results, loop_phase: :adapt}
                |> append_to_history(:act, input: agent.plans, output: results, notes: notes, run_id: state.runtime.cycle_run_id)
              new_t_state = %{t_state | data: new_agent}
              save_state(new_t_state)
              generate_phase_summary(:act, agent.plans, results)
              {should_continue, state} = should_auto_continue?(agent, :act, state)
              if should_continue, do: schedule_work_loop(nil)
              {:noreply, update_tidbit(state, new_t_state)}

            {:error, reason} ->
              Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
              {halted, state} = record_phase_failure(:act, state)
              unless halted do
                {should_continue, _state} = should_auto_continue?(agent, :act, state)
                if should_continue, do: schedule_work_loop(nil)
              end
              {:noreply, state}
          end
        end
      end

      def handle_cast(:work, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: :adapt, run_policy: rp} = agent} = t_state} = state) do
        if Map.get(rp || %{}, :adapt, :await_approval) != :auto do
          Logger.debug("#{__MODULE__} adapt phase awaits approval, ignoring :work")
          {:noreply, state}
        else
          {result, state} = handle_phase_result(adapt(t_state), :adapt, agent, state)
          case result do
            {:ok, evaluation, notes} ->
              state = record_phase_success(:adapt, state)
              Logger.info "finished adapting..."
              new_agent = %{agent | evaluation: evaluation, loop_phase: :perceive}
                |> append_to_history(:adapt, input: agent.results, output: evaluation, notes: notes, run_id: state.runtime.cycle_run_id)
              new_t_state = %{t_state | data: new_agent}
              save_state(new_t_state)
              generate_phase_summary(:adapt, agent.results, evaluation)
              {should_continue, state} = should_auto_continue?(agent, :adapt, state)
              if should_continue, do: schedule_work_loop(nil)
              {:noreply, update_tidbit(state, new_t_state)}

            {:error, reason} ->
              Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
              {halted, state} = record_phase_failure(:adapt, state)
              unless halted do
                {should_continue, _state} = should_auto_continue?(agent, :adapt, state)
                if should_continue, do: schedule_work_loop(nil)
              end
              {:noreply, state}
          end
        end
      end

      def handle_cast(:work, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: :calibrate, run_policy: rp} = agent} = t_state} = state) do
        if Map.get(rp || %{}, :calibrate, :auto) != :auto do
          Logger.debug("#{__MODULE__} calibrate phase awaits approval, ignoring :work")
          {:noreply, state}
        else
          {result, state} = handle_phase_result(calibrate(t_state), :calibrate, agent, state)
          case result do
            {:ok, evaluation, notes} ->
              state = record_phase_success(:calibrate, state)
              Logger.info "finished calibrating..."
              state = update_runtime(state, %{cycle_run_id: nil})
              new_agent = %{agent | evaluation: evaluation, loop_phase: :perceive}
                |> append_to_history(:calibrate, input: agent.evaluation, output: evaluation, notes: notes, run_id: state.runtime.cycle_run_id)
              new_t_state = %{t_state | data: new_agent}
              save_state(new_t_state)
              generate_phase_summary(:calibrate, agent.evaluation, evaluation)
              {should_continue, state} = should_auto_continue?(agent, :calibrate, state)
              if should_continue, do: schedule_work_loop(nil)
              {:noreply, update_tidbit(state, new_t_state)}

            {:error, reason} ->
              Logger.error("#{__MODULE__} work cycle failed: #{inspect(reason)}")
              {halted, state} = record_phase_failure(:calibrate, state)
              unless halted do
                {should_continue, _state} = should_auto_continue?(agent, :calibrate, state)
                if should_continue, do: schedule_work_loop(nil)
              end
              {:noreply, state}
          end
        end
      end

      def handle_cast(:work, %{tidbit: %Memelex.TidBit{data: %Agent{}}} = state) do
        Logger.debug("#{__MODULE__} received :work but no matching clause (check status/phase)")
        {:noreply, state}
      end

      # :work arrives from schedule_work_loop (Process.send_after).
      # For step-mode phases, delegate to :nudge so the step pipeline runs
      # instead of calling the atomic finalizer with empty step_context.
      def handle_info(:work, %{tidbit: %Memelex.TidBit{data: %Agent{status: :active, loop_phase: phase}}} = state) do
        # Set cycle start time when entering perceive (for loop timing)
        state = if phase == :perceive and is_nil(state.runtime.cycle_start_time) do
          update_runtime(state, %{cycle_start_time: System.monotonic_time(:millisecond)})
        else
          state
        end

        if step_mode_for_phase?(phase) and state.runtime.step_queue == nil do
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
      def handle_cast({:update_history_summary, phase, summary}, %{tidbit: %Memelex.TidBit{data: %Agent{} = agent} = t_state} = state) do
        updated_history = update_latest_entry(agent.history, to_string(phase), fn entry ->
          Map.put(entry, "summary", summary)
        end)
        new_agent = %{agent | history: updated_history}
        new_t_state = %{t_state | data: new_agent}
        save_state(new_t_state)
        {:noreply, update_tidbit(state, new_t_state)}
      end

      def handle_cast({:update_history_summary, _phase, _summary}, state), do: {:noreply, state}

      # Override hook for agent-specific casts/messages. Both the catch-all
      # `handle_cast/2` and `handle_info/2` below delegate here so individual
      # agents can declare custom behaviour without source-order shadowing
      # against the behaviour-injected catch-alls.
      #
      # Return `{:noreply, new_state}` to handle the message, or `:unhandled`
      # to let it fall through to the warn-and-noop fallback.
      def handle_user_message(_msg, _state), do: :unhandled
      defoverridable handle_user_message: 2

      # Catch-all: prevent crashes from unmatched casts (critical for long-running agents)
      def handle_cast(msg, state) do
        case handle_user_message(msg, state) do
          {:noreply, new_state} -> {:noreply, new_state}
          :unhandled ->
            Logger.warning("#{__MODULE__} received unmatched cast: #{inspect(msg, limit: 3, printable_limit: 200)}")
            {:noreply, state}
        end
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
            backend: default_llm_backend(), profile: "reviewer", max_tokens: 500, timeout: 60_000
          ) do
            {:ok, summary} when summary != "" ->
              GenServer.cast(agent_pid, {:update_history_summary, phase, String.trim(summary)})
            {:ok, _} ->
              Logger.warning("Phase summary for #{phase} returned empty — model may need more tokens")
            {:error, reason} ->
              Logger.warning("Phase summary for #{phase} failed: #{inspect(reason)}")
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

      def brainstorm(_tidbit), do: :noop

      def rare_phases(), do: []

      def describe_phase(:perceive), do: [%{id: :observe, label: "Gather observations"}]
      def describe_phase(:plan), do: [%{id: :analyze, label: "Analyze percepts and form plans"}]
      def describe_phase(:act), do: [%{id: :execute, label: "Execute plans"}]
      def describe_phase(:adapt), do: [%{id: :evaluate, label: "Evaluate results"}]
      def describe_phase(:calibrate), do: [%{id: :calibrate, label: "Calibrate"}]
      def describe_phase(_), do: []

      def execute_step(_step_id, _phase, _context, _tidbit), do: {:error, :not_implemented}

      @max_context_value_chars 4_000

      @doc """
      Curate the step context before passing it to a step.

      Called before each `execute_step/4` with the accumulated context.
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
        # During finalization, step_context is stored in :finalize_step_context
        # in the process dict (set before calling the phase callback).
        # This is still accessed via process dict because the phase callbacks
        # (perceive/plan/act/adapt/calibrate) don't receive state directly.
        Process.get(:finalize_step_context, %{})
      end

      defp step_timings(%{runtime: r}), do: r.step_timings || %{}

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
            {:ok, _} = Memelex.My.Wiki.update(new_tidbit, %{data: new_agent})
            Process.put(:step_tidbit_state, new_tidbit)

            # Archive a cycle-tagged copy of the plan file alongside the live
            # one. Without this, every plan update overwrites history and tasks
            # created under an older plan lose their original context.
            archive_plan_file(tier, path, cycle)

            :ok
          _ ->
            Logger.warning("update_plan_tier called but no :step_tidbit_state available")
            :error
        end
      end

      # Copies <path> to <path_dir>/plans/<tier>_cycle_<N><ext>. Silent no-op
      # if the source file doesn't exist (some call sites update metadata
      # before the file lands on disk). Pre-existing archives at the same
      # path are overwritten — multiple writes within the same cycle get
      # coalesced to the latest content.
      defp archive_plan_file(tier, path, cycle) when is_binary(path) and is_integer(cycle) do
        if File.exists?(path) do
          ext = Path.extname(path)
          archive_dir = Path.join(Path.dirname(path), "plans")
          archive_name = "#{tier}_cycle_#{cycle}#{ext}"
          archive_path = Path.join(archive_dir, archive_name)

          File.mkdir_p!(archive_dir)

          case File.cp(path, archive_path) do
            :ok ->
              Logger.debug("Archived #{tier} plan (cycle #{cycle}) → #{archive_path}")
              :ok
            {:error, reason} ->
              Logger.warning("Failed to archive #{tier} plan to #{archive_path}: #{inspect(reason)}")
              :error
          end
        else
          :ok
        end
      end

      defp archive_plan_file(_tier, _path, _cycle), do: :ok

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
            {:ok, _} = Memelex.My.Wiki.update(new_tidbit, %{data: new_agent})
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
            {:ok, _} = Memelex.My.Wiki.update(new_tidbit, %{data: new_agent})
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
            {:ok, _} = Memelex.My.Wiki.update(new_tidbit, %{data: new_agent})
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
            {:ok, _} = Memelex.My.Wiki.update(new_tidbit, %{data: new_agent})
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

      @doc """
      Return the worker profile name for a given phase.
      Override in agents to map phases to specific profiles (e.g., "software_engineer", "planner").
      Default returns "default" for all phases.
      """
      def worker_profile_for_phase(_phase), do: "default"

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
        # Inject worker profile for pool-based backends
        opts = Keyword.put_new(opts, :profile, worker_profile_for_phase(phase))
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
        # If caller passed allowed_tools (or tools) for a non-CLI backend that
        # supports native tool use, route through the Conversation loop and
        # unwrap the always-empty extras so the return stays 2-tuple. This
        # lets codegen-template agents flip to tool-using by simply passing
        # allowed_tools — no shape migration required at the call site.
        has_tools? = Keyword.has_key?(opts, :allowed_tools) or Keyword.has_key?(opts, :tools)
        native? = backend not in [:claude_cli, :claude_cli_server] and has_tools? and
          backend_supports_native_tools?(backend)

        if native? do
          tool_count = case Keyword.get(opts, :allowed_tools) do
            l when is_list(l) -> length(l)
            :all -> :all
            _ -> 0
          end
          Logger.info("[LLM] #{phase} → #{backend} profile=#{Keyword.get(opts, :profile)} (native tools: #{tool_count}) via Conversation")
          case llm_complete_via_conversation(messages, phase, opts) do
            {:ok, text, _extras} -> {:ok, text}
            other -> other
          end
        else
          Logger.info("[LLM] #{phase} → #{backend} profile=#{Keyword.get(opts, :profile)} (stream=#{Keyword.has_key?(opts, :stream_callback)})")
          {messages, opts} = maybe_inject_system_message(messages, opts, backend)
          Quicksilver.LlmEngine.complete(messages, opts)
        end
      end

      def llm_complete_with_state(messages, state, phase, opts \\ []) do
        backend = llm_backend_for_phase(phase)
        model = llm_model_for_phase(phase)
        opts = Keyword.put_new(opts, :backend, backend)
        opts = if model, do: Keyword.put_new(opts, :model, model), else: opts
        opts = Keyword.put_new(opts, :profile, worker_profile_for_phase(phase))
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

        # Auto-inject approve callback from process dict if available.
        # Steps set this up so tool calls route to the UI for approval.
        approve_cb = case Keyword.fetch(opts, :approve) do
          {:ok, cb} -> cb
          :error -> Process.get(:step_approve_callback)
        end

        conv = Quicksilver.Conversation.new(
          system_prompt: system_prompt,
          tools: tools,
          backend: backend,
          stream_callback: Keyword.get(opts, :stream_callback),
          approve: approve_cb,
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
        Quicksilver.LlmEngine.native_tools?(backend_key)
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

      defp stream_callback_for_step(step_id, phase, state) do
        agent_uuid = uuid()

        # Open a stream log file alongside step logs
        stream_log_path = case step_log_dir() do
          nil -> nil
          dir ->
            run_id = state.runtime.step_run_id || "unknown"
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

          # Broadcast to GUI — include uuid so multi-subscription listeners can filter
          Merlinex.Utils.PubSub.broadcast(
            topic: {:agent_update, agent_uuid},
            msg: {:agent_stream_event, %{uuid: agent_uuid, step_id: step_id, phase: phase, event: event}}
          )
        end
      end

      defp maybe_persist_step(phase, step_id, step_index, result, findings, state) do
        case step_log_dir() do
          nil -> :ok
          dir ->
            run_id = state.runtime.step_run_id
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

      defp maybe_persist_phase_summary(phase, context, findings, state) do
        case step_log_dir() do
          nil -> :ok
          dir ->
            run_id = state.runtime.step_run_id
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

      defp apply_writeback(state, wb) when is_map(wb) do
        # Write back Task-produced values to runtime struct
        updates = for {k, v} <- wb, not is_nil(v), into: %{}, do: {k, v}
        if map_size(updates) > 0, do: update_runtime(state, updates), else: state
      end
      defp apply_writeback(state, _), do: state

      defp should_calibrate?(%Agent{config: config}) do
        count = get_in(config || %{}, ["cycle_count"]) || 0
        count > 0 and rem(count, 5) == 0
      end

      # Decide whether to run an inline brainstorm phase before transitioning to :plan.
      # Triggered by:
      #   - runtime.brainstorm_queued (set by :trigger_brainstorm cast or drain-replan)
      #   - config["brainstorm_every_n_cycles"] = N where cycle_count > 0 and cycle_count % N == 0
      defp should_brainstorm?(_ag_state, %Memelex.Agents.Runtime{brainstorm_queued: true}), do: true
      defp should_brainstorm?(%Agent{config: config}, _runtime) do
        n = get_in(config || %{}, ["brainstorm_every_n_cycles"])
        cycle = get_in(config || %{}, ["cycle_count"]) || 0
        is_integer(n) and n > 0 and cycle > 0 and rem(cycle, n) == 0
      end

      # Run brainstorm/1 inline if conditions are met. Called at the post-perceive /
      # pre-plan transition. Always clears the brainstorm_queued flag (whether or
      # not the callback succeeded). Returns {ag_state, state}.
      defp maybe_run_brainstorm(ag_state, state) do
        if should_brainstorm?(ag_state, state.runtime) do
          Logger.info("#{__MODULE__} running inline brainstorm (queued=#{state.runtime.brainstorm_queued}, cycle=#{get_in(ag_state.config || %{}, ["cycle_count"]) || 0})")
          fresh_tidbit = %{state.tidbit | data: ag_state}
          ag_state =
            try do
              case brainstorm(fresh_tidbit) do
                {:ok, output, notes} ->
                  Logger.info("#{__MODULE__} brainstorm complete — #{notes}")
                  append_to_history(ag_state, :brainstorm,
                    input: ag_state.percepts, output: output, notes: notes,
                    run_id: state.runtime.cycle_run_id)

                {:ok, output} ->
                  append_to_history(ag_state, :brainstorm,
                    input: ag_state.percepts, output: output,
                    run_id: state.runtime.cycle_run_id)

                :noop ->
                  Logger.info("#{__MODULE__} brainstorm returned :noop")
                  ag_state

                {:error, reason} ->
                  Logger.warning("#{__MODULE__} brainstorm failed: #{inspect(reason)}")
                  ag_state

                other ->
                  Logger.warning("#{__MODULE__} brainstorm returned unexpected: #{inspect(other)}")
                  ag_state
              end
            rescue
              e ->
                Logger.error("#{__MODULE__} brainstorm crashed: #{inspect(e)}")
                ag_state
            end
          state = update_runtime(state, %{brainstorm_queued: false})
          {ag_state, state}
        else
          {ag_state, state}
        end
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

      # ── Noop / Fast Idle Loop ──────────────────────────────────────

      # Handle phase noop — skip history, save, summary. Update in-memory only, fast schedule.
      defp handle_noop_transition(phase, ag_state, state) do
        state = record_phase_success(phase, state)

        # Transition to next phase, set field to []
        {agent_state, next} = case phase do
          :perceive -> {%{ag_state | percepts: [], loop_phase: :plan}, :plan}
          :plan -> {%{ag_state | plans: [], loop_phase: :act}, :act}
          :act -> {%{ag_state | results: [], loop_phase: :adapt}, :adapt}
          :adapt ->
            if should_calibrate?(ag_state),
              do: {%{ag_state | evaluation: [], loop_phase: :calibrate}, :calibrate},
              else: {%{ag_state | evaluation: [], loop_phase: :perceive}, :perceive}
          :calibrate -> {%{ag_state | evaluation: [], loop_phase: :perceive}, :perceive}
        end

        # Cycle timing at boundary (adapt/calibrate → perceive)
        state = maybe_record_cycle_timing(phase, next, agent_state, state)

        # Set cycle_start_time when entering perceive
        state = if next == :perceive do
          update_runtime(state, %{cycle_start_time: System.monotonic_time(:millisecond), cycle_run_id: nil})
        else
          state
        end

        # Update tidbit in memory only (no wiki persist, no history)
        new_t_state = %{state.tidbit | data: agent_state}
        state = %{state | tidbit: new_t_state}

        # Clear step state for next phase
        state = clear_step_state(state)
        state = update_runtime(state, %{llm_probe_cache: nil})

        # Fast schedule — should_auto_continue still decides if we're paused
        {should_continue, state} = if phase == :adapt and next == :calibrate do
          {Map.get(ag_state.run_policy || %{}, :calibrate, :auto) == :auto, state}
        else
          should_auto_continue?(ag_state, phase, state)
        end

        if should_continue, do: schedule_work_loop_fast(next)
        {:noreply, state}
      end

      # Record cycle elapsed time when transitioning to perceive
      defp maybe_record_cycle_timing(phase, :perceive, ag_state, state) when phase in [:adapt, :calibrate] do
        case state.runtime.cycle_start_time do
          start when is_integer(start) ->
            elapsed = System.monotonic_time(:millisecond) - start
            Logger.info("Cycle timing: #{elapsed}ms")
            Merlinex.Utils.PubSub.broadcast(
              topic: {:agent_update, uuid()},
              msg: {:cycle_timing, %{elapsed_ms: elapsed, cycle_count: get_in((ag_state.config || %{}), ["cycle_count"]) || 0}}
            )
            update_runtime(state, %{cycle_start_time: nil})
          _ -> state
        end
      end
      defp maybe_record_cycle_timing(_phase, _next, _ag, state), do: state

      defp kill_running_step_task(state) do
        case state.runtime.step_running_task do
          %{ref: ref, pid: pid} ->
            Logger.info("#{__MODULE__} killing running step task #{inspect(pid)}")
            Process.demonitor(ref, [:flush])

            # Kill the OS process (Claude CLI) BEFORE killing the Elixir Task.
            # Process.exit(:kill) on the Task doesn't close the OS port reliably.
            kill_linked_os_processes(pid)

            Process.exit(pid, :kill)
            tasks = state.runtime.background_tasks
            update_runtime(state, %{background_tasks: Map.delete(tasks, ref), step_running_task: nil})
          _ -> state
        end
      end

      # Find any Ports owned by a process and kill their OS PIDs
      defp kill_linked_os_processes(task_pid) do
        case Process.info(task_pid, :links) do
          {:links, links} ->
            for link <- links, is_port(link) do
              case Port.info(link, :os_pid) do
                {:os_pid, os_pid} ->
                  Logger.info("#{__MODULE__} killing linked OS process #{os_pid}")
                  System.cmd("kill", [to_string(os_pid)], stderr_to_stdout: true)
                  Quicksilver.SessionReaper.deregister(os_pid)
                _ -> :ok
              end
            end
          _ -> :ok
        end
      end

      defoverridable perceive: 1, plan: 1, act: 1, adapt: 1, calibrate: 1, brainstorm: 1, rare_phases: 0, describe_phase: 1, execute_step: 4, curate_context: 3, step_phases: 0, step_log_dir: 0, default_llm_backend: 0, default_config: 0, llm_backend_for_phase: 1, worker_profile_for_phase: 1

      @max_reboot_attempts 5
      def handle_info(:reboot, {:boot_failed, retries: x})
          when is_integer(x) and
                 x >= 0 and x < @max_reboot_attempts do
        Logger.debug("#{__MODULE__} rebooting...")

        case run_boot_sequence() do
          {:ok, agent_state} ->
            {:noreply, wrap_state(agent_state)}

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
      def handle_info({ref, result}, %{tidbit: %Memelex.TidBit{data: %Agent{} = ag}} = state) when is_reference(ref) do
        Process.demonitor(ref, [:flush])

        tasks = state.runtime.background_tasks
        case Map.pop(tasks, ref) do
          {{:step_task, meta}, remaining} ->
            state = update_runtime(state, %{background_tasks: remaining, step_running_task: nil})
            {actual_result, writeback} = unwrap_step_result(result)
            state = apply_writeback(state, writeback)
            handle_step_task_result(actual_result, meta, state)

          {{:substep_task, meta}, remaining} ->
            state = update_runtime(state, %{background_tasks: remaining, step_running_task: nil})
            {actual_result, writeback} = unwrap_step_result(result)
            state = apply_writeback(state, writeback)
            handle_substep_task_result(actual_result, meta, state)

          {{:chat_response, _original_message}, remaining} ->
            state = update_runtime(state, %{background_tasks: remaining})
            handle_background_chat_result(result, state)

          {{:phase_task, task_meta}, remaining} ->
            completed = state.runtime.completed_background_tasks ++ [%{
              id: task_meta.id, phase: task_meta.phase, label: task_meta.label,
              result: result, spawned_at: task_meta.spawned_at, completed_at: DateTime.utc_now()
            }]
            state = update_runtime(state, %{background_tasks: remaining, completed_background_tasks: completed})
            broadcast_background_task_event(ag, %{type: :completed, task_id: task_meta.id, phase: task_meta.phase, label: task_meta.label, result: result})
            {:noreply, state}

          {nil, _} ->
            {:noreply, state}
        end
      end

      # Background task crashed — {:DOWN, ref, :process, pid, reason}
      def handle_info({:DOWN, ref, :process, _pid, reason}, %{tidbit: %Memelex.TidBit{data: %Agent{} = ag}} = state) do
        tasks = state.runtime.background_tasks
        case Map.pop(tasks, ref) do
          {{:step_task, meta}, remaining} ->
            state = update_runtime(state, %{background_tasks: remaining, step_running_task: nil})
            Logger.error("#{__MODULE__} step task crashed: #{inspect(reason)}")
            handle_step_task_result({:error, {:task_crash, reason}}, meta, state)

          {{:substep_task, meta}, remaining} ->
            state = update_runtime(state, %{background_tasks: remaining, step_running_task: nil})
            Logger.error("#{__MODULE__} substep task crashed: #{inspect(reason)}")
            handle_substep_task_result({:error, {:task_crash, reason}}, meta, state)

          {{:chat_response, _msg}, remaining} ->
            state = update_runtime(state, %{background_tasks: remaining})
            Logger.warning("#{__MODULE__} background chat task failed: #{inspect(reason)}")
            {:noreply, state}

          {{:phase_task, task_meta}, remaining} ->
            Logger.warning("#{__MODULE__} background phase task #{task_meta.id} failed: #{inspect(reason)}")
            completed = state.runtime.completed_background_tasks ++ [%{
              id: task_meta.id, phase: task_meta.phase, label: task_meta.label,
              result: {:error, reason}, spawned_at: task_meta.spawned_at, completed_at: DateTime.utc_now()
            }]
            state = update_runtime(state, %{background_tasks: remaining, completed_background_tasks: completed})
            broadcast_background_task_event(ag, %{type: :failed, task_id: task_meta.id, phase: task_meta.phase, label: task_meta.label, reason: reason})
            {:noreply, state}

          {nil, _} ->
            {:noreply, state}
        end
      end

      defp handle_background_chat_result(result, %{tidbit: %Memelex.TidBit{data: %Agent{} = agent} = t_state} = state) do
        {response_text, trace} = case result do
          {:ok, text, trace} when is_binary(text) and is_map(trace) -> {text, trace}
          {:ok, text} when is_binary(text) -> {text, %{}}
          {:ok, text, _meta} -> {text, %{}}
          text when is_binary(text) -> {text, %{}}
          other -> {inspect(other), %{}}
        end

        # Persist the assistant message through the chat tables, attaching the
        # trace (tool calls, streamed chunks) as metadata.
        agent_msg = persist_chat_message(t_state, agent_sender_tag(), response_text, %{"role" => "assistant"}, trace)

        new_agent = %{agent | chat_history: (agent.chat_history || []) ++ [agent_msg]}
        new_t_state = %{t_state | data: new_agent}
        broadcast_chat_message(new_agent, agent_msg)
        {:noreply, update_tidbit(state, new_t_state)}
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
      def handle_info(:stop_stream, %{tidbit: %Memelex.TidBit{}} = state) do
        case state.runtime.step_running_task do
          %{pid: pid} -> send(pid, :stop_stream)
          _ -> :ok
        end
        {:noreply, state}
      end

      def handle_info(msg, state) do
        case handle_user_message(msg, state) do
          {:noreply, new_state} -> {:noreply, new_state}
          :unhandled ->
            Logger.warning("#{__MODULE__} received unexpected message: #{inspect(msg, limit: 3, printable_limit: 200)}")
            {:noreply, state}
        end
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

      # Wiki round-trip through SQLite serializes a default `meta: []` as `meta: [%{}]`.
      # Treat that as "no log yet" — same as the empty-list clause above.
      def find_or_create_log_tidbit(%Memelex.TidBit{meta: [m]} = agent_t)
          when is_map(m) and map_size(m) == 0 do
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
  # schedule_work_loop is only called when the agent should continue;
  # use a fast 500ms default (callers have already checked execution_status).
  # If the agent is in :trickle mode, pause 8s between phases so a human
  # can read what just happened before the next phase fires.
  base_delay =
    case get_play_speed() do
      :trickle -> 8_000
      _ -> 500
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

  if base_delay >= 1_000 do
    Logger.info("Phase transition: #{base_delay}ms before next phase (#{next_phase || "?"})")
  end

  Process.send_after(self(), :work, delay)
end

defp get_play_speed do
  case tidbit() do
    %Memelex.TidBit{data: %Agent{config: %{"speed" => "playing_trickle"}}} -> :trickle
    %Memelex.TidBit{data: %Agent{config: %{"speed" => "playing_slow"}}} -> :slow
    _ -> :fast
  end
rescue
  _ -> :fast
end

# Fast scheduling for noop phases — 50ms delay for responsive idle loops
def schedule_work_loop_fast(_next_phase \\ nil) do
  Process.send_after(self(), :work, 50)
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
