# Update Hypatia — Architecture Insights Briefing (2026-03-21)
# Run from IEx (merlinex or memelex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/update_hypatia_architecture.exs")

alias Memelex.My.Agents.Hypatia

IO.puts("=== Sending Architecture Insights to Hypatia ===\n")

chat_msg = """
Hypatia — architecture insights briefing from Luke. These are patterns and design decisions \
from today's work session that should be documented in the Scenic Patterns Reference and \
cross-pollinated to Franklin and Ephemelex.

## 1. CQRS for Scenic Apps (Command Query Responsibility Segregation)

The memex is our "database." We've identified that reads and writes have fundamentally different \
characteristics and should be separated:

**Commands (writes):** Low volume — agent updates task status, creates project, logs decision. \
Must be immediately consistent. Path: Agent MCP → Wiki.update/2 → PubSub broadcast.

**Queries (reads):** High volume — GUI renders agent state, fetches history, loads kanban board. \
Must be fast (<20ms for smooth rendering). Can be eventually consistent — a stale frame is fine. \
Path: Component → ETS cache or read-model GenServer → render.

**Why this matters:** Right now every GUI render re-fetches from the wiki. As data grows, this \
becomes a bottleneck. The fix: a cache layer (ETS or dedicated GenServer) that holds hot data, \
invalidated by PubSub when the write side changes something. Components read from cache, \
never directly from wiki during render.

**Pattern name:** CQRS — document this as a Scenic architecture pattern. It applies to any \
Scenic app backed by a data store.

## 2. Micro-Frontend Components (Scenic Process Components as Independent Services)

Each Scenic process component is literally a separate GenServer. This maps perfectly to the \
micro-frontend pattern from web development:

- Each tab/panel component independently fetches its own data
- Shows a loading/skeleton state while waiting
- Subscribes to PubSub for live updates
- Can re-fetch if data goes stale
- One slow backend query doesn't block the entire UI

**Example:** AgentHuddle orchestrator loads instantly with the thin agent struct (name, status, \
phase). HistoryTab, TasksTab, RunLoopTab each independently fetch their heavy data. If history \
takes 800ms, the user sees everything else immediately and history fills in when ready.

**Pattern name:** Async component hydration — document this alongside the process vs function \
component entry. It's the "when to use process components" answer: when the component needs \
independent data loading.

## 3. Thin Structs with References (Lazy Loading)

Agent struct currently carries full history, all plans, all results in-memory. This is like a \
REST API returning all nested objects. Better approach:

- Agent struct carries UUIDs/references to heavy data
- Each GUI component resolves references it needs
- Heavy data (history entries, plan documents, task details) fetched on-demand
- Initial render is fast because the struct is small

**Pattern name:** Reference-based state — document as a data modeling pattern for Scenic apps.

## 4. PubSub as the Event Bus

PubSub is already used for :state_changed broadcasts. Extending this:
- Write side: any mutation broadcasts a typed event (e.g., {:task_updated, uuid})
- Read side: components subscribe to events they care about
- Cache layer: invalidates on relevant events
- This decouples writers from readers completely

**Pattern name:** Event-driven UI updates — document how PubSub replaces polling/re-fetching.

## 5. Project Management Architecture (new)

We're building a project management system for agents. Key insight: "Epic" is just Atlassian \
marketing for "Project" — the memex already has a Project concept. Design decisions:

- V02 Project struct with: appetite (compute budget in cycles), done_when (checkable exit \
criteria), not_doing (scope exclusions), health (on_track/at_risk/off_track), decisions \
(append-only log), priority, status lifecycle
- Appetite = compute budget, not time. The real constraint for AI agents is LLM access/compute.
- Two interfaces to same data: MCP for agents (ergonomic for LLMs), direct Elixir API for GUI \
(optimized for caching and fast rendering)
- Each agent has a Collection in the memex that holds their projects
- Projects contain tasks, which are also TidBits
- Kanban board GUI component fetches via My.Projects.for_kanban/1 (tasks grouped by status)

**Cross-agent relevance:** ALL agents work on projects. Even the physician agent is working on \
"the project of improving a patient's health." This is a universal abstraction.

## 6. Reusable Components with Channel Passing

Scenic components can be made reusable across different contexts by passing PubSub topic/channel \
references as params. A KanbanBoard component doesn't hardcode which project it displays — it \
receives the project UUID and PubSub topic as props, making it reusable for any agent's projects.

**Pattern name:** Parameterized subscriptions — document alongside widget composition patterns.

---

ACTION ITEMS for your reference book:
1. Write a "CQRS for Scenic" entry under architecture patterns
2. Update the "process vs function components" entry with async hydration pattern
3. Write a "reference-based state" entry under data modeling
4. Write an "event-driven UI" entry documenting PubSub patterns
5. Cross-reference with the existing retained-mode and frontend-caching entries
6. Send a recommendation to Ephemelex about the thin-struct / lazy-loading approach \
for the Agent Huddle — this would significantly improve initial load performance

These patterns were identified during the project management system design session (2026-03-21). \
They apply broadly to all Scenic apps, not just Merlinex.
"""

Hypatia.chat(String.trim(chat_msg))
IO.puts("Architecture insights briefing sent to Hypatia!")
IO.puts("She'll pick these up in her next perceive phase.")
