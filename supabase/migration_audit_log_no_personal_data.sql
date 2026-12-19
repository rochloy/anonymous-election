-- migration_audit_log_no_personal_data.sql
--
-- Canonical run order item 56 (v0.22.0). Pentest finding F7: personal data
-- (names, member codes, dates) was written into vote_audit_log.details and
-- kept until the next wipe. The app now logs IDs only; this constraint makes
-- it structural: details may not carry personal-data keys.
--
-- vote_audit_log is append-only and hash-chained (previous_hash/record_hash),
-- so existing rows are NOT rewritten. The constraint is added VALID, which
-- requires no existing row to violate it: hosted had 0 audit rows when this
-- was written (checked 2026-12-19). If the ADD fails on a database that has
-- such rows, stop and decide explicitly (NOT VALID keeps history intact).
--
-- Single transaction; idempotent; fail-closed post-condition.

BEGIN;

ALTER TABLE public.vote_audit_log
  DROP CONSTRAINT IF EXISTS vote_audit_log_no_personal_data_chk;
ALTER TABLE public.vote_audit_log
  ADD CONSTRAINT vote_audit_log_no_personal_data_chk CHECK (
    NOT (COALESCE(details, '{}'::jsonb) ?| ARRAY[
      'full_name', 'member_name', 'member_code', 'email', 'phone', 'participation_date'
    ])
  );

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint
                  WHERE conrelid = 'public.vote_audit_log'::regclass
                    AND conname = 'vote_audit_log_no_personal_data_chk'
                    AND convalidated) THEN
    RAISE EXCEPTION 'item 56 post-condition: personal-data constraint missing or not validated';
  END IF;
END $$;

COMMIT;
