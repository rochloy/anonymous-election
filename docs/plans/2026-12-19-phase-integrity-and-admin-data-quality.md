# Plan — v0.21.0 phase integrity + v0.22.0 admin/data quality (approved 2026-12-19)

Source findings: pentest report `evidence/10-final-report.md` (engagement 2026-12-18) — F8 (phase gates, confirm double-use), F4, F10, F7, F11; plus deferred oracle review items.

## Decisions (owner-approved)
- (a) Dates: SETUP..NOMINATION_CLOSED all editable; VOTING only `voting_end`, only later; VOTING_CLOSED+ none.
- (b) Paper actions: check-in + issue = VOTING; record / void / spoil = VOTING + VOTING_CLOSED; COMPLETED none.
  Paper batch printing = SETUP..VOTING (reprints during voting; no new blanks after polls close).
- (c) Audit details carry IDs only — no names (members or candidates), member codes, short codes, dates.

## v0.21.0 — branch agent/phase-integrity, migration item 55
- [ ] A. Phase triggers (lock phase FOR SHARE): ballots INSERT (DIGITAL=VOTING; PAPER=VOTING/VOTING_CLOSED) — also closes F4; paper tables per (b); anonymous_paper_blanks INSERT = SETUP..VOTING. Paper routes return 409.
- [ ] B. election_settings date trigger per (a) + 409 in update_dates.
- [ ] C. Confirm handler: mark used only `where used = false`, check row count; remove unreachable duplicate handler.
- [ ] D. pg_temp last in vote-writer search_path (ALTER FUNCTION); f4_results totals in one statement.
- [ ] Tests: S19/S20 + sabotage/restore; local behavioral tests with controls + phase race; unit tests (409s, double confirm).
- [ ] Prod (owner-gated): backup, apply 55, hosted suite, re-snapshot schema.sql, merge/tag/push/deploy.

## v0.22.0 — branch agent/admin-data-quality, migration item 56
- [ ] E. stats votesCast = count(ballots).
- [ ] F. IDs-only audit details at the 4 sites; CHECK constraint rejecting personal-data keys (hosted has 0 audit rows → VALID, no hash-chain rewrite); S21 + sabotage/restore.
- [ ] G. Distinct "requested in an earlier login session — request a new email" errors (phase execute/reset, wipe); User Guide note.
- [ ] Prod (owner-gated): same as v0.21.0.
