defmodule Memelex.My.Settings do
  @moduledoc """
  API for per-memex system settings stored as __system__: tidbits.

  All settings follow the convention:
  - Title: `__system__:{setting_name}`
  - Tags: include `__system__`
  - Data: JSON string, parsed on read
  """

  alias Memelex.My.Wiki
  require Logger

  @system_tag "__system__"

  @doc "Read a system setting by name. Returns parsed data or nil."
  def get(setting_name) when is_binary(setting_name) do
    title = "__system__:#{setting_name}"

    case find_system_tidbit(title) do
      nil -> nil
      tidbit -> parse_data(tidbit.data)
    end
  end

  @doc "Create or update a system setting. Data will be JSON-encoded."
  def put(setting_name, data) when is_binary(setting_name) do
    title = "__system__:#{setting_name}"
    encoded = Jason.encode!(data)

    case find_system_tidbit(title) do
      nil ->
        # Create new system tidbit
        tidbit = Wiki.new(%{title: title, tags: [@system_tag, setting_name], data: encoded})
        {:ok, tidbit}

      existing ->
        Wiki.update(existing, %{data: encoded})
    end
  end

  @doc "Get worker profiles map. Returns %{name => %{model, allowed_tools, ...}} or nil."
  def get_worker_profiles do
    case get("worker_profiles") do
      nil -> nil
      profiles when is_map(profiles) -> atomize_profile_keys(profiles)
    end
  end

  @doc "Save worker profiles and register with the Claude CLI pool."
  def update_worker_profiles(profiles) when is_map(profiles) do
    result = put("worker_profiles", profiles)

    # Register each profile with the pool for live update
    alias Quicksilver.LlmEngine.Backends.ClaudeCliServer.Pool

    Enum.each(profiles, fn {name, config} ->
      Pool.register_profile(to_string(name), config)
    end)

    result
  end

  @doc "Get the High Council — ordered list of agent UUIDs shown in the UI."
  def get_high_council do
    case get("high_council") do
      %{"agent_uuids" => uuids} when is_list(uuids) -> uuids
      _ -> []
    end
  end

  @doc "Save the High Council ordering."
  def update_high_council(uuids) when is_list(uuids) do
    put("high_council", %{"agent_uuids" => uuids})
  end

  @doc "Add an agent UUID to the end of the High Council list."
  def add_to_high_council(uuid) when is_binary(uuid) do
    current = get_high_council()
    unless uuid in current do
      update_high_council(current ++ [uuid])
    end
  end

  @doc "Remove an agent UUID from the High Council list."
  def remove_from_high_council(uuid) when is_binary(uuid) do
    current = get_high_council()
    update_high_council(Enum.reject(current, &(&1 == uuid)))
  end

  @doc "List all system settings (all __system__: tidbits)."
  def list_settings do
    Wiki.all()
    |> Enum.filter(fn t ->
      @system_tag in (t.tags || []) or String.starts_with?(t.title || "", "__system__:")
    end)
  end

  # ── Private ──

  defp find_system_tidbit(title) do
    Wiki.all()
    |> Enum.find(fn t ->
      t.title == title or
        (@system_tag in (t.tags || []) and String.contains?(t.title || "", title))
    end)
  end

  defp parse_data(data) when is_binary(data) do
    case Jason.decode(data) do
      {:ok, decoded} -> decoded
      _ -> data
    end
  end

  defp parse_data(data) when is_map(data) and not is_struct(data), do: data
  defp parse_data(_), do: nil

  defp atomize_profile_keys(profiles) when is_map(profiles) do
    Map.new(profiles, fn {name, config} ->
      atomized = Map.new(config, fn
        {"model", v} -> {:model, v}
        {"allowed_tools", v} -> {:allowed_tools, v}
        {"disallowed_tools", v} -> {:disallowed_tools, v}
        {"add_dirs", v} -> {:add_dirs, v}
        {k, v} when is_binary(k) -> {String.to_atom(k), v}
        {k, v} -> {k, v}
      end)
      {name, atomized}
    end)
  end
end
