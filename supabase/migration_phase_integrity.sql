-- migration_phase_integrity.sql
--
-- Canonical run order item 55 (v0.21.0). Pentest follow-ups F8 (phase gates)
-- and F4 (phase-close race), plus two oracle-review hardenings. Plan:
-- docs/plans/2026-12-19-phase-integrity-and-admin-data-quality.md.
--
-- A. Vote/paper phase gates, enforced on the TABLES (one place, every writer):
--      ballots INSERT            DIGITAL -> VOTING
--                                PAPER   -> VOTING, VOTING_CLOSED
--      ballots UPDATE            (correct_paper_vote) -> VOTING, VOTING_CLOSED
--      anonymous_paper_blanks    INSERT (batch printing) -> SETUP..VOTING
--                                UPDATE (cast/void)      -> VOTING, VOTING_CLOSED
--      paper_ballots             INSERT (issue)          -> VOTING
--                                UPDATE to ISSUED_TO_VOTER (check-in) -> VOTING
--                                other UPDATE (spoil)    -> VOTING, VOTING_CLOSED
--    The phase is read FOR SHARE, so a ballot write and a phase change
--    serialize: a vote can no longer commit after voting closes (F4).
--    DELETE/TRUNCATE are not gated (the SETUP-only wipe uses TRUNCATE).
-- B. Election dates (election_settings): SETUP..NOMINATION_CLOSED all
--    editable; VOTING only voting_end, and only to a LATER time; VOTING_CLOSED
--    and COMPLETED none. Phase changes write no dates, so they are unaffected.
-- D. f4_results marked STABLE (all its queries share one snapshot, so
--    totalVotes and the listed results cannot disagree); pg_temp pinned last
--    in the search_path of the two digital vote writers.
--
-- Single transaction; idempotent; fail-closed post-conditions.

BEGIN;

-- ---------------------------------------------------------------------------
-- A. Vote / paper phase gates
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.enforce_vote_phase()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_phase text;
  v_allowed text[];
  v_what text;
BEGIN
  SELECT s.current_phase::text INTO v_phase
    FROM public.election_settings AS s
   WHERE s.id = 1
     FOR SHARE;

  IF TG_TABLE_NAME = 'ballots' THEN
    IF TG_OP = 'INSERT' AND NEW.channel = 'DIGITAL' THEN
      v_allowed := ARRAY['VOTING']; v_what := 'digital votes';
    ELSE
      v_allowed := ARRAY['VOTING', 'VOTING_CLOSED']; v_what := 'paper votes';
    END IF;
  ELSIF TG_TABLE_NAME = 'anonymous_paper_blanks' THEN
    IF TG_OP = 'INSERT' THEN
      v_allowed := ARRAY['SETUP', 'NOMINATION', 'NOMINATION_CLOSED', 'VOTING']; v_what := 'printing paper ballots';
    ELSE
      v_allowed := ARRAY['VOTING', 'VOTING_CLOSED']; v_what := 'recording or voiding paper ballots';
    END IF;
  ELSIF TG_TABLE_NAME = 'paper_ballots' THEN
    IF TG_OP = 'INSERT'
       OR (NEW.status::text = 'ISSUED_TO_VOTER' AND OLD.status IS DISTINCT FROM NEW.status) THEN
      v_allowed := ARRAY['VOTING']; v_what := 'issuing or checking in paper ballots';
    ELSE
      v_allowed := ARRAY['VOTING', 'VOTING_CLOSED']; v_what := 'spoiling paper ballots';
    END IF;
  ELSE
    RAISE EXCEPTION 'enforce_vote_phase attached to unexpected table %', TG_TABLE_NAME;
  END IF;

  IF v_phase IS NULL OR NOT (v_phase = ANY (v_allowed)) THEN
    RAISE EXCEPTION '% not allowed in phase %', v_what, COALESCE(v_phase, 'UNKNOWN')
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

ALTER FUNCTION private.enforce_vote_phase() OWNER TO postgres;
REVOKE ALL ON FUNCTION private.enforce_vote_phase() FROM PUBLIC;
REVOKE ALL ON FUNCTION private.enforce_vote_phase() FROM anon, authenticated;

DROP TRIGGER IF EXISTS trg_ballots_vote_phase ON public.ballots;
CREATE TRIGGER trg_ballots_vote_phase
  BEFORE INSERT OR UPDATE ON public.ballots
  FOR EACH ROW EXECUTE FUNCTION private.enforce_vote_phase();

DROP TRIGGER IF EXISTS trg_paper_blanks_vote_phase ON public.anonymous_paper_blanks;
CREATE TRIGGER trg_paper_blanks_vote_phase
  BEFORE INSERT OR UPDATE ON public.anonymous_paper_blanks
  FOR EACH ROW EXECUTE FUNCTION private.enforce_vote_phase();

DROP TRIGGER IF EXISTS trg_paper_ballots_vote_phase ON public.paper_ballots;
CREATE TRIGGER trg_paper_ballots_vote_phase
  BEFORE INSERT OR UPDATE ON public.paper_ballots
  FOR EACH ROW EXECUTE FUNCTION private.enforce_vote_phase();

-- ---------------------------------------------------------------------------
-- B. Election date gate
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.enforce_election_dates_phase()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_phase text := OLD.current_phase::text;
BEGIN
  IF v_phase IN ('VOTING_CLOSED', 'COMPLETED') THEN
    RAISE EXCEPTION 'election dates cannot change in phase %', v_phase
      USING ERRCODE = 'check_violation';
  END IF;

  IF v_phase = 'VOTING' THEN
    IF NEW.nomination_start IS DISTINCT FROM OLD.nomination_start
       OR NEW.nomination_end IS DISTINCT FROM OLD.nomination_end
       OR NEW.voting_start IS DISTINCT FROM OLD.voting_start THEN
      RAISE EXCEPTION 'during voting only the voting end date can change'
        USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.voting_end IS DISTINCT FROM OLD.voting_end
       AND (OLD.voting_end IS NULL OR NEW.voting_end IS NULL OR NEW.voting_end <= OLD.voting_end) THEN
      RAISE EXCEPTION 'during voting the voting end date can only be extended'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

ALTER FUNCTION private.enforce_election_dates_phase() OWNER TO postgres;
REVOKE ALL ON FUNCTION private.enforce_election_dates_phase() FROM PUBLIC;
REVOKE ALL ON FUNCTION private.enforce_election_dates_phase() FROM anon, authenticated;

DROP TRIGGER IF EXISTS trg_election_dates_phase ON public.election_settings;
CREATE TRIGGER trg_election_dates_phase
  BEFORE UPDATE OF nomination_start, nomination_end, voting_start, voting_end
  ON public.election_settings
  FOR EACH ROW EXECUTE FUNCTION private.enforce_election_dates_phase();

-- ---------------------------------------------------------------------------
-- D. Hardening
-- ---------------------------------------------------------------------------
ALTER FUNCTION private.cast_anonymous_digital_vote(text, uuid)
  SET search_path TO 'public', 'private', 'extensions', 'pg_temp';
ALTER FUNCTION private.submit_anonymous_vote(character varying, uuid)
  SET search_path TO 'public', 'private', 'extensions', 'pg_temp';

-- f4_results is owned by f4_public_reader: item-49 role dance.
GRANT f4_public_reader TO postgres WITH SET OPTION;
GRANT CREATE ON SCHEMA public TO f4_public_reader;
SET ROLE f4_public_reader;
ALTER FUNCTION public.f4_results(text) STABLE;
RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM f4_public_reader;
REVOKE SET OPTION FOR f4_public_reader FROM postgres;

-- ---------------------------------------------------------------------------
-- Post-conditions
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_missing text;
BEGIN
  SELECT string_agg(x.tbl || '.' || x.tg, ', ') INTO v_missing
    FROM (VALUES ('ballots', 'trg_ballots_vote_phase'),
                 ('anonymous_paper_blanks', 'trg_paper_blanks_vote_phase'),
                 ('paper_ballots', 'trg_paper_ballots_vote_phase'),
                 ('election_settings', 'trg_election_dates_phase')) AS x(tbl, tg)
   WHERE NOT EXISTS (SELECT 1 FROM pg_trigger t
                      WHERE t.tgrelid = ('public.' || x.tbl)::regclass
                        AND t.tgname = x.tg AND t.tgenabled = 'O');
  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'item 55 post-condition: trigger(s) missing or disabled: %', v_missing;
  END IF;
  IF has_function_privilege('anon', 'private.enforce_vote_phase()', 'EXECUTE')
     OR has_function_privilege('anon', 'private.enforce_election_dates_phase()', 'EXECUTE') THEN
    RAISE EXCEPTION 'item 55 post-condition: anon can execute a trigger function';
  END IF;
  IF (SELECT provolatile FROM pg_proc WHERE oid = 'public.f4_results(text)'::regprocedure) <> 's' THEN
    RAISE EXCEPTION 'item 55 post-condition: f4_results is not STABLE';
  END IF;
  IF pg_get_userbyid((SELECT proowner FROM pg_proc WHERE oid = 'public.f4_results(text)'::regprocedure)) <> 'f4_public_reader'
     OR has_schema_privilege('f4_public_reader', 'public', 'CREATE') THEN
    RAISE EXCEPTION 'item 55 post-condition: f4 ownership posture changed';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc
                  WHERE oid = 'private.submit_anonymous_vote(character varying,uuid)'::regprocedure
                    AND 'search_path=public, private, extensions, pg_temp' = ANY (proconfig)) THEN
    RAISE EXCEPTION 'item 55 post-condition: vote writer search_path not pinned';
  END IF;
END $$;

COMMIT;
