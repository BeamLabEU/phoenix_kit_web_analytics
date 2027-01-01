# AGENTS.md

This file provides guidance to AI agents working with code in this repository.

## Project Overview

Web analytics as a PhoenixKit plugin module, recorded **server-side**: a plug
counts page views, and a LiveView `on_mount` hook records what visitors do on
LiveView pages — navigations, interactions (events the LiveView handles) and
exits — straight from the socket. An optional client script (shipped via
`js_sources/0`, its reports stored only when switched on) adds what a server
can't see: outbound/download clicks, scroll depth, exits from non-LiveView
pages. It tracks the one site it's installed on.

Premise to check changes against: server-side first. Anything that can be
known on the server is recorded there; the client script only covers what
can't, stays optional, and never writes a cookie or storage.

## Architecture

**Write path** (must never slow down or break a host request)

- `plug.ex` — page views. In the request process: a method/path check, one
  cached settings read, `register_before_send/2`. Notes DNT/GPC in the session
  for the hook.
  Opt-in endpoint form (`include_paths:` / `exclude_paths:` / `api:`, plus
  default excludes for dashboards and health checks); a conn private flag
  makes the first copy to see a request it covers the only one that counts
  it (a later copy still writes the session notes); a request outside a
  copy's `include_paths:` or `api: false` scope passes to the next copy.
  A Chrome Speculation-Rules prefetch/prerender (`Sec-Purpose`/`Purpose`) is
  handed to the collector with `bot: "prefetch"`.
- `live_hook.ex` — LiveView: page views for live navigation (`_live_referer` +
  `_mounts == 0`; a reconnect is not a view), interactions via an
  `attach_hook(:handle_event)`, and registration with `LivePresence`. A first
  connect carrying the host's prefetch params (`nav_delivery`, `prerendered`)
  is a page view too (`"prefetch_connect"`): no plug request ever fired for it.
- `live_presence.ex` — monitors LiveView processes; ETS "who is on which page
  now"; records a `"leave"` with `engaged_ms` on DOWN or on a patch.
- `collector.ex` — enrichment + insert in a capped `Task.Supervisor` (drops,
  never queues). Session stitching runs with the insert in one transaction
  under an advisory lock on the visitor. Calls `Alerts.event_recorded/2`.
- `tracking.ex` — the helpers the plug, hook and beacon share (client IP rule,
  UTM params and ad-click identifiers, current user, UTF-8-safe truncation).
- `{visitor,user_agent,referrer,geo}.ex` — pure classification helpers.
- `request_visitor.ex` — the public "who is this request" API
  (`PhoenixKitWebAnalytics.visitor/1`): the collector's own recipe
  (`Visitor.agent_input/2`, `Tracking.prefetch_reason/1`, the cached salt),
  memoized in `conn.private`. Never creates the salt.
- `ring.ex` + `ip_health.ex` — per-node in-memory ring buffers and counters
  (one ETS table, no DB, no settings); `IpHealth` samples the client
  address of each tracked page view (booleans + a hash, never an address)
  and the Settings page warns when every visitor looks like one internal
  address (a proxy that doesn't append `X-Forwarded-For`).
- `rate_limit.ex` + `rate_limit/plug.ex` — opt-in rate limits on core's
  Hammer table: rules from the host's plug options (registered on the
  plug's first request, since plug options are built at compile time) or
  app config, each request counted per visitor ID **and** per network,
  `charge/3` / `check/3` for code. Exempt: internal networks, staff, local
  development, a bypass token from app config. The
  `web_analytics_blocked_networks_secret` setting answers 403. Fails open;
  denials only in `Ring` + telemetry, never the DB. Never uses a bot score.
- `web/{track_controller,beacon_payload,beacon}.ex` — the public endpoint for
  the client script, beacon and pixel. `BeaconPayload` is the trust boundary.
  The client script's clicks, scroll and exits, and custom events, are capped
  per visitor and per address a minute (`Config.client_hits_per_minute/0`, `BotSignals.count/2`).
  The plug marks a page whose client script has nothing to ask (no
  recording, no device measurements) with a `Server-Timing:
  pk-analytics;desc="quiet"` entry, and the script then skips
  `GET …/recording`. The script reads it once per document, so recording
  switched on mid-visit starts after a full reload; the entry is left off
  responses a shared cache may keep, and a CDN that caches HTML whatever
  its headers say needs a purge after recording or device measurements are
  switched on.
- `priv/static/assets/phoenix_kit_web_analytics.js` — the client script.
- `bot_signals.ex` — behavioural bot detection (automation flag, speed, no
  JavaScript) and the per-visitor-per-minute counters (page views, recording
  chunks). The collector asks it per hit; the retention pass runs its
  stateless no-JavaScript judgement.
- `recordings.ex` + `schemas/recording.ex` — optional session recordings:
  validation (the frame format is documented there), sampling, the
  per-visitor rate, replay assembly, pruning. The player is the
  `PhoenixKitWebAnalyticsReplay` hook in the client script.
- `traffic_flags.ex` + `internal_traffic.ex` — the own-traffic bits
  (internal network, staff, staff network) and how a hit gets them: CIDRs
  from the `web_analytics_internal_networks_secret` setting and app config,
  staff roles from the scope (or a 5-minute per-user role cache), staff
  networks in ETS learnt from core's `session_created` and from staff
  requests in the plug, shared over `PubSub.Manager` when new.
- `alerts.ex` — the "Website activity" notification type; turns stored hits
  and core's `{:user_created, user}` broadcast into activity entries per
  recipient (core routes them to inbox / email / Telegram / digests).
- `profiles.ex` + `schemas/visitor_profile.ex` — what the `store_*` settings
  keep about a visitor, one row per visitor ID: written when a visit starts
  (after the hit's transaction), device measurements when the client script
  reports them, bot reasons as they are found. `forget/1`, `prune/0`.
- `signals.ex` — the trust boundary for device measurements (`clean/1`: an
  allow-list of keys, types and bounds) and the salted `device_hash/2`. The
  client script measures only when `GET …/recording` answers `signals: true`.
- `bot_score.ex` — pure: reasons, weights, levels, and which source owns
  which reason (`merge/3`).
- `consent.ex` — whether each kind of collection (`:measurement`,
  `:profile`, `:device`, `:recording`) may happen for a visitor: the
  `web_analytics_consent_*` modes, the answer's source (Legal's signed
  cookie, or the host's `consent_source`), and the session note the hook
  reads. Every entry point puts `consent:` on its hit; the collector is the
  one place that acts on it (`consented/2`, `profile_allowed?/1`).
- `data_collection.ex` — what the module declares to Legal's banner and
  policy (`data_collection/0`, found by name), built from the settings.

**Read path**

- `reports.ex` — every aggregate the UI shows, including `sessions/2` and
  `session_timeline/1`. Queries degrade to empty results and log. Results go
  through `report_cache.ex` (single-flight, 30 s; cleared after a settings
  save and every retention pass).
- `rollup_reader.ex` + `dimensions.ex` — a period is read from the rollups
  for finished days and from raw events for the rest, in one `UNION ALL`;
  every breakdown is defined once in `Dimensions`, so the rollup and the raw
  remainder can't count differently.
- `session_stats.ex` — the per-session query shared by reports and rollup.
- `web/*_live.ex` — Overview, Right now, Sessions, a session, Pages,
  Acquisition, Technology, Events, Bots, Rate limits, Settings.
- `bots.ex` — the Bots page's queries over `visitor_profiles`: ranked
  visitors, groups by network / subnet / address / device / User-Agent.
  The page is links only (the whole filter is in the URL).
- `web/{components,filters,user_names}.ex` — shared UI.
- `web/overview_report.ex` — the Overview's tiles, trend chart and cards,
  drawn from its numbers alone: `DashboardLive` passes its `filter` (the
  cards link into the report pages), a console passes none (no links).
- `console_items.ex` + `console_report.ex` — what a PhoenixKit Console may
  read (`console_items/0`, `console_renderers/0`; not `@impl` — not
  `PhoenixKit.Module` callbacks: `phoenix_kit_console`'s site side finds
  `console_items/0` by `function_exported?/3`, and `console_renderers/0` is
  read by a console app, not core): totals, paths and referring sites only, each item off
  until the site admin switches it on in Settings → Console. The
  Overview as a `:report` item: `answer/1` runs on the site with the
  console's untrusted params (a known period, a custom range read by
  `Reports.custom_range/3` and capped at two years, two switches) and
  answers plain JSON plus a `"plain"` summary for a console without this
  module; `decode/1` + `report/1` run on the console and must never crash
  on a short or odd answer. A change to the answer's shape bumps its `"v"`.
- `admin.ex` — every operator mutation (settings, tracking switch, retention
  run, salt rotation), each logged to `PhoenixKit.Activity`.
- `retention.ex` — the hourly pass, one at a time across nodes (a session
  advisory lock): session-start backfill, the no-JavaScript bot judgement,
  recording prune, rollup into `daily_stats` + `daily_dims` (watermark
  `web_analytics_rolled_through`, saved as the roll goes, at most 60 days
  and `rollup_budget_ms` of new days per pass; a day is re-rolled for 5
  hours after it ends), event prune (never past the watermark; fails closed). The three
  prunes (recordings, profiles, events) run on the timer only when
  `web_analytics_auto_prune` is on (default off on every install, upgrades
  included: no automatic delete is on by default); then also while
  tracking is off. Off, the timer rolls up only, and only while tracking is
  on. Each step runs isolated (`step/2`): a failure is logged by name and
  the rest of the pass still runs. `run/0` (the "Roll up & prune now"
  button) always prunes. Bot traffic
  is rolled up on its own into `daily_bots` (per rule and bot name,
  `Dimensions.bots/1`), read back by `RollupReader.bots/1` /
  `Reports.automated/1` — the "judged automated" numbers on Overview, Bots
  and Technology (a `reason: "*"` row per day and site holds the total over
  every rule, so a visit two rules judged counts once).
  When the watermark is reset (a schema step that adds a rollup), a day
  already rolled up is kept as it is if it lies past the retention horizon
  or its raw events now count fewer than its stored totals, and a day past
  the horizon gets no `daily_bots` rows: **bot history starts at V11** for
  days that were already rolled up past the horizon then.

## Rules that are load-bearing

- **Nothing that says who a visitor is gets stored unless a setting asks
  for it, and every such setting defaults to off.** An address, a raw
  User-Agent, request headers, the network's owner and device measurements
  each have their own `web_analytics_store_*` key; all of them go to
  `visitor_profiles` (one row per visitor ID, `Profiles`), never to an event
  row — the events schema has no column for any of them. A new kind of
  identifying data means a new setting, off by default, with a `forget/1`
  kind. What may be kept is the operator's decision (the module is meant to
  fit any law), so don't hard-code a privacy position in either direction.
- **Whether a visitor must be asked is the operator's rule, per kind of
  collection** (`web_analytics_consent_*`: `always` / `consent` /
  `unless_objected`; all default to `always`). A new entry point must put
  `consent: Consent.for_conn(conn, config)` (or `for_session/2`) on what it
  hands the collector — a hit without the key is taken as the host's own
  call and allowed. A new kind of data about a visitor belongs to one of the
  four purposes or gets a fifth, with its own key. A consent source that
  fails answers `:denied` — raise, throw, exit, a return that is not one of
  the three atoms, a malformed `consent_source` — and only a clean
  `:unknown` is unknown: `unless_objected` collects on unknown, so a failure
  must not read as one. `Consent.status/2` runs in the request process (in
  `Plug.call/2`, or in the plug's `before_send` when no session is fetched
  yet — the endpoint form), so it catches everything. Nothing is queued for a later yes.
- **A LiveView session without the plug's note is objected-and-unanswered**
  (`Consent.noted/1` → `{:unknown, true}`), and notes decode by exact match.
  The note is therefore load-bearing: written for every visitor while a rule
  waits for an answer, and declared in `DataCollection` (`storage`). The DNT
  note beside it is deleted by the plug when the signal stops.
- **A view counted without a visitor carries nothing that singles one out**
  (`Collector.anonymous/1`): no user, roles, headers, session anchor or
  click identifier, country only, `metadata["anon"]`, no `"lv"` / `"js"`
  (so it is never judged no-JS), no profile, no new-visitor alert. A new identifying
  hit key must be dropped there.
- **`track_event/2` / `track_pageview/1` take `conn:`** (`track_event/2` also
  `socket:`, read from `LiveHook`'s assigns; nothing is stored when the hook
  didn't run on that socket) and then follow the visitor's answer; without
  either (and without `:consent`) the hit is the host's own call.
- **A per-visitor rate limit is not a limit**: the visitor ID includes the
  User-Agent. Anything a public endpoint counts per visitor is also counted
  per address (`:signals_address`, `:recording_address`).
- **What is declared follows what is collected.** A new `store_*` setting or
  kind of data gets a line in `DataCollection.entries/0`, active only while
  it is on.
- **Never kept whatever the settings:** a query string (in a path, a
  referrer or a stored `Referer` header — campaign parameters get their own
  columns first), and the value of a credential header (`Profiles`'
  `@secret_headers` / `@secret_words`).
- **An operator's own addresses are a setting only under a `*secret*` key.**
  The internal networks come from two places, both counted: the
  `web_analytics_internal_networks_secret` setting (Settings, one network per
  line) and `config :phoenix_kit_web_analytics, internal_networks: [...]`.
  Every settings write is a permanent activity entry, so the setting's name
  must keep the word `secret`: core withholds the value of such a key from
  the `setting.changed` entry and from the change broadcast (checked on every
  core release from 2.38.0 to 2.62.2), and the same rule keeps
  the salt out of the log. Never rename it, and never put its value in a log
  line or an activity entry. Staff networks (`InternalTraffic`) live in ETS
  only; what reaches a row is the `traffic_flags` bits. The list rides in
  `collection_config` (`internal_networks`, one of the hot keys) and
  `InternalTraffic.internal_network?/2` matches against it: a hit makes no
  settings read of its own. A network wider than `/8` (IPv4) or `/16` (IPv6)
  is refused (`check_cidr/1`) because a row marked as internal stays marked
  after the setting is fixed.
- **A declared bot keeps its name, never its User-Agent.**
  `UserAgent.bot_name/1` maps the header to a known product or classifier marker
  (`"Googlebot"`, at most 40 `[A-Za-z0-9._-]`, never a URL or an address),
  stored as `metadata["bot_name"]` on the bot's rows only; the collector
  strips the key from any other hit (custom-event props can't set it).
- **A bot score is evidence, never a verdict.** `BotScore` reasons and
  their sum live on the profile and are only shown (the Bots page, a visit's
  page). Nothing drops, flags `is_bot` or blocks because of a score. A new
  reason is one observable fact with a weight, owned by exactly one source
  (`:request`, `:signals`, `:behaviour`) — a test enforces that.
- **A profile write must never cost the event.** `Profiles` calls run after
  the hit's transaction or off its process (`Collector.note_reason/3`), and
  rescue everything.
- **Reasons are rescored under a row lock, from what the row holds.**
  `Profiles.rescore/3` is `SELECT … FOR UPDATE` + write in one transaction
  (two sources report within a second of each other), and `:request`
  reasons come from the stored headers / hosting, not the incoming hit — a
  visit can start on a hit with no headers. `forget/1` takes back the
  reasons read from what it blanks (`BotScore.derived_from/1`); a new
  reason read from stored data goes in that list.
- **Own traffic is marked, not dropped.** `traffic_flags` (bits in
  `TrafficFlags`) is worked out before the collector's transaction from
  memory only; a bit new to a visit is written back to the visit's rows in
  that transaction. Rollups hold only `traffic_flags = 0` and `not is_bot`;
  a report filter carries its `excluded_flags` mask, and any mask other than
  "every bit" (or `flagged: true`) reads raw.
- **Only the server says why a row is a bot's.** `metadata["bot"]`,
  `"bot_name"` and `"bot_manual"` are stripped from a hit's metadata
  (`Collector.name_bot/2`, compared after NUL-stripping, since the changeset
  strips NUL from keys). A hand mark (`Bots.mark/3`) sets `"bot_manual"`,
  which makes the visit's later hits inherit it; `Bots.unmark/3` lifts only
  those. Hand marks and the rollup rebuild run under the retention lock
  (`Retention.with_lock/2`). Custom reasons reach `DailyBot` through
  `Bots.reason/1`'s rule (varchar(20)), capped per site and day.
- **The hosting bit (`datacenter`, 32) comes from host config only**
  (`Hosting.hosting?/1`: `hosting_asns`, `hosting_asn?`, and the resolver's
  `:hosting` only with `hosting_from_resolver`). Its exclude switch defaults
  on, like the others, because rollups apply only when every bit is excluded;
  with nothing configured no row carries it. It never takes a *bot* out of
  the bot counts (`TrafficFlags.for_bots/1`, in the rollup and the raw read
  alike): most bots run in datacentres.
- **Whether a day can be rebuilt is asked of people's and bots' page views
  together** (`Retention.rebuildable_days/1`): a mark moves a view from one
  side to the other, so people's alone would read a failed rebuild as a
  pruned day and never repair it.
- **A speculative prefetch is a bot, never the visitor.** `bot: "prefetch"`
  forces `is_bot`, ignores `track_bots?`, and hashes the visitor on its own
  input, so Chrome's prerender from a person's own browser neither starts nor
  joins their visit. The person's click is recovered from the LiveView
  connect (`prefetch_connect`, which also counts as JavaScript evidence in
  `BotSignals`'s `@js_sources`). A new source reported only by JavaScript goes
  in that list.
- **`visitors` counts daily unique visitors, added across the period.**
  Every aggregate raw read counts `distinct (visitor_id, inserted_at::date)`
  in UTC, matching the rollups' per-day distinct counts under every visitor
  rotation. This includes exit visitors and monthly trend buckets. The
  "right now" figure is distinct IDs within its short time window instead.
  Visit totals, bounces and session seconds also use daily visit portions
  (`SessionStats`), so a session spanning midnight has the same aggregates
  raw or rolled up. The visit list and timeline still show the full visit.
- **An `"api"` event is never a page view or part of a visit.** Requests to
  `web_analytics_track_api_paths` (off while empty) get their own
  `session_id`, never `session_start`, no lock, no stitch, no profile, no
  alert; the stitch query, the session-start backfill and the Bots page's
  latest visit skip them, `LiveHook` treats an API path like an excluded
  one, and every visitor / visit / "right now" query filters on `pageview`
  (or excludes `api`). A new report query
  that counts "all events" must leave them out. Their volume is capped per
  visitor and per network per minute (`BotSignals.count/2`).
- **Never store form contents.** An interaction keeps its event name and only
  the short values of allow-listed params (`web_analytics_event_params`);
  `phx-change` (recognised by `_target`) isn't recorded at all.
- **A path exclusion covers the page in every language.** `Config.excluded?/2`
  also matches past a leading locale-shaped segment (`/et/admin` for
  `/admin*`), because PhoenixKit serves every non-default language as
  `/:locale/...`. The plug, the hook, the beacon, recordings and
  `LiveHook.coverage/1` all go through it, so they agree on what is left out;
  don't add a path check of your own.
- **Nothing in the tracking path may raise.** The plug's `before_send` callback,
  the collector, `Config.collection_config/0`, and every `Reports` query rescue
  and degrade. A broken analytics read costs a missing row, never a failed page.
- **`enabled?/0` must answer `false` when it can't tell.** Boot ordering and a
  stopped test sandbox both hit this.
- **Charts are server-rendered**: core's SVG components (the Overview's
  `traffic_chart` is core's `bar_chart` with `hover={:overlay}`, so a day's
  figure shows at once on hover, empty days included), or plain HTML/CSS
  where they can't do the job. Do not add a charting library, here or to
  the host.
- **A moment on a page is in the viewer's time zone**: `format_time/3` in a
  list, core's `Date.for_viewer/3` elsewhere, both given the signed-in scope.
  Never `Calendar.strftime/2` on a stored time: the same visit would read
  differently on two pages. Report periods, chart buckets and daily totals
  stay UTC days (the rollups are per UTC day).
- **Client JavaScript ships through `js_sources/0`**, never an inline
  `<script>` (the legacy `<.beacon />` component is the one exception, kept
  for hosts already using it).
- **Content-Security-Policy:** the pages must work under a host nonce policy
  (`script-src 'self' 'nonce-…'`). An inline `<script>`/`<style>` takes
  `PhoenixKitWebAnalytics.Web.CSP.nonce/1` (core's `PhoenixKitWeb.CSP`,
  feature-detected: older cores have none); `<.beacon />` is the only one and
  uses `nonce/2`, so a `nonce` attribute wins and `nonce={false}` renders none
  (a cached page must never hold a request's nonce). No inline event handler
  (`onclick=`) and no `javascript:` URL: a hook or a delegated listener in
  `phoenix_kit_web_analytics.js`, or a `phx-` binding. The bundle creates no
  `<style>`/`<script>`. The replay player frames the site's own pages, so a
  host policy needs `frame-src 'self'`. Lint:
  `test/phoenix_kit_web_analytics/web/csp_inline_tags_test.exs`.
- **A hit reported after its page (a leave) carries `session_anchor`**, so it
  joins the session its page view started.
- **Alert text never includes an email address or visitor input.** No path,
  no client-sent event name (an event alert quotes the operator's matching
  pattern), no `utm_source`; the raw values go in the metadata only.

## Migrations

Module-owned and versioned, following `PhoenixKitBoards.Migrations`:
`lib/phoenix_kit_web_analytics/migrations.ex` implements `current_version/0`,
`migrated_version_runtime/1`, `up/1`, `down/1`, tracks the installed version in
a `COMMENT ON TABLE` on `phoenix_kit_web_analytics_events`, and is returned from
`migration_module/0`. `mix phoenix_kit.update` in the host generates the
migration that calls it. The version is read and written through core's
`PhoenixKit.Migrations.ModuleChain` (bare-number marker, `unmarked_version: 1`:
keep both, installed sites carry that marker); an unreadable catalog raises and
must never read as 0, which the update task takes for "not installed".

Versions: V01 tables; V02 `engaged_ms`, `scroll_depth`, `target` +
`(session_id, inserted_at)` index; V03 `session_start` (backfilled in batches by
the retention pass, never in the migration); V04 rollup columns + `daily_dims`;
V05 `(path, inserted_at)` and `(user_uuid, inserted_at)` indexes; V06
`recordings`; V07 `click_id`, `click_param` + their partial indexes; V08
`traffic_flags smallint NOT NULL DEFAULT 0` (no index, no backfill); V09
`visitor_profiles`; V10 `bot_score` + `bot_reasons` on it; V11
`daily_bots` (bot traffic per day, site, rule and bot name; resets the
rollup watermark so the days still in raw events get their bot rows). Adding a
version means: bump `@current_version`, add `up_vN/1` + `down_vN/1`, add the
`apply_step/3` clauses, and keep every statement prefix-safe (pass `prefix:`
through, bare index names, schema-anchored existence checks).

**Never put a full-table `UPDATE` or a long backfill in a migration step** —
the host's migration runs in one transaction holding its locks. Backfill in
batches from the retention pass instead, as V03 does.

**Never write a setting on a schedule.** Every core setting write is a
permanent `setting.changed` activity entry; an hourly watermark would add 24 a
day forever. Prefer stateless, idempotent passes (see
`BotSignals.judge_no_js/2`).

`test/support/test_migration.ex` is the checked-in equivalent of the generated
host migration, so the suite runs against exactly the DDL an install gets.

## Settings

All keys are `web_analytics_*` and live in the host's `phoenix_kit_settings`.
Collection keys belong to `config.ex`, alert keys to `alerts.ex` — add new
ones there, not inline. `collection_config/0` is on the hot path and reads
through the settings cache in one multi-get. Writes go through `Admin`.

## Translations

Every string goes through `PhoenixKitWebAnalytics.Gettext` (LiveViews do
`use Gettext, backend: PhoenixKitWebAnalytics.Gettext` after
`use PhoenixKitWeb, :live_view`, which repoints `gettext/1` at this module's
catalogue; tabs set `gettext_backend:`). After changing strings run
`mix gettext.extract --merge --no-fuzzy` and fill en/et/ru/uk — none may stay
empty.

`stale_browser` judges versions against today's date. A suite whose fixtures
carry fixed User-Agents pins the day with `config :phoenix_kit_web_analytics,
:browser_versions_as_of, ~D[...]` (the test config does); production leaves
it unset.

## Common Commands

```bash
mix deps.get
mix test                    # unit tests always; integration tests need PostgreSQL
mix test.setup              # createdb (integration tests auto-exclude without it)
mix format
mix credo --strict
mix dialyzer
mix precommit               # compile --warnings-as-errors + deps.unlock --check-unused + hex.audit + quality.ci + docs --warnings-as-errors
```

### Local cross-repo development

`phoenix_kit` resolves from Hex by default. To build against a local checkout:

```bash
PHOENIX_KIT_PATH=../phoenix_kit mix test
```

The variable is the dep's app name upper-cased with `_PATH`. Unset = the
published pin, so `mix hex.publish` and CI resolve exactly as before. Never
hand-edit a `phoenix_kit*` dep into a `path:` tuple — a committed path dep ships
a broken package.

## Testing

`test/test_helper.exs` runs core's versioned migrations, then this module's, and
excludes `:integration` when PostgreSQL isn't reachable.

- `PhoenixKitWebAnalytics.DataCase` — sandbox + settings-cache reset +
  `insert_event/1`, `enable_tracking/1`, `days_ago/1`, `hours_ago/1`, and
  `ActivityLogAssertions`
- `PhoenixKitWebAnalytics.LiveCase` — the test endpoint/router for LiveView and
  controller tests
- `PhoenixKitWebAnalytics.Test.TrackedLive` at `/shop` — a host page mounted
  with the LiveView hook (give the conn `put_connect_info` for
  `:peer_data`/`:user_agent`)

**The settings cache lives outside the sandbox transaction.** Both cases clear
it in `setup`; a test that writes a setting must `clear_settings_cache/0` before
reading it back, or it will see the stale value.

**Hits are written inline in tests** (`config :phoenix_kit_web_analytics,
async_tracking: false` in `config/test.exs`), so a plug request, a beacon POST
or a LiveView click can be asserted on in the database directly.
`LivePresence`, `Alerts`, `ReportCache`, `BotSignals` and `InternalTraffic`
aren't started by the test helper — use `start_supervised!/1` where a test
needs them. `config/test.exs` also turns the report cache off
(`report_cache_ms: 0`), and the presence reconnect grace and supersede
windows to 0; tests of those set them explicitly. `LiveCase.fake_scope/1`
builds a scope core's own role checks read (`roles:` / `held_roles:` as
`:owner`-style keys or names).

**`mix.lock` reflects the Hex pin.** Running `mix deps.get` with
`PHOENIX_KIT_PATH` set can rewrite it for local core's transitive deps — don't
commit that.

## Critical Conventions

- **Module key**: `"web_analytics"` — consistent across every callback
- **Tab IDs**: prefixed `:admin_web_analytics`
- **URL paths**: hyphens, not underscores (`web-analytics`)
- **Navigation**: always `PhoenixKitWebAnalytics.Paths`, never a hardcoded path
- **Schemas**: `@primary_key {:uuid, UUIDv7, autogenerate: true}` +
  `use PhoenixKit.SchemaPrefix` (guarded by
  `test/schema_prefix_conformance_test.exs`)
- **Routes**: declared in `routes.ex` (both localized and non-localized, unique
  `:as` names). Never hand-register these in a host router — PhoenixKit injects
  them into its own `live_session :phoenix_kit_admin`.
- The collection endpoints pipe through `:phoenix_kit_api`, not `:browser` —
  `sendBeacon` cannot carry a CSRF token.

## Versioning & Releases

Version lives in **three** places: `mix.exs` (`@version`),
`lib/phoenix_kit_web_analytics.ex` (`@version` / `version/0`), and the version
test in `test/phoenix_kit_web_analytics_test.exs`.

1. Update all three
2. Add a `CHANGELOG.md` entry
3. `mix precommit` — zero warnings/errors
4. Commit: `"Bump version to x.y.z"`
5. Push to main and **verify the push succeeded** before tagging
6. `git tag vx.y.z && git push origin vx.y.z` (`v`-prefixed; bare tags in the
   history predate the switch)
7. `gh release create vx.y.z --title "vx.y.z - YYYY-MM-DD" --notes "…"`

Never tag before everything is committed and pushed — tags are immutable
pointers.

### Commit Message Rules

Start with an action verb: `Add`, `Update`, `Fix`, `Remove`, `Merge`.

## Pull Requests and reviews

Severity levels: `BUG - CRITICAL`, `BUG - HIGH`, `BUG - MEDIUM`,
`IMPROVEMENT - HIGH`, `IMPROVEMENT - MEDIUM`, `NITPICK`. The layout follows
core's (`phoenix_kit/AGENTS.md`, "dev_docs"); `dev_docs/README.md` has the
same table.

| What you are writing | Where it goes |
|---|---|
| A review of one pull request | `dev_docs/pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
| A release review (everything since the last release, before the next) | `dev_docs/release_reviews/{version}/{AGENT}_REVIEW.md` |
| Any other review (direct commits, a batch of merges, a topic, a week) | `dev_docs/reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |
| A handoff, or a bug report or spec sent by a host or another module | `dev_docs/handoffs/{YYYY-MM-DD}-{topic}.md` |
| The design of a change | `dev_docs/plans/{YYYY-MM-DD}-{topic}.md` |
| The diagnosis of one bug | `dev_docs/investigations/{YYYY-MM-DD}-{topic}.md` |
| A pattern checked across the codebase | `dev_docs/audits/{YYYY-MM-DD}-{topic}-audit.md` |
| How a part of the module works, for contributors | `dev_docs/guides/{YYYY-MM-DD}-{topic}.md` |

- ⚠️ **`dev_docs/pull_requests/` holds pull requests only.** Every folder in
  it starts with a real PR number. A review of anything that is not one PR
  goes to `release_reviews/` or `reviews/`. A review of several PRs at once
  writes one file per PR under `pull_requests/` and its summary under
  `reviews/` (as `reviews/2026-10-07-ad-click-ids-and-client-ip/` does for
  PRs #3 and #4).
- **Only `pull_requests/` has a `{year}/` level.** `release_reviews/` is by
  version, without the tag's `v` (`0.13.0`), `reviews/` by the day of the
  review and a topic.
- **A release review is filed under the version it is for** — the release it
  prepares, not the one it starts from (the review of `v0.12.0..HEAD` made
  for 0.13.0 is `release_reviews/0.13.0/`). The folder is made by the first
  review and shared by every agent reviewing that release.
- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`,
  …) and never edits another agent's. A second review of the same thing by
  the same agent is a new section in its own file, or a file with the date in
  its name (`CODEX_REVIEW_2026-11-21.md`).
- **A review is written to its file, not only said in the chat.** A review
  that fixed things names the commits.
- **Nothing is kept directly in `dev_docs/`** except `README.md` and
  `todos.md`. A note that fits no folder is a handoff.
- **Moving a document:** `git mv` it, then fix the links to it (`git grep`
  the old path; reviews link each other with relative paths).
- `dev_docs/` is never published: the package is `lib priv .formatter.exs
  mix.exs README.md CHANGELOG.md LICENSE` (`package/0`).
