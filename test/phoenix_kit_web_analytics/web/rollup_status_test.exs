defmodule PhoenixKitWebAnalytics.Web.RollupStatusTest do
  @moduledoc "The settings page says how far the daily rollup has got, and warns when it lags."

  use PhoenixKitWebAnalytics.LiveCase, async: false

  @settings "/admin/web-analytics/settings"

  defp watermark(date) do
    PhoenixKit.Settings.update_setting("web_analytics_rolled_through", Date.to_iso8601(date))
    PhoenixKitWebAnalytics.ReportCache.clear()
  end

  # The page reads today's date again when it renders; a run that crosses
  # midnight UTC between the two is tried once more on the new day.
  defp on_one_day(fun) do
    today = Date.utc_today()
    result = fun.(today)
    if Date.utc_today() == today, do: result, else: fun.(Date.utc_today())
  end

  setup do
    enable_tracking()
    :ok
  end

  test "a current rollup is stated plainly", %{conn: conn} do
    on_one_day(fn today ->
      yesterday = Date.add(today, -1)
      watermark(yesterday)

      {:ok, view, html} = live(conn, @settings)
      assert html =~ "Rolled up through #{Date.to_iso8601(yesterday)}."
      refute html =~ "days behind"
      refute has_element?(view, "#rollup-status.text-warning")
    end)
  end

  test "a rollup stuck for days says so", %{conn: conn} do
    on_one_day(fn today ->
      stuck = Date.add(today, -15)
      watermark(stuck)

      {:ok, view, html} = live(conn, @settings)
      assert html =~ "Rolled up through #{Date.to_iso8601(stuck)}."
      assert html =~ "That is 14 days behind"
      # Behind can also be a backlog catching up, so it isn't called a failure.
      assert html =~ "catches up over several hourly passes"
      assert has_element?(view, "#rollup-status.text-warning")
    end)
  end

  test "the two days every pass re-rolls are not a lag; the third is", %{conn: conn} do
    on_one_day(fn today ->
      watermark(Date.add(today, -3))
      {:ok, view, html} = live(conn, @settings)
      refute html =~ "days behind"
      refute has_element?(view, "#rollup-status.text-warning")

      watermark(Date.add(today, -4))
      {:ok, view, html} = live(conn, @settings)
      assert html =~ "That is 3 days behind"
      assert has_element?(view, "#rollup-status.text-warning")
    end)
  end

  test "with tracking off no pass runs, so a lag is not blamed on a failing one", %{conn: conn} do
    on_one_day(fn today ->
      stuck = Date.add(today, -15)
      watermark(stuck)

      PhoenixKit.Settings.update_boolean_setting_with_module(
        "web_analytics_enabled",
        false,
        "web_analytics"
      )

      clear_settings_cache()

      {:ok, view, html} = live(conn, @settings)
      assert html =~ "Rolled up through #{Date.to_iso8601(stuck)}."
      refute html =~ "days behind"
      refute has_element?(view, "#rollup-status.text-warning")
    end)
  end

  test "before the first rollup it says so", %{conn: conn} do
    {:ok, view, html} = live(conn, @settings)
    assert html =~ "No day has been rolled up yet."
    refute has_element?(view, "#rollup-status.text-warning")
  end
end
