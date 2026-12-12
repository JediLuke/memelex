defmodule Memelex.WikiSqlite do
  @moduledoc """
  SQLite-backed implementation of the wiki storage layer. Same API surface as
  the JSON-backed `Memelex.WikiServer` — get/update/delete/find_all/create.

  Translates between database rows (Memelex.Schemas.*) and the canonical
  `%Memelex.TidBit{}` struct that the rest of the codebase uses.
  """

  import Ecto.Query
  require Logger
  alias Memelex.Repo
  alias Memelex.Schemas.{Tidbit, Tag, Link, AgentHistory, ChatMessage}
  alias Memelex.TidBit
  alias Memelex.Lib.Structs.MemexConcepts.V01.Agent
  alias Memelex.Lib.Structs.MemexConcepts.V01.Collection, as: CollectionV1
  alias Memelex.Lib.Structs.MemexConcepts.V01.Project, as: ProjectV1
  alias Memelex.Lib.Structs.MemexConcepts.V02.Project, as: ProjectV2
  alias Memelex.Lib.Structs.MemexConcepts.V03.Agent, as: V03Agent
  alias Memelex.Agents.Runtime, as: AgentRuntime

  # ── Reads ──────────────────────────────────────────────────────────────

  @doc "Fetch a single tidbit by UUID, fully hydrated."
  def get(uuid) when is_binary(uuid) do
    case Repo.get(Tidbit, uuid) do
      nil -> {:error, :not_found}
      row -> {:ok, hydrate(row)}
    end
  end

  def get!(uuid) when is_binary(uuid) do
    case get(uuid) do
      {:ok, t} -> t
      {:error, _} -> raise "tidbit not found: #{uuid}"
    end
  end

  @doc """
  Get all tidbits, fully hydrated, in the order they were made (SQLite's
  rowid: a save updates its row in place, so a tidbit keeps its place
  whatever it is changed to). Excludes deleted by default.

  The order is asked for, not left to the query plan: with no ORDER BY,
  SQLite reads through the partial status index, so a tidbit whose status
  changed (a TODO ticked done) moved to its status's group at the end.
  """
  def all(opts \\ []) do
    include_deleted = Keyword.get(opts, :include_deleted, false)

    query = from(t in Tidbit, order_by: fragment("rowid"))
    query = if include_deleted, do: query, else: from(t in query, where: t.deleted == false)

    Repo.all(query) |> hydrate_all()
  end

  @doc "Find tidbits by tag (exact match)."
  def find_all(tagged: tag) when is_binary(tag) do
    from(t in Tidbit,
      join: tg in Tag, on: tg.tidbit_uuid == t.uuid,
      where: tg.tag == ^tag and t.deleted == false
    )
    |> Repo.all()
    |> hydrate_all()
  end

  @doc """
  Find tidbits that hold every word of `text` (split on whitespace), each
  in the title or the body, in any order, case-insensitively (`ünï` finds
  "Ünïcödé" as `shed` finds "Shed"; a letter whose other case is not one
  letter, as `ß`, matches exactly): `shed roof` finds "Shed:
  roof" and a "garden shed" whose body says "roof". A word matches inside a
  longer word, as one word always has. Tidbits whose title holds every word
  come first, then the rest, each sorted by title. Deleted tidbits are left
  out. `%`, `_` and `\\` in `text` match themselves. Text with no word
  (empty or only spaces) matches every live tidbit.

  Any other query raises: there is no clause that answers `[]` to a query
  this backend does not understand.
  """
  def find_all(text) when is_binary(text) do
    text
    |> text_query()
    |> text_order(text)
    |> Repo.all()
    |> hydrate_all()
  end

  @doc """
  The first `limit` tidbits `find_all/1` would return for `text`, in its
  order, and how many match in all: `{tidbits, total}`. Only those `limit`
  are read and hydrated, so a short query in a large memex stays cheap.
  """
  def search(text, limit) when is_binary(text) and is_integer(limit) and limit >= 0 do
    query = text_query(text)
    total = Repo.aggregate(query, :count)

    tidbits =
      query
      |> text_order(text)
      |> limit(^limit)
      |> Repo.all()
      |> hydrate_all()

    {tidbits, total}
  end

  @doc """
  `search/2` within a tag: the first `limit` tidbits that carry `tag`
  (exact match, as `find_all(tagged: tag)`) and hold every word of `text`,
  in `find_all/1`'s order, and how many match in all: `{tidbits, total}`.
  `tag` may be a list of tags: a tidbit must carry every one of them (each
  narrows, as each word does; Merlinex F-342). Text with no word lists the
  whole tag by title. The tags and the words are one query, so only those
  `limit` are read and hydrated, however large the tag or the memex.
  """
  def search_tagged(tag, text, limit) when is_binary(tag), do: search_tagged([tag], text, limit)

  def search_tagged([_ | _] = tags, text, limit)
      when is_binary(text) and is_integer(limit) and limit >= 0 do
    query =
      Enum.reduce(tags, text_query(text), fn tag, query when is_binary(tag) ->
        tagged_uuids = from(tg in Tag, where: tg.tag == ^tag, select: tg.tidbit_uuid)
        from(t in query, where: t.uuid in subquery(tagged_uuids))
      end)

    total = Repo.aggregate(query, :count)

    tidbits =
      query
      |> text_order(text)
      |> limit(^limit)
      |> Repo.all()
      |> hydrate_all()

    {tidbits, total}
  end

  @doc """
  `search/2` within a set of tidbits: the first `limit` of the tidbits
  whose uuid is in `uuids` that hold every word of `text`, in
  `find_all/1`'s order, and how many match in all: `{tidbits, total}`
  (Merlinex M-678: a search within a List, whose members are its uuids).
  Text with no word lists every live one of them by title; an empty
  `uuids` matches nothing. The uuids and the words are one query, so only
  those `limit` are read and hydrated.
  """
  def search_in(uuids, text, limit)
      when is_list(uuids) and is_binary(text) and is_integer(limit) and limit >= 0 do
    query = from(t in text_query(text), where: t.uuid in ^uuids)
    total = Repo.aggregate(query, :count)

    tidbits =
      query
      |> text_order(text)
      |> limit(^limit)
      |> Repo.all()
      |> hydrate_all()

    {tidbits, total}
  end

  @doc """
  The deleted tidbits titled exactly `title`, the most recently deleted
  first (Merlinex M-697: a `[[Title]]` link whose tidbit was deleted opens
  that row, with Restore). memelex deletes softly, so the row keeps its
  title, body and tags; `all/1` and the searches leave it out. Only rows of
  that title are read and hydrated.
  """
  def deleted_titled(title) when is_binary(title) do
    from(t in Tidbit,
      where: t.deleted == true and t.title == ^title,
      order_by: [desc: t.deleted_at, desc: fragment("rowid")]
    )
    |> Repo.all()
    |> hydrate_all()
  end

  @doc """
  The `limit` most recently modified tidbits, newest first (a tidbit never
  modified counts from its `created`; ties by title). Deleted tidbits are
  left out. Only those `limit` are read and hydrated.
  """
  def recent(limit) when is_integer(limit) and limit >= 0 do
    from(t in Tidbit,
      where: t.deleted == false,
      order_by: [desc: fragment("COALESCE(?, ?)", t.modified, t.created), asc: t.title],
      limit: ^limit
    )
    |> Repo.all()
    |> hydrate_all()
  end

  @doc """
  The live tidbits' count and the newest `COALESCE(modified, created)`, in
  one query that reads no tidbit (`Memelex.WikiBackend.fingerprint/0`).
  """
  def fingerprint do
    from(t in Tidbit,
      where: t.deleted == false,
      select: {count(t.uuid), max(fragment("COALESCE(?, ?)", t.modified, t.created))}
    )
    |> Repo.one()
  end

  # The body is matched as the text it holds, not as the JSON stored: `data`
  # keeps a string JSON-encoded (`"..."`, `\"`, `\\`, `\n`), so a LIKE on the
  # column missed every quote and backslash a user typed and matched the
  # escapes. `json_extract(data, '$')` reads the string back; a row that is
  # not JSON is matched as it stands, as `decode_json_data/1` reads it.
  #
  # A body that is a JSON object (a struct: a collection, a project, an
  # agent) is matched by the words a person wrote in it, its text `name` and
  # `description`, never by its field names, uuids or defaults: "uuid" or
  # "priority" listed every collection or project (Merlinex F-152). Any other
  # JSON (a list, a number) has no text to match.
  defp text_query(text) do
    text
    |> words()
    |> Enum.reduce(from(t in Tidbit, where: t.deleted == false), fn word, query ->
      body =
        dynamic(
          [t],
          fragment(
            """
            (CASE WHEN json_valid(?) THEN
               CASE json_type(?)
                 WHEN 'text' THEN json_extract(?, '$')
                 WHEN 'object' THEN
                   (CASE WHEN json_type(?, '$.name') = 'text' THEN json_extract(?, '$.name') ELSE '' END)
                   || char(10) ||
                   (CASE WHEN json_type(?, '$.description') = 'text' THEN json_extract(?, '$.description') ELSE '' END)
               END
             ELSE ? END)
            """,
            t.data,
            t.data,
            t.data,
            t.data,
            t.data,
            t.data,
            t.data,
            t.data
          )
        )

      title_holds = holds_any(dynamic([t], t.title), word)
      body_holds = holds_any(body, word)
      from(t in query, where: ^dynamic([t], ^title_holds or ^body_holds))
    end)
  end

  # Title matches first: a tidbit whose title holds every word. Text with no
  # word orders by title alone: its `dynamic(true)` would reach SQLite as
  # `ORDER BY 1`, which sorts by the first column (the uuid), not a constant.
  defp text_order(query, text) do
    case words(text) do
      [] ->
        from(t in query, order_by: [asc: t.title])

      [first | rest] ->
        title_holds_all =
          Enum.reduce(rest, holds_any(dynamic([t], t.title), first), fn word, acc ->
            title_holds = holds_any(dynamic([t], t.title), word)
            dynamic([t], ^acc and ^title_holds)
          end)

        whole = String.trim(text)
        title_is = holds_any(dynamic([t], t.title), forms(whole, :equal))
        title_starts = holds_any(dynamic([t], t.title), forms(whole, :prefix))
        title_holds_whole = holds_any(dynamic([t], t.title), forms(whole, :substring))

        from(t in query,
          order_by: ^[
            desc: title_is,
            desc: title_starts,
            desc: title_holds_whole,
            desc: title_holds_all,
            asc: :title
          ]
        )
    end
  end

  # A query word: its LIKE pattern and the letters LIKE would not fold.
  # SQLite's LIKE folds case for A–Z only (Merlinex F-131: `ünïcödé` missed
  # "Ünïcödé"), so each other letter with a one-letter other case goes into
  # the pattern lower-cased, and `holds/2` lowers that letter (and only it)
  # in the column with `replace` before the LIKE. A letter whose case change
  # is not one letter each way (`ß`/`SS`, `İ`) stays as typed and matches
  # exactly, as before.
  #
  # A query's words are split at whitespace, except that a balanced `"…"`
  # standing as its own word (a space or the query's edge on either side)
  # is one phrase: the text between the quotes, spaces included, matched as
  # one substring with the quotes dropped (Merlinex F-130, Q-016 A:
  # `"garden shed"` finds "Project: garden shed"). A lone or unbalanced `"`,
  # or one inside a word (`said"hi"`), stays a character to find.
  #
  # A word is a list of forms, any of which may match: its composed (NFC)
  # and its decomposed (NFD) Unicode form when they differ (Merlinex F-336:
  # `école` pasted as `e` + U+0301 found nothing stored as `é`, and the other
  # way round). Stored text is not changed; the query looks for both.
  defp words(text) do
    ~r/(?<!\S)"([^"]*\S[^"]*)"(?!\S)|(\S+)/u
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(fn
      [phrase] -> forms(phrase, :substring)
      ["", plain] -> forms(plain, :substring)
    end)
  end

  # `shape` places the text in the title or body: anywhere (`:substring`,
  # a query word), at the start (`:prefix`) or as all of it (`:equal`); the
  # last two only rank a search's results (Merlinex F-439: "Shed: r" listed
  # "Shed: frame" before "Shed: roof").
  defp forms(text, shape) do
    [String.normalize(text, :nfc), String.normalize(text, :nfd)]
    |> Enum.uniq()
    |> Enum.map(&word(&1, shape))
  end

  defp word(text, shape) do
    {chars, folds} =
      text
      |> String.codepoints()
      |> Enum.map_reduce(MapSet.new(), fn char, folds ->
        case fold(char) do
          {upper, lower} -> {lower, MapSet.put(folds, {upper, lower})}
          nil -> {char, folds}
        end
      end)

    {like_shape(escape_like(Enum.join(chars)), shape), Enum.sort(folds)}
  end

  defp like_shape(escaped, :substring), do: "%" <> escaped <> "%"
  defp like_shape(escaped, :prefix), do: escaped <> "%"
  defp like_shape(escaped, :equal), do: escaped

  defp fold(<<c::utf8>>) when c < 128, do: nil

  defp fold(char) do
    lower = String.downcase(char)
    upper = String.upcase(char)

    if lower != upper and String.length(lower) == 1 and String.length(upper) == 1 and
         String.downcase(upper) == lower and String.upcase(lower) == upper do
      {upper, lower}
    end
  end

  # `column` holds one of the word's forms.
  defp holds_any(column, [form | others]) do
    Enum.reduce(others, holds(column, form), fn other, acc ->
      other_holds = holds(column, other)
      dynamic([t], ^acc or ^other_holds)
    end)
  end

  # `column` holds the word: the word's non-ASCII letters lowered in it,
  # then LIKE (which folds A–Z itself).
  defp holds(column, {pattern, folds}) do
    folded =
      Enum.reduce(folds, column, fn {upper, lower}, acc ->
        dynamic(fragment("replace(?, ?, ?)", ^acc, ^upper, ^lower))
      end)

    dynamic(fragment("? LIKE ? ESCAPE '\\'", ^folded, ^pattern))
  end

  defp escape_like(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))

  # ── Writes ─────────────────────────────────────────────────────────────

  @doc "Create a new tidbit from a %TidBit{} struct."
  def create(%TidBit{} = tidbit) do
    with_busy_retry(fn ->
      Repo.transaction(fn ->
        row = to_row(tidbit)
        {:ok, _} = Repo.insert(row)
        :ok = save_tags(tidbit.uuid, tidbit.tags || [])
        :ok = save_links(tidbit.uuid, tidbit.links || [])
        :ok = maybe_save_agent_history(tidbit)
        hydrate(row)
      end)
    end)
  end

  @doc """
  Update a tidbit. Writes the canonical fields (title/data/meta/etc) to the
  tidbits row, replaces tags + links. For agents, also persists the in-memory
  history list into the dedicated `agent_history` table so that post-reload
  hydration sees everything the running agent accumulated.
  """
  def update(%TidBit{} = tidbit) do
    with_busy_retry(fn ->
      Repo.transaction(fn ->
        row = to_row(tidbit) |> Map.put(:modified, now_iso8601())

        # For agents, strip the heavy fields from data before saving
        row = if tidbit.data |> agent_data?() do
          sanitized = sanitize_agent_data(tidbit.data)
          %{row | data: Jason.encode!(sanitized)}
        else
          row
        end

        case Repo.get(Tidbit, tidbit.uuid) do
          nil ->
            {:ok, _} = Repo.insert(row)
          existing ->
            existing |> Ecto.Changeset.change(Map.from_struct(row) |> Map.drop([:__meta__, :uuid])) |> Repo.update!()
        end

        :ok = save_tags(tidbit.uuid, tidbit.tags || [])
        :ok = save_links(tidbit.uuid, tidbit.links || [])
        :ok = maybe_save_agent_history(tidbit)
        get!(tidbit.uuid)
      end)
    end)
  end

  # For an agent tidbit, mirror the in-memory history list into the
  # `agent_history` table. Uses delete-all-then-insert for simplicity — history
  # is capped at @max_history_entries by the runtime, so this is ~30 rows.
  defp maybe_save_agent_history(%TidBit{uuid: uuid, data: %Agent{history: history}})
       when is_list(history) do
    save_agent_history(uuid, history)
  end
  defp maybe_save_agent_history(%TidBit{uuid: uuid, data: %V03Agent{history: history}})
       when is_list(history) do
    save_agent_history(uuid, history)
  end
  defp maybe_save_agent_history(_), do: :ok

  defp save_agent_history(agent_uuid, history) when is_list(history) do
    Repo.delete_all(from(h in AgentHistory, where: h.agent_uuid == ^agent_uuid))

    rows =
      history
      |> Enum.map(fn entry -> history_entry_to_row(agent_uuid, entry) end)
      |> Enum.reject(&is_nil/1)

    if rows != [], do: Repo.insert_all(AgentHistory, rows)
    :ok
  end

  defp history_entry_to_row(agent_uuid, entry) when is_map(entry) do
    get = fn key -> Map.get(entry, key) || Map.get(entry, to_string(key)) end

    %{
      agent_uuid: agent_uuid,
      phase: to_string(get.(:phase) || ""),
      cycle_num: get.(:cycle_num) || 0,
      summary: to_string_or_empty(get.(:summary)),
      notes: to_string_or_empty(get.(:notes)),
      input: Jason.encode!(get.(:input) || %{}),
      output: Jason.encode!(get.(:output) || %{}),
      steps: Jason.encode!(get.(:steps) || []),
      step_timings: Jason.encode!(get.(:step_timings) || %{}),
      run_id: to_string_or_empty(get.(:run_id)),
      timestamp: to_string(get.(:timestamp) || now_iso8601())
    }
  end
  defp history_entry_to_row(_, _), do: nil

  defp to_string_or_empty(nil), do: ""
  defp to_string_or_empty(s), do: to_string(s)

  # SQLite can return "Database busy" when multiple writers contend for the
  # same db file. Retry with exponential backoff rather than crashing the
  # caller. Agents especially hit this during parallel boot.
  @busy_retries 5
  @busy_initial_delay_ms 20
  defp with_busy_retry(fun, attempt \\ 1) do
    try do
      fun.()
    rescue
      e in Exqlite.Error ->
        if busy_error?(e) and attempt <= @busy_retries do
          delay = @busy_initial_delay_ms * :math.pow(2, attempt - 1) |> round()
          jitter = :rand.uniform(delay)
          Process.sleep(delay + jitter)
          with_busy_retry(fun, attempt + 1)
        else
          reraise e, __STACKTRACE__
        end
    end
  end

  defp busy_error?(%Exqlite.Error{message: msg}) when is_binary(msg) do
    String.contains?(msg, "busy") or String.contains?(msg, "locked")
  end
  defp busy_error?(_), do: false

  @doc "Soft-delete a tidbit."
  def delete(%TidBit{uuid: uuid}), do: delete(uuid)
  def delete(uuid) when is_binary(uuid) do
    case Repo.get(Tidbit, uuid) do
      nil -> {:error, :not_found}
      row ->
        row
        |> Ecto.Changeset.change(deleted: true, deleted_at: now_iso8601())
        |> Repo.update()
    end
  end

  # ── Hydration: row → %TidBit{} ─────────────────────────────────────────

  defp hydrate(%Tidbit{} = row) do
    [tidbit] = hydrate_all([row])
    tidbit
  end

  # Hydrates a row set with one query each for tags, links, backlinks and the
  # titles at the links' other ends (in chunks that keep under SQLite's bound
  # on query parameters), however many rows: per-row queries made `all/1`
  # cost 3-4 queries a tidbit (Merlinex M-65). Each tidbit's tags come in tag
  # order and its links and backlinks in the order they were stored, as the
  # one-tidbit queries this replaced returned them.
  defp hydrate_all([]), do: []

  defp hydrate_all(rows) do
    uuids = Enum.map(rows, & &1.uuid)

    tags =
      uuids
      |> in_chunks(fn chunk ->
        from(tg in Tag,
          where: tg.tidbit_uuid in ^chunk,
          order_by: [tg.tidbit_uuid, tg.tag],
          select: {tg.tidbit_uuid, tg.tag}
        )
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    link_rows =
      uuids
      |> in_chunks(fn chunk -> from(l in Link, where: l.from_uuid in ^chunk, order_by: fragment("rowid")) end)
      |> Enum.group_by(& &1.from_uuid)

    backlink_rows =
      uuids
      |> in_chunks(fn chunk -> from(l in Link, where: l.to_uuid in ^chunk, order_by: fragment("rowid")) end)
      |> Enum.group_by(& &1.to_uuid)

    title_map = link_titles(rows, link_rows, backlink_rows)

    Enum.map(rows, fn row ->
      build_tidbit(
        row,
        Map.get(tags, row.uuid, []),
        Map.get(link_rows, row.uuid, []),
        Map.get(backlink_rows, row.uuid, []),
        title_map
      )
    end)
  end

  # The title of every tidbit at the other end of a link: the rows' own,
  # and one query for the ones outside the row set (deleted ones included).
  defp link_titles(rows, link_rows, backlink_rows) do
    own = Map.new(rows, &{&1.uuid, &1.title})

    others =
      (Enum.flat_map(link_rows, fn {_, ls} -> Enum.map(ls, & &1.to_uuid) end) ++
         Enum.flat_map(backlink_rows, fn {_, ls} -> Enum.map(ls, & &1.from_uuid) end))
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(own, &1))

    others
    |> in_chunks(fn chunk -> from(t in Tidbit, where: t.uuid in ^chunk, select: {t.uuid, t.title}) end)
    |> Map.new()
    |> Map.merge(own)
  end

  @in_chunk 500

  defp in_chunks([], _query), do: []

  defp in_chunks(uuids, query) do
    uuids
    |> Enum.chunk_every(@in_chunk)
    |> Enum.flat_map(&Repo.all(query.(&1)))
  end

  defp build_tidbit(%Tidbit{} = row, tags, link_rows, backlink_rows, title_map) do
    # API contract: links/backlinks are `[%{uuid, title, kind, created}]`.
    # `uuid` and `title` are the other end (what LinkSync and the renderer
    # expect); `kind` is what the edge means ("" when untyped) and must ride
    # along, because `save_links/2` rewrites a tidbit's links from this list on
    # every save. Outgoing links name their `to_uuid`, backlinks their
    # `from_uuid`.
    links =
      Enum.map(link_rows, fn l ->
        %{uuid: l.to_uuid, title: Map.get(title_map, l.to_uuid), kind: l.kind || "", created: l.created}
      end)

    backlinks =
      Enum.map(backlink_rows, fn l ->
        %{uuid: l.from_uuid, title: Map.get(title_map, l.from_uuid), kind: l.kind || "", created: l.created}
      end)

    # parse_type/2 is the single source of truth for mapping the stored type
    # token back to a canonical TidBit.type list + an optional struct module.
    # Legacy rows (pre-Doctor) with tokens like "agent"/"project"/"collection"
    # are mapped using tag heuristics; new rows use the explicit "struct:<module>"
    # form written by to_row/1 post-fix.
    {type_list, struct_module} = parse_type(row.type, tags)

    raw_data = decode_json_data(row.data)
    data =
      cond do
        struct_module == nil -> raw_data
        struct_module == Agent -> hydrate_agent_data(row.uuid, rebuild_agent(raw_data))
        struct_module == V03Agent -> hydrate_v03_agent_data(row.uuid, rebuild_v03_agent(raw_data))
        true -> rebuild_struct(struct_module, raw_data)
      end

    %TidBit{
      uuid: row.uuid,
      title: if(row.title == "", do: nil, else: row.title),
      type: type_list,
      data: data,
      meta: decode_meta(row.meta),
      history: decode_history(row.history),
      status: row.status,
      created: row.created,
      modified: row.modified,
      creator: row.creator,
      modifier: row.modifier,
      tags: tags,
      links: links,
      backlinks: backlinks,
      deleted?: row.deleted,
      deleted_at: row.deleted_at
    }
  end

  # ── Type encode/decode (canonical form) ────────────────────────────────
  #
  # The `type` column stores a single string token. Encoding:
  #
  #   ["struct", Mod]           → "struct:" <> Atom.to_string(Mod)
  #   ["external", subtype]     → "external:" <> subtype
  #   ["text"] / "text"         → "text"
  #
  # parse_type/2 is the inverse. It also recognises legacy migration tokens
  # ("agent", "collection", "project") for rows that haven't been rewritten
  # by the Doctor yet, using tags to disambiguate V01 vs V02.
  #
  # Returns {type_list_for_tidbit_struct, struct_module_or_nil}.

  @legacy_text_type nil

  defp parse_type(nil, _tags), do: {["text"], @legacy_text_type}
  defp parse_type("", _tags), do: {["text"], @legacy_text_type}

  defp parse_type("struct:" <> mod_str, _tags) do
    case safe_to_module(mod_str) do
      nil -> {["text"], nil}
      mod -> {["struct", mod], mod}
    end
  end

  defp parse_type("external:" <> sub, _tags) when sub != "", do: {["external", sub], nil}

  # Legacy migration tokens — only written by the old migration tool before
  # this fix. Re-migrate via Memelex.Doctor to rewrite these into the
  # canonical "struct:<module>" form.
  defp parse_type("agent", _tags), do: {["struct", Agent], Agent}
  defp parse_type("collection", _tags), do: {["struct", CollectionV1], CollectionV1}

  defp parse_type("project", tags) do
    if "project_v2" in tags do
      {["struct", ProjectV2], ProjectV2}
    else
      {["struct", ProjectV1], ProjectV1}
    end
  end

  # "struct" with no module — older runtime write path stored just "struct"
  # and dropped the module entirely. Fall back to tag heuristics.
  defp parse_type("struct", tags), do: parse_type_from_tags(tags)

  defp parse_type(other, _tags) when is_binary(other), do: {[other], nil}

  # Last-resort tag-based inference for rows where the type column is useless.
  defp parse_type_from_tags(tags) do
    cond do
      "project_v2" in tags -> {["struct", ProjectV2], ProjectV2}
      "my_projects" in tags -> {["struct", ProjectV1], ProjectV1}
      "my_collections" in tags -> {["struct", CollectionV1], CollectionV1}
      "my_agents" in tags -> {["struct", Agent], Agent}
      true -> {["struct"], nil}
    end
  end

  defp safe_to_module(str) when is_binary(str) do
    # Module atom strings in wiki.db are always the "Elixir." prefixed form.
    str = if String.starts_with?(str, "Elixir."), do: str, else: "Elixir." <> str
    try do
      String.to_existing_atom(str)
    rescue
      ArgumentError -> nil
    end
  end

  defp decode_json_data(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, decoded} -> decoded
      _ -> json
    end
  end
  defp decode_json_data(other), do: other

  # ── Struct rebuild dispatch ────────────────────────────────────────────
  #
  # Jason.decode returns string-keyed maps. We know the struct module; rebuild
  # the corresponding struct with the right fields. Specialised rebuilders
  # handle atom-valued fields (status, priority, loop_phase, etc.); anything
  # else falls through to generic_rebuild which just coerces field names.

  defp rebuild_struct(Agent, map), do: rebuild_agent(map)
  defp rebuild_struct(V03Agent, map), do: rebuild_v03_agent(map)
  defp rebuild_struct(ProjectV2, map), do: rebuild_project_v2(map)
  defp rebuild_struct(ProjectV1, map), do: generic_rebuild(ProjectV1, map)
  defp rebuild_struct(CollectionV1, map), do: generic_rebuild(CollectionV1, map)
  defp rebuild_struct(mod, map) when is_atom(mod), do: generic_rebuild(mod, map)

  # `Code.ensure_loaded?/1` first: test and dev load modules lazily, and
  # `function_exported?/3` is false for a module nothing has loaded yet, so a
  # fresh boot read every stored struct back as a plain map (Merlinex F-141).
  defp generic_rebuild(mod, map) when is_map(map) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :__struct__, 0) do
      fields =
        Enum.reduce(map, %{}, fn {k, v}, acc ->
          case safe_existing_atom(k) do
            nil -> acc
            key -> Map.put(acc, key, v)
          end
        end)

      struct(mod, fields)
    else
      map
    end
  end
  defp generic_rebuild(_mod, other), do: other

  @atom_fields ~w(status loop_phase)
  @list_fields ~w(percepts plans results evaluation history chat_history notes goals)
  @int_fields ~w(chat_read_index)
  @string_fields ~w(name work_collection_uuid pending_question sit_rep sit_rep_updated_at)
  @bool_fields ~w(awaiting_user_reply)

  defp rebuild_agent(map) do
    fields =
      Enum.reduce(map, %{}, fn {k, v}, acc ->
        cond do
          k in @atom_fields and is_binary(v) and v != "" ->
            Map.put(acc, String.to_atom(k), String.to_atom(v))
          k in @atom_fields and is_atom(v) ->
            Map.put(acc, String.to_atom(k), v)
          k in @atom_fields ->
            acc  # nil or empty — leave at struct default
          k in @list_fields -> Map.put(acc, String.to_atom(k), List.wrap(v))
          k == "config" -> Map.put(acc, :config, restore_config(v))
          k == "run_policy" -> Map.put(acc, :run_policy, atomize_keys(v))
          k == "plan_state" -> Map.put(acc, :plan_state, v || %{})
          k == "chat_state" -> Map.put(acc, :chat_state, v || %{})
          k in @int_fields -> Map.put(acc, String.to_atom(k), v || 0)
          k in @string_fields -> Map.put(acc, String.to_atom(k), v)
          k in @bool_fields -> Map.put(acc, String.to_atom(k), v || false)
          true -> acc  # ignore unknown fields
        end
      end)

    struct(Agent, fields)
  end

  # ── V03 Agent rebuild ──
  #
  # V03 has a meaningfully different shape from V01:
  # - `runtime` is an embedded `%Memelex.Agents.Runtime{}` struct (was just
  #   `loop_phase` field on V01)
  # - `chat` is a map %{history, read_index} (was two flat fields)
  # - `sit_rep` is a map %{text, updated_at} (was two flat fields)
  # - `working_memory` replaces `notes`, holds polymorphic typed entries
  # - `reflections` replaces `evaluation`
  #
  # JSON round-trip stringifies all atom keys, so we re-atomize on the way
  # back. The wiki.db is our own trusted data — String.to_atom usage here
  # is bounded by the V03.Agent struct's known field set.

  @v03_atom_fields ~w(status)
  @v03_list_fields ~w(percepts plans results reflections history goals)
  @v03_string_fields ~w(name)

  defp rebuild_v03_agent(map) do
    fields =
      Enum.reduce(map, %{}, fn {k, v}, acc ->
        cond do
          k in @v03_atom_fields and is_binary(v) and v != "" ->
            Map.put(acc, String.to_atom(k), String.to_atom(v))
          k in @v03_atom_fields and is_atom(v) ->
            Map.put(acc, String.to_atom(k), v)
          k in @v03_atom_fields ->
            acc
          k in @v03_list_fields ->
            Map.put(acc, String.to_atom(k), List.wrap(v))
          k in @v03_string_fields ->
            Map.put(acc, String.to_atom(k), v)
          k == "config" ->
            Map.put(acc, :config, restore_config(v))
          k == "run_policy" ->
            Map.put(acc, :run_policy, atomize_keys(v))
          k == "chat" ->
            Map.put(acc, :chat, rebuild_v03_chat(v))
          k == "runtime" ->
            Map.put(acc, :runtime, rebuild_v03_runtime(v))
          # Legacy V03 fields that no longer exist on the struct (sit_rep,
          # working_memory). Silently dropped — their content (if any) lives
          # in tidbit history; current state moves to the notebook tidbit.
          k in ~w(sit_rep working_memory) -> acc
          true ->
            acc  # ignore unknown fields
        end
      end)

    struct(V03Agent, fields)
  end

  defp rebuild_v03_chat(nil), do: %{history: [], read_index: 0}
  defp rebuild_v03_chat(m) when is_map(m) do
    %{
      history: Map.get(m, "history", []) || [],
      read_index: Map.get(m, "read_index", 0) || 0
    }
  end

  # Reconstruct the in-process Runtime struct from its persisted JSON form.
  # String keys → atom keys (the struct's known field set is bounded), and
  # known atom-valued fields (execution_status, step_phase, etc.) get
  # their atom values restored.
  @runtime_atom_value_fields ~w(execution_status play_speed step_phase)

  defp rebuild_v03_runtime(nil), do: %AgentRuntime{}
  defp rebuild_v03_runtime(m) when is_map(m) do
    fields =
      Enum.reduce(m, %{}, fn {k, v}, acc ->
        cond do
          not is_binary(k) -> acc

          k in @runtime_atom_value_fields and is_binary(v) and v != "" ->
            Map.put(acc, String.to_atom(k), String.to_atom(v))

          true ->
            atom_key = safe_existing_atom(k)
            if atom_key, do: Map.put(acc, atom_key, v), else: acc
        end
      end)

    struct(AgentRuntime, fields)
  end

  # Convert string keys to atoms (for run_policy which the behaviour expects as atom keys).
  # The wiki.db is our own trusted data, so String.to_atom is safe here —
  # the atom set is bounded by the agent schema.
  defp atomize_keys(nil), do: %{}
  defp atomize_keys(m) when is_map(m) do
    Map.new(m, fn {k, v} ->
      k = if is_binary(k), do: String.to_atom(k), else: k
      v = if is_binary(v), do: String.to_atom(v), else: v
      {k, v}
    end)
  end

  # Restore the agent config after JSON roundtrip. The tricky part is the `mfa`
  # field: it's a tuple `{Module, :start_link, [args]}` in the in-memory form,
  # but JSON encodes tuples as lists and atoms as strings. Reverse that.
  defp restore_config(nil), do: %{}
  defp restore_config(config) when is_map(config) do
    case Map.get(config, "mfa") do
      [mod_str, fun_str, args] when is_binary(mod_str) and is_binary(fun_str) ->
        mfa = {
          String.to_atom("Elixir." <> String.trim_leading(mod_str, "Elixir.")),
          String.to_atom(fun_str),
          args
        }
        Map.put(config, "mfa", mfa)

      _ ->
        config
    end
  end

  @project_v2_atom_value_fields ~w(status health priority)

  defp rebuild_project_v2(data) when is_map(data) do
    fields =
      Enum.reduce(data, %{}, fn {k, v}, acc ->
        cond do
          not is_binary(k) ->
            acc

          k in @project_v2_atom_value_fields and is_binary(v) and v != "" ->
            Map.put(acc, String.to_atom(k), String.to_atom(v))

          true ->
            key = safe_existing_atom(k)
            if key, do: Map.put(acc, key, v), else: acc
        end
      end)

    struct(ProjectV2, fields)
  end

  defp safe_existing_atom(str) do
    try do
      String.to_existing_atom(str)
    rescue
      ArgumentError -> nil
    end
  end

  defp decode_meta(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, [m]} when is_map(m) -> [m]
      {:ok, m} when is_map(m) -> [m]
      _ -> []
    end
  end
  defp decode_meta(_), do: []

  defp hydrate_agent_data(agent_uuid, %Agent{name: name} = agent) do
    # Runtime convention is newest-first — agent_behaviour.ex prepends entries
    # via `[entry | history]`. Keep the same order here so that post-reload
    # appends don't interleave with reversed disk entries.
    history = from(h in AgentHistory,
      where: h.agent_uuid == ^agent_uuid,
      order_by: [desc: h.timestamp],
      limit: 30
    )
    |> Repo.all()
    |> Enum.map(&history_row_to_map/1)

    chat_history = load_chat_for_agent(name, 50)

    %{agent | history: history, chat_history: chat_history}
  end
  defp hydrate_agent_data(_uuid, other), do: other

  # V03 equivalent of hydrate_agent_data: load history from the dedicated
  # AgentHistory table and chat from ChatMessage. V03 keeps chat under the
  # nested `:chat` map (not `:chat_history` flat), so we reach in there.
  defp hydrate_v03_agent_data(agent_uuid, %V03Agent{name: name} = agent) do
    history = from(h in AgentHistory,
      where: h.agent_uuid == ^agent_uuid,
      order_by: [desc: h.timestamp],
      limit: 30
    )
    |> Repo.all()
    |> Enum.map(&history_row_to_map/1)

    chat_history = load_chat_for_agent(name, 50)
    existing_chat = agent.chat || %{history: [], read_index: 0}
    new_chat = %{existing_chat | history: chat_history}

    %{agent | history: history, chat: new_chat}
  end
  defp hydrate_v03_agent_data(_uuid, other), do: other

  defp history_row_to_map(%AgentHistory{} = h) do
    %{
      "phase" => h.phase,
      "cycle_num" => h.cycle_num,
      "summary" => h.summary || "",
      "notes" => h.notes || "",
      "input" => Jason.decode!(h.input),
      "output" => Jason.decode!(h.output),
      "steps" => Jason.decode!(h.steps),
      "step_timings" => Jason.decode!(h.step_timings),
      "run_id" => h.run_id,
      "timestamp" => h.timestamp
    }
  end

  defp load_chat_for_agent(agent_name, limit) when is_binary(agent_name) do
    # Derive the member tag from the agent's display name. This matches the
    # convention used by the migration script and the chat module.
    tag = agent_name
      |> String.replace(~r/^Agent[:\s]+/i, "")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9_]/, "")

    member_str = "agent:" <> tag

    from(m in ChatMessage,
      join: cm in "chat_channel_members", on: cm.channel_id == m.channel_id,
      where: cm.member == ^member_str,
      order_by: [desc: m.timestamp],
      limit: ^limit
    )
    |> Repo.all()
    |> Enum.map(&chat_row_to_map/1)
    |> Enum.reverse()
  end
  defp load_chat_for_agent(_, _), do: []

  defp chat_row_to_map(%ChatMessage{} = m) do
    %{
      "id" => m.id,
      "sender" => m.sender,
      "role" => sender_to_role(m.sender),
      "content" => m.content,
      "timestamp" => m.timestamp,
      "metadata" => Jason.decode!(m.metadata)
    }
  end

  defp sender_to_role("owner"), do: "user"
  defp sender_to_role("system"), do: "system"
  defp sender_to_role("agent:" <> _), do: "assistant"
  defp sender_to_role(_), do: "user"

  # ── Conversion: %TidBit{} → row ────────────────────────────────────────

  defp to_row(%TidBit{} = t) do
    %Tidbit{
      uuid: t.uuid,
      title: t.title || "",
      type: encode_type(t.type, t.data),
      data: encode_data(t.data),
      meta: encode_meta(t.meta),
      history: encode_history(t.history),
      status: t.status,
      created: to_iso(t.created) || now_iso8601(),
      modified: to_iso(t.modified),
      creator: to_string_or_nil(t.creator),
      modifier: to_string_or_nil(t.modifier),
      deleted: t.deleted? || false,
      deleted_at: t.deleted_at
    }
  end

  # Canonical type encoding for the `type` column. See parse_type/2 for the
  # inverse. Must stay in sync with Mix.Tasks.Memex.MigrateToSqlite.normalize_type/1.
  #
  # Priority: if the data is already a known struct, its module is the source
  # of truth — this catches cases where the caller forgets to set `type:` and
  # relies on struct identity (e.g. agent behaviour saving via Wiki.update).
  defp encode_type(_type_hint, %mod{}) when is_atom(mod), do: "struct:" <> Atom.to_string(mod)
  defp encode_type(nil, _data), do: "text"
  defp encode_type("", _data), do: "text"
  defp encode_type([], _data), do: "text"
  defp encode_type(type, _data) when is_binary(type), do: type
  defp encode_type(["struct", mod], _data) when is_atom(mod), do: "struct:" <> Atom.to_string(mod)
  defp encode_type(["struct", mod_str], _data) when is_binary(mod_str), do: "struct:" <> mod_str
  defp encode_type(["external", sub], _data) when is_binary(sub), do: "external:" <> sub
  defp encode_type(["external", sub], _data) when is_atom(sub), do: "external:" <> Atom.to_string(sub)
  defp encode_type([first | _], _data) when is_binary(first), do: first
  defp encode_type([first | _], _data) when is_atom(first), do: Atom.to_string(first)
  defp encode_type(other, _data), do: to_string(other)

  defp encode_data(%Agent{} = a), do: Jason.encode!(sanitize_agent_data(a))
  defp encode_data(%V03Agent{} = a), do: Jason.encode!(sanitize_agent_data(a))
  defp encode_data(%_{} = struct), do: Jason.encode!(Map.from_struct(struct))
  defp encode_data(data) when is_binary(data), do: Jason.encode!(data)
  defp encode_data(data) when is_map(data) or is_list(data), do: Jason.encode!(data)
  defp encode_data(nil), do: "{}"
  defp encode_data(other), do: Jason.encode!(inspect(other))

  defp encode_meta(nil), do: "{}"
  defp encode_meta([]), do: "{}"
  defp encode_meta([m]) when is_map(m), do: Jason.encode!(m)
  defp encode_meta(m) when is_map(m), do: Jason.encode!(m)
  defp encode_meta(other), do: Jason.encode!(other)

  defp encode_history(nil), do: "[]"
  defp encode_history([]), do: "[]"
  defp encode_history(list) when is_list(list), do: Jason.encode!(Enum.map(list, &normalize_history_entry/1))
  defp encode_history(other), do: Jason.encode!(other)

  defp normalize_history_entry(entry) when is_map(entry) do
    Enum.into(entry, %{}, fn
      {k, %DateTime{} = dt} -> {k, DateTime.to_iso8601(dt)}
      {k, v} -> {k, v}
    end)
  end
  defp normalize_history_entry(other), do: other

  defp decode_history(nil), do: []
  defp decode_history(""), do: []
  defp decode_history(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, list} when is_list(list) -> Enum.map(list, &atomize_history_keys/1)
      _ -> []
    end
  end
  defp decode_history(_), do: []

  defp atomize_history_keys(entry) when is_map(entry) do
    Enum.into(entry, %{}, fn
      {k, v} when is_binary(k) ->
        case safe_existing_atom(k) do
          nil -> {k, v}
          atom -> {atom, v}
        end
      pair -> pair
    end)
  end
  defp atomize_history_keys(other), do: other

  # Strip heavy fields (chat_history, history) before saving the agent's data column.
  # These live in their own tables and would be silently overwritten otherwise.
  # Also normalise tuples in config (notably the MFA tuple) into lists,
  # since Jason can't encode tuples and the agent_config/1 reader accepts
  # either shape and re-tuples on load.
  defp sanitize_agent_data(%Agent{} = agent) do
    %{agent | chat_history: [], history: []}
    |> Map.from_struct()
    |> jsonify_tuples()
  end
  # V03: chat is %{history, read_index}; strip nested history and the top-level
  # history list — both live in their own tables (ChatMessage, AgentHistory).
  defp sanitize_agent_data(%V03Agent{} = agent) do
    new_chat = %{(agent.chat || %{history: [], read_index: 0}) | history: []}
    %{agent | chat: new_chat, history: []}
    |> Map.from_struct()
    |> jsonify_tuples()
  end
  defp sanitize_agent_data(other), do: other

  # Recursively convert tuples to lists in a value tree. Jason has no
  # default encoder for tuples; agent config uses MFA tuples that round-
  # trip fine through lists thanks to agent_config/1's flexible read.
  defp jsonify_tuples(value) when is_tuple(value), do: value |> Tuple.to_list() |> jsonify_tuples()
  defp jsonify_tuples(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {k, jsonify_tuples(v)} end)
  defp jsonify_tuples(list) when is_list(list), do: Enum.map(list, &jsonify_tuples/1)
  defp jsonify_tuples(other), do: other

  defp agent_data?(%Agent{}), do: true
  defp agent_data?(%V03Agent{}), do: true
  defp agent_data?(_), do: false

  defp to_iso(nil), do: nil
  defp to_iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp to_iso(s) when is_binary(s), do: s
  defp to_iso(other), do: to_string(other)

  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(s), do: to_string(s)

  defp now_iso8601, do: DateTime.utc_now() |> DateTime.to_iso8601()

  # ── Tag management ─────────────────────────────────────────────────────

  defp save_tags(uuid, tags) do
    Repo.delete_all(from(tg in Tag, where: tg.tidbit_uuid == ^uuid))

    # Dedupe at the persistence boundary — the UNIQUE(tidbit_uuid, tag) schema
    # constraint says tag lists are sets, so normalise to a set on write.
    rows = tags
      |> Enum.map(&to_string/1)
      |> Enum.uniq()
      |> Enum.map(fn tag -> %{tidbit_uuid: uuid, tag: tag} end)

    if rows != [], do: Repo.insert_all(Tag, rows)
    :ok
  end

  # Replaces every outgoing link of `uuid` with `links`. A link is identified
  # by its target and kind, so the same pair may be joined by several kinds
  # (a subtask that also mentions its parent). Rewriting keeps each surviving
  # link's `created` time, and skips what the table can't hold rather than
  # failing the whole save: a repeat (UNIQUE from/to/kind) and a target that
  # doesn't exist (the foreign keys), such as a mistyped memex:// uuid in a body.
  defp save_links(uuid, links) do
    existing_created =
      from(l in Link, where: l.from_uuid == ^uuid, select: {{l.to_uuid, l.kind}, l.created})
      |> Repo.all()
      |> Map.new()

    wanted =
      links
      |> Enum.map(fn link -> {{link_target(link), to_string(link_field(link, :kind) || "")}, link} end)
      |> Enum.filter(fn {{to_uuid, _kind}, _link} -> is_binary(to_uuid) and to_uuid != "" end)
      |> Enum.uniq_by(fn {edge, _link} -> edge end)

    targets = wanted |> Enum.map(fn {{to_uuid, _kind}, _link} -> to_uuid end) |> Enum.uniq()

    existing_targets =
      if targets == [] do
        MapSet.new()
      else
        from(t in Tidbit, where: t.uuid in ^targets, select: t.uuid) |> Repo.all() |> MapSet.new()
      end

    {rows, missing} =
      Enum.split_with(wanted, fn {{to_uuid, _kind}, _link} ->
        MapSet.member?(existing_targets, to_uuid)
      end)

    if missing != [] do
      Logger.debug(
        "WikiSqlite: #{uuid} links to tidbits that don't exist, not stored: " <>
          inspect(Enum.map(missing, fn {{to_uuid, _kind}, _link} -> to_uuid end))
      )
    end

    rows =
      Enum.map(rows, fn {{to_uuid, kind} = edge, link} ->
        created = link_field(link, :created) || Map.get(existing_created, edge) || now_iso8601()
        %{from_uuid: uuid, to_uuid: to_uuid, kind: kind, created: to_string(created)}
      end)

    Repo.delete_all(from(l in Link, where: l.from_uuid == ^uuid))
    if rows != [], do: Repo.insert_all(Link, rows)
    :ok
  end

  defp link_target(link) do
    case link do
      %{to_uuid: u} -> u
      %{"to_uuid" => u} -> u
      %{uuid: u} -> u
      %{"uuid" => u} -> u
      _ -> nil
    end
  end

  defp link_field(link, key) when is_map(link) do
    Map.get(link, key) || Map.get(link, Atom.to_string(key))
  end

  defp link_field(_link, _key), do: nil
end
