defmodule PhoenixKitWebAnalytics.Reports do
  @moduledoc """
  Read-side aggregation — every number the admin pages show.

  All functions take a **filter map** and answer one question about it. Build
  the filter with `filter/1`:

      filter = PhoenixKitWebAnalytics.Reports.filter(period: "7d")

      PhoenixKitWebAnalytics.Reports.overview(filter)
      PhoenixKitWebAnalytics.Reports.top_paths(filter, limit: 10)

  ## Filter keys

    * `:from` / `:to` — the time window, `from` inclusive, `to` exclusive
    * `:site` — restrict to one host (nil = all)
    * `:path` — restrict to one path (nil = all)
    * `:period` — the label the window came from, carried for the UI

  ## Counting rules

  These are the same rules a hosted analytics product applies, stated
  explicitly because they're what makes two tools disagree:

    * **Page views** count rows with `event_type = "pageview"`. Custom events
      are never page views.
    * **API requests** (`"api"`, from `web_analytics_track_api_paths`) are
      in no visit and in none of the numbers here — only in
      `api_requests/2` and the hit feed.
    * **Visitors** counts distinct `(visitor_id, UTC day)` pairs: daily unique
      visitors, added across the window. One visitor browsing on three days
      counts as three, including with weekly, monthly or never ID rotation.
      The "right now" number instead counts distinct IDs in its short window.
    * **Sessions** counts daily portions of visits, which end after the
      configured inactivity gap (30 minutes by default). A visit spanning
      midnight contributes once to each UTC day, matching the daily rollups.
      Bounce rate and session length are computed from those daily portions;
      the session list and timeline still show the full visit.
    * **Bounce rate** is sessions with exactly one page view, over all sessions.
    * **Average session length** measures last hit minus first hit in a
      session, so single-page sessions contribute zero — the standard
      definition, and the reason it reads low on content sites.

  ## Scale: rollups for finished days

  Every report that adds things up over a period reads the finished days from
  the daily rollups (`DailyStat`, `DailyDim`) and only the rest — today, and
  yesterday until its rollup has run — from raw events
  (through the rollup reader). A 30-day or 12-month window costs
  about what a single day does, whatever the traffic, and breakdowns keep
  working for days whose raw events retention has deleted. The numbers are
  the same either way: visitors count daily uniques in both read paths,
  regardless of the configured visitor ID rotation.

  Today (hourly), a single-page filter and bot traffic are read raw — the
  rollups don't break down by hour, page or bot. Results are cached for
  30 seconds (`PhoenixKitWebAnalytics.ReportCache`), so the raw slice runs at
  most once per interval however many admins are watching.

  ## Engagement

  `"leave"` events — recorded when a visitor leaves a page, with the time it
  was open — answer "how long do people stay" and "where do they leave"
  (`engagement/1`, `exit_pages/2`, `page_engagement/2`). `"interaction"` events
  are what they did there (`top_interactions/2`). `sessions/2` lists visits and
  `session_timeline/1` replays one.

  Bot traffic (stored only when `web_analytics_track_bots` is on) is left out
  of every report unless the filter asks for it with `bots: true`.

  ## The site's own traffic

  Hits carrying a `PhoenixKitWebAnalytics.TrafficFlags` bit — the site's own
  people and their networks — are left out by the filter's `excluded_flags`
  mask: the bits the settings leave out of the statistics (all of them by
  default). `flagged: true` shows them too. The rollups hold only unflagged
  traffic, so a filter that counts any flag in — by a setting or by
  `flagged: true` — reads its whole window from raw events, as `bots: true`
  does: days older than the raw-event retention then have nothing to show.

  ## Failure behaviour

  Every query degrades to an empty result rather than raising — a module that
  is installed but whose migrations haven't run yet, or a momentarily
  unreachable database, renders as "no data yet" instead of a 500 on the admin
  page. The failure is logged.
  """

  import Ecto.Query

  require Logger

  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.ReportCache
  alias PhoenixKitWebAnalytics.RollupReader
  alias PhoenixKitWebAnalytics.Schemas.DailyStat
  alias PhoenixKitWebAnalytics.Schemas.Event
  alias PhoenixKitWebAnalytics.SessionStats

  @type filter :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          site: String.t() | nil,
          path: String.t() | nil,
          period: String.t(),
          bots: boolean(),
          flagged: boolean(),
          excluded_flags: non_neg_integer()
        }

  @default_limit 10
  @slow_min_views 3
  @default_period "7d"
  @empty_sessions %{sessions: 0, bounces: 0, total_seconds: 0}

  @periods [
    {"today", "Today"},
    {"yesterday", "Yesterday"},
    {"7d", "Last 7 days"},
    {"14d", "Last 14 days"},
    {"30d", "Last 30 days"},
    {"90d", "Last 90 days"},
    {"12m", "Last 12 months"},
    {"all", "All time"},
    {"custom", "Custom range"}
  ]

  # A custom range can't start before this: it arrives from a URL anyone can
  # edit, and a range from year 1 would reach into thousands of months.
  @earliest_custom_date ~D[2000-01-01]
  # A custom range longer than this is charted by month, like "12m".
  @max_daily_buckets 92

  @doc "The selectable periods as `{value, label}` pairs, for the UI."
  @spec periods() :: [{String.t(), String.t()}]
  def periods, do: @periods

  @doc "The default period when none was requested."
  @spec default_period() :: String.t()
  def default_period, do: @default_period

  @doc "The human label for a period value."
  @spec period_label(String.t()) :: String.t()
  def period_label(period) do
    Enum.find_value(@periods, period, fn {value, label} -> if value == period, do: label end)
  end

  @doc """
  Builds a filter.

  ## Options

    * `:period` — one of `periods/0`'s values; an unknown value falls back to
      the default rather than raising, since it arrives from a query parameter
    * `:from`, `:to` — the first and last day of the `"custom"` period, each a
      `Date`, a `DateTime`, a `NaiveDateTime` or an ISO 8601 string (a date,
      or a date-time for its date — see `custom_range/3`); ignored for every
      other period
    * `:site`, `:path` — optional restrictions
    * `:bots` — include automated traffic (default `false`)
    * `:flagged` — include the traffic the settings leave out (the site's
      own people and networks, see `PhoenixKitWebAnalytics.TrafficFlags`);
      default `false`
    * `:excluded_flags` — the mask to leave out instead of the settings'
      (ignored with `flagged: true`)
    * `:now` — reference time (tests)
  """
  @spec filter(keyword()) :: filter()
  def filter(opts \\ []) do
    period = normalize_period(Keyword.get(opts, :period))
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    {from, to} = filter_window(period, opts, now)
    flagged? = Keyword.get(opts, :flagged, false) == true

    %{
      from: from,
      to: to,
      site: presence(Keyword.get(opts, :site)),
      path: presence(Keyword.get(opts, :path)),
      period: period,
      bots: Keyword.get(opts, :bots, false) == true,
      flagged: flagged?,
      # Part of the filter, so a cached report is keyed by it too.
      excluded_flags:
        if(flagged?,
          do: 0,
          else: Keyword.get_lazy(opts, :excluded_flags, &Config.excluded_flags/0)
        )
    }
  end

  @doc """
  The `TrafficFlags` mask a filter leaves out — its own, or the settings'
  for a filter map built without one.
  """
  @spec excluded_flags(map()) :: non_neg_integer()
  def excluded_flags(%{excluded_flags: mask}) when is_integer(mask), do: mask
  def excluded_flags(_filter), do: Config.excluded_flags()

  @doc """
  The `{from, to}` window for a period label, `to` exclusive.

      iex> {from, to} = PhoenixKitWebAnalytics.Reports.period_range("today", ~U[2026-03-04 10:00:00Z])
      iex> {DateTime.to_date(from), DateTime.to_date(to)}
      {~D[2026-03-04], ~D[2026-03-05]}
  """
  @spec period_range(String.t(), DateTime.t() | nil) :: {DateTime.t(), DateTime.t()}
  def period_range(period, now \\ nil) do
    now = now || DateTime.utc_now()

    window(period, DateTime.to_date(now))
  end

  @doc """
  The first and last day of a `"custom"` period, both included, from what the
  URL gave — each a `Date`, a `DateTime`, a `NaiveDateTime` or an ISO 8601
  string (a date, or a date-time for its date), or anything else for
  "not given".

  The values come from a URL anyone can edit, so every input gives a range
  rather than an error: a missing or unreadable last day is today, a missing
  or unreadable first day is six days before the last (a week), a reversed
  pair is swapped, and both are kept between 2000-01-01 and today.

      iex> PhoenixKitWebAnalytics.Reports.custom_range("2026-03-01", "2026-03-10", ~D[2026-04-01])
      {~D[2026-03-01], ~D[2026-03-10]}

      iex> PhoenixKitWebAnalytics.Reports.custom_range("2026-03-10", "2026-03-01", ~D[2026-04-01])
      {~D[2026-03-01], ~D[2026-03-10]}

      iex> PhoenixKitWebAnalytics.Reports.custom_range("2026-03-01T23:30:00Z", nil, ~D[2026-04-01])
      {~D[2026-03-01], ~D[2026-04-01]}

      iex> PhoenixKitWebAnalytics.Reports.custom_range(nil, "nonsense", ~D[2026-04-01])
      {~D[2026-03-26], ~D[2026-04-01]}
  """
  @spec custom_range(term(), term(), Date.t() | nil) :: {Date.t(), Date.t()}
  def custom_range(from, to, today \\ nil) do
    today = today || Date.utc_today()
    last = clamp_date(to_date(to) || today, today)
    first = clamp_date(to_date(from) || Date.add(last, -6), today)

    if Date.compare(first, last) == :gt, do: {last, first}, else: {first, last}
  end

  @doc """
  The first and last day a filter's window covers, both included — what the
  date fields of a custom range show.

      iex> filter = PhoenixKitWebAnalytics.Reports.filter(period: "7d", now: ~U[2026-03-10 09:00:00Z])
      iex> PhoenixKitWebAnalytics.Reports.filter_dates(filter)
      {~D[2026-03-04], ~D[2026-03-10]}
  """
  @spec filter_dates(%{:from => DateTime.t(), :to => DateTime.t(), optional(any()) => any()}) ::
          {Date.t(), Date.t()}
  def filter_dates(%{from: from, to: to}) do
    {DateTime.to_date(from), to |> DateTime.add(-1, :second) |> DateTime.to_date()}
  end

  defp filter_window("custom", opts, now) do
    {first, last} =
      custom_range(Keyword.get(opts, :from), Keyword.get(opts, :to), DateTime.to_date(now))

    {start_of_day(first), start_of_day(Date.add(last, 1))}
  end

  defp filter_window(period, _opts, now), do: period_range(period, now)

  defp to_date(%Date{} = date), do: date
  defp to_date(%DateTime{} = datetime), do: DateTime.to_date(datetime)
  defp to_date(%NaiveDateTime{} = datetime), do: NaiveDateTime.to_date(datetime)

  defp to_date(value) when is_binary(value) do
    with {:error, _} <- Date.from_iso8601(value),
         {:error, _} <- DateTime.from_iso8601(value),
         {:error, _} <- NaiveDateTime.from_iso8601(value) do
      nil
    else
      {:ok, %Date{} = date} -> date
      {:ok, %DateTime{} = datetime, _offset} -> DateTime.to_date(datetime)
      {:ok, %NaiveDateTime{} = datetime} -> NaiveDateTime.to_date(datetime)
    end
  end

  defp to_date(_value), do: nil

  defp clamp_date(date, today) do
    cond do
      Date.compare(date, @earliest_custom_date) == :lt -> @earliest_custom_date
      Date.compare(date, today) == :gt -> today
      true -> date
    end
  end

  # Every window except "yesterday" ends at tomorrow's start, so a report always
  # includes what happened today.
  defp window("today", today), do: {start_of_day(today), end_of_today(today)}
  defp window("yesterday", today), do: {start_of_day(Date.add(today, -1)), start_of_day(today)}
  defp window("7d", today), do: trailing_days(today, 6)
  defp window("14d", today), do: trailing_days(today, 13)
  defp window("30d", today), do: trailing_days(today, 29)
  defp window("90d", today), do: trailing_days(today, 89)
  defp window("12m", today), do: trailing_days(today, 364)
  defp window("all", today), do: {~U[1970-01-01 00:00:00Z], end_of_today(today)}
  defp window(_period, today), do: window(@default_period, today)

  defp trailing_days(today, days_back),
    do: {start_of_day(Date.add(today, -days_back)), end_of_today(today)}

  defp end_of_today(today), do: start_of_day(Date.add(today, 1))

  @doc """
  The bucket size a period should be charted at.

  Short windows get hourly points; a year gets monthly ones, so the chart never
  tries to draw 365 bars. Pass the filter rather than its period label where
  there is one: a custom range is charted by its length — by day up to
  #{@max_daily_buckets} days, by month beyond.
  """
  @spec bucket_for(String.t() | filter()) :: :hour | :day | :month
  def bucket_for(%{period: "custom", from: from, to: to}) do
    if DateTime.diff(to, from, :day) > @max_daily_buckets, do: :month, else: :day
  end

  def bucket_for(%{period: period}), do: bucket_for(period)
  def bucket_for(period) when period in ["today", "yesterday"], do: :hour
  def bucket_for(period) when period in ["12m", "all"], do: :month
  def bucket_for(_period), do: :day

  # ── headline numbers ──────────────────────────────────────────────────────

  @doc """
  Headline totals for the window.

  Returns `pageviews`, `visitors`, `sessions`, `events`, `bounce_rate` (percent,
  `nil` with no sessions), `avg_session_seconds` (`nil` with no sessions), and
  `avg_response_ms` (`nil` when nothing recorded a duration).
  """
  @spec overview(filter()) :: map()
  def overview(filter) do
    cached({:overview, filter}, fn ->
      totals = RollupReader.totals(filter, &session_totals_query/1)

      %{
        pageviews: totals.pageviews,
        visitors: totals.visitors,
        events: totals.events,
        avg_response_ms: average(totals.duration_ms_sum, totals.duration_count),
        sessions: totals.sessions,
        bounce_rate: percentage(totals.bounces, totals.sessions),
        avg_session_seconds: average(totals.session_seconds, totals.sessions),
        exits: totals.exits,
        avg_time_ms: average(totals.engaged_ms_sum, totals.engaged_count),
        avg_scroll: average(totals.scroll_sum, totals.scroll_count)
      }
    end)
  end

  @doc """
  What the bot rules took out of the window's reports — so the judgement can
  be checked instead of trusted.

  Returns `%{visits: n, pageviews: n, rules: [...], bots: [...]}`, where
  `visits` counts each automated visit once (per UTC day) even when two
  rules judged it:

    * `rules` — per rule (`"user_agent"`, `"no_js"`, `"webdriver"`,
      `"rate"`, `"prefetch"`, a host's own reason by its name — see
      `Dimensions.bots/1` — or `"other"` for one that isn't short and
      plain), the visits, page views and hits it judged
      automated, most visits first — a visit two rules judged is under
      both, so the rules can add up to more than `visits`;
    * `bots` — per bot name a declared bot gave (`"Googlebot"`), the same
      numbers; behavioural verdicts on a browser's User-Agent have no name
      and are not in this list.

  Counts what is stored: a declared bot's hits are stored only with
  `web_analytics_track_bots` on (`track_bots?: false` in the result says
  they were dropped unseen), while the behavioural rules always keep the
  visit's first hits. Reads finished days from the `DailyBot` rollup (see
  `RollupReader.bots/1`), so the numbers outlive the raw events.
  """
  @spec automated(filter()) :: map()
  def automated(filter) do
    cached({:automated, filter}, fn ->
      {totals, rows} = filter |> RollupReader.bots() |> Enum.split_with(&(&1.reason == "*"))

      %{
        visits: totals |> Enum.map(& &1.visits) |> Enum.sum(),
        pageviews: totals |> Enum.map(& &1.pageviews) |> Enum.sum(),
        rules: sum_by(rows, & &1.reason, :reason),
        bots: rows |> Enum.reject(&(&1.bot_name == "")) |> sum_by(& &1.bot_name, :bot_name),
        track_bots?: Config.collection_config().track_bots?
      }
    end)
  end

  defp sum_by(rows, key_fun, key) do
    rows
    |> Enum.group_by(key_fun)
    |> Enum.map(fn {value, group} ->
      Map.merge(
        %{key => value},
        Map.new([:hits, :pageviews, :visits, :visitors], fn metric ->
          {metric, group |> Enum.map(&Map.fetch!(&1, metric)) |> Enum.sum()}
        end)
      )
    end)
    |> Enum.sort_by(&{-&1.visits, -&1.hits, &1[key]})
  end

  @doc """
  Totals for the window immediately before this one, for period-over-period
  comparison. `nil` for the `"all"` period, which has no "before".
  """
  @spec previous_overview(filter()) :: map() | nil
  def previous_overview(%{period: "all"}), do: nil

  def previous_overview(%{from: from, to: to} = filter) do
    span = DateTime.diff(to, from, :second)

    overview(%{filter | from: DateTime.add(from, -span, :second), to: from})
  end

  @doc """
  Distinct visitors seen in the last `minutes` — the "right now" number.
  `excluded_flags` defaults to the settings' mask.
  """
  @spec active_visitors(pos_integer(), String.t() | nil, non_neg_integer() | nil) ::
          non_neg_integer()
  def active_visitors(minutes \\ 5, site \\ nil, excluded_flags \\ nil) do
    now = DateTime.utc_now()

    %{
      from: DateTime.add(now, -minutes * 60, :second),
      to: DateTime.add(now, 60, :second),
      site: site,
      path: nil,
      period: "custom",
      bots: false,
      excluded_flags: excluded_flags || Config.excluded_flags()
    }
    |> base_query()
    # A leave comes after the visitor has gone; an API request is no visit.
    |> where([e], e.event_type not in ["leave", "api"])
    |> select([e], count(e.visitor_id, :distinct))
    |> one(0)
  end

  # ── trend ─────────────────────────────────────────────────────────────────

  @doc """
  Page views and visitors per time bucket, oldest first.

  Empty buckets are filled in with zeros, so a chart doesn't have to reason
  about gaps. Each entry is `%{bucket: DateTime.t(), pageviews: n, visitors: n}`.
  """
  @spec timeseries(filter(), :hour | :day | :month) :: [map()]
  def timeseries(filter, bucket \\ :day) do
    cached({:timeseries, filter, bucket}, fn -> build_timeseries(filter, bucket) end)
  end

  defp build_timeseries(filter, bucket) do
    # Hours are only ever read raw; days and months take the rolled-up days
    # from rollups and only the rest from raw events.
    {rolled, raw_filter} =
      case bucket do
        :hour -> {%{}, filter}
        _ -> RollupReader.rolled_buckets(filter, bucket)
      end

    raw =
      case raw_filter do
        nil ->
          %{}

        raw_filter ->
          raw_filter
          |> pageview_query()
          |> bucketed(bucket)
          |> all([])
          |> Map.new(fn row -> {normalize_bucket(row.bucket), row} end)
      end

    filter
    |> bucket_starts(bucket, rolled, raw)
    |> Enum.map(fn start ->
      from_rollup = Map.get(rolled, DateTime.to_date(start), %{pageviews: 0, visitors: 0})
      from_raw = Map.get(raw, start, %{pageviews: 0, visitors: 0})

      %{
        bucket: start,
        pageviews: from_rollup.pageviews + from_raw.pageviews,
        visitors: from_rollup.visitors + from_raw.visitors
      }
    end)
  end

  @doc """
  Daily page views and visitors, rolled-up days included — each entry
  `%{date: Date.t(), pageviews: n, visitors: n, source: :events | :rollup}`,
  where `source` says which a day was read from.
  """
  @spec daily_timeseries(filter()) :: [map()]
  def daily_timeseries(filter) do
    watermark = RollupReader.watermark()

    filter
    |> timeseries(:day)
    |> Enum.map(fn row ->
      date = DateTime.to_date(row.bucket)
      rolled? = watermark && Date.compare(date, watermark) != :gt

      %{
        date: date,
        pageviews: row.pageviews,
        visitors: row.visitors,
        source: if(rolled?, do: :rollup, else: :events)
      }
    end)
  end

  # ── breakdowns ────────────────────────────────────────────────────────────

  @doc """
  Most viewed paths. `:offset` pages through them (with `:limit`).
  """
  @spec top_paths(filter(), keyword()) :: [map()]
  def top_paths(filter, opts \\ []), do: ranked(filter, "page", opts)

  @doc """
  Slowest paths by average server response time.

  This comes free with page-view tracking — the plug already measured the
  response — and is often the most actionable table here: a page that is both
  popular and slow shows up in one query. Paths with fewer than three views are
  excluded, since one cold request would otherwise top the list.
  """
  @spec slow_min_views() :: pos_integer()
  def slow_min_views, do: @slow_min_views

  @spec slowest_paths(filter(), keyword()) :: [map()]
  def slowest_paths(filter, opts \\ []) do
    cached({:slowest_paths, filter, opts}, fn ->
      filter
      |> RollupReader.dimension("page")
      |> having([r], sum(r.hits) >= ^@slow_min_views and sum(r.duration_count) > 0)
      |> order_by([r],
        desc: fragment("SUM(?)::float / SUM(?)", r.duration_ms_sum, r.duration_count)
      )
      |> limit(^row_limit(opts))
      |> all([])
      |> Enum.map(fn row ->
        row = RollupReader.numbers(row)

        %{
          label: row.value,
          pageviews: row.hits,
          avg_ms: average(row.duration_ms_sum, row.duration_count),
          max_ms: row.duration_max
        }
      end)
    end)
  end

  @doc "Top referring sources, excluding internal navigation and direct traffic."
  @spec top_referrers(filter(), keyword()) :: [map()]
  def top_referrers(filter, opts \\ []), do: ranked(filter, "referrer", opts)

  @doc "Traffic grouped by channel — direct, organic, social, referral, email, paid."
  @spec channels(filter(), keyword()) :: [map()]
  def channels(filter, opts \\ []), do: ranked(filter, "channel", opts)

  @doc "Top UTM campaigns."
  @spec top_campaigns(filter(), keyword()) :: [map()]
  def top_campaigns(filter, opts \\ []), do: ranked(filter, "campaign", opts)

  @doc "Top UTM sources."
  @spec top_utm_sources(filter(), keyword()) :: [map()]
  def top_utm_sources(filter, opts \\ []), do: ranked(filter, "utm_source", opts)

  @doc "Browser breakdown."
  @spec browsers(filter(), keyword()) :: [map()]
  def browsers(filter, opts \\ []), do: ranked(filter, "browser", opts)

  @doc "Operating system breakdown."
  @spec operating_systems(filter(), keyword()) :: [map()]
  def operating_systems(filter, opts \\ []), do: ranked(filter, "os", opts)

  @doc "Device class breakdown (desktop / mobile / tablet)."
  @spec devices(filter(), keyword()) :: [map()]
  def devices(filter, opts \\ []), do: ranked(filter, "device", opts)

  @doc """
  Country breakdown.

  Empty unless a geo resolver is configured or the host sits behind a CDN that
  sets a country header — see `PhoenixKitWebAnalytics.Geo`.
  """
  @spec countries(filter(), keyword()) :: [map()]
  def countries(filter, opts \\ []), do: ranked(filter, "country", opts)

  @doc "Browser language breakdown."
  @spec languages(filter(), keyword()) :: [map()]
  def languages(filter, opts \\ []), do: ranked(filter, "language", opts)

  @doc "Hosts that received traffic, for the site selector."
  @spec sites(filter()) :: [String.t()]
  def sites(filter), do: cached({:sites, filter}, fn -> RollupReader.sites(filter) end)

  # ── engagement ────────────────────────────────────────────────────────────

  @doc """
  How long visitors stay: `exits` (pages left), `avg_time_ms` (average time
  on a page, from leave events), and `avg_scroll` (average scroll depth, 0–100,
  `nil` without the client script).
  """
  @spec engagement(filter()) :: %{
          exits: non_neg_integer(),
          avg_time_ms: float() | nil,
          avg_scroll: float() | nil
        }
  def engagement(filter),
    do: filter |> overview() |> Map.take([:exits, :avg_time_ms, :avg_scroll])

  @doc "The pages visitors left the site from, ranked (`pageviews` holds the exit count)."
  @spec exit_pages(filter(), keyword()) :: [map()]
  def exit_pages(filter, opts \\ []) do
    cached({:exit_pages, filter, opts}, fn ->
      filter
      |> RollupReader.dimension("page")
      |> having([r], sum(r.exits) > 0)
      |> order_by([r], desc: sum(r.exits), asc: r.value)
      |> limit(^row_limit(opts))
      |> all([])
      |> Enum.map(fn row ->
        row = RollupReader.numbers(row)
        %{label: row.value, pageviews: row.exits, visitors: row.exit_visitors}
      end)
    end)
  end

  @doc """
  Per-path engagement for the given paths: `%{path => %{exits, avg_time_ms,
  avg_scroll}}`. Paths with no leave recorded are absent.
  """
  @spec page_engagement(filter(), [String.t()]) :: %{String.t() => map()}
  def page_engagement(_filter, []), do: %{}

  def page_engagement(filter, paths) when is_list(paths) do
    cached({:page_engagement, filter, paths}, fn ->
      filter
      |> RollupReader.dimension("page", values: paths)
      |> having([r], sum(r.exits) > 0)
      |> all([])
      |> Map.new(fn row ->
        row = RollupReader.numbers(row)

        {row.value,
         %{
           exits: row.exits,
           avg_time_ms: average(row.engaged_ms_sum, row.engaged_count),
           avg_scroll: average(row.scroll_sum, row.scroll_count)
         }}
      end)
    end)
  end

  @doc """
  What visitors did, ranked: LiveView events by name, and the client script's
  clicks by kind and target (`"outbound · github.com/acme"`). Each row is
  `%{label, name, target, pageviews: count, visitors}`.
  """
  @spec top_interactions(filter(), keyword()) :: [map()]
  def top_interactions(filter, opts \\ []) do
    cached({:top_interactions, filter, opts}, fn ->
      filter
      |> RollupReader.dimension("interaction")
      |> order_by([r], desc: sum(r.hits), asc: r.value, asc: r.detail)
      |> limit(^row_limit(opts))
      |> all([])
      |> Enum.map(fn row ->
        row = RollupReader.numbers(row)
        target = if row.detail in [nil, ""], do: nil, else: row.detail

        %{
          name: row.value,
          target: target,
          pageviews: row.hits,
          visitors: row.visitors,
          label: Enum.join(Enum.reject([row.value, target], &is_nil/1), " · ")
        }
      end)
    end)
  end

  # ── sessions ──────────────────────────────────────────────────────────────

  @doc """
  Visits in the window, newest first — one row per visit that has at least
  one page view:

      %{session_id, started_at, ended_at, seconds, pageviews, interactions,
        entry_path, exit_path, source, medium, browser, os, device_type,
        country_code, user_uuid}

  `source`/`medium` are the first page view's. `seconds` spans every event
  type, so a visit that ended with a leave counts the time on its last page.

  Built to stay cheap on a busy site: it pages through visit *starts* (the
  indexed `session_start` rows) and only then sums up the visits on the page,
  instead of grouping every event in the window. With a path filter it lists
  visits that landed on that page.

  ## Options

    * `:limit` — default 50
    * `:before` — a `DateTime`; only visits that started before it (paging)
    * `:user_uuid` — only visits in which that signed-in user was active
  """
  @spec sessions(filter(), keyword()) :: [map()]
  def sessions(filter, opts \\ []), do: filter |> sessions_page(opts) |> elem(0)

  @doc """
  `sessions/2`, plus the cursor for the next page: `{rows, next_before}`,
  where `next_before` is `nil` on the last page.
  """
  @spec sessions_page(filter(), keyword()) :: {[map()], DateTime.t() | nil}
  def sessions_page(filter, opts \\ []) do
    limit = row_limit(opts, 50)

    starts =
      filter
      |> base_query()
      |> where([e], e.session_start == true)
      |> sessions_for_user(Keyword.get(opts, :user_uuid), filter)
      |> started_before(Keyword.get(opts, :before))
      |> order_by([e], desc: e.inserted_at)
      |> limit(^(limit + 1))
      |> select([e], {e.session_id, e.inserted_at})
      |> all([])

    {page, rest} = Enum.split(starts, limit)
    rows = page |> Enum.map(&elem(&1, 0)) |> summarize_sessions(filter)
    next = if rest == [], do: nil, else: page |> List.last() |> elem(1) |> to_utc()

    {Enum.sort_by(rows, & &1.started_at, {:desc, DateTime}), next}
  end

  @doc """
  Visits with any activity in the last `minutes`, most recently active first
  — `{rows, next_before}` like `sessions_page/2`.

  Reads the newest events through the time index and keeps the first `limit`
  distinct visits, so it costs the same with ten people online or ten
  thousand.

  ## Options

    * `:limit` — default 50
    * `:before` — a `DateTime`; only visits whose latest hit is older (paging)
    * `:bots` — include automated visits (default `false`)
    * `:excluded_flags` — the `TrafficFlags` mask to leave out (default: the
      settings')
  """
  @spec recent_sessions(pos_integer(), keyword()) :: {[map()], DateTime.t() | nil}
  def recent_sessions(minutes, opts \\ []) do
    limit = row_limit(opts, 50)
    now = DateTime.utc_now()
    from = DateTime.add(now, -minutes * 60, :second)

    filter = %{
      bots: Keyword.get(opts, :bots, false) == true,
      excluded_flags: Keyword.get_lazy(opts, :excluded_flags, &Config.excluded_flags/0)
    }

    # Enough hits to find `limit + 1` distinct visits in most mixes; when a
    # few busy visits use them all up, the page ends at the oldest hit read
    # and the rest are a page further on.
    hit_limit = (limit + 1) * 20

    hits =
      from(e in Event,
        as: :event,
        where: e.inserted_at >= ^from and e.event_type != "api",
        order_by: [desc: e.inserted_at],
        limit: ^hit_limit,
        select: {e.session_id, e.inserted_at}
      )
      |> filter_bots(filter.bots)
      |> filter_flags(filter.excluded_flags)
      |> active_before(Keyword.get(opts, :before))
      |> all([])

    latest = hits |> Enum.uniq_by(&elem(&1, 0)) |> Enum.take(limit + 1)
    {page, rest} = Enum.split(latest, limit)

    next =
      cond do
        rest != [] -> page |> List.last() |> elem(1) |> to_utc()
        length(hits) == hit_limit -> hits |> List.last() |> elem(1) |> to_utc()
        true -> nil
      end

    last_seen = Map.new(page)

    rows =
      page
      |> Enum.map(&elem(&1, 0))
      |> summarize_sessions(filter)
      |> Enum.map(&Map.put(&1, :last_seen, to_utc(last_seen[&1.session_id])))
      |> Enum.sort_by(& &1.last_seen, {:desc, DateTime})

    {rows, next}
  end

  # One row per visit for the given ids, over ALL their events (a visit that
  # began before the window is still shown whole).
  defp summarize_sessions([], _filter), do: []

  defp summarize_sessions(ids, filter) do
    from(e in Event, where: e.session_id in ^ids)
    |> filter_bots(Map.get(filter, :bots, false))
    |> filter_flags(excluded_flags(filter))
    |> group_by([e], e.session_id)
    |> having([e], fragment("COUNT(*) FILTER (WHERE ? = 'pageview')", e.event_type) > 0)
    |> select([e], %{
      session_id: e.session_id,
      started_at: min(e.inserted_at),
      ended_at: max(e.inserted_at),
      pageviews: fragment("COUNT(*) FILTER (WHERE ? = 'pageview')", e.event_type),
      interactions:
        fragment("COUNT(*) FILTER (WHERE ? IN ('interaction', 'event'))", e.event_type),
      entry_path:
        fragment(
          "(ARRAY_AGG(? ORDER BY ?) FILTER (WHERE ? = 'pageview'))[1]",
          e.path,
          e.inserted_at,
          e.event_type
        ),
      exit_path:
        fragment(
          "(ARRAY_AGG(? ORDER BY ? DESC) FILTER (WHERE ? = 'pageview'))[1]",
          e.path,
          e.inserted_at,
          e.event_type
        ),
      source:
        fragment(
          "(ARRAY_AGG(? ORDER BY ?) FILTER (WHERE ? = 'pageview'))[1]",
          e.referrer_source,
          e.inserted_at,
          e.event_type
        ),
      medium:
        fragment(
          "(ARRAY_AGG(? ORDER BY ?) FILTER (WHERE ? = 'pageview'))[1]",
          e.referrer_medium,
          e.inserted_at,
          e.event_type
        ),
      browser: max(e.browser),
      os: max(e.os),
      device_type: max(e.device_type),
      country_code: max(e.country_code),
      user_uuid:
        type(
          fragment("(ARRAY_AGG(?) FILTER (WHERE ? IS NOT NULL))[1]", e.user_uuid, e.user_uuid),
          Ecto.UUID
        )
    })
    |> all([])
    |> Enum.map(fn row ->
      Map.put(row, :seconds, max(DateTime.diff(to_utc(row.ended_at), to_utc(row.started_at)), 0))
    end)
  end

  @doc """
  The events of one session, oldest first — the visit replayed. `:limit`
  caps how many (default 1000; the visit page asks for 500 at a time); `[]`
  for an id that isn't a UUID.
  """
  @spec session_timeline(String.t(), keyword()) :: [Event.t()]
  def session_timeline(session_id, opts \\ []) do
    case Ecto.UUID.cast(session_id) do
      {:ok, uuid} ->
        from(e in Event,
          where: e.session_id == ^uuid,
          order_by: [asc: e.inserted_at],
          limit: ^row_limit(opts, 1000, 5_001)
        )
        |> all([])

      :error ->
        []
    end
  end

  @doc """
  One visit's totals over all its events, however long the visit —
  `%{started, seconds, pageviews, actions, max_scroll, bot?, bot_reason,
  traffic_flags}`, or `nil`. `bot_reason` says why a visit counts as a bot's when its
  behaviour gave it away (see `PhoenixKitWebAnalytics.BotSignals`).
  """
  @spec session_summary(String.t()) :: map() | nil
  def session_summary(session_id) do
    # Cached: the visit page asks twice per load (dead render, then
    # connected), and a long visit is a big aggregate.
    cached({:session_summary, session_id}, fn -> compute_session_summary(session_id) end)
  end

  defp compute_session_summary(session_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(session_id),
         %{started: %{}} = row <-
           from(e in Event,
             where: e.session_id == ^uuid,
             select: %{
               started: min(e.inserted_at),
               ended: max(e.inserted_at),
               pageviews: fragment("COUNT(*) FILTER (WHERE ? = 'pageview')", e.event_type),
               actions:
                 fragment("COUNT(*) FILTER (WHERE ? IN ('interaction', 'event'))", e.event_type),
               max_scroll: max(e.scroll_depth),
               bot?: fragment("bool_or(?)", e.is_bot),
               bot_reason: fragment("max(?->>'bot')", e.metadata),
               traffic_flags: fragment("bit_or(?)", e.traffic_flags)
             }
           )
           |> one(nil) do
      started = to_utc(row.started)

      row
      |> Map.put(:started, started)
      |> Map.put(:seconds, max(DateTime.diff(to_utc(row.ended), started), 0))
    else
      _ -> nil
    end
  end

  # ── custom events ─────────────────────────────────────────────────────────

  @doc "Custom events, ranked by occurrence."
  @spec top_events(filter(), keyword()) :: [map()]
  def top_events(filter, opts \\ []), do: ranked(filter, "event", opts)

  @doc """
  The most recent hits, newest first — the live feed.

  Returns whole `PhoenixKitWebAnalytics.Schemas.Event` structs. Every column is
  already non-identifying, so there is nothing to redact for display.

  ## Options

    * `:limit` — default 50
    * `:event_type` — `"pageview"`, `"event"`, `"interaction"`, `"leave"` or
      `"api"` to show one kind only
  """
  @spec recent_hits(filter(), keyword()) :: [Event.t()]
  def recent_hits(filter, opts \\ []) do
    query =
      filter
      |> base_query()
      |> order_by([e], desc: e.inserted_at)
      |> limit(^row_limit(opts, 50))

    case Keyword.get(opts, :event_type) do
      type when type in ["pageview", "event", "interaction", "leave", "api"] ->
        where(query, [e], e.event_type == ^type)

      _ ->
        query
    end
    |> all([])
  end

  @doc """
  The requests to `web_analytics_track_api_paths` in the period —
  `%{requests: n, visitors: n, statuses: [%{label: "2xx", pageviews: n,
  visitors: n}, …], paths: [%{label: "GET /api/search", pageviews: n,
  visitors: n}, …]}` (`pageviews` is the request count, so the rows fit
  `breakdown_card`). Read from raw events only: API requests are never
  rolled up, so a period older than the retention reads as none. Visitors
  are daily unique visitors, as everywhere else.

  `:limit` caps the path rows (default 10).
  """
  @spec api_requests(filter(), keyword()) :: map()
  def api_requests(filter, opts \\ []) do
    cached({:api_requests, filter, opts}, fn ->
      query = filter |> base_query() |> where([e], e.event_type == "api")

      totals =
        query
        |> select([e], %{
          requests: count(e.uuid),
          visitors: fragment("COUNT(DISTINCT (?, ?::date))", e.visitor_id, e.inserted_at)
        })
        |> one(%{requests: 0, visitors: 0})

      statuses =
        query
        |> group_by([e], fragment("(? / 100)", e.status))
        |> order_by([e], fragment("(? / 100)", e.status))
        |> select([e], %{
          class: fragment("(? / 100)", e.status),
          pageviews: count(e.uuid),
          visitors: fragment("COUNT(DISTINCT (?, ?::date))", e.visitor_id, e.inserted_at)
        })
        |> all([])
        |> Enum.map(fn row -> Map.put(row, :label, status_label(row.class)) end)

      paths =
        query
        |> group_by([e], [e.event_name, e.path])
        |> order_by([e], desc: count(e.uuid), asc: e.path)
        |> limit(^row_limit(opts, 10))
        |> select([e], %{
          method: e.event_name,
          path: e.path,
          pageviews: count(e.uuid),
          visitors: fragment("COUNT(DISTINCT (?, ?::date))", e.visitor_id, e.inserted_at)
        })
        |> all([])
        |> Enum.map(fn row ->
          Map.put(row, :label, String.trim("#{row.method} #{row.path}"))
        end)

      Map.merge(totals, %{statuses: statuses, paths: paths})
    end)
  end

  defp status_label(class) when is_integer(class), do: "#{class}xx"
  defp status_label(_class), do: "—"

  @doc """
  Stored rows and the oldest retained timestamp — shown on the settings page
  so an operator can see what retention is actually doing.

  The event count is exact below 100,000 rows and Postgres's planner estimate
  above that (`events_estimated?: true`): an exact `count(*)` over a large
  append-only table is a full scan, and this runs on every settings and
  Modules page load.
  """
  @spec storage_stats() :: %{
          events: non_neg_integer(),
          events_estimated?: boolean(),
          rollup_days: non_neg_integer(),
          oldest: DateTime.t() | nil
        }
  def storage_stats do
    {events, estimated?} = event_count_estimate()

    %{
      events: events,
      events_estimated?: estimated?,
      rollup_days: DailyStat |> select([s], count(s.uuid)) |> one(0),
      oldest: Event |> select([e], min(e.inserted_at)) |> one(nil)
    }
  end

  @exact_count_limit 100_000

  defp event_count_estimate do
    capped =
      from(e in subquery(from(e in Event, select: e.uuid, limit: @exact_count_limit + 1)),
        select: count()
      )
      |> one(0)

    if capped <= @exact_count_limit do
      {capped, false}
    else
      {planner_estimate() || capped, true}
    end
  end

  defp planner_estimate do
    table =
      case Event.__schema__(:prefix) do
        nil -> "phoenix_kit_web_analytics_events"
        prefix -> "#{prefix}.phoenix_kit_web_analytics_events"
      end

    case repo().query(
           "SELECT reltuples::bigint FROM pg_class WHERE oid = to_regclass($1)",
           [table],
           log: false
         ) do
      {:ok, %{rows: [[count]]}} when is_integer(count) and count > 0 -> count
      _ -> nil
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.debug("[WebAnalytics] row estimate failed: #{Exception.message(error)}")
      nil
  end

  # ── rollup-backed helpers ─────────────────────────────────────────────────

  # A ranked "label + counts" list for one dimension, rollups and raw
  # combined, ordered and paged in the database.
  defp ranked(filter, dimension, opts) do
    cached({:ranked, dimension, filter, opts}, fn ->
      default_label = Keyword.get(opts, :default_label)

      filter
      |> RollupReader.dimension(dimension)
      |> order_by([r], desc: sum(r.hits), asc: r.value)
      |> limit(^row_limit(opts))
      |> offset(^Keyword.get(opts, :offset, 0))
      |> all([])
      |> Enum.map(fn row ->
        row = RollupReader.numbers(row)
        %{label: row.value || default_label, pageviews: row.hits, visitors: row.visitors}
      end)
    end)
  end

  defp cached(key, fun), do: ReportCache.fetch({__MODULE__, key}, fun)

  # Session totals over an already-restricted raw query (the remainder the
  # rollups don't cover).
  defp session_totals_query(query) do
    per_session = SessionStats.per_session(query)

    from(s in subquery(per_session),
      select: %{
        sessions: count(s.session_id),
        bounces: fragment("COUNT(*) FILTER (WHERE ? = 1)", s.hits),
        total_seconds: sum(s.seconds)
      }
    )
    |> one(@empty_sessions)
    |> Map.update!(:total_seconds, &to_float/1)
  end

  # ── query building ────────────────────────────────────────────────────────

  defp base_query(filter) do
    Event
    |> where([e], e.inserted_at >= ^filter.from and e.inserted_at < ^filter.to)
    |> filter_site(filter.site)
    |> filter_path(filter[:path])
    |> filter_bots(Map.get(filter, :bots, false))
    |> filter_flags(excluded_flags(filter))
  end

  defp filter_bots(query, true), do: query
  defp filter_bots(query, _bots), do: where(query, [e], e.is_bot == false)

  defp filter_flags(query, 0), do: query

  defp filter_flags(query, mask),
    do: where(query, [e], fragment("(? & ?) = 0", e.traffic_flags, ^mask))

  defp sessions_for_user(query, nil, _filter), do: query

  defp sessions_for_user(query, user_uuid, filter) do
    case Ecto.UUID.cast(user_uuid) do
      {:ok, uuid} ->
        # Only visits that start in the period are listed, so the user's hits
        # in them are never older than the period's start: a busy account
        # costs its recent activity, not its whole history.
        user_sessions =
          from(u in Event,
            where: u.user_uuid == ^uuid and u.inserted_at >= ^filter.from,
            select: u.session_id
          )

        where(query, [e], e.session_id in subquery(user_sessions))

      :error ->
        where(query, [e], false)
    end
  end

  defp started_before(query, %DateTime{} = before),
    do: where(query, [e], e.inserted_at < ^before)

  defp started_before(query, _before), do: query

  # A visit whose latest hit is older than the cursor: one with a hit since
  # was on an earlier page and is not shown again.
  defp active_before(query, %DateTime{} = before) do
    newer =
      from(n in Event,
        where: n.session_id == parent_as(:event).session_id and n.inserted_at >= ^before,
        select: 1
      )

    where(query, [e], e.inserted_at < ^before and not exists(newer))
  end

  defp active_before(query, _before), do: query

  defp to_utc(%DateTime{} = at), do: at
  defp to_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp pageview_query(filter) do
    filter |> base_query() |> where([e], e.event_type == "pageview")
  end

  defp filter_site(query, nil), do: query
  defp filter_site(query, site), do: where(query, [e], e.site == ^site)

  defp filter_path(query, nil), do: query
  defp filter_path(query, path), do: where(query, [e], e.path == ^path)

  # `date_trunc`'s unit must be a literal — never interpolate one — so each
  # supported bucket gets its own clause.
  defp bucketed(query, :hour) do
    query
    |> group_by([e], fragment("date_trunc('hour', ?)", e.inserted_at))
    |> select([e], %{
      bucket: fragment("date_trunc('hour', ?)", e.inserted_at),
      pageviews: count(e.uuid),
      visitors: fragment("COUNT(DISTINCT (?, ?::date))", e.visitor_id, e.inserted_at)
    })
  end

  defp bucketed(query, :day) do
    query
    |> group_by([e], fragment("date_trunc('day', ?)", e.inserted_at))
    |> select([e], %{
      bucket: fragment("date_trunc('day', ?)", e.inserted_at),
      pageviews: count(e.uuid),
      visitors: fragment("COUNT(DISTINCT (?, ?::date))", e.visitor_id, e.inserted_at)
    })
  end

  defp bucketed(query, :month) do
    query
    |> group_by([e], fragment("date_trunc('month', ?)", e.inserted_at))
    |> select([e], %{
      bucket: fragment("date_trunc('month', ?)", e.inserted_at),
      pageviews: count(e.uuid),
      visitors: fragment("COUNT(DISTINCT (?, ?::date))", e.visitor_id, e.inserted_at)
    })
  end

  # The bucket starts a chart should show, whether or not they hold data.
  # Future buckets inside today are dropped — an empty bar for 11pm reads as
  # "no traffic" rather than "hasn't happened yet".
  defp bucket_starts(filter, :hour, _rolled, _raw) do
    now = DateTime.utc_now()

    filter.from
    |> Stream.iterate(&DateTime.add(&1, 3600, :second))
    |> Enum.take_while(&(DateTime.compare(&1, filter.to) == :lt))
    |> Enum.map(&(&1 |> Map.merge(%{minute: 0, second: 0}) |> DateTime.truncate(:second)))
    |> Enum.take_while(&(DateTime.compare(&1, now) != :gt))
  end

  defp bucket_starts(filter, :day, _rolled, _raw) do
    from_date = DateTime.to_date(filter.from)
    to_date = filter.to |> DateTime.add(-1, :second) |> DateTime.to_date()

    if Date.compare(from_date, to_date) == :gt do
      []
    else
      from_date |> Date.range(to_date) |> Enum.map(&start_of_day/1)
    end
  end

  defp bucket_starts(filter, :month, rolled, raw) do
    from_month = filter |> first_month(rolled, raw) |> Date.beginning_of_month()
    to_month = filter.to |> DateTime.add(-1, :second) |> DateTime.to_date()

    from_month
    |> Stream.iterate(&(&1 |> Date.add(32) |> Date.beginning_of_month()))
    |> Enum.take_while(&(Date.compare(&1, to_month) != :gt))
    |> Enum.map(&start_of_day/1)
  end

  # Both maps already contain only the buckets that match the report filter.
  defp first_month(%{period: period} = filter, rolled, raw) when period in ["all", "custom"] do
    rolled_months = for {month, %{pageviews: views}} <- rolled, views > 0, do: month
    months = rolled_months ++ Enum.map(Map.keys(raw), &DateTime.to_date/1)
    Enum.min(months, Date, fn -> elem(filter_dates(filter), 1) end)
  end

  defp first_month(filter, _rolled, _raw), do: DateTime.to_date(filter.from)

  # `date_trunc` returns a timestamptz, which Postgrex decodes to a DateTime
  # (microsecond precision); bucket keys are compared at second precision.
  defp normalize_bucket(%DateTime{} = bucket), do: DateTime.truncate(bucket, :second)

  defp normalize_bucket(%NaiveDateTime{} = bucket) do
    bucket |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second)
  end

  # ── plumbing ──────────────────────────────────────────────────────────────

  defp all(query, fallback) do
    repo().all(query)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("[WebAnalytics] report query failed: #{Exception.message(error)}")
      fallback
  catch
    :exit, reason ->
      Logger.warning("[WebAnalytics] report query exited: #{inspect(reason)}")
      fallback
  end

  defp one(query, fallback) do
    case repo().one(query) do
      nil -> fallback
      result -> result
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("[WebAnalytics] report query failed: #{Exception.message(error)}")
      fallback
  catch
    :exit, reason ->
      Logger.warning("[WebAnalytics] report query exited: #{inspect(reason)}")
      fallback
  end

  defp row_limit(opts, default \\ @default_limit, max \\ 1_000) do
    case Keyword.get(opts, :limit, default) do
      value when is_integer(value) and value > 0 and value <= max -> value
      _ -> default
    end
  end

  defp normalize_period(period) when is_binary(period) do
    if Enum.any?(@periods, fn {value, _label} -> value == period end),
      do: period,
      else: @default_period
  end

  defp normalize_period(_period), do: @default_period

  defp start_of_day(%Date{} = date), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

  defp percentage(_part, total) when total in [0, nil], do: nil
  defp percentage(nil, _total), do: nil
  defp percentage(part, total), do: part * 100 / total

  defp average(_total, count) when count in [0, nil], do: nil
  defp average(nil, _count), do: nil
  defp average(total, count), do: to_float(total) / count

  defp to_float(nil), do: nil
  defp to_float(%Decimal{} = decimal), do: Decimal.to_float(decimal)
  defp to_float(value) when is_number(value), do: value / 1

  defp presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp presence(_value), do: nil

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
