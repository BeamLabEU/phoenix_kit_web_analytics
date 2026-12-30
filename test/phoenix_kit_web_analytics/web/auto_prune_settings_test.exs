defmodule PhoenixKitWebAnalytics.Web.AutoPruneSettingsTest do
  @moduledoc """
  The settings page's "Delete old data automatically" switch: off by default,
  saved from the form, and said plainly next to the ages and the buttons.
  """

  use PhoenixKitWebAnalytics.LiveCase, async: false

  @settings "/admin/web-analytics/settings"

  defp put(settings) do
    Enum.each(settings, fn {key, value} ->
      PhoenixKit.Settings.update_setting_with_module(key, value, "web_analytics")
    end)

    clear_settings_cache()
  end

  test "an install with stored ages shows automatic deletion off", %{conn: conn} do
    enable_tracking(%{
      "web_analytics_retention_days" => "365",
      "web_analytics_recording_retention_days" => "30"
    })

    {:ok, view, html} = live(conn, @settings)

    assert has_element?(view, "input#auto_prune[type=checkbox]")
    refute has_element?(view, "input#auto_prune[checked]")
    assert html =~ "Off by default: nothing is deleted until you tick this."
    assert html =~ "Automatic deletion is off: nothing is deleted on its own."
    assert has_element?(view, "input#recording_retention_days[min='0']")

    # Turning tracking off promises nothing is deleted.
    assert has_element?(
             view,
             "button[phx-click=toggle_tracking][data-confirm*='Automatic deletion is off']"
           )

    # The button still deletes, and says by which ages.
    assert has_element?(
             view,
             "button[phx-click=run_retention][data-confirm*='older than 365 day(s) and recordings older than 30 day(s)']"
           )
  end

  test "ticking the box saves it, and the page then says it is on", %{conn: conn} do
    enable_tracking()
    {:ok, view, _html} = live(conn, @settings)

    view
    |> form("#web-analytics-settings", %{
      "auto_prune" => "true",
      "retention_days" => "90",
      "recording_retention_days" => "0"
    })
    |> render_submit()

    clear_settings_cache()
    assert PhoenixKitWebAnalytics.Config.auto_prune?()

    {:ok, view, html} = live(conn, @settings)
    assert has_element?(view, "input#auto_prune[checked]")
    assert html =~ "Automatic deletion is on."

    assert has_element?(
             view,
             "button[phx-click=toggle_tracking][data-confirm*='automatic deletion, which is on']"
           )

    assert has_element?(
             view,
             "button[phx-click=run_retention][data-confirm*='Recordings are kept (0 days)']"
           )
  end

  test "with automatic deletion on, a lag is a failing pass even while tracking is off",
       %{conn: conn} do
    put(%{
      "web_analytics_auto_prune" => "true",
      "web_analytics_rolled_through" => Date.to_iso8601(Date.add(Date.utc_today(), -15))
    })

    PhoenixKitWebAnalytics.ReportCache.clear()

    {:ok, view, _html} = live(conn, @settings)
    assert has_element?(view, "#rollup-status.text-warning")
  end

  # The refusal names the field as the form labels it.
  test "a refused age is named by its field's label", %{conn: conn} do
    enable_tracking()
    {:ok, view, _html} = live(conn, @settings)

    html =
      view
      |> element("form[phx-submit='save']")
      |> render_submit(%{"retention_days" => "99999", "recording_retention_days" => "99999"})

    assert html =~ "“Keep raw events, days”"
    assert html =~ "“Keep recordings, days”"
  end

  test "every refused number is named by its field's label", %{conn: conn} do
    enable_tracking()
    {:ok, view, html} = live(conn, @settings)

    refused = %{
      "session_timeout" => "Visit timeout, minutes",
      "recording_sample" => "Visitors recorded, %",
      "alert_max_per_hour" => "Alerts per hour, at most",
      "admin_network_hours" => "Staff network, hours"
    }

    saved =
      view
      |> element("form[phx-submit='save']")
      |> render_submit(Map.new(refused, fn {field, _label} -> {field, "-1"} end))

    for {_field, label} <- refused do
      assert html =~ label
      assert saved =~ "“#{label}”"
    end
  end
end
