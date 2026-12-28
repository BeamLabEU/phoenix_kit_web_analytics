defmodule PhoenixKitWebAnalytics.BotsMarkingTest do
  @moduledoc """
  Marking bots by hand: `Bots.mark/3` flags stored events and rebuilds the
  days they were rolled up in; `Bots.judge_no_js/3` runs the no-JavaScript
  judgement over a past period.
  """

  use PhoenixKitWebAnalytics.DataCase, async: false

  import Ecto.Query

  alias PhoenixKitWebAnalytics.Bots
  alias PhoenixKitWebAnalytics.BotSignals
  alias PhoenixKitWebAnalytics.Retention
  alias PhoenixKitWebAnalytics.Schemas.DailyBot
  alias PhoenixKitWebAnalytics.Schemas.DailyStat
  alias PhoenixKitWebAnalytics.Schemas.Event
  alias PhoenixKitWebAnalytics.Test.Repo

  setup do
    enable_tracking()
    :ok
  end

  defp day(days_back), do: Date.add(Date.utc_today(), -days_back)
  defp at(days_back), do: DateTime.new!(day(days_back), ~T[10:00:00], "Etc/UTC")

  defp pageviews(date) do
    Repo.one(from(s in DailyStat, where: s.date == ^date, select: s.pageviews)) || 0
  end

  defp bot_rows(date) do
    Repo.all(
      from(b in DailyBot,
        where: b.date == ^date and b.reason != "*",
        order_by: b.reason,
        select: {b.reason, b.pageviews}
      )
    )
  end

  describe "mark/3" do
    test "flags a visitor's events, rebuilds the rolled-up day and logs it" do
      for n <- 1..3,
          do: insert_event(%{visitor_id: "scraper", path: "/p#{n}", inserted_at: at(2)})

      insert_event(%{visitor_id: "person", inserted_at: at(2)})

      assert :ok = Retention.rollup_day(day(2))
      assert pageviews(day(2)) == 4

      assert {:ok, %{events: 3, days: [d], rebuilt: [d], skipped: [], failed: []}} =
               Bots.mark(["scraper"], "Scraper", note: "blocked at the firewall")

      assert d == day(2)

      assert Repo.all(
               from(e in Event,
                 where: e.visitor_id == "scraper",
                 select: {e.is_bot, e.metadata["bot"]}
               )
             ) == List.duplicate({true, "scraper"}, 3)

      refute Repo.one(from(e in Event, where: e.visitor_id == "person", select: e.is_bot))

      # The day was rolled up before the mark: its totals no longer count the
      # scraper, and the bot rollup names it.
      assert pageviews(day(2)) == 1
      assert bot_rows(day(2)) == [{"scraper", 3}]

      assert_activity_logged("bots.marked",
        metadata_has: %{"reason" => "scraper", "events" => 3, "note" => "blocked at the firewall"}
      )
    end

    test "marking again changes nothing, and a dry run changes nothing at all" do
      insert_event(%{visitor_id: "v", inserted_at: at(1)})
      insert_event(%{visitor_id: "person", inserted_at: at(1)})
      assert :ok = Retention.rollup_day(day(1))

      assert {:ok, %{events: 1, days: [_], dry_run: true}} =
               Bots.mark(["v"], "scraper", dry_run: true)

      refute Repo.one(from(e in Event, where: e.visitor_id == "v", select: e.is_bot))
      # A dry run logs nothing either: it changed nothing.
      refute_activity_logged("bots.marked")

      assert {:ok, %{events: 1}} = Bots.mark(["v"], "scraper")
      # Nothing left to mark; the day is rolled up again all the same, so a
      # run whose rebuild failed is repaired by running it again.
      assert {:ok, %{events: 0, rebuilt: [_]}} = Bots.mark(["v"], "scraper")
    end

    test "running it again repairs a day whose rebuild failed" do
      insert_event(%{visitor_id: "v", inserted_at: at(1)})
      insert_event(%{visitor_id: "person", inserted_at: at(1)})
      assert :ok = Retention.rollup_day(day(1))

      # What a run leaves when it marked the events but not the rollup.
      Repo.update_all(from(e in Event, where: e.visitor_id == "v"),
        set: [is_bot: true, metadata: %{"bot" => "scraper", "bot_manual" => true}]
      )

      assert {:ok, %{events: 0, rebuilt: [_], skipped: []}} = Bots.mark(["v"], "scraper")
      assert pageviews(day(1)) == 1
      assert bot_rows(day(1)) == [{"scraper", 1}]

      # And the same for taking the mark back.
      Repo.update_all(from(e in Event, where: e.visitor_id == "v"),
        set: [is_bot: false, metadata: %{}]
      )

      assert {:ok, %{events: 0, rebuilt: [_], skipped: []}} = Bots.unmark(["v"], "scraper")
      assert pageviews(day(1)) == 2
      assert bot_rows(day(1)) == []
    end

    test "a day pruned after its bots were marked keeps its rollup" do
      insert_event(%{visitor_id: "v", inserted_at: at(5)})
      gone = insert_event(%{visitor_id: "x", inserted_at: at(5)})
      insert_event(%{visitor_id: "person", inserted_at: at(5)})
      assert :ok = Retention.rollup_day(day(5))
      assert {:ok, %{rebuilt: [_]}} = Bots.mark(["v"], "scraper")
      Repo.delete_all(from(e in Event, where: e.uuid == ^gone.uuid))

      # The marked rows still in the table must not hide the missing one.
      assert {:ok, %{rebuilt: [], skipped: [_]}} = Bots.mark(["person"], "scraper")
      assert pageviews(day(5)) == 2
    end

    test "takes visits, or any query over the events, within a time range" do
      a = insert_event(%{visitor_id: "a", path: "/feed", inserted_at: at(3)})
      insert_event(%{visitor_id: "b", path: "/feed", inserted_at: at(1)})
      insert_event(%{visitor_id: "c", path: "/", inserted_at: at(1)})

      assert {:ok, %{events: 1}} = Bots.mark({:sessions, [a.session_id]}, "scraper")

      query = from(e in Event, where: e.path == "/feed", order_by: e.inserted_at, select: e.path)

      assert {:ok, %{events: 1, days: [d]}} =
               Bots.mark(query, "feed_reader", from: day(2), to: DateTime.utc_now())

      assert d == day(1)

      assert Repo.all(
               from(e in Event, order_by: e.visitor_id, select: {e.visitor_id, e.metadata["bot"]})
             ) == [{"a", "scraper"}, {"b", "feed_reader"}, {"c", nil}]
    end

    test "refuses a reason that couldn't be counted, and a target it can't read" do
      insert_event(%{visitor_id: "v", inserted_at: at(1)})

      assert {:error, :invalid_reason} = Bots.mark(["v"], "a scraper!")
      assert {:error, :invalid_reason} = Bots.mark(["v"], "user_agent")
      # The rules' own names are the rules' to give: a hand-made "no_js"
      # would be lifted by the visitor's next click.
      assert {:error, :invalid_reason} = Bots.mark(["v"], "no_js")
      assert {:error, :invalid_reason} = Bots.mark(["v"], String.duplicate("x", 21))
      # A bot-score reason would add its weight to the profile's score.
      assert {:error, :invalid_reason} = Bots.mark(["v"], "declared_bot")
      assert {:error, :invalid_target} = Bots.mark({:sessions, ["not-a-uuid"]}, "scraper")
      assert {:error, :invalid_target} = Bots.mark(from(p in "other_table"), "scraper")
      assert {:error, :invalid_target} = Bots.mark(:nope, "scraper")
      # A bound that isn't a time must not turn into no bound.
      assert {:error, :invalid_period} = Bots.mark(["v"], "scraper", from: "2026-12-20")

      refute Repo.one(from(e in Event, select: e.is_bot))
    end

    test "a query the database refuses raises its own error, not :invalid_target" do
      insert_event(%{visitor_id: "v", inserted_at: at(2)})

      broken =
        from(e in Event, where: fragment("1 / (length(?) - length(?)) = 1", e.path, e.path))

      assert_raise Postgrex.Error, ~r/division/, fn -> Bots.mark(broken, "scraper") end
    end

    test "a query takes the whole visits it touches" do
      first = insert_event(%{visitor_id: "v", path: "/", inserted_at: at(1)})

      insert_event(%{
        visitor_id: "v",
        session_id: first.session_id,
        path: "/feed",
        inserted_at: DateTime.add(at(1), 60, :second)
      })

      assert {:ok, %{events: 2}} =
               Bots.mark(from(e in Event, where: e.path == "/feed"), "scraper")
    end

    test "a day the passes haven't rolled up yet is left to them" do
      insert_event(%{visitor_id: "v", inserted_at: at(2)})

      assert {:ok, %{events: 1, days: [_], rebuilt: [], skipped: []}} =
               Bots.mark(["v"], "scraper")

      # No rollup rows were made early: the pass rolls the day up later.
      assert pageviews(day(2)) == 0
      assert bot_rows(day(2)) == []
    end

    test "a query runs as written: its order and limit pick the visits" do
      older = insert_event(%{visitor_id: "a", path: "/feed", inserted_at: at(2)})
      newer = insert_event(%{visitor_id: "b", path: "/feed", inserted_at: at(1)})

      newest_feed =
        from(e in Event, where: e.path == "/feed", order_by: [desc: e.inserted_at], limit: 1)

      assert {:ok, %{events: 1}} = Bots.mark(newest_feed, "scraper")

      assert Repo.all(from(e in Event, where: e.is_bot, select: e.session_id)) == [
               newer.session_id
             ]

      refute older.session_id in Repo.all(from(e in Event, where: e.is_bot, select: e.session_id))
    end

    test "a visit marked across midnight is marked whole, though the query names one day" do
      first = insert_event(%{visitor_id: "v", path: "/feed", inserted_at: at(2)})

      insert_event(%{
        visitor_id: "v",
        session_id: first.session_id,
        path: "/",
        inserted_at: DateTime.add(at(2), 86_400, :second)
      })

      query = from(e in Event, where: e.path == "/feed" and not e.is_bot)
      assert {:ok, %{events: 2, days: [_, _]}} = Bots.mark(query, "scraper")
    end

    test "unmark/3 works on rows with no device type, and keeps a reason another visit still has" do
      one = insert_event(%{visitor_id: "v", device_type: nil, inserted_at: at(2)})
      two = insert_event(%{visitor_id: "v", device_type: nil, inserted_at: at(1)})

      Repo.insert!(%PhoenixKitWebAnalytics.Schemas.VisitorProfile{
        visitor_id: "v",
        last_seen_at: DateTime.utc_now()
      })

      assert {:ok, %{events: 2}} = Bots.mark(["v"], "scraper")
      assert {:ok, %{events: 1}} = Bots.unmark({:sessions, [one.session_id]}, "scraper")
      refute Repo.one(from(e in Event, where: e.session_id == ^one.session_id, select: e.is_bot))
      assert Repo.one(from(e in Event, where: e.session_id == ^two.session_id, select: e.is_bot))

      assert ["scraper"] =
               Repo.one(
                 from(p in PhoenixKitWebAnalytics.Schemas.VisitorProfile,
                   where: p.visitor_id == "v",
                   select: p.bot_reasons
                 )
               )
    end

    test "the visit's later hits keep the mark, and unmark/3 takes it back" do
      chrome =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

      hit = %{path: "/", site: "example.com", ip: {203, 0, 113, 7}, user_agent: chrome}
      assert {:ok, first} = PhoenixKitWebAnalytics.Collector.track(hit)

      assert {:ok, %{events: 1}} = Bots.mark({:sessions, [first.session_id]}, "scraper")

      assert {:ok, later} = PhoenixKitWebAnalytics.Collector.track(%{hit | path: "/next"})
      assert later.session_id == first.session_id
      assert later.is_bot
      assert later.metadata["bot"] == "scraper"

      # A custom event's props can't claim a hand-made mark.
      assert {:ok, other} =
               PhoenixKitWebAnalytics.Collector.track(
                 Map.merge(hit, %{
                   ip: {203, 0, 113, 8},
                   event_type: "event",
                   event_name: "x",
                   metadata: %{"bot_manual" => true, "bot" => "scraper"}
                 })
               )

      refute other.is_bot
      refute Map.has_key?(other.metadata, "bot_manual")

      assert {:ok, %{events: 2}} = Bots.unmark({:sessions, [first.session_id]}, "scraper")

      assert Repo.all(
               from(e in Event,
                 where: e.session_id == ^first.session_id,
                 select: {e.is_bot, e.metadata["bot"]}
               )
             ) == [{false, nil}, {false, nil}]

      assert_activity_logged("bots.unmarked", metadata_has: %{"events" => 2})
    end

    test "unmark/3 never lifts a rule's verdict" do
      insert_event(%{
        visitor_id: "v",
        is_bot: true,
        metadata: %{"bot" => "crawler"},
        inserted_at: at(1)
      })

      assert {:ok, %{events: 0}} = Bots.unmark(["v"], "crawler")
      assert Repo.one(from(e in Event, select: e.is_bot))
    end

    test "a day pruned under a shorter retention keeps its rollup" do
      # Rolled up with three page views, two of which have since been pruned.
      insert_event(%{visitor_id: "v", inserted_at: at(5)})
      insert_event(%{visitor_id: "w", inserted_at: at(5)})
      gone = insert_event(%{visitor_id: "x", inserted_at: at(5)})
      gone2 = insert_event(%{visitor_id: "y", inserted_at: at(5)})
      assert :ok = Retention.rollup_day(day(5))
      Repo.delete_all(from(e in Event, where: e.uuid in ^[gone.uuid, gone2.uuid]))

      assert {:ok, %{events: 1, rebuilt: [], skipped: [d]}} = Bots.mark(["v"], "scraper")
      assert d == day(5)
      assert pageviews(day(5)) == 4
    end

    test "today needs no rebuild, and a day past the retention horizon keeps its rollup" do
      enable_tracking(%{"web_analytics_retention_days" => "30"})
      insert_event(%{visitor_id: "v", inserted_at: DateTime.utc_now()})
      insert_event(%{visitor_id: "v", inserted_at: at(40)})
      insert_event(%{visitor_id: "w", inserted_at: at(40)})
      assert :ok = Retention.rollup_day(day(40))

      assert {:ok, %{events: 2, rebuilt: [], skipped: skipped}} = Bots.mark(["v"], "scraper")
      # Today isn't listed: it needs no rebuild.
      assert skipped == [day(40)]

      assert pageviews(day(40)) == 2
    end
  end

  describe "judge_no_js/3" do
    setup do
      start_supervised!({BotSignals, started_at: DateTime.utc_now()})
      :sys.get_state(BotSignals)
      :ok
    end

    test "judges visits from before the node started, which the hourly pass leaves alone" do
      scraper =
        insert_event(%{visitor_id: "scraper", metadata: %{"lv" => true}, inserted_at: at(2)})

      insert_event(%{visitor_id: "person", metadata: %{"lv" => true}, inserted_at: at(2)})

      insert_event(%{
        visitor_id: "person",
        event_type: "leave",
        metadata: %{"source" => "live_presence"},
        inserted_at: DateTime.add(at(2), 5, :second)
      })

      assert :ok = Retention.rollup_day(day(2))
      assert pageviews(day(2)) == 2

      # The node has just started: the hourly pass judges nothing from back then.
      assert BotSignals.judge_no_js() == 0

      from = DateTime.new!(day(3), ~T[00:00:00], "Etc/UTC")
      to = DateTime.new!(day(1), ~T[00:00:00], "Etc/UTC")

      assert {:ok, %{visits: 1, dry_run: true}} = Bots.judge_no_js(from, to, dry_run: true)
      refute Repo.one(from(e in Event, where: e.uuid == ^scraper.uuid, select: e.is_bot))
      refute_activity_logged("bots.no_js_judged")

      assert {:ok, %{visits: 1, days: [d], rebuilt: [d]}} = Bots.judge_no_js(from, to)
      assert d == day(2)
      assert Repo.one(from(e in Event, where: e.uuid == ^scraper.uuid, select: e.is_bot))
      assert pageviews(day(2)) == 1
      assert bot_rows(day(2)) == [{"no_js", 1}]

      assert_activity_logged("bots.no_js_judged", metadata_has: %{"visits" => 1})
    end

    test "refuses a period that ends before it starts" do
      assert {:error, :invalid_period} = Bots.judge_no_js(at(1), at(3))
      assert {:error, :invalid_period} = Bots.judge_no_js(at(1), at(3), dry_run: true)
    end

    test "running it again repairs a day whose rebuild failed" do
      insert_event(%{visitor_id: "scraper", metadata: %{"lv" => true}, inserted_at: at(2)})
      insert_event(%{visitor_id: "person", inserted_at: at(2)})
      assert :ok = Retention.rollup_day(day(2))

      Repo.update_all(from(e in Event, where: e.visitor_id == "scraper"),
        set: [is_bot: true, metadata: %{"lv" => true, "bot" => "no_js"}]
      )

      from = DateTime.new!(day(3), ~T[00:00:00], "Etc/UTC")
      to = DateTime.new!(day(1), ~T[00:00:00], "Etc/UTC")

      assert {:ok, %{visits: 0, rebuilt: [_], skipped: []}} = Bots.judge_no_js(from, to)
      assert pageviews(day(2)) == 1
    end

    test "judges client-script visits too, once they had two hours, while the script is on" do
      insert_event(%{visitor_id: "old", metadata: %{"js" => true}, inserted_at: hours_ago(3)})
      insert_event(%{visitor_id: "reading", metadata: %{"js" => true}, inserted_at: hours_ago(1)})
      insert_event(%{visitor_id: "live", metadata: %{"lv" => true}, inserted_at: hours_ago(1)})
      from = hours_ago(5)
      to = DateTime.utc_now()

      # Off: no report could have come, so only the LiveView visit is judged.
      assert {:ok, %{visits: 1}} = Bots.judge_no_js(from, to, dry_run: true)

      enable_tracking(%{"web_analytics_client_script" => "true"})
      assert {:ok, %{visits: 2}} = Bots.judge_no_js(from, to)

      assert Repo.all(
               from(e in Event, where: e.is_bot, order_by: e.visitor_id, select: e.visitor_id)
             ) ==
               ["live", "old"]
    end

    test "refuses while the hook is skipping live visits" do
      BotSignals.count_live_visit(:skipped)

      assert {:error, :live_visits_skipped} =
               Bots.judge_no_js(DateTime.add(DateTime.utc_now(), -86_400), DateTime.utc_now())
    end
  end
end
