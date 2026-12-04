# Feedback flow review, 4 Dec 2026

A review of the public feedback flow (#209, live on prod since v1.4.1) and the
Inferno Failing Tests dashboard (aehrc/sparked-argo#540), ahead of the 9 to 10
Dec connectathon. Part 1 is what was verified live. Part 2 is what changed.
Part 3 is what needs Kyle, with options and a lean first.

## 1. Verified (4 Dec, about 11:00 AEDT)

Prod (read-only):

- `/feedback/` 200; `/feedback/api/config` returns `{"enabled":true}`.
- The bot token answers `GET /user` 200, expires `2027-03-02 22:19:02 UTC`, and
  has the scope `public_repo`. On `hl7au/au-fhir-inferno` it has `pull` only, so
  it can open issues but cannot label, close or lock them.
- Redis: `feedback:disabled` is absent (intake live). There are no `feedback:*`
  counters, so nothing was previewed or posted in the last two hours. The Redis
  data is on a PVC with RDB saves (`3600 1 300 100 60 10000`), so the kill
  switch survives a restart once a save has run.
- `inferno-feedback-bot` has filed no issues anywhere since go-live (2 Dec), so
  there are no real reports to learn from yet.
- The intake writes nothing to the logs. It sits above Inferno's request logger,
  so usage is invisible (fixed by #250).
- Trace correlation works: prod `inferno.test` spans carry
  `inferno.feedback_ref`. Recomputing `FeedbackReference.for` from one span's
  `inferno.test_session_id` gave the same `fb2-099c...` value. Tempo keeps
  traces for 48 hours, so the reference resolves only within two days.

Dev (end to end, nothing posted):

- `scripts/feedback-live-test.rb` ran inside the dev `inferno-app` pod with the
  real bot token, dev Redis (db 15, cleaned up afterwards) and cluster egress,
  against a repository that does not exist. GitHub answered 404, not 401, so
  the token authenticates. The intake mapped the 404 to a 502 and logged only
  the status. Every layer up to GitHub's issue creation is exercised; the 201
  itself is not (see 3.1).
- Over HTTPS: a preview with a session URL in "What happened?" gets 422. A clean
  preview renders the expected context with a `fb2-` reference and no session
  ID. A report with a foreign `Origin` or no `Origin` gets 403. `GET` on the
  report endpoint gets 405. No valid report was sent over HTTP, because dev
  posts to `hl7au/au-fhir-inferno`.
- Rate-limit keying uses the real client address: the preview counter's key
  matched the SHA-256 of this machine's public IPv4. The #209 PR listed this as
  untested live.

Failing Tests dashboard: its TraceQL selects real prod spans (`inferno.test`
with `inferno.result`, `suite_id`, `test_session_id`). It answers "the last two
days" only, by design. It has no feedback-reference input. That is deliberate
(see 3.4).

Coordination: the #248 session-auth fix keeps both session API calls the
feedback page makes open to viewers (session metadata unchanged; results keep
`id`, `test_id`, `result` and `created_at`, with credential values redacted).
The feedback page needs no change. The results-board POC reuses
`FeedbackReference.for` read-only and has its own limiter and kill switch.

## 2. Changed (draft PRs, each waiting for Kyle's merge)

- #249: refuse credential-shaped text (JWT, Bearer/Basic values, secret=value)
  in every published field. The worst realistic leak is a reporter pasting the
  Authorization header from a request log while describing a 401.
- #250: one log line per intake outcome. A posted issue logs its URL with the
  feedback reference and session ID, so triage can find the session for 31
  days (Loki) rather than 48 hours (Tempo).
- #251: a moderator card in the runbook: role, notifications, queue, secret
  handling (scrub the revision, then delete), both pause routes, finding the
  session.

Each PR was read by Fable, a different model from the one that wrote them,
over three rounds. The first read raised 1 blocker and 7 should-fixes across
the three PRs; later rounds found two regressions and one false positive in
the #249 guard, all fixed. Nothing raised is open except the trade-offs listed
in #249's body. The three PRs trial-merge cleanly together and the merged
intake spec passes. Review page: https://claude.ai/artifact/CHP8C8PLgz5fWzbFrmxDHG

## 3. Needs Kyle

### 3.1 The real post has never run

**Resolved 4 Dec.** Kyle chose one test issue on `hl7au/au-fhir-inferno`. It was
posted through the dev form's HTTP path as
[#252](https://github.com/hl7au/au-fhir-inferno/issues/252): GitHub answered 201,
the issue is visible to a logged-out visitor, and `#1`, `@octocat` and `<b>`
render as plain text. It is closed and locked, to be deleted once org issue
deletion is enabled. The options as first framed:

No issue has ever been created by the bot. The 201 path, how the issue renders,
and whether GitHub's anti-abuse treats a two-day-old account that only posts
through the API as spam (a hidden "shadow-banned" issue looks like a success to
the intake) have not been seen. The first real report at the connectathon
would be the test.

- **Lean: one post to a throwaway public repo you own, then view it logged
  out.** Create `KyleOps/inferno-feedback-livetest` (public, because the bot is
  not a collaborator), or allow this session to create it. I then run the
  live-test script from the dev pod with the bot token, check the issue renders
  for a logged-out visitor, and delete it. That proves the token, the 201, the
  rendering and the account's standing. Cost: one repo, about ten minutes.
- One clearly labelled test issue on `hl7au/au-fhir-inferno`, deleted straight
  away. It is the truest test, but the runbook forbids it and watchers get a
  notification.
- Wait for the first real report. Free, but a failure then lands on a
  participant during the event.

### 3.2 Who moderates on 9 to 10 Dec

Still unnamed. Two facts shape it:

- **Nobody can delete an issue today.** Issue deletion is off at the `hl7au`
  organisation level: GraphQL `viewerCanDelete` is false even for `KyleOps`,
  the only repository admin. An organisation owner must enable "Allow members
  to delete issues for this organization" (Member privileges). Until then the
  fastest scrub is editing the body and deleting the old revision from its
  edit history, which needs write access. Watchers will still have been
  emailed the original. **This needs an org owner before 9 Dec, whichever
  option below is chosen.**
- Five accounts hold maintain (close, lock, scrub history) and one holds triage
  (close only).

- **Lean: name one person on watch, with you as the delete and kill-switch
  backstop.** They need write or higher (all five current maintainers qualify),
  "Watch, Custom, Issues", and the card in #251. You keep delete and `kubectl`.
  Expected load is low: zero reports in two days.
- Pause the account-free intake for the event (`SET feedback:disabled 1`) and
  rely on the GitHub fallback. Nobody has to watch closely, but reporters then
  need a GitHub account, which defeats the point at the one event where most
  feedback would come in.
- Add a second admin for the event. This removes the single point for deletes,
  but it is a broad grant for a narrow need.

### 3.3 Alert on a dead token

The 2027-02-15 follow-up covers expiry. It does not cover revocation, a
suspended bot account, or GitHub refusing the token for another reason. In
every one of those cases `/feedback/api/config` still says enabled, and each
reporter only learns at the last click.

- **Lean: a Grafana Loki alert on `Feedback issue post failed: HTTP 40[134]` in
  prod-inferno**, routed through the existing alert-triage relay. It is one
  rule in sparked-argo (inside the infra fence), and it can be written after
  #250 merges, though it does not depend on it.
- Keep the dated follow-up only. Expiry is covered; anything else is found by
  a reporter.

### 3.4 Pushed back, not built

- Auto-labelling feedback issues with a GitHub Action: the bot cannot label
  (pull only), and the queue is already one search by author. It adds CI
  surface for a filter that exists.
- Hiding the button after repeated GitHub failures (a circuit breaker): rare,
  and the error message already points to the GitHub fallback. 3.3 makes the
  outage visible to us instead.
- A feedback-reference input on the Failing Tests dashboard, or a script that
  maps a reference back to a session by hashing every session row: #250's log
  line gives the session ID directly for 31 days, so both would decorate.
- A CAPTCHA or silent challenge: zero reports so far; the limits (100 an hour,
  300 a day) bound a spam run to something one person can close.
- Not refunding the quota when GitHub fails, and the different title prefixes
  of the form path and the intake path: cosmetic, bounded.

### 3.5 Smaller notes, no action proposed

- A venue NAT puts a whole room behind one address. The per-source limit (20
  reports and 120 previews an hour) is shared by everyone there. That is fine
  at expected volumes; watch `report refused HTTP 429 (source_limited)` (#250)
  during the event.
- The kit version in a report comes from `web/_test_kits/*.md` front matter,
  not the loaded gem. It matches prod today (1.5.0, 1.1.0). Deriving it on the
  server from `Gem.loaded_specs` would keep it right after a kit bump; worth
  doing when the next kit release touches that front matter anyway.
- Inferno's request log prints the first ~100 characters of every API response
  body, including `session_data`. This was flagged to the #248 session, which
  owns session data exposure.
