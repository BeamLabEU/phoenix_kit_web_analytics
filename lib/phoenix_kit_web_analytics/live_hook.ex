defmodule PhoenixKitWebAnalytics.LiveHook do
  @moduledoc """
  Everything a visitor does on a LiveView page, recorded server-side from the
  socket — the module's client script isn't needed for any of it.

  `PhoenixKitWebAnalytics.Plug` sees HTTP requests, which covers the first load
  of a page. Once a LiveView is connected, the visitor's clicks, form submits
  and navigations travel over the websocket instead, and that's where this hook
  sits. It records:

    * **Page views for live navigation** — `push_navigate`, `push_patch`,
      `<.link navigate>` / `<.link patch>` change the URL without an HTTP
      request, so the plug never sees them.
    * **Page views served from Chrome's prefetch cache** — a page Chrome
      prefetched or prerendered and the visitor then opened never reaches the
      plug; with the host's connect params, its first connect is counted
      instead. See "Recovering a visitor served from a prefetch cache" below.
    * **Interactions** — every `phx-click`, `phx-submit`, `phx-keydown` … event
      the LiveView handles, by event name (`"add_to_cart"`, `"save"`). Form
      contents are never recorded; see "What an interaction stores" below.
    * **Leaving** — the page is registered with
      `PhoenixKitWebAnalytics.LivePresence`, which records a `"leave"` event
      with the time spent on the page when the LiveView process ends, and
      powers the "on the site right now" view.

  Attach it in the host's `live_session`, after whatever mounts the current
  user, so logged-in visitors are attributed:

      live_session :public,
        on_mount: [
          {PhoenixKitWeb.Users.Auth, :phoenix_kit_mount_current_scope},
          {PhoenixKitWebAnalytics.LiveHook, :track_navigation}
        ] do
        live "/", HomeLive
        live "/pricing", PricingLive
      end

  A `live_session` the host doesn't write takes the hook another way.
  PhoenixKit's own pages get it from the host's config, which core prepends to
  each of their `on_mount` lists:

      config :phoenix_kit,
        extra_live_session_on_mount: [{PhoenixKitWebAnalytics.LiveHook, :track_navigation}]

  A library's `live_session` (LiveDashboard, for one) takes it in the library's
  own `on_mount:` option, and a `live` route outside any `live_session` (the
  router names that one `:default`) has to be wrapped in one first. Pages that
  shouldn't be tracked at all go in the "Excluded paths" setting. `coverage/1`
  finds the tracked pages that run without the hook; Settings and the
  dashboard warn about them.

  ## Requires connect_info on the socket

  The hook needs the same two inputs the plug has — client IP and User-Agent —
  because they feed the daily visitor hash. Without them a LiveView navigation
  would hash to a *different* visitor than the page load that preceded it,
  inflating the visitor count. Rather than record data it knows to be wrong, the
  hook does nothing unless the endpoint provides them:

      socket "/live", Phoenix.LiveView.Socket,
        websocket: [connect_info: [:peer_data, :x_headers, :user_agent, session: @session_options]],
        longpoll: [connect_info: [:peer_data, :x_headers, :user_agent, session: @session_options]]

  The keys must be listed **on both transports**: LiveView falls back to long
  polling when a websocket can't be opened (a corporate proxy, a flaky
  network), and a visitor on the fallback transport is invisible to this hook
  if only `websocket:` carries them. If `:peer_data` or `:user_agent` is
  missing the hook stays inert, counts the skip (as below) and only full page
  loads are counted — check this first if LiveView activity isn't showing up.

  `:x_headers` is what lets the hook see the visitor behind a reverse proxy:
  when the socket's peer is a private or loopback address (the proxy), the
  visitor's address is the forwarded one, read by the same rule as the plug
  (see "Client IP" in `PhoenixKitWebAnalytics.Plug`). Without `:x_headers`
  such a socket can't name its visitor — a proxy, a container network and
  `localhost` in development look the same — so the hook stays inert for it —
  no page view, no interaction, no "Right now" entry — and counts the skip;
  Settings then shows a warning. With `:x_headers` listed and no proxy in
  front (development, a LAN), the peer is the visitor. The same headers
  carry an `x-accept-language`, when a proxy sets one, for the visitor's
  language.

  ## Not double-counted

  A page load is an ordinary HTTP response the plug already recorded, so the
  `handle_params` that follows the connected mount is not counted again. A live
  navigation is told apart by LiveView's `_live_referer` connect parameter,
  which the client sends only when it arrived by `push_navigate` / `<.link
  navigate>`. A **reconnect** (a deploy, a dropped network) remounts with
  `_mounts > 0` and is never counted — the visitor didn't go anywhere. The one
  page load the hook does count is one the plug never saw: see "Recovering a
  visitor served from a prefetch cache" below.

  ## What an interaction stores

  The event name, the page it happened on, and — only for parameter names
  listed in the `web_analytics_event_params` setting (`tab`, `view`, `step` …
  by default) — short scalar values, so "switched to the *pricing* tab" is
  visible. Everything else in the params is discarded before it leaves the
  LiveView process: form fields, free text, uploads.

  Form *typing* (`phx-change`, recognisable by its `"_target"` parameter) is
  not recorded at all, and neither are event names listed in the
  `web_analytics_ignore_events` setting. The same event repeated within a
  second on one page counts once, so a double-click or a key held down is one
  interaction.

  Events handled by a LiveComponent (`phx-target={@myself}`) run in the
  component, not the LiveView, and are not seen by this hook.

  ## Do Not Track

  The socket can't see request headers, so the plug notes a `DNT: 1` /
  `Sec-GPC: 1` visitor in the session and this hook reads it from there; such
  a visitor's LiveView activity is not recorded either. That needs the plug to
  run after `:fetch_session`, as it does in a standard `:browser` pipeline.
  The plug takes the note back on the first request without the signal.

  ## Consent

  The visitor's answer under the `web_analytics_consent_*` rules reaches the
  hook the same way, as a note in the session
  (`PhoenixKitWebAnalytics.Consent`). A session without that note is read as
  a visitor who objected and has not answered, so while a rule waits for an
  answer nothing is recorded here until the plug has written one.

  ## Recovering a visitor served from a prefetch cache

  When Chrome delivers a page from a Speculation-Rules prefetch (or a
  prerender gets activated), it makes no second HTTP request for it — the
  human's click never reaches `PhoenixKitWebAnalytics.Plug` at all. Only this
  hook's first `handle_params` after the connected mount sees them, with the
  socket's real IP, so that connect is treated as a page view precisely when
  it looks like one of these deliveries and isn't a reconnect of an
  already-counted page (`_mounts == 0`, the same guard `live_navigation?/1`
  uses).

  The module's optional client script (`PhoenixKitWebAnalytics.js_sources/0`)
  doesn't report these deliveries — the socket's connect params are the
  host's — so the host reports them itself, by sending these LiveSocket
  connect params from its own `assets/js/app.js` and connecting only once a
  prerendered page is actually shown:

      const nav = () => performance.getEntriesByType("navigation")[0]

      let liveSocket = new LiveSocket("/live", Socket, {
        // A function, so the values are read when the socket connects.
        params: () => ({
          _csrf_token: csrfToken,
          nav_delivery: nav()?.deliveryType,
          prerendered: (nav()?.activationStart ?? 0) > 0,
          prerendering: document.prerendering === true,
          doc_referrer: document.referrer || null
        })
      })

      // Chrome runs a prerendered page's JavaScript before anyone opens it.
      // It holds back a WebSocket until then, but LiveView's long-poll
      // fallback would join anyway and count a page nobody saw.
      if (document.prerendering) {
        document.addEventListener("prerenderingchange", () => liveSocket.connect(), {once: true})
      } else {
        liveSocket.connect()
      }

  `deliveryType === "navigational-prefetch"` is Chrome/Edge 117+ only (MDN
  `PerformanceResourceTiming.deliveryType`) — empty or undefined elsewhere, so
  the hook simply never sees it on Firefox or Safari, which don't do this
  prefetching. `prerendered` is true once a prerendered page has been
  activated (`activationStart > 0`). `prerendering` is a guard for a page
  that connects anyway while it is still being prerendered: such a connect is
  never counted. `doc_referrer` (`document.referrer`) is the only way to
  recover a referrer for this page at all, since no plug request ever fired
  for it.

  Only LiveView pages are recovered. A controller-rendered page Chrome served
  from its prefetch cache has no socket to connect, so the visitor's click on
  it is not counted at all (its prefetch is stored, flagged as a bot's).

  See `PhoenixKitWebAnalytics.Plug`'s `bot: "prefetch"` flag for the phantom
  side of this: the speculative request Chrome makes on its own, which the
  visitor may never open.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, get_connect_info: 2, get_connect_params: 1]

  require Logger

  alias PhoenixKitWebAnalytics.BotSignals
  alias PhoenixKitWebAnalytics.Collector
  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.Consent
  alias PhoenixKitWebAnalytics.InternalTraffic
  alias PhoenixKitWebAnalytics.LivePresence
  alias PhoenixKitWebAnalytics.Referrer
  alias PhoenixKitWebAnalytics.Tracking
  alias PhoenixKitWebAnalytics.UserAgent

  @hook_name :phoenix_kit_web_analytics
  @client_key :__phoenix_kit_web_analytics_client
  @state_key :__phoenix_kit_web_analytics_state

  # The same event within this window on one page counts once.
  @repeat_window_ms 1_000
  @max_param_value 60

  @doc """
  Which of `router`'s LiveView pages run this hook. A path the
  `web_analytics_exclude_paths` setting leaves out (the admin, by default) isn't
  expected to run it and isn't counted; the plug's own `:exclude` option isn't
  visible to this read. A leading locale parameter (`/:locale/...`) is read
  past, so a localized route and its bare twin are one page.

  `:unhooked` is each live_session with pages that don't run the hook, with
  how many pages, sorted by name (`:default` is a `live` route outside any
  live_session). On those pages live navigation, clicks
  and exits go unrecorded, and so does the live connection
  `PhoenixKitWebAnalytics.BotSignals` reads to tell a visitor who ran no
  JavaScript — for them that check is off. Settings and the dashboard warn
  about it.
  """
  @spec coverage(module() | nil) :: %{
          hooked: non_neg_integer(),
          unhooked: [{atom(), pos_integer()}]
        }
  def coverage(router) when is_atom(router) and not is_nil(router) do
    if Code.ensure_loaded?(router) and function_exported?(router, :__routes__, 0) do
      exclusions = Config.collection_config().exclusions

      {hooked, unhooked} =
        router
        |> tracked_pages(exclusions)
        |> Enum.split_with(fn {_page, session} -> runs_in?(session) end)

      %{
        hooked: length(hooked),
        unhooked:
          unhooked
          |> Enum.frequencies_by(fn {_page, session} -> session_name(session) end)
          |> Enum.sort()
      }
    else
      %{hooked: 0, unhooked: []}
    end
  rescue
    error ->
      Logger.debug("[WebAnalytics] could not read the live routes: #{Exception.message(error)}")
      %{hooked: 0, unhooked: []}
  end

  def coverage(_router), do: %{hooked: 0, unhooked: []}

  @doc false
  # Whether a live_session (as the router keeps it) mounts this hook.
  @spec runs_in?(term()) :: boolean()
  def runs_in?(%{extra: %{on_mount: hooks}}) when is_list(hooks),
    do: Enum.any?(hooks, &match?(%{id: {__MODULE__, _}}, &1))

  def runs_in?(_session), do: false

  # One `{page, live_session}` per tracked page: PhoenixKit routes each page
  # twice, with and without `/:locale`, and the two count once. Check the
  # original path first so Config reads past at most one locale segment.
  defp tracked_pages(router, exclusions) do
    for %{path: path, metadata: %{phoenix_live_view: {_view, _action, _opts, session}}} <-
          Phoenix.Router.routes(router),
        not Config.excluded?(path, exclusions),
        page = unparameterized(path),
        uniq: true do
      {page, session}
    end
  end

  defp session_name(%{name: name}), do: name
  defp session_name(_session), do: nil

  defp unparameterized("/:locale/" <> rest), do: "/" <> rest
  defp unparameterized("/:locale"), do: "/"
  defp unparameterized(path), do: path

  @doc """
  `on_mount` callback. Use `:track_navigation`.
  """
  @spec on_mount(
          :track_navigation,
          map() | :not_mounted_at_router,
          map(),
          Phoenix.LiveView.Socket.t()
        ) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:track_navigation, _params, session, socket) do
    # A LiveView rendered outside the router (live_render from a controller)
    # has no router, and LiveView refuses a handle_params hook there; the
    # plug already counted its page load.
    if Phoenix.LiveView.connected?(socket) and not is_nil(socket.router) and
         not opted_out?(session) and not prerendering?(socket) do
      mount_connected(socket, session)
    else
      # The plug owns the dead render; an unactivated prerender has no
      # visitor activity to watch, including patches, interactions and exits.
      {:cont, socket}
    end
  end

  defp mount_connected(socket, session) do
    case client_info(socket) do
      nil ->
        {:cont, socket}

      client ->
        # The socket can't see the consent cookie; what the plug noted in the
        # session at the page load stands until the next one.
        config = Config.collection_config()

        client =
          client
          |> Map.put(:consent_context, %{
            session: Map.take(session, [Consent.session_key()]),
            category: config.consent_category
          })
          |> Consent.refresh(config)

        socket =
          socket
          |> assign(@client_key, client)
          |> assign(@state_key, %{
            first?: true,
            live_navigation?: live_navigation?(socket),
            live_referer: live_referer(socket),
            uri: nil,
            last_event: nil
          })
          |> attach_hook(@hook_name, :handle_params, &handle_params/3)
          |> attach_hook(@hook_name, :handle_event, &handle_event/3)

        {:cont, socket}
    end
  end

  defp handle_params(_params, uri, socket) do
    socket = refresh_client(socket)
    state = socket.assigns[@state_key]
    parsed = URI.parse(uri)
    path = parsed.path || "/"

    cond do
      state.first? ->
        # The connected mount's own handle_params. Counted when the visitor
        # got here by live navigation, or when Chrome served this connect
        # from its own prefetch cache (no plug request ever fired for it) —
        # otherwise a page load was already recorded by the plug during the
        # dead render.
        track_first_connect(socket, parsed, state)

        if watchable?(path, socket.assigns[@client_key]) do
          LivePresence.watch(self(), socket.assigns[@client_key], %{
            path: path,
            site: Referrer.normalize_host(parsed.host),
            user_uuid: Tracking.current_user_uuid(socket.assigns),
            referrer: state.live_referer,
            flags: visit_flags(socket)
          })
        end

      same_path?(state.uri, parsed) ->
        # A patch that only changed the query string (a filter, a page of
        # results) is the same page.
        :ok

      true ->
        track_pageview(socket, parsed, state.uri)

        if watchable?(path, socket.assigns[@client_key]) do
          LivePresence.navigate(self(), path, socket.assigns[@client_key], %{
            site: Referrer.normalize_host(parsed.host),
            user_uuid: Tracking.current_user_uuid(socket.assigns),
            flags: visit_flags(socket)
          })
        else
          LivePresence.unwatch(self())
        end
    end

    {:cont, assign(socket, @state_key, %{state | first?: false, uri: uri, last_event: nil})}
  end

  defp handle_event(event, params, socket) do
    socket = refresh_client(socket)
    state = socket.assigns[@state_key]
    now = System.monotonic_time(:millisecond)

    if record_event?(event, params, state, now) do
      track_interaction(socket, event, params, state.uri)
      {:cont, assign(socket, @state_key, %{state | last_event: {event, now}})}
    else
      {:cont, socket}
    end
  end

  defp refresh_client(socket) do
    client = Consent.refresh(socket.assigns[@client_key], Config.collection_config())
    unless measured?(client), do: LivePresence.unwatch(self())
    assign(socket, @client_key, client)
  end

  # ── what gets recorded ────────────────────────────────────────────────────

  defp record_event?(event, params, state, now) do
    is_binary(event) and is_binary(state.uri) and not form_change?(params) and
      not repeated?(state.last_event, event, now) and
      not Config.ignored_event?(event)
  end

  # LiveView adds `_target` to the params of every phx-change event.
  defp form_change?(%{"_target" => _}), do: true
  defp form_change?(_params), do: false

  defp repeated?({event, at}, event, now), do: now - at < @repeat_window_ms
  defp repeated?(_last, _event, _now), do: false

  defp track_first_connect(socket, parsed, state) do
    cond do
      state.live_navigation? ->
        track_pageview(socket, parsed, state.live_referer)

      prefetch_delivered?(socket) ->
        track_pageview(socket, parsed, prefetch_referrer(socket), "prefetch_connect")

      true ->
        :ok
    end
  end

  defp track_pageview(socket, parsed, referrer, source \\ "live_navigation") do
    path = parsed.path || "/"

    if trackable_path?(path) do
      client = socket.assigns[@client_key] || %{}

      Collector.track_async(%{
        event_type: "pageview",
        path: path,
        site: parsed.host,
        referrer: referrer,
        query_params: Tracking.campaign_params(parsed.query),
        ip: client[:ip],
        user_agent: client[:user_agent],
        language: client[:language],
        user_uuid: Tracking.current_user_uuid(socket.assigns),
        roles: Tracking.current_roles(socket.assigns),
        status: 200,
        metadata: %{"source" => source},
        consent: client[:consent] || Consent.all(),
        consent_context: client[:consent_context]
      })
    end
  end

  defp track_interaction(socket, event, params, uri) do
    parsed = URI.parse(uri)
    path = parsed.path || "/"

    if trackable_path?(path) do
      client = socket.assigns[@client_key] || %{}

      Collector.track_async(%{
        event_type: "interaction",
        event_name: event,
        path: path,
        site: parsed.host,
        ip: client[:ip],
        user_agent: client[:user_agent],
        language: client[:language],
        user_uuid: Tracking.current_user_uuid(socket.assigns),
        roles: Tracking.current_roles(socket.assigns),
        metadata: interaction_metadata(params),
        consent: client[:consent] || Consent.all(),
        consent_context: client[:consent_context]
      })
    end
  end

  defp interaction_metadata(params) do
    base = %{"source" => "live_event"}

    case recorded_params(params) do
      empty when map_size(empty) == 0 -> base
      values -> Map.put(base, "params", values)
    end
  end

  # Only allow-listed names, only short scalar values. Nothing else in the
  # params is ever copied out of the LiveView process.
  defp recorded_params(params) when is_map(params) do
    allowed = Config.event_params()

    params
    |> Map.take(allowed)
    |> Enum.flat_map(fn
      {key, value} when is_binary(value) and value != "" ->
        [{key, String.slice(value, 0, @max_param_value)}]

      {key, value} when is_integer(value) or is_boolean(value) ->
        [{key, to_string(value)}]

      _ ->
        []
    end)
    |> Map.new()
  end

  defp recorded_params(_params), do: %{}

  defp trackable_path?(path) do
    config = Config.collection_config()

    config.enabled? and not Config.excluded?(path, config.exclusions) and
      not api_path?(path, config)
  end

  # A path listed under API requests is never a page view, live or not: the
  # plug records its request as an "api" event, so its socket adds nothing.
  defp api_path?(_path, %{api_paths: []}), do: false
  defp api_path?(path, %{api_paths: patterns}), do: Config.excluded?(path, patterns)

  # What "Right now" lists, and so what a leave is recorded for, follows the
  # same rules as a page view: tracking on, the path not excluded, and no
  # automated visitor unless bots are being recorded.
  defp watchable?(path, client) do
    config = Config.collection_config()

    config.enabled? and not Config.excluded?(path, config.exclusions) and
      not api_path?(path, config) and
      (config.track_bots? or not UserAgent.bot?(client && client[:user_agent])) and
      measured?(client)
  end

  # A visitor whose visits may not be counted is not listed as on a page
  # either, and leaves no leave.
  defp measured?(%{consent: %{measurement: false}}), do: false
  defp measured?(_client), do: true

  # What "Right now" leaves out by default: the open page's own flags,
  # worked out like a hit's (from memory, no query).
  defp visit_flags(socket) do
    InternalTraffic.flags(
      %{
        ip: socket.assigns[@client_key][:ip],
        user_uuid: Tracking.current_user_uuid(socket.assigns),
        roles: Tracking.current_roles(socket.assigns)
      },
      Config.collection_config()
    )
  end

  defp same_path?(nil, _parsed), do: false
  defp same_path?(previous, parsed), do: URI.parse(previous).path == parsed.path

  @doc """
  The visitor behind a LiveView, as the hook read them at mount: address,
  User-Agent, language and what they allowed. `nil` when the hook didn't run
  on this socket's `live_session` (or couldn't name the visitor), and before
  the socket connects.

  `PhoenixKitWebAnalytics.track_event/2` reads it for `socket:`.
  """
  @spec visitor(Phoenix.LiveView.Socket.t()) :: map() | nil
  def visitor(%Phoenix.LiveView.Socket{assigns: assigns}), do: assigns[@client_key]

  @doc """
  The path of the page a LiveView is on, as the hook last saw it. `nil` when
  the hook didn't run on this socket, and before its first `handle_params`.
  """
  @spec path(Phoenix.LiveView.Socket.t()) :: String.t() | nil
  def path(%Phoenix.LiveView.Socket{assigns: assigns}) do
    case assigns[@state_key] do
      %{uri: uri} when is_binary(uri) -> URI.parse(uri).path
      _ -> nil
    end
  end

  # ── connection facts ──────────────────────────────────────────────────────

  defp opted_out?(session) when is_map(session), do: session[Tracking.dnt_session_key()] == true
  defp opted_out?(_session), do: false

  # nil (rather than an empty map) signals "can't identify this visitor the same
  # way the plug would" — see the moduledoc. Every such socket is counted as
  # skipped, which pauses the no-JavaScript bot judgement while visits are
  # being missed: one behind a proxy without `:x_headers`, and one on an
  # endpoint whose `connect_info` lacks `:user_agent` or `:peer_data`.
  defp client_info(socket) do
    user_agent = get_connect_info(socket, :user_agent)
    peer_data = get_connect_info(socket, :peer_data)
    named? = is_binary(user_agent) and match?(%{address: _}, peer_data)

    case counted(if(named?, do: Tracking.socket_ip(socket))) do
      nil ->
        nil

      ip ->
        %{
          ip: ip,
          user_agent: user_agent,
          language: accept_language(get_connect_info(socket, :x_headers))
        }
    end
  end

  defp counted(nil) do
    BotSignals.count_live_visit(:skipped)
    nil
  end

  defp counted(ip) do
    BotSignals.count_live_visit(:tracked)
    ip
  end

  # Only `x-`-prefixed headers reach `:x_headers`, so this finds a language
  # only when a proxy forwards one that way; otherwise the collector carries
  # the session's language over from its page view.
  defp accept_language(headers) when is_list(headers) do
    Enum.find_value(headers, fn
      {"x-accept-language", value} -> value
      _ -> nil
    end)
  end

  defp accept_language(_headers), do: nil

  # `_live_referer` is sent only by a live navigation; `_mounts` is 0 on the
  # first join of a view and goes up on every reconnect, so requiring both
  # keeps a reconnect of a live-navigated page from counting twice.
  defp live_navigation?(socket) do
    case get_connect_params(socket) do
      %{"_live_referer" => referer, "_mounts" => 0} when is_binary(referer) -> true
      _ -> false
    end
  end

  defp live_referer(socket) do
    case get_connect_params(socket) do
      %{"_live_referer" => referer} when is_binary(referer) and referer != "" -> referer
      _ -> nil
    end
  end

  # Must also check `_mounts == 0` the same way live_navigation?/1 does —
  # otherwise a later WebSocket reconnect of the SAME already-counted page
  # (deploy, dropped network) would resend the same connect params and get
  # double-counted as a second "new" visit.
  defp prefetch_delivered?(socket) do
    case get_connect_params(socket) do
      %{"_mounts" => 0} = params -> prefetch_param?(params)
      _ -> false
    end
  end

  defp prerendering?(socket) do
    case get_connect_params(socket) do
      %{"prerendering" => value} when value in [true, "true"] -> true
      _ -> false
    end
  end

  # A page still being prerendered isn't shown to anyone yet.
  defp prefetch_param?(%{"prerendering" => p}) when p in [true, "true"], do: false
  defp prefetch_param?(%{"nav_delivery" => "navigational-prefetch"}), do: true
  defp prefetch_param?(%{"prerendered" => p}), do: p in [true, "true"]
  defp prefetch_param?(_params), do: false

  # `document.referrer` at connect time — this is the only way to recover a
  # referrer for this page at all, since no plug request ever fired for it.
  defp prefetch_referrer(socket) do
    case get_connect_params(socket) do
      %{"doc_referrer" => referrer} when is_binary(referrer) and referrer != "" -> referrer
      _ -> nil
    end
  end
end
