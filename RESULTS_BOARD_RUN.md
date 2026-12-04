# Results board POC: run log

Working file for the session that builds the POC. Removed before the PR is marked ready.

Branch `feat/results-board-poc`, base 061a6ff. Week usage at start: 72% (stop new
subagents past 92%).

## Stages

- [x] 1. Core (Opus implementer): store, publish from a session (owner seam, redacted
      copy), entries API (JSON and FHIR TestReport), badges, standing boards per IG
      version, synthetic seed, feature flag, specs.
- [x] 2. Event mode (Opus implementer, after 1): event config file, team registration,
      scoring, AU PS track, interop exchange with screenshots, practice resets, static
      archive, event seed.
- [x] 3. Design doc `docs/results-board-design.md` (this session).
- [ ] 4. Adversarial review of the PR diff (model that did not write it), fix round.
- [ ] 5. Deployment behind the CSIRO VPN: sparked-argo PR, pending Kyle's answer on
      namespace, hostname and restriction.
- [ ] 6. Screenshots and the review page for Brett and DTR.
- [ ] 7. Hand back; three-line summary to au-fhir-inferno-4d.

## Settled

- Home: an extension of the platform app (Rack middleware, own `board_` tables in
  Inferno's database), off unless `RESULTS_BOARD_ENABLED=true`.
- Ownership check comes from the session-auth session (#248); coded behind
  `SessionOwnership.owner?(request, session_id)` until its contract lands.
- Feedback files are shared with the feedback review session: do not edit them.
- Standing boards are unranked; ranking exists only inside a time-boxed event.

## Open

- Session-auth contract: delivered (hl7au/au-fhir-inferno#253); the seam defers to it.
- Deployment: dedicated app, draft aehrc/sparked-argo#552, image tag placeholder to fill
  from this PR's `image-only` build. Kyle merges; suggested after 11 Dec 17:00 AEDT.
- Local seeded instance: see the stage 2 report (scratchpad env.sh, Postgres 55433,
  Redis container results-board-stage2-redis, Puma 4588).
