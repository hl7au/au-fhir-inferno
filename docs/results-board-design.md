# Results board: sharing and comparing conformance test results

Status: proof of concept, 4 December 2026. Runs only where `RESULTS_BOARD_ENABLED=true`,
which is nowhere public. Nothing here is approved by HL7 Australia or the DTR; the section
[What a public launch needs](#what-a-public-launch-needs) lists what would have to be.
The operator reference for what is built is [results-board.md](results-board.md).

## The question

Vendors run the AU Core and AU PS test kits on this service and then have no good way to
show anyone the outcome. What they do today is paste a session link, which hands the
reader the whole session, entered credentials included
([#248](https://github.com/hl7au/au-fhir-inferno/issues/248)). Connectathon organisers
keep score in spreadsheets. Implementers choosing a system have nothing to look at.

The inspiration is [Provbana](https://github.com/vadi2/Provbana) (MIT), built for the
patient summary track of the Nordic Hackathon 2026: a validator, a scoring service with a
live leaderboard, and an interop board where teams fetch each other's documents and
report back. This document asks what a Sparked or HL7 AU version of that should be, and
the answer is not a copy of it.

## Summary of the leans

1. **Two modes, and only one of them ranks.** A standing, opt-in "tested with" record per
   IG version, shown as an unranked directory with a badge; and a time-boxed connectathon
   event with scoring and an interop exchange. A ranked standing table of Australian
   vendors is the thing not to build.
2. **The evidence is a server-made, redacted copy.** Publishing reads the session inside
   the server and copies an allowlisted summary into the board's own store. The board
   never links to, stores or proxies a session.
3. **Score what a system produces.** In an event, a document the kit fetched from the
   team's live endpoint outranks a pasted one, richness is measured in distinct populated
   sections and must-support coverage with caps, and a terminology outage is "unscored,
   retry", never zero.
4. **It lives in the platform app**, behind a flag, as a module with a narrow seam, so
   the read side can move out later without changing how evidence is made.
5. **Wording is part of the design.** "Tested with", the kit and IG versions, a date and
   an expiry. Never "certified", "conformant" or "compliant".

## Who it serves

| Who | What they want | What the board gives them | What it must not do |
|---|---|---|---|
| Vendors | Show customers and partners that a named product version was tested, without exposing credentials or defects in detail | An opt-in entry and a badge they control and can withdraw | Publish anything they did not review; rank them against competitors on a number that depends on test data |
| Connectathon organisers (Sparked) | A live picture of a track, a fair result at the end, less spreadsheet work | An event as one config file: registration, scoring, interop exchange, archive | Need an engineer in the room to run it |
| HL7 Australia and the DTR | Visible uptake of the IGs, and a defensible position on what a result means | Versioned evidence, wording they have approved, one place to see uptake per IG version | Read as certification or as HL7 AU endorsing a product |
| Implementers choosing systems | To know whether a system has been tested against the IG version they care about, how recently, and how completely | An entry that states scope, skips and versions honestly | Let them mistake "tested" for "passes everything in production" |
| Kit maintainers | To know which tests block real systems | Aggregate outcomes per test across published entries | (none specific) |

## The two modes

### Standing: opt-in "tested with" records per IG version

A vendor runs a session, reviews exactly what would be public, declares the organisation
and product, consents, and publishes. The result is an entry page, a badge and a row on
the board for that suite (one board per IG version, since a suite is an IG version).

The board is a directory, ordered alphabetically. It has no rank and no score. Reasons:

- **AU Core pass and skip counts depend on the test data the vendor loaded.** A server
  with no Encounter data skips the Encounter tests; a server with rich data runs more
  tests and can fail more of them. Ranking by pass count or pass rate rewards loading
  less. Skips are therefore shown as a first-class number on every entry, and scope
  (`full suite` or `partial`, with the groups not run listed) is stated on the entry, the
  board row and the badge.
- **A ranked public table of Australian vendors reads as certification**, whatever the
  small print says. That is a governance decision for HL7 AU and the DTR, not a feature
  toggle. The sibling status page is "private until DTR approves" for the same reason.
- A directory still answers the implementer's question (has this been tested against this
  IG version, when, how completely) and still gives the vendor the thing they want (a
  link and a badge).

Options considered for the standing mode:

| Option | For | Against |
|---|---|---|
| **A. Unranked directory, self-published, badge (lean, long-term)** | Honest about what the data can support; no certification reading; cheap to govern | Less "exciting"; vendors cannot claim a position |
| B. Tiered marks (for example "all required tests pass") without a rank | A clear target for vendors | A tier is a pass mark, which is certification by another name; needs a formal conformance program behind it |
| C. Ranked table by pass rate | Simple, familiar | Misleading for AU Core (test-data dependence), gameable, and the reading HL7 AU most needs to avoid |

B is where this could go if HL7 AU ever stands up a conformance program with defined
test data and a test procedure. The data model already carries what B would need.

### Event: a time-boxed track with scoring and an interop exchange

Inside an event everyone tests in the same window, against the same suite and scoring
rules, by choice, with an organiser present. That is the setting in which a ranking is
fair and is understood as a game. The POC event is an AU PS track.

Taken from Provbana, because they are right:

- **Hard to game.** Zero on any failure in the scored path; sections de-duplicated by
  code; caps on everything that can be padded; ties go to whoever reached the score
  first, so a retry never costs a place; best result kept.
- **Interop is unscored**, so there is nothing to farm. Each team's best document is
  published to the others; they load it into their own system and report back with a
  note and a screenshot. This tests consumers, which the kits do not.
- **The event is one config file** (name, dates, suite, points, registration code).
- **Practice resets that stop for good.** The board can be open for weeks beforehand and
  wiped daily; the wipe stops permanently at a fixed time, so the only code able to empty
  the board cannot run during the event.
- **A static archive afterwards**, so the service can go and the result stays readable.
- **A scriptable API**, FHIR-native where FHIR has a resource for the thing.

Where this does better than Provbana:

| Provbana | Here | Why |
|---|---|---|
| Terminology lookup off in the validator | Validation with terminology on (SNOMED CT-AU, AMT, PBS) through the platform's validator and tx.dev | Australian content is mostly a terminology question; a summary with wrong AMT codes should not pass |
| A validator failure is a failure | A terminology or validator outage makes the attempt **unscored, retry**; it never scores zero and never replaces an earlier best | Infrastructure faults are ours, not the team's |
| A pasted bundle is the submission, so the IG's own example passes | The kit calls `$summary` on, or retrieves from, the team's live endpoint; a system-produced document earns the full base, a pasted one a small fraction | Score what a system produces |
| +2 per clinical resource | No per-resource points. Distinct populated sections (capped) and must-support coverage (capped) | Resource counts reward padding; must-support coverage rewards carrying what the IG asks for |
| Result is a score and an error count | Every result carries the kit, suite, IG, inferno_core and validator versions and a digest of the published summary | Results must be comparable later and checkable |
| Registering puts you on the board | Opt-in per result, with consent to exactly what is shown; a team can stay off the public event board and still use the exchange | A vendor's first failing run should not be public |
| A second validator stack beside the test tool | One validator stack: the one Inferno already uses | Two validators disagree, and then the argument is about the validator |

Proposed AU PS track scoring (all values are event configuration, not code):

| Component | Points | Rule |
|---|---|---|
| Gate | 0 if it fails | Any failed or errored required test in the path being scored makes the attempt 0. The AU PS Bundle validation test must pass: an omit (validation unticked) or any other required omit or skip outside a short named allowlist makes the attempt "not validated", also 0. A terminology or validator infrastructure error makes it unscored instead |
| Base, generated | 60 | The kit called `$summary` on the live endpoint and the returned document passed |
| Base, retrieved | 40 | The kit retrieved an existing document from the live endpoint and it passed (including the bundle-instance group when it read the Bundle by id from the server) |
| Base, pasted | 10 | A bundle supplied by hand passed. Deliberately low: the IG example passes this |
| Sections | +10 each, cap +100 | Distinct by section code; populated means at least one entry resolving inside the bundle, not an `emptyReason` |
| Must-support coverage | up to +60 | Proportion of the kit's must-support tests in the scored path (17 per path in kit 1.1.0) that passed with no warning. The kit passes such a test with a warning when an element is missing, so a warning does not count, and neither does a skip |
| Interop | 0 | Unscored by design |
| Ties | | Whoever reached the score first ranks higher |

How an attempt becomes "unscored, retry": no path passed, and every failed or errored
required test in a path carries a validator-unreachable or terminology-server error
message (the patterns are one named constant in `event_evidence.rb`). Two known limits. A
terminology outage that surfaces only as "code not in value set" is read as a real
failure, and a test that mixes an outage message with a genuine error is read as an
outage. Neither changes a standing, because both states are worth nothing and never
replace a best; the kit reporting infrastructure errors as a distinct outcome would
remove the guesswork.

Practice attempts are flagged and kept off the live board, and wiped daily until
`practice_ends`. The wipe is guarded inside the store method itself, so it refuses to run
at or after that instant however it is invoked.

## What is published, and what never is

Published (the allowlist): suite id, title and version; IG package and version; kit name
and version; inferno_core version; validator and terminology server identity as the
deployment knows them; when the run finished; counts by outcome, split required and
optional, overall and per top-level group; per-test outcome with the test's id and title
taken from suite metadata; scope and the groups not run; the publisher's declared
organisation, product and product version; a SHA-256 digest of the summary.

Never published or stored by the board: the session ID or any link to the session;
inputs; outputs; result messages (they quote resource content and identifiers); recorded
requests and responses; headers; tokens; the URL of the endpoint tested.

In an event, one more thing can be published and only by a separate, explicit choice: the
document itself, into the interop exchange, with a declaration that it contains synthetic
data only. That is the single place FHIR content leaves a session, and it is why the
exchange is event-only, registration-gated and moderated. The copy takes only the body
the kit's own acquisition request recorded (or the pasted bundle input), refuses anything
that is not a document Bundle, and is passed through the #248 redactor when the image
carries it. Reading a shared document needs a team token. The copy also drops where the
document came from: `Bundle.link`, `Bundle.signature` and every `meta.source` are removed,
each absolute `fullUrl` becomes a `urn:uuid` with the references to it rewritten so the
document still resolves inside itself, and a document that still names the tested server
anywhere, or carries a credential shape, is not shared (the attempt still scores). The
submit page says all of this before the team opts in.

## Identity and verification

Two separate questions: who may publish this session, and is the publisher who they say
they are.

**Who may publish a session.** Only its owner. The board does not decide this; it asks
`InfernoPlatformTemplate::SessionAccess.owner?(request, session_id)`, the contract the
#248 fix defines (a random owner key minted at session creation, held in an HttpOnly
cookie or sent as `X-Inferno-Session-Key`, with only its digest stored). A share-link
holder is a viewer and cannot publish. A session created before the fix has no owner
record (`legacy`) and cannot be published: the vendor runs a new session. Until that fix
is merged the POC falls back to "the session exists", which is no weaker than Inferno is
today and is marked interim in one file.

**Is the publisher who they say they are.** Three levels, shown on every entry:

| Level | Meaning | How |
|---|---|---|
| `self_declared` | Someone who owned the session typed these names | Default. All the POC reaches through the UI |
| `endpoint_verified` | The publisher controls the endpoint that was tested | A challenge the board issues and then fetches from the endpoint's origin |
| `organisation_verified` | HL7 AU (or Sparked for an event) has confirmed the organisation and a contact | A person does this, once per organisation |

Options for proving an endpoint is theirs:

| Option | For | Against |
|---|---|---|
| **A. Organisation verified by a person, plus an HTTP challenge on the endpoint's origin (lean, long-term)** | The human step is what gives a public listing meaning and matches how HL7 AU already knows its members; the challenge is cheap and familiar (it is how ACME HTTP-01 works) and binds the result to a host without publishing the host | Needs an HL7 AU process and someone to run it; test endpoints are often not on the vendor's own domain |
| B. DNS TXT record on the vendor's domain | Proves the organisation's domain | Proves nothing about the endpoint tested; sandboxes sit on cloud hostnames |
| C. Signed software statement (UDAP or SMART backend services key the vendor already publishes) | Strong, automatable, standards-based | Few Australian vendors have this in place; too heavy for the first year |
| D. Self-declared only (expedient) | Nothing to build or run | Anyone can claim to be anyone; acceptable behind a VPN and inside an event with a registration code, not for a public directory |

The POC implements D with the level displayed, and can set the other two levels by an
admin task so the pages show all three. A publisher gets a management token once, at
first publish (only its digest is stored); it is needed to publish again under the same
name and to withdraw.

## Evidence that can be checked

Each entry stores the summary and a SHA-256 digest of its canonical JSON, and shows the
digest. Today that proves only that a copy matches what the board holds. The long-term
option is for the platform to sign the summary (a detached JWS with a published key), so
that an entry is verifiable away from the board: in a tender response, an archive, or a
different directory run by someone else. That is also what would let the directory be
operated by HL7 AU separately from the test service. Not built in the POC; the digest is
the placeholder for it.

The FHIR form of an entry is a `TestReport`, the R4 resource for exactly this (tester,
issued, result, one `test` per Inferno test), with the kit, IG and validator versions and
the digest as extensions. `TestReport.result` is `pass` or `fail` because FHIR requires
one; the pages do not lead with it.

## Governance and wording

The words do as much work as the code.

- **The phrase is "Tested with"**: "Tested with AU PS Inferno 1.1.0, AU PS 1.0.0,
  December 2026". Not certified, conformant, compliant, approved or accredited, anywhere,
  including the API.
- **The badge is not green.** A green badge is read as a pass. It is neutral, says
  `partial` when the run was partial, and changes to `expired` or `withdrawn` by itself
  because it is served by the board rather than copied.
- **The badge links to the board entry, never to a session.**
- **Every page carries the notice**: results are self-published by the vendor from a run
  on this service, reflect the test data the vendor loaded, are not certification or
  endorsement by HL7 Australia, Sparked or CSIRO, and expire.
- **Entries expire** (12 months after the run by default) and are superseded when the
  same publisher publishes the same suite again. An old result against an old kit is not
  left standing as if current.
- **Withdrawal is immediate and belongs to the publisher.** An operator kill switch
  (`board:disabled` in Redis) stops all publishing at once, as the feedback flow has.
- **Opt-in is per result**, with three explicit consents: public display, an
  acknowledgement that it is not certification, and that only synthetic or test data was
  used.

Decisions that are HL7 AU's or the DTR's, not ours: whether a public directory exists at
all; the wording of the phrase, badge and notice; who verifies organisations; whether
events publish a ranking outside the room; how long entries live; the takedown and
dispute process; whose name is on it (HL7 AU, Sparked or both).

## Data retention

| Data | Kept | Removed |
|---|---|---|
| Published entry (summary, versions, digest) | Until it expires, then readable but flagged expired for a further period (proposed 12 months) | On withdrawal the public content is hidden at once; the row is kept as a tombstone so the badge can say withdrawn |
| Superseded entries | As history for the publisher | With the publisher, on request |
| Publisher names | While the publisher has entries | On request |
| Management token | Digest only | With the publisher |
| One-way session reference | Private, for trace correlation by maintainers | With the entry |
| The session itself | Unchanged by the board: purged by the existing retention job | Publishing does not extend a session's life, and an entry survives its session |
| Event documents and screenshots | For the event and its archive | Organiser decides at archive time; a team can withdraw its own |

Contains no patient data by policy (synthetic or test data only, by consent), and the
allowlist carries no resource content at all outside the event exchange.

## Where it lives

| Option | For | Against |
|---|---|---|
| **A. A module of the platform app, behind a flag (lean for the POC and for publishing in any future)** | Publishing must read the session inside the server and must use the server's ownership check; that only exists in this process. One validator stack. Same origin as the session, so no cross-origin session ID handling. Reuses the database, Redis, the limiter pattern and the site layout. Smallest thing to deploy | Shares a release train and a database with the test service; a board bug is a platform bug |
| B. A separate service in the Inferno chart | Own release cadence and blast radius | Still needs the platform to produce and vouch for the summary, so it adds a signed hand-off before it adds anything else; a chart change and a second image for a POC |
| C. A separate repository and deployment (how Provbana is built) | Could be run by HL7 AU independently; clean licence and ownership story | Same hand-off problem as B, plus a second validator unless it calls ours; most work, least reuse |

The lean is A now, built so that C is reachable: the part that must stay in the platform
is small (ownership check, summary builder, and later the signature), and everything that
reads (boards, entry pages, badges, API, archive) depends only on the stored summary.
When summaries are signed, the read side can move to a separate service or to a static
site that HL7 AU hosts, without changing how evidence is made. That split is the
long-term shape; doing it before anyone has agreed the board should exist would be
building the expensive half first.

## The proof of concept

Built: publish from a session (owner seam, server-side redacted copy, preview of the
exact public summary, consent), publishers with a management token, supersede, withdraw
and expiry, a board per suite, entry pages, SVG badges, a JSON API, the FHIR `TestReport`
form, a limiter and kill switch, synthetic seed data, and specs that assert a marker
secret planted in a session's inputs, messages and requests appears nowhere in what is
stored or served.

Event mode is built as well: an event as one file under `config/board_events/`, team
registration with a registration code and a team token, submission from a session (from
the browser, or from CI with the team token and the session's owner key), scoring as
above, a ranked event leaderboard that says it is a connectathon game, the interop
exchange (shared documents as FHIR Bundles, reports with a note and a screenshot, also
readable as `DocumentReference`), practice resets, a static archive, and operator tasks
to remove a report or a document. The demo event is `au-ps-demo-2026`, with six synthetic
teams.

Not built: the endpoint challenge, signed summaries, organisation verification as a
process, and any of the public-launch gates below. Not verified: a run against a real
vendor endpoint with the validator in the loop; local runs used a real Inferno session
with results written into it.

Deployment: a dedicated Argo CD Application in `aehrc/sparked-argo`, namespace
`inferno-board-poc`, host `board-poc.preview.inferno.sparked-fhir.com` (under the existing
preview wildcard listener and certificate), restricted to the CSIRO VPN pools by an Envoy
Gateway `SecurityPolicy` with `defaultAction: Deny`, the same mechanism as the status
page. In-namespace database, synthetic seed data only, no real vendor names, no secrets.

## What a public launch needs

In order; each is a gate, not a task list.

1. **HL7 AU and DTR agreement** that a public directory should exist, and to the wording.
2. **The #248 session ownership fix in production**, since publishing rests on it.
3. **Organisation verification** run by a named role, and the endpoint challenge built.
4. **Signed summaries**, with key management, so entries are verifiable off the board.
5. **Terms for publishers** (what they assert, takedown, disputes, misuse of the badge)
   and a privacy review.
6. **Moderation and abuse controls** sized for the public internet: names are free text,
   and in events screenshots are uploads.
7. **A decision on events**: whether rankings are public, public only in archive, or
   visible only to participants.
8. **Operational ownership**: who answers a vendor who says an entry is wrong.
9. **A must-support coverage measure the kits report directly**, rather than one the
   board infers from test names.
