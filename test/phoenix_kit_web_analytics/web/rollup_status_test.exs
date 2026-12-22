defmodule PhoenixKitWebAnalytics.Web.RollupStatusTest do
  @moduledoc "The settings page says how far the daily rollup has got, and warns when it lags."

  use PhoenixKitWebAnalytics.LiveCase, async: false

  @settings "/admin/web-analytics/settings"

  defp watermark(date) do
    PhoenixKit.Settings.update_setting("web_analytics_rolled_through", Date.to_iso8601(date))
    PhoenixKitWebAnalytics.ReportCache.clear()
  end

  test "a current rollup is stated plainly", %{conn: conn} do
    yesterday = Date.add(Date.utc_today(), -1)
    watermark(yesterday)

    {:ok, _view, html} = live(conn, @settings)
    assert html =~ "Rolled up through #{Date.to_iso8601(yesterday)}."
    refute html =~ "days behind"
  end

  test "a rollup stuck for days says so", %{conn: conn} do
    stuck = Date.add(Date.utc_today(), -15)
    watermark(stuck)

    {:ok, _view, html} = live(conn, @settings)
    assert html =~ "Rolled up through #{Date.to_iso8601(stuck)}."
    assert html =~ "That is 14 days behind"
  end
end
