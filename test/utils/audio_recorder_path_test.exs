defmodule Memelex.Utils.AudioRecorderPathTest do
  @moduledoc """
  A voice memo is recorded into the loaded memex's own `voice_memos`
  directory (Merlinex M-335): the recorder names no memex directory in code.

  Only the pure path function is exercised: nothing here starts the
  recorder, reads or writes a file, or changes the application env.
  """
  use ExUnit.Case, async: true

  alias Memelex.Utils.AudioRecorderServer

  test "a voice memo goes in the memex's own voice_memos directory" do
    assert AudioRecorderServer.voice_memo_path("/home/nobody/memex/x", "memo 1") ==
             "/home/nobody/memex/x/voice_memos/memo 1.wav"
  end

  test "a different memex gets its own directory" do
    assert AudioRecorderServer.voice_memo_path("/tmp/other_test_memex", "a") ==
             "/tmp/other_test_memex/voice_memos/a.wav"
  end

  test "no memex loaded is a crash, not a default directory" do
    assert_raise FunctionClauseError, fn ->
      AudioRecorderServer.voice_memo_path(nil, "memo")
    end
  end
end
