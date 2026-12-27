defmodule PhoenixKitWebAnalytics.Config do
  @moduledoc """
  Settings-backed configuration for the Web Analytics module.

  Everything an operator can change lives in the host's `phoenix_kit_settings`
  table under a `web_analytics_` prefix, so it is editable from the admin
  Settings tab with no redeploy. This module is the only place that knows the
  key names and their defaults.

  ## Hot path

  `collection_config/0` is called on **every tracked request**, so it reads
  through `PhoenixKit.Settings.get_settings_cached/2` — one ETS multi-get, not
  a query per key — and every accessor degrades to its default (tracking off)
  if the settings table isn't reachable. Nothing here may raise: a broken
  settings read must cost the host a missing analytics row, never a failed
  page render.

  ## Keys

  | Key | Default | What it does |
  |-----|---------|--------------|
  | `web_analytics_enabled` | `false` | Master switch (the module toggle) |
  | `web_analytics_track_bots` | `false` | Store hits whose User-Agent looks automated |
  | `web_analytics_detect_bots` | `true` | Also flag bots by behaviour — see `PhoenixKitWebAnalytics.BotSignals` |
  | `web_analytics_respect_dnt` | `true` | Skip requests sending `DNT: 1` |
  | `web_analytics_exclude_paths` | `/admin`, `/admin/*` … (`default_exclusions/0`) | Newline/comma separated path patterns to ignore, in every language (see `excluded?/2`); `-` is none |
  | `web_analytics_session_timeout_minutes` | `30` | Inactivity gap that ends a session |
  | `web_analytics_auto_prune` | `false` | Delete old raw events, inactive visitor profiles and recordings automatically, at the ages below. Off: nothing is deleted on its own |
  | `web_analytics_retention_days` | `365` | Age at which raw events and inactive visitor profiles are deleted once `web_analytics_auto_prune` is on (`0` keeps them forever) |
  | `web_analytics_beacon_enabled` | `false` | Accept hits from the JS beacon / pixel endpoints |
  | `web_analytics_track_interactions` | `true` | Record LiveView events (clicks, submits) as interactions |
  | `web_analytics_ignore_events` | `validate` | LiveView event names never recorded as interactions (`-` is none) |
  | `web_analytics_event_params` | `tab, view, …` | Event param names whose short values are kept (`-` is none) |
  | `web_analytics_client_script` | `false` | Accept clicks / scroll / leave from the optional client script |
  | `web_analytics_recording` | `false` | Record pointer movement, clicks, hovers and scrolling (session recordings) |
  | `web_analytics_recording_sample` | `100` | Percent of visitors recorded while recording is on |
  | `web_analytics_recording_retention_days` | `30` | Age at which recordings are deleted once `web_analytics_auto_prune` is on (`0` keeps them forever) |
  | `web_analytics_exclude_internal_network` | `true` | Leave internal-network traffic out of the statistics |
  | `web_analytics_exclude_admin` | `true` | Leave the site staff's own visits out of the statistics |
  | `web_analytics_exclude_admin_network` | `true` | Leave visits from the staff's networks out of the statistics |
  | `web_analytics_exclude_datacenter` | `true` | Leave visits from hosting providers' networks out of the statistics (see `PhoenixKitWebAnalytics.Hosting`) |
  | `web_analytics_internal_roles` | `Owner, Admin` | Roles whose holders are site staff (comma-separated; `-` is no one) |
  | `web_analytics_internal_networks_secret` | empty | The site's own networks (CIDR, one per line or comma-separated), added to the config's `internal_networks` |
  | `web_analytics_admin_network_hours` | `24` | How long a staff sign-in marks its network; `0` turns that off |
  | `web_analytics_visitor_rotation` | `daily` | How long a visitor ID lasts: `daily`, `weekly`, `monthly` or `never` |
  | `web_analytics_store_ip` | `off` | Keep the visitor's address: `off`, `truncated` (its network only) or `full` |
  | `web_analytics_store_user_agent` | `false` | Keep the raw User-Agent string |
  | `web_analytics_store_headers` | `false` | Keep the request headers of a visit's first page view |
  | `web_analytics_store_network` | `false` | Keep who runs the visitor's network, when the geo resolver says |
  | `web_analytics_store_signals` | `false` | Keep what the client script measures about the device, and a hash of it |
  | `web_analytics_consent_measurement` | `always` | When visits are counted: `always`, `consent` or `unless_objected` |
  | `web_analytics_consent_profile` | `always` | The same, for what the `store_ip` / `_user_agent` / `_headers` / `_network` settings keep |
  | `web_analytics_consent_device` | `always` | The same, for device measurements |
  | `web_analytics_consent_recording` | `always` | The same, for session recordings |
  | `web_analytics_consent_category` | `analytics` | The consent category the four are asked under |
  | `web_analytics_without_consent` | `drop` | A page view that may not be counted: `drop` it, or count it `anonymous` |
  | `web_analytics_hash_secret` | generated | Secret mixed into the visitor hash |
  | `web_analytics_track_api_paths` | empty | Path patterns (one per line, like the exclusions) whose requests are recorded as `"api"` events — any method, any 2xx–4xx status; empty is off |
  | `web_analytics_rate_limit` | `on` | What `PhoenixKitWebAnalytics.RateLimit` does with its rules: `on`, `log_only` (count and record, never refuse) or `off` |
  | `web_analytics_blocked_networks_secret` | empty | Networks refused by `PhoenixKitWebAnalytics.RateLimit.Plug` with a 403 (one per line) |

  The five `store_*` keys and the rotation decide what is kept about *who*
  a visitor is — see `PhoenixKitWebAnalytics.Profiles`. All of them default
  to keeping nothing, which is what the module did before they existed.

  The four `consent_*` modes say *when* each kind of collection may happen
  for a visitor — see `PhoenixKitWebAnalytics.Consent`. `always` is what the
  module did before they existed.

  The flags behind the four `exclude_*` keys are described in
  `PhoenixKitWebAnalytics.TrafficFlags`. The internal networks come from two
  places, both counted: the `web_analytics_internal_networks_secret` setting
  (one network per line, edited in Settings) and the host's runtime config:

      config :phoenix_kit_web_analytics,
        internal_networks: ["203.0.113.0/24", "2001:db8::/48"]

  The setting's name keeps the word "secret" for the same reason the salt's
  does: core withholds the value of such a key from its permanent
  `setting.changed` activity entries and its change broadcast, and these are
  the operator's own addresses. The same goes for
  `web_analytics_blocked_networks_secret`: whom the operator refuses is
  nobody else's business either.
  """

  require Logger

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Role

  @enabled_key "web_analytics_enabled"
  @track_bots_key "web_analytics_track_bots"
  @detect_bots_key "web_analytics_detect_bots"
  @respect_dnt_key "web_analytics_respect_dnt"
  @exclude_paths_key "web_analytics_exclude_paths"
  @session_timeout_key "web_analytics_session_timeout_minutes"
  @retention_days_key "web_analytics_retention_days"
  # Off on every install, upgrades included: a stored age (which any save of
  # the settings form wrote) is not a request to delete.
  @auto_prune_key "web_analytics_auto_prune"
  @beacon_key "web_analytics_beacon_enabled"
  # The name must keep the word "secret": core withholds the value of any key
  # whose name marks it as one from its permanent `setting.changed` activity
  # entries and change broadcast. The old `…_hash_salt` key matched nothing, so
  # every salt (and every rotation) was written into the activity log in
  # plaintext — a salt anyone with feed access could recompute visitor IDs from.
  @salt_key "web_analytics_hash_secret"
  @track_interactions_key "web_analytics_track_interactions"
  @ignore_events_key "web_analytics_ignore_events"
  @event_params_key "web_analytics_event_params"
  @client_script_key "web_analytics_client_script"
  @recording_key "web_analytics_recording"
  @recording_sample_key "web_analytics_recording_sample"
  @recording_retention_key "web_analytics_recording_retention_days"
  @exclude_internal_network_key "web_analytics_exclude_internal_network"
  @exclude_admin_key "web_analytics_exclude_admin"
  @exclude_admin_network_key "web_analytics_exclude_admin_network"
  @exclude_datacenter_key "web_analytics_exclude_datacenter"
  @internal_roles_key "web_analytics_internal_roles"
  @admin_network_hours_key "web_analytics_admin_network_hours"
  # "secret" in the name keeps the addresses out of core's activity log (see
  # the moduledoc).
  @internal_networks_key "web_analytics_internal_networks_secret"
  @visitor_rotation_key "web_analytics_visitor_rotation"
  @store_ip_key "web_analytics_store_ip"
  @store_user_agent_key "web_analytics_store_user_agent"
  @store_headers_key "web_analytics_store_headers"
  @store_network_key "web_analytics_store_network"
  @store_signals_key "web_analytics_store_signals"
  @consent_category_key "web_analytics_consent_category"
  @without_consent_key "web_analytics_without_consent"
  @rate_limit_key "web_analytics_rate_limit"
  @api_paths_key "web_analytics_track_api_paths"
  # "secret" in the name keeps the addresses out of core's activity log.
  @blocked_networks_key "web_analytics_blocked_networks_secret"
  @rate_limit_modes [:on, :log_only, :off]

  @ip_modes [:off, :truncated, :full]

  # What each kind of collection waits for. One key per purpose.
  @consent_modes [:always, :consent, :unless_objected]
  @consent_keys [
    measurement: "web_analytics_consent_measurement",
    profile: "web_analytics_consent_profile",
    device: "web_analytics_consent_device",
    recording: "web_analytics_consent_recording"
  ]
  @consent_categories ~w(analytics marketing preferences)
  @without_consent_modes [:drop, :anonymous]

  # One "leave this flag out of the statistics" switch per TrafficFlags bit.
  @exclude_flag_keys [
    internal_network: @exclude_internal_network_key,
    admin: @exclude_admin_key,
    admin_network: @exclude_admin_network_key,
    datacenter: @exclude_datacenter_key
  ]

  @module_key "web_analytics"

  # Each default covers its route and what is under it, not every path that
  # starts with the same letters: `/admin*` would also leave out `/administer`,
  # `/dev*` `/developers`, `/live*` `/livestream`. `/phoenix_kit*` (core's
  # admin prefix) stays a prefix.
  @default_exclusions "/admin\n/admin/*\n/dev\n/dev/*\n/phoenix\n/phoenix/*\n/phoenix_kit*\n/live\n/live/*"
  @default_session_timeout 30
  @default_retention_days 365
  @default_ignore_events "validate"
  @default_event_params "tab, view, section, step, sort, filter, period"
  @default_recording_retention_days 30
  @default_admin_network_hours 24
  @max_admin_network_hours 720

  @hot_keys [
    @enabled_key,
    @track_bots_key,
    @detect_bots_key,
    @respect_dnt_key,
    @exclude_paths_key,
    @session_timeout_key,
    @beacon_key,
    @track_interactions_key,
    @ignore_events_key,
    @event_params_key,
    @client_script_key,
    @recording_key,
    @recording_sample_key,
    @exclude_internal_network_key,
    @exclude_admin_key,
    @exclude_admin_network_key,
    @exclude_datacenter_key,
    @internal_roles_key,
    @internal_networks_key,
    @admin_network_hours_key,
    @visitor_rotation_key,
    @store_ip_key,
    @store_user_agent_key,
    @store_headers_key,
    @store_network_key,
    @store_signals_key,
    @consent_category_key,
    @without_consent_key,
    @rate_limit_key,
    @blocked_networks_key,
    @api_paths_key
    | Keyword.values(@consent_keys)
  ]

  @type consent_mode :: :always | :consent | :unless_objected
  @type consent_modes :: %{
          measurement: consent_mode(),
          profile: consent_mode(),
          device: consent_mode(),
          recording: consent_mode()
        }

  @type collection_config :: %{
          enabled?: boolean(),
          track_bots?: boolean(),
          detect_bots?: boolean(),
          respect_dnt?: boolean(),
          beacon_enabled?: boolean(),
          exclusions: [String.t()],
          session_timeout_minutes: pos_integer(),
          track_interactions?: boolean(),
          client_script?: boolean(),
          recording?: boolean(),
          recording_sample: 1..100,
          ignore_events: [String.t()],
          event_params: [String.t()],
          excluded_flags: non_neg_integer(),
          internal_roles: [String.t()],
          internal_networks: list(),
          admin_network_hours: non_neg_integer(),
          visitor_rotation: PhoenixKitWebAnalytics.Visitor.rotation(),
          store_ip: :off | :truncated | :full,
          store_user_agent?: boolean(),
          store_headers?: boolean(),
          store_network?: boolean(),
          store_signals?: boolean(),
          consent: consent_modes(),
          consent_category: String.t(),
          without_consent: :drop | :anonymous,
          rate_limit: :on | :log_only | :off,
          blocked_networks: [String.t()],
          api_paths: [String.t()]
        }

  @doc "Settings key for the module's master switch."
  @spec enabled_key() :: String.t()
  def enabled_key, do: @enabled_key

  @doc "The `module_key/0` these settings are attributed to."
  @spec module_key() :: String.t()
  def module_key, do: @module_key

  @doc """
  Every setting the collection path needs, in one cached read.

  Returns defaults (with `enabled?: false`) if settings are unavailable, so a
  caller can treat the result as authoritative without a rescue of its own.
  Networks declared in app config are still included, because that list is
  host code. The blocklist lives only in settings, so an outage leaves it empty.
  """
  @spec collection_config() :: collection_config()
  def collection_config do
    values = Settings.get_settings_cached(@hot_keys, %{})

    %{
      enabled?: truthy?(values[@enabled_key], false),
      track_bots?: truthy?(values[@track_bots_key], false),
      detect_bots?: truthy?(values[@detect_bots_key], true),
      respect_dnt?: truthy?(values[@respect_dnt_key], true),
      beacon_enabled?: truthy?(values[@beacon_key], false),
      exclusions: parse_exclusions(values[@exclude_paths_key]),
      session_timeout_minutes:
        positive_integer(values[@session_timeout_key], @default_session_timeout),
      track_interactions?: truthy?(values[@track_interactions_key], true),
      client_script?: truthy?(values[@client_script_key], false),
      recording?: truthy?(values[@recording_key], false),
      recording_sample: values[@recording_sample_key] |> positive_integer(100) |> min(100),
      ignore_events: parse_list(values[@ignore_events_key] || @default_ignore_events),
      event_params: parse_list(values[@event_params_key] || @default_event_params),
      excluded_flags: excluded_flags(values),
      internal_roles: parse_roles(values[@internal_roles_key]),
      internal_networks: network_entries(values[@internal_networks_key]),
      admin_network_hours: admin_network_hours(values[@admin_network_hours_key]),
      visitor_rotation:
        one_of(values[@visitor_rotation_key], PhoenixKitWebAnalytics.Visitor.rotations(), :daily),
      store_ip: one_of(values[@store_ip_key], @ip_modes, :off),
      store_user_agent?: truthy?(values[@store_user_agent_key], false),
      store_headers?: truthy?(values[@store_headers_key], false),
      store_network?: truthy?(values[@store_network_key], false),
      store_signals?: truthy?(values[@store_signals_key], false),
      consent: consent_modes(values),
      consent_category: consent_category(values[@consent_category_key]),
      without_consent: one_of(values[@without_consent_key], @without_consent_modes, :drop),
      rate_limit: one_of(values[@rate_limit_key], @rate_limit_modes, :on),
      blocked_networks: parse_list(values[@blocked_networks_key]),
      api_paths: parse_patterns(values[@api_paths_key])
    }
  rescue
    error ->
      Logger.debug("[WebAnalytics] settings read failed: #{inspect(error)}")
      disabled_config()
  catch
    :exit, _ -> disabled_config()
  end

  @doc false
  # The map `collection_config/0` returns when the read above fails. Public
  # so that answer can be asserted without taking the settings table down.
  @spec config_without_settings() :: collection_config()
  def config_without_settings, do: disabled_config()

  @doc "Whether tracking is switched on."
  @spec enabled?() :: boolean()
  def enabled?, do: collection_config().enabled?

  @doc """
  The `PhoenixKitWebAnalytics.TrafficFlags` bits the statistics leave out —
  every bit unless a setting counts that kind of traffic in.
  """
  @spec excluded_flags() :: non_neg_integer()
  def excluded_flags, do: collection_config().excluded_flags

  @doc """
  The networks whose traffic is the site's own — the ones in Settings, then
  the host's runtime config (`config :phoenix_kit_web_analytics,
  internal_networks: [...]`) — CIDR strings, IPv4 or IPv6. Read as given; see
  `PhoenixKitWebAnalytics.InternalTraffic` for how they are matched.
  """
  @spec internal_networks() :: [String.t()]
  def internal_networks, do: Enum.filter(internal_network_entries(), &is_binary/1)

  @doc """
  Every entry of `internal_networks` as configured, strings or not — so the
  ones that aren't networks can be counted. `collection_config/0` carries the
  same list, read with the rest of the hot keys.
  """
  @spec internal_network_entries() :: list()
  def internal_network_entries, do: network_entries(internal_networks_raw())

  @doc "The networks entered in Settings, as entered."
  @spec internal_networks_raw() :: String.t()
  def internal_networks_raw do
    case Settings.get_settings_cached([@internal_networks_key], %{}) do
      %{@internal_networks_key => value} when is_binary(value) -> value
      _ -> ""
    end
  rescue
    _ -> ""
  catch
    :exit, _ -> ""
  end

  @doc "The default staff roles: core's Owner and Admin."
  @spec default_internal_roles() :: String.t()
  def default_internal_roles, do: Enum.join(system_staff_roles(), ", ")

  @doc "Default hours a staff sign-in marks its network for."
  @spec default_admin_network_hours() :: pos_integer()
  def default_admin_network_hours, do: @default_admin_network_hours

  @doc "How long a visitor ID lasts — see `PhoenixKitWebAnalytics.Visitor`."
  @spec visitor_rotation() :: PhoenixKitWebAnalytics.Visitor.rotation()
  def visitor_rotation, do: collection_config().visitor_rotation

  @doc "The ways a visitor's address can be kept: not at all, its network, or whole."
  @spec ip_modes() :: [:off | :truncated | :full]
  def ip_modes, do: @ip_modes

  @doc "What a kind of collection can wait for: nothing, a yes, or the absence of a no."
  @spec consent_modes() :: [consent_mode()]
  def consent_modes, do: @consent_modes

  @doc "The kinds of collection that each have a consent mode."
  @spec consent_purposes() :: [atom()]
  def consent_purposes, do: Keyword.keys(@consent_keys)

  @doc "The consent categories the collection can be asked under."
  @spec consent_categories() :: [String.t()]
  def consent_categories, do: @consent_categories

  @doc "What `PhoenixKitWebAnalytics.RateLimit` can do: limit, only record, or nothing."
  @spec rate_limit_modes() :: [:on | :log_only | :off]
  def rate_limit_modes, do: @rate_limit_modes

  @doc "The API path patterns entered in Settings, as entered."
  @spec track_api_paths_raw() :: String.t()
  def track_api_paths_raw do
    case Settings.get_settings_cached([@api_paths_key], %{}) do
      %{@api_paths_key => value} when is_binary(value) -> value
      _ -> ""
    end
  rescue
    _ -> ""
  catch
    :exit, _ -> ""
  end

  @doc "The blocked networks entered in Settings, as entered."
  @spec blocked_networks_raw() :: String.t()
  def blocked_networks_raw do
    case Settings.get_settings_cached([@blocked_networks_key], %{}) do
      %{@blocked_networks_key => value} when is_binary(value) -> value
      _ -> ""
    end
  rescue
    _ -> ""
  catch
    :exit, _ -> ""
  end

  @doc "What can happen to a page view that may not be counted."
  @spec without_consent_modes() :: [:drop | :anonymous]
  def without_consent_modes, do: @without_consent_modes

  @doc "Whether the beacon / pixel endpoints accept hits."
  @spec beacon_enabled?() :: boolean()
  def beacon_enabled?, do: collection_config().beacon_enabled?

  @doc "Whether the optional client script's hits (clicks, scroll, leave) are accepted."
  @spec client_script?() :: boolean()
  def client_script?, do: collection_config().client_script?

  @doc """
  Whether a LiveView event is left out of the interaction record — either
  interaction tracking is off, or the name is in the ignore list. A trailing
  `*` in the list matches a prefix, as with path exclusions.
  """
  @spec ignored_event?(String.t()) :: boolean()
  def ignored_event?(event) when is_binary(event) do
    config = collection_config()
    not config.track_interactions? or excluded?(event, config.ignore_events)
  end

  @doc "LiveView event param names whose short values an interaction keeps."
  @spec event_params() :: [String.t()]
  def event_params, do: collection_config().event_params

  @doc "Inactivity gap, in minutes, after which a new session starts."
  @spec session_timeout_minutes() :: pos_integer()
  def session_timeout_minutes, do: collection_config().session_timeout_minutes

  @default_client_hits_per_minute 60

  @doc """
  The client script's ceiling a minute per visitor for clicks, scroll
  reports, exits and custom events sent to the public event endpoint — `config
  :phoenix_kit_web_analytics, client_hits_per_minute: n`, #{@default_client_hits_per_minute} by default;
  only `0` or `false` turn it off. Each address may send
  `client_hits_address_factor/0` times as many.

  A whole number given another way (`"60"`, `60.0`) is taken as that
  number; anything else (`"sixty"`, `-5`, `nil`, `60.5`) is the default,
  with one warning in the log — a typo never switches the ceiling off.
  """
  @spec client_hits_per_minute() :: pos_integer() | false
  def client_hits_per_minute do
    case :phoenix_kit_web_analytics
         |> Application.get_env(:client_hits_per_minute, @default_client_hits_per_minute)
         |> whole_number() do
      limit when is_integer(limit) and limit > 0 ->
        limit

      off when off in [0, false] ->
        false

      _invalid ->
        warn_client_hits_once()
        @default_client_hits_per_minute
    end
  end

  defp whole_number(value) when is_float(value) and value == trunc(value), do: trunc(value)

  defp whole_number(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> number
      _ -> value
    end
  end

  defp whole_number(value), do: value

  defp warn_client_hits_once do
    key = {__MODULE__, :client_hits_warned}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "[WebAnalytics] config :phoenix_kit_web_analytics, client_hits_per_minute: " <>
          "#{inspect(Application.get_env(:phoenix_kit_web_analytics, :client_hits_per_minute))} " <>
          "is not a whole number, 0 or false; using #{@default_client_hits_per_minute}"
      )
    end
  end

  @doc "How many visitors' worth of client-script hits one address may send a minute."
  @spec client_hits_address_factor() :: pos_integer()
  def client_hits_address_factor, do: 6

  @doc """
  Whether the hourly pass deletes old data on its own: raw events and
  inactive visitor profiles past `retention_days/0`, recordings past
  `recording_retention_days/0`. Off unless an operator ticked it; an
  unreadable setting reads as off, so nothing is deleted on a guess.
  """
  @spec auto_prune?() :: boolean()
  def auto_prune? do
    Settings.get_setting(@auto_prune_key, "false") == "true"
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc """
  Days of raw events (and of inactive visitor profiles) to keep once
  automatic deletion is on, or when "Roll up & prune now" runs. `0` keeps
  them forever (rollups are still written).
  """
  @spec retention_days() :: non_neg_integer()
  def retention_days do
    case Settings.get_integer_setting(@retention_days_key, @default_retention_days) do
      days when is_integer(days) and days >= 0 -> days
      # A negative age (written around the form) deletes nothing.
      _ -> 0
    end
  rescue
    _ -> @default_retention_days
  catch
    :exit, _ -> @default_retention_days
  end

  @doc """
  Days of session recordings to keep once automatic deletion is on, or when
  "Roll up & prune now" runs (30 by default). `0` keeps them forever.
  """
  @spec recording_retention_days() :: non_neg_integer()
  def recording_retention_days do
    case Settings.get_integer_setting(@recording_retention_key, @default_recording_retention_days) do
      days when is_integer(days) and days >= 0 -> days
      _ -> 0
    end
  rescue
    _ -> @default_recording_retention_days
  catch
    :exit, _ -> @default_recording_retention_days
  end

  @doc "Raw path-exclusion setting value, for the settings form."
  @spec exclude_paths_raw() :: String.t()
  def exclude_paths_raw do
    case Settings.get_setting(@exclude_paths_key, @default_exclusions) do
      "-" -> ""
      nil -> @default_exclusions
      value -> value
    end
  rescue
    _ -> @default_exclusions
  catch
    :exit, _ -> @default_exclusions
  end

  @doc "Default LiveView event names that are never recorded."
  @spec default_ignore_events() :: String.t()
  def default_ignore_events, do: @default_ignore_events

  @doc "Default event param names whose values are kept."
  @spec default_event_params() :: String.t()
  def default_event_params, do: @default_event_params

  @doc "The default path exclusions, used when the setting was never written."
  @spec default_exclusions() :: String.t()
  def default_exclusions, do: @default_exclusions

  @doc """
  Whether `path` matches any exclusion pattern.

  A pattern is a literal path, optionally ending in `*` to match a prefix.
  Matching is case-sensitive and anchored at the start of the path — or just
  past a leading locale segment (`/et/admin`, `/en-GB/admin`), which is how
  PhoenixKit serves every page in a language other than the default one. So
  `/admin*` leaves out the admin in every language. A locale segment is
  shaped like core's: two or three lowercase letters, optionally a dash and
  two to four more. Router templates may use `/:locale` in its place; other
  leading parameters stay part of the path. Only one segment is read past.

      iex> PhoenixKitWebAnalytics.Config.excluded?("/admin/users", ["/admin*"])
      true

      iex> PhoenixKitWebAnalytics.Config.excluded?("/et/admin/users", ["/admin*"])
      true

      iex> PhoenixKitWebAnalytics.Config.excluded?("/blog", ["/admin*"])
      false
  """
  @spec excluded?(String.t(), [String.t()]) :: boolean()
  def excluded?(path, exclusions) when is_binary(path) and is_list(exclusions) do
    unlocalized = without_locale(path)

    Enum.any?(exclusions, fn pattern ->
      matches_pattern?(path, pattern) or
        (unlocalized != nil and matches_pattern?(unlocalized, pattern))
    end)
  end

  def excluded?(_path, _exclusions), do: false

  # "/et/admin" -> "/admin", "/et" -> "/"; nil when the first segment isn't a
  # locale. A binary match, not a regex: OTP 28 can't keep a compiled regex in
  # an attribute. "api" and "mcp" are core's reserved segments of that shape.
  defp without_locale("/:locale/" <> rest), do: "/" <> rest
  defp without_locale("/:locale"), do: "/"

  defp without_locale("/" <> rest) do
    case String.split(rest, "/", parts: 2) do
      [segment, tail] -> if locale_segment?(segment), do: "/" <> tail
      [segment] -> if locale_segment?(segment), do: "/"
    end
  end

  defp without_locale(_path), do: nil

  defp locale_segment?(segment) when segment in ["api", "mcp"], do: false

  defp locale_segment?(segment) do
    case String.split(segment, "-", parts: 2) do
      [language] -> letters?(language, 2..3, false)
      [language, region] -> letters?(language, 2..3, false) and letters?(region, 2..4, true)
    end
  end

  defp letters?(binary, sizes, upper?) do
    byte_size(binary) in sizes and
      binary
      |> :binary.bin_to_list()
      |> Enum.all?(&(&1 in ?a..?z or (upper? and &1 in ?A..?Z)))
  end

  @doc """
  The secret mixed into the daily visitor hash, or `nil` when it can't be read
  or created — in which case the hit is dropped rather than hashed with a
  guessable fallback.

  Generated and persisted on first use. Losing it is harmless — it only means
  visitor IDs computed before and after the change don't line up — but it must
  never be exposed to clients, since the hash could then be recomputed from a
  guessed IP + User-Agent pair.
  """
  @spec hash_salt() :: String.t() | nil
  def hash_salt do
    case Settings.get_setting_cached(@salt_key, nil) do
      salt when is_binary(salt) and byte_size(salt) >= 16 -> salt
      _ -> create_salt()
    end
  rescue
    error ->
      Logger.warning(
        "[WebAnalytics] could not read the visitor salt: #{Exception.message(error)}"
      )

      nil
  catch
    :exit, _ -> nil
  end

  @doc """
  The visitor salt as the settings cache holds it, or `nil` — never created
  here, so a caller on a request's path (`PhoenixKitWebAnalytics.RequestVisitor`)
  makes no write and takes no lock. Once the module has been switched on the
  salt exists (`enable_system/0` creates it), and this is the value
  `hash_salt/0` returns.
  """
  @spec cached_hash_salt() :: String.t() | nil
  def cached_hash_salt do
    case Settings.get_setting_cached(@salt_key, nil) do
      salt when is_binary(salt) and byte_size(salt) >= 16 -> salt
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  # The first salt, created once: concurrent first hits (the collector's
  # tasks, other nodes) wait on one lock and re-read inside it, so they all
  # end up with the same salt — two would give one visitor two IDs that day.
  # A session lock on one checked-out connection, not a transaction: core
  # announces a setting write (and drops it from the cache) as the write
  # returns, which inside a transaction would come before the commit.
  defp create_salt do
    repo = PhoenixKit.RepoHelper.repo()

    repo.checkout(fn ->
      repo.query!("SELECT pg_advisory_lock(hashtext($1))", [@salt_key])

      try do
        case Settings.get_setting(@salt_key, nil) do
          salt when is_binary(salt) and byte_size(salt) >= 16 -> salt
          _ -> generate_salt()
        end
      after
        repo.query!("SELECT pg_advisory_unlock(hashtext($1))", [@salt_key])
      end
    end)
  end

  @doc """
  Generates and persists a new visitor hash salt, returning the one that ended
  up stored (`nil` if it couldn't be written) — a rotation. The first salt is
  created through `hash_salt/0` instead, under a lock, so concurrent first
  hits agree on it.
  """
  @spec generate_salt() :: String.t() | nil
  def generate_salt do
    salt = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

    case Settings.update_setting_with_module(@salt_key, salt, @module_key) do
      {:ok, _} -> Settings.get_setting(@salt_key, salt) || salt
      _ -> nil
    end
  rescue
    error ->
      # The message only: an inspected changeset would contain the salt.
      Logger.warning("[WebAnalytics] could not store a visitor salt: #{Exception.message(error)}")
      nil
  catch
    :exit, _ -> nil
  end

  @doc """
  The geo resolver module, or `nil` when none is configured.

  A resolver implements `PhoenixKitWebAnalytics.Geo` and turns an IP tuple
  into `%{country_code: _, region: _, city: _}`. There is no bundled
  implementation — no IP database ships with this package.

      config :phoenix_kit_web_analytics, geo_resolver: MyApp.GeoIP
  """
  @spec geo_resolver() :: module() | nil
  def geo_resolver, do: Application.get_env(:phoenix_kit_web_analytics, :geo_resolver)

  @doc """
  Settings keys owned by this module, for the admin settings form.
  """
  @spec setting_keys() :: %{atom() => String.t()}
  def setting_keys do
    %{
      enabled: @enabled_key,
      track_bots: @track_bots_key,
      detect_bots: @detect_bots_key,
      respect_dnt: @respect_dnt_key,
      exclude_paths: @exclude_paths_key,
      session_timeout: @session_timeout_key,
      retention_days: @retention_days_key,
      auto_prune: @auto_prune_key,
      beacon: @beacon_key,
      track_interactions: @track_interactions_key,
      ignore_events: @ignore_events_key,
      event_params: @event_params_key,
      client_script: @client_script_key,
      recording: @recording_key,
      recording_sample: @recording_sample_key,
      recording_retention_days: @recording_retention_key,
      exclude_internal_network: @exclude_internal_network_key,
      exclude_admin: @exclude_admin_key,
      exclude_admin_network: @exclude_admin_network_key,
      exclude_datacenter: @exclude_datacenter_key,
      internal_roles: @internal_roles_key,
      internal_networks: @internal_networks_key,
      admin_network_hours: @admin_network_hours_key,
      visitor_rotation: @visitor_rotation_key,
      store_ip: @store_ip_key,
      store_user_agent: @store_user_agent_key,
      store_headers: @store_headers_key,
      store_network: @store_network_key,
      store_signals: @store_signals_key,
      consent_measurement: @consent_keys[:measurement],
      consent_profile: @consent_keys[:profile],
      consent_device: @consent_keys[:device],
      consent_recording: @consent_keys[:recording],
      consent_category: @consent_category_key,
      without_consent: @without_consent_key,
      rate_limit: @rate_limit_key,
      blocked_networks: @blocked_networks_key,
      track_api_paths: @api_paths_key
    }
  end

  # ── internals ─────────────────────────────────────────────────────────────

  defp disabled_config do
    %{
      enabled?: false,
      track_bots?: false,
      detect_bots?: true,
      respect_dnt?: true,
      beacon_enabled?: false,
      exclusions: parse_exclusions(@default_exclusions),
      session_timeout_minutes: @default_session_timeout,
      track_interactions?: false,
      client_script?: false,
      recording?: false,
      recording_sample: 100,
      ignore_events: parse_list(@default_ignore_events),
      event_params: [],
      excluded_flags: PhoenixKitWebAnalytics.TrafficFlags.all(),
      internal_roles: system_staff_roles(),
      # App-config networks are host code, not a settings row, so they still
      # exempt when the table can't be read. The setting's own list is absent.
      internal_networks: network_entries(nil),
      admin_network_hours: 0,
      visitor_rotation: :daily,
      store_ip: :off,
      store_user_agent?: false,
      store_headers?: false,
      store_network?: false,
      store_signals?: false,
      consent: Map.new(@consent_keys, fn {purpose, _key} -> {purpose, :always} end),
      consent_category: "analytics",
      without_consent: :drop,
      # The rules come from the host's code and the counters from memory: a
      # settings table that can't be read must not switch them off. The
      # blocklist lives only in settings, so an outage fails open on it.
      rate_limit: :on,
      blocked_networks: [],
      api_paths: []
    }
  end

  # The Settings lines first, then the host's runtime config.
  defp network_entries(raw) do
    configured =
      case Application.get_env(:phoenix_kit_web_analytics, :internal_networks, []) do
        entries when is_list(entries) -> entries
        _ -> []
      end

    parse_list(raw) ++ configured
  end

  defp consent_modes(values) do
    Map.new(@consent_keys, fn {purpose, key} ->
      {purpose, one_of(values[key], @consent_modes, :always)}
    end)
  end

  defp consent_category(value) when value in @consent_categories, do: value
  defp consent_category(_value), do: "analytics"

  # A setting that is one of a few words. Anything else — unset, a typo, a
  # value from a newer version — is the default, never an atom made up from
  # what the table held.
  defp one_of(value, allowed, default) when is_binary(value) do
    Enum.find(allowed, default, &(Atom.to_string(&1) == String.trim(value)))
  end

  defp one_of(_value, _allowed, default), do: default

  # A bit is left out unless its setting says to count it in.
  defp excluded_flags(values) do
    @exclude_flag_keys
    |> Enum.filter(fn {_name, key} -> truthy?(values[key], true) end)
    |> Enum.map(&elem(&1, 0))
    |> PhoenixKitWebAnalytics.TrafficFlags.mask()
  end

  # Role names can hold spaces ("Content Editor"), so only commas and line
  # breaks separate them. "-" is "no one" (the form saves an emptied field
  # so); an unset key is the default.
  defp parse_roles(nil), do: system_staff_roles()
  defp parse_roles("-"), do: []

  defp parse_roles(value) when is_binary(value) do
    value
    |> String.split([",", "\n", "\r"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_roles(_value), do: system_staff_roles()

  defp admin_network_hours(nil), do: @default_admin_network_hours

  defp admin_network_hours(value) when is_integer(value) and value >= 0,
    do: min(value, @max_admin_network_hours)

  defp admin_network_hours(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {hours, ""} when hours >= 0 -> min(hours, @max_admin_network_hours)
      _ -> @default_admin_network_hours
    end
  end

  defp admin_network_hours(_value), do: @default_admin_network_hours

  defp system_staff_roles do
    roles = Role.system_roles()
    [roles.owner, roles.admin]
  end

  # Settings values arrive as strings ("true"/"false"); a missing key is nil.
  defp truthy?(nil, default), do: default
  defp truthy?(true, _default), do: true
  defp truthy?(false, _default), do: false
  defp truthy?(value, _default) when is_binary(value), do: value in ~w(true 1 yes on)
  defp truthy?(_value, default), do: default

  defp positive_integer(value, _default) when is_integer(value) and value > 0, do: value

  defp positive_integer(value, default) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, _} when int > 0 -> int
      _ -> default
    end
  end

  defp positive_integer(_value, default), do: default

  # "-" is "none" (the form saves an emptied field so); unset is the default.
  defp parse_exclusions(nil), do: parse_exclusions(@default_exclusions)
  defp parse_exclusions("-"), do: []

  defp parse_exclusions(value) when is_binary(value) do
    value
    |> String.split([",", "\n", "\r"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_exclusions(_value), do: []

  # Unset is empty (nothing tracked), unlike the exclusions' default.
  defp parse_patterns(value) when is_binary(value), do: parse_exclusions(value)
  defp parse_patterns(_value), do: []

  defp parse_list("-"), do: []

  defp parse_list(value) when is_binary(value) do
    value
    |> String.split([",", "\n", "\r", " "], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_list(_value), do: []

  defp matches_pattern?(path, pattern) do
    if String.ends_with?(pattern, "*") do
      String.starts_with?(path, String.trim_trailing(pattern, "*"))
    else
      path == pattern
    end
  end
end
