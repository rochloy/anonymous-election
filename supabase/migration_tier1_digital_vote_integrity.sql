-- migration_tier1_digital_vote_integrity.sql
--
-- Canonical run order item 53. Tier-1 pentest fix F3 (live-confirmed
-- 2026-12-18): the digital vote paths accepted ballots for INACTIVE (or
-- nonexistent -> FK 500) candidates, and f4_results counted every ballot in
-- totalVotes while listing only active candidates -- so a vote for a
-- deactivated candidate inflated totalVotes, skewed every percentage, and
-- never appeared in the published list (observed live: totalVotes=2, listed
-- votes sum=1, percentages 50/0).
--
-- Three changes, bodies otherwise verbatim from the live hosted schema:
--   1. private.cast_anonymous_digital_vote  += candidate is_active guard
--      (same check + same message submit_paper_vote has had all along).
--   2. private.submit_anonymous_vote        += the same guard.
--   3. public.f4_results: totalVotes now counts only ballots whose candidate
--      is active, so totalVotes == sum(listed votes) and percentages sum to
--      100. Body is the item-51 shape (no photo_url) -- NOT the item-50
--      baseline copy, which still references the dropped column.
--
-- OWNERSHIP: the two private RPCs are owned by postgres (plain CREATE OR
-- REPLACE). f4_results is owned by f4_public_reader (F4 M1 design), so the
-- item-49 SET ROLE dance applies for exactly one transaction.
--
-- NOT YET APPLIED TO HOSTED (owner-gated). Local fixture verification:
--   bash scripts/test-db-security.sh local && bash scripts/test-db-security.sh prove-red

BEGIN;

-- ---------------------------------------------------------------------------
-- Part 1: private digital-vote RPCs (postgres-owned).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION private.cast_anonymous_digital_vote(p_credential text, p_candidate_id uuid) RETURNS TABLE(o_success boolean, o_message text, o_receipt_code text, o_ballot_id text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'private', 'extensions'
    AS $$
DECLARE
  v_credential_hash TEXT; v_cred_id UUID; v_cred_status VARCHAR(10); v_token_id UUID;
  v_res_id UUID; v_res_expires TIMESTAMPTZ; v_token_is_used BOOLEAN; v_token_voided TIMESTAMPTZ;
  v_phase election_phase; v_voting_end TIMESTAMPTZ; v_receipt TEXT; v_ballot_id TEXT; v_payload TEXT;
  v_attempts INT := 0; v_insert_ok BOOLEAN := FALSE;
BEGIN
  PERFORM private.sweep_expired_digital_reservations();

  SELECT current_phase, voting_end INTO v_phase, v_voting_end FROM election_settings WHERE id = 1;
  IF v_phase != 'VOTING' OR (v_voting_end IS NOT NULL AND NOW() > v_voting_end) THEN
    RETURN QUERY SELECT FALSE, 'Voting phase is closed or expired.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  v_credential_hash := encode(digest(p_credential, 'sha256'), 'hex');

  SELECT id, status INTO v_cred_id, v_cred_status FROM anonymous_digital_credentials
   WHERE credential_hash = v_credential_hash FOR UPDATE;
  IF v_cred_id IS NULL THEN
    RETURN QUERY SELECT FALSE, 'Invalid voting credential.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;
  IF v_cred_status = 'CAST' THEN
    RETURN QUERY SELECT FALSE, 'This credential has already been used to cast a vote.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  SELECT id, token_id, expires_at INTO v_res_id, v_token_id, v_res_expires
    FROM digital_credential_reservations WHERE credential_hash = v_credential_hash FOR UPDATE;
  IF v_res_id IS NULL OR v_res_expires <= now() THEN
    RETURN QUERY SELECT FALSE, 'This credential has expired. Please request a new voting link.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  SELECT is_used, voided_at INTO v_token_is_used, v_token_voided FROM tokens WHERE id = v_token_id FOR UPDATE;
  IF NOT FOUND OR v_token_voided IS NOT NULL OR v_token_is_used IS TRUE THEN
    RETURN QUERY SELECT FALSE, 'Voting entitlement is no longer valid.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;
  -- F3 (Tier-1 pentest fix): reject votes for candidates that are not active.
  -- Matches submit_paper_vote's existing guard; without it a digital vote for a
  -- deactivated candidate is accepted and then silently vanishes from the
  -- published results list while still counting toward totalVotes.
  IF NOT EXISTS (SELECT 1 FROM candidates WHERE id = p_candidate_id AND is_active = TRUE) THEN
    RETURN QUERY SELECT FALSE, 'Candidate not found or inactive.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  v_payload := 'DIGITAL:' || encode(gen_random_bytes(32), 'hex');
  v_ballot_id := v_payload;

  WHILE v_attempts < 5 AND NOT v_insert_ok LOOP
    v_receipt := 'VC-' || encode(gen_random_bytes(5), 'hex');
    BEGIN
      INSERT INTO ballots (ballot_id, candidate_id, receipt_code, channel, cast_date)
      VALUES (v_ballot_id, p_candidate_id, v_receipt, 'DIGITAL', CURRENT_DATE);
      v_insert_ok := TRUE;
    EXCEPTION WHEN unique_violation THEN
      v_attempts := v_attempts + 1;
    END;
  END LOOP;

  IF NOT v_insert_ok THEN
    RETURN QUERY SELECT FALSE, 'Could not generate unique receipt code after 5 attempts.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  UPDATE anonymous_digital_credentials SET status = 'CAST', cast_at = now() WHERE id = v_cred_id;

  UPDATE tokens SET is_used = TRUE, used_at = now(), channel_sent = 'DIGITAL', reserved_channel = 'DIGITAL'
   WHERE id = v_token_id;

  DELETE FROM digital_credential_reservations WHERE id = v_res_id;

  RETURN QUERY SELECT TRUE, 'Vote cast successfully.'::TEXT, v_receipt, v_ballot_id;
END;
$$;

CREATE OR REPLACE FUNCTION private.submit_anonymous_vote(p_token_hash character varying, p_candidate_id uuid) RETURNS TABLE(success boolean, message text, receipt_code text, ballot_id text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'private', 'extensions'
    AS $$
DECLARE
  v_token_id UUID; v_member_id UUID; v_is_used BOOLEAN; v_expires_at TIMESTAMPTZ; v_voided_at TIMESTAMPTZ;
  v_phase election_phase; v_voting_end TIMESTAMPTZ; v_receipt TEXT; v_ballot_id TEXT; v_payload TEXT;
  v_attempts INT := 0; v_insert_ok BOOLEAN := FALSE; v_paper_ballot RECORD; v_voting_eligible BOOLEAN;
  v_digital_mode VARCHAR(16);
BEGIN
  SELECT current_phase, voting_end, COALESCE(digital_write_mode, 'LEGACY')
    INTO v_phase, v_voting_end, v_digital_mode FROM election_settings WHERE id = 1;

  IF v_digital_mode = 'TWO_PHASE' THEN
    RETURN QUERY SELECT FALSE, 'Digital voting now uses a two-step secure flow. Please reopen your voting link.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  IF v_phase != 'VOTING' OR (v_voting_end IS NOT NULL AND NOW() > v_voting_end) THEN
    RETURN QUERY SELECT FALSE, 'Voting phase is closed or expired.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  SELECT id, member_id, is_used, expires_at, voided_at INTO v_token_id, v_member_id, v_is_used, v_expires_at, v_voided_at
    FROM tokens WHERE token_hash = p_token_hash AND type = 'VOTING' FOR UPDATE;

  IF v_token_id IS NULL THEN
    RETURN QUERY SELECT FALSE, 'Invalid or non-existent voting token.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;
  IF v_voided_at IS NOT NULL THEN
    RETURN QUERY SELECT FALSE, 'This voting token has been voided and reissued. Please use your most recent link.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;
  IF v_expires_at IS NULL OR v_expires_at <= NOW() THEN
    RETURN QUERY SELECT FALSE, 'This voting token has expired.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;
  IF v_is_used THEN
    RETURN QUERY SELECT FALSE, 'This token has already been used or reserved for paper voting.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  SELECT voting_eligible INTO v_voting_eligible FROM members WHERE id = v_member_id AND is_active = TRUE FOR SHARE;
  IF NOT FOUND OR v_voting_eligible IS NOT TRUE THEN
    RETURN QUERY SELECT FALSE, 'Member is not eligible to vote.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  SELECT * INTO v_paper_ballot FROM paper_ballots
  WHERE member_id = v_member_id AND status IN ('ISSUED', 'ISSUED_TO_VOTER', 'VOTED') FOR SHARE;
  IF FOUND THEN
    RETURN QUERY SELECT FALSE, 'A paper ballot has already been issued for this member.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;
  -- F3 (Tier-1 pentest fix): reject votes for candidates that are not active.
  -- Matches submit_paper_vote's existing guard; without it a digital vote for a
  -- deactivated candidate is accepted and then silently vanishes from the
  -- published results list while still counting toward totalVotes.
  IF NOT EXISTS (SELECT 1 FROM candidates WHERE id = p_candidate_id AND is_active = TRUE) THEN
    RETURN QUERY SELECT FALSE, 'Candidate not found or inactive.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  v_payload := 'DIGITAL:' || encode(gen_random_bytes(32), 'hex');
  v_ballot_id := v_payload;

  WHILE v_attempts < 5 AND NOT v_insert_ok LOOP
    v_receipt := 'VC-' || encode(gen_random_bytes(5), 'hex');
    BEGIN
      INSERT INTO ballots (ballot_id, candidate_id, receipt_code, channel, cast_date)
      VALUES (v_ballot_id, p_candidate_id, v_receipt, 'DIGITAL', CURRENT_DATE);
      v_insert_ok := TRUE;
    EXCEPTION WHEN unique_violation THEN
      v_attempts := v_attempts + 1;
    END;
  END LOOP;

  IF NOT v_insert_ok THEN
    RETURN QUERY SELECT FALSE, 'Could not generate unique receipt code after 5 attempts.'::TEXT, NULL::TEXT, NULL::TEXT; RETURN;
  END IF;

  UPDATE tokens SET is_used = TRUE, used_at = NOW() WHERE id = v_token_id;

  RETURN QUERY SELECT TRUE, 'Vote cast successfully.'::TEXT, v_receipt, v_ballot_id;
END;
$$;


-- ---------------------------------------------------------------------------
-- Part 2: public.f4_results (f4_public_reader-owned -- SET ROLE dance).
-- ---------------------------------------------------------------------------

GRANT f4_public_reader TO postgres WITH SET OPTION;
GRANT CREATE ON SCHEMA public TO f4_public_reader;
SET ROLE f4_public_reader;

CREATE OR REPLACE FUNCTION public.f4_results(p_receipt_code text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_phase public.election_phase;
  v_receipt text;
  v_total_votes bigint;
  v_receipt_found boolean := NULL;
  v_results jsonb;
BEGIN
  SELECT s.current_phase
    INTO v_phase
  FROM public.election_settings AS s
  WHERE s.id = 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'public read unavailable';
  END IF;

  IF v_phase NOT IN ('VOTING_CLOSED', 'COMPLETED') THEN
    RETURN pg_catalog.jsonb_build_object(
      'published', false,
      'phase', v_phase::text
    );
  END IF;

  v_receipt := NULLIF(pg_catalog.upper(pg_catalog.btrim(p_receipt_code)), '');
  IF v_receipt IS NOT NULL THEN
    IF pg_catalog.length(v_receipt) > 32 THEN
      RAISE EXCEPTION 'public read unavailable';
    END IF;
    v_receipt := pg_catalog.lower(v_receipt);
  END IF;

  -- F3 (Tier-1 pentest fix): count only votes for active candidates so
  -- totalVotes reconciles with the listed results (which filter
  -- c.is_active = true) and published percentages sum to 100.
  SELECT pg_catalog.count(b.candidate_id)
    INTO v_total_votes
  FROM public.ballots AS b
  JOIN public.candidates AS c ON c.id = b.candidate_id
  WHERE c.is_active = true;

  IF v_receipt IS NOT NULL THEN
    SELECT EXISTS(
      SELECT 1
      FROM public.ballots AS b
      WHERE pg_catalog.lower(b.receipt_code) = v_receipt
    )
      INTO v_receipt_found;
  END IF;

  SELECT COALESCE(
           pg_catalog.jsonb_agg(r.row_obj ORDER BY r.votes DESC, r.created_at ASC, r.id ASC),
           '[]'::jsonb
         )
    INTO v_results
  FROM (
    SELECT
      c.id,
      c.created_at,
      pg_catalog.count(b.candidate_id) AS votes,
      pg_catalog.jsonb_build_object(
        'id', c.id,
        'full_name', c.full_name,
        'statement', c.statement,
        'votes', pg_catalog.count(b.candidate_id),
        'percentage', CASE
          WHEN v_total_votes > 0
            THEN pg_catalog.round((pg_catalog.count(b.candidate_id)::numeric * 100.0) / v_total_votes::numeric, 1)
          ELSE 0
        END
      ) AS row_obj
    FROM public.candidates AS c
    LEFT JOIN public.ballots AS b
      ON b.candidate_id = c.id
    WHERE c.is_active = true
    GROUP BY c.id, c.full_name, c.statement, c.created_at
  ) AS r;

  RETURN pg_catalog.jsonb_build_object(
    'published', true,
    'phase', v_phase::text,
    'totalVotes', v_total_votes,
    'results', v_results,
    'receipt_found', v_receipt_found
  );
END;
$$;


RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM f4_public_reader;
REVOKE SET OPTION FOR f4_public_reader FROM postgres;

COMMIT;
