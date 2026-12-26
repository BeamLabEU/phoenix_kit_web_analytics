defmodule PhoenixKitWebAnalytics.PlugTest do
  @moduledoc """
  The plug's decision logic — which requests it will and won't consider.

  These run without a database: with tracking off (or settings unreachable) the
  plug must be a no-op, which is exactly the property worth pinning down. The
  storage side is covered by
  `PhoenixKitWebAnalytics.CollectorTest`.
  """

  use ExUnit.Case, async: true

  import Plug.Test, only: [conn: 2, conn: 3]

  alias PhoenixKitWebAnalytics.Plug, as: TrackingPlug

  defp registered_callbacks(conn), do: conn.private[:before_send] || []

  describe "init/1" do
    test "normalizes the exclude option to a list" do
      assert TrackingPlug.init([])[:exclude] == []
      assert TrackingPlug.init(exclude: "/healthz")[:exclude] == ["/healthz"]
      assert TrackingPlug.init(exclude: ["/a", "/b"])[:exclude] == ["/a", "/b"]
    end
  end

  describe "skip/1" do
    test "marks a request as not-to-be-tracked" do
      conn = conn(:get, "/preview")

      refute TrackingPlug.skipped?(conn)
      assert conn |> TrackingPlug.skip() |> TrackingPlug.skipped?()
    end

    test "a skipped request never registers a callback" do
      conn =
        conn(:get, "/preview")
        |> TrackingPlug.skip()
        |> TrackingPlug.call(TrackingPlug.init([]))

      assert registered_callbacks(conn) == []
    end
  end

  describe "call/2" do
    test "registers nothing for non-GET requests while tracking is off" do
      for method <- [:post, :put, :patch, :delete, :head] do
        conn = conn(method, "/") |> TrackingPlug.call(TrackingPlug.init([]))

        assert registered_callbacks(conn) == []
      end
    end

    test "registers nothing while tracking is off" do
      conn = conn(:get, "/") |> TrackingPlug.call(TrackingPlug.init([]))

      assert registered_callbacks(conn) == []
    end

    test "passes the connection through unchanged" do
      original = conn(:get, "/pricing?utm_source=hn")
      result = TrackingPlug.call(original, TrackingPlug.init([]))

      assert result.request_path == original.request_path
      assert result.status == original.status
      assert result.state == original.state
    end
  end
end

defmodule PhoenixKitWebAnalytics.PlugIntegrationTest do
  @moduledoc """
  The plug end to end with tracking on: what it stores for a page view and what
  it does for an opted-out visitor. Writes are inline (`async_tracking: false`
  in the test config), so the before_send callback lands on the sandbox.
  """

  use PhoenixKitWebAnalytics.DataCase, async: false

  import Plug.Test, only: [conn: 2, init_test_session: 2]

  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.Plug, as: TrackingPlug
  alias PhoenixKitWebAnalytics.Reports
  alias PhoenixKitWebAnalytics.Schemas.Event
  alias PhoenixKitWebAnalytics.Tracking
  alias PhoenixKitWebAnalytics.Visitor

  @chrome "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

  setup do
    enable_tracking()
    :ok
  end

  # The page-view callback, not the staff-network note every tracked request
  # gets (it runs on excluded paths too — see the plug's moduledoc).
  defp tracking_callbacks(conn) do
    Enum.reject(conn.private[:before_send] || [], fn fun ->
      Function.info(fun)[:name] |> Atom.to_string() |> String.contains?("register_staff_note")
    end)
  end

  defp request(path, headers \\ []) do
    Enum.reduce([{"user-agent", @chrome} | headers], conn(:get, path), fn {k, v}, conn ->
      Plug.Conn.put_req_header(conn, k, v)
    end)
  end

  defp respond(conn, content_type \\ "text/html", status \\ 200) do
    conn
    |> TrackingPlug.call(TrackingPlug.init([]))
    |> Plug.Conn.put_resp_content_type(content_type)
    |> Plug.Conn.send_resp(status, "<html></html>")
  end

  describe "a normal HTML page view" do
    test "is stored with path, site, status and campaign" do
      "/pricing/?utm_source=hn&token=secret"
      |> request([{"accept-language", "et-EE,et;q=0.9"}])
      |> respond()

      assert [event] = Repo.all(Event)
      assert event.event_type == "pageview"
      assert event.path == "/pricing"
      # The Host is normalized: www. dropped.
      assert event.site == "example.com"
      assert event.status == 200
      assert event.utm_source == "hn"
      assert event.language == "et-EE"
      assert event.browser == "Chrome"
      assert is_integer(event.duration_ms) and event.duration_ms >= 0
    end

    test "stores an ad-click identifier from an unfetched query string" do
      "/landing?gclid=EAIaIQob&session=secret"
      |> request()
      |> respond()

      assert [event] = Repo.all(Event)
      assert event.click_id == "EAIaIQob"
      assert event.click_param == "gclid"
      assert event.referrer_medium == "paid"
      refute inspect(event) =~ "secret"
    end

    test "stores an ad-click identifier from already-fetched query params" do
      "/landing?msclkid=m1&session=secret"
      |> request()
      |> Plug.Conn.fetch_query_params()
      |> respond()

      assert [event] = Repo.all(Event)
      assert event.click_id == "m1"
      assert event.click_param == "msclkid"
    end

    test "a list-shaped click parameter is ignored, the page view is kept" do
      "/landing?gclid[]=a&gclid[]=b"
      |> request()
      |> Plug.Conn.fetch_query_params()
      |> respond()

      assert [event] = Repo.all(Event)
      assert is_nil(event.click_id)
    end

    test "stores the referrer without its query string" do
      "/landing"
      |> request([{"referer", "https://mail.example.org/reset?token=abc&email=a@b.c#top"}])
      |> respond()

      assert [event] = Repo.all(Event)
      assert event.referrer == "https://mail.example.org/reset"
    end

    test "a non-HTML or non-2xx response stores nothing" do
      "/api/data" |> request() |> respond("application/json")
      "/moved" |> request() |> respond("text/html", 302)
      "/missing" |> request() |> respond("text/html", 404)

      assert Repo.all(Event) == []
    end

    test "an excluded path stores nothing and registers no callback" do
      conn = "/admin/settings" |> request() |> TrackingPlug.call(TrackingPlug.init([]))

      assert tracking_callbacks(conn) == []
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.send_resp(200, "")

      # PhoenixKit's admin in another language: /admin* covers it too.
      conn = "/et/admin/settings" |> request() |> TrackingPlug.call(TrackingPlug.init([]))

      assert tracking_callbacks(conn) == []
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.send_resp(200, "")

      "/healthz"
      |> request()
      |> TrackingPlug.call(TrackingPlug.init(exclude: "/healthz"))
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, "")

      assert Repo.all(Event) == []
    end

    test "the session-recording player loading a page behind a replay is not a page view" do
      "/pricing?pk_replay=1" |> request() |> respond()

      assert Repo.all(Event) == []
    end

    test "a LiveView page running the hook is marked, so a missing connection can be spotted" do
      hook = %{id: {PhoenixKitWebAnalytics.LiveHook, :track_navigation}}
      other = %{id: {SomeAuth, :default}}

      "/dashboard-page"
      |> request()
      |> Plug.Conn.put_private(
        :phoenix_live_view,
        {SomeLive, [], %{extra: %{on_mount: [other, hook]}}}
      )
      |> respond()

      "/other-page"
      |> request()
      |> Plug.Conn.put_private(:phoenix_live_view, {SomeLive, [], %{extra: %{on_mount: [other]}}})
      |> respond()

      "/plain" |> request() |> respond()

      marks = Map.new(Repo.all(Event), &{&1.path, &1.metadata})
      assert marks["/dashboard-page"] == %{"lv" => true}
      assert marks["/other-page"] == %{}
      assert marks["/plain"] == %{}
    end

    test "client_script: true marks its page views while the script's reports are accepted" do
      enable_tracking(%{"web_analytics_client_script" => "true"})

      "/with-script"
      |> request()
      |> TrackingPlug.call(TrackingPlug.init(client_script: true))
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, "<html></html>")

      "/without" |> request() |> respond()

      marks = Map.new(Repo.all(Event), &{&1.path, &1.metadata})
      assert marks["/with-script"] == %{"js" => true}
      assert marks["/without"] == %{}
    end

    test "client_script: true never marks a browser sending Do Not Track or Global Privacy Control" do
      # (the script stays silent for those, so the mark would get them judged bots)
      enable_tracking(%{
        "web_analytics_client_script" => "true",
        "web_analytics_respect_dnt" => "false"
      })

      for {path, header} <- [{"/dnt", {"dnt", "1"}}, {"/gpc", {"sec-gpc", "1"}}] do
        path
        |> request([header])
        |> TrackingPlug.call(TrackingPlug.init(client_script: true))
        |> Plug.Conn.put_resp_content_type("text/html")
        |> Plug.Conn.send_resp(200, "<html></html>")
      end

      marks = Map.new(Repo.all(Event), &{&1.path, &1.metadata})
      assert marks["/dnt"] == %{}
      assert marks["/gpc"] == %{}
    end

    test "client_script: true marks nothing while the script's reports are switched off" do
      "/with-script"
      |> request()
      |> TrackingPlug.call(TrackingPlug.init(client_script: true))
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, "<html></html>")

      assert [event] = Repo.all(Event)
      assert event.metadata == %{}
    end

    test "skip/1 after the plug ran still drops the hit" do
      "/preview"
      |> request()
      |> TrackingPlug.call(TrackingPlug.init([]))
      |> TrackingPlug.skip()
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, "")

      assert Repo.all(Event) == []
    end
  end

  describe "behind a reverse proxy that appends the port" do
    test "each client behind the proxy is its own visitor" do
      for forwarded <- ["203.0.113.9:51234", "198.51.100.4:40000", "203.0.113.9:51300"] do
        "/pricing"
        |> request([{"x-forwarded-for", forwarded}])
        |> Map.put(:remote_ip, {172, 18, 0, 8})
        |> respond()
      end

      salt = Config.hash_salt()

      assert Repo.all(from(e in Event, select: e.visitor_id)) |> Enum.frequencies() == %{
               Visitor.visitor_id({203, 0, 113, 9}, @chrome, salt) => 2,
               Visitor.visitor_id({198, 51, 100, 4}, @chrome, salt) => 1
             }
    end
  end

  describe "an opted-out visitor" do
    test "with a fetched session gets the DNT session key and no event" do
      conn =
        "/pricing"
        |> request([{"dnt", "1"}])
        |> init_test_session(%{})
        |> TrackingPlug.call(TrackingPlug.init([]))

      assert Plug.Conn.get_session(conn, Tracking.dnt_session_key()) == true
      assert tracking_callbacks(conn) == []

      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.send_resp(200, "")
      assert Repo.all(Event) == []
    end

    test "is noted on an excluded page too, so the LiveView hook leaves them alone after it" do
      for {path, opts} <- [{"/admin/settings", []}, {"/healthz", [exclude: "/healthz"]}] do
        conn =
          path
          |> request([{"dnt", "1"}])
          |> init_test_session(%{})
          |> TrackingPlug.call(TrackingPlug.init(opts))

        assert Plug.Conn.get_session(conn, Tracking.dnt_session_key()) == true
      end
    end

    test "Sec-GPC is honoured the same way" do
      conn =
        "/pricing"
        |> request([{"sec-gpc", "1"}])
        |> init_test_session(%{})
        |> TrackingPlug.call(TrackingPlug.init([]))

      assert Plug.Conn.get_session(conn, Tracking.dnt_session_key()) == true
    end

    test "without a fetched session the plug neither crashes nor starts one" do
      conn = "/pricing" |> request([{"dnt", "1"}]) |> TrackingPlug.call(TrackingPlug.init([]))

      refute Map.has_key?(conn.private, :plug_session)
      refute conn.private[:plug_session_fetch] == :done
      assert tracking_callbacks(conn) == []

      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.send_resp(200, "")
      assert Repo.all(Event) == []
    end

    test "a visitor without DNT gets no session key" do
      conn =
        "/pricing"
        |> request()
        |> init_test_session(%{})
        |> TrackingPlug.call(TrackingPlug.init([]))

      assert Plug.Conn.get_session(conn, Tracking.dnt_session_key()) == nil
    end

    test "with respect_dnt off the visitor is tracked and not marked" do
      enable_tracking(%{"web_analytics_respect_dnt" => "false"})

      conn =
        "/pricing"
        |> request([{"dnt", "1"}])
        |> init_test_session(%{})
        |> respond()

      assert Plug.Conn.get_session(conn, Tracking.dnt_session_key()) == nil
      assert [%Event{path: "/pricing"}] = Repo.all(Event)
    end
  end

  describe "a Chrome speculative prefetch" do
    test "Sec-Purpose: prefetch;anonymous-client-ip is stored flagged as a bot" do
      "/landing"
      |> request([{"sec-purpose", "prefetch;anonymous-client-ip"}])
      |> respond()

      assert [event] = Repo.all(Event)
      assert event.is_bot
      assert event.metadata["bot"] == "prefetch"
    end

    test "the legacy Purpose: prefetch header is honoured the same way" do
      "/landing"
      |> request([{"purpose", "prefetch"}])
      |> respond()

      assert [event] = Repo.all(Event)
      assert event.is_bot
      assert event.metadata["bot"] == "prefetch"
    end

    test "Sec-Purpose: prefetch;prerender matches as a substring too" do
      "/landing"
      |> request([{"sec-purpose", "prefetch;prerender"}])
      |> respond()

      assert [event] = Repo.all(Event)
      assert event.is_bot
      assert event.metadata["bot"] == "prefetch"
    end

    test "a click id survives on a flagged prefetch, but it's still excluded from visit counts" do
      "/landing?gclid=EAIaIQob"
      |> request([{"sec-purpose", "prefetch;anonymous-client-ip"}])
      |> respond()

      assert [event] = Repo.all(Event)
      assert event.click_id == "EAIaIQob"
      assert event.click_param == "gclid"
      assert event.is_bot

      assert Reports.overview(Reports.filter(period: "7d")).pageviews == 0
    end

    test "a speculative navigation (Sec-Fetch-Dest: document) is flagged" do
      "/landing"
      |> request([{"sec-purpose", "prefetch"}, {"sec-fetch-dest", "document"}])
      |> respond()

      assert [event] = Repo.all(Event)
      assert event.is_bot
      assert event.metadata["bot"] == "prefetch"
    end

    # `<link rel=prefetch>` of a document: Chrome serves the later click from
    # its HTTP cache without revalidating, so this request is the only one
    # the visit ever makes.
    test "REGRESSION: a <link rel=prefetch> (Sec-Fetch-Dest: empty) is counted as before" do
      "/landing"
      |> request([{"sec-purpose", "prefetch"}, {"sec-fetch-dest", "empty"}])
      |> respond()

      assert [event] = Repo.all(Event)
      refute event.is_bot
      refute Map.has_key?(event.metadata, "bot")
    end

    test "REGRESSION: the visitor's own prerender, then their visit: separate, the visit clean" do
      "/landing"
      |> request([{"sec-purpose", "prefetch;prerender"}, {"sec-fetch-dest", "document"}])
      |> respond()

      "/pricing" |> request() |> respond()

      prefetch = Repo.get_by!(Event, path: "/landing")
      human = Repo.get_by!(Event, path: "/pricing")
      assert prefetch.is_bot
      refute human.is_bot
      assert human.session_start
      refute human.session_id == prefetch.session_id
      assert [_visit] = Reports.sessions(Reports.filter(period: "7d"))
    end

    test "a plain request with neither header is unaffected (UA-based bot detection still applies)" do
      "/landing" |> request() |> respond()

      assert [event] = Repo.all(Event)
      refute event.is_bot
    end
  end

  describe "the client script's quiet flag" do
    defp quiet?(conn),
      do: conn |> Plug.Conn.get_resp_header("server-timing") |> Enum.join() =~ "pk-analytics"

    test "a page says the script has nothing to ask while recording and measurements are off" do
      assert "/pricing" |> request() |> respond() |> quiet?()
    end

    test "redirects and non-page responses carry no hint" do
      for {status, content_type} <- [{302, "text/html"}, {200, "application/json"}] do
        conn =
          "/pricing"
          |> request()
          |> TrackingPlug.call(TrackingPlug.init([]))
          |> Plug.Conn.put_resp_content_type(content_type)
          |> Plug.Conn.send_resp(status, "")

        refute quiet?(conn)
      end
    end

    test "is left off while recording or device measurements can be on" do
      enable_tracking(%{"web_analytics_recording" => "true"})
      refute "/pricing" |> request() |> respond() |> quiet?()

      enable_tracking(%{
        "web_analytics_recording" => "false",
        "web_analytics_client_script" => "true",
        "web_analytics_store_signals" => "true"
      })

      refute "/pricing" |> request() |> respond() |> quiet?()
    end

    test "joins a Server-Timing header already set" do
      conn =
        "/pricing"
        |> request()
        |> Plug.Conn.put_resp_header("server-timing", "db;dur=12")
        |> respond()

      assert Plug.Conn.get_resp_header(conn, "server-timing") == [
               ~s(db;dur=12, pk-analytics;desc="quiet")
             ]
    end

    test "joins one the controller sets after the plug, too" do
      conn =
        "/pricing"
        |> request()
        |> TrackingPlug.call(TrackingPlug.init([]))
        |> Plug.Conn.put_resp_header("server-timing", "app;dur=3")
        |> Plug.Conn.put_resp_content_type("text/html")
        |> Plug.Conn.send_resp(200, "<html></html>")

      assert Plug.Conn.get_resp_header(conn, "server-timing") == [
               ~s(app;dur=3, pk-analytics;desc="quiet")
             ]
    end

    test "is left off a page a shared cache may keep" do
      for {header, value} <- [
            {"cache-control", "max-age=300"},
            {"cache-control", "public, max-age=300"},
            {"cache-control", "max-age=0, s-maxage=600"},
            {"surrogate-control", "max-age=600"},
            {"cdn-cache-control", "max-age=600"}
          ] do
        conn =
          "/pricing"
          |> request()
          |> TrackingPlug.call(TrackingPlug.init([]))
          |> Plug.Conn.put_resp_header(header, value)
          |> Plug.Conn.put_resp_content_type("text/html")
          |> Plug.Conn.send_resp(200, "<html></html>")

        refute quiet?(conn), "#{header}: #{value}"
      end

      conn =
        "/pricing"
        |> request()
        |> TrackingPlug.call(TrackingPlug.init([]))
        |> Plug.Conn.put_resp_header("cache-control", "max-age=0, private, must-revalidate")
        |> Plug.Conn.put_resp_content_type("text/html")
        |> Plug.Conn.send_resp(200, "<html></html>")

      assert quiet?(conn)
    end
  end

  describe "in the endpoint" do
    defp through(conn, plugs) do
      Enum.reduce(plugs, conn, fn opts, conn ->
        TrackingPlug.call(conn, TrackingPlug.init(opts))
      end)
    end

    defp send_html(conn) do
      conn
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, "<html></html>")
    end

    test "an endpoint plug and a pipeline plug count a page once" do
      "/pricing"
      |> request()
      |> through([[include_paths: ["/*"]], []])
      |> send_html()

      assert [%Event{path: "/pricing"}] = Repo.all(Event)
    end

    test "the first plug decides: a path it leaves out isn't counted by the next" do
      "/internal/report"
      |> request()
      |> through([[exclude_paths: ["/internal*"]], []])
      |> send_html()

      assert Repo.all(Event) == []
    end

    test "the pipeline's copy can declare the client script for a page the endpoint's copy counts" do
      enable_tracking(%{"web_analytics_client_script" => "true"})

      "/pricing"
      |> request()
      |> through([[include_paths: ["/*"]], [client_script: true]])
      |> send_html()

      assert [%Event{path: "/pricing", metadata: %{"js" => true}}] = Repo.all(Event)
    end

    test "include_paths narrows what is counted" do
      for path <- ["/shop/item", "/blog/post"] do
        path |> request() |> through([[include_paths: ["/shop*"]]]) |> send_html()
      end

      assert [%Event{path: "/shop/item"}] = Repo.all(Event)
    end

    test "the endpoint form leaves dashboards and health checks out by default" do
      for path <- ["/dev/dashboard/home", "/health", "/healthz", "/healthcare"] do
        path |> request() |> through([[include_paths: ["/*"]]]) |> send_html()
      end

      assert [%Event{path: "/healthcare"}] = Repo.all(Event)

      Repo.delete_all(Event)
      "/health" |> request() |> through([[default_excludes: false]]) |> send_html()
      assert [%Event{path: "/health"}] = Repo.all(Event)
    end

    test "the pipeline form keeps no default exclusions, as before" do
      "/health" |> request() |> respond()
      assert [%Event{path: "/health"}] = Repo.all(Event)
    end

    test "api: false leaves the settings' API paths to another plug" do
      enable_tracking(%{"web_analytics_track_api_paths" => "/api/*"})

      post = fn opts ->
        :post
        |> conn("/api/orders")
        |> Plug.Conn.put_req_header("user-agent", @chrome)
        |> through([opts])
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(201, "{}")
      end

      post.(api: false)
      assert Repo.all(Event) == []

      post.(api: :inherit)
      assert [%Event{event_type: "api"}] = Repo.all(Event)
    end

    test "api: false in the endpoint leaves the API paths to the pipeline's copy" do
      enable_tracking(%{"web_analytics_track_api_paths" => "/api/*"})

      :post
      |> conn("/api/orders")
      |> Plug.Conn.put_req_header("user-agent", @chrome)
      |> through([[api: false], []])
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(201, "{}")

      assert [%Event{event_type: "api"}] = Repo.all(Event)
    end

    test "a path outside the endpoint's include_paths is the pipeline's copy to count" do
      for path <- ["/", "/blog/post"] do
        path |> request() |> through([[include_paths: ["/blog/*"]], []]) |> send_html()
      end

      assert ["/", "/blog/post"] = Event |> Repo.all() |> Enum.map(& &1.path) |> Enum.sort()
    end

    test "a copy declares the client script only for the requests in its scope" do
      enable_tracking(%{"web_analytics_client_script" => "true"})

      # The blog's copy says its pages load the script; the rest of the site
      # is another copy's, which says nothing of the kind.
      for path <- ["/about", "/blog/post"] do
        path
        |> request()
        |> through([[include_paths: ["/blog/*"], client_script: true], []])
        |> send_html()
      end

      marks = Map.new(Repo.all(Event), &{&1.path, &1.metadata})
      assert marks["/blog/post"] == %{"js" => true}
      assert marks["/about"] == %{}
    end

    test "an unknown :api value is refused at compile time" do
      assert_raise ArgumentError, fn -> TrackingPlug.init(api: :yes) end
    end
  end
end
