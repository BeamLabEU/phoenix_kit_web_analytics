defmodule PhoenixKitWebAnalytics.Web.ConsentSettingsTest do
  @moduledoc "The settings page's “When it is collected” section, and what the module declares from it."

  use PhoenixKitWebAnalytics.LiveCase, async: false

  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.DataCollection
  alias PhoenixKitWebAnalytics.Profiles
  alias PhoenixKitWebAnalytics.Schemas.VisitorProfile
  alias PhoenixKitWebAnalytics.Test.Repo

  @settings "/admin/web-analytics/settings"

  describe "removing stored profiles" do
    test "the confirmed form removes one kind and records its audit entry", %{conn: conn} do
      Repo.insert!(%VisitorProfile{
        visitor_id: "visitor-to-forget",
        ip: "203.0.113.5",
        user_agent: "kept-agent",
        last_seen_at: DateTime.utc_now()
      })

      {:ok, view, html} = live(conn, @settings)
      assert html =~ "Remove the selected data from every profile?"

      view |> element("form[phx-submit='forget_profiles']") |> render_submit(%{"kind" => "ip"})
      assert render_async(view) =~ "Removed stored data from 1 profile(s)."
      assert %{ip: nil, user_agent: "kept-agent"} = Profiles.get("visitor-to-forget")
      assert_activity_logged("profiles.forgotten", metadata_has: %{"kind" => "ip", "count" => 1})
    end

    test "unknown kinds are ignored without deleting or creating atoms", %{conn: conn} do
      {:ok, view, _html} = live(conn, @settings)
      assert render_hook(view, "forget_profiles", %{"kind" => "unrecognised-kind"})
      refute_activity_logged("profiles.forgotten")
    end
  end

  defp selected(html, name) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(select[name="#{name}"] option[selected]))
    |> LazyHTML.attribute("value")
  end

  # Found in review: a list over core's 1000-character limit was refused
  # with only the field's name, so the browser now stops it at the limit.
  test "the list fields are held to the stored setting's length", %{conn: conn} do
    {:ok, _view, html} = live(conn, @settings)
    doc = LazyHTML.from_fragment(html)

    for name <- ~w(exclude_paths internal_roles ignore_events event_params track_api_paths
                   alert_paths alert_events) do
      assert doc |> LazyHTML.query(~s([name="#{name}"])) |> LazyHTML.attribute("maxlength") ==
               ["1000"],
             name
    end
  end

  describe "the section" do
    test "shows every kind of collection as always, the default", %{conn: conn} do
      {:ok, _view, html} = live(conn, @settings)

      for purpose <- ~w(measurement profile device recording) do
        assert selected(html, "consent_#{purpose}") == ["always"]
      end

      assert selected(html, "without_consent") == ["drop"]
      assert selected(html, "consent_category") == ["analytics"]
    end

    test "says that nothing asks visitors, and warns only when something waits for a yes",
         %{conn: conn} do
      {:ok, _view, html} = live(conn, @settings)

      assert html =~ "Nothing on this site asks visitors"
      refute html =~ "web-analytics-consent-unasked"

      enable_tracking(%{"web_analytics_consent_recording" => "consent"})
      {:ok, _view, html} = live(conn, @settings)

      assert html =~ "web-analytics-consent-unasked"
    end

    test "names the host's own consent tool when one is configured", %{conn: conn} do
      Application.put_env(:phoenix_kit_web_analytics, :consent_source, {String, :length})
      on_exit(fn -> Application.delete_env(:phoenix_kit_web_analytics, :consent_source) end)

      enable_tracking(%{"web_analytics_consent_recording" => "consent"})
      {:ok, _view, html} = live(conn, @settings)

      assert html =~ "String.length/2"
      refute html =~ "web-analytics-consent-unasked"
    end

    test "warns about fingerprinting without agreement, and stops once it waits for one",
         %{conn: conn} do
      enable_tracking(%{"web_analytics_store_signals" => "true"})
      {:ok, _view, html} = live(conn, @settings)
      assert html =~ "web-analytics-consent-device"

      enable_tracking(%{
        "web_analytics_store_signals" => "true",
        "web_analytics_consent_device" => "consent"
      })

      {:ok, _view, html} = live(conn, @settings)
      refute html =~ "web-analytics-consent-device"
    end
  end

  describe "the note live pages follow" do
    test "the section says where the plug has to run", %{conn: conn} do
      {:ok, _view, html} = live(conn, @settings)

      assert html =~ "web-analytics-consent-session"
      assert html =~ ":fetch_session"
    end
  end

  describe "a preset" do
    test "fills the four rules and saves nothing until the form is saved", %{conn: conn} do
      {:ok, view, _html} = live(conn, @settings)

      html = view |> element("button[phx-value-preset='count']") |> render_click()

      assert selected(html, "consent_measurement") == ["always"]
      assert selected(html, "consent_profile") == ["consent"]
      assert selected(html, "consent_device") == ["consent"]
      assert selected(html, "consent_recording") == ["consent"]
      assert html =~ "Not saved yet."

      clear_settings_cache()
      assert Config.collection_config().consent.profile == :always

      html = view |> element("form[phx-submit='save']") |> render_submit()
      assert html =~ "Settings saved."
      refute html =~ "Not saved yet."

      clear_settings_cache()

      assert Config.collection_config().consent ==
               %{measurement: :always, profile: :consent, device: :consent, recording: :consent}
    end

    test "each preset is the combination its name says", %{conn: conn} do
      {:ok, view, _html} = live(conn, @settings)

      for {preset, expected} <- [
            {"ask", "consent"},
            {"object", "unless_objected"},
            {"tell", "always"}
          ] do
        html = view |> element("button[phx-value-preset='#{preset}']") |> render_click()

        for purpose <- ~w(measurement profile device recording) do
          assert selected(html, "consent_#{purpose}") == [expected]
        end
      end
    end

    test "an unknown preset changes nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, @settings)
      html = render_hook(view, "consent_preset", %{"preset" => "everything"})

      refute html =~ "Not saved yet."
    end
  end

  describe "saving" do
    test "stores each rule, the category and what happens without an answer", %{conn: conn} do
      {:ok, view, _html} = live(conn, @settings)

      view
      |> element("form[phx-submit='save']")
      |> render_submit(%{
        "consent_measurement" => "unless_objected",
        "consent_device" => "consent",
        "consent_category" => "marketing",
        "without_consent" => "anonymous"
      })

      clear_settings_cache()
      config = Config.collection_config()

      assert config.consent.measurement == :unless_objected
      assert config.consent.device == :consent
      assert config.consent_category == "marketing"
      assert config.without_consent == :anonymous
    end

    test "a rule that is not one of the three saves nothing and logs nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, @settings)

      html =
        view
        |> element("form[phx-submit='save']")
        |> render_submit(%{
          "consent_measurement" => "sometimes",
          "consent_device" => "consent",
          "retention_days" => "30"
        })

      assert html =~ "Nothing was saved"
      assert html =~ "Counting visits"

      clear_settings_cache()
      config = Config.collection_config()

      # Not the valid fields sent beside it, either.
      assert config.consent ==
               %{measurement: :always, profile: :always, device: :always, recording: :always}

      assert Config.retention_days() == 365
      refute_activity_logged("settings.updated")
    end

    test "saving a rule is logged, naming the setting", %{conn: conn} do
      {:ok, view, _html} = live(conn, @settings)

      # The first save of a fresh install stores every field; the second
      # changes one.
      view |> element("form[phx-submit='save']") |> render_submit()

      view
      |> element("form[phx-submit='save']")
      |> render_submit(%{"consent_recording" => "consent"})

      row =
        assert_activity_logged("settings.updated",
          metadata_has: %{"changed" => ["web_analytics_consent_recording"]}
        )

      assert row.module == "web_analytics"
    end
  end

  describe "a stored value the module does not know" do
    test "reads as the default rather than an invented one" do
      enable_tracking(%{
        "web_analytics_consent_measurement" => "sometimes",
        "web_analytics_consent_profile" => "CONSENT",
        "web_analytics_consent_device" => "",
        "web_analytics_consent_recording" => "unless-objected",
        "web_analytics_consent_category" => "necessary",
        "web_analytics_without_consent" => "queue"
      })

      config = Config.collection_config()

      assert config.consent ==
               %{measurement: :always, profile: :always, device: :always, recording: :always}

      assert config.consent_category == "analytics"
      assert config.without_consent == :drop
    end
  end

  describe "what the module declares" do
    defp entry(key), do: Enum.find(DataCollection.entries(), &(&1.key == key))

    test "nothing is active while tracking is off" do
      assert Enum.all?(DataCollection.entries(), &(&1.active == false))
    end

    test "counting visits is active with tracking, and nothing is put on the device" do
      enable_tracking()

      # Automatic deletion is off by default, so nothing is deleted at an age.
      assert %{
               active: true,
               mode: :always,
               category: "analytics",
               retention: "Until we delete it"
             } =
               entry("web_analytics.measurement")

      assert Enum.all?(DataCollection.entries(), &(&1.storage == []))
      assert PhoenixKitWebAnalytics.data_collection() == DataCollection.entries()
    end

    # Found in review: the click identifier stored from an ad's link was named
    # nowhere in what visitors are told.
    test "the measurement entry names the ad click identifier" do
      enable_tracking()

      assert "The ad platform's click identifier, when you arrive from an ad" in entry(
               "web_analytics.measurement"
             ).data
    end

    test "details are declared only while a setting keeps one, and name only those" do
      enable_tracking()
      assert %{active: false, data: []} = entry("web_analytics.profile")

      enable_tracking(%{"web_analytics_store_ip" => "truncated"})

      assert %{active: true, data: ["The network part of your IP address"]} =
               entry("web_analytics.profile")
    end

    test "device measurements need the client script and their setting" do
      enable_tracking(%{"web_analytics_store_signals" => "true"})
      refute entry("web_analytics.device").active

      enable_tracking(%{
        "web_analytics_store_signals" => "true",
        "web_analytics_client_script" => "true"
      })

      assert entry("web_analytics.device").active
    end

    test "each entry carries its own rule and the category they are asked under" do
      enable_tracking(%{
        "web_analytics_consent_recording" => "consent",
        "web_analytics_consent_device" => "unless_objected",
        "web_analytics_consent_category" => "marketing",
        "web_analytics_recording" => "true",
        "web_analytics_recording_retention_days" => "14",
        "web_analytics_auto_prune" => "true"
      })

      assert %{mode: :consent, active: true, category: "marketing", retention: "14 days"} =
               entry("web_analytics.recording")

      assert entry("web_analytics.device").mode == :unless_objected
      assert entry("web_analytics.measurement").mode == :always
    end

    test "the answer kept for live pages is declared while a rule waits for one" do
      enable_tracking()
      assert Enum.all?(DataCollection.entries(), &(&1.storage == []))

      enable_tracking(%{"web_analytics_consent_recording" => "unless_objected"})

      assert [%{name: name, kind: "cookie (site session)", duration: "Session", purpose: purpose}] =
               entry("web_analytics.measurement").storage

      assert name == PhoenixKitWebAnalytics.Consent.session_key()
      assert purpose =~ "session cookie"

      # Declared once, on the entry every other one depends on.
      for key <- ~w(profile device recording) do
        assert entry("web_analytics.#{key}").storage == []
      end
    end

    # One row per setting: what switching it on (or off) adds to what a
    # visitor is told.
    test "each setting changes what is declared, and nothing else" do
      measurement = fn -> entry("web_analytics.measurement").data end
      profile = fn -> entry("web_analytics.profile").data end

      for {settings, read, said, text} <- [
            {%{"web_analytics_store_ip" => "full"}, profile, true, "Your IP address"},
            {%{"web_analytics_store_ip" => "full"}, profile, false,
             "The network part of your IP address"},
            {%{"web_analytics_store_user_agent" => "true"}, profile, true,
             "Your browser's full User-Agent"},
            {%{"web_analytics_store_headers" => "true"}, profile, true,
             "The technical headers your browser sent with its first request"},
            {%{"web_analytics_store_network" => "true"}, profile, true,
             "Who runs the network you connect from"},
            {%{}, measurement, true, "The buttons and links you use on our pages"},
            {%{"web_analytics_track_interactions" => "false"}, measurement, false,
             "The buttons and links you use on our pages"},
            {%{}, measurement, false,
             "Links you follow away from the site, and how far you scroll"},
            {%{"web_analytics_client_script" => "true"}, measurement, true,
             "Links you follow away from the site, and how far you scroll"},
            {%{"web_analytics_visitor_rotation" => "weekly"}, measurement, true,
             "A visitor number worked out from your IP address and browser, replaced every week"},
            {%{"web_analytics_visitor_rotation" => "daily"}, measurement, true,
             "A visitor number worked out from your IP address and browser, replaced every day"}
          ] do
        # Settings pile up down the table; no row reads what an earlier one set.
        enable_tracking(settings)

        assert text in read.() == said,
               "#{inspect(settings)}: #{inspect(text)} should #{if said, do: "be", else: "not be"} declared"
      end
    end

    test "one stored detail names only itself" do
      enable_tracking(%{"web_analytics_store_headers" => "true"})

      assert entry("web_analytics.profile").data ==
               ["The technical headers your browser sent with its first request"]
    end

    test "the ages are declared only while automatic deletion is on" do
      enable_tracking(%{
        "web_analytics_retention_days" => "365",
        "web_analytics_recording" => "true",
        "web_analytics_recording_retention_days" => "30"
      })

      assert entry("web_analytics.measurement").retention == "Until we delete it"
      assert entry("web_analytics.recording").retention == "Until we delete it"

      enable_tracking(%{"web_analytics_auto_prune" => "true"})

      assert entry("web_analytics.measurement").retention == "365 days"
      assert entry("web_analytics.profile").retention == "365 days"
      assert entry("web_analytics.recording").retention == "30 days"
    end

    test "with retention off, the data is kept until it is deleted" do
      enable_tracking(%{
        "web_analytics_retention_days" => "0",
        "web_analytics_auto_prune" => "true"
      })

      assert entry("web_analytics.measurement").retention == "Until we delete it"
      assert entry("web_analytics.profile").retention == "Until we delete it"
    end

    test "says how long a visitor number lasts" do
      enable_tracking(%{"web_analytics_visitor_rotation" => "monthly"})
      assert Enum.any?(entry("web_analytics.measurement").data, &(&1 =~ "replaced every month"))

      enable_tracking(%{"web_analytics_visitor_rotation" => "never"})

      assert Enum.any?(
               entry("web_analytics.measurement").data,
               &(&1 =~ "until one of them changes")
             )
    end
  end
end
