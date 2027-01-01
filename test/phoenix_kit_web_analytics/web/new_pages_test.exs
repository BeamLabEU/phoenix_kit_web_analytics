defmodule PhoenixKitWebAnalytics.Web.NewPagesTest do
  @moduledoc """
  The admin pages added or reworked alongside the LiveView hook: Right now,
  Sessions, one Session's timeline, the Pages → Overview path filter, the
  Events feed by type, and the Settings form's new sections and guards.
  """

  use PhoenixKitWebAnalytics.LiveCase, async: false

  alias PhoenixKitWebAnalytics.LivePresence
  alias PhoenixKitWebAnalytics.Schemas.Recording
  alias PhoenixKitWebAnalytics.Test.Repo

  @base "/admin/web-analytics"
  @ua "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0 Safari/537.36"

  # ── a visit's stored profile ──────────────────────────────────────────────

  describe "a visit's page and what was kept about its visitor" do
    defp track(settings) do
      enable_tracking(settings)

      {:ok, event} =
        PhoenixKitWebAnalytics.Collector.track(%{
          path: "/pricing",
          site: "myapp.com",
          ip: {198, 51, 100, 23},
          user_agent: @ua,
          headers: %{
            "http" => "HTTP/2",
            "names" => ["host", "cookie", "accept-language"],
            "values" => %{"host" => "myapp.com", "accept-language" => "et-EE"}
          }
        })

      event
    end

    test "shows nothing about the visitor when nothing is kept", %{conn: conn} do
      event = track(%{})

      {:ok, view, html} = live(conn, "#{@base}/sessions/#{event.session_id}")

      refute has_element?(view, "#visitor-profile")
      refute html =~ "198.51.100"
      refute html =~ "AppleWebKit"
    end

    test "shows the address, the User-Agent and the headers that were kept", %{conn: conn} do
      event =
        track(%{
          "web_analytics_store_ip" => "full",
          "web_analytics_store_user_agent" => "true",
          "web_analytics_store_headers" => "true"
        })

      {:ok, view, html} = live(conn, "#{@base}/sessions/#{event.session_id}")

      assert html =~ "198.51.100.23"
      assert has_element?(view, "#visitor-profile", "AppleWebKit/537.36")
      assert has_element?(view, "#visitor-profile", "HTTP/2")
      assert has_element?(view, "#visitor-profile", "et-EE")
      # A header whose value is never kept still shows that it was sent.
      assert has_element?(view, "#visitor-profile", "(not kept)")
    end
  end

  # ── /live ─────────────────────────────────────────────────────────────────

  describe "paging on a busy site" do
    test "/live switches between each visitor and by page, and ticks the clock", %{conn: conn} do
      server = start_supervised!(LivePresence)
      page = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(page, :kill) end)

      LivePresence.watch(page, %{ip: {1, 2, 3, 4}, user_agent: @ua}, %{
        path: "/tabbed",
        site: "example.com"
      })

      _ = :sys.get_state(server)

      {:ok, view, html} = live(conn, "#{@base}/live")
      assert html =~ "Each visitor"
      assert html =~ "1 page open"

      html = view |> element("button[phx-value-tab='pages']") |> render_click()
      assert html =~ "/tabbed"
      refute html =~ "1 page open"

      # The one-second tick re-renders the clock without a reload.
      send(view.pid, :tick)
      assert render(view) =~ "/tabbed"
    end

    test "/pages pages past the first hundred paths", %{conn: conn} do
      for i <- 1..101, do: insert_event(%{path: "/p#{String.pad_leading(to_string(i), 3, "0")}"})

      {:ok, _view, html} = live(conn, "#{@base}/pages")
      assert html =~ "/p001"
      refute html =~ "/p101"
      assert html =~ "Older"

      {:ok, _view, html} = live(conn, "#{@base}/pages?page=2")
      assert html =~ "/p101"
      refute html =~ "/p001"
      assert html =~ "Newer"
    end

    test "a visit's timeline shows 500 events and then 'Show more'", %{conn: conn} do
      session = UUIDv7.generate()
      start = DateTime.add(DateTime.utc_now(), -3600, :second)

      for i <- 0..501 do
        insert_event(%{
          session_id: session,
          visitor_id: "long",
          path: "/step#{i}",
          inserted_at: DateTime.add(start, i, :second)
        })
      end

      {:ok, view, html} = live(conn, "#{@base}/sessions/#{session}")
      assert html =~ "/step499"
      refute html =~ "/step500"
      assert html =~ "Show more"

      html = view |> element("a", "Show more") |> render_click()
      assert html =~ "/step501"
      refute html =~ "Show more"
    end
  end

  describe "/live" do
    test "lists a watched page when presence is running", %{conn: conn} do
      server = start_supervised!(LivePresence)
      page = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(page, :kill) end)

      LivePresence.watch(page, %{ip: {1, 2, 3, 4}, user_agent: @ua}, %{
        path: "/watched-page",
        site: "example.com"
      })

      _ = :sys.get_state(server)

      {:ok, _view, html} = live(conn, "#{@base}/live")

      assert html =~ "/watched-page"
      assert html =~ "1 online"
      refute html =~ "Live presence isn"
    end

    test "leaves out the site's own open pages and visits", %{conn: conn} do
      enable_tracking()
      server = start_supervised!(LivePresence)

      for {path, flags} <- [{"/visitor-page", 0}, {"/staff-page", 2}] do
        page = spawn(fn -> Process.sleep(:infinity) end)
        on_exit(fn -> Process.exit(page, :kill) end)

        LivePresence.watch(page, %{ip: {1, 2, 3, 4}, user_agent: @ua}, %{
          path: path,
          site: "example.com",
          flags: flags
        })
      end

      insert_event(%{path: "/recent-visitor", inserted_at: DateTime.utc_now()})
      insert_event(%{path: "/recent-staff", traffic_flags: 4, inserted_at: DateTime.utc_now()})
      _ = :sys.get_state(server)

      {:ok, view, html} = live(conn, "#{@base}/live")

      assert html =~ "/visitor-page"
      refute html =~ "/staff-page"
      assert html =~ "/recent-visitor"
      refute html =~ "/recent-staff"
      assert html =~ "1 page open"

      html = view |> element("button[phx-value-tab='pages']") |> render_click()
      assert html =~ "/visitor-page"
      refute html =~ "/staff-page"
    end

    test "warns when presence isn't running", %{conn: conn} do
      {:ok, _view, html} = live(conn, "#{@base}/live")

      assert html =~ "Live presence isn"
      assert html =~ "Nobody has a page open right now."
    end
  end

  # ── /sessions ─────────────────────────────────────────────────────────────

  describe "/sessions" do
    test "lists each visit, linking to its timeline", %{conn: conn} do
      a = UUIDv7.generate()
      b = UUIDv7.generate()

      insert_event(%{session_id: a, visitor_id: "v-a", path: "/landing-a"})
      insert_event(%{session_id: a, visitor_id: "v-a", event_type: "leave", engaged_ms: 5_000})
      insert_event(%{session_id: b, visitor_id: "v-b", path: "/landing-b"})

      {:ok, _view, html} = live(conn, "#{@base}/sessions")

      assert html =~ ~s(href="#{@base}/sessions/#{a}")
      assert html =~ ~s(href="#{@base}/sessions/#{b}")
      assert html =~ "/landing-a"
      assert html =~ "/landing-b"
    end

    test "?user= narrows to that user's visits", %{conn: conn} do
      user = Ecto.UUID.generate()
      mine = UUIDv7.generate()
      other = UUIDv7.generate()

      insert_event(%{session_id: mine, user_uuid: user, path: "/mine"})
      insert_event(%{session_id: other, path: "/other"})

      {:ok, _view, html} = live(conn, "#{@base}/sessions?user=#{user}")

      assert html =~ "/sessions/#{mine}"
      refute html =~ "/sessions/#{other}"
      assert html =~ "Show everyone"
    end

    test "'Show everyone' keeps the filter, a custom range included", %{conn: conn} do
      user = Ecto.UUID.generate()
      insert_event(%{session_id: UUIDv7.generate(), user_uuid: user, path: "/mine"})

      query = "period=custom&from=2026-01-01&to=2026-01-05"
      {:ok, view, _html} = live(conn, "#{@base}/sessions?#{query}&user=#{user}&bots=1")

      view |> element("a", "Show everyone") |> render_click()

      assert_patch(
        view,
        "#{@base}/sessions?bots=1&from=2026-01-01&period=custom&to=2026-01-05"
      )
    end

    test "pages 50 at a time with an 'Older' link and ?before=", %{conn: conn} do
      now = DateTime.utc_now()

      # Session 0 is the newest, session 50 the oldest.
      sessions =
        for i <- 0..50 do
          id = UUIDv7.generate()

          insert_event(%{
            session_id: id,
            visitor_id: "v#{i}",
            inserted_at: DateTime.add(now, -i * 60, :second)
          })

          id
        end

      newest = List.first(sessions)
      oldest = List.last(sessions)

      {:ok, view, html} = live(conn, "#{@base}/sessions")

      assert html =~ "Older"
      assert html =~ "/sessions/#{newest}"
      refute html =~ "/sessions/#{oldest}"

      html = view |> element("a", "Older") |> render_click()

      assert html =~ "/sessions/#{oldest}"
      refute html =~ "/sessions/#{newest}"
      # The last page: "Older" stays in place, disabled, and is no longer a link.
      refute has_element?(view, "a", "Older")
      assert has_element?(view, "button[disabled]", "Older")
      assert html =~ "Newer"
    end

    test "the paging links keep the own-traffic and bot switches and the page filter",
         %{conn: conn} do
      now = DateTime.utc_now()

      # 51 visits of the site's own people (flag 2) on /landing: with the
      # switch ticked there is a second page, and its links must keep the switch.
      for i <- 0..50 do
        insert_event(%{
          session_id: UUIDv7.generate(),
          visitor_id: "own#{i}",
          path: "/landing",
          traffic_flags: 2,
          inserted_at: DateTime.add(now, -i * 60, :second)
        })
      end

      {:ok, view, html} = live(conn, "#{@base}/sessions?flagged=1&bots=1&path=/landing")

      [older] = Regex.run(~r/href="([^"]*before=[^"]*)"/, html, capture: :all_but_first)
      older = String.replace(older, "&amp;", "&")
      assert older =~ "flagged=1"
      assert older =~ "bots=1"
      assert older =~ "path=%2Flanding"

      view |> element("a", "Older") |> render_click()
      assert has_element?(view, "input[name='flagged'][checked]")
      assert has_element?(view, "input[name='bots'][checked]")
      assert has_element?(view, "a", "Newer")

      [newer] =
        Regex.run(~r/href="([^"]*)"[^>]*>\s*(?:<[^>]+>\s*)*Newer/s, render(view),
          capture: :all_but_first
        )

      newer = String.replace(newer, "&amp;", "&")
      assert newer =~ "flagged=1"
      assert newer =~ "bots=1"
    end

    test "fewer than 50 visits shows no paging link", %{conn: conn} do
      insert_event(%{})
      {:ok, _view, html} = live(conn, "#{@base}/sessions")
      refute html =~ "Older"
    end
  end

  # ── /sessions/:id ─────────────────────────────────────────────────────────

  describe "/sessions/:id" do
    test "replays the visit in order with a summary", %{conn: conn} do
      id = UUIDv7.generate()
      start = DateTime.add(DateTime.utc_now(), -120, :second)

      insert_event(%{
        session_id: id,
        visitor_id: "v",
        path: "/start",
        referrer_source: "Hacker News",
        inserted_at: start
      })

      insert_event(%{
        session_id: id,
        visitor_id: "v",
        event_type: "interaction",
        event_name: "add_to_cart",
        path: "/start",
        inserted_at: DateTime.add(start, 5, :second)
      })

      insert_event(%{
        session_id: id,
        visitor_id: "v",
        event_type: "leave",
        engaged_ms: 30_000,
        path: "/start",
        inserted_at: DateTime.add(start, 30, :second)
      })

      {:ok, _view, html} = live(conn, "#{@base}/sessions/#{id}")

      viewed = index_of(html, "Viewed page")
      did = index_of(html, "add_to_cart")
      left = index_of(html, "Left after")

      assert viewed < did and did < left
      assert html =~ "Anonymous visitor"
      assert html =~ "Hacker News"
      refute html =~ "This visit isn"
    end

    test "a recorded visit shows the player, which gets the recording on request", %{conn: conn} do
      id = UUIDv7.generate()
      insert_event(%{session_id: id, visitor_id: "v", path: "/start"})

      {:ok, _view, html} = live(conn, "#{@base}/sessions/#{id}")
      refute html =~ "replay-card"

      Repo.insert!(%Recording{
        session_id: id,
        page_key: "pageKey1234567",
        seq: 0,
        path: "/start",
        viewport_w: 1024,
        viewport_h: 700,
        frames: %{"v" => 1, "f" => [[0, "m", 5, 5], [900, "c", 6, 6, "button"]]},
        frame_count: 2
      })

      {:ok, view, html} = live(conn, "#{@base}/sessions/#{id}")
      assert html =~ "replay-card"
      assert html =~ "PhoenixKitWebAnalyticsReplay"

      render_hook(view, "replay_data", %{})

      assert_reply(view, %{pages: [page]})
      # A page this visit viewed: loaded behind the replay, never tracked.
      assert page.url == "/start?pk_replay=1"
      assert {page.w, page.h} == {1024, 700}
      assert page.frames == [[0, "m", 5, 5], [900, "c", 6, 6, "button"]]
    end

    test "a visit flagged by behaviour says why it counts as a bot", %{conn: conn} do
      id = UUIDv7.generate()

      insert_event(%{
        session_id: id,
        visitor_id: "fast",
        path: "/a",
        is_bot: true,
        metadata: %{"bot" => "rate"}
      })

      {:ok, _view, html} = live(conn, "#{@base}/sessions/#{id}")
      assert html =~ "pages faster than a person reads"

      plain = UUIDv7.generate()
      insert_event(%{session_id: plain, visitor_id: "person", path: "/a"})

      {:ok, _view, html} = live(conn, "#{@base}/sessions/#{plain}")
      refute html =~ "faster than a person"
    end

    test "an unknown or malformed id says the visit isn't here", %{conn: conn} do
      {:ok, _view, html} = live(conn, "#{@base}/sessions/#{UUIDv7.generate()}")
      assert html =~ "This visit isn"

      {:ok, _view, html} = live(conn, "#{@base}/sessions/not-a-uuid")
      assert html =~ "This visit isn"
    end
  end

  # ── /pages and the path filter ────────────────────────────────────────────

  describe "/pages → overview path filter" do
    test "a path row links to the overview filtered to that path", %{conn: conn} do
      insert_event(%{path: "/pricing"})

      {:ok, _view, html} = live(conn, "#{@base}/pages")

      assert html =~ ~r{href="#{@base}\?[^"]*path=%2Fpricing}
    end

    test "the overview with ?path= shows the chip and only that path's numbers",
         %{conn: conn} do
      for i <- 1..3, do: insert_event(%{path: "/pricing", visitor_id: "p#{i}"})
      for i <- 1..5, do: insert_event(%{path: "/about", visitor_id: "a#{i}"})

      {:ok, _view, all_html} = live(conn, @base)
      assert page_views(all_html) == "8"

      {:ok, _view, html} = live(conn, "#{@base}?path=/pricing")

      assert page_views(html) == "3"
      assert html =~ ~r{<a[^>]*badge-primary[^>]*>\s*/pricing}
    end
  end

  # ── /events ───────────────────────────────────────────────────────────────

  describe "/events feed" do
    setup do
      session = UUIDv7.generate()
      insert_event(%{session_id: session, path: "/viewed"})

      insert_event(%{
        session_id: session,
        event_type: "interaction",
        event_name: "add_to_cart",
        path: "/clicked"
      })

      insert_event(%{
        session_id: session,
        event_type: "leave",
        engaged_ms: 1_000,
        path: "/exited"
      })

      {:ok, session: session}
    end

    test "a custom range bounds the feed too", %{conn: conn} do
      insert_event(%{path: "/long-ago", inserted_at: days_ago(20)})

      day = fn back -> Date.utc_today() |> Date.add(-back) |> Date.to_iso8601() end

      {:ok, _view, html} =
        live(conn, "#{@base}/events?period=custom&from=#{day.(25)}&to=#{day.(15)}")

      assert html =~ "/long-ago"
      refute html =~ "/viewed"
    end

    test "all hits by default, each linking to its session", %{conn: conn, session: session} do
      {:ok, _view, html} = live(conn, "#{@base}/events")

      assert html =~ "/viewed"
      assert html =~ "/clicked"
      assert html =~ "/exited"
      assert html =~ ~s(href="#{@base}/sessions/#{session}")
    end

    test "feed type interaction shows only interactions", %{conn: conn} do
      {:ok, view, _html} = live(conn, "#{@base}/events")

      html =
        view |> form("#web-analytics-feed-type", %{feed_type: "interaction"}) |> render_change()

      assert html =~ "/clicked"
      refute html =~ "/viewed"
      refute html =~ "/exited"
    end

    test "feed type leave shows only exits", %{conn: conn} do
      {:ok, view, _html} = live(conn, "#{@base}/events")

      html = view |> form("#web-analytics-feed-type", %{feed_type: "leave"}) |> render_change()

      assert html =~ "/exited"
      assert html =~ "Left after"
      refute html =~ "/viewed"
      refute html =~ "/clicked"
    end
  end

  # ── /settings ─────────────────────────────────────────────────────────────

  describe "/settings" do
    test "renders the alerts and interactions sections", %{conn: conn} do
      {:ok, _view, html} = live(conn, "#{@base}/settings")

      assert html =~ "What visitors do"
      assert html =~ "Alerts"
      assert html =~ ~s(name="alert_channels[])
      assert html =~ ~s(name="alert_max_per_hour")
      assert html =~ ~s(name="ignore_events")
    end

    test "the client script's switch says what its public endpoint lets through", %{conn: conn} do
      on_exit(fn ->
        Application.delete_env(:phoenix_kit_web_analytics, :client_hits_per_minute)
      end)

      {:ok, view, _html} = live(conn, "#{@base}/settings")
      note = view |> element("#client-script-rate-note") |> render()
      assert note =~ "each visitor may send 60 clicks"
      assert note =~ "each address 360"

      Application.put_env(:phoenix_kit_web_analytics, :client_hits_per_minute, false)
      {:ok, view, _html} = live(conn, "#{@base}/settings")
      note = view |> element("#client-script-rate-note") |> render()
      assert note =~ "its hits are not limited"
      refute note =~ "each visitor may send"
    end

    test "an invalid number saves nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, "#{@base}/settings")

      html =
        view
        |> form("#web-analytics-settings", %{
          session_timeout: "0",
          ignore_events: "should-not-be-saved"
        })
        |> render_submit()

      assert html =~ "Nothing was saved"
      assert html =~ "Visit timeout"
      refute html =~ "Settings saved."

      assert PhoenixKit.Settings.get_setting("web_analytics_ignore_events", nil) !=
               "should-not-be-saved"
    end

    test "saving logs settings.updated with the admin as actor and the changed keys",
         %{conn: conn} do
      scope = fake_scope()
      {:ok, view, _html} = conn |> put_test_scope(scope) |> live("#{@base}/settings")

      html =
        view
        |> element("form[phx-submit='save']")
        |> render_submit(%{"_form" => "settings", "retention_days" => "77"})

      assert html =~ "Settings saved."

      row = assert_activity_logged("settings.updated", actor_uuid: scope.user.uuid)
      assert "web_analytics_retention_days" in row.metadata["changed"]
    end

    test "rotating the salt and running retention carry the admin as actor", %{conn: conn} do
      enable_tracking()
      scope = fake_scope()
      {:ok, view, _html} = conn |> put_test_scope(scope) |> live("#{@base}/settings")

      view |> element("button[phx-click='rotate_salt']") |> render_click()
      assert_activity_logged("salt.rotated", actor_uuid: scope.user.uuid)

      view |> element("button[phx-click='run_retention']") |> render_click()
      # The pass runs in start_async; its result comes back as a flash.
      assert render_async(view) =~ "Rolled up"
      assert_activity_logged("retention.run", actor_uuid: scope.user.uuid)
    end

    test "turning tracking on logs tracking.enabled with the admin as actor", %{conn: conn} do
      scope = fake_scope()
      {:ok, view, _html} = conn |> put_test_scope(scope) |> live("#{@base}/settings")

      html = view |> element("button[phx-click=toggle_tracking]") |> render_click()

      assert html =~ "Tracking is on"
      assert_activity_logged("tracking.enabled", actor_uuid: scope.user.uuid)
    end

    test "every submit and action button carries phx-disable-with", %{conn: conn} do
      enable_tracking()
      {:ok, _view, html} = live(conn, "#{@base}/settings")

      buttons =
        ~r{<button[^>]*>}
        |> Regex.scan(html)
        |> List.flatten()
        |> Enum.filter(&(&1 =~ ~s(type="submit") or &1 =~ "phx-click"))

      assert length(buttons) >= 4

      for button <- buttons do
        assert button =~ "phx-disable-with", "missing phx-disable-with: #{button}"
      end
    end
  end

  # ── resilience ────────────────────────────────────────────────────────────

  describe "every page" do
    test "survives an unexpected message", %{conn: conn} do
      session = UUIDv7.generate()
      insert_event(%{session_id: session})

      paths = [
        @base,
        "#{@base}/pages",
        "#{@base}/sources",
        "#{@base}/technology",
        "#{@base}/events",
        "#{@base}/settings",
        "#{@base}/live",
        "#{@base}/sessions",
        "#{@base}/sessions/#{session}"
      ]

      for path <- paths do
        {:ok, view, _html} = live(conn, path)
        send(view.pid, :garbage)
        assert is_binary(render(view)), "#{path} did not render after :garbage"
        assert Process.alive?(view.pid), "#{path} died on :garbage"
      end
    end
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  defp index_of(html, needle) do
    case :binary.match(html, needle) do
      {index, _} -> index
      :nomatch -> flunk("#{inspect(needle)} not found")
    end
  end

  defp page_views(html) do
    case Regex.run(~r{id="stat-pageviews".*?text-2xl[^>]*>\s*([\d,]+)\s*<}s, html) do
      [_, value] -> value
      nil -> flunk("no Page views tile")
    end
  end

  # ── the Bots page ─────────────────────────────────────────────────────────

  describe "the Bots page" do
    alias PhoenixKitWebAnalytics.Schemas.VisitorProfile

    @iphone "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Version/17.0 Mobile/15E148 Safari/604.1"

    defp bot_profile(attrs) do
      now = DateTime.utc_now()

      Repo.insert!(
        struct!(
          VisitorProfile,
          Map.merge(
            %{
              visitor_id: "visitor-#{System.unique_integer([:positive])}",
              last_seen_at: now,
              inserted_at: now
            },
            attrs
          )
        )
      )
    end

    defp scrapers do
      for n <- [91, 92] do
        bot_profile(%{
          ip: "43.156.37.#{n}",
          user_agent: @iphone,
          asn: 132_203,
          network: "Tencent",
          hosting: true,
          bot_score: 70,
          bot_reasons: ~w(hosting_network mobile_from_hosting)
        })
      end
    end

    test "says what to switch on while nothing is kept", %{conn: conn} do
      {:ok, view, html} = live(conn, "#{@base}/bots")

      assert html =~ "Nothing is kept about visitors yet."
      refute has_element?(view, "#bots-visitors")
    end

    test "never drops the score or the reasons, nor squeezes them", %{conn: conn} do
      scrapers()
      {:ok, view, _html} = live(conn, "#{@base}/bots")

      # Only "Last seen" may go when the table is too wide for the page.
      assert has_element?(view, "#bots-visitors th[data-col-priority]", "Last seen")
      refute has_element?(view, "#bots-visitors th[data-col-priority]", "Why")
      refute has_element?(view, "#bots-visitors th[data-col-priority]", "Score")

      # Packed, every column but the lead one is as wide as its longest word.
      html = view |> element("#bots-visitors") |> render()
      refute html =~ "w-px"
    end

    test "the tiles explain themselves in the page's own popover", %{conn: conn} do
      scrapers()
      {:ok, view, _html} = live(conn, "#{@base}/bots")

      # Core's tip is 16rem wide on a phone too, and widened the page.
      assert has_element?(view, "#bots-stat-likely #bots-stat-likely-info", "Likely bots")
      assert has_element?(view, "#bots-stat-likely button[aria-label*='Likely bots']")
      refute has_element?(view, "#bots-stat-likely .dropdown-content")
    end

    test "lists visitors with their score and reasons, the likeliest first", %{conn: conn} do
      scrapers()
      person = bot_profile(%{ip: "198.51.100.7", user_agent: @ua})

      {:ok, view, html} = live(conn, "#{@base}/bots")

      assert has_element?(view, "#bots-stat-likely", "2")
      assert has_element?(view, "#bots-visitors", "43.156.37.91")
      assert has_element?(view, "#bots-visitors", "Phone User-Agent from a server")
      assert has_element?(view, "#bots-visitors", "AS132203 · Tencent")
      assert has_element?(view, "#bot-#{person.visitor_id}", "198.51.100.7")

      {scraper_at, _} = :binary.match(html, "43.156.37.9")
      {person_at, _} = :binary.match(html, "198.51.100.7")
      assert scraper_at < person_at
    end

    test "links a visitor to its latest visit", %{conn: conn} do
      [scraper | _] = scrapers()
      event = insert_event(%{visitor_id: scraper.visitor_id})

      {:ok, view, _html} = live(conn, "#{@base}/bots")

      assert has_element?(
               view,
               "#bot-#{scraper.visitor_id} a[href$='/sessions/#{event.session_id}']"
             )
    end

    test "the score floor and a narrowing go into the URL", %{conn: conn} do
      scrapers()
      bot_profile(%{ip: "198.51.100.7", user_agent: @ua})

      {:ok, view, _html} = live(conn, "#{@base}/bots?level=likely")
      refute has_element?(view, "#bots-visitors", "198.51.100.7")
      assert has_element?(view, "#bots-level a.btn-active", "Likely bots")

      view |> element("#bots-visitors a", "43.156.37.91") |> render_click()
      assert_patched(view, "#{@base}/bots?ip=43.156.37.91&level=likely")

      refute has_element?(view, "#bots-visitors", "43.156.37.92")
      assert has_element?(view, "a.badge", "43.156.37.91")
    end

    test "groups by what visitors share, and offers the likely bots as a list", %{conn: conn} do
      scrapers()
      bot_profile(%{ip: "198.51.100.7", user_agent: @ua})

      {:ok, view, _html} = live(conn, "#{@base}/bots?group=subnet")

      assert has_element?(view, "#bots-groups", "43.156.37.0/24")
      assert has_element?(view, "#bots-groups", "198.51.100.0/24")
      assert view |> element("#bots-firewall-list textarea") |> render() =~ "43.156.37.0/24"
      refute view |> element("#bots-firewall-list textarea") |> render() =~ "198.51.100.0/24"

      view |> element("#bots-groups a", "43.156.37.0/24") |> render_click()
      assert_patched(view, "#{@base}/bots?subnet=43.156.37.0%2F24")
      assert has_element?(view, "#bots-visitors", "43.156.37.92")

      {:ok, view, _html} = live(conn, "#{@base}/bots?group=network")
      assert has_element?(view, "#bots-groups", "AS132203")
      assert has_element?(view, "#bots-groups", "Tencent")
    end

    test "a grouping with nothing kept for it says what it needs", %{conn: conn} do
      bot_profile(%{ip: "198.51.100.7"})

      {:ok, view, _html} = live(conn, "#{@base}/bots?group=device")

      assert has_element?(view, "#bots-groups", "Needs device measurements kept")
      refute has_element?(view, "#bots-firewall-list")
    end

    test "made-up parameters fall back instead of crashing", %{conn: conn} do
      scrapers()

      {:ok, view, _html} =
        live(conn, "#{@base}/bots?group=nonsense&level=x&days=-4&asn=abc&ip=%27%3B--&device=zz")

      assert has_element?(view, "#bots-visitors", "43.156.37.91")
      assert has_element?(view, "#bots-period a.btn-active", "7 days")
    end

    test "a visit's page shows its visitor's score and what the device measured", %{conn: conn} do
      event = insert_event(%{visitor_id: "scored"})

      bot_profile(%{
        visitor_id: "scored",
        bot_score: 90,
        bot_reasons: ["webdriver"],
        device_hash: String.duplicate("c", 32),
        signals: %{"gr" => "SwiftShader", "langs" => ["en", "et"]}
      })

      {:ok, view, _html} = live(conn, "#{@base}/sessions/#{event.session_id}")

      assert has_element?(view, "#visitor-bot-score", "Browser under automation")
      assert has_element?(view, "#visitor-bot-score", "Likely a bot")
      assert has_element?(view, "#visitor-signals", "SwiftShader")
      assert has_element?(view, "#visitor-signals", "en, et")
    end
  end
end
