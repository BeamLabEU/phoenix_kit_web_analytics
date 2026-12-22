# Post-release review: everything since the v0.11.0 Hex release

Scope: `v0.11.0..d13c311`, checked against Hex (latest published: `0.11.0`).
That covers PR #14 (the 14-day period and the custom date range, merged in
`fecc0a5` with Codex's fixes, see `../../pull_requests/2026/14-custom-period/CODEX_REVIEW.md`), the
Vibe follow-up `8b10f60` (ISO date-time strings in `custom_range/3`, see
`../../pull_requests/2026/14-custom-period/VIBE_REVIEW.md`) and two `mix.lock` updates (`8732bbf`,
`d13c311`). Reviewed 2026-12-06, together with raising the core floor to
3.11.0 for the 0.12.0 release.

Baseline before any change: 34 doctests, 1,104 tests, 0 failures.

## Findings

| Severity | Finding | Status |
| --- | --- | --- |
| IMPROVEMENT - HIGH | CHANGELOG has no entry for PR #14 | Added (0.12.0) |
| IMPROVEMENT - MEDIUM | Core floor 3.5.0, while the release is built and tested only against 3.11.0 | Raised to 3.11.0 |
| NITPICK | A one-day custom range is one daily bar, not hourly like "Today" | Left |
| NITPICK | Core 3.11's Settings overview does not list this module's settings | Left |

### IMPROVEMENT - HIGH: no CHANGELOG entry

PR #14 changes public API: `Reports.filter/1` takes `from:`/`to:`, and
`Reports.custom_range/3`, `Reports.filter_dates/1` and `bucket_for/1` (which
now takes the filter) are new. It also changes two behaviours. The "All
time" monthly chart now starts at the first matching month. "Show everyone"
on Visits now keeps the path, own-traffic and bot switches. The 0.12.0 entry
records all of this.

### IMPROVEMENT - MEDIUM: core floor

Raised to `>= 3.11.0 and < 4.0.0` on request. 3.11.0 is the version the
lock resolves and the suite ran against. `core_pin_conformance_test.exs`
moves with it. `date_input`, the one new core dependency of PR #14, has been
in core since 2.64.0 with every attribute used here (`bare`, `size`,
`wrapper_class`, `today`, `max`), so the old floor was not broken. The new
floor just stops promising 3.5–3.10, which this release was never tested
against. No core component added up to 3.11.0 clashes with a local name
(the build is clean with `--warnings-as-errors`).

### NITPICK: one-day custom range

`bucket_for/1` charts any custom range of 92 days or fewer by day, so a
single day is one bar. Hourly buckets are read raw only. An old day that
retention already pruned would chart as zeros while its rollup holds the
totals, so `:day` is the safe choice. Left as is.

### NITPICK: Settings overview (core 3.11)

Core 3.11's `/admin/settings` overview lists and searches the subtabs of
the Settings menu (`settings_tabs/0` plus `metadata`). This module's
settings page is a subtab of its own sidebar entry (`admin_tabs/0`), so it
is not listed. Listing it would need a `settings_tabs/0` entry and a route
under `/admin/settings`. That is a design decision for a later release, not
a release blocker.

## Verified sound (no change needed)

- `custom_range/3` turns every input into a range: dates, date-times,
  structs, junk and `nil`, clamped to 2000-01-01..today and swapped when
  reversed. `filter_window/3` gives the exclusive midnight-to-midnight
  window every query expects, and `filter_dates/1` inverts it.
- `previous_overview/1` compares a custom range with the same number of
  days before it. `rollups_apply?/1` accepts a custom range (midnight
  `from`, not an hourly period), so long ranges read rollups for finished
  days and raw events for the rest.
- `first_month/3` reads the oldest month from the rolled and raw maps the
  chart already fetched, so it costs no query and respects the filter's
  site, path, bot and own-traffic switches. That replaces two unfiltered
  `min()` queries.
- The URL values reach queries only as parsed `Date`s turned into
  `DateTime` parameters. There is no string interpolation into SQL.
- `patch_to/2` keeps `from`/`to` only for `"custom"` and normalises them.
  `to_params/1` carries them through drill-down links, the Pages path drill
  and the Visits pager. The Events feed's refresh rebuilds the filter with
  the range.
- Every string is translated in en/et/ru/uk (no untranslated or fuzzy
  entries). `date_input` is hook-based core markup with no inline script,
  and the CSP lint passes.

## Gate

`mix precommit` passes on core 3.11.0: compile with
`--warnings-as-errors`, `deps.unlock --check-unused`, `hex.audit`, format,
`credo --strict` and dialyzer. `mix test` passes too: 34 doctests,
1,104 tests, 0 failures.
