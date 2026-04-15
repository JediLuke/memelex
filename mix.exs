defmodule Memelex.MixProject do
  use Mix.Project

  @release "0.0.1"

  def project do
    [
      app: :memelex,
      version: @release <> "-#{Mix.env()}-" <> git_commit_hash(),
      elixir: "~> 1.12",
      compilers: [:boundary] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :ecto, :ecto_sql, :ecto_sqlite3, :db_connection],
      mod: {Memelex.App, []}
    ]
  end

  defp aliases do
    [
      # test: "test --no-start" #(2)
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:jason, "~> 1.4"},
      {:elixir_uuid, "~> 1.2"},
      {:timex, "~> 3.7.5"},
      {:event_bus, "~> 1.7.0"},
      {:openai, "~> 0.5.2"},
      {:nx, "~> 0.9"},
      # SQLite-backed wiki storage (replacing tidbit-db.json)
      {:ecto_sql, "~> 3.12"},
      {:ecto_sqlite3, "~> 0.21"},
      # {:exla, "~> 0.9"},
      # {:bumblebee, "~> 0.4.2"},
      # {:bumblebee, github: "elixir-nx/bumblebee", branch: "main"},
      {:struct_access, "~> 1.1.2"},
      {:wormhole, "~> 2.0"},
      # LLM access - optional, for agents that need it
      {:quicksilver, path: "../../quicksilver", optional: true},
      # Compile-time boundary enforcement
      {:boundary, "~> 0.10", runtime: false}
    ]
  end

  def git_commit_hash() do
    {sha_hash, 0} = System.cmd("git", ["rev-parse", "--short", "HEAD"])
    sha_hash |> String.trim()
  end
end
