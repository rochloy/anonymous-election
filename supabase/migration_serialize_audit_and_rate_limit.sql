-- migration_serialize_audit_and_rate_limit.sql
--
-- Canonical run order item 58 (v0.23.0). Pentest finding F8 (remainder) and
-- F5 structural support:
--
--   1. public.insert_audit_log read the previous record's hash without any
--      serialization. Two concurrent writers (e.g. two admin actions, or an
--      admin action racing a vote) both saw the same previous_hash and both
--      INSERTed a new tip — a forked audit chain. It now takes a
--      transaction-scoped advisory lock on the chain before reading, and takes
--      its created_at from clock_timestamp() AFTER the lock is held so that
--      created_at order matches hash-chain order (ORDER BY created_at DESC is
--      how the next writer finds the tip; vote_audit_log.id is a random UUID).
--
--   2. public.check_rate_limit did DELETE/COUNT/INSERT with no serialization:
--      concurrent requests could all read the same COUNT and all be allowed
--      (classic check-then-act race). It now takes a transaction-scoped
--      advisory lock keyed by the identifier so that each identifier's
--      window is evaluated atomically.
--
-- Both functions keep their signatures, defaults, owner (postgres),
-- SECURITY DEFINER, search_path and grants (CREATE OR REPLACE keeps ACLs).
-- Idempotent; single transaction; fail-closed post-conditions.

BEGIN;

CREATE OR REPLACE FUNCTION public.insert_audit_log(p_action text, p_admin_id uuid DEFAULT NULL::uuid, p_member_id uuid DEFAULT NULL::uuid, p_details jsonb DEFAULT '{}'::jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'private', 'extensions'
    AS $$
DECLARE
    v_previous_hash CHAR(64);
    v_created_at TIMESTAMPTZ;
    v_record_hash CHAR(64);
BEGIN
    -- Serialize chain appends for the rest of this transaction: the prev-hash
    -- read, hash computation and insert must be one atomic step or concurrent
    -- writers fork the chain.
    PERFORM pg_advisory_xact_lock(hashtextextended('vote_audit_log_chain', 0));

    -- Get the previous record's hash (tip = latest created_at; advisory lock
    -- now guarantees creation order == chain order).
    SELECT record_hash INTO v_previous_hash
    FROM vote_audit_log
    ORDER BY created_at DESC
    LIMIT 1;

    -- Timestamp taken after the lock, so it is >= the predecessor's.
    v_created_at := clock_timestamp();

    -- Compute this record's hash
    v_record_hash := compute_audit_log_hash(p_action, p_admin_id, p_member_id, p_details, v_previous_hash, v_created_at);

    -- Insert the new record
    INSERT INTO vote_audit_log (action, admin_id, member_id, details, created_at, record_hash, previous_hash)
    VALUES (p_action, p_admin_id, p_member_id, p_details, v_created_at, v_record_hash, v_previous_hash);
END;
$$;

ALTER FUNCTION public.insert_audit_log(p_action text, p_admin_id uuid, p_member_id uuid, p_details jsonb) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.insert_audit_log(p_action text, p_admin_id uuid, p_member_id uuid, p_details jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.insert_audit_log(p_action text, p_admin_id uuid, p_member_id uuid, p_details jsonb) TO service_role;

CREATE OR REPLACE FUNCTION public.check_rate_limit(p_identifier text, p_window_seconds integer DEFAULT 60, p_max_requests integer DEFAULT 10) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'private', 'extensions'
    AS $$
DECLARE
    v_now TIMESTAMPTZ := now();
    v_window_start TIMESTAMPTZ := v_now - (p_window_seconds || ' seconds')::INTERVAL;
    v_count INT;
    v_allowed BOOLEAN;
BEGIN
    -- Serialize check-then-act for this identifier only; other identifiers
    -- (other IPs / buckets) proceed in parallel.
    PERFORM pg_advisory_xact_lock(hashtextextended('rate_limit:' || p_identifier, 0));

    -- Clean up old entries
    DELETE FROM rate_limit_hits
    WHERE identifier = p_identifier
    AND created_at < v_window_start;

    -- Count current hits in window
    SELECT COUNT(*) INTO v_count
    FROM rate_limit_hits
    WHERE identifier = p_identifier
    AND created_at >= v_window_start;

    v_allowed := v_count < p_max_requests;

    IF v_allowed THEN
        -- Insert new hit
        INSERT INTO rate_limit_hits (identifier, created_at)
        VALUES (p_identifier, v_now);
    END IF;

    RETURN jsonb_build_object(
        'allowed', v_allowed,
        'remaining', GREATEST(0, p_max_requests - v_count - (CASE WHEN v_allowed THEN 1 ELSE 0 END)),
        'reset_at', (v_now + (p_window_seconds || ' seconds')::INTERVAL)::TEXT
    );
END;
$$;

ALTER FUNCTION public.check_rate_limit(p_identifier text, p_window_seconds integer, p_max_requests integer) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.check_rate_limit(p_identifier text, p_window_seconds integer, p_max_requests integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_rate_limit(p_identifier text, p_window_seconds integer, p_max_requests integer) TO service_role;

DO $$
DECLARE
  v_audit_def TEXT;
  v_rate_def  TEXT;
BEGIN
  v_audit_def := pg_get_functiondef('public.insert_audit_log(text,uuid,uuid,jsonb)'::regprocedure);
  v_rate_def  := pg_get_functiondef('public.check_rate_limit(text,integer,integer)'::regprocedure);

  IF position('pg_advisory_xact_lock' in v_audit_def) = 0 THEN
    RAISE EXCEPTION 'item 58 post-condition: insert_audit_log is not serialized';
  END IF;
  IF position('clock_timestamp()' in v_audit_def) = 0 THEN
    RAISE EXCEPTION 'item 58 post-condition: insert_audit_log does not use clock_timestamp()';
  END IF;
  IF position('vote_audit_log_chain' in v_audit_def) = 0 THEN
    RAISE EXCEPTION 'item 58 post-condition: insert_audit_log lock key missing';
  END IF;

  IF position('pg_advisory_xact_lock' in v_rate_def) = 0 THEN
    RAISE EXCEPTION 'item 58 post-condition: check_rate_limit is not serialized';
  END IF;
  IF position('rate_limit:' in v_rate_def) = 0 THEN
    RAISE EXCEPTION 'item 58 post-condition: check_rate_limit lock key missing';
  END IF;

  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'public.insert_audit_log(text,uuid,uuid,jsonb)'::regprocedure) THEN
    RAISE EXCEPTION 'item 58 post-condition: insert_audit_log lost SECURITY DEFINER';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'public.check_rate_limit(text,integer,integer)'::regprocedure) THEN
    RAISE EXCEPTION 'item 58 post-condition: check_rate_limit lost SECURITY DEFINER';
  END IF;
END $$;

COMMIT;
