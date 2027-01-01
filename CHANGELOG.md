# Changelog

All notable changes to this project are documented here. This project follows
[Semantic Versioning](https://semver.org/).

## 0.15.0 - 2027-01-01

No migration. **Requires PhoenixKit core 3.15.0 or later** (the floor was
3.14.1): update both together, `mix deps.update phoenix_kit
phoenix_kit_web_analytics`.

### Changed

- **Times are in the viewer's time zone**, written in the site's date and time
  format: Sessions, Right now, a visit's page, Events, Bots, Rate limits and
  the oldest event in Settings. They were UTC. Report periods, chart days and
  daily totals are still UTC days, so an event near midnight can show under
  the neighbouring day.
- The Events feed shows the date of an event that isn't from today.
- The trend chart, the stat tiles, the "Newer" / "Older" pager, the tabs on
  Bots and Right now and the tables on Bots are drawn with core's components.
  The (i) of a tile is now before its label, and a pager with no further page
  shows the button disabled instead of hiding it.
- On a narrow screen the Bots tables drop their least important columns; a
  visitor's score and reasons always stay.
- Settings → **Traffic left out** is the new name of the section that holds
  the site's own people and hosting networks. "Leave out hosting networks"
  says when nothing can be marked yet: no networks configured, or no
  `geo_resolver` to tell a visit's network.
- PhoenixKit core requirement raised to `>= 3.15.0 and < 4.0.0`.

### Fixed

- **`mix phoenix_kit.update` no longer takes an unreadable database for a
  missing install.** A failed read of the installed version, or a database
  role without rights on the table, counted as "not installed" and got a
  migration from version 1, whose rollback drops the tables. A failed read is
  now reported as an error, and the table is found whatever the role's rights.
- A refused Settings save names each field exactly as the form labels it, with
  the reason after it.

## 0.14.0 - 2026-12-28

No migration. **Requires PhoenixKit core 3.14.1 or later** (the floor was
3.13.0): update both together, `mix deps.update phoenix_kit
phoenix_kit_web_analytics`.

**Before you upgrade:**

- **Old data is no longer deleted unless you ask for it.** Automatic deletion
  is now a switch, off on every install, upgraded ones included, whatever ages
  are stored. To keep deleting old events, profiles and recordings, tick
  Settings → Collection → **Delete old data automatically**. Until then the
  tables grow. "Roll up & prune now" still deletes by the ages set.
- **The default path exclusions cover whole sections, not prefixes**: `/admin`
  and `/admin/*` instead of `/admin*`, and the same for `/dev`, `/phoenix` and
  `/live`. On an install that never saved the field, pages such as
  `/developers` or `/livestream` start being counted.
- **Custom events sent to the public endpoint are now limited**, together with
  the client script's clicks, scroll reports and exits: 60 a minute per
  visitor, 360 per address (`client_hits_per_minute`).
- **Alert texts no longer name the page, the campaign or a client-sent event
  name.** They are on the linked visit.

### Added

- **`track_event/2` from a LiveView**: pass `%{socket: socket}` and the event
  joins the visit, with the page's host and path, the signed-in user and the
  visitor's consent answer. Nothing is stored on a socket the hook didn't run
  on.
- **Marking bots by hand** (`PhoenixKitWebAnalytics.Bots`): `mark/3` flags
  stored visits as a bot's under a reason you choose and rebuilds the days'
  rollups, `unmark/3` takes it back, and `judge_no_js/3` runs the
  no-JavaScript judgement over a past period. All take `dry_run: true` to
  count what they would change without changing it; a run that changes
  something writes an activity entry, a dry run none.
- **A site's own bot reasons are counted by name** on the Bots page and in the
  daily bot rollup (up to 20 per site and day; the rest count as "other").
- **Hosting networks** (`PhoenixKitWebAnalytics.Hosting`): name them by ASN
  (`hosting_asns`), by a function (`hosting_asn?`) or let the geo resolver
  decide (`hosting_from_resolver`), and their visits are marked and left out
  of the statistics (`web_analytics_exclude_datacenter`, on by default). Never
  blocked, and still counted as bots when a bot rule judged them. Nothing is
  marked until one of the three is configured.
- **No-JavaScript judgement for pages without LiveView**: `plug
  PhoenixKitWebAnalytics.Plug, client_script: true` declares that every page
  loads the client script. A visitor whose blocker stops the script is then
  judged a bot too; see the README before switching it on.
- `web_analytics_recording_retention_days` accepts `0`: keep recordings.
- Settings shows how far the daily rollup has got, and when it is behind.
- `rollup_timeout`, `rollup_budget_ms` and `rollup_checkpoint_ms` in the app
  config.

### Changed

- The no-JavaScript judgement never flags a signed-in visitor's visit, and
  every hourly pass lifts the flag from visits whose visitor has shown
  JavaScript since.
- "Own traffic" on reports is now **Flagged traffic**: it covers hosting
  networks too.
- An emptied exclusion, ignored-events or event-values field now means "none"
  instead of going back to the default.
- Settings refuses a blocked-networks list that covers your own address, and a
  form opened before someone else's save no longer puts the old values back.
- The trend chart can be read with a keyboard and a screen reader.
- The Console's report item is called "Web Analytics reports", and its figures
  use the Overview's names.
- A finished day is rolled up again for five hours after it ends (was three),
  so late bot verdicts reach it.
- JSON goes through Elixir's built-in `JSON` module instead of Jason.
- PhoenixKit core requirement raised to `>= 3.14.1 and < 4.0.0`.

### Fixed

- The hourly pass lost its rollup progress when it was cut off, and one failed
  step stopped all the later ones. Progress is saved as it goes, and each step
  fails on its own.
- A slow day's rollup was cut off at the database pool's 15 seconds.
- A leave that arrived late pulled the visitor's next hits back into an old
  visit, and a page opened in a background tab could file its leave under the
  wrong visit.
- Two tabs of one page closed together recorded only one exit.
- "Right now" could end its list early when a few busy visits filled it.
- The site filter stayed hidden, and couldn't be cleared, when the period had
  only one site.
- A sign-up alert could be sent twice on an install with a database prefix.
- A LiveView rendered from a controller, outside the router, no longer fails
  when the hook is attached.
- An oversized report body without a declared length is dropped.
- The visitor notice names the ad platform's click identifier, and says data
  is kept until you delete it while automatic deletion is off.

## 0.13.0 - 2026-12-20

No migration. **Requires PhoenixKit core 3.13.0 or later** (the floor was
3.11.0), the first with the PhoenixKit Console: update both together,
`mix deps.update phoenix_kit phoenix_kit_web_analytics`.

### Added

- **What Web Analytics shares with a PhoenixKit Console** (`console_items/0`,
  read by core 3.13's Settings → Console). Visitors right now, page views
  today, a 7-day summary, 30 days of visitors and page views per day, and the
  top 10 pages and referrers of the last 7 days. Each is business data, names
  no person, and is off until the site's administrator switches it on.
- **The Overview as a console report** ("Reports", a `:report` item): a
  console asks for it while someone looks, for any period the Overview offers
  (a custom range at most two years long), and gets the Overview's own
  numbers as JSON. A console with this module installed draws it with the
  Overview's components (`console_renderers/0`,
  `PhoenixKitWebAnalytics.ConsoleReport`); one without it draws a short plain
  summary carried in the same answer.

### Changed

- **The Overview's trend chart** has a vertical scale in round steps with
  gridlines, and hovering anywhere over a column, an empty day included,
  shows its date and figure at once. It is drawn with plain HTML bars instead
  of core's SVG `bar_chart`, whose tooltip came only after the browser's delay
  and only over a bar. Still server-rendered, no JavaScript.
- The bars behind the rows of the breakdown cards sit behind the label only,
  never under the numbers.
- PhoenixKit core requirement raised to `>= 3.13.0 and < 4.0.0`.

### Fixed

- `mix precommit` builds the docs with `--warnings-as-errors`, so a broken
  reference fails there and not during `mix hex.publish`.

## 0.12.0 - 2026-12-06

No migration. **Requires PhoenixKit core 3.11.0 or later** (the floor was
3.5.0): update both together, `mix deps.update phoenix_kit
phoenix_kit_web_analytics`.

### Added

- **A 14-day period and a custom date range** on Overview, Sessions, Pages,
  Acquisition, Technology and Events. A custom range's first and last day
  are picked in two date fields (core's `date_input`), both included, and
  kept in the URL (`?period=custom&from=2026-03-01&to=2026-03-10`), so a
  bookmark shows the same days tomorrow. Its days are UTC days, like every
  other period's. Choosing "Custom range" starts from the days the page was
  showing (from "All time", from the last week). A range longer than 92 days
  is charted by month, from the first month with data. Drill-down links, the
  Pages path filter and the Visits pager keep the range, and the Overview
  compares it with the same number of days before it.
- `Reports.filter/1` takes `from:` / `to:` for the `"custom"` period (a
  `Date`, `DateTime`, `NaiveDateTime` or ISO 8601 string), and the new
  `Reports.custom_range/3` and `Reports.filter_dates/1` read and show one.
  The days come from a URL anyone can edit, so every input gives a range: a
  missing or unreadable last day is today, a missing first day is six days
  before the last, a reversed pair is swapped, and both are kept between
  2000-01-01 and today. `Reports.bucket_for/1` also takes the filter, which
  is how a custom range is charted by its length.

### Changed

- The monthly chart of "All time" starts at the first month with page views
  that match the filter, instead of the oldest event or rollup of any kind
  in the database (traffic on another path or site, or bot traffic, could
  add years of empty bars).
- "Show everyone" on the Visits page keeps the page's path, own-traffic and
  bot switches, not only the period and site.
- PhoenixKit core requirement raised to `>= 3.11.0 and < 4.0.0`.

## 0.11.0 - 2026-11-29

**Schema V11 — run `mix phoenix_kit.update`.** Requires PhoenixKit core
3.5.0 or later.

### Added

- **Bot traffic you can look at.** A bot that declares itself keeps a short,
  fixed name on its rows (`metadata["bot_name"]`: `"Googlebot"`, `"GPTBot"`,
  `"ChatGPT-User"`, `"ClaudeBot"`, … or the classifier's marker such as
  `"curl"` for an unknown product) — never its User-Agent, a URL or an
  address (`UserAgent.bot_name/1`).
- **"Judged automated"** on the Overview (a line under the numbers), the
  Bots page (a card per rule and per bot name) and Technology (a Bots card
  while the Bots switch is on): how many visits each rule — says it is a
  bot, never ran JavaScript, browser under automation, speed, browser
  prefetch, or a `bot:` reason your own code passed — took out of the
  reports, with a total that counts a visit two rules judged once
  (`Reports.automated/1`).
- **Schema V11: `phoenix_kit_web_analytics_daily_bots`**, a daily rollup of
  bot traffic per site, rule and bot name, so those numbers outlive the raw
  events (`Schemas.DailyBot`, `RollupReader.bots/1`). The migration resets
  the rollup watermark, so the next retention pass rolls up again every day
  still in raw events. A day already rolled up is kept as it is when it lies
  past the retention horizon or its raw events now count fewer than its
  stored totals, and such a day gets no bot rows: bot history starts at V11
  for days that were already being pruned.
- **A ceiling for the client script's clicks, scroll reports and exits** on
  the public endpoint: 60 a minute per visitor and 6× that per address by
  default (`config :phoenix_kit_web_analytics, client_hits_per_minute: n`;
  `0` or `false` turns it off, anything else invalid falls back to the
  default with one warning). Page views and custom events are not limited.
  The Settings page states the ceiling next to the client-script switch.
- **The endpoint form of the plug (opt-in).** `plug PhoenixKitWebAnalytics.Plug`
  in `endpoint.ex` with `include_paths:`, `exclude_paths:`, `api: :inherit |
  false` and `default_excludes:` (LiveDashboard, live reload and the usual
  health checks) counts pages no router pipeline covers. With the
  pipeline's copy kept, the first copy to see a request decides it and the
  other only writes the session notes the LiveView hook reads; a request
  outside a copy's scope passes to the next one. Consent is read once the
  router has loaded the session and assigns. Keep the pipeline's copy on any
  site with LiveView pages.
- **Fewer client-script requests.** A page on which nothing can be recorded
  or measured says so in a `Server-Timing: pk-analytics;desc="quiet"` entry,
  and the client script then skips `GET …/recording`. Only on successful
  HTML page views with `private` or `no-store` caching; a CDN that caches
  HTML whatever its headers say needs a purge after recording or device
  measurements are switched on. The script reads it once per document.
- A debug log line naming the rule whenever a hit is dropped as a bot (the
  path without its query string), so a headless test that records nothing
  explains itself.
- `csp_inline_tags_test.exs` fails on an inline `<script>`/`<style>` without
  the nonce and on any inline event handler in `lib/` or the module's JS. The
  module had none besides the beacon.

### Changed

- **`<.beacon />` carries the page's Content-Security-Policy nonce by
  itself.** Under a host policy that allows inline scripts by nonce
  (`script-src 'self' 'nonce-…'`) the tag reads the nonce PhoenixKit core
  holds for the page (`config :phoenix_kit, csp_nonce_assign_key:`, on a core
  that has `PhoenixKitWeb.CSP`; on an older core nothing changes). A `nonce`
  passed by hand still wins, and `nonce={false}` renders the tag with none,
  for a page that is cached and served to everyone: a nonce belongs to one
  response, so allow the script by its hash there.
- The documented way to call `phoenixKitAnalytics(…)` from a page is a
  listener in the site's own JavaScript; an inline `onclick` is blocked by a
  nonce policy.
- A custom event's props (or a host's metadata) can no longer set the
  `"bot"` reason or `"bot_name"` a row is counted under; only the
  collector's verdict does.
- Locked dependencies refreshed (`phoenix_kit` 3.10.0, `db_connection`
  2.10.3 for EEF-CVE-2026-133555, `ex_aws` 2.8.2, `ex_aws_s3` 2.6.1);
  `mix hex.audit` reports no advisories.

## 0.10.1 - 2026-11-23

No migrations. Requires PhoenixKit core 3.5.0 or later.

### Fixed

- **The Overview dashboard no longer crashes when the previous period's
  bounce rate is 0.0.** A previous period whose visits all reached a second
  page reports `0.0` — a float — and `Components.delta/2` treated only the
  integer `0` as "no comparison", so the bounce card's delta divided by `0.0`
  and raised `ArithmeticError` while rendering.

### Changed

- **The bounce-rate card's period-over-period change is shown in percentage
  points** (`+4.0 pp`, not `+10%`), and a previous period at `0.0%` counts as
  a real baseline: `0.0% → 42.5%` now shows `+42.5 pp` instead of no badge
  (`Components.delta_pp/2`, the tile's `delta_unit={:pp}`).
- Locked dependencies refreshed (`phoenix_kit` 3.7.0, `phoenix` 1.8.17,
  `phoenix_live_view` 1.2.15, `postgrex` 0.23.0, `bandit` 1.15.0,
  `hammer` 7.6.0); `mix hex.audit` reports no advisories on the new lock.

## 0.10.0 - 2026-11-15

No migrations. Requires PhoenixKit core 3.5.0 or later.

### Added

- **The visitor in your own code.** `PhoenixKitWebAnalytics.visitor/1`
  returns the request's visitor as the module counts it — `%{visitor_id, ip,
  network, prefetch?}`, the same ID the request's page view is stored under
  — and `put_visitor/1` keeps it in `conn.private` for the rest of the
  request. It never creates the salt and stores nothing (`RequestVisitor`).
- **Rate limits (opt-in).** `PhoenixKitWebAnalytics.RateLimit.Plug` with
  rules in the router, counted per visitor **and** per network on core's
  Hammer counters, and `RateLimit.charge/3` / `check/3` for work that is
  expensive only sometimes. Internal networks, staff, local development and
  a bypass token from app config are never limited. A `429` with
  `retry-after` and `ratelimit-*` headers, JSON or HTML, or the host's own
  `on_deny:`. Settings: `web_analytics_rate_limit` (`on` / `log_only` /
  `off`) and `web_analytics_blocked_networks_secret` (answered `403`). A new
  **Rate limits** admin page shows the rules, this node's counts and the
  latest refusals — all in memory, nothing in the database. Telemetry:
  `[:phoenix_kit_web_analytics, :rate_limit, :deny | :block]`.
- **API requests (off by default).** Paths listed in
  `web_analytics_track_api_paths` are recorded as `"api"` events — method,
  path, 2xx–4xx status — and shown on the Events page
  (`Reports.api_requests/2`). They are never page views and never part of
  a visit: no visitor, visit, bounce, entry/exit or "right now" number
  changes. Capped at 60 a minute per visitor and 240 per network
  (`api_events_per_minute`). The tracking plug must be in the API routes'
  pipeline.
- **A client-address check.** The plug samples the last 200 page views in
  memory (booleans and a keyed hash, never an address), and Settings warns
  when every visitor looks like one internal address — a reverse proxy
  that doesn't append `X-Forwarded-For` — or one public one.
  `PhoenixKitWebAnalytics.ip_health/0`.

### Changed

- Core pin raised to `>= 3.5.0 and < 4.0.0`, the ecosystem-wide minimum;
  the feature detection for older cores is gone.
- An unactivated Speculation-Rules prerender records nothing on its
  LiveView socket (no presence, interaction, patch or leave) until a
  connect after activation.
- With header storage on, the rate-limit bypass header's value (default
  `x-rate-limit-bypass`, or the configured `bypass_header`) is never kept.
- Locked dependencies refreshed (`phoenix_kit` 3.6.0).

### Fixed

- `RateLimit.charge/3` with a visitor map whose `visitor_id` is `nil` (no
  salt yet) counted every visitor of a network against one per-visitor
  limit; it is now counted by its network alone.
- A malformed rule in `config :phoenix_kit_web_analytics, :rate_limit,
  rules:` made every configured rule unknown to `charge/3`, silently; it now
  skips only itself, with its own warning. That warning no longer says the
  request was allowed, and it no longer silences a real counter failure.
- A settings read that fails kept rate limits on but dropped the networks
  in `config :phoenix_kit_web_analytics, internal_networks:`, so an office
  listed only there could be limited. Those networks still exempt. The
  blocklist, which lives only in settings, stays empty.
- `charge/3` spent a visitor's remaining allowance on a cost that did not
  fit, so a smaller charge in the same window was then refused. Both
  buckets are checked before either is charged.

## 0.9.0 - 2026-10-27

### Changed

- **Core pin widened to accept core 3.x** (ceiling `< 4.0.0`; the floor is unchanged).

## 0.8.0 - 2026-10-24

No migrations. On a multi-language install, PhoenixKit's admin pages in a
language other than the default were being tracked; see Fixed.

### Added

- **Internal networks in Settings.** A new **Leave out internal networks**
  field (`web_analytics_internal_networks_secret`) takes one address or CIDR
  network per line, IPv4 or IPv6, and adds them to the app config's
  `internal_networks`; both lists count. Every line must parse, and a network
  wider than `/8` (IPv4) or `/16` (IPv6) is refused, as is a zone id or a
  prefix that isn't plain digits. The key carries `secret`, so core leaves the
  value out of the activity log, settings history and change broadcast. A
  failed write is logged without the value. The list is read with the hit's
  other settings in one cached read.
- **More bots posing as browsers are caught.** A new `stale_browser` bot reason
  (weight 20, so it counts only together with another reason) covers Chrome,
  Edge and Firefox about two years behind the current release, and Safari
  before 16. The `:browser_versions_as_of` config pins the judging day for test
  fixtures. New User-Agent markers: GoogleOther, Google-InspectionTool,
  heritrix, RootEvidence, Playwright, Puppeteer, Selenium, `k6/` at the start
  of the string, and a bare `Mozilla/5.0` with no platform.
- **A warning for tracked LiveView pages that don't run `LiveHook`.**
  Settings and the dashboard list each live_session with unhooked pages, and
  how to hook it (your own live_session, PhoenixKit's through `config
  :phoenix_kit, extra_live_session_on_mount`, a library's `on_mount:`, or
  wrapping a bare `live` route). New `LiveHook.coverage/1` and
  `LiveHook.runs_in?/1`.
- Ukrainian (uk) translations, alongside en, et and ru.

### Changed

- `Retention.rollup_day/1` drops a site's `daily_stats` row for a day once
  every raw hit of that site that day is marked (a bot found later, or your own
  traffic), instead of keeping the old counts. A site whose raw events were
  pruned keeps its rollup.
- Locked dependencies refreshed (`phoenix_kit` 2.64.1).

### Fixed

- `web_analytics_exclude_paths` also matches past a leading locale segment, so
  `/admin*` leaves out `/et/admin/...`. Before this, localized admin page
  views, live navigation, clicks, beacons and recordings were tracked. The
  plug, hook, beacon, recordings, alert path filters and `LiveHook.coverage/1`
  use the same matcher. A first segment shaped like a locale but not one
  (`/faq/admin`) is matched the same way.
- Re-running `Retention.rollup_day/1` after pruning no longer erases a pruned
  site's page, acquisition and technology breakdowns (`daily_dims`).

## 0.7.0 - 2026-10-13

Requires `mix phoenix_kit.update` (migrations V09 and V10).

### Added

- **What is kept about who a visitor is, one setting at a time.** New
  `web_analytics_store_ip` (`off` / `truncated` / `full`), `_store_user_agent`,
  `_store_headers`, `_store_network` and `_store_signals`, all off by default,
  write to one `visitor_profiles` row per visitor ID (never to an event row).
  Credential headers are never kept; rows go with the raw events' retention.
  `Profiles.forget/1` takes stored data back, and `Admin.forget_profiles/2`
  does the same with an activity-log entry, also available from Settings.
- **Visitor ID rotation** (`web_analytics_visitor_rotation`): `daily` (default),
  `weekly`, `monthly` or `never`. Report visitors count daily uniques under
  every rotation; longer IDs let the visit list identify returning visits.
- **A bot score with reasons**, and a **Bots** page that ranks profiles and
  groups them by network, subnet, address, device or User-Agent. The score is
  evidence only: nothing is dropped or blocked because of it.
- **Device measurements** from the client script (screen, time zone, graphics,
  canvas, audio, fonts …) and a salted device hash, when `store_signals` is on.
- **Consent rules per kind of collection** (`web_analytics_consent_*`: `always`,
  `consent`, `unless_objected` for visits, visitor details, device measurements
  and recordings). Answers come from the Legal module's banner or a host
  `consent_source`; a failing source reads as a refusal. Live pages follow a
  note the plug leaves in the session. `web_analytics_without_consent:
  anonymous` counts a view with no visitor. `track_event/2` and
  `track_pageview/1` take `conn:`.
- `PhoenixKitWebAnalytics.data_collection/0` declares what is collected to the
  Legal module's banner and policy.

### Fixed

- The test suite's LiveView page tests used a `/en/admin/...` base that
  `phoenix_kit` 2.62 no longer emits (primary locale is prefixless).
- Raw and rolled-up reports now agree under every visitor-ID rotation,
  including visitor counts, exit visitors and monthly trends. Visit totals,
  bounce rate and average length consistently use daily portions of visits
  spanning midnight; visit timelines still show the full visit.
- Profile erasure removes address and User-Agent copies from request headers,
  changes data and derived scores atomically, and preserves unrelated bot
  evidence. Host-supplied header maps also enforce credential redaction,
  address-storage rules and query stripping.
- Incomplete device reports retain earlier measurements and compute the
  device hash and score from the merged data in the same transaction.
- Consent-rule and category changes apply to open LiveViews and delayed
  leaves. Visitor answer changes still require a full HTTP page load; Legal
  reloads on withdrawal by default, and host consent tools must do so too.

## 0.6.1 - 2026-10-10

### Fixed

- **Chrome's speculative prefetch no longer shows up as a visit, and the
  visitor it was fetched for is counted.** A request marked `Sec-Purpose:
  prefetch…` / `Purpose: prefetch` is stored flagged `"prefetch"` (visible
  under the reports' **Bots** switch, whatever **Record bot traffic** says),
  as its own visitor, so a prerender sent from a person's own browser neither
  starts nor joins their visit. A `<link rel=prefetch>` is still a page view.
- **A LiveView page served from Chrome's prefetch cache is counted.** The
  click makes no request, so the hook counts the first connect when the host
  sends the `nav_delivery` / `prerendered` / `prerendering` / `doc_referrer`
  connect params (snippet in `PhoenixKitWebAnalytics.LiveHook` and the
  README's Installation step 5). It counts as JavaScript evidence for the
  "no JavaScript" bot judgement.
- The client script holds its reports and session recording of a prerendered
  page until it is shown, so a page nobody opened sends nothing.
- The visit page says why a prefetch is flagged (en/et/ru).
- Staff-network expiry now follows every local staff sighting, while broadcasts
  keep their existing interval. Shortening the timeout no longer forgets a
  network with recent local activity. Concurrent sightings keep the newest time.
- LiveView navigation updates the open page's signed-in user, so the live list
  and the new page's leave use its current identity.
- HexDocs source links use the repository's `v`-prefixed tags; documentation no
  longer links to hidden modules or a removed historical function.

### Changed

- `AGENTS.md` records the prefetch rules.

## 0.6.0 - 2026-10-07

### ⚠️ Upgrade

- **Run `mix phoenix_kit.update`** — migration V08 adds `traffic_flags
  smallint NOT NULL DEFAULT 0` to the events table (a catalogue change, no
  table rewrite, no index, no backfill).
- **Rows stored before the upgrade are not marked.** Own traffic from before
  it stays in the reports, and in the rollups of the days already rolled up.
- **Your own traffic is now left out by default** — from every report, the
  rollups, "Right now", alerts and recordings — so the numbers drop by your
  team's visits from the day of the deploy. Each kind has a **Leave out**
  switch in Settings.
- **Visits before a staff member shows up are not marked afterwards.** A visit
  becomes a staff member's whole once they sign in during it, but earlier
  visits from the same address are not: no address is stored to match them.
- **Staff networks behind NAT.** A staff sign-in marks its network (an IPv4
  address, an IPv6 /64) for 24 hours by default; behind a mobile network,
  carrier-grade NAT or an office gateway, that leaves out everyone sharing
  the address. Count them back in, or set `web_analytics_admin_network_hours`
  to `0`.
- **Recording chunks stored before a visit was marked stay**; the visit is
  recorded no further from the moment it is.
- **A report counting any own traffic in reads raw events** (as bot traffic
  always has): the rollups hold only unmarked traffic, so days older than the
  raw-event retention show no data in that view.
- **Known limit:** a visit marked mid-way has its earlier hits marked too; if
  they fall on a day already rolled up for good (more than three hours after
  it ended), that day's rollup still counts them, so for that day a report
  leaving own traffic out (rollups) and one counting it in (raw) can differ
  by those hits.

### Added

- **Your own traffic, marked and left out** (`PhoenixKitWebAnalytics.TrafficFlags`,
  `PhoenixKitWebAnalytics.InternalTraffic`). Three marks, stored as bits on
  each event — never the address behind them:
  - **Internal network** — the address is in
    `config :phoenix_kit_web_analytics, internal_networks: [...]` (CIDR,
    IPv4/IPv6; app config, not a setting, so your addresses never reach the
    activity log). Settings shows how many are configured.
  - **Site staff** — the signed-in user holds a role in
    `web_analytics_internal_roles` (Owner, Admin by default; an emptied
    field is stored as `-`, no one), by the roles they really hold. A hit naming only a user is judged by a 5-minute cache
    of their roles, filled off the hit's path.
  - **Staff network** — the address's network had a staff sign-in (from
    core's session broadcast and the token's address) or a staff request (any
    path, excluded ones included — read as the response is sent, so the
    plug's place in the pipeline doesn't matter) within
    `web_analytics_admin_network_hours`, judged by the hours set at the time;
    in memory only, shared between nodes when new. Private and loopback
    addresses are never taken.
- A visit is marked whole: later hits inherit its marks, and a mark that
  first appears mid-visit is written back to its earlier hits, in the same
  transaction and under the same lock as the hit.
- Settings: a **Leave out** switch per mark (all on), the staff roles, the
  staff-network hours, and a note on NAT.
- Reports: **Own traffic** and **Bots** switches next to the period, kept in
  the URL; either reads raw events, with a note that days past the
  raw-event retention have no data there. The visit page names a visit's
  marks.
- "Right now" leaves out open pages and recent visits with a left-out mark.

### Changed

- Rollups hold only unmarked, non-bot traffic (the watermark is not reset:
  days already rolled up keep what they had).
- `Reports.filter/1` takes `flagged:` and carries the mask it leaves out
  (`excluded_flags`), so a cached report is keyed by it; `recent_sessions/2`
  takes `bots:` and `excluded_flags:` (bots were hard-coded out).
- Alerts and recordings skip marked traffic.
- The plug ignores requests with an `x-tidewave-diagnostic` header: Tidewave
  re-fetches each page after a live navigation in development, which counted
  every navigation twice.

### Fixed

- The Visits list's **Older** / **Newer** links dropped the Own traffic and
  Bots switches (and the page filter), so paging quietly switched them off;
  they now carry the whole filter.
- The test helper `LiveCase.fake_scope/1` built a scope whose roles core's
  own checks couldn't read (`Scope.owner?/1` was false for an "owner"); it
  now stores role names as core does.

## 0.5.0 - 2026-10-07

### ⚠️ Upgrade

- **Add `:x_headers` to the LiveView socket's `connect_info` first, then
  deploy** — on both transports:
  `connect_info: [:peer_data, :x_headers, :user_agent, session: @session_options]`.
  Without it, a socket whose peer is a private or loopback address — a
  reverse proxy, a container network, a LAN, `localhost` in development — can
  no longer name its visitor, and the hook records nothing for it (no live
  navigation, interaction or "Right now" entry) instead of recording the
  peer as the visitor. Settings warns while that happens, and the "no
  JavaScript" bot check pauses while such skips are at least 5 % of a node's
  live visits in the last 24 hours. The skip count lives in memory, so after
  a restart the node that runs the check leaves alone every visit that
  started before it had been up for 30 minutes.
- **`X-Forwarded-For` from a private or loopback peer is now trusted with no
  configuration, and its LAST entry is taken** — the one the proxy appended,
  as PhoenixKit core reads it for a login; `X-Real-IP` only when there is no
  readable `X-Forwarded-For`. Before, the FIRST entry was read, and only with
  `trust_x_forwarded_for: true`. The proxy must therefore set or append
  `X-Forwarded-For` itself: one that only sets `X-Real-IP` (nginx with just
  `proxy_set_header X-Real-IP`) passes a visitor's own header through, and
  the visitor can name any address. The same holds on an intranet where
  visitors have private addresses and reach the app directly.
- **Had `trust_x_forwarded_for: true` behind a CDN or a proxy with a public
  address** (a CDN in front of the origin)? Add a `RemoteIp` plug
  ([`remote_ip`](https://hex.pm/packages/remote_ip)) before
  `PhoenixKitWebAnalytics.Plug`: a public peer's headers are ignored now, so
  without it every visitor is one of the CDN's addresses. Behind a chain (a
  CDN in front of a load balancer) the last entry is the CDN's, so `RemoteIp`
  is needed there as well.
- **LiveView behind a CDN and a load balancer:** `RemoteIp` fixes the plug
  but not the socket, which reads `:x_headers` by the rule above and sees
  the CDN's edge. Page load and live connection then hash to different
  visitors, and every LiveView visit is flagged a "no JavaScript" bot after
  30 minutes. On such a site switch **Spot bots by behaviour** off
  (`web_analytics_detect_bots`). With `trust_x_forwarded_for: true` and
  `:x_headers`, 0.4.0 read the first entry for both and didn't have this
  problem.
- **Expect more visitors and fewer bots from the day of the deploy.** Behind a
  proxy every visitor used to hash to the proxy's address: visitors sharing a
  browser were merged into one, and the merged "visitor" was often flagged
  `rate` (too many page views a minute). Visits recorded before the deploy are
  not recounted.

### Fixed

- **Behind a reverse proxy every visitor was the proxy.** The plug, the beacon
  and the LiveView hook read the client address by core's rule
  (`PhoenixKit.Utils.IpAddress.client_address/1` /
  `client_address_from_socket/1`, whose answer is taken for a public peer):
  behind a private or loopback peer, the last `X-Forwarded-For` entry across
  all its lines, then `X-Real-IP`. The headers are read by the module itself
  there, because a core that can't parse a port (2.55 and earlier) passes
  over such an `X-Forwarded-For` and answers with `X-Real-IP`, which a
  visitor can send. A port the proxy appended is dropped from `a.b.c.d:port`
  and `[v6]:port` (Caddy's `{remote}`); a bare IPv6 address is never cut
  (`2001:db8::1:443` is an address). `::ffff:a.b.c.d` is read as IPv4. A
  public peer is the visitor and its forwarded headers are ignored.

### Changed

- The `connect_info` snippets (README, Settings, `LiveHook` docs) list
  `:x_headers`. The README has a "Behind a reverse proxy" section, including
  the proxy-side fix for Caddy (`{remote_host}`, or no `header_up` at all).

### Deprecated

- `config :phoenix_kit_web_analytics, trust_x_forwarded_for:` has no effect.
  `true` is warned about once as the module starts; `false` is ignored.

## 0.4.0 - 2026-10-07

### ⚠️ Upgrade

- **Run `mix phoenix_kit.update` in the host** — migration V07 adds two
  nullable columns to `phoenix_kit_web_analytics_events` and two partial
  indexes. On a large events table, build the indexes `CONCURRENTLY` first (see
  the `PhoenixKitWebAnalytics.Migrations` docs) and the migration skips them.
- Rows written before the upgrade are not reclassified: earlier ad visits keep
  the channel they were recorded under ("direct", or "organic" when Google's
  Referer came along). An alert channel filter that leaves out "paid" will no
  longer alert on auto-tagged ad visits.

### Added

- **Ad-click identifiers are kept.** `gclid`, `gbraid`, `wbraid` (Google),
  `msclkid` (Microsoft Ads), `fbclid` (Meta), `ttclid` (TikTok) and `li_fat_id`
  (LinkedIn) are read off the landing URL alongside `utm_*`; the first one
  present goes into the new `click_id` column and its parameter name into
  `click_param` (Google's conversion upload takes `gclid`, `gbraid` and
  `wbraid` in separate fields). Previously everything but the five `utm_*`
  keys was discarded, so the identifier needed to report a conversion back to
  the ad platform was lost on arrival. See the README's Privacy section.
- `Web.BeaconPayload.utm_params/1` (public) now returns ad-click identifiers
  alongside `utm_*`; the name is kept.

### Fixed

- **An auto-tagged ad visit was recorded as "direct".** Auto-tagging adds a
  click identifier, not `utm_medium=cpc`, and an ad click often arrives without
  a referrer, so the Acquisition report showed no paid traffic at all. A visit
  carrying an ad-only click identifier is now recorded under the `paid`
  channel, with the platform (named as for a referrer: "Google", "Bing", …) as
  its source unless `utm_source` names one. `fbclid` is the exception: Meta
  appends it to organic and Instagram clicks too, so it never overrides the
  referrer and only counts as `social` when nothing else classifies the visit.
  An internal page view stays internal when the identifier rides along on the
  link (Google's `url_passthrough`). The Paid channel's help text on the
  Overview and Sources pages says so.
- A campaign parameter that isn't valid UTF-8 (`?utm_source=%FF`) made the
  insert fail and the hit was lost; the value is now dropped and the hit kept.

## 0.3.0 - 2026-10-01

### ⚠️ Upgrade

- **Run `mix phoenix_kit.update` in the host** — migrations V02–V06 add the
  session, rollup and recording columns/tables (each step is lock-light; the
  session-start backfill runs in batches from the retention pass, never in the
  migration). Requires `phoenix_kit ~> 2.38`.
- **The visitor-hash secret moved to `web_analytics_hash_secret`** (see Fixed).
  A new one is generated on first use, so visitor IDs restart once. The old
  `web_analytics_hash_salt` row is no longer read and can be deleted; earlier
  `setting.changed` activity entries for it hold the old value in plaintext —
  purge them.

### Added

- **Server-side tracking**: a LiveView `on_mount` hook records live navigations,
  interactions (allow-listed params only) and exits straight from the socket;
  `LivePresence` powers the new **Right now** page.
- **Sessions** and a per-session timeline; Pages, Acquisition, Technology and
  Events reports rebuilt on shared dimensions.
- **Optional client script** (via `js_sources/0`): outbound/download clicks,
  scroll depth, exits from non-LiveView pages. No cookies or storage.
- **Optional session recordings** with a replay player on the visit page
  (coordinates and element positions only — never text or form values).
- **Behavioural bot signals** (automation flag, page-view speed, no JavaScript).
- **Daily rollups** (`daily_stats`, `daily_dims`) read together with raw events,
  a single-flight report cache, and hourly retention that never prunes past the
  rollup watermark.
- **Website activity alerts** (new visitors, tracked events, sign-ups) routed
  through core's notifications.
- `Admin` module: every operator mutation is logged to `PhoenixKit.Activity`.
- Estonian and Russian translations.

### Fixed

- **The visitor-hash salt was written in plaintext to the permanent activity
  log** (and again on every rotation), because core only withholds values of
  keys whose name marks a secret. The key is now `web_analytics_hash_secret`.
- Rollup-backed reports (`overview`, `timeseries`, `sites`) raised on a database
  error instead of degrading to empty results.
- Monthly chart buckets vanished when the database session time zone was east
  of UTC.
- One-time tokens in core's route paths (`/users/reset-password/:token`,
  `/users/confirm/:token`, magic-link, QR-login, confirm-email, access links)
  were stored, shown in the Pages report and put into alert text; they are now
  stored as `:token`.
- Excluded paths and declared bots appeared under "Right now" and wrote leave
  events.
- "Tracked events" alerts were forgeable and uncapped; alert text could carry a
  visitor-crafted `utm_source` sentence; crawlers alerted with bot tracking on.
  Event alerts now have their own hourly cap, visitor-side text is cleaned, and
  bots never alert.
- A page that only saw interactions listed as a zero-view top page until its
  day was rolled up.
- The rollup watermark was written once per rolled day (one permanent
  `setting.changed` entry each); it is now written once per pass.
- A NUL byte in a path, campaign parameter or event value lost the whole hit.
- The body-size limits on the beacon and recording endpoints only applied to
  `text/plain`; a JSON body over the limit is now dropped too.
- Settings errors named six fields in English only; 23 empty `en` strings filled.

## 0.2.3 - 2026-09-07

### Fixed

- **0.2.0–0.2.2 fail to compile on Elixir 1.18.4 / OTP 28** with `cannot escape #Reference<...>` in `UserAgent`: a compiled regex nested inside a `{name, ~r//}` list module attribute can't be injected into `parse/1`'s body on that combination. `@browsers` / `@operating_systems` are now private functions instead of attributes; behaviour is unchanged. (#1, thanks @timujinne)
- Pages report crashed once a period had 100+ ranked paths: the "showing the top N paths" note referenced `@page_limit` inside the template, where `@name` is always an assign, never the module attribute of the same name — now assigned in `mount/3`.

## 0.2.2 - 2026-09-07

### Fixed

- Removed duplicate page headings across Web Analytics admin pages (Dashboard, Events, Pages, Acquisition, Technology, Settings) — each repeated the page title already shown in the top breadcrumb bar.

## 0.2.1 - 2026-08-11

### Changed

- Dependency updates: `phoenix_kit` 2.2.0 and the transitive set it pulls
  (`phoenix` 1.8.10, `hackney` 4.7.3). No source changes in this package.

## [0.2.0] - 2026-08-10

### Changed

- **⚠️ Requires `phoenix_kit ~> 2.0`.** The core pin moved to `~> 2.0`, so this
  release no longer resolves against core 1.7.

  Core 2.0.0 squashes the migration chain into a single `V135` baseline and makes
  V135 the chain's floor: `mix ecto.migrate` now *refuses* on a database below it
  rather than migrating. Check `mix phoenix_kit.status` **before** upgrading. A
  host below V135 must install `phoenix_kit 1.7.236` — the migration bridge, the
  last release carrying the full pre-squash chain — migrate until the reported
  version is at least V135, and only then move to 2.0.

  This package does not call migration internals, so the change is the pin
  itself.

### Fixed

- **This is the first release of this package to actually reach Hex.** Its
  package `files:` list named a `priv` directory that does not exist, and
  `mix hex.build` refuses to build a package whose declared files are missing
  ("Missing files: priv") — so every publish attempt had failed before reaching
  the registry. The entry is dropped; add it back if `priv/` ever gains content.
- **The dashboard no longer fails to compile against core 2.0.** Core 2.0 added
  `PhoenixKitWeb.Components.Core.Chart.bar_chart/1`, which every LiveView imports
  via `use PhoenixKitWeb, :live_view`. That collided with this package's own
  same-arity `bar_chart/1`, making the unqualified call in the dashboard
  ambiguous and failing the build. The local component is renamed
  **`traffic_chart/1`**; core's is a generic SVG chart keyed on `id`/`data`,
  while this one is bucket-aware and takes `series`/`metric`/`bucket`, so they
  are not interchangeable and the local one is kept. Rendered output is
  unchanged. Callers using <code>PhoenixKitWebAnalytics.Web.Components.bar_chart/1</code>
  directly must rename the call.

## [0.1.0] - 2026-07-26

Initial release.

### Collection

- `PhoenixKitWebAnalytics.Plug` — server-side page view tracking. One line in
  the host's `:browser` pipeline; nothing is added to rendered pages. Writes
  happen in a supervised task after the response is sent, with a `max_children`
  cap that drops rather than queues under load.
- `PhoenixKitWebAnalytics.LiveHook` — an `on_mount` hook that counts LiveView
  `push_patch` / `push_navigate` navigation. Stays inert unless the endpoint
  socket exposes `:peer_data` and `:user_agent`, rather than recording hits
  under a mismatched visitor hash.
- Cookieless visitor identification: a daily-rotating salted SHA-256 of
  IP + User-Agent, truncated to 32 hex characters. No IP is stored.
- Server-side session stitching on an inactivity window (30 minutes by
  default) — no session cookie.
- Built-in User-Agent classification (browser, OS, device class, bot
  detection) and referrer classification into channels, with no external
  dependency or IP database.
- Campaign parameters (`utm_*`) are extracted into their own columns; the rest
  of the query string is never stored.
- Skips non-`GET` requests, non-2xx and non-HTML responses, excluded paths,
  `DNT` / `Sec-GPC` opt-outs, and bots.
- Optional public collection endpoints, off by default: a ~300-byte inline
  beacon snippet for browser-side custom events and a 1×1 pixel for
  CDN-cached pages. `PhoenixKitWebAnalytics.Web.BeaconPayload` enforces the
  trust boundary — a payload controls content, never identity or origin.
- `PhoenixKitWebAnalytics.track_event/2` for server-side custom events.
- `PhoenixKitWebAnalytics.Geo` behaviour for optional country resolution, plus
  automatic use of CDN country headers (Cloudflare, Vercel, Fastly) when
  present.

### Reports

- `PhoenixKitWebAnalytics.Reports` — overview totals with period-over-period
  comparison, trend series (hour / day / month buckets), top pages, slowest
  pages by response time, referrers, channels, UTM campaigns and sources,
  browsers, operating systems, devices, countries, languages, custom events,
  a recent-hits feed, and live visitor count.
- Six admin pages: Overview, Pages, Acquisition, Technology, Events, Settings.
  Charts are CSS-only — no charting library ships with this package.
- Period and site filters live in the URL, so a filtered report can be
  bookmarked and shared.

### Storage

- Module-owned versioned migrations (`PhoenixKitWebAnalytics.Migrations`),
  applied by `mix phoenix_kit.update`, with `COMMENT ON TABLE` version
  tracking and full `--prefix` (named-schema) support.
- `phoenix_kit_web_analytics_events` (append-only hits) and
  `phoenix_kit_web_analytics_daily_stats` (per-day, per-site rollups), both
  with UUIDv7 primary keys.
- `PhoenixKitWebAnalytics.Retention` — hourly rollup of completed days and
  batched pruning of raw events past the retention window (365 days by
  default). Pruning never runs ahead of the rollup that preserves the trend
  line; `daily_timeseries/1` falls back to rollups for pruned days.

[0.1.0]: https://github.com/BeamLabEU/phoenix_kit_web_analytics/releases/tag/0.1.0
