defmodule PhoenixKitWebAnalytics.ConsoleReportTest do
  @moduledoc """
  The Overview as a console report: answered on the site as plain JSON for the console's
  period, read back on the console into the Overview's shapes, and drawn there without
  links into the site's own pages.
  """
  use PhoenixKitWebAnalytics.DataCase, async: false

  import Phoenix.LiveViewTest

  alias PhoenixKitWebAnalytics.ConsoleReport

  defp over_the_wire(answer), do: answer |> Jason.encode!() |> Jason.decode!()

  test "today's traffic, answered as JSON and read back" do
    session = Ecto.UUID.generate()
    insert_event(%{visitor_id: "alice", session_id: session, path: "/"})
    insert_event(%{visitor_id: "alice", session_id: session, path: "/pricing"})
    insert_event(%{visitor_id: "bob", path: "/"})

    answer = over_the_wire(ConsoleReport.answer(%{"period" => "today"}))
    assert answer["v"] == 1
    assert answer["period"] == "today"
    assert answer["overview"]["pageviews"] == 3
    assert [%{"label" => "/", "pageviews" => 2} | _] = answer["top_paths"]

    assert [%{"kind" => "stats", "data" => %{"pairs" => pairs}} | rest] = answer["plain"]
    assert ["Page views", 3] in pairs
    assert %{"kind" => "table", "data" => %{"rows" => [["/", 2, 2] | _]}} = Enum.at(rest, 1)
    assert %{"data" => %{"rows" => [[_, _, _] | _]}} = Enum.at(rest, 4)

    assert {:ok, report} = ConsoleReport.decode(answer)
    assert report.period == "today"
    assert report.overview.pageviews == 3
    assert report.bucket in [:hour, :day]
    assert [%{label: "/", pageviews: 2} | _] = report.top_paths

    html = render_component(&ConsoleReport.report/1, report: report, loading: false)
    assert html =~ "web-analytics-console-report"
    assert html =~ "/pricing"
    refute html =~ ~s(href="/)
  end

  test "untrusted params are read safely" do
    for params <- [
          %{"period" => "'; drop table x"},
          %{"period" => "custom", "from" => "not a date", "to" => 5},
          %{"bots" => "1", "flagged" => true},
          "not a map"
        ] do
      answer = over_the_wire(ConsoleReport.answer(params))
      assert {:ok, _} = ConsoleReport.decode(answer)
    end
  end

  test "an answer of another version, or garbage inside one, doesn't break the console" do
    assert {:error, :version} = ConsoleReport.decode(%{"v" => 2})
    assert {:error, :version} = ConsoleReport.decode(%{})

    assert {:ok, report} =
             ConsoleReport.decode(%{
               "v" => 1,
               "series" => [["nope", 1], [1, 2], "x"],
               "top_paths" => [%{"label" => 5, "pageviews" => "many"}, "x"],
               "overview" => %{"pageviews" => "lots"}
             })

    assert report.series == []
    assert [%{label: "5", pageviews: 0}] = report.top_paths
    assert report.overview.pageviews == nil

    for bad <- [
          %{"v" => 1, "automated" => true},
          %{"v" => 1, "automated" => [1]},
          %{"v" => 1, "top_paths" => [%{"label" => %{"a" => 1}}, %{"label" => ["x"]}]},
          %{"v" => 1, "overview" => "x", "previous" => [], "series" => %{}}
        ] do
      assert {:ok, _} = ConsoleReport.decode(bad)
    end

    many = for d <- 1..2_000, do: ["2026-01-01", d]
    {:ok, report} = ConsoleReport.decode(%{"v" => 1, "series" => many})
    assert length(report.series) == 800
  end

  test "a short answer (no overview, no engagement) still draws" do
    assert {:ok, report} = ConsoleReport.decode(%{"v" => 1, "series" => []})
    assert report.overview.visitors == nil
    html = render_component(&ConsoleReport.report/1, report: report, loading: false)
    assert html =~ "web-analytics-console-report"
  end

  test "a custom period is capped: the last two years of what was asked, from 2000 on" do
    ok =
      ConsoleReport.answer(%{"period" => "custom", "from" => "2026-01-01", "to" => "2026-03-01"})

    backwards =
      ConsoleReport.answer(%{"period" => "custom", "from" => "2026-03-01", "to" => "2026-01-01"})

    assert ok["from"] == "2026-01-01"
    # A reversed pair is swapped, as the Overview's own URL does — not dropped to a week.
    assert {backwards["from"], backwards["to"]} == {"2026-01-01", "2026-03-01"}

    # A range longer than two years keeps the day it ends on and is clamped to
    # 731 days back from it, not dropped to a week.
    last = Date.add(Date.utc_today(), -10)

    wide =
      ConsoleReport.answer(%{
        "period" => "custom",
        "from" => last |> Date.add(-2_000) |> Date.to_iso8601(),
        "to" => Date.to_iso8601(last)
      })

    assert wide["to"] == Date.to_iso8601(last)
    assert wide["from"] == last |> Date.add(-731) |> Date.to_iso8601()

    # Inputs are clamped first (2000-01-01 to today), then capped the same way.
    widest =
      ConsoleReport.answer(%{"period" => "custom", "from" => "0001-01-01", "to" => "9999-12-31"})

    assert widest["to"] == Date.to_iso8601(Date.utc_today())

    assert Date.diff(
             Date.from_iso8601!(widest["to"]),
             Date.from_iso8601!(widest["from"])
           ) == 731
  end

  test "the answer says whether the site read raw events, and the switches read as the URL reads them" do
    assert ConsoleReport.answer(%{"period" => "7d"})["raw"] == false
    assert ConsoleReport.answer(%{"period" => "7d", "bots" => "1"})["raw"] == true
    assert ConsoleReport.answer(%{"period" => "7d", "flagged" => "on"})["raw"] == true
    assert ConsoleReport.answer(%{"period" => "7d", "bots" => "on"})["bots"] == true

    assert {:ok, %{raw: true}} = ConsoleReport.decode(%{"v" => 1, "raw" => true})
    # A short answer falls back to the console's own switches.
    assert {:ok, %{raw: true}} = ConsoleReport.decode(%{"v" => 1, "bots" => true})
    assert {:ok, %{raw: false}} = ConsoleReport.decode(%{"v" => 1})
  end

  test "the console draws it with this module's renderer" do
    assert PhoenixKitWebAnalytics.console_renderers() == %{
             "web_analytics.overview" => ConsoleReport
           }
  end
end
