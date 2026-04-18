defmodule Memelex.Lib.Structs.MemexConcepts.V01.BookChapter do
  @moduledoc """
  A chapter within a Book.

  For `:agent_reference` books, the chapter's body lives as a markdown file
  on disk at `path` — the tidbit holds the *superstructure* (title, order,
  cross-references) while the .md file holds the content. This keeps prose
  git-diffable and directly readable by agents, while the tidbit gives
  relative meaning (ordering, related chapters, prerequisites).

  ## Fields

  - `book_uuid`: parent book tidbit UUID
  - `title`: chapter title
  - `slug`: stable identifier (e.g., "ppaa_loop")
  - `order`: integer, controls sequence
  - `path`: absolute path to the .md file (for :agent_reference kind)
  - `summary`: 1-2 line blurb for agent recall (cheap index lookup)
  - `related`: list of related chapter slugs (soft links)
  - `prerequisites`: list of chapter slugs that should be read first
  - `last_cycle`: cycle number when last updated
  """

  @derive Jason.Encoder

  defstruct book_uuid: nil,
            title: nil,
            slug: nil,
            order: 0,
            path: nil,
            summary: nil,
            related: [],
            prerequisites: [],
            last_cycle: nil,
            created_at: nil,
            updated_at: nil

  @type t :: %__MODULE__{
          book_uuid: String.t() | nil,
          title: String.t() | nil,
          slug: String.t() | nil,
          order: non_neg_integer(),
          path: String.t() | nil,
          summary: String.t() | nil,
          related: [String.t()],
          prerequisites: [String.t()],
          last_cycle: non_neg_integer() | nil,
          created_at: String.t() | nil,
          updated_at: String.t() | nil
        }

  def new(%{"book_uuid" => book_uuid, "title" => title, "slug" => slug} = params) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    %__MODULE__{
      book_uuid: book_uuid,
      title: title,
      slug: slug,
      order: params["order"] || 0,
      path: params["path"],
      summary: params["summary"],
      related: params["related"] || [],
      prerequisites: params["prerequisites"] || [],
      last_cycle: params["last_cycle"],
      created_at: params["created_at"] || now,
      updated_at: params["updated_at"] || now
    }
  end
end
