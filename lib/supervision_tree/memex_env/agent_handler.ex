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

  def handle_cast({:start_agent, %Agent{} = agent}, state) do
    do_boot_agent(agent)
    {:noreply, state}
  end

  def start_agent(%Memelex.TidBit{data: %Agent{} = agent}) do
    GenServer.cast(__MODULE__, {:start_agent, agent})
  end

  # TODO where do we actually get this?? Maybe from Memex itself??
  def boot_custom_agents?(), do: true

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
  defp boot_custom_agents(_memex_env) do
    if boot_custom_agents?() do
      Memelex.My.Agents.all()
      |> Enum.filter(fn %Memelex.TidBit{data: %Agent{status: status}} ->
        status == :active
      end)
      |> Enum.each(fn %Memelex.TidBit{data: %Agent{} = agent} ->
        Logger.info("Auto-booting active agent: #{agent.name}")
        do_boot_agent(agent)
      end)
    else
      Logger.warning("Not booting custom agents because `boot_custom_agents?()` returned false.")
    end

    :ok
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
        tag = agent_data.tag || agent_data.name |> String.downcase() |> String.replace(" ", "_")
        agents_dir = Path.join(memex_env.memex_directory, "agents")
        file_path = Path.join(agents_dir, "#{tag}.ex")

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
