# PR #14 review

Reviewed the 14-day preset and custom UTC date ranges across the report queries, LiveView filters, drill-down links, event feed, translations and tests. [Pull request #14](https://github.com/BeamLabEU/phoenix_kit_web_analytics/pull/14)

| Severity | Finding and fix |
| --- | --- |
| BUG - MEDIUM | The monthly chart looked up the oldest event and rollup across the entire database. Traffic outside the range or on another path could add years of empty bars. Custom and all-time charts now start from the first matching pageview month in the raw and rolled results already fetched. An empty selection shows its final month. Tests cover unrelated traffic and pruning across the rollup boundary. |
| BUG - MEDIUM | Switching from All time to Custom range produced a URL with no dates. Reopening that bookmark on another day changed the report. The filter form now writes both effective dates using the same validation, clamping and ordering as the report. The LiveView test checks the bookmarked dates. |
| IMPROVEMENT - MEDIUM | The PR reported an intermittent failure in the session-timeout test. Its two hits could straddle the midnight UTC visitor-ID rotation. The fixture now places them two hours apart on the same UTC day so the test isolates session expiry. |

The PostgreSQL-backed suite passed with 1,103 tests and 33 doctests. Gettext extraction confirmed that all four catalogues contain the four new translations.

The project gate passed, including strict Credo and Dialyzer with the repository’s four configured ignores.
