defmodule PhoenixKitWebAnalytics.Admin do
  @moduledoc """
  Every change an operator can make to the module — settings, the tracking
  switch, a manual retention pass, a salt rotation, forgetting stored profile data — in one place, each logged
  to `PhoenixKit.Activity` with the acting user.

  All functions take `opts` with `:actor_uuid` (LiveViews pass
  `PhoenixKitWeb.Actor.opts(socket)`). Activity metadata carries setting
  *names* and counts, never the salt.
  """

  require Logger

  alias PhoenixKit.Settings
  alias PhoenixKitWebAnalytics.Alerts
  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.Profiles
  alias PhoenixKitWebAnalytics.Retention

  @module_key "web_analytics"

  @type opts :: [
          actor_uuid: String.t() | nil,
          actor_ip: :inet.ip_address() | nil,
          loaded: %{String.t() => String.t() | nil} | nil
        ]

  @booleans [
    :respect_dnt,
    :track_bots,
    :detect_bots,
    :beacon,
    :track_interactions,
    :client_script,
    :recording,
    :exclude_internal_network,
    :exclude_admin,
    :exclude_admin_network,
    :exclude_datacenter,
    :store_user_agent,
    :store_headers,
    :store_network,
    :store_signals
  ]
  # Settings that are one word out of a few.
  @choices %{
    visitor_rotation: Enum.map(PhoenixKitWebAnalytics.Visitor.rotations(), &Atom.to_string/1),
    store_ip: Enum.map(Config.ip_modes(), &Atom.to_string/1),
    consent_measurement: Enum.map(Config.consent_modes(), &Atom.to_string/1),
    consent_profile: Enum.map(Config.consent_modes(), &Atom.to_string/1),
    consent_device: Enum.map(Config.consent_modes(), &Atom.to_string/1),
    consent_recording: Enum.map(Config.consent_modes(), &Atom.to_string/1),
    consent_category: Config.consent_categories(),
    without_consent: Enum.map(Config.without_consent_modes(), &Atom.to_string/1),
    rate_limit: Enum.map(Config.rate_limit_modes(), &Atom.to_string/1)
  }
  @alert_booleans [:visitors, :signups, :skip_users]
  @lists [:track_api_paths]
  # Lists whose unset key is a default: an emptied field saves "-" (none).
  @defaulted_lists [:exclude_paths, :ignore_events, :event_params]
  @max_setting_length 1000
  @alert_lists [:paths, :events]
  @integers %{
    session_timeout: {1, 1440},
    retention_days: {0, 3650},
    recording_sample: {1, 100},
    recording_retention_days: {0, 3650},
    admin_network_hours: {0, 720}
  }

  @doc "The most characters core stores in one setting value."
  @spec max_setting_length() :: pos_integer()
  def max_setting_length, do: @max_setting_length

  @doc """
  Saves the settings form. Every field present in `params` is validated;
  fields that fail keep their previous value and are returned by name.

  Returns `{:ok, changed_keys}`, `{:error, invalid_fields}` (nothing saved
  when any field is invalid), or `{:error, :not_saved}` when a write failed.
  A field is named by its setting (`:internal_networks` for a line that isn't
  a network), and the internal networks add two of their own:
  `:internal_networks_wide` (a network wider than `/8` for IPv4 or `/16` for
  IPv6) and `:internal_networks_long` (a list over `max_setting_length/0`);
  the blocked networks the same, as `:blocked_networks`,
  `:blocked_networks_wide` and `:blocked_networks_long`.
  Writes stop at the first failure; the ones before it are saved. They are
  not one transaction on purpose: core announces each setting change (cache,
  history, broadcast) as its write returns, so wrapping them would announce
  values that weren't committed yet.

  Options besides `:actor_uuid`:

    * `:actor_ip` — the saving admin's address. A Blocked networks list that
      covers it is refused as `{:error, [:blocked_networks_self]}`: saving it
      would answer the admin's own next request with a 403. So is a change of
      the rate limits' mode over a stored list that covers it (unless it turns
      them off). A stored list this save doesn't touch stops nothing else from
      saving. Without an address the list saves as before.
    * `:loaded` — the stored values the form was rendered from
      (`settings_snapshot/0`). A field whose stored value moved since then
      (another admin saved it) is written only when this form changed it, so
      a stale tab no longer puts back the old values of fields nobody
      touched in it.
  """
  @spec save_settings(map(), opts()) :: {:ok, [String.t()]} | {:error, [atom()] | :not_saved}
  def save_settings(params, opts \\ []) when is_map(params) do
    loaded = Keyword.get(opts, :loaded)

    with {:ok, writes} <- validate(params),
         changes = Enum.reject(writes, &kept_as_stored?(&1, loaded)),
         :ok <- refuse_self_block(changes, Keyword.get(opts, :actor_ip)) do
      changes |> write_all(opts) |> after_save(opts)
    end
  end

  defp after_save({:ok, []}, _opts), do: {:ok, []}

  defp after_save({:ok, changed}, opts) do
    log("settings.updated", opts, %{"changed" => changed})
    # Reports computed under the old settings go, and staff networks past
    # new, shorter hours.
    PhoenixKitWebAnalytics.ReportCache.clear()
    PhoenixKitWebAnalytics.InternalTraffic.forget_expired()
    {:ok, changed}
  end

  defp after_save({:error, key, saved}, opts) do
    if saved != [] do
      log("settings.updated", opts, %{"changed" => saved})
      PhoenixKitWebAnalytics.ReportCache.clear()
    end

    log("settings.update_failed", opts, %{"key" => key, "db_pending" => true})
    {:error, :not_saved}
  end

  defp write_all([], _opts), do: {:ok, []}

  defp write_all(changes, opts) do
    Enum.reduce_while(changes, {:ok, []}, fn {key, value}, {:ok, saved} ->
      if write(key, value, opts),
        do: {:cont, {:ok, saved ++ [key]}},
        else: {:halt, {:error, key, saved}}
    end)
  end

  @doc "Switches tracking on or off (the module toggle)."
  @spec set_tracking(boolean(), opts()) :: :ok | {:error, term()}
  def set_tracking(enabled?, opts \\ []) when is_boolean(enabled?) do
    result =
      if enabled?,
        do: PhoenixKitWebAnalytics.enable_system(),
        else: PhoenixKitWebAnalytics.disable_system()

    case result do
      {:ok, _} ->
        log(if(enabled?, do: "tracking.enabled", else: "tracking.disabled"), opts, %{})
        :ok

      {:error, reason} = error ->
        Logger.warning("[WebAnalytics] tracking switch failed: #{inspect(reason)}")

        log_failure(
          if(enabled?, do: "tracking.enable_failed", else: "tracking.disable_failed"),
          opts
        )

        error
    end
  end

  @doc "Runs a rollup + prune pass now and logs what it did."
  @spec run_retention(opts()) :: %{rolled_up: non_neg_integer(), pruned: non_neg_integer()}
  def run_retention(opts \\ []) do
    result = Retention.run()

    log("retention.run", opts, %{
      "rolled_up" => result.rolled_up,
      "pruned" => result.pruned
    })

    result
  rescue
    error ->
      # The settings page reports it; the audit trail records who asked.
      log_failure("retention.failed", opts)
      reraise error, __STACKTRACE__
  end

  @doc """
  Removes one kind of stored visitor data from every profile (`:ip`,
  `:user_agent`, `:headers`, `:network`, `:signals`), or every profile
  (`:all`) — see `PhoenixKitWebAnalytics.Profiles.forget/1` — and logs which
  kind and how many rows, never a value. Returns the number of rows changed
  or deleted.
  """
  @spec forget_profiles(Profiles.forget_kind(), opts()) :: non_neg_integer()
  def forget_profiles(kind, opts \\ []) do
    count = Profiles.forget(kind)
    log("profiles.forgotten", opts, %{"kind" => Atom.to_string(kind), "count" => count})
    PhoenixKitWebAnalytics.ReportCache.clear()
    count
  rescue
    error ->
      log_failure("profiles.forget_failed", opts)
      reraise error, __STACKTRACE__
  end

  @doc """
  Replaces the visitor salt. Visitor IDs computed after this don't match the
  ones before, so today's visitors are counted again and open sessions split.
  """
  @spec rotate_salt(opts()) :: :ok | :error
  def rotate_salt(opts \\ []) do
    case Config.generate_salt() do
      salt when is_binary(salt) ->
        log("salt.rotated", opts, %{})
        :ok

      nil ->
        log_failure("salt.rotate_failed", opts)
        :error
    end
  end

  # ── validation ────────────────────────────────────────────────────────────

  defp validate(params) do
    keys = Config.setting_keys()
    alert_keys = Alerts.setting_keys()

    {writes, errors} =
      Enum.reduce(
        field_specs(keys, alert_keys),
        {[], []},
        fn {field, key, kind}, {writes, errors} ->
          case cast(kind, Map.get(params, Atom.to_string(field)), params) do
            :skip -> {writes, errors}
            {:ok, value} -> {[{key, value} | writes], errors}
            :error -> {writes, [field | errors]}
            {:error, detail} -> {writes, [detail | errors]}
          end
        end
      )

    if errors == [], do: {:ok, Enum.reverse(writes)}, else: {:error, Enum.reverse(errors)}
  end

  defp field_specs(keys, alert_keys) do
    Enum.map(@booleans, &{&1, Map.fetch!(keys, &1), :boolean}) ++
      Enum.map(@lists, &{&1, Map.fetch!(keys, &1), :text}) ++
      Enum.map(@defaulted_lists, &{&1, Map.fetch!(keys, &1), :roles}) ++
      Enum.map(@integers, fn {field, range} ->
        {field, Map.fetch!(keys, field), {:integer, range}}
      end) ++
      Enum.map(@choices, fn {field, allowed} ->
        {field, Map.fetch!(keys, field), {:choice, allowed}}
      end) ++
      Enum.map(@alert_booleans, &{:"alert_#{&1}", Map.fetch!(alert_keys, &1), :boolean}) ++
      Enum.map(@alert_lists, &{:"alert_#{&1}", Map.fetch!(alert_keys, &1), :text}) ++
      [
        {:internal_roles, keys.internal_roles, :roles},
        {:internal_networks, keys.internal_networks,
         {:networks, {:internal_networks_wide, :internal_networks_long}}},
        {:blocked_networks, keys.blocked_networks,
         {:networks, {:blocked_networks_wide, :blocked_networks_long}}},
        {:alert_max_per_hour, alert_keys.max_per_hour, {:integer, {0, 10_000}}},
        {:alert_channels, alert_keys.channels, :channels},
        # Last on purpose: writes stop at the first failure, so automatic
        # deletion is switched on only after the ages it will use are saved.
        {:auto_prune, keys.auto_prune, :boolean}
      ]
  end

  # The form marks which sections it rendered, so an unchecked box (which
  # submits nothing) reads as "false" rather than "not on this form".
  defp cast(:boolean, value, %{"_form" => _}), do: {:ok, bool_string(value)}
  defp cast(:boolean, nil, _params), do: :skip
  defp cast(:boolean, value, _params), do: {:ok, bool_string(value)}

  defp cast(:text, nil, _params), do: :skip
  # Core stores a setting value of at most 1000 characters; a longer one
  # would fail at the write.
  defp cast(:text, value, _params) when is_binary(value) do
    value = String.trim(value)
    if String.length(value) <= @max_setting_length, do: {:ok, value}, else: :error
  end

  defp cast(:text, _value, _params), do: :error

  # "-" is "none": an emptied field must not read as "unset", which is the
  # default (staff roles Owner, Admin; the default exclusions, ignored events
  # and kept event values).
  defp cast(:roles, nil, _params), do: :skip

  defp cast(:roles, value, params) when is_binary(value) do
    case cast(:text, value, params) do
      {:ok, ""} -> {:ok, "-"}
      other -> other
    end
  end

  defp cast(:roles, _value, _params), do: :error

  # One network per line (or comma-separated); every one must parse, so a
  # typo is shown rather than silently skipped. Kept one per line. A network
  # too wide to be the site's own, and a list too long to store, are named as
  # their own fields.
  defp cast({:networks, _field}, nil, _params), do: :skip

  defp cast({:networks, {too_wide, too_long}}, value, params) when is_binary(value) do
    entries = String.split(value, [",", "\n", "\r", "\t", " "], trim: true)
    checked = Enum.map(entries, &PhoenixKitWebAnalytics.InternalTraffic.check_cidr/1)

    cond do
      Enum.any?(checked, &(&1 == {:error, :invalid})) ->
        :error

      Enum.any?(checked, &(&1 == {:error, :too_wide})) ->
        {:error, too_wide}

      true ->
        case cast(:text, Enum.join(entries, "\n"), params) do
          :error -> {:error, too_long}
          other -> other
        end
    end
  end

  defp cast({:networks, _field}, _value, _params), do: :error

  defp cast({:choice, _allowed}, nil, _params), do: :skip

  defp cast({:choice, allowed}, value, _params) when is_binary(value) do
    if value in allowed, do: {:ok, value}, else: :error
  end

  defp cast({:choice, _allowed}, _value, _params), do: :error

  defp cast({:integer, _range}, nil, _params), do: :skip

  defp cast({:integer, {min, max}}, value, _params) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} when int >= min and int <= max -> {:ok, Integer.to_string(int)}
      _ -> :error
    end
  end

  defp cast({:integer, _range}, _value, _params), do: :error

  # "-" is "no channel chosen" — distinct from "none", which is the direct
  # channel, and from an unset key, which means every channel.
  defp cast(:channels, nil, %{"_form" => _}), do: {:ok, "-"}
  defp cast(:channels, nil, _params), do: :skip

  defp cast(:channels, values, _params) when is_list(values) do
    case Enum.filter(values, &(&1 in Alerts.channels())) do
      [] -> {:ok, "-"}
      chosen -> {:ok, Enum.join(chosen, ", ")}
    end
  end

  defp cast(:channels, _values, _params), do: :error

  @doc """
  The stored values the settings form renders, by setting key, for
  `save_settings/2`'s `:loaded` option.
  """
  @spec settings_snapshot() :: %{String.t() => String.t() | nil}
  def settings_snapshot do
    keys = field_specs(Config.setting_keys(), Alerts.setting_keys()) |> Enum.map(&elem(&1, 1))
    stored = Settings.get_settings_cached(keys, %{})
    Map.new(keys, &{&1, Map.get(stored, &1)})
  rescue
    _ -> %{}
  end

  defp kept_as_stored?({key, value}, loaded),
    do: unchanged?(key, value) or untouched_stale?(key, value, loaded)

  # Asked only when this save changes the list, or the switch that puts it in
  # force: the form submits both every time, and a stored list that already
  # covers the admin (who came in by the bypass token, or whose pages the plug
  # doesn't guard) must not stop every other setting from saving.
  defp refuse_self_block(changes, ip) when is_tuple(ip) do
    keys = Config.setting_keys()
    changed = Map.new(changes)

    list =
      case Map.fetch(changed, keys.blocked_networks) do
        {:ok, list} -> list
        :error -> if turned_on?(changed[keys.rate_limit]), do: stored(keys.blocked_networks)
      end

    entries = String.split(list || "", "\n", trim: true)

    if PhoenixKitWebAnalytics.InternalTraffic.listed?(ip, entries, :blocked_networks_check),
      do: {:error, [:blocked_networks_self]},
      else: :ok
  end

  defp refuse_self_block(_changes, _ip), do: :ok

  defp turned_on?(mode), do: mode not in [nil, "off"]

  # The stored value moved since the form was rendered (another admin, or
  # another tab, saved it): the submitted value is this form's only when it
  # differs from what the form was rendered with. Rendered over an unset key
  # the form shows a default, so there an unchanged default can't be told
  # from an edit; the newer stored value wins.
  defp untouched_stale?(_key, _value, loaded) when not is_map(loaded), do: false

  defp untouched_stale?(key, value, loaded) do
    case Map.fetch(loaded, key) do
      :error ->
        false

      {:ok, rendered} ->
        current = stored(key)
        current != rendered and (is_nil(rendered) or value == rendered)
    end
  end

  defp stored(key) do
    Settings.get_setting(key, nil)
  rescue
    _ -> nil
  end

  # A blank text field over an unset key is not a change either.
  defp unchanged?(key, value) do
    case Settings.get_setting(key, nil) do
      nil -> value == ""
      current -> current == value
    end
  rescue
    _ -> false
  end

  defp bool_string(value), do: to_string(value in ["true", "on", true])

  # The setting's own history (core's `setting.changed`) names the admin too.
  defp write(key, value, opts) do
    history = [actor_uuid: Keyword.get(opts, :actor_uuid), source: "settings"]

    case Settings.update_setting_with_module(key, value, @module_key, history) do
      {:ok, _} ->
        true

      other ->
        Logger.warning("[WebAnalytics] could not save #{key}: #{failure_summary(other)}")
        false
    end
  end

  @doc false
  # What a failed write says about itself, without the value: a changeset
  # carries the changes (the internal networks are addresses), and a log line
  # is not the activity log's withheld place.
  @spec failure_summary(term()) :: String.t()
  def failure_summary({:error, %Ecto.Changeset{errors: errors}}),
    do: "invalid (#{errors |> Keyword.keys() |> Enum.join(", ")})"

  def failure_summary({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)
  def failure_summary(_other), do: "unexpected result"

  # ── activity ──────────────────────────────────────────────────────────────

  defp log(action, opts, metadata) do
    PhoenixKit.Activity.log(@module_key, action,
      actor_uuid: Keyword.get(opts, :actor_uuid),
      resource_type: "web_analytics_settings",
      metadata: metadata
    )

    :ok
  rescue
    error ->
      Logger.warning(
        "[WebAnalytics] activity log failed for #{action}: #{Exception.message(error)}"
      )

      :ok
  end

  defp log_failure(action, opts) do
    log(action, opts, %{"db_pending" => true})
  end
end
