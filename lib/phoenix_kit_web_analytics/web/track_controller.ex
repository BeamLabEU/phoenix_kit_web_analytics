defmodule PhoenixKitWebAnalytics.Web.TrackController do
  @moduledoc """
  Two optional client-side entry points, for the cases the plug can't see.

  Neither is needed for ordinary server-rendered traffic — that's
  `PhoenixKitWebAnalytics.Plug`, which needs no client cooperation at all.
  Both are **off by default**: page views need `web_analytics_beacon_enabled`;
  named custom events are accepted with it or `web_analytics_client_script`
  on; the client script's clicks, scroll and exits need the latter.

    * `POST /phoenix-kit/analytics/event` — custom events (`"signup"`,
      `"add_to_cart"`) reported by `window.phoenixKitAnalytics(name, props)`,
      from the `<.beacon />` snippet or the optional client script; and the
      client script's clicks, scroll depth and page exits. Page views and
      custom events need `web_analytics_beacon_enabled`; the client script's
      hits need `web_analytics_client_script`.

    * `GET /phoenix-kit/analytics/pixel.gif` — a 1×1 GIF for pages the plug
      never runs for: full-page CDN caches, statically exported pages, AMP.

    * `GET` / `POST /phoenix-kit/analytics/recording` — session recordings:
      whether to record this visitor on this page, and the recorded chunks.
      Off unless `web_analytics_recording` is on; see
      `PhoenixKitWebAnalytics.Recordings`. The `GET` also tells the client
      script whether to measure the device (`web_analytics_store_signals`).

  ## Trust boundary

  These endpoints are public and unauthenticated. What a payload can and cannot
  influence is enforced in `PhoenixKitWebAnalytics.Web.BeaconPayload`.

  Beyond that: anyone can POST here and inflate counts, exactly as with every
  client-side analytics product. The client script's clicks, scroll reports
  and exits, and custom events, are held to 60 a minute per visitor and 360
  per address by default (`PhoenixKitWebAnalytics.Config.client_hits_per_minute/0`);
  page views go through the collector's speed rule instead.

  Both actions answer the same way whether or not the beacon is enabled — a
  disabled beacon is not an error the page should surface, and the response
  tells a caller nothing about the site's configuration.
  """

  use PhoenixKitWeb, :controller

  require Logger

  alias PhoenixKitWebAnalytics.BotSignals
  alias PhoenixKitWebAnalytics.Collector
  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.Consent
  alias PhoenixKitWebAnalytics.InternalTraffic
  alias PhoenixKitWebAnalytics.Profiles
  alias PhoenixKitWebAnalytics.Recordings
  alias PhoenixKitWebAnalytics.Referrer
  alias PhoenixKitWebAnalytics.Tracking
  alias PhoenixKitWebAnalytics.TrafficFlags
  alias PhoenixKitWebAnalytics.Visitor
  alias PhoenixKitWebAnalytics.Web.BeaconPayload

  # 43-byte transparent 1×1 GIF.
  @pixel Base.decode64!("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")
  # A beacon payload is a few hundred bytes; anything much larger isn't one.
  @max_body 16_384
  # A recording chunk: up to a couple of thousand short frames.
  @max_recording_body 131_072
  @max_signals_per_minute 5
  # The visitor above is a hash of address and User-Agent, so a sender that
  # changes its User-Agent is a new visitor every time. The address is
  # counted too, with room for an office behind one address.
  @max_signals_per_address_minute @max_signals_per_minute * 6

  @doc "Records a hit reported by the beacon or the client script."
  @spec event(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def event(conn, params) do
    {conn, params} = with_body_params(conn, params)

    case BeaconPayload.kind(params) do
      :automation -> flag_automation(conn)
      :signals -> store_signals(conn, params["s"])
      _ -> track(conn, params)
    end

    send_resp(conn, :no_content, "")
  end

  @doc "Records a page view and returns a 1×1 GIF."
  @spec pixel(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def pixel(conn, params) do
    params =
      params
      |> Map.put("e", "pageview")
      |> Map.put_new_lazy("p", fn -> same_origin_referer_path(conn) end)

    track(conn, params)

    conn
    |> put_resp_content_type("image/gif")
    |> put_resp_header("cache-control", "no-store, no-cache, must-revalidate, private")
    |> put_resp_header("pragma", "no-cache")
    |> send_resp(200, @pixel)
  end

  @doc """
  Whether the client script should record this page: `{"record": true}` or
  `false`. Private and short-lived in caches — the answer depends on the
  visitor (sampling) and on a setting that can change.
  """
  @spec recording_config(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def recording_config(conn, params) do
    client = recording_client(conn)
    record? = Recordings.record?(client, params["p"])

    conn
    |> put_resp_header("cache-control", "private, max-age=60")
    |> json(%{record: record?, signals: signals?(client, Config.collection_config())})
  end

  @doc "Stores a chunk of a session recording."
  @spec recording(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def recording(conn, params) do
    {conn, params} = with_body_params(conn, params, @max_recording_body)
    _ = Recordings.store(recording_client(conn), params)

    send_resp(conn, :no_content, "")
  end

  # `navigator.webdriver` was set: the visitor's hits today are a bot's (see
  # BotSignals). Needs the client script and behavioural detection on.
  defp flag_automation(conn) do
    config = Config.collection_config()

    client = recording_client(conn)

    # A visitor who asked not to be tracked is not looked up either.
    if config.enabled? and config.client_script? and config.detect_bots? and
         client.consent.measurement and not (config.respect_dnt? and client.opted_out?),
       do: BotSignals.flag_client(client, "webdriver")

    :ok
  end

  # Whether the client script should measure the device (see Signals): the
  # setting is on, and the visitor isn't one the site doesn't follow.
  defp signals?(client, config) do
    config.enabled? and config.client_script? and config.store_signals? and
      client.consent.device and
      not (config.respect_dnt? and client.opted_out?) and
      not TrafficFlags.excluded?(InternalTraffic.flags(client, config), config.excluded_flags)
  end

  # Off the request, and at most a few a minute from one visitor: a page
  # sends its measurements once.
  defp store_signals(conn, raw) do
    config = Config.collection_config()
    client = recording_client(conn)

    if signals?(client, config),
      do: Collector.run_async(fn -> record_signals(client, raw, config) end)

    :ok
  end

  defp record_signals(client, raw, config) do
    with salt when is_binary(salt) <- Config.hash_salt(),
         visitor_id when is_binary(visitor_id) <-
           Visitor.visitor_id(client.ip, client.user_agent, salt, nil, config.visitor_rotation),
         # The visitor's own budget first: one runaway page then spends
         # none of the budget everyone behind its address shares.
         true <- BotSignals.count(:signals, visitor_id) <= @max_signals_per_minute,
         address = Visitor.visitor_id(client.ip, nil, salt, nil, config.visitor_rotation),
         true <-
           BotSignals.count(:signals_address, address) <= @max_signals_per_address_minute do
      Profiles.record_signals(visitor_id, raw, client.user_agent, config, salt: salt)
    end
  end

  defp recording_client(conn) do
    %{
      consent: Consent.for_conn(conn, Config.collection_config()),
      ip: Tracking.client_ip(conn),
      user_agent: conn |> get_req_header("user-agent") |> List.first(),
      site: Referrer.normalize_host(conn.host),
      # Present only when the host's pipeline for these endpoints loads the
      # user; then a staff member isn't recorded either.
      user_uuid: Tracking.current_user_uuid(conn.assigns),
      roles: Tracking.current_roles(conn.assigns),
      opted_out?: get_req_header(conn, "dnt") == ["1"] or get_req_header(conn, "sec-gpc") == ["1"]
    }
  end

  defp track(conn, params) do
    config = Config.collection_config()

    if reported?(params) and accepted?(params, config) and not opted_out?(conn, config) do
      hit =
        conn |> BeaconPayload.to_hit(params) |> Map.put(:consent, Consent.for_conn(conn, config))

      if not Config.excluded?(hit.path, config.exclusions) and within_rate?(conn, params, config),
        do: Collector.track_async(hit)
    end

    :ok
  end

  # The client script's clicks, scroll reports and exits are held to a
  # per-visitor ceiling a minute, and — since the visitor ID includes the
  # User-Agent, which a sender can change at will — to a wider one per
  # address. A page sends a handful; far more is someone filling the table.
  # Custom events share that ceiling: a page raises a few, and with the client
  # script on the endpoint is public. Page views aren't limited here (they go
  # through the collector's speed rule).
  defp within_rate?(conn, params, config) do
    if BeaconPayload.client_script_hit?(params) or BeaconPayload.event_type(params) == "event",
      do: client_hit_room?(Tracking.client_ip(conn), user_agent(conn), config),
      else: true
  end

  defp client_hit_room?(ip, user_agent, config) do
    case Config.client_hits_per_minute() do
      limit when is_integer(limit) ->
        salt = Config.hash_salt() || ""
        visitor = Visitor.visitor_id(ip, user_agent, salt, nil, config.visitor_rotation)
        address = Visitor.visitor_id(ip, nil, salt, nil, config.visitor_rotation)

        room? =
          BotSignals.count(:client_hit, visitor) <= limit and
            BotSignals.count(:client_hit_address, address) <=
              limit * Config.client_hits_address_factor()

        unless room?,
          do:
            Logger.debug(
              "[WebAnalytics] dropped a client-script hit or custom event: over the per-minute rate"
            )

        room?

      _off ->
        true
    end
  end

  defp user_agent(conn), do: conn |> get_req_header("user-agent") |> List.first()

  # A payload must say what it reports in a shape we know. An empty or
  # undecodable body, an unknown type, or an event without a name is dropped —
  # never stored as a page view of "/".
  defp reported?(params), do: BeaconPayload.kind(params) != :unknown

  # Page views ride on the beacon switch; clicks, scroll and leaves on the
  # client-script switch; custom events (`phoenixKitAnalytics(...)`, which
  # both scripts provide) on either.
  defp accepted?(params, config) do
    case BeaconPayload.kind(params) do
      :event -> config.beacon_enabled? or config.client_script?
      :pageview -> config.beacon_enabled?
      _client_script -> config.client_script?
    end
  end

  defp opted_out?(conn, %{respect_dnt?: true}) do
    get_req_header(conn, "dnt") == ["1"] or get_req_header(conn, "sec-gpc") == ["1"]
  end

  defp opted_out?(_conn, _config), do: false

  # `navigator.sendBeacon(url, string)` posts `text/plain`, which the JSON
  # parser leaves alone — so the body is read and decoded here. A JSON body
  # was already parsed into `params`.
  #
  # The size limits hold for every content type. A JSON body is parsed by the
  # host endpoint's `Plug.Parsers` long before this (whose own limit is
  # megabytes), so a declared length over the cap is dropped here too, before
  # anything is validated or inspected. A parsed body that declared no length
  # (chunked, or HTTP/2 without the header) is measured as parsed instead;
  # the decoded terms run a little larger than the JSON, hence the margin.
  defp with_body_params(conn, params, max \\ @max_body) do
    cond do
      too_large?(conn, max) ->
        {conn, %{}}

      params_empty?(params) ->
        case read_body(conn, length: max) do
          {:ok, body, conn} -> {conn, decode(body)}
          {_other, _body, conn} -> {conn, %{}}
          {:error, _reason} -> {conn, %{}}
        end

      parsed_too_large?(conn, params, max) ->
        {conn, %{}}

      true ->
        {conn, params}
    end
  end

  defp parsed_too_large?(conn, params, max) do
    get_req_header(conn, "content-length") == [] and :erlang.external_size(params) > max * 2
  end

  defp too_large?(conn, max) do
    case get_req_header(conn, "content-length") do
      [length] -> match?({n, ""} when n > max, Integer.parse(length))
      _ -> false
    end
  end

  defp params_empty?(params), do: params |> Map.drop(["_format"]) |> map_size() == 0

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  # A pixel on a cached page usually can't say which page it's on; the
  # browser's Referer can, when it points at this same site.
  defp same_origin_referer_path(conn) do
    with [referer | _] <- get_req_header(conn, "referer"),
         %URI{host: host, path: "/" <> _ = path} <- URI.parse(referer),
         true <- Referrer.normalize_host(host) == Referrer.normalize_host(conn.host) do
      path
    else
      _ -> nil
    end
  end
end
