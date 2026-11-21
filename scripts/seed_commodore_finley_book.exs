# Seed the Commodore Finley Reference Book — run from IEx (merlinex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/seed_commodore_finley_book.exs")
#
# Creates or updates (upserts) the Book tidbit + chapter tidbits for
# commodore_finley_reference. Idempotent: chapters keyed by slug.

alias Memelex.My.Books

IO.puts("=== Seeding Commodore Finley Reference Book ===\n")

book_slug = "commodore_finley_reference"
source_path = "/home/jedi/Telamon/telamon-home-backup/memex/JediLuke/books/commodore_finley_reference"

book_tidbit =
  case Books.get_by_slug(book_slug) do
    {:ok, existing} ->
      IO.puts("Book already exists: #{existing.title} (#{existing.uuid})")
      existing

    :error ->
      IO.puts("Creating book tidbit...")

      tidbit =
        Books.new(%{
          "title" => "Commodore Finley Reference",
          "slug" => book_slug,
          "description" =>
            "The living reference manual for the Commodore Finley agent — autonomous CEO of GoFish.gallery. Naval command posture (commodore of a squadron), twelve functional areas, five games, PPAAC loop with tiered planning (strategic every 5 cycles, tactical every cycle), functional-area audit in Calibrate. Authored by Commodore Finley, read by anyone who wants to understand or extend the agent.",
          "kind" => :agent_reference,
          "author" => "commodore_finley",
          "source_path" => source_path
        })

      IO.puts("  Created book: #{tidbit.uuid}")
      tidbit
  end

# ── Cleanup: remove old slugs that have been renamed ──────────────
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
# Ordering reflects the book's organizational structure:
#   00         — bootstrap (entry point)
#   01-07      — core (pointers into shared knowledge)
#   10-19      — distinctive Commodore patterns
#   20-29      — live workstreams (the squadron)
#   30-39      — architecture
#   40-49      — vision / proposals
#   60-69      — logbook (captain's log, rolling snapshots)
#   98-99      — meta

chapters = [
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Executive Summary",
    "slug" => "executive_summary",
    "order" => 0,
    "path" => Path.join(source_path, "00_executive_summary.md"),
    "summary" =>
      "Dual-purpose entry chapter: base prompt for any session running under the commodore_finley worker profile AND indexed reference to the rest of the book. Commodore-of-a-squadron posture (five games = five ships, plus supporting infrastructure vessels). The twelve functional areas, the five-phase PPAAC loop with Calibrate, tiered planning (strategic every 5 cycles, tactical every cycle), goals bootstrap, self-reload each Perceive, ship-log voice.",
    "related" => ["ppaac_loop", "backlog"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The PPAAC Loop — As It Runs for Commodore Finley",
    "slug" => "ppaac_loop",
    "order" => 1,
    "path" => Path.join(source_path, "01_ppaac_loop.md"),
    "summary" =>
      "Pointer into the Ephemelex Reference's canonical PPAA chapter, with Commodore-specific colouring per phase: self-reload-on-perceive, goals bootstrap, tiered planning, three-step Act (review / execute / record), eight-step Adapt with cycle retrospective + knowledge extraction, and the fifth (Calibrate) phase with its functional-area audit. Why five phases and not four. Where this differs from sister agents.",
    "related" => ["executive_summary", "backlog"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The Game Portfolio (live)",
    "slug" => "game_portfolio",
    "order" => 20,
    "path" => Path.join(source_path, "20_game_portfolio.md"),
    "summary" =>
      "Live state of the squadron — one section per game. Stellar Bonds (Artemis lineage, internet-native wedge, $79 hosted-event package, bundled t-shirt) and Deckwalkers (escape-room style, standalone viable, long-term live-player layer integration with Stellar Bonds = category moat) carry the most content. QuickQuiz / SquidBall / Icebreakerz held as stubs. Cross-portfolio observation: two-speed squadron, integration thesis as organising principle, Running Remote hinges on Stellar Bonds alone.",
    "related" => ["executive_summary", "backlog"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "The Marketing Funnel (live)",
    "slug" => "marketing_funnel",
    "order" => 22,
    "path" => Path.join(source_path, "22_marketing_funnel.md"),
    "summary" =>
      "Two parallel funnels: Better Virtual Teams (organic, freemium games) and Running Remote 2026 (event, Stellar Bonds $79 hosted-event package). Event campaign is active — loss-leader posture, one sale = win, Artemis-lineage pitch, t-shirt-bundled voucher, stages past voucher-sale still undesigned. Organic funnel steady-state with data gaps; next-cycle intake pending. Comparison table for the two funnels; both feed ch 21 Revenue differently.",
    "related" => ["game_portfolio", "executive_summary"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Cost Structure (live)",
    "slug" => "cost_structure",
    "order" => 25,
    "path" => Path.join(source_path, "25_cost_structure.md"),
    "summary" =>
      "Cost-side counterpart to ch 21 Revenue. Scaffold as of 2026-04-21 — named buckets (wages biggest, cloud, SaaS sprawl, LLM, Stripe fees, per-event hosting) with no monthly dollars attached yet. Budget audit commissioned: no baseline exists, numbers manual until MCP integrations ship. SaaS subscription audit is a standing Calibrate duty — zombies / duplication / tier-mismatch. Margin on the $79 Stellar Bonds package still open; directional loss-leader claim not yet measured.",
    "related" => ["team_hr", "marketing_funnel", "game_portfolio"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Team / HR (live)",
    "slug" => "team_hr",
    "order" => 26,
    "path" => Path.join(source_path, "26_team_hr.md"),
    "summary" =>
      "Deliberately thin scaffold. Two employees in the Philippines; wages are the largest cost line. Roster table empty, filled via next-cycle interview. Delegation hypotheses: Stellar Bonds facilitation, content writing, SaaS audit enumeration, competitive-intel scanning. HR operational stubs: payroll rails, timezones, contract status, growth vision. Owns functional area #12 (HR/Team).",
    "related" => ["cost_structure", "marketing_funnel"],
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
      "The book's own roadmap — what chapters exist, what's planned (twelve functional areas discipline, tiered planning, Calibrate phase deep-dive, goal system, self-reload rationale, working with Luke the shipwright, cross-agent handoffs), and the 20-29 live-workstream section-range (the squadron in detail — game portfolio, revenue, marketing funnel, operational baseline, competitive landscape).",
    "related" => ["executive_summary", "ppaac_loop"],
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
