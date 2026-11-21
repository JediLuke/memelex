defmodule Memelex.AgentHandler do
  @moduledoc """
  Handles agent lifecycle in memelex.

  Agents are stored as TidBits in the Memex but run as supervised processes
  under Memelex.Agents.Supervisor.
  """
  use GenServer
  require Logger
  alias Memelex.Lib.Structs.MemexConcepts.V01.Agent
  alias Memelex.Agents.Supervisor, as: AgentSupervisor

  # don't immediately try to boot all the agents, wait this long first
  @boot_lag :timer.seconds(1)

  def start_link(initial_state \\ %{}) do
    GenServer.start_link(__MODULE__, initial_state, name: __MODULE__)
  end

  def boot_agent(agent) do
    GenServer.cast(__MODULE__, {:boot_agent, agent})
  end

  def boot_agents_under_handler() do
    GenServer.call(__MODULE__, :boot_agents)
  end

  @doc """
  List all running agents.
  """
  def list_running_agents do
    AgentSupervisor.list_agents()
  end

  def init(initial_state) do
    Process.flag(:trap_exit, true)
    Process.send_after(self(), :boot_agents, @boot_lag)
    {:ok, initial_state}
  end

  def handle_call(:boot_agents, _from, state) do
    Logger.debug("#{__MODULE__} is booting all agents in the memex...")
    :ok = boot_agents()
    {:reply, :ok, state}
  end

  def handle_cast({:boot_agent, %Agent{} = agent}, state) do
    do_boot_agent(agent)
    {:noreply, state}
  end

  def handle_cast({:start_agent, %Agent{} = agent}, state) do
    do_boot_agent(agent)
    {:noreply, state}
  end

  # TODO this should probably be a dynamic supervisor, not a GenServer...

  def handle_info({:EXIT, _pid, _reason}, state) do
    # Handle the exit, for example, by restarting the agent or logging the exit
    Logger.error("Agent exited.")
    {:noreply, state}
  end

  def handle_info(:boot_agents, state) do
    case boot_agents() do
      :ok -> :ok
      {:error, reason} ->
        Logger.warning("#{__MODULE__} failed to boot agents: #{inspect(reason)}")
    end
    {:noreply, state}
  end

  def start_agent(%Memelex.TidBit{data: %Agent{} = agent}) do
    GenServer.cast(__MODULE__, {:start_agent, agent})
  end

  # Answered: from application config, via the same predicate that decides
  # whether the environment compiles agent source at all. One key, so a host
  # cannot end up compiling 31 agent files and then declining to boot them.
  def boot_custom_agents?(), do: Memelex.boot_agents?()

  defp boot_agents do
    # NOTE - this function isn't public because we need to
    # make sure Agent processes are booted under the AgentHandler,
    # and the process which calls this function will be the one
    # which starts all these agents linked to it
    try do
      memex_env = Memelex.Environment.get_environment()

      with :ok <- boot_system_agents(),
           :ok <- boot_custom_agents(memex_env) do
        :ok
      end
    rescue
      e ->
        Logger.error("#{__MODULE__} error during boot_agents: #{inspect(e)}")
        {:error, e}
    catch
      :exit, reason ->
        Logger.error("#{__MODULE__} exit during boot_agents: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp boot_system_agents do
    # NOTE NO sYSTEM AGENTS FOR NOW...
    :ok
  end

  # look in the Memex for all the agents, and boot them (only active ones)
  defp boot_custom_agents(memex_env) do
    if boot_custom_agents?() do
      active_agents =
        Memelex.My.Agents.all()
        |> Enum.filter(fn %Memelex.TidBit{data: %Agent{status: status}} -> status == :active end)

      # Step 1: Compile all agent files in parallel up front, so do_boot_agent
      # doesn't have to shell out to Code.compile_file sequentially.
      precompile_agent_modules(memex_env, active_agents)

      # Step 2: Boot each agent process in parallel. Modules are already loaded
      # and each agent is its own GenServer so there's no ordering constraint.
      active_agents
      |> Task.async_stream(
        fn %Memelex.TidBit{data: %Agent{} = agent} ->
          Logger.info("Auto-booting active agent: #{agent.name}")
          do_boot_agent(agent)
        end,
        max_concurrency: System.schedulers_online(),
        timeout: 30_000,
        on_timeout: :kill_task
      )
      |> Stream.run()
    else
      Logger.info("Not booting custom agents: `config :memelex, boot_agents?: false`.")
    end

    :ok
  end

  defp precompile_agent_modules(memex_env, agents) do
    files =
      agents
      |> Enum.map(fn %Memelex.TidBit{data: %Agent{name: name, config: config}} ->
        tag = name |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "_")
        mod = config["mfa"] |> elem(0)
        # Resolve path supporting both the new per-agent-directory layout
        # and the legacy flat layout.
        {mod, Memelex.Utils.AgentUtils.find_agent_source_file(memex_env.memex_directory, tag)}
      end)
      |> Enum.filter(fn {mod, path} ->
        File.exists?(path) and Code.ensure_loaded(mod) != {:module, mod}
      end)

    case files do
      [] -> :ok
      _ ->
        t0 = System.monotonic_time(:millisecond)
        Logger.info("Pre-compiling #{length(files)} agent modules in parallel...")

        files
        |> Enum.map(fn {_mod, path} -> path end)
        |> Kernel.ParallelCompiler.compile()

        t1 = System.monotonic_time(:millisecond)
        Logger.info("Agent modules compiled in #{t1 - t0}ms")
    end
  end

  defp do_boot_agent(%Agent{config: %{"mfa" => {agent_mod, :start_link, []}}} = agent) do
    do_boot_agent(%{agent | config: %{agent.config | "mfa" => {agent_mod, :start_link, [[]]}}})
  end

  defp do_boot_agent(%Agent{config: %{"mfa" => {agent_mod, :start_link, [args]}}} = agent) do
    Logger.debug("#{__MODULE__} attempting to boot #{agent.name}...")

    case ensure_agent_module_loaded(agent_mod, agent) do
      {:ok, ^agent_mod} ->
        Logger.debug("#{__MODULE__} successfully loaded #{agent_mod}.")

        # Merge stored status into args so the agent starts with correct state
        args_with_status = Keyword.merge(args, [status: agent.status])

        case AgentSupervisor.start_agent(agent_mod, args_with_status) do
          {:ok, pid} ->
            Logger.debug("#{__MODULE__} successfully booted #{agent_mod} (pid: #{inspect(pid)})")

          {:error, {:already_started, _}} ->
            Logger.warning("#{__MODULE__} tried to boot #{agent_mod} but it was already running.")

          {:error, reason} ->
            Logger.error("#{__MODULE__} failed to boot #{agent_mod}: #{inspect(reason)}")
        end

      {:error, reason} ->
        Logger.error("#{__MODULE__} unable to load #{agent_mod}: #{inspect(reason)}")
    end
  end

  # Load the agent module, compiling from file if necessary
  defp ensure_agent_module_loaded(agent_mod, agent_data) do
    case Code.ensure_loaded(agent_mod) do
      {:module, ^agent_mod} ->
        {:ok, agent_mod}

      {:error, :nofile} ->
        # Module not loaded, try to load from file
        memex_env = Memelex.Environment.get_environment()
        # Derive the tag from the agent's name. `%Agent{}` has no :tag field —
        # the old code did `agent_data.tag || fallback` which raises KeyError
        # on any struct (only worked by accident on raw maps). Matches the
        # normalisation used by precompile_agent_modules/2 above.
        tag = agent_data.name |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "_")
        # Resolve path supporting both new per-agent-directory layout and
        # legacy flat layout.
        file_path = Memelex.Utils.AgentUtils.find_agent_source_file(memex_env.memex_directory, tag)

        if File.exists?(file_path) do
          Logger.debug("#{__MODULE__} compiling agent from file: #{file_path}")
          case Code.compile_file(file_path) do
            [{^agent_mod, _bytecode} | _] ->
              {:ok, agent_mod}
            [] ->
              {:error, :compilation_failed}
            _ ->
              {:error, :module_mismatch}
          end
        else
          {:error, {:file_not_found, file_path}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def stop_agent(%Memelex.TidBit{
        data: %{config: %{"mfa" => {agent_mod, :start_link, _args}}}
      }) do
    case Process.whereis(agent_mod) do
      nil ->
        Logger.warning("Unable to stop agent #{agent_mod} because it's not running.")

      pid ->
        AgentSupervisor.stop_agent(pid)
    end
  end

  # def shutdown_agent(%Memelex.TidBit{
  #       data: %{config: %{"mfa" => {agent_mod, :start_link, _args}}}
  #     }) do
  #   case Process.whereis(agent_mod) do
  #     nil ->
  #       Logger.warning("Unable to shutdown agent #{agent_mod} because it's not running.")

  #     pid ->
  #       GenServer.call(pid, :shutdown)
  #   end
  # end
end
