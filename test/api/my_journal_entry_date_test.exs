defmodule Memelex.My.JournalEntryDateTest do
  use ExUnit.Case, async: true

  alias Memelex.My.Journal
  alias Memelex.Facts.GregorianCalendar
  alias Memelex.Utils.StringifyDateTimes

  # The relative part of the path `Journal.journal_entry_filepath/1` writes,
  # built from the same pieces (it also creates the file, which a unit test
  # must not do outside a memex).
  defp written_path(datetime) do
    Path.join([
      "/tmp/some_test_memex/journal",
      Integer.to_string(datetime.year),
      GregorianCalendar.month_name(datetime.month),
      StringifyDateTimes.format(datetime, :journal_format) <> ".txt"
    ])
  end

  test "reads back the day of every month's first and last day, and a leap day" do
    dates =
      for month <- 1..12, day <- [1, :last] do
        first = Date.new!(2026, month, 1)
        if day == 1, do: first, else: Date.end_of_month(first)
      end ++ [~D[2028-02-29], ~D[1999-12-31]]

    for date <- dates do
      {:ok, datetime} = DateTime.new(date, ~T[23:30:00])
      assert Journal.entry_date(written_path(datetime)) == {:ok, date}
    end
  end

  test "a path not in the journal's shape is :error" do
    for path <- [
          "/tmp/some_test_memex/notes/shed.txt",
          "/tmp/some_test_memex/journal/2026/Smarch/04-Fri.txt",
          "/tmp/some_test_memex/journal/2026/February/30-Mon.txt",
          "/tmp/some_test_memex/journal/2026/December/13-Sun.md",
          ""
        ] do
      assert Journal.entry_date(path) == :error
    end
  end
end
