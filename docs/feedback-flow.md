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
The same fields are refused when they hold a credential shape a reporter could
paste from a request log, test message or config file: a JWT, an
`Authorization: Bearer` value, a `Basic` value that decodes to `user:password`,
a secret-named key with a value (`client_secret=`, `accessToken:`,
`INFERNO_CLIENT_SECRET=`, `password:` and the like), a URL with a password in
it, or a PEM private key. A key's value must contain a digit and may not
contain `:` or brackets, so prose that only names a credential, a URL or a
timestamp still passes. A bare `token` key is not checked, because FHIR's
token search parameter type makes `code token: 85354-9` ordinary report text. This catches common shapes, not every secret. A secret
in a public issue cannot be fully withdrawn: watchers are emailed the body, and
GitHub keeps its edit history.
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
retains them, which is 48 hours. Session rows may be purged independently; the
public issue remains useful as a problem report.

For anything older, the intake's own log line is the private link. Each posted
issue logs

```
Feedback intake: report posted <issue URL> ref=<fb2-...> session=<id> kind=<result|general> suite=<id>
```

so a maintainer can search Loki (`{namespace="prod-inferno"} |= "report posted"`,
kept for 31 days) for the issue URL and open the session itself while its row
survives. Inferno's request log already carries session IDs, so this reaches no
new audience. It does add a link: anyone who can read the logs can tie an
anonymous public issue to its session, and through the session's own request
lines to the reporter's FHIR server. "Anonymous" on the form means no name or
email in the public issue; it does not hide the report from maintainers.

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

The intake sits above Inferno's request logger, so it logs its own outcomes,
never the report body: `preview shown`, `report posted`, or `preview refused` /
`report refused` with the status and a fixed reason. The reasons are the
validation message, `method`, `not configured`, `cross-origin`, `not JSON`,
`too long`, `invalid UTF-8`, `unreadable JSON`, `preview limit`,
`source_limited`, `global_limited`, `paused`, `Redis unavailable`, `GitHub`
(after the client's own line), or an exception class.
`{namespace="prod-inferno"} |= "Feedback"` in Loki shows how the form is being
used, whether reporters are hitting the limits, and the GitHub client's own
`Feedback issue post failed` lines.

For community visibility to mean something, maintainers should acknowledge a
new report in the public issue, reproduce or explain the result, link any
follow-up kit issue or change, and close with the outcome and released version.
When a report needs private evidence, ask for that through a separate private
channel while keeping the public issue free of test data. Zulip can host the
early discussion; link its public topic from the issue when it informs the fix.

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
