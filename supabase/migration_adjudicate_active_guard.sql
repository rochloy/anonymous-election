-- migration_adjudicate_active_guard.sql
--
-- Canonical run order item 57 (v0.23.0). Pentest finding F8 (remainder):
-- private.adjudicate_nomination did not check is_active when resolving a
-- PROMOTE nominee member or a MERGE target candidate. An inactive member
-- could be promoted into a live candidate, and nominations could be merged
-- into an archived (is_active = false) candidate. This replaces the function
-- with the same body plus two guards:
--
--   * PROMOTE with p_nominee_member_id: member must exist AND is_active.
--   * MERGE: p_candidate_id must exist AND is_active.
--
-- Signature, ownership, SECURITY DEFINER, search_path, grants and defaults are
-- unchanged (CREATE OR REPLACE keeps ACLs). Idempotent; single transaction;
-- fail-closed post-condition checks the installed function body.

BEGIN;

CREATE OR REPLACE FUNCTION private.adjudicate_nomination(p_decision text, p_admin_session_id uuid, p_affected_nomination_ids uuid[], p_nominee_member_id uuid DEFAULT NULL::uuid, p_nominee_name text DEFAULT NULL::text, p_candidate_statement text DEFAULT NULL::text, p_candidate_id uuid DEFAULT NULL::uuid, p_note text DEFAULT NULL::text) RETURNS TABLE(success boolean, message text, candidate_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'private', 'extensions'
    AS $$
DECLARE
  v_phase          election_phase;
  v_name           TEXT;
  v_candidate_id   UUID := NULL;
  v_input_count    INT;
  v_distinct_count INT;
  v_null_count     INT;
  v_exists_count   INT;
BEGIN
  IF p_decision NOT IN ('PROMOTE','MERGE','DISCARD') THEN
    RETURN QUERY SELECT FALSE, 'Invalid decision.'::TEXT, NULL::UUID; RETURN;
  END IF;
  IF p_admin_session_id IS NULL THEN
    RETURN QUERY SELECT FALSE, 'Admin session required.'::TEXT, NULL::UUID; RETURN;
  END IF;
  IF p_affected_nomination_ids IS NULL OR array_length(p_affected_nomination_ids, 1) IS NULL THEN
    RETURN QUERY SELECT FALSE, 'affectedNominationIds is required.'::TEXT, NULL::UUID; RETURN;
  END IF;

  SELECT
    COUNT(*),
    COUNT(*) FILTER (WHERE id IS NULL),
    COUNT(DISTINCT id)
  INTO v_input_count, v_null_count, v_distinct_count
  FROM unnest(p_affected_nomination_ids) AS t(id);

  IF v_null_count > 0 THEN
    RETURN QUERY SELECT FALSE, 'affectedNominationIds cannot contain null.'::TEXT, NULL::UUID; RETURN;
  END IF;

  IF v_input_count <> v_distinct_count THEN
    RETURN QUERY SELECT FALSE, 'affectedNominationIds cannot contain duplicates.'::TEXT, NULL::UUID; RETURN;
  END IF;

  SELECT current_phase INTO v_phase FROM election_settings WHERE id = 1;
  IF v_phase <> 'NOMINATION_CLOSED' THEN
    RETURN QUERY SELECT FALSE, 'Adjudication is only allowed during NOMINATION_CLOSED.'::TEXT, NULL::UUID; RETURN;
  END IF;

  -- Lock target nomination rows deterministically (UUID ASC), no SKIP LOCKED.
  WITH input_ids AS (
    SELECT id
    FROM unnest(p_affected_nomination_ids) AS t(id)
  )
  SELECT COUNT(*) INTO v_exists_count
  FROM (
    SELECT an.id
    FROM anonymous_nominations an
    JOIN input_ids i ON i.id = an.id
    ORDER BY an.id ASC
    FOR UPDATE
  ) locked;

  IF v_exists_count <> v_input_count THEN
    RETURN QUERY SELECT FALSE, 'One or more affected nominations do not exist.'::TEXT, NULL::UUID; RETURN;
  END IF;

  -- Separate overlap check against ALL prior decisions (historical rows included).
  IF EXISTS (
    SELECT 1
    FROM nomination_adjudications na
    WHERE na.affected_nomination_ids && p_affected_nomination_ids
  ) THEN
    RETURN QUERY SELECT FALSE, 'One or more nominations were already adjudicated.'::TEXT, NULL::UUID; RETURN;
  END IF;

  IF p_decision = 'PROMOTE' THEN
    IF p_nominee_member_id IS NOT NULL THEN
      SELECT full_name INTO v_name FROM members
      WHERE id = p_nominee_member_id AND is_active = TRUE;
      IF v_name IS NULL THEN
        RETURN QUERY SELECT FALSE, 'Nominee member not found or inactive.'::TEXT, NULL::UUID; RETURN;
      END IF;
    ELSE
      v_name := trim(coalesce(p_nominee_name, ''));
      IF v_name = '' THEN
        RETURN QUERY SELECT FALSE, 'Nominee name is required for promote.'::TEXT, NULL::UUID; RETURN;
      END IF;
    END IF;

    INSERT INTO candidates (full_name, statement, is_active)
    VALUES (v_name, p_candidate_statement, TRUE)
    RETURNING id INTO v_candidate_id;

  ELSIF p_decision = 'MERGE' THEN
    IF p_candidate_id IS NULL THEN
      RETURN QUERY SELECT FALSE, 'candidateId is required for merge.'::TEXT, NULL::UUID; RETURN;
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM candidates
      WHERE id = p_candidate_id AND is_active = TRUE
    ) THEN
      RETURN QUERY SELECT FALSE, 'Candidate not found or inactive.'::TEXT, NULL::UUID; RETURN;
    END IF;
    v_candidate_id := p_candidate_id;
  END IF;

  INSERT INTO nomination_adjudications
    (admin_id, decision, candidate_id, nominee_member_id, affected_nomination_ids, note)
  VALUES
    (p_admin_session_id, p_decision, v_candidate_id, p_nominee_member_id, p_affected_nomination_ids, p_note);

  PERFORM insert_audit_log(
    'ADMIN_ACTION',
    p_admin_session_id,
    NULL,
    jsonb_build_object(
      'op',                    'adjudicate_nomination',
      'decision',              p_decision,
      'nomineeMemberId',       p_nominee_member_id,
      'candidateId',           v_candidate_id,
      'affectedNominationIds', to_jsonb(p_affected_nomination_ids)
    )
  );

  RETURN QUERY SELECT TRUE, 'Adjudicated.'::TEXT, v_candidate_id;
END;
$$;

ALTER FUNCTION private.adjudicate_nomination(p_decision text, p_admin_session_id uuid, p_affected_nomination_ids uuid[], p_nominee_member_id uuid, p_nominee_name text, p_candidate_statement text, p_candidate_id uuid, p_note text) OWNER TO postgres;

REVOKE ALL ON FUNCTION private.adjudicate_nomination(p_decision text, p_admin_session_id uuid, p_affected_nomination_ids uuid[], p_nominee_member_id uuid, p_nominee_name text, p_candidate_statement text, p_candidate_id uuid, p_note text) FROM PUBLIC;
GRANT ALL ON FUNCTION private.adjudicate_nomination(p_decision text, p_admin_session_id uuid, p_affected_nomination_ids uuid[], p_nominee_member_id uuid, p_nominee_name text, p_candidate_statement text, p_candidate_id uuid, p_note text) TO service_role;

DO $$
DECLARE
  v_def TEXT;
  v_guards INT;
BEGIN
  v_def := pg_get_functiondef('private.adjudicate_nomination(text,uuid,uuid[],uuid,text,text,uuid,text)'::regprocedure);
  SELECT count(*) INTO v_guards FROM regexp_matches(v_def, 'is_active\s*=\s*TRUE', 'gi');
  IF v_guards < 2 THEN
    RAISE EXCEPTION 'item 57 post-condition: adjudicate_nomination missing is_active guards (found %)', v_guards;
  END IF;
  IF position('Candidate not found or inactive' in v_def) = 0
     OR position('Nominee member not found or inactive' in v_def) = 0 THEN
    RAISE EXCEPTION 'item 57 post-condition: adjudicate_nomination guard messages missing';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'private.adjudicate_nomination(text,uuid,uuid[],uuid,text,text,uuid,text)'::regprocedure) THEN
    RAISE EXCEPTION 'item 57 post-condition: adjudicate_nomination lost SECURITY DEFINER';
  END IF;
END $$;

COMMIT;
