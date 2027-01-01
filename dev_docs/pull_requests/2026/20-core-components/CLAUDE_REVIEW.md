# PR #20 — Use core's shared pieces: migration reader and components

- **Author:** Max Don (`mdon`)
- **State when reviewed:** open, 7 commits (head `c053452`), based on `8ac5d3a`
- **Reviewed:** 2027-01-01, against core 3.15.0 from Hex. Merged as `f4ffa92`; fixes in `4929c61`.

On the merged PR, before fixes: 37 doctests, 1238 tests, 0 failures.
After the fixes: 37 doctests, 1243 tests, 0 failures (1 excluded: it needs a local
`phoenix_kit_console`). Every step of `mix precommit` passes, run separately.

The layout findings were measured: both pages rendered from seeded data by `main`, by the PR
and by the fix, with daisyUI 5 CSS, in headless Chromium at 390 and 1280 px. Core's `TableFit`
hook did not run there, so which columns it drops was judged from its documentation.

## Findings

| Severity | Finding | Status |
| --- | --- | --- |
| BUG - HIGH | The Bots table squeezes "Why" to one word a line, on a desktop too | Fixed |
| BUG - MEDIUM | On a phone the Bots page scrolls sideways | Fixed |
| BUG - MEDIUM | One visit shows two start times, UTC in the list and local on its page | Fixed |
| IMPROVEMENT - MEDIUM | "Why" and the score are the first columns dropped | Fixed |
| IMPROVEMENT - MEDIUM | The Events feed shows a time with no date for other days | Fixed |
| NITPICK | A tile's card no longer fills the height of its row | Fixed |
| NITPICK | A long address in the groups table is cut off | Fixed |
| NITPICK | AGENTS.md and two comments described the old chart, floor and reader | Fixed |
| NITPICK | Periods and chart days are UTC while times are local | Left |

### 1. BUG - HIGH: "Why" one word a line

`<.table_default fit>` also packs: every column but the lead one is set to 1px and grows only
to its longest word. The reasons are badges whose text wraps, so at 1280 px "Why" went from
406 to 104 px and a row with six reasons from 125 to 433 px high. Core's documentation names
the case: `fit_pack={false}` for a prose column that must wrap. **Fixed** with that and a
minimum width for "Why": 125 px again on a desktop, and 181 px on a phone, where `main` also
had 433.

### 2. BUG - MEDIUM: the page scrolls sideways on a phone

Core's `stat_card` `:info` panel is 16rem wide at every width and takes up room while closed.
"Likely bots" is in the right column on a phone, so the page became 552 px wide on a 390 px
screen. Changing `info_align` would not do: with a longer label ("Подозрительные", "Keskm.
külastus") the (i) of a left tile is far enough right to do the same. **Fixed:** the tile stays
core's card, with this module's `info_tip/1` (full width on a phone, closed it takes no room)
in the card's icon slot. The (i) is now before the label. It also names the figure for a screen
reader again, where core's says "More information" on every tile.

### 3. BUG - MEDIUM: two times for one visit

The PR moved a visit's page to the viewer's time zone and dropped its "UTC", but left
`format_time/2` (Sessions, Right now) in UTC because the component gets no viewer. Opening a
visit listed at 20:30 showed 22:30. **Fixed:** `sessions_table` takes `viewer`, and
`format_time/3` goes through `Date.for_viewer/3`, "today" included. A test reads one visit on
all four pages.

### 4. IMPROVEMENT - MEDIUM: which columns go

"Why" had the highest priority number, which goes first, then the score. They are what the page
is for. Only "Last seen" may go now; past that the table scrolls, as before the PR.

### 5. IMPROVEMENT - MEDIUM: the Events feed

It shows events of the whole period with the time alone. In local time even "Today" (a UTC day)
can hold rows of the viewer's yesterday. It uses `format_time/3` now: the date is there
unless the row is from today.

### 6. Left: UTC periods

Report periods, chart buckets and daily totals stay UTC days, since the rollups are stored per
UTC day. A viewer far from UTC can see an event near midnight under the neighbouring day.

## Verified, no change needed

- **Version reader.** `unmarked_version: 1` and the bare-number marker match what installed
  sites carry; `record_version/2` writes the same comment. Core's module-migration code
  handles a coordinator that raises, and nothing in this module calls the runtime reader.
- **Chart.** Same round steps, labels, Tab stops and names as the old one; a missing or
  negative count is an empty day.
- **Translations.** "Newer", "Older" and "pp" now come from core, which has them in et, ru and uk.
- **`nav_tabs`** sends the same `open_tab` event with `tab`, and leaves patch paths as given.
- **Floor.** `cursor_pager` and the other pieces first shipped in 3.15.0, so
  `>= 3.15.0 and < 4.0.0` is the right floor.

## Earlier pull requests against core 3.15.0

#18 and everything before it were already reviewed (#13 and #14 by other agents, and in the
release reviews). The module compiles on 3.15.0 with warnings as errors and the whole suite
passes; nothing in them needed a change for this core.
