# Seed the Marco Reference Book — run from IEx (merlinex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/seed_marco_book.exs")
#
# Creates or updates (upserts) the Book tidbit + chapter tidbits for
# marco_reference. Idempotent: chapters keyed by slug. If a chapter
# already exists, its path/order/title/summary/related/prerequisites are
# updated to match the seed — supports renames and reorganization.

alias Memelex.My.Books

IO.puts("=== Seeding Marco Reference Book ===\n")

book_slug = "marco_reference"
source_path = "/home/jedi/Telamon/telamon-home-backup/memex/JediLuke/books/marco_reference"

book_tidbit =
  case Books.get_by_slug(book_slug) do
    {:ok, existing} ->
      IO.puts("Book already exists: #{existing.title} (#{existing.uuid})")
      existing

    :error ->
      IO.puts("Creating book tidbit...")

      tidbit =
        Books.new(%{
          "title" => "Marco Reference",
          "slug" => book_slug,
          "description" =>
            "The living reference manual for the Marco agent — Luke's business development, networking, and opportunities scout. Marco Polo posture, opportunity pipeline discipline, outreach craft, and accumulated operating knowledge. Authored by Marco, read by anyone who wants to understand or extend the agent.",
          "kind" => :agent_reference,
          "author" => "marco",
          "source_path" => source_path
        })

      IO.puts("  Created book: #{tidbit.uuid}")
      tidbit
  end

# ── Cleanup: remove old slugs that have been renamed ──────────────
# (Run before upsert so the new slug doesn't conflict in cross-refs.)
old_slugs = []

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
# Tolerates both struct-shaped and plain-map-shaped existing.data — the
# wiki roundtrip currently de-rehydrates Chapter structs back to string-
# keyed maps (band-aided in the Books system; real fix is a migration
# script per Ephemelex Reference ch 49).
upsert = fn attrs ->
  slug = attrs["slug"]

  case Books.chapter_by_slug(book_slug, slug) do
    {:ok, existing} ->
      updates = %{
        title: attrs["title"],
        order: attrs["order"],
        path: attrs["path"],
        summary: attrs["summary"],
        related: attrs["related"] || [],
        prerequisites: attrs["prerequisites"] || [],
        updated_at: DateTime.utc_now() |> DateTime.to_iso8601()
      }

      updated_data =
        case existing.data do
          %_{} = struct_data ->
            struct(struct_data, updates)

          data when is_map(data) ->
            string_updates =
              Enum.reduce(updates, %{}, fn {k, v}, acc ->
                Map.put(acc, to_string(k), v)
              end)

            Map.merge(data, string_updates)
        end

      Memelex.My.Wiki.update(existing, %{data: updated_data})
      IO.puts("  Updated: [#{attrs["order"]}] #{attrs["title"]}")

    :error ->
      tidbit = Books.new_chapter(attrs)
      IO.puts("  Created: [#{attrs["order"]}] #{attrs["title"]} (#{tidbit.uuid})")
  end
end

# ── Chapter definitions ───────────────────────────────────────────
# Ordering reflects the book's organizational structure (mirrors the
# Ephemelex Reference and Moneypenny Reference conventions):
#   00         — bootstrap (entry point)
#   01-07      — core (pointers into shared knowledge)
#   10-19      — distinctive Marco patterns
#   20-29      — live workstreams
#   30-39      — architecture
#   40-49      — vision / proposals
#   60-69      — current performance (rolling snapshots)
#   98-99      — meta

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
      "Dual-purpose entry chapter: base prompt for any session running under Marco's worker profile AND indexed reference to the rest of the book. Marco Polo posture (explorer, not salesman), the two live priorities (Merlinex investment + customer demo / phone-call flow), the cycle in one paragraph, the stack, tool surface, portfolio overview, posture (terse, observational, patient, quality-over-quantity), section index.",
    "related" => ["ppaa_loop", "backlog"],
    "prerequisites" => []
  },

  # ── Core: pointer chapters into shared knowledge ────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The PPAA Loop — As It Runs for Marco",
    "slug" => "ppaa_loop",
    "order" => 1,
    "path" => Path.join(source_path, "01_ppaa_loop.md"),
    "summary" =>
      "Pointer into the Ephemelex Reference's canonical PPAA chapter, with Marco-specific colouring per phase: pipeline-first perception, three-step plan (analyze → prioritize → build plan), advance-ONE-pipeline-item act (not write-briefings), flag-cross-domain adapt. Fast idle loop via :noop returns. How this differs from sister agents (research-heavy act, stage-based progression).",
    "related" => ["executive_summary", "backlog"],
    "prerequisites" => []
  },

  # ── Live Workstreams (20-29) — big opportunities tracked as chapters ──
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The Business Plan",
    "slug" => "business_plan",
    "order" => 20,
    "path" => Path.join(source_path, "20_business_plan.md"),
    "summary" =>
      "MASTER strategic doc for the 20-29 range. Authored 2026-04-21 in live strategy session with Luke. Core thesis: consulting-first (get to 5 anchor customers at $20K/month MRR), productize from customer experience, raise $200K USD AU leg to clear founder's plate and buy 12-18 months full-time. Covers: current state (candid), 12-month plan, target customer profile, deliverable shape, timeline with milestones, six tracked metrics, five risks + mitigations, decision log. Every other 20-29 chapter executes on some part of this plan.",
    "related" => ["executive_summary", "merlinex_investment_workstream", "backlog"],
    "prerequisites" => ["executive_summary"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The Merlinex Investment Workstream",
    "slug" => "merlinex_investment_workstream",
    "order" => 21,
    "path" => Path.join(source_path, "21_merlinex_investment_workstream.md"),
    "summary" =>
      "LIVE working chapter (2026-04-21). Executes the $200K AU raise portion of the Business Plan (ch 20). Warm introducer Mick Liubinskas (Climate Salad co-founder, muru-D alum); primary target Rayn Ong at Archangel Ventures (Sydney). Climate Salad investor-intro template as the non-negotiable discipline. Full 10-slide deck v1 draft inline. Target send Friday 2026-04-24. Deck v2 reframe pending — should now pitch the consulting-first strategy from ch 20, not the generic 'Personalized AI for everyone' thesis.",
    "related" => ["executive_summary", "business_plan", "backlog"],
    "prerequisites" => ["executive_summary", "business_plan"]
  },

  # ── Logbook (60-69) — session snapshots ────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Logbook — Section Overview",
    "slug" => "logbook_overview",
    "order" => 60,
    "path" => Path.join(source_path, "60_section_overview.md"),
    "summary" =>
      "Convention for the 60-69 rolling logbook. Append-only snapshots of how Marco is actually running, what shipped, what moved, what stalled. The doctrinal shift (2026-04-21): logbook replaces external handover docs as the single source of truth for session-wrap content — discoverable from ch 00 via breadcrumb, self-contained in the book. Reading order: newest-first for current state, oldest-first for narrative.",
    "related" => ["executive_summary", "snapshot_2026_04_21", "backlog"],
    "prerequisites" => ["executive_summary"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Snapshot 2026-04-21 — First Live Session",
    "slug" => "snapshot_2026_04_21",
    "order" => 61,
    "path" => Path.join(source_path, "61_snapshot_2026_04_21.md"),
    "summary" =>
      "First real logbook snapshot. 5-hour strategic marathon: Marco bootstrapped + activated as working voice + Commodore Finley bootstrapped in parallel + Whiteboard MCP trial-nudge directive captured + strategic landscape clarified (2 irons) + coffee-with-painters Iron-2B GTM activated with first two Austin prospects + live Merlinex warm-intro via Mick Liubinskas (Climate Salad co-founder, muru-D alum) targeting Rayn Ong at Archangel Ventures + Business Plan authored as ch 20 + pitch deck iterated v1 → v6 + HTML deck built + logbook doctrine adopted. Deck target send Friday 2026-04-24 pending 7 Luke-owned resume details + 2 visual assets.",
    "related" => ["executive_summary", "business_plan", "merlinex_investment_workstream", "logbook_overview", "backlog"],
    "prerequisites" => ["executive_summary", "logbook_overview"]
  },

  # ── Meta ────────────────────────────────────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Backlog",
    "slug" => "backlog",
    "order" => 99,
    "path" => Path.join(source_path, "99_backlog.md"),
    "summary" =>
      "The book's own roadmap — what chapters exist, what's planned (opportunity pipeline structure, outreach pattern, networking discipline, three-channel communication model pointer, GUI-limit feature-request pointer, privileged_writes guidance, the marco worker profile question). 60-69 logbook range is now the doctrinal replacement for external session-handover docs.",
    "related" => ["executive_summary", "ppaa_loop", "merlinex_investment_workstream", "logbook_overview", "snapshot_2026_04_21"],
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
