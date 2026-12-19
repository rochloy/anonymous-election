# Technical Guide

## Architecture Overview

Anonymous Election System is a Next.js 16 (App Router) application with Supabase (PostgreSQL) backend. It implements a two-domain architecture:

- **Identity Domain** (`members`, `tokens`): Who is eligible, who has voted
- **Anonymous Domain** (`ballots`, `candidates`): What was voted, receipt codes
- **Paper Ballot Domain** (`paper_ballots`, `vote_audit_log`): Issued ballot tracking + audit
  - **Note:** `paper_ballots.status='VOTED'` is unreachable on the identity plane. Paper vote recording (`submit_paper_vote`) is member-blind and writes only to `ballots` (anonymous) and `anonymous_paper_blanks` (pool). The `PAPER_VOTED` dashboard badge is therefore never reached; `PAPER_ISSUED` remains the terminal state for checked-in paper voters. Tally is derived solely from `ballots` (anonymous). See `docs/plans/2026-09-17-v0.13.0-wave6-paper-severance.md` §N2.

All writes go through `SECURITY DEFINER` RPCs in the `private` schema. Service-role key is server-only (`lib/supabase-server.ts`), never bundled to client.

---

## Project Structure

```
anonymous-election/
├── app/
│   ├── admin/
│   │   ├── dashboard/
│   │   │   └── page.tsx          # Admin dashboard (8 tabs)
│   │   └── phase/
│   │       └── confirm/
│   │           └── page.tsx      # Email confirmation landing page
│   ├── api/
│   │   ├── admin/
│   │   │   ├── auth.ts           # requireAdmin() + requireAdminWithCsrf() + getAdminSession()
│   │   │   ├── login/            # POST /api/admin/login (creates HttpOnly cookie session)
│   │   │   ├── logout/           # POST /api/admin/logout (destroys session)
│   │   │   ├── me/               # GET /api/admin/me (session validation)
│   │   │   ├── candidates/       # CRUD candidates
│   │   │   ├── members/          # Search members
│   │   │   ├── members-import/   # CSV bulk import
│   │   │   ├── members-manage/   # List/activate/deactivate
│   │   │   ├── paper-assign/     # Assign preprinted ballot
│   │   │   ├── paper-ballot/     # Issue paper ballot
│   │   │   ├── paper-batch/      # Generate blank ballots
│   │   │   ├── paper-invalid/    # Spoil ballot
│   │   │   ├── paper-void-unused/# Void unused ballots
│   │   │   ├── paper-vote/       # Record paper vote
│   │   │   ├── phase/            # Phase control (3-level confirmation)
│   │   │   ├── stats/            # Dashboard stats
│   │   │   └── tokens-dispatch/  # Email voting/nomination tokens
│   │   ├── auth/verify-token/    # Token validation (minimal response)
│   │   ├── candidates/           # Public candidate list
│   │   ├── election/status/      # Public phase + schedule
│   │   ├── results/              # Public results
│   │   ├── verify/               # Vote verification
│   │   └── vote/[token]/         # Digital voting UI
│   ├── verify/page.tsx           # Public vote verification
│   └── vote/[token]/page.tsx     # Digital voting
├── lib/
│   ├── supabase-server.ts        # Service-role client singleton
│   ├── api-errors.ts             # Standardized error responses (generic in prod)
│   ├── input-validation.ts       # Length limits, email/phone validation
│   ├── audit-log.ts              # insertAuditLog() with hash chaining
│   └── config-validation.ts      # Module-load config validation
├── proxy.ts                      # Distributed rate limiter via Supabase RPC
├── supabase/
│   ├── schema.sql                # Base schema (tables, RLS, RPCs)
│   ├── seed.sql                  # 4 candidates, 300 members, phase=VOTING
│   ├── migration_paper_ballots.sql
│   ├── migration_public_wrappers.sql
│   ├── migration_fix_gen_random_bytes.sql
│   ├── migration_fix_service_role_grants.sql
│   ├── migration_option_e_paper_ballots_part1.sql
│   ├── migration_option_e_paper_ballots_part2.sql
│   ├── migration_phase_control.sql
│   ├── migration_admin_sessions.sql          # NEW: admin_sessions table
│   ├── migration_rate_limit.sql              # NEW: rate_limit_hits + check_rate_limit()
│   ├── migration_token_expiry.sql            # NEW: tokens.expires_at
│   ├── migration_phase_token_admin.sql       # NEW: phase_change_tokens.admin_session_id
│   └── migration_audit_log_hash_chain.sql    # NEW: audit log hash chaining
└── scripts/
    └── import-members.js
```

---

## Election Phases

### Phase Enum (Ordered)

| Order | Phase | Description | Allowed Next |
|-------|-------|-------------|--------------|
| 1 | `SETUP` | Initial configuration | `NOMINATION` |
| 2 | `NOMINATION` | Candidates can be nominated | `NOMINATION_CLOSED` |
| 3 | `NOMINATION_CLOSED` | Nominations closed, candidates finalized | `VOTING` |
| 4 | `VOTING` | Active voting period | `VOTING_CLOSED` |
| 5 | `VOTING_CLOSED` | Voting ended, tallying | `COMPLETED` |
| 6 | `COMPLETED` | Final results published | *(terminal)* |

**Defined in:** `supabase/schema.sql` (election_phase enum), `app/api/admin/phase/route.ts` (VALID_TRANSITIONS)

### Phase Transitions

**API Layer** (`app/api/admin/phase/route.ts`):
- `VALID_TRANSITIONS` map enforces sequential order
- Three-level confirmation for forward transitions:
  1. Admin clicks "Advance to X" → sends email with confirmation link
  2. Admin clicks email link → hits `/admin/phase/confirm` → calls `action: 'confirm'` with token
  3. OR admin returns to dashboard, types "CONFIRM" → calls `action: 'execute'`
- Reset action (`action: 'request_reset'` → `verify_reset_token` → `execute_reset`) allows `COMPLETED → SETUP` for testing. **This only flips `current_phase` to `SETUP` — it deletes no ballots, tokens, members, or nominations.** The only data wipe is the destructive reseed (see "Election Lifecycle & Reuse" below).
- Legacy direct `action: 'reset'` endpoint **removed** (SEC-02)

**DB Layer** (`supabase/migration_phase_control.sql`):
- Trigger `validate_phase_transition` blocks:
  - `COMPLETED → anything except COMPLETED or SETUP`
  - `VOTING_CLOSED → VOTING` (cannot reopen voting)
- All other transitions allowed at DB level

---

## Election Dates

### Schema Fields (`election_settings` table)

| Column | Type | Purpose |
|--------|------|---------|
| `nomination_start` | TIMESTAMPTZ | Nomination period opens |
| `nomination_end` | TIMESTAMPTZ | Nomination period closes |
| `voting_start` | TIMESTAMPTZ | Voting period opens |
| `voting_end` | TIMESTAMPTZ | Voting period closes |

### Behavior

| Date | Used By |
|------|---------|
| `nomination_start` / `nomination_end` | Display only (admin dashboard, public `/api/election/status`) |
| `voting_start` / `voting_end` | Display only + **vote RPC** (`cast_vote`) checks `voting_end` to reject votes after expiry |

**Critical:** Dates are **informational/display only**. They do **not** automatically advance phases. Phase transitions require manual admin action via the dashboard.

The vote RPC (`private.cast_vote`) checks `voting_end` and rejects votes if `NOW() > voting_end`, but the phase stays `VOTING` until an admin manually clicks "Advance to VOTING_CLOSED".

### Admin UI

- **Election Settings tab** → "Election Dates" pane
- Controlled form with 4 datetime-local inputs
- "Save Dates" button calls `POST /api/admin/phase` with `action: 'update_dates'`
- Updates `election_settings` table, logs to `vote_audit_log` as `ELECTION_DATES_UPDATED`

---

## Admin Dashboard (8 Tabs)

| Tab | Route | Features |
|-----|-------|----------|
| 1 | Search & Issue Paper Ballot | Search members, issue paper ballots with QR |
| 2 | Preprinted Ballots | Generate blank ballots, assign via QR scan, void unused |
| 3 | Record / Spoil Vote | Record paper votes via QR, mark ballots spoiled |
| 4 | Election Settings | Phase control (3-level), dates, reset election |
| 5 | Candidates | CRUD (name, statement, photo, active) |
| 6 | Members Management | CSV import (email optional), activate/deactivate |
| 7 | Token Dispatch | Send voting/nomination tokens via email |
| 8 | Audit Log | Filterable, paginated view of all actions |

---

## Development Setup

### Prerequisites
- Node.js 24+ (via nvm)
- npm
- Supabase project with migrations applied

### Install
```bash
npm install
```

### Run Dev Server
```bash
npm run dev
```

### Build
```bash
npm run build
```

### Lint
```bash
npm run lint
```

### Security Commands
```bash
npm run audit        # npm audit --audit-level=high
npm run sbom         # Generate CycloneDX SBOM
npm run security:check  # Run both audit + sbom
```

### Database Migrations — historical production application order

The numbered list records the order in which migration files were applied to the evolving
hosted database. **Do not replay it unchanged for a fresh destructive rebuild.** A clean
local F4 bootstrap exposed two historical-schema assumptions: item 17 revokes a legacy
function overload absent from a fresh schema, and item 21's `seed.sql` references
`eligibility_adjudications`, which is created only at item 31. The live-required
`migration_admin_session_scope.sql` is also absent from this numbered list. A fresh
rebuild requires a separately reviewed, tested recipe; the local F4 test bootstrap
described at item 46 is **not** that general-purpose recipe. For changes to the current
hosted database, apply only the new terminal migration after the already-applied items,
subject to its own approval and verification gates.

1. `supabase/schema.sql` — **Consolidated baseline (2026-10-08; re-snapshot at item 58 on 2026-12-19): supersedes historical items 2–58 for fresh rebuilds.** A verified point-in-time snapshot of the live application schemas at item 58, self-contained (creates the `extensions` schema, the `uuid-ossp`/`pg_trgm`/`pgcrypto` extensions, and the `f4_public_reader` role). Items 2–47 below are the historical application-order record — they are all already included in the baseline; do NOT replay them onto a baseline-built database. Accepted by the standing security-invariant suite (`npm run test:db-security`) plus a full paper-vote happy-path probe against a baseline-built local database.
2. `supabase/migration_paper_ballots.sql`
3. `supabase/migration_fix_paper_rpcs.sql`
4. `supabase/migration_public_wrappers.sql`
5. `supabase/migration_fix_gen_random_bytes.sql`
6. `supabase/migration_fix_service_role_grants.sql`
7. `supabase/migration_admin_sessions.sql`
8. `supabase/migration_rate_limit.sql`
9. `supabase/migration_token_expiry.sql`
10. `supabase/migration_option_e_paper_ballots_part1.sql`
11. `supabase/migration_option_e_paper_ballots_part2.sql`
12. `supabase/migration_phase_control.sql`
13. `supabase/migration_phase_token_admin.sql`
14. `supabase/migration_audit_log_hash_chain.sql`
15. `supabase/migration_enforce_token_expiry.sql`      # has OLD leaky digital payload — MUST precede opaque fix
16. `supabase/migration_configurable_token_ttl.sql`   # additive: election_settings.voting_token_ttl_hours
17. `supabase/migration_lock_public_vote_wrappers.sql`
18. `supabase/migration_drop_legacy_paper_vote_overload.sql`
19. `supabase/migration_opaque_ballot_ids.sql`         # v0.3.0 — final writer: opaque submit_anonymous_vote / issue_paper_ballot / generate_blank_paper_ballot_batch
20. `supabase/migration_fix_spoil_frees_token.sql`     # v0.3.0 — final writer: spoil_paper_ballot frees reserved digital token
21. `supabase/seed.sql`                                # LAST of the base rebuild — sets phase=VOTING, inserts candidates/members
22. `supabase/migration_nomination_submission.sql`    # Nomination feature: submit_nomination + search + admin_add_nomination + anonymous_nominations lockdown (references election_settings id=1, so runs after seed)
23. `supabase/migration_nomination_hardening.sql`      # SEC-02b/SEC-03 rate-limit hardening: REVOKE check_rate_limit + cleanup_rate_limit_hits + created_at index (runs after migration_rate_limit.sql AND migration_nomination_submission.sql)
24. `supabase/migration_nomination_public_wrappers.sql` # public wrappers for search_members_for_nomination / submit_nomination / admin_add_nomination — WITHOUT these the nomination HTTP flow silently returns empty (private schema is not PostgREST-exposed). Runs after migration_nomination_submission.sql
25. `supabase/migration_fix_admin_id_fk.sql`           # repoints vote_audit_log.admin_id + nomination_adjudications.admin_id FKs from members(id) -> admin_sessions(id) ON DELETE RESTRICT (admin identity is a session id, not a member); adds admin_sessions revoke-not-delete columns (revoked_at/revoke_reason, token_hash nullable); vote_audit_log append-only trigger; atomic private+public adjudicate_nomination RPC. Runs after both admin_sessions (item 7) and nomination_submission (item 22) exist
26. `supabase/migration_member_mgmt_phase_gate.sql`    # Wave 0.2 — member-management phase gate + RPCs: private/public assert_electorate_editable (edits allowed only in SETUP/NOMINATION/NOMINATION_CLOSED), create_member (single-add, generates M-<hex> when member_code absent, 23505 MEMBER_UNIQUE_CONFLICT on dup), set_member_active (phase-gated activate/deactivate). service_role-only grants. Runs after seed.sql (references election_settings id=1)
27. `supabase/migration_token_reissue.sql`             # v0.7.0 Token Void & Reissue — adds tokens.void_reason / voided_at / reissued_from_token_id (self-FK ON DELETE NO ACTION), partial unique index enforcing one active token per member per type, the reissue RPC, and a voided-token guard in submit_anonymous_vote (voided token rejected with 'Voting phase is closed or expired.'). Idempotent. Runs after the base rebuild
28. `supabase/migration_wave3_paper_token_reserve.sql` # v0.9.0 Wave 3 Paper-Ballot Integrity — FINAL writer for issue_paper_ballot + spoil_paper_ballot (supersedes items 19/20 for these two). Model A issue_paper_ballot now locks the VOTING token FOR UPDATE *before* inserting the paper ballot (same lock order as submit_anonymous_vote) and reserves it (is_used=TRUE, channel_sent='PAPER'), closing the double-vote gap; adds a >1-non-voided-token integrity guard. spoil_paper_ballot frees the reserved token for status IN ('ISSUED','ISSUED_TO_VOTER') (was ISSUED_TO_VOTER only), keeping the channel_sent='PAPER' guard so a genuine digital/EMAIL token is never cleared. Idempotent. MUST run last of the paper-ballot writers.
29. `supabase/migration_wave6_nomination_prefix_search.sql` # v0.11.0 Wave 6 — FINAL writer for search_members_for_nomination (supersedes the matching predicate in item 22). Replaces the single pg_trgm `%` similarity predicate with a hybrid `full_name ILIKE p_query || '%' OR p_query <% full_name` (word_similarity), ordered by word_similarity DESC — guarantees short-prefix matches (e.g. 'andr' → all 'Andrew …') that the bare `%` operator missed, while keeping fuzzy tolerance. Signature/return/SECURITY DEFINER/search_path and all token+phase guards preserved byte-identical; CREATE OR REPLACE retains the item-22 REVOKE/GRANT ACL. Idempotent. Runs after item 22 (must be the LAST writer for search_members_for_nomination).
30. `supabase/migration_wave5_governance_ledger.sql` — wipe-surviving governance/RoPA ledger (governance schema; excluded from seed.sql).
31. `supabase/migration_wave5_eligibility_schema.sql` — eligibility columns + eligibility_adjudications.
32. `supabase/migration_wave5_eligibility_enforcement.sql` — **MUST be the final writer** for submit_anonymous_vote / issue_paper_ballot / issue_preprinted_paper_ballot; adds token-eligibility trigger + purge_roster_pii. Re-running any earlier writer for those RPCs after this re-opens the eligibility gap.
33. `supabase/migration_wave5_eligibility_adjudication.sql` — atomic `adjudicate_eligibility` RPC + public wrapper (members override + append-only `eligibility_adjudications` audit in one transaction). Independent of the item-32 writers; safe to run after 32.
34. `supabase/migration_wave6_paper_severance.sql` — **v0.13.0 Wave 6 — FINAL writer for the entire paper plane.** Structurally severs the paper identity plane from the anonymous ballot plane (clears the council real-PII NO-GO: C1 `vote_audit_log` register, C2 shared `ballot_id` join; C3 timing-correlation is an accepted deferred residual). Adds immutable `election_settings.paper_ballot_layout` (SEPARATE_SLIP default / SINGLE_SHEET, immutable once phase ∈ VOTING/VOTING_CLOSED/COMPLETED) + token reservation columns; creates the member-blind `anonymous_paper_blanks` pool and split audit tables (`participation_audit` identity-only, `ballot_audit_log` ballot-only, each with a CHECK rejecting the opposite plane's handles); repurposes `paper_ballots` as identity-only (drops `ballot_id`/`candidate_id`, migrates legacy history); retro-scrubs `vote_audit_log` vote handles + installs a no-colocation CHECK/trigger + append-only trigger (SEC-18 hash chain preserved); replaces the matched-pair paper RPCs with split writers (`check_in_paper_voter` identity-only, `generate_anonymous_blank_ballot_pool`, `submit_paper_vote` returning `{success,message,receipt_code}` only, `correct_paper_vote`, `spoil_paper_check_in`, `void_anonymous_paper_blank`, `paper_pool_reconciliation`); deprecated matched-pair RPCs (`issue_paper_ballot`, `issue_preprinted_paper_ballot`, `generate_blank_paper_ballot_batch`) fail closed with a `superseded` message. Requires `admin_sessions`, `tokens.voided_at`, Wave 5 eligibility columns, and `private.hmac_sign/hmac_verify/generate_short_code`. **IRREVERSIBLE** (retro-scrub NULLs + `DROP … CASCADE`); not idempotent across a partial failure. Runs after items 30–33.
35. `supabase/migration_wave7_digital_severance.sql` — **v0.13.0 Wave 7 — FINAL writer for the digital vote plane.** Adds transient-reservation two-phase digital voting (redeem → cast → optional release), `election_settings.digital_write_mode` (`LEGACY` default / `TWO_PHASE` opt-in), and `election_settings.digital_credential_ttl_minutes` (default 15, CHECK 1..1440). Apply is backward-safe (stays LEGACY until explicitly switched).
36. `supabase/migration_wave8_voting_entitlement_provision.sql` — **v0.14.0 Wave 8 — FINAL writer for `check_in_paper_voter`.** Adds `private/public.ensure_voting_entitlement` + `private/public.provision_voting_entitlements` (SECURITY DEFINER, service_role only) and amends `check_in_paper_voter` to lazy-create the entitlement when absent (`channel_sent='NONE'`). Entitlement guard = zero non-voided VOTING tokens; outcomes 0→create / 1 unused→exists / 1 used→consumed / >1→integrity error. Batch audit routes through `insert_audit_log` (SEC-18 hash chain). Runs after item 35. (Note: `provision_voting_entitlements` was removed by item 52 — F9 Option C; `ensure_voting_entitlement` remains.)
37. `supabase/migration_wave9_allow_member_add_during_voting.sql` — **Wave 9 — configurable late member addition during VOTING.** Adds `election_settings.allow_adding_member_during_voting` (default FALSE) + `private.assert_member_creation_allowed()`; `create_member` swaps its gate to the new assert (VOTING allowed only when the flag is on). `set_member_active` keeps `assert_electorate_editable()` (NOT relaxed); bulk CSV import keeps its own API-layer gate (NOT relaxed). The setting itself is only changeable during SETUP/NOMINATION/NOMINATION_CLOSED/VOTING (settings API layer). Runs after item 36.
38. `supabase/migration_wipe_election_data.sql` — **v0.15.2+ — in-app "Danger Zone" database wipe RPC.** `private.wipe_election_data(p_admin_id)`: SETUP-only gate (server-enforced), atomic (one function = one transaction — a mid-way failure rolls back everything), data-only (the seed.sql truncate list + `DELETE FROM members`; HMAC key + schema untouched), governance-logged (`WIPE_STARTED`/`WIPE_COMPLETED` appended to the wipe-surviving ledger inside the transaction — `vote_audit_log` is wiped and must NOT carry the wipe event). REVOKE/GRANT signature MUST be `(UUID)` (a zero-arg reference fails 42883 and leaves the function PUBLIC-executable). Runs after items 30 (governance ledger) and 37.
39. `supabase/migration_repoint_paper_actor_fks.sql` — **repoints the one remaining wrong paper-plane actor FK** (`paper_ballot_batches.generated_by`) from `members(id)` to `admin_sessions(id) ON DELETE RESTRICT` (same precedent as item 25; admin identity is a session id, not a member). Live-DB verified 2026-09-30: the `paper_ballots` actor columns (`checked_in_by`/`spoiled_by`/`voided_by`) were already repointed by Wave 6 (item 34), and the pre-Wave-6 `issued_by`/`recorded_by` columns no longer exist — this migration deliberately touches only the batch table. Hard NULL pre-check (data-safe only while unwritten), dynamic FK drop (robust to constraint-name drift), idempotent re-add. Does NOT re-enable RPC writes to the column (separate decision). SETUP-phase maintenance only. Runs after item 25 (which created the `admin_sessions` revoke-not-delete lifecycle).
40. `supabase/migration_wipe_election_data_public_wrapper.sql` — **public PostgREST wrapper for the item-38 wipe RPC.** Item 38 created `private.wipe_election_data` only; `private` is not PostgREST-exposed, so the wipe route's `supabaseServer.rpc('wipe_election_data')` failed with "Could not find the function public.wipe_election_data(p_admin_id) in the schema cache". Adds `public.wipe_election_data(p_admin_id UUID DEFAULT NULL)` (SQL, SECURITY DEFINER, forwards to the private function), `REVOKE EXECUTE … (UUID) FROM PUBLIC, anon, authenticated` + `GRANT … TO service_role` (the wrapper has no internal auth — an unrevoked PUBLIC default would let the anon key wipe the DB during SETUP), and `NOTIFY pgrst, 'reload schema'`. Idempotent. Runs after item 38.
41. `supabase/migration_wipe_election_data_safeupdate_fix.sql` — **FINAL writer for `private.wipe_election_data`.** Supabase loads the pg-safeupdate extension for API (PostgREST) requests, which rejects any `DELETE`/`UPDATE` without a `WHERE` clause — including inside SECURITY DEFINER functions — so item 38's `DELETE FROM members;` failed with "DELETE requires a WHERE clause" (the SQL Editor does not load the extension, so `seed.sql` is unaffected). Redefines the function identically to item 38 except `DELETE FROM members WHERE id IS NOT NULL;`, and re-asserts the `(UUID)` REVOKE/GRANT. Signature unchanged, so the item-40 wrapper keeps working. Idempotent. Runs after item 40.
42. `supabase/migration_lock_audit_log_functions.sql` — **revokes the default PUBLIC/anon/authenticated EXECUTE** on `public.insert_audit_log(TEXT, UUID, UUID, JSONB)` and `public.compute_audit_log_hash(TEXT, UUID, UUID, JSONB, CHAR, TIMESTAMPTZ)` (created by `migration_audit_log_hash_chain.sql`, which only GRANTed `service_role`). Live check 2026-10-05 showed both callable by `anon`, allowing forged `vote_audit_log` rows via `/rest/v1/rpc/insert_audit_log`. Re-GRANTs `service_role`; reloads the PostgREST schema cache. Idempotent. Runs after the hash-chain migration (any position after it; listed last).
43. `supabase/migration_wipe_email_confirmation.sql` — **FINAL writer for in-app wipe RPC signatures and enforcement.** Adds `public.wipe_confirmation_tokens` (`admin_session_id` PK FK→`admin_sessions` ON DELETE CASCADE, `token_hash` unique, `expires_at`, `confirmed_at`, `created_at`) with RLS enabled, no policies, anon/authenticated revoked, and explicit `service_role` table grants. Drops token-less wipe signatures (`public/private.wipe_election_data(UUID)`), introduces `private.wipe_election_data(p_admin_id UUID, p_token_hash VARCHAR)` + `public` wrapper of the same signature, preserves item-41 body/guards (including `DELETE FROM members WHERE id IS NOT NULL`, governance events, search_path/SECURITY DEFINER), and adds pre-delete gates: lock `election_settings` row (`FOR UPDATE`), require `SETUP`, require matching confirmed+unexpired `wipe_confirmation_tokens` row (`wipe not confirmed` / `wipe confirmation expired`). Also truncates `wipe_confirmation_tokens` during wipe. Re-asserts REVOKE/GRANT on exact `(UUID, VARCHAR)` signatures and reloads PostgREST schema cache. Idempotent/re-runnable. Runs after item 42.
   - Verification helper (excluded from canonical run order): `supabase/verify_wipe_email_confirmation.sql` (read-only / rollback-only SQL Editor checks for privileges, RLS posture, and no-token rejection).
44. `supabase/migration_nomination_adjudication_hardening.sql` — **FINAL writer for nomination adjudication RPC signatures in this chain.** Replaces `private/public.adjudicate_nomination(TEXT, UUID, UUID[], UUID, TEXT, TEXT, UUID, TEXT)` in-place while preserving the existing action/audit behavior and wrapper shape; adds strict input guards for `affected_nomination_ids` (reject null elements, duplicates, nonexistent IDs), acquires row locks on all targeted `anonymous_nominations` in deterministic UUID order (`FOR UPDATE`, no `SKIP LOCKED`), then in a separate statement rejects any overlap with historical `nomination_adjudications.affected_nomination_ids` across **all** decision types before candidate creation. Re-asserts service_role-only EXECUTE for private+public signatures. Also adds `private/public.get_pending_unmatched_nominations(p_limit INT, p_cursor_date DATE, p_cursor_id UUID)` (SECURITY DEFINER, service_role-only) so admin pending-unmatched reads exclude IDs present in any adjudication row using `NOT EXISTS`, with deterministic keyset ordering (`submitted_date DESC NULLS LAST, id ASC`) and cursor pagination. Assumes READ COMMITTED; intentionally no new unique index (live UAT may already contain historical duplicate DISCARD rows). Runs after item 43.
   - Verification helper (excluded from canonical run order): `supabase/verify_nomination_adjudication_hardening.sql` (rollback-only SQL Editor assertions over synthetic fixture IDs; verifies private+public wrapper behavior across DISCARD/MERGE/PROMOTE, repeat/mixed/nonexistent/null/duplicate rejection, and pending-list exclusion including historical duplicate adjudication rows).
45. `supabase/migration_wipe_completeness.sql` — **FINAL writer for `private.wipe_election_data(UUID, VARCHAR)` completeness + race hardening.** Preserves item-43 controls (SETUP gate via locked election row, session/token-hash match, confirmed+unexpired token gate, governance `WIPE_STARTED`/`WIPE_COMPLETED` in-transaction, `DELETE FROM members WHERE id IS NOT NULL`, reset phase to `SETUP`, no governance truncation), and adds: explicit rejection when `election_settings(id=1)` is missing (`IF NOT FOUND OR v_phase IS NULL`), `FOR UPDATE` lock on the matching `wipe_confirmation_tokens` row (closes cancel/execute race), **post-lock wall-clock expiry check** via `clock_timestamp()` (denies wipe if expiry passes while waiting for lock), expanded wipe scope (`anonymous_paper_blanks`, `anonymous_digital_credentials`, `digital_credential_reservations`, `nomination_adjudications`, `participation_audit`, `ballot_audit_log` plus prior scoped tables), and a fail-closed post-wipe emptiness assertion over all scoped tables + members before logging `WIPE_COMPLETED`. Public wrapper signature remains `(UUID, VARCHAR)` and ACL is re-asserted service_role-only. Runs after item 44.
   - Verification helper (excluded from canonical run order): `supabase/verify_wipe_completeness.sql` (**read-only** SQL Editor checks only) fail-loud asserts exact signatures/ACL (and no legacy overloads) plus private-function definition markers (settings/token locks, `clock_timestamp()` expiry check, expanded truncate scope, fail-closed post-wipe assertion). It intentionally does **not** invoke `wipe_election_data`; destructive behavior verification belongs in an isolated disposable DB harness.
46. `supabase/migration_f4_public_reads_m1.sql` — **FIRST-RUN ONLY additive public-read boundary for F4 (hosted-applied on committed SQL; SQL Editor apply + read-only verifier succeeded).** Adds a dedicated restricted reader owner role (`f4_public_reader`, `NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS`), column-scoped SELECT grants plus role-targeted RLS read policies on `election_settings`/`candidates`/`ballots`, and four SECURITY DEFINER `public` RPCs with fixed `search_path=''` and exact-signature ACLs:
   - `public.f4_election_status()`
   - `public.f4_candidates()`
   - `public.f4_verify_ballot(text, text)`
   - `public.f4_results(text)`
   The migration is fail-loud first-run guarded: aborts if `f4_public_reader` already exists or if **any** prior `public` function exists under the four F4 names (including overloads); function creation is `CREATE FUNCTION` (no `OR REPLACE`) to prevent inherited ownership/grants. Postconditions assert exact owner/grant posture and direct `anon`/`authenticated` table+column SELECT denial remains intact. Scope is read-only exposure: **no vote-data writes**. Hosted verification after apply was intentionally limited to empty-SETUP posture checks: anon-key direct table SELECT denial plus all four F4 RPC probes returned PASS with `stage=ALL`. Route cutover is now merged/pushed on `main` (`b6c44fe`) and deployed via `vercel --prod`; seven read-only empty-SETUP route probes passed (public pages 200, unauthenticated `/api/admin/stats` 401). M2 policy cleanup is still not hosted-applied. For local disposable replay, this was validated only on the local fixture chain rooted at item 45 base with targeted local adaptations (omit seed item 21, plus local scope overlays including prior scope-7a/local-item-17 transform); this is intentionally **not** a canonical fresh-rebuild proof and does not substitute for hosted-order verification. Do not infer hosted published/open behavior from these probes; those scenarios are evidenced only by seeded local tests.
   - Verification helper (excluded from canonical run order): `supabase/verify_f4_public_reads_m1.sql` (read-only SQL assertions for exact 4 RPC signatures, function owners/ACL posture, reader role attributes, role-targeted RLS policies, and table/column grant boundaries).

47. `supabase/migration_f4_public_reads_m2.sql` — **FIRST-RUN ONLY policy-only cleanup for F4 (hosted-applied per user report; read-only verifier/probe reported pass).** Drops exactly three superseded quoted `PUBLIC FOR SELECT` policies on the three source tables once app cutover no longer depends on them, while retaining RLS enabled state, owner-targeted reader policies, and direct `anon`/`authenticated` table+column SELECT denial. The migration is atomic with fail-loud preflight and postcheck guards that reject: missing target policies, surviving forbidden grants, missing expected M1 RPC EXECUTE grants, or unexpected overload drift on the four F4 RPC names/signatures. This migration is read-boundary cleanup only: **no vote/member/candidate data writes**.
   - Verification helper (excluded from canonical run order): `supabase/verify_f4_public_reads_m2.sql` (read-only SQL assertions for post-M2 policy/ACL/function posture; no DDL/DML).

   > M2 rollout status: validated on local disposable fixture with three seeded ballots (two digital + one paper) and verifier pass, including known-bad column-grant rollback guard pass. Hosted application was later reported on item 47 as well: user reported hosted migration apply + read-only verifier success (`Success. No rows returned`) and hosted anon-key probe `PASS stage=ALL` after M2.
   > M2 rollback rule: if recovery is required, use a separately approved **narrow forward policy restoration** migration scoped only to the removed quoted policies. Do **not** reintroduce direct `anon` table/column SELECT grants.

   > Evidence caveat: hosted evidence above is intentionally empty-SETUP/read-boundary posture only (ACL + RPC reachability). Published/open behavior assertions remain from the seeded local fixture tests; no hosted populated-phase seeding was performed for verification.

48. `supabase/migration_drop_ballot_hmac.sql` — **Removes the ballot HMAC layer (Option E, council verdict 2026-10-08; hosted-applied 2026-10-08).** The signature gated nothing: every `hmac_verify` caller follows the check with an exact-match lookup in the server-only `anonymous_paper_blanks` pool (256-bit CSPRNG IDs the key does not influence), and the public verification surface (`f4_verify_ballot`) never checked it. Ballot IDs change from `PAPER:<64hex>.<64hex-sig>` (~135 chars) to `PAPER:<64hex>` (70 chars; digital IDs likewise lose the signature). The three paper RPCs (`submit_paper_vote`, `correct_paper_vote`, `void_anonymous_paper_blank`) shape-check IDs inline (`^PAPER:[0-9a-f]{64}$`); the two digital writers (`cast_anonymous_digital_vote`, `submit_anonymous_vote`) assign the payload directly; `private.hmac_sign`/`hmac_verify` are dropped (no key to provision, no fail-closed trade-off, no DR exposure). Also moves `generate_short_code` from non-crypto `random()` to `gen_random_bytes` (uniform: 256 % 32 == 0). The five modified RPC bodies are extracted verbatim from the live schema and altered by one sed rule each; fail-closed post-conditions abort on any residual `hmac_*` reference. Applied pre-election (SETUP phase, empty pool, nothing printed). **Requires an app redeploy before VOTING opens** (`lib/ballot.ts` shape regex and scan/verify UI placeholders were updated in the same change).

49. `supabase/migration_f4_verify_paper_receipts.sql` — **f4_verify_ballot accepts paper (PB-) receipts (hosted-applied 2026-10-08).** Previously the receipt branch accepted only the digital pattern `^VC-[0-9A-F]{10}$` and returned `found:false` BEFORE the ballot lookup, so a paper voter entering their `PB-` receipt got a false "not found" even with a valid ballot ID. The pattern becomes `^(VC|PB)-[0-9A-F]{10}$` and canonicalization preserves the prefix instead of hardcoding `VC-`. `f4_results` needed no change (no format guard; case-insensitive exact match). No new exposure: the response is still only `{found, channel, cast_date, receipt_match}` — never the candidate — and paper voters already hold the ballot ID printed on their ballot. **Ownership note:** the function is owned by `f4_public_reader` (F4 M1 isolation — the `postgres` role cannot alter the public verify surface unassumed), so the migration runs `SET ROLE f4_public_reader`, toggling the membership's `SET OPTION` on for the duration of one transaction and off again (postgres holds ADMIN on the auto-granted membership but not SET), and likewise grants/revokes `CREATE` on schema `public` to the reader role only transiently. All pre-existing membership rows are left byte-identical. Fail-closed post-conditions assert the new pattern, the prefix-preserving canonicalization, and the anon-only ACL posture.

50. `supabase/migration_wipe_schema_coverage.sql` — **F16 structural fix: schema-structural wipe completeness assertion (hosted-applied 2026-10-08).** Replaces `private.wipe_election_data`'s enumerated 18-table `EXISTS` chain — which let the historical `backup_wave6` schema (co-located member/ballot/candidate rows) survive a full wipe undetected — with a dynamic check: (a) any non-system schema other than `public`/`private`/`governance` aborts the wipe outright (Supabase platform schemas — `auth`, `storage`, `realtime`, `vault`, `extensions`, `graphql`, `graphql_public`, `pgbouncer`, `supabase_migrations` — allowlisted; `pg_*` filtered by pattern); (b) the survivor allowlist (`public.election_settings`, `governance.processing_activity_ledger`) must exist, so typos fail loudly; (c) every other table / partitioned table / materialized view in the application schemas must be empty, discovered dynamically — new tables are covered by default. The public wrapper is unchanged; ACLs re-asserted service_role-only on both signatures. Proven locally: the old wipe reproduced the F16 hole (seeded rogue schema survived), the fixed wipe aborts on a rogue schema and on a rogue public table (with full rollback each time) and succeeds only once they are removed. The admin UI maps both abort messages to actionable text.
   - Standing security-invariant suite (excluded from canonical run order): `supabase/test_db_security.sql` + `scripts/test-db-security.sh` (`local` / `hosted` / `prove-red`; wired as `npm run test:db-security`). Read-only and production-safe; proven RED via the sabotage/restore cycle; doubles as the acceptance test for the Stage 2 baseline rebuild.

51. `supabase/migration_remove_candidate_photo_url.sql` — **Removes `candidates.photo_url` entirely (hosted-applied 2026-10-08).** The field was never rendered anywhere in the UI. `f4_candidates`/`f4_results` are rewritten without the column (extracted verbatim from the item-50 baseline, sed-verified; the item-49 SET ROLE dance applies — membership rows and the reader's schema privileges restored byte-identical), then the column is dropped; its `f4_public_reader` column grant dies with it, and the remaining grant set is asserted exactly (`created_at,full_name,id,is_active,statement`). Fail-closed post-conditions cover the column absence, both RPC bodies, f4 ACL/ownership posture, the untouched f4 RPCs, the unwound ownership dance, and the column-grant set. Companion app change: `img-src` tightened to `'self' data: blob:` (the `https:` wildcard existed only for this field).

52. `supabase/migration_tier1_remove_provision.sql` — **Removes `provision_voting_entitlements` (private + public service_role wrapper) — Tier-1 pentest fix F9, Option C.** The batch-provision RPC created VOTING entitlements with `channel_sent='NONE'` and a server-side raw hash nobody holds; `tokens-dispatch` then refuses those members ("Already has an unused VOTING token"), so provisioned members could never receive a digital voting link (live-confirmed 2026-12-18). Digital links are issued exclusively via `tokens-dispatch`; paper entitlements are created lazily by `check_in_paper_voter`. `ensure_voting_entitlement` is retained (used by dispatch + paper check-in). Idempotent (`DROP FUNCTION IF EXISTS`) so a fresh baseline rebuild — which no longer defines the RPC — is unaffected. Companion app change: `POST /api/admin/tokens-provision` route deleted. **Hosted-applied 2026-12-19.** Included in the item-53 baseline re-snapshot.

53. `supabase/migration_tier1_digital_vote_integrity.sql` — **Digital-vote integrity — Tier-1 pentest fix F3 (hosted-applied 2026-12-19).** Adds the candidate `is_active` guard to `private.cast_anonymous_digital_vote` and `private.submit_anonymous_vote` (matching `submit_paper_vote`), and makes `public.f4_results` count `totalVotes` over active-candidate ballots only, so the total reconciles with the published list and percentages sum to 100. Single transaction; the item-49 SET ROLE dance applies to `f4_results`. Pinned by suite checks S16/S17 (proven RED via sabotage/restore); behavior verified locally (inactive vote rejected with no ballot written; active-candidate control succeeds). Included in the item-53 baseline re-snapshot.

54. `supabase/migration_freeze_candidates_during_voting.sql` — **Candidate list frozen once voting opens (F3 follow-up, Option A).** Row-level BEFORE INSERT/UPDATE/DELETE trigger `trg_candidates_frozen_during_voting` on `public.candidates` (function `private.enforce_candidates_frozen_during_voting`, SECURITY DEFINER, empty search_path, PUBLIC/anon/authenticated revoked) raises `check_violation` when the phase is VOTING, VOTING_CLOSED or COMPLETED — the same freeze point as `paper_ballot_layout`. Reads the phase `FOR SHARE` so edits serialize with phase changes. TRUNCATE (SETUP-only wipe, `seed.sql`) is unaffected; `seed.sql` now opens VOTING after loading candidates. Companion app change: `app/api/admin/candidates` returns 409 for POST/PATCH/DELETE from VOTING onward (and maps a racing trigger error to 409); the dashboard disables the controls. Pinned by suite check S18. **Hosted-applied 2026-12-19**; included in the item-54 baseline re-snapshot.

55. `supabase/migration_phase_integrity.sql` — **Phase gates for votes, paper ballots and election dates (pentest F8 + F4, v0.21.0).** Trigger function `private.enforce_vote_phase` (reads the phase `FOR SHARE`) on `ballots`, `anonymous_paper_blanks` and `paper_ballots` (INSERT/UPDATE): digital ballot = VOTING; paper ballot insert/correct = VOTING, VOTING_CLOSED; blank printing = SETUP..VOTING; blank cast/void = VOTING, VOTING_CLOSED; paper issue + check-in = VOTING; spoil = VOTING, VOTING_CLOSED. `private.enforce_election_dates_phase` on `election_settings` date columns: during VOTING only `voting_end`, only later; none from VOTING_CLOSED. DELETE/TRUNCATE ungated (SETUP-only wipe). Also: `f4_results` STABLE; `pg_temp` last in the digital vote writers' `search_path`. Pinned by S19/S20; behavioral matrix `supabase/test_phase_gates_local.sql`. **Hosted-applied 2026-12-19**; included in the item-56 baseline re-snapshot.

56. `supabase/migration_audit_log_no_personal_data.sql` — **Audit log rejects personal data (pentest F7, v0.22.0).** Adds validated CHECK `vote_audit_log_no_personal_data_chk`: `details` may not contain keys `full_name`, `member_name`, `member_code`, `email`, `phone`, `participation_date`. Existing rows are not rewritten (append-only hash chain); the VALID add requires no violating rows (hosted had 0 audit rows at the time). Pinned by S21. App side: audit details carry IDs only at `app/api/admin/{candidates,members-manage,paper-check-in}`; failures are logged via `logError`. **Hosted-applied 2026-12-19**; included in the item-56 baseline re-snapshot.

57. `supabase/migration_adjudicate_active_guard.sql` — **Nomination adjudication refuses inactive members/candidates (pentest F8, v0.23.0).** Replaces `private.adjudicate_nomination`: PROMOTE with a member nominee requires the member to exist AND `is_active` ("Nominee member not found or inactive."); MERGE requires `p_candidate_id` to exist AND `is_active` ("Candidate not found or inactive."). Signature, defaults, `SECURITY DEFINER`, `search_path` and ACLs are unchanged. Pinned by S22 (with a sabotage/restore RED proof); local behavioral probe verified reject-inactive and accept-active on both decisions. **Hosted-applied 2026-12-19**; included in the item-58 baseline re-snapshot.

58. `supabase/migration_serialize_audit_and_rate_limit.sql` — **Audit chain and rate limiter are race-safe (pentest F6, v0.23.0).** `public.insert_audit_log` takes `pg_advisory_xact_lock(hashtextextended('vote_audit_log_chain', 0))` before the previous-hash read and sets `created_at` via `clock_timestamp()` after the lock (creation order == chain order; `vote_audit_log.id` is a random UUID and cannot order the tip). `public.check_rate_limit` takes `pg_advisory_xact_lock(hashtextextended('rate_limit:' || p_identifier, 0))` around DELETE/COUNT/INSERT so a concurrent burst cannot exceed the ceiling. Signatures, defaults, owner and grants are unchanged. Pinned by S23 (with a sabotage/restore RED proof). Local concurrency measurements: 40 concurrent `insert_audit_log` calls → 1 chain, 0 forks (pre-migration function: 7 forks / 7 roots); 40 concurrent `check_rate_limit(max 5)` calls → exactly 5 allowed in 3/3 rounds (pre-migration function: 6 allowed). **Hosted-applied 2026-12-19**; included in the item-58 baseline re-snapshot.
   > Local harness note: the standalone local `/tmp` SQL driver/parser currently pins canonical item 45. If replay is attempted after adding canonical item 46+ to docs, update that local driver manifest first (do not assume auto-discovery).

**EXCLUDED (do NOT run — superseded / rollback / obsolete):**
- `supabase/migration_option_e_paper_ballots.sql` — superseded monolith (use part1 + part2); also carries the old leaky digital payload.
- `supabase/migration_option_e_paper_ballots_rollback.sql` — destructive revert, not part of forward rebuild.
- `supabase/migration_repoint_paper_actor_fks_rollback.sql` — rollback for item 39 (back to `members(id)`); emergency-only, NULL-guarded, never part of the forward rebuild.
- `supabase/migration_add_ballot_id_column.sql` — obsolete old-DB repair; `schema.sql` already creates `ballots.ballot_id`.

> **CRITICAL (v0.3.0 / v0.9.0):** item 19 must be the LAST migration to (re)define
> `submit_anonymous_vote` and `generate_blank_paper_ballot_batch`, and **item 28
> (`migration_wave3_paper_token_reserve.sql`) must be the LAST to (re)define
> `issue_paper_ballot` and `spoil_paper_ballot`** (it supersedes items 19/20 for those two).
> Do NOT re-run `migration_enforce_token_expiry.sql` (item 15), the Option E monolith,
> or items 19/20's `issue_paper_ballot`/`spoil_paper_ballot` after item 28 — item 15 or the
> monolith would reintroduce the leaky digital payload, and re-running 19/20 last would
> reintroduce the paper-ballot double-vote gap Wave 3 closed.
> **CRITICAL (Wave 5):** item 32 must be the LAST migration to (re)define
> `submit_anonymous_vote`, `issue_paper_ballot`, and `issue_preprinted_paper_ballot`.
> Do NOT re-run earlier writers for those RPCs after item 32, or the eligibility gates
> are silently removed.
> **CRITICAL (v0.13.0 / Wave 6):** item 34 is the LAST writer for the **entire paper
> plane** and must run after items 30–33. It supersedes the paper portions of items 11
> (`migration_option_e_paper_ballots_part2.sql` paper writers / blank batch), 19
> (`migration_opaque_ballot_ids.sql` `issue_paper_ballot` / `generate_blank_paper_ballot_batch`),
> 20 (`migration_fix_spoil_frees_token.sql`), 28 (`migration_wave3_paper_token_reserve.sql`),
> and 32 (`migration_wave5_eligibility_enforcement.sql` `issue_paper_ballot` /
> `issue_preprinted_paper_ballot`). Do NOT re-run any of those paper writers after item 34
> — doing so reintroduces the matched-pair `ballot_id`↔identity co-location Wave 6 severed
> (re-opening the council real-PII NO-GO). The digital `submit_anonymous_vote` writer chain
> (items 19/32) is unaffected by Wave 6.
> **CRITICAL (v0.13.0 / Wave 7):** item 35 is the LAST writer for the **digital vote plane**.
> It introduces operator-gated two-phase endpoints while keeping `LEGACY` as default at
> migration-apply time. Switching modes is operational (`digital_write_mode`) and reversible
> (`TWO_PHASE` ↔ `LEGACY`) without reapplying migrations.
> **Wipe cleanup:** `seed.sql` truncates all election-scoped tables in one CASCADE —
> including `vote_audit_log`, `paper_ballot_batches`, `admin_sessions`,
> `phase_change_tokens`, and `rate_limit_hits`. `admin_sessions` shares the CASCADE with
> `vote_audit_log` because `vote_audit_log.admin_id -> admin_sessions` is `ON DELETE
> RESTRICT` (`migration_fix_admin_id_fk.sql`); truncating them together is the only
> FK-valid path. (Wave 7 closed the earlier gap where these five tables were cleared only
> by prose instruction.)

### Election Lifecycle & Reuse (Wipe / Multi-Election / Re-Import)

**Single-election design.** The schema holds exactly one election at a time: `election_settings`
is a single row (`id = 1`) and no table carries an `election_id`. All ballots, tokens, members,
and nominations belong to "the" election. There is no in-app "new election" that preserves prior
history.

**The in-app Reset action is not a data wipe.** The in-app **Reset Election** (Settings
tab, three-fold confirmation) *only* sets `current_phase = 'SETUP'`
(`app/api/admin/phase/route.ts`, `execute_reset`) — it deletes **no** ballots, tokens, members, or
nominations.

**Real data wipe paths:**
- **In-app Danger Zone wipe** (email-confirmed in item 43, scope-complete in item 45): app-driven destructive wipe via
  `wipe_election_data(p_admin_id, p_token_hash)` after request-email + link confirmation + typed phrases.
- **SQL Editor reseed**: replay canonical run order and run `seed.sql` as the destructive fixture path.

`seed.sql` performs the full wipe in one statement (`TRUNCATE candidates, tokens, anonymous_nominations, ballots,
paper_ballots, paper_ballot_batches, vote_audit_log, phase_change_tokens, admin_sessions,
rate_limit_hits CASCADE; DELETE FROM members;`).

**In-app "Danger Zone — Database Wipe" (v0.15.2+, email-confirmed in item 43, completeness-expanded in item 45).** A data-only wipe pane in the Election
Settings tab for new-election setup, with safeguards: **SETUP-only** (server-enforced by the
`private.wipe_election_data` RPC — catastrophic mid-election is impossible; use Reset Election
first if the phase has advanced), **email-possession confirmation + typed confirmations** (`request`
email → click link to mark confirmation (no wipe) → type `WIPE` → type `DELETE ALL DATA` → execute),
a prominent red warning, **atomic** (one RPC = one transaction — a
mid-way failure rolls back everything), and **governance-logged** (`WIPE_STARTED`/`WIPE_COMPLETED`
appended to the wipe-surviving governance ledger inside the transaction — `vote_audit_log` is
wiped and must not carry the wipe event). Data-only: explicit scoped truncate list (`candidates`,
`tokens`, `anonymous_nominations`, `ballots`, `paper_ballots`, `paper_ballot_batches`,
`vote_audit_log`, `eligibility_adjudications`, `phase_change_tokens`, `wipe_confirmation_tokens`,
`admin_sessions`, `rate_limit_hits`, `anonymous_paper_blanks`, `anonymous_digital_credentials`,
`digital_credential_reservations`, `nomination_adjudications`, `participation_audit`,
`ballot_audit_log`) plus `DELETE FROM members WHERE id IS NOT NULL`; the schema is
untouched. `admin_sessions` is wiped — the calling admin is logged out immediately
after success. **The SQL Editor reseed remains the path for schema changes and full rebuilds.**
Migrations: `supabase/migration_wipe_election_data.sql` + `migration_wipe_election_data_public_wrapper.sql` + `migration_wipe_election_data_safeupdate_fix.sql` + `migration_wipe_email_confirmation.sql` + `migration_wipe_completeness.sql` (items 38, 40, 41, 43, 45) must be applied before the pane functions.

### Wipe / erasure is more than the DB

`seed.sql` clears DB tables only. A complete erasure ALSO requires:
- **Filesystem:** delete/move prior-org files under `archives/` (aggregate exports only — no raw exports exist by design).
- **Object storage:** delete the election/org bucket or prefix if used.
- **Supabase PITR/backups:** cannot be surgically erased by app code; completes at retention expiry or via project destruction. Record purge timestamp + retention window + expected expiry in the governance ledger.
- **Raw retention:** forbidden in-app. Any legally-compelled raw preservation is a manual out-of-band DBA action on written controller instruction, logged as a `RAW_RETENTION_OUT_OF_BAND_DECLARED` ledger event (no voter linkage).

**Raw PII export (v0.15.2+): "Export Members CSV".** The single sanctioned raw-PII export surface. Safeguards: client-side generation from the already-fetched, auth-gated member list (no new raw-data endpoint); minimal fields only (`member_code, full_name, email, phone, is_active, voting_eligible, eligibility_reason` — no UUIDs, no timestamps, **no ballot/vote linkage** so the member↔ballot anonymity invariant is preserved); formula-injection-sanitized (import-script pattern); the export event is audit-logged to the governance ledger as `MEMBER_DATA_EXPORTED` (admin id, server-computed row count, IP) via `POST /api/admin/members-export-audit`. The downloaded file persists outside the app — the ledger event is the accountability record; the admin is responsible for the file's handling.

**What `seed.sql` is for, and how to run it.** `seed.sql` is the disposable **test/demo
fixture**, not a provisioning tool: one run resets the database to a single known state —
4 candidates, 300 synthetic members, phase = `VOTING`. It is destructive and non-idempotent
(every run wipes first).

> **✅ Fresh-rebuild path restored (2026-10-08).** `supabase/schema.sql` is now the
> consolidated baseline (snapshot at item 58, re-taken 2026-12-19). The procedure below is executable again.

Procedure:

1. Run `supabase/schema.sql` against an **empty** database with psql as the project's
   `postgres` role: `psql -X -v ON_ERROR_STOP=1 --single-transaction -f supabase/schema.sql`.
   Not the SQL Editor — the file contains pg_dump's `\restrict`/`\unrestrict` psql
   meta-commands, and single-transaction guarantees a failed run leaves nothing behind. It is self-contained: it creates the `extensions` schema,
   the required extensions (`uuid-ossp`, `pg_trgm`, `pgcrypto`), and the `f4_public_reader`
   role, then builds all application schemas verbatim. Do NOT also replay the historical
   migration list — the baseline already includes items 1–58.
2. Apply any migrations numbered **above item 58** (see the canonical run order above;
   none yet).
3. Optionally run `supabase/seed.sql` **last**. It wipes all election-scoped tables, then
   loads the fixture and sets phase = `VOTING`.
4. Verify with `npm run test:db-security` (or `scripts/test-db-security.sh hosted`) — the
   standing 23-check suite is the baseline's acceptance test. On 2026-10-08 it passed
   against a baseline-built local database together with a full paper-vote happy-path
   probe (cast → PB- receipt verify → ballot-ID verify → short-code generation); the
   item-58 re-snapshot passed the same suite (plus `prove-red` and the 72-cell phase
   matrix) against a fresh empty-database build on 2026-12-19.

For a **go-live** run you deviate from step 3: keep the wipe but **skip `seed.sql`'s inserts**
and set phase = `SETUP`, then import real members (see "Option B" below). As written, `seed.sql`
leaves you in test/demo state (VOTING + 300 fake members), never go-live state.

**Going live (first real election) — the "Option B" wipe.** Run the destructive reseed once before
any real votes. It is required both to purge all test data *and* because the v0.3.0 opaque-ballot-ID
anonymity fix cannot be applied retroactively — pre-existing plaintext ballot IDs must be wiped. This
is a one-time go-live prerequisite, not an ongoing operation.

**Reusing one deployment across elections or organizations (disposable model).** Because there
is no `election_id` and no tenant concept, one deployment holds exactly one election's data at a
time — so the *same* application can serve different elections over time **and** different
organizations, provided they are **strictly serial (never concurrent) and no history is retained**.
The reuse cycle is:

1. **Archive the result first — before wiping, which is irreversible.** Run
   `node scripts/export-results.js` (env sourced first: `NEXT_PUBLIC_SUPABASE_URL`,
   `SUPABASE_SERVICE_ROLE_KEY`) to write the anonymous aggregate tally (per-candidate counts +
   total) to `archives/` as JSON + CSV. It requires a published phase (`VOTING_CLOSED` or
   `COMPLETED`) and exports **no personal data** — only `candidates` and `ballots.candidate_id`
   — so the archive is safe to keep indefinitely. **Do not export the raw `members`, `tokens`,
   or `vote_audit_log` tables** as a routine archive step: retaining that personal / participation
   data re-creates the PII store the wipe exists to eliminate and carries data-protection
   obligations (lawful basis, retention limit, per-org segregation, right-to-erasure). If a
   specific election legally requires raw retention, that is a **governed** operation deferred to
   the Wave 5 privacy design — see the roadmap — not this archive step.
2. **Wipe + reload for the next election/org:** replay the CANONICAL run order; for a real
   election use the Option B wipe (above), then import that election's real members and dispatch
   tokens.
3. **Per-election vs. global config.** Election *data* is fully per-election, but deployment
   identity is **not**: `ADMIN_SECRET`, `APP_BASE_URL`, and the email sender (`FROM_EMAIL` /
   Resend) are shared across every election on that deployment. If a different organization needs
   different email branding or base URL, change those env vars and redeploy between elections.
   (The former per-election `app.ballot_hmac_key` rotation advice is obsolete — the HMAC layer
   was removed 2026-10-08, item 48; there is no key to rotate.)

Anonymity note: in this disposable model the secret-ballot guarantee stays clean **because
everything is wiped together** — there is no cross-election linkage left behind. Selective
archiving of raw linkage tables (`tokens.member_id` records who voted) would undermine that,
which is the second reason step 1 exports the aggregate only.

**"Keep members, reset votes only" is unsafe.** Technically you could truncate just the
vote-domain tables (`ballots, paper_ballots, tokens, anonymous_nominations, vote_audit_log,
paper_ballot_batches`) and leave `members`, but re-importing onto a populated `members` table is
unsafe (see below); prefer the clean reseed.

**Member management is phase-gated (Wave 0.2).** All roster edits — single-add, activate/deactivate,
and CSV import — are only permitted while `current_phase` is `SETUP`, `NOMINATION`, or
`NOMINATION_CLOSED`. From `VOTING` onward the roster is **locked**: the dashboard disables the controls
(`rosterLocked` state) and the DB `assert_electorate_editable()` guard rejects any write. `seed.sql` and
migrations insert members directly and are intentionally exempt (no table trigger — the gate lives in the
RPCs and API routes).

**Single-member add.** `POST /api/admin/members-manage` (CSRF-protected) calls the `create_member` RPC.
`member_code` is the authoritative identity key; when omitted an `M-<hex>` code is generated. Duplicate
`member_code`/`email`/`phone` returns **409** (`MEMBER_UNIQUE_CONFLICT`, SQLSTATE 23505). Activate/deactivate
(`PATCH`) routes through `set_member_active` so the same phase gate applies. **Dropped members are never
deleted** (`tokens.member_id` / `paper_ballots.member_id` are `ON DELETE CASCADE`) — deactivation is the
correct "remove".

**Member re-import hardening (Wave 0.2).** Both import paths now key on `member_code` (not `email`):
- `scripts/import-members.js` and the dashboard `members-import` POST upsert on the **`member_code`**
  conflict key.
- Against a **non-empty** roster, any incoming row **lacking a `member_code` is refused** (prevents the
  old random-`M-<hex>` duplication). The initial empty-roster bulk load still accepts code-less rows and
  generates codes.
- The dashboard import POST is additionally **phase-gated** (rejected once `VOTING` opens).
- CSV import can accept an optional `dob`/`date_of_birth` column for eligibility derivation; DOB is parsed in-memory only and is never stored.
- Still true: members **dropped from a new CSV are not auto-deactivated** — deactivate them explicitly via
  the dashboard (or an `admin_add`-style flow). Re-import updates/inserts; it does not prune.

Rule of thumb: initial bulk load onto an **empty** roster; thereafter prefer **single-add** and explicit
**deactivate** over bulk re-import. A full roster swap for a new cycle still uses the destructive
wipe-and-reseed.

### Environment Variables (`.env.local`)
```
NEXT_PUBLIC_SUPABASE_URL
NEXT_PUBLIC_SUPABASE_ANON_KEY
SUPABASE_SERVICE_ROLE_KEY
APP_BASE_URL
RESEND_API_KEY
FROM_EMAIL
ADMIN_SECRET
ADMIN_EMAIL          # Optional: recipient for phase confirmation emails
```

---

## Testing

### Automated UAT Suite
```bash
npx playwright test tests/uat.spec.ts --reporter=line --workers=1
```
36 tests covering: auth, tab navigation, phase change (3-fold), reset election (3-fold), token dispatch, public pages, API security.

### Manual UAT
See `docs/UAT_MANUAL_TESTING.md` for comprehensive voter/admin manual testing scenarios.

### Build Verification
```bash
npm run build  # Includes TypeScript type-check
npm run lint
```

### Security Commands
```bash
npm run audit        # npm audit --audit-level=high
npm run sbom         # Generate CycloneDX SBOM (sbom.json)
npm run security:check  # Run both audit + sbom
```

---

## Security Features (v0.2.0+)

### Digital write mode (Wave 7 two-phase toggle)

Migration item 35 adds two `election_settings` controls:

- `digital_write_mode` — enum-checked `LEGACY` (default) or `TWO_PHASE`
- `digital_credential_ttl_minutes` — reservation credential TTL (`1..1440`, default `15`)

**Operator toggle (no automatic cutover on migration apply):**

```sql
UPDATE election_settings
SET digital_write_mode = 'TWO_PHASE'
WHERE id = 1;
```

Rollback path is symmetric (`SET digital_write_mode='LEGACY'`).

### Two-phase digital endpoint contract (Wave 7)

When `digital_write_mode='TWO_PHASE'`:

- `POST /api/vote/redeem` — `{ token }` → `{ credential, ttlSeconds }`
- `POST /api/vote/cast` — `{ credential, candidateId }` → `{ receiptCode, ballotId }`
- `POST /api/vote/release` — `{ token }` (explicitly releases an unused reservation)

Mode gates:

- In `LEGACY` mode, `/api/vote/redeem|cast|release` fail closed with HTTP `409` (`LEGACY_MODE`)
- In `TWO_PHASE` mode, legacy `POST /api/vote` returns HTTP `409` (`TWO_PHASE_REQUIRED`)

Semantics are **reserve-don't-consume**: redeem reserves entitlement, cast finalizes consumption, and an uncast reservation can be released (or expire/sweep) to free the token for retry.

### Authentication & Session Management
- **HttpOnly cookie-based admin auth** (`lib/audit-log.ts`, `app/api/admin/auth.ts`)
  - `POST /api/admin/login` — validates secret, creates session in `admin_sessions`, sets HttpOnly cookie
  - `POST /api/admin/logout` — destroys session, clears cookie
  - `GET /api/admin/me` — validates session cookie
  - 30-minute session TTL, stored in `admin_sessions` table with SHA-256 token hash
  - **No localStorage secret storage** (eliminates XSS theft vector)

- **CSRF Protection** (double-submit cookie pattern)
  - Non-HttpOnly `admin_csrf` cookie + `x-csrf-token` header
  - `requireAdminWithCsrf()` on all state-changing admin APIs
  - Dashboard `apiFetch()` wrapper auto-includes CSRF token

### Rate Limiting (Distributed)
- **Supabase RPC `check_rate_limit()`** (`proxy.ts`, `migration_rate_limit.sql`)
  - Sliding window with atomic increments
  - Admin APIs: 120 req/min per IP (prod), 1000/min (dev)
  - Vote API: 5 req/min per IP
  - Member search: 30 req/min per IP
  - Replaces in-memory Map (bypassed in serverless)
  - Three-way interpretation at call sites: explicit allow, explicit deny, limiter unavailable/fault
  - Confirmed denial remains HTTP 429
  - Fault policy by surface:
    - `POST /api/admin/login`: fail-closed, returns 503 on limiter unavailability/malformed decision
    - `proxy.ts` `/api/admin/*`, legacy `POST /api/vote`, `GET /api/admin/members`: fail-open on limiter fault (route's normal guards continue)
    - `POST /api/nominate` and `POST /api/nominate/search` (both IP + token checks): fail-closed, returns 503 on limiter fault
  - Operator drill/runbook: `docs/ELECTION_DAY_RATE_LIMITER_RUNBOOK.md`

### Token Security
- **Voting tokens**: configurable expiry, default 7 days (`tokens.expires_at`; see Configurable voting token TTL below)
- **Nomination tokens**: 24-hour expiry
- **Phase change tokens**: 1-hour expiry, bound to admin session (`admin_session_id` FK)
- **Reset election tokens**: 1-hour expiry, bound to admin session
- **Three-fold confirmation** for phase changes and reset:
  1. Request → email sent
  2. Click email link → token verified
  3. Type CONFIRM/RESET → final dialog → execute

### Voter Authentication & Proxy-Voting (Threat Model & Limitations)

The system provides two voting channels with deliberately different identity-assurance levels:

- **Digital channel (magic link):** A one-time link is emailed to each member's registered address (`tokens.token_hash`, validated at `POST /api/auth/verify-token` and `POST /api/vote`). Authentication is **possession-based** — anyone holding the link can cast that member's vote. There is no device binding, IP check, or re-authentication. If a member forwards their link, the recipient can vote as them.
- **Paper channel (in-person):** On voting day the admin scans a preprinted ballot's QR and assigns it to a member (`POST /api/admin/paper-assign` → `private.issue_preprinted_paper_ballot`), binding identity in person and locking that member's digital token. This is the **high-assurance** channel.

**What is and isn't preventable:**
- *Involuntary impersonation* (stolen/intercepted link) is mitigated by single-use tokens, expiry, and delivery only to the registered address.
- *Voluntary delegation* (a member willingly handing over their means to vote) **cannot be prevented on any remote channel** — the member can always forward a link, relay a one-time code, or share a device. The only true defense is in-person identity verification, i.e. the paper channel.

**Accepted limitation:** The digital channel is possession-based by design (low friction). For votes requiring a defensible guarantee that each ballot was cast by the correct person, use the **paper channel**. Routing votes through an out-of-band email that names voter + candidate is explicitly **rejected**: it would destroy ballot anonymity (a plaintext, correlated who-voted-for-whom record in an uncontrolled mailbox) while only weakly and spoofably deterring proxy voting.

**Deferred hardening option (NOT implemented):** If the digital channel must become proxy-resistant while remaining remote, add an **at-cast-time one-time code delivered over a second channel** (SMS to the registered phone — an email link plus an email OTP share one inbox and add no real security). The code would be validated in the identity/auth layer *before* the anonymous ballot insert, preserving anonymity. This requires collecting member phone numbers and an SMS provider, and still cannot defeat voluntary delegation. Adopt only if proxy voting proves a demonstrated risk.

### Audit Logging (Tamper-Evident)
- **Hash chaining** (`migration_audit_log_hash_chain.sql`, `lib/audit-log.ts`)
  - `record_hash` = SHA-256(action|admin_id|member_id|details|previous_hash|created_at)
  - `previous_hash` links to prior record
  - `insert_audit_log()` RPC with fallback to direct insert
  - `admin_id` populated from session (no more `null`)

### Input Validation & Sanitization
- **Length limits** (`lib/input-validation.ts`): candidate name 255, statement 5000, etc.
- **CSV formula injection sanitization**: prefixes `=`, `+`, `-`, `@`, `\t`, `\r` with `'`
- **Email/phone validation**: format + length checks

### Error Handling
- **Generic errors in production** (`lib/api-errors.ts`)
  - `apiError()` returns "Internal server error" in prod, detailed in dev
  - Server-side logging only

### Config Validation
- **Module-load validation** (`lib/config-validation.ts`)
  - Required env vars checked
  - APP_BASE_URL format validated (HTTPS in prod)
  - FROM_EMAIL format validated
  - Production: ADMIN_SECRET ≥32 chars, no weak secrets, APP_BASE_URL not localhost

### Security Headers
- **CSP, HSTS, X-Frame-Options, X-Content-Type-Options, Referrer-Policy, Permissions-Policy** (`next.config.ts`)

### Rate Limiting (Distributed)
- Admin APIs: 120 req/min per IP (prod)
- Vote API: 5 req/min per IP
- Member search: 30 req/min per IP
- Via `check_rate_limit()` RPC

### Token Expiry
- Voting: default 7 days (configurable — see below)
- Nomination: 24 hours
- Phase change/reset: 1 hour

### Admin session timing (operator-facing)
- Desktop admin: sliding 10-minute idle timeout + 4-hour absolute cap
- Mobile Wizard: 12-minute absolute timeout (no idle extension)

#### Configurable voting token TTL
- Stored in `election_settings.voting_token_ttl_hours`
- Admin-editable via `PATCH /api/admin/settings`
- Bounded to `1..2160` hours by API validation and DB CHECK constraint
- Default: `168` hours (7 days)

### Config Validation
- Fails fast in production on missing/invalid env vars
- ADMIN_SECRET ≥32 chars, no weak secrets
- APP_BASE_URL HTTPS in prod

---

## Deployment

### Vercel (Recommended)
1. Connect GitHub repo
2. Add environment variables
3. Deploy

### Docker
```dockerfile
FROM node:24-alpine
WORKDIR /app
COPY package*.json ./
RUN npm ci
COPY . .
RUN npm run build
CMD ["npm", "start"]
```

### Production Checklist
- [ ] All 15 migrations applied in Supabase
- [ ] `ADMIN_SECRET` set and secure (≥32 chars)
- [ ] `RESEND_API_KEY` and `FROM_EMAIL` configured
- [ ] `APP_BASE_URL` set to production URL (HTTPS)
- [ ] `ADMIN_EMAIL` set for phase confirmation emails
- [ ] Rate limiting tested
- [ ] HTTPS enforced
- [ ] Security headers verified
- [ ] `npm run security:check` passes

---

## Key Files Reference

| File | Purpose |
|------|---------|
| `lib/supabase-server.ts` | Service-role client singleton |
| `proxy.ts` | Distributed rate limiter for admin/vote APIs |
| `app/api/admin/auth.ts` | `requireAdmin()`, `requireAdminWithCsrf()`, `getAdminSession()` |
| `lib/api-errors.ts` | Standardized error responses |
| `lib/input-validation.ts` | Length limits, email/phone validation |
| `lib/audit-log.ts` | `insertAuditLog()` with hash chaining |
| `lib/config-validation.ts` | Module-load config validation |
| `app/admin/dashboard/page.tsx` | Admin UI (8 tabs) |
| `app/api/admin/phase/route.ts` | Phase control + dates API |
| `supabase/schema.sql` | Base schema |
| `supabase/migration_phase_control.sql` | Phase tokens + DB triggers |
| `supabase/migration_audit_log_hash_chain.sql` | Audit log hash chaining |
| `supabase/migration_rate_limit.sql` | Rate limiting RPC |
| `supabase/migration_admin_sessions.sql` | Admin sessions table |
| `supabase/migration_token_expiry.sql` | Token expiry column |
| `supabase/migration_phase_token_admin.sql` | Phase token admin binding |
