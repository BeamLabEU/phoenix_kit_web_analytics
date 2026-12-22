# PR #3 — Ad-click identifiers (0.4.0)

Author: timujinne · Merged: 3036c8e, 2026-10-07

- **#3** `add-ad-click-ids` — `gclid`/`gbraid`/`wbraid`/`msclkid`/`fbclid`/`ttclid`/`li_fat_id`
  are kept in `click_id` + `click_param` (migration V07), and an ad-only
  identifier makes the visit `paid`. 24 files, +607 / −61.

Reviewed together with PR #4 on 2026-10-07, as one pass over both merges. The
combined review, with the baseline and the outcome of both, is `dev_docs/reviews/2026-10-07-ad-click-ids-and-client-ip/CLAUDE_REVIEW.md`.
This file holds this PR's part of it, copied verbatim.

## Verified, no change needed

- **V07 is prefix-safe and fits the name limit.** `add_if_not_exists`,
  `create_if_not_exists`, `prefix:` threaded, bare index names; the longest,
  `phoenix_kit_web_analytics_events_click_param_inserted_at_index`, is 62 chars
  (limit 63). The `CONCURRENTLY` recipe in the moduledoc uses the same names.
- **DNT/GPC still gate the whole hit**, so `click_id` is never stored for an
  opted-out visitor.

## Findings

### IMPROVEMENT - MEDIUM: `click_id` is stored on every hit that carries it, including internal ones

With Google's `url_passthrough` the identifier rides along on every internal
link of an ad visit. `click_referrer_*` correctly ignores it for an `internal`
hit, but the column is still filled, so one ad visit writes N rows with the same
`click_id` and grows the partial `(click_id)` index N-fold. A conversion upload
needs one per session.

**Not fixed.** Storing it only on the session's first hit would need the
collector to know the session before the insert (it stitches inside the same
transaction, so it could), and dropping it from later hits loses nothing the
first doesn't have — but it changes what `click_id` means in the schema after a
release and wants its own test matrix. Worth doing if the index size shows up.

### IMPROVEMENT - MEDIUM: `?gclid=…`/`?msclkid=…` forges "paid" traffic

Any visitor, or the beacon's client-supplied URL, can mark a visit `paid` with
an arbitrary identifier (≤ 255 chars). It is the same trust level as
`utm_medium=cpc` always was, and the BeaconPayload moduledoc now says so; there
is no way to verify an identifier server-side without the ad platform's API.
Recorded so nobody builds a "ROAS" figure on `click_id` without a conversion
check on the platform's side.

## Outcome

Hex was at 0.3.0, so 0.4.0 (this PR) was never published; it ships inside 0.5.0.
