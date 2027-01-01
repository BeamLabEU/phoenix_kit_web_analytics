defmodule PhoenixKitWebAnalytics.BotSignalsTest do
  use PhoenixKitWebAnalytics.LiveCase, async: false

  import Ecto.Query

  require Logger

  alias PhoenixKit.PubSub.Manager
  alias PhoenixKitWebAnalytics.BotSignals
  alias PhoenixKitWebAnalytics.Collector
  alias PhoenixKitWebAnalytics.Schemas.Event
  alias PhoenixKitWebAnalytics.Test.Repo

  @chrome "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

  defp hit(attrs \\ %{}) do
    Map.merge(%{path: "/", site: "example.com", ip: {203, 0, 113, 9}, user_agent: @chrome}, attrs)
  end

  defp reasons,
    do: Repo.all(from(e in Event, order_by: e.inserted_at, select: {e.is_bot, e.metadata["bot"]}))

  # Up for a day: visits from before a node's start aren't judged.
  setup do
    start_supervised!({BotSignals, started_at: DateTime.add(DateTime.utc_now(), -86_400)})
    # Past the subscription in handle_continue.
    :sys.get_state(BotSignals)
    :ok
  end

  describe "speed" do
    setup do
      Application.put_env(:phoenix_kit_web_analytics, :bot_pageviews_per_minute, 3)
      await_fresh_minute()

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_web_analytics, :bot_pageviews_per_minute)
      end)

      :ok
    end

    test "going over the limit flags the visit, earlier hits included, and later hits are dropped" do
      enable_tracking()

      for _ <- 1..3, do: assert({:ok, _} = Collector.track(hit()))
      assert {:error, :bot} = Collector.track(hit())
      assert {:error, :bot} = Collector.track(hit())

      assert reasons() == List.duplicate({true, "rate"}, 3)
    end

    test "a fast hit dropped as a bot says so at debug level" do
      enable_tracking()
      for _ <- 1..3, do: assert({:ok, _} = Collector.track(hit()))

      level = Logger.level()
      Logger.configure(level: :debug)

      log =
        try do
          ExUnit.CaptureLog.capture_log([level: :debug], fn ->
            assert {:error, :bot} = Collector.track(hit())
          end)
        after
          Logger.configure(level: level)
        end

      assert log =~ ~s|dropped pageview "/" as a bot (rate)|
    end

    test "with bot traffic kept, the fast hits are stored flagged" do
      enable_tracking(%{"web_analytics_track_bots" => "true"})

      for _ <- 1..5, do: assert({:ok, _} = Collector.track(hit()))

      assert reasons() == List.duplicate({true, "rate"}, 5)
    end

    test "REGRESSION: speculative prefetches don't count toward the visitor's limit" do
      enable_tracking()

      prefetches = for _ <- 1..4, do: elem(Collector.track(hit(%{bot: "prefetch"})), 1)
      assert {:ok, human} = Collector.track(hit())

      refute human.is_bot
      assert reasons() == List.duplicate({true, "prefetch"}, 4) ++ [{false, nil}]

      # Not counted under their own visitor either: this is its first count.
      assert BotSignals.count(:pageview, hd(prefetches).visitor_id) == 1
    end

    test "only page views count, and not with detection off" do
      enable_tracking(%{"web_analytics_detect_bots" => "false"})
      for _ <- 1..5, do: Collector.track(hit())
      assert Enum.all?(reasons(), &(&1 == {false, nil}))

      enable_tracking()
      Repo.delete_all(Event)

      for _ <- 1..6,
          do:
            Collector.track(
              hit(%{event_type: "interaction", event_name: "click", ip: {9, 9, 9, 9}})
            )

      assert Enum.all?(reasons(), &(&1 == {false, nil}))
    end
  end

  describe "automation (navigator.webdriver)" do
    test "the client script's report flags the visitor's day, and the visit stays flagged", %{
      conn: conn
    } do
      enable_tracking(%{
        "web_analytics_client_script" => "true",
        "web_analytics_track_bots" => "true"
      })

      {:ok, _} = Collector.track(hit(%{ip: {127, 0, 0, 1}}))

      conn
      |> put_req_header("user-agent", @chrome)
      |> put_req_header("content-type", "text/plain")
      |> post("/phoenix-kit/analytics/event", JSON.encode!(%{"e" => "automation"}))

      assert reasons() == [{true, "webdriver"}]

      # Later hits of the visit inherit the flag.
      {:ok, next} = Collector.track(hit(%{ip: {127, 0, 0, 1}, path: "/next"}))
      assert next.is_bot and next.metadata["bot"] == "webdriver"
    end

    # Found in review: the public report had no rate limit, and each one
    # started a job rewriting all of the visitor's rows for the day.
    test "past a few reports a minute from one visitor, no more jobs run" do
      enable_tracking(%{"web_analytics_track_bots" => "true"})
      await_fresh_minute()

      {:ok, event} = Collector.track(hit(%{ip: {127, 0, 0, 1}}))
      client = %{ip: {127, 0, 0, 1}, user_agent: @chrome}

      for _ <- 1..5, do: BotSignals.flag_client(client, "webdriver")
      assert reasons() == [{true, "webdriver"}]

      insert_event(%{visitor_id: event.visitor_id, inserted_at: DateTime.utc_now()})
      BotSignals.flag_client(client, "webdriver")

      assert reasons() == [{true, "webdriver"}, {false, nil}]
    end

    test "ignored while the client script is off", %{conn: conn} do
      enable_tracking()
      {:ok, _} = Collector.track(hit(%{ip: {127, 0, 0, 1}}))

      conn
      |> put_req_header("user-agent", @chrome)
      |> put_req_header("content-type", "text/plain")
      |> post("/phoenix-kit/analytics/event", JSON.encode!(%{"e" => "automation"}))

      assert reasons() == [{false, nil}]
    end
  end

  describe "no JavaScript" do
    setup do
      enable_tracking()
      :ok
    end

    defp page(visitor, at, attrs \\ %{}) do
      insert_event(
        Map.merge(%{visitor_id: visitor, inserted_at: at, metadata: %{"lv" => true}}, attrs)
      )
    end

    test "a LiveView page that never connected flags its visit; one that did, doesn't" do
      at = hours_ago(2)
      scraper = page("scraper", at)
      person = page("person", at)

      insert_event(%{
        visitor_id: "person",
        session_id: person.session_id,
        event_type: "leave",
        engaged_ms: 5_000,
        metadata: %{"source" => "live_presence"},
        inserted_at: DateTime.add(at, 5, :second)
      })

      # A page without the hook proves nothing either way.
      plain = page("plain", at, %{metadata: %{}})

      assert BotSignals.judge_no_js() == 1

      flagged = Repo.all(from(e in Event, where: e.is_bot, select: e.session_id))
      assert flagged == [scraper.session_id]
      refute plain.session_id in flagged
    end

    test "a client-script page that never reported flags its visit; one that did, doesn't" do
      enable_tracking(%{"web_analytics_client_script" => "true"})
      at = hours_ago(3)
      scraper = page("scraper", at, %{metadata: %{"js" => true}})
      person = page("person", at, %{metadata: %{"js" => true}})

      insert_event(%{
        visitor_id: "person",
        session_id: person.session_id,
        event_type: "leave",
        engaged_ms: 4_000,
        metadata: %{"source" => "client_script"},
        inserted_at: DateTime.add(at, 30, :second)
      })

      # A page that doesn't load the script proves nothing either way.
      plain = page("plain", at, %{metadata: %{}})

      assert BotSignals.judge_no_js() == 1

      flagged = Repo.all(from(e in Event, where: e.is_bot, select: e.session_id))
      assert flagged == [scraper.session_id]
      refute plain.session_id in flagged
      assert [{true, "no_js"}] = Enum.filter(reasons(), &elem(&1, 0))
    end

    test "a client-script click counts as JavaScript" do
      enable_tracking(%{"web_analytics_client_script" => "true"})
      at = hours_ago(3)
      clicker = page("clicker", at, %{metadata: %{"js" => true}})
      reader = page("reader", at, %{metadata: %{"js" => true}})

      insert_event(%{
        visitor_id: "clicker",
        session_id: clicker.session_id,
        event_type: "interaction",
        event_name: "click",
        metadata: %{"source" => "client_script"},
        inserted_at: DateTime.add(at, 20, :second)
      })

      assert BotSignals.judge_no_js() == 1

      assert Repo.all(from(e in Event, where: e.is_bot, select: e.session_id)) == [
               reader.session_id
             ]
    end

    test "a flagged client-script visit is cleared by its leave (a reader past the judging)" do
      enable_tracking(%{"web_analytics_client_script" => "true"})
      opened = hours_ago(3)
      {:ok, view} = Collector.track(hit(%{inserted_at: opened, metadata: %{"js" => true}}))
      assert BotSignals.judge_no_js() == 1
      assert reasons() == [{true, "no_js"}]

      # The page is left an hour later: the script's leave belongs to the page's visit.
      {:ok, leave} =
        Collector.track(
          hit(%{
            event_type: "leave",
            engaged_ms: 3_600_000,
            session_anchor: opened,
            inserted_at: DateTime.add(opened, 3600, :second),
            metadata: %{"source" => "client_script"}
          })
        )

      assert leave.session_id == view.session_id
      assert Enum.all?(reasons(), &(&1 == {false, nil}))
    end

    test "a visit made only of client-script pages gets two hours; a LiveView one, 30 minutes" do
      enable_tracking(%{"web_analytics_client_script" => "true"})
      reader = page("reader", hours_ago(1), %{metadata: %{"js" => true}})
      live = page("live", hours_ago(1))

      # Both a page that also connected a LiveView: judged like a LiveView visit.
      mixed = page("mixed", hours_ago(1), %{metadata: %{"js" => true, "lv" => true}})

      assert BotSignals.judge_no_js() == 2

      assert Enum.sort(Repo.all(from(e in Event, where: e.is_bot, select: e.session_id))) ==
               Enum.sort([live.session_id, mixed.session_id])

      # Two hours on, still nothing came from the reader: now it is judged.
      assert BotSignals.judge_no_js(DateTime.add(DateTime.utc_now(), 3600 + 60, :second)) == 1

      assert reader.session_id in Repo.all(
               from(e in Event, where: e.is_bot, select: e.session_id)
             )
    end

    test "a signed-in visit is never judged" do
      enable_tracking(%{"web_analytics_client_script" => "true"})
      member = page("member", hours_ago(3), %{metadata: %{"js" => true}})

      # Signed in on the visit's second page.
      page("member", DateTime.add(hours_ago(3), 60, :second), %{
        session_id: member.session_id,
        user_uuid: UUIDv7.generate(),
        metadata: %{"js" => true}
      })

      page("live-member", hours_ago(2), %{user_uuid: UUIDv7.generate()})

      assert BotSignals.judge_no_js() == 0
    end

    test "a flag that covered a JavaScript report is lifted by the next pass" do
      enable_tracking(%{"web_analytics_client_script" => "true"})
      at = hours_ago(3)

      # The leave was stored in the instant between the judgement's query and
      # its flag, so the flag covered it too, and nothing will come after it.
      view = page("reader", at, %{is_bot: true, metadata: %{"js" => true, "bot" => "no_js"}})

      insert_event(%{
        visitor_id: "reader",
        session_id: view.session_id,
        event_type: "leave",
        is_bot: true,
        metadata: %{"source" => "client_script", "bot" => "no_js"},
        inserted_at: DateTime.add(at, 10, :second)
      })

      # A visitor whose script reported in another visit (a page left after
      # the visit timed out) is lifted too.
      other = page("other", at, %{is_bot: true, metadata: %{"lv" => true, "bot" => "no_js"}})

      insert_event(%{
        visitor_id: "other",
        event_type: "interaction",
        event_name: "click",
        metadata: %{"source" => "client_script"},
        inserted_at: DateTime.add(at, 3600, :second)
      })

      # A visitor with no report stays flagged; another rule's flag is never touched.
      page("scraper", at, %{is_bot: true, metadata: %{"lv" => true, "bot" => "no_js"}})
      page("fast", at, %{is_bot: true, metadata: %{"lv" => true, "bot" => "rate"}})

      insert_event(%{
        visitor_id: "fast",
        event_type: "interaction",
        event_name: "click",
        metadata: %{"source" => "client_script"},
        inserted_at: DateTime.add(at, 10, :second)
      })

      assert BotSignals.lift_no_js() == 2

      flagged =
        Repo.all(
          from(e in Event,
            where: e.is_bot,
            select: {e.visitor_id, e.metadata["bot"]},
            distinct: true
          )
        )

      assert Enum.sort(flagged) == [{"fast", "rate"}, {"scraper", "no_js"}]
      refute other.session_id in Repo.all(from(e in Event, where: e.is_bot, select: e.session_id))
      assert BotSignals.lift_no_js() == 0
    end

    test "client-script pages aren't judged while the script's reports are switched off" do
      # Off, no report could come: every visit would look like a bot's.
      page("visitor", hours_ago(3), %{metadata: %{"js" => true}})
      assert BotSignals.judge_no_js() == 0

      # A LiveView page is judged as before.
      page("live", hours_ago(2))
      assert BotSignals.judge_no_js() == 1
    end

    test "a visit is judged only after it has had time to connect" do
      recent = page("recent", DateTime.add(DateTime.utc_now(), -60, :second))
      old = page("old", hours_ago(2))

      assert BotSignals.judge_no_js() == 1
      assert Repo.all(from(e in Event, where: e.is_bot, select: e.session_id)) == [old.session_id]

      # Judging again changes nothing: a flagged visit is skipped.
      assert BotSignals.judge_no_js() == 0

      # The recent visit is judged once it has had its time.
      assert BotSignals.judge_no_js(DateTime.add(DateTime.utc_now(), 3600, :second)) == 1

      assert recent.session_id in Repo.all(
               from(e in Event, where: e.is_bot, select: e.session_id)
             )
    end

    test "a busy window is judged whole, a batch at a time" do
      sessions = for i <- 1..5, do: page("scraper-#{i}", DateTime.add(hours_ago(2), i, :second))

      assert BotSignals.judge_no_js(DateTime.utc_now(), batch: 2) == 5

      assert Enum.sort(Repo.all(from(e in Event, where: e.is_bot, select: e.session_id))) ==
               Enum.sort(Enum.map(sessions, & &1.session_id))
    end

    test "writes no setting (each would be a permanent activity-log entry)" do
      page("scraper", hours_ago(2))
      changes = from(a in "phoenix_kit_activities", where: a.action == "setting.changed")
      before = Repo.aggregate(changes, :count)

      assert BotSignals.judge_no_js() == 1
      assert Repo.aggregate(changes, :count) == before
    end

    test "a flagged visit is cleared when its JavaScript shows up after all (a tab left open)" do
      opened = hours_ago(2)
      {:ok, view} = Collector.track(hit(%{inserted_at: opened, metadata: %{"lv" => true}}))
      assert BotSignals.judge_no_js() == 1
      assert reasons() == [{true, "no_js"}]

      # The tab closes hours later: its leave belongs to the page's visit.
      {:ok, leave} =
        Collector.track(
          hit(%{
            event_type: "leave",
            engaged_ms: 7_000_000,
            session_anchor: opened,
            metadata: %{"source" => "live_presence"}
          })
        )

      assert leave.session_id == view.session_id
      assert Enum.all?(reasons(), &(&1 == {false, nil}))
    end

    # About two hours ago, with the ten minutes after it on the same UTC day:
    # the visitor ID rotates at midnight, so a pair of hits across it (a run
    # between 01:50 and 02:00 UTC) is two visitors, never one visit.
    defp opened_same_day do
      opened = hours_ago(2)
      later = DateTime.add(opened, 600, :second)

      if DateTime.to_date(opened) == DateTime.to_date(later),
        do: opened,
        else: DateTime.add(opened, -600, :second)
    end

    # The page view the hook recovers for a page Chrome served from its
    # prefetch cache arrived over a live socket.
    test "REGRESSION: a page view recovered on a live connect proves JavaScript" do
      opened = opened_same_day()
      {:ok, view} = Collector.track(hit(%{inserted_at: opened, metadata: %{"lv" => true}}))
      assert BotSignals.judge_no_js() == 1

      {:ok, recovered} =
        Collector.track(
          hit(%{
            inserted_at: DateTime.add(opened, 600, :second),
            metadata: %{"source" => "prefetch_connect"}
          })
        )

      assert recovered.session_id == view.session_id
      assert Enum.all?(reasons(), &(&1 == {false, nil}))
    end

    test "a visit with a page view recovered on a live connect isn't judged" do
      at = hours_ago(2)
      visit = page("person", at)

      insert_event(%{
        visitor_id: "person",
        session_id: visit.session_id,
        metadata: %{"source" => "prefetch_connect"},
        inserted_at: DateTime.add(at, 60, :second)
      })

      assert BotSignals.judge_no_js() == 0
    end

    test "a visit that crosses midnight is cleared by its exit after midnight" do
      midnight = DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC")
      visit = page("night-owl", DateTime.add(midnight, -20 * 60, :second))

      insert_event(%{
        visitor_id: "night-owl",
        session_id: visit.session_id,
        event_type: "leave",
        engaged_ms: 2_400_000,
        metadata: %{"source" => "live_presence"},
        inserted_at: DateTime.add(midnight, 20 * 60, :second)
      })

      assert BotSignals.judge_no_js(DateTime.add(midnight, 3600, :second)) == 0
    end

    test "a flagged visit's next page view is kept (flagged), not dropped, with bot traffic off" do
      opened = opened_same_day()
      {:ok, _} = Collector.track(hit(%{inserted_at: opened, metadata: %{"lv" => true}}))
      assert BotSignals.judge_no_js() == 1

      # The visitor is back within the visit's window: a plain page load,
      # before its live connection reports in.
      {:ok, next} = Collector.track(hit(%{inserted_at: DateTime.add(opened, 600, :second)}))

      assert next.is_bot and next.metadata["bot"] == "no_js"
      assert Repo.aggregate(Event, :count) == 2
    end

    test "nothing is judged with detection off" do
      enable_tracking(%{"web_analytics_detect_bots" => "false"})
      page("scraper", hours_ago(2))

      assert BotSignals.judge_no_js() == 0
    end
  end

  describe "no JavaScript, while the hook skips live visits" do
    # Behind a proxy without :x_headers the hook records nothing, so every
    # LiveView visit would look like one that never connected.
    @topic "phoenix_kit_web_analytics:live_skips"

    setup do
      enable_tracking()
      page("visitor", hours_ago(2))
      :ok
    end

    defp live_visits(tracked, skipped) do
      Enum.each(1..tracked//1, fn _ -> BotSignals.count_live_visit(:tracked) end)
      Enum.each(1..skipped//1, fn _ -> BotSignals.count_live_visit(:skipped) end)
    end

    defp flagged, do: Repo.aggregate(from(e in Event, where: e.is_bot), :count)

    test "pauses at 5 % of this node's live visits skipped" do
      live_visits(19, 1)

      assert BotSignals.skipping_live_visits?()
      assert BotSignals.judge_no_js() == 0
      assert flagged() == 0
    end

    test "still judges visits made only of client-script pages" do
      enable_tracking(%{"web_analytics_client_script" => "true"})
      live_visits(19, 1)

      scripted = page("scripted", hours_ago(3), %{metadata: %{"js" => true}})

      # A visit that also loaded a LiveView page may have shown its
      # JavaScript only there, in a report the hook skipped.
      mixed = page("mixed", hours_ago(3), %{metadata: %{"js" => true}})

      page("mixed", DateTime.add(hours_ago(3), 60, :second), %{session_id: mixed.session_id})

      # The pause is logged at :info, below the suite's level.
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)
      log = ExUnit.CaptureLog.capture_log(fn -> assert BotSignals.judge_no_js() == 1 end)

      assert log =~ "Visits with only client-script pages are still judged"

      assert Repo.all(from(e in Event, where: e.is_bot, select: e.session_id)) == [
               scripted.session_id
             ]
    end

    test "judges as usual below 5 %" do
      live_visits(20, 1)

      refute BotSignals.skipping_live_visits?()
      assert BotSignals.live_visits() == %{tracked: 20, skipped: 1}
      assert BotSignals.judge_no_js() == 1
    end

    test "counts only the last 24 hours; the sweep drops older hours" do
      now = System.system_time(:second)
      BotSignals.count_live_visit(:skipped, now - 24 * 3600)
      BotSignals.count_live_visit(:tracked, now - 23 * 3600)

      assert BotSignals.live_visits() == %{tracked: 1, skipped: 0}
      refute BotSignals.skipping_live_visits?()

      send(BotSignals, :sweep)
      :sys.get_state(BotSignals)

      stored = :ets.match_object(:phoenix_kit_web_analytics_bot_signals, {{:live, :_, :_}, :_})
      assert [{{:live, :tracked, _hour}, 1}] = stored
    end

    test "pauses on another node's word, until it lapses" do
      later = System.system_time(:millisecond) + 60_000
      Manager.broadcast(@topic, {:live_visits_skipped, :web@other, later})
      :sys.get_state(BotSignals)

      assert BotSignals.skipping_live_visits?()
      assert BotSignals.judge_no_js() == 0

      lapsed = System.system_time(:millisecond) - 1
      Manager.broadcast(@topic, {:live_visits_skipped, :web@other, lapsed})
      :sys.get_state(BotSignals)

      refute BotSignals.skipping_live_visits?()
      assert BotSignals.judge_no_js() == 1
    end

    test "a visit that started before the node had been up for 30 minutes isn't judged" do
      stop_supervised!(BotSignals)
      start_supervised!({BotSignals, started_at: hours_ago(2)})

      # Started at the node's start (setup's page) and 20 minutes after: both
      # before it had been up for 30 minutes. One 40 minutes after is judged.
      page("early", DateTime.add(hours_ago(2), 20 * 60, :second))
      judged = page("settled", DateTime.add(hours_ago(2), 40 * 60, :second))

      assert BotSignals.judge_no_js() == 1

      assert Repo.all(from(e in Event, where: e.is_bot, select: e.session_id)) == [
               judged.session_id
             ]
    end

    test "with the counters not running, nothing is judged" do
      stop_supervised!(BotSignals)

      assert BotSignals.judge_no_js() == 0
      assert flagged() == 0
    end

    test "a skipping node tells the cluster on its sweep; a node that isn't, doesn't" do
      Manager.subscribe(@topic)

      send(BotSignals, :sweep)
      :sys.get_state(BotSignals)
      refute_received {:live_visits_skipped, _, _}

      live_visits(0, 1)
      send(BotSignals, :sweep)

      assert_receive {:live_visits_skipped, from_node, until}
      assert from_node == node()
      assert until > System.system_time(:millisecond)
    end
  end
end
