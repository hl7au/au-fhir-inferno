# Public Inferno feedback flow

The platform serves `/feedback/` from its Jekyll site. The AU suite footer
passes only the session ID in a same-origin URL. An expanded result also has a
small local action that passes its test and result IDs and preselects that exact
result. The page reads Inferno's session and results APIs, lets
reporters search by test number or title, and supports manual entry after a
session is purged. The reporter reviews the exact public context before posting.
Anonymous is the default; a reporter may instead choose to publish a name or
contact email. Both modes create a public GitHub issue through the same-origin
intake, without a GitHub account. A prefilled GitHub issue draft remains a fallback.
Public issues let the community follow resolution; Zulip remains useful for
discussion.

The public report includes the suite ID and version, test kit and version,
test ID, outcome, result time, feedback time, and a **feedback reference**.
It omits the raw session ID, run ID, result ID and full session URL. It also
omits all FHIR inputs and outputs, messages, request and response data, headers,
and tokens. Inferno's API is unauthenticated, so anyone holding a session ID
can read that session's requests, bearer tokens included; a public issue must
never carry one. The server rejects session links (with or without a scheme or
host: `/suites/<suite>/<id>`, `test_sessions/<id>` and `?session=<id>`) and the
supplied session ID in every published free-text field: what was expected and
what happened, the name, the email and the test name. A bare session ID pasted
with no session ID supplied cannot be told apart from an ordinary word, so it is
not detected; the reporter must review their own text for sensitive data.
Optional contact details are public only after an explicit choice and consent.

Reporter text is never live markdown. The reporter attribution, the test context
and both descriptions are posted inside fenced `text` blocks, from which the
server strips backticks, tildes and Unicode format characters (`\p{Cf}`), so
nothing can close the fence. GitHub renders no links, images, HTML, headings,
mentions or issue references there, and creates no cross-reference backlinks.
The title takes only the generated prefix and a test name restricted to letters,
digits, spaces and `. , : ( ) ' / _ -` (falling back to the test ID if it looks
like a URL). The server uses its own clock for the feedback time and normalises
the result time to UTC.
The GitHub fallback opens the server's own title and fenced body, prefilled,
after the reporter reviews the draft on this site. It appears only after a
successful preview: if the preview fails, there is no client-built fallback.
The issue editor requires GitHub sign-in.

## Trace correlation

The server derives the reference; the browser never computes it and takes it
only from the intake's preview response. The web intake and the worker share
one implementation (`lib/inferno_platform_template/feedback_reference.rb`):

```
fb2- + hex(PBKDF2-HMAC-SHA256(password: session_id,
                              salt: "au-inferno-feedback:v2",
                              iterations: 100000, length: 12 bytes))
```

Inferno Core generates session IDs from 64 random bits, and its API is
unauthenticated: anyone holding a session ID can read that session's requests,
bearer tokens included. A fast hash of the ID would let one offline search test
every published reference at once, so the derivation is deliberately slow
(about 13 ms per derivation on an Apple M2 Pro core, which still puts an offline search of the 64-bit space at thousands of GPU-years even across many published references) while staying deterministic,
which means the web and worker processes agree without a shared secret. Each
process memoises recent references, so the worker pays the cost once per
session. The earlier `fb-` (SHA-256) references are no
longer produced; traces recorded with them keep that value.

This one-way reference lets maintainers search Grafana/Tempo for
`inferno.feedback_ref` without making the session URL reconstructable from the
public issue. The worker adds it to per-test, persistence and Sidekiq run spans
alongside the existing private `inferno.test_session_id`, `inferno.test_run_id`
and `inferno.test_id` attributes. Search by feedback reference, then narrow by
test ID and result time. Per-test spans are separate traces. A reference works
only for traces created after this instrumentation is deployed and while Tempo
retains them. Session rows may be purged independently; the public issue
remains useful as a problem report.

The client reads Inferno's result response, which can contain inputs, outputs,
messages and request summaries, but keeps only allowlisted scalar fields. Test
numbers and titles come from suite metadata. Failed and errored results appear
first in the picker. The server rebuilds the public context from typed fields
and computes the feedback reference itself; a preview endpoint returns the
same fields shown to the reporter, and the issue body the GitHub fallback uses.
No report is stored by this application.
If account-free intake is unavailable, the page offers a copy button and a
GitHub issue-editor link; that fallback requires GitHub sign-in. The link uses
GitHub's standard title and body parameters because issue forms on this branch
do not become available to GitHub until they reach the default branch.

## Account-free intake configuration

The web pod reads the token from `FEEDBACK_GITHUB_TOKEN`. It needs a GitHub
token that can create issues in `hl7au/au-fhir-inferno`: preferably a
fine-grained repository token with **Issues: write**, or, when the token owner
is an outside collaborator who cannot select `hl7au` as resource owner, a
classic token with only the `public_repo` scope. Classic tokens have broader
access to public repositories, so use a dedicated identity if available. Do not
put the token in chart values, the image, browser code, or issue text. Without
the variable, the account-free button stays hidden and the GitHub fallback
remains available.

Where each part lives:

- **Chart** (hl7au/inferno-deployment, chart 0.3.0 or later): generic
  `inferno.extraEnv` adds the variable to the web container, and
  `externalSecrets.extraSecrets` syncs further secrets through the chart's
  existing store. Nothing in the chart names this feature.
- **Values** (aehrc/sparked-argo `apps/inferno-dev/values.yaml` and
  `apps/inferno-prod/values.yaml`): an extra secret `inferno-feedback-github`
  reading the `token` property of the AWS Secrets Manager secret
  `sparked/inferno/feedback-github`, and an `extraEnv` entry referencing it
  with `optional: true`, so a missing secret never blocks a rollout.
- **IAM** (aehrc/sparked-infrastructure `terraform-inferno/irsa.tf`): the
  per-environment External Secrets role may read that one secret.

Env-injected secrets are read at pod start, so restart `inferno-app` after the
secret first syncs or rotates. Do not place a GitHub credential in pull request
preview namespaces, which run PR supplied chart and application code.

The intake validates typed fields and same-origin requests, caps request size,
uses a bot trap, and applies Redis-backed limits: 20 reports per source per
hour, where a source is an IPv4 address or an IPv6 /64, then 100 reports
overall per hour and 300 per day. Only admitted reports count towards the
overall limits, so sources already over their own limit cannot exhaust them.
Previews are limited to 120 per source per hour and 2,000 overall per hour,
separately from reports; they run the slow feedback reference derivation only
after both limits admit them, which bounds that CPU however many addresses a
caller controls. The test ID must start with the chosen suite ID, and kit and
suite versions must be release-shaped, so a pasted session ID cannot ride in a
structured field. Redis or GitHub failures, and malformed requests, fail closed
without logging the report body. The GitHub API identity will appear as the
issue author; the issue body states whether the reporter chose anonymous or
public attribution. These simple controls favour low friction. Monitor abuse
and add a silent challenge only if the limits prove insufficient.

### Live test

`FEEDBACK_GITHUB_REPOSITORY` (owner/name, default `hl7au/au-fhir-inferno`) points
the intake at another repository. To exercise the real posting path without a
deployment, run `scripts/feedback-live-test.rb` (usage in its header) with a
token scoped to a throwaway repository: it posts one synthetic report through the
intake and refuses any `hl7au/` repository. Never post a test issue to an hl7au
repository.

### Moderation

Someone must watch new issues while the form is promoted (during an event in
particular) and close, lock or delete abusive ones; the limits slow abuse but do
not judge content. To pause account-free submission at once, set the moderation
switch in Redis from the `inferno-redis` pod:

```
redis-cli SET feedback:disabled 1
```

While the key exists, `/feedback/api/config` reports `enabled: false` (the
"Post public feedback" button stays hidden), submissions return 503 with a
friendly message, and the GitHub option remains available. Resume with
`redis-cli DEL feedback:disabled`. No restart is needed. The key lives in
database 0, the one `REDIS_URL` names, and is lost if Redis restarts without
having saved it, so check it after any Redis restart during an incident. A
failed GitHub post logs only its HTTP status or error class
(`Feedback issue post failed: HTTP 401` means the token expired or was revoked).

For community visibility to mean something, maintainers should acknowledge a
new report in the public issue, reproduce or explain the result, link any
follow-up kit issue or change, and close with the outcome and released version.
When a report needs private evidence, ask for that through a separate private
channel while keeping the public issue free of test data. Zulip can host the
early discussion; link its public topic from the issue when it informs the fix.

### Moderator card

What the person on watch during an event needs, in the order they need it.

**Before the event**

- A GitHub role on `hl7au/au-fhir-inferno` of **write** or higher (maintain
  is what current maintainers hold): triage can close and reopen issues but
  cannot lock them or remove edit history.
- Issue deletion enabled and tested. In an organisation repository even an
  admin cannot delete an issue until an organisation owner allows it
  (organisation settings, Member privileges, "Allow members to delete issues
  for this organization"). As of 4 Dec 2026 it is off: GraphQL
  `viewerCanDelete` is false for the repository admin.
- Notifications for new issues only: on the repository page, **Watch, Custom,
  Issues**. Account-free reports are authored by `inferno-feedback-bot`; the
  queue is
  <https://github.com/hl7au/au-fhir-inferno/issues?q=is%3Aissue+is%3Aopen+author%3Ainferno-feedback-bot>.
  Reports through the GitHub issue form carry the `[Inferno feedback]` title
  prefix and the reporter's own account.
- A named person with `kubectl` access to `prod-inferno` (context `sparkey`)
  who can run the kill switch, and a way to reach them during event hours.

**When a report arrives**

1. Read it for a secret, a session ID or real patient data first. The intake
   refuses session links and common credential shapes, but an opaque token, a
   bare session ID, a real name or a real identifier can still get through.
2. Abuse or spam: close it as not planned and lock it. Several in a short
   time: pause the intake (below) and tell the people on watch.
3. A genuine report: acknowledge it in the issue within the event day, then
   follow the steps under Moderation above.

**When an issue holds a secret or real patient data**

Editing the body alone is not enough: GitHub keeps the edit history, which
anyone can open. Act in this order:

1. Edit the body to remove the secret, then open the edit history and delete
   the earlier revision (write access needed). That takes it off the page at
   once. A title cannot be scrubbed this way, because its old value stays in
   the timeline; the intake builds titles only from test names, so this
   matters only for issues opened through the GitHub form.
2. Ask a repository admin to delete the issue, if deletion is enabled.
3. Treat the secret as leaked regardless: everyone watching the repository was
   emailed the original body. If the reporter chose to publish a contact,
   tell them privately to rotate the credential. An anonymous reporter cannot
   be reached, so the credential's owner may never learn of it.
4. A session ID is a credential too: anyone holding it can read that session's
   stored inputs. Ask a platform maintainer to delete that session from the
   Inferno database.

**Pausing the intake**

- From the cluster (immediate, no restart):
  `kubectl --context sparkey -n prod-inferno exec deploy/inferno-redis -- redis-cli SET feedback:disabled 1`;
  resume with
  `kubectl --context sparkey -n prod-inferno exec deploy/inferno-redis -- redis-cli DEL feedback:disabled`.
  Check with
  `curl -s https://inferno.hl7.org.au/feedback/api/config`, which should read
  `{"enabled":false}` while paused.
- Without cluster access, a repository maintainer or admin can limit interactions to
  collaborators for 24 hours (**Settings, Moderation options, Interaction
  limits**). That also blocks `inferno-feedback-bot`, which is not a
  collaborator, so account-free posts fail with "The issue could not be
  posted" and the GitHub fallback is closed to non-collaborators too. Use it
  only when the cluster route is unavailable; it is undone from the same page.
  (Not yet exercised against this intake.)

**Finding the session behind a report**

The issue carries a feedback reference (`fb2-...`), never the session ID. See
Trace correlation above for how to resolve it. The Inferno Failing Tests
dashboard (<https://monitoring.sparked-fhir.com/d/inferno-failing-tests>) shows
whether other sessions are failing the same test, which separates a kit
problem from one server's behaviour. It looks back only 48 hours.

## Local extension pattern and upstream improvement

The result action is a small adapter loaded by the platform banner. It attaches
to Inferno Core's `data-testid="...-detail"` element (checked on 1.6.0) when a test expands,
outside the test kit gems and without a UI fork. It passes only the session and
test/result IDs to the same-origin page; no message text or FHIR data is copied. This
is a private DOM detail, so the suite footer link and searchable picker remain
the supported fallback if Core changes its markup. Browser preview checks and
an upgrade check are required when bumping Inferno Core.

A narrow upstream extension would expose an optional result action URL callback
on a suite. Core would render “Give feedback on this result” beside each result
and pass the session and result IDs to the platform's same-origin page. That
would replace the DOM adapter with a supported contract. Message-level hooks can follow only if there is a clear
need; messages can contain resource identifiers and must never be copied into
a public report automatically.
