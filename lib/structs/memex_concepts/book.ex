defmodule Memelex.Lib.Structs.MemexConcepts.V01.Book do
  @moduledoc """
  A Book is a structured collection of reference material.

  Books are symbiotic with Projects: Projects track *what we are doing*,
  Books track *what we know*. An agent juggles both.

  The struct is polymorphic via `kind`:

  - `:agent_reference` — an agent's own encyclopedia. Chapters are markdown
    files in a directory on disk, referenced from chapter tidbits. First
    concrete kind.
  - `:external` — a book out in the world (reading log, ISBN, quotes). No
    `source_path`; notes live in chapter tidbits. Future.
  - `:imported_docs` — web documentation cached locally. Future.

  ## Fields

  - `title`: human-readable title
  - `slug`: stable identifier (used in URLs like /book/:slug)
  - `description`: one-paragraph blurb
  - `kind`: polymorphic dispatcher (see above)
  - `author`: agent name, person, library, etc.
  - `source_path`: for :agent_reference, directory containing .md files
  - `chapters`: ordered list of BookChapter tidbit UUIDs
  - `metadata`: kind-specific extras (ISBN, URL, published, etc.)
  """

  @derive Jason.Encoder

  defstruct title: nil,
            slug: nil,
            description: nil,
            kind: :agent_reference,
            author: nil,
            source_path: nil,
            chapters: [],
            metadata: %{},
            created_at: nil,
            updated_at: nil

  @type kind :: :agent_reference | :external | :imported_docs

  @type t :: %__MODULE__{
          title: String.t() | nil,
          slug: String.t() | nil,
          description: String.t() | nil,
          kind: kind(),
          author: String.t() | nil,
          source_path: String.t() | nil,
          chapters: [String.t()],
          metadata: map(),
          created_at: String.t() | nil,
          updated_at: String.t() | nil
        }

  def new(%{"title" => title, "slug" => slug} = params) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    %__MODULE__{
      title: title,
      slug: slug,
      description: params["description"],
      kind: parse_atom(params["kind"], :agent_reference),
      author: params["author"],
      source_path: params["source_path"],
      chapters: params["chapters"] || [],
      metadata: params["metadata"] || %{},
      created_at: params["created_at"] || now,
      updated_at: params["updated_at"] || now
    }
  end

  defp parse_atom(nil, default), do: default
  defp parse_atom(val, _default) when is_atom(val), do: val
  defp parse_atom(val, default) when is_binary(val) do
    try do
      String.to_existing_atom(val)
    rescue
      _ -> default
    end
  end
end
