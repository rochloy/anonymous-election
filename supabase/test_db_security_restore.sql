-- test_db_security_restore.sql
--
-- Exact undo of test_db_security_sabotage.sql. Idempotent.

DO $$ BEGIN
IF current_database() !~ '^ae_.*_test$' OR EXISTS (SELECT 1 FROM pg_namespace WHERE nspname='auth') THEN
  RAISE EXCEPTION 'REFUSING: % is not the disposable local fixture (need ae_*_test and no auth schema).', current_database();
END IF;
END $$;

REVOKE SELECT ON public.candidates FROM anon;
REVOKE USAGE ON SCHEMA private FROM anon;
DROP FUNCTION IF EXISTS private.sabotage_canary();
DROP FUNCTION IF EXISTS private.hmac_sign(text);
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  REVOKE SELECT ON TABLES FROM anon;
DROP SCHEMA IF EXISTS backup_sabotage CASCADE;
ALTER TABLE public.candidates DROP COLUMN IF EXISTS photo_url;

-- S16: reinstate the candidate is_active guard.
DO $$ DECLARE f regprocedure; BEGIN
FOREACH f IN ARRAY ARRAY['private.cast_anonymous_digital_vote(text,uuid)'::regprocedure,
                         'private.submit_anonymous_vote(character varying,uuid)'::regprocedure] LOOP
  IF pg_get_functiondef(f) LIKE '%/*S16-SABOTAGE*/%' THEN
    EXECUTE replace(pg_get_functiondef(f), 'AND /*S16-SABOTAGE*/ TRUE) THEN', 'AND is_active = TRUE) THEN');
  END IF;
END LOOP;
END $$;

-- S17: reinstate the active-candidate filter on totalVotes.
GRANT f4_public_reader TO postgres WITH SET OPTION;
GRANT CREATE ON SCHEMA public TO f4_public_reader;
DO $$ DECLARE d text := pg_get_functiondef('public.f4_results(text)'::regprocedure); BEGIN
IF d LIKE '%/*S17-SABOTAGE*/%' THEN
  SET LOCAL ROLE f4_public_reader;
  EXECUTE replace(d, 'WHERE /*S17-SABOTAGE*/ true;', 'WHERE c.is_active = true;');
END IF;
END $$;
RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM f4_public_reader;
REVOKE SET OPTION FOR f4_public_reader FROM postgres;

-- S18: re-enable the candidate-list freeze.
ALTER TABLE public.candidates ENABLE TRIGGER trg_candidates_frozen_during_voting;

-- S19/S20: re-enable the phase gates.
ALTER TABLE public.ballots ENABLE TRIGGER trg_ballots_vote_phase;
ALTER TABLE public.election_settings ENABLE TRIGGER trg_election_dates_phase;

-- S21: restore the audit-log personal-data constraint (same DDL as item 56).
ALTER TABLE public.vote_audit_log DROP CONSTRAINT IF EXISTS vote_audit_log_no_personal_data_chk;
ALTER TABLE public.vote_audit_log
  ADD CONSTRAINT vote_audit_log_no_personal_data_chk CHECK (
    NOT (COALESCE(details, '{}'::jsonb) ?| ARRAY[
      'full_name', 'member_name', 'member_code', 'email', 'phone', 'participation_date'
    ])
  );

-- S22: restore the is_active guards in adjudicate_nomination.
DO $$ BEGIN
EXECUTE replace(pg_get_functiondef('private.adjudicate_nomination(text,uuid,uuid[],uuid,text,text,uuid,text)'::regprocedure),
  'AND /*S22-SABOTAGE*/ TRUE', 'AND is_active = TRUE');
END $$;

-- S23: restore the advisory locks in insert_audit_log and check_rate_limit.
DO $$ BEGIN
EXECUTE replace(pg_get_functiondef('public.insert_audit_log(text,uuid,uuid,jsonb)'::regprocedure),
  '/*S23-SABOTAGE*/ pg_sleep', 'pg_advisory_xact_lock');
EXECUTE replace(pg_get_functiondef('public.check_rate_limit(text,integer,integer)'::regprocedure),
  '/*S23-SABOTAGE*/ pg_sleep', 'pg_advisory_xact_lock');
END $$;
