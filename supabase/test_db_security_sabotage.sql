-- test_db_security_sabotage.sql
--
-- DELIBERATELY breaks twelve security invariants to prove the suite can fail
-- (the test-a-guard-against-known-bad-input rule). Used only by
-- `scripts/test-db-security.sh prove-red` against the DISPOSABLE LOCAL
-- FIXTURE. Refuses to run if the database looks Supabase-provisioned.
--
-- Violations applied (expected suite failures in brackets):
--   GRANT SELECT ON public.candidates TO anon                    [S01]
--   GRANT USAGE ON SCHEMA private TO anon                        [S02]
--   private.sabotage_canary() with default PUBLIC EXECUTE        [S03, S06]
--   private.hmac_sign(text) recreated                            [S03, S08]
--   default-privilege grant of SELECT on tables to anon          [S04]
--   backup_sabotage schema holding co-located member/ballot data [S13]
--   candidates.photo_url column re-added                          [S15]
--   is_active guard stripped from both digital vote writers      [S16]
--   f4_results totalVotes counts ballots for inactive candidates [S17]
--   candidates freeze trigger disabled                          [S18]
--   ballots vote-phase trigger disabled                         [S19]
--   election dates phase trigger disabled                       [S20]
--   audit-log personal-data constraint dropped                  [S21]
--
-- Undo with test_db_security_restore.sql.

-- Positive fixture identity check; the runner executes this file with
-- ON_ERROR_STOP=1 --single-transaction, so a refusal aborts everything.
DO $$ BEGIN
IF current_database() !~ '^ae_.*_test$' OR EXISTS (SELECT 1 FROM pg_namespace WHERE nspname='auth') THEN
  RAISE EXCEPTION 'REFUSING: % is not the disposable local fixture (need ae_*_test and no auth schema).', current_database();
END IF;
END $$;

GRANT SELECT ON public.candidates TO anon;
GRANT USAGE ON SCHEMA private TO anon;

CREATE FUNCTION private.sabotage_canary() RETURNS void
  LANGUAGE plpgsql AS $$ BEGIN NULL; END $$;

CREATE FUNCTION private.hmac_sign(p_payload text) RETURNS text
  LANGUAGE plpgsql AS $$ BEGIN RETURN 'sabotage'; END $$;

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT SELECT ON TABLES TO anon;

CREATE SCHEMA backup_sabotage;
CREATE TABLE backup_sabotage.leak (member_id uuid, ballot_id text, candidate_id uuid);
INSERT INTO backup_sabotage.leak
VALUES (gen_random_uuid(), 'PAPER:sabotage', gen_random_uuid());

ALTER TABLE public.candidates ADD COLUMN photo_url text;

-- S16: strip the candidate is_active guard (marker makes restore exact).
DO $$ BEGIN
EXECUTE replace(pg_get_functiondef('private.cast_anonymous_digital_vote(text,uuid)'::regprocedure),
  'p_candidate_id AND is_active = TRUE) THEN', 'p_candidate_id AND /*S16-SABOTAGE*/ TRUE) THEN');
EXECUTE replace(pg_get_functiondef('private.submit_anonymous_vote(character varying,uuid)'::regprocedure),
  'p_candidate_id AND is_active = TRUE) THEN', 'p_candidate_id AND /*S16-SABOTAGE*/ TRUE) THEN');
END $$;

-- S17: un-reconcile totalVotes (f4_public_reader-owned: item-49 role dance).
GRANT f4_public_reader TO postgres WITH SET OPTION;
GRANT CREATE ON SCHEMA public TO f4_public_reader;
DO $$ DECLARE d text := pg_get_functiondef('public.f4_results(text)'::regprocedure); BEGIN
SET LOCAL ROLE f4_public_reader;
EXECUTE regexp_replace(d, '(JOIN public\.candidates AS c ON c\.id = b\.candidate_id\s+WHERE) c\.is_active = true;',
  '\1 /*S17-SABOTAGE*/ true;');
END $$;
RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM f4_public_reader;
REVOKE SET OPTION FOR f4_public_reader FROM postgres;

-- S18: disable the candidate-list freeze.
ALTER TABLE public.candidates DISABLE TRIGGER trg_candidates_frozen_during_voting;

-- S19/S20: disable the phase gates.
ALTER TABLE public.ballots DISABLE TRIGGER trg_ballots_vote_phase;
ALTER TABLE public.election_settings DISABLE TRIGGER trg_election_dates_phase;

-- S21: drop the audit-log personal-data constraint.
ALTER TABLE public.vote_audit_log DROP CONSTRAINT IF EXISTS vote_audit_log_no_personal_data_chk;

-- S22: strip the is_active guards from adjudicate_nomination (marker for exact restore).
DO $$ BEGIN
EXECUTE replace(pg_get_functiondef('private.adjudicate_nomination(text,uuid,uuid[],uuid,text,text,uuid,text)'::regprocedure),
  'AND is_active = TRUE', 'AND /*S22-SABOTAGE*/ TRUE');
END $$;

-- S23: strip the advisory locks from insert_audit_log and check_rate_limit (marker for exact restore).
DO $$ BEGIN
EXECUTE replace(pg_get_functiondef('public.insert_audit_log(text,uuid,uuid,jsonb)'::regprocedure),
  'pg_advisory_xact_lock', '/*S23-SABOTAGE*/ pg_sleep');
EXECUTE replace(pg_get_functiondef('public.check_rate_limit(text,integer,integer)'::regprocedure),
  'pg_advisory_xact_lock', '/*S23-SABOTAGE*/ pg_sleep');
END $$;
