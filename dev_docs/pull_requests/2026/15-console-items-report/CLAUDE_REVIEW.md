# PR #15 — Add what Web Analytics shares with a PhoenixKit Console, and chart hover and scale

- **Author:** Max Don (`mdon`)
- **State when reviewed:** open, 7 commits (`b33ba7d`..`bd7fcca`), based on
  `2599eea` (two commits behind `main`). Reviewed as it would land: `main` with
  the PR merged in.
- **Companion:** core PR #1108 (the console agent, site side). The contract
  checked here is that PR's `PhoenixKit.ConsoleAgent.Items` at `48487b09b`.
- **Reviewed:** 2026-12-14

## What it does

1. `console_items/0` (`ConsoleItems`): seven figures a console may read (visitors
   right now, page views today, a 7-day summary, 30 days of visitors and page views,
   top pages and referrers), plus the Overview as a `:report` item. The `:report` item
   is declared only to a core whose `Items.answer/3` exists.
2. `ConsoleReport`: `answer/1` on the site (the console's params → the Overview's
   numbers as JSON, plus a `"plain"` summary for a console without this module), and
   `decode/1` + `report/1` on the console (JSON → the Overview's assigns → the same
   components). `console_renderers/0` names it.
3. `Web.OverviewReport`: the Overview's tiles, chart and cards, moved out of
   `DashboardLive` so both use one markup. The console passes `filter: nil`, so the
   cards have no links.
4. `traffic_chart`: core's `bar_chart` replaced by HTML bars with a round vertical
   scale, gridlines and an instant hover figure per column. Breakdown bars now sit
   behind the label only.

## Verified, no change needed

- **Core contract.** Every item matches `Items.normalize/2`: kinds, `every`,
  `sensitivity`, and `{m, f}` for `collect`/`query`. Series points are `{Date, n}`,
  which `point_time/1` encodes. Table rows are ≤ 10 (core caps at 50).
  `function_exported?(Items, :answer, 3)` is true on #1108 because
  `answer/4` has a default argument.
- **Answer size vs core's 200 KB cap.** `bucket_for/1` charts at most 92 days by
  day and anything longer by month, so the series stays near 100 points even for
  "all". With 8-row lists the answer is a few KB to a few tens of KB.
- **Untrusted params.** Only a known period, two dates and two switches are read.
  `Reports.filter/1` normalises the rest. A non-map answers the default.
- **Console-side rendering of a remote answer.** Labels go through HEEx (escaped).
  Every `style=` value is computed from numbers that `decode/1` has already
  type-checked. Rows, labels and points are capped (50 rows, 300 chars,
  800 points). A short answer gives all-`nil` maps, and `delta/2`, `delta_pp/2`
  and the formatters all handle `nil`.
- **Nothing names a person.** The report carries what the site's own Overview
  shows. Interaction targets are reduced before they are stored: the client
  script keeps only the scheme of a `mailto:`/`tel:` link, and only host + path of
  an outbound one. So the console sees nothing the site admin doesn't.
- **Load.** Every `Reports` call goes through `ReportCache` (single-flight, 30 s),
  so a console asking every 30 s costs one set of queries per period.
- **No LiveView lifecycle change.** `DashboardLive` still loads in
  `handle_params`, and the extraction is markup-only.

## Findings

### 1. BUG - MEDIUM — three new strings with no translations — **fixed**

`traffic_chart`'s hover figure (`ngettext("visitor", "visitors")` and
`ngettext("page view", "page views")`) and `ConsoleReport`'s
`gettext("Average visit")` were never extracted. `priv/gettext` was untouched by
the PR, and `mix gettext.extract --check-up-to-date` failed on the merged tree. On
an Estonian, Russian or Ukrainian admin page every hover figure read "13 page views"
in English. AGENTS.md: "fill en/et/ru/uk — none may stay empty".

Fix: extracted with `--merge --no-fuzzy`, then filled all four catalogues, using
three plural forms for ru/uk and the partitive for et ("5 lehevaatamist"). The large
`.pot`/`.po` diff is mostly reference-line churn, because the Overview's strings
moved from `dashboard_live.ex` to `overview_report.ex`.

### 2. IMPROVEMENT - MEDIUM — a reversed custom range from a console became "last week" — **fixed**

`ConsoleReport.custom_range/1` parsed the dates itself and rejected a pair with
`to < from`. The Overview's own URL (`Reports.custom_range/3`) swaps such a pair. So
the same question gave a different period on the console than on the site, and the
console's period picker then showed the fallback week under "Custom range". The
parsing also duplicated what `Reports` already does: the 2000-01-01 floor, the
`today` ceiling, ISO strings.

Fix: read the dates with `Reports.custom_range/3` and keep only the two-year cap on
top of it. A range from 0001 to 9999 still falls back, because clamped it is
2000-01-01..today. The test now asserts that a reversed pair is swapped, and that
the clamped wide range respects the cap.

### 3. IMPROVEMENT - MEDIUM — the chart leaves core's `bar_chart`, against a stated rule — **docs fixed, design kept**

AGENTS.md said "Charts are core's SVG components (`bar_chart` etc.)". The
`traffic_chart` @doc still described "core's server-rendered SVG `bar_chart`". After
this PR, `bar_chart` is no longer used anywhere in `lib/`.

The PR doesn't explain the switch, but it is defensible. A native SVG `<title>`
appears only after the browser's tooltip delay and only over a bar, while the PR
wants an instant figure over the whole column, empty days included. No charting
library was added, and the chart is still server-rendered with no JS.

Recorded alternative: core ≥ 2.63 (the floor is 3.11) has `bar_chart`'s
`y_max`, documented for exactly this shape ("a round figure the page also prints
beside its own axis"). That would keep core's bars and still give the scale, but not
the instant hover.

Fix: the rule now reads "server-rendered: core's SVG components, or plain HTML/CSS
where they can't do the job", naming this case. The @doc describes what is drawn,
and why it isn't `bar_chart`.

### 4. IMPROVEMENT - MEDIUM — AGENTS.md didn't know the new modules — **fixed**

The architecture section lists every file, and it now lists
`web/overview_report.ex`, `console_items.ex` and `console_report.ex`. The entry also
covers the rules a later change must keep:
- the callbacks are not `@impl`;
- every item stays off until the site admin switches it on;
- params are untrusted;
- `decode/1` must not crash;
- a shape change bumps `"v"`.

### 5. NITPICK — an unreachable `"(direct)"` label — **fixed**

`ConsoleItems.top_referrers_7d/0` passed `default_label: "(direct)"`, but the
referrer dimension filters out rows without a source (`Dimensions.restrict/2`:
`not is_nil(referrer_source)`, medium not `none`). The argument is removed.

### 6. NITPICK — two languages on one console — not changed

The `"plain"` summary is translated with `gettext` when the site answers, in that
process's locale (core's task, so normally the default locale). `ConsoleItems`
titles and labels are English literals, because they travel in the manifest, which
the console shows as given. A console can therefore show a Russian plain report next
to English item titles. Fixing it means the console sending its locale with the
question. That belongs to the protocol (#1108), not this module.

### 7. NITPICK — hover-only figures — not changed

Tailwind v4's `hover:` applies only under `(hover: hover)`, so phones get no figure,
and keyboard users can't reach one. That matches what core's SVG `<title>` gave
before (also hover-only), so it is not a regression. The chart keeps `role="img"`
and an `aria-label`.

### 8. NITPICK — `link={@links? && …}` passes `false` to a `:string` attr — not changed

`OverviewReport` passes `false` to `breakdown_card`'s `attr :link, :string`. It works
(`:if={@link}`, and attr types are not checked at runtime), so it is left alone.

### 9. NITPICK — an "undefined module" warning on every test run — **fixed**

`console_items_test.exs`'s first test guarded a direct call to
`PhoenixKit.ConsoleAgent.Items.normalize/2` with a runtime `if`, so the call was
still compiled. Against any published core (none has the console agent yet), every
`mix test` printed `PhoenixKit.ConsoleAgent.Items.normalize/2 is undefined`. The
third test avoids this with a compile-time `if`. The normalizer check is now a test
of its own inside the same kind of compile-time `if`. (`apply/3` would also silence the
warning, but `credo --strict` rejects it.) `mix precommit` compiles `lib/` only, so the
gate never saw the warning.

## Gate

On `main` with the PR merged in, before any change: 34 doctests, 1,116 tests,
0 failures, plus the warning in finding 9.

After the fixes:
- **Against core 3.12.0 from Hex (the pin):** 34 doctests, 1,116 tests (two more, both core-only,
  against a core with the agent), 0 failures,
  no warnings. `mix gettext.extract --check-up-to-date` is clean, and no `msgstr`
  is left empty in any language.
- **Against core PR #1108 (`PHOENIX_KIT_PATH`):** the console, chart and web
  tests (194 tests, 2 doctests) pass, including the core-only "core encodes every
  collector's value" test.

`mix precommit` (compile `--warnings-as-errors`, `deps.unlock --check-unused`,
`hex.audit`, `quality.ci` with `credo --strict` and dialyzer, `docs
--warnings-as-errors`): passes.
