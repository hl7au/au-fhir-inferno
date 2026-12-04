# Results board: operator notes

A vendor who ran a test session here can publish a redacted summary of it, get a badge,
and appear on an unranked board per IG version. The code is
`lib/inferno_platform_template/results_board/` (module `InfernoPlatformTemplate::ResultsBoard`),
wired in `config.ru` next to the feedback intake, with Jekyll pages under `web/board/`
and `web/assets/scripts/board.js`.

## Turning it on

Everything is off unless `RESULTS_BOARD_ENABLED=true` on the web pod. Off, the
middleware passes every request through (its own paths included), no footer link is
added and the pages show "not enabled here". Merging the code changes nothing in an
environment that does not set the variable.

| Variable | Default | Meaning |
|---|---|---|
| `RESULTS_BOARD_ENABLED` | unset | `true` turns the board on (web pod; the worker does not need it) |
| `RESULTS_BOARD_EXPIRY_MONTHS` | `12` | months from a run's finish to its entry's expiry (1 to 60) |
| `RESULTS_BOARD_VALIDATOR_LABEL` | unset | text shown as the validator, for example `validator-wrapper 1.0.68`; the validator URL itself is never published |
| `TX_SERVER_URL` | (existing) | its hostname is shown as the terminology server when it is an `https` URL |
| `REDIS_URL` | (existing) | limits and the kill switch |

## Tables

`board_publishers` and `board_entries` live in Inferno's database. They are created
idempotently (`CREATE TABLE IF NOT EXISTS` in one transaction) by
`ResultsBoard::Schema.ensure!`, which runs at web boot when the board is enabled, from
`rake db:migrate` when it is enabled, and from every `board:` rake task. They are not a
`db/migrate` step because those migrations run only under `RESULT_DURATION_ENABLED`, on a
hard-coded Postgres connection, and never against the sqlite test database. Nothing
references `test_sessions`, so session purges do not touch board entries.

## Routes

Reads (public, `Cache-Control: no-store` except the badge):

- `GET /board/api/config`: enabled, paused (kill switch, or Redis unreachable), notice
- `GET /board/api/boards`: suites with at least one live entry
- `GET /board/api/boards/:suite_id`: live, unexpired entries, alphabetical, no rank or score
- `GET /board/api/entries/:id`: the public entry; expired, superseded and withdrawn entries stay readable and say so
- `GET /board/api/entries/:id/summary`: the stored summary document byte for byte; its SHA-256 is the evidence digest
- `GET /board/fhir/metadata`, `GET /board/fhir/TestReport/:id`, `GET /board/fhir/TestReport?testscript=<suite id>`
- `GET /board/badges/:id.svg`: `max-age=300`, no cookie

Writes (same-origin `Origin`, JSON, 4 KB body cap, Redis limits, fail closed, bodies and
session IDs never logged):

- `POST /board/api/preview {sessionId}`: the exact summary that would be published
- `POST /board/api/entries {sessionId, publisher | publisherSlug + managementToken, consent}`
- `DELETE /board/api/entries/:id` with `Authorization: Bearer <management token>`: withdraw

Pages: `/board/`, `/board/suite/?id=`, `/board/entry/?id=`, `/board/publish/?session=`.
Each AU suite's footer gets "Publish this result" while the board is enabled; the
banner adds `?session=` on click, as it does for feedback.

## Who may publish

`ResultsBoard::SessionOwnership.owner?(request, session_id)` is the only ownership
decision. Its interim answer is "the session exists", which is no weaker than Inferno's
own API today. It is to be replaced by the session ownership contract from
hl7au/au-fhir-inferno#248.

## Limits and kill switch

Publishes: 10 per source (IPv4 address or IPv6 /64) per hour, then 100 per hour and 300
per day overall. Previews: 60 per source per hour, 1,000 overall per hour. Withdrawals:
20 per source per hour. To pause previews and publishes at once, from the
`inferno-redis` pod:

```
redis-cli SET board:disabled 1
redis-cli DEL board:disabled
```

Reads keep working and withdrawals stay allowed while paused. As with
`feedback:disabled`, the key is lost if Redis restarts without saving.

## Rake tasks

```
bundle exec rake board:seed_demo                                  # synthetic demo data, idempotent
bundle exec rake "board:set_verification[<slug>,endpoint_verified]"
bundle exec rake "board:withdraw[<entry id>]"                     # moderator withdrawal, no token
```

Verification levels are `self_declared` (the only one the UI can set),
`endpoint_verified` and `organisation_verified`. The seed creates five publishers named
"Synthetic Vendor ..." with "(demo)" products, flagged synthetic and labelled so on
every page.

## What is and is not stored

Stored per entry: suite ID, title and version; IG short name, package and version; kit
name and version; Inferno Core version; the validator label and terminology hostname
above; run finish, publish and expiry times; status (`published`, `superseded`,
`withdrawn`); scope (`full_suite` or `partial`); the summary (counts by outcome for
required and optional tests, per reporting group, and one row per test with its ID,
number, title, outcome and optional flag, titles taken from suite metadata); the
evidence digest; and `FeedbackReference.for(session_id)`, a slow one-way hash kept only so
maintainers can find the run's traces. That reference is never returned by any endpoint.

Stored per publisher: a random public slug, the declared organisation, product and
product version, the verification level, a synthetic flag, and the SHA-256 of a 256-bit
management token (the token is shown once and never stored).

Never stored or returned: the session ID, run or result IDs, inputs, outputs, result
messages, requests, responses, headers, tokens or the tested endpoint URL. The summary
builder selects only `test_id`, `result` and `updated_at` from Inferno's `results` table.
