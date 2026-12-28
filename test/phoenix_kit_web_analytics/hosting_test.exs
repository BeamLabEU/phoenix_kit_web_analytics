defmodule PhoenixKitWebAnalytics.HostingTest do
  @moduledoc """
  Hosting networks: the host's ASN list, function and resolver switch
  (`Hosting`), the `datacenter` traffic flag the collector sets from them, and
  the profile's `hosting`.
  """

  use PhoenixKitWebAnalytics.DataCase, async: false

  import Ecto.Query

  doctest PhoenixKitWebAnalytics.Hosting

  alias PhoenixKitWebAnalytics.Collector
  alias PhoenixKitWebAnalytics.Config
  alias PhoenixKitWebAnalytics.Hosting
  alias PhoenixKitWebAnalytics.Reports
  alias PhoenixKitWebAnalytics.Retention
  alias PhoenixKitWebAnalytics.Schemas.DailyBot
  alias PhoenixKitWebAnalytics.Schemas.DailyStat
  alias PhoenixKitWebAnalytics.Schemas.VisitorProfile
  alias PhoenixKitWebAnalytics.Test.Repo

  @chrome "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
  @keys [:hosting_asns, :hosting_asn?, :hosting_from_resolver, :geo_resolver]

  defmodule Resolver do
    @behaviour PhoenixKitWebAnalytics.Geo

    @impl true
    def resolve(ip) do
      send(self(), {:resolved, ip})

      case ip do
        # A DigitalOcean droplet, as an ASN-only database sees it.
        {164, _, _, _} ->
          %{country_code: "NL", region: nil, city: nil, asn: 14_061}

        # A resolver that knows hosting itself.
        {43, _, _, _} ->
          %{country_code: "SG", region: nil, city: nil, asn: 132_203, hosting: true}

        _ ->
          %{country_code: "EE", region: nil, city: nil, asn: 3249}
      end
    end
  end

  defmodule Networks do
    def hosting?(9009), do: true
    def hosting?(666), do: raise("lookup failed")
    def hosting?(_asn), do: false
  end

  setup do
    previous = Map.new(@keys, &{&1, Application.get_env(:phoenix_kit_web_analytics, &1)})
    Enum.each(@keys, &Application.delete_env(:phoenix_kit_web_analytics, &1))

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:phoenix_kit_web_analytics, key)
        {key, value} -> Application.put_env(:phoenix_kit_web_analytics, key, value)
      end)
    end)

    :ok
  end

  defp put(key, value), do: Application.put_env(:phoenix_kit_web_analytics, key, value)

  defp hit(attrs),
    do:
      Map.merge(
        %{path: "/", site: "example.com", ip: {164, 90, 1, 2}, user_agent: @chrome},
        attrs
      )

  describe "hosting?/1" do
    test "the host's list and function name hosting networks; nothing else does by default" do
      refute Hosting.configured?()
      refute Hosting.hosting?(%{asn: 14_061})
      refute Hosting.hosting?(%{asn: 132_203, hosting: true})

      put(:hosting_asns, [14_061, "AS60068"])
      put(:hosting_asn?, {Networks, :hosting?})

      assert Hosting.configured?()
      assert Hosting.hosting?(%{asn: 14_061})
      assert Hosting.hosting?(%{asn: "AS60068"})
      assert Hosting.hosting?(%{asn: 9009})
      refute Hosting.hosting?(%{asn: 3249})
      # A function that fails says "not a hosting network", never crashes the hit.
      refute Hosting.hosting?(%{asn: 666})
      refute Hosting.hosting?(%{asn: nil})
      refute Hosting.hosting?(nil)
    end

    test "the resolver's own word counts only when the host says so" do
      refute Hosting.hosting?(%{asn: 132_203, hosting: true})

      put(:hosting_from_resolver, true)

      assert Hosting.configured?()
      assert Hosting.hosting?(%{asn: 132_203, hosting: true})
      refute Hosting.hosting?(%{asn: 132_203, hosting: false})
    end
  end

  describe "the collector" do
    setup do
      put(:geo_resolver, Resolver)
      enable_tracking()
      :ok
    end

    test "flags a hit from a listed network, and asks the resolver once" do
      put(:hosting_asns, [14_061])

      assert {:ok, event} = Collector.track(hit(%{}))
      assert event.traffic_flags == 32
      assert event.country_code == "NL"

      assert_received {:resolved, _}
      refute_received {:resolved, _}

      assert {:ok, other} = Collector.track(hit(%{ip: {203, 0, 113, 9}}))
      assert other.traffic_flags == 0
    end

    test "flags nothing while the host names no hosting networks" do
      assert {:ok, event} = Collector.track(hit(%{}))
      assert event.traffic_flags == 0

      assert {:ok, event} = Collector.track(hit(%{ip: {43, 1, 2, 3}}))
      assert event.traffic_flags == 0
    end

    test "an edge-provided country still gets its network looked up when it is needed" do
      edge = %{location: %{country_code: "DE", region: nil, city: nil}}

      assert {:ok, event} = Collector.track(hit(edge))
      assert event.country_code == "DE"
      refute_received {:resolved, _}

      put(:hosting_asns, [14_061])
      assert {:ok, event} = Collector.track(hit(Map.put(edge, :ip, {164, 90, 9, 9})))
      assert event.country_code == "DE"
      assert event.traffic_flags == 32
      assert_received {:resolved, _}
    end

    test "fills the profile's hosting from the host's list" do
      put(:hosting_asns, [14_061])
      enable_tracking(%{"web_analytics_store_network" => "true"})

      assert {:ok, event} = Collector.track(hit(%{}))

      assert %VisitorProfile{asn: 14_061, hosting: true, bot_reasons: reasons} =
               Repo.get_by!(VisitorProfile, visitor_id: event.visitor_id)

      assert "hosting_network" in reasons
    end

    test "the statistics leave it out by default; the setting counts it in" do
      put(:hosting_asns, [14_061])

      assert Config.excluded_flags() == 39
      yesterday = DateTime.add(DateTime.utc_now(), -86_400, :second)

      assert {:ok, _} = Collector.track(hit(%{inserted_at: yesterday}))
      assert {:ok, _} = Collector.track(hit(%{ip: {203, 0, 113, 9}, inserted_at: yesterday}))

      assert :ok = Retention.rollup_day(DateTime.to_date(yesterday))
      assert Repo.one(from(s in DailyStat, select: sum(s.pageviews))) == 1

      enable_tracking(%{"web_analytics_exclude_datacenter" => "false"})
      assert Config.excluded_flags() == 7
    end

    test "a bot from a hosting network still counts as automated, rolled up or raw" do
      put(:hosting_asns, [14_061])
      enable_tracking(%{"web_analytics_track_bots" => "true"})
      googlebot = "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"
      yesterday = DateTime.add(DateTime.utc_now(), -86_400, :second)

      for at <- [yesterday, DateTime.utc_now()] do
        assert {:ok, %{traffic_flags: 32, is_bot: true}} =
                 Collector.track(hit(%{user_agent: googlebot, inserted_at: at}))
      end

      assert %{pageviews: 2} = Reports.automated(Reports.filter(period: "7d"))

      assert :ok = Retention.rollup_day(DateTime.to_date(yesterday))

      assert Repo.one(from(b in DailyBot, where: b.reason == "*", select: sum(b.pageviews))) == 1
    end
  end
end
