defmodule Memelex.My.Agents do
  alias Memelex.Lib.Structs.MemexConcepts.V01.Agent
  alias Memelex.Lib.Structs.MemexConcepts.V01.Agent.Drive
  alias Memelex.Lib.Structs.MemexConcepts.V03.Agent, as: V03Agent
  alias Memelex.Agents.Supervisor, as: AgentSupervisor

  def show do
    Memelex.Fluxus.event(:show_agents)
  end

  # TODO need to make sure this agent doesn't exist already yet (by title?)
  def new(%Agent{} = agent) do
    memex_env = Memelex.Environment.get_environment()

    agent_t =
      Memelex.My.Wiki.new(%{
        title: "Agent: #{agent.name}",
        data: agent,
        tags: ["my_agents"],
        type: ["struct", Agent]
      })

    {:ok, module_file_path} = Memelex.Utils.AgentUtils.write_agent_module_file(memex_env, agent_t)
    [{_module, _bytecode}] = Code.compile_file(module_file_path)

    # Add to High Council
    Memelex.My.Settings.add_to_high_council(agent_t.uuid)

    Memelex.AgentHandler.boot_agent(agent)
  end

  def new(%{"name" => name} = args) do
    # Capitalize name for valid Elixir module name
    capitalized_name = to_camel_case(name)

    # NOTE we need to put "Elixir." in front of the module name because we use String.to_existing_atom
    # later down the line, and that atom must start with Elixir. for it to already exist
    agent_module = String.to_atom("Elixir.Memelex.My.Agents." <> capitalized_name)

    # Drive is required at construction. Caller may supply one explicitly via
    # args["drive"]; otherwise the fleet default applies. Either way, every
    # constructed agent has a Drive in its config — the "should I run again,
    # and if so when" question has a defined answer from cycle 0.
    drive = resolve_drive(args["drive"])

    config =
      (args["config"] || %{})
      |> Map.put("mfa", {agent_module, :start_link, [[]]})
      |> Map.put("drive", drive)

    %Agent{} =
      structified_args =
      args
      |> Map.put("config", config)
      |> Agent.new()

    new(structified_args)
  end

  def new(name) when is_bitstring(name) do
    new(%{"name" => name})
  end

  def new do
    raise "Must at least give the agent a name!"
  end

  @doc """
  Create a sub-agent under a parent agent. The sub-agent is a normal agent
  but is NOT tagged with "my_agents" (so it won't appear in the High Council list).
  Instead it gets tagged with "sub_agent_of:{parent_uuid}" for lookup.
  """
  def create_sub_agent(%Memelex.TidBit{uuid: parent_uuid, data: %Agent{}} = _parent, %{"name" => name} = args) do
    capitalized_name = to_camel_case(name)
    agent_module = String.to_atom("Elixir.Memelex.My.Agents." <> capitalized_name)

    drive = resolve_drive(args["drive"])

    config =
      (args["config"] || %{})
      |> Map.put("mfa", {agent_module, :start_link, [[]]})
      |> Map.put("parent_uuid", parent_uuid)
      |> Map.put("drive", drive)

    %Agent{} =
      structified_args =
      args
      |> Map.put("config", config)
      |> Agent.new()

    create_sub_agent_from_struct(structified_args, parent_uuid)
  end

  def create_sub_agent(%Memelex.TidBit{} = parent, name) when is_binary(name) do
    create_sub_agent(parent, %{"name" => name})
  end

  defp create_sub_agent_from_struct(%Agent{} = agent, parent_uuid) do
    memex_env = Memelex.Environment.get_environment()

    agent_t =
      Memelex.My.Wiki.new(%{
        title: "Agent: #{agent.name}",
        data: agent,
        tags: ["sub_agent", "sub_agent_of:#{parent_uuid}"],
        type: ["struct", Agent]
      })

    {:ok, module_file_path} = Memelex.Utils.AgentUtils.write_agent_module_file(memex_env, agent_t)
    [{_module, _bytecode}] = Code.compile_file(module_file_path)

    {:ok, agent_t}
  end

  @doc "List sub-agents for a given parent agent."
  def sub_agents(%Memelex.TidBit{uuid: parent_uuid}) do
    Memelex.My.Wiki.find_all(tagged: "sub_agent_of:#{parent_uuid}")
  end

  def sub_agents(parent_uuid) when is_binary(parent_uuid) do
    Memelex.My.Wiki.find_all(tagged: "sub_agent_of:#{parent_uuid}")
  end

  @doc """
  Activate an agent - loads module, starts GenServer process, then asks the agent
  to activate itself (updating its internal state and persisting to memex).
  The agent's internal state is the source of truth.
  """
  def activate(%Memelex.TidBit{data: %Agent{config: %{"mfa" => {agent_mod, :start_link, args}}} = agent_data} = _tidbit) do
    require Logger

    # First, ensure the module is loaded (load from file if needed)
    case ensure_agent_module_loaded(agent_mod, agent_data) do
      {:ok, ^agent_mod} ->
        # Module loaded, now try to start the agent
        case AgentSupervisor.start_agent(agent_mod, args) do
          {:ok, pid} ->
            Logger.info("Agent #{agent_data.name} started successfully (pid: #{inspect(pid)})")
            # Ask the agent to activate itself - it will update its internal state and save to memex
            GenServer.call(agent_mod, :activate)

          {:error, {:already_started, _pid}} ->
            Logger.info("Agent #{agent_data.name} was already running, asking it to activate")
            # Already running, just ask it to activate
            GenServer.call(agent_mod, :activate)

          {:error, reason} ->
            Logger.error("Failed to start agent #{agent_data.name}: #{inspect(reason)}")
            {:error, {:start_failed, reason}}
        end

      {:error, reason} ->
        Logger.error("Failed to load module for agent #{agent_data.name}: #{inspect(reason)}")
        {:error, {:module_load_failed, reason}}
    end
  end

  def activate(%Memelex.TidBit{data: %Agent{}} = _tidbit) do
    # Agent without proper MFA config
    {:error, :invalid_agent_config}
  end

  def activate(%{data: %Agent{}} = tidbit) do
    # Handle map-style tidbit
    activate(struct(Memelex.TidBit, tidbit))
  end

  def activate(_), do: {:error, :invalid_agent}

  # Load the agent module, compiling from file if necessary
  defp ensure_agent_module_loaded(agent_mod, agent_data) do
    case Code.ensure_loaded(agent_mod) do
      {:module, ^agent_mod} ->
        {:ok, agent_mod}

      {:error, :nofile} ->
        # Module not loaded, try to load from file. `%Agent{}` has no :tag
        # field — the old `agent_data.tag || fallback` raises KeyError on any
        # struct. Derive from the name, matching agent_handler's convention.
        memex_env = Memelex.Environment.get_environment()
        tag = agent_data.name |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "_")
        # Find the source file — new per-agent-directory layout first, fall
        # back to legacy flat layout for unmigrated agents.
        file_path = Memelex.Utils.AgentUtils.find_agent_source_file(memex_env.memex_directory, tag)

        if File.exists?(file_path) do
          case Code.compile_file(file_path) do
            [{^agent_mod, _bytecode} | _] ->
              {:ok, agent_mod}
            [] ->
              {:error, :compilation_failed}
            _ ->
              {:error, :module_mismatch}
          end
        else
          {:error, :file_not_found}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Deactivate an agent - asks the agent to deactivate itself (updating its internal state
  and persisting to memex), then optionally stops the process.
  The agent's internal state is the source of truth.
  """
  def deactivate(%Memelex.TidBit{data: %Agent{config: %{"mfa" => {agent_mod, :start_link, _args}}}} = tidbit) do
    require Logger

    # First, ask the running agent to deactivate itself
    # This updates the agent's internal state and saves to memex
    result =
      try do
        GenServer.call(agent_mod, :deactivate)
      catch
        :exit, {:noproc, _} ->
          # Agent process not running, just update the TidBit directly
          Logger.warning("Agent process not running, updating TidBit directly")
          updated_agent = %{tidbit.data | status: :inactive}
          updated_tidbit = %{tidbit | data: updated_agent}
          Memelex.My.Wiki.save(updated_tidbit)
          {:ok, updated_tidbit}

        :exit, reason ->
          Logger.error("Failed to deactivate agent: #{inspect(reason)}")
          {:error, reason}
      end

    # Optionally stop the agent process after deactivation
    try do
      Memelex.AgentHandler.stop_agent(tidbit)
    catch
      :exit, _ -> :ok
    end

    result
  end

  def deactivate(%Memelex.TidBit{data: %Agent{} = agent_data} = tidbit) do
    # Agent without proper MFA config - just update the TidBit directly
    updated_agent = %{agent_data | status: :inactive}
    updated_tidbit = %{tidbit | data: updated_agent}
    Memelex.My.Wiki.save(updated_tidbit)
    {:ok, updated_tidbit}
  end

  def deactivate(%{data: %Agent{}} = tidbit) do
    # Handle map-style tidbit
    deactivate(struct(Memelex.TidBit, tidbit))
  end

  def deactivate(_), do: {:error, :invalid_agent}

  def all do
    Memelex.My.Wiki.find_all(tagged: "my_agents")
  end

  def all(opt_key) when opt_key in [:t, :titles] do
    all() |> Enum.map(& &1.title)
  end

  def list do
    all() |> Enum.map(& &1.title)
  end

  @doc """
  Find an agent by name (case-insensitive).
  """
  def find(name) when is_binary(name) do
    name_down = String.downcase(name)
    all()
    |> Enum.find(fn
      %{data: %Agent{} = agent} ->
        String.downcase(agent.name) == name_down or
          get_in(agent.config, ["tag"]) == name_down
      %{data: %V03Agent{} = agent} ->
        String.downcase(agent.name) == name_down or
          get_in(agent.config, ["tag"]) == name_down
      _ -> false
    end)
  end

  @doc """
  Stop an agent (keep process running but disable autonomous execution).
  Agent can still be nudged manually.
  """
  def stop(agent), do: call_agent(agent, :stop)

  @doc """
  Run an agent (enable autonomous execution — sets all phases to :auto).
  """
  def run(agent), do: call_agent(agent, :run)

  @doc """
  Set per-phase run policy for an agent.

  Policy is a map like:
    %{perceive: :auto, plan: :auto, act: :await_approval, adapt: :auto}
  """
  def set_run_policy(agent, policy) when is_map(policy) do
    call_agent(agent, {:set_run_policy, policy})
  end

  @doc """
  Set the LLM backend for a specific phase of an agent.

  Phase is one of :perceive, :plan, :act, :adapt.
  Backend is an atom like :claude_cli, :llama_cpp, :openai, :anthropic.
  """
  def set_llm_backend(agent, phase, backend) do
    call_agent(agent, {:set_llm_backend, phase, backend})
  end

  @doc """
  Nudge an agent through one step of the PPAA loop.
  Only works when agent is in :stopped state.
  Accepts a TidBit struct or a string name/tag to look up.
  """
  def nudge(agent), do: cast_agent(agent, :nudge)

  @doc """
  Remove a task from an agent's task queue.

  Goes through the agent GenServer so the side-effect chain is atomic
  and emits the right events:
    1. Prune the UUID from any active project's `tasks` list (fires
       `:tidbit_saved` for the project).
    2. Delete the task tidbit (fires `:tidbit_deleted`).

  Downstream stores (RadixCache) react to those events; the GUI updates
  on its next push without any direct UI poke.

  Accepts a TidBit (agent) or a string name/tag, plus a task UUID.
  """
  def remove_task(agent, task_uuid) when is_binary(task_uuid),
    do: call_agent(agent, {:remove_task, task_uuid})

  def chat(agent, message) when is_binary(message), do: cast_agent(agent, {:chat_message, message})

  @doc """
  Get (or lazily create) the DM channel between the owner and this agent.
  Returns the channel id. Used by the chat persistence path to route messages
  into the chat_messages table.
  """
  def dm_channel_for(%Memelex.TidBit{data: %Agent{name: name}}) do
    tag = name |> String.replace(~r/^Agent[:\s]+/i, "") |> String.downcase() |> String.replace(~r/[^a-z0-9_]/, "")
    Memelex.My.Chat.find_or_create_dm(["owner", "agent:" <> tag])
  end

  def dm_channel_for(tag) when is_binary(tag) do
    Memelex.My.Chat.find_or_create_dm(["owner", "agent:" <> tag])
  end

  @doc "Send a message to an agent from another agent. Includes sender identity."
  def chat_as(to_agent, from_name, message) when is_binary(from_name) and is_binary(message) do
    cast_agent(to_agent, {:chat_message_from, from_name, message})
  end

  @doc "Send a message from one agent to another by tag."
  def agent_message(from_tag, to_tag, message) when is_binary(from_tag) and is_binary(to_tag) and is_binary(message) do
    case find(to_tag) do
      nil -> {:error, :agent_not_found}
      to_agent -> chat_as(to_agent, from_tag, message)
    end
  end

  @doc """
  Get a lean status snapshot from a running agent. Always responds fast.

  ## Examples
      Memelex.My.Agents.status("ephemelex")
      Memelex.My.Agents.status(:ephemelex)
      Memelex.My.Agents.status(Memelex.My.Agents.Ephemelex)
  """
  def status(agent), do: call_agent(agent, :status)

  # ── Goal CRUD ──

  @doc """
  List goals for a running agent.

  ## Examples
      Memelex.My.Agents.goals("ephemelex")
  """
  def goals(name) when is_binary(name) or is_atom(name) do
    call_agent(name, :get_goals)
  end

  @doc """
  Add a goal to a running agent.

  ## Examples
      Memelex.My.Agents.add_goal("ephemelex", "Improve GUI performance", "short")
      Memelex.My.Agents.add_goal("ephemelex", "Build reusable component library", "long")
  """
  def add_goal(name, text, horizon \\ "medium") when is_binary(text) and horizon in ["short", "medium", "long"] do
    call_agent(name, {:add_goal, text, horizon})
  end

  @doc """
  Remove a goal by index (0-based).

  ## Examples
      Memelex.My.Agents.remove_goal("ephemelex", 0)
  """
  def remove_goal(name, index) when is_integer(index) do
    call_agent(name, {:remove_goal, index})
  end

  @doc """
  Replace all goals for a running agent.
  """
  def set_goals(name, goals) when is_list(goals) do
    call_agent(name, {:set_goals, goals})
  end

  defp call_agent(name, msg) when is_binary(name) do
    case find(name) do
      nil -> {:error, :not_found}
      tidbit -> call_agent(tidbit, msg)
    end
  end

  defp call_agent(name, msg) when is_atom(name) do
    mod = case Process.whereis(name) do
      nil ->
        full = Module.concat(Memelex.My.Agents, name |> to_string() |> Macro.camelize() |> String.to_atom())
        if Process.whereis(full), do: full, else: nil
      _pid -> name
    end
    if mod, do: GenServer.call(mod, msg, 5_000), else: {:error, :not_running}
  end

  defp call_agent(%Memelex.TidBit{data: %Agent{config: %{"mfa" => {agent_mod, _, _}}}}, msg) do
    case Process.whereis(agent_mod) do
      nil -> {:error, :not_running}
      _pid -> GenServer.call(agent_mod, msg, 5_000)
    end
  end

  @doc """
  Returns true if the TidBit contains an Agent struct in its `data` field.
  Used by Merlinex (and other consumers) to identify agent tidbits without
  importing the internal Agent struct path directly.
  """
  def agent_tidbit?(%Memelex.TidBit{data: %Agent{}}), do: true
  def agent_tidbit?(_), do: false

  @doc """
  Boot an agent process via AgentHandler. Low-level start — use `activate/1`
  for the full load-compile-activate cycle.
  """
  def boot(%Memelex.TidBit{} = tidbit), do: Memelex.AgentHandler.start_agent(tidbit)

  @doc """
  Rename an agent — updates name, module, file, config, and restarts.

  Steps:
  1. Stop the running process (if any)
  2. Purge the old module from BEAM
  3. Delete old .ex file from disk
  4. Update Agent struct (name, config.mfa) and tidbit title
  5. Write new .ex file with new module name
  6. Compile new module
  7. Save updated tidbit to wiki (triggers events)
  """
  def rename(%Memelex.TidBit{data: %Agent{} = agent} = tidbit, new_name) when is_binary(new_name) do
    require Logger
    memex_env = Memelex.Environment.get_environment()

    old_module = agent.config["mfa"] |> elem(0)
    new_camel = to_camel_case(new_name)
    new_module = String.to_atom("Elixir.Memelex.My.Agents." <> new_camel)

    # 1. Stop running process
    Memelex.AgentHandler.stop_agent(tidbit)

    # 2. Purge old module
    :code.purge(old_module)
    :code.delete(old_module)

    # 3. Delete old file
    Memelex.Utils.AgentUtils.delete_agent_file(memex_env, agent)

    # 4. Update agent struct with new name and module
    new_config = Map.put(agent.config, "mfa", {new_module, :start_link, [[]]})
    new_agent = %{agent | name: new_name, config: new_config}
    new_tidbit = %{tidbit | title: "Agent: #{new_name}", data: new_agent}

    # 5. Write new module file
    {:ok, _path} = Memelex.Utils.AgentUtils.write_agent_module_file(memex_env, new_tidbit)

    # 6. Compile new module
    new_file = Memelex.Utils.AgentUtils.full_agent_filepath(memex_env, new_agent)
    [{^new_module, _}] = Code.compile_file(new_file)

    # 7. Save to wiki (fires {:tidbit_saved, _} -> event chain)
    Memelex.My.Wiki.update(new_tidbit, %{title: new_tidbit.title, data: new_agent})

    Logger.info("Renamed agent #{agent.name} -> #{new_name} (#{old_module} -> #{new_module})")
    :ok
  end

  def delete(%Memelex.TidBit{uuid: uuid} = tidbit) do
    Memelex.AgentHandler.stop_agent(tidbit)
    Memelex.My.Settings.remove_from_high_council(uuid)
    Memelex.My.Wiki.delete(tidbit)
  end

  # ── Execution Controls (debugger model) ──

  @doc "Pause — hard stop, kill in-flight work."
  def pause(agent), do: cast_agent(agent, :pause)

  @doc "Step — execute one substep, then return to paused."
  def step(agent), do: cast_agent(agent, :step_forward)

  @doc "Next — execute the entire current phase, then return to paused."
  def next(agent), do: cast_agent(agent, :next_phase)

  @doc """
  Play — auto-advance continuously.
    :fast    = 500ms between steps + 500ms between phases (full speed)
    :slow    = 3s between steps (visibility)
    :trickle = 8s between phases (human-watchable cycle pacing)
  """
  def play(agent, speed \\ :fast) when speed in [:slow, :fast, :trickle] do
    cast_agent(agent, {:play, speed})
  end

  # Legacy compat wrappers
  def walk(agent), do: play(agent, :slow)
  def set_speed(agent, :walk), do: play(agent, :slow)
  def set_speed(agent, :run), do: play(agent, :fast)
  def set_speed(agent, :pause), do: pause(agent)
  def set_speed(agent, speed) when speed in [:walk, :run, :pause, :stopped] do
    cast_agent(agent, {:set_speed, speed})
  end

  @doc "Start over — reset agent loop from the beginning."
  def start_over(agent), do: cast_agent(agent, :start_over)

  # ── Phase control ──

  @doc "Skip the current phase and advance to the next."
  def skip_phase(agent), do: cast_agent(agent, :skip_phase)

  @doc "Finish the current phase (complete remaining steps then advance)."
  def finish_phase(agent), do: cast_agent(agent, :finish_phase)

  @doc "Force the agent into a specific phase."
  def force_phase(agent, phase), do: cast_agent(agent, {:force_phase, phase})

  # ── Step control ──

  @doc "Approve an awaiting step."
  def approve_step(agent, step_id), do: cast_agent(agent, {:approve_step, step_id})

  @doc "Retry a failed step."
  def retry_step(agent, step_id), do: cast_agent(agent, {:retry_step, step_id})

  @doc "Skip a step."
  def skip_step(agent, step_id), do: cast_agent(agent, {:skip_step, step_id})

  @doc "Restart execution from a specific step."
  def restart_from_step(agent, step_id), do: cast_agent(agent, {:restart_from_step, step_id})

  @doc """
  Queue a brainstorm cycle for an agent. Sets `runtime.brainstorm_queued = true`;
  the phase loop picks it up at the next natural break.
  """
  def trigger_brainstorm(agent), do: cast_agent(agent, :trigger_brainstorm)

  @doc "Emergency stop — kills agent process via supervisor. No graceful shutdown."
  def emergency_stop(%Memelex.TidBit{data: %Agent{config: %{"mfa" => {agent_mod, _, _}}}}) do
    case Process.whereis(agent_mod) do
      nil -> {:error, :not_running}
      pid -> Memelex.Agents.Supervisor.stop_agent(pid)
    end
  end

  # ── State queries ──

  @doc "Get the full agent state from a running agent."
  def get_state(agent), do: call_agent(agent, :get_state)

  @doc "Get the pipeline state for a running agent."
  def get_pipeline_state(agent), do: call_agent(agent, :get_pipeline_state)

  @doc "Get the step descriptions for a specific phase."
  def describe_phase(agent, phase), do: call_agent(agent, {:describe_phase, phase})

  # ── Private helpers ──

  defp cast_agent(name, msg) when is_binary(name) do
    case find(name) do
      nil -> {:error, :not_found}
      tidbit -> cast_agent(tidbit, msg)
    end
  end

  defp cast_agent(name, msg) when is_atom(name) do
    mod = case Process.whereis(name) do
      nil ->
        full = Module.concat(Memelex.My.Agents, name |> to_string() |> Macro.camelize() |> String.to_atom())
        if Process.whereis(full), do: full, else: nil
      _pid -> name
    end
    if mod, do: GenServer.cast(mod, msg), else: {:error, :not_running}
  end

  defp cast_agent(%Memelex.TidBit{data: %Agent{config: %{"mfa" => {agent_mod, _, _}}}}, msg) do
    case Process.whereis(agent_mod) do
      nil -> {:error, :not_running}
      _pid -> GenServer.cast(agent_mod, msg)
    end
  end

  defp to_camel_case(string) do
    string
    |> String.split(~r/[^a-zA-Z0-9]+/)
    |> Enum.map(&String.capitalize(&1))
    |> Enum.join("")
  end

  # Resolve whatever the caller passed as "drive" into the serialized map
  # form stored in config. Accepts: a %Drive{} (used as-is), a map of
  # overrides (merged onto the default), or nil (→ fleet default).
  # We persist as a plain map so config survives JSON round-trip cleanly;
  # consumers lift back into a struct via Drive.from_map/1.
  defp resolve_drive(%Drive{} = d), do: Map.from_struct(d)
  defp resolve_drive(nil), do: Map.from_struct(Drive.default())
  defp resolve_drive(overrides) when is_map(overrides) do
    Drive.default()
    |> struct(atomize_keys(overrides))
    |> Map.from_struct()
  end

  defp atomize_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(k) -> {String.to_atom(k), v}
      {k, v} -> {k, v}
    end)
  end

end
