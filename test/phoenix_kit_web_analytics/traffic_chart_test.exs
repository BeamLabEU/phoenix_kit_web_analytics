defmodule PhoenixKitWebAnalytics.TrafficChartTest do
  @moduledoc "The Overview's trend chart: a round vertical scale and a figure per day on hover."
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PhoenixKitWebAnalytics.Web.Components

  defp series(values) do
    values
    |> Enum.with_index()
    |> Enum.map(fn {v, i} ->
      %{bucket: DateTime.new!(Date.add(~D[2026-12-01], i), ~T[00:00:00]), pageviews: v}
    end)
  end

  defp render_chart(values),
    do: render_component(&Components.traffic_chart/1, series: series(values), bucket: :day)

  test "the scale rises in round steps to just above the tallest day" do
    html = render_chart([0, 13, 3, 0, 7])
    # 13 / 4 → steps of 5, up to 15.
    for tick <- ["0", "5", "10", "15"], do: assert(html =~ ~r/>\s*#{tick}\s*</)
    refute html =~ ~r/>\s*20\s*</
  end

  test "every day, empty ones too, has its figure to show on hover" do
    html = render_chart([0, 13, 1])
    assert html =~ "13 page views"
    assert html =~ ~r/1 page view\s*</
    assert html =~ "0 page views"
  end

  test "steps are whole numbers, and odd values don't break it" do
    # 9 / 4 = 2.25 → steps of 5 (not 2.5): 0, 5, 10.
    html = render_chart([9])
    assert html =~ ~r/>\s*5\s*</
    refute html =~ "2.5"
    html = render_chart([-3, 1.5, nil, 4])
    assert html =~ "web-analytics-trend"
  end

  test "a small or flat series still gets a scale" do
    assert render_chart([1, 1, 1]) =~ ~r/>\s*1\s*</
    assert render_chart([0, 0]) =~ "No traffic in this period yet."
  end
end
