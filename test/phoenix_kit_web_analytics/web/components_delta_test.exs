defmodule PhoenixKitWebAnalytics.Web.ComponentsDeltaTest do
  use ExUnit.Case, async: true

  alias PhoenixKitWebAnalytics.Web.Components

  describe "delta/2" do
    test "percentage change from the previous value" do
      assert Components.delta(150, 100) == 50.0
      assert Components.delta(25.0, 50.0) == -50.0
    end

    test "no comparison without a previous value" do
      assert Components.delta(10, nil) == nil
      assert Components.delta(nil, 10) == nil
    end

    test "no comparison when the previous count was zero" do
      assert Components.delta(10, 0) == nil
    end

    # bounce_rate is a float percentage: a previous period whose sessions all
    # went on to a second page reports 0.0, and the dashboard must still render.
    test "no comparison when the previous rate was 0.0" do
      assert Components.delta(42.5, 0.0) == nil
      assert Components.delta(0.0, 0.0) == nil
    end

    # A float zero can carry a sign; a `0.0` pattern would miss `-0.0`.
    test "no comparison when the previous rate was a signed float zero" do
      assert Components.delta(5.0, +0.0) == nil
      assert Components.delta(5.0, -0.0) == nil
      assert Components.delta(5, -0.0) == nil
    end

    test "no comparison when both sides are missing" do
      assert Components.delta(nil, nil) == nil
      assert Components.delta(nil, 0.0) == nil
    end
  end

  describe "delta_pp/2" do
    test "percentage-point change between two rates" do
      assert Components.delta_pp(44.0, 40.0) == 4.0
      assert Components.delta_pp(40.0, 44.0) == -4.0
      assert Components.delta_pp(25.0, 50.0) == -25.0
    end

    test "a previous rate of zero is a real baseline, not a missing one" do
      assert Components.delta_pp(42.5, 0.0) == 42.5
      assert Components.delta_pp(0.0, 0.0) == 0.0
    end

    test "no comparison without either value" do
      assert Components.delta_pp(nil, 40.0) == nil
      assert Components.delta_pp(44.0, nil) == nil
      assert Components.delta_pp(nil, nil) == nil
    end
  end

  # Found in review: the selector was shown only when the window had more
  # than one site, so a chosen site stayed on, invisible and un-clearable.
  describe "filter_bar/1's site selector" do
    import Phoenix.LiveViewTest, only: [render_component: 2]

    defp bar(assigns),
      do: render_component(&Components.filter_bar/1, Map.merge(%{period: "7d"}, assigns))

    test "is hidden with one site and none chosen" do
      refute bar(%{sites: ["a.example"]}) =~ ~s(name="site")
    end

    test "stays while a site is chosen, even when the window has only one" do
      html = bar(%{sites: ["a.example"], site: "blog.example"})

      assert html =~ ~s(name="site")
      assert html =~ "blog.example"
    end
  end
end
