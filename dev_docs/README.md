# dev_docs

Notes for people and agents working on this repository: reviews, plans,
handoffs, investigations. Nothing here is published: the Hex package is
`lib priv .formatter.exs mix.exs README.md CHANGELOG.md LICENSE`. The layout
is core's (`phoenix_kit/dev_docs/README.md`); the rules are in `AGENTS.md`,
"Pull Requests and reviews".

## Where a document goes

| Folder | What | Name |
|--------|------|------|
| `pull_requests/` | One folder per pull request, and nothing else. The only folder with a year level. | `{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
| `release_reviews/` | A review of everything since the last release, made before the next one, filed under the version it prepares. | `{version}/{AGENT}_REVIEW.md` |
| `reviews/` | Every other review: direct commits, a batch of merges, a topic, a week. | `{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |
| `handoffs/` | A note for whoever picks the work up next: a session handoff, a bug report or a spec sent by a host or another module. | `{YYYY-MM-DD}-{topic}.md` |
| `plans/` | The design of a change, written before or during it. | `{YYYY-MM-DD}-{topic}.md` |
| `investigations/` | The diagnosis of one bug or failure mode. | `{YYYY-MM-DD}-{topic}.md` |
| `audits/` | A pattern checked across the whole codebase at one date. | `{YYYY-MM-DD}-{topic}-audit.md` |
| `guides/` | How a part of the module works, for contributors. | `{YYYY-MM-DD}-{topic}.md` |

Folders are made when their first document is written. `todos.md` is the one
other file allowed directly in `dev_docs/`.

## Reviews

- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`,
  `GEMINI_REVIEW.md`, …) and never edits another agent's. Agents reviewing
  the same thing share the folder.
- **A release review** is filed under the version it is for:
  `release_reviews/0.13.0/` holds the review of `v0.12.0..HEAD` made for
  0.13.0. When the same agent reviews the same release a second time, the
  later file carries the date: `CODEX_REVIEW_2026-11-21.md`.
- **A review with no release and no single PR** is filed by the day of the
  review: `reviews/2026-11-05-direct-commits/`.
- **A review of several PRs at once** writes one file per PR under
  `pull_requests/`, and its summary under `reviews/`.
