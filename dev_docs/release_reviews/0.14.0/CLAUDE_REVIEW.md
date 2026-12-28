# Release review: everything since the v0.13.0 Hex release → 0.14.0

Scope: `v0.13.0..a746dc8`, checked against Hex (latest published: `0.13.0`).
That covers PR #16 and PR #17, each reviewed on its own
(`../../pull_requests/2026/16-client-script-bots-opt-in-deletion/CLAUDE_REVIEW.md`,
`../../pull_requests/2026/17-bot-tools/CLAUDE_REVIEW.md`), the move from Jason
to `JSON` (`33ec4d9`), and the core floor 3.14.1 (`a746dc8`).
Reviewed 2026-12-28. The fixes below are uncommitted in the working tree, on
top of `a746dc8`.

## What the reviewer should recheck

1. `lib/phoenix_kit_web_analytics/bots.ex`: `run/3`, `target_query/2`,
   `picked_sessions/2`, `judge_no_js/3` (the only logic changed here).
2. The CHANGELOG's "Before you upgrade" list: opt-in deletion, narrower
   default exclusions, limited custom events, alert texts.
3. The reworded lag warning in et/ru/uk (written by an agent, not a native
   speaker).
4. The version in its three places, and the README's `~> 0.14`.

## Findings

| Severity | Finding | Status |
| --- | --- | --- |
| IMPROVEMENT - HIGH | No CHANGELOG entry for anything since 0.13.0 | Added (0.14.0) |
| BUG - MEDIUM | `Bots.mark/3` reports a failed or timed-out query as `:invalid_target` | Fixed |
| BUG - MEDIUM | `:timeout` is ignored by dry runs and by a query target's own read | Fixed |
| IMPROVEMENT - MEDIUM | Settings says a rollup pass "keeps failing" during a healthy catch-up | Reworded |
| IMPROVEMENT - MEDIUM | `web_analytics_exclude_datacenter` missing from the README's settings table | Added |
| NITPICK | `Bots.judge_no_js/3` accepts a period that ends before it starts | Fixed |
| NITPICK | 12 empty `msgstr` in the English catalogue | Filled |
| NITPICK | AGENTS.md said a day is re-rolled for 3 hours (it is 5); the `Geo` docs didn't mention `Hosting` | Fixed |
| NITPICK | A flag lifted after its day is final leaves that day's rollup low | Left |
| NITPICK | `unmark/3` in a hosting network can't repair its own failed rebuild | Left |

### BUG - MEDIUM: database errors hidden as `:invalid_target`

`target_query/2` ran the caller's query inside a `rescue _ ->`, so a query the
database refused, or one that timed out on a large events table, answered
`{:error, :invalid_target}`: the operator is told the target is wrong when it
isn't. Reproduced with a query that divides by zero. Now only building the
query is rescued; a database error is raised. Test added.

### BUG - MEDIUM: `:timeout` ignored

`:timeout` is documented as bounding the whole call (an hour). Only the locked
write path used it. A dry run, which is the advised first step, and the read
of a query target both ran under the repo's default (15 s unless the host sets
another). Both take `:timeout` now. Found by reading; not covered by a test,
since it needs a statement slower than the pool's timeout.

### IMPROVEMENT - MEDIUM: the lag warning

Left by the PR #16 review for the next string change. More than two days
behind is also a first run, a reset watermark or tracking back on after a
pause. The text now says a backlog catches up over several passes, and that a
number that doesn't go down means a failing pass.

### Left

- **Late lifts.** A visit flagged `no_js` whose JavaScript report comes more
  than five hours after its day ended is lifted in the raw events, but the
  day's rollup is final and keeps it out. It affects mostly
  `client_script: true` sites with tabs left open overnight. Re-rolling the
  lifted days would fix it, at the cost of rereading whole days hourly.
- **`unmark/3` and hosting networks.** `raw_missing?/1` counts a bot's page
  views from a hosting network, but not a person's. If the rebuild after an
  `unmark/3` of such a visit fails, running it again lists the day under
  `skipped`. Counting those people too would hide days that really lost rows,
  which is worse.
- The items the two PR reviews left, apart from the lag warning.

## Verified, no change needed

- **No migration**: `migrations.ex` is unchanged since 0.13.0.
- **Rollups after the upgrade.** The new `datacenter` bit widens the "leave
  everything out" mask from 7 to 39. Its switch defaults on, so reports still
  read rollups, and no old row carries the bit.
- **Deletion.** The three prunes on the timer run only behind `auto_prune?/0`,
  which reads as off on any error; an age of 0 deletes nothing.
- **Late verdicts.** The latest no-JavaScript verdict on a day falls four hours
  after it ends, inside the five-hour re-roll, which replaces the day directly.
- **"Right now" paging**: a visit is left out of a later page only when it has
  a hit since the cursor, and flags are written to whole visits.
- **`JSON`** needs Elixir 1.18, which `mix.exs` already requires; no `Jason`
  call is left.

## Gate

- Suite: 37 doctests, 1,226 tests, 0 failures, on core 3.14.1 from the lock
  (run as four partitions).
- The test that needs `phoenix_kit_console` ran in a scratch copy against the
  local checkout: passes.
- Every step of `mix precommit`, run separately: compile with warnings as
  errors, unused deps, `hex.audit`, format, credo, dialyzer, docs: passes.

## Not done here

Commit, push, `mix hex.publish`, tag `v0.14.0` and the GitHub release.
