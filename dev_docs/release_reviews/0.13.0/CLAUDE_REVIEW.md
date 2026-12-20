# Release review: everything since the v0.12.0 Hex release → 0.13.0

Scope: `v0.12.0..eba8b37`, checked against Hex (latest published: `0.12.0`).
That covers PR #15 (Console items, the Overview as a console report, the
trend chart's scale and hover; merged in `bb2cc45` and already reviewed in
`../../pull_requests/2026/15-console-items-report/CLAUDE_REVIEW.md`, fixes in `66a4892`), the ExDoc
gate `8b89437`, and two `mix.lock` updates (`b113b19`, `eba8b37`).
Reviewed 2026-12-20, together with raising the core floor to 3.13.0 for the
0.13.0 release.

Baseline before any change (lock already on core 3.13.0): the suite was
green; after the changes below, 34 doctests, 1,119 tests, 0 failures.

## What the reviewer should recheck

1. The core floor: `mix.exs` → `pk_dep(:phoenix_kit, ">= 3.13.0 and < 4.0.0")`,
   and `test/core_pin_conformance_test.exs` (`@floor`, `@must_admit`,
   `@must_reject` now reject 3.11.0 and 3.12.0).
2. That this module's Console code matches the contract core **3.13.0 as
   published on Hex** ships (`deps/phoenix_kit/lib/phoenix_kit/console_agent/items.ex`),
   not core PR #1108 at `48487b09b`, which the PR #15 review checked against.
3. That `phoenix_kit_console`'s side (`PhoenixKitConsole.Renderers`,
   `PhoenixKitConsole.Web.GenericReport`) still matches `console_renderers/0`,
   `ConsoleReport.decode/1`, `report/1` and the `"plain"` shapes.
4. Version in the three places (`mix.exs`, `lib/phoenix_kit_web_analytics.ex`,
   the version test) and the 0.13.0 CHANGELOG entry.

## Findings

| Severity | Finding | Status |
| --- | --- | --- |
| IMPROVEMENT - HIGH | No CHANGELOG entry for anything since 0.12.0 | Added (0.13.0) |
| IMPROVEMENT - MEDIUM | Core floor 3.11.0; the Console needs 3.13.0 | Raised to 3.13.0 |
| IMPROVEMENT - MEDIUM | Feature detection for a core without the console agent, dead under the new floor | Removed |
| IMPROVEMENT - MEDIUM | Nothing tested the report through core's own `Items.answer/4` | Test added |
| IMPROVEMENT - MEDIUM | README said nothing about the Console, and still called every chart core's SVG | Fixed |
| NITPICK | `OverviewReport` passed `false` to `breakdown_card`'s `:string` `link` attr | Fixed |
| NITPICK | AGENTS.md said "older cores never call" the console functions | Reworded |
| NITPICK | Two languages on one console (PR #15 finding 6) | Left |
| NITPICK | Hover-only chart figures (PR #15 finding 7) | Left |

### IMPROVEMENT - HIGH: no CHANGELOG entry

PR #15 adds public API (`console_items/0`, `console_renderers/0`,
`PhoenixKitWebAnalytics.ConsoleReport`, `Web.OverviewReport`) and changes
the Overview's look. The 0.13.0 entry records it, the precommit docs gate,
and the floor.

### IMPROVEMENT - MEDIUM: core floor

Raised to `>= 3.13.0 and < 4.0.0` on request. 3.13.0 is the first core
published with `PhoenixKit.ConsoleAgent` (its CHANGELOG: "Modules can
declare items and on-demand reports with `console_items/0`"), and the
version the lock resolves and the suite ran against. Under 3.11/3.12 the
Console items were inert, so the old floor wasn't broken, but it promised
cores this release was never tested on. The build is clean with
`--warnings-as-errors`, so no component added to core in 3.12–3.13 clashes
with a local name (root AGENTS.md, rule 6).

### IMPROVEMENT - MEDIUM: dead feature detection

`ConsoleItems.report_item/0` declared the `:report` item only when
`function_exported?(PhoenixKit.ConsoleAgent.Items, :answer, 3)`. Every
admissible core now has it, so the check is gone and `items/0` is
`[report_item() | figures()]` (the report first, as before). In
`console_items_test.exs` the two tests wrapped in compile-time
`if Code.ensure_loaded?(AgentItems)` are unconditional now, and the count
asserts 8 items with the report first.

Checked against core 3.13.0's `Items.normalize/2`: every item (kinds,
`every`, `sensitivity: :business`, `{m, f}` for `collect`/`query`,
`renderer`) normalises; the test enforces it. `console_items/0` is still
not `@impl`: `PhoenixKit.Module` in 3.13.0 has no such callback (core finds
it with `function_exported?/3`), so `@impl` would be a compile warning.

Left alone on purpose: `Web.CSP`'s feature detection of
`PhoenixKitWeb.CSP.nonce/1` and the test's `put_nonces/1` check. Harmless,
and not part of this release's scope.

### IMPROVEMENT - MEDIUM: the report through core's `answer/4`

The PR #15 tests called `ConsoleReport.answer/1` directly. Core wraps it:
it allows the key only when it is switched on for the link, runs it in a
`Task.Supervisor` task with the report timeout (15 s), and refuses an answer
that isn't JSON-encodable or is over 200 KB. New test in
`console_items_test.exs`: with `%Link{settings: %{"items" => %{"web_analytics.reports" => true}}}`
core answers `{:ok, %{"v" => 1, "overview" => %{"pageviews" => 1}, "plain" => [_ | _]}}`;
with the item off it is `{:error, :not_shared}`. The task process reads the
sandbox because `DataCase` runs `async: false` tests in shared mode.

### IMPROVEMENT - MEDIUM: README

A new "PhoenixKit Console" section lists every item, its kind and cadence,
and the rules a reader should know: off by default, nothing names a person,
the same exclusions as the Overview, untrusted params. "Charts are core's
server-rendered SVG components" now says the Overview's trend is plain HTML
bars (still server-rendered, no JS). The install snippet is `~> 0.13`.

### NITPICK: `false` into a `:string` attr

Was `link={@links? && Filters.link_to(...)}`. Now
`link={card_link(Paths.x(), @filter)}`, with a private `card_link/2` that
answers `nil` for a nil filter (the console). Behaviour unchanged.
`automated_note`'s `link` is a `:boolean` attr and keeps `@links?`.

## Verified, no change needed

- **Core 3.13.0 vs PR #1108.** The published `Items` keeps `answer/4` with a
  default (so `answer/3` is exported), the `:report` normalize clause,
  `@max_answer_bytes 200 * 1024`, `@max_rows 50`, `@max_points 400`.
  Our tables send ≤ 10 rows and series 30 points.
- **Console app side.** `PhoenixKitConsole.Renderers.all/0` needs
  `console_renderers/0` → `%{name => module}` with `decode/1` and `report/1`
  exported, which `ConsoleReport` has. `GenericReport` reads the `"stats"`
  (`pairs: [[label, n, unit]]`), `"series"` (`points`) and `"table"`
  (`columns`, `rows`) shapes that `with_plain/1` builds.
- **Chart maths** (`assign_y_axis/1`, `nice_step/1`): every step is a
  whole number, `Enum.find` always hits (10 × magnitude ≥ raw), an all-zero
  series gets top 1, and `log10` rounding at exact powers of ten only
  picks the next candidate list, which still contains the same step.
- **Translations.** `mix gettext.extract --check-up-to-date` passes after a
  re-extract (my `overview_report.ex` edit moved reference lines only).
  en/et/ru/uk each have 593 entries and no empty `msgstr` (counted with a
  script; `msgattrib` isn't installed here).

## Gate

- `mix test`: 34 doctests, 1,119 tests, 0 failures, against core 3.13.0
  from Hex (the lock).
- `mix precommit` (compile `--warnings-as-errors`, `deps.unlock
  --check-unused`, `hex.audit`, `quality.ci` with `credo --strict` and
  dialyzer, `docs --warnings-as-errors`): passes.
- `mix format --check-formatted`: clean.

## Not done here

- Commit, push, `mix hex.publish`, tag `v0.13.0` and the GitHub release
  are left for the release step (AGENTS.md, "Versioning & Releases").
