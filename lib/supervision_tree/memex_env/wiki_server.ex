defmodule Memelex.WikiServer do
  @moduledoc """
  Compatibility shim. The SQLite refactor moved all wiki storage into the
  Ecto-backed `Memelex.WikiSqlite` + `Memelex.Repo`. Some API modules still
  call `GenServer.call(WikiServer, ...)` directly — this module forwards
  those calls to the SQLite path so those callers don't need to change yet.

  New code should call `Memelex.My.Wiki` directly.
  """
  use GenServer
  require Logger

  def start_link(params) do
    GenServer.start_link(__MODULE__, params, name: __MODULE__)
  end

  @impl true
  def init(env) do
    {:ok, env}
  end

  # ── Reads (delegate to WikiSqlite) ─────────────────────────────────────

  @impl true
  def handle_call(:list_all, _from, state) do
    {:reply, {:ok, Memelex.WikiSqlite.all()}, state}
  end

  def handle_call(:list_all_tidbits, _from, state) do
    {:reply, {:ok, Memelex.WikiSqlite.all()}, state}
  end

  def handle_call({:get, %{uuid: uuid}}, _from, state) when is_binary(uuid) do
    {:reply, Memelex.WikiSqlite.get(uuid), state}
  end

  def handle_call({:find_one, query}, _from, state) do
    result = case Memelex.WikiSqlite.find_all(query) do
      [] -> []
      [t | _] -> {:ok, t}
    end
    {:reply, {:ok, result}, state}
  end

  def handle_call({:find_all, query}, _from, state) do
    {:reply, {:ok, Memelex.WikiSqlite.find_all(query)}, state}
  end

  def handle_call({:find_any, query}, _from, state) do
    {:reply, {:ok, Memelex.WikiSqlite.find_all(query)}, state}
  end

  # ── Writes (delegate to WikiSqlite) ────────────────────────────────────

  def handle_call({:save_tidbit, %Memelex.TidBit{} = tidbit}, _from, state) do
    reply = case Memelex.WikiSqlite.get(tidbit.uuid) do
      {:ok, _existing} -> Memelex.WikiSqlite.update(tidbit)
      {:error, :not_found} -> Memelex.WikiSqlite.create(tidbit)
    end
    {:reply, reply, state}
  end

  def handle_call({:new_tidbit, %Memelex.TidBit{} = tidbit}, _from, state) do
    case Memelex.WikiSqlite.create(tidbit) do
      {:ok, saved} -> {:reply, {:ok, saved}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:modify_tidbit, %Memelex.TidBit{} = tidbit, updates}, _from, state) do
    modified = Memelex.TidBit.modify(tidbit, updates)
    {:reply, Memelex.WikiSqlite.update(modified), state}
  end

  def handle_call({:update_tidbit, tidbit, updates}, from, state) do
    handle_call({:modify_tidbit, tidbit, updates}, from, state)
  end

  def handle_call({:delete, tidbit}, _from, state) do
    Memelex.WikiSqlite.delete(tidbit)
    {:reply, :ok, state}
  end

  # ── Memex directory queries (kept for legacy callers) ─────────────────

  def handle_call(:whats_the_current_memex_directory?, _from, state) do
    {:reply, {:ok, state.memex_directory}, state}
  end

  def handle_call(:whats_the_current_backups_directory?, _from, %{backups_directory: dir} = state) do
    {:reply, {:ok, dir}, state}
  end

  def handle_call(:whats_the_current_backups_directory?, _from, state) do
    {:reply, {:error, "No Backups directory found."}, state}
  end

  def handle_call(:whats_the_file_we_store_passwords_in_again?, _from, state) do
    {:reply, {:ok, "#{state.memex_directory}/passwords.txt"}, state}
  end

  @impl true
  def handle_cast(:refresh, state), do: {:noreply, state}
end
