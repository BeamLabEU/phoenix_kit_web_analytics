defmodule PhoenixKitWebAnalytics.Web.SessionLive do
  @moduledoc """
  One visit, replayed — every page view, interaction, custom event and exit,
  in order, with the time since the visit began. The summary on top says who
  (a signed-in user's name, otherwise anonymous), where from, on what, and for
  how long.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitWebAnalytics.Gettext

  require Logger

  import PhoenixKitWebAnalytics.Web.Components

  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKitWebAnalytics.Paths
  alias PhoenixKitWebAnalytics.Profiles
  alias PhoenixKitWebAnalytics.Recordings
  alias PhoenixKitWebAnalytics.Reports
  alias PhoenixKitWebAnalytics.Web.UserNames

  # Long visits (a bot, a tab left on an auto-refreshing page) can hold
  # thousands of events; the timeline shows them 500 at a time.
  @page 500
  # Each "Show more" reloads from the start, so the list stops growing here.
  @max_show 5_000

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, :page_title, gettext("Visit"))}
  end

  @impl true
  def handle_params(%{"session_id" => session_id} = params, _uri, socket) do
    show = show_param(params["show"])
    rows = Reports.session_timeline(session_id, limit: show + 1)
    {events, rest} = Enum.split(rows, show)
    user_uuid = Enum.find_value(events, & &1.user_uuid)

    {:noreply,
     socket
     |> assign(:session_id, session_id)
     |> assign(:events, events)
     |> assign(
       :first,
       List.first(Enum.filter(events, &(&1.event_type == "pageview"))) || List.first(events)
     )
     |> assign(:user_uuid, user_uuid)
     |> assign(:user_name, user_uuid && Map.get(UserNames.for_uuids([user_uuid]), user_uuid))
     |> assign(:show, show)
     |> assign(:more?, rest != [])
     |> assign(:max_show, @max_show)
     |> assign(:summary, Reports.session_summary(session_id))
     |> assign(:profile, Profiles.get(Enum.find_value(events, & &1.visitor_id)))
     |> assign(:recorded?, Recordings.recorded?(session_id))}
  end

  # The player asks for the recording when it starts — it can be large, so
  # it isn't part of the page.
  @impl true
  def handle_event("replay_data", _params, socket) do
    pages =
      socket.assigns.session_id
      |> Recordings.replay()
      |> Enum.map(fn page ->
        %{
          path: page.path,
          url: page.loadable && page.path <> "?pk_replay=1",
          w: page.viewport_w,
          h: page.viewport_h,
          started_at: DateTime.to_iso8601(page.started_at),
          frames: page.frames
        }
      end)

    {:reply, %{pages: pages}, socket}
  end

  @impl true
  def handle_info(message, socket) do
    Logger.debug("[WebAnalytics] SessionLive ignored #{inspect(message)}")
    {:noreply, socket}
  end

  defp show_param(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> min(n, @max_show)
      _ -> @page
    end
  end

  defp show_param(_value), do: @page

  # "AS16509 · Amazon.com, Inc. · hosting"
  defp network_label(profile) do
    [
      profile.asn && "AS#{profile.asn}",
      profile.network,
      profile.hosting && gettext("hosting provider")
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  # In arrival order; a header whose value was not kept still shows its name.
  defp header_rows(%{"names" => names} = headers) when is_list(names) do
    values = headers["values"] || %{}
    Enum.map(names, &{&1, values[&1]})
  end

  defp header_rows(_headers), do: []

  # The measurements by key (see Signals), lists joined.
  defp signal_rows(signals) do
    signals
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn
      {key, value} when is_list(value) -> {key, Enum.join(value, ", ")}
      {key, value} -> {key, to_string(value)}
    end)
  end

  defp bot_reason("webdriver"), do: gettext("Yes — the browser was under automation")
  defp bot_reason("rate"), do: gettext("Yes — pages faster than a person reads")

  defp bot_reason("no_js"),
    do:
      gettext("Yes — its pages never ran JavaScript (no live connection or client-script report)")

  defp bot_reason("prefetch"),
    do: gettext("Yes — a browser's speculative prefetch, not a visitor")

  # A reason the site chose itself (Bots.mark/3, a `bot:` on a hit), when it
  # is one the rollup would count under its own name.
  defp bot_reason(reason) do
    case PhoenixKitWebAnalytics.Bots.reason(reason) do
      nil -> gettext("Yes — its browser says so")
      name -> gettext("Yes — marked “%{reason}” by the site", reason: name)
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mx-auto max-w-4xl space-y-6 px-4 py-6">
      <.link navigate={Paths.sessions()} class="btn btn-ghost btn-sm">
        <.icon name="hero-arrow-left" class="h-4 w-4" /> {gettext("Visits")}
      </.link>

      <.empty_state
        :if={@events == []}
        variant="card"
        title={gettext("This visit isn't here.")}
        description={gettext("It may have been pruned by retention, or the link is wrong.")}
        icon="hero-magnifying-glass"
      />

      <div :if={@summary} class="rounded-xl border border-base-300 bg-base-100 p-4">
        <div class="flex flex-wrap items-start justify-between gap-4">
          <div>
            <h2 class="text-lg font-semibold">
              {if @user_uuid,
                do: @user_name || gettext("Signed-in user"),
                else: gettext("Anonymous visitor")}
            </h2>
            <p class="text-sm text-base-content/60">
              {UtilsDate.for_viewer(@summary.started, assigns[:phoenix_kit_current_scope],
                seconds: true
              )}
            </p>
            <.link
              :if={@user_uuid}
              navigate={Paths.sessions_for_user(@user_uuid)}
              class="text-sm text-primary hover:underline"
            >
              {gettext("All visits by this user")}
            </.link>
          </div>
          <div class="grid grid-cols-3 gap-4 text-center">
            <div>
              <div class="text-xs uppercase tracking-wide text-base-content/50">
                {gettext("Duration")}
              </div>
              <div class="text-lg font-semibold tabular-nums">
                {format_duration(@summary.seconds)}
              </div>
            </div>
            <div>
              <div class="text-xs uppercase tracking-wide text-base-content/50">
                {gettext("Pages")}
              </div>
              <div class="text-lg font-semibold tabular-nums">{@summary.pageviews}</div>
            </div>
            <div>
              <div class="text-xs uppercase tracking-wide text-base-content/50">
                {gettext("Actions")}
              </div>
              <div class="text-lg font-semibold tabular-nums">{@summary.actions}</div>
            </div>
          </div>
        </div>

        <dl :if={@first} class="mt-4 grid grid-cols-1 gap-x-6 gap-y-2 text-sm sm:grid-cols-2">
          <.fact
            label={gettext("Came from")}
            value={@first.referrer_source || channel_label(@first.referrer_medium)}
          />
          <.fact label={gettext("Referrer")} value={@first.referrer} mono />
          <.fact label={gettext("Campaign")} value={@first.utm_campaign} />
          <.fact label={gettext("Landed on")} value={@first.path} mono />
          <.fact
            label={gettext("Device")}
            value={
              Enum.join(
                Enum.reject(
                  [
                    client_label(@first.browser),
                    client_label(@first.os),
                    device_label(@first.device_type)
                  ],
                  &is_nil/1
                ),
                " · "
              )
            }
          />
          <.fact label={gettext("Language")} value={@first.language} />
          <.fact label={gettext("Country")} value={@first.country_code} />
          <.fact
            label={gettext("Furthest scroll")}
            value={@summary.max_scroll && "#{@summary.max_scroll}%"}
          />
          <.fact :if={@summary.bot?} label={gettext("Bot")} value={bot_reason(@summary.bot_reason)} />
          <.fact :if={@profile} label={gettext("IP address")} value={@profile.ip} mono />
          <.fact :if={@profile} label={gettext("Network")} value={network_label(@profile)} />
          <.fact :if={@profile} label={gettext("Device hash")} value={@profile.device_hash} mono />
          <.fact
            :if={(@summary[:traffic_flags] || 0) > 0}
            label={gettext("Flagged traffic")}
            value={
              @summary.traffic_flags
              |> PhoenixKitWebAnalytics.TrafficFlags.names_in()
              |> Enum.map_join(", ", &PhoenixKitWebAnalytics.TrafficFlags.label/1)
            }
          />
        </dl>
      </div>

      <div
        :if={@profile && @profile.bot_reasons != []}
        id="visitor-bot-score"
        class="space-y-2 rounded-xl border border-base-300 bg-base-100 p-4 text-sm"
      >
        <div class="flex flex-wrap items-center gap-2">
          <h2 class="text-sm font-semibold">{gettext("Bot score")}</h2>
          <.bot_score_badge score={@profile.bot_score} />
          <span class="text-xs text-base-content/60">
            {bot_level_label(PhoenixKitWebAnalytics.BotScore.level(@profile.bot_score))}
          </span>
        </div>
        <.bot_reasons reasons={@profile.bot_reasons} />
      </div>

      <div
        :if={@profile && is_map(@profile.signals)}
        id="visitor-signals"
        class="space-y-3 rounded-xl border border-base-300 bg-base-100 p-4 text-sm"
      >
        <h2 class="text-sm font-semibold">{gettext("What the device measured")}</h2>
        <dl class="grid grid-cols-1 gap-x-6 font-mono text-xs leading-5 sm:grid-cols-2">
          <div :for={{key, value} <- signal_rows(@profile.signals)} class="flex gap-2">
            <dt class="w-14 shrink-0 text-base-content/50">{key}</dt>
            <dd class="min-w-0 break-all">{value}</dd>
          </div>
        </dl>
      </div>

      <div
        :if={@profile && (@profile.user_agent || @profile.headers)}
        id="visitor-profile"
        class="space-y-3 rounded-xl border border-base-300 bg-base-100 p-4 text-sm"
      >
        <h2 class="text-sm font-semibold">{gettext("What the browser sent")}</h2>
        <div :if={@profile.user_agent}>
          <div class="text-xs uppercase tracking-wide text-base-content/50">
            {gettext("User-Agent")}
          </div>
          <div class="break-all font-mono text-xs leading-5">{@profile.user_agent}</div>
        </div>
        <div :if={@profile.headers}>
          <div class="text-xs uppercase tracking-wide text-base-content/50">
            {gettext("Request headers")}
            <span :if={@profile.headers["http"]} class="normal-case tracking-normal">
              · {@profile.headers["http"]}
            </span>
          </div>
          <dl class="font-mono text-xs leading-5">
            <div :for={{name, value} <- header_rows(@profile.headers)} class="flex gap-2">
              <dt class="shrink-0 text-base-content/50">{name}</dt>
              <dd class="min-w-0 break-all">{value || gettext("(not kept)")}</dd>
            </div>
          </dl>
        </div>
      </div>

      <.report_card
        :if={@recorded?}
        id="replay-card"
        title={gettext("Recording")}
        icon="hero-play-circle"
      >
        <:info>
          <p>
            {gettext(
              "How this visitor moved the pointer, what they clicked and hovered, and how the page scrolled — played over the page as it looks today. Text, typing and form values are never recorded."
            )}
          </p>
        </:info>
        <div
          id="replay"
          phx-hook="PhoenixKitWebAnalyticsReplay"
          phx-update="ignore"
          data-play={gettext("Play")}
          data-pause={gettext("Pause")}
          data-unavailable={
            gettext("This page can't be shown behind the replay; only the pointer is drawn.")
          }
          class="p-4"
        >
          <p class="text-sm text-base-content/60">
            {gettext("The player needs JavaScript.")}
          </p>
        </div>
      </.report_card>

      <ol :if={@events != []} class="relative space-y-0 border-l border-base-300 pl-6">
        <li :for={event <- @events} class="relative pb-4">
          <span class="absolute -left-[1.85rem] top-1 flex h-3 w-3 items-center justify-center rounded-full bg-base-100 ring-2 ring-base-300"></span>
          <div class="flex flex-wrap items-baseline gap-x-3 gap-y-1">
            <span class="w-14 shrink-0 text-xs tabular-nums text-base-content/50">
              +{format_offset(DateTime.diff(event.inserted_at, @summary.started))}
            </span>
            <span class="text-sm"><.hit_summary hit={event} /></span>
            <span class="font-mono text-xs text-base-content/60">{event.path}</span>
          </div>
        </li>
      </ol>

      <p :if={@more? and @show >= @max_show} class="text-center text-xs text-base-content/50">
        {gettext("Showing the first %{count} events of this visit.", count: format_number(@max_show))}
      </p>

      <div :if={@more? and @show < @max_show} class="flex justify-center">
        <.link
          patch={Paths.session(@session_id) <> "?show=#{min(@show + 500, @max_show)}"}
          class="btn btn-ghost btn-sm"
        >
          {gettext("Show more")}
        </.link>
      </div>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :mono, :boolean, default: false

  defp fact(assigns) do
    ~H"""
    <div :if={@value not in [nil, ""]} class="flex gap-2">
      <dt class="w-32 shrink-0 text-base-content/50">{@label}</dt>
      <dd
        class={["min-w-0 truncate", @mono && "font-mono text-xs leading-5"]}
        title={to_string(@value)}
      >
        {@value}
      </dd>
    </div>
    """
  end

  defp format_offset(seconds) when seconds < 3600 do
    "#{div(seconds, 60)}:#{String.pad_leading(Integer.to_string(rem(seconds, 60)), 2, "0")}"
  end

  defp format_offset(seconds) do
    "#{div(seconds, 3600)}:#{String.pad_leading(Integer.to_string(div(rem(seconds, 3600), 60)), 2, "0")}:#{String.pad_leading(Integer.to_string(rem(seconds, 60)), 2, "0")}"
  end
end
