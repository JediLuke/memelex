defmodule Memelex.My.Wiki do
  @moduledoc """
  W.I.K.I. = What I Know is...

  Public API for the wiki. Dispatches to a configured backend module via
  `Memelex.WikiBackend` (behaviour); default backend is
  `Memelex.WikiBackend.Sqlite`, which delegates to the Ecto-backed
  `Memelex.WikiSqlite` layer. Each memex lives in its own `wiki.db` file at
  the root of the memex directory.
  """
  alias Memelex.WikiBackend
  require Logger

  # Resolve the configured backend once per call. Kept as a function rather
  # than a module attribute so the config can be changed at runtime without
  # recompiling this module.
  defp backend, do: WikiBackend.current()

  @doc "Check if the Repo is alive and ready to accept calls."
  def available? do
    pid = Process.whereis(Memelex.Repo)
    is_pid(pid) and Process.alive?(pid)
  end

  def new, do: new(%{})

  def new(name) when is_binary(name), do: new(%{title: name})

  def new(%Memelex.TidBit{} = new_tidbit) do
    {:ok, saved_tidbit} = save(new_tidbit)
    saved_tidbit
  end

  def new(args) when is_map(args) do
    args
    |> Memelex.TidBit.new()
    |> new()
  end

  def add(args), do: new(args)

  def find(args), do: find_all(args)

  @doc "Return a list containing every single TidBit."
  def all, do: backend().all([])

  def all(query), do: backend().find_all(query)

  def any(query), do: backend().find_all(query)

  def random, do: all() |> Enum.random()

  # Returns exactly one TidBit
  def get(uuid) when is_binary(uuid), do: backend().get(uuid)
  def get(%{uuid: uuid}) when is_binary(uuid), do: backend().get(uuid)

  def get!(uuid) when is_binary(uuid), do: get!(%{uuid: uuid})

  def get!(args) do
    case get(args) do
      {:ok, %Memelex.TidBit{} = tidbit} ->
        tidbit

      {:error, reason} ->
        raise "Could not find a TidBit with args: #{inspect(args)}.\n\n#{inspect(reason)}}"
    end
  end

  @doc """
  Apply a modification to an existing TidBit. Uses `Memelex.TidBit.modify/2`
  to build the new version, then persists it via the configured backend.
  """
  def modify(%Memelex.TidBit{} = tidbit, updates) do
    modified = Memelex.TidBit.modify(tidbit, updates)
    result = backend().update(modified)
    case result do
      {:ok, saved} -> Memelex.Fluxus.event({:tidbit_saved, saved})
      _ -> :ok
    end
    result
  end

  @doc "Alias for `modify/2`."
  def update(%Memelex.TidBit{} = tidbit, updates), do: modify(tidbit, updates)

  def save(%Memelex.TidBit{} = t) do
    result = case backend().get(t.uuid) do
      {:ok, _existing} -> backend().update(t)
      {:error, :not_found} -> backend().create(t)
    end
    case result do
      {:ok, saved} -> Memelex.Fluxus.event({:tidbit_saved, saved})
      _ -> :ok
    end
    result
  end

  # Returns a unique list of every tag in the wiki
  def all_tags do
    all()
    |> Enum.flat_map(fn t -> t.tags || [] end)
    |> Enum.uniq()
  end

  def find_one(query) do
    case backend().find_all(query) do
      [] -> {:ok, []}
      [t | _] -> {:ok, {:ok, t}}
    end
  end

  def find_one!(query) do
    case find_one(query) do
      {:ok, {:ok, %Memelex.TidBit{} = tidbit}} -> tidbit
      {:ok, []} -> raise "Could not find a TidBit with query: #{inspect(query)}."
    end
  end

  def find_all(query), do: backend().find_all(query)

  @doc "Tidbits whose title or body contains `text`: `{first limit, total}` (`Memelex.WikiBackend.search/2`)."
  def search(text, limit), do: backend().search(text, limit)

  @doc "Tidbits tagged `tag` (or every tag of a list) that hold every word of `text`: `{first limit, total}` (`Memelex.WikiBackend.search_tagged/3`)."
  def search_tagged(tag, text, limit), do: backend().search_tagged(tag, text, limit)

  @doc "Tidbits among `uuids` that hold every word of `text`: `{first limit, total}` (`Memelex.WikiBackend.search_in/3`)."
  def search_in(uuids, text, limit), do: backend().search_in(uuids, text, limit)

  @doc "The deleted tidbits titled exactly `title`, the most recently deleted first (`Memelex.WikiBackend.deleted_titled/1`)."
  def deleted_titled(title), do: backend().deleted_titled(title)

  @doc "The `limit` most recently modified tidbits, newest first (`Memelex.WikiBackend.recent/1`)."
  def recent(limit), do: backend().recent(limit)

  @doc "The live tidbits' count and newest modification (`Memelex.WikiBackend.fingerprint/0`): cheap, reads no tidbit."
  def fingerprint, do: backend().fingerprint()

  # Shorthand for when all you want is the titles
  def find_all(query, key_opt) when key_opt in [:t, :title] do
    find_all(query) |> Enum.map(& &1.title)
  end

  def tag(%Memelex.TidBit{} = t, new_tag) when is_binary(new_tag), do: tag(t, [new_tag])

  def tag(%Memelex.TidBit{} = t, new_tags) when is_list(new_tags) do
    update(t, %{add_tags: new_tags})
  end

  def rec_history(%Memelex.TidBit{} = t, log) when is_binary(log) do
    update(t, %{append_to_history: log})
  end

  def open(%Memelex.TidBit{} = t), do: Memelex.Fluxus.event({:open_tidbit, t})
  def open(%{"uuid" => t_uuid}), do: Memelex.Fluxus.event({:open_tidbit, get!(t_uuid)})

  @doc "Returns the memex:// link string for a tidbit."
  def link_string(%Memelex.TidBit{} = tidbit) do
    Memelex.TidBit.construct_link_string(tidbit)
  end

  @doc """
  Append a comment to a tidbit. Two writes, atomic from the caller's view:

  1. Creates a new tidbit tagged `tidbit_comment`, linked to the parent.
  2. Updates the parent's `meta.comments` to append the new comment's UUID.

  The parent's `meta.comments` is the canonical conversation order — a list
  of comment UUIDs. Each comment is a first-class tidbit (has its own UUID,
  history, search-visibility), bound to its parent by `links` + the parent's
  meta entry. Use `comments_for/1` to read.

  Returns `{:ok, comment_tidbit}` on success.
  """
  def add_comment(parent_uuid, text, opts \\ []) when is_binary(parent_uuid) and is_binary(text) do
    with {:ok, %Memelex.TidBit{} = parent} <- get(parent_uuid) do
      title =
        Keyword.get(opts, :title) ||
          "Comment on #{parent.title || parent_uuid}"

      params = %{
        title: title,
        data: text,
        tags: ["tidbit_comment"],
        links: [%{uuid: parent_uuid}]
      }

      params =
        case Keyword.get(opts, :creator) do
          nil -> params
          creator when is_binary(creator) -> Map.put(params, :creator, creator)
        end

      comment = Memelex.TidBit.new(params)
      {:ok, saved_comment} = save(comment)

      existing_uuids = comment_uuids_in_meta(parent.meta)
      new_uuids = existing_uuids ++ [saved_comment.uuid]

      {:ok, _updated_parent} = modify(parent, %{merge_meta: %{comments: new_uuids}})

      {:ok, saved_comment}
    end
  end

  @doc """
  Return the ordered list of comment tidbits attached to `parent_uuid`.
  Reads `parent.meta.comments` (the canonical order), then fetches each
  comment from the wiki. Missing comment UUIDs are skipped silently —
  meta can drift if a comment is hard-deleted out of band.
  """
  def comments_for(parent_uuid) when is_binary(parent_uuid) do
    case get(parent_uuid) do
      {:ok, %Memelex.TidBit{meta: meta}} ->
        meta
        |> comment_uuids_in_meta()
        |> Enum.flat_map(fn uuid ->
          case get(uuid) do
            {:ok, %Memelex.TidBit{} = c} -> [c]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  defp comment_uuids_in_meta(meta) do
    case meta do
      [%{comments: c} | _] when is_list(c) -> c
      [%{"comments" => c} | _] when is_list(c) -> c
      %{comments: c} when is_list(c) -> c
      %{"comments" => c} when is_list(c) -> c
      _ -> []
    end
  end

  @doc "Returns the backlinks list for a tidbit by UUID."
  def backlinks_for(uuid) when is_binary(uuid) do
    case get(uuid) do
      {:ok, %Memelex.TidBit{backlinks: backlinks}} -> backlinks || []
      _ -> []
    end
  end

  @doc """
  BFS graph walk from a starting UUID to a given depth, following both
  links and backlinks. Returns a list of
  `%{uuid, title, depth, link_count, backlink_count, tags}`.
  """
  def graph_walk(start_uuid, max_depth \\ 2) when is_binary(start_uuid) do
    do_graph_walk([{start_uuid, 0}], max_depth, MapSet.new(), [])
  end

  defp do_graph_walk([], _max_depth, _visited, acc), do: Enum.reverse(acc)

  defp do_graph_walk([{uuid, depth} | rest], max_depth, visited, acc) do
    if MapSet.member?(visited, uuid) do
      do_graph_walk(rest, max_depth, visited, acc)
    else
      visited = MapSet.put(visited, uuid)

      case get(uuid) do
        {:ok, %Memelex.TidBit{} = t} ->
          links = t.links || []
          backlinks = t.backlinks || []

          node = %{
            uuid: t.uuid,
            title: t.title,
            depth: depth,
            link_count: length(links),
            backlink_count: length(backlinks),
            tags: t.tags
          }

          neighbors =
            if depth < max_depth do
              link_uuids = Enum.map(links, &normalize_uuid/1)
              backlink_uuids = Enum.map(backlinks, &normalize_uuid/1)

              (link_uuids ++ backlink_uuids)
              |> Enum.reject(&is_nil/1)
              |> Enum.reject(&MapSet.member?(visited, &1))
              |> Enum.map(&{&1, depth + 1})
            else
              []
            end

          do_graph_walk(rest ++ neighbors, max_depth, visited, [node | acc])

        _ ->
          do_graph_walk(rest, max_depth, visited, acc)
      end
    end
  end

  defp normalize_uuid(%{uuid: uuid}), do: uuid
  defp normalize_uuid(%{"uuid" => uuid}), do: uuid
  defp normalize_uuid(_), do: nil

  @doc """
  Create a link from `base_node` to `link_node`. `kind` says what the link
  means (`"subtask_of"`, `"see_also"`, ...); leave it out for an untyped link.
  Don't use `"mentions"`: `LinkSync` owns those and rebuilds them from the
  body. Only `base_node` is saved; `link_node`'s backlinks come from the
  links table.
  """
  def link(base_node, link_node, kind \\ "") do
    link = link_node |> Memelex.TidBit.construct_reference() |> Map.put(:kind, to_string(kind))
    update(base_node, %{links: (base_node.links || []) ++ [link]})

    :ok
  end

  def delete([]), do: :ok

  def delete([tidbit | rest]) do
    delete(tidbit)
    delete(rest)
  end

  # A delete is announced as `{:tidbit_deleted, uuid}`, as `save/1`
  # announces `{:tidbit_saved, _}`: an app that shows the wiki (Merlinex's
  # sidebar, TodoMe's list) hears a delete another app made at once
  # (Merlinex M-325).
  def delete(query) do
    result = backend().delete(query)
    case result do
      {:ok, %{uuid: uuid}} -> Memelex.Fluxus.event({:tidbit_deleted, uuid})
      _ -> :ok
    end
    result
  end

  @doc "Sync memex:// links found in a tidbit's content. Parses links and updates link/backlink references."
  def sync_links(%Memelex.TidBit{} = tidbit) do
    Memelex.Utils.LinkSync.sync_links(tidbit)
  end
end
