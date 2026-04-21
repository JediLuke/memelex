import Config

config :memelex,
  active?: true,
  environment: %{
    name: "TestMemex",
    memex_directory: "/tmp/memex_test"
  }
