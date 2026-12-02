defmodule Memelex.Utils.EnviroToolsHomeDirTest do
  @moduledoc """
  `EnviroTools.home_dir/0` is the one home memelex builds its default paths
  under (Merlinex M-19): `config :memelex, home_dir:` when set, else the
  user's home; any other value is a configuration bug and crashes.

  The first case changes the application env to a made-up path, so the
  module runs alone (async: false) and puts the value it found back after
  each case; the others pass the setting to `home_dir/1` and change nothing.
  Nothing here reads or writes a file: `home_dir` only returns a path.
  """
  use ExUnit.Case, async: false

  alias Memelex.Utils.EnviroTools

  setup do
    found = Application.fetch_env(:memelex, :home_dir)

    on_exit(fn ->
      case found do
        {:ok, dir} -> Application.put_env(:memelex, :home_dir, dir)
        :error -> Application.delete_env(:memelex, :home_dir)
      end
    end)

    :ok
  end

  test "a configured home_dir is the home" do
    Application.put_env(:memelex, :home_dir, "/home/nobody/memelex_home")
    assert EnviroTools.home_dir() == "/home/nobody/memelex_home"
  end

  # The other two cases go through home_dir/1, so the node is never left
  # without a home_dir (a caller in that window would get the user's real
  # home) and never holds a value that crashes home_dir/0.
  test "with no home_dir configured, the home is the user's home" do
    assert EnviroTools.home_dir(:error) == System.user_home!()
  end

  test "a home_dir that is not a path string crashes" do
    assert_raise FunctionClauseError, fn -> EnviroTools.home_dir({:ok, :not_a_path}) end
  end
end
