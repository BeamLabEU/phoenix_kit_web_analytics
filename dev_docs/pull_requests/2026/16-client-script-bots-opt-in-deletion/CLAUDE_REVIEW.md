# PR #16 — Client-script bot judging, LiveView `track_event`, opt-in deletion, rollup / settings / alert fixes

- **Author:** Max Don (`mdon`)
- **State when reviewed:** open, 10 commits (`fcfa09f7`..`527df026`), based on `33ec4d9` (`main`)
- **Reviewed:** 2026-12-28. Fixes are on the branch `review/pr-16-fixes` (the PR plus one commit).

## Findings

| Severity | Finding | Status |
| --- | --- | --- |
| BUG - MEDIUM | A stored blocklist that covers the admin blocks every settings save | Fixed |
| NITPICK | Two tests fail when the suite runs soon after midnight UTC | Fixed |
| NITPICK | "A rollup pass keeps failing" is also shown during a healthy catch-up | Left |
| NITPICK | With automatic deletion off, days past the retention age are still treated as half pruned | Left |

### 1. BUG - MEDIUM: a stored blocklist covering the admin blocks every settings save

`Admin.save_settings/2` ran `refuse_self_block/2` on every validated field, before
unchanged ones were dropped. The settings form always submits `blocked_networks`, so once
the stored list covered the admin's address, saving *any* setting answered
`:blocked_networks_self`. An admin gets into that state by the bypass token, by a list
stored before this check existed, or on a host whose admin pages the rate-limit plug
doesn't guard.

**Fixed:** the check looks at what this save changes. A changed list is checked as before.
Turning rate limits on (`on` or `log_only`; a blocked network gets 403 in both) over a
stored list that covers the admin is refused too, since that is what puts it in force.
Two tests; the first fails on the PR as submitted.

### 2. NITPICK: tests that depend on the time of day

- `traffic_flags_reports_test` "visits behind busy ones…" (new here): the setup stores
  visits at 00:10 UTC, inside the hour the test reads until 01:10.
- `reports_test` "includes a trailing leave…" (already on `main`): "an hour ago" plus two
  minutes crosses midnight around 00:58, and visit seconds are per day.

Both failed in the baseline run at 00:58 UTC. **Fixed** in the tests.

### 3. NITPICK: the lag warning's wording (left)

More than two days behind, Settings says a rollup pass "keeps failing (see the log)". A
large site catching up after a watermark reset is also days behind, by design
(`rollup_budget_ms`, 60 days a pass), with nothing in the log. The date shown is right.
Left because rewording needs four translations; worth doing with the next string change.

### 4. NITPICK: `pruning?/1` ignores the new switch (left)

With automatic deletion off, raw events past the retention age are normally whole, but
`Retention.pruning?/1` still goes by the age alone: after a watermark reset those days get
no bot rows. That errs on the safe side ("Roll up & prune now" may have deleted part of
such a day whatever the switch says), so it stays.

## Verified, no change needed

- **Client-script pages always report.** On a LiveView page the script sends `scroll`
  instead of `leave`, and `measureScroll/0` runs first, so the depth is above 0 even on a
  page that doesn't scroll. A LiveView page without the hook, marked `"js"`, is therefore
  not judged for want of a report.
- **Flags lift however the report came.** `lift_no_js/1` matches on the visitor, not the
  visit, and touches only `"no_js"` rows.
- **Statement timeout.** Set on the pass's own connection, the previous value restored,
  and neither cleanup step can replace the error that ended the pass.
- **Rollup progress.** The watermark only moves past committed days; a failed save stops
  the roll and doesn't count its days.
- **Opt-in deletion.** `auto_prune` is written last, so it can't be on with old ages; an
  unreadable setting reads as off; every prune refuses an age of 0 or less.
- **Stitching.** An un-anchored hit prefers the newest non-leave row; the savepoint keeps
  the hit's transaction usable after a failed read.
- **`track_event` with a socket** stores nothing where the hook read no visitor.

## For the release

- **Behaviour changes for the CHANGELOG:** existing installs stop deleting old data until
  someone switches it on; default exclusions are whole segments, so `/developers` and the
  like start being counted; custom events on the beacon are now rate-limited.

## Checks

- `mix test`: 34 doctests, 1194 tests, 0 failures (1 excluded: needs a local
  `phoenix_kit_console`), on the Hex lock (`phoenix_kit` 3.13.0).
- `mix precommit`: passes.
