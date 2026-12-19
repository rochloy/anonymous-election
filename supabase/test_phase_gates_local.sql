-- test_phase_gates_local.sql — item-55 behavioral matrix (LOCAL FIXTURE ONLY).
--
-- Exercises every phase-gated write (ballots, paper blanks, paper ballots,
-- election dates) in all six phases and compares each result with the
-- approved rule set (docs/plans/2026-12-19-phase-integrity-and-admin-data-quality.md).
-- Runs in one transaction and ROLLS BACK. Expected final line:
--   cells=72 mismatches=0 allowed=31 refused=41
-- "HARNESS-BROKEN" means the matrix itself did not record all 72 cells.
-- Run: docker exec -i ae-hmac-test psql -X -U postgres -d ae_e_test -v ON_ERROR_STOP=1 -tA -f - < supabase/test_phase_gates_local.sql
DO $$ BEGIN
IF current_database() !~ '^ae_.*_test$' OR EXISTS (SELECT 1 FROM pg_namespace WHERE nspname='auth') THEN
  RAISE EXCEPTION 'REFUSING: % is not the disposable local fixture.', current_database();
END IF;
END $$;
BEGIN;
INSERT INTO election_settings (id, current_phase, voting_end) VALUES (1,'SETUP', now()+interval '1 day')
  ON CONFLICT (id) DO UPDATE SET current_phase='SETUP';
UPDATE election_settings SET voting_end = now()+interval '1 day' WHERE id=1;
INSERT INTO candidates (id, full_name) VALUES ('00000000-0000-0000-0000-0000000000c1','C1');
INSERT INTO members (id, member_code, full_name) VALUES ('00000000-0000-0000-0000-0000000000a1','M1','M1'),('00000000-0000-0000-0000-0000000000a2','M2','M2');
CREATE TEMP TABLE res(op text, phase text, ok boolean);
CREATE FUNCTION pg_temp.try(p_op text, p_sql text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE ph text; v_ok boolean; BEGIN
  SELECT current_phase INTO ph FROM election_settings WHERE id=1;
  BEGIN EXECUTE p_sql; v_ok := true;
        RAISE EXCEPTION 'rollback-probe';
  EXCEPTION WHEN check_violation THEN v_ok := false;
            WHEN raise_exception THEN IF SQLERRM <> 'rollback-probe' THEN RAISE; END IF;
  END;
  INSERT INTO res VALUES (p_op, ph, v_ok);
END $f$;
DO $d$ DECLARE ph text; BEGIN
 FOREACH ph IN ARRAY ARRAY['SETUP','NOMINATION','NOMINATION_CLOSED','VOTING','VOTING_CLOSED','COMPLETED'] LOOP
  -- fixtures created under a permissive phase, bypassing triggers via session_replication_role
  SET LOCAL session_replication_role = replica;
  DELETE FROM ballots; DELETE FROM anonymous_paper_blanks; DELETE FROM paper_ballots;
  INSERT INTO ballots (id, candidate_id, receipt_code, channel, ballot_id) VALUES ('00000000-0000-0000-0000-0000000000b1','00000000-0000-0000-0000-0000000000c1','PB-x','PAPER','PAPER:x');
  INSERT INTO anonymous_paper_blanks (ballot_id) VALUES ('PAPER:blank');
  INSERT INTO paper_ballots (id, short_code, status) VALUES ('00000000-0000-0000-0000-0000000000d1','SC1','AVAILABLE');
  INSERT INTO paper_ballots (id, short_code, status, member_id) VALUES ('00000000-0000-0000-0000-0000000000d2','SC2','ISSUED_TO_VOTER','00000000-0000-0000-0000-0000000000a1');
  UPDATE election_settings SET current_phase = ph::election_phase WHERE id=1;
  SET LOCAL session_replication_role = origin;
  PERFORM pg_temp.try('ballot INSERT digital', $$INSERT INTO ballots (candidate_id, receipt_code, channel, ballot_id) VALUES ('00000000-0000-0000-0000-0000000000c1','VC-1','DIGITAL','DIGITAL:1')$$);
  PERFORM pg_temp.try('ballot INSERT paper',   $$INSERT INTO ballots (candidate_id, receipt_code, channel, ballot_id) VALUES ('00000000-0000-0000-0000-0000000000c1','PB-1','PAPER','PAPER:1')$$);
  PERFORM pg_temp.try('ballot UPDATE (correct)', $$UPDATE ballots SET receipt_code='PB-y' WHERE id='00000000-0000-0000-0000-0000000000b1'$$);
  PERFORM pg_temp.try('blank INSERT (print)', $$INSERT INTO anonymous_paper_blanks (ballot_id) VALUES ('PAPER:new')$$);
  PERFORM pg_temp.try('blank UPDATE (cast/void)', $$UPDATE anonymous_paper_blanks SET status='VOIDED' WHERE ballot_id='PAPER:blank'$$);
  PERFORM pg_temp.try('paper_ballot INSERT (issue)', $$INSERT INTO paper_ballots (short_code, status) VALUES ('SC9','AVAILABLE')$$);
  PERFORM pg_temp.try('paper_ballot check-in', $$UPDATE paper_ballots SET status='ISSUED_TO_VOTER', member_id='00000000-0000-0000-0000-0000000000a2' WHERE id='00000000-0000-0000-0000-0000000000d1'$$);
  PERFORM pg_temp.try('paper_ballot spoil', $$UPDATE paper_ballots SET status='SPOILED' WHERE id='00000000-0000-0000-0000-0000000000d2'$$);
  PERFORM pg_temp.try('dates: voting_end extend', $$UPDATE election_settings SET voting_end = voting_end + interval '1 hour' WHERE id=1$$);
  PERFORM pg_temp.try('dates: voting_end shorten', $$UPDATE election_settings SET voting_end = voting_end - interval '1 hour' WHERE id=1$$);
  PERFORM pg_temp.try('dates: voting_start', $$UPDATE election_settings SET voting_start = now() WHERE id=1$$);
  PERFORM pg_temp.try('phase change only', $$UPDATE election_settings SET current_phase='SETUP' WHERE id=1$$);
 END LOOP; END $d$;
CREATE TEMP TABLE exp(op text, phases text[]);
INSERT INTO exp VALUES
 ('ballot INSERT digital','{VOTING}'),('ballot INSERT paper','{VOTING,VOTING_CLOSED}'),('ballot UPDATE (correct)','{VOTING,VOTING_CLOSED}'),
 ('blank INSERT (print)','{SETUP,NOMINATION,NOMINATION_CLOSED,VOTING}'),('blank UPDATE (cast/void)','{VOTING,VOTING_CLOSED}'),
 ('paper_ballot INSERT (issue)','{VOTING}'),('paper_ballot check-in','{VOTING}'),('paper_ballot spoil','{VOTING,VOTING_CLOSED}'),
 ('dates: voting_end extend','{SETUP,NOMINATION,NOMINATION_CLOSED,VOTING}'),('dates: voting_end shorten','{SETUP,NOMINATION,NOMINATION_CLOSED}'),
 ('dates: voting_start','{SETUP,NOMINATION,NOMINATION_CLOSED}'),
 ('phase change only','{SETUP,NOMINATION,NOMINATION_CLOSED,VOTING,VOTING_CLOSED,COMPLETED}');
SELECT CASE WHEN count(*) <> 72 OR count(*) FILTER (WHERE r.ok IS NULL) > 0 THEN 'HARNESS-BROKEN ' ELSE '' END || 'cells='||count(*)||' mismatches='||count(*) FILTER (WHERE r.ok <> (r.phase = ANY(e.phases)))||' allowed='||count(*) FILTER (WHERE r.ok)||' refused='||count(*) FILTER (WHERE NOT r.ok) FROM res r JOIN exp e USING (op);
SELECT 'MISMATCH '||r.op||' @'||r.phase||' got '||r.ok FROM res r JOIN exp e USING (op) WHERE r.ok <> (r.phase = ANY(e.phases));
ROLLBACK;
