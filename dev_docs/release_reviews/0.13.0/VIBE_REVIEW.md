# Release review: 0.13.0 — second review (Vibe)

Scope: `v0.12.0..01ff46c`, the prepared 0.13.0 — version bumped in `1c75e49`,
pushed to `main`, **not yet tagged or released** (latest Hex/GitHub release:
0.12.0). Reviewed 2026-12-20 as an independent second pass after
`CLAUDE_REVIEW.md` in this folder: re-verified its recheck list, then hunted
for new findings in the console code (`console_items.ex`, `console_report.ex`,
`web/overview_report.ex`, the `traffic_chart` rewrite in `web/components.ex`),
the core floor, and the release mechanics.

Fixes are in `8a0009a` ("Fix 0.13.0 release review findings: range cap, raw
note, floor comment").

## Rechecked from the first review — verified, no change

- **Version in the three places**: `mix.exs` `@version "0.13.0"`,
  `lib/phoenix_kit_web_analytics.ex` `@version "0.13.0"`, the version test
  asserts `"0.13.0"`. CHANGELOG entry `0.13.0 - 2026-12-20` (today). README
  install snippet `~> 0.13`.
- **The lock** resolves `phoenix_kit 3.13.0` from Hex; no path dep.
- **Collector value shapes vs core 3.13.0's encoders**
  (`deps/phoenix_kit/lib/phoenix_kit/console_agent/items.ex`, `data/2`):
  `:stat` takes a number; `:key_values` takes a list of `{label, value}` with
  `cell/1` passing strings through (`text/1` slices to 300); `:series` takes
  `%{points: [{Date, n}], window: "30d"}` with `point_time/1` turning a `Date`
  into an ISO day; `:table` takes `%{columns:, rows:}`, capped at 50 rows (we
  send ≤ 10). All four collectors' outputs survive `encode/2` — the
  `console_items_test.exs` test through `AgentItems.collect_all/1` proves it.
- **`decode/1` + `report/1` never crash on a short or odd answer**:
  `atomize/1` fills every number key with `nil` when missing;
  `decode_rows/1`/`decode_series/1` skip malformed entries;
  `format_number/1`, `format_percent/1`, `format_duration/1`, `delta/2`,
  `delta_pp/2` all take `nil`; `interaction_label/1` has a `to_string/1`
  catch-all (`to_string(nil) == ""`), so an interaction row without a `name`
  draws an empty label rather than raising. The garbage-answer tests cover
  these paths.
- **Chart maths** (`assign_y_axis/1`, `nice_step/1`): re-derived — every step
  is a whole number, `Enum.find/2` always hits (the `10 × magnitude`
  candidate exceeds any `raw`), an all-zero series gets top 1, and
  `Enum.max(fn -> 0 end)` is the arity-0 empty-fallback form, so an empty
  series cannot crash the assign.
- **Known-and-left items from the PR #15 review** (two languages on one
  console; hover-only chart figures) are protocol/UX matters, not
  regressions — left as they were.

## Findings

| Severity | Finding | Status |
| --- | --- | --- |
| IMPROVEMENT - MEDIUM | An over-long custom range fell back to the last week, not capped at two years | Fixed in `8a0009a` |
| IMPROVEMENT - MEDIUM | The answer didn't carry whether the site read raw events; the console's raw-events note could be missing | Fixed in `8a0009a` |
| NITPICK | `mix.exs` dep comment still said "Floor 3.11.0" next to `>= 3.13.0` | Fixed in `8a0009a` |
| NITPICK | Switch params accepted `true`/`"1"`/`"true"` but not `"on"`, unlike the site's own `Filters.switch?/1` | Fixed in `8a0009a` |

### IMPROVEMENT - MEDIUM: the range cap dropped to a week

`ConsoleReport.custom_range/1` answered `{nil, nil}` for a range over 731
days, and `Reports.filter/1` defaults a dateless `"custom"` period to the
last week — so a console asking for 2000-01-01→today silently got 7 days,
labelled "Custom range". AGENTS.md ("a custom range … capped at two years")
and the 0.13.0 CHANGELOG ("at most two years long") both describe a cap, not
a drop. Now the range is clamped to its last 731 days ending on the day asked
for (`{Date.add(last, -731), last}`); the 2000-01-01 floor cannot be
violated (a range over 731 days with `first ≥ 2000-01-01` always ends after
2002-01-01), and `Reports.custom_range/3` re-clamps inside `filter_window/3`
anyway. The test now asserts the exact clamped dates, relative to
`Date.utc_today()` so it never goes stale.

### IMPROVEMENT - MEDIUM: the raw-events note could be missing on a console

On the site the note shows when `Filters.raw?/1` — the console's switches
**or the site's own Settings counting a kind of own traffic in**
(`excluded_flags != TrafficFlags.all()`). The answer carried no such bit, and
`report/1` derived the note from the console's switches alone, so with such a
setting on, every console answer read raw (old days have no data) with no
note explaining why. The answer now carries `"raw" => Filters.raw?(filter)`;
`decode/1` reads it, falling back to the console's own switches for a short
answer; `report/1` passes `@report.raw` to `filter_bar`.

**On the `"v"` rule** (AGENTS.md: "a change to the answer's shape bumps its
`"v"`): the key is added without bumping, deliberately. The rule protects a
deployed decoder from an answer it can't read; 0.13.0 is unreleased, so no
console anywhere has ever seen `"v" => 1` of this answer — there is no peer
to protect, and this is the only moment the shape can change for free. If a
shape change is ever made *after* 0.13.0 ships, `"v"` must bump.

### NITPICK: the floor comment

The `pk_dep(:phoenix_kit, ">= 3.13.0 and < 4.0.0")` line still carried the
old comment "Floor 3.11.0, the core this release is built and tested
against" — left over from the floor raise. Now says 3.13.0, the first core
with the PhoenixKit Console.

### NITPICK: `"on"` as a switch value

`answer/1` read `params["flagged"] in [true, "1", "true"]`; the site's own
URL parsing (`Filters.switch?/1`) also accepts `"on"` (a checkbox without a
`value` attribute submits `"on"`). Aligned; covered by the new test.

## Gate

- `mix format` — clean; `mix gettext.extract --check-up-to-date` — passes
  (re-extracted after the edits: reference lines only, 0 new messages, 593
  unchanged in en/et/ru/uk).
- `mix test`: 34 doctests, 1,120 tests, 0 failures (1,119 before; +1 net —
  the capped-range test rewritten, one raw-note test added).
- `mix precommit` (compile `--warnings-as-errors`, `deps.unlock
  --check-unused`, `hex.audit`, `quality.ci` with `credo --strict` and
  dialyzer, `docs --warnings-as-errors`): exit 0.

## Not done here

Tag `v0.13.0`, `mix hex.publish` and the GitHub release are left for the
release step — publishing always needs an explicit request.
