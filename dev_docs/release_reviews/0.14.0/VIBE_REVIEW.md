# Release review (second reviewer): everything since the v0.13.0 Hex release → 0.14.0

Scope: `v0.13.0..a746dc8` plus the uncommitted working-tree changes the first
review left on top of it (the 0.14.0 version bump, CHANGELOG entry and the
fixes listed in `CLAUDE_REVIEW.md`). Reviewed 2026-12-28, after the first
review; this file is the second reviewer's own and does not edit theirs.

Method: verify the first review's fixes rather than re-review all 20 commits
(PRs #16 and #17 were each reviewed on their own). The load-bearing claims
were checked against the producing code and, for the connection-timeout
semantics, against the pinned `db_connection` / `postgrex` sources in
`deps/`.

## Findings

| Severity | Finding | Status |
| --- | --- | --- |
| NITPICK | `mark/3`'s `:timeout` doc said "how long the whole call may take", but a query target's read (in `target_query/2`, before `run/3`) now takes its own full `:timeout` and the locked change another — the whole call can take ~2× `:timeout` | Fixed (doc reworded) |
| NITPICK | CHANGELOG and `Bots` moduledoc read as if a dry run wrote an activity entry; only a run that changes something logs one | Fixed (both reworded) + test |

### NITPICK: `:timeout` bounds each stage, not the whole call

The first review extended `:timeout` to the dry run and to a query target's
own read. That read happens in `target_query/2` before `run/3` takes the
retention lock, so for a query target the call is: read (own `:timeout`
budget) → wait up to `:wait_ms` → locked change (another `:timeout` budget,
the wait inside it). "How long the whole call may take" is therefore wrong
for query targets; list and session targets have no read stage and are
bounded by the one locked checkout. The option doc now says each stage gets
`:timeout`. No code change — the behavior is right, only the doc was
imprecise.

### NITPICK: a dry run writes no activity entry

`log/3` is called only from `mark_locked/3`, `unmark_locked/3` and
`judge_locked/3`; the dry-run paths (`count_only/1`, `judge_count/2`) never
log. That is the right behavior — an activity entry is permanent and a dry
run changes nothing — but the CHANGELOG ("All take `dry_run: true` and write
an activity entry") and the `Bots` moduledoc could be read as saying a dry
run logs one. Both now say a run that changes something logs an entry, a dry
run none, and the two existing dry-run tests gained
`refute_activity_logged("bots.marked")` / `refute_activity_logged("bots.no_js_judged")`
to lock it in.

## The first review's fixes, verified

- **`run/3`'s dry-run checkout.** `repo().checkout(dry_run, timeout: ...)`
  is mechanically sound, checked against the pinned sources: inside an
  explicit checkout, inner queries run straight on the held connection
  (`DBConnection.run(%DBConnection{}, …)` calls the fun with no new
  checkout), `postgrex` receives with `:infinity` on the extended-protocol
  path, and the only bound is the holder's checkout-deadline timer, which
  kills the connection if the client holds it past the deadline
  ("client … timed out because it checked out the connection for longer than
  …ms"). So the dry run is bounded by `:timeout` (an hour) as claimed, where
  before each of its queries was its own implicit checkout under the 15 s
  default. `repo().all(timeout: …)` in `target_query/2` is enforced too —
  that read is outside any checkout, so its `:timeout` is that query's own
  checkout deadline. This matches the semantics `Retention.with_lock/2`
  already relies on and documents.
- **Database errors raise, only build errors are `:invalid_target`.**
  `picked_sessions/2` rescues only query building; the read is outside the
  rescue. Verified there are no in-module UI callers of `mark/3` / `unmark/3`
  / `judge_no_js/3` (operator API only), so the new raise cannot crash a
  module page. The new division-by-zero test is meaningful and passes.
- **`judge_no_js/3` refuses a reversed period.** Real improvement, not just
  tidiness: `BotSignals.judge_past/5` silently judges 0 visits when `from`
  is not before `to`, so a reversed period previously returned `{:ok, …}`
  and, on the locked path, logged a successful-looking `bots.no_js_judged`
  entry for a no-op. The test's `at(1)`/`at(3)` ordering (yesterday vs three
  days ago) makes the refusal genuine, in both dry and locked modes.
- **The lag warning.** The HEEx condition `(@enabled? or @auto_prune?)`
  matches `Retention.scheduled_pass/0` exactly (`auto_prune?` → full pass
  with rollup even while tracking is off; else `enabled?` → rollup only;
  else nothing), so the reworded comment is accurate. The new string is
  translated in en/et/ru/uk and every locale keeps the `%{days}` placeholder.
- **Gettext.** No empty `msgstr` in any of the four catalogues (plurals
  included; the only `msgstr ""` left in each is the PO header), no fuzzy
  entries, and every filled English `msgstr` equals its `msgid` exactly
  (checked programmatically, curly quotes included).
- **Version and floor.** `0.14.0` in all three places (mix.exs,
  `lib/phoenix_kit_web_analytics.ex`, the version test), README `~> 0.14`,
  CHANGELOG entry dated 2026-12-28. The core floor is `>= 3.14.1 and
  < 4.0.0` in mix.exs, stated in the CHANGELOG; the README never carried a
  floor number (same at v0.13.0), so nothing is missing there.
- **CHANGELOG claims spot-checked against the code:** default exclusions
  `/admin` + `/admin/*` etc. (`Config.@default_exclusions`, `/phoenix_kit*`
  stays a prefix); client hits 60/min per visitor and ×6 = 360 per address
  (`Config.client_hits_per_minute/0`, `client_hits_address_factor/0` → 6,
  enforced in `TrackController.client_hit_room?/4`); a day re-rolled for
  five hours (`Retention.@settle_seconds 5 * 3600`, matching the AGENTS.md
  fix); `web_analytics_recording_retention_days` accepts 0; alert texts
  quote the operator's pattern, not client-sent names; no `Jason` call left
  in `lib/` or mix.exs.
- **Release-wide invariants spot-checked:** every entry point puts `consent:`
  on its hit (plug, live hook incl. `track_event/2`'s socket path, track
  controller); `Collector.anonymous/2` drops the ad-click identifiers
  (`campaign_only/1` strips `Tracking.click_param_names()` before
  `source_attrs/1` reads the params) and the `"lv"`/`"js"` metadata, as
  AGENTS.md requires.

## Gate

Run on the prepared tree (the first review's changes + this review's), all
green:

- Suite: 37 doctests, 1,226 tests, 0 failures; the one exclusion is
  `:needs_phoenix_kit_console` (no local console checkout in this
  environment — same as the first review, which ran it in a scratch copy).
  The bots-marking file alone: 21 tests, 0 failures, including the first
  review's two new tests and this review's two `refute_activity_logged`
  additions.
- `mix precommit` end to end: compile --force --warnings-as-errors,
  deps.unlock --check-unused, hex.audit (no retired/advisory packages),
  format --check-formatted, credo --strict (no issues), dialyzer (exit 0;
  the 4 skipped warnings are the checked-in gettext/Expo `:call_without_opaque`
  false positive, pre-existing), docs --warnings-as-errors.

## Not done here

`mix hex.publish`, tag `v0.14.0` and the GitHub release — those need the
owner's explicit word. Commit and push to main are done in the commits that
add this file, following the 0.13.0 shape (bump, review fixes, review docs).
