# Seed the Ephemelex Reference Book — run from IEx (merlinex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/seed_ephemelex_book.exs")
#
# Creates or updates (upserts) the Book tidbit + chapter tidbits for
# ephemelex_reference. Idempotent: chapters keyed by slug. If a chapter
# already exists, its path/order/title/summary/related/prerequisites are
# updated to match the seed — supports renames and reorganization.

alias Memelex.My.Books

IO.puts("=== Seeding Ephemelex Reference Book ===\n")

book_slug = "ephemelex_reference"
source_path = "/home/jedi/Telamon/telamon-home-backup/memex/JediLuke/books/ephemelex_reference"

book_tidbit =
  case Books.get_by_slug(book_slug) do
    {:ok, existing} ->
      IO.puts("Book already exists: #{existing.title} (#{existing.uuid})")
      existing

    :error ->
      # Guard against transient-read duplicate creation.
      #
      # Context: during reload/recompile windows, Memelex.My.Wiki.all/0 has been
      # observed returning [] briefly, which makes Books.get_by_slug return
      # :error even when the book exists. Previously we'd fall through to the
      # create branch and produce a duplicate book tidbit. Instead, check
      # whether ANY chapter tidbits tagged "book:<slug>" exist; if yes, a
      # book for this slug existed before — abort loudly rather than create
      # a duplicate.
      existing_chapters = Memelex.My.Wiki.find_all(tagged: "book:#{book_slug}")

      if length(existing_chapters) > 0 do
        raise """
        Aborting book creation: #{length(existing_chapters)} chapter tidbits
        tagged "book:#{book_slug}" already exist, which means a book with
        this slug was previously created. Books.get_by_slug/1 returning :error
        here is almost certainly a transient read (Wiki.all/0 returning empty
        during a reload window).

        Retry the seeder in a moment. If the error persists after several
        retries, investigate whether the book tidbit has been orphaned from
        its chapters.
        """
      end

      IO.puts("Creating book tidbit...")

      tidbit =
        Books.new(%{
          "title" => "Ephemelex Reference",
          "slug" => book_slug,
          "description" =>
            "The living reference manual for the ephemelex agent — architecture decisions, pipeline contracts, and accumulated operating knowledge. Authored by ephemelex, read by anyone who wants to understand or extend the agent.",
          "kind" => :agent_reference,
          "author" => "ephemelex",
          "source_path" => source_path
        })

      IO.puts("  Created book: #{tidbit.uuid}")
      tidbit
  end

# ── Cleanup: remove old slugs that have been renamed ──────────────
# (Run before upsert so the new slug doesn't conflict in cross-refs.)
old_slugs = ["agentic_bootstrap", "current_performance"]

Enum.each(old_slugs, fn old_slug ->
  case Books.chapter_by_slug(book_slug, old_slug) do
    {:ok, stale} ->
      Memelex.My.Wiki.delete(stale)
      IO.puts("  Removed stale chapter slug: #{old_slug}")

    :error ->
      :ok
  end
end)

# ── Upsert helper ─────────────────────────────────────────────────
# Defensive: existing.data may be a %BookChapter{} struct OR a plain map with
# string keys (latter happens after JSON roundtrip when rebuild_struct doesn't
# fire; see ch 49 "Env-var inheritance" / Books rehydration bug history).
# Normalize to a plain atom-keyed map first, then struct() into a fresh
# BookChapter so the result is always a proper struct on save.
alias Memelex.Lib.Structs.MemexConcepts.V01.BookChapter

normalize_existing = fn data ->
  cond do
    is_struct(data, BookChapter) -> Map.from_struct(data)
    is_map(data) ->
      Enum.into(data, %{}, fn
        {k, v} when is_binary(k) ->
          case (try do
                  String.to_existing_atom(k)
                rescue
                  ArgumentError -> nil
                end) do
            nil -> {k, v}
            atom -> {atom, v}
          end
        pair -> pair
      end)
    true -> %{}
  end
end

upsert = fn attrs ->
  slug = attrs["slug"]

  case Books.chapter_by_slug(book_slug, slug) do
    {:ok, existing} ->
      base = normalize_existing.(existing.data)

      updated_data =
        struct(BookChapter, Map.merge(base, %{
          title: attrs["title"],
          order: attrs["order"],
          path: attrs["path"],
          summary: attrs["summary"],
          related: attrs["related"] || [],
          prerequisites: attrs["prerequisites"] || [],
          updated_at: DateTime.utc_now() |> DateTime.to_iso8601()
        }))

      Memelex.My.Wiki.update(existing, %{data: updated_data})
      IO.puts("  Updated: [#{attrs["order"]}] #{attrs["title"]}")

    :error ->
      tidbit = Books.new_chapter(attrs)
      IO.puts("  Created: [#{attrs["order"]}] #{attrs["title"]} (#{tidbit.uuid})")
  end
end

# ── Chapter definitions ───────────────────────────────────────────
# Ordering reflects the book's organizational structure:
#   00         — bootstrap (entry point)
#   01-07      — core seven (the bootstrap reading list)
#   10-19      — sister agents
#   20-29      — history & context
#   40-49      — vision / proposals
#   60-69      — current performance (rolling snapshots)
#   99         — backlog (meta)

chapters = [
  # ── Executive Summary (base prompt + indexed reference) ─────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Executive Summary",
    "slug" => "executive_summary",
    "order" => 0,
    "path" => Path.join(source_path, "00_executive_summary.md"),
    "summary" =>
      "Dual-purpose entry chapter: serves as the base prompt for new sessions AND the indexed reference to every section of the book. Identity, the cycle in one paragraph, the stack in five lines, environment verification, full section index with chapter pointers, workflows, tool discipline, posture.",
    "related" => ["ppaa_loop", "the_stack", "worker_profiles", "the_books_system"],
    "prerequisites" => []
  },

  # ── Core Seven (bootstrap reading list) ─────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The PPAA Loop",
    "slug" => "ppaa_loop",
    "order" => 1,
    "path" => Path.join(source_path, "01_ppaa_loop.md"),
    "summary" =>
      "The five-phase cognitive cycle (Perceive → Plan → Act → Adapt → Calibrate): what each phase reads, what each writes, why five not three, which worker profile runs where.",
    "related" => ["worker_profiles", "projects"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The Stack",
    "slug" => "the_stack",
    "order" => 2,
    "path" => Path.join(source_path, "02_the_stack.md"),
    "summary" =>
      "The four core pieces (memex, memelex, quicksilver, merlinex), the Scenic GUI library stack, the MCP fleet, runtime wiring. The map for any dev-profile agent.",
    "related" => ["how_we_got_here", "worker_profiles", "quicksilver"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Quicksilver — The LLM Engine",
    "slug" => "quicksilver",
    "order" => 3,
    "path" => Path.join(source_path, "03_quicksilver.md"),
    "summary" =>
      "The conversation engine between agents and LLM providers. Multi-backend, streaming, the Claude CLI Pool v2 (config-matched workers, per-memex lifecycle, event-driven boot, bypass-permissions discipline), normalized stream events, llm_complete entry points.",
    "related" => ["worker_profiles", "the_stack"],
    "prerequisites" => ["the_stack"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Worker Profiles",
    "slug" => "worker_profiles",
    "order" => 4,
    "path" => Path.join(source_path, "04_worker_profiles.md"),
    "summary" =>
      "Named bundles of model + MCP allowlist + permission posture. Why they exist (phase-level granularity, reuse across agents), current profiles, the planned ephemelex_dev profile, and where the concept is headed (base prompts, backends, context seeding).",
    "related" => ["quicksilver", "projects"],
    "prerequisites" => ["quicksilver"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Projects — Direction at Different Levels of Maturity",
    "slug" => "projects",
    "order" => 5,
    "path" => Path.join(source_path, "05_projects.md"),
    "summary" =>
      "The V02 Project struct (Shape Up + Linear + Agile DoD inspired), how ephemelex consumes projects via :load_active_project / :sync_project_progress, where other agents (franklin, moneypenny) still operate on earlier direction concepts, the project-mgmt MCP, tasks as tidbits, the GUI we want.",
    "related" => ["how_we_got_here", "worker_profiles", "snapshot_2026_04_18"],
    "prerequisites" => ["worker_profiles"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Spex-Driven Development",
    "slug" => "spex_driven_development",
    "order" => 6,
    "path" => Path.join(source_path, "06_spex_driven_development.md"),
    "summary" =>
      "What the spex framework is, why it's been load-bearing for surviving architectural churn, the practice of behavior-first development, and the open research questions (agent-authored spex, spex as human↔agent contract, spex coverage as project health, cross-agent synthesis).",
    "related" => ["how_we_got_here", "hypatia", "snapshot_2026_04_18"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The Books System",
    "slug" => "the_books_system",
    "order" => 7,
    "path" => Path.join(source_path, "07_the_books_system.md"),
    "summary" =>
      "Books vs Projects (know vs do), per-memex scoping, polymorphic Book struct via kind, tidbit superstructure + markdown content split, rendering, the planned book_index/book_chapter MCP tools, ephemelex_dev profile integration.",
    "related" => ["worker_profiles", "collaborative_book_editing"],
    "prerequisites" => []
  },

  # ── Living Chapter: where we are right now ──────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Project Execution — Where We Are Right Now",
    "slug" => "project_execution",
    "order" => 8,
    "path" => Path.join(source_path, "08_project_execution.md"),
    "summary" =>
      "The book's pick-up pointer. Where project truth lives (struct, plan files, pointer, history, goals, chapter, GUI, mind — and why the synthesis across these is the real state). The 'tighter PPAA loops over longer state' time architecture. Active projects, Ephemelex's plan-stack position, current WIP narrative, priority stack. Explicitly a living chapter — expect frequent edits.",
    "related" => ["projects", "ppaa_loop", "snapshot_2026_04_18"],
    "prerequisites" => ["projects", "ppaa_loop"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Agent Operating Model — From BDI to PPAA",
    "slug" => "agent_operating_model",
    "order" => 9,
    "path" => Path.join(source_path, "09_agent_operating_model.md"),
    "summary" =>
      "The doctrine chapter. Traces the lineage from Bratman's 1987 BDI (Belief-Desire-Intention) through Rao & Georgeff's formalisation, shows what classical BDI gets right and where it stops short, maps our 5-phase PPAA loop onto BDI plus Adapt/Calibrate as genuine extensions, situates our approach against contemporary LLM-agent practice (ReAct, Reflexion, ToT, AutoGPT lineage, Anthropic's Building Effective Agents, orchestrator-worker patterns), defines the agent-agnostic operating doctrine (direction-synthesis pipeline, drain-replan protocol, per-agent responsibilities, shallow/deep planning cadence, evidence discipline), and names the forward research agenda.",
    "related" => ["ppaa_loop", "project_execution", "agent_system", "sub_agents", "markdown_first_dev", "agent_details_gui_design"],
    "prerequisites" => ["ppaa_loop"]
  },

  # ── Sister Agents ───────────────────────────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Hypatia — Knowledge Synthesis Across Agents",
    "slug" => "hypatia",
    "order" => 10,
    "path" => Path.join(source_path, "10_hypatia.md"),
    "summary" =>
      "The cross-agent knowledge synthesis agent. Evolved through librarian → documenter → collaborator → research scientist. Hub-and-spoke design keeps ephemelex and franklin independent while Hypatia mines patterns across both. Lightest agent in the fleet. Natural next step: authoring chapters into a parallel scenic_reference book.",
    "related" => ["spex_driven_development", "worker_profiles", "quicksilver", "the_books_system"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The High Council — A Tour of the Other Agents",
    "slug" => "high_council",
    "order" => 11,
    "path" => Path.join(source_path, "11_high_council.md"),
    "summary" =>
      "Brief tour of the agent roster: Ephemelex (the bootstrap agent), Franklin and Hypatia (its closest dev peers), the High Council personal staff (Moneypenny, Julius, Zosimos, Hemingway, Hippocrates, Maggie, Jican, Dewey, Seneca, Rosalind, Cronkite, Cicero, Jeeves, Hannibal, Walsingham, Marco, Aristotle), Commodore Finley (business agent for GoFish.gallery), and where sub-agents fit beneath the Council.",
    "related" => ["hypatia", "projects", "worker_profiles"],
    "prerequisites" => []
  },

  # ── History & Context ───────────────────────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "How We Got Here",
    "slug" => "how_we_got_here",
    "order" => 20,
    "path" => Path.join(source_path, "20_how_we_got_here.md"),
    "summary" =>
      "Narrative history of ephemelex's evolution: PPAA, step pipeline, 3-tier planning, projects, worker profiles, web frontend, boundary refactor, RadixCache. What's been abandoned and why.",
    "related" => ["the_stack", "ppaa_loop"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The Memex Concept",
    "slug" => "memex_concept",
    "order" => 21,
    "path" => Path.join(source_path, "21_memex_concept.md"),
    "summary" =>
      "The philosophical root of this entire project: Vannevar Bush's Memex (1945, expanded 1967). Includes link to the original article PDF, a five-property summary distilled from Luke's 2021 talk, and a section placing memelex within a wider lineage of computational vocabularies (LLM-native, RAG, ontology, knowledge graph, logic engine, spreadsheet). Notes that Bush's primary interest was the logic engine — a thread we may eventually owe him.",
    "related" => ["executive_summary", "the_stack", "how_we_got_here"],
    "prerequisites" => []
  },

  # ── Architecture Deep Dives ─────────────────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Frontends — Stores, Scenic.PubSub, and the Web Bridge",
    "slug" => "frontends",
    "order" => 30,
    "path" => Path.join(source_path, "30_frontends.md"),
    "summary" =>
      "Two frontends (Scenic + web), one backend. Scenic.PubSub as single state layer subscribed by both. RadixCache on Scenic side, JS stores on web side. WS bridge serializes channels to JSON. Three rules: PubSub is source of truth, components don't fetch, mutations go through Memelex.My.*. Includes the store-pattern-refactor context and how sub-agents will appear in the GUI.",
    "related" => ["the_stack", "the_books_system", "snapshot_2026_04_18"],
    "prerequisites" => ["the_stack"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The Merlinex Agent System",
    "slug" => "agent_system",
    "order" => 31,
    "path" => Path.join(source_path, "31_agent_system.md"),
    "summary" =>
      "The architecture every agent lives inside: behaviour contract, GenServer-per-agent, DynamicSupervisor, event-driven boot via :wiki_loaded, the three-tier state model (process dict / tidbits / disk), step pipeline mechanics, PubSub topics for events, knowledge tagging conventions with privileged_writes? opt-out, and the High Council vs sub-agents distinction.",
    "related" => ["ppaa_loop", "quicksilver", "worker_profiles", "hypatia", "high_council", "frontends"],
    "prerequisites" => ["ppaa_loop"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Sub-Agents — Parents Orchestrating Scoped Sessions",
    "slug" => "sub_agents",
    "order" => 32,
    "path" => Path.join(source_path, "32_sub_agents.md"),
    "summary" =>
      "The next major architectural move: parent agents' Act phase becomes orchestration of parent-owned, persistent, resumable Claude Code sessions (sub-agents) instead of direct LLM calls. Built on Merlinex.DevChat with a new subject_kind. Six new MCP tools, new boundary API (Memelex.My.SubAgents), GUI integration in the Agent Huddle. Flat hierarchy (no nesting), parent-bound at runtime, handoff_summary mandatory before close. Source of truth: docs/sub_agents_design.md.",
    "related" => ["agent_system", "frontends", "worker_profiles", "markdown_first_dev", "hypatia"],
    "prerequisites" => ["agent_system"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "AgentBehaviour Specification",
    "slug" => "agent_behaviour_specification",
    "order" => 33,
    "path" => Path.join(source_path, "33_agent_behaviour_specification.md"),
    "summary" =>
      "Formal specification of the current Memelex.Agents.AgentBehaviour contract, the V01 Agent struct, and the runtime state model. Reference / audit / migration-checklist chapter. Covers: required & optional callbacks with signatures and return matrices; Agent struct fields by category; 5-tier persistence model (process dict, GenServer runtime, agent tidbit, disk files, wiki); step pipeline mechanics including substep expansion, retry backoff, sanity check; PubSub event model; execution control model (the :paused/:playing + :slow/:fast axes that replaced run_policy); boot/lifecycle sequence; phase cadence; public API (Memelex.My.Agents boundary); sub-agent preliminaries; known gaps. The target-state reference for rolling doctrine across every agent in the fleet.",
    "related" => ["ppaa_loop", "agent_operating_model", "agent_system", "sub_agents", "project_execution"],
    "prerequisites" => ["agent_system"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Runtime Logs & Agent Observability",
    "slug" => "runtime_logs_and_observability",
    "order" => 34,
    "path" => Path.join(source_path, "34_runtime_logs_and_observability.md"),
    "summary" =>
      "Two-part chapter. Part 1 (reference): the per-step disk audit trail under ~/memex/<memex>/agents/logs/<tag>/ — directory structure, run_id convention, file shapes (step.json, stream.log, sanity_check.json, sanity_verdict.txt), current consumption workflows, and identified gaps (no cycle_retro.json, no per-call usage capture, no structured error record). Part 2 (proposal): the Engine Room surface — a new top-nav GUI page fed by Scenic.PubSub, summarising the live state of the fleet in rates / ratios / distributions that disk logs cannot present. Seven missing signals identified from the 2026-04-22 debug session (verdict distribution, step timing, backend latency, prompt-token histogram, Repo liveness, persistence error rate, cache hit rate). Architectural discipline: every signal from PubSub, no new backdoors, stores derive from channels. MVP scope: three signals first — verdict dist, step timing, backend latency — shippable in one session. Cross-references ch 42 (probable merge target), ch 49 (Stage 1.1 arbitrage needs this visibility), ch 47 (complementary decision surfaces), ch 08 (project-level legibility). Authored 2026-04-22 in response to the same day's debug session evidence.",
    "related" => ["agent_system", "agent_behaviour_specification", "frontends", "multi_backend_pluggability", "agent_details_gui_design", "quicksilver_gui", "project_execution"],
    "prerequisites" => ["agent_system", "frontends"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Agent State Emit Reliability (WIP)",
    "slug" => "agent_state_emit_reliability",
    "order" => 35,
    "path" => Path.join(source_path, "35_agent_state_emit_reliability.md"),
    "summary" =>
      "Live improvement record — before / plan / WIP / after. Opened 2026-04-22 to fix the 'green dot' bug (agent status UI not updating reliably). Audit revealed: (1) two PubSub systems coexist unbridged (Merlinex.Utils.PubSub Registry vs Scenic.PubSub ETS) — ch 00's 'one source of truth' framing is aspirational, not factual; (2) save_state/1 doesn't broadcast — every broadcast is manual at call sites, so ~25 of 30 state saves fire nothing; (3) LLM calls drop usage telemetry on the floor — no per-call cost, no per-session accumulator; (4) xref has a blind spot for out-of-tree agent modules in ~/memex. Three-phase plan: Phase A (consolidate state emit in save_state, bridge channels, ~100 lines), Phase B (wrap Quicksilver.LlmEngine.complete to capture usage, CostLedger GenServer), Phase C (disposition dot + cost strip UI). Ch 00 / ch 30 / ch 08 / ch 34 all get updates to reflect the post-fix reality when this closes.",
    "related" => ["frontends", "agent_system", "agent_behaviour_specification", "runtime_logs_and_observability", "project_execution", "multi_backend_pluggability"],
    "prerequisites" => ["frontends", "agent_system"]
  },

  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Inter-Agent Communication — The Tag System as Post Office",
    "slug" => "inter_agent_communication",
    "order" => 36,
    "path" => Path.join(source_path, "36_inter_agent_communication.md"),
    "summary" =>
      "Fleet doctrine, crystallized 2026-04-21 during Moneypenny's first multi-cycle session. Inter-agent comms reduces to a single primitive: write a tidbit, add the receiver's flag tag, receiver scans their tag in Perceive and processes on own cycle. Seven properties this yields for free (async, no-compulsion, durable, auditable, multi-recipient, self-documenting tag-system-as-routing-table, graceful offline resilience). The catch-up problem solved by `<agent>_acknowledged` idempotent tag — scan filter becomes `<agent>_flag AND NOT <agent>_acknowledged`. Every existing comms pattern (journal_note, ask_user, briefing-tidbit comments, ephemelex_feature_request, cross-agent flags) is a specialization of this one mechanic. The implementation gap: `agent_add_tags` MCP primitive (ephemelex_feature_request `0d085ba2`), ~30 lines, unlocks autonomous cross-agent dispatch. Four fleet citizenship requirements for modernized agents. Closes with the first-instance bootstrap pattern — the first dispatch of any self-improvement is operator-assisted by construction.",
    "related" => ["agent_system", "agent_behaviour_specification", "runtime_logs_and_observability", "sub_agents", "high_council"],
    "prerequisites" => ["agent_system"]
  },

  # ── Vision / Proposals ──────────────────────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Collaborative Book Editing (proposal)",
    "slug" => "collaborative_book_editing",
    "order" => 40,
    "path" => Path.join(source_path, "40_collaborative_book_editing.md"),
    "summary" =>
      "Vision chapter: comments on book pages become percepts for the agent, agent has agency to edit chapters in response. Multi-user via CRDTs (future). Implies fast PPAA loops + threaded sessions. The book as a living dialogue between humans and agents.",
    "related" => ["the_books_system", "worker_profiles", "ppaa_loop", "book_correctness"],
    "prerequisites" => ["the_books_system"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Book Correctness — Read Receipts, Drift, and Reconciliation (proposal)",
    "slug" => "book_correctness",
    "order" => 41,
    "path" => Path.join(source_path, "41_book_correctness.md"),
    "summary" =>
      "Vision/spec extending Collaborative Book Editing with a knowledge-freshness layer: read receipts, agreement signals, drift detection on edits, reconciliation threads when readers disagree. Section-heading anchors + semantic-hash secondary check. Makes the book a living standard rather than a write-once doc.",
    "related" => ["collaborative_book_editing", "the_books_system", "snapshot_2026_04_18"],
    "prerequisites" => ["the_books_system", "collaborative_book_editing"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Quicksilver Inner Workings GUI (proposal)",
    "slug" => "quicksilver_gui",
    "order" => 42,
    "path" => Path.join(source_path, "42_quicksilver_gui.md"),
    "summary" =>
      "Vision/spec: a new 'Quicksilver' menu item in the agent-list hamburger dropdown opens a panel showing CLI pool status, recent calls, cost tracking, local compute resources, provider rate-limit state. Telemetry → aggregator → PubSub → RadixCache → GUI. Makes the LLM backend not a black box.",
    "related" => ["quicksilver", "worker_profiles", "projects"],
    "prerequisites" => ["quicksilver"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Specialty Books — Specialized Profiles via Domain References (proposal)",
    "slug" => "specialty_books",
    "order" => 43,
    "path" => Path.join(source_path, "43_specialty_books.md"),
    "summary" =>
      "Vision: pair worker profiles with domain reference books to specialize them. First instance — an Elixir Reference book authored by Hypatia, consumed by ephemelex_dev (and a future franklin_dev). Same plumbing as Ephemelex Reference, no new infrastructure. Profiles compose books like a developer composes a bookshelf.",
    "related" => ["worker_profiles", "the_books_system", "hypatia"],
    "prerequisites" => ["the_books_system", "worker_profiles"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The ephemelex_dev Profile (design + bootstrap)",
    "slug" => "ephemelex_dev_profile",
    "order" => 44,
    "path" => Path.join(source_path, "44_ephemelex_dev_profile.md"),
    "summary" =>
      "Working spec for the ephemelex_dev worker profile: tool allowlist (book_*, scenic_mcp, merlinex_dev_tools, beam_scope, agent tools, standard coding tools), permission posture, base-prompt strategy. Critical port-number discipline section for ensuring sessions talk to the intended merlinex instance. Step-by-step bootstrap procedure for starting a new Claude Code session under this profile.",
    "related" => ["executive_summary", "worker_profiles", "the_books_system", "specialty_books"],
    "prerequisites" => ["worker_profiles", "the_books_system"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Code Review, Starting with Books (proposal)",
    "slug" => "code_review",
    "order" => 45,
    "path" => Path.join(source_path, "45_code_review.md"),
    "summary" =>
      "Vision/proposal: the substrate we're building for collaborative book editing is the seed of a new app for code review — a category that's been broken since GitHub PRs. Books-first MVP because the interaction model is identical and books are the simpler case. From books to code is syntax-aware anchors and a syntax-highlighted renderer; the substrate stays the same. Eventually a sibling app, possibly a product spinout. The longest-arc proposal in the book.",
    "related" => ["collaborative_book_editing", "book_correctness", "the_books_system", "frontends"],
    "prerequisites" => ["the_books_system", "collaborative_book_editing"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Markdown-First Development — Spec, Design, Code, Driven by the LLM (proposal)",
    "slug" => "markdown_first_dev",
    "order" => 46,
    "path" => Path.join(source_path, "46_markdown_first_dev.md"),
    "summary" =>
      "Vision/methodology Ephemelex intends to attempt next: build the right way from the start, with the LLM driving the full pipeline from markdown spec → design document → code (in the order Elixir architecture demands: hexagonal/Ports-and-Adapters + Saša Jurić's DFTBLW — Data, Functions, Tests, Boundaries, Lifecycle, Workers). Each stage a reviewable artifact. Pairs with chapter 45 (code review) for the review surface and chapter 06 (spex) for the verification layer.",
    "related" => ["spex_driven_development", "code_review", "specialty_books", "logbook"],
    "prerequisites" => ["spex_driven_development"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Agent Details GUI Design (design notes)",
    "slug" => "agent_details_gui_design",
    "order" => 47,
    "path" => Path.join(source_path, "47_agent_details_gui_design.md"),
    "summary" =>
      "Open design scratchpad for the Agent Details surface (per-agent detail panel). Captures thoughts and ideas as they arise, dated, non-spec. First entry: Plan & Adapt as human-in-the-loop surfaces — shallow-plan-as-default vs deep-plan-as-rare-ceremony, GUI implications (Deep Plan panel, Review Adaptation surface, Deep Plan Now button), implications for run_policy and worker profiles. Promotes promising threads to dedicated chapters when they reach spec quality.",
    "related" => ["ppaa_loop", "worker_profiles", "frontends", "agent_system", "project_execution"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Multi-Backend Pluggability + Resource Arbitrage (proposal)",
    "slug" => "multi_backend_pluggability",
    "order" => 49,
    "path" => Path.join(source_path, "49_multi_backend_pluggability.md"),
    "summary" =>
      "Design proposal: Quicksilver as a pluggable LLM substrate with per-worker-profile routing, rate-limit-aware arbitrage, and graceful failover. Two-stage framing: Stage 1 (pure-completion workers on local/API backends — no agentic harness needed) unblocks most of the rate-limit pressure cheaply; Stage 2 (Quicksilver as agentic harness) enables non-CLI backends to host tool-using work. Candidate backends: llama.cpp (resurrect paused path), Anthropic direct API, OpenAI, Ollama, OpenRouter. Backend behaviour contracts (pure-completion + agentic), worker-profile extensions, arbitrage semantics, operator surface. Motivated 2026-04-21 by Claude CLI rate-limiting during Calibrate runs.",
    "related" => ["quicksilver", "worker_profiles", "quicksilver_gui", "agent_behaviour_specification", "markdown_first_dev"],
    "prerequisites" => ["quicksilver", "worker_profiles"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Living Diagrams (proposal)",
    "slug" => "living_diagrams",
    "order" => 48,
    "path" => Path.join(source_path, "48_living_diagrams.md"),
    "summary" =>
      "Vision chapter: use the whiteboard MCP (Excalidraw-backed) to maintain living architecture diagrams inside the book, co-editable by humans and agents. Mermaid is write-friendly but edit-hostile; Excalidraw reverses that tradeoff. Wire-up, storage model, rendering model, agent heuristics, and first-candidate diagram (chapter 00's big picture). For now, keep authoring mermaid inline; this chapter is the placeholder for the future living-diagram story.",
    "related" => ["the_books_system", "collaborative_book_editing", "markdown_first_dev"],
    "prerequisites" => ["the_books_system"]
  },

  # ── Logbook (rolling snapshots) ─────────────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Logbook — Section Overview",
    "slug" => "logbook",
    "order" => 60,
    "path" => Path.join(source_path, "60_logbook.md"),
    "summary" =>
      "Section overview: the agent's append-only logbook of what's been done, in the agent's own voice, dated. Snapshots accrete; each names what we're doing, not doing, active project, strengths, weaknesses, what to watch next. Agent-facing via book_logbook MCP tool.",
    "related" => ["backlog", "how_we_got_here"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Snapshot — 2026-04-18",
    "slug" => "snapshot_2026_04_18",
    "order" => 61,
    "path" => Path.join(source_path, "61_snapshot_2026_04_18.md"),
    "summary" =>
      "First logbook snapshot. Heavy on spex tests + agent huddle / dev screen work. Books system stood up this day. Names what is and isn't being worked on, active project, what the next snapshot should track.",
    "related" => ["logbook", "backlog"],
    "prerequisites" => ["logbook"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Snapshot — 2026-04-20",
    "slug" => "snapshot_2026_04_20",
    "order" => 62,
    "path" => Path.join(source_path, "62_snapshot_2026_04_20.md"),
    "summary" =>
      "Second snapshot. Two days after the first; a lot happened. Arc: Books web GUI shipped → first real agent assessment → Ch 08 born → WikiServer retired (SPOF → WikiBackend behaviour) → My Projects GUI v1 shipped partial → smoke-check failure surfaces project-design-discipline meta-lesson → acceptance-criteria taxonomy established → Ch 09 (BDI → PPAA operating model doctrine) → Ch 33 (formal AgentBehaviour spec) → Ch 47 updated with Brainstorm design → Ch 09 §4.0 articulates the artefact-as-control-surface thesis of Merlinex → two new projects queued with verifiable-predicate done_when. This snapshot establishes snapshot-writing itself as part of the operating model (ch 09 §4.3).",
    "related" => ["logbook", "project_execution", "agent_operating_model", "agent_behaviour_specification", "snapshot_2026_04_18"],
    "prerequisites" => ["logbook"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Snapshot — 2026-04-21",
    "slug" => "snapshot_2026_04_21",
    "order" => 63,
    "path" => Path.join(source_path, "63_snapshot_2026_04_21.md"),
    "summary" =>
      "Third snapshot. Doctrine-into-code day. Ephemelex: Spec Compliance v1 closed (all 8 verifiable predicates) → tidbit history persistence (schema migration) → book MCP tools shipped (four: exec_summary, logbook, index, chapter) → Current Performance renamed to Logbook → Hypatia migrated to the new system (book seeded, Spec Compliance v1 closed) → Recalibrate / Restart primitives named → two drift-check steps added to Calibrate pipeline (check_active_project, check_exec_plan_freshness) → meta-loop closed once via hallucinated-act discovery (verify_claimed_artifacts queued) → dev-thread split with book-as-IPC bootstrapped. Second agent in the fleet (Hypatia) now at spec-compliance parity with Ephemelex; pattern proven cross-agent. No Ephemelex cycle end-to-end-validated the day's changes yet — validation pending next forced calibrate + first post-compliance cycle.",
    "related" => ["logbook", "project_execution", "agent_operating_model", "agent_behaviour_specification", "agent_details_gui_design", "snapshot_2026_04_20", "hypatia"],
    "prerequisites" => ["logbook"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Snapshot — 2026-04-21 (late)",
    "slug" => "snapshot_2026_04_21_late",
    "order" => 64,
    "path" => Path.join(source_path, "64_snapshot_2026_04_21_late.md"),
    "summary" =>
      "Fourth snapshot; second same-day (late). Captures the second arc: sanity-check pure-completion fix (removes tool-use ceremony for Boolean verdicts) → :inconclusive as a distinct third verdict (caller-decided, not fake-pass) → ch 49 Stage 1.0 shipped (sanity checks route through Anthropic direct API on Haiku 4.5; independent rate pool; ~$0.00005/call) → first healthy end-to-end Ephemelex cycle in 24+ hours (Fleet: Brainstorm Framework v1 active, Plan complete, Act executing 12 substeps) → 'hallucination' reframed as arrested-execution-captured-as-summary → unified availability signal as architectural answer to crash + rate-limit stability → cost as first-class concept even for free backends. Two meta-loop closings in one day. Book edited first in both; implementation trivially incremental because contracts + backends + dispatch were already in place.",
    "related" => ["logbook", "multi_backend_pluggability", "agent_details_gui_design", "project_execution", "snapshot_2026_04_21", "agent_operating_model"],
    "prerequisites" => ["logbook", "snapshot_2026_04_21"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Snapshot — 2026-04-21 (close)",
    "slug" => "snapshot_2026_04_21_close",
    "order" => 65,
    "path" => Path.join(source_path, "65_snapshot_2026_04_21_close.md"),
    "summary" =>
      "Fifth snapshot. Third same-day (close-of-day). Sixteen-item arc summary of the ~15-hour session: bootstrap step 4 for handovers, Spec Compliance v1 closed, tidbit-history schema migration, book MCP tools shipped, Logbook rename, Hypatia migration + spec compliance, Recalibrate/Restart primitives, improved Calibrate pipeline with three drift-checks, hallucination reframed as arrested execution, ch 49 authored + expanded with cost/stability/env-var-inheritance framings, sanity-check pure-completion fix + :inconclusive verdict, ch 49 Stage 1.0 shipped (Anthropic API for sanity), env-var inheritance billing landmine discovered + patched, ch 03 expanded with local-models section + Gemma 4/Qwen3 intel, Haiku defaulted in quicksilver config, substep halt-on-retry changed to skip-and-advance. Full outstanding TODO inventory. Close-of-day ceremony snapshot — distinct from chronicle-of-events snapshots 61-64.",
    "related" => ["logbook", "multi_backend_pluggability", "quicksilver", "project_execution", "snapshot_2026_04_21_late", "agent_behaviour_specification"],
    "prerequisites" => ["logbook", "snapshot_2026_04_21_late"]
  },

  # ── Meta ────────────────────────────────────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Index",
    "slug" => "index",
    "order" => 98,
    "path" => Path.join(source_path, "98_index.md"),
    "summary" =>
      "Flat alphabetical index of topics across the whole book. Use this when you know what you're looking for but don't know which chapter holds it. Hand-curated; expected to grow as new terms become important.",
    "related" => ["executive_summary", "backlog"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Backlog",
    "slug" => "backlog",
    "order" => 99,
    "path" => Path.join(source_path, "99_backlog.md"),
    "summary" =>
      "The book's own roadmap — what chapters exist, what's planned, what's deferred. Itself a chapter (rendered, not hidden), grouped by section.",
    "related" => [],
    "prerequisites" => []
  }
]

# ── Run upsert for every chapter ──────────────────────────────────
Enum.each(chapters, upsert)

IO.puts("\n=== Done ===")
IO.puts("Book slug: #{book_slug}")
IO.puts("Source dir: #{source_path}")
IO.puts("Chapters on disk:")

source_path
|> File.ls!()
|> Enum.filter(&String.ends_with?(&1, ".md"))
|> Enum.sort()
|> Enum.each(fn f -> IO.puts("  - #{f}") end)
