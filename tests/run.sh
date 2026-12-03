#!/bin/bash
# Run the SQL test suites against a test installation.
#   tests/run.sh [suite-glob]     e.g. tests/run.sh 0[1-3]
# Uses standard libpq variables (PGHOST, PGPORT, PGUSER, PGDATABASE).
# Loads the TEST-ONLY mock services; never point this at a real deployment.
set -euo pipefail
cd "$(dirname "$0")/.."
PSQL=(psql -X -q -v ON_ERROR_STOP=1)
pass=0; fail=0
c_ok=$'\033[1;32m'; c_bad=$'\033[1;31m'; c_hdr=$'\033[1;35m'; c_off=$'\033[0m'

"${PSQL[@]}" -f tests/sql/00_helpers.sql
"${PSQL[@]}" -f tests/fixtures/mock_services.sql
# Deterministic suites: AiCeo jobs paused (PgQue ticker keeps running), restored on exit.
"${PSQL[@]}" -tAc "SELECT aiceo.unschedule_jobs()" >/dev/null
trap '"${PSQL[@]}" -tAc "SELECT aiceo.schedule_jobs(${AICEO_FAST_SCHEDULE:-false})" >/dev/null' EXIT
for f in tests/sql/${1:-[0-9][0-9]}_*.sql; do
  [ "$(basename "$f")" = "00_helpers.sql" ] && continue
  printf '%s== %s%s\n' "$c_hdr" "$(basename "$f")" "$c_off"
  if out="$("${PSQL[@]}" -f "$f" 2>&1)"; then
    printf '%s\n' "$out" | grep -E '^PASS' | sed "s/^/  ${c_ok}✔${c_off} /" || true
    pass=$((pass + 1))
  else
    printf '%s\n' "$out" | grep -E '^PASS' | sed "s/^/  ${c_ok}✔${c_off} /" || true
    printf '%s\n' "$out" | grep -vE '^PASS' | sed "s/^/  ${c_bad}✖${c_off} /"
    fail=$((fail + 1))
  fi
done
total=$("${PSQL[@]}" -tAc "SELECT count(*) FILTER (WHERE ok) || ' checks passed, ' || count(*) FILTER (WHERE NOT ok) || ' failed' FROM aiceo_test.results")
printf '%s%s suite(s) passed, %s failed; %s%s\n' "$([ $fail -eq 0 ] && echo "$c_ok" || echo "$c_bad")" "$pass" "$fail" "$total" "$c_off"
[ $fail -eq 0 ]
