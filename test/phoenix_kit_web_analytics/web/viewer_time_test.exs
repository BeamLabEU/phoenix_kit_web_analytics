defmodule PhoenixKitWebAnalytics.Web.ViewerTimeTest do
  @moduledoc """
  A stored moment reads the same on every page: in the signed-in viewer's
  time zone. A list that stayed in UTC beside a visit's page in local time
  would show one visit at two times.
  """
  use PhoenixKitWebAnalytics.LiveCase, async: false

  alias PhoenixKitWebAnalytics.Web.Components

  @base "/admin/web-analytics"

  defp viewer(zone) do
    scope = fake_scope()
    %{scope | user: Map.put(scope.user, :user_timezone, zone)}
  end

  describe "format_time/3" do
    test "writes the time in the viewer's zone, alone on the viewer's today" do
      at = ~U[2026-12-30 20:30:15Z]

      # 05:30 the next morning in a +9 zone: today there, yesterday in UTC.
      now = ~U[2026-12-31 01:00:00Z]
      assert Components.format_time(at, now, viewer("+9")) == "05:30:15"
      assert Components.format_time(at, now, viewer("0")) == "2026-12-30 20:30"

      # The reverse: the same UTC day, but yesterday for the viewer.
      now = ~U[2026-12-30 16:00:00Z]

      assert Components.format_time(~U[2026-12-30 14:30:15Z], now, viewer("+9")) ==
               "2026-12-30 23:30"
    end

    test "reads a naive time as UTC, and a missing one as a dash" do
      now = ~U[2026-12-30 23:00:00Z]

      assert Components.format_time(~N[2026-12-30 20:30:15], now, viewer("+2")) ==
               "2026-12-30 22:30"

      assert Components.format_time(~N[2026-12-30 20:30:15], now) == "20:30:15"
      assert Components.format_time(nil, now) == "—"
    end
  end

  test "a visit has one start time in the list, in Right now and on its own page", %{conn: conn} do
    enable_tracking(%{})
    event = insert_event(%{inserted_at: DateTime.utc_now()})
    scope = viewer("+9")
    conn = put_test_scope(conn, scope)

    local = PhoenixKit.Utils.Date.for_viewer(event.inserted_at, scope, as: :time, seconds: true)
    utc = Calendar.strftime(event.inserted_at, "%H:%M:%S")
    refute local == utc

    for {path, selector} <- [
          {"/sessions?period=7d", "#web-analytics-sessions"},
          {"/live", "#recent-visits"},
          {"/events?period=7d", "table"},
          {"/sessions/#{event.session_id}", "p"}
        ] do
      {:ok, view, html} = live(conn, @base <> path)
      assert has_element?(view, selector, local), "#{path} does not show #{local}"
      refute html =~ utc, "#{path} still shows UTC"
    end
  end
end
