defmodule PhoenixKitWebAnalytics.RetentionTest do
  use PhoenixKitWebAnalytics.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PhoenixKitWebAnalytics.Reports
  alias PhoenixKitWebAnalytics.Retention
  alias PhoenixKitWebAnalytics.Schemas.DailyBot
  alias PhoenixKitWebAnalytics.Schemas.DailyDim
  alias PhoenixKitWebAnalytics.Schemas.DailyStat
  alias PhoenixKitWebAnalytics.Schemas.Event

  describe "rollup_day/1" do
    test "aggregates one day into a single row per site" do
      date = Date.add(Date.utc_today(), -2)
      at = DateTime.new!(date, ~T[10:00:00], "Etc/UTC")
      session = UUIDv7.generate()

      insert_event(%{visitor_id: "a", session_id: session, path: "/", inserted_at: at})

      insert_event(%{
        visitor_id: "a",
        session_id: session,
        path: "/pricing",
        inserted_at: DateTime.add(at, 120, :second)
      })

      insert_event(%{visitor_id: "b", path: "/", inserted_at: at})
      insert_event(%{event_type: "event", event_name: "signup", inserted_at: at})

      assert :ok = Retention.rollup_day(date)

      assert [stat] = Repo.all(DailyStat)
      assert stat.date == date
      assert stat.site == "example.com"
      assert stat.pageviews == 3
      # A visitor is someone who viewed a page; the custom event's own
      # visitor hash doesn't count as a visit.
      assert stat.visitors == 2
      assert stat.sessions == 2
      assert stat.bounces == 1
      assert stat.events == 1
      assert stat.total_session_seconds == 120
    end

    test "is idempotent — re-running replaces rather than duplicating" do
      date = Date.add(Date.utc_today(), -2)
      insert_event(%{inserted_at: DateTime.new!(date, ~T[10:00:00], "Etc/UTC")})

      assert :ok = Retention.rollup_day(date)
      assert :ok = Retention.rollup_day(date)

      assert Repo.aggregate(DailyStat, :count) == 1
    end

    test "drops a site's row once every hit of the day is marked" do
      date = Date.add(Date.utc_today(), -2)
      insert_event(%{inserted_at: DateTime.new!(date, ~T[10:00:00], "Etc/UTC")})

      assert :ok = Retention.rollup_day(date)
      assert Repo.aggregate(DailyStat, :count) == 1

      Repo.update_all(Event, set: [is_bot: true])

      assert :ok = Retention.rollup_day(date)
      assert Repo.aggregate(DailyStat, :count) == 0
    end

    test "drops only the site whose every hit is marked, and keeps the others" do
      date = Date.add(Date.utc_today(), -2)
      at = DateTime.new!(date, ~T[10:00:00], "Etc/UTC")

      for site <- ["empty.test", "mixed.test", "whole.test", "pruned.test"] do
        insert_event(%{site: site, inserted_at: at})
      end

      insert_event(%{site: "mixed.test", path: "/other", inserted_at: at})

      assert :ok = Retention.rollup_day(date)
      assert rolled_sites() == ~w(empty.test mixed.test pruned.test whole.test)
      pruned_dims = Repo.all(from(d in DailyDim, where: d.site == "pruned.test"))
      assert pruned_dims != []

      # One site's hits are all marked now, another's only in part, a third's
      # raw events are gone.
      mark_bot(from(e in Event, where: e.site == "empty.test"))
      mark_bot(from(e in Event, where: e.site == "mixed.test" and e.path == "/other"))
      Repo.delete_all(from(e in Event, where: e.site == "pruned.test"))

      assert :ok = Retention.rollup_day(date)

      assert rolled_sites() == ~w(mixed.test pruned.test whole.test)
      assert Repo.get_by!(DailyStat, site: "mixed.test").pageviews == 1
      assert Repo.get_by!(DailyStat, site: "whole.test").pageviews == 1

      assert MapSet.new(Repo.all(from(d in DailyDim, where: d.site == "pruned.test"))) ==
               MapSet.new(pruned_dims)

      assert Repo.all(from(d in DailyDim, where: d.site == "empty.test")) == []
      assert Repo.all(from(d in DailyDim, where: d.value == "/other")) == []
    end

    test "drops the row of hits without a host once they're all marked" do
      date = Date.add(Date.utc_today(), -2)
      insert_event(%{site: nil, inserted_at: DateTime.new!(date, ~T[10:00:00], "Etc/UTC")})

      assert :ok = Retention.rollup_day(date)
      assert rolled_sites() == [""]
      assert Repo.aggregate(DailyDim, :count) > 0

      mark_bot(Event)

      assert :ok = Retention.rollup_day(date)
      assert rolled_sites() == []
      assert Repo.all(DailyDim) == []
    end

    test "keeps the rollup of a day whose raw events were pruned" do
      date = Date.add(Date.utc_today(), -2)
      insert_event(%{inserted_at: DateTime.new!(date, ~T[10:00:00], "Etc/UTC")})

      assert :ok = Retention.rollup_day(date)
      dims = Repo.all(DailyDim)
      assert dims != []
      Repo.delete_all(Event)

      assert :ok = Retention.rollup_day(date)
      assert Repo.aggregate(DailyStat, :count) == 1
      assert MapSet.new(Repo.all(DailyDim)) == MapSet.new(dims)
    end
  end

  describe "rollup_pending_days/0" do
    test "rolls up completed days and leaves today alone" do
      insert_event(%{inserted_at: days_ago(2)})
      insert_event(%{inserted_at: days_ago(1)})
      insert_event(%{inserted_at: DateTime.utc_now()})

      assert Retention.rollup_pending_days() == 2

      dates = DailyStat |> Repo.all() |> Enum.map(& &1.date)

      refute Date.utc_today() in dates
      assert Date.add(Date.utc_today(), -1) in dates
    end

    test "catching up over a backlog writes the watermark setting once, not once per day" do
      for days <- 2..6, do: insert_event(%{inserted_at: days_ago(days)})

      assert Retention.rollup_pending_days() == 5

      writes =
        Enum.count(list_activities(), fn row ->
          row.action == "setting.changed" and
            inspect(row) =~ "web_analytics_rolled_through"
        end)

      assert writes == 1
      assert {:ok, %Date{} = through} = Retention.rolled_through()
      assert through == Date.add(Date.utc_today(), -1)
    end

    test "a reset watermark leaves a rolled-up day past the retention horizon as it is" do
      enable_tracking(%{"web_analytics_retention_days" => "10"})
      old = date_ago(20)

      # Rolled up long ago from 100 views; pruning has left one of them.
      Repo.insert!(%DailyStat{date: old, site: "example.com", pageviews: 100, visitors: 40})
      insert_event(%{inserted_at: days_ago(20)})
      # A day inside the horizon is rolled up again as usual.
      insert_event(%{inserted_at: days_ago(3)})

      Retention.rollup_pending_days()

      assert Repo.get_by!(DailyStat, date: old).pageviews == 100
      assert Repo.get_by!(DailyStat, date: date_ago(3)).pageviews == 1
      assert {:ok, through} = Retention.rolled_through()
      assert through == Date.add(Date.utc_today(), -1)
    end

    test "a reset watermark keeps a rolled-up day whose raw events count fewer than its totals" do
      # Retention was 10 days when this day was half pruned; it is 365 now,
      # so the day is inside the horizon again but its raw events aren't whole.
      enable_tracking(%{"web_analytics_retention_days" => "365"})
      half = date_ago(20)

      Repo.insert!(%DailyStat{date: half, site: "example.com", pageviews: 2, visitors: 1})
      insert_event(%{inserted_at: days_ago(20)})

      # New rows at another site cannot compensate for the missing views.
      Repo.insert!(%DailyStat{date: half, site: "another.example", pageviews: 1})
      for _ <- 1..2, do: insert_event(%{site: "another.example", inserted_at: days_ago(20)})

      # A rolled-up day whose raw events are all there is rolled up again.
      whole = date_ago(5)
      Repo.insert!(%DailyStat{date: whole, site: "example.com", pageviews: 1, visitors: 1})
      insert_event(%{inserted_at: days_ago(5)})
      insert_event(%{inserted_at: days_ago(5)})

      Retention.rollup_pending_days()

      assert Repo.get_by!(DailyStat, date: half, site: "example.com").pageviews == 2
      assert Repo.get_by!(DailyStat, date: whole).pageviews == 2
    end

    test "a reset watermark writes no bot rows for a day past the retention horizon" do
      enable_tracking(%{"web_analytics_retention_days" => "10"})

      # Only bot traffic that day, so no DailyStat says how much there was.
      insert_event(%{inserted_at: days_ago(20), is_bot: true})
      insert_event(%{inserted_at: days_ago(3), is_bot: true})

      Retention.rollup_pending_days()

      assert DailyBot |> Repo.all() |> Enum.map(& &1.date) |> Enum.uniq() == [date_ago(3)]
    end

    test "a day already rolled up is not processed twice" do
      insert_event(%{inserted_at: days_ago(2)})

      assert Retention.rollup_pending_days() == 1
      assert Retention.rollup_pending_days() == 0
    end
  end

  describe "prune_old_events/0" do
    test "keeps everything when retention is 0" do
      enable_tracking(%{"web_analytics_retention_days" => "0"})
      insert_event(%{inserted_at: days_ago(400)})

      assert Retention.prune_old_events() == 0
      assert Repo.aggregate(Event, :count) == 1
    end

    test "deletes events past the horizon and keeps newer ones" do
      enable_tracking(%{"web_analytics_retention_days" => "30"})

      insert_event(%{inserted_at: days_ago(40)})
      insert_event(%{inserted_at: days_ago(35)})
      insert_event(%{inserted_at: days_ago(2)})

      # Roll up first: pruning never runs ahead of the aggregation that
      # preserves the trend line.
      Retention.rollup_pending_days()

      assert Retention.prune_old_events() == 2
      assert Repo.aggregate(Event, :count) == 1
    end

    test "does not delete days that have not been rolled up yet" do
      enable_tracking(%{"web_analytics_retention_days" => "30"})
      insert_event(%{inserted_at: days_ago(40)})

      assert Retention.prune_old_events() == 0
      assert Repo.aggregate(Event, :count) == 1
    end
  end

  describe "how long a pass may hold its connection" do
    setup do
      on_exit(fn -> Application.delete_env(:phoenix_kit_web_analytics, :rollup_timeout) end)
    end

    # On a checked-out connection the pool times the whole checkout, not each
    # query, so the deadline has to be on the checkout itself: without it the
    # repo's default 15 s cuts every pass that has a slow day in it.
    test "run/0 checks its connection out with the pass's deadline" do
      repo = PhoenixKitWebAnalytics.Test.Repo
      task = Task.async(fn -> receive(do: (:go -> Retention.run())) end)

      :erlang.trace_pattern({repo, :checkout, 2}, true, [])
      :erlang.trace(task.pid, true, [:call])
      on_exit(fn -> :erlang.trace_pattern({repo, :checkout, 2}, false, []) end)

      send(task.pid, :go)
      assert %{rolled_up: 0, pruned: 0} = Task.await(task, 30_000)

      assert_received {:trace, _pid, :call, {^repo, :checkout, [_pass, options]}}
      assert options == Retention.pass_options()
      assert options[:timeout] >= :timer.hours(1)
    end

    test "is the hour between passes, or rollup_timeout when that is longer" do
      assert Retention.pass_options() == [timeout: :timer.hours(1)]

      Application.put_env(:phoenix_kit_web_analytics, :rollup_timeout, :timer.hours(3))
      assert Retention.pass_options() == [timeout: :timer.hours(3)]

      for unusable <- [0, -5, "7200000", nil, :infinity] do
        Application.put_env(:phoenix_kit_web_analytics, :rollup_timeout, unusable)
        assert Retention.pass_options() == [timeout: :timer.hours(1)]
      end
    end
  end

  describe "run/0" do
    test "rolls up and prunes in one pass, and the trend survives the prune" do
      enable_tracking(%{"web_analytics_retention_days" => "10"})

      old_day = days_ago(20)
      insert_event(%{inserted_at: old_day})
      insert_event(%{inserted_at: old_day})
      insert_event(%{inserted_at: days_ago(1)})

      # One pass does both: rollup runs first, which is what then allows the
      # prune in the same pass to touch the now-aggregated day.
      result = Retention.run()

      assert result.rolled_up == 2
      assert result.pruned == 2
      assert Repo.aggregate(Event, :count) == 1

      # The raw rows for the old day are gone, but its page views still appear
      # in the daily series via the rollup.
      series = Reports.daily_timeseries(Reports.filter(period: "30d"))
      old_date = DateTime.to_date(old_day)

      assert %{pageviews: 2, source: :rollup} =
               Enum.find(series, &(&1.date == old_date))
    end

    test "drops cached reports, so the next read sees the pass's rollups" do
      unless Process.whereis(PhoenixKitWebAnalytics.ReportCache),
        do: start_supervised!(PhoenixKitWebAnalytics.ReportCache)

      PhoenixKitWebAnalytics.ReportCache.fetch(:before_pass, fn -> :old end, 60_000)
      Retention.run()

      assert PhoenixKitWebAnalytics.ReportCache.fetch(:before_pass, fn -> :new end, 60_000) ==
               :new
    end

    test "skips while another pass (another node, or Run now) holds the lock" do
      enable_tracking(%{"web_analytics_retention_days" => "10"})
      insert_event(%{inserted_at: days_ago(20)})

      # The lock is per database session, so hold it from a connection of
      # its own — as another node would.
      config = Repo.config()

      {:ok, other} =
        Postgrex.start_link(
          Keyword.take(config, [:hostname, :port, :username, :password, :database])
        )

      Postgrex.query!(other, "SELECT pg_advisory_lock(hashtext($1))", [
        "phoenix_kit_web_analytics:retention"
      ])

      assert Retention.run() == %{rolled_up: 0, pruned: 0}
      assert Repo.aggregate(Event, :count) == 1

      # Released explicitly before the connection closes: behind a
      # connection pooler, closing the client leaves the server session —
      # and the lock — alive for every later test.
      Postgrex.query!(other, "SELECT pg_advisory_unlock(hashtext($1))", [
        "phoenix_kit_web_analytics:retention"
      ])

      GenServer.stop(other)
      assert %{rolled_up: 1, pruned: 1} = Retention.run()
    end
  end

  # ── watermark ───────────────────────────────────────────────────────────────

  defp yesterday, do: Date.add(Date.utc_today(), -1)
  defp date_ago(days), do: Date.add(Date.utc_today(), -days)

  defp set_watermark(%Date{} = date) do
    {:ok, _} =
      PhoenixKit.Settings.update_setting_with_module(
        "web_analytics_rolled_through",
        Date.to_iso8601(date),
        "web_analytics"
      )

    clear_settings_cache()
  end

  defp stat_dates, do: DailyStat |> Repo.all() |> Enum.map(& &1.date) |> Enum.sort(Date)

  describe "the watermark" do
    test "is nil before anything was rolled up" do
      assert Retention.rolled_through() == {:ok, nil}
    end

    # Found in review: core's get_setting/2 answers nil for a failed read, so
    # an unreadable watermark read as "nothing rolled up yet".
    test "an unreadable watermark is :error, not nil" do
      # Undone with the test's transaction, and at once after the read.
      Repo.query!("ALTER TABLE phoenix_kit_settings RENAME TO phoenix_kit_settings_away")

      try do
        ExUnit.CaptureLog.capture_log(fn -> assert Retention.rolled_through() == :error end)
      after
        Repo.query!("ALTER TABLE phoenix_kit_settings_away RENAME TO phoenix_kit_settings")
      end
    end

    test "reaches yesterday after rollup_pending_days/0" do
      insert_event(%{inserted_at: days_ago(3)})

      Retention.rollup_pending_days()

      assert Retention.rolled_through() == {:ok, yesterday()}
    end

    # REGRESSION: a backlog longer than two passes used to stop rolling.
    test "history longer than 120 days keeps rolling until yesterday" do
      event_days = Enum.to_list(200..10//-10) ++ [1]
      Enum.each(event_days, &insert_event(%{inserted_at: days_ago(&1)}))

      {passes, total} =
        Enum.reduce_while(1..10, {0, 0}, fn pass, {_passes, total} ->
          total = total + Retention.rollup_pending_days()

          if Retention.rolled_through() == {:ok, yesterday()},
            do: {:halt, {pass, total}},
            else: {:cont, {pass, total}}
        end)

      assert Retention.rolled_through() == {:ok, yesterday()}
      # 200 days at 60 per pass is four passes, not more.
      assert passes == 4
      assert total == length(event_days)

      expected = event_days |> Enum.map(&date_ago/1) |> Enum.sort(Date)
      assert stat_dates() == expected
      assert yesterday() in stat_dates()
    end

    test "a single pass handles at most 60 days" do
      insert_event(%{inserted_at: days_ago(100)})
      insert_event(%{inserted_at: days_ago(1)})

      assert Retention.rollup_pending_days() == 1
      assert Retention.rolled_through() == {:ok, date_ago(100 - 59)}
      refute yesterday() in stat_dates()
    end

    test "empty days advance the watermark but create no rows and aren't counted" do
      insert_event(%{inserted_at: days_ago(6)})
      insert_event(%{inserted_at: days_ago(3)})

      assert Retention.rollup_pending_days() == 2
      assert Retention.rolled_through() == {:ok, yesterday()}
      assert stat_dates() == [date_ago(6), date_ago(3)]
    end

    test "a stored watermark is resumed from, not recomputed from the oldest event" do
      insert_event(%{inserted_at: days_ago(10)})
      insert_event(%{inserted_at: days_ago(4)})
      set_watermark(date_ago(5))

      assert Retention.rollup_pending_days() == 1
      assert stat_dates() == [date_ago(4)]
    end
  end

  describe "prune and the watermark" do
    test "never deletes past the watermark, and does once it has been rolled up" do
      enable_tracking(%{"web_analytics_retention_days" => "30"})
      insert_event(%{inserted_at: days_ago(40)})
      set_watermark(date_ago(45))

      assert Retention.prune_old_events() == 0
      assert Repo.aggregate(Event, :count) == 1

      Retention.rollup_pending_days()

      assert Retention.prune_old_events() == 1
      assert Repo.aggregate(Event, :count) == 0
      assert [_] = Repo.all(DailyStat)
    end

    test "does nothing when the watermark was never written, even if a rollup row exists" do
      enable_tracking(%{"web_analytics_retention_days" => "30"})
      insert_event(%{inserted_at: days_ago(40)})
      # The day's aggregate exists, but no watermark says the chain is complete.
      assert :ok = Retention.rollup_day(date_ago(40))

      assert Retention.rolled_through() == {:ok, nil}
      assert Retention.prune_old_events() == 0
      assert Repo.aggregate(Event, :count) == 1
    end

    test "an unparseable watermark deletes nothing" do
      enable_tracking(%{"web_analytics_retention_days" => "30"})
      insert_event(%{inserted_at: days_ago(40)})

      {:ok, _} =
        PhoenixKit.Settings.update_setting_with_module(
          "web_analytics_rolled_through",
          "garbage",
          "web_analytics"
        )

      clear_settings_cache()

      assert Retention.rolled_through() == {:ok, nil}
      assert Retention.prune_old_events() == 0
      assert Repo.aggregate(Event, :count) == 1
    end
  end

  describe "re-rolling recent days" do
    # Passes in the first hours after midnight, while yesterday settles.
    defp early_today(hour \\ 0),
      do: DateTime.new!(Date.utc_today(), Time.new!(hour, 30, 0), "Etc/UTC")

    test "a late event in yesterday is picked up by the next pass" do
      insert_event(%{inserted_at: days_ago(2)})
      insert_event(%{inserted_at: days_ago(1)})

      assert Retention.rollup_pending_days(early_today()) == 2
      assert %{pageviews: 1} = Repo.get_by!(DailyStat, date: yesterday())

      # A hit written as midnight passed lands in yesterday after its rollup.
      insert_event(%{inserted_at: days_ago(1)})

      assert Retention.rollup_pending_days(early_today(1)) == 0
      assert %{pageviews: 2} = Repo.get_by!(DailyStat, date: yesterday())

      # Still at four in the morning: a visit from yesterday's last hours made
      # only of client-script pages gets its no-JavaScript verdict that late.
      insert_event(%{inserted_at: days_ago(1)})
      assert Retention.rollup_pending_days(early_today(4)) == 0
      assert %{pageviews: 3} = Repo.get_by!(DailyStat, date: yesterday())
    end

    test "a settled day is not re-rolled" do
      insert_event(%{inserted_at: days_ago(1)})
      assert Retention.rollup_pending_days(early_today()) == 1

      insert_event(%{inserted_at: days_ago(1)})

      # Hours after midnight the day is final: re-reading a whole day of raw
      # events every hour would cost more than a hit this late is worth.
      assert Retention.rollup_pending_days(early_today(5)) == 0
      assert %{pageviews: 1} = Repo.get_by!(DailyStat, date: yesterday())
    end

    # Regression, fixed in lib/phoenix_kit_web_analytics/retention.ex:280-285:
    # `reroll_recent/2` only re-rolls days that already have a DailyStat row
    # (`day_has_rows?/1`). If yesterday had no traffic when it was first rolled
    # up, a late hit that lands in it afterwards is never aggregated, and the
    # watermark is already past it — so the day stays missing from the trend
    # line and its raw row is later pruned without a rollup.
    test "a late event in a previously empty yesterday is picked up by the next pass" do
      insert_event(%{inserted_at: days_ago(2)})

      assert Retention.rollup_pending_days(early_today()) == 1
      assert Retention.rolled_through() == {:ok, yesterday()}
      refute yesterday() in stat_dates()

      insert_event(%{inserted_at: days_ago(1)})
      Retention.rollup_pending_days(early_today(1))

      assert %{pageviews: 1} = Repo.get_by!(DailyStat, date: yesterday())
    end
  end

  describe "breakdown size per day" do
    test "Dimensions.aggregate/3 keeps the most visited values under a limit" do
      at = days_ago(2)
      for _ <- 1..3, do: insert_event(%{path: "/popular", inserted_at: at})
      for _ <- 1..2, do: insert_event(%{path: "/second", inserted_at: at})
      insert_event(%{path: "/tail", inserted_at: at})

      rows =
        Event
        |> PhoenixKitWebAnalytics.Dimensions.aggregate("page", limit: 2)
        |> Repo.all()

      assert Enum.map(rows, & &1.value) == ["/popular", "/second"]
    end
  end

  describe "backfill_session_starts/0" do
    test "marks the first hit of every unmarked session, in batches, then stops" do
      a = UUIDv7.generate()
      b = UUIDv7.generate()
      at = days_ago(3)

      first_a = insert_event(%{session_id: a, inserted_at: at})
      insert_event(%{session_id: a, inserted_at: DateTime.add(at, 60, :second)})
      first_b = insert_event(%{session_id: b, inserted_at: DateTime.add(at, 30, :second)})

      # As a table from before V3 would be.
      Repo.update_all(Event, set: [session_start: false])

      assert Retention.backfill_session_starts() == 2

      marked = from(e in Event, where: e.session_start, select: e.uuid) |> Repo.all()
      assert Enum.sort(marked) == Enum.sort([first_a.uuid, first_b.uuid])

      # Finished: later calls don't walk the table again.
      assert PhoenixKit.Settings.get_setting("web_analytics_session_starts_backfilled") ==
               "done"

      Repo.update_all(Event, set: [session_start: false])
      assert Retention.backfill_session_starts() == 0
    end

    test "an API request is never marked as a visit's start" do
      api = insert_event(%{session_id: UUIDv7.generate(), event_type: "api", event_name: "POST"})
      Repo.update_all(Event, set: [session_start: false])

      assert Retention.backfill_session_starts() == 0
      refute Repo.get!(Event, api.uuid).session_start
    end
  end

  describe "rollup_day/1 counting rules" do
    setup do
      date = Date.add(Date.utc_today(), -2)
      %{date: date, at: DateTime.new!(date, ~T[10:00:00], "Etc/UTC")}
    end

    test "visitors are counted among page views only", %{date: date, at: at} do
      insert_event(%{visitor_id: "viewer", inserted_at: at})

      insert_event(%{
        visitor_id: "clicker",
        event_type: "interaction",
        event_name: "click",
        inserted_at: at
      })

      insert_event(%{visitor_id: "leaver", event_type: "leave", inserted_at: at})

      assert :ok = Retention.rollup_day(date)
      assert %{visitors: 1, pageviews: 1, events: 0} = Repo.one!(DailyStat)
    end

    test "a session made only of events is not a session", %{date: date, at: at} do
      insert_event(%{inserted_at: at})

      events_only = UUIDv7.generate()

      insert_event(%{
        session_id: events_only,
        event_type: "event",
        event_name: "signup",
        inserted_at: at
      })

      insert_event(%{
        session_id: events_only,
        event_type: "event",
        event_name: "purchase",
        inserted_at: DateTime.add(at, 600, :second)
      })

      assert :ok = Retention.rollup_day(date)

      stat = Repo.one!(DailyStat)
      assert stat.sessions == 1
      assert stat.bounces == 1
      assert stat.events == 2
      # The event-only session's 600 seconds must not be counted.
      assert stat.total_session_seconds == 0
    end

    test "session seconds include a trailing leave", %{date: date, at: at} do
      session = UUIDv7.generate()
      insert_event(%{session_id: session, inserted_at: at})

      insert_event(%{
        session_id: session,
        event_type: "leave",
        engaged_ms: 180_000,
        inserted_at: DateTime.add(at, 180, :second)
      })

      assert :ok = Retention.rollup_day(date)

      assert %{sessions: 1, bounces: 1, total_session_seconds: 180, pageviews: 1} =
               Repo.one!(DailyStat)
    end

    test "only that UTC day's events are counted", %{date: date} do
      insert_event(%{inserted_at: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")})
      insert_event(%{inserted_at: DateTime.new!(date, ~T[23:59:59], "Etc/UTC")})
      insert_event(%{inserted_at: DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")})

      assert :ok = Retention.rollup_day(date)
      assert %{pageviews: 2} = Repo.one!(DailyStat)
    end
  end

  describe "the pass's statement bound" do
    import ExUnit.CaptureLog

    setup do
      previous = Application.get_env(:phoenix_kit_web_analytics, :rollup_timeout)
      Application.put_env(:phoenix_kit_web_analytics, :rollup_timeout, 200)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:phoenix_kit_web_analytics, :rollup_timeout, previous),
          else: Application.delete_env(:phoenix_kit_web_analytics, :rollup_timeout)
      end)
    end

    test "statement_timeout is rollup_timeout inside the pass and restored after" do
      %{rows: [[before]]} = Repo.query!("SHOW statement_timeout")

      inside =
        Retention.with_statement_timeout(fn ->
          %{rows: [[value]]} = Repo.query!("SHOW statement_timeout")
          value
        end)

      assert inside == "200ms"
      assert %{rows: [[^before]]} = Repo.query!("SHOW statement_timeout")
    end

    test "a statement running past rollup_timeout is cancelled" do
      # Inside the test's sandbox transaction the cancel aborts the savepoint
      # (outside a transaction, as in a real pass, the session carries on).
      capture_log(fn ->
        Repo.transaction(fn ->
          send(
            self(),
            {:result,
             Retention.with_statement_timeout(fn -> Repo.query("SELECT pg_sleep(3)") end)}
          )
        end)
      end)

      assert_received {:result, {:error, %Postgrex.Error{postgres: %{code: :query_canceled}}}}
    end
  end

  describe "quietly/2" do
    import ExUnit.CaptureLog

    test "a raising or exiting cleanup step is logged, not raised" do
      log =
        capture_log(fn ->
          assert :ok = Retention.quietly("unlock", fn -> raise "connection closed" end)
          assert :ok = Retention.quietly("unlock", fn -> exit(:killed) end)
        end)

      assert log =~ "unlock failed: connection closed"
      assert log =~ ":killed"
    end
  end

  describe "the ages and the switch, as Config reads them" do
    alias PhoenixKitWebAnalytics.Config

    test "automatic deletion is off unless an operator switched it on" do
      refute Config.auto_prune?()
      enable_tracking(%{"web_analytics_retention_days" => "365"})
      refute Config.auto_prune?()
      enable_tracking(%{"web_analytics_auto_prune" => "true"})
      assert Config.auto_prune?()
    end

    test "0 days keeps recordings forever, and a negative age deletes nothing" do
      enable_tracking(%{"web_analytics_recording_retention_days" => "0"})
      assert Config.recording_retention_days() == 0

      enable_tracking(%{
        "web_analytics_recording_retention_days" => "-5",
        "web_analytics_retention_days" => "-5"
      })

      assert Config.recording_retention_days() == 0
      assert Config.retention_days() == 0
    end
  end

  describe "the hourly pass (scheduled_pass/0)" do
    # An install upgraded from a version that pruned by default: the ages
    # are stored (any save of the settings form wrote them) and old data of
    # every kind is past them.
    setup do
      old_event = insert_event(%{inserted_at: days_ago(400)})
      profile = insert_profile(usec(days_ago(400)))
      recording = insert_recording(usec(days_ago(40)))

      {:ok, event: old_event, profile: profile, recording: recording}
    end

    test "with automatic deletion never switched on, deletes nothing (the stored ages are not consent)",
         ctx do
      enable_tracking(%{
        "web_analytics_retention_days" => "365",
        "web_analytics_recording_retention_days" => "30"
      })

      assert %{rolled_up: rolled_up, pruned: 0} = Retention.scheduled_pass()
      # The rollup still runs while tracking is on.
      assert rolled_up > 0
      assert_all_kept(ctx)
    end

    test "with automatic deletion and tracking both off, does nothing", ctx do
      put_settings(%{"web_analytics_retention_days" => "365"})

      assert Retention.scheduled_pass() == nil
      assert Repo.aggregate(DailyStat, :count) == 0
      assert_all_kept(ctx)
    end

    test "with automatic deletion on, prunes by the ages", ctx do
      enable_tracking(%{
        "web_analytics_auto_prune" => "true",
        "web_analytics_retention_days" => "365",
        "web_analytics_recording_retention_days" => "30"
      })

      assert %{pruned: 1} = Retention.scheduled_pass()
      assert_all_deleted(ctx)
    end

    test "with automatic deletion on, prunes while tracking is off, its rollup included", ctx do
      put_settings(%{
        "web_analytics_auto_prune" => "true",
        "web_analytics_retention_days" => "365",
        "web_analytics_recording_retention_days" => "30"
      })

      refute PhoenixKitWebAnalytics.Config.enabled?()
      # Nothing was rolled up yet: without the pass's own rollup the event
      # would stay behind the watermark.
      assert %{rolled_up: rolled_up, pruned: 1} = Retention.scheduled_pass()
      assert rolled_up > 0
      assert_all_deleted(ctx)
    end

    test "0 days keeps recordings (and raw events) forever, with automatic deletion on", ctx do
      enable_tracking(%{
        "web_analytics_auto_prune" => "true",
        "web_analytics_retention_days" => "0",
        "web_analytics_recording_retention_days" => "0"
      })

      assert %{pruned: 0} = Retention.scheduled_pass()
      assert_all_kept(ctx)
    end

    test "Roll up & prune now (run/0) prunes with automatic deletion off", ctx do
      enable_tracking(%{
        "web_analytics_retention_days" => "365",
        "web_analytics_recording_retention_days" => "30"
      })

      refute PhoenixKitWebAnalytics.Config.auto_prune?()
      assert %{pruned: 1} = Retention.run()
      assert_all_deleted(ctx)
    end
  end

  describe "the GenServer" do
    test "an unknown message is ignored without crashing" do
      assert {:noreply, %{some: :state}} = Retention.handle_info(:unexpected, %{some: :state})
      assert {:noreply, %{}} = Retention.handle_info({:weird, make_ref()}, %{})
    end

    test "a running process survives an unknown message" do
      pid =
        case Process.whereis(Retention) do
          nil -> start_supervised!(Retention)
          pid -> pid
        end

      send(pid, :unexpected)
      # A synchronous probe: :sys.get_state returns only after the message
      # above has been handled.
      assert :sys.get_state(pid) == %{}
      assert Process.alive?(pid)
    end
  end

  defp usec(%DateTime{} = at), do: %{at | microsecond: {0, 6}}

  defp insert_profile(last_seen_at) do
    Repo.insert!(%PhoenixKitWebAnalytics.Schemas.VisitorProfile{
      visitor_id: "profile-#{System.unique_integer([:positive])}",
      last_seen_at: last_seen_at
    })
  end

  defp insert_recording(inserted_at) do
    Repo.insert!(%PhoenixKitWebAnalytics.Schemas.Recording{
      session_id: Ecto.UUID.generate(),
      page_key: "page#{System.unique_integer([:positive])}",
      seq: 0,
      path: "/",
      frames: %{},
      inserted_at: inserted_at
    })
  end

  defp put_settings(settings) do
    Enum.each(settings, fn {key, value} ->
      PhoenixKit.Settings.update_setting_with_module(key, value, "web_analytics")
    end)

    clear_settings_cache()
  end

  defp assert_all_kept(%{event: event, profile: profile, recording: recording}) do
    assert Repo.get(Event, event.uuid)
    assert Repo.get(PhoenixKitWebAnalytics.Schemas.VisitorProfile, profile.uuid)
    assert Repo.get(PhoenixKitWebAnalytics.Schemas.Recording, recording.uuid)
  end

  defp assert_all_deleted(%{event: event, profile: profile, recording: recording}) do
    refute Repo.get(Event, event.uuid)
    refute Repo.get(PhoenixKitWebAnalytics.Schemas.VisitorProfile, profile.uuid)
    refute Repo.get(PhoenixKitWebAnalytics.Schemas.Recording, recording.uuid)
  end

  defp rolled_sites,
    do: from(s in DailyStat, select: s.site, order_by: s.site) |> Repo.all()

  defp mark_bot(query), do: Repo.update_all(query, set: [is_bot: true])
end
