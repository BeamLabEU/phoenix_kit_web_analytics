defmodule PhoenixKitWebAnalytics.RetentionResilienceTest do
  # A production pass that was cut off at the same day every hour kept none
  # of the days before it, and took the steps after it down too.
  use PhoenixKitWebAnalytics.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKitWebAnalytics.Retention
  alias PhoenixKitWebAnalytics.Schemas.DailyStat

  @env [:retention_test_hook, :rollup_budget_ms, :rollup_checkpoint_ms]

  setup do
    previous = Map.new(@env, &{&1, Application.fetch_env(:phoenix_kit_web_analytics, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:phoenix_kit_web_analytics, key, value)
        {key, :error} -> Application.delete_env(:phoenix_kit_web_analytics, key)
      end)
    end)

    :ok
  end

  defp put_env(key, value), do: Application.put_env(:phoenix_kit_web_analytics, key, value)
  defp date_ago(days), do: Date.add(Date.utc_today(), -days)
  defp stat_dates, do: DailyStat |> Repo.all() |> Enum.map(& &1.date) |> Enum.sort(Date)

  describe "a pass cut off part way" do
    test "keeps the days it rolled, and the next pass starts after them" do
      put_env(:rollup_checkpoint_ms, 0)
      for days <- 6..2//-1, do: insert_event(%{inserted_at: days_ago(days)})

      # The connection dies as the fourth day (3 days ago) starts.
      cut = date_ago(3)

      put_env(:retention_test_hook, fn
        {:day, ^cut} -> raise DBConnection.ConnectionError, "tcp recv (idle): closed"
        _ -> :ok
      end)

      log = capture_log(fn -> Retention.run(prune: false) end)

      assert log =~ "retention: rollup_pending_days failed"
      assert Retention.rolled_through() == {:ok, date_ago(4)}
      assert stat_dates() == [date_ago(6), date_ago(5), date_ago(4)]

      Application.delete_env(:phoenix_kit_web_analytics, :retention_test_hook)
      parent = self()
      put_env(:retention_test_hook, fn event -> send(parent, event) end)

      assert %{rolled_up: 2} = Retention.run(prune: false)
      # The first day it starts is the one the last pass was cut off at.
      assert_received {:day, first}
      assert first == cut
      assert Retention.rolled_through() == {:ok, date_ago(1)}
    end

    test "a day whose rollup fails stops the roll, keeping the days before it" do
      put_env(:rollup_checkpoint_ms, 0)
      for days <- 5..2//-1, do: insert_event(%{inserted_at: days_ago(days)})

      # Undone with the test's transaction. Fails every rollup from the
      # third day on, inside rollup_day's own transaction.
      Repo.query!("""
      CREATE FUNCTION wa_fail_day() RETURNS trigger AS $$
      BEGIN
        IF NEW.date >= '#{Date.to_iso8601(date_ago(3))}' THEN
          RAISE EXCEPTION 'canceling statement due to statement timeout';
        END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER wa_fail_day BEFORE INSERT ON phoenix_kit_web_analytics_daily_stats
      FOR EACH ROW EXECUTE FUNCTION wa_fail_day()
      """)

      capture_log(fn -> assert Retention.rollup_pending_days() == 2 end)

      assert Retention.rolled_through() == {:ok, date_ago(4)}
      assert stat_dates() == [date_ago(5), date_ago(4)]
    end
  end

  describe "a failing step" do
    test "is logged by name, and the steps after it still run" do
      insert_event(%{inserted_at: days_ago(2)})
      parent = self()

      put_env(:retention_test_hook, fn
        {:step, :backfill_session_starts} = event ->
          send(parent, event)
          raise "backfill broke"

        {:step, :judge_no_js} = event ->
          send(parent, event)
          exit(:killed)

        event ->
          send(parent, event)
      end)

      log =
        capture_log(fn ->
          assert Retention.run() == %{rolled_up: 1, pruned: 0}
        end)

      assert log =~ "retention: backfill_session_starts failed: backfill broke"
      assert log =~ "retention: judge_no_js failed: {:exit, :killed}"

      for step <- [:prune_recordings, :prune_profiles, :rollup_pending_days, :prune_old_events],
          do: assert_received({:step, ^step})

      assert Retention.rolled_through() == {:ok, date_ago(1)}
    end

    test "the advisory lock is released after a failed step" do
      put_env(:retention_test_hook, fn
        {:step, :rollup_pending_days} -> raise "rollup broke"
        _ -> :ok
      end)

      capture_log(fn -> assert Retention.run() == %{rolled_up: 0, pruned: 0} end)

      %{rows: [[locked?]]} =
        Repo.query!("SELECT pg_try_advisory_lock(hashtext($1))", [
          "phoenix_kit_web_analytics:retention"
        ])

      assert locked?

      Repo.query!("SELECT pg_advisory_unlock(hashtext($1))", [
        "phoenix_kit_web_analytics:retention"
      ])
    end
  end

  describe "the time budget" do
    test "stops the forward roll, and the next pass carries on" do
      put_env(:rollup_budget_ms, 0)
      for days <- 4..2//-1, do: insert_event(%{inserted_at: days_ago(days)})

      # A spent budget still rolls the first day, so every pass moves on.
      assert Retention.rollup_pending_days() == 1
      assert Retention.rolled_through() == {:ok, date_ago(4)}
      assert stat_dates() == [date_ago(4)]

      assert Retention.rollup_pending_days() == 1
      assert Retention.rolled_through() == {:ok, date_ago(3)}

      put_env(:rollup_budget_ms, :timer.minutes(10))
      assert Retention.rollup_pending_days() == 1
      assert Retention.rolled_through() == {:ok, date_ago(1)}
      assert stat_dates() == [date_ago(4), date_ago(3), date_ago(2)]
    end

    test "a cut-short roll does not re-roll the days it left for the next pass" do
      put_env(:rollup_budget_ms, 0)
      insert_event(%{inserted_at: DateTime.new!(date_ago(3), ~T[10:00:00], "Etc/UTC")})
      insert_event(%{inserted_at: DateTime.new!(date_ago(1), ~T[10:00:00], "Etc/UTC")})

      # An hour into today, yesterday is still settling, but it is a day this
      # pass left for the next: re-rolling it would roll past the watermark.
      Retention.rollup_pending_days(DateTime.new!(Date.utc_today(), ~T[01:00:00], "Etc/UTC"))

      assert Retention.rolled_through() == {:ok, date_ago(3)}
      assert stat_dates() == [date_ago(3)]
    end
  end
end
