defmodule Memelex.EnvironmentNoOwnerMemexTest do
  @moduledoc """
  memelex names no one's memex directory in code (Merlinex M-335 item 1,
  Q-027): a memex is opened from a directory the caller chooses (Merlinex's
  Open Memex, `load_memex/1`), never from a path written into the library.
  `Environment.start_jediluke/0` started the owner's real memex from a
  hard-coded directory, so any caller (a test, a script) could reach it; it
  is gone. Nothing here starts an environment or reads a file.
  """
  use ExUnit.Case, async: true

  test "Environment has no start function for a hard-coded memex" do
    assert Code.ensure_loaded?(Memelex.Environment)
    refute function_exported?(Memelex.Environment, :start_jediluke, 0)
  end
end
