defmodule Memelex.WikiBackend do
  @moduledoc """
  Behaviour for tidbit storage backends — the *port* in a hexagonal /
  ports-and-adapters sense.

  `Memelex.My.Wiki` is the public interface; concrete storage is swappable by
  configuring an adapter that implements this behaviour.

  Current implementor:

    * `Memelex.WikiBackend.Sqlite` — Ecto/SQLite-backed (default)

  Additional adapters can be written when a concrete need arises (a test-only
  in-memory backend, an alternative storage engine, etc.). The behaviour
  exists so that swapping is a config change, not a grep-and-replace through
  callers.

  Backend selection is read from application config:

      config :memelex, :wiki_backend, Memelex.WikiBackend.Sqlite

  A backend is expected to be pure module dispatch — no GenServer in front,
  no shared mutable state beyond what the storage layer itself provides.
  SQLite handles concurrency natively; the in-memory backend uses whatever
  scheme it chooses internally but must preserve the behaviour's semantics.
  """

  alias Memelex.TidBit

  @type query :: keyword() | map()
  @type uuid :: binary()
  @type result(t) :: {:ok, t} | {:error, term()}

  @doc "Return all tidbits. Accepts keyword options (e.g. `include_deleted: true`)."
  @callback all(opts :: keyword()) :: [TidBit.t()]

  @doc "Fetch a tidbit by UUID."
  @callback get(uuid()) :: result(TidBit.t())

  @doc "Filtered query. Accepts keyword or map (e.g. `[tagged: \"my_agents\"]`)."
  @callback find_all(query()) :: [TidBit.t()]

  @doc "Title-or-body text search: the first `limit` matches (title matches first) and the total count."
  @callback search(text :: binary(), limit :: non_neg_integer()) :: {[TidBit.t()], non_neg_integer()}

  @doc "`search/2` within one tag, or every tag of a list (exact match); text with no word lists the whole tag, by title."
  @callback search_tagged(tag :: binary() | [binary(), ...], text :: binary(), limit :: non_neg_integer()) ::
              {[TidBit.t()], non_neg_integer()}

  @doc "`search/2` within the tidbits whose uuids are given; text with no word lists them all, by title."
  @callback search_in(uuids :: [binary()], text :: binary(), limit :: non_neg_integer()) ::
              {[TidBit.t()], non_neg_integer()}

  @doc "The deleted tidbits titled exactly `title`, the most recently deleted first."
  @callback deleted_titled(title :: binary()) :: [TidBit.t()]

  @doc "The `limit` most recently modified tidbits, newest first."
  @callback recent(limit :: non_neg_integer()) :: [TidBit.t()]

  @doc """
  A cheap summary of the wiki's live tidbits: their count and the newest
  `modified` (or `created`, for a tidbit never modified). It moves when a
  tidbit is created, updated or deleted, so a caller holding a copy of the
  wiki can re-read it only when this changed.
  """
  @callback fingerprint() :: {non_neg_integer(), binary() | nil}

  @doc "Persist a brand-new tidbit."
  @callback create(TidBit.t()) :: result(TidBit.t())

  @doc "Persist an updated tidbit (upsert semantics — creates if missing)."
  @callback update(TidBit.t()) :: result(TidBit.t())

  @doc "Soft-delete a tidbit by struct or UUID."
  @callback delete(TidBit.t() | uuid()) :: :ok | result(TidBit.t())

  @doc """
  Resolve the configured backend module.

  Defaults to `Memelex.WikiBackend.Sqlite` when no config is set.
  """
  @spec current() :: module()
  def current do
    Application.get_env(:memelex, :wiki_backend, Memelex.WikiBackend.Sqlite)
  end
end
