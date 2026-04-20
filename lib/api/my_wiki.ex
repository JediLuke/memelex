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

  @doc "Create a link between two TidBits."
  def link(base_node, link_node) do
    new_base_node_links = base_node.links ++ [link_node |> Memelex.TidBit.construct_reference()]
    new_link_node_bases = link_node.backlinks ++ [base_node |> Memelex.TidBit.construct_reference()]

    update(base_node, %{links: new_base_node_links})
    update(link_node, %{backlinks: new_link_node_bases})

    :ok
  end

  def delete([]), do: :ok

  def delete([tidbit | rest]) do
    backend().delete(tidbit)
    delete(rest)
  end

  def delete(query), do: backend().delete(query)

  @doc "Sync memex:// links found in a tidbit's content. Parses links and updates link/backlink references."
  def sync_links(%Memelex.TidBit{} = tidbit) do
    Memelex.Utils.LinkSync.sync_links(tidbit)
  end
end
