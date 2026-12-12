defmodule Memelex.WikiBackend.Sqlite do
  @moduledoc """
  The Sqlite-backed adapter for `Memelex.WikiBackend`.

  Delegates straight through to `Memelex.WikiSqlite` (the Ecto/Repo
  implementation). This adapter exists to preserve the behaviour contract —
  the storage module is free to expose extra functions beyond the callback
  set; this module is the stable port-facing surface.
  """

  @behaviour Memelex.WikiBackend

  alias Memelex.WikiSqlite

  @impl true
  def all(opts \\ []), do: WikiSqlite.all(opts)

  @impl true
  def get(uuid) when is_binary(uuid), do: WikiSqlite.get(uuid)

  @impl true
  def find_all(query), do: WikiSqlite.find_all(query)

  @impl true
  def search(text, limit), do: WikiSqlite.search(text, limit)

  @impl true
  def search_tagged(tag, text, limit), do: WikiSqlite.search_tagged(tag, text, limit)

  @impl true
  def search_in(uuids, text, limit), do: WikiSqlite.search_in(uuids, text, limit)

  @impl true
  def deleted_titled(title) when is_binary(title), do: WikiSqlite.deleted_titled(title)

  @impl true
  def recent(limit), do: WikiSqlite.recent(limit)

  @impl true
  def fingerprint, do: WikiSqlite.fingerprint()

  @impl true
  def create(%Memelex.TidBit{} = tidbit), do: WikiSqlite.create(tidbit)

  @impl true
  def update(%Memelex.TidBit{} = tidbit), do: WikiSqlite.update(tidbit)

  @impl true
  def delete(%Memelex.TidBit{} = tidbit), do: WikiSqlite.delete(tidbit)
  def delete(uuid) when is_binary(uuid), do: WikiSqlite.delete(uuid)
end
