# SQLite Refactor Plan

## Why

The current memex stores everything as one giant `tidbit-db.json` file:
- Every write serializes the entire wiki and rewrites the file
- No transactions, no atomicity per-tidbit
- Silent failures when the modify chain has no matching clause (we hit this with chat persistence)
- Unbounded growth: agent chat_history and history get serialized on every save
- Concurrent writes race
- No real indexing — tag lookups are linear scans
- Errors get swallowed by `Wormhole.capture` with no caller feedback

SQLite gives us:
- Per-row atomic writes (touching one chat message doesn't re-serialize 50k other tidbits)
- Real transactions
- Indexed lookups (tag queries become O(log n))
- Schema enforcement (with JSON columns where flexibility is needed)
- WAL mode for concurrent reads
- Loud errors instead of silent corruption

## Schema

Core idea: **TidBit stays as the unified concept**, but anything that grows unbounded inside a tidbit (chat_history, history, notes, goals) gets its own table with a foreign key.

### Core Tables

```sql
-- Every tidbit (agent, text, todo, journal entry, project, collection, etc.)
CREATE TABLE tidbits (
  uuid        TEXT PRIMARY KEY,
  title       TEXT NOT NULL,
  type        TEXT NOT NULL,           -- 'text' | 'agent' | 'collection' | 'project' | 'todo' | ...
  data        TEXT NOT NULL DEFAULT '{}', -- JSON: type-specific fields
  meta        TEXT NOT NULL DEFAULT '{}', -- JSON: arbitrary metadata
  created     TEXT NOT NULL,           -- ISO8601
  modified    TEXT,                    -- ISO8601
  creator     TEXT,
  modifier    TEXT,
  deleted     INTEGER NOT NULL DEFAULT 0, -- boolean
  deleted_at  TEXT
);

CREATE INDEX idx_tidbits_type ON tidbits(type) WHERE deleted = 0;
CREATE INDEX idx_tidbits_modified ON tidbits(modified DESC) WHERE deleted = 0;

-- Tag many-to-many
CREATE TABLE tags (
  tidbit_uuid TEXT NOT NULL REFERENCES tidbits(uuid) ON DELETE CASCADE,
  tag         TEXT NOT NULL,
  PRIMARY KEY (tidbit_uuid, tag)
);

CREATE INDEX idx_tags_tag ON tags(tag);

-- Directional links between tidbits
CREATE TABLE links (
  from_uuid   TEXT NOT NULL REFERENCES tidbits(uuid) ON DELETE CASCADE,
  to_uuid     TEXT NOT NULL REFERENCES tidbits(uuid) ON DELETE CASCADE,
  kind        TEXT,                    -- nullable: 'reference', 'parent', 'mentions', etc.
  created     TEXT NOT NULL,
  PRIMARY KEY (from_uuid, to_uuid, kind)
);

CREATE INDEX idx_links_from ON links(from_uuid);
CREATE INDEX idx_links_to ON links(to_uuid);
```

### Agent-Specific Tables (extracted from the Agent struct)

These are the things that grow unbounded and shouldn't be in the agent's data JSON.

#### Chat — unified channel model

Everything is a channel. A 1:1 user↔Moneypenny chat is a channel with 2 members. A group conversation like `#household` is a channel with N members. Same code path for DMs, group chats, and inter-agent messages.

```sql
CREATE TABLE chat_channels (
  id            INTEGER PRIMARY KEY AUTOINCREMENT,
  name          TEXT,                  -- nullable: derived for DMs (e.g. "owner ↔ moneypenny")
  description   TEXT,
  created_at    TEXT NOT NULL,
  archived      INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE chat_channel_members (
  channel_id    INTEGER NOT NULL REFERENCES chat_channels(id) ON DELETE CASCADE,
  member        TEXT NOT NULL,         -- "agent:moneypenny", "owner", "system"
  joined_at     TEXT NOT NULL,
  PRIMARY KEY (channel_id, member)
);

CREATE TABLE chat_messages (
  id            INTEGER PRIMARY KEY AUTOINCREMENT,
  channel_id    INTEGER NOT NULL REFERENCES chat_channels(id) ON DELETE CASCADE,
  sender        TEXT NOT NULL,         -- "agent:moneypenny", "owner", "system", "external:slack:U123"
  content       TEXT NOT NULL,
  timestamp     TEXT NOT NULL,
  metadata      TEXT NOT NULL DEFAULT '{}' -- JSON: thread_id, in_reply_to, source_memex, content_type, tool_use, etc.
);

CREATE INDEX idx_chat_channel_time ON chat_messages(channel_id, timestamp DESC);
CREATE INDEX idx_chat_sender ON chat_messages(sender);
CREATE INDEX idx_channel_members_member ON chat_channel_members(member);
```

**Design notes:**

- **`sender` and `member` are strings using a `kind:id` convention.** `"owner"` for the human, `"agent:moneypenny"` for an agent, `"system"` for automated events, `"external:slack:U123"` for future external integrations. A small Elixir helper parses them:
  ```elixir
  def parse_sender("owner"), do: :owner
  def parse_sender("system"), do: :system
  def parse_sender("agent:" <> tag), do: {:agent, tag}
  def parse_sender("external:" <> rest), do: {:external, String.split(rest, ":")}
  ```

- **One row per message.** No duplication, no consistency issues. The conversation lives in the channel; both members see the same rows.

- **No `kind` column on channels** — a DM is just a channel with 2 members. The UI decides how to render based on member count.

- **`metadata` is a JSON dumping ground** for everything that doesn't need its own column: thread_id, in_reply_to, source_memex, content_type, tool_use details, attachments. If we never need to query on it, it doesn't deserve a column.

- **No `read_at` or `acted_on` columns.** Read state is split between two places:
  - **UI read markers** (unread badges) live in frontend localStorage — purely cosmetic, no DB.
  - **Agent processed markers** ("I've already perceived this message") live in the agent's `data` JSON as `chat_state: %{channel_id => %{last_processed_id: N}}`. One write per cycle, not per message.

- **Cross-memex** is supported via `metadata.source_memex` — null for now, ready for federation later.

#### Agent history (phase cycles)

```sql
CREATE TABLE agent_history (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  agent_uuid  TEXT NOT NULL REFERENCES tidbits(uuid) ON DELETE CASCADE,
  cycle_num   INTEGER NOT NULL,
  phase       TEXT NOT NULL,           -- 'perceive' | 'plan' | 'act' | 'adapt' | 'calibrate'
  summary     TEXT,
  notes       TEXT,
  input       TEXT NOT NULL DEFAULT '{}',  -- JSON
  output      TEXT NOT NULL DEFAULT '{}',  -- JSON
  steps       TEXT NOT NULL DEFAULT '[]',  -- JSON: serialized step results
  step_timings TEXT NOT NULL DEFAULT '{}', -- JSON: { step_id: ms }
  run_id      TEXT,                    -- groups all phases of one cycle
  timestamp   TEXT NOT NULL
);

CREATE INDEX idx_history_agent_time ON agent_history(agent_uuid, timestamp DESC);
CREATE INDEX idx_history_cycle ON agent_history(agent_uuid, cycle_num);
CREATE INDEX idx_history_run ON agent_history(run_id) WHERE run_id IS NOT NULL;
```

### What stays in the Agent struct's `data` JSON

These are bounded-size or rarely-queried fields — they live in the agent's data column, not in dedicated tables:

- `name`, `status`, `loop_phase`
- `config` (map)
- `run_policy` (map)
- `plan_state` (map)
- `percepts`, `plans`, `results`, `evaluation` — current cycle only, reset each cycle, small
- `notes` — scratchpad, capped at a few dozen entries, agent-local
- `goals` — handful per agent, agent-local
- `work_collection_uuid` — single ref

**Why notes/goals stay in JSON:**
- Bounded growth (agents prune notes; goals are deliberate, not chat-like)
- Always queried in the context of one agent — no cross-agent queries needed
- Mutating them is fine because the parent tidbit row is small and atomic
- Fewer tables = simpler schema, simpler migrations

If we ever need "show me all active goals across all agents", JSON1 functions handle it: `SELECT t.uuid, json_each.value FROM tidbits t, json_each(t.data, '$.goals') WHERE t.type = 'agent'`.

The data JSON for an agent becomes much smaller and more stable than today's blob. Only the unbounded heavy fields (chat, history) live in their own tables.

## API Compatibility

The existing `Memelex.My.Wiki` API stays the same — callers don't change. The wiki server hides the multi-table layout behind the same get/update/delete functions.

### Reads

`Memelex.My.Wiki.get(uuid)` returns a fully hydrated `%TidBit{}`. For agent tidbits:
1. SELECT from `tidbits`
2. SELECT tags from `tags`
3. SELECT links from `links`
4. If type='agent': hydrate the Agent struct by joining:
   - `chat_messages` WHERE recipient_agent_uuid=? (last N, default 50)
   - `agent_history` (last N, default 30)
   - notes/goals come for free in the data JSON

A new option `Memelex.My.Wiki.get(uuid, hydrate: [:chat, :history])` lets callers control which heavy fields to load. Default is "everything but capped at sane limits."

### Writes

Direct mutations to the heavy fields go through dedicated functions instead of `update/2`:

```elixir
# Chat
Memelex.My.Chat.find_or_create_dm(["owner", "agent:moneypenny"])  # returns channel_id
Memelex.My.Chat.post(channel_id, sender: "owner", content: "hi")
Memelex.My.Chat.post(channel_id, sender: "agent:moneypenny", content: "Hello!")
Memelex.My.Chat.messages(channel_id, after_id: 1234, limit: 50)
Memelex.My.Chat.channels_for("agent:moneypenny")  # all channels she's a member of
Memelex.My.Chat.unprocessed_for("agent:moneypenny", channel_id, last_processed_id)

# History
Memelex.My.Agents.append_history(agent, phase, %{summary: ..., output: ...})
```

Chat and history do single-row INSERTs — no full-tidbit serialization, no race conditions.

Notes and goals are still managed through `update(tidbit, %{data: agent})` since they live in the data JSON. That's fine: the agent's data column is small and bounded, and we control which fields the modify clauses accept.

The existing `update(tidbit, %{data: agent})` only writes the bounded data fields (config, status, loop_phase, percepts, plans, results, evaluation, notes, goals, plan_state, etc.). Chat and history are ignored to prevent accidental nukes — they have their own dedicated functions.

### Searches

`find_all(tagged: "#TODO")` becomes:
```sql
SELECT t.* FROM tidbits t
JOIN tags ON t.uuid = tags.tidbit_uuid
WHERE tags.tag = '#TODO' AND t.deleted = 0;
```

With the index on `tags(tag)`, this is O(log n) instead of O(n).

## Migration Plan

### Phase 1: Build New Layer (parallel, no cutover)

1. Add `:exqlite` and `:ecto_sqlite3` to mix.exs
2. Create `Memelex.Repo` (Ecto repo for SQLite)
3. Write Ecto migrations for the schemas above
4. Build `Memelex.WikiServer.Sqlite` implementing the same API as the current WikiServer
5. **Don't switch over yet.** The current JSON-backed server keeps running.

### Phase 2: Migration Script

Write `mix memex.migrate_to_sqlite` task:

1. Read existing `tidbit-db.json` from the active memex directory
2. Open new SQLite file at `<memex_dir>/wiki.db`
3. Begin transaction
4. For each tidbit:
   - INSERT INTO tidbits (uuid, title, type, data, meta, created, modified, ...)
   - INSERT INTO tags for each tag
   - INSERT INTO links for each link
   - If type='agent':
     - Create a DM channel between owner and this agent (lazy via find_or_create_dm)
     - For each chat_history entry:
       - Detect sender from role: "user" → "owner", "assistant" → "agent:<tag>", "agent" → "agent:<from>"
       - INSERT INTO chat_messages tied to that DM channel
     - INSERT INTO agent_history for each history entry
     - **Strip chat_history and history from the data JSON** before INSERT
     - notes and goals stay in the data JSON as-is
5. Commit transaction
6. Verify counts: `SELECT COUNT(*) FROM tidbits` matches len(tidbit-db.json)
7. Print summary: total tidbits, agents, chat messages, history entries
8. Leave the JSON file in place — don't delete it

### Phase 3: Cutover

1. Add a config flag `:memelex, :wiki_backend, :sqlite` (default still :json)
2. Test with one memex first (Telaranrhiod is the dev one — safer to test there)
3. Run migration script
4. Flip config to `:sqlite` for that memex
5. Run the app, verify everything works (chats persist! step pipelines! history!)
6. Run migration for JediLuke (the personal memex)
7. Flip config to `:sqlite` globally
8. JSON file stays as a backup

### Phase 4: Cleanup

1. Once both memexes have run on SQLite for a few days without issues:
2. Remove the JSON-backed WikiServer code
3. Remove `Memelex.Utils.WikiManagement` (the JSON file management module)
4. Remove the `:wiki_backend` config flag — SQLite is the only path
5. Move `tidbit-db.json` to `tidbit-db.json.archive` (don't delete)
6. Update docs

## Concerns & Mitigations

### "I won't be able to grep my memex anymore"

You can: `sqlite3 wiki.db "SELECT title FROM tidbits WHERE data LIKE '%foo%'"`. Or add a CLI helper: `mix memex.search foo`.

### "I want to back up my memex with git"

SQLite files don't diff usefully. Options:
- Add `mix memex.export` that dumps to JSON for git
- Use the WAL log for incremental backups
- Just back up the .db file periodically (it's still a single file)

### "What about tools that read tidbit-db.json directly?"

Audit needed. Search for `tidbit-db.json` references:
- `~/memex` scripts (mostly bash/python helpers)
- The `memex_mcp` Node.js server — uses TCP to talk to Elixir, doesn't touch the file directly
- Other Elixir code paths

Most things go through `Memelex.My.Wiki` — those are unaffected. Direct file readers need updating or replacing with a CLI export tool.

### "What if migration breaks existing data?"

- Migration is read-only on the source JSON
- New data goes to a new file (wiki.db)
- Old JSON stays as backup
- Cutover is reversible by flipping the config flag back

### "Schemas vs flexibility"

We use JSON columns for the type-specific data, so adding fields to TidBit/Agent doesn't require migrations. Only when we want to query/index a field do we promote it to a real column.

## Effort Estimate

- Schema + Repo + migrations: 0.5 days
- SQLite WikiServer implementation: 1 day
- Migration script + verification: 0.5 days
- Update agent_behaviour to use new dedicated funcs (send_chat, append_history, etc.): 0.5 days
- Channel implementation (basic post/read): 0.5 days
- Testing on Telaranrhiod: 0.5 days
- Cutover + JediLuke migration: 0.5 days
- Cleanup phase: 0.5 days

**Total: ~4.5 days of focused work.**

## Open Questions

1. **Ecto vs raw exqlite?** Ecto gives us migrations, schemas, changesets, query builder. Adds a dep. Raw exqlite is leaner but more boilerplate. → Ecto is probably the right call.

2. **`tidbits.data` as TEXT (JSON string) or real `JSON` type?** SQLite has a JSON1 extension that supports `json_extract`, `->`, etc. → Use JSON1 — it's bundled with modern SQLite and lets us query inside the data column when needed.

3. **What about journal entries?** They're files on disk (`~/memex/JediLuke/journal/YYYY/Month/DD-Day.txt`), not tidbits. They stay as files. → No change.

4. **Multi-process access?** Multiple BEAM nodes hitting the same SQLite file? WAL mode allows concurrent reads but only one writer. The WikiServer GenServer already serializes writes. → Fine for now, single-node only.

5. **FTS (full-text search)?** SQLite has FTS5 which gives us proper text search. Could add a virtual table that mirrors tidbit titles+content. → Future enhancement, not part of the initial migration.

6. **Cross-memex chat?** The schema supports `source_memex` but we don't have federation yet. Two memexes on the same machine could share a `wiki.db` for channels only? Or each has its own and posts get replicated? → Defer until we actually need it. The schema is ready.

7. **Channel membership defaults?** When an agent is created, should it auto-join any channels (e.g. `#all-hands`)? → Probably yes for `#all-hands`, opt-in for others. Configure in agent definition.

8. **System messages?** Things like "your background task X failed" — should those be chat messages with `sender_kind=system`? → Yes, that's cleaner than a separate notifications system.



Memelex.My.Agents.all() |> Enum.map(fn t -> {t.data.name, t.data.status} end)

Hey Hypatia make sure you check out NOTES_FOR_HYPATIA.md its somewhere - theres a bunch of random notes we kept which would be good for you. We worked a LOT on merlinex Scenic GUI, lots of god patterns (notes are probebly in merlinex repo)