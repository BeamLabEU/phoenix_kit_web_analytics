# PR #17 — Marking bots by hand, custom bot reasons, hosting networks

- **Author:** Max Don (`mdon`)
- **State when reviewed:** open, 4 commits (`a43f225d`..`f271f58d`), based on `33ec4d9` (`main`)
- **Reviewed:** 2026-12-28. Fixes are on the branch `review/pr-17-fixes` (the PR plus one commit).

## Findings

| Severity | Finding | Status |
| --- | --- | --- |
| BUG - HIGH | A failed rebuild can't be repaired by running the call again, as documented | Fixed |
| BUG - MEDIUM | Naming hosting networks removes their bots from the bot counts | Fixed |
| IMPROVEMENT - MEDIUM | Merging with #16 needs more than conflict markers resolved | Done in the rebase |
| NITPICK | With an edge country and stored networks, the resolver now runs on every hit | Left |

### 1. BUG - HIGH: a failed rebuild stays wrong for good

`mark/3` and the README say that when a day lands under `failed`, running the same call
again repairs it. It didn't:

- `mark/3`: the events are already flagged, so people's page views in the raw rows are
  below the stale rollup. `rebuildable_days/1` read that as "raw events were pruned" and
  put the day under `skipped`, on every later run.
- `unmark/3`: it looked only at days that still had marked events. After the first run
  there are none.
- `judge_no_js/3`: it rebuilt nothing when the run flagged no new visit.

The rollup kept counting the bot as people, permanently.

**Fixed:** a mark only moves a page view from people to bots, so whether a day is whole is
now asked of both together: raw page views against `DailyStat` plus the `"*"` row of
`DailyBot`. `unmark/3` rebuilds every day of its target, as `mark/3` does, and
`judge_no_js/3` rebuilds the days with a `no_js` verdict even when it flagged none. A day
that really lost rows is still kept, also when marked rows remain in it. Three tests.

Left: a day rolled up before schema V11 has no `"*"` row, so for it only people's stored
page views are compared.

### 2. BUG - MEDIUM: bots in datacentres vanish from the bot counts

The bot rollup and the raw read both dropped every row with a traffic flag. That was right
while the flags meant "the site's own people". With `hosting_asns` set, a declared crawler
or a scraper from a listed network carries the new `datacenter` bit, so it disappeared
from "judged automated" on Overview, Bots and Technology, and from the permanent
`daily_bots`. Most bots run in datacentres, and a visit marked with `mark/3` in such a
network was not counted under its reason either.

**Fixed:** `TrafficFlags.for_bots/1` takes the `datacenter` bit out of the mask for the
bot counts, in the rollup and the raw read alike. People's statistics are unchanged, and
the site's own bots stay out. One test covers both paths.

### 3. IMPROVEMENT - MEDIUM: merging with #16

`review/pr-17-fixes` was rebased onto `main` after #16 was merged (2026-12-28):

- `BotSignals.judge_period/3` judges both kinds of visit #16 introduced: ones with a
  LiveView page up to 30 minutes ago, ones made only of client-script pages up to two
  hours ago and only while the script's reports are accepted. It still refuses outright
  while live visits are being skipped, so an operator never gets a half-judged period.
- `Retention.with_lock/2` bounds each statement by `rollup_timeout` and unlocks quietly,
  as the hourly pass does.
- The bot rollup and `raw_missing?/1` use the rollup timeout.
- Translations were re-extracted; the PR's own strings kept their et/ru/uk texts.

Left: `rebuildable_days/1` skips days past the retention age. Since #16 their raw events
are usually whole, because deletion is opt-in, so old days can't be rebuilt by hand unless
the age is raised or set to 0.

### 4. NITPICK: resolver calls (left)

With an edge-provided country and `store_network` on, the resolver used to be asked when a
visit started; now it is asked on every hit. It runs off the request, and the hosting mark
needs it. Worth knowing for a slow resolver.

## Verified, no change needed

- **Locking.** The lock, the change and the rebuild share one checked-out connection; a
  call that can't get the lock changes nothing.
- **Reasons.** Elixir and SQL apply the same pattern; rule names, score reasons and
  reserved names are refused. The cap runs after grouping, so a site and day has at most
  20 custom reasons.
- **Metadata.** A hit can't set `bot`, `bot_name` or `bot_manual`, by atom, string,
  charlist or a key with a NUL byte.
- **Later hits** of a marked visit inherit the mark; a rule's later verdict replaces it.
- **Off by default.** With no hosting source configured no row gets the bit, and the new
  default mask still reads the rollups.
- **Open choices** in the PR (no shipped ASN list, "Right now" and recordings not seeing
  the bit, no timeout on `hosting_asn?`) are reasonable as they stand.

## Checks

After the rebase, on the Hex lock (`phoenix_kit` 3.13.0):

- `mix test`: 37 doctests, 1224 tests, 0 failures (1 excluded: needs a local `phoenix_kit_console`).
- `mix precommit`: passes.
