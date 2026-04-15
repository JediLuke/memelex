defmodule Memelex.Agents.TraceCollector do
  @moduledoc """
  A lightweight process that accumulates stream events during an LLM call,
  so we can build a structured trace (tool calls + streamed text) to persist
  as message metadata.

  Used by an agent's chat handler like this:

      {:ok, collector} = TraceCollector.start()

      stream_cb = fn event ->
        # broadcast to UI
        Merlinex.Utils.PubSub.broadcast(topic: ..., msg: {:chat_stream_event, event})
        # also record into the collector
        TraceCollector.record(collector, event)
      end

      case llm_complete(messages, :act, stream_callback: stream_cb) do
        {:ok, text} ->
          trace = TraceCollector.drain(collector)
          {:ok, text, trace}
        other ->
          TraceCollector.stop(collector)
          other
      end

  The collector shuts down after `drain/1`.
  """

  use Agent

  @doc "Start a new collector. Returns `{:ok, pid}`."
  def start do
    Agent.start_link(fn -> [] end)
  end

  @doc "Record a single stream event (any term)."
  def record(collector, event) do
    Agent.cast(collector, fn events -> [event | events] end)
  end

  @doc """
  Return the accumulated trace as a structured map and stop the collector.

  The map contains:
    - `"tool_calls"` — list of `%{"name", "input"}` from tool_use events
    - `"raw_stream"` — concatenated text chunks
    - `"event_count"` — total events captured
  """
  def drain(collector) do
    events = Agent.get(collector, fn events -> Enum.reverse(events) end)
    Agent.stop(collector)
    build_trace(events)
  end

  @doc "Stop the collector without building a trace (e.g. on error)."
  def stop(collector) do
    if Process.alive?(collector), do: Agent.stop(collector)
    :ok
  end

  defp build_trace(events) do
    tool_calls =
      events
      |> Enum.filter(fn
        %{type: :tool_use} -> true
        _ -> false
      end)
      |> Enum.map(fn e ->
        %{
          "name" => to_string(Map.get(e, :name, "unknown")),
          "input" => stringify_input(Map.get(e, :input, %{}))
        }
      end)

    text_chunks =
      events
      |> Enum.filter(fn
        %{type: :assistant, text: t} when is_binary(t) -> true
        %{type: :text, text: t} when is_binary(t) -> true
        _ -> false
      end)
      |> Enum.map(fn %{text: t} -> t end)

    %{
      "tool_calls" => tool_calls,
      "raw_stream" => Enum.join(text_chunks, ""),
      "event_count" => length(events)
    }
  end

  # Tool inputs can contain arbitrary nested data — we need them to be JSON-safe.
  defp stringify_input(input) when is_map(input) do
    Map.new(input, fn {k, v} -> {to_string(k), stringify_value(v)} end)
  end
  defp stringify_input(other), do: stringify_value(other)

  defp stringify_value(v) when is_binary(v), do: v
  defp stringify_value(v) when is_number(v), do: v
  defp stringify_value(v) when is_boolean(v), do: v
  defp stringify_value(nil), do: nil
  defp stringify_value(v) when is_list(v), do: Enum.map(v, &stringify_value/1)
  defp stringify_value(v) when is_map(v), do: stringify_input(v)
  defp stringify_value(v), do: inspect(v)
end
