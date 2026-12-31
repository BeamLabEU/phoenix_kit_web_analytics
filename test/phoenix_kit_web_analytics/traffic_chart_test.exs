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

  test "each day is a focusable list item named with its figure, for keyboard, touch and screen readers" do
    html = render_chart([0, 13])
    doc = LazyHTML.from_fragment(html)

    assert doc
           |> LazyHTML.query("[role=group][aria-label='Page views over time']")
           |> Enum.count() == 1

    assert doc |> LazyHTML.query("svg#web-analytics-trend") |> Enum.count() == 1
    assert doc |> LazyHTML.query("[role=img]") |> Enum.empty?()

    points = LazyHTML.query(doc, "[role=list] > [role=listitem]")
    assert Enum.count(points) == 2
    # Tab skips the empty day; the day with traffic is a stop.
    assert doc |> LazyHTML.query("[role=listitem][tabindex='0']") |> Enum.count() == 1

    assert LazyHTML.attribute(points, "aria-label") == [
             "2026-12-01: 0 page views",
             "2026-12-02: 13 page views"
           ]

    # The figure shows on keyboard focus as on hover (a tap is a hover on a touch screen).
    assert html =~ "group-focus-visible/bar:block"
  end

  test "the chart is named after the figure it draws" do
    html =
      render_component(&Components.traffic_chart/1,
        series: [%{bucket: ~U[2026-12-01 00:00:00Z], visitors: 4}],
        metric: :visitors,
        bucket: :day
      )

    assert html =~ ~s(aria-label="Visitors over time")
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
