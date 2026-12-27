defmodule PhoenixKitWebAnalytics do
  @moduledoc """
  Web analytics for PhoenixKit sites, recorded by the server — who comes,
  where from, what they do, and when they leave.

  ## Where the data comes from

    * `PhoenixKitWebAnalytics.Plug` — one line in the host's browser pipeline
      records every HTML page view.
    * `PhoenixKitWebAnalytics.LiveHook` — on LiveView pages, records live
      navigation, every event the LiveView handles (by name, never form
      contents), and — through `PhoenixKitWebAnalytics.LivePresence` — when
      the visitor leaves and who is online right now.
    * The optional client script (`js_sources/0`) — outbound and download
      clicks, scroll depth, exits from pages without a LiveView. Its reports
      are stored only when switched on in Settings.
    * `track_event/2` — facts your server already knows.

  No cookie, no IP address, no raw User-Agent and no query string is stored;
  visitors are a salted daily hash — see `PhoenixKitWebAnalytics.Visitor`.

  ## Reports and alerts

  Admin pages: overview, right now, sessions with a per-visit timeline, pages,
  acquisition, technology, events, settings. Everything they show comes from
  `PhoenixKitWebAnalytics.Reports`, a plain module you can call:

      alias PhoenixKitWebAnalytics.Reports

      Reports.top_paths(Reports.filter(period: "30d"), limit: 20)

  `PhoenixKitWebAnalytics.Alerts` registers a "Website activity" notification
  type — new visitors (filtered), sign-ups, tracked events — delivered through
  PhoenixKit's notification channels (in-app, email, Telegram, digests).

  ## Installation

      # host mix.exs
      {:phoenix_kit_web_analytics, "~> 0.2"}

  Then `mix deps.get` and `mix phoenix_kit.update`, add the plug and the hook,
  list `:peer_data`, `:x_headers` and `:user_agent` in the LiveView socket's
  `connect_info` (websocket and longpoll), and enable the module on the admin
  Modules page.

  ## Data growth

  `PhoenixKitWebAnalytics.Retention` rolls completed days into daily totals and
  prunes raw events past the retention window (365 days by default), so the
  trend line is permanent while the row count is bounded.
  """

  use PhoenixKit.Module
  use Gettext, backend: PhoenixKitWebAnalytics.Gettext

  require Logger

  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKit.Settings
  alias PhoenixKitWebAnalytics.Collector
  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.Consent
  alias PhoenixKitWebAnalytics.LiveHook
  alias PhoenixKitWebAnalytics.Reports
  alias PhoenixKitWebAnalytics.Tracking

  @version "0.13.0"

  # ── Required callbacks ─────────────────────────────────────────────────────

  @impl PhoenixKit.Module
  def module_key, do: "web_analytics"

  @impl PhoenixKit.Module
  def module_name, do: gettext("Web Analytics")

  @impl PhoenixKit.Module
  @doc """
  Whether tracking is on.

  Defensive against the DB being unavailable (boot ordering, a test sandbox
  owner that just stopped): every failure path answers `false`, so the plug
  treats "we don't know" as "don't track".
  """
  def enabled? do
    Settings.get_boolean_setting(Config.enabled_key(), false)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @impl PhoenixKit.Module
  @doc """
  Turns tracking on, generating the visitor-hash salt if this is a first
  enable — so the very first request already hashes against a real secret.
  """
  def enable_system do
    Config.hash_salt()
    Settings.update_boolean_setting_with_module(Config.enabled_key(), true, module_key())
  end

  @impl PhoenixKit.Module
  def disable_system,
    do: Settings.update_boolean_setting_with_module(Config.enabled_key(), false, module_key())

  # ── Optional callbacks ─────────────────────────────────────────────────────

  @impl PhoenixKit.Module
  def version, do: @version

  # Not marked `@impl`: `PhoenixKit.Module` has no such callback; the console's site side
  # (`PhoenixKitConsole.Agent.Items`, the phoenix_kit_console package) finds it with
  # `function_exported?/3`.
  @doc "What this module can share with a PhoenixKit Console: `PhoenixKitWebAnalytics.ConsoleItems`."
  @spec console_items() :: [map()]
  def console_items, do: PhoenixKitWebAnalytics.ConsoleItems.items()

  @doc """
  The reports this module can draw on a PhoenixKit Console, by renderer name: a console
  with this module installed draws a linked site's Web Analytics report with the Overview's
  own components (`PhoenixKitWebAnalytics.ConsoleReport`).
  """
  @spec console_renderers() :: %{String.t() => module()}
  def console_renderers,
    do: %{
      PhoenixKitWebAnalytics.ConsoleReport.renderer() => PhoenixKitWebAnalytics.ConsoleReport
    }

  @impl PhoenixKit.Module
  def permission_metadata do
    %{
      key: module_key(),
      label: gettext("Web Analytics"),
      icon: "hero-chart-bar",
      description: gettext("Cookieless, server-side traffic analytics")
    }
  end

  @impl PhoenixKit.Module
  @doc """
  Sidebar entries. Routes come from `route_module/0`, so no tab carries a
  `:live_view` — these are navigation and active-state anchors only.
  """
  def admin_tabs do
    [
      %Tab{
        id: :admin_web_analytics,
        label: gettext_noop("Web Analytics"),
        icon: "hero-chart-bar",
        path: "web-analytics",
        priority: 650,
        level: :admin,
        permission: module_key(),
        match: :prefix,
        group: :admin_modules,
        subtab_display: :when_active,
        highlight_with_subtabs: false,
        gettext_backend: PhoenixKitWebAnalytics.Gettext
      },
      subtab(
        :admin_web_analytics_overview,
        gettext_noop("Overview"),
        "hero-chart-bar",
        "web-analytics",
        651,
        match: :exact
      ),
      subtab(
        :admin_web_analytics_live,
        gettext_noop("Right now"),
        "hero-signal",
        "web-analytics/live",
        652
      ),
      subtab(
        :admin_web_analytics_sessions,
        gettext_noop("Visits"),
        "hero-users",
        "web-analytics/sessions",
        653
      ),
      subtab(
        :admin_web_analytics_pages,
        gettext_noop("Pages"),
        "hero-document-text",
        "web-analytics/pages",
        654
      ),
      subtab(
        :admin_web_analytics_sources,
        gettext_noop("Acquisition"),
        "hero-arrow-trending-up",
        "web-analytics/sources",
        655
      ),
      subtab(
        :admin_web_analytics_technology,
        gettext_noop("Technology"),
        "hero-device-phone-mobile",
        "web-analytics/technology",
        656
      ),
      subtab(
        :admin_web_analytics_events,
        gettext_noop("Events"),
        "hero-bolt",
        "web-analytics/events",
        657
      ),
      subtab(
        :admin_web_analytics_bots,
        gettext_noop("Bots"),
        "hero-bug-ant",
        "web-analytics/bots",
        658
      ),
      subtab(
        :admin_web_analytics_rate_limits,
        gettext_noop("Rate limits"),
        "hero-shield-check",
        "web-analytics/rate-limits",
        659
      ),
      subtab(
        :admin_web_analytics_settings,
        gettext_noop("Settings"),
        "hero-cog-6-tooth",
        "web-analytics/settings",
        660
      )
    ]
  end

  @impl PhoenixKit.Module
  @doc "The admin pages plus the public collection endpoints."
  def route_module, do: PhoenixKitWebAnalytics.Routes

  @impl PhoenixKit.Module
  @doc "The events + daily stats tables (run by `mix phoenix_kit.update`)."
  def migration_module, do: PhoenixKitWebAnalytics.Migrations

  @doc """
  What the module collects right now, for PhoenixKit's Legal module to list
  in its cookie banner and policy — see
  `PhoenixKitWebAnalytics.DataCollection`. Not a `PhoenixKit.Module`
  callback: Legal finds it by name.
  """
  @spec data_collection() :: [map()]
  def data_collection, do: PhoenixKitWebAnalytics.DataCollection.entries()

  @impl PhoenixKit.Module
  def css_sources, do: [:phoenix_kit_web_analytics]

  @impl PhoenixKit.Module
  @doc """
  The optional client script (clicks the server can't see, scroll depth, exits
  from non-LiveView pages), folded into the host's `phoenix_kit_modules.js`.
  It sends nothing the server accepts until **Client script** is switched on
  in settings.
  """
  def js_sources do
    [
      %{
        app: :phoenix_kit_web_analytics,
        file: "static/assets/phoenix_kit_web_analytics.js",
        global: "PhoenixKitWebAnalyticsHooks"
      }
    ]
  end

  @impl PhoenixKit.Module
  @doc """
  Background workers: the task supervisor that absorbs writes off the request
  path, the in-memory samples and counters (`Ring`), and the hourly
  rollup/prune pass — plus a one-off check of the
  application config, logged once as the module starts.
  """
  def children do
    [
      Supervisor.child_spec({Task, &Tracking.warn_deprecated_config/0},
        id: {__MODULE__, :config_check}
      ),
      Collector.gate_spec(),
      PhoenixKitWebAnalytics.Ring,
      PhoenixKitWebAnalytics.BotSignals,
      PhoenixKitWebAnalytics.InternalTraffic,
      Collector.task_supervisor_spec(),
      PhoenixKitWebAnalytics.LivePresence,
      PhoenixKitWebAnalytics.ReportCache,
      PhoenixKitWebAnalytics.Alerts,
      PhoenixKitWebAnalytics.Retention
    ]
  end

  @impl PhoenixKit.Module
  @doc """
  The **Website activity** notification type — new visitors, sign-ups and
  tracked events. See `PhoenixKitWebAnalytics.Alerts`.
  """
  def notification_types, do: PhoenixKitWebAnalytics.Alerts.notification_types()

  @impl PhoenixKit.Module
  @doc "Summary shown on the admin Modules page."
  def get_config do
    stats = Reports.storage_stats()

    %{
      enabled: enabled?(),
      events_stored: stats.events,
      retention_days: Config.retention_days(),
      beacon_enabled: Config.beacon_enabled?()
    }
  rescue
    error ->
      Logger.warning("[WebAnalytics] module summary unavailable: #{Exception.message(error)}")
      %{enabled: false}
  end

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Records a custom event from server-side code.

  Use this for things that happen in your context modules rather than in the
  browser — an order placed, a subscription upgraded — where the event is a
  fact the server already knows and shouldn't depend on the client to report.

      PhoenixKitWebAnalytics.track_event("order.placed", %{
        path: "/checkout",
        metadata: %{"total_cents" => 4900},
        user_uuid: user.uuid
      })

  `attrs` accepts any key from `PhoenixKitWebAnalytics.Collector`'s hit shape.
  Returns `:ok` immediately; the write happens in a supervised task.

  Without `:ip` and `:user_agent` the event still records, but under a visitor
  hash that won't match that person's page views. When the event happens
  inside a request, pass the conn:

      PhoenixKitWebAnalytics.track_event("order.placed", %{conn: conn, path: "/checkout"})

  With `:conn` the event takes the visitor's address, User-Agent and site
  from the request (each only when `attrs` doesn't give its own), so it
  joins that visitor's visit — and it takes the visitor's answer too
  (`PhoenixKitWebAnalytics.Consent.for_conn/2`): an event for a visitor
  whose visits may not be counted is not stored, and nothing is kept about
  one who did not allow it.

  In a LiveView (a `handle_event`, say) pass the socket instead:

      PhoenixKitWebAnalytics.track_event("countdown.created", %{socket: socket})

  It takes the same from what `PhoenixKitWebAnalytics.LiveHook` read when the
  page connected (address, User-Agent, language, the visitor's answer), plus
  the page's host, its current path (unless you pass `:path`) and the
  signed-in user, so the event joins the visit. On a socket the hook didn't
  run on, or before it connects, there is no visitor to join and no answer to
  respect: the event is not stored. That includes the socket of a
  LiveComponent and of a LiveView rendered inside another, which hold their
  own assigns: track from the page's own LiveView.

  **A hit with neither `:conn`, `:socket` nor `:consent` is stored as the host's own
  decision.** Nothing is asked of the visitor for it. If you pass `:ip` or
  `:user_agent` by hand while a `web_analytics_consent_*` rule waits for an
  answer, an event and a profile are stored for a visitor who may have
  refused — that is then yours to answer for. Pass `:conn`, or `:consent`
  (a `PhoenixKitWebAnalytics.Consent` permissions map) yourself.
  """
  @spec track_event(String.t(), map()) :: :ok
  def track_event(name, attrs \\ %{}) when is_binary(name) do
    attrs
    |> Map.merge(%{event_type: "event", event_name: name})
    |> Map.put_new_lazy(:path, fn -> live_path(attrs) end)
    |> track()
  end

  @doc """
  Records a page view from server-side code.

  Only needed for pages the plug can't see — a response rendered by something
  other than the browser pipeline. Ordinary pages are already counted.

  Takes `:conn` like `track_event/2`, and the same holds without it: a page
  view with neither `:conn` nor `:consent` is stored on the host's word.
  """
  @spec track_pageview(map()) :: :ok
  def track_pageview(attrs) when is_map(attrs) do
    attrs
    |> Map.put(:event_type, "pageview")
    |> Map.put_new(:path, "/")
    |> track()
  end

  @doc """
  The visitor behind a request, as this module counts them:
  `%{visitor_id: "…32 hex…" | nil, ip: ip_tuple, network: "203.0.113.7" | "2001:db8:1:2::/64", prefetch?: false}`.

  The `visitor_id` is the one the page view of this request is stored
  under; `nil` when the salt can't be read. Never raises. Kept from
  `put_visitor/1` when an earlier plug called it. Computing it stores
  nothing; storing it is the caller's responsibility — see
  `PhoenixKitWebAnalytics.RequestVisitor`.
  """
  @spec visitor(Plug.Conn.t()) :: PhoenixKitWebAnalytics.RequestVisitor.t()
  def visitor(%Plug.Conn{} = conn), do: PhoenixKitWebAnalytics.RequestVisitor.get(conn)

  @doc """
  Works out `visitor/1` once and keeps it in `conn.private`, so the rest of
  the request reuses it.
  """
  @spec put_visitor(Plug.Conn.t()) :: Plug.Conn.t()
  def put_visitor(%Plug.Conn{} = conn), do: PhoenixKitWebAnalytics.RequestVisitor.put(conn)

  @doc """
  Whether visitors can be told apart by address on this install — a summary
  of the client addresses of the last 200 tracked page views on this node
  (in memory, nothing stored): `%{status: :ok | :one_internal |
  :one_address | :not_enough, sample: n, private_peers: n, forwarded: n,
  private_clients: n, distinct_clients: n}`. `:one_internal` means a
  reverse proxy that doesn't append `X-Forwarded-For` is every visitor. See
  `PhoenixKitWebAnalytics.IpHealth`.
  """
  @spec ip_health() :: PhoenixKitWebAnalytics.IpHealth.report()
  def ip_health, do: PhoenixKitWebAnalytics.IpHealth.report()

  # ── internals ──────────────────────────────────────────────────────────────

  # What a hit takes from the request it happened in: who the visitor is, as
  # the plug would read it, and what they allowed. What the caller set
  # itself stands, an explicit `:consent` included.
  defp from_conn(%{conn: %Plug.Conn{} = conn} = attrs) do
    attrs
    |> Map.delete(:conn)
    |> Map.put_new_lazy(:ip, fn -> Tracking.client_ip(conn) end)
    |> Map.put_new_lazy(:user_agent, fn ->
      conn |> Plug.Conn.get_req_header("user-agent") |> List.first()
    end)
    |> Map.put_new(:site, conn.host)
    |> Map.put_new_lazy(:consent, fn -> Consent.for_conn(conn, Config.collection_config()) end)
  end

  defp from_conn(%{socket: %Phoenix.LiveView.Socket{} = socket} = attrs) do
    client = LiveHook.visitor(socket)

    attrs
    |> Map.delete(:socket)
    |> Map.put_new(:ip, client[:ip])
    |> Map.put_new(:user_agent, client[:user_agent])
    |> Map.put_new(:language, client[:language])
    |> Map.put_new_lazy(:site, fn -> site_of(socket.host_uri) end)
    |> Map.put_new_lazy(:user_uuid, fn -> Tracking.current_user_uuid(socket.assigns) end)
    |> Map.put_new(:consent, client[:consent])
    |> Map.put_new(:consent_context, client[:consent_context])
  end

  defp from_conn(attrs), do: Map.delete(attrs, :conn)

  # The page a LiveView is on, for an event raised from it without a `:path`.
  defp live_path(%{socket: %Phoenix.LiveView.Socket{} = socket}), do: LiveHook.path(socket) || "/"
  defp live_path(_attrs), do: "/"

  # `:not_mounted_at_router` for a LiveView rendered inside another page.
  defp site_of(%URI{host: host}), do: host
  defp site_of(_), do: nil

  # A browser asking not to be tracked is left alone here as it is by the
  # plug, while `web_analytics_respect_dnt` is on: nothing is handed to the
  # collector at all, in any consent mode — not even a view counted without
  # a visitor.
  defp track(%{conn: %Plug.Conn{} = conn} = attrs) do
    if Config.collection_config().respect_dnt? and Consent.objected?(conn),
      do: :ok,
      else: attrs |> from_conn() |> Collector.track_async()
  end

  # A LiveView with no visitor the hook read: nobody to join, no answer to
  # respect, so nothing is stored.
  defp track(%{socket: %Phoenix.LiveView.Socket{} = socket} = attrs) do
    case LiveHook.visitor(socket) do
      nil ->
        Logger.debug(
          "[WebAnalytics] #{inspect(attrs[:event_name])} not stored: " <>
            "the LiveHook read no visitor on this socket"
        )

        :ok

      _client ->
        attrs |> from_conn() |> Collector.track_async()
    end
  end

  defp track(attrs), do: attrs |> from_conn() |> Collector.track_async()

  defp subtab(id, label, icon, path, priority, opts \\ []) do
    %Tab{
      id: id,
      label: label,
      icon: icon,
      path: path,
      priority: priority,
      level: :admin,
      permission: module_key(),
      parent: :admin_web_analytics,
      match: Keyword.get(opts, :match, :prefix),
      gettext_backend: PhoenixKitWebAnalytics.Gettext
    }
  end
end
