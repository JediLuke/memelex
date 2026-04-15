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
  """
  def start_for_memex(memex_dir) when is_binary(memex_dir) do
    db_path = Path.join(memex_dir, "wiki.db")

    config = [
      database: db_path,
      pool_size: 5,
      journal_mode: :wal,
      busy_timeout: 5_000,
      log: false
    ]

    case __MODULE__.start_link(config) do
      {:ok, pid} ->
        run_migrations()
        {:ok, pid}

      {:error, {:already_started, _pid}} ->
        # Already running for a previous memex — stop and restart with new path
        :ok = shutdown()
        start_for_memex(memex_dir)

      {:error, reason} ->
        {:error, reason}
    end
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

  defp run_migrations do
    Ecto.Migrator.run(__MODULE__, migrations_path(), :up, all: true)
  end

  # Resolve the migrations directory from the loaded module's beam path.
  # `Application.app_dir(:memelex, ...)` is unreliable because path-deps
  # can have stale priv dirs in the parent project's _build. Going through
  # the beam location always points at the build that's actually loaded.
  defp migrations_path do
    candidates = [
      Application.app_dir(:memelex, "priv/repo/migrations"),
      beam_relative_path(),
      Path.expand("~/workbench/flx/memelex/priv/repo/migrations")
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
