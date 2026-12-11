defmodule PhoenixKitWebAnalytics.Web.DashboardLive do
  @moduledoc """
  Overview — the page you land on: headline numbers with period-over-period
  change, the traffic trend, and the breakdowns worth seeing first.

  Refreshes the "online" badge every 30 seconds. Nothing else polls: the rest
  of the page is a point-in-time report and re-running its aggregate queries on
  a timer would cost the database far more than it tells the operator.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitWebAnalytics.Gettext

  require Logger

  import PhoenixKitWebAnalytics.Web.Components
  import PhoenixKitWebAnalytics.Web.OverviewReport

  alias PhoenixKitWebAnalytics.Paths
  alias PhoenixKitWebAnalytics.Reports
  alias PhoenixKitWebAnalytics.Web.Filters

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> Filters.track_online()
     |> assign(:page_title, gettext("Web Analytics"))
     |> assign(:session_timeout, PhoenixKitWebAnalytics.Config.session_timeout_minutes())
     |> assign(:tracking_enabled?, PhoenixKitWebAnalytics.enabled?())
     |> assign(:live_hook, PhoenixKitWebAnalytics.LiveHook.coverage(socket.router))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, socket |> Filters.assign_filter(params) |> load()}
  end

  @impl true
  def handle_event("filter", params, socket) do
    {:noreply, push_patch(socket, to: Filters.patch_to(Paths.dashboard(), params))}
  end

  @impl true
  def handle_info(:refresh_online, socket) do
    {:noreply, Filters.refresh_online(socket)}
  end

  def handle_info(message, socket) do
    Logger.debug("[WebAnalytics] DashboardLive ignored #{inspect(message)}")
    {:noreply, socket}
  end

  defp load(socket) do
    filter = socket.assigns.filter

    socket
    |> assign(:overview, Reports.overview(filter))
    |> assign(:previous, Reports.previous_overview(filter))
    |> assign(:engagement, Reports.engagement(filter))
    |> assign(:series, series(filter, socket.assigns.bucket))
    |> assign(:top_paths, Reports.top_paths(filter, limit: 8))
    |> assign(:top_referrers, Reports.top_referrers(filter, limit: 8))
    |> assign(:channels, Reports.channels(filter, limit: 6))
    |> assign(:devices, Reports.devices(filter, limit: 4))
    |> assign(:interactions, Reports.top_interactions(filter, limit: 8))
    |> assign(:exit_pages, Reports.exit_pages(filter, limit: 8))
    |> assign(:automated, Reports.automated(filter))
  end

  # Day buckets read through the rollups, so a trend reaching past the
  # retention horizon still shows the pruned days.
  defp series(filter, :day) do
    filter
    |> Reports.daily_timeseries()
    |> Enum.map(
      &%{bucket: DateTime.new!(&1.date, ~T[00:00:00], "Etc/UTC"), pageviews: &1.pageviews}
    )
  end

  defp series(filter, bucket), do: Reports.timeseries(filter, bucket)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mx-auto max-w-6xl space-y-6 px-4 py-6">
      <.top_row
        period={@period}
        from={@from_date}
        to={@to_date}
        today={@today}
        site={@site}
        sites={@sites}
        path={@path}
        flagged={@filter.flagged}
        bots={@filter.bots}
        raw={Filters.raw?(@filter)}
        base_path={Paths.dashboard()}
        online={@online}
        live_path={Paths.live()}
      />

      <.disabled_notice :if={not @tracking_enabled?} settings_path={Paths.settings()} />
      <.live_hook_notice :if={@tracking_enabled?} coverage={@live_hook} />

      <.overview_report
        overview={@overview}
        previous={@previous}
        engagement={@engagement}
        series={@series}
        bucket={@bucket}
        top_paths={@top_paths}
        top_referrers={@top_referrers}
        channels={@channels}
        devices={@devices}
        interactions={@interactions}
        exit_pages={@exit_pages}
        automated={@automated}
        bots={@filter.bots}
        session_timeout={@session_timeout}
        filter={@filter}
      />
    </div>
    """
  end
end
