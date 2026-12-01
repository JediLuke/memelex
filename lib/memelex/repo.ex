defmodule Memelex.Repo do
  @moduledoc """
  Ecto repo backed by SQLite. Each memex has its own `wiki.db` file at the
  root of the memex directory. The Repo is started dynamically when a memex
  is loaded — see `Memelex.Repo.start_for_memex/1`.
  """

  use Ecto.Repo,
    otp_app: :memelex,
    adapter: Ecto.Adapters.SQLite3

  @doc """
  Start the Repo for a specific memex directory. Configures the database path
  to `<memex_dir>/wiki.db` and runs pending migrations.

  The migrations run on an unnamed instance of the Repo first, and the named
  `Memelex.Repo` starts only once they are done: a process that finds
  `Memelex.Repo` running can query the memex's tables (a host's UI used to
  read a fresh `wiki.db` between the start and the migrations and crash on
  `no such table: tidbits`).
  """
  def start_for_memex(memex_dir) when is_binary(memex_dir) do
    db_path = Path.join(memex_dir, "wiki.db")

    config = [
      database: db_path,
      pool_size: 5,
      journal_mode: :wal,
      busy_timeout: 5_000,
      # exqlite applies custom pragmas before `journal_mode` and before its
      # own `busy_timeout`, so a connection that opens while another one
      # holds the file waits for it instead of failing with "database is
      # locked".
      custom_pragmas: [busy_timeout: 5_000],
      log: false
    ]

    :ok = migrate(config)

    case __MODULE__.start_link(config) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:already_started, _pid}} ->
        # Already running for a previous memex — stop and restart with new path
        :ok = shutdown()
        start_for_memex(memex_dir)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Runs the pending migrations on an unnamed, one-connection instance of the
  # Repo and stops it, so nothing else can reach the file meanwhile.
  defp migrate(config) do
    {:ok, pid} = __MODULE__.start_link(Keyword.merge(config, name: nil, pool_size: 1))
    Ecto.Migrator.run(__MODULE__, migrations_path(), :up, all: true, dynamic_repo: pid)
    :ok = Supervisor.stop(pid)
  end

  @doc "Stop the Repo (used when switching memexes)."
  def shutdown do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid ->
        ref = Process.monitor(pid)
        Process.exit(pid, :normal)
        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> :ok
        after
          5_000 -> :ok
        end
    end
  end

  # Resolve the migrations directory from the loaded build: the app's priv
  # dir, or failing that the one beside the loaded module's beam
  # (`Application.app_dir(:memelex, ...)` is unreliable because path-deps
  # can have stale priv dirs in the parent project's _build). No path on
  # one particular machine is tried: if neither exists, the build is broken
  # and the raise says so.
  defp migrations_path do
    candidates = [
      Application.app_dir(:memelex, "priv/repo/migrations"),
      beam_relative_path()
    ]

    Enum.find(candidates, &File.exists?/1) ||
      raise "Could not find Memelex migrations directory. Tried: #{inspect(candidates)}"
  end

  defp beam_relative_path do
    case :code.which(__MODULE__) do
      :non_existing -> nil
      beam ->
        beam
        |> to_string()
        |> Path.dirname()  # .../ebin
        |> Path.join("../priv/repo/migrations")
        |> Path.expand()
    end
  end
end
