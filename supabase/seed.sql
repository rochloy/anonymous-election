-- SEED DATA: Run this AFTER migration_paper_ballots.sql
-- (The app.ballot_hmac_key provisioning steps were removed 2026-10-08 along
--  with the HMAC layer itself -- see migration_drop_ballot_hmac.sql.)

-- Wipe ALL election-scoped data. admin_sessions must be truncated in the same
-- CASCADE statement as vote_audit_log: vote_audit_log.admin_id -> admin_sessions
-- is ON DELETE RESTRICT (migration_fix_admin_id_fk.sql), so a combined TRUNCATE
-- is the only FK-valid way to clear both. (FK-safety UAT verified, Wave 7.)
TRUNCATE candidates, tokens, anonymous_nominations, ballots, paper_ballots,
  paper_ballot_batches, vote_audit_log, eligibility_adjudications, phase_change_tokens,
  admin_sessions, rate_limit_hits CASCADE;
DELETE FROM members;

INSERT INTO candidates (id, full_name, statement, is_active)
VALUES
  ('11111111-1111-1111-1111-111111111111', 'Dr. Eleanor Vance', 'Focusing on community sustainability, green spaces, and expanding our local workshops.', TRUE),
  ('22222222-2222-2222-2222-222222222222', 'Marcus Thorne', 'Dedicated to 100% financial transparency and modernizing community digital tools.', TRUE),
  ('33333333-3333-3333-3333-333333333333', 'Sarah Lin', 'Championing inclusivity, youth involvement, and launching quarterly social events.', TRUE),
  ('44444444-4444-4444-4444-444444444444', 'David O''Connor', 'Prioritizing facility upgrades and streamlined facility booking processes.', TRUE);

INSERT INTO members (member_code, full_name, email, phone, is_active)
SELECT
  'M-' || substr(encode(gen_random_bytes(6), 'hex'), 1, 8) AS member_code,
  (ARRAY['Alex', 'Jordan', 'Taylor', 'Morgan', 'Sam', 'Chris', 'Pat', 'Riley', 'Avery', 'Casey'])[floor(random() * 10 + 1)] || ' ' ||
  (ARRAY['Smith', 'Johnson', 'Williams', 'Brown', 'Jones', 'Garcia', 'Miller', 'Davis'])[floor(random() * 8 + 1)] AS full_name,
  'member' || i || '@example.com' AS email,
  '+1555' || LPAD(i::text, 7, '0') AS phone,
  TRUE AS is_active
FROM generate_series(1, 300) AS i;

-- Open voting LAST: from item 54 the candidate list is frozen once the phase
-- is VOTING or later, so candidates must be loaded first.
UPDATE election_settings SET current_phase = 'VOTING', voting_start = NOW() WHERE id = 1;
