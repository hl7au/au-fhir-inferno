# #248 session access control: task log

- [x] Design note docs/session-access-control.md
- [x] Contract sent to feedback-review and results-board sessions
- [ ] Patch: session_access.rb, session_redaction.rb, session_access_patch.rb, migration, Rakefile, config.ru
- [ ] Specs: every route's access decision, redaction, logger
- [ ] scripts/psinferno.py sends X-Inferno-Session-Key
- [ ] Local compose run: owner create/edit/run; viewer sees results, no creds, cannot write; feedback flow
- [ ] Upstream branch in /Users/pet260/Documents/repos/inferno-core + drafted issue text (docs/upstream/)
- [ ] PR "Part of #248" with evidence; adversarial review; preview env verification
