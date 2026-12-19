-- migration_freeze_candidates_during_voting.sql
--
-- Canonical run order item 54. Follow-up to pentest finding F3 (Option A,
-- owner decision 2026-12-19): the candidate list is READ-ONLY once the phase
-- is VOTING, VOTING_CLOSED or COMPLETED -- no insert, update (name,
-- statement, is_active, ...) or delete. Same freeze point as the existing
-- paper_ballot_layout trigger, so printed ballots and the digital list
-- cannot drift apart, and a withdrawn candidate stays on the ballot with
-- their votes counted (the usual election rule).
--
-- Enforced by a row-level BEFORE INSERT/UPDATE/DELETE trigger. It reads the
-- phase with FOR SHARE, so a candidate edit and a concurrent phase change
-- serialize (no edit can commit against a stale pre-VOTING phase).
-- TRUNCATE does not fire row triggers: the SETUP-only wipe RPC and seed.sql
-- are unaffected (seed.sql now opens VOTING after loading candidates).
--
-- Idempotent (CREATE OR REPLACE + DROP TRIGGER IF EXISTS). Single transaction
-- with fail-closed post-conditions.

BEGIN;

CREATE OR REPLACE FUNCTION private.enforce_candidates_frozen_during_voting()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_phase text;
BEGIN
  SELECT s.current_phase::text INTO v_phase
    FROM public.election_settings AS s
   WHERE s.id = 1
     FOR SHARE;

  IF v_phase IN ('VOTING', 'VOTING_CLOSED', 'COMPLETED') THEN
    RAISE EXCEPTION 'candidate list is frozen once voting opens (phase %)', v_phase
      USING ERRCODE = 'check_violation';
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;

ALTER FUNCTION private.enforce_candidates_frozen_during_voting() OWNER TO postgres;
REVOKE ALL ON FUNCTION private.enforce_candidates_frozen_during_voting() FROM PUBLIC;
REVOKE ALL ON FUNCTION private.enforce_candidates_frozen_during_voting() FROM anon, authenticated;

DROP TRIGGER IF EXISTS trg_candidates_frozen_during_voting ON public.candidates;
CREATE TRIGGER trg_candidates_frozen_during_voting
  BEFORE INSERT OR UPDATE OR DELETE ON public.candidates
  FOR EACH ROW EXECUTE FUNCTION private.enforce_candidates_frozen_during_voting();

-- Post-conditions (fail closed: any failure aborts the whole transaction).
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger t
     WHERE t.tgrelid = 'public.candidates'::regclass
       AND t.tgname = 'trg_candidates_frozen_during_voting'
       AND t.tgenabled = 'O'
       AND t.tgfoid = 'private.enforce_candidates_frozen_during_voting()'::regprocedure
  ) THEN
    RAISE EXCEPTION 'item 54 post-condition: freeze trigger missing or disabled';
  END IF;
  IF has_function_privilege('anon', 'private.enforce_candidates_frozen_during_voting()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.enforce_candidates_frozen_during_voting()', 'EXECUTE') THEN
    RAISE EXCEPTION 'item 54 post-condition: anon/authenticated can execute the trigger function';
  END IF;
END $$;

COMMIT;
