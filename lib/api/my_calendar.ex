defmodule Memelex.My.Calendar do
  @moduledoc """
  Calendar API — date-tagged tidbits as the calendar.

  Per memex doctrine (see `moneypenny_reference` ch 21), anything tied to
  a specific calendar day is tagged with `YYYY-MM-DD` ISO date strings.
  This module exposes those dated tidbits as a calendar-shaped API.

  No separate calendar database — the tag IS the calendar entry.

  ## Conventions

  - Date tag format: `YYYY-MM-DD` (e.g. `"2026-05-05"`).
  - Recurring series → one tidbit per occurrence, each with its own date tag.
  - Multi-day items → one tag per day in the range.
  - Items genuinely calendar-shaped (events, lessons, appointments, trips)
    pair the date tag with the `calendar_event` tag. Other date-tagged tidbits
    (daily briefings, dated journal entries) don't.

  ## Examples

      # Date primitives
      Memelex.My.Calendar.today()         # ~D[2026-05-04]
      Memelex.My.Calendar.this_week()     # %{start: ..., end: ...}

      # Tidbit queries
      Memelex.My.Calendar.tidbits_today()
      Memelex.My.Calendar.events_today()              # filter to calendar_event
      Memelex.My.Calendar.tidbits_for_date(~D[2026-05-05])
      Memelex.My.Calendar.upcoming(7)                 # next 7 days
      Memelex.My.Calendar.agenda(7)                   # events grouped by date
  """

  # ── Date primitives ──────────────────────────────────────────────────

  def today do
    # TODO use my current timezone here (but save everything in UTC or unix time)
    Date.utc_today()
  end

  def this_week do
    today = Date.utc_today()

    # Assuming the week starts on Sunday
    %{
      start: Date.beginning_of_week(today, :sunday),
      end: Date.end_of_week(today, :sunday)
    }
  end

  def this_month do
    today = Date.utc_today()

    %{
      start: Date.beginning_of_month(today),
      end: Date.end_of_month(today)
    }
  end

  def next_month do
    today = Date.utc_today() |> Timex.shift(months: 1)

    %{
      start: Date.beginning_of_month(today),
      end: Date.end_of_month(today)
    }
  end

  # ── Tidbit queries ───────────────────────────────────────────────────

  @doc """
  Tidbits tagged with today's date (UTC).

  Returns a list of `%Memelex.TidBit{}`. Includes everything tagged with
  today's `YYYY-MM-DD` — events, daily briefings, journal entries, etc.
  Use `events_only/1` to filter to calendar-event-tagged ones.
  """
  @spec tidbits_today() :: [Memelex.TidBit.t()]
  def tidbits_today, do: tidbits_for_date(Date.utc_today())

  @doc "Tidbits tagged with tomorrow's date."
  @spec tidbits_tomorrow() :: [Memelex.TidBit.t()]
  def tidbits_tomorrow, do: tidbits_for_date(Date.add(Date.utc_today(), 1))

  @doc "Tidbits tagged with yesterday's date."
  @spec tidbits_yesterday() :: [Memelex.TidBit.t()]
  def tidbits_yesterday, do: tidbits_for_date(Date.add(Date.utc_today(), -1))

  @doc """
  Tidbits tagged with the given date.

  Accepts a `%Date{}` or an ISO date string.
  """
  @spec tidbits_for_date(Date.t() | String.t()) :: [Memelex.TidBit.t()]
  def tidbits_for_date(%Date{} = date), do: tidbits_for_date(Date.to_iso8601(date))

  def tidbits_for_date(iso_date) when is_binary(iso_date) do
    case Memelex.My.Wiki.find_all(tagged: iso_date) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  @doc """
  Tidbits tagged with any date in the next `n` days, starting today.
  """
  @spec upcoming(non_neg_integer()) :: [Memelex.TidBit.t()]
  def upcoming(n) when is_integer(n) and n >= 0 do
    today = Date.utc_today()
    between(today, Date.add(today, n))
  end

  @doc "Tidbits tagged with any date in the past `n` days (including today)."
  @spec recent(non_neg_integer()) :: [Memelex.TidBit.t()]
  def recent(n) when is_integer(n) and n >= 0 do
    today = Date.utc_today()
    between(Date.add(today, -n), today)
  end

  @doc """
  Tidbits tagged with any date in the inclusive range `start_date..end_date`.

  Returns a flat de-duplicated list (a multi-day item appears once even
  if it has multiple date tags in the range).
  """
  @spec between(Date.t(), Date.t()) :: [Memelex.TidBit.t()]
  def between(%Date{} = start_date, %Date{} = end_date) do
    Date.range(start_date, end_date)
    |> Enum.flat_map(&tidbits_for_date/1)
    |> Enum.uniq_by(& &1.uuid)
  end

  # ── Filtering + grouping helpers ─────────────────────────────────────

  @doc """
  Filter a list of tidbits to those genuinely calendar-shaped
  (i.e. tagged `calendar_event`).

  Useful for excluding daily briefings / dated notes when you only want
  events / appointments / trips.
  """
  @spec events_only([Memelex.TidBit.t()]) :: [Memelex.TidBit.t()]
  def events_only(tidbits) when is_list(tidbits) do
    Enum.filter(tidbits, fn t -> Enum.member?(t.tags || [], "calendar_event") end)
  end

  @doc "Tidbits today that are tagged `calendar_event` (events only, no briefings/journals)."
  @spec events_today() :: [Memelex.TidBit.t()]
  def events_today, do: tidbits_today() |> events_only()

  @doc """
  Group a list of tidbits by their date tag(s), returning
  `%{Date.t() => [tidbit, ...]}`.

  A multi-day item appears under each of its date tags. Items without
  a parseable date tag are dropped.
  """
  @spec by_date([Memelex.TidBit.t()]) :: %{Date.t() => [Memelex.TidBit.t()]}
  def by_date(tidbits) when is_list(tidbits) do
    tidbits
    |> Enum.flat_map(fn t ->
      (t.tags || [])
      |> Enum.flat_map(fn tag ->
        case Date.from_iso8601(tag) do
          {:ok, date} -> [{date, t}]
          _ -> []
        end
      end)
    end)
    |> Enum.group_by(fn {date, _t} -> date end, fn {_date, t} -> t end)
  end

  @doc """
  Convenience: agenda for the next `n` days, only events, grouped by date.

  Returns a sorted-by-date list of `{date, [tidbit, ...]}` tuples.
  Empty days are omitted.
  """
  @spec agenda(non_neg_integer()) :: [{Date.t(), [Memelex.TidBit.t()]}]
  def agenda(n \\ 7) when is_integer(n) and n >= 0 do
    upcoming(n)
    |> events_only()
    |> by_date()
    |> Enum.sort_by(fn {date, _} -> date end, Date)
  end
end
