defmodule PhoenixKitWebAnalytics.ConsoleReport do
  @moduledoc """
  The Web Analytics overview as a PhoenixKit Console report: a linked console asks for it
  while someone looks at the site's Web Analytics tab, for the period they pick, and draws
  it with this module's own components.

    * **On the site** (`answer/1`): the console's question (`period`, `from`, `to`, `bots`,
      `flagged`) read like the Overview page's URL, answered with the same numbers the
      Overview shows, as plain JSON. Only after the site admin switched "Web Analytics reports" on in
      Settings → Console (`PhoenixKitWebAnalytics.ConsoleItems`); the console never reads
      the database, and nothing names a person.
    * **On the console** (`decode/1`, `report/1`): the answer back into the Overview's
      shapes, drawn by `PhoenixKitWebAnalytics.Web.OverviewReport` under the Overview's
      period picker. Its form sends `"filter"`, which the console turns into the next
      question. A console needs this module installed to draw the report (not enabled: it
      tracks nothing itself).

  The answer carries `"v"`; a console reads the versions it knows and says so otherwise.
  It also carries `"plain"`, a short labelled summary that a console without this module
  draws instead (`PhoenixKitConsole.Web.GenericReport`).
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitWebAnalytics.Gettext

  import PhoenixKitWebAnalytics.Web.Components,
    only: [filter_bar: 1, channel_label: 1, device_label: 1]

  import PhoenixKitWebAnalytics.Web.OverviewReport

  alias PhoenixKitWebAnalytics.{Config, Reports}
  alias PhoenixKitWebAnalytics.Web.Filters

  @version 1
  @top 8
  # More than a year of days, or a month of hours: what the Overview's chart ever shows.
  @max_points 800

  @doc "The renderer name the report item declares."
  def renderer, do: "web_analytics.overview"

  # ── on the site ───────────────────────────────────────────────────────────

  @doc """
  The Overview's numbers for the console's params (untrusted: only a known period, ISO
  dates and two switches are read).
  """
  @spec answer(map()) :: map()
  def answer(params) when is_map(params) do
    now = DateTime.utc_now()

    period = period(params["period"])
    {from, to} = if period == "custom", do: custom_range(params), else: {nil, nil}

    filter =
      Reports.filter(
        now: now,
        period: period,
        from: from,
        to: to,
        flagged: params["flagged"] in [true, "1", "true", "on"],
        bots: params["bots"] in [true, "1", "true", "on"]
      )

    {from, to} = Reports.filter_dates(filter)
    bucket = Reports.bucket_for(filter)

    filter
    |> full_answer(now, from, to, bucket)
    |> with_plain()
  end

  def answer(_params), do: answer(%{})

  defp full_answer(filter, now, from, to, bucket) do
    %{
      "v" => @version,
      "period" => filter.period,
      "from" => iso(from),
      "to" => iso(to),
      "today" => iso(DateTime.to_date(now)),
      "bucket" => Atom.to_string(bucket),
      "bots" => filter.bots,
      "flagged" => filter.flagged,
      # Whether the site read raw events for this answer (the console's switches,
      # or the site's own settings counting a kind of own traffic in), so the
      # console can show its raw-events note whenever the read was raw.
      "raw" => Filters.raw?(filter),
      "session_timeout" => Config.session_timeout_minutes(),
      "overview" => numbers(Reports.overview(filter)),
      "previous" => filter |> Reports.previous_overview() |> numbers(),
      "engagement" => numbers(Reports.engagement(filter)),
      "series" => series(filter, bucket),
      "top_paths" => rows(Reports.top_paths(filter, limit: @top)),
      "top_referrers" => rows(Reports.top_referrers(filter, limit: @top)),
      "channels" => rows(Reports.channels(filter, limit: 6)),
      "devices" => rows(Reports.devices(filter, limit: 4)),
      "interactions" => rows(Reports.top_interactions(filter, limit: @top)),
      "exit_pages" => rows(Reports.exit_pages(filter, limit: @top)),
      "automated" => automated(Reports.automated(filter))
    }
  end

  # A short, labelled summary for a console without this module, which draws only this
  # (`PhoenixKitConsole.Web.GenericReport`): the headline numbers, the trend, the top lists.
  defp with_plain(answer) do
    o = answer["overview"] || %{}

    plain = [
      %{
        "kind" => "stats",
        "title" => gettext("Overview") <> " · " <> period_text(answer),
        "data" => %{
          "pairs" => [
            [gettext("Visitors"), o["visitors"]],
            [gettext("Page views"), o["pageviews"]],
            [gettext("Visits"), o["sessions"]],
            [gettext("Bounce rate"), rounded(o["bounce_rate"]), "%"],
            [gettext("Avg. visit"), rounded(o["avg_session_seconds"]), "s"]
          ]
        }
      },
      %{
        "kind" => "series",
        "title" => gettext("Page views"),
        "data" => %{"points" => answer["series"]}
      },
      plain_table(gettext("Top pages"), gettext("Page"), answer["top_paths"], & &1),
      plain_table(gettext("Top referrers"), gettext("Referrer"), answer["top_referrers"], & &1),
      plain_table(gettext("Channels"), gettext("Channel"), answer["channels"], &channel_label/1),
      plain_table(gettext("Devices"), gettext("Device"), answer["devices"], &device_label/1)
    ]

    Map.put(answer, "plain", plain)
  end

  defp plain_table(title, label, rows, label_fun) do
    %{
      "kind" => "table",
      "title" => title,
      "data" => %{
        "columns" => [label, gettext("Visitors"), gettext("Page views")],
        "rows" =>
          for(
            r <- rows || [],
            do: [label_fun.(r["label"]), r["visitors"] || 0, r["pageviews"] || 0]
          )
      }
    }
  end

  defp period_text(%{"from" => from, "to" => to}) when from == to, do: from || ""
  defp period_text(%{"from" => from, "to" => to}), do: "#{from} – #{to}"

  defp rounded(n) when is_float(n), do: Float.round(n, 1)
  defp rounded(n), do: n

  defp period(p) when is_binary(p) do
    if Enum.any?(Reports.periods(), fn {value, _} -> value == p end), do: p
  end

  defp period(_), do: nil

  # A console asks; the site decides how much work that is. The dates are read as the
  # Overview's URL reads them (`Reports.custom_range/3`: kept between 2000-01-01 and today,
  # a reversed pair swapped, a missing one defaulted), and a range longer than two years is
  # clamped to its last two years, ending on the day asked for.
  @max_custom_days 731

  defp custom_range(params) do
    {first, last} = Reports.custom_range(params["from"], params["to"])

    if Date.diff(last, first) <= @max_custom_days do
      {first, last}
    else
      {Date.add(last, -@max_custom_days), last}
    end
  end

  defp iso(nil), do: nil
  defp iso(%Date{} = d), do: Date.to_iso8601(d)
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt) <> "Z"

  @number_keys ~w(visitors pageviews sessions bounce_rate avg_session_seconds avg_time_ms exits avg_scroll)a

  defp numbers(nil), do: nil

  defp numbers(%{} = map) do
    for key <- @number_keys, Map.has_key?(map, key), into: %{} do
      {Atom.to_string(key), number(Map.get(map, key))}
    end
  end

  defp number(%Decimal{} = d), do: Decimal.to_float(d)
  defp number(n) when is_number(n), do: n
  defp number(_), do: nil

  # Day buckets read through the rollups, as the Overview does.
  defp series(filter, :day) do
    filter
    |> Reports.daily_timeseries()
    |> Enum.map(&[iso(&1.date), number(&1.pageviews)])
  end

  defp series(filter, bucket) do
    filter
    |> Reports.timeseries(bucket)
    |> Enum.map(&[iso(&1.bucket), number(&1.pageviews)])
  end

  defp rows(rows) do
    Enum.map(rows, fn row ->
      %{
        "label" => to_string(row[:label] || ""),
        "pageviews" => number(row[:pageviews]),
        "visitors" => number(row[:visitors]),
        "name" => row[:name],
        "target" => row[:target]
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)
    end)
  end

  defp automated(%{} = a),
    do: %{"visits" => number(a[:visits]) || 0, "pageviews" => number(a[:pageviews]) || 0}

  # ── on the console ────────────────────────────────────────────────────────

  @doc """
  An answer back into the Overview's assigns, or `{:error, :version}` for one this module
  can't read.
  """
  @spec decode(map()) :: {:ok, map()} | {:error, :version}
  def decode(%{"v" => @version} = a) do
    bucket = bucket(a["bucket"])

    {:ok,
     %{
       period: a["period"] || Reports.default_period(),
       from: date(a["from"]),
       to: date(a["to"]),
       today: date(a["today"]) || Date.utc_today(),
       bucket: bucket,
       bots: a["bots"] == true,
       flagged: a["flagged"] == true,
       # The site says whether its read went to raw events; a short answer
       # falls back to the console's own switches.
       raw: a["raw"] == true or a["bots"] == true or a["flagged"] == true,
       session_timeout: int(a["session_timeout"]) || 30,
       overview: atomize(a["overview"]) || atomize(%{}),
       previous: atomize(a["previous"]),
       engagement: atomize(a["engagement"]) || atomize(%{}),
       series: decode_series(a["series"]),
       top_paths: decode_rows(a["top_paths"]),
       top_referrers: decode_rows(a["top_referrers"]),
       channels: decode_rows(a["channels"]),
       devices: decode_rows(a["devices"]),
       interactions: decode_rows(a["interactions"]),
       exit_pages: decode_rows(a["exit_pages"]),
       automated: decode_automated(a["automated"])
     }}
  end

  def decode(_answer), do: {:error, :version}

  defp decode_automated(%{} = a),
    do: %{visits: int(a["visits"]) || 0, pageviews: int(a["pageviews"]) || 0}

  defp decode_automated(_), do: %{visits: 0, pageviews: 0}

  defp bucket("hour"), do: :hour
  defp bucket("month"), do: :month
  defp bucket(_), do: :day

  defp date(value) when is_binary(value) do
    case Date.from_iso8601(String.slice(value, 0, 10)) do
      {:ok, d} -> d
      _ -> nil
    end
  end

  defp date(_), do: nil

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: round(n)
  defp int(_), do: nil

  # Every key, nil when missing: the report reads them all, and a short answer must not
  # crash the page.
  defp atomize(%{} = map) do
    Map.new(@number_keys, fn key ->
      value = map[Atom.to_string(key)]
      {key, if(is_number(value), do: value)}
    end)
  end

  defp atomize(_), do: nil

  defp decode_series(points) when is_list(points) do
    for [at, value] <- Enum.take(points, -@max_points),
        is_binary(at),
        dt = datetime(at),
        dt != nil do
      %{bucket: dt, pageviews: if(is_number(value), do: value, else: 0)}
    end
  end

  defp decode_series(_), do: []

  defp datetime(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} ->
        dt

      _ ->
        case date(value) do
          %Date{} = d -> DateTime.new!(d, ~T[00:00:00], "Etc/UTC")
          nil -> nil
        end
    end
  end

  defp decode_rows(rows) when is_list(rows) do
    for %{} = row <- Enum.take(rows, 50) do
      %{
        label: label(row["label"]),
        pageviews: if(is_number(row["pageviews"]), do: row["pageviews"], else: 0),
        visitors: if(is_number(row["visitors"]), do: row["visitors"], else: 0),
        name: if(is_binary(row["name"]), do: row["name"]),
        target: if(is_binary(row["target"]), do: row["target"])
      }
    end
  end

  defp decode_rows(_), do: []

  defp label(value) when is_binary(value), do: String.slice(value, 0, 300)
  defp label(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp label(_value), do: ""

  @doc """
  The report on a console: the Overview's period picker (its form sends `"filter"`) over
  the Overview's numbers. `report` is `decode/1`'s map.
  """
  attr :report, :map, required: true
  attr :loading, :boolean, default: false

  def report(assigns) do
    ~H"""
    <div class="space-y-6" id="web-analytics-console-report">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.filter_bar
          period={@report.period}
          from={@report.from}
          to={@report.to}
          today={@report.today}
          flagged={@report.flagged}
          bots={@report.bots}
          raw={@report.raw}
        />
        <span :if={@loading} class="loading loading-spinner loading-sm text-base-content/50"></span>
      </div>
      <div class={[@loading && "opacity-60 transition-opacity"]}>
        <.overview_report
          overview={@report.overview}
          previous={@report.previous}
          engagement={@report.engagement}
          series={@report.series}
          bucket={@report.bucket}
          top_paths={@report.top_paths}
          top_referrers={@report.top_referrers}
          channels={@report.channels}
          devices={@report.devices}
          interactions={@report.interactions}
          exit_pages={@report.exit_pages}
          automated={@report.automated}
          bots={@report.bots}
          session_timeout={@report.session_timeout}
        />
      </div>
    </div>
    """
  end
end
