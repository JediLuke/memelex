defmodule Memelex do
  use Boundary,
    exports: [
      My.Wiki, My.Agents, My.Collections, My.Journal, My.Settings, My.Projects, My.Books, My.Chat,
      Environment, TidBit,
      Utils.ToolBag,
      Agents.Supervisor,
      Lib.Structs.MemexConcepts.V01.Agent,
      Lib.Structs.MemexConcepts.V01.Book,
      Lib.Structs.MemexConcepts.V01.BookChapter,
      Lib.Structs.MemexConcepts.V02.Project,
      Lib.Structs.MemexConcepts.V03.Agent
    ],
    check: [out: false]

  @moduledoc """
  A personal Memex, written in Elixir, inspired by TiddlyWiki.

  Designed to integrate with Flamelex.

  ```
  A memex is a device in which an individual stores all one's books,
  records, and communications, and which is mechanized so that it
  may be consulted with exceeding speed and flexibility. It is
  an enlarged intimate supplement to one's memory.

    —  Dr Vannevar Bush, article: 'As we may think', 1945
  ```
  """

  defdelegate environment_details, to: Memelex.Utils.EnviroTools

  defdelegate initialize_new_environment, to: Memelex.Utils.EnviroTools, as: :start_new_memex

  defdelegate load_env(env), to: Memelex.Utils.EnviroTools

  defdelegate deactivate, to: Memelex.Utils.EnviroTools

  defdelegate new(args), to: Memelex.My.Wiki

  defdelegate edit(args), to: Memelex.My.Wiki, as: :open

  defdelegate find!(query), to: Memelex.My.Wiki, as: :find_one!

  defdelegate start_new_memex, to: Memelex.Utils.EnviroTools

  # defdelegate search(search_term), to: Memelex.My.Wiki
  # defdelegate search(search_term, opts), to: Memelex.My.Wiki

  defdelegate random, to: Memelex.My.Wiki

  defdelegate reload_modz, to: Memelex.Environment

  defdelegate who_am_i, to: Memelex.Utils.EnviroTools

  @doc "Public facade: construct a new Environment struct from params map."
  def new_environment(params), do: Memelex.Environment.new(params)

  @doc "Public facade: get the currently loaded memex environment."
  def current_environment(), do: Memelex.Environment.get_environment()

  @doc "Check if memelex is active (environment loaded)."
  def active? do
    Application.get_env(:memelex, :active?, false) or
      Memelex.Environment.get_environment() != nil
  end

  @doc """
  Should loading an environment bring the memex's agents up with it?

  True by default: a memex is an agent host, and a host that runs agents wants
  them running as soon as the environment is loaded.

  An embedder that only reads TidBits — a TODO client, a CLI query, a test —
  sets `config :memelex, boot_agents?: false` and skips two costs it gets
  nothing for: compiling every `.ex` under `<memex>/agents` at load time (the
  single most expensive thing in a boot — 31 files took 25.8 seconds on the
  JediLuke memex, against 4ms to open wiki.db and count 1986 TidBits), and
  starting a process for every active agent a second later.

  Turning it off does not remove the capability. `Memelex.AgentHandler` still
  starts, and `Memelex.My.Agents.boot/1` still works on demand — it compiles
  the one agent's source itself. What is skipped is doing all of it eagerly,
  for every agent, on every load.
  """
  def boot_agents? do
    Application.get_env(:memelex, :boot_agents?, true)
  end

  @doc "Public facade: check if a TidBit wraps an Agent struct."
  defdelegate is_agent?(tidbit), to: Memelex.My.Agents, as: :agent_tidbit?

  def backup do
    Memelex.Utils.Backups.perform_backup_procedure()
  end

  def recent(x \\ 10) do
    Memelex.My.Wiki.all()
    |> Enum.sort(&(&1.created > &2.created))
    |> Enum.take(x)
  end

  # def voice_memo do
  #   # arecord -D plughw:1,0 -d 30 -f cd -t wav recording.wav
  # end
end
