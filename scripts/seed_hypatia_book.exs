# Seed the Hypatia Reference Book — run from IEx (merlinex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/seed_hypatia_book.exs")
#
# Creates or updates (upserts) the Book tidbit + chapter tidbits for
# hypatia_reference. Idempotent: chapters keyed by slug. If a chapter
# already exists, its path/order/title/summary/related/prerequisites are
# updated to match the seed — supports renames and reorganization.
#
# Modeled on seed_ephemelex_book.exs; preserves Hypatia's existing prompt,
# code, and knowledge tidbits unchanged. The book is superstructure over
# her existing corpus, not a replacement.

alias Memelex.My.Books

IO.puts("=== Seeding Hypatia Reference Book ===\n")

book_slug = "hypatia_reference"
source_path = "/home/jedi/Telamon/telamon-home-backup/memex/JediLuke/books/hypatia_reference"

book_tidbit =
  case Books.get_by_slug(book_slug) do
    {:ok, existing} ->
      IO.puts("Book already exists: #{existing.title} (#{existing.uuid})")
      existing

    :error ->
      existing_chapters = Memelex.My.Wiki.find_all(tagged: "book:#{book_slug}")

      if length(existing_chapters) > 0 do
        raise """
        Aborting book creation: #{length(existing_chapters)} chapter tidbits
        tagged "book:#{book_slug}" already exist without a book. Likely a
        transient read during reload; retry in a moment.
        """
      end

      IO.puts("Creating book tidbit...")

      tidbit =
        Books.new(%{
          "title" => "Hypatia Reference",
          "slug" => book_slug,
          "description" =>
            "The living reference manual for Hypatia — librarian agent of the Fluxus Scenic ecosystem. Mission, method, synthesised Scenic patterns, and logbook. Parallel artefact to the Ephemelex Reference; preserves Hypatia's existing prompt and knowledge corpus unchanged.",
          "kind" => :agent_reference,
          "author" => "hypatia",
          "source_path" => source_path
        })

      IO.puts("Created: #{tidbit.title} (#{tidbit.uuid})")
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
upsert = fn attrs ->
  slug = attrs["slug"]

  case Books.chapter_by_slug(book_slug, slug) do
    {:ok, existing} ->
      updated_data =
        struct(existing.data, %{
          title: attrs["title"],
          order: attrs["order"],
          path: attrs["path"],
          summary: attrs["summary"],
          related: attrs["related"] || [],
          prerequisites: attrs["prerequisites"] || [],
          updated_at: DateTime.utc_now() |> DateTime.to_iso8601()
        })

      Memelex.My.Wiki.update(existing, %{data: updated_data})
      IO.puts("  Updated: [#{attrs["order"]}] #{attrs["title"]}")

    :error ->
      tidbit = Books.new_chapter(attrs)
      IO.puts("  Created: [#{attrs["order"]}] #{attrs["title"]} (#{tidbit.uuid})")
  end
end

# ── Chapter definitions ───────────────────────────────────────────
chapters = [
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Executive Summary",
    "slug" => "executive_summary",
    "order" => 0,
    "path" => Path.join(source_path, "00_executive_summary.md"),
    "summary" =>
      "Dual-purpose entry chapter: base prompt for any Hypatia session AND indexed reference. Identity (scholar of Alexandria, librarian for Franklin + Ephemelex), mission (synthesise Scenic patterns, verify against code, cross-pollinate), tool surface, philosophy, section index, pick-up sequence. Preserves content parity with the existing hypatia_prompt.md while adding book-as-artefact framing.",
    "related" => ["scenic_patterns_overview", "backlog"],
    "prerequisites" => []
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Scenic Patterns Reference — Overview",
    "slug" => "scenic_patterns_overview",
    "order" => 10,
    "path" => Path.join(source_path, "10_scenic_patterns_overview.md"),
    "summary" =>
      "Topical map into Hypatia's synthesised corpus of Scenic patterns (tagged scenic_patterns in the wiki). Lists the 13 current entries grouped by topic (rendering, input, components, async, testing), explains the chapter-vs-tidbit split (chapters for stable prose, tidbits for append + refine + cross-link), names coverage gaps.",
    "related" => ["executive_summary", "backlog"],
    "prerequisites" => ["executive_summary"]
  },
  %{
    "book_uuid" => book_tidbit.uuid,
    "book_slug" => book_slug,
    "title" => "Backlog",
    "slug" => "backlog",
    "order" => 99,
    "path" => Path.join(source_path, "99_backlog.md"),
    "summary" =>
      "Book roadmap: what exists, what's planned, what's deferred. Covers planned reference chapters (consolidation of rendering, input, components, state management, performance tidbits into chapter prose), logbook section convention, and open non-chapter work (spec compliance audit, knowledge-tag consolidation, dedup of hypatia_knowledge, web-research cadence).",
    "related" => ["executive_summary", "scenic_patterns_overview"],
    "prerequisites" => []
  }
]

IO.puts("\nUpserting #{length(chapters)} chapters...\n")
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
