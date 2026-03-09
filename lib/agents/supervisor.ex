defmodule Memelex.Agents.Supervisor do
  @moduledoc """
  DynamicSupervisor for agent processes.

  Agents are GenServers that implement the PPAA (Perceive-Plan-Act-Adapt) loop.
  This supervisor manages their lifecycle - starting, stopping, and listing them.

  Agents are stored as TidBits in the Memex but run as supervised processes here.
  """
  use DynamicSupervisor
  require Logger

  def start_link(init_arg) do
    DynamicSupervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  @doc """
  Start an agent under this supervisor.

  ## Arguments
  - `agent_module` - The module implementing the agent behaviour
  - `args` - Arguments to pass to the agent's start_link

  ## Returns
  - `{:ok, pid}` on success
  - `{:error, reason}` on failure
  """
  def start_agent(agent_module, args \\ []) do
    child_spec = %{
      id: agent_module,
      start: {agent_module, :start_link, [args]},
      restart: :transient
    }

    case DynamicSupervisor.start_child(__MODULE__, child_spec) do
      {:ok, pid} ->
        Logger.debug("Started agent #{inspect(agent_module)} with pid #{inspect(pid)}")
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        Logger.debug("Agent #{inspect(agent_module)} already running at #{inspect(pid)}")
        {:error, {:already_started, pid}}

      {:error, reason} = error ->
        Logger.error("Failed to start agent #{inspect(agent_module)}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Stop an agent by its pid.
  """
  def stop_agent(pid) when is_pid(pid) do
    DynamicSupervisor.terminate_child(__MODULE__, pid)
  end

  @doc """
  Stop an agent by its module name.
  """
  def stop_agent(agent_module) when is_atom(agent_module) do
    case Process.whereis(agent_module) do
      nil ->
        {:error, :not_running}

      pid ->
        stop_agent(pid)
    end
  end

  @doc """
  List all running agents.

  Returns a list of `{module, pid}` tuples for agents that register with their module name.
  """
  def list_agents do
    DynamicSupervisor.which_children(__MODULE__)
    |> Enum.map(fn {_, pid, _, _} ->
      # Try to get the registered name for this pid
      case Process.info(pid, :registered_name) do
        {:registered_name, name} when is_atom(name) ->
          {name, pid}

        _ ->
          {nil, pid}
      end
    end)
  end

  @doc """
  Check if an agent is running.
  """
  def running?(agent_module) when is_atom(agent_module) do
    Process.whereis(agent_module) != nil
  end
end
