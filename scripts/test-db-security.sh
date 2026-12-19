#!/bin/bash
# scripts/test-db-security.sh [local|hosted|prove-red]
#
# Runs the standing read-only security-invariant suite
# (supabase/test_db_security.sql) against:
#   local     the disposable Docker fixture (default): ae-hmac-test / ae_e_test
#   hosted    the production database via SUPABASE_DB_URL (read-only suite;
#             credentials are sourced from /tmp/opencode/.sbdburl if unset and
#             passed by inherited environment, never in argv)
#   prove-red local only: applies the sabotage file, EXPECTS the suite to fail
#             (listing every fired check), restores, and expects it to pass —
#             the reproducible RED proof required by the
#             test-a-guard-against-known-bad-input rule.
#
# Exit codes: 0 = all checks passed (or, for prove-red, the full RED->GREEN
# cycle behaved as expected); 1 = failures or an anomalous run.
set -uo pipefail

DIR="$(cd "$(dirname "$0")/.." && pwd)"
SUITE="$DIR/supabase/test_db_security.sql"
SABOTAGE="$DIR/supabase/test_db_security_sabotage.sql"
RESTORE="$DIR/supabase/test_db_security_restore.sql"
CONTAINER=ae-hmac-test
DATABASE="${DB_NAME:-ae_e_test}"
MODE="${1:-local}"

psql_local() {
  docker exec -i "$CONTAINER" psql -U postgres -d "$DATABASE" \
    -v ON_ERROR_STOP=0 -P pager=off -f - < "$1" 2>&1
}

# Mutation files (sabotage/restore) fail fast in one transaction: any error,
# including the fixture guard below, aborts the whole file with no partial
# effect. Only the read-only suite tolerates errors (to collect every check).
psql_mutate() {
  docker exec -i "$CONTAINER" psql -X -U postgres -d "$DATABASE" \
    -v ON_ERROR_STOP=1 --single-transaction -P pager=off -f - < "$1" 2>&1
}

psql_hosted() {
  if [ -z "${SUPABASE_DB_URL:-}" ]; then
    if [ -f /tmp/opencode/.sbdburl ]; then
      set -a; . /tmp/opencode/.sbdburl; set +a
    else
      echo "HOSTED: SUPABASE_DB_URL not set and /tmp/opencode/.sbdburl missing" >&2
      return 2
    fi
  fi
  docker run --rm -i --network host -e SUPABASE_DB_URL --entrypoint psql \
    public.ecr.aws/supabase/postgres:17.6.1.156 "$SUPABASE_DB_URL" \
    -v ON_ERROR_STOP=0 -P pager=off -f - < "$1" 2>&1 \
    | sed -E "s#postgres(ql)?://[^[:space:]]*#<redacted>#g"
}

# run_suite <local|hosted> — echoes output; returns 0 iff all checks passed.
run_suite() {
  local OUT RC FAILS ERRORS
  if [ "$1" = local ]; then OUT="$(psql_local "$SUITE")"; else OUT="$(psql_hosted "$SUITE")"; fi
  RC=$?
  echo "$OUT" | grep -vE '^\s*$'
  FAILS=$(echo "$OUT" | grep -c 'DB-SECURITY-FAIL') || FAILS=0
  ERRORS=$(echo "$OUT" | grep -cE 'ERROR:') || ERRORS=0
  if [ $RC -ne 0 ]; then
    echo ">>> psql itself failed (rc=$RC) — treating as FAILURE"
    return 1
  fi
  if ! echo "$OUT" | grep -q 'SUITE-COMPLETE'; then
    echo ">>> SUITE DID NOT RUN TO COMPLETION (sentinel missing) — treating as FAILURE"
    return 1
  fi
  if [ "$ERRORS" != "$FAILS" ]; then
    echo ">>> anomalous run: $ERRORS ERROR line(s) but $FAILS check failure(s) — a broken check must never read as green. FAILURE"
    return 1
  fi
  if [ "$FAILS" -gt 0 ]; then
    echo ">>> $FAILS security check(s) FAILED"
    return 1
  fi
  echo ">>> ALL CHECKS PASSED"
  return 0
}

case "$MODE" in
  local|hosted)
    run_suite "$MODE"
    ;;
  prove-red)
    [ "$CONTAINER" ] && docker exec "$CONTAINER" true 2>/dev/null || { echo "prove-red requires the local container $CONTAINER"; exit 1; }
    case "$DATABASE" in ae_*_test) ;; *) echo "prove-red refuses database '$DATABASE' (must match ae_*_test)"; exit 1;; esac
    echo "########## 1/4 apply sabotage ##########"
    psql_mutate "$SABOTAGE" | grep -vE '^\s*$'
    [ "${PIPESTATUS[0]}" -eq 0 ] || { echo ">>> sabotage did not apply cleanly — aborting (nothing was changed)"; exit 1; }
    echo
    echo "########## 2/4 run suite — MUST FAIL ##########"
    RED_OUT="$(run_suite local)"; RED_RC=$?
    echo "$RED_OUT"
    RED_OK=1
    if [ $RED_RC -eq 0 ]; then
      echo ">>> PROVE-RED FAILED: the suite passed against a sabotaged database (structurally incapable of failing)."
      RED_OK=0
    fi
    MISSING=""
    for ID in S01 S02 S03 S04 S06 S08 S13 S15 S16 S17 S18 S19 S20 S21 S22 S23; do
      echo "$RED_OUT" | grep -q "DB-SECURITY-FAIL $ID:" || MISSING="$MISSING $ID"
    done
    if [ -n "$MISSING" ]; then
      echo ">>> PROVE-RED FAILED: expected check(s) did not fire:$MISSING"
      RED_OK=0
    fi
    [ $RED_OK -eq 1 ] && echo ">>> RED CONFIRMED (every expected check fired against known-bad state)"
    echo
    echo "########## 3/4 restore ##########"
    psql_mutate "$RESTORE" | grep -vE '^\s*$'
    [ "${PIPESTATUS[0]}" -eq 0 ] || { echo ">>> restore FAILED — fixture left sabotaged; rebuild it"; exit 1; }
    echo
    echo "########## 4/4 run suite — MUST PASS ##########"
    run_suite local || exit 1
    [ $RED_OK -eq 1 ] || { echo ">>> fixture restored, but the RED phase was incomplete — FAILURE"; exit 1; }
    ;;
  *)
    echo "usage: $0 [local|hosted|prove-red]" >&2
    exit 2
    ;;
esac
