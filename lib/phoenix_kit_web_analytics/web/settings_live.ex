defmodule PhoenixKitWebAnalytics.Web.SettingsLive do
  @moduledoc """
  Settings — what is collected, how long it's kept, which alerts go out, and
  the installation checklist.

  Every value here is a row in the host's `phoenix_kit_settings` table, so
  changes take effect on the next request with no redeploy. Every change goes
  through `PhoenixKitWebAnalytics.Admin`, which logs it to the activity log.
  The page also reports what is actually stored right now, which answers the
  two questions operators ask: "is it recording?" and "how big is this
  getting?".
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitWebAnalytics.Gettext

  require Logger

  import PhoenixKitWebAnalytics.Web.Components

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitWeb.Actor
  alias PhoenixKitWebAnalytics.Admin
  alias PhoenixKitWebAnalytics.Alerts
  alias PhoenixKitWebAnalytics.BotSignals
  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.Consent
  alias PhoenixKitWebAnalytics.Hosting
  alias PhoenixKitWebAnalytics.InternalTraffic
  alias PhoenixKitWebAnalytics.IpHealth
  alias PhoenixKitWebAnalytics.LiveHook
  alias PhoenixKitWebAnalytics.Paths
  alias PhoenixKitWebAnalytics.Profiles
  alias PhoenixKitWebAnalytics.RateLimit
  alias PhoenixKitWebAnalytics.Reports
  alias PhoenixKitWebAnalytics.TrafficFlags

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, gettext("Settings"))
     |> assign(:retention_running?, false)
     # The admin's own address (connect_info is read in mount only): a
     # Blocked networks list that covers it is refused at save.
     |> assign(:actor_ip, PhoenixKitWebAnalytics.Tracking.socket_ip(socket))
     |> assign(:forget_running?, false)
     |> assign(:hosting_gap, hosting_gap())
     |> assign(:consent_draft, nil)
     |> assign(:consent_rev, 0)
     |> load()}
  end

  @impl true
  def handle_event("save", params, socket) do
    opts =
      Actor.opts(socket) ++
        [actor_ip: socket.assigns.actor_ip, loaded: socket.assigns.loaded_settings]

    case Admin.save_settings(params, opts) do
      {:ok, _changed} ->
        {:noreply, socket |> put_flash(:info, gettext("Settings saved.")) |> load()}

      {:error, :not_saved} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Some settings could not be saved. Check them and try again.")
         )}

      {:error, fields} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Nothing was saved. Check: %{fields}.",
             fields: Enum.map_join(fields, ", ", &refused_field/1)
           )
         )}
    end
  end

  # Fills the four selects with a ready-made combination. Nothing is saved
  # until the form is; the selects are re-created so a hand-changed one
  # takes the new value too.
  def handle_event("consent_preset", %{"preset" => preset}, socket) do
    case consent_preset(preset) do
      nil ->
        {:noreply, socket}

      modes ->
        {:noreply,
         socket
         |> assign(:consent_draft, modes)
         |> assign(:consent_rev, socket.assigns.consent_rev + 1)}
    end
  end

  def handle_event("toggle_tracking", _params, socket) do
    case Admin.set_tracking(not socket.assigns.enabled?, Actor.opts(socket)) do
      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Could not change tracking. Try again."))}

      _ ->
        {:noreply, load(socket)}
    end
  end

  def handle_event("run_retention", _params, socket) do
    if socket.assigns.retention_running? do
      {:noreply, socket}
    else
      opts = Actor.opts(socket)

      {:noreply,
       socket
       |> assign(:retention_running?, true)
       |> start_async(:retention, fn -> Admin.run_retention(opts) end)}
    end
  end

  def handle_event("rotate_salt", _params, socket) do
    case Admin.rotate_salt(Actor.opts(socket)) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           gettext("Visitor salt rotated. Visitors seen before now will count again today.")
         )
         |> load()}

      :error ->
        {:noreply, put_flash(socket, :error, gettext("Could not store a new salt. Try again."))}
    end
  end

  def handle_event("forget_profiles", %{"kind" => kind}, socket) do
    kinds = %{
      "ip" => :ip,
      "user_agent" => :user_agent,
      "headers" => :headers,
      "network" => :network,
      "signals" => :signals,
      "all" => :all
    }

    case {socket.assigns.forget_running?, Map.get(kinds, kind)} do
      {false, kind} when not is_nil(kind) ->
        opts = Actor.opts(socket)

        {:noreply,
         socket
         |> assign(:forget_running?, true)
         |> start_async(:forget_profiles, fn -> Admin.forget_profiles(kind, opts) end)}

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_async(:retention, {:ok, result}, socket) do
    {:noreply,
     socket
     |> assign(:retention_running?, false)
     |> put_flash(
       :info,
       gettext("Rolled up %{days} day(s) and pruned %{events} event(s).",
         days: result.rolled_up,
         events: result.pruned
       )
     )
     |> load()}
  end

  def handle_async(:retention, {:exit, reason}, socket) do
    Logger.warning("[WebAnalytics] manual retention pass failed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:retention_running?, false)
     |> put_flash(:error, gettext("The retention pass failed. Details are in the server log."))}
  end

  def handle_async(:forget_profiles, {:ok, count}, socket) do
    {:noreply,
     socket
     |> assign(:forget_running?, false)
     |> put_flash(:info, gettext("Removed stored data from %{count} profile(s).", count: count))
     |> load()}
  end

  def handle_async(:forget_profiles, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:forget_running?, false)
     |> put_flash(:error, gettext("Could not remove stored profile data. Try again."))}
  end

  @impl true
  def handle_info(message, socket) do
    Logger.debug("[WebAnalytics] SettingsLive ignored #{inspect(message)}")
    {:noreply, socket}
  end

  # How far the daily rollup has got, and whether it lags. More than two days behind is
  # either a backlog still being caught up (a first run, a reset watermark, tracking back on
  # after a pause) or a pass that keeps failing. While tracking and automatic deletion are
  # both off no pass runs, so the lag isn't pointed out then.
  defp rollup_status do
    yesterday = Date.add(Date.utc_today(), -1)

    case PhoenixKitWebAnalytics.Retention.rolled_through() do
      {:ok, nil} -> %{through: nil, lag: nil}
      {:ok, date} -> %{through: date, lag: max(Date.diff(yesterday, date), 0)}
      :error -> %{through: :error, lag: nil}
    end
  end

  defp load(socket) do
    keys = Config.setting_keys()

    socket
    |> assign(:loaded_settings, Admin.settings_snapshot())
    |> assign(:enabled?, PhoenixKitWebAnalytics.enabled?())
    |> assign(:config, Config.collection_config())
    |> assign(:consent_draft, nil)
    |> assign(:consent_source, Consent.source())
    |> assign(:alerts, Alerts.config())
    |> assign(:exclude_paths, Config.exclude_paths_raw())
    |> assign(
      :ignore_events,
      none_field(raw(keys.ignore_events, Config.default_ignore_events()))
    )
    |> assign(:event_params, none_field(raw(keys.event_params, Config.default_event_params())))
    |> assign(
      :internal_roles,
      none_field(raw(keys.internal_roles, Config.default_internal_roles()))
    )
    |> assign(:internal_networks, InternalTraffic.network_counts())
    |> assign(:internal_networks_raw, Config.internal_networks_raw())
    |> assign(:blocked_networks_raw, Config.blocked_networks_raw())
    |> assign(:track_api_paths, Config.track_api_paths_raw())
    |> assign(:rate_limit_rules, map_size(RateLimit.rules()))
    |> assign(:retention_days, Config.retention_days())
    |> assign(:auto_prune?, Config.auto_prune?())
    |> assign(:rollup, rollup_status())
    |> assign(:recording_retention_days, Config.recording_retention_days())
    |> assign(:storage, Reports.storage_stats())
    |> assign(:profiles, Profiles.count())
    |> assign(:live_skips?, live_skips?())
    |> assign(:ip_health, IpHealth.report())
    |> assign(:live_hook, LiveHook.coverage(socket.router))
    |> assign(:notification_settings_path, Routes.path("/admin/notifications/settings"))
  end

  # LiveView visits skipped for want of `:x_headers` — on this node, or (by the
  # cluster's word) on another.
  defp live_skips? do
    BotSignals.live_visits().skipped > 0 or BotSignals.skipping_live_visits?()
  end

  # "-" is how an emptied list with a default (staff roles, exclusions, …) is
  # stored; the field shows it empty.
  defp none_field("-"), do: ""
  defp none_field(value), do: value

  defp flag_excluded?(config, name),
    do: TrafficFlags.excluded?(TrafficFlags.bit(name), config.excluded_flags)

  defp raw(key, default) do
    Settings.get_setting(key, default) || default
  rescue
    _ -> default
  end

  defp rotation_options do
    [
      {:daily, gettext("One day")},
      {:weekly, gettext("One week")},
      {:monthly, gettext("One month")},
      {:never, gettext("Until the address or browser changes")}
    ]
  end

  defp consent_mode_options do
    [
      {:always, gettext("Always — visitors are told, not asked")},
      {:consent, gettext("Only after the visitor agrees")},
      {:unless_objected, gettext("Until the visitor objects")}
    ]
  end

  defp consent_purposes do
    [
      {:measurement, gettext("Counting visits"),
       gettext("Page views, visits and what visitors do, under the visitor ID.")},
      {:profile, gettext("Details about a visitor"),
       gettext("Whatever “Who a visitor is” keeps: address, User-Agent, headers, network.")},
      {:device, gettext("Device measurements"),
       gettext("The measurements the client script takes, and their hash.")},
      {:recording, gettext("Session recordings"),
       gettext("Pointer movement, clicks and scrolling.")}
    ]
  end

  defp consent_presets do
    [
      {"tell", gettext("Tell, don't ask")},
      {"count", gettext("Count visits, ask for the rest")},
      {"ask", gettext("Ask first")},
      {"object", gettext("Collect until refused")}
    ]
  end

  defp consent_preset("tell"), do: all_purposes(:always)
  defp consent_preset("ask"), do: all_purposes(:consent)
  defp consent_preset("object"), do: all_purposes(:unless_objected)
  defp consent_preset("count"), do: %{all_purposes(:consent) | measurement: :always}
  defp consent_preset(_preset), do: nil

  defp all_purposes(mode), do: Map.new(Config.consent_purposes(), &{&1, mode})

  defp consent_mode(nil, config, purpose), do: config.consent[purpose]
  defp consent_mode(draft, _config, purpose), do: draft[purpose]

  defp consent_category_options do
    [
      {"analytics", gettext("Analytics")},
      {"marketing", gettext("Marketing")},
      {"preferences", gettext("Preferences")}
    ]
  end

  defp without_consent_options do
    [
      {:drop, gettext("Nothing is recorded")},
      {:anonymous, gettext("The page view is counted, with no visitor")}
    ]
  end

  defp consent_source_text(:legal),
    do: gettext("Answers come from the Legal module's cookie banner.")

  defp consent_source_text({:host, {module, function}}),
    do:
      gettext("Answers come from the site's own consent tool (%{source}).",
        source: "#{inspect(module)}.#{function}/2"
      )

  defp consent_source_text(:none),
    do: gettext("Nothing on this site asks visitors: no visitor has given an answer.")

  defp waits_for_yes?(config),
    do: Enum.any?(config.consent, fn {_purpose, mode} -> mode == :consent end)

  defp rate_limit_options do
    [
      {:on, gettext("On — refuse requests over a limit")},
      {:log_only, gettext("Log only — record them, let them through")},
      {:off, gettext("Off")}
    ]
  end

  defp ip_options do
    [
      {:off, gettext("Not kept")},
      {:truncated, gettext("Its network only")},
      {:full, gettext("The whole address")}
    ]
  end

  # The ages are greyed while "Delete old data automatically" is unticked
  # (they still save: "Roll up & prune now" uses them). CSS on the form, so
  # ticking the box shows them at once.
  defp age_field_class, do: "group-has-[#auto_prune:not(:checked)]:opacity-50"

  # The button deletes whatever automatic deletion's setting says: say what.
  defp prune_now_confirm(events, recordings) when events > 0 and recordings > 0 do
    gettext(
      "Roll up finished days, then delete raw events and inactive visitor profiles older than %{events} day(s) and recordings older than %{recordings} day(s)? This deletes even while automatic deletion is off.",
      events: events,
      recordings: recordings
    )
  end

  defp prune_now_confirm(events, _recordings) when events > 0 do
    gettext(
      "Roll up finished days, then delete raw events and inactive visitor profiles older than %{events} day(s)? Recordings are kept (0 days). This deletes even while automatic deletion is off.",
      events: events
    )
  end

  defp prune_now_confirm(_events, recordings) when recordings > 0 do
    gettext(
      "Roll up finished days, then delete recordings older than %{recordings} day(s)? Raw events and visitor profiles are kept (0 days). This deletes even while automatic deletion is off.",
      recordings: recordings
    )
  end

  defp prune_now_confirm(_events, _recordings),
    do: gettext("Roll up finished days now? Both ages are 0, so nothing is deleted.")

  # A refused field as the save message names it: the form's own label, in
  # quotes (some labels hold a comma), then what is wrong when that is known.
  defp refused_field(:internal_networks_wide), do: too_wide(:internal_networks)
  defp refused_field(:internal_networks_long), do: too_long(:internal_networks)
  defp refused_field(:blocked_networks_wide), do: too_wide(:blocked_networks)
  defp refused_field(:blocked_networks_long), do: too_long(:blocked_networks)

  defp refused_field(:blocked_networks_self) do
    gettext(
      "%{field} (the list covers your own address, so it would block you from this page)",
      field: quoted_label(:blocked_networks)
    )
  end

  defp refused_field(field), do: quoted_label(field)

  defp too_wide(field) do
    gettext("%{field} (a prefix shorter than /8 for IPv4 or /16 for IPv6 covers too much)",
      field: quoted_label(field)
    )
  end

  defp too_long(field) do
    gettext("%{field} (at most %{max} characters)",
      field: quoted_label(field),
      max: Admin.max_setting_length()
    )
  end

  defp quoted_label(field), do: gettext("“%{field}”", field: field_label(field))

  # Why "Leave out hosting networks" can't mark anything as the app is
  # configured, or nil. The network's number comes from the geo resolver.
  defp hosting_gap do
    cond do
      not Hosting.configured?() -> :networks
      is_nil(Config.geo_resolver()) -> :resolver
      true -> nil
    end
  end

  defp field_label(:session_timeout), do: gettext("Visit timeout, minutes")
  defp field_label(:retention_days), do: gettext("Keep raw events, days")
  defp field_label(:recording_sample), do: gettext("Visitors recorded, %")
  defp field_label(:recording_retention_days), do: gettext("Keep recordings, days")
  defp field_label(:alert_max_per_hour), do: gettext("Alerts per hour, at most")
  defp field_label(:exclude_paths), do: gettext("Excluded paths")
  defp field_label(:track_api_paths), do: gettext("API requests")
  defp field_label(:ignore_events), do: gettext("Events not to record")
  defp field_label(:event_params), do: gettext("Event values to keep")
  defp field_label(:alert_paths), do: gettext("Landing pages")
  defp field_label(:alert_events), do: gettext("Alert on these events")
  defp field_label(:alert_channels), do: gettext("Only from these channels")
  defp field_label(:visitor_rotation), do: gettext("A visitor ID lasts")
  defp field_label(:store_ip), do: gettext("IP address")
  defp field_label(:consent_measurement), do: gettext("Counting visits")
  defp field_label(:consent_profile), do: gettext("Details about a visitor")
  defp field_label(:consent_device), do: gettext("Device measurements")
  defp field_label(:consent_recording), do: gettext("Session recordings")
  defp field_label(:consent_category), do: gettext("Asked under")
  defp field_label(:without_consent), do: gettext("Without an answer that allows it")
  defp field_label(:internal_roles), do: gettext("Staff roles")
  defp field_label(:internal_networks), do: gettext("Internal networks")
  defp field_label(:admin_network_hours), do: gettext("Staff network, hours")
  defp field_label(:rate_limit), do: gettext("Rate limits")
  defp field_label(:blocked_networks), do: gettext("Blocked networks")
  defp field_label(field), do: field |> Atom.to_string() |> String.replace("_", " ")

  attr :report, :map, required: true

  # What the sample of recent page views says about the client address —
  # a warning when every visitor looks like one address.
  defp ip_health(%{report: %{status: :one_internal}} = assigns) do
    ~H"""
    <div id="web-analytics-ip-health" role="alert" class="alert alert-warning text-sm">
      <div class="space-y-1">
        <p class="font-medium">
          {gettext("All your visitors look like one internal address.")}
        </p>
        <p>
          {gettext(
            "Of the last %{count} page views, %{private} came from a private or loopback address, and there were %{distinct} different addresses in all. That is a reverse proxy in front of the app that doesn't pass the visitor's address on: visits, visitors, internal networks and rate limits all count it as one visitor.",
            count: @report.sample,
            private: @report.private_clients,
            distinct: @report.distinct_clients
          )}
        </p>
        <p>
          {gettext(
            "Make the proxy append X-Forwarded-For (nginx: proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for). Behind a chain — a CDN in front of a load balancer — put a plug that rewrites remote_ip, such as remote_ip, before the tracking plug."
          )}
        </p>
      </div>
    </div>
    """
  end

  defp ip_health(%{report: %{status: :one_address}} = assigns) do
    ~H"""
    <div id="web-analytics-ip-health" role="alert" class="alert alert-warning text-sm">
      <div class="space-y-1">
        <p class="font-medium">
          {gettext("All your visitors look like one address.")}
        </p>
        <p>
          {gettext(
            "Every one of the last %{count} page views came from the same public address. If that isn't just you testing, a CDN or a proxy with a public address is in front of the app and its forwarded header isn't read: put a plug that rewrites remote_ip, such as remote_ip, before the tracking plug, or list the proxy in config :phoenix_kit, :trusted_proxies.",
            count: @report.sample
          )}
        </p>
      </div>
    </div>
    """
  end

  defp ip_health(%{report: %{status: :ok}} = assigns) do
    ~H"""
    <p id="web-analytics-ip-health" class="px-1 text-xs text-success">
      {gettext(
        "Visitors' addresses look right: %{distinct} different addresses in the last %{count} page views.",
        distinct: @report.distinct_clients,
        count: @report.sample
      )}
    </p>
    """
  end

  defp ip_health(assigns) do
    ~H"""
    <p id="web-analytics-ip-health" class="px-1 text-xs text-base-content/50">
      {gettext(
        "Not enough page views on this server yet to check that visitors' addresses are read right."
      )}
    </p>
    """
  end

  # What the client script's public endpoint lets through, next to its
  # switch: the ceiling from app config, or that there is none.
  defp client_rate_note do
    case Config.client_hits_per_minute() do
      limit when is_integer(limit) ->
        gettext(
          "Its endpoint is public: each visitor may send %{limit} clicks, scroll reports, exits and custom events a minute, each address %{address}; more are dropped.",
          limit: limit,
          address: limit * Config.client_hits_address_factor()
        )

      _off ->
        gettext(
          "Its endpoint is public and its hits are not limited (client_hits_per_minute is off in app config): put a rate limit in front of it."
        )
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mx-auto max-w-3xl space-y-6 px-4 py-6">
      <div class="flex items-center justify-between rounded-xl border border-base-300 bg-base-100 p-4">
        <div>
          <p class="font-medium">
            {if @enabled?, do: gettext("Tracking is on"), else: gettext("Tracking is off")}
          </p>
          <p class="text-sm text-base-content/60">
            {if @enabled?,
              do: gettext("Visits are being recorded."),
              else: gettext("Nothing is being recorded.")}
          </p>
        </div>
        <button
          type="button"
          phx-click="toggle_tracking"
          phx-disable-with={gettext("Saving…")}
          data-confirm={
            @enabled? &&
              if(@auto_prune?,
                do:
                  gettext(
                    "Stop recording visits? Stored data is kept, except that automatic deletion, which is on, goes on deleting data past its age every hour."
                  ),
                else:
                  gettext(
                    "Stop recording visits? Stored data is kept. Automatic deletion is off, so nothing is deleted."
                  )
              )
          }
          class={["btn btn-sm", if(@enabled?, do: "btn-outline", else: "btn-primary")]}
        >
          {if @enabled?, do: gettext("Turn off"), else: gettext("Turn on")}
        </button>
      </div>

      <.live_hook_notice coverage={@live_hook} />

      <div
        :if={@live_skips?}
        id="web-analytics-x-headers-warning"
        role="alert"
        class="alert alert-warning text-sm"
      >
        <span>
          {gettext(
            "LiveView visits from a private or loopback address — a reverse proxy, a container network, localhost in development — are not being recorded: the LiveView socket's connect_info lacks :x_headers. Add it on both transports — see Installation below."
          )}
        </span>
      </div>

      <.ip_health report={@ip_health} />

      <form id="web-analytics-settings" phx-submit="save" class="group space-y-6">
        <input type="hidden" name="_form" value="settings" />

        <section class="space-y-4 rounded-xl border border-base-300 bg-base-100 p-4">
          <h2 class="text-sm font-semibold">{gettext("Collection")}</h2>

          <.checkbox
            name="respect_dnt"
            checked={@config.respect_dnt?}
            label={gettext("Respect Do Not Track")}
          >
            <:description>
              {gettext("Skip visitors whose browser sends DNT or Global Privacy Control.")}
            </:description>
          </.checkbox>

          <.checkbox
            name="track_bots"
            checked={@config.track_bots?}
            label={gettext("Record bot traffic")}
          >
            <:description>
              {gettext(
                "Off by default — crawlers and monitors would otherwise dominate every report."
              )}
            </:description>
          </.checkbox>

          <.checkbox
            name="detect_bots"
            checked={@config.detect_bots?}
            label={gettext("Spot bots by behaviour")}
          >
            <:description>
              {gettext(
                "Bots are recognised by the name their browser sends. This also catches ones posing as a normal browser: browsers under automation (needs the client script), page views faster than a person reads, and pages that never ran JavaScript (a LiveView page that never connected, or a client-script page that never reported) — a scraper fetching HTML runs no JavaScript."
              )}
            </:description>
          </.checkbox>

          <.textarea
            id="exclude_paths"
            name="exclude_paths"
            maxlength={Admin.max_setting_length()}
            label={gettext("Excluded paths")}
            value={@exclude_paths}
            rows="4"
            class="textarea w-full font-mono text-xs"
          />
          <p class="-mt-2 text-xs text-base-content/50">
            {gettext(
              "One pattern per line. A trailing * matches a prefix: /admin* also leaves out /administer, so list /admin and /admin/* to cover just that section. A pattern covers the page in every language too: /admin leaves out /et/admin."
            )}
          </p>

          <div class="grid gap-4 sm:grid-cols-2">
            <.input
              type="number"
              id="session_timeout"
              name="session_timeout"
              label={gettext("Visit timeout, minutes")}
              value={@config.session_timeout_minutes}
              min="1"
              max="1440"
            />
          </div>

          <.checkbox
            id="auto_prune"
            name="auto_prune"
            checked={@auto_prune?}
            label={gettext("Delete old data automatically")}
          >
            <:description>
              {gettext(
                "Off by default: nothing is deleted until you tick this. When on, raw events and inactive visitor profiles older than “Keep raw events” and recordings older than “Keep recordings” are deleted every hour, also while tracking is off. Daily totals are always kept."
              )}
            </:description>
          </.checkbox>

          <div class={["grid gap-4 sm:grid-cols-2", age_field_class()]}>
            <.input
              type="number"
              id="retention_days"
              name="retention_days"
              label={gettext("Keep raw events, days")}
              value={@retention_days}
              min="0"
              max="3650"
            />
          </div>
          <p class={["-mt-2 text-xs text-base-content/50", age_field_class()]}>
            {gettext(
              "Used once automatic deletion is on. 0 keeps raw events and visitor profiles forever."
            )}
          </p>
        </section>

        <section
          id="web-analytics-identity"
          class="space-y-4 rounded-xl border border-base-300 bg-base-100 p-4"
        >
          <div>
            <h2 class="text-sm font-semibold">{gettext("Who a visitor is")}</h2>
            <p class="text-xs text-base-content/50">
              {gettext(
                "By default nothing that identifies a visitor is kept: a visitor is a one-way hash of the address and the browser that changes every day. Each switch below keeps more — to see which network a crawler comes from, to tell scrapers apart, to have something to block by. An address is personal data, and what may be kept without asking the visitor depends on the law your site answers to; that decision is yours."
              )}
            </p>
          </div>

          <div class="grid gap-4 sm:grid-cols-2">
            <fieldset class="fieldset">
              <legend class="fieldset-legend">{gettext("A visitor ID lasts")}</legend>
              <label class="select w-full">
                <select id="visitor_rotation" name="visitor_rotation">
                  <option
                    :for={{value, label} <- rotation_options()}
                    value={value}
                    selected={@config.visitor_rotation == value}
                  >
                    {label}
                  </option>
                </select>
              </label>
              <p class="label whitespace-normal">
                {gettext(
                  "After that the same person counts as a new visitor. A longer period recognises a returning visitor across days; changing it splits today's open visits."
                )}
              </p>
            </fieldset>

            <fieldset class="fieldset">
              <legend class="fieldset-legend">{gettext("IP address")}</legend>
              <label class="select w-full">
                <select id="store_ip" name="store_ip">
                  <option
                    :for={{value, label} <- ip_options()}
                    value={value}
                    selected={@config.store_ip == value}
                  >
                    {label}
                  </option>
                </select>
              </label>
              <p class="label whitespace-normal">
                {gettext(
                  "Its network is the first three parts of an IPv4 address, or the first 48 bits of an IPv6 one — enough to say whose network, not which machine."
                )}
              </p>
            </fieldset>
          </div>

          <.checkbox
            name="store_user_agent"
            checked={@config.store_user_agent?}
            label={gettext("Keep the browser's full User-Agent")}
          >
            <:description>
              {gettext(
                "The whole string the browser sent, beside the browser, system and device read out of it — which crawler it was, which library, which exact version."
              )}
            </:description>
          </.checkbox>

          <.checkbox
            name="store_headers"
            checked={@config.store_headers?}
            label={gettext("Keep request headers")}
          >
            <:description>
              {gettext(
                "The headers of a visit's first page view, in the order they arrived: what a script posing as a browser rarely gets right. Cookies, authorisation and anything named like a token or key are never kept; headers carrying the visitor's address only when the whole address is."
              )}
            </:description>
          </.checkbox>

          <.checkbox
            name="store_network"
            checked={@config.store_network?}
            label={gettext("Keep the network's owner")}
          >
            <:description>
              {gettext(
                "The network's number and name, and whether it is a hosting provider — when the site's geo resolver returns them. Nothing in the module knows them by itself."
              )}
            </:description>
          </.checkbox>

          <.checkbox
            name="store_signals"
            checked={@config.store_signals?}
            label={gettext("Keep device measurements")}
          >
            <:description>
              {gettext(
                "What the client script can measure about the device — screen, time zone, languages, processor, graphics card, fonts, how it draws a canvas and renders a sound — and a hash of them that stays the same when the visitor's address changes. This is browser fingerprinting: it recognises a scraper across the addresses it rotates through, and a person across theirs. Needs the client script switched on."
              )}
            </:description>
          </.checkbox>

          <p class="text-xs text-base-content/50">
            {gettext(
              "Kept once per visitor, when a visit starts, and removed when the visitor hasn't been seen for as long as raw events are kept. Switching one off stops it being recorded; what is already stored stays until then."
            )}
          </p>
        </section>

        <section
          id="web-analytics-consent"
          class="space-y-4 rounded-xl border border-base-300 bg-base-100 p-4"
        >
          <div>
            <h2 class="text-sm font-semibold">{gettext("When it is collected")}</h2>
            <p class="text-xs text-base-content/50">
              {gettext(
                "Whether a visitor has to be asked first depends on the law your site answers to, so each kind of collection has its own rule. “Always” is how the module has always worked. The other two read the visitor's answer from the consent banner, and a browser that sends Global Privacy Control or Do Not Track counts as an objection."
              )}
            </p>
          </div>

          <div class="flex flex-wrap items-center gap-2">
            <span class="text-xs text-base-content/60">{gettext("Start from:")}</span>
            <button
              :for={{preset, label} <- consent_presets()}
              type="button"
              class="btn btn-xs btn-outline"
              phx-click="consent_preset"
              phx-value-preset={preset}
              phx-disable-with={label}
            >
              {label}
            </button>
            <span :if={@consent_draft} class="text-xs text-warning">
              {gettext("Not saved yet.")}
            </span>
          </div>

          <div class="grid gap-4 sm:grid-cols-2">
            <fieldset :for={{purpose, label, hint} <- consent_purposes()} class="fieldset">
              <legend class="fieldset-legend">{label}</legend>
              <label class="select w-full">
                <select
                  id={"consent_#{purpose}_#{@consent_rev}"}
                  name={"consent_#{purpose}"}
                  aria-label={label}
                >
                  <option
                    :for={{value, option} <- consent_mode_options()}
                    value={value}
                    selected={consent_mode(@consent_draft, @config, purpose) == value}
                  >
                    {option}
                  </option>
                </select>
              </label>
              <p class="label whitespace-normal">{hint}</p>
            </fieldset>
          </div>

          <p class="text-xs text-base-content/50">
            {gettext(
              "Details, device measurements and recordings describe a visitor, so they are only ever kept for one whose visits are counted."
            )}
          </p>

          <p id="web-analytics-consent-session" class="text-xs text-base-content/50">
            {gettext(
              "Live pages cannot read the banner's cookie: they follow a note the tracking plug leaves in the site's session. The plug must therefore run after the session is fetched — below :fetch_session in the browser pipeline. Where it runs earlier, or a live page is reached without it, nothing that waits for an answer is collected on live pages."
            )}
          </p>

          <div class="grid gap-4 sm:grid-cols-2">
            <fieldset class="fieldset">
              <legend class="fieldset-legend">{gettext("Without an answer that allows it")}</legend>
              <label class="select w-full">
                <select id="without_consent" name="without_consent">
                  <option
                    :for={{value, label} <- without_consent_options()}
                    value={value}
                    selected={@config.without_consent == value}
                  >
                    {label}
                  </option>
                </select>
              </label>
              <p class="label whitespace-normal">
                {gettext(
                  "For a visitor whose visits may not be counted. Counting the view keeps page totals honest, but every such view is a visitor and a visit of its own, so those two numbers rise with it."
                )}
              </p>
            </fieldset>

            <fieldset class="fieldset">
              <legend class="fieldset-legend">{gettext("Asked under")}</legend>
              <label class="select w-full">
                <select id="consent_category" name="consent_category">
                  <option
                    :for={{value, label} <- consent_category_options()}
                    value={value}
                    selected={@config.consent_category == value}
                  >
                    {label}
                  </option>
                </select>
              </label>
              <p class="label whitespace-normal">
                {gettext("The banner's category whose answer these rules follow.")}
              </p>
            </fieldset>
          </div>

          <p id="web-analytics-consent-source" class="text-xs text-base-content/60">
            {consent_source_text(@consent_source)}
          </p>

          <div
            :if={@consent_source == :none and waits_for_yes?(@config)}
            id="web-analytics-consent-unasked"
            role="alert"
            class="alert alert-warning text-sm"
          >
            {gettext(
              "Something here waits for a yes, and nothing asks for one — so it is never collected. Switch on the Legal module's cookie banner, or point consent_source at your own consent tool."
            )}
          </div>

          <div
            :if={@config.store_signals? and @config.consent.device != :consent}
            id="web-analytics-consent-device"
            role="alert"
            class="alert alert-warning text-sm"
          >
            {gettext(
              "Device measurements are taken without the visitor's agreement. They read the device to recognise it again — browser fingerprinting — which EU and UK regulators treat as needing consent whatever it is used for, security included. Elsewhere the rule differs; the choice is yours."
            )}
          </div>
        </section>

        <section
          id="web-analytics-own-traffic"
          class="space-y-4 rounded-xl border border-base-300 bg-base-100 p-4"
        >
          <div>
            <h2 class="text-sm font-semibold">{gettext("Traffic left out")}</h2>
            <p class="text-xs text-base-content/50">
              {gettext(
                "Visits by the site's own people, and from hosting networks, are stored with a mark and left out of the statistics, alerts and recordings — nothing is deleted. Untick a kind to count it in again; a report shows it all with Flagged traffic. Only the mark is stored, never an address."
              )}
            </p>
          </div>

          <.checkbox
            name="exclude_internal_network"
            checked={flag_excluded?(@config, :internal_network)}
            label={gettext("Leave out internal networks")}
          >
            <:description>
              {if @internal_networks.valid > 0,
                do:
                  ngettext(
                    "Addresses in the network listed below or in the app's config (internal_networks).",
                    "Addresses in the %{count} networks listed below or in the app's config (internal_networks).",
                    @internal_networks.valid
                  ),
                else: gettext("No networks are listed yet.")}
            </:description>
          </.checkbox>

          <.textarea
            id="internal_networks"
            name="internal_networks"
            label={gettext("Internal networks")}
            value={@internal_networks_raw}
            rows="3"
            placeholder="192.0.2.0/24"
            class="textarea w-full font-mono text-xs"
          />
          <p class="-mt-2 text-xs text-base-content/50">
            {gettext(
              "The office, VPN or server addresses, one per line: an address, or a network as 192.0.2.0/24 or 2001:db8::/48. Networks the app's config lists count as well. The addresses aren't written into the activity log."
            )}
          </p>
          <p class="-mt-2 text-xs text-base-content/50">
            {gettext(
              "A network can't be wider than /8 (IPv4) or /16 (IPv6). Addresses are matched against the visitor's address as this module reads it: behind a reverse proxy on the same machine or network that is the last X-Forwarded-For entry (else X-Real-IP), so the proxy has to send it. If nothing is left out, look there first."
            )}
          </p>
          <p
            :if={@internal_networks.invalid > 0}
            id="web-analytics-invalid-networks"
            class="-mt-2 text-xs text-warning"
          >
            {ngettext(
              "%{count} entry in internal_networks is not a network, or is wider than /8 (IPv4) or /16 (IPv6), and is skipped.",
              "%{count} entries in internal_networks are not networks, or are wider than /8 (IPv4) or /16 (IPv6), and are skipped.",
              @internal_networks.invalid
            )}
          </p>

          <.checkbox
            name="exclude_admin"
            checked={flag_excluded?(@config, :admin)}
            label={gettext("Leave out site staff")}
          >
            <:description>
              {gettext(
                "Signed-in users holding one of the staff roles below — whichever role they are acting as. A visit that turns into a staff member's (a sign-in midway) is left out whole."
              )}
            </:description>
          </.checkbox>

          <.input
            id="internal_roles"
            name="internal_roles"
            maxlength={Admin.max_setting_length()}
            label={gettext("Staff roles")}
            value={@internal_roles}
          />
          <p class="-mt-2 text-xs text-base-content/50">
            {gettext("Comma-separated role names, e.g. Owner, Admin. Empty: no one counts as staff.")}
          </p>

          <.checkbox
            name="exclude_admin_network"
            checked={flag_excluded?(@config, :admin_network)}
            label={gettext("Leave out staff networks")}
          >
            <:description>
              {gettext(
                "Every visit from an address where a staff member signed in or was active within the hours below. Behind a mobile network, carrier-grade NAT or an office gateway one address is many people: a staff sign-in from a phone leaves out everyone sharing that address for those hours. Visits before the sign-in are not marked afterwards."
              )}
            </:description>
          </.checkbox>

          <.input
            type="number"
            id="admin_network_hours"
            name="admin_network_hours"
            label={gettext("Staff network, hours")}
            value={@config.admin_network_hours}
            min="0"
            max="720"
          />
          <p class="-mt-2 text-xs text-base-content/50">
            {gettext("0 stops marking staff networks. Kept in memory only.")}
          </p>

          <.checkbox
            name="exclude_datacenter"
            checked={flag_excluded?(@config, :datacenter)}
            label={gettext("Leave out hosting networks")}
          >
            <:description>
              {gettext(
                "Visits from the networks of hosting providers, clouds and VPN services, where bot farms run real browsers from — the networks the app's config lists (hosting_asns, hosting_asn?), or that the geo resolver calls a hosting provider's. Nobody is blocked: a person on a VPN is counted apart, and the reports can show these visits on their own."
              )}
              <span
                :if={@hosting_gap == :networks}
                id="web-analytics-hosting-unconfigured"
                class="block mt-1 text-warning"
              >
                {gettext(
                  "Nothing is marked yet: the app's config sets none of hosting_asns, hosting_asn? or hosting_from_resolver, so no network counts as a hosting one."
                )}
              </span>
              <span
                :if={@hosting_gap == :resolver}
                id="web-analytics-hosting-no-resolver"
                class="block mt-1 text-warning"
              >
                {gettext(
                  "The app's config names hosting networks but has no geo_resolver, which is what tells the network a visitor is on: only hits the app sends with their own network can be marked."
                )}
              </span>
            </:description>
          </.checkbox>
        </section>

        <section
          id="web-analytics-rate-limits"
          class="space-y-4 rounded-xl border border-base-300 bg-base-100 p-4"
        >
          <div>
            <h2 class="text-sm font-semibold">{gettext("Rate limits")}</h2>
            <p class="text-xs text-base-content/50">
              {gettext(
                "The limits themselves are rules in the site's code (RateLimit.Plug in the router): each request they cover is counted for its visitor and for its network. The internal networks and staff are never limited. Counters and refusals live in memory; nothing about them is stored."
              )}
              <.link navigate={Paths.rate_limits()} class="link">
                {ngettext(
                  "%{count} rule installed",
                  "%{count} rules installed",
                  @rate_limit_rules
                )}
              </.link>
            </p>
          </div>

          <fieldset class="fieldset">
            <legend class="fieldset-legend">{gettext("Rate limits")}</legend>
            <label class="select w-full sm:w-auto">
              <select id="rate_limit" name="rate_limit">
                <option
                  :for={{value, label} <- rate_limit_options()}
                  value={value}
                  selected={@config.rate_limit == value}
                >
                  {label}
                </option>
              </select>
            </label>
            <p class="label whitespace-normal">
              {gettext(
                "Log only counts every request and records the ones over a limit without refusing them — to see what a limit would do before it does it."
              )}
            </p>
          </fieldset>

          <.textarea
            id="blocked_networks"
            name="blocked_networks"
            label={gettext("Blocked networks")}
            value={@blocked_networks_raw}
            rows="3"
            placeholder="198.51.100.0/24"
            class="textarea w-full font-mono text-xs"
          />
          <p class="-mt-2 text-xs text-base-content/50">
            {gettext(
              "Refused with 403 on every path the rate-limit plug covers, while rate limits aren't off. One address or network per line, nothing wider than /8 (IPv4) or /16 (IPv6). Only what you enter here is blocked — nothing is ever added by itself. The addresses aren't written into the activity log."
            )}
          </p>
        </section>

        <section class="space-y-4 rounded-xl border border-base-300 bg-base-100 p-4">
          <div>
            <h2 class="text-sm font-semibold">{gettext("What visitors do")}</h2>
            <p class="text-xs text-base-content/50">
              {gettext(
                "LiveView pages report clicks, form submits and exits over their socket — no script needed. The optional client script adds what the server can't see."
              )}
            </p>
          </div>

          <.checkbox
            name="track_interactions"
            checked={@config.track_interactions?}
            label={gettext("Record LiveView interactions")}
          >
            <:description>
              {gettext(
                "Every event a LiveView handles, by name. Form typing is never recorded, nor are form contents."
              )}
            </:description>
          </.checkbox>

          <div class="grid gap-4 sm:grid-cols-2">
            <.input
              id="ignore_events"
              name="ignore_events"
              maxlength={Admin.max_setting_length()}
              label={gettext("Events not to record")}
              value={@ignore_events}
            />
            <.input
              id="event_params"
              name="event_params"
              maxlength={Admin.max_setting_length()}
              label={gettext("Event values to keep")}
              value={@event_params}
            />
          </div>
          <p class="-mt-2 text-xs text-base-content/50">
            {gettext(
              "Comma-separated. Values of the listed parameter names (short ones only) are kept with an interaction, e.g. which tab was opened."
            )}
          </p>

          <.textarea
            id="track_api_paths"
            name="track_api_paths"
            maxlength={Admin.max_setting_length()}
            label={gettext("API requests")}
            value={@track_api_paths}
            rows="3"
            placeholder="/api/*"
            class="textarea w-full font-mono text-xs"
          />
          <p class="-mt-2 text-xs text-base-content/50">
            {gettext(
              "Off while empty. Requests to these paths — one pattern per line, a trailing * matches a prefix — are recorded with their method and status, whatever they answer (2xx to 4xx), on the Events page. They are not page views and join no visit, so no other number changes. At most 60 a minute per visitor are kept."
            )}
          </p>

          <.checkbox
            name="client_script"
            checked={@config.client_script?}
            label={gettext("Accept the client script")}
          >
            <:description>
              {gettext(
                "Outbound links, downloads, plain buttons, scroll depth, and exits from pages without a LiveView. The script ships with the module; this switch decides whether its reports are stored."
              )}
              <span id="client-script-rate-note" class="mt-1 block">
                {client_rate_note()}
              </span>
            </:description>
          </.checkbox>

          <.checkbox
            name="beacon"
            checked={@config.beacon_enabled?}
            label={gettext("Accept the beacon and pixel")}
          >
            <:description>
              {gettext(
                "Page views reported from the browser, for pages a CDN serves without reaching the app. The endpoints are public — leave off unless you use them."
              )}
            </:description>
          </.checkbox>
        </section>

        <section class="space-y-4 rounded-xl border border-base-300 bg-base-100 p-4">
          <div>
            <h2 class="text-sm font-semibold">{gettext("Session recordings")}</h2>
            <p class="text-xs text-base-content/50">
              {gettext(
                "Replay a visit: where the pointer went, what was clicked and hovered, how the page scrolled. Recorded by the client script; only coordinates and element positions — never text, typing or form values. Visitors asking not to be tracked, bots and excluded paths are never recorded."
              )}
            </p>
          </div>

          <.checkbox name="recording" checked={@config.recording?} label={gettext("Record visits")}>
            <:description>
              {gettext(
                "Off by default. A recorded page sends a few rows a minute while someone is using it — on a busy site, record a share of visitors."
              )}
            </:description>
          </.checkbox>

          <div class="grid gap-4 sm:grid-cols-2">
            <.input
              type="number"
              id="recording_sample"
              name="recording_sample"
              label={gettext("Visitors recorded, %")}
              value={@config.recording_sample}
              min="1"
              max="100"
            />
            <div class={age_field_class()}>
              <.input
                type="number"
                id="recording_retention_days"
                name="recording_retention_days"
                label={gettext("Keep recordings, days")}
                value={@recording_retention_days}
                min="0"
                max="3650"
              />
            </div>
          </div>
          <p class={["-mt-2 text-xs text-base-content/50", age_field_class()]}>
            {gettext(
              "Used once automatic deletion is on (under Collection). 0 keeps recordings forever."
            )}
          </p>
        </section>

        <section class="space-y-4 rounded-xl border border-base-300 bg-base-100 p-4">
          <div>
            <h2 class="text-sm font-semibold">{gettext("Alerts")}</h2>
            <p class="text-xs text-base-content/50">
              {gettext(
                "Sent to everyone who can open Web Analytics. Each person chooses in-app, email or Telegram, and an hourly or daily digest instead, in"
              )}
              <.link navigate={@notification_settings_path} class="link">
                {gettext("notification settings")}
              </.link>.
            </p>
          </div>

          <.checkbox name="alert_signups" checked={@alerts.signups?} label={gettext("New sign-ups")}>
            <:description>{gettext("Whenever an account is created.")}</:description>
          </.checkbox>

          <.checkbox name="alert_visitors" checked={@alerts.visitors?} label={gettext("New visitors")}>
            <:description>
              {gettext("When someone starts a visit that matches the filters below.")}
            </:description>
          </.checkbox>

          <div class="space-y-3 border-l-2 border-base-200 pl-4">
            <div>
              <p class="mb-1 text-sm font-medium">{gettext("Only from these channels")}</p>
              <div class="flex flex-wrap gap-x-4 gap-y-2">
                <label
                  :for={channel <- Alerts.channels()}
                  class="flex cursor-pointer items-center gap-2 text-sm"
                >
                  <input
                    type="checkbox"
                    class="checkbox checkbox-sm"
                    name="alert_channels[]"
                    value={channel}
                    checked={channel in @alerts.channels}
                  />
                  {channel_label(channel)}
                </label>
              </div>
            </div>

            <.input
              id="alert_paths"
              name="alert_paths"
              maxlength={Admin.max_setting_length()}
              label={gettext("Landing pages")}
              value={Enum.join(@alerts.paths, ", ")}
              placeholder="/pricing, /blog*"
            />
            <p class="-mt-2 text-xs text-base-content/50">
              {gettext("Only visits that start on these pages. Blank means any page.")}
            </p>

            <.checkbox
              name="alert_skip_users"
              checked={@alerts.skip_users?}
              label={gettext("Skip signed-in users")}
            />
          </div>

          <.input
            id="alert_events"
            name="alert_events"
            maxlength={Admin.max_setting_length()}
            label={gettext("Alert on these events")}
            value={Enum.join(@alerts.events, ", ")}
            placeholder="order.placed, contact_submit"
          />
          <p class="-mt-2 text-xs text-base-content/50">
            {gettext(
              "Custom event or interaction names, comma-separated. A trailing * matches a prefix."
            )}
          </p>

          <.input
            type="number"
            id="alert_max_per_hour"
            name="alert_max_per_hour"
            label={gettext("Alerts per hour, at most")}
            value={@alerts.max_per_hour}
            min="0"
            max="10000"
          />
          <p class="-mt-2 text-xs text-base-content/50">
            {gettext(
              "Counted apart for visitor alerts and event alerts. Beyond this, the next alert says how many were held back. 0 means no limit."
            )}
          </p>
        </section>

        <div class="flex justify-end">
          <button type="submit" class="btn btn-primary btn-sm" phx-disable-with={gettext("Saving…")}>
            {gettext("Save settings")}
          </button>
        </div>
      </form>

      <section class="rounded-xl border border-base-300 bg-base-100 p-4">
        <h2 class="text-sm font-semibold">{gettext("Stored data")}</h2>
        <div class="mt-3 grid grid-cols-2 gap-4 text-sm sm:grid-cols-4">
          <div>
            <div class="text-xs uppercase tracking-wide text-base-content/50">
              {gettext("Events")}
            </div>
            <div class="text-lg font-semibold tabular-nums">
              {if @storage.events_estimated?, do: "≈ "}{format_number(@storage.events)}
            </div>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-base-content/50">
              {gettext("Rollup rows")}
            </div>
            <div class="text-lg font-semibold tabular-nums">
              {format_number(@storage.rollup_days)}
            </div>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-base-content/50">
              {gettext("Oldest event")}
            </div>
            <div class="text-lg font-semibold">
              {UtilsDate.for_viewer(@storage.oldest, assigns[:phoenix_kit_current_scope],
                as: :date,
                empty: "—"
              )}
            </div>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-base-content/50">
              {gettext("Visitor profiles")}
            </div>
            <div class="text-lg font-semibold tabular-nums">
              {format_number(@profiles)}
            </div>
          </div>
        </div>

        <form phx-submit="forget_profiles" class="mt-4 flex flex-wrap items-center gap-2">
          <label for="forget-profile-kind" class="text-sm">{gettext("Remove stored profile data")}</label>
          <.select
            id="forget-profile-kind"
            name="kind"
            value="ip"
            options={[
              {gettext("IP address"), "ip"},
              {gettext("User-Agent"), "user_agent"},
              {gettext("Request headers"), "headers"},
              {gettext("Network"), "network"},
              {gettext("Device measurements"), "signals"},
              {gettext("All visitor profiles"), "all"}
            ]}
            class="select-sm"
          />
          <button
            type="submit"
            disabled={@forget_running?}
            phx-disable-with={gettext("Working…")}
            data-confirm={
              gettext(
                "Remove the selected data from every profile? This cannot be undone. Switch its collection setting off first to prevent new data being stored."
              )
            }
            class="btn btn-sm btn-outline btn-error"
          >
            {gettext("Remove stored data")}
          </button>
        </form>

        <p
          id="rollup-status"
          class={[
            "mt-4 text-sm",
            if((@enabled? or @auto_prune?) and is_integer(@rollup.lag) and @rollup.lag > 2,
              do: "text-warning",
              else: "text-base-content/70"
            )
          ]}
        >
          <span id="auto-prune-status">
            {if @auto_prune?,
              do: gettext("Automatic deletion is on."),
              else: gettext("Automatic deletion is off: nothing is deleted on its own.")}
          </span>
          <%= case @rollup.through do %>
            <% nil -> %>
              {gettext("No day has been rolled up yet.")}
            <% :error -> %>
              {gettext("How far the daily rollup has got can't be read right now.")}
            <% date -> %>
              {gettext("Rolled up through %{date}.", date: Date.to_iso8601(date))}
              <span :if={(@enabled? or @auto_prune?) and @rollup.lag > 2}>
                {gettext(
                  "That is %{days} days behind. A large backlog catches up over several hourly passes; if this number doesn't go down, a pass keeps failing (see the log). Reports for days past the raw-event retention are missing until it catches up.",
                  days: @rollup.lag
                )}
              </span>
          <% end %>
        </p>

        <div class="mt-4 flex flex-wrap gap-2">
          <button
            type="button"
            phx-click="run_retention"
            phx-disable-with={gettext("Working…")}
            data-confirm={prune_now_confirm(@retention_days, @recording_retention_days)}
            disabled={@retention_running?}
            class="btn btn-sm btn-outline"
          >
            <span :if={@retention_running?} class="loading loading-spinner loading-xs"></span>
            {gettext("Roll up & prune now")}
          </button>
          <button
            type="button"
            phx-click="rotate_salt"
            phx-disable-with={gettext("Rotating…")}
            data-confirm={
              gettext(
                "Visitors seen before now will be counted again today, and open visits split. Continue?"
              )
            }
            class="btn btn-sm btn-ghost"
          >
            {gettext("Rotate visitor salt")}
          </button>
        </div>
      </section>

      <section class="rounded-xl border border-base-300 bg-base-100 p-4 text-sm">
        <h2 class="text-sm font-semibold">{gettext("Installation")}</h2>
        <ol class="mt-3 list-decimal space-y-3 pl-5 text-base-content/70">
          <li>
            {gettext("Add the plug to your router's browser pipeline, after the session is fetched:")}
            <pre class="mt-1 overflow-x-auto rounded bg-base-200 p-2 text-xs"><code>plug PhoenixKitWebAnalytics.Plug</code></pre>
          </li>
          <li>
            {gettext("For LiveView pages, add the hook to your live_session:")}
            <pre class="mt-1 overflow-x-auto rounded bg-base-200 p-2 text-xs"><code>{"on_mount: [{PhoenixKitWebAnalytics.LiveHook, :track_navigation}]"}</code></pre>
          </li>
          <li>
            {gettext(
              "And let the LiveView socket see the visitor's address and browser — on both transports, websocket and longpoll:"
            )}
            <pre class="mt-1 overflow-x-auto rounded bg-base-200 p-2 text-xs"><code>{"connect_info: [:peer_data, :x_headers, :user_agent, session: @session_options]"}</code></pre>
          </li>
          <li>
            {gettext(
              "Behind a reverse proxy on the same host or network, the visitor's address is read from X-Forwarded-For (a port the proxy appends is dropped). Behind a chain — a CDN in front of a load balancer — put a plug that rewrites remote_ip (such as remote_ip) before the tracking plug."
            )}
          </li>
        </ol>
      </section>
    </div>
    """
  end
end
