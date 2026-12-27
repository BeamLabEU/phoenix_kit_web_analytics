defmodule PhoenixKitWebAnalytics.BotSignals do
  @moduledoc """
  Spotting automated visitors by what they do, not only by what they call
  themselves.

  The User-Agent check (`PhoenixKitWebAnalytics.UserAgent.bot?/1`) catches
  every bot that announces itself. These signals catch the ones that send a
  normal browser's User-Agent:

    * **Automation flag** — the client script reports `navigator.webdriver`,
      which Selenium, Puppeteer and Playwright set. Needs the client script.
    * **Speed** — more than 30 page views a minute from one visitor (by
      default; `config :phoenix_kit_web_analytics, bot_pageviews_per_minute:`); a
      person can't read pages that fast.
    * **No JavaScript** — a page that would have reported if its visitor
      ran JavaScript, and nothing came: no exit, click, live navigation or
      client-script report from that visitor all day. A LiveView page
      connects within a second, so its visit is judged after 30 minutes; the
      client script reports only on a tracked click or when the page is
      left, so a visit made only of its pages is judged after two hours (a
      visitor still reading one page by then is flagged until the leave lifts
      it, and one whose blocker stops the script stays flagged); a scraper
      that only fetches HTML never reports. A visit by a signed-in user is
      never judged: the account is the sign of a person this judgement has
      nothing better than. Only
      pages that report count — a LiveView page running
      `PhoenixKitWebAnalytics.LiveHook` (`metadata["lv"]`), or one the plug
      was told loads the client script (`client_script: true`,
      `metadata["js"]`, judged only while `web_analytics_client_script`
      accepts its reports) — elsewhere a missing report proves nothing.

  A visit flagged this way has its events marked `is_bot` with the reason in
  `metadata["bot"]` (`"webdriver"`, `"rate"`, `"no_js"`), so every report
  drops it like any declared bot, and later hits of the visit inherit the
  flag (dropped, while bot traffic isn't kept). A `"no_js"` verdict can be
  wrong, so its later hits are always kept, flagged, and the flag undoes
  itself if the visit shows it ran JavaScript after all (a tab left open
  without a click until its exit). Every pass also lifts the flag from the
  visits of the last day whose visitor has shown JavaScript since, however
  the report came: one that arrived in the instant between the judgement
  and the flag, or a leave that started a visit of its own.

  On by default; `web_analytics_detect_bots` switches all three off.

  The no-JavaScript judgement of LiveView visits waits while they are being missed:
  behind a reverse proxy, on an endpoint whose `connect_info` lacks
  `:x_headers`, the hook can't name the visitor and records nothing (see
  `PhoenixKitWebAnalytics.LiveHook`), so every such visit would look like
  one that never connected. When the hook skipped at least 5 % of a node's
  live visits in the last 24 hours, that node tells the cluster, and no
  visit with a LiveView page is judged until no node does. Visits made only
  of client-script pages are judged meanwhile: the script reports without
  the live socket. The count lives in memory, so a node
  that just started knows nothing of the visits before it: the node that
  runs the judgement leaves alone every visit that started before it had
  been up for 30 minutes.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias PhoenixKit.PubSub.Manager
  alias PhoenixKitWebAnalytics.Collector
  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.Profiles
  alias PhoenixKitWebAnalytics.Schemas.Event
  alias PhoenixKitWebAnalytics.Visitor

  @table :phoenix_kit_web_analytics_bot_signals
  @sweep_ms 60_000
  @default_pageviews_per_minute 30
  # A browser's live connection comes within a second; a visit is judged
  # once it has had this long.
  @judge_after_minutes 30
  # The client script reports only on a tracked click or when the page is
  # left, so a person reading one page sends nothing until they go: a visit
  # made only of client-script pages gets this long.
  @script_judge_after_minutes 120
  # Flagged visits whose visitor has since shown JavaScript are lifted for
  # this long after they started (a visitor ID lasts a day).
  @lift_window_hours 26
  # Two hours of visit starts per hourly pass: each visit is seen at least
  # once even when a pass runs late.
  @window_hours 2
  @batch 2_000
  # The client script's automation report: one per page load.
  @max_automation_per_minute 5
  @max_automation_per_address_minute @max_automation_per_minute * 6

  # Reports that only a browser running JavaScript sends.
  @js_sources ["live_presence", "live_navigation", "prefetch_connect", "client_script"]

  # Live visits the hook had to skip: counted per hour, judged over a day.
  @live_window_hours 24
  @live_skip_share 0.05
  @live_topic "phoenix_kit_web_analytics:live_skips"
  # A skipping node says so on every sweep; its word lapses after this long,
  # so a node that was fixed (or went away) stops pausing the cluster.
  @live_flag_ttl_ms :timer.minutes(10)

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The sources whose reports prove a visitor ran JavaScript."
  @spec js_sources() :: [String.t()]
  def js_sources, do: @js_sources

  @doc """
  Whether an event proves its visitor ran JavaScript: any interaction, or a
  report from a live connection or the client script.
  """
  @spec js_evidence?(map()) :: boolean()
  def js_evidence?(%{event_type: "interaction"}), do: true
  def js_evidence?(%{metadata: %{"source" => source}}) when source in @js_sources, do: true
  def js_evidence?(_event), do: false

  # ── speed ─────────────────────────────────────────────────────────────────

  @doc """
  Counts a page view for `visitor_id` in the current minute. Returns
  `:ok`, `:crossed` the moment the visitor goes over the limit, and `:over`
  for every page view after that minute's crossing.
  """
  @spec count_pageview(String.t()) :: :ok | :crossed | :over
  def count_pageview(visitor_id) do
    count = count(:pageview, visitor_id)
    limit = pageviews_per_minute()

    cond do
      count <= limit -> :ok
      count == limit + 1 -> :crossed
      true -> :over
    end
  end

  @doc """
  Counts one `kind` of report from `visitor_id` in the current minute and
  returns the count so far (`0` when the counters aren't running). The
  per-visitor speed limits — page views, recording chunks — share it.
  """
  @spec count(atom(), String.t()) :: non_neg_integer()
  def count(kind, visitor_id) do
    key = {:rate, {kind, visitor_id}, minute()}
    :ets.update_counter(@table, key, {2, 1}, {key, 0})
  rescue
    ArgumentError -> 0
  end

  defp minute, do: div(System.system_time(:second), 60)

  defp pageviews_per_minute,
    do:
      Application.get_env(
        :phoenix_kit_web_analytics,
        :bot_pageviews_per_minute,
        @default_pageviews_per_minute
      )

  # ── live visits the hook skipped ──────────────────────────────────────────

  @doc """
  Counts a connected LiveView mount on this node: `:tracked` when the hook
  could name the visitor, `:skipped` when it couldn't (a private peer and no
  `:x_headers`). `at` (Unix seconds, now by default) picks the hour.
  """
  @spec count_live_visit(:tracked | :skipped, integer()) :: :ok
  def count_live_visit(kind, at \\ System.system_time(:second))
      when kind in [:tracked, :skipped] do
    key = {:live, kind, div(at, 3600)}
    :ets.update_counter(@table, key, {2, 1}, {key, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Live visits this node tracked and skipped in the last #{@live_window_hours} hours."
  @spec live_visits() :: %{tracked: non_neg_integer(), skipped: non_neg_integer()}
  def live_visits, do: live_counts()

  @doc """
  Whether live visits are being skipped often enough to pause the
  no-JavaScript judgement: at least 5 % of this node's in the last
  #{@live_window_hours} hours, or another node said so in the last
  #{div(@live_flag_ttl_ms, 60_000)} minutes.
  """
  @spec skipping_live_visits?() :: boolean()
  def skipping_live_visits?, do: over_share?(live_counts()) or announced?()

  defp live_counts do
    since = hour() - @live_window_hours + 1

    @table
    |> :ets.select([{{{:live, :"$1", :"$2"}, :"$3"}, [{:>=, :"$2", since}], [{{:"$1", :"$3"}}]}])
    |> Enum.reduce(%{tracked: 0, skipped: 0}, fn {kind, n}, acc ->
      Map.update!(acc, kind, &(&1 + n))
    end)
  rescue
    ArgumentError -> %{tracked: 0, skipped: 0}
  end

  defp over_share?(%{tracked: tracked, skipped: skipped}),
    do: skipped > 0 and skipped >= @live_skip_share * (tracked + skipped)

  defp announced? do
    now = System.system_time(:millisecond)
    :ets.select_count(@table, [{{{:live_skipping, :_}, :"$1"}, [{:>, :"$1", now}], [true]}]) > 0
  rescue
    ArgumentError -> false
  end

  # Every node judges the share of its own visits; the node that runs the
  # judgement (whichever holds the retention lock) hears from the others.
  defp announce_live_skips do
    if over_share?(live_counts()) do
      until = System.system_time(:millisecond) + @live_flag_ttl_ms
      Manager.broadcast(@live_topic, {:live_visits_skipped, node(), until})
    end
  rescue
    error ->
      Logger.debug("[WebAnalytics] could not announce skipped live visits: #{inspect(error)}")
  end

  # The PubSub's registry links to its subscribers, so if it goes down this
  # process goes with it and subscribes again on its restart. What is left is
  # a PubSub that isn't up yet when this starts: retried on every sweep.
  defp subscribe_to_live_skips do
    Manager.subscribe(@live_topic) == :ok
  rescue
    error ->
      Logger.warning(
        "[WebAnalytics] could not subscribe to skipped live visits: #{inspect(error)}"
      )

      false
  end

  defp hour, do: div(System.system_time(:second), 3600)

  # ── flagging ──────────────────────────────────────────────────────────────

  @doc """
  Marks every event of `session_id` as a bot's, with `reason`. Returns the
  number of events marked.
  """
  @spec flag_session(Ecto.UUID.t(), String.t()) :: non_neg_integer()
  def flag_session(session_id, reason) do
    {count, _} = flag(from(e in Event, where: e.session_id == ^session_id), reason)
    count
  end

  @doc """
  Marks today's events of the visitor behind `client` as a bot's — the
  client script's automation report. Runs off the caller's process.

  The report comes from a public endpoint, so it is counted per visitor and
  per address first (a page sends it once): past a few a minute no job is
  started at all.
  """
  @spec flag_client(map(), String.t()) :: :ok
  def flag_client(client, reason) do
    with salt when is_binary(salt) <- Config.hash_salt(),
         rotation = Config.visitor_rotation(),
         visitor_id = Visitor.visitor_id(client[:ip], client[:user_agent], salt, nil, rotation),
         true <- count(:automation, visitor_id) <= @max_automation_per_minute,
         address = Visitor.visitor_id(client[:ip], nil, salt, nil, rotation),
         true <- count(:automation_address, address) <= @max_automation_per_address_minute do
      Collector.run_async(fn ->
        today = DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC")

        flag(
          from(e in Event, where: e.visitor_id == ^visitor_id and e.inserted_at >= ^today),
          reason
        )

        Profiles.add_reason([visitor_id], reason)
      end)
    end

    :ok
  end

  @doc """
  Clears a `"no_js"` flag from a session that has since shown it ran
  JavaScript. Other reasons stay.
  """
  @spec clear_no_js(Ecto.UUID.t()) :: non_neg_integer()
  def clear_no_js(session_id) do
    {count, _} =
      from(e in Event,
        where: e.session_id == ^session_id and fragment("?->>'bot' = 'no_js'", e.metadata),
        update: [
          set: [is_bot: false, metadata: fragment("? - 'bot'", e.metadata)]
        ]
      )
      |> repo().update_all([])

    count
  end

  # The reason goes in metadata, so a flagged visit says why it was.
  # Rows already flagged for this reason are left alone, so a repeated
  # report rewrites nothing.
  # A rule's verdict replaces a hand mark (Bots.mark/3): its `bot_manual`
  # goes with the reason it named.
  defp flag(query, reason) do
    query
    |> where(
      [e],
      not e.is_bot or fragment("(?->>'bot') IS DISTINCT FROM ?::text", e.metadata, ^reason)
    )
    |> update([e],
      set: [
        is_bot: true,
        metadata:
          fragment(
            "(COALESCE(?, '{}'::jsonb) - 'bot_manual') || jsonb_build_object('bot', ?::text)",
            e.metadata,
            ^reason
          )
      ]
    )
    |> repo().update_all([])
  end

  # ── no JavaScript ─────────────────────────────────────────────────────────

  @doc """
  Judges the visits that started in the #{@window_hours} hours before the
  time they are given to report (#{@judge_after_minutes} minutes for a visit
  with a LiveView page running the hook, #{div(@script_judge_after_minutes, 60)}
  hours for one made only of pages declared to load the client script, while
  its reports are accepted): such a visit, not signed in, by a visitor with
  no JavaScript report all day, is flagged `"no_js"`. First lifts the flag
  from the visits of the last #{@lift_window_hours} hours whose visitor has
  shown JavaScript since (`lift_no_js/1`). Run by every retention pass.
  Returns the number of visits flagged.

  Stateless on purpose: the window overlaps the previous pass's, and judging
  a visit twice gives the same answer (a flagged one is skipped, one with
  JavaScript stays clear) — so no watermark is written, which would add an
  activity-log entry every hour. Pages through the window in batches
  (`:batch`, #{@batch} by default), so a busy hour is judged whole.

  While the hook is skipping live visits (`skipping_live_visits?/0`), judges
  only visits made of client-script pages alone; and no visit that started before this node's
  `BotSignals` had been up for #{@judge_after_minutes} minutes.
  """
  @spec judge_no_js(DateTime.t(), keyword()) :: non_neg_integer()
  def judge_no_js(now \\ DateTime.utc_now(), opts \\ []) do
    lift_no_js(now)
    batch = Keyword.get(opts, :batch, @batch)

    case if(detect?(), do: judged_pages(), else: :none) do
      :none ->
        0

      pages ->
        live = if pages == :all, do: judge_after(:live, now, @judge_after_minutes, batch), else: 0

        # Only while the script's reports are accepted: switched off, none
        # would come, and every such visit would look like a bot's.
        script =
          if Config.client_script?(),
            do: judge_after(:script_only, now, @script_judge_after_minutes, batch),
            else: 0

        live + script
    end
  rescue
    error ->
      Logger.warning("[WebAnalytics] bot judgement failed: #{Exception.message(error)}")
      0
  end

  # Which visits can be judged. While the hook is skipping live visits, a
  # LiveView visit's missing report proves nothing, but a client-script page
  # reports without the live socket: visits made only of such pages are still
  # judged (when the script's reports are accepted at all).
  defp judged_pages do
    cond do
      not skipping_live_visits?() ->
        :all

      Config.client_script?() ->
        Logger.info(
          "[WebAnalytics] no-JavaScript judgement of LiveView visits paused: LiveView visits " <>
            "from a private peer are not being recorded — list :x_headers in the LiveView " <>
            "socket's connect_info. Visits with only client-script pages are still judged."
        )

        :script_only

      true ->
        Logger.info(
          "[WebAnalytics] no-JavaScript judgement paused: LiveView visits from a private " <>
            "peer are not being recorded — list :x_headers in the LiveView socket's connect_info"
        )

        :none
    end
  end

  defp judge_after(pages, now, minutes, batch) do
    to = DateTime.add(now, -minutes * 60, :second)
    from = DateTime.add(to, -@window_hours * 3600, :second)
    judge_window(pages, from, to, batch)
  end

  @doc """
  Lifts the `"no_js"` flag from the visits that started in the
  #{@lift_window_hours} hours before `now` whose visitor has a JavaScript
  report after all — whenever and however it came. The collector lifts a
  visit's flag when its own next report arrives; this catches what that
  misses: a report stored in the instant between the judgement and the flag
  (so the flag covered it too), one that joined another visit (a page open
  longer than a day, a click after the visit timed out), and reports from
  while detection was switched off. Never flags anything. Returns the number
  of visits lifted.
  """
  @spec lift_no_js(DateTime.t()) :: non_neg_integer()
  def lift_no_js(now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -@lift_window_hours * 3600, :second)

    rows =
      from(s in Event,
        as: :start,
        where: s.session_start and s.inserted_at >= ^since,
        where: s.is_bot and fragment("?->>'bot' = 'no_js'", s.metadata),
        where: exists(js_report_that_day()),
        select: {s.session_id, s.visitor_id}
      )
      |> repo().all()

    if rows != [] do
      {ids, visitors} = Enum.unzip(rows)

      from(e in Event,
        where: e.session_id in ^ids and fragment("?->>'bot' = 'no_js'", e.metadata),
        update: [set: [is_bot: false, metadata: fragment("? - 'bot'", e.metadata)]]
      )
      |> repo().update_all([])

      Profiles.remove_reason(Enum.uniq(visitors), "no_js")
    end

    length(rows)
  rescue
    error ->
      Logger.warning(
        "[WebAnalytics] lifting no-JavaScript flags failed: #{Exception.message(error)}"
      )

      0
  end

  # Visits that started before this node had been up for the time a visit is
  # given to connect are not judged: whether the hook was skipping them was
  # counted (if at all) by a process that is gone. Unknown start — the
  # counters aren't running — judges nothing.
  defp judge_window(pages, from, to, batch) do
    case started_at() do
      nil ->
        0

      started ->
        settled = DateTime.add(started, @judge_after_minutes * 60, :second)
        from = if DateTime.compare(settled, from) == :gt, do: settled, else: from

        if DateTime.compare(from, to) == :lt,
          do: judge_batches(pages, from, to, nil, batch, 0),
          else: 0
    end
  end

  defp started_at do
    case :ets.lookup(@table, :started_at) do
      [{:started_at, at}] -> at
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # Keyset paging over visit starts, oldest first; each batch flagged in one
  # statement.
  defp judge_batches(pages, from, to, after_key, batch, flagged, write? \\ true) do
    rows = no_js_starts(pages, from, to, after_key, batch)
    ids = Enum.map(rows, &elem(&1, 1))

    if write? and ids != [] do
      flag(from(e in Event, where: e.session_id in ^ids), "no_js")

      Profiles.add_reason(
        from(e in Event, where: e.session_id in ^ids, select: e.visitor_id),
        "no_js"
      )
    end

    flagged = flagged + length(ids)

    if length(rows) < batch,
      do: flagged,
      else: judge_batches(pages, from, to, List.last(rows), batch, flagged, write?)
  end

  @doc """
  Judges the visits that started between `from` and `to` the way
  `judge_no_js/2` judges the last hours — for an operator who asks
  (`PhoenixKitWebAnalytics.Bots.judge_no_js/3`), never on its own. `to` is
  held back to the time a visit is given to report: #{@judge_after_minutes} minutes ago
  for one with a LiveView page, #{div(@script_judge_after_minutes, 60)} hours for one made only of
  client-script pages (judged only while the script's reports are accepted).

  Unlike the hourly pass it judges visits from before this node started:
  that guard is there because a restarted node can't know whether the hook
  was skipping live visits back then, and an operator judging a past period
  takes that on. Refuses (`{:error, :live_visits_skipped}`) while the hook is
  skipping live visits now, and (`{:error, :detection_off}`) while
  `web_analytics_detect_bots` is off. `dry_run: true` counts the visits
  without flagging them. Returns `{:ok, visits}`.
  """
  @spec judge_period(DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :detection_off | :live_visits_skipped}
  def judge_period(%DateTime{} = from, %DateTime{} = to, opts \\ []) do
    batch = Keyword.get(opts, :batch, @batch)
    write? = not Keyword.get(opts, :dry_run, false)

    cond do
      not detect?() ->
        {:error, :detection_off}

      skipping_live_visits?() ->
        {:error, :live_visits_skipped}

      true ->
        live = judge_past(:live, from, to, @judge_after_minutes, batch, write?)

        script =
          if Config.client_script?(),
            do: judge_past(:script_only, from, to, @script_judge_after_minutes, batch, write?),
            else: 0

        {:ok, live + script}
    end
  end

  defp judge_past(pages, from, to, minutes, batch, write?) do
    latest = DateTime.add(DateTime.utc_now(), -minutes * 60, :second)
    to = Enum.min([to, latest], DateTime)

    if DateTime.compare(from, to) == :lt,
      do: judge_batches(pages, from, to, nil, batch, 0, write?),
      else: 0
  end

  defp no_js_starts(pages, from, to, after_key, batch) do
    from(s in Event,
      as: :start,
      where: s.session_start and s.inserted_at >= ^from and s.inserted_at < ^to,
      where: not s.is_bot,
      where: not exists(signed_in()),
      where: not exists(js_report_that_day()),
      order_by: [asc: s.inserted_at, asc: s.session_id],
      limit: ^batch,
      select: {s.inserted_at, s.session_id}
    )
    |> judged(pages)
    |> after_start(after_key)
    |> repo().all()
  end

  # A LiveView page: it connects within a second, whatever else the visit
  # loaded.
  defp judged(query, :live), do: where(query, [], exists(page_view_marked("lv")))

  # No LiveView page at all: a visit that also loaded one may have shown its
  # JavaScript only there, in a report the hook skipped.
  defp judged(query, :script_only) do
    query
    |> where([], exists(page_view_marked("js")))
    |> where([], not exists(page_view_marked("lv")))
  end

  defp after_start(query, nil), do: query

  defp after_start(query, {at, session_id}) do
    where(
      query,
      [s],
      s.inserted_at > ^at or (s.inserted_at == ^at and s.session_id > ^session_id)
    )
  end

  # A signed-in user anywhere in the visit.
  defp signed_in do
    from(p in Event,
      where: p.session_id == parent_as(:start).session_id,
      where: not is_nil(p.user_uuid)
    )
  end

  defp page_view_marked(mark) do
    from(p in Event,
      where: p.session_id == parent_as(:start).session_id,
      where: p.event_type == "pageview",
      where: fragment("?->>? = 'true'", p.metadata, ^mark)
    )
  end

  # Anything only JavaScript sends, from the same visitor. The visitor ID is
  # already one day's (the hash includes the date), so no time bounds: a
  # visit that crosses midnight keeps its ID, and its exit after midnight
  # still counts.
  defp js_report_that_day do
    from(h in Event,
      where: h.visitor_id == parent_as(:start).visitor_id,
      where:
        h.event_type == "interaction" or
          fragment("?->>'source' = ANY(?)", h.metadata, type(^@js_sources, {:array, :string}))
    )
  end

  @doc "Whether behavioural bot detection is on (`web_analytics_detect_bots`)."
  @spec detect?() :: boolean()
  def detect?, do: Config.collection_config().detect_bots?

  # ── server ────────────────────────────────────────────────────────────────

  # `:started_at` lets a test start the process as if it had been up a while.
  @impl GenServer
  def init(opts) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    :ets.insert(@table, {:started_at, Keyword.get(opts, :started_at, DateTime.utc_now())})
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, %{subscribed?: false}, {:continue, :subscribe}}
  end

  @impl GenServer
  def handle_continue(:subscribe, state),
    do: {:noreply, %{state | subscribed?: subscribe_to_live_skips()}}

  @impl GenServer
  def handle_info(:sweep, state) do
    current = minute()
    since = hour() - @live_window_hours + 1
    now = System.system_time(:millisecond)

    :ets.select_delete(@table, [
      {{{:rate, :_, :"$1"}, :_}, [{:<, :"$1", current}], [true]},
      {{{:live, :_, :"$1"}, :_}, [{:<, :"$1", since}], [true]},
      {{{:live_skipping, :_}, :"$1"}, [{:"=<", :"$1", now}], [true]}
    ])

    announce_live_skips()
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, %{state | subscribed?: state.subscribed? or subscribe_to_live_skips()}}
  end

  def handle_info({:live_visits_skipped, from_node, until}, state) when is_integer(until) do
    :ets.insert(@table, {{:live_skipping, from_node}, until})
    {:noreply, state}
  end

  def handle_info(message, state) do
    Logger.debug("[WebAnalytics] BotSignals ignored #{inspect(message)}")
    {:noreply, state}
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
