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
| `INFERNO_HOST` | (existing) | the origin every absolute board URL (entry, badge, TestReport, event pages) is built from; unset, the request's own scheme and `Host` header are used. `X-Forwarded-Host` is never trusted, and a write's `Origin` must match the request's own origin or this one |
| `REDIS_URL` | (existing) | limits and the kill switch |
| `RESULTS_BOARD_EVENT_CODE_AU_PS_DEMO_2026` | unset | the demo event's registration code (each event file names its own variable); unset means registration is closed |
| `RESULTS_BOARD_SEED_PRINT_TOKENS` | unset | `true` prints seeded demo team tokens from `board:seed_demo` (local use only) |

## Tables

`board_publishers` and `board_entries` live in Inferno's database. They are created
idempotently (`CREATE TABLE IF NOT EXISTS` in one transaction) by
`ResultsBoard::Schema.ensure!`, which runs at web boot when the board is enabled, from
`rake db:migrate` when it is enabled, and from every `board:` rake task. They are not a
`db/migrate` step because those migrations run only under `RESULT_DURATION_ENABLED`, on a
hard-coded Postgres connection, and never against the sqlite test database. Nothing
references `test_sessions`, so session purges do not touch board entries.

## Routes

Reads (public, `Cache-Control: no-store` except the badge). Every list route returns at
most 500 rows (`Store::LIST_LIMIT`) in a stable order and reads only the columns it shows:
a board lists its 500 most recently published live entries (then alphabetically), using
required-test counts copied into `board_entries` at publish (backfilled at boot for older
rows) rather than parsing each summary; a TestReport search returns at most 50
(`Store::SEARCH_LIMIT`), the most recent first, since each is a whole TestReport; the
leaderboard ranks every listed team from one best and one latest attempt per team and lists
the first 500; the exchange, report lists and a team's own attempts (its latest 500) never
read document content or summaries. Reads are not rate limited by the board; that belongs at
the gateway in front of it.

- `GET /board/api/config`: enabled, paused (kill switch, or Redis unreachable), notice
- `GET /board/api/boards`: suites with at least one live entry
- `GET /board/api/boards/:suite_id`: live, unexpired entries, alphabetical, no rank or score
- `GET /board/api/entries/:id`: the public entry; expired and superseded entries stay readable by id and say so
- `GET /board/api/entries/:id/summary`: the stored summary document byte for byte; its SHA-256 is the evidence digest
- `GET /board/fhir/metadata`, `GET /board/fhir/TestReport/:id`, `GET /board/fhir/TestReport?testscript=<suite id>`

A withdrawn entry answers every read with its id, the status `withdrawn` and the date only:
no names, counts, tests or digest. The entry route returns that with 200 (the page shows
"This entry was withdrawn by its publisher"), the summary with 410, and the TestReport read
with 410 and an OperationOutcome; boards and searches leave it out, and its badge says
"withdrawn". A superseded entry is different by choice: its publisher replaced it rather
than withdrew it, so it stays readable by direct id with its content, flagged superseded,
off every board, and with no link to the entry that replaced it.
- `GET /board/badges/:id.svg`: `max-age=300`, no cookie

Writes (same-origin `Origin`, JSON, 4 KB body cap, Redis limits, fail closed, bodies and
session IDs never logged):

- `POST /board/api/preview {sessionId}`: the exact summary that would be published
- `POST /board/api/entries {sessionId, publisher | publisherSlug + managementToken, consent}`
- `DELETE /board/api/entries/:id` with `Authorization: Bearer <management token>`: withdraw

Pages: `/board/`, `/board/suite/?id=`, `/board/entry/?id=`, `/board/publish/#session=`.
Each AU suite's footer gets "Publish this result" while the board is enabled; the
banner adds `#session=<id>` on click. The session ID travels in the URL fragment, which
the browser never sends to a server, so it is in no request line or ingress access log;
the page reads it into memory when its script first runs and removes it from the address
bar and history with `history.replaceState` before making any request. The old
`?session=` form is not accepted (nothing else links that way); a page opened with one
removes it from the address bar and ignores it. The board pages share the site layout,
which loads jQuery and Popper from cdnjs.cloudflare.com and Bootstrap from cdn.jsdelivr.net
in `<head>`; those scripts run before the board's own and could read the fragment while it
is still there.

## Who may publish

`ResultsBoard::SessionOwnership.owner?(request, session_id)` is the only ownership
decision. Its interim answer is "the session exists", which is no weaker than Inferno's
own API today. It is to be replaced by the session ownership contract from
hl7au/au-fhir-inferno#248.

### One owner per name

An organisation and product name pair, compared after NFKC normalisation, case folding and
whitespace collapsing, belongs to the first publisher that used it
(`board_publishers.name_key`, unique, so it holds when two publishes race). A new publisher
under a taken pair gets 409 saying the names are taken and that their owner publishes with
the publisher reference and management token. Event team names work the same way within
one event. This stops duplicate names on a board; it does not stop someone taking a name
first, which is what verification (below) is for. Rows created before the key existed are
backfilled at boot, oldest first; a later duplicate keeps no key and still publishes by its
slug and token.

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

Organisation, product and event team names are NFKC-normalised, then refused when they
carry a web address, a session link or ID, a certification or compliance word anywhere
(`Declaration::CLAIMS`, matched inside words, so `HL7_AU_Certified` is caught), or Latin
letters mixed with Cyrillic or Greek ones (a lookalike letter hiding a claim). Accented
Latin is fine. Report notes are NFKC-normalised before their web address and session link
checks; the claims filter does not apply to notes.

Never stored or returned: the session ID, run or result IDs, inputs, outputs, result
messages, requests, responses, headers, tokens or the tested endpoint URL. The summary
builder selects only `test_id`, `result` and `updated_at` from Inferno's `results` table.

## Events

An event is a time-boxed connectathon track with scoring and an interop exchange. It is
the only place the board ranks anything: the event leaderboard is a game for that event,
says so on every page and in every response (`game`), and carries the same notice as the
standing boards. Standing boards stay unranked and never show event teams or scores.

Code: `event_config.rb`, `event_scoring.rb`, `event_evidence.rb`, `event_document.rb`,
`store_events.rb`, `presenter_events.rb`, `event_fhir.rb`, `event_api.rb`,
`screenshot.rb`, `event_archive.rb` and `event_seed.rb` under
`lib/inferno_platform_template/results_board/`; pages under `web/board/event/` with
`web/assets/scripts/board-event.js`.

### The event file

One YAML file per event, `config/board_events/<event-id>.yml`. Every file is loaded and
validated when the board boots (`config.ru` while enabled, and every `board:` rake task).
An unknown key, a missing key or a bad value stops the boot with the file and key named,
for example `au-ps-demo-2026.yml: unknown key scoring.generatd`.

| Key | Required | Meaning |
|---|---|---|
| `id` | yes | lower-case letters, digits and hyphens; must equal the file name |
| `name` | yes | up to 120 characters |
| `description` | no | plain text, up to 1000 characters |
| `link` | no | an `https` URL for the event's own page |
| `starts_at`, `ends_at` | yes | ISO 8601 with an offset; submissions are accepted between them |
| `practice_ends` | no | ISO 8601 with an offset, at or before `starts_at`; practice runs until then |
| `suites` | yes | the AU PS suite ids the event scores (`au_ps_...`, no CI-build suites) |
| `registration.code_required` | yes | `true` or `false` |
| `registration.code_env` | when a code is required | the environment variable holding the code; the code is never in the file |
| `scoring.generated`, `.retrieved`, `.pasted` | no | base points per path (60, 40, 10) |
| `scoring.per_section`, `.sections_cap` | no | section points (10 each, cap 100) |
| `scoring.must_support_max` | no | must-support coverage points (60) |
| `interop` | no | `true` (default) turns the exchange on |
| `archived` | no | `true` makes the live event read-only (every write answers 409) |
| `archive_note` | no | shown on the archive |
| `screenshot_storage_mb` | no | total report screenshot storage for the event, in MB (200); past it, screenshots are refused with 507 and a report can still be sent without one |

With `code_required: true` and the variable unset, registration is closed, not open.
The shipped demo event is `au-ps-demo-2026` ("AU PS practice track (demo)"), whose code is
read from `RESULTS_BOARD_EVENT_CODE_AU_PS_DEMO_2026`.

States, in order of precedence: `archived`, `ended` (at or after `ends_at`), `live` (at or
after `starts_at`), `practice` (before `practice_ends`), `upcoming`. Registration is open
while upcoming, practice or live; submissions and reports while practice or live.

### Event routes

Reads (public unless noted, `Cache-Control: no-store`):

- `GET /board/api/events`: every event and its state
- `GET /board/api/events/:event`: public config, state, points and the rules in words
- `GET /board/api/events/:event/leaderboard`: listed teams ranked, with score, breakdown, path, attempts, the time the score was reached and `latestUnscored`; during practice, the practice board
- `GET /board/api/events/:event/exchange`: shared documents with their sections, size and report count
- `GET /board/api/events/:event/reports[?document=<id>]`, `GET .../reports/:id`
- `GET /board/api/events/:event/reports/:id/screenshot`: the stored bytes with the detected type, `X-Content-Type-Options: nosniff`, `Content-Disposition: inline; filename="report-screenshot.png"` (or `.jpg`) and `Content-Security-Policy: default-src 'none'`
- `GET /board/api/events/:event/team` with the team token: the team, its attempt history and standing
- `GET /board/fhir/Bundle/:id`: a shared document, `application/fhir+json`. Needs the token of a team registered in the same event, and is refused once the event is archived (the archive has its own copy). There is no anonymous read, even behind the VPN: the design makes the exchange registration-gated, and a document is FHIR content. A superseded or unshared document answers 410
- `GET /board/fhir/DocumentReference/:id`: a report as FHIR (custodian = the document's team, author = the reporting team, `context.related` = the Bundle, attachment = the screenshot by URL, never inline)

Writes (JSON, same-origin `Origin`, Redis limits and the `board:disabled` kill switch,
fail closed, bodies, tokens and session IDs never logged). Every write runs its cheap
checks before reading a byte of the body: method and path, content type, `Content-Length`
against the route's cap (411 without one), the event's state, the kill switch, the team
token, the limiter; only then is the body read, parsed, validated and (for a screenshot)
decoded:

- `POST /board/api/events/:event/teams {organisation, product, listed, registrationCode?, consent: {notCertification, testDataOnly}}`: 201 with `teamToken`, shown once
- `POST /board/api/events/:event/team {listed}` with the token: change listing
- `POST /board/api/events/:event/submissions {sessionId, shareDocument, syntheticDataOnly}` with `Authorization: Bearer <team token>`. This route alone also accepts a request with no `Origin` header when it carries a bearer token, so a CI job can submit with curl; a request with a foreign `Origin` is still refused. The bearer token is not something a browser attaches by itself, which is what the Origin check guards against. The session owner check applies in full.
- `POST /board/api/events/:event/reports {documentId, outcome, note?, screenshot?, consent: {publicReport}}` with the token; body cap about 2 MB. One report per reporting team per document: a new one replaces the team's earlier report on that document, screenshot included (a unique index holds this). A screenshot that would take the event past `screenshot_storage_mb` is refused with 507 and the reason
- `DELETE /board/api/events/:event/reports/:id` with the token: a team deletes its own report
- `DELETE /board/api/events/:event/documents/:id` with the token: a team unshares its own document (the exchange page's "Unshare my document"); the content is deleted and the row kept as a tombstone, so reports on it say `documentStatus: withdrawn`

Limits per source per hour, then for everyone per hour: registrations 30 and 300,
submissions 120 and 2,000, reports 120 and 1,000, listing changes 60 and 600 (sized for a
connectathon room behind one address). Report deletion uses the withdrawal bucket and,
like withdrawal, ignores the kill switch; so does unsharing a document.

A scripted (CI) submission needs two credentials. The team token proves which team is
submitting (`Authorization: Bearer`). The session's owner key proves the caller owns the
session: under the #248 session access contract (PR #253) a browser proves it with the
`__Host-inferno_session_keys` cookie (`inferno_session_keys` over plain http), and a script
with the header `X-Inferno-Session-Key: <owner_key>`, where `owner_key` comes from the
script's own `POST /api/test_sessions` response. `SessionOwnership.owner?` reads both
forms from the same request, so the script sends both headers:

```
# 1. Create the session; keep its id and owner key from the response.
curl -sS -X POST "https://<host>/api/test_sessions?test_suite_id=au_ps_v100" > session.json
SESSION_ID=$(jq -r .id session.json)
OWNER_KEY=$(jq -r .owner_key session.json)

# 2. Run the AU PS groups against your endpoint with the same X-Inferno-Session-Key
#    header on every call, and wait for the run to finish.

# 3. Submit the finished session to the event.
curl -sS -X POST https://<host>/board/api/events/au-ps-demo-2026/submissions \
  -H "Authorization: Bearer $TEAM_TOKEN" \
  -H "X-Inferno-Session-Key: $OWNER_KEY" \
  -H 'Content-Type: application/json' \
  -d "{\"sessionId\":\"$SESSION_ID\",\"shareDocument\":false}"
```

The field name `owner_key` in the session response is as #253 describes it and has not been
checked against that PR's code here. Until #248 merges, this image falls back to "the
session exists" and ignores the owner key header. The event pages need nothing extra: their
requests are same-origin and carry the cookie by default.

Pages: `/board/event/?id=`, `/board/event/join/?id=`, `/board/event/submit/?id=#session=`
and `/board/event/exchange/?id=`. AU PS suites an open event accepts get a "Submit to
event: <name>" footer link; the banner adds `#session=` on click, and the submit page reads
it and drops it from the address bar before any request, as the publish page does. The team token is typed into the page and kept
in page memory only, never in browser storage.

### Scoring, as implemented

A submission is read in-process after `SessionOwnership.owner?`. The board builds the
stage 1 summary (refusing unfinished runs as publishing does), checks the suite is one the
event accepts, then looks at the AU PS kit's three bundle groups:

| Path | Kit group | Base |
|---|---|---|
| `generated` | Generate AU PS using IPS $summary | 60 |
| `retrieved` | Retrieve AU PS Bundle; also the Bundle instance group when it read the Bundle by ID from the server | 40 |
| `pasted` | AU PS Bundle Instance with a pasted bundle | 10 |

A path ran when its acquisition test has a pass, fail or error. A session with no path run
is refused (422) and not recorded.

- **Gate.** A path passes when every required test in its group has a result, none
  failed or errored, its AU PS Bundle validation test (`..._bundle_validation_bundle_valid`)
  passed in the same run that obtained the document, and no other required test was
  omitted or skipped. Required means the test is not optional and is in no optional group
  (the kit's custodian, attester and undefined-sections groups are optional). The kit
  omits its validation test when "AU PS Bundle Validation" is unticked in "Validate
  Against", so an omit there is not a pass. `EventScoring::OMIT_ALLOWED` names the few
  required tests that may omit or skip, each with the kit's reason: IPS Bundle validation
  (off by default), the author checks (a Device author, or a type with no Must Support
  sub-elements or identifier slices) and the subject sub-element check (a type with no
  Must Support sub-elements). The scored path is the highest-value path that passed.
  With none, the attempt scores 0 and is `unscored_retry` (below), `not_validated` (a
  path that otherwise passed but was not validated, with the message "run the group with
  AU PS Bundle Validation ticked") or `failed`.
- **Sections.** +10 per distinct populated Composition section, cap +100. Distinct by the
  first coding with both system and code, else by the trimmed, case-folded title; sections
  with neither count as one. Populated means at least one `entry.reference` that matches an
  entry's `fullUrl`, or a resource's `ResourceType/id`. `emptyReason`, display-only entries
  and dangling references do not count. The stored breakdown keeps only section codes the
  IG names (read from the kit's own `composition_metadata.yaml`) and a count of others,
  never a title or code from the document.
- **Must-support coverage, up to +60.** The kit reports must-support checks as distinct
  tests: 17 per path in `au_ps_inferno` 1.1.0 (bundle, four composition checks, and subject,
  author, custodian and attester element, sub-element and identifier-slice checks), matched
  by test id. A check counts when it passed and the kit recorded no warning or error message
  on it; the kit passes these tests when only optional must-support elements are missing and
  says so with a warning, so a bare pass is not "with data". A skip (no custodian, no
  attester) does not count. Points are 60 x counted / 17, rounded down. Only message types
  are read for this, never message text. This is the kit's own report, not an estimate from
  the document; it is still coarse, because one warning on a composition check costs that
  whole check.
- **No per-resource points.**
- **Standing** is a team's best scored attempt. Ties go to the team that reached the score
  first (then the earlier attempt). Failed, not validated and unscored attempts score
  nothing and never lower a standing. Ranks are among listed teams only.

Each attempt stores its state, path, score, breakdown (base, sections, must-support, the
required-test counts in the scored path and the outcome of every path that ran), the
suite, IG, kit and Inferno Core versions, the validator label, the stage 1 summary and its
SHA-256, and `FeedbackReference.for(session_id)` (never returned or archived).

### Unscored attempts and how far to trust the detection

An attempt is `unscored_retry` when no path passed and, in some path that ran, every failed
or errored required test carries a message matching
`EventEvidence::INFRASTRUCTURE`: the validator-down messages inferno_core 1.6.0 raises
(`Error occurred in the validator.`, `Connection failed to validator at ...` and its
timeout, SSL, 4xx and 5xx siblings) and the terminology failures the HL7 validator reports
(`Unable to connect to terminology server at`, `could not be validated in the absence of a
terminology server`, batch validation mismatches, `Error ... validating Coding`, HTTP client
errors and Java network exceptions). The constant lists where each pattern comes from.
Result messages and message text are read only for this, only for those tests, and are
neither stored nor returned.

Limits, plainly:

- It recognises only those shapes. A terminology outage that the validator turns into an
  ordinary "code not in value set" error, with no tx error message beside it, is classed as
  a genuine failure.
- It is lenient the other way: a test whose messages include an infrastructure message is
  treated as infrastructure even if it also has a genuine error.
- Neither mistake changes a standing. `failed`, `not_validated` and `unscored_retry` are
  all worth nothing and never replace a best; the difference is the explanation the team
  sees and the "retry" flag on the leaderboard.
- Message wording is the validator's and can change between validator releases. The
  patterns were read from validator_cli 7.0.3; check them when the validator moves.

### The interop document

The one place FHIR content leaves a session. It is copied only when a registered team, in
an event with `interop: true`, submits with `shareDocument: true` and `syntheticDataOnly:
true` (the first without the second is refused). The body comes from exactly one place: the
`response_body` of the request the path's acquisition test recorded for its current result
(for `$summary`, the request named `summary_operation`), or for a pasted bundle the
`bundle_resource` input recorded in that acquisition result's own `input_json` (the value
the run loaded and validated; never `session_data`, which core writes before a run starts
and which can hold a Bundle no run validated). No other request or input, and nothing
else on the request row (headers, request body), is read. The body is parsed, must be a `Bundle` of type
`document` starting with a Composition, is passed through
`InfernoPlatformTemplate::SessionRedaction.for_session(session_id).redact` when the image
has it (#248), is scrubbed (below), must be at most 2 MB re-serialised, and is stored as
that re-serialised JSON. A document that cannot be shared leaves the attempt scored and
says why. A team has one current shared document; a new share supersedes the old one,
whose content is deleted at that moment (its id then answers 410) and whose reports stay.
A team can also unshare its document, with the same result.

The scrub removes where the document came from. `Bundle.link`, `Bundle.signature` and
every `meta.source` (at any depth) are dropped. Each absolute `http(s)` `fullUrl` becomes a
`urn:uuid:` (one random UUID per distinct `fullUrl`), and every `reference` that pointed at
it, absolute or relative `Type/id`, is rewritten to match, so the document still resolves
inside itself and scores the same sections. Then the share is refused, with the reason,
when any string left in the document (a versioned or outside reference, an attachment URL,
an identifier system, the narrative) contains the tested server's host, or looks like a
credential (`access_token=`, `Bearer` and a token, `client_secret`). The host comes from the
acquisition request's URL, reduced to its origin in memory and never stored; a pasted Bundle
has no tested server, so only the `fullUrl` rewrite and the credential check apply to it.
The submit page says all of this before the team opts in.

Notes are plain text, at most 1000 characters, with control and format characters removed
and no web address or session link. Screenshots are base64 PNG or JPEG (a `data:` URL is
accepted), typed by magic bytes, at most 1.5 MB and 10,000 pixels a side. Notes and
screenshots are public on the event pages; the report form says so.

### Practice resets

While now is before `practice_ends`, the event's practice attempts, shared documents and
reports are wiped once a day at the time of day `practice_ends` names. Teams and tokens
survive. The wipe runs lazily on the first event request after each daily boundary, and
from `rake "board:practice_reset[<event>]"`. Both go through `Store#practice_reset!`, which
refuses (raises `PracticeOver`) at or after `practice_ends`, checking both the time it is
given and the store's own clock, and deletes only rows flagged practice. Two processes that
both see a boundary pass race on a compare-and-set of `board_event_states.last_reset_epoch`,
so only one wipes. Attempts made during practice are flagged and never count on the live
board or in the archive. The event pages show a practice banner while it applies.

### Archive and moderation

```
bundle exec rake "board:archive[au-ps-demo-2026,/tmp/au-ps-demo-archive]"   # static copy
bundle exec rake "board:practice_reset[au-ps-demo-2026]"                     # refused after practice
bundle exec rake "board:remove_report[<report id>]"
bundle exec rake "board:remove_document[<document id>]"                      # and its reports
```

The archive writes `index.html` (plain HTML, no script, no API), `event.json`,
`leaderboard.json`, `exchange.json`, `reports.json`, `documents/<id>.json` and
`screenshots/<id>.png|jpg`, all from the same presenter as the API, with URLs rewritten to
the files beside it. It has no tokens, token digests, session references, unlisted team
names or write paths. Setting `archived: true` in the event file then makes the live event
read-only.

### Event tables

`board_event_states` (reset marker per event), `board_teams` (event, publisher, SHA-256 of
the team token, listed flag), `board_attempts`, `board_documents` (the current shared
document as re-serialised JSON; a superseded or unshared one is a tombstone with its
`content_json` emptied to `''`, since sqlite cannot drop the NOT NULL in place) and `board_reports` (outcome, note, screenshot
bytes and detected type). A team is a publisher row (`board_publishers`) registered in one
event; its team token is also its publisher management token. Created by the same
`Schema.ensure!`, each table its own idempotent create.

### Demo event seed

`rake board:seed_demo` also seeds `au-ps-demo-2026`: six teams named "Team ... (synthetic)"
with "(demo)" products, flagged synthetic, one unlisted. Their documents are the AU PS
1.0.0 IG's published example Bundles read verbatim from the package inside
`au_ps_inferno`, so every clinical code is the IG's. Outcomes are synthetic; must-support
outcomes follow what the kit would report for that document. Scores are computed by
`EventScoring` from those outcomes and documents. Report screenshots are placeholder PNGs
drawn in Ruby and marked SYNTHETIC. Set `RESULTS_BOARD_SEED_PRINT_TOKENS=true` to print the
seeded team tokens (local use only).
