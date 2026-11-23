defmodule Memelex.EventListenerTest do
  use ExUnit.Case, async: true

  # Every event memelex sends has a clause: one without raised
  # FunctionClauseError in the listener (Merlinex M-74).
  test "a memex_closed event is ignored, not a crash" do
    assert Memelex.EventListener.do_process({:memex_closed, "SomeMemex"}) == :ignore
  end

  test "the events memelex sends are all ignored" do
    for event <- [
          {:loaded_memex, "x"},
          {:memex_closed, "x"},
          {:wiki_loaded, "x"},
          {:tidbit_saved, "x"},
          {:tidbit_deleted, "x"},
          :show_todos,
          :show_agents
        ] do
      assert Memelex.EventListener.do_process(event) == :ignore
    end
  end
end
