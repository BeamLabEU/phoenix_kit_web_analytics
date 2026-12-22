# Post-release review — everything since the v0.10.1 Hex release

Scope: `v0.10.1..ecfaac5`, checked against Hex (latest published:
`0.10.1`, 2026-11-23). That is PR #13 (bot names, the V11 `daily_bots`
rollup, "judged automated" numbers, the client-script ceiling, the quiet
`Server-Timing` flag, the endpoint form of the plug) with Codex's fixes
(`b04fe98`, see `../../pull_requests/2026/13-bot-traffic/CODEX_REVIEW.md`), the `<.beacon />`
CSP-nonce change (`61549a2`) and its lint test, a `PGDATABASE` fallback in
`config/test.exs`, and three `mix.lock` updates (one for EEF-CVE-2026-133555
in `db_connection`). Reviewed 2026-11-29.

Baseline before any change: 1,074 tests + 29 doctests, 0 failures.

## Findings

| Severity | Finding | Status |
| --- | --- | --- |
| BUG - MEDIUM | `UserAgent.bot_name/1` missed a listed product | Fixed |
| BUG - MEDIUM | A host's own `bot:` reason rolled up as "Says it is a bot" | Fixed |
| IMPROVEMENT - HIGH | CHANGELOG `Unreleased` says nothing about PR #13 or V11 | For the release commit |
| NITPICK | AGENTS.md: "`Consent.status/2` runs in `Plug.call/2` itself" | Fixed |
| NITPICK | Bots page: card window vs list window | Left |

### BUG - MEDIUM — `bot_name/1` named a bot only by the token carrying the marker

`named_token/2` looked for the product only in the token that contained
the marker `bot_marker/1` matched. ChatGPT-User's real header is
`…; compatible; ChatGPT-User/1.0; +https://openai.com/bot`: the only "bot"
is in the URL, whose product part (`+https:`) is not a name. So a product
on `@products` was stored as the generic `"bot"`. That is permanent once a
day is rolled into `daily_bots`. The same happened to common crawlers not
on the list (Amazonbot, CCBot, PerplexityBot, `meta-externalagent`) and to
`DuckDuckBot-Https`, DuckDuckBot's usual token.

Fix: a known product anywhere in the header names the bot first. The
marker-carrying token is the fallback, as before. The five crawlers above
were added to `@products`. Every label is still a fixed string from the
list, so the "never a URL or an address" rule holds, and the existing
adversarial cases (`private.example/bot`, `192.168.7.42bot/2.1` …) still
give `"bot"`. Six real headers were added to the `bot_name/1` table test.

### BUG - MEDIUM — a host's `bot:` reason was filed under the declared-bot rule

`track_event/2` takes any key of the collector's hit shape, `:bot`
included ("forces a bot verdict, `metadata["bot"]` set to its value").
`Dimensions.bots/1` mapped every reason outside
`no_js | rate | webdriver | prefetch` to `"user_agent"`. So a host's
`bot: "crm_import"` on a browser's hit showed as "Says it is a bot" on the
Overview, Bots and Technology pages, and was stored that way in
`daily_bots`.

Codex's catch-all was deliberate for **legacy** rows: before
`name_bot/2`'s strip, a declared bot's custom-event props could leave an
arbitrary `"bot"` key on its row (the `"*"` impersonation test). Both cases
are now kept apart by what the row itself says. An unknown reason on a row
whose `device_type` is `"bot"` (a declared bot) is still `"user_agent"`. On
any other row it is a new `"other"` rule, labelled "Marked by the site's
own code" (en/et/ru/uk filled). The legacy test is unchanged and passes. A
new test, in `bot_traffic_test.exs`, sends a browser hit with
`bot: "crm_import"` and checks that it lands under `"other"`, with no bot
name. The `reason` column is `varchar(20)`; `"other"` fits.

### IMPROVEMENT - HIGH — the CHANGELOG does not describe the release

`## Unreleased` covers only the beacon nonce. Nothing records PR #13:
schema **V11** (hosts must run `mix phoenix_kit.update`; the step resets
`web_analytics_rolled_through`, so the next retention pass re-rolls every
day still in raw events), bot names, the judged-automated numbers, the
client-script ceiling (`client_hits_per_minute`, which changes behaviour by
default: 60/min per visitor, 360 per address), the quiet `Server-Timing`
flag (and the CDN-purge caveat), the endpoint form of the plug, the
bot-drop debug line, or the `db_connection` CVE bump.

Not written here: the CHANGELOG and the version belong to the release
commit (`hex-publish`). New features plus a migration make this **0.11.0**,
not 0.10.2.

### NITPICK — AGENTS.md on where consent is evaluated

With the endpoint form, a request whose session is not fetched yet gets
its consent answer in the plug's `before_send` (`:deferred`), not in
`call/2`. `Consent.ask/3` still rescues and catches everything, so the
rule's point stands. The sentence now says both places.

### NITPICK — not changed: Bots page windows

The card uses `Reports` periods (`"7d"` = seven calendar days, so it can
read the rollups). The page's visitor lists use a rolling `7 × 24h` on
`last_seen_at`. The two differ by part of a day at the edge. Left as is:
aligning them would cost the card its rollup reads.

## Checked and found sound

- **Endpoint plug.** The `seen` flag makes the first copy decide.
  `outside_scope?` (`include_paths:`, `api: false`) leaves the request
  untouched for the next copy, while an exclusion counts as a decision. The
  pipeline copy's `notes_only` still writes the DNT and consent notes the
  hook needs. The staff note is registered once (by the deciding copy).
  The deferred consent reads the final conn, after the router loaded the
  session and assigns.
- **Quiet flag.** `quiet_client?/1` is exactly the negation of what
  `GET …/recording` can answer yes to (`Recordings.record?` needs
  `recording?`; `signals?` needs `client_script? and store_signals?`, both
  under `enabled?`). Consent doesn't enter it, so the consent banner's
  "fresh" re-ask can't be wrongly skipped. Kept off shared-cacheable
  responses (Phoenix's default `private` cache-control qualifies).
- **Client ceiling.** Counted per visitor and per address
  (`:client_hit_address`), only for click/scroll/leave, after the exclusion
  check. Fails open when the counters aren't running.
  `client_hits_per_minute` can't be switched off by a typo.
- **V11 + retention.** The migration is prefix-safe and idempotent
  (`create_if_not_exists`, a schema-qualified settings delete). In
  `rollup_day`, `replace_bots` deletes by `sites_with_events`, which
  includes sites with only bot traffic, so a re-roll can't hit the unique
  index. A past-horizon or shrunken day is kept whole
  (`roll_unless_pruning/1`). The `"*"` total row is built from the same
  events as the per-rule rows.
- **Read path.** `RollupReader.bots/1` forces `bots: false` for planning
  only. The Bots page's 24-hour filter starts off-midnight, so it reads raw
  and doesn't overcount from a whole rolled-up day. Queries are in
  `handle_params`, not `mount`.
- **CSP nonce.** `Web.CSP.nonce/1` feature-detects core's
  `PhoenixKitWeb.CSP`, whose `nonce/1` reads the process dictionary and
  can't raise. `nonce={false}` renders none. The lint test covers `lib/` and
  the shipped JS.

## Gate

`mix test`: 1,075 tests + 29 doctests, 0 failures. `mix precommit`
(compile `--warnings-as-errors`, `deps.unlock --check-unused`,
`hex.audit`, format, credo `--strict`, dialyzer): clean.
