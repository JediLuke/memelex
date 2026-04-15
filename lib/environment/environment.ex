defmodule Memelex.Environment do
  use GenServer
  require Logger

  @derive Jason.Encoder
  defstruct [
    # Owner's name or identifier
    :owner,
    # Name of the memex
    :name,
    # Date when the memex was created
    :created_at,
    # Any additional metadata or settings for the memex
    :metadata,
    # The Elixir module defined as the root of the custom elixir/memex env
    :my_modz,
    # The path to the directory where the memex' raw data is saved
    :memex_directory,
    # The path to the directory where the memex' backups are saved
    :backups_directory
  ]

  # # # A list or map of personal notes
  # # :notes,
  # # # A list or map of bookmarks or favorite links
  # # :bookmarks,
  # # # A list or map of personal documents
  # # :documents,
  # # # A list or map of personal contacts
  # # :contacts,
  # # # A list or map of tasks or to-dos
  # # :tasks,

  # def new(%{name: name, memex_directory: memex_directory}) do
  #   %__MODULE__{
  #     name: name,
  #     memex_directory: memex_directory,
  #     created_at: DateTime.utc_now()
  #   }
  # end

  # TODO do something more elegant here lol
  # this is necessary though because when we load dotfiles,
  # they come in a string maps like this... we should
  # make this more generic, to handle if the keys change,
  # but also we should do validation on the data coming in,
  # maybe we need a changeset for environments :crazy_talk:
  # def new(%{
  #       "backups_directory" => backups_directory,
  #       "created_at" => created_at,
  #       "memex_directory" => memex_directory,
  #       "metadata" => metadata,
  #       "my_modz" => my_modz,
  #       "name" => name,
  #       "owner" => owner
  #     }) do
  def new(params) do
    %__MODULE__{
      backups_directory: Map.get(params, "backups_directory") || Map.get(params, :backups_directory),
      created_at: Map.get(params, "created_at")  || Map.get(params, :backups_directory) || DateTime.utc_now(),
      memex_directory: Map.get(params, "memex_directory") || Map.get(params, :memex_directory),
      metadata: Map.get(params, "metadata") || Map.get(params, :metadata),
      my_modz: Map.get(params, "my_modz") || Map.get(params, :my_modz),
      name: Map.get(params, "name") || Map.get(params, :name),
      owner: Map.get(params, "owner" || Map.get(params, :owner))
    }
  end

  # NOTE: We enforce that all environments be started with an %Environment{} struct,
  # so that right from the top we can access the environment here
  def start_link(%__MODULE__{name: name, memex_directory: memex_dir} = args)
      when is_binary(name) and
             is_binary(memex_dir) do
    GenServer.start_link(__MODULE__, args,
      name: {:via, Registry, {Memelex.EnviroRegistry, {__MODULE__, name}}}
    )
  end

  # This loads the "default" or "system" environment - we may be able to boot
  # up other "environments", in order to get access to other Memexi, but
  # we will always want our own Memex to be the default one, so we just use
  # the Application config to set that
  def get_env, do: get_environment()

  def get_environment do
    Application.get_env(:memelex, :environment)
    # TODO this should pull the whole Environment struct from ETS

    # need to call the actual Memex Environment process, because what
    # if we called Memelex.load_env here instead of booting it - well,
    # it should still get loaded in, but... ??
    # case Application.get_env(:memelex, :environment) do
    #   nil ->
    #     # look for a dotfile and if found, load that into the config
    #     dotfile_map = Memelex.Utils.FileIO.readmap()

    #   env when is_map(env) ->
    #     env
    # end
  end

  # def get_memex_dir do
  #   GenServer.call(find_memex_pid!(get_environment()), :get_memex_dir)
  # end

  # def reload_modz do
  #   Memelex.Utils.EnviroTools.environment_details()
  #   |> reload_modz()
  # end

  # TODO automatically add a .gitignore into each memex directory so it's impossible to accidentally commit the memex - anything except the my_modz.ex file
  # note that although it can never be committed, we also make a my_secretz.ex file

  # if we want to interact with a loaded environment, not necessarily the system one, we can use this
  def call_env(env_name, msg) do
    registered_env = {:via, Registry, {Memelex.EnviroRegistry, {__MODULE__, env_name}}}
    GenServer.call(registered_env, msg)
  end

  def swap_env do
    raise "TODO implement this - safely shut down one env and boot up another / also could reload an environment"
  end

  def write_dotfile do
    case Memelex.Environment.get_environment() do
      nil ->
        raise "Cannot write dotfile because no environment is configured."

      %__MODULE__{} = env ->
        # dotfile_path = env.memex_directory <> "/.memelex"
        dotfile_path = Memelex.App.BootLoader.dotfile()
        Memelex.Utils.FileIO.writemap(dotfile_path, env)
    end
  end

  @impl GenServer
  def init(
        %__MODULE__{
          name: memex_environment_name,
          memex_directory: memex_dir
        } = memex_env
      )
      when is_binary(memex_environment_name) and
             is_binary(memex_dir) do
    # Logger.debug("#{__MODULE__} initializing...")

    # TODO here we should subscribe to the memex_environments channel,
    # then in the future, we can start multiple environments at the same time,
    # and we can also start them from the Flamelex app, and bubble up events
    # to Flamelex, so that it can start the environments from there

    # TODO here, we should broadcast that the new environment has booted
    # - then the radix state will be updated by whatever listener is listening to this
    # channel, this will get pushed down to the MenuBar, and the MenuBar can respond to new environments
    # being loaded!

    # we can easily write a function for something like "list all the active environments"
    # then because we just broadcast a msg like 'msg xyz to sign off' and the supervisor
    # (or other middle-management) should keep  tabs on the active environments & expect regular heartbeats

    {:ok, memex_env, {:continue, :load_memex_from_disk}}
  end

  # def init(
  #       %{
  #         memex_directory: _memex_dir
  #       } = memex_env
  #     )
  #     when is_binary(memex_environment_name) do
  #   Logger.debug("#{__MODULE__} initializing...")

  #   # TODO here we should subscribe to the memex_environments channel,
  #   # then in the future, we can start multiple environments at the same time,
  #   # and we can also start them from the Flamelex app, and bubble up events
  #   # to Flamelex, so that it can start the environments from there

  #   # we can easily write a function for something like "list all the active environments"
  #   # then because we just broadcast a msg like 'msg xyz to sign off' and the supervisor
  #   # (or other middle-management) should keep  tabs on the active environments & expect regular heartbeats

  #   {:ok, memex_env, {:continue, :load_memex_from_disk}}
  # end

  @impl GenServer
  def handle_continue(:load_memex_from_disk, memex_env) do
    # TODO make this more robust by using a case, or by running this in an async task?
    :ok = load_memex_from_disk(memex_env)
    {:noreply, memex_env}
  end

  @impl GenServer
  def handle_call(:who_am_i?, _from, memex_env) do
    {:reply, {:ok, memex_env.name}, memex_env}
  end

  def handle_call(:get_environment_details, _from, memex_env) do
    {:reply, {:ok, memex_env}, memex_env}
  end

  def handle_call(:get_memex_dir, _from, memex_env) do
    {:reply, {:ok, memex_env.memex_directory}, memex_env}
  end

  # @impl GenServer
  # def handle_cast(:reload_modz, %{modz_module: mod} = memex_env) do
  #    IEx.Helpers.r mod
  #    {:noreply, memex_env}
  # end

  @impl GenServer
  def handle_cast(:reload_modz, %{name: _memex_name} = memex_env) do
    # TODO reload all custom agents here aswell

    modz_file = my_modz_filepath(memex_env)

    if File.exists?(modz_file) do
      Logger.info("loading my_modz file... #{inspect(modz_file)}")
      task = reload_modz_file(memex_env, modz_file)
      {:noreply, memex_env |> Map.merge(%{async_task_ref: task.ref})}
    else
      Logger.warning("No Customizations found for this environment...")
      {:noreply, memex_env}
    end
  end

  # The task completed successfully - note all the same-name variable matching in this header
  @impl GenServer
  def handle_info(
        {ref, {:reloaded_modz_file, [env_modz_module | _rest]}},
        %{name: _env_name, async_task_ref: ref} = state
      ) do
    Logger.info("Successfully reloaded my_modz!")

    # We don't care about the soon-incoming DOWN message now, so let's demonitor and flush it
    Process.demonitor(ref, [:flush])

    # TODO ensure that env_name as a string, is same as env_modz_module, and probably save env_modz_module here...
    new_state =
      %{state | async_task_ref: nil}
      |> Map.put(:env_modz_module, env_modz_module)

    Memelex.Fluxus.event({:reloaded_my_modz, new_state})

    {:noreply, new_state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{async_task_ref: ref} = state) do
    Logger.error("An asyncronous task failed!")
    {:noreply, %{state | async_task_ref: nil}}
  end

  def start_jediluke do
    env = %__MODULE__{
      owner: "JediLuke",
      name: "JediLuke",
      created_at: DateTime.utc_now(),
      metadata: %{},
      my_modz: JediLuke,
      memex_directory: "/home/luke/memex/JediLuke",
      backups_directory: nil
    }

    # :ok = build_environment(%{memex_directory: memex_dir})
    Memelex.App.EnvironmentSupervisor.start_env(env)
  end

  # this is a default placeholder
  def load_memex(memex_env), do: load_memex_dir(memex_env)

  def load_memex_dir(memex_dir) when is_bitstring(memex_dir) do
    # check dir exists

    raise "not loading #{memex_dir} lol !"
    # lookj fot dotfile

    # load dotfile, construct new Environment struct from it (botch this to be hard-copded to JediLuke for now)

    # :owner,
    # # Name of the memex
    # :name,
    # # Date when the memex was created
    # :created_at,
    # # Any additional metadata or settings for the memex
    # :metadata,
    # # The Elixir module defined as the root of the custom elixir/memex env
    # :my_modz,
    # # The path to the directory where the memex' raw data is saved
    # :memex_directory,
    # # The path to the directory where the memex' backups are saved
    # :backups_directory

    # env = %__MODULE__{
    #   owner: "JediLuke",
    #   name: "JediLuke",
    #   created_at: DateTime.utc_now(),
    #   metadata: %{},
    #   my_modz: JediLuke,
    #   memex_directory: "/home/luke/memex/JediLuke",
    #   backups_directory: nil
    # }

    # # :ok = build_environment(%{memex_directory: memex_dir})
    # Memelex.App.EnvironmentSupervisor.start_env(env)
  end

  def load_memex_from_disk(memex_env) do
    # Memelex.App.EnvironmentSupervisor

    # TODO check for dotfile??

    with :ok <- build_environment(memex_env),
         # TODO here, we should do better, start this under a proper supervisor!
         #  {:ok, _wiki_pid} <- Memelex.WikiServer.start_link(memex_env),
         :environment_loading_complete <- load_environment_into_memory(memex_env),
         # Memelex.Env.PasswordManager.start_link(memex_env)
         # TODO check for backups directory, look in memex for backups records
         #  :ok <- GenServer.cast(self(), :check_backups),
         :ok <- GenServer.cast(self(), :reload_modz) do
      :ok
    end
  end

  def build_environment(%{memex_directory: dir}) do
    # create directories if they don't exist
    :ok = File.mkdir_p(dir <> "/agents")
    :ok = File.mkdir_p(dir <> "/plugins")
    :ok = File.mkdir_p(dir <> "/images")
    :ok = File.mkdir_p(dir <> "/docs")
    :ok = File.mkdir_p(dir <> "/textfiles")
    :ok
  end

  def load_environment_into_memory(memex_env) do
    # first we load & compile all the plugins, so that they can be used by the wiki server
    # if we don't have e.g. a custom struct loaded, we won't be able to decode the memex
    compile_and_load_files_in_sub_dir(memex_env, "/plugins")
    compile_and_load_files_in_sub_dir(memex_env, "/agents")

    # Start the SQLite Repo — opens wiki.db, runs any pending migrations.
    {:ok, _pid} = Memelex.Repo.start_for_memex(memex_env.memex_directory)

    # Fire :wiki_loaded with a count from the tidbits table so downstream
    # systems (Claude pool profile loader, etc.) get their signal.
    count = Memelex.Repo.aggregate(Memelex.Schemas.Tidbit, :count)
    Logger.info("#{count} TidBits loaded from wiki.db")
    Memelex.Fluxus.event({:wiki_loaded, count})

    # WikiServer is now a thin shim that delegates to the Repo — it exists
    # only so legacy callers that `GenServer.call(WikiServer, ...)` keep working.
    # TODO migrate those callers to Memelex.My.Wiki and remove this.
    {:ok, _wiki_pid} = Memelex.WikiServer.start_link(memex_env)
    {:ok, _wiki_pid} = Memelex.AgentHandler.start_link(memex_env)

    :environment_loading_complete
  end

  def compile_and_load_files_in_sub_dir(%{memex_directory: memex_dir}, sub_dir) do
    files = (memex_dir <> sub_dir) |> get_elixir_files()

    case files do
      [] -> :ok
      _ ->
        t0 = System.monotonic_time(:millisecond)
        Logger.info("Compiling #{length(files)} files from #{sub_dir} in parallel...")

        # ParallelCompiler.compile/2 compiles files concurrently across all
        # BEAM schedulers. Replaces the old Enum.each + Code.compile_file loop
        # which was serializing compilation of dozens of agent files on boot.
        case Kernel.ParallelCompiler.compile(files) do
          {:ok, _modules, _warnings} ->
            t1 = System.monotonic_time(:millisecond)
            Logger.info("Compiled #{length(files)} files from #{sub_dir} in #{t1 - t0}ms")
            :ok

          {:error, errors, _warnings} ->
            Enum.each(errors, fn {file, _, _} = err ->
              Logger.error("Failed to compile file: #{file}, #{inspect(err)}")
            end)
            :ok
        end
    end
  end

  defp get_elixir_files(dir) do
    File.ls!(dir)
    |> Enum.filter(&String.ends_with?(&1, ".ex"))
    |> Enum.map(&Path.join(dir, &1))
  end

  # defp compile_and_load_file(file_path) do
  #   case File.read(file_path) do
  #     {:ok, source_code} ->
  #       case Code.compile_string(source_code, file_path) do
  #         {module, _bytecode} ->
  #           Logger.info("Successfully loaded: #{module}...")
  #           # If you want to load the compiled module, use Code.load_binary
  #           # However, compiling with compile_string automatically loads the module, so it's not necessary in most cases
  #           :ok

  #         error ->
  #           Logger.error("Error compiling: #{file_path}, #{inspect(error)}")
  #           {:error, error}
  #       end

  #     error ->
  #       Logger.error("Could not open file: #{file_path}, #{inspect(error)}")
  #       {:error, error}
  #   end
  # end

  defp compile_and_load_file(file_path) do
    # TODO might even need try/catch here...
    case Code.compile_file(file_path) do
      [{module, _bytecode}] ->
        Logger.debug("Successfully loaded: #{module}...")
        :ok

        # {:error, error_tuples} ->
        #   Enum.each(error_tuples, fn {_, error_msg} ->
        #     Logger.error("Error compiling: #{file_path}, #{error_msg}")
        #   end)

        #   {:error, error_tuples}

        # :error ->
        #   Logger.error("Unknown error compiling: #{file_path}")
        #   {:error, :unknown}
    end
  end

  # def new_modz_file(env_name) do
  #   new_my_modz = Memelex.Utils.GenerateMyModz.new(%{name: env_name})
  #   Memelex.Utils.FileIO.write(my_modz_file(), new_my_modz)
  # end

  # def state do
  #   Memelex.Utils.EnviroTools.environment_details().name
  #   |> Memelex.Utils.EnviroTools.environment_details()

  #   # find_memex_pid!()
  #   # |> GenServer.call(:get_state)
  # end

  # def load_system_agents do
  #   Memelex.Utils.EnviroTools.environment_details()
  #   |> load_system_agents()
  # end

  def reload_modz do
    Memelex.Utils.EnviroTools.environment_details()
    |> reload_modz()
  end

  def reload_modz(%{name: memex_name}) do
    find_memex_pid!(memex_name) |> GenServer.cast(:reload_modz)
  end

  def find_memex_pid(memex_name) when is_binary(memex_name) do
    case Registry.lookup(Memelex.EnviroRegistry, memex_name) do
      [{pid, _value}] when is_pid(pid) ->
        {:ok, pid}

      [] ->
        {:error, "could not find a #{__MODULE__} process with registered name: #{memex_name}"}
    end
  end

  def find_memex_pid!(memex_name) when is_binary(memex_name) do
    case find_memex_pid(memex_name) do
      {:ok, pid} when is_pid(pid) ->
        pid

      {:error, reason} ->
        raise reason
    end
  end

  def my_modz_filepath(%{memex_directory: dir}) when is_binary(dir) do
    dir <> "/my_modz.ex"
  end

  # TODO watch my_modz and if it gets saved, automatically reload it
  # - make it configurable though, and add a way of doing it manually

  def my_modz_filepath(_memex_env) do
    nil
  end

  # def handle_cast(:on_boot, memex_env) do
  #    # #TODO check if this function is exported, and only run it if it is
  #    # case Memelex.My.Modz.on_boot(memex_env) do #NOTE: This module is/must be defined in the `my_customizations.ex` file, which is what we're reloading
  #    #    :ok ->
  #    #          #TODO if I had a behaviour/macro, which automatically added
  #    #          # some callbacks to fetch a custom module name, we could do that...
  #    #          # but honestly I think this is probably easier. Though it may
  #    #          # stop us from loading multiple Memex environments simultaneously,
  #    #          # though that doesn't sound desirable anyway
  #    #          memex_env |> Map.merge(%{modz_module: Memelex.My.Modz})
  #    #    error ->
  #    #          Logger.error "Failed to load Customizations, `on_boot` returned: #{inspect error}"
  #    #          memex_env
  #    # end
  #    {:noreply, memex_env}
  # end

  def reload_modz_file(_memex_env, modz_file) when is_binary(modz_file) do
    # reload the modz_file in a Task, so that it doesn't bring down this part of the Sup tree...
    Task.Supervisor.async_nolink(
      Memelex.Environment.TaskSupervisor,
      fn ->
        do_reload_modz_file(modz_file)
      end
    )

    # Wormhole.capture(
    #   fn ->
    #     do_reload_modz_file(modz_file)
    #   end,
    #   crush_report: true
    # )
  end

  def do_reload_modz_file(modz_file) do
    # TODO eventually we want to be able to start multiple environments at the same time... so we will need to know *which* environment to reload the mods for
    Logger.info("Loading customizations from #{modz_file}...")

    # if not Code.ensure_loaded?(memex_name) do
    #    Logger.info ""
    #    [^memex_name] = IEx.Helpers.c modz_file
    #  else
    #    IO.puts "MyModule is not loaded"
    #  end

    # TODO check if it exists - if it does, just recompile, else, load
    modz = IEx.Helpers.c(modz_file)

    # {:reloaded, [^modz_module]} = IEx.Helpers.r(modz_module)

    # TODO custom menu
    # custom_menu = Memelex.Environment.Customizations.custom_menu() #NOTE: This module is/must be defined in the `my_customizations.ex` file, which is what we're reloading
    # TODO reloading this should also update all custom menus, maybe we need to broadcast it out, like a :custom_reloadz topic or something
    # TODO try to load & compile this file, handle failure if it doesn't compile...
    # TODO import all these functions automatically

    {:reloaded_modz_file, modz}
  end
end
