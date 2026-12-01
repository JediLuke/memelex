defmodule Memelex.Utils.AgentUtils do
  # alias Memelex.Lib.Structs.MemexConcepts.MemexEnv
  alias Memelex.Lib.Structs.MemexConcepts.V01.Agent

  require Logger

  def write_agent_module_file(
        %Memelex.Environment{} = memex_env,
        %Memelex.TidBit{
          uuid: _t_uuid,
          data:
            %Agent{
              config: %{
                # "type" => "gen_server",
                "mfa" => {_agent_module, :start_link, [[]]}
              }
            } = agent
        } = agent_t
      ) do
    full_file_path = Path.join(memex_env.memex_directory, agent_filepath(agent))

    if File.exists?(full_file_path) do
      raise "The agent file already exists: #{full_file_path}"
    else
      # Ensure the per-agent directory exists. New layout puts each agent in
      # its own subdirectory (agents/<name>/<name>.ex) — directory may not
      # exist yet for first-time agent creation.
      File.mkdir_p!(Path.dirname(full_file_path))

      {:ok, agent_code} = agent_codegen(agent_t)
      :ok = File.write!(full_file_path, agent_code)
      {:ok, full_file_path}
    end
  end

  def delete_agent_file(memex_env, %Agent{} = agent) do
    path = full_agent_filepath(memex_env, agent)
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok  # already gone
      {:error, reason} -> {:error, reason}
    end
  end

  def full_agent_filepath(%Memelex.Environment{memex_directory: dir}, agent) do
    Path.join(dir, agent_filepath(agent))
  end

  # Canonical relative path for NEW agent files: each agent gets its own
  # directory under `agents/`, with the .ex file inside it. Future-friendly:
  # the directory becomes the home for prompt files, plan files, etc.
  #
  #   agents/hypatia_beta/hypatia_beta.ex
  def agent_filepath(%Agent{name: name}) do
    snake = to_snake_case(name)
    "agents/#{snake}/#{snake}.ex"
  end

  @doc """
  Resolve an agent's source file by tag. Checks the per-agent-directory layout
  first; falls back to the flat layout for legacy agents that haven't been
  migrated. Returns the absolute path of the file that exists, or the
  preferred (new-layout) path if neither exists.
  """
  def find_agent_source_file(memex_dir, tag) when is_binary(tag) do
    nested = Path.join([memex_dir, "agents", tag, "#{tag}.ex"])
    flat = Path.join([memex_dir, "agents", "#{tag}.ex"])

    cond do
      File.exists?(nested) -> nested
      File.exists?(flat) -> flat
      true -> nested  # preferred path, even if missing
    end
  end

  # def add_to_memex(%MemexConcepts.V01.Agent{} = agent) do
  #   Memelex.My.Wiki.new(%{
  #     title: "Agent: #{agent.name}",
  #     data: agent,
  #     tags: ["my_agents"],
  #     type: {:struct, MemexConcepts.V01.Agent}
  #   })
  # end

  # def add_to_memex(args) do
  #   args
  #   |> MemexConcepts.V01.Agent.new()
  #   |> add_to_memex()
  # end

  def start_agent(%Memelex.TidBit{data: agent}) do
    start_agent(agent)
  end

  def start_agent(_memex_env, %Agent{
        config: %{
          # note we don't accept any params for an agent (yet!?>)
          "type" => "gen_server",
          "mfa" => {agent_mod, :start_link, [[]]}
        }
      }) do
    # this should all be already loaded when we booted the memex...

    # agent_elixir_file =
    #   memex_env.memex_directory
    #   |> Path.join(file_path)

    # # TODO check if compiles in a safer way here
    # [^agent_mod] = IEx.Helpers.c(agent_elixir_file)
    # {:module, _mod} = Code.ensure_loaded(agent_mod)

    GenServer.start_link(agent_mod, %{})
  end

  def start_agent(_memex_env, agent) do
    Logger.warning("Unable to start agent: #{inspect(agent)}")
    :error
  end

  # what do I want the first agent to do?? Improve the memex...
  # def new_agent(%{name: name}) do

  # end

  def save_agent(%Memelex.Environment{} = memex_env, :yes_man) do
    save_agent(memex_env, %{
      name: "YesMan",
      module: Memelex.My.Agents.YesMan,
      file_path: "agents/yes_man.ex"
    })
  end

  def save_agent(%Memelex.Environment{} = memex_env, :moneypenny) do
    save_agent(memex_env, %{
      name: "MoneyPenny",
      module: Memelex.My.Agents.MoneyPenny,
      file_path: "agents/moneypenny.ex"
    })
  end

  # def save_agent(%MemexEnv{} = memex_env, %{
  #       name: agent_name,
  #       module: agent_module,
  #       file_path: agent_code_file_path
  #     }) do
  #   save_new_agent_file_into_the_memex(
  #     memex_env,
  #     agent_module,
  #     agent_code_file_path
  #   )

  #   agent = %Agent{
  #     name: agent_name,
  #     config: %{
  #       "type" => "gen_server",
  #       "file_path" => agent_code_file_path,
  #       "mfa" => {agent_module, :start_link, [[]]}
  #     }
  #   }

  #   add_to_memex(agent)
  # end

  # def save_new_agent_file_into_the_memex(
  #       %MemexEnv{} = memex_env,
  #       agent_module,
  #       agent_filepath
  #     ) do
  #   # generate the code for the agent
  #   {:ok, agent_code} = gen_server_agent_creator(agent_module)

  #   # save the new agent file inside the memex
  #   file_path = Path.join(memex_env.memex_directory, agent_filepath)
  #   File.write!(file_path, agent_code)

  #   compile_and_load_file

  #   %{file_path: file_path}
  # end

  # def save_agent(%MemexConcepts.MemexEnv{} = memex_env, :money_penny) do
  #   # 1) Copy the template agent into the memex`

  #   # generate the code for the agent
  #   {:ok, agent_code} = gen_server_agent_creator(Memelex.My.Agents.MoneyPenny)

  #   # save the new agent file inside the memex
  #   file_path = Path.join(memex_env.memex_directory, "agents/money_penny.ex")
  #   File.write!(file_path, agent_code)

  #   # 2) Create an %Agent{} struct & add to memex
  #   agent = %MemexConcepts.V01.Agent{
  #     name: "MoneyPenny",
  #     config: %{
  #       "type" => "gen_server",
  #       "filepath" => file_path,
  #       "mfa" => {Memelex.My.Agents.MoneyPenny, :start_link, [[]]}
  #     }
  #   }

  #   add_to_memex(agent)
  # end

  def agent_codegen(%Memelex.TidBit{
        uuid: agent_t_uuid,
        data: %Agent{
          name: agent_name,
          config: %{
            "mfa" => {agent_module, :start_link, [[]]}
          }
        }
      }) do
    tag = to_snake_case(agent_name)

    code = """
    defmodule #{agent_module} do
      @agent_active? false
      use Memelex.Agents.Behaviour
      require Logger

      def uuid, do: "#{agent_t_uuid}"
      def tag, do: "#{tag}"

      def llm_backend_for_phase(_phase), do: default_llm_backend()

      def worker_profile_for_phase(:perceive), do: "reviewer"
      def worker_profile_for_phase(:plan), do: "planner"
      def worker_profile_for_phase(:act), do: "knowledge_worker"
      def worker_profile_for_phase(:adapt), do: "analyst"

      def step_phases, do: [:perceive, :plan, :act, :adapt]

      def step_log_dir do
        Path.join([Memelex.Utils.EnviroTools.home_dir(), "memex", "JediLuke", "agents", "logs", "#{tag}"])
      end

      # ── Phase Step Descriptions ──

      def describe_phase(:perceive) do
        [
          %{id: :gather_context, label: "Gather context"},
          %{id: :summarize, label: "Summarize observations"}
        ]
      end

      def describe_phase(:plan) do
        [
          %{id: :identify_actions, label: "Identify actions"},
          %{id: :prioritize, label: "Prioritize"}
        ]
      end

      def describe_phase(:act) do
        [
          %{id: :execute, label: "Execute plan"},
          %{id: :record, label: "Record results"}
        ]
      end

      def describe_phase(:adapt) do
        [
          %{id: :review, label: "Review results"},
          %{id: :refine, label: "Refine approach"}
        ]
      end

      # ── Per-Step Execution: PERCEIVE ──

      def execute_step(:gather_context, :perceive, _context, tidbit) do
        notes = case tidbit do
          %Memelex.TidBit{data: %{notes: n}} when is_list(n) -> n
          _ -> []
        end
        {:ok, %{existing_notes: length(notes)},
         [%{type: :info, file: "—", details: "\#{length(notes)} existing notes"}]}
      end

      def execute_step(:summarize, :perceive, context, _tidbit) do
        {:ok, %{notes: context.gather_context.existing_notes},
         [%{type: :info, file: "—", details: "Context gathered"}]}
      end

      # ── Per-Step Execution: PLAN ──

      def execute_step(:identify_actions, :plan, _context, tidbit) do
        percepts = case tidbit do
          %Memelex.TidBit{data: %{percepts: p}} when is_list(p) -> p
          _ -> []
        end

        messages = [
          %{role: "system", content: "You are #{agent_name}. Based on current observations, identify 3 actions to take. Return each on its own line."},
          %{role: "user", content: "Observations:\\n\#{inspect(percepts, pretty: true, limit: :infinity)}"}
        ]

        case call_llm(messages, :plan) do
          {:ok, response} ->
            actions = response |> String.split("\\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
            {:ok, %{actions: actions},
             [%{type: :info, file: "—", details: "\#{length(actions)} actions identified"}]}
          {:error, reason} ->
            {:error, "Planning failed: \#{inspect(reason)}"}
        end
      end

      def execute_step(:prioritize, :plan, context, _tidbit) do
        actions = context.identify_actions.actions
        {:ok, %{priority: Enum.take(actions, 3)},
         Enum.map(Enum.take(actions, 3), fn a -> %{type: :info, file: "—", details: a} end)}
      end

      # ── Per-Step Execution: ACT ──

      def execute_step(:execute, :act, _context, tidbit) do
        plans = case tidbit do
          %Memelex.TidBit{data: %{plans: p}} when is_list(p) and p != [] -> p
          _ -> ["Default action"]
        end

        messages = [
          %{role: "system", content: "You are #{agent_name}. Execute the following plan. Be concise."},
          %{role: "user", content: "Plan:\\n\#{Enum.map_join(plans, "\\n", &"- \#{&1}")}"}
        ]

        case call_llm(messages, :act) do
          {:ok, response} ->
            {:ok, %{response: response},
             [%{type: :info, file: "—", details: "Executed: \#{byte_size(response)} bytes"}]}
          {:error, reason} ->
            {:error, "Execution failed: \#{inspect(reason)}"}
        end
      end

      def execute_step(:record, :act, context, _tidbit) do
        {:ok, %{recorded: true},
         [%{type: :info, file: "—", details: "Results recorded"}]}
      end

      # ── Per-Step Execution: ADAPT ──

      def execute_step(:review, :adapt, _context, tidbit) do
        results = case tidbit do
          %Memelex.TidBit{data: %{results: r}} when is_list(r) -> r
          _ -> []
        end
        {:ok, %{count: length(results)},
         [%{type: :info, file: "—", details: "\#{length(results)} results to review"}]}
      end

      def execute_step(:refine, :adapt, context, _tidbit) do
        {:ok, %{reviewed: context.review.count},
         [%{type: :info, file: "—", details: "Cycle complete"}]}
      end

      # ── Phase Finalizers ──

      def perceive(_state) do
        ctx = step_context()
        if map_size(ctx) > 0 and Map.has_key?(ctx, :summarize) do
          {:ok, ["Notes: \#{ctx.summarize.notes}"], "Perceive complete."}
        else
          {:ok, ["Atomic perceive"], "Atomic perceive."}
        end
      end

      def plan(_state) do
        ctx = step_context()
        if map_size(ctx) > 0 and Map.has_key?(ctx, :prioritize) do
          {:ok, ctx.prioritize.priority, "Plan complete."}
        else
          {:ok, ["No plan"], "Atomic plan."}
        end
      end

      def act(_state) do
        ctx = step_context()
        if map_size(ctx) > 0 and Map.has_key?(ctx, :record) do
          {:ok, ["Action complete"], "Act complete."}
        else
          {:ok, ["No action"], "Atomic act."}
        end
      end

      def adapt(_state) do
        ctx = step_context()
        if map_size(ctx) > 0 and Map.has_key?(ctx, :refine) do
          {:ok, ["Reviewed \#{ctx.refine.reviewed} items"], "Adapt complete."}
        else
          {:ok, ["No evaluation"], "Atomic adapt."}
        end
      end

      # ── Helpers ──

      defp call_llm(messages, phase \\\\ :plan) do
        llm_complete(messages, phase,
          timeout: 120_000,
          stream_callback: stream_callback()
        )
      end
    end
    """

    {:ok, code}
  end

  def gen_server_agent_creator(module_name) do
    code = gen_server_agent_creator(:on_loop, module_name)
    {:ok, code}
  end

  def gen_server_agent_creator(:inert, module_name) do
    """
    defmodule #{module_name} do
      use GenServer

      def start_link(_args) do
        GenServer.start_link(__MODULE__, %{})
      end

      def init(state) do
        {:ok, state}
      end
    end
    """
  end

  def gen_server_agent_creator(:on_loop, module_name) do
    """
    defmodule #{module_name} do
      use GenServer
      require Logger

      # Client API

      def start_link(_opts) do
        GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
      end

      # GenServer callbacks

      def init(_state) do
        schedule_work(thirty_seconds())
        {:ok, %{}}
      end

      def handle_call(:shutdown, _from, state) do
        # Perform cleanup operations or any other logic you need before shutting down
        # ...

        # Then, stop the GenServer
        {:stop, :normal, state}
      end


      def handle_info(:work, state) do
        Logger.info("#{module_name} ready.")
        schedule_work(thirty_seconds())
        {:noreply, state}
      end

      # Helper function to schedule work
      defp schedule_work(interval) do
        Process.send_after(self(), :work, interval)
      end

      defp thirty_seconds(), do: :timer.seconds(30)
    end
    """
  end

  # # fire the action to trigger changing us to the agents screen
  # def show_agents do
  #   raise "need to throw event here"
  #   # Flamelex.Fluxus.action({Flamelex.Fluxus.RadixReducer, :show_agents})
  # end

  defp to_snake_case(string) do
    string
    |> String.split(~r/[^a-zA-Z0-9]+/)
    |> Enum.map(&String.downcase/1)
    |> Enum.join("_")
  end
end
