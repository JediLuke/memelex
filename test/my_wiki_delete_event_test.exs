defmodule Memelex.My.WikiDeleteEventTest do
  @moduledoc """
  `Memelex.My.Wiki.delete/1` announces `{:tidbit_deleted, uuid}` on the
  `memelex` topic, by uuid and by tidbit, as `save/1` announces
  `{:tidbit_saved, _}` (Merlinex M-325): another app's delete reaches every
  listener at once.
  """
  use ExUnit.Case, async: false

  alias Memelex.My.Wiki

  defmodule Relay do
    def process({_topic, _id} = shadow) do
      %EventBus.Model.Event{data: data} = EventBus.fetch_event(shadow)
      send(:persistent_term.get({__MODULE__, :test_pid}), {:memelex_event, data})
      EventBus.mark_as_completed({__MODULE__, shadow})
    end
  end

  setup do
    :persistent_term.put({Relay, :test_pid}, self())
    EventBus.subscribe({Relay, ["memelex"]})
    on_exit(fn -> EventBus.unsubscribe(Relay) end)
    :ok
  end

  defp note(title), do: Wiki.new(%{title: title, type: :text, data: "body of #{title}"})

  test "delete/1 by uuid announces the delete, and the row is kept, marked deleted" do
    %{uuid: uuid} = note("delete me by uuid")
    {:ok, _row} = Wiki.delete(uuid)

    assert_receive {:memelex_event, {:tidbit_deleted, ^uuid}}, 2_000
    assert {:ok, %{deleted?: true}} = Wiki.get(uuid)
  end

  test "delete/1 by tidbit announces the delete" do
    %{uuid: uuid} = t = note("delete me by tidbit")
    {:ok, _row} = Wiki.delete(t)

    assert_receive {:memelex_event, {:tidbit_deleted, ^uuid}}, 2_000
  end

  test "delete/1 of an unknown uuid announces nothing" do
    assert {:error, :not_found} = Wiki.delete("no-such-uuid")
    refute_receive {:memelex_event, {:tidbit_deleted, "no-such-uuid"}}, 300
  end
end
