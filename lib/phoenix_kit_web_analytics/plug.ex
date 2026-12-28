defmodule PhoenixKitWebAnalytics.Plug do
  @moduledoc """
  Records one page view per HTML response — the whole tracker, server-side.

  Add it once to the host's browser pipeline:

      # lib/my_app_web/router.ex
      pipeline :browser do
        # … existing plugs …
        plug PhoenixKitWebAnalytics.Plug
      end

  That's all page views need. **No script tag, no client-side bundle, no
  cookie**, and nothing added to the rendered page — pages stay byte-for-byte
  what they were. LiveView navigation, interactions and exits come from
  `PhoenixKitWebAnalytics.LiveHook`, which has its own (small) setup.

  ## Cost to a request

  The plug does three cheap things in the request process: a method/path check,
  one ETS read for settings, and `register_before_send/2`. A request other
  than `GET` costs the settings read only to see whether its path is a
  tracked API path. When the response is
  on its way out it builds a map and hands it to
  `PhoenixKitWebAnalytics.Collector`, which does the settings-dependent
  enrichment, the session-stitch query, and the insert **in a supervised task**.
  No database work happens while the client is waiting.

  ## API requests (off by default)

  Paths listed in `web_analytics_track_api_paths` (Settings, one pattern per
  line, matched like the exclusions) are recorded as `"api"` events instead:
  any method, any 2xx–4xx status (stored), JSON or not. They go through the
  same consent, Do Not Track, exclusion and bot rules, but they are not page
  views: no visit is started or joined, and no report of page views,
  visitors, visits, bounces, entry or exit pages counts them (see
  `PhoenixKitWebAnalytics.Reports.api_requests/2`). A speculative prefetch
  of one is not recorded. Each visitor is held to 60 such rows a minute, and
  each network to four times that
  (`config :phoenix_kit_web_analytics, api_events_per_minute: n`), past which
  they are dropped — an API-heavy client must not grow the table without
  bound.

  ## What is skipped

  Anything that isn't a person looking at a page:

    * non-`GET` requests, and non-2xx responses (a redirect isn't a page view)
      — except on the API paths below
    * responses that aren't `text/html`, so assets, JSON APIs, and file
      downloads never appear in reports (unless an API path lists them)
    * paths matching the exclusion patterns in settings (`/admin` and `/admin/*` among the defaults)
    * requests sending `DNT: 1` or `Sec-GPC: 1`, when
      `web_analytics_respect_dnt` is on (it is by default)
    * visitors whose answer doesn't allow it, when a
      `web_analytics_consent_*` mode waits for one — see
      `PhoenixKitWebAnalytics.Consent`
    * automated User-Agents, unless `web_analytics_track_bots` is on
    * anything explicitly marked with `skip/1`
    * requests from Tidewave's development tooling (an `x-tidewave-diagnostic`
      header): it fetches the page again after every live navigation, which
      would count each one twice

  ## Chrome's speculative prefetch

  A request Chrome marks as its own speculative load — the Speculation Rules
  API prefetching or prerendering a page a visitor hasn't clicked yet, carrying
  `Sec-Purpose: prefetch…` / `Purpose: prefetch` (legacy) — is still stored,
  since the owner wants to see the volume of prefetches, but flagged
  `bot: "prefetch"` on the raw hit (same mechanism as
  `PhoenixKitWebAnalytics.BotSignals`: `is_bot: true`,
  `metadata["bot"] = "prefetch"`). That keeps it out of every default
  visit/paid-visit count the same way any other declared bot is excluded, while
  staying visible under the existing "show bot traffic" report switch. See
  `PhoenixKitWebAnalytics.LiveHook`'s "Recovering a visitor served from a
  prefetch cache" for how the human's own click still gets attributed when
  Chrome serves this prefetch from cache instead of firing a second request.
  The flagged hit is its own visitor (see `:bot` in
  `PhoenixKitWebAnalytics.Collector`), so a prerender Chrome makes from the
  visitor's own browser doesn't become, or join, the visitor's visit.

  Only a navigational load is flagged. A `<link rel=prefetch>` of a page
  carries the same header but `Sec-Fetch-Dest: empty`, and Chrome serves the
  later click on it from its HTTP cache without a request the plug would
  see — so that request is counted as the page view it most likely is.

  ## The site's own people

  A request by a signed-in user holding a staff role
  (`web_analytics_internal_roles`) marks the client's network as a staff
  network — for any path, excluded ones included, since staff mostly work in
  `/admin`. See `PhoenixKitWebAnalytics.InternalTraffic`. Their page views
  are stored with the `admin` flag (`PhoenixKitWebAnalytics.TrafficFlags`).

  Who is signed in is read when the response is sent, not when this plug
  runs, so the plug may sit anywhere in the pipeline: PhoenixKit's own routes
  pipe through the host's `:browser` first and only then load the user
  (`:phoenix_kit_auto_setup`) and, for the admin, the scope. With a scope the
  roles come from it; with only `:phoenix_kit_current_user` (core's
  auto-setup) they come from a five-minute cache of the user's roles, looked
  up off the request on a miss — that request goes unnoted, the next one
  counts.

  ## Options

    * `:exclude` — extra path patterns on top of the ones in settings, e.g.
      `plug PhoenixKitWebAnalytics.Plug, exclude: ["/healthz", "/internal*"]`.
      A trailing `*` makes a pattern a prefix match. These apply to this
      plug's page views only: the LiveView hook can't see plug options, so a
      LiveView page to leave out entirely belongs in the
      `web_analytics_exclude_paths` setting, which both honour.
    * `:client_script` — `true` when every HTML page this copy sees loads
      the client script (`PhoenixKitWebAnalytics.js_sources/0`). While
      `web_analytics_client_script` is on, its page views are marked
      (`metadata["js"]`) the way a LiveView page running the hook is, so the
      no-JavaScript judgement (`PhoenixKitWebAnalytics.BotSignals`) can tell
      a visit whose script never reported — a scraper fetching HTML — on a
      site without LiveView pages. Only for pages that really include the
      script: a page without it never reports, and its visits would be
      flagged. Off by default. Unlike a live connection, the script reports
      only on a tracked click or when the page is left, and it can be stopped:
      **a visitor whose blocker stops the script is judged a bot too** (unless
      signed in), and one reading a single page past the two-hour judgement
      is flagged until the leave report lifts it. A browser sending Do Not Track or Global Privacy
      Control (the script stays silent for those) is never marked. Weigh that
      against the scrapers it catches.

  ## In the endpoint (opt-in)

  To count pages no router pipeline covers (controllers of another scope,
  pages served before the router), the plug can sit once in the host's
  `endpoint.ex` as well as the `:browser` pipeline (instead of it only on a
  site without LiveView pages — see below).
  `mix phoenix_kit.update` never puts it there; it is the host's choice:

      # lib/my_app_web/endpoint.ex — after remote-IP handling, before the router
      plug RemoteIp
      plug PhoenixKitWebAnalytics.Plug,
        include_paths: ["/*"],
        exclude_paths: ["/internal*"],
        api: :inherit
      plug MyAppWeb.Router

    * `:include_paths` — only these patterns are counted (default: every
      path). Same pattern rules as the exclusions.
    * `:exclude_paths` — left out on top of the settings' exclusions (the
      same as `:exclude`).
    * `:api` — `:inherit` (default) records the settings' API paths here;
      `false` leaves them out of this plug.
    * `:default_excludes` — any of the options above turns on a list of
      paths that are never a visitor's page (`default_excludes/0`:
      LiveDashboard and the mailbox under `/dev`, live reload, `/health`,
      `/healthz`, `/livez`, `/readyz`, `/ping`); `false` turns it off.

  **It must come after whatever rewrites `remote_ip`** (`RemoteIp`, a
  proxy-headers plug): it reads the client address when the response goes
  out, but the visitor hash and the internal-network check rely on the
  address being the visitor's by then — see "Client IP" below.

  Both copies may stay: the first to see a request it covers (the
  endpoint's) decides whether and how it is counted, and marks the conn, so
  the pipeline's copy never counts it again. A request outside a copy's
  `:include_paths`, or an API path under `api: false`, isn't its to decide:
  it passes untouched to the next copy. A path a copy excludes is decided —
  no later copy counts it. The pipeline's copy still writes the session notes
  (Do Not Track, the consent answer) the LiveView hook reads, since the
  endpoint runs before the session is fetched. **Keep the pipeline's copy
  on any site with LiveView pages:** without it no copy writes those notes,
  and the hook would count a Do Not Track visitor, or one who declined
  consent, on their LiveView navigations. A host that adds nothing to its
  endpoint behaves exactly as before.

  ## Client IP

  The client address is visitor-hash input, and stored only when the operator
  asks for it (`web_analytics_store_ip`, off by default). It is read the way PhoenixKit reads it for a login
  (`PhoenixKit.Utils.IpAddress.client_address/1`): a public
  `conn.remote_ip` is the visitor; a private or loopback one is a reverse
  proxy on the same box or network, and the visitor is the **last**
  `X-Forwarded-For` entry — the one that proxy appended; a visitor can send
  their own header, but not control what the proxy adds after it — then
  `X-Real-IP` when there is no readable `X-Forwarded-For`. A proxy that
  appends the port (`203.0.113.7:51234`, `[2001:db8::7]:443`) is read too.

  That trust needs no configuration, so the proxy must set or append
  `X-Forwarded-For` itself: one that only sets `X-Real-IP` passes the
  visitor's own header through. On an intranet where visitors have private
  addresses and reach the app directly, each of them can send it.

  Behind a chain — a CDN in front of a load balancer — the last entry is the
  CDN's address, not the visitor's. There, put a plug that rewrites
  `remote_ip` from the headers your infrastructure controls —
  [`remote_ip`](https://hex.pm/packages/remote_ip) — **before** this one; a
  public `remote_ip` is taken as is. The same goes for a CDN or proxy with a
  public address in front of the app: as a public peer its headers are
  ignored, and without `RemoteIp` every visitor is one of its addresses.

  Whether this works on a given install is checked on the traffic itself:
  each tracked page view is sampled in memory (`PhoenixKitWebAnalytics.IpHealth`),
  and the Settings page warns when every visitor looks like one internal
  address. `PhoenixKitWebAnalytics.ip_health/0` returns the same summary.

  `config :phoenix_kit_web_analytics, trust_x_forwarded_for: true` is
  deprecated and does nothing: the forwarded header from a private peer is
  always read.
  """

  @behaviour Plug

  import Plug.Conn

  alias PhoenixKitWebAnalytics.Collector
  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.Consent
  alias PhoenixKitWebAnalytics.InternalTraffic
  alias PhoenixKitWebAnalytics.IpHealth
  alias PhoenixKitWebAnalytics.Profiles
  alias PhoenixKitWebAnalytics.Tracking

  @country_headers ~w(cf-ipcountry x-vercel-ip-country fastly-geo-country x-country-code)
  @skip_key :phoenix_kit_web_analytics_skip
  @seen_key :phoenix_kit_web_analytics_seen
  @script_key :phoenix_kit_web_analytics_client_script
  @endpoint_options [:include_paths, :exclude_paths, :api, :default_excludes]
  # What the endpoint form leaves out by default: development dashboards and
  # the usual health and readiness checks — none of them a visitor's page.
  @default_excludes [
    "/dev/dashboard",
    "/dev/dashboard/*",
    "/dev/mailbox",
    "/dev/mailbox/*",
    "/phoenix/live_reload/*",
    "/health",
    "/health/*",
    "/healthz",
    "/healthz/*",
    "/livez",
    "/readyz",
    "/ping"
  ]

  @impl Plug
  def init(opts) do
    endpoint_form? = Enum.any?(@endpoint_options, &Keyword.has_key?(opts, &1))

    defaults =
      if endpoint_form? and Keyword.get(opts, :default_excludes, true),
        do: @default_excludes,
        else: []

    opts
    |> Keyword.put(
      :exclude,
      List.wrap(Keyword.get(opts, :exclude, [])) ++
        List.wrap(Keyword.get(opts, :exclude_paths, [])) ++ defaults
    )
    |> Keyword.put(:include_paths, include_paths(Keyword.get(opts, :include_paths)))
    |> Keyword.put(:api, api_option(Keyword.get(opts, :api, :inherit)))
  end

  defp include_paths(nil), do: nil
  defp include_paths(patterns), do: List.wrap(patterns)

  defp api_option(value) when value in [:inherit, false], do: value

  defp api_option(value) do
    raise ArgumentError,
          "PhoenixKitWebAnalytics.Plug: :api must be :inherit or false, got: #{inspect(value)}"
  end

  defp note_client_script(conn, opts) do
    if Keyword.get(opts, :client_script, false) == true and not outside_scope?(conn, opts),
      do: put_private(conn, @script_key, true),
      else: conn
  end

  @doc "The paths the endpoint form leaves out unless `default_excludes: false`."
  @spec default_excludes() :: [String.t()]
  def default_excludes, do: @default_excludes

  @impl Plug
  def call(conn, opts) do
    # Cheapest checks first: no settings read at all for anything already
    # marked to skip, or already seen by another copy of this plug (one in
    # the endpoint and one in a pipeline): the first to see a request
    # decides for it, so it is never counted twice.
    #
    # A later copy still writes the session notes (opt-out, consent), which
    # need the session an endpoint-level plug runs before.
    #
    # `client_script: true` is noted on the conn by any copy that has it and
    # is for this request: the page view is built when the response goes out,
    # so the pipeline's copy can declare it for a page the endpoint's copy
    # counts. A copy the request is outside the scope of says nothing about it.
    conn = note_client_script(conn, opts)

    cond do
      passed_over?(conn) -> conn
      seen?(conn) -> if conn.method == "GET", do: notes_only(conn, opts), else: conn
      outside_scope?(conn, opts) -> conn
      conn.method == "GET" -> conn |> mark_seen() |> maybe_register(opts)
      true -> conn |> mark_seen() |> maybe_register_api(opts)
    end
  end

  # A request this copy isn't for — outside its `include_paths:`, or one of
  # the settings' API paths with `api: false` — is left to the next copy
  # (or none) untouched, rather than decided here. Exclusions are decisions:
  # an excluded path is marked seen and counted by no copy.
  defp outside_scope?(conn, opts) do
    not included?(conn.request_path, Keyword.get(opts, :include_paths)) or
      (Keyword.get(opts, :api) == false and
         api_path?(conn.request_path, Config.collection_config()))
  end

  defp notes_only(conn, opts) do
    register_tracking(conn, collection_config(opts), Keyword.put(opts, :count?, false))
  end

  defp passed_over?(conn), do: skipped?(conn) or replay_frame?(conn) or diagnostic?(conn)

  defp seen?(conn), do: conn.private[@seen_key] == true
  defp mark_seen(conn), do: put_private(conn, @seen_key, true)

  # `api: false` leaves the settings' API paths to another plug (or none).
  defp collection_config(opts) do
    case Keyword.get(opts, :api, :inherit) do
      false -> %{Config.collection_config() | api_paths: []}
      _inherit -> Config.collection_config()
    end
  end

  @doc """
  Marks a request as not-to-be-tracked.

  Useful for endpoints that render HTML but aren't pages — a preview iframe, a
  health check that returns a status page, a LiveView upload target:

      conn |> PhoenixKitWebAnalytics.Plug.skip() |> render("preview.html")

  Also honoured when set before this plug runs, e.g. from an earlier plug.
  """
  @spec skip(Plug.Conn.t()) :: Plug.Conn.t()
  def skip(conn), do: put_private(conn, @skip_key, true)

  @doc "Whether this request has been marked to skip tracking."
  @spec skipped?(Plug.Conn.t()) :: boolean()
  def skipped?(conn), do: conn.private[@skip_key] == true

  # ── internals ─────────────────────────────────────────────────────────────

  # The session-recording player loads the recorded page behind the replay;
  # an admin watching a visit is not a page view of it.
  defp replay_frame?(conn), do: String.contains?(conn.query_string, "pk_replay=1")

  # Tidewave (development) re-fetches a page after each live navigation to
  # diagnose it; that fetch is not a visitor's.
  defp diagnostic?(conn), do: get_req_header(conn, "x-tidewave-diagnostic") != []

  defp maybe_register(conn, opts) do
    config = collection_config(opts)

    conn
    |> register_tracking(config, opts)
    |> register_staff_note(config)
  end

  @server_timing "pk-analytics;desc=\"quiet\""

  @doc """
  Whether the client script has nothing to ask the server on a page: no
  session recording, and no device measurements to take. The script then
  skips its `GET …/recording` — see `note_quiet_client/2`.
  """
  @spec quiet_client?(map()) :: boolean()
  def quiet_client?(config) do
    not (config.enabled? and
           (config.recording? or (config.client_script? and config.store_signals?)))
  end

  # The client script asks `GET …/recording` once a page whether to record
  # it and whether to measure the device. When neither can be yes, the page's
  # own response says so in a `Server-Timing` entry, which the script reads
  # from the page's navigation timing — no extra request, and nothing added
  # to the page itself. A page without it (another pipeline, a cached copy
  # from before) asks as it always did.
  #
  # Added as the response goes out, so a `Server-Timing` the controller set
  # is joined rather than replaced, and left off a response a shared cache
  # (a CDN, a proxy) may keep: a stored copy would go on saying "quiet" after
  # recording is switched on, for as long as it is served.
  #
  # Only on a page this plug counts: excluded paths, opted-out visitors and a
  # switched-off module send the page as it was.
  defp note_quiet_client(conn, config) do
    if quiet_client?(config) and not shared_cacheable?(conn) do
      value =
        case get_resp_header(conn, "server-timing") do
          [] -> @server_timing
          existing -> Enum.join(existing ++ [@server_timing], ", ")
        end

      put_resp_header(conn, "server-timing", value)
    else
      conn
    end
  end

  @surrogate_headers ~w(surrogate-control cdn-cache-control cloudflare-cdn-cache-control)

  defp shared_cacheable?(conn) do
    cache_control =
      conn |> get_resp_header("cache-control") |> Enum.join(",") |> String.downcase()

    directives = cache_control |> String.split(",") |> Enum.map(&String.trim/1)

    not Enum.any?(directives, &(&1 in ["private", "no-store"])) or
      String.contains?(cache_control, ["public", "s-maxage"]) or
      Enum.any?(@surrogate_headers, &(get_resp_header(conn, &1) != []))
  end

  # A request other than GET is only ever an API hit; nothing is noted in
  # the session for it.
  defp maybe_register_api(conn, opts) do
    config = collection_config(opts)

    if config.enabled? and api_path?(conn.request_path, config) and
         trackable_path?(conn.request_path, config, opts) and not opted_out?(conn, config) do
      started_at = System.monotonic_time(:microsecond)
      bot_reason = Tracking.prefetch_reason(conn)

      register_before_send(conn, fn ready ->
        track(ready, started_at, {bot_reason, Consent.for_conn(ready, config)}, config)
      end)
    else
      conn
    end
  end

  defp api_path?(_path, %{api_paths: []}), do: false
  defp api_path?(path, %{api_paths: patterns}), do: Config.excluded?(path, patterns)

  defp register_tracking(conn, config, opts) do
    cond do
      not config.enabled? ->
        conn

      # Noted whatever the path: a visitor who arrives on an excluded page
      # and live-navigates on is still to be left alone by the hook.
      opted_out?(conn, config) ->
        remember_opt_out(conn)

      # Before the path check, like the opt-out: the hook reads the note on
      # whichever page the visitor live-navigates to next.
      Consent.needed?(config) and not session_fetched?(conn) ->
        # The endpoint runs before the router. A host consent source may
        # depend on assigns or the session that the pipeline loads.
        register_pageview(conn, config, opts, :deferred)

      Consent.needed?(config) ->
        answer = Consent.answer(conn, config)

        conn
        |> forget_opt_out()
        |> Consent.remember(answer)
        |> register_pageview(config, opts, Consent.permissions(config, answer))

      true ->
        conn |> forget_opt_out() |> register_pageview(config, opts, Consent.all())
    end
  end

  defp register_pageview(conn, config, opts, consent) do
    if Keyword.get(opts, :count?, true) and trackable_path?(conn.request_path, config, opts) do
      started_at = System.monotonic_time(:microsecond)
      bot_reason = Tracking.prefetch_reason(conn)

      register_before_send(conn, fn conn ->
        track(conn, started_at, {bot_reason, consent}, config)
      end)
    else
      conn
    end
  end

  # Whatever the path or opt-out: staff mostly work on excluded paths, and
  # their network counts whatever they ask for. Registered last so it runs
  # first (before_send callbacks run in reverse): the page view of the
  # request that marks the network already carries the mark.
  defp register_staff_note(conn, %{enabled?: true, admin_network_hours: hours} = config)
       when hours > 0,
       do: register_before_send(conn, &note_staff(&1, config))

  defp register_staff_note(conn, _config), do: conn

  # As the response goes out — after the pipeline and the controller have put
  # the user (or scope) in assigns. In the request process, from memory: no
  # query; a broadcast only when the network is new or past half its time.
  #
  # On a role-cache miss the lookup runs off the request and notes the
  # address itself when the user turns out to be staff.
  defp note_staff(conn, config) do
    case Tracking.current_user_uuid(conn.assigns) do
      nil ->
        conn

      user_uuid ->
        ip = Tracking.client_ip(conn)
        hit = %{roles: Tracking.current_roles(conn.assigns), user_uuid: user_uuid, ip: ip}

        if InternalTraffic.staff_hit?(hit, config),
          do: InternalTraffic.note_admin_network(ip, config)

        conn
    end
  rescue
    _ -> conn
  catch
    :exit, _ -> conn
  end

  # The LiveView socket can't see request headers, so a DNT / GPC visitor is
  # noted in the session for `PhoenixKitWebAnalytics.LiveHook` to honour. Only
  # opted-out visitors get the key, and only when the host already fetched a
  # session — this plug never starts one.
  defp remember_opt_out(conn) do
    key = Tracking.dnt_session_key()

    if session_fetched?(conn) and get_session(conn, key) != true do
      put_session(conn, key, true)
    else
      conn
    end
  end

  # The note holds only as long as the signal does: a visitor whose browser
  # stopped sending it (or a site that stopped honouring it) is no longer
  # opted out, and without this the hook would leave them alone until the
  # session expired. Only a session the host already fetched is touched.
  defp forget_opt_out(conn) do
    key = Tracking.dnt_session_key()

    if session_fetched?(conn) and get_session(conn, key) != nil,
      do: delete_session(conn, key),
      else: conn
  end

  defp session_fetched?(conn), do: conn.private[:plug_session_fetch] == :done

  defp trackable_path?(path, config, opts) do
    included?(path, Keyword.get(opts, :include_paths)) and
      not Config.excluded?(path, config.exclusions) and
      not Config.excluded?(path, Keyword.get(opts, :exclude, []))
  end

  # `include_paths:` narrows the plug to those patterns; unset, every path.
  defp included?(_path, nil), do: true
  defp included?(path, patterns), do: Config.excluded?(path, patterns)

  defp opted_out?(conn, %{respect_dnt?: true}) do
    header(conn, "dnt") == "1" or header(conn, "sec-gpc") == "1"
  end

  defp opted_out?(_conn, _config), do: false

  # Runs in the request process, so it must stay allocation-light and must
  # return the conn untouched.
  defp track(conn, started_at, {bot_reason, :deferred}, config),
    do: track(conn, started_at, {bot_reason, Consent.for_conn(conn, config)}, config)

  defp track(conn, started_at, {bot_reason, consent}, config) do
    cond do
      skipped?(conn) ->
        conn

      api_path?(conn.request_path, config) ->
        track_api(conn, started_at, bot_reason, consent)
        conn

      html_pageview?(conn) ->
        track_pageview(conn, started_at, {bot_reason, consent}, config)
        note_quiet_client(conn, config)

      true ->
        conn
    end
  rescue
    # Nothing in the analytics path may break a response that was otherwise
    # about to be sent successfully.
    _ -> conn
  end

  # A speculative prefetch of an API path is nobody's request.
  defp track_api(conn, started_at, nil, consent) when conn.status in 200..499 do
    %{
      event_type: "api",
      event_name: conn.method,
      path: conn.request_path,
      site: conn.host,
      ip: Tracking.client_ip(conn),
      user_agent: header(conn, "user-agent"),
      user_uuid: Tracking.current_user_uuid(conn.assigns),
      roles: Tracking.current_roles(conn.assigns),
      status: conn.status,
      duration_ms: div(System.monotonic_time(:microsecond) - started_at, 1000),
      location: edge_location(conn),
      consent: consent
    }
    |> Collector.track_async()
  end

  defp track_api(_conn, _started_at, _bot_reason, _consent), do: :ok

  defp track_pageview(conn, started_at, {bot_reason, consent}, config) do
    duration_ms = div(System.monotonic_time(:microsecond) - started_at, 1000)
    ip = Tracking.client_ip(conn)
    IpHealth.sample(conn, ip)

    conn
    |> build_hit(ip, duration_ms, bot_reason, config)
    |> Map.put(:consent, consent)
    |> put_headers(conn, config)
    |> Collector.track_async()
  end

  defp html_pageview?(conn) do
    conn.status in 200..299 and html_response?(conn)
  end

  defp html_response?(conn) do
    case get_resp_header(conn, "content-type") do
      [content_type | _] -> String.contains?(content_type, "text/html")
      [] -> false
    end
  end

  defp build_hit(conn, ip, duration_ms, bot_reason, config) do
    query_params = fetch_campaign_params(conn)

    %{
      event_type: "pageview",
      path: conn.request_path,
      site: conn.host,
      referrer: header(conn, "referer"),
      query_params: query_params,
      ip: ip,
      user_agent: header(conn, "user-agent"),
      language: header(conn, "accept-language"),
      user_uuid: Tracking.current_user_uuid(conn.assigns),
      roles: Tracking.current_roles(conn.assigns),
      status: conn.status,
      duration_ms: duration_ms,
      location: edge_location(conn),
      metadata: page_metadata(conn, config),
      bot: bot_reason
    }
  end

  # Only when the operator keeps request headers (see Profiles); otherwise
  # they are never copied out of the conn.
  defp put_headers(%{consent: %{profile: true}} = hit, conn, %{
         store_headers?: true,
         store_ip: store_ip
       }),
       do: Map.put(hit, :headers, Profiles.request_headers(conn, store_ip == :full))

  defp put_headers(hit, _conn, _config), do: hit

  # What the page will report if its visitor runs JavaScript: a live
  # connection (`"lv"`), or the client script (`"js"`, from the
  # `client_script: true` option, only while the setting accepts its reports —
  # otherwise none would ever come — and never for a browser sending Do Not
  # Track or Global Privacy Control, which the script stays silent for). See
  # `PhoenixKitWebAnalytics.BotSignals`.
  defp page_metadata(conn, config) do
    live = live_metadata(conn)

    if conn.private[@script_key] == true and config.client_script? and not privacy_signal?(conn),
      do: Map.put(live, "js", true),
      else: live
  end

  defp privacy_signal?(conn), do: header(conn, "dnt") == "1" or header(conn, "sec-gpc") == "1"

  # A page whose LiveView runs `PhoenixKitWebAnalytics.LiveHook` will report
  # its live connection; one that never does ran no JavaScript (see
  # `PhoenixKitWebAnalytics.BotSignals`). Read off the route's live_session.
  defp live_metadata(conn) do
    case conn.private[:phoenix_live_view] do
      {_view, _opts, session} ->
        if PhoenixKitWebAnalytics.LiveHook.runs_in?(session), do: %{"lv" => true}, else: %{}

      _ ->
        %{}
    end
  end

  # Only the campaign parameters are read out; the rest of the query string is
  # deliberately never looked at, let alone stored (see `Collector`).
  defp fetch_campaign_params(conn) do
    case conn.query_params do
      %Plug.Conn.Unfetched{} -> Tracking.campaign_params(conn.query_string)
      params when is_map(params) -> Map.take(params, Tracking.campaign_param_names())
    end
  rescue
    _ -> %{}
  end

  # Most CDNs already resolved the country at the edge; using it avoids needing
  # an IP database at all.
  defp edge_location(conn) do
    case country_header(conn) do
      nil ->
        nil

      code ->
        %{
          country_code: code,
          region: header(conn, "x-vercel-ip-country-region"),
          city: conn |> header("x-vercel-ip-city") |> decode_city()
        }
    end
  end

  defp country_header(conn) do
    Enum.find_value(@country_headers, fn name ->
      case header(conn, name) do
        code when is_binary(code) and byte_size(code) == 2 and code != "XX" -> String.upcase(code)
        _ -> nil
      end
    end)
  end

  defp decode_city(nil), do: nil

  defp decode_city(city) do
    URI.decode(city)
  rescue
    # A malformed %-escape in the header.
    ArgumentError -> nil
  end

  defp header(conn, name) do
    case get_req_header(conn, name) do
      [value | _] when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end
end
