# Session access control

Part of [#248](https://github.com/hl7au/au-fhir-inferno/issues/248). Implemented as a
boot-time patch over inferno_core 1.6.0 in
`lib/inferno_platform_template/session_access*.rb`, with an upstream-ready version for
inferno-framework/inferno-core.

## The problem

Inferno Core has no notion of who owns a test session. The session ID is the only thing
the API checks, and it grants everything:

- The Share button's "read-only" link appends `/view` to the URL fragment. Only the
  browser reads it; the server never sees it. A read-only link holder can change inputs
  and start runs.
- `GET /api/test_sessions/:id/session_data` returns every input as entered, including
  OAuth client secrets, access and refresh tokens and custom auth header values.
- Results (`/results`, `/last_test_run`, `/test_runs/:id`, the I/O value route) carry the
  inputs and outputs each test ran with, so the same secrets appear there too.
- `GET /api/requests/:id` returns recorded request and response headers and bodies:
  `Authorization`, `Cookie`, `Set-Cookie`, and token endpoint bodies.
- `Inferno::Utils::Middleware::RequestLogger` writes the first 100 characters of every
  request and response body to the log at INFO, so a `POST /test_runs` or a
  `session_data` read can put a credential into Loki.

## Threat model

| Actor | Has | Must be able to | Must not be able to |
| --- | --- | --- | --- |
| Owner | The browser (or API client) that created the session | Everything they can do today | (n/a) |
| Share-link holder | The session ID (read-only or full link, screenshot, chat paste) | See results, requests and non-secret inputs; give feedback | Read secrets; change inputs; start, cancel or reconfigure runs |
| Passer-by | Nothing | Nothing | Find sessions (IDs are 64 random bits and there is no list API; unchanged) |
| Cross-site page | The owner's browser, via a forged request | Nothing | Start a run as the owner (CSRF) |
| Log / trace reader | Loki, Tempo | Operate the service | Read secrets from log lines |

Out of scope: an attacker with database or cluster access (the stored credentials have to
be usable by the worker, so they are in the database either way); XSS on the Inferno
origin (it can act as the owner regardless); the system under test's own callbacks to
`/custom/...` routes (they are keyed by test-specific tokens, not session IDs, and are
unchanged).

## Options considered

**A. Owner capability enforced by the server (chosen).** At session creation the server
mints a random owner key and stores only its SHA-256 digest. The creating browser gets it
in an HttpOnly cookie; an API client gets it in the create response and sends it back as a
header. Every write route requires it; reads of secret-bearing data are redacted without
it. This is the only option that makes "read-only" true on the server and keeps the share
link useful.

**B. Redaction only.** Redact secrets for everyone, change nothing about writes. Cheap and
it closes secret reads, but a link holder can still change inputs and run: pointing `url`
at their own server and running with the stored credentials sends the owner's bearer token
to them. Redaction without an owner check therefore does not protect secrets. It also
blinds the owner to their own inputs, which breaks editing. Rejected on its own; it is the
policy we apply to legacy sessions, combined with a rule that closes the exfiltration path
(below).

**C. Authentication in front of Inferno** (oauth2-proxy or similar at the ingress). Real
identities, but it puts a login in front of a public conformance tool used by vendors who
have no hl7.org.au account, it breaks the public share link and the feedback flow unless
both are exempted, and an exemption for `/api/test_sessions/*` reopens the hole. It also
does not by itself stop one logged-in user reading another's session. Rejected: high
friction, and it solves identity, not ownership.

**D. Storage-time redaction of recorded requests.** Strip `Authorization`, cookies and
token bodies before they are written. Rejected for now:

- It does not remove the secrets from the database: `session_data` holds them for the
  worker, and result `input_json`/`output_json` hold them per test.
- It breaks tests that reload a named request in a later test and read its body or
  headers (the SMART App Launch kit reads the stored token response this way).
- It takes away the owner's ability to debug their own auth ("was the header sent, was it
  `Bearer`?"), which is a real conformance-testing need.

The retention purge (`DeleteOldSessions`, nine weeks without a run) is what bounds
exposure at rest. Storage-time redaction of headers is worth offering upstream as an
opt-in setting for deployments that do not need it; it is listed in the upstream draft.

## The design

### Ownership

- On `POST /api/test_sessions` and the session form `POST /:test_suite_id`, the server
  generates `SecureRandom.urlsafe_base64(32)` (256 bits), stores
  `SHA-256(key)` in the platform table `session_owners`, and sets the cookie
  `__Host-inferno_session_keys` over https (`HttpOnly; Secure; SameSite=Lax; Path=/`; the
  `__Host-` prefix stops a sibling subdomain from planting or overwriting it), or
  `inferno_session_keys` without the prefix and `Secure` over plain http, lifetime 70 days (the retention window plus a margin). The
  value holds `<session_id>:<key>` entries joined by `|`, newest first, capped at 60
  entries (about 3.4 kB). A browser that creates a 61st session drops ownership of its
  oldest one in that browser.
- The create API response also carries `owner_key`, for scripts (`scripts/psinferno.py`,
  aehrc/sparked-status) and CI. They send it back as `X-Inferno-Session-Key: <key>`. A
  browser request (one carrying `Sec-Fetch-Site`, which Node's `fetch` does not send) gets
  the cookie only, so page JavaScript never sees the key. A `__Host-` cookie is trusted
  whenever present, even if a proxy chain makes the request look like plain http.
- A request is the owner of session S when either the header or a cookie entry for S
  hashes to S's stored digest (constant-time compare). Nothing else confers ownership.
- CSRF: `SameSite=Lax` keeps the cookie off cross-site `POST`/`PUT`/`DELETE`, but a
  sibling origin on the same site (another `*.hl7.org.au` host, a preview) counts as
  same-site, and the write routes accept form-encoded bodies, which need no preflight. So
  a write is also refused when the browser says it came from elsewhere: `Sec-Fetch-Site`
  other than `same-origin`/`none`, or an `Origin` other than this one. Scripts send
  neither header.
- A session ID that is not a string (a JSON array, say) is refused with 400: inferno_core
  hands it to Sequel, which reads an array as `id IN (...)` and would find the session.

### Access levels

`InfernoPlatformTemplate::SessionAccess.level(env, session_id)`:

- `:owner`: proved ownership as above.
- `:viewer`: the session has an owner record and the request did not prove it.
- `:legacy`: the session has no owner record (created before this change).

### What each route does

| Route | Owner | Viewer | Legacy |
| --- | --- | --- | --- |
| `POST /api/test_sessions`, `POST /:suite` | open; mints the owner key | same | same |
| `GET /api/test_sessions/:id` | full | full (no secrets in it) | full |
| `GET /:suite/:id` (client page) | full | page forced into `/view` mode | page as today |
| `GET .../session_data` | full | redacted | redacted |
| `GET .../results`, `.../last_test_run`, `/api/test_runs/:id`, `/api/test_runs/:id/results` | full | redacted | redacted |
| `GET .../results/:rid/io/:type/:name` | full | redacted | redacted |
| `GET /api/requests/:id` | full | redacted | redacted |
| `POST /api/test_runs` | allowed | 403 | allowed, stored secrets not reused (below) |
| `DELETE /api/test_runs/:id` | allowed | 403 | allowed |
| `PUT .../session_data/apply_preset` | allowed | 403 | allowed |
| `/api/test_suites/*`, `/api/requirements/*`, `/api/version` | open (not session data) | open | open |

Read responses and the client page carry `Cache-Control: no-store` and a `Vary` on the
owner credentials for everyone: owner and viewer get different bodies at the same URL.

`SessionAccessPatch.apply!` raises at boot if inferno_core has a controller with no
policy, and `spec/inferno_deployment/session_access_routes_spec.rb` checks the policy
table against both the controller classes and inferno_core's `router.rb` (every
controller route has a policy, every inline route is a known public GET, every write verb
goes to a controller), so an inferno_core upgrade that adds a route cannot slip through
unclassified.

### What is redacted

Redacted values are replaced by the string `[REDACTED]`, keeping JSON structure so the
web client still parses OAuth/auth inputs.

1. **Credential-typed inputs** (`oauth_credentials`, `auth_info`, from the suite's input
   definitions or the `type` recorded with a result's inputs): the fields `access_token`,
   `refresh_token`, `id_token`, `client_secret`, `jwks`, `password`, `client_assertion`
   and `code_verifier`. The other fields (`token_url`, `client_id`, `requested_scopes`,
   expiry) stay visible.
2. **Secret-named inputs**: any input whose name matches
   `secret|token|password|passwd|api_key|apikey|credential|header_value|auth|cookie|private_key|session`
   (in the AU kits: `header_value`, `bundle_url_header_value`). The whole value is
   replaced, or the fields above if the value is a JSON object.
3. **Headers** on recorded requests: `Authorization`, `Proxy-Authorization`, `Cookie`,
   `Set-Cookie`, `X-Api-Key`, any name matching the pattern in 2, and the header named by
   the session's own `header_name`/`bundle_url_header_name` inputs.
4. **Bodies and URLs** on recorded requests: the fields in 1 (any case) in JSON bodies
   and arrays; in form-encoded bodies, URL query strings, URL fragments and `Location`
   headers, the fields in 1 plus `token`, `api_key`, `apikey`, `key`, `secret`,
   `auth_token` and `session_token` (an exact list, so FHIR search parameters such as
   `author` stay readable); `code` only in `Location` headers and URL fragments, where an
   OAuth authorization code travels (elsewhere it is the FHIR `code` search parameter a
   tester needs to read); and `user:password@` in URLs. Values learnt from a payload are
   capped (300 scrub strings, the session's own secrets first) so a large read stays fast.
5. **Value scrub**: every secret string collected from 1 and 2 (the session's stored
   values and the values in the payload itself, 8 characters or longer) is replaced
   wherever else it appears in the response, as stored, URL-encoded and JSON-escaped,
   which catches a token echoed in an error message, a request URL, an unexpected header
   or a JSON copy in another output. Identifying fields (`id`, `test_id`,
   `test_session_id`, `result`, timestamps and similar) are never scrubbed, so a secret
   that happens to equal one cannot blank the structure the client reads.

Known limit: XML bodies are not parsed, so a secret in XML that is not also a stored
value (layer 5) is not caught. FHIR token exchanges are JSON or form-encoded.

Redaction runs only for non-owners, so the owner's responses are byte-for-byte unchanged.

### Writes carrying `[REDACTED]`

A client that loaded redacted values can send them back. On `POST /api/test_runs`:

- Owner: an input whose value contains `[REDACTED]` is replaced with the stored value, so
  a stale tab never overwrites a real secret with the marker.
- Legacy: every stored credential-typed or secret-named value is cleared before the run
  (unless a run is already in flight, which inferno_core refuses with 409), `[REDACTED]`
  fields are dropped from the input, and inferno_core then stores whatever the request
  really supplies. (Clearing only what the request omitted was
  bypassable by naming an input in a case inferno_core ignores.)
  A run in a legacy session therefore uses only the secrets its requester typed in that
  run. This is what makes open writes on legacy sessions safe for secrets: a link holder
  can no longer point `url` at their own server and harvest the stored token.

### Logging

The platform replaces `RequestLogger`'s body logging: method, path, status and timing are
still logged; request and response bodies are not. Bodies were truncated to 100
characters and are of no operational use at that length, while they did carry inputs.
Loki already holds up to 31 days of such lines.

### The web client

The client still decides read-only mode from `/view` in the URL fragment. For a viewer the
client page response carries a small inline script that adds `/view` to the fragment
before the app starts, so a viewer sees the read-only UI instead of buttons that fail with
403. The same script adds a one-line banner saying why the page is read-only (this
browser did not create the session) and what to do (start a new session), because a
tester who opens their own session in a second browser would otherwise see Read Only
with no reason given. The owner's page is unchanged. The upstream version replaces this with an `access`
field on the session API that the client reads.

## Sessions created before the change ("legacy")

There is nothing that distinguishes a legacy session's owner from anyone else who has its
ID: the owner never received a key. Every policy is a trade-off between those two groups.

- **Chosen: redact for everyone, keep writes open, never reuse stored secrets.** No owner
  is locked out mid-event: they can still edit and run. The cost to them is that their
  credential inputs show `[REDACTED]` and must be re-entered for each run. A link holder
  can no longer read or use the secrets, but can still change inputs and start runs in
  that session (tampering with its results). Retention (`DeleteOldSessions`, nine weeks
  without a run) deletes a session's inputs, runs, results and requests but keeps the
  session row, so a legacy session stays writable, empty, until
  `LEGACY_SESSION_WRITES=closed` turns legacy sessions read-only for everyone. That is
  planned for the week after the connectathon.
- Lock legacy sessions read-only now: closes tampering, but locks out the owner of every
  session created before the deploy, including live connectathon sessions. Rejected by
  the brief.
- First browser to open it after the deploy becomes the owner: whoever clicks the shared
  link first owns the session and locks the real owner out. Rejected.
- Leave legacy sessions as they are: keeps today's exposure of the secrets they already
  hold for up to nine weeks. Rejected.

## Contract for other platform features

- `SessionAccess.owner?(env, session_id)` is the only ownership check. The results board
  publishes only when it is true; `:legacy` sessions cannot be published.
- Platform code that reads session data in-process (repositories) is not gated by this
  patch. It must copy no inputs, outputs, request/response data or messages, or pass them
  through `InfernoPlatformTemplate::SessionRedaction` first.
- The feedback page's calls (`GET /api/test_sessions/:id` and `.../results`) keep working
  for owners and viewers; it reads only ids, test ids, result codes and times.

## Not covered here

- Moving ownership to another browser (an "owner link" in the Share menu). Until then a
  second browser opening the full link is a viewer; teams that shared one session between
  laptops create one session per laptop. A query parameter carrying the key was rejected:
  it lands in the request log, trace attributes and ingress access logs. The right shape
  is a key in the URL fragment that the page posts to a claim endpoint; it is in the
  upstream draft.
- Retention: nine weeks is unchanged. Shortening it is a separate decision.
- Existing log lines in Loki that may contain truncated credentials (31-day retention).
