defmodule Memelex.My.Collections do
  @moduledoc """
  Collections is an API around the concept of ordered-groups of TidBits,
  e.g. an entire book could be represented as a structured collection
  of TidBits, or possibly as a collection of collections (one for each
  chapter). The "artfacts from Africa" and "photographs from summer
  vacation in Majorca" are also valid examples of collections.

  The first thing to note is that a Collection is itself a TidBit.
  There's nothing inherintly special about collections, they holding
  a piece of data just like any other - the only thing that's special
  about them is that this piece of data refers to an ordered arrangement
  of other TidBits.

  Collections can be defined in a number of ways. TiddlyWiki doesn't have
  a well-defined concept of a collection, they build the concept out of
  a tag-tree.

  We can also use tag-trees, or list of references, or other computed
  boils down to 2 cases
  - Computed (a function returns a list, could use tags or any other mechanism to compute the collection)
  - Recorded (a list of references)



  In the Memex, we represent Collections as list of lists - they can be
  heirarchical trees, but they can't be cyclical - that would be a graph,
  which is something different from a Collection - the ordering of a
  collection is important.

  """
  # alias Memelex.WikiServer
  # alias Memelex.Utils.TidBits
  alias Memelex.Lib.Structs.MemexConcepts.V01.Collection
  alias Memelex.My.Wiki

  #   # note - collections, and tags, are the same thing! What we need is this https://tiddlywiki.com/#Order%20of%20Tagged%20Tiddlers

  # def new(params, tidbits), do: form(params, tidbits)

  # def form(params, tidbits) when is_list(tidbits) do
  #   params
  #   |> TidBits.ConstructorLogic.sanitize_conveniences()
  #   |> Map.merge(%{type: ["collection"], data: tidbits |> create_tidref_list()})
  #   |> Memelex.TidBit.new()
  #   |> Memelex.My.Wiki.new()
  # end

  # I basically need `new` & `add_to` for MVP

  # def new(name) when is_bitstring(name) do
  #   Memelex.My.Wiki.new(%{
  #     title: name,
  #     type: ["struct", Collection],
  #     data: Collection.new(%{"name" => name})
  #   })
  # end

  # This does the same thing as `new` it returns a TidBit, it just doesn't save it to the DB
  # the reason is because when we create a new tidbit through the GUI I want to be able to
  # instantiate the struct, but without actually creating it yet - think of it like a client
  # side validation, I _have_ to wait for the user to enter a valid name before I can save the Collection
  def new_draft do
    # create new TidBit struct without saving it in the Memex (to disk)
    #TODO hide this behind My.Wiki
    t = Memelex.TidBit.new(%{
      title: "unnamed",
      type: ["struct", Collection],
      data: Collection.new(%{"name" => "unnamed"})
    })

    # return the tuple so it cant easliy get confused with a real saved TidBit
    {:draft, t}
  end

  # def new_draft_item(collection_tidbit_uuid) do
  #   Memelex.TidBit.new(%{
  #     title: "unnamed",
  #     type: ["struct", Collection],
  #     data: Collection.new(%{"name" => "unnamed"})
  #   }, save?: true)
  # end

  @doc """
  Whether `tidbit` is a collection: its data is a `Collection` (pure, so a
  caller can pick collections out of tidbits it already holds).
  """
  def collection?(%Memelex.TidBit{data: %Collection{}}), do: true
  def collection?(%Memelex.TidBit{}), do: false

  # this should return all TidBits of type "collection" but filter out sub-collections
  def all do
    # TODO remove sub-collections here
    is_collection? = fn
      %{type: ["struct", Collection]} ->
        true

      _otherwise ->
        false
    end

    Memelex.My.Wiki.all() |> Enum.filter(is_collection?)
  end

  def all(opts) when opts in [:title, :t] do
    all() |> Enum.map(& &1.title)
  end

  @collection_tag "my_collections"

  @doc """
  Make and save a collection called `name`, tagged `#{@collection_tag}`.

  `kind:` is `:list` (default: hand-picked members in order, `ordered_list`)
  or `{:tag, tag}` (every tidbit carrying `tag`, `tag_query`).
  """
  def new(name, opts \\ []) when is_binary(name) do
    {type, items} =
      case Keyword.get(opts, :kind, :list) do
        :list -> {"ordered_list", []}
        {:tag, tag} when is_binary(tag) -> {"tag_query", %{"tags" => [tag], "match" => "any"}}
      end

    Wiki.new(%{
      title: name,
      type: ["struct", Collection],
      tags: [@collection_tag],
      data: %Collection{Collection.new(%{"name" => name}) | type: type, items: items}
    })
  end

  @doc "Rename a collection: its title and `data.name` together, in one write."
  def rename(%Memelex.TidBit{data: %Collection{} = c} = collection_t, name) when is_binary(name) do
    {:ok, _renamed} = Wiki.update(%{collection_t | title: name}, %{data: %{c | name: name}})
  end

  @doc """
  Append `tidbit` to a List collection, in one write to the collection (the
  member is not written). A member already present is a no-op; a collection
  that would hold itself, directly or through a nested List, is refused.
  """
  def add(%Memelex.TidBit{data: %Collection{type: "ordered_list"} = c} = collection_t, %Memelex.TidBit{} = t) do
    cond do
      t.uuid in item_uuids(c.items) ->
        {:ok, collection_t}

      t.uuid == collection_t.uuid or holds?(t, collection_t.uuid, MapSet.new()) ->
        {:error, :would_contain_itself}

      true ->
        put_items(collection_t, c.items ++ [%{"uuid" => t.uuid, "title" => t.title}])
    end
  end

  def add(%Memelex.TidBit{data: %Collection{type: type}}, %Memelex.TidBit{}),
    do: {:error, {:not_a_list, type}}

  @doc "Deprecated: `add/2`, collection first. Returns the collection."
  def add_to(collection_uuid, %Memelex.TidBit{} = t) when is_binary(collection_uuid) do
    add_to(Wiki.get!(collection_uuid), t)
  end

  def add_to(%Memelex.TidBit{data: %Collection{}} = collection_t, %Memelex.TidBit{} = t) do
    {:ok, modified_collection_t} = add(collection_t, t)
    modified_collection_t
  end

  @doc "Take `uuid` out of a List collection, in one write."
  def remove(%Memelex.TidBit{data: %Collection{type: "ordered_list"} = c} = collection_t, uuid)
      when is_binary(uuid) do
    put_items(collection_t, Enum.reject(c.items, &(item_uuid(&1) == uuid)))
  end

  @doc "Move member `uuid` of a List collection to position `index` (0-based), in one write."
  def move(%Memelex.TidBit{data: %Collection{type: "ordered_list"} = c} = collection_t, uuid, index)
      when is_binary(uuid) and is_integer(index) and index >= 0 do
    {[item], rest} = Enum.split_with(c.items, &(item_uuid(&1) == uuid))
    put_items(collection_t, List.insert_at(rest, index, item))
  end

  @doc """
  The members of a collection among `tidbits` (pure: reads no storage).

  Returns `{live_members, missing_refs}`. For a List, `live_members` keep the
  List's order and `missing_refs` are its items whose tidbit is not in
  `tidbits` (deleted); the other kinds have no missing refs.
  """
  def members(%Memelex.TidBit{data: %Collection{type: "ordered_list", items: items}}, tidbits)
      when is_list(items) and is_list(tidbits) do
    by_uuid = Map.new(tidbits, &{&1.uuid, &1})

    {live, missing} =
      Enum.reduce(items, {[], []}, fn item, {live, missing} ->
        case Map.fetch(by_uuid, item_uuid(item)) do
          {:ok, t} -> {[t | live], missing}
          :error -> {live, [item | missing]}
        end
      end)

    {Enum.reverse(live), Enum.reverse(missing)}
  end

  def members(%Memelex.TidBit{data: %Collection{type: "tag_query", items: config}}, tidbits)
      when is_map(config) and is_list(tidbits) do
    tags = config |> config_value(:tags) |> Enum.map(&to_string/1)
    match_all? = to_string(config_value(config, :match) || "any") == "all"

    live =
      Enum.filter(tidbits, fn t ->
        tidbit_tags = Enum.map(t.tags, &to_string/1)
        if match_all?, do: Enum.all?(tags, &(&1 in tidbit_tags)), else: Enum.any?(tags, &(&1 in tidbit_tags))
      end)

    {live, []}
  end

  def members(%Memelex.TidBit{data: %Collection{type: "backlinks", items: config}}, tidbits)
      when is_map(config) and is_list(tidbits) do
    target = config_value(config, :target_uuid)
    {Enum.filter(tidbits, fn t -> Enum.any?(t.links, &(link_uuid(&1) == target)) end), []}
  end

  def members(%Memelex.TidBit{data: %Collection{type: "search", items: config}}, tidbits)
      when is_map(config) and is_list(tidbits) do
    words = config |> config_value(:query) |> String.downcase() |> String.split()

    live =
      Enum.filter(tidbits, fn t ->
        text = String.downcase("#{t.title} #{if is_binary(t.data), do: t.data, else: ""}")
        Enum.all?(words, &String.contains?(text, &1))
      end)

    {live, []}
  end

  @doc "The List collections among `collections` that hold `tidbit` (pure)."
  def containing(%Memelex.TidBit{uuid: uuid}, collections) when is_list(collections) do
    Enum.filter(collections, fn
      %Memelex.TidBit{data: %Collection{type: "ordered_list", items: items}} -> uuid in item_uuids(items)
      _other -> false
    end)
  end

  @doc "Soft-delete the collection tidbit; its members are untouched."
  def delete(%Memelex.TidBit{data: %Collection{}} = collection_t), do: Wiki.delete(collection_t)

  defp put_items(%Memelex.TidBit{data: %Collection{} = c} = collection_t, items) do
    Wiki.update(collection_t, %{data: %{c | items: items}})
  end

  defp item_uuids(items), do: Enum.map(items, &item_uuid/1)

  defp item_uuid(%{"uuid" => uuid}), do: uuid
  defp item_uuid(%{uuid: uuid}), do: uuid
  defp item_uuid(uuid) when is_binary(uuid), do: uuid

  defp link_uuid(%{"uuid" => uuid}), do: uuid
  defp link_uuid(%{uuid: uuid}), do: uuid

  defp config_value(config, key), do: Map.get(config, key, Map.get(config, Atom.to_string(key)))

  # Does `t` (a List collection) hold `uuid`, directly or through nested Lists?
  defp holds?(%Memelex.TidBit{data: %Collection{type: "ordered_list", items: items}, uuid: own}, uuid, seen) do
    uuids = item_uuids(items)
    seen = MapSet.put(seen, own)

    uuid in uuids or
      Enum.any?(uuids -- MapSet.to_list(seen), fn member_uuid ->
        case Wiki.get(member_uuid) do
          {:ok, member} -> holds?(member, uuid, seen)
          {:error, :not_found} -> false
        end
      end)
  end

  defp holds?(%Memelex.TidBit{}, _uuid, _seen), do: false

  # def create_tidref_list(tidbits) do
  #   recursively_create_list(tidbits, [])
  # end

  def fetch(title) when is_binary(title) do
    # TODO don't do this here do it inside wiki server lol
    case all() |> Enum.filter(&(&1.title == title)) do
      [] ->
        {:error, "No collection found with title: #{title}"}

      [collection] ->
        {:ok, collection}
    end
  end

  def force_refresh(%Memelex.TidBit{data: %Collection{}} = _collection_t) do
    # go through the collection & refresh names etc
  end

  @doc """
  Resolve a collection tidbit to its list of member tidbits.

  Supports four collection types:
  - `"ordered_list"` — static list of UUID refs (string or map with :uuid key)
  - `"tag_query"` — dynamic: all tidbits matching tag(s); items must be a map with :tags and optional :match (:any | :all)
  - `"backlinks"` — dynamic: all tidbits that link to a target UUID; items must be a map with :target_uuid
  - `"search"` — dynamic: tidbits matching a title query; items must be a map with :query
  """
  def resolve(%Memelex.TidBit{data: %Collection{type: "ordered_list", items: items}})
      when is_list(items) do
    items
    |> Enum.map(fn
      %{uuid: uuid} -> Wiki.get(uuid)
      %{"uuid" => uuid} -> Wiki.get(uuid)
      uuid when is_binary(uuid) -> Wiki.get(uuid)
      _ -> :error
    end)
    |> Enum.filter(&match?({:ok, _}, &1))
    |> Enum.map(fn {:ok, t} -> t end)
  end

  def resolve(%Memelex.TidBit{data: %Collection{type: "tag_query", items: config}})
      when is_map(config) do
    tags = (Map.get(config, :tags) || Map.get(config, "tags") || []) |> Enum.map(&to_string/1)
    match_mode = Map.get(config, :match) || Map.get(config, "match") || :any

    Wiki.all()
    |> Enum.filter(fn t ->
      tidbit_tags = (t.tags || []) |> Enum.map(&to_string/1)

      case to_string(match_mode) do
        "all" -> Enum.all?(tags, &(&1 in tidbit_tags))
        _ -> Enum.any?(tags, &(&1 in tidbit_tags))
      end
    end)
  end

  def resolve(%Memelex.TidBit{data: %Collection{type: "backlinks", items: config}})
      when is_map(config) do
    uuid = Map.get(config, :target_uuid) || Map.get(config, "target_uuid")

    uuid
    |> Wiki.backlinks_for()
    |> Enum.map(fn bl ->
      bl_uuid = bl["uuid"] || bl[:uuid]

      case bl_uuid && Wiki.get(bl_uuid) do
        {:ok, tb} -> tb
        _ -> nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  def resolve(%Memelex.TidBit{data: %Collection{type: "search", items: config}})
      when is_map(config) do
    q = Map.get(config, :query) || Map.get(config, "query") || ""
    Wiki.find_all(q)
  end

  # def recursively_create_list([], tidrefs), do: tidrefs

  # def recursively_create_list([tidbit | rest], tidrefs) do
  #   recursively_create_list(rest, tidrefs ++ [tidbit |> Memelex.TidBit.construct_reference()])
  # end

  # def list do
  #   {:ok, tidbits} = Memelex.WikiServer |> GenServer.call(:list_all_tidbits)

  #   tidbits
  #   |> Enum.filter(fn tidbit -> tidbit.type |> Enum.member?("collection") end)
  # end

  # NOTE - ok so, we could just do Collections as heirarchies of tags...

  # ok so - collections, are tags, are tidbits. When you open the TidBit
  # for a tag (all tags are TidBits) if you call My.Collections(tag) it
  # will attempt to list & order all the TidBits it finds:

  # https://tiddlywiki.narkive.com/mCC7sDrU/tw-tw5-question-about-tocs-trees-and-hierarchies-using-fields
end
