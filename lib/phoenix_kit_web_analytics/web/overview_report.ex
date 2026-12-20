defmodule PhoenixKitWebAnalytics.Web.OverviewReport do
  @moduledoc """
  The Overview's report, drawn from its numbers alone: the headline tiles with their
  change on the previous period, the traffic chart, and the breakdown cards.

  `PhoenixKitWebAnalytics.Web.DashboardLive` draws it from this site's database; a
  PhoenixKit Console draws it from the numbers a linked site sent
  (`PhoenixKitWebAnalytics.ConsoleReport`), with `filter: nil`: no links into this site's
  report pages, which are not the console's.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitWebAnalytics.Gettext

  import PhoenixKitWebAnalytics.Web.Components

  alias PhoenixKitWebAnalytics.Paths
  alias PhoenixKitWebAnalytics.Web.Filters

  attr :overview, :map, required: true
  attr :previous, :map, default: nil
  attr :engagement, :map, required: true
  attr :series, :list, required: true
  attr :bucket, :atom, required: true
  attr :top_paths, :list, required: true
  attr :top_referrers, :list, required: true
  attr :channels, :list, required: true
  attr :devices, :list, required: true
  attr :interactions, :list, required: true
  attr :exit_pages, :list, required: true
  attr :automated, :map, required: true
  attr :bots, :boolean, default: false
  attr :session_timeout, :integer, required: true
  attr :filter, :map, default: nil, doc: "this site's filter, for the cards' links; nil: none"

  def overview_report(assigns) do
    assigns = assign(assigns, :links?, not is_nil(assigns.filter))

    ~H"""
    <div class="space-y-6">
      <div class="grid grid-cols-2 gap-4 lg:grid-cols-3 xl:grid-cols-6">
        <.stat_tile
          id="stat-visitors"
          label={gettext("Visitors")}
          value={format_number(@overview.visitors)}
          delta={delta(@overview.visitors, @previous && @previous.visitors)}
        >
          <:info>
            <p>{gettext("Daily unique visitors added across the period.")}</p>
            <p>
              {gettext(
                "A visitor is counted once each day they open a page. Returning on another day counts again, whatever the visitor ID rotation."
              )}
            </p>
          </:info>
        </.stat_tile>
        <.stat_tile
          id="stat-pageviews"
          label={gettext("Page views")}
          value={format_number(@overview.pageviews)}
          delta={delta(@overview.pageviews, @previous && @previous.pageviews)}
          info_align="end"
        >
          <:info>
            <p>{gettext("How many times a page was opened, by all visitors together.")}</p>
            <p>
              {gettext(
                "Opening a page, moving to another page of the site, and reloading each count once."
              )}
            </p>
          </:info>
        </.stat_tile>
        <.stat_tile
          id="stat-visits"
          label={gettext("Visits")}
          value={format_number(@overview.sessions)}
          delta={delta(@overview.sessions, @previous && @previous.sessions)}
        >
          <:info>
            <p>
              {gettext(
                "One visit is everything a person does on the site in one go — from the first page they open until they leave."
              )}
            </p>
            <p>
              {gettext(
                "If they are away for more than %{minutes} minutes and come back, that starts a new visit. Totals count each UTC day of a visit separately; bounce rate and average length use those daily portions. The visit list shows the full visit.",
                minutes: @session_timeout
              )}
            </p>
          </:info>
        </.stat_tile>
        <.stat_tile
          id="stat-bounce"
          label={gettext("Bounce rate")}
          value={format_percent(@overview.bounce_rate)}
          delta={delta_pp(@overview.bounce_rate, @previous && @previous.bounce_rate)}
          delta_good={:down}
          delta_unit={:pp}
          info_align="end"
        >
          <:info>
            <p>{gettext("The share of visits that saw only one page and left.")}</p>
            <p>
              {gettext(
                "High is normal for a blog post or a contact page people came for; high on a home page or a shop means people aren't going any further. Lower is usually better."
              )}
            </p>
          </:info>
        </.stat_tile>
        <.stat_tile
          id="stat-visit-length"
          label={gettext("Avg. visit")}
          value={format_duration(@overview.avg_session_seconds)}
        >
          <:info>
            <p>{gettext("How long a visit lasts on average.")}</p>
            <p>
              {gettext(
                "Measured from the moment the first page opens until the visitor leaves the last one. For a visit to a single page, that's how long the page was open."
              )}
            </p>
          </:info>
        </.stat_tile>
        <.stat_tile
          id="stat-time-on-page"
          label={gettext("Time on page")}
          value={format_duration(@engagement.avg_time_ms && @engagement.avg_time_ms / 1000)}
          info_align="end"
        >
          <:info>
            <p>
              {gettext(
                "How long a page stays open on average, before the visitor moves on or leaves."
              )}
            </p>
            <p>
              {gettext(
                "It is measured when a page is left, so it covers LiveView pages (and every page once the optional client script is on)."
              )}
            </p>
          </:info>
        </.stat_tile>
      </div>

      <.automated_note automated={@automated} bots={@bots} link={@links?} />

      <div class="rounded-xl border border-base-300 bg-base-100 p-4">
        <div class="mb-3 flex items-center justify-between">
          <h2 class="text-sm font-semibold">{gettext("Page views")}</h2>
          <span class="text-xs text-base-content/50">{bucket_label(@bucket)}</span>
        </div>
        <.traffic_chart series={@series} metric={:pageviews} bucket={@bucket} />
      </div>

      <div class="grid gap-4 lg:grid-cols-2">
        <.breakdown_card
          id="card-top-pages"
          title={gettext("Top pages")}
          icon="hero-document-text"
          rows={@top_paths}
          label_header={gettext("Page")}
          link={card_link(Paths.pages(), @filter)}
          empty_message={gettext("No page views recorded in this period.")}
        >
          <:info>
            <p>{gettext("The pages opened most often.")}</p>
            <.columns_explained />
          </:info>
        </.breakdown_card>
        <.breakdown_card
          id="card-referrers"
          title={gettext("Top referrers")}
          icon="hero-arrow-trending-up"
          rows={@top_referrers}
          label_header={gettext("Came from")}
          link={card_link(Paths.sources(), @filter)}
          empty_message={gettext("All traffic in this period was direct.")}
          info_align="end"
        >
          <:info>
            <p>
              {gettext(
                "The site a visitor came from. When someone clicks a link to your site, their browser tells us the page the link was on; a campaign link's utm_source says it too."
              )}
            </p>
            <p>
              {gettext(
                "Visits with neither — typed in, a bookmark, or an app that hides it — are Direct, and aren't listed here."
              )}
            </p>
            <.columns_explained />
          </:info>
        </.breakdown_card>
        <.breakdown_card
          id="card-channels"
          title={gettext("Channels")}
          icon="hero-share"
          rows={@channels}
          labels={:channel}
          label_header={gettext("Channel")}
          link={card_link(Paths.sources(), @filter)}
        >
          <:info>
            <p>{gettext("Where visitors came from, grouped by kind:")}</p>
            <ul class="list-disc space-y-1 pl-4">
              <li>{gettext("Search — Google, Bing, DuckDuckGo, ChatGPT…")}</li>
              <li>{gettext("Social — Facebook, Instagram, X, LinkedIn, Hacker News…")}</li>
              <li>{gettext("Email — webmail and newsletter links")}</li>
              <li>
                {gettext("Paid — ad clicks, auto-tagged (gclid, msclkid…) or marked utm_medium=cpc")}
              </li>
              <li>{gettext("Referral — any other website")}</li>
              <li>{gettext("Direct — no link to tell: typed in, a bookmark, an app")}</li>
            </ul>
            <.columns_explained />
          </:info>
        </.breakdown_card>
        <.breakdown_card
          id="card-devices"
          title={gettext("Devices")}
          icon="hero-device-phone-mobile"
          rows={@devices}
          labels={:device}
          label_header={gettext("Device")}
          link={card_link(Paths.technology(), @filter)}
          info_align="end"
        >
          <:info>
            <p>
              {gettext(
                "Desktop, mobile or tablet — read from the browser's description of itself, which it sends with every page."
              )}
            </p>
            <.columns_explained />
          </:info>
        </.breakdown_card>
        <.breakdown_card
          id="card-interactions"
          title={gettext("What visitors do")}
          icon="hero-cursor-arrow-rays"
          rows={label_interactions(@interactions)}
          label_header={gettext("Action")}
          metric_header={gettext("Times")}
          link={card_link(Paths.events(), @filter)}
          empty_message={gettext("No clicks or form submits recorded in this period.")}
        >
          <:info>
            <p>
              {gettext(
                "Buttons clicked and forms sent on LiveView pages, by the name the page gives them — plus outbound links and downloads when the optional client script is on."
              )}
            </p>
            <p>
              {gettext(
                "Visitors: daily unique visitors who did it, added across the period. Times: how often it was done in total."
              )}
            </p>
          </:info>
        </.breakdown_card>
        <.breakdown_card
          id="card-exit-pages"
          title={gettext("Exit pages")}
          icon="hero-arrow-right-start-on-rectangle"
          rows={@exit_pages}
          label_header={gettext("Page")}
          metric_header={gettext("Exits")}
          link={card_link(Paths.sessions(), @filter)}
          link_label={gettext("Visits")}
          empty_message={gettext("No exits recorded in this period.")}
          info_align="end"
        >
          <:info>
            <p>{gettext("The pages visits ended on — where people left the site.")}</p>
            <p>
              {gettext(
                "Visitors: daily unique visitors who left from it, added across the period. Exits: how many visits ended there."
              )}
            </p>
          </:info>
        </.breakdown_card>
      </div>
    </div>
    """
  end

  # A card's link into this site's report page, keeping the filter; none on a console.
  defp card_link(_path, nil), do: nil
  defp card_link(path, filter), do: Filters.link_to(path, filter)

  defp bucket_label(:hour), do: gettext("hourly")
  defp bucket_label(:month), do: gettext("monthly")
  defp bucket_label(_bucket), do: gettext("daily")
end
