# Feedback flow review, 4 Dec 2026

A review of the public feedback flow (#209, live on prod since v1.4.1) and the
Inferno Failing Tests dashboard (aehrc/sparked-argo#540), ahead of the 9 to 10
Dec connectathon. Part 1 is what was verified live; part 2 is what changed;
part 3 is what needs Kyle.

## Task list

- [x] Read the runbook, code, specs, PR #209 and its review
- [x] Tell the session-auth session (#248) which session API calls the page makes
- [x] Prod read-only checks: health, token expiry, Redis switch, logs
- [x] Dev end-to-end through the intake (no post to any real repository)
- [x] Verify trace correlation and the dashboard against Tempo
- [ ] PR: refuse credential-shaped text in public fields
- [ ] PR: log one line per intake outcome
- [ ] PR: moderator runbook for the connectathon
- [ ] Adversarial read of each PR
- [ ] Proposal section (part 3) and hand-back
