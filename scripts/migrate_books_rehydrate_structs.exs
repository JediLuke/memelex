# Migration: Re-rehydrate Book + BookChapter tidbit .data fields as proper structs
#
# Background: Book and BookChapter tidbits SHOULD have their .data field
# shaped as %Memelex.Lib.Structs.MemexConcepts.V01.Book{} or .BookChapter{}.
# Historically, some round-trip paths (wiki save/load, JSON deserialization,
# the Books API's upsert path) dehydrated the data to a plain string-keyed
# map. This caused seeders that use `struct(existing.data, updates)` to
# crash on re-run, because struct/3 requires a struct (or atom) as its
# first argument — not a plain map.
#
# This script fixes any tidbit whose .type claims it's a struct but whose
# .data is a plain map. Idempotent — tidbits with already-struct data are
# skipped.
#
# Run from iex (merlinex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/migrate_books_rehydrate_structs.exs")

alias Memelex.Lib.Structs.MemexConcepts.V01.{Book, BookChapter}

IO.puts("\n=== Migration: Re-rehydrate Book + BookChapter structs ===\n")

# Canonical struct field lists (introspected from %Struct{})
book_fields = Map.keys(%Book{}) -- [:__struct__]
chapter_fields = Map.keys(%BookChapter{}) -- [:__struct__]

IO.puts("Book struct fields: #{inspect(book_fields)}")
IO.puts("BookChapter struct fields: #{inspect(chapter_fields)}")
IO.puts("")

# ── Helper: safe string→atom conversion (no atom-table growth) ─────
safe_to_atom = fn s ->
  try do
    String.to_existing_atom(s)
  rescue
    ArgumentError -> nil
  end
end

# ── Helper: rebuild plain map as proper struct ─────────────────────
rebuild_as_struct = fn module, expected_keys, data ->
  atomized =
    Enum.reduce(data, %{}, fn {k, v}, acc ->
      cond do
        is_atom(k) ->
          Map.put(acc, k, v)

        is_binary(k) ->
          atom = safe_to_atom.(k)
          if atom, do: Map.put(acc, atom, v), else: acc

        true ->
          acc
      end
    end)

  filtered = Map.take(atomized, expected_keys)
  struct(module, filtered)
end

# ── Classification ──────────────────────────────────────────────────
classify = fn tidbit, expected_struct_module ->
  cond do
    is_struct(tidbit.data, expected_struct_module) -> :already_struct
    is_map(tidbit.data) -> :plain_map_needs_fix
    is_nil(tidbit.data) -> :nil_data
    true -> :unexpected_shape
  end
end

# ── Migration runner for one type ───────────────────────────────────
migrate_type = fn label, struct_module, expected_keys ->
  IO.puts("── #{label} ──")

  type_marker = ["struct", struct_module]

  matching =
    Memelex.My.Wiki.all()
    |> Enum.filter(fn t -> t.type == type_marker end)

  IO.puts("  Found #{length(matching)} tidbits of type #{inspect(struct_module)}")

  {fixed, already_ok, errors, skipped} =
    Enum.reduce(matching, {0, 0, [], 0}, fn tidbit, {f, ok, errs, skip} ->
      case classify.(tidbit, struct_module) do
        :already_struct ->
          {f, ok + 1, errs, skip}

        :plain_map_needs_fix ->
          try do
            new_data = rebuild_as_struct.(struct_module, expected_keys, tidbit.data)

            case Memelex.My.Wiki.update(tidbit, %{data: new_data}) do
              {:ok, _updated} ->
                IO.puts("    FIXED: #{tidbit.title} (#{tidbit.uuid})")
                {f + 1, ok, errs, skip}

              other ->
                IO.puts("    ERROR updating #{tidbit.uuid}: #{inspect(other)}")
                {f, ok, [{tidbit.uuid, {:update_failed, other}} | errs], skip}
            end
          rescue
            e ->
              IO.puts("    EXCEPTION on #{tidbit.uuid}: #{Exception.message(e)}")
              {f, ok, [{tidbit.uuid, {:exception, e}} | errs], skip}
          end

        :nil_data ->
          IO.puts("    SKIP (nil data): #{tidbit.uuid} — #{tidbit.title}")
          {f, ok, errs, skip + 1}

        :unexpected_shape ->
          IO.puts("    SKIP (unexpected shape): #{tidbit.uuid} — #{inspect(tidbit.data, limit: 3)}")
          {f, ok, errs, skip + 1}
      end
    end)

  IO.puts("  #{label} summary:")
  IO.puts("    already struct:     #{already_ok}")
  IO.puts("    fixed (map→struct): #{fixed}")
  IO.puts("    skipped:            #{skipped}")
  IO.puts("    errors:             #{length(errors)}")

  if errors != [] do
    IO.puts("  Errors detail:")
    Enum.each(errors, fn {uuid, reason} ->
      IO.puts("    #{uuid} → #{inspect(reason, limit: 5)}")
    end)
  end

  IO.puts("")
  {fixed, already_ok, length(errors), skipped}
end

# ── Run ─────────────────────────────────────────────────────────────
{book_fixed, book_ok, book_errs, book_skip} = migrate_type.("Books", Book, book_fields)
{ch_fixed, ch_ok, ch_errs, ch_skip} = migrate_type.("BookChapters", BookChapter, chapter_fields)

IO.puts("=== Migration complete ===")
IO.puts("  Books:    #{book_fixed} fixed, #{book_ok} already OK, #{book_skip} skipped, #{book_errs} errors")
IO.puts("  Chapters: #{ch_fixed} fixed, #{ch_ok} already OK, #{ch_skip} skipped, #{ch_errs} errors")

total_fixed = book_fixed + ch_fixed
total_errs = book_errs + ch_errs

cond do
  total_fixed == 0 and total_errs == 0 ->
    IO.puts("\n  All tidbits already in correct struct shape. No migration needed.")

  total_fixed > 0 and total_errs == 0 ->
    IO.puts("\n  Migration successful — #{total_fixed} tidbits re-rehydrated.")

  total_errs > 0 ->
    IO.puts("\n  Migration completed with #{total_errs} errors — investigate above.")
end
