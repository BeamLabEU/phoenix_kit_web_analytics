defmodule PhoenixKitWebAnalytics.Web.ReportPagesTest do
  @moduledoc """
  Smoke tests for the six admin pages: they mount, render real data, and the
  shared period filter round-trips through the URL.
  """

  use PhoenixKitWebAnalytics.LiveCase, async: false

  alias PhoenixKitWebAnalytics.Paths

  @base "/admin/web-analytics"

  @pages [
    {"overview", @base, "Web Analytics"},
    {"pages", "#{@base}/pages", "Pages"},
    {"acquisition", "#{@base}/sources", "Acquisition"},
    {"technology", "#{@base}/technology", "Technology"},
    {"events", "#{@base}/events", "Events"},
    {"settings", "#{@base}/settings", "Settings"}
  ]

  describe "every report page" do
    test "mounts and renders with no data at all", %{conn: conn} do
      for {name, path, heading} <- @pages do
        assert {:ok, _view, html} = live(conn, path), "#{name} failed to mount"
        assert html =~ heading
      end
    end

    test "mounts and renders with data", %{conn: conn} do
      insert_event(%{
        path: "/pricing",
        visitor_id: "alice",
        referrer_source: "Hacker News",
        referrer_medium: "social",
        browser: "Firefox",
        os: "Linux",
        device_type: "desktop",
        country_code: "EE",
        language: "et-EE",
        duration_ms: 12
      })

      insert_event(%{event_type: "event", event_name: "signup", visitor_id: "alice"})

      for {name, path, _heading} <- @pages do
        assert {:ok, _view, _html} = live(conn, path), "#{name} failed to mount with data"
      end
    end
  end

  describe "overview" do
    test "shows the headline numbers", %{conn: conn} do
      insert_event(%{path: "/", visitor_id: "alice"})
      insert_event(%{path: "/pricing", visitor_id: "bob"})

      {:ok, _view, html} = live(conn, @base)

      assert html =~ "Visitors"
      assert html =~ "Page views"
      assert html =~ "Bounce rate"
    end

    test "renders when the previous period's bounce rate was 0.0", %{conn: conn} do
      # Previous window (the 7 days before the current one): one visit that
      # went on to a second page, so its bounce rate is exactly 0.0 — the
      # float zero that used to crash the delta calculation on render.
      session = UUIDv7.generate()
      old = days_ago(10)

      insert_event(%{session_id: session, visitor_id: "old", path: "/", inserted_at: old})

      insert_event(%{
        session_id: session,
        visitor_id: "old",
        path: "/about",
        inserted_at: DateTime.add(old, 30, :second)
      })

      # Current window: one single-page visit, bounce rate 100.0.
      insert_event(%{visitor_id: "new", path: "/"})

      assert {:ok, _view, html} = live(conn, @base)
      assert html =~ "Bounce rate"
      assert html =~ "100.0%"
    end

    test "warns when tracking is switched off", %{conn: conn} do
      {:ok, _view, html} = live(conn, @base)

      assert html =~ "Tracking is off"
      assert html =~ "PhoenixKitWebAnalytics.Plug"
    end

    test "drops the warning once tracking is on", %{conn: conn} do
      enable_tracking()

      {:ok, _view, html} = live(conn, @base)

      refute html =~ "Tracking is off"
    end

    test "changing the period patches the URL and reloads", %{conn: conn} do
      insert_event(%{path: "/recent"})
      insert_event(%{path: "/old", inserted_at: days_ago(20)})

      {:ok, view, _html} = live(conn, @base)

      html = view |> element("form[phx-change='filter']") |> render_change(%{"period" => "30d"})

      assert_patch(view, Paths.dashboard() <> "?period=30d")
      assert html =~ "Last 30 days"
    end

    test "the own-traffic and bot switches go into the URL and count that traffic in",
         %{conn: conn} do
      enable_tracking()
      insert_event(%{path: "/visitor", visitor_id: "v"})
      insert_event(%{path: "/staff-page", visitor_id: "s", traffic_flags: 2})

      {:ok, view, html} = live(conn, Paths.pages())
      refute html =~ "/staff-page"
      refute has_element?(view, "#web-analytics-filter-raw-note")

      view
      |> element("form[phx-change='filter']")
      |> render_change(%{"period" => "7d", "flagged" => "true"})

      assert_patch(view, Paths.pages() <> "?flagged=1&period=7d")
      assert render(view) =~ "/staff-page"
      assert has_element?(view, "#web-analytics-filter-raw-note")
      assert has_element?(view, "input[name='flagged'][checked]")

      view
      |> element("form[phx-change='filter']")
      |> render_change(%{"period" => "7d", "flagged" => "", "bots" => "true"})

      assert_patch(view, Paths.pages() <> "?bots=1&period=7d")
      refute render(view) =~ "/staff-page"
    end

    test "a setting counting a flag in shows the raw-events note too", %{conn: conn} do
      enable_tracking(%{"web_analytics_exclude_admin" => "false"})

      {:ok, view, _html} = live(conn, Paths.pages())
      assert has_element?(view, "#web-analytics-filter-raw-note")
    end

    test "a custom range shows its date fields and counts only its days", %{conn: conn} do
      insert_event(%{path: "/inside", inserted_at: days_ago(20)})
      insert_event(%{path: "/outside", inserted_at: days_ago(2)})

      from = Date.utc_today() |> Date.add(-25) |> Date.to_iso8601()
      to = Date.utc_today() |> Date.add(-15) |> Date.to_iso8601()

      {:ok, view, html} = live(conn, @base <> "?period=custom&from=#{from}&to=#{to}")

      assert html =~ "/inside"
      refute html =~ "/outside"
      assert has_element?(view, "input[type='date'][name='from'][value='#{from}']")
      assert has_element?(view, "input[type='date'][name='to'][value='#{to}']")
    end

    test "choosing the custom range starts from the days that were shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, @base <> "?period=14d")

      to = Date.utc_today()
      from = Date.add(to, -13)

      assert has_element?(view, "input[type='hidden'][name='from'][value='#{from}']")

      view
      |> element("form[phx-change='filter']")
      |> render_change(%{"period" => "custom"})

      assert_patch(view, Paths.dashboard() <> "?from=#{from}&period=custom&to=#{to}")
    end

    test "changing a day of the custom range patches the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, @base <> "?period=custom&from=2026-01-01&to=2026-01-05")

      view
      |> element("form[phx-change='filter']")
      |> render_change(%{"period" => "custom", "from" => "2026-01-03", "to" => "2026-01-05"})

      assert_patch(view, Paths.dashboard() <> "?from=2026-01-03&period=custom&to=2026-01-05")
    end

    test "the days leave the URL with the custom range", %{conn: conn} do
      {:ok, view, _html} = live(conn, @base <> "?period=custom&from=2026-01-01&to=2026-01-05")

      view
      |> element("form[phx-change='filter']")
      |> render_change(%{"period" => "30d", "from" => "2026-01-01", "to" => "2026-01-05"})

      assert_patch(view, Paths.dashboard() <> "?period=30d")
    end

    test "a reversed pair in the URL shows, and patches, as the swapped range", %{conn: conn} do
      {:ok, view, _html} = live(conn, @base <> "?period=custom&from=2026-01-05&to=2026-01-01")

      assert has_element?(view, "input[type='date'][name='from'][value='2026-01-01']")
      assert has_element?(view, "input[type='date'][name='to'][value='2026-01-05']")

      view
      |> element("form[phx-change='filter']")
      |> render_change(%{"period" => "custom", "from" => "2026-01-05", "to" => "2026-01-01"})

      assert_patch(view, Paths.dashboard() <> "?from=2026-01-01&period=custom&to=2026-01-05")
    end

    test "the overview's drill-down links keep the custom range", %{conn: conn} do
      insert_event(%{path: "/inside", inserted_at: days_ago(20)})

      from = Date.utc_today() |> Date.add(-25) |> Date.to_iso8601()
      to = Date.utc_today() |> Date.add(-15) |> Date.to_iso8601()
      query = "?from=#{from}&period=custom&to=#{to}"

      {:ok, view, _html} = live(conn, @base <> "?period=custom&from=#{from}&to=#{to}")

      assert has_element?(view, "a[href='#{Paths.pages() <> query}']")
      assert has_element?(view, "a[href='#{Paths.sources() <> query}']")
    end

    test "a custom range over 92 days is charted by month", %{conn: conn} do
      insert_event(%{path: "/long-ago", inserted_at: days_ago(150)})

      from = Date.utc_today() |> Date.add(-200) |> Date.to_iso8601()

      {:ok, _view, html} = live(conn, @base <> "?period=custom&from=#{from}")
      assert html =~ "monthly"

      {:ok, _view, html} = live(conn, @base <> "?period=custom&from=#{Date.utc_today()}")
      refute html =~ "monthly"
    end

    test "switching from all time to a custom range starts at the default week", %{conn: conn} do
      {:ok, view, _html} = live(conn, @base <> "?period=all")

      refute has_element?(view, "input[name='from']")

      view
      |> element("form[phx-change='filter']")
      |> render_change(%{"period" => "custom"})

      today = Date.utc_today()

      assert_patch(
        view,
        Paths.dashboard() <> "?from=#{Date.add(today, -6)}&period=custom&to=#{today}"
      )

      assert has_element?(
               view,
               "input[type='date'][name='from'][value='#{Date.add(today, -6)}']"
             )

      assert has_element?(view, "input[type='date'][name='to'][value='#{today}']")
    end

    test "unreadable days in the URL give a range instead of crashing", %{conn: conn} do
      assert {:ok, view, _html} = live(conn, @base <> "?period=custom&from=nonsense&to=")

      assert has_element?(
               view,
               "input[type='date'][name='to'][value='#{Date.utc_today()}']"
             )
    end

    test "an unknown period in the URL falls back instead of crashing", %{conn: conn} do
      assert {:ok, _view, html} = live(conn, @base <> "?period=nonsense")
      assert html =~ "Last 7 days"
    end
  end

  describe "pages report" do
    test "lists paths ranked by page views", %{conn: conn} do
      insert_event(%{path: "/popular"})
      insert_event(%{path: "/popular"})
      insert_event(%{path: "/quiet"})

      {:ok, _view, html} = live(conn, "#{@base}/pages")

      assert html =~ "/popular"
      assert html =~ "/quiet"
    end
  end

  describe "events page" do
    test "lists custom events and the live feed", %{conn: conn} do
      insert_event(%{event_type: "event", event_name: "signup"})
      insert_event(%{path: "/pricing"})

      {:ok, view, html} = live(conn, "#{@base}/events")

      assert html =~ "signup"
      assert html =~ "/pricing"

      # Filtering the feed to custom events drops the page view.
      html =
        view
        |> element("form[phx-change='feed_type']")
        |> render_change(%{"feed_type" => "event"})

      assert html =~ "signup"
    end
  end

  describe "settings page" do
    test "saving updates the stored settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, "#{@base}/settings")

      view
      |> element("form[phx-submit='save']")
      |> render_submit(%{
        "respect_dnt" => "true",
        "retention_days" => "90",
        "session_timeout" => "45",
        "exclude_paths" => "/admin*\n/healthz"
      })

      clear_settings_cache()

      assert PhoenixKitWebAnalytics.Config.retention_days() == 90
      assert PhoenixKitWebAnalytics.Config.session_timeout_minutes() == 45
      assert PhoenixKitWebAnalytics.Config.exclude_paths_raw() =~ "/healthz"
    end

    test "out-of-range numbers are ignored rather than stored", %{conn: conn} do
      {:ok, view, _html} = live(conn, "#{@base}/settings")

      before = PhoenixKitWebAnalytics.Config.retention_days()

      html =
        view
        |> element("form[phx-submit='save']")
        |> render_submit(%{"retention_days" => "-5", "session_timeout" => "0"})

      clear_settings_cache()

      assert PhoenixKitWebAnalytics.Config.retention_days() == before
      assert html =~ "Nothing was saved"
      refute html =~ "Settings saved."
    end

    test "the tracking toggle flips the module switch", %{conn: conn} do
      {:ok, view, html} = live(conn, "#{@base}/settings")

      assert html =~ "Tracking is off"

      html = view |> element("button[phx-click='toggle_tracking']") |> render_click()

      assert html =~ "Tracking is on"
      assert PhoenixKitWebAnalytics.enabled?()
    end

    test "running retention reports what it did", %{conn: conn} do
      enable_tracking()
      insert_event(%{inserted_at: days_ago(2)})

      {:ok, view, _html} = live(conn, "#{@base}/settings")

      view |> element("button[phx-click='run_retention']") |> render_click()

      # The pass runs in start_async, off the LiveView's own process.
      assert render_async(view, 2_000) =~ "Rolled up 1 day(s)"
    end

    test "the own-traffic section shows the configured networks and saves the switches",
         %{conn: conn} do
      Application.put_env(:phoenix_kit_web_analytics, :internal_networks, [
        "203.0.113.0/24",
        "2001:db8::/48"
      ])

      on_exit(fn -> Application.delete_env(:phoenix_kit_web_analytics, :internal_networks) end)
      enable_tracking()

      {:ok, view, html} = live(conn, "#{@base}/settings")
      assert html =~ "Traffic left out"
      assert html =~ "2 networks listed"
      refute html =~ "203.0.113.0"

      view
      |> element("form[phx-submit='save']")
      |> render_submit(%{"exclude_admin_network" => "false", "admin_network_hours" => "12"})

      clear_settings_cache()
      # Internal network, staff and hosting networks stay left out; staff networks count in.
      assert PhoenixKitWebAnalytics.Config.excluded_flags() == 35
      assert PhoenixKitWebAnalytics.Config.collection_config().admin_network_hours == 12
    end

    test "Leave out hosting networks says when the app's config marks no network",
         %{conn: conn} do
      enable_tracking()

      {:ok, view, _html} = live(conn, "#{@base}/settings")
      assert has_element?(view, "#web-analytics-hosting-unconfigured")

      Application.put_env(:phoenix_kit_web_analytics, :hosting_asns, [14_061])
      on_exit(fn -> Application.delete_env(:phoenix_kit_web_analytics, :hosting_asns) end)

      {:ok, view, _html} = live(conn, "#{@base}/settings")
      refute has_element?(view, "#web-analytics-hosting-unconfigured")

      # The network's number comes from the geo resolver: without one the
      # list alone marks nothing.
      assert has_element?(view, "#web-analytics-hosting-no-resolver")

      Application.put_env(:phoenix_kit_web_analytics, :geo_resolver, __MODULE__)
      on_exit(fn -> Application.delete_env(:phoenix_kit_web_analytics, :geo_resolver) end)

      {:ok, view, _html} = live(conn, "#{@base}/settings")
      refute has_element?(view, "#web-analytics-hosting-unconfigured")
      refute has_element?(view, "#web-analytics-hosting-no-resolver")
    end

    test "networks entered in the own-traffic section are saved and shown again",
         %{conn: conn} do
      enable_tracking()

      {:ok, view, _html} = live(conn, "#{@base}/settings")

      view
      |> element("form[phx-submit='save']")
      |> render_submit(%{"internal_networks" => "198.51.100.0/24\n198.51.100.200"})

      clear_settings_cache()
      {:ok, _view, html} = live(conn, "#{@base}/settings")
      assert html =~ "198.51.100.0/24\n198.51.100.200"
      assert html =~ "2 networks listed"
    end

    test "the networks field says what is refused and where the address is read from",
         %{conn: conn} do
      {:ok, _view, html} = live(conn, "#{@base}/settings")

      assert html =~ "A network can&#39;t be wider than /8 (IPv4) or /16 (IPv6)."
      assert html =~ "X-Forwarded-For"
    end

    test "a network that is too wide is refused, and the page says which field", %{conn: conn} do
      enable_tracking()
      {:ok, view, _html} = live(conn, "#{@base}/settings")

      html =
        view
        |> element("form[phx-submit='save']")
        |> render_submit(%{"internal_networks" => "0.0.0.0/0"})

      assert html =~ "Nothing was saved"
      assert html =~ "“Internal networks” (a prefix shorter than /8 for IPv4 or /16 for IPv6"

      clear_settings_cache()
      assert PhoenixKitWebAnalytics.Config.internal_networks_raw() == ""
    end

    test "what is kept about a visitor is off until it is saved on", %{conn: conn} do
      enable_tracking()

      {:ok, view, html} = live(conn, "#{@base}/settings")
      assert html =~ "Who a visitor is"
      assert has_element?(view, "#store_ip option[value='off'][selected]")
      assert has_element?(view, "#visitor_rotation option[value='daily'][selected]")
      refute has_element?(view, "input[name='store_user_agent'][checked]")

      view
      |> element("form[phx-submit='save']")
      |> render_submit(%{
        "store_ip" => "truncated",
        "visitor_rotation" => "weekly",
        "store_user_agent" => "true",
        "store_headers" => "true",
        "store_network" => "true",
        "store_signals" => "true"
      })

      clear_settings_cache()
      config = PhoenixKitWebAnalytics.Config.collection_config()

      assert config.store_ip == :truncated
      assert config.visitor_rotation == :weekly
      assert config.store_user_agent?
      assert config.store_headers?
      assert config.store_network?
      assert config.store_signals?

      assert has_element?(view, "#store_ip option[value='truncated'][selected]")
      assert has_element?(view, "input[name='store_user_agent'][checked]")
    end

    test "a made-up choice is refused and nothing is saved", %{conn: conn} do
      enable_tracking()
      {:ok, view, _html} = live(conn, "#{@base}/settings")

      html =
        view
        |> element("form[phx-submit='save']")
        |> render_submit(%{"store_ip" => "everything", "store_user_agent" => "true"})

      assert html =~ "Nothing was saved"
      assert html =~ "IP address"

      clear_settings_cache()
      config = PhoenixKitWebAnalytics.Config.collection_config()
      assert config.store_ip == :off
      refute config.store_user_agent?
    end

    test "counts only valid internal networks and says how many were skipped", %{conn: conn} do
      Application.put_env(:phoenix_kit_web_analytics, :internal_networks, [
        "203.0.113.0/24",
        "not-a-network"
      ])

      on_exit(fn -> Application.delete_env(:phoenix_kit_web_analytics, :internal_networks) end)

      {:ok, view, html} = live(conn, "#{@base}/settings")
      assert html =~ "Addresses in the network listed"
      assert has_element?(view, "#web-analytics-invalid-networks", "1 entry")
      refute html =~ "not-a-network"
    end

    test "an entry wider than the limit is counted as skipped, and the page says why",
         %{conn: conn} do
      Application.put_env(:phoenix_kit_web_analytics, :internal_networks, [
        "203.0.113.0/24",
        "fc00::/7"
      ])

      on_exit(fn -> Application.delete_env(:phoenix_kit_web_analytics, :internal_networks) end)

      {:ok, view, _html} = live(conn, "#{@base}/settings")

      assert has_element?(
               view,
               "#web-analytics-invalid-networks",
               "1 entry in internal_networks is not a network, or is wider than /8 (IPv4) or /16 (IPv6)"
             )
    end

    test "an emptied staff-roles field shows empty, not the default", %{conn: conn} do
      enable_tracking(%{"web_analytics_internal_roles" => "-"})

      {:ok, view, _html} = live(conn, "#{@base}/settings")
      assert has_element?(view, "input#internal_roles[value='']")
    end

    test "warns when LiveView visits behind a proxy are being skipped", %{conn: conn} do
      start_supervised!(PhoenixKitWebAnalytics.BotSignals)

      {:ok, view, _html} = live(conn, "#{@base}/settings")
      refute has_element?(view, "#web-analytics-x-headers-warning")

      PhoenixKitWebAnalytics.BotSignals.count_live_visit(:skipped)

      {:ok, view, _html} = live(conn, "#{@base}/settings")
      assert has_element?(view, "#web-analytics-x-headers-warning")
    end
  end
end
