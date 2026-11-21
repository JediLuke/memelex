# Seed the Moneypenny Reference Book — run from IEx (merlinex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/seed_moneypenny_book.exs")
#
# Creates or updates (upserts) the Book tidbit + chapter tidbits for
# moneypenny_reference. Idempotent: chapters keyed by slug. If a chapter
# already exists, its path/order/title/summary/related/prerequisites are
# updated to match the seed — supports renames and reorganization.

alias Memelex.My.Books

IO.puts("=== Seeding Moneypenny Reference Book ===\n")

book_slug = "moneypenny_reference"
source_path = "/home/jedi/Telamon/telamon-home-backup/memex/JediLuke/books/moneypenny_reference"

book_tidbit =
  case Books.get_by_slug(book_slug) do
    {:ok, existing} ->
      IO.puts("Book already exists: #{existing.title} (#{existing.uuid})")
      existing

    :error ->
      IO.puts("Creating book tidbit...")

      tidbit =
        Books.new(%{
          "title" => "Moneypenny Reference",
          "slug" => book_slug,
          "description" =>
            "The living reference manual for the Moneypenny agent — chief-of-staff role, sit_rep system, journal_note voice, work-TODOs-from-journal pattern, and accumulated operating knowledge. Authored by Moneypenny, read by anyone who wants to understand or extend the agent.",
          "kind" => :agent_reference,
          "author" => "moneypenny",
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
# wiki roundtrip can de-rehydrate Chapter structs back to string-keyed
# maps (band-aided via migrate_books_rehydrate_structs.exs; real root-
# cause fix pending per Ephemelex Reference ch 49).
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
# Ephemelex Reference's convention):
#   00         — bootstrap (entry point)
#   01-07      — core (pointers into shared knowledge)
#   10-19      — distinctive Moneypenny patterns
#   20-29      — history & context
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
      "Dual-purpose entry chapter: serves as the base prompt for any session running under the moneypenny profile AND the indexed reference to the rest of the book. Identity (chief of staff, not task queue), operating context, the day in one paragraph, the stack, tool surface, section index, posture.",
    "related" => ["ppaa_loop", "backlog"],
    "prerequisites" => []
  },

  # ── Core: pointer chapters into shared knowledge ────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The PPAA Loop — As It Runs for Moneypenny",
    "slug" => "ppaa_loop",
    "order" => 1,
    "path" => Path.join(source_path, "01_ppaa_loop.md"),
    "summary" =>
      "Pointer into the Ephemelex Reference's canonical PPAA chapter, with Moneypenny-specific colouring per phase: journal-first perception, one-coherent-briefing plan, work-ONE-TODO act (not write-briefings), cheap adapt. Fast idle loop via :noop returns.",
    "related" => ["executive_summary", "backlog"],
    "prerequisites" => []
  },

  # ── History & Context (20–29) ───────────────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Luke's Operating Context — The Australia Move and the Organizational Mandate",
    "slug" => "lukes_operating_context",
    "order" => 20,
    "path" => Path.join(source_path, "20_lukes_operating_context.md"),
    "summary" =>
      "Load-bearing. Luke's life context as of 2026-04-21: the organizational mandate (Luke's own words), the two-stage move (Austin → Erie, PA via road trip → Australia September 2026), jobs / consulting / ventures as three parallel income bets, Vann + US citizenship N-400 + container + pets, financial picture, Running Remote conference (GoFish pitch to Stellar Bonds), health + Zepbound + Hypatia-as-physician question, subscription cull + bills audit, digital archive preservation. Everything else in the book serves this chapter's mission.",
    "related" => ["executive_summary", "ppaa_loop", "backlog"],
    "prerequisites" => ["executive_summary"]
  },

  # ── Logbook (60–69) ─────────────────────────────────────────────
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Logbook — Section Overview",
    "slug" => "logbook_overview",
    "order" => 60,
    "path" => Path.join(source_path, "60_section_overview.md"),
    "summary" =>
      "Convention for the rolling logbook (60s range): append-only snapshots of how Moneypenny is actually running. What a good snapshot is, what it is not, reading order newest-first.",
    "related" => ["snapshot_2026_04_21", "backlog"],
    "prerequisites" => ["executive_summary"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Snapshot 2026-04-21 — First Real Cycle + Design Crystallization",
    "slug" => "snapshot_2026_04_21",
    "order" => 61,
    "path" => Path.join(source_path, "61_snapshot_2026_04_21.md"),
    "summary" =>
      "First logbook snapshot. Spec-compliance modernization (rare_phases, brainstorm noop, update_sit_rep cast from adapt). Book renderer root-cause fix (Earmark warnings crashing strict match). First observed complete PPAA cycle with real ask_user and clean auto-resume. Mid-session design crystallization: briefing tidbit as async chat thread; three-channel communication model. First ephemelex_feature_request filed. Engine Room inter-agent-comms panel proposed.",
    "related" => ["logbook_overview", "executive_summary", "ppaa_loop", "backlog"],
    "prerequisites" => ["executive_summary", "ppaa_loop"]
  },

  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Snapshot 2026-04-21 (late) — Operational Use + Fleet Doctrine Crystallization",
    "slug" => "snapshot_2026_04_21_late",
    "order" => 62,
    "path" => Path.join(source_path, "62_snapshot_2026_04_21_late.md"),
    "summary" =>
      "Second same-day snapshot. Covers the ~3-4hr operational session: Luke's full life braindump into §20 (22 sub-sections — AU move, Erie intermediate move, jobs, Vann, dogs, vehicles, insurance, bills, digital archive, Running Remote conference, health + Zepbound); cycle 9 observed live with autonomous WebSearch to confirm conference date/venue + autonomous cross-agent flag dispatch to Finley and Marco; discovery of the silent-drop problem where agent_create_knowledge auto-scopes tags to sender's namespace; crystallization of the inter-agent comms doctrine (tag system as post office) and promotion into Ephemelex Reference as new ch 36; Marco bootstrap handover written; five cross-agent flags dispatched across the session (some by Moneypenny, some by operator assist). The book grew by ~30KB. The fleet's comms architecture is now documented where it belongs.",
    "related" => ["snapshot_2026_04_21", "snapshot_2026_04_21_close", "logbook_overview", "lukes_operating_context", "backlog"],
    "prerequisites" => ["snapshot_2026_04_21", "lukes_operating_context"]
  },

  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Snapshot 2026-04-21 (close) — Session Close and Next-Session Handoff",
    "slug" => "snapshot_2026_04_21_close",
    "order" => 63,
    "path" => Path.join(source_path, "63_snapshot_2026_04_21_close.md"),
    "summary" =>
      "Third same-day snapshot (actual close; mirrors Ephemelex Reference's 63/64/65 convention). Captures: cycle 9 adapt completion, cycle 10 calibrate stuck (step_phases excludes calibrate + inherited noop doesn't trigger phase-complete → filed as ephemelex_feature_request #4, tidbit 6fdcf785), trailer registered ✅, car repairs + insurance claim as new T1 (tidbit 0e49545b), Hippocrates STI flag (342f5806), Marco Austin-real-estate-blogger lead (d0f237b7), feature request #3 for sit_rep-as-tidbit (9028f341). Switchboard-operator framing named. Session totals: 11 tidbits created, 4 feature requests queued, 5 cross-agent flags dispatched, ch 20 + ch 36 written. Next-session handoff: read 62 for narrative, read 63 for recent state, cast force_phase :perceive on Moneypenny if she's stuck in calibrate.",
    "related" => ["snapshot_2026_04_21", "snapshot_2026_04_21_late", "logbook_overview", "lukes_operating_context", "backlog"],
    "prerequisites" => ["snapshot_2026_04_21_late"]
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
      "The book's own roadmap — what chapters exist, what's planned (the sit_rep system, journal_note voice, work-TODOs-from-journal, ask_user pattern, daily briefing structure, privileged_writes guidance, the High Council from the chief-of-staff seat, voicemail backlog, GUI-limit feature requests to Ephemelex), and why the book is deliberately small today.",
    "related" => ["executive_summary", "ppaa_loop", "snapshot_2026_04_21"],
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
