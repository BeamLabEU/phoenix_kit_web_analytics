defmodule PhoenixKitWebAnalytics.ConsoleItems do
  @moduledoc """
  What Web Analytics can share with a PhoenixKit Console (`console_items/0`): visitors right
  now, today's page views, 30 days of visitors and page views, a 7-day summary, and the top
  pages and referrers of the last 7 days.

  All of it is **business** data (a member of the console's organisation doesn't see it) and
  none of it names a person: totals, paths and referring sites only. Nothing is sent until the
  site admin switches an item on in Settings → Console, and a core without the console agent
  never calls these functions.

  The numbers are the ones the admin's reports show, with the same exclusions (bots and the
  site's own traffic left out by the settings), read through `PhoenixKitWebAnalytics.Reports`
  and its report cache.
  """

  alias PhoenixKitWebAnalytics.Reports

  @top 10

  @doc "The items, for `PhoenixKitWebAnalytics.console_items/0`."
  @spec items() :: [map()]
  def items, do: report_item() ++ figures()

  # The browsable overview (`PhoenixKitWebAnalytics.ConsoleReport`), declared only to a core
  # that knows `:report` items: an older one would log it as invalid at every check-in.
  defp report_item do
    if report_kind?() do
      [
        %{
          key: "web_analytics.reports",
          kind: :report,
          title: "Reports",
          description:
            "The Web Analytics overview, browsable from the console for any period while someone looks at it: the same numbers as on this site",
          sensitivity: :business,
          query: {PhoenixKitWebAnalytics.ConsoleReport, :answer},
          renderer: PhoenixKitWebAnalytics.ConsoleReport.renderer()
        }
      ]
    else
      []
    end
  end

  defp report_kind? do
    items = PhoenixKit.ConsoleAgent.Items
    Code.ensure_loaded?(items) and function_exported?(items, :answer, 3)
  end

  defp figures do
    [
      %{
        key: "web_analytics.visitors_now",
        kind: :stat,
        title: "Visitors right now",
        description: "Distinct visitors in the last 5 minutes",
        every: :check_in,
        sensitivity: :business,
        unit: "visitors",
        measure: :gauge,
        collect: {__MODULE__, :visitors_now}
      },
      %{
        key: "web_analytics.pageviews_today",
        kind: :stat,
        title: "Page views today",
        description: "Since midnight UTC",
        every: :check_in,
        sensitivity: :business,
        unit: "views",
        measure: :gauge,
        collect: {__MODULE__, :pageviews_today}
      },
      %{
        key: "web_analytics.summary_7d",
        kind: :key_values,
        title: "Last 7 days",
        description: "Visitors, page views, sessions, bounce rate and visit length",
        every: :hourly,
        sensitivity: :business,
        collect: {__MODULE__, :summary_7d}
      },
      %{
        key: "web_analytics.visitors_30d",
        kind: :series,
        title: "Visitors per day",
        description: "The last 30 days",
        every: :hourly,
        sensitivity: :business,
        unit: "visitors",
        collect: {__MODULE__, :visitors_30d}
      },
      %{
        key: "web_analytics.pageviews_30d",
        kind: :series,
        title: "Page views per day",
        description: "The last 30 days",
        every: :hourly,
        sensitivity: :business,
        unit: "views",
        collect: {__MODULE__, :pageviews_30d}
      },
      %{
        key: "web_analytics.top_pages_7d",
        kind: :table,
        title: "Top pages",
        description: "The #{@top} most viewed pages of the last 7 days",
        every: :hourly,
        sensitivity: :business,
        collect: {__MODULE__, :top_pages_7d}
      },
      %{
        key: "web_analytics.top_referrers_7d",
        kind: :table,
        title: "Top referrers",
        description: "The #{@top} sites that sent the most visitors in the last 7 days",
        every: :hourly,
        sensitivity: :business,
        collect: {__MODULE__, :top_referrers_7d}
      }
    ]
  end

  @doc false
  def visitors_now, do: Reports.active_visitors(5)

  @doc false
  def pageviews_today, do: Reports.overview(Reports.filter(period: "today")).pageviews

  @doc false
  def summary_7d do
    o = Reports.overview(Reports.filter(period: "7d"))

    [
      {"Visitors", o.visitors},
      {"Page views", o.pageviews},
      {"Sessions", o.sessions},
      {"Bounce rate", percent(o.bounce_rate)},
      {"Average visit", duration(o.avg_session_seconds)}
    ]
  end

  @doc false
  def visitors_30d, do: daily(:visitors)

  @doc false
  def pageviews_30d, do: daily(:pageviews)

  @doc false
  def top_pages_7d,
    do: ranked(&Reports.top_paths/2, "Page")

  @doc false
  def top_referrers_7d,
    do: ranked(&Reports.top_referrers/2, "Referrer")

  defp daily(metric) do
    points =
      Reports.filter(period: "30d")
      |> Reports.daily_timeseries()
      |> Enum.map(&{&1.date, Map.fetch!(&1, metric)})

    %{points: points, window: "30d"}
  end

  # `top_referrers/2` leaves direct traffic out, so no row lacks a label.
  defp ranked(fun, label) do
    rows =
      Reports.filter(period: "7d")
      |> fun.(limit: @top)
      |> Enum.map(&[to_string(&1.label || "—"), &1.pageviews, &1.visitors])

    %{columns: [label, "Views", "Visitors"], rows: rows}
  end

  defp percent(nil), do: "—"
  defp percent(n) when is_number(n), do: "#{round(n)} %"

  defp duration(nil), do: "—"

  defp duration(seconds) when is_number(seconds) do
    s = round(seconds)
    if s >= 60, do: "#{div(s, 60)} min #{rem(s, 60)} s", else: "#{s} s"
  end
end
