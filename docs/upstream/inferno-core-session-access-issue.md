# Draft upstream issue: inferno-framework/inferno-core

Not filed. Kyle decides whether and when to file it. A matching branch is
`feat/session-owner-access` in a local inferno-core worktree
(`../inferno-core-wt-session-access`, based on inferno-core main 895edb4), exported as
`inferno-core-session-access.patch` beside this file. hl7au/au-fhir-inferno ships the
same behaviour as a boot-time patch over 1.6.0 (`lib/inferno_platform_template/session_access*.rb`).

Paste-ready text below the line.

---

**Title:** Read-only session links are enforced only in the browser, and session APIs return entered credentials to anyone with the session ID

### Summary

An Inferno test session has no owner. The session ID is the only thing the server checks, and it grants everything:

1. The Share button's "Copy Read-Only Session Link" appends `/view` to the URL fragment. Only the web client reads it (`ShareSessionButton.tsx`, `TestSessionWrapper.tsx`); the server never sees it. Whoever holds a read-only link can change inputs and start or cancel runs through the API.
2. `GET /api/test_sessions/:id/session_data` returns every input as entered, including `oauth_credentials` and `auth_info` secrets (client secret, access and refresh tokens, private JWKS) and any custom auth header value.
3. Results (`/api/test_sessions/:id/results`, `/last_test_run`, `/api/test_runs/:id`, the result I/O route) carry the inputs and outputs each test ran with, so the same secrets appear there.
4. `GET /api/requests/:id` returns recorded request and response headers and bodies: `Authorization`, `Cookie`, `Set-Cookie`, token endpoint request and response bodies.
5. `Utils::Middleware::RequestLogger` logs the first 100 characters of every request and response body at INFO, so a `POST /api/test_runs` or a `session_data` read can put a credential into the log. (Separately, `verbose_logging?` compares the env var to `true`, not `'true'`, so it is always false.)

Session IDs are random and there is no listing API, so nobody finds sessions by guessing. The exposure comes from links being shared, which is what the Share button is for, on hosted deployments where testers enter real (if test-only) vendor credentials.

Checked against v1.6.0 and main at 895edb4.

### Impact

A read-only link posted to a chat channel or a ticket lets the reader:

- read the session's credentials and recorded bearer tokens;
- change `url` to a server they control and start a run, which sends the stored bearer token there;
- overwrite inputs or cancel runs.

### Proposed change

A server-enforced owner capability, plus redaction for everyone else. A working branch is available; summary:

- **Owner key.** Creating a session (`POST /api/test_sessions` or the form `POST /:suite_id`) mints a 256-bit key. The server stores its SHA-256 digest in a new `test_sessions.owner_key_digest` column (migration 011). The browser gets the key in an `HttpOnly; SameSite=Lax` cookie (with the `__Host-` prefix over https, so a sibling subdomain cannot plant or overwrite it) holding the keys of the sessions it created; API clients get `owner_key` in the create response and send it back as `X-Inferno-Session-Key`. Browser requests do not get `owner_key` in the body, so page JavaScript never sees it.
- **Access level** per request: `owner` (presented the key), `viewer` (session has a digest, request did not prove it), `legacy` (session created before the migration).
- **Every controller declares a policy** with `session_access :open | :create | :read | :write`; a request spec fails for a controller without one. `:write` (start or cancel a run, apply a preset) is owner-only, and refuses a request the browser marks as coming from another origin (`Sec-Fetch-Site`, `Origin`): the write routes accept form posts, and `SameSite=Lax` does not cover same-site sibling hosts. `:read` redacts for non-owners and sends `Cache-Control: no-store`. A `test_session_id` that is not a string is refused (Sequel reads an array as `IN`).
- **Redaction** (`Inferno::Utils::SessionRedaction`): credential-typed inputs keep their JSON shape with secret fields replaced by `[REDACTED]`; inputs declared with a new `sensitive: true` option, or with secret-looking names, are replaced whole; auth headers, token fields in JSON and form bodies and URL query strings are replaced; and every secret string learnt from those is scrubbed wherever else it appears in the payload.
- **Client:** `GET /api/test_sessions/:id` returns `access`; the client enters read-only mode for a viewer regardless of the URL.
- **Logging:** bodies are logged only with `VERBOSE_REQUEST_LOGGING=true` (and the comparison is fixed).
- **Legacy sessions:** writes stay open by default so nobody is locked out on upgrade (`INFERNO_LEGACY_SESSION_WRITES=closed` turns that off); reads are redacted for everyone, and a run clears the session's stored secrets first, so it uses only what its requester supplies.

Not in the branch, worth discussing:

- **Moving ownership to another browser** ("Copy owner link"). A key in a query string would land in access logs and traces; a key in the URL fragment that the page posts to a claim endpoint avoids that.
- **Storage-time redaction** of recorded `Authorization`/cookie headers as an opt-in for deployments that do not need them for debugging. Not the default: it does not remove the secrets from `session_data` or result inputs, and tests that reload a named request read its stored body.
- Whether `sensitive: true` should also render the input as a password field in the client.

Happy to open the PR if the approach looks right.
