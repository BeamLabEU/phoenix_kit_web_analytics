defmodule PhoenixKitWebAnalytics.AdminTest do
  use PhoenixKitWebAnalytics.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitWebAnalytics.Admin
  alias PhoenixKitWebAnalytics.Alerts
  alias PhoenixKitWebAnalytics.Profiles
  alias PhoenixKitWebAnalytics.Schemas.DailyStat
  alias PhoenixKitWebAnalytics.Schemas.VisitorProfile

  @exclude_key "web_analytics_exclude_paths"
  @retention_key "web_analytics_retention_days"
  @timeout_key "web_analytics_session_timeout_minutes"
  @dnt_key "web_analytics_respect_dnt"
  @bots_key "web_analytics_track_bots"
  @channels_key "web_analytics_alert_channels"
  @salt_key "web_analytics_hash_secret"

  setup do
    # activities.actor_uuid carries no foreign key, so any UUID identifies the
    # actor; a distinct one per test keeps the assertions honest.
    %{actor: UUIDv7.generate()}
  end

  defp read(key) do
    clear_settings_cache()
    Settings.get_setting(key, nil)
  end

  describe "save_settings/2" do
    test "writes each valid field and returns only the changed keys", %{actor: actor} do
      params = %{
        "exclude_paths" => "  /admin\n/health  ",
        "retention_days" => "90",
        "session_timeout" => "45"
      }

      assert {:ok, changed} = Admin.save_settings(params, actor_uuid: actor)

      assert Enum.sort(changed) == Enum.sort([@exclude_key, @retention_key, @timeout_key])
      # Text is trimmed before it is stored.
      assert read(@exclude_key) == "/admin\n/health"
      assert read(@retention_key) == "90"
      assert read(@timeout_key) == "45"
    end

    test "a value longer than a setting can hold is refused by name, and nothing is saved",
         %{actor: actor} do
      params = %{
        "exclude_paths" => String.duplicate("/a-very-long-path\n", 60),
        "retention_days" => "90"
      }

      assert {:error, [:exclude_paths]} = Admin.save_settings(params, actor_uuid: actor)
      assert read(@retention_key) == nil
      refute_activity_logged("settings.updated")
    end

    test "each setting's own history names the admin who changed it", %{actor: actor} do
      {:ok, _} = Admin.save_settings(%{"retention_days" => "90"}, actor_uuid: actor)

      assert_activity_logged("setting.changed",
        actor_uuid: actor,
        metadata_has: %{"key" => @retention_key, "source" => "settings"}
      )
    end

    test "a save drops cached reports, so the next read sees the new settings", %{actor: actor} do
      unless Process.whereis(PhoenixKitWebAnalytics.ReportCache),
        do: start_supervised!(PhoenixKitWebAnalytics.ReportCache)

      assert PhoenixKitWebAnalytics.ReportCache.fetch(:cached_report, fn -> :old end, 60_000) ==
               :old

      {:ok, _} = Admin.save_settings(%{"retention_days" => "90"}, actor_uuid: actor)

      assert PhoenixKitWebAnalytics.ReportCache.fetch(:cached_report, fn -> :new end, 60_000) ==
               :new
    end

    test "saving the same params twice changes nothing the second time", %{actor: actor} do
      params = %{"retention_days" => "120", "exclude_paths" => "/x"}

      assert {:ok, [_, _]} = Admin.save_settings(params, actor_uuid: actor)
      assert {:ok, []} = Admin.save_settings(params, actor_uuid: actor)

      # Exactly one row: the no-op save logged nothing.
      assert_activity_logged("settings.updated", actor_uuid: actor)
    end

    test "only the keys whose value changed are reported", %{actor: actor} do
      {:ok, _} = Admin.save_settings(%{"retention_days" => "120"}, actor_uuid: actor)

      assert {:ok, [@timeout_key]} =
               Admin.save_settings(
                 %{"retention_days" => "120", "session_timeout" => "10"},
                 actor_uuid: actor
               )
    end

    test "logs settings.updated with the actor and the changed keys", %{actor: actor} do
      assert {:ok, [@retention_key]} =
               Admin.save_settings(%{"retention_days" => "30"}, actor_uuid: actor)

      row =
        assert_activity_logged("settings.updated",
          actor_uuid: actor,
          metadata_has: %{"changed" => [@retention_key]}
        )

      assert row.module == "web_analytics"
      assert row.resource_type == "web_analytics_settings"
    end

    # A list whose unset key is empty; the defaulted lists (exclusions,
    # ignored events, kept values) save an emptied field as "-" instead.
    test "a blank text field over an unset key is not a change", %{actor: actor} do
      assert {:ok, []} = Admin.save_settings(%{"track_api_paths" => "   "}, actor_uuid: actor)
      assert read("web_analytics_track_api_paths") == nil
      refute_activity_logged("settings.updated")
    end

    for {field, value} <- [
          {"retention_days", "-5"},
          {"retention_days", "3651"},
          {"retention_days", "12abc"},
          {"retention_days", "1.5"},
          {"retention_days", ""},
          {"session_timeout", "0"},
          {"session_timeout", "1441"},
          {"alert_max_per_hour", "10001"}
        ] do
      test "#{field}=#{inspect(value)} is rejected and nothing is written", %{actor: actor} do
        field = unquote(field)

        assert {:error, [error]} =
                 Admin.save_settings(
                   %{field => unquote(value), "exclude_paths" => "/changed"},
                   actor_uuid: actor
                 )

        assert error == String.to_existing_atom(field)
        # The valid field alongside it is not saved either.
        assert read(@exclude_key) == nil
        refute_activity_logged("settings.updated")
      end
    end

    test "every invalid field is named", %{actor: actor} do
      assert {:error, errors} =
               Admin.save_settings(
                 %{"retention_days" => "-5", "session_timeout" => "0"},
                 actor_uuid: actor
               )

      assert Enum.sort(errors) == [:retention_days, :session_timeout]
      assert read(@retention_key) == nil
      assert read(@timeout_key) == nil
    end

    test "boundary integers are accepted" do
      assert {:ok, _} =
               Admin.save_settings(%{"retention_days" => "0", "session_timeout" => "1440"})

      assert read(@retention_key) == "0"
      assert read(@timeout_key) == "1440"
    end

    test "non-string values are rejected" do
      assert {:error, [:retention_days]} = Admin.save_settings(%{"retention_days" => 30})
      assert {:error, [:exclude_paths]} = Admin.save_settings(%{"exclude_paths" => ["/a"]})
      assert {:error, [:alert_channels]} = Admin.save_settings(%{"alert_channels" => "organic"})
    end

    test "with _form, an absent boolean is saved as false" do
      {:ok, _} = Admin.save_settings(%{"respect_dnt" => "true", "track_bots" => "on"})
      assert read(@dnt_key) == "true"
      assert read(@bots_key) == "true"

      assert {:ok, changed} = Admin.save_settings(%{"_form" => "settings", "track_bots" => "on"})

      assert @dnt_key in changed
      refute @bots_key in changed
      assert read(@dnt_key) == "false"
      assert read(@bots_key) == "true"
    end

    test "without _form, an absent boolean is left alone" do
      {:ok, _} = Admin.save_settings(%{"respect_dnt" => "true"})

      assert {:ok, [@exclude_key]} = Admin.save_settings(%{"exclude_paths" => "/x"})
      assert read(@dnt_key) == "true"
    end

    test "boolean values other than true/on are false" do
      {:ok, _} = Admin.save_settings(%{"respect_dnt" => "yes"})
      assert read(@dnt_key) == "false"
    end
  end

  describe "save_settings/2 blocked networks covering the admin" do
    @blocked_key "web_analytics_blocked_networks_secret"

    test "a list that covers the saving admin's address is refused", %{actor: actor} do
      params = %{"blocked_networks" => "203.0.113.0/24"}

      assert {:error, [:blocked_networks_self]} =
               Admin.save_settings(params, actor_uuid: actor, actor_ip: {203, 0, 113, 9})

      assert read(@blocked_key) == nil
    end

    test "a list that misses it, or an unknown address, saves", %{actor: actor} do
      params = %{"blocked_networks" => "203.0.113.0/24"}

      assert {:ok, [@blocked_key]} =
               Admin.save_settings(params, actor_uuid: actor, actor_ip: {198, 51, 100, 7})

      assert read(@blocked_key) == "203.0.113.0/24"

      assert {:ok, _} =
               Admin.save_settings(%{"blocked_networks" => "198.51.100.0/24"},
                 actor_uuid: actor,
                 actor_ip: nil
               )
    end

    test "a stored list that covers the admin doesn't stop other settings from saving",
         %{actor: actor} do
      covering = %{"blocked_networks" => "203.0.113.0/24"}
      ip = {203, 0, 113, 9}
      {:ok, _} = Admin.save_settings(covering, actor_uuid: actor)
      clear_settings_cache()

      # The form always submits the list, changed or not.
      params = Map.put(covering, "session_timeout", "45")

      assert {:ok, [@timeout_key]} =
               Admin.save_settings(params, actor_uuid: actor, actor_ip: ip)

      assert {:error, [:blocked_networks_self]} =
               Admin.save_settings(%{"blocked_networks" => "203.0.113.0/25"},
                 actor_uuid: actor,
                 actor_ip: ip
               )
    end

    test "switching rate limits on over a list that covers the admin is refused",
         %{actor: actor} do
      ip = {203, 0, 113, 9}

      {:ok, _} =
        Admin.save_settings(
          %{"blocked_networks" => "203.0.113.0/24", "rate_limit" => "off"},
          actor_uuid: actor
        )

      clear_settings_cache()

      assert {:error, [:blocked_networks_self]} =
               Admin.save_settings(
                 %{"blocked_networks" => "203.0.113.0/24", "rate_limit" => "log_only"},
                 actor_uuid: actor,
                 actor_ip: ip
               )
    end
  end

  describe "save_settings/2 from a stale form (:loaded)" do
    test "a field another admin changed since load is not put back", %{actor: actor} do
      {:ok, _} = Admin.save_settings(%{"retention_days" => "90"}, actor_uuid: actor)
      clear_settings_cache()
      loaded = Admin.settings_snapshot()

      # Another admin shortens retention after this form was rendered.
      {:ok, _} = Admin.save_settings(%{"retention_days" => "30"}, actor_uuid: actor)
      clear_settings_cache()

      # The stale form submits its rendered retention (90) and a real edit.
      params = %{"retention_days" => "90", "session_timeout" => "45"}
      assert {:ok, changed} = Admin.save_settings(params, actor_uuid: actor, loaded: loaded)

      assert changed == [@timeout_key]
      assert read(@retention_key) == "30"
      assert read(@timeout_key) == "45"
    end

    test "a field this form changed is still written over a newer value", %{actor: actor} do
      {:ok, _} = Admin.save_settings(%{"retention_days" => "90"}, actor_uuid: actor)
      clear_settings_cache()
      loaded = Admin.settings_snapshot()
      {:ok, _} = Admin.save_settings(%{"retention_days" => "30"}, actor_uuid: actor)
      clear_settings_cache()

      assert {:ok, [@retention_key]} =
               Admin.save_settings(%{"retention_days" => "120"},
                 actor_uuid: actor,
                 loaded: loaded
               )

      assert read(@retention_key) == "120"
    end

    test "a field unset at load and set since keeps the newer value", %{actor: actor} do
      clear_settings_cache()
      loaded = Admin.settings_snapshot()
      {:ok, _} = Admin.save_settings(%{"retention_days" => "30"}, actor_uuid: actor)
      clear_settings_cache()

      assert {:ok, []} =
               Admin.save_settings(%{"retention_days" => "365"},
                 actor_uuid: actor,
                 loaded: loaded
               )

      assert read(@retention_key) == "30"
    end
  end

  describe "save_settings/2 recording and bot settings" do
    test "are saved, and out-of-range numbers refused by name" do
      assert {:ok, changed} =
               Admin.save_settings(%{
                 "_form" => "settings",
                 "recording" => "true",
                 "detect_bots" => "true",
                 "recording_sample" => "25",
                 "recording_retention_days" => "14"
               })

      assert "web_analytics_recording" in changed
      assert read("web_analytics_recording") == "true"
      assert read("web_analytics_recording_sample") == "25"
      assert read("web_analytics_recording_retention_days") == "14"

      assert {:error, fields} =
               Admin.save_settings(%{
                 "recording_sample" => "0",
                 "recording_retention_days" => "-1"
               })

      assert Enum.sort(fields) == [:recording_retention_days, :recording_sample]
    end

    test "0 days keeps recordings forever, so it is accepted" do
      assert {:ok, _} = Admin.save_settings(%{"recording_retention_days" => "0"})
      assert read("web_analytics_recording_retention_days") == "0"
    end
  end

  describe "save_settings/2 automatic deletion" do
    test "a form save without the box leaves it off" do
      assert {:ok, _} =
               Admin.save_settings(%{
                 "_form" => "settings",
                 "retention_days" => "365",
                 "recording_retention_days" => "30"
               })

      assert read("web_analytics_auto_prune") == "false"
      refute PhoenixKitWebAnalytics.Config.auto_prune?()
    end

    test "is written after the ages it will use" do
      assert {:ok, changed} =
               Admin.save_settings(%{
                 "_form" => "settings",
                 "auto_prune" => "true",
                 "retention_days" => "90",
                 "recording_retention_days" => "14"
               })

      assert List.last(changed) == "web_analytics_auto_prune"
      assert "web_analytics_retention_days" in changed
      assert "web_analytics_recording_retention_days" in changed
      assert read("web_analytics_auto_prune") == "true"
    end
  end

  describe "save_settings/2 own-traffic settings" do
    alias PhoenixKitWebAnalytics.Config

    test "by default every flag is left out, staff are Owner and Admin, networks kept 24 h" do
      enable_tracking()
      config = Config.collection_config()

      assert config.excluded_flags == 39
      assert config.internal_roles == ["Owner", "Admin"]
      assert config.admin_network_hours == 24
    end

    test "are saved, and read back as the mask, the roles and the hours" do
      enable_tracking()

      assert {:ok, changed} =
               Admin.save_settings(%{
                 "_form" => "settings",
                 "exclude_internal_network" => "true",
                 "exclude_admin" => "false",
                 "exclude_admin_network" => "true",
                 "internal_roles" => "Owner, Content Editor",
                 "admin_network_hours" => "0"
               })

      assert "web_analytics_exclude_admin" in changed
      assert read("web_analytics_exclude_admin") == "false"
      assert read("web_analytics_internal_roles") == "Owner, Content Editor"

      clear_settings_cache()
      config = Config.collection_config()
      # The form sends every switch it shows: one it leaves out is unticked
      # (here the hosting networks', as an older form would).
      assert config.excluded_flags == 5
      assert config.internal_roles == ["Owner", "Content Editor"]
      assert config.admin_network_hours == 0
    end

    test "an emptied staff-roles field means no one, not the default" do
      enable_tracking()

      # Never set: the empty field still saves "no one".
      assert {:ok, changed} = Admin.save_settings(%{"internal_roles" => ""})
      assert "web_analytics_internal_roles" in changed
      assert read("web_analytics_internal_roles") == "-"
      clear_settings_cache()
      assert Config.collection_config().internal_roles == []

      assert PhoenixKitWebAnalytics.InternalTraffic.flags(
               %{roles: ["Owner"]},
               Config.collection_config()
             ) == 0

      # Set, then emptied.
      {:ok, _} = Admin.save_settings(%{"internal_roles" => "Owner"})
      {:ok, _} = Admin.save_settings(%{"internal_roles" => "  "})
      assert read("web_analytics_internal_roles") == "-"
      # Saving the empty field again is no change.
      assert {:ok, []} = Admin.save_settings(%{"internal_roles" => ""})
    end

    # Found in review: emptying these saved nothing (or NULL), and the
    # defaults came back.
    test "an emptied list with a default means none, not the default" do
      enable_tracking()

      assert {:ok, changed} =
               Admin.save_settings(%{
                 "exclude_paths" => "",
                 "ignore_events" => "",
                 "event_params" => " "
               })

      assert Enum.sort(changed) ==
               ~w(web_analytics_event_params web_analytics_exclude_paths web_analytics_ignore_events)

      clear_settings_cache()
      config = Config.collection_config()
      assert config.exclusions == []
      assert config.ignore_events == []
      assert config.event_params == []
      assert Config.exclude_paths_raw() == ""
      refute Config.excluded?("/admin/users", config.exclusions)
    end

    test "out-of-range hours are refused by name" do
      assert {:error, [:admin_network_hours]} =
               Admin.save_settings(%{"admin_network_hours" => "721"})

      assert {:error, [:admin_network_hours]} =
               Admin.save_settings(%{"admin_network_hours" => "-1"})
    end

    test "internal networks come from Settings and the app config together" do
      Application.put_env(:phoenix_kit_web_analytics, :internal_networks, ["203.0.113.0/24", 42])
      on_exit(fn -> Application.delete_env(:phoenix_kit_web_analytics, :internal_networks) end)
      enable_tracking()

      assert {:ok, ["web_analytics_internal_networks_secret"]} =
               Admin.save_settings(%{"internal_networks" => "198.51.100.7, 2001:db8::/48"})

      clear_settings_cache()
      assert Config.internal_networks_raw() == "198.51.100.7\n2001:db8::/48"

      assert Config.internal_networks() == [
               "198.51.100.7",
               "2001:db8::/48",
               "203.0.113.0/24"
             ]

      assert PhoenixKitWebAnalytics.InternalTraffic.internal_network?({198, 51, 100, 7})
    end

    test "a line that isn't a network refuses the field, and saves nothing" do
      assert {:error, [:internal_networks]} =
               Admin.save_settings(%{"internal_networks" => "203.0.113.0/24\nnot-an-address"})

      assert read("web_analytics_internal_networks_secret") == nil
    end

    test "a network too wide to be the site's own is refused by name, and saves nothing" do
      for wide <- ["0.0.0.0/0", "::/0", "203.0.113.0/2", "10.0.0.0/7", "2001:db8::/15"] do
        assert {:error, [:internal_networks_wide]} =
                 Admin.save_settings(%{"internal_networks" => "198.51.100.7\n" <> wide}),
               wide
      end

      assert read("web_analytics_internal_networks_secret") == nil

      # A line that isn't a network at all is named first.
      assert {:error, [:internal_networks]} =
               Admin.save_settings(%{"internal_networks" => "0.0.0.0/0\nnot-an-address"})
    end

    test "the narrowest prefixes allowed, and every narrower one, are saved" do
      networks = ~w(10.0.0.0/8 203.0.113.0/24 198.51.100.7/32 2001:db8::/16 2001:db8::/48)
      value = Enum.join(networks ++ ["2001:db8::1/128", "192.0.2.1"], "\n")

      assert {:ok, ["web_analytics_internal_networks_secret"]} =
               Admin.save_settings(%{"internal_networks" => value})

      assert read("web_analytics_internal_networks_secret") == value
    end

    test "a list is refused as its own field when it is over the stored length" do
      # 91 networks of 10 characters and 90 line breaks: exactly 1000.
      fits = List.duplicate("10.0.0.0/8", 91) |> Enum.join("\n")
      assert String.length(fits) == 1000
      assert {:ok, [_]} = Admin.save_settings(%{"internal_networks" => fits})

      assert {:error, [:internal_networks_long]} =
               Admin.save_settings(%{"internal_networks" => fits <> "\n10.0.0.0/8"})

      assert read("web_analytics_internal_networks_secret") == fits
    end

    test "emptying the field clears the networks" do
      enable_tracking()
      {:ok, _} = Admin.save_settings(%{"internal_networks" => "198.51.100.7"})
      clear_settings_cache()
      assert Config.internal_networks_raw() == "198.51.100.7"

      assert {:ok, ["web_analytics_internal_networks_secret"]} =
               Admin.save_settings(%{"internal_networks" => "  "})

      clear_settings_cache()
      assert Config.internal_networks_raw() == ""
      assert Config.collection_config().internal_networks == []
      refute PhoenixKitWebAnalytics.InternalTraffic.internal_network?({198, 51, 100, 7})
    end

    test "no activity row, core's own setting history included, holds the networks" do
      assert {:ok, ["web_analytics_internal_networks_secret"]} =
               Admin.save_settings(%{"internal_networks" => "198.51.100.7\n2001:db8::/48"})

      assert {:ok, ["web_analytics_internal_networks_secret"]} =
               Admin.save_settings(%{"internal_networks" => "203.0.113.0/24"})

      # Core writes a `setting.changed` row per setting write, and withholds
      # the value only for a key whose name marks it as a secret.
      assert Enum.any?(list_activities(), &(&1.action == "setting.changed"))
      logged = inspect(list_activities(), limit: :infinity, printable_limit: :infinity)
      refute logged =~ "198.51.100"
      refute logged =~ "2001:db8"
      refute logged =~ "203.0.113"
    end

    test "a write core refuses is logged by its field, never with the addresses" do
      # A key that already holds a JSON value refuses a plain one: a real
      # failed write, whose changeset carries what was being saved.
      {:ok, _} =
        PhoenixKit.Settings.update_json_setting_with_module(
          "web_analytics_internal_networks_secret",
          %{"kept" => true},
          "web_analytics"
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :not_saved} =
                   Admin.save_settings(%{"internal_networks" => "198.51.100.7\n2001:db8::/48"})
        end)

      assert log =~ "could not save web_analytics_internal_networks_secret: invalid (value_json)"
      refute log =~ "198.51.100.7"
      refute log =~ "2001:db8"
    end

    test "a failed write is described without the value it tried to save" do
      changeset =
        {%{}, %{value: :string}}
        |> Ecto.Changeset.cast(%{value: "198.51.100.7"}, [:value])
        |> Ecto.Changeset.add_error(:value, "is invalid")

      summary = Admin.failure_summary({:error, changeset})
      assert summary == "invalid (value)"
      refute summary =~ "198.51.100.7"

      assert Admin.failure_summary({:error, :timeout}) == "timeout"
      assert Admin.failure_summary({:error, "198.51.100.7"}) == "unexpected result"
      assert Admin.failure_summary(nil) == "unexpected result"
    end

    test "the addresses stay out of the activity log" do
      enable_tracking()
      {:ok, _} = Admin.save_settings(%{"internal_networks" => "198.51.100.7"})

      refute inspect(list_activities(), limit: :infinity, printable_limit: :infinity) =~
               "198.51.100.7"
    end
  end

  describe "save_settings/2 alert channels" do
    test "a list is saved as a comma list of the known channels" do
      assert {:ok, [@channels_key]} =
               Admin.save_settings(%{"alert_channels" => ["organic", "bogus", "social"]})

      assert read(@channels_key) == "organic, social"
      clear_settings_cache()
      assert Alerts.config().channels == ["organic", "social"]
    end

    test "an empty selection on the form saves \"-\", meaning no channel" do
      assert {:ok, changed} = Admin.save_settings(%{"_form" => "alerts"})

      assert @channels_key in changed
      assert read(@channels_key) == "-"
      clear_settings_cache()
      assert Alerts.config().channels == []
    end

    test "a selection of only unknown channels is no channel" do
      assert {:ok, _} = Admin.save_settings(%{"alert_channels" => ["bogus", "none!"]})

      assert read(@channels_key) == "-"
      clear_settings_cache()
      assert Alerts.config().channels == []
    end

    test "without _form, absent channels are left alone (every channel)" do
      assert {:ok, []} = Admin.save_settings(%{})
      assert read(@channels_key) == nil
      clear_settings_cache()
      assert Alerts.config().channels == Alerts.channels()
    end
  end

  describe "set_tracking/2" do
    test "true enables tracking and logs tracking.enabled with the actor", %{actor: actor} do
      refute PhoenixKitWebAnalytics.enabled?()

      assert :ok = Admin.set_tracking(true, actor_uuid: actor)

      clear_settings_cache()
      assert PhoenixKitWebAnalytics.enabled?()
      assert_activity_logged("tracking.enabled", actor_uuid: actor)
      refute_activity_logged("tracking.disabled")
    end

    test "false disables tracking and logs tracking.disabled with the actor", %{actor: actor} do
      enable_tracking()
      assert PhoenixKitWebAnalytics.enabled?()

      assert :ok = Admin.set_tracking(false, actor_uuid: actor)

      clear_settings_cache()
      refute PhoenixKitWebAnalytics.enabled?()
      assert_activity_logged("tracking.disabled", actor_uuid: actor)
      refute_activity_logged("tracking.enabled")
    end

    test "enabling also provisions a visitor salt" do
      assert read(@salt_key) == nil
      :ok = Admin.set_tracking(true)
      assert is_binary(read(@salt_key))
    end
  end

  describe "run_retention/1" do
    test "returns the counts and logs them", %{actor: actor} do
      enable_tracking(%{@retention_key => "10"})
      insert_event(%{inserted_at: days_ago(20)})
      insert_event(%{inserted_at: days_ago(20)})
      insert_event(%{inserted_at: days_ago(2)})

      assert %{rolled_up: 2, pruned: 2} = Admin.run_retention(actor_uuid: actor)
      assert Repo.aggregate(DailyStat, :count) == 2

      assert_activity_logged("retention.run",
        actor_uuid: actor,
        metadata_has: %{"rolled_up" => 2, "pruned" => 2}
      )
    end

    test "logs a no-op run too, with zero counts", %{actor: actor} do
      assert %{rolled_up: 0, pruned: 0} = Admin.run_retention(actor_uuid: actor)

      assert_activity_logged("retention.run",
        actor_uuid: actor,
        metadata_has: %{"rolled_up" => 0, "pruned" => 0}
      )
    end
  end

  describe "forget_profiles/2" do
    defp insert_profile(attrs) do
      now = DateTime.utc_now()

      Repo.insert!(
        struct!(
          VisitorProfile,
          Map.merge(
            %{visitor_id: Ecto.UUID.generate(), last_seen_at: now, inserted_at: now},
            attrs
          )
        )
      )
    end

    test "blanks the kind, returns the rows changed and logs the kind and count, never a value",
         %{actor: actor} do
      insert_profile(%{ip: "203.0.113.5", user_agent: "curl/8.4.0"})
      insert_profile(%{ip: "198.51.100.9"})

      assert 2 = Admin.forget_profiles(:ip, actor_uuid: actor)

      # The first row still holds its User-Agent; the second is left with nothing.
      assert [%VisitorProfile{ip: nil, user_agent: "curl/8.4.0"}] = Repo.all(VisitorProfile)

      row =
        assert_activity_logged("profiles.forgotten",
          actor_uuid: actor,
          metadata_has: %{"kind" => "ip", "count" => 2}
        )

      refute inspect(row) =~ "203.0.113.5"
    end

    test ":all deletes every profile and logs the count", %{actor: actor} do
      insert_profile(%{ip: "203.0.113.5"})
      insert_profile(%{user_agent: "curl/8.4.0"})

      assert 2 = Admin.forget_profiles(:all, actor_uuid: actor)
      assert Profiles.count() == 0

      assert_activity_logged("profiles.forgotten",
        actor_uuid: actor,
        metadata_has: %{"kind" => "all", "count" => 2}
      )
    end

    test "logs a no-op run too, with a zero count", %{actor: actor} do
      assert 0 = Admin.forget_profiles(:headers, actor_uuid: actor)

      assert_activity_logged("profiles.forgotten",
        actor_uuid: actor,
        metadata_has: %{"kind" => "headers", "count" => 0}
      )
    end
  end

  describe "rotate_salt/1" do
    test "replaces the stored salt and never logs it", %{actor: actor} do
      old = PhoenixKitWebAnalytics.Config.generate_salt()
      assert is_binary(old)

      assert :ok = Admin.rotate_salt(actor_uuid: actor)

      new = read(@salt_key)
      assert is_binary(new)
      assert byte_size(new) >= 16
      refute new == old

      row = assert_activity_logged("salt.rotated", actor_uuid: actor)
      logged = inspect(row)
      refute logged =~ new
      refute logged =~ old
      refute Map.has_key?(row.metadata || %{}, "db_pending")
    end

    test "no activity row, core's own setting history included, holds a salt", %{actor: actor} do
      old = PhoenixKitWebAnalytics.Config.generate_salt()
      assert :ok = Admin.rotate_salt(actor_uuid: actor)
      new = read(@salt_key)

      # Core writes a `setting.changed` row per setting write, and withholds
      # the value only for a key whose name marks it as a secret.
      assert Enum.any?(list_activities(), &(&1.action == "setting.changed"))
      logged = inspect(list_activities(), limit: :infinity, printable_limit: :infinity)
      refute logged =~ old
      refute logged =~ new
    end
  end
end
