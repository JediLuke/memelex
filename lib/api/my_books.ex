defmodule Memelex.My.Books do
  @moduledoc """
  Books are structured reference material — an agent's Confluence to go with
  its Projects (Jira). Generic by design so it can ultimately hold external
  books, library docs, reading logs, etc.

  Tag convention:

  - Book tidbits: `"my_books"`
  - Chapter tidbits: `"my_books_chapter"` + `"book:<slug>"`

  The "book:<slug>" tag lets us query a single book's chapters cheaply
  without knowing the book UUID upfront.
  """

  alias Memelex.Lib.Structs.MemexConcepts.V01.Book
  alias Memelex.Lib.Structs.MemexConcepts.V01.BookChapter

  # ── Book creation ───────────────────────────────────────────────

  def new(%Book{} = book) do
    Memelex.My.Wiki.new(%{
      title: "Book: #{book.title}",
      data: book,
      tags: ["my_books"],
      type: {:struct, Book}
    })
  end

  def new(params) when is_map(params) do
    %Book{} = book = Book.new(params)
    new(book)
  end

  # ── Chapter creation ────────────────────────────────────────────

  def new_chapter(%BookChapter{} = chapter) do
    Memelex.My.Wiki.new(%{
      title: "Chapter: #{chapter.title}",
      data: chapter,
      tags: ["my_books_chapter", "book:#{chapter_book_slug(chapter)}"],
      type: {:struct, BookChapter}
    })
  end

  def new_chapter(params) when is_map(params) do
    %BookChapter{} = chapter = BookChapter.new(params)

    # resolve the book slug once, stash it on the struct's metadata trail
    # via the book:<slug> tag (not on the struct itself — keeps it clean)
    Memelex.My.Wiki.new(%{
      title: "Chapter: #{chapter.title}",
      data: chapter,
      tags: ["my_books_chapter", "book:#{params["book_slug"]}"],
      type: {:struct, BookChapter}
    })
  end

  defp chapter_book_slug(%BookChapter{book_uuid: uuid}) when is_binary(uuid) do
    case get(uuid) do
      {:ok, tidbit} -> tidbit.data.slug
      _ -> "unknown"
    end
  end

  # ── Queries ─────────────────────────────────────────────────────

  def all do
    Memelex.My.Wiki.all()
    |> Enum.filter(fn tidbit -> "my_books" in (tidbit.tags || []) end)
  end

  def list do
    all() |> Enum.map(& &1.title)
  end

  def get(uuid) when is_binary(uuid) do
    Memelex.My.Wiki.get(uuid)
  end

  def get_by_slug(slug) when is_binary(slug) do
    case Enum.find(all(), fn t ->
           is_map(t.data) and
             (Map.get(t.data, :slug) == slug or Map.get(t.data, "slug") == slug)
         end) do
      nil -> :error
      tidbit -> {:ok, tidbit}
    end
  end

  def update(uuid, changes) when is_binary(uuid) and is_map(changes) do
    with {:ok, tidbit} <- get(uuid) do
      book = tidbit.data
      updated = struct(book, changes)
      updated = %{updated | updated_at: DateTime.utc_now() |> DateTime.to_iso8601()}
      Memelex.My.Wiki.update(tidbit, %{data: updated})
    end
  end

  # ── Chapter queries ─────────────────────────────────────────────

  @doc """
  Return all chapter tidbits for a book (by slug), ordered by chapter.order.
  Cheap — queries by the "book:<slug>" tag.
  """
  def chapters_for(book_slug) when is_binary(book_slug) do
    Memelex.My.Wiki.all()
    |> Enum.filter(fn t ->
      tags = t.tags || []
      "my_books_chapter" in tags and "book:#{book_slug}" in tags
    end)
    |> Enum.sort_by(fn t -> Map.get(t.data, :order) || Map.get(t.data, "order") || 0 end)
  end

  def chapter_by_slug(book_slug, chapter_slug)
      when is_binary(book_slug) and is_binary(chapter_slug) do
    case Enum.find(chapters_for(book_slug), fn t ->
           is_map(t.data) and
             (Map.get(t.data, :slug) == chapter_slug or Map.get(t.data, "slug") == chapter_slug)
         end) do
      nil -> :error
      tidbit -> {:ok, tidbit}
    end
  end

  @doc """
  Return the order-0 chapter (the executive summary / bootstrap prompt).
  Convention: every reference book has one, slug usually `executive_summary`,
  filename `00_*.md`. Returns `{:ok, tidbit}` or `:error` if no order-0 chapter.
  """
  def exec_summary(book_slug) when is_binary(book_slug) do
    case Enum.find(chapters_for(book_slug), fn t -> Map.get(t.data, :order, -1) == 0 end) do
      nil -> :error
      tidbit -> {:ok, tidbit}
    end
  end

  @doc """
  Return the logbook chapters for a book — chapters with order >= 60, sorted
  newest-first (highest order to lowest). Convention: chapter 60 is the section
  overview, 61+ are dated snapshots. Together they form the agent's append-only
  record of what happened over time, in their own voice.
  """
  def logbook(book_slug) when is_binary(book_slug) do
    chapters_for(book_slug)
    |> Enum.filter(fn t ->
      order = Map.get(t.data, :order, 0)
      order >= 60 and order <= 69
    end)
    |> Enum.sort_by(fn t -> Map.get(t.data, :order, 0) end, :desc)
  end

  @doc """
  Read the .md body for a chapter tidbit (whose data is a BookChapter struct
  with `:path`). Returns the file contents as a string, or `nil` if path is
  missing / unreadable.
  """
  def read_body(%Memelex.TidBit{data: %BookChapter{path: path}}) when is_binary(path) do
    case File.read(path) do
      {:ok, contents} -> contents
      _ -> nil
    end
  end
  def read_body(_), do: nil
end
