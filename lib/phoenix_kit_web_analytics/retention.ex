defmodule PhoenixKitWebAnalytics.Retention do
  @moduledoc """
  Keeps the events table from growing without bound.

  Analytics is the one table in a PhoenixKit app that grows with *traffic*
  rather than with content, so it needs a story for old data from day one.
  Once an hour this process:

  1. **Rolls up** completed days into `PhoenixKitWebAnalytics.Schemas.DailyStat`
     rows — page views, visitors, sessions, bounces, and total session
     seconds, per site — with the breakdowns in `DailyDim` and the day's
     automated traffic, per rule and bot name, in `DailyBot`.
  2. **Prunes**, only when an operator switched automatic deletion on
     (`web_analytics_auto_prune`, off by default on every install): raw
     events older than `web_analytics_retention_days` (365; `0` keeps them),
     in batches and only for days that were rolled up first, visitor profiles
     not seen for as long, and recordings older than
     `web_analytics_recording_retention_days` (30; `0` keeps them).

  With automatic deletion off, the hourly pass deletes nothing: raw rows stay
  until someone deletes them ("Roll up & prune now", or switching the setting
  on). The long-range trend line is permanent either way. What is lost at the retention horizon is the ability to break an old day
  down by page or referrer — see `PhoenixKitWebAnalytics.Reports` for how
  reports handle the boundary.

  ## The watermark

  Progress is a single date — "every day up to and including this one is
  rolled up" — kept in the `web_analytics_rolled_through` setting. Each pass
  walks forward from it — at most #{60} days, and no new day once it has spent
  ten minutes (`rollup_budget_ms`), so a first run against a large backlog
  spreads over several hours — and advances it only past days whose rollup
  committed, stopping at the first that fails. It is saved as the walk goes,
  so a pass cut off part way keeps the days it finished. Prune never deletes past the watermark, and does
  nothing at all if the watermark can't be read: a database hiccup must cost
  an hour of compaction, never a day of history.

  A day is re-rolled by the passes in the first #{5} hours after it ends. A
  hit that was being written as midnight passed lands in "yesterday" after
  that day's first rollup, and a visit of the day's last hours made only of
  client-script pages gets its no-JavaScript verdict up to four hours after
  it started (`PhoenixKitWebAnalytics.BotSignals`); a re-roll picks both up,
  and replacing the day whole makes it idempotent. After that the day is final — re-rolling it every hour
  would re-read a whole day of raw events 24 times for nothing.

  Each breakdown keeps at most #{5_000} values per day (the most visited), so a
  site with an id in every URL can't turn one day's rollup into a million
  rows. The long tail below that still counts in the day's totals.

  Sessions from before schema V3 get their first hit marked here too
  (`backfill_session_starts/0`), a batch at a time, so the migration never
  rewrites a large table in one statement.

  Days are UTC days, bounded with `inserted_at` ranges — never with a
  `DATE(...)` cast, which would depend on the database session's time zone.

  ## Scheduling

  The first run is deliberately a couple of minutes after boot: a host restart
  should not spend its first seconds deleting rows while it is also serving the
  post-deploy traffic spike. While tracking is off a pass runs only when
  automatic deletion is on: the operator asked for data past those ages to
  go, and stopping collection doesn't take that back. Its rollup runs too, or
  pruning would stall at the watermark.
  """

  use GenServer

  require Logger

  import Ecto.Query

  alias PhoenixKit.Settings
  alias PhoenixKit.Settings.Setting
  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.Dimensions
  alias PhoenixKitWebAnalytics.Schemas.DailyBot
  alias PhoenixKitWebAnalytics.Schemas.DailyDim
  alias PhoenixKitWebAnalytics.Schemas.DailyStat
  alias PhoenixKitWebAnalytics.Schemas.Event
  alias PhoenixKitWebAnalytics.SessionStats
  alias PhoenixKitWebAnalytics.Tracking
  alias PhoenixKitWebAnalytics.TrafficFlags

  @interval_ms :timer.hours(1)
  @boot_delay_ms :timer.minutes(2)
  @max_days_per_run 60
  @delete_batch 5_000
  @max_delete_batches 200
  @reroll_days 2
  # Past the latest no-JavaScript verdict on a day's last visits: two hours
  # to report, a two-hour window, and a pass that may run up to an hour late.
  @settle_seconds 5 * 3600
  @max_dim_rows 5_000
  @max_custom_reasons 20
  # The reasons the daily bot rollup names by itself (Dimensions.bots/1).
  @rule_reasons ~w(no_js rate webdriver prefetch user_agent other)
  @backfill_batch 5_000
  @max_backfill_batches 100
  @backfill_key "web_analytics_session_starts_backfilled"
  @stat_fields ~w(pageviews visitors events exits engaged_ms_sum engaged_count scroll_sum
                  scroll_count duration_ms_sum duration_count)a
  @watermark_key "web_analytics_rolled_through"
  @rollup_timeout :timer.minutes(10)
  @rollup_budget_ms :timer.minutes(10)
  @rollup_checkpoint_ms :timer.seconds(30)

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Runs a rollup + prune pass immediately, in the caller's process.

  Returns `%{rolled_up: days, pruned: rows}`. Used by the admin settings page's
  "Run now" action and by tests, which need the work to happen on the sandbox
  connection.

  Prunes by the configured ages whether or not automatic deletion is on —
  it is what a person clicked. `prune: false` only rolls up and backfills
  (the hourly pass while automatic deletion is off).
  """
  @spec run(keyword()) :: %{rolled_up: non_neg_integer(), pruned: non_neg_integer()}
  def run(opts \\ []) do
    prune? = Keyword.get(opts, :prune, true)

    # One pass at a time across every node: "Run now" and each node's hourly
    # timer would otherwise re-aggregate the same days side by side. The lock
    # is session-level, so it's taken and released on one checked-out
    # connection; a pass that finds it held skips rather than queueing.
    #
    # The checkout carries the pass's deadline: on a checked-out connection
    # the pool times the whole checkout, not each query, so the repo's default
    # 15 s here would cut every pass that has a slow day in it.
    repo().checkout(fn -> locked_pass(prune?) end, pass_options())
  end

  @doc false
  # How long one pass may hold its connection: the hour between passes (the
  # next one skips while this one holds the lock), or `rollup_timeout` when
  # that is set longer.
  @spec pass_options() :: [timeout: pos_integer()]
  def pass_options, do: [timeout: max(@interval_ms, Keyword.fetch!(slow(), :timeout))]

  defp locked_pass(prune?) do
    if try_lock() do
      try do
        with_statement_timeout(fn ->
          # Each step on its own: one that fails (a day's rollup cut off, a
          # prune's lock wait) costs its own work this hour, not every step
          # after it.
          step(:backfill_session_starts, &backfill_session_starts/0)
          step(:judge_no_js, fn -> PhoenixKitWebAnalytics.BotSignals.judge_no_js() end)
          if prune?, do: step(:prune_recordings, &PhoenixKitWebAnalytics.Recordings.prune/0)
          if prune?, do: step(:prune_profiles, &PhoenixKitWebAnalytics.Profiles.prune/0)
          rolled_up = step(:rollup_pending_days, fn -> rollup_pending_days() end)
          pruned = if prune?, do: step(:prune_old_events, &prune_old_events/0), else: 0
          %{rolled_up: count_or_zero(rolled_up), pruned: count_or_zero(pruned)}
        end)
      after
        # Reports (and the cached watermark) re-read what this pass changed
        # — even when a step failed after others had already changed it.
        PhoenixKitWebAnalytics.ReportCache.clear()
        # On a connection the checkout deadline (or the network) killed, the
        # unlock fails too; it must not replace the error that ended the pass.
        # A session advisory lock dies with its connection, so nothing leaks.
        quietly("advisory unlock", &unlock/0)
      end
    else
      Logger.info("[WebAnalytics] retention pass skipped: another pass is running")
      %{rolled_up: 0, pruned: 0}
    end
  end

  # Runs one step of the pass. A step that raises, throws or exits is logged
  # by name and answers 0, and the pass goes on: when the connection itself
  # died, each later step fails the same way and logs, and the pass ends.
  defp step(name, fun) do
    test_hook({:step, name})
    fun.()
  rescue
    error ->
      Logger.warning("[WebAnalytics] retention: #{name} failed: #{Exception.message(error)}")
      0
  catch
    kind, reason ->
      Logger.warning("[WebAnalytics] retention: #{name} failed: #{inspect({kind, reason})}")
      0
  end

  defp count_or_zero(count) when is_integer(count), do: count
  defp count_or_zero(_other), do: 0

  # A test seam, unset outside tests: `config :phoenix_kit_web_analytics,
  # :retention_test_hook` set to a one-argument function, called with
  # `{:step, name}` before each step of a pass and `{:day, date}` before each
  # day of the forward roll, so a test can make either fail part way.
  defp test_hook(event) do
    case Application.get_env(:phoenix_kit_web_analytics, :retention_test_hook) do
      hook when is_function(hook, 1) -> hook.(event)
      _ -> :ok
    end
  end

  @doc "Asks the running process to do a pass. Returns immediately."
  @spec run_async() :: :ok
  def run_async do
    if pid = Process.whereis(__MODULE__), do: send(pid, :run)
    :ok
  end

  @impl GenServer
  def init(_opts) do
    schedule(@boot_delay_ms)
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:run, state) do
    maybe_run()
    schedule(@interval_ms)
    {:noreply, state}
  end

  def handle_info(message, state) do
    Logger.debug("[WebAnalytics] Retention ignored #{inspect(message)}")
    {:noreply, state}
  end

  # ── rollup ────────────────────────────────────────────────────────────────

  @doc """
  Rolls up the completed days past the watermark, and re-rolls the last
  #{@reroll_days}.

  Returns the number of newly rolled-up days that had traffic and whose
  progress was saved. At most #{@max_days_per_run} days are handled per pass,
  and no new day is started once the pass has spent its time budget
  (`rollup_budget_ms`, default 10 minutes; the first day always runs); the
  rest roll next pass. Stops at the first day whose rollup fails, so the
  watermark never skips a day. The watermark is saved as the roll goes (see
  `rollup_checkpoint_ms`), so a pass cut off part way keeps the days it
  finished.
  """
  @spec rollup_pending_days(DateTime.t()) :: non_neg_integer()
  def rollup_pending_days(now \\ DateTime.utc_now()) do
    yesterday = Date.add(DateTime.to_date(now), -1)

    case first_pending_date(yesterday) do
      {:ok, nil} ->
        reroll_recent(yesterday, nil, now)
        0

      {:ok, first} ->
        last = Enum.min([Date.add(first, @max_days_per_run - 1), yesterday], Date)
        # Days the budget leaves un-rolled are past `first`, so reroll_recent
        # skips them too: they are new days for the next pass, not re-rolls.
        count = roll_forward(Date.range(first, last))
        reroll_recent(yesterday, first, now)
        count

      :error ->
        0
    end
  end

  @doc """
  The last day known to be fully rolled up, or `nil` when nothing has been
  rolled up yet. `:error` when the setting can't be read.
  """
  @spec rolled_through() :: {:ok, Date.t() | nil} | :error
  def rolled_through do
    case read_setting!(@watermark_key) do
      nil -> {:ok, nil}
      value -> {:ok, parse_date(value)}
    end
  rescue
    error ->
      Logger.warning("[WebAnalytics] could not read the rollup watermark: #{inspect(error)}")
      :error
  catch
    :exit, reason ->
      Logger.warning("[WebAnalytics] could not read the rollup watermark: #{inspect(reason)}")
      :error
  end

  @doc """
  Runs `fun` holding the lock the hourly pass holds, on one connection, so
  the two never change or rebuild the same days side by side. Waits up to
  `:wait_ms` (60 s by default) for a running pass, then gives up with
  `{:error, :busy}`. `:timeout` bounds the whole call (an hour by default)
  and `rollup_timeout` each statement, as in a pass.
  For a change made by hand to events that are already rolled up — see
  `PhoenixKitWebAnalytics.Bots.mark/3`.
  """
  @spec with_lock((-> result), keyword()) :: result | {:error, :busy} when result: term()
  def with_lock(fun, opts \\ []) when is_function(fun, 0) do
    # On a checked-out connection the pool times the whole checkout, not each
    # query: the default 15 s would cut a rebuild of more than a few days.
    repo().checkout(
      fn ->
        if wait_for_lock(Keyword.get(opts, :wait_ms, 60_000)) do
          try do
            with_statement_timeout(fun)
          after
            PhoenixKitWebAnalytics.ReportCache.clear()
            quietly("advisory unlock", &unlock/0)
          end
        else
          {:error, :busy}
        end
      end,
      timeout: Keyword.get(opts, :timeout, :timer.hours(1))
    )
  end

  defp wait_for_lock(wait_ms) do
    cond do
      try_lock() ->
        true

      wait_ms <= 0 ->
        false

      true ->
        Process.sleep(min(wait_ms, 1_000))
        wait_for_lock(wait_ms - 1_000)
    end
  end

  @doc """
  Splits `dates` into the days that can be rolled up again from their raw
  events and the ones that can't. Ask before changing their events, under
  `with_lock/2`.

  A day can be when it is complete (before today: today's reports read raw
  events anyway) and its raw events are whole: not past the retention
  horizon, where a pass may have deleted half of it, and — for a day rolled
  up already — still counting at least the page views (people's and bots'
  together), events and exits its rollup holds (fewer means some were pruned
  under a shorter retention since raised). Rolling such a day again would
  replace its totals with what is left. Bots are counted in because a mark
  only moves a page view from one side to the other: a day whose events were
  marked but whose rebuild failed is whole, and can be rebuilt.

  A day the passes haven't rolled up yet (after the watermark, with no
  rollup rows) is in neither list: the pass rolls it up from its events as
  they are by then. Rolling it up early would leave rows that a later
  no-JavaScript verdict on the same day then can't replace (the pass keeps
  a rollup whose raw totals have fallen below it).
  """
  @spec rebuildable_days([Date.t()]) :: {[Date.t()], [Date.t()]}
  def rebuildable_days(dates) when is_list(dates) do
    today = Date.utc_today()

    through =
      case rolled_through() do
        {:ok, %Date{} = date} -> date
        _ -> nil
      end

    dates
    |> Enum.uniq()
    |> Enum.sort(Date)
    |> Enum.filter(
      &(Date.compare(&1, today) == :lt and (rolled_by?(&1, through) or day_has_rows?(&1)))
    )
    |> Enum.split_with(fn date ->
      not pruning?(date) and not raw_missing?(date)
    end)
  end

  # Whether a rolled-up day has lost raw events. `raw_below_rollup?/1` asks
  # the same of people's traffic alone, which a mark or a verdict lowers too.
  defp raw_missing?(date) do
    from = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    to = DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")
    bot_mask = TrafficFlags.for_bots(TrafficFlags.all())

    raw =
      from(e in Event,
        where: e.inserted_at >= ^from and e.inserted_at < ^to,
        where:
          (not e.is_bot and e.traffic_flags == 0) or
            (e.is_bot and fragment("(? & ?) = 0", e.traffic_flags, ^bot_mask))
      )
      |> Dimensions.totals()
      |> repo().all(slow())
      |> Map.new(&{&1.site, &1})

    people =
      from(s in DailyStat,
        where: s.date == ^date,
        select: {s.site, map(s, [:pageviews, :events, :exits])}
      )
      |> repo().all(slow())
      |> Map.new()

    bots =
      from(b in DailyBot,
        where: b.date == ^date and b.reason == "*",
        select: {b.site, %{pageviews: b.pageviews}}
      )
      |> repo().all(slow())
      |> Map.new()

    people
    |> Map.merge(bots, fn _site, stat, bot ->
      %{stat | pageviews: stat.pageviews + bot.pageviews}
    end)
    |> Enum.any?(fn {site, stored} ->
      remaining = Map.get(raw, site, %{})
      Enum.any?(stored, fn {metric, count} -> Map.get(remaining, metric, 0) < count end)
    end)
  end

  defp rolled_by?(_date, nil), do: false
  defp rolled_by?(date, through), do: Date.compare(date, through) != :gt

  @doc """
  Rolls `dates` up again (`rollup_day/1`), whatever their raw totals now
  are: taking traffic out is the point. Only for days `rebuildable_days/1`
  allowed before their events changed, under `with_lock/2`. Returns
  `%{rebuilt: dates, failed: dates}`.
  """
  @spec rebuild_days([Date.t()]) :: %{rebuilt: [Date.t()], failed: [Date.t()]}
  def rebuild_days(dates) when is_list(dates) do
    {rebuilt, failed} = Enum.split_with(dates, &(rollup_day(&1) == :ok))
    %{rebuilt: rebuilt, failed: failed}
  end

  @doc """
  Aggregates one day into `DailyStat` rows, one per site, with its
  breakdowns (`DailyDim`) and bot traffic (`DailyBot`). `bots: false` leaves
  the day's `DailyBot` rows as they are.
  """
  @spec rollup_day(Date.t(), keyword()) :: :ok | :error
  def rollup_day(%Date{} = date, opts \\ []) do
    bots? = Keyword.get(opts, :bots, true)

    from = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    to = DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")

    # Bot traffic (stored only with track_bots on) and the site's own
    # (TrafficFlags) stay out of the rollups, as they stay out of every report
    # unless asked for — a report that asks reads raw events instead.
    day =
      from(e in Event,
        where: e.inserted_at >= ^from and e.inserted_at < ^to,
        where: not e.is_bot and e.traffic_flags == 0
      )

    totals = day |> Dimensions.totals() |> repo().all(slow()) |> Map.new(&{&1.site, &1})

    sites = sites_with_events(from, to)
    emptied = Enum.reject(sites, &Map.has_key?(totals, &1))

    sessions = day_sessions(day)
    now = DateTime.utc_now()

    stats =
      Enum.map(totals, fn {site, counts} ->
        session_facts = Map.get(sessions, site, %{sessions: 0, bounces: 0, seconds: 0})

        counts
        |> Map.take(@stat_fields)
        |> Map.new(fn {key, value} -> {key, to_integer_if_decimal(value)} end)
        |> Map.merge(%{
          date: date,
          site: site,
          sessions: session_facts.sessions,
          bounces: session_facts.bounces,
          total_session_seconds: round(session_facts.seconds)
        })
      end)

    dims =
      Enum.flat_map(Dimensions.names(), fn dimension ->
        day
        |> Dimensions.aggregate(dimension, limit: @max_dim_rows)
        |> repo().all(slow())
        |> Enum.reject(&(is_nil(&1.value) or (&1.hits == 0 and &1.exits == 0)))
        |> Enum.map(&dim_row(&1, date, dimension, now))
      end)

    bots = if bots?, do: day_bots(from, to, date, now), else: :keep

    # One transaction per day: a day is replaced whole or not at all, so a
    # failure can't leave it looking rolled up while its raw rows become
    # eligible for pruning.
    result =
      repo().transaction(
        fn ->
          Enum.each(stats, &upsert_or_rollback/1)

          drop_stats(date, emptied)

          # As with the totals, replace only sites whose raw events remain.
          # A pruned site's breakdowns cannot be reconstructed.
          from(d in DailyDim, where: d.date == ^date and d.site in ^sites) |> repo().delete_all()

          insert_chunked(DailyDim, dims)

          replace_bots(date, sites, bots)
        end,
        slow()
      )

    case result do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("[WebAnalytics] rollup failed for #{date}: #{inspect(reason)}")
        :error
    end
  rescue
    error ->
      Logger.warning("[WebAnalytics] rollup failed for #{date}: #{Exception.message(error)}")
      :error
  end

  # Only sites with raw events can be rebuilt. A site whose hits are all
  # marked (bots or own traffic) has no totals and is dropped; a pruned site
  # keeps both rollups. Hostless hits use "", as in the stored rows.
  defp sites_with_events(from, to) do
    from(e in Event,
      where: e.inserted_at >= ^from and e.inserted_at < ^to,
      distinct: true,
      select: fragment("COALESCE(?, '')", e.site)
    )
    |> repo().all(slow())
  end

  defp drop_stats(_date, []), do: :ok

  defp drop_stats(date, sites) do
    from(s in DailyStat, where: s.date == ^date and s.site in ^sites) |> repo().delete_all()
    :ok
  end

  defp dim_row(row, date, dimension, now) do
    row
    |> Map.update!(:value, &Tracking.truncate_utf8(to_string(&1), 2048))
    |> Map.update!(:detail, &Tracking.truncate_utf8(to_string(&1), 512))
    |> Map.merge(%{
      uuid: UUIDv7.generate(),
      date: date,
      dimension: dimension,
      inserted_at: now
    })
    |> Map.new(fn {key, value} -> {key, to_integer_if_decimal(value)} end)
  end

  # Bot traffic gets rows of its own, per rule and bot name, so how much of
  # it came outlives the raw events too.
  # The `"*"` row per site counts the day's automated visits over every rule
  # at once, so a visit two rules judged is one visit in the totals.
  defp day_bots(from, to, date, now) do
    day =
      from(e in Event,
        where: e.inserted_at >= ^from and e.inserted_at < ^to,
        where:
          fragment("(? & ?) = 0", e.traffic_flags, ^TrafficFlags.for_bots(TrafficFlags.all()))
      )

    (cap_reasons(repo().all(Dimensions.bots(day), slow())) ++
       repo().all(Dimensions.bots_total(day), slow()))
    |> Enum.map(&bot_row(&1, date, now))
  end

  # A host's own reasons (`Bots.reason/1`) are short but not few: a host
  # passing something per-request as `bot:` would write a row per value
  # into a rollup that is never pruned. Past the #{@max_custom_reasons} with the most visits
  # per site and day they count as "other" — summed, so a visit two such
  # reasons judged counts twice there, as it does across rules.
  defp cap_reasons(rows) do
    {fixed, custom} = Enum.split_with(rows, &(&1.reason in @rule_reasons))

    # Ranked by reason, whatever bot names split it into rows.
    folded =
      custom
      |> Enum.group_by(& &1.site)
      |> Enum.flat_map(fn {_site, site_rows} ->
        kept =
          site_rows
          |> Enum.group_by(& &1.reason, &to_integer_if_decimal(&1.visits))
          |> Enum.sort_by(fn {reason, visits} -> {-Enum.sum(visits), reason} end)
          |> Enum.take(@max_custom_reasons)
          |> MapSet.new(&elem(&1, 0))

        Enum.map(site_rows, &if(&1.reason in kept, do: &1, else: %{&1 | reason: "other"}))
      end)

    (fixed ++ folded)
    |> Enum.group_by(&{&1.site, &1.reason, &1.bot_name})
    |> Enum.map(fn {_key, [first | _] = group} ->
      Enum.reduce([:hits, :pageviews, :visits, :visitors], first, fn metric, row ->
        Map.put(
          row,
          metric,
          group |> Enum.map(&to_integer_if_decimal(Map.fetch!(&1, metric))) |> Enum.sum()
        )
      end)
    end)
  end

  defp replace_bots(_date, _sites, :keep), do: :ok

  defp replace_bots(date, sites, rows) do
    from(b in DailyBot, where: b.date == ^date and b.site in ^sites) |> repo().delete_all()
    insert_chunked(DailyBot, rows)
  end

  defp insert_chunked(schema, rows) do
    rows
    |> Enum.chunk_every(1_000)
    |> Enum.each(&repo().insert_all(schema, &1))
  end

  defp bot_row(row, date, now) do
    row
    |> Map.merge(%{uuid: UUIDv7.generate(), date: date, inserted_at: now})
    |> Map.new(fn {key, value} -> {key, to_integer_if_decimal(value)} end)
  end

  # One day's rollup reads the whole day of raw events: a bot-spike day can take
  # minutes, far past the repo's default 15 s, and a day that always times out
  # would stop the watermark there for good. `config :phoenix_kit_web_analytics,
  # rollup_timeout:` (ms, default 10 minutes). It bounds each statement: a day
  # rolled up on its own (`rollup_day/2`) through the per-call `:timeout`, and
  # inside a pass through the session's `statement_timeout`
  # (`with_statement_timeout/1`); the checkout's deadline (`pass_options/0`)
  # bounds the pass as a whole.
  defp slow do
    case Application.get_env(:phoenix_kit_web_analytics, :rollup_timeout, @rollup_timeout) do
      ms when is_integer(ms) and ms > 0 -> [timeout: ms]
      _ -> [timeout: @rollup_timeout]
    end
  end

  defp to_integer_if_decimal(%Decimal{} = value), do: Decimal.to_integer(Decimal.round(value))
  defp to_integer_if_decimal(value), do: value

  # ── session-start backfill ────────────────────────────────────────────────

  @doc """
  Marks the first hit of every session recorded before schema V3, which
  introduced `session_start` — at most #{@max_backfill_batches} batches of
  #{@backfill_batch} sessions per call, walking `session_id` in order from a
  cursor kept in the `#{@backfill_key}` setting (`"done"` once finished).

  Returns the number of hits it marked. Sessions recorded since V3 are
  already marked; meeting one again is harmless (its first hit is the one
  marked).
  """
  @spec backfill_session_starts() :: non_neg_integer()
  def backfill_session_starts do
    case read_setting!(@backfill_key) do
      "done" ->
        0

      cursor ->
        {marked, reached} = backfill_from(cursor, 0, 0)
        # Saved once per pass, not per batch: every setting write is also an
        # activity-log entry. A pass cut short re-walks its batches, harmlessly.
        if reached != cursor, do: save_backfill_cursor(reached)
        marked
    end
  rescue
    error ->
      Logger.warning("[WebAnalytics] session-start backfill failed: #{Exception.message(error)}")
      0
  end

  defp backfill_from(cursor, marked, @max_backfill_batches), do: {marked, cursor}

  defp backfill_from(cursor, marked, batches) do
    # The first hit of the next sessions after the cursor: DISTINCT ON walks
    # the (session_id, inserted_at) index, so each batch costs its own size.
    firsts =
      from(e in Event,
        # An API request starts no visit (Collector.insert_api/5).
        where: e.event_type != "api",
        distinct: e.session_id,
        order_by: [asc: e.session_id, asc: e.inserted_at, asc: e.uuid],
        limit: @backfill_batch,
        select: {e.session_id, e.uuid}
      )
      |> after_session(cursor)
      |> repo().all()

    case firsts do
      [] ->
        {marked, "done"}

      firsts ->
        uuids = Enum.map(firsts, &elem(&1, 1))

        {count, _} =
          from(e in Event, where: e.uuid in ^uuids and not e.session_start)
          |> repo().update_all(set: [session_start: true])

        {last_session, _} = List.last(firsts)
        backfill_from(last_session, marked + count, batches + 1)
    end
  end

  defp after_session(query, nil), do: query
  defp after_session(query, cursor), do: where(query, [e], e.session_id > ^cursor)

  defp save_backfill_cursor(value) do
    Settings.update_setting_with_module(@backfill_key, value, Config.module_key())
  end

  # ── prune ─────────────────────────────────────────────────────────────────

  @doc """
  Deletes raw events past the retention horizon, in batches.

  Returns the number of rows deleted. Days past the rollup watermark are left
  alone — pruning never runs ahead of the aggregation that preserves the trend
  line — and nothing is deleted when the watermark can't be read.
  """
  @spec prune_old_events() :: non_neg_integer()
  def prune_old_events do
    case Config.retention_days() do
      days when is_integer(days) and days > 0 -> prune_before(cutoff(days))
      _ -> 0
    end
  end

  # ── internals ─────────────────────────────────────────────────────────────

  @doc false
  # What the hourly timer runs. Automatic deletion on: the whole pass, also
  # while tracking is off (its rollup too, so pruning doesn't stall at the
  # watermark). Off: while tracking is on, the rollup without any delete;
  # while it is off, nothing. Returns `nil` when nothing ran.
  @spec scheduled_pass() :: %{rolled_up: non_neg_integer(), pruned: non_neg_integer()} | nil
  def scheduled_pass do
    cond do
      Config.auto_prune?() -> run(prune: true)
      Config.enabled?() -> run(prune: false)
      true -> nil
    end
  end

  defp maybe_run do
    result = scheduled_pass()

    if result && (result.rolled_up > 0 or result.pruned > 0) do
      Logger.info(
        "[WebAnalytics] retention: rolled up #{result.rolled_up} day(s), " <>
          "pruned #{result.pruned} event(s)"
      )
    end

    :ok
  rescue
    error ->
      Logger.warning("[WebAnalytics] retention pass failed: #{Exception.message(error)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[WebAnalytics] retention pass exited: #{inspect(reason)}")
      :ok
  end

  defp schedule(delay), do: Process.send_after(self(), :run, delay)

  @lock_key "phoenix_kit_web_analytics:retention"

  defp try_lock do
    %{rows: [[locked?]]} =
      repo().query!("SELECT pg_try_advisory_lock(hashtext($1))", [@lock_key])

    locked?
  end

  defp unlock do
    repo().query!("SELECT pg_advisory_unlock(hashtext($1))", [@lock_key])
  end

  @doc false
  # Runs `fun` with the session's `statement_timeout` set to `rollup_timeout`,
  # so each statement of a pass is bounded by it (inside the pass's checkout
  # the per-call `:timeout` options are not enforced; only the checkout's
  # deadline is). The previous value is read first and put back afterwards,
  # quietly, so a failed restore never masks the pass's own error.
  @spec with_statement_timeout((-> result)) :: result when result: term()
  def with_statement_timeout(fun) do
    previous = set_statement_timeout(Keyword.fetch!(slow(), :timeout))

    try do
      fun.()
    after
      if previous, do: quietly("statement_timeout restore", fn -> put_timeout(previous) end)
    end
  end

  defp set_statement_timeout(ms) do
    %{rows: [[previous]]} = repo().query!("SHOW statement_timeout", [])
    put_timeout("#{ms}ms")
    previous
  rescue
    error ->
      Logger.warning(
        "[WebAnalytics] retention: could not set statement_timeout: #{Exception.message(error)}"
      )

      nil
  end

  defp put_timeout(value) do
    repo().query!("SELECT set_config('statement_timeout', $1, false)", [value])
  end

  @doc false
  # Runs a cleanup step that must not raise or exit: a failure is logged and
  # `:ok` returned, so whatever error is already unwinding keeps its place.
  @spec quietly(String.t(), (-> term())) :: :ok
  def quietly(label, fun) do
    fun.()
    :ok
  rescue
    error ->
      Logger.warning("[WebAnalytics] retention: #{label} failed: #{Exception.message(error)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("[WebAnalytics] retention: #{label} failed: #{inspect({kind, reason})}")
      :ok
  end

  # The first day after the watermark — or, before anything was rolled up,
  # the day of the oldest event (an indexed MIN). nil when there's nothing to
  # do.
  defp first_pending_date(yesterday) do
    with {:ok, watermark} <- rolled_through() do
      first =
        case watermark do
          nil -> oldest_event_date()
          date -> Date.add(date, 1)
        end

      if first && Date.compare(first, yesterday) != :gt, do: {:ok, first}, else: {:ok, nil}
    end
  end

  defp oldest_event_date do
    case Event |> select([e], min(e.inserted_at)) |> repo().one() do
      nil -> nil
      %DateTime{} = at -> DateTime.to_date(at)
      %NaiveDateTime{} = at -> NaiveDateTime.to_date(at)
    end
  end

  # Rolls the days in order, stopping at the first failure (the watermark
  # never skips a day) or once the time budget is spent. Progress is saved
  # as it goes, so a pass cut off part way — its connection killed, its
  # deadline reached — keeps the days it finished instead of rolling them all
  # again next hour, and losing them again where it is cut off at the same
  # day each time. Saved at most every `rollup_checkpoint_ms` (and at the
  # end), not after every day: every core setting write is a permanent
  # `setting.changed` activity entry, and a catch-up over a long backlog
  # would write one per day. A pass that dies between saves rolls those days
  # again — a roll-up is idempotent.
  #
  # The count is of days with traffic whose progress was saved: a failed save
  # stops the roll, and the days since the last save don't count.
  defp roll_forward(dates) do
    started = now_ms()
    acc = %{rolled: 0, saved: 0, unsaved: 0, pending: nil, saved_at: started, started: started}

    result = Enum.reduce_while(dates, acc, &roll_next/2)

    case save(result) do
      {:ok, acc} -> acc.saved
      {:error, acc} -> acc.saved
    end
  end

  defp roll_next(date, acc) do
    if acc.rolled > 0 and over_budget?(acc.started) do
      {:halt, acc}
    else
      test_hook({:day, date})
      acc = %{acc | rolled: acc.rolled + 1}

      case roll_unless_pruning(date) do
        :kept -> checkpoint(%{acc | pending: date})
        :ok -> checkpoint(%{acc | pending: date, unsaved: acc.unsaved + rows(date)})
        _ -> {:halt, acc}
      end
    end
  end

  defp rows(date), do: if(day_has_rows?(date), do: 1, else: 0)

  defp checkpoint(acc) do
    if now_ms() - acc.saved_at >= checkpoint_ms() do
      case save(acc) do
        {:ok, acc} -> {:cont, acc}
        {:error, acc} -> {:halt, acc}
      end
    else
      {:cont, acc}
    end
  end

  # Writes the pending day as the watermark. A write that fails leaves the
  # watermark where it was, so its days don't count; the roll stops there.
  defp save(%{pending: nil} = acc), do: {:ok, acc}

  defp save(acc) do
    case advance_watermark(acc.pending) do
      :ok ->
        {:ok,
         %{acc | saved: acc.saved + acc.unsaved, unsaved: 0, pending: nil, saved_at: now_ms()}}

      _error ->
        {:error, %{acc | unsaved: 0, pending: nil}}
    end
  end

  defp over_budget?(started), do: now_ms() - started >= budget_ms()

  defp now_ms, do: System.monotonic_time(:millisecond)

  # How long the forward roll may keep starting new days (ms; default 10
  # minutes): `config :phoenix_kit_web_analytics, rollup_budget_ms:`. 0 rolls
  # one day a pass. The day under way when it runs out is finished.
  defp budget_ms, do: non_neg_env(:rollup_budget_ms, @rollup_budget_ms)

  # How often the forward roll saves the watermark (ms; default 30 s):
  # `config :phoenix_kit_web_analytics, rollup_checkpoint_ms:`. 0 saves
  # after every day.
  defp checkpoint_ms, do: non_neg_env(:rollup_checkpoint_ms, @rollup_checkpoint_ms)

  defp non_neg_env(key, default) do
    case Application.get_env(:phoenix_kit_web_analytics, key, default) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> default
    end
  end

  # A day already rolled up is kept as it is when its raw events can't be
  # trusted to be whole: past the retention horizon they are being pruned (a
  # pass deletes at most so many rows, so the day can be half gone), and a
  # day whose raw events now count fewer page views, events or exits than its
  # stored totals has lost some (pruned under a shorter retention since
  # raised). Rolling it again from what is left would
  # replace its totals with a fraction of them. This happens when the
  # watermark is reset — a schema step that adds a rollup does, so that the
  # days still in raw events get the new rows.
  #
  # A day past the horizon gets no bot rows either: its bot events may be
  # half gone too, and no stored total says so. Bot history for such a day
  # starts with the rollup that first wrote it (schema V11).
  defp roll_unless_pruning(date) do
    rolled? = day_has_rows?(date)
    pruning? = pruning?(date)

    cond do
      rolled? and pruning? -> :kept
      rolled? and raw_below_rollup?(date) -> :kept
      pruning? -> rollup_day(date, bots: false)
      true -> rollup_day(date)
    end
  end

  @compared [:pageviews, :events, :exits]

  defp raw_below_rollup?(date) do
    from = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    to = DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")

    raw =
      from(e in Event,
        where: e.inserted_at >= ^from and e.inserted_at < ^to,
        where: not e.is_bot and e.traffic_flags == 0
      )
      |> Dimensions.totals()
      |> repo().all(slow())
      |> Map.new(&{&1.site, &1})

    from(s in DailyStat, where: s.date == ^date)
    |> repo().all(slow())
    |> Enum.any?(fn stored ->
      remaining = Map.get(raw, stored.site, %{})
      Enum.any?(@compared, &(Map.get(remaining, &1, 0) < Map.fetch!(stored, &1)))
    end)
  end

  defp pruning?(date) do
    case Config.retention_days() do
      days when is_integer(days) and days > 0 ->
        Date.compare(date, Date.add(Date.utc_today(), -days)) == :lt

      _ ->
        false
    end
  end

  # Re-roll the recent completed days this pass didn't just roll, while
  # they're still settling.
  defp reroll_recent(yesterday, first_new, now) do
    Date.add(yesterday, 1 - @reroll_days)
    |> Date.range(yesterday)
    |> Enum.reject(&(first_new && Date.compare(&1, first_new) != :lt))
    |> Enum.filter(&settling?(&1, now))
    # Every such day, rows or not: a day that was empty when first rolled up
    # can have received a late hit since.
    |> Enum.each(&rollup_day/1)
  end

  defp settling?(date, now) do
    day_end = DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")
    DateTime.diff(now, day_end) < @settle_seconds
  end

  defp day_has_rows?(date) do
    from(s in DailyStat, where: s.date == ^date, select: 1, limit: 1)
    |> repo().one()
    |> Kernel.==(1)
  end

  defp advance_watermark(date) do
    case Settings.update_setting_with_module(
           @watermark_key,
           Date.to_iso8601(date),
           Config.module_key()
         ) do
      {:ok, _} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp day_sessions(day) do
    per_session = SessionStats.per_session(day, by_site: true)

    from(s in subquery(per_session),
      group_by: s.site,
      select: %{
        site: s.site,
        sessions: count(s.session_id),
        bounces: fragment("COUNT(*) FILTER (WHERE ? = 1)", s.hits),
        seconds: sum(s.seconds)
      }
    )
    |> repo().all(slow())
    |> Map.new(fn row ->
      {row.site, %{sessions: row.sessions, bounces: row.bounces, seconds: to_number(row.seconds)}}
    end)
  end

  defp upsert_or_rollback(row) do
    case upsert_daily_stat(row) do
      {:ok, _} -> :ok
      {:error, changeset} -> repo().rollback(changeset)
    end
  end

  # Upsert rather than insert: a day may be re-rolled after a crash, and two
  # nodes running the retention process must not fight over the unique index.
  defp upsert_daily_stat(attrs) do
    %DailyStat{}
    |> DailyStat.changeset(attrs)
    |> repo().insert(
      on_conflict:
        {:replace,
         [
           :pageviews,
           :visitors,
           :sessions,
           :bounces,
           :events,
           :total_session_seconds,
           :exits,
           :engaged_ms_sum,
           :engaged_count,
           :scroll_sum,
           :scroll_count,
           :duration_ms_sum,
           :duration_count,
           :updated_at
         ]},
      conflict_target: [:date, :site]
    )
  end

  defp cutoff(days) do
    Date.utc_today()
    |> Date.add(-days)
    |> DateTime.new!(~T[00:00:00], "Etc/UTC")
  end

  defp prune_before(cutoff) do
    # Never delete a day that hasn't been aggregated — otherwise a misconfigured
    # retention window silently destroys history instead of compacting it. An
    # unreadable watermark means "don't know", which means "don't delete".
    case rolled_through() do
      {:ok, %Date{} = date} ->
        cutoff
        |> min_datetime(DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC"))
        |> delete_batches(0, 0)

      _ ->
        0
    end
  end

  defp min_datetime(a, b), do: if(DateTime.compare(a, b) == :lt, do: a, else: b)

  defp delete_batches(_cutoff, deleted, batches) when batches >= @max_delete_batches, do: deleted

  defp delete_batches(cutoff, deleted, batches) do
    ids =
      from(e in Event,
        where: e.inserted_at < ^cutoff,
        select: e.uuid,
        limit: @delete_batch
      )

    {count, _} =
      from(e in Event, where: e.uuid in subquery(ids))
      |> repo().delete_all()

    if count < @delete_batch do
      deleted + count
    else
      delete_batches(cutoff, deleted + count, batches + 1)
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning(
        "[WebAnalytics] prune stopped after #{deleted} row(s): #{Exception.message(error)}"
      )

      deleted
  end

  defp parse_date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp parse_date(_value), do: nil

  defp to_number(nil), do: 0
  defp to_number(%Decimal{} = decimal), do: Decimal.to_float(decimal)
  defp to_number(value) when is_number(value), do: value

  defp repo, do: PhoenixKit.RepoHelper.repo()

  # The row itself, read so a failure raises: core's get_setting/2 answers
  # nil for an unreadable store too, which here would read as "nothing rolled
  # up yet" (or "backfill not started") and send the pass back to the oldest
  # day.
  defp read_setting!(key) do
    repo().one(from(s in Setting, where: s.key == ^key, select: s.value))
  end
end
