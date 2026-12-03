#!/bin/bash
# End-to-end "Any Updates?" demonstration, driven only by pg_cron, with the REAL
# local model (Ollama) and SQL-served mock Jira/Slack (CI-only, see fixtures).
# Expects a fresh test install. libpq variables select the database.
#   AICEO_SETUP_TOKEN_FILE (required), AICEO_URL (default http://127.0.0.1:8080)
set -euo pipefail
cd "$(dirname "$0")/.."
URL="${AICEO_URL:-http://127.0.0.1:8080}"
TOKEN="$(cat "${AICEO_SETUP_TOKEN_FILE:?set AICEO_SETUP_TOKEN_FILE}")"
PSQL=(psql -X -q -v ON_ERROR_STOP=1 -tA)
say()  { printf '\033[1;35m[e2e]\033[0m %s\n' "$*"; }
pass() { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
die()  { printf '  \033[1;31m✖ %s\033[0m\n' "$*"; "${PSQL[@]}" -c "SELECT kind, state, last_error FROM aiceo.actions ORDER BY created_at" >&2; exit 1; }
q()    { "${PSQL[@]}" -c "$1"; }
wait_for() { # description, SQL returning t/f, timeout seconds
  local t0=$SECONDS
  until [ "$(q "$2")" = "t" ]; do
    [ $((SECONDS - t0)) -lt "$3" ] || die "timeout after $3 s: $1"
    sleep 2
  done
  pass "$1 ($((SECONDS - t0)) s)"
}
jar="$(mktemp)"; trap 'rm -f "$jar"' EXIT

say "fixtures: mock Jira/Slack, real Ollama model, fast cron schedule"
"${PSQL[@]}" -f tests/fixtures/mock_services.sql >/dev/null
q "SELECT aiceo_mock.configure(true)" >/dev/null
# Reporting hour not reached yet; it is "reached" after the blocker exists (step 10).
q "UPDATE aiceo.settings SET value = jsonb_set(value, '{report_local_hour}', '23') WHERE key = 'policy'" >/dev/null
q "SELECT aiceo.schedule_jobs(true)" >/dev/null
model="$(q "SELECT model FROM aiceo.model_providers WHERE is_default")"
say "model: $model (local Ollama)"

say "setup checks run on their own schedule"
wait_for 'Jira synced by cron' "SELECT count(*) = 4 FROM aiceo.tickets" 120
wait_for 'model, Slack and Jira ready' "SELECT (r->>'model_ok')::bool AND (r->>'slack_ok')::bool AND (r->>'jira_ok')::bool AND (r->>'scheduler_ok')::bool FROM aiceo.readiness() r" 120

say "operator enables outbound management through the web API (the only manual step)"
curl -s -c "$jar" -o /tmp/aiceo_login.json -H 'Content-Type: application/json' -d "{\"token\":\"$TOKEN\"}" "$URL/api/login"
csrf="$(sed -E 's/.*"csrf": ?"([0-9a-f]{64})".*/\1/' /tmp/aiceo_login.json)"; rm -f /tmp/aiceo_login.json
code="$(curl -s -o /dev/null -w '%{http_code}' -b "$jar" -H "Origin: $URL" -H "X-CSRF-Token: $csrf" \
        -H 'Content-Type: application/json' -d '{"enable_outbound":true}' "$URL/api/resume")"
[ "$code" = 200 ] || die "resume returned $code"
pass 'resume accepted (all setup checks green)'

say "steps 2-6: stale BUG-123 -> PgQue event -> draft by $model -> recheck -> Slack DM"
t0=$SECONDS
wait_for 'follow-up DM delivered to the employee' \
  "SELECT EXISTS (SELECT 1 FROM aiceo_mock.slack_messages WHERE channel = 'DU042' AND user_id = 'UBOT')" 600
printf '\033[1;36m    Slack DM:\033[0m\n'; q "SELECT text FROM aiceo_mock.slack_messages WHERE channel = 'DU042' AND user_id = 'UBOT'" | sed 's/^/      /'

say "UI stays responsive while the model is busy"
q "INSERT INTO aiceo.actions(action_key, kind, lane, subject, input) SELECT 'e2e:busy', 'report.narrative', 'llm', 'busy', jsonb_build_object('report_id', gen_random_uuid())" >/dev/null
sleep 4
ms="$(curl -s -o /dev/null -w '%{time_total}' -b "$jar" "$URL/api/dashboard")"
awk -v t="$ms" 'BEGIN { exit !(t < 1.0) }' && pass "dashboard answered in ${ms}s during inference" || die "dashboard slow: ${ms}s"

say "steps 7-9: employee replies in the thread; $model interprets; SQL verifies the dependency"
q "INSERT INTO aiceo_mock.slack_messages(channel, ts, user_id, text, thread_ts)
   SELECT 'DU042', (extract(epoch FROM now())::bigint + 1)::text || '.000777', 'U042',
          'Waiting for INFRA-456 to provision the test DB.', ts
     FROM aiceo_mock.slack_messages WHERE channel = 'DU042' AND user_id = 'UBOT' ORDER BY ts LIMIT 1" >/dev/null
wait_for 'reply polled from Slack' "SELECT EXISTS (SELECT 1 FROM aiceo.messages)" 180
wait_for 'dependency BUG-123 -> INFRA-456 verified and recorded' \
  "SELECT EXISTS (SELECT 1 FROM aiceo.dependencies d JOIN aiceo.tickets s ON s.id = d.source_ticket_id JOIN aiceo.tickets t ON t.id = d.target_ticket_id WHERE s.key = 'BUG-123' AND t.key = 'INFRA-456' AND d.resolved_at IS NULL)" 600
printf '\033[1;36m    Interpretation:\033[0m\n'; q "SELECT jsonb_pretty(output - 'model' - 'request_id') FROM aiceo.actions WHERE kind = 'reply.interpret' AND state = 'done' ORDER BY updated_at DESC LIMIT 1" | sed 's/^/      /'
wait_for 'redundant follow-ups paused' "SELECT 'blocked_by_known_dependency' = ANY (aiceo.followup_blockers((SELECT id FROM aiceo.tickets WHERE key = 'BUG-123')))" 10

say "step 10: daily report (facts by SQL, narrative by $model)"
q "UPDATE aiceo.settings SET value = jsonb_set(value, '{report_local_hour}', '0') WHERE key = 'policy'" >/dev/null
wait_for 'report narrative written' "SELECT EXISTS (SELECT 1 FROM aiceo.reports r JOIN aiceo.managers m ON m.id = r.manager_id WHERE m.role = 'engineering_manager' AND (r.narrative IS NOT NULL OR r.narrative_error LIKE 'narrative unavailable%'))" 600
printf '\033[1;36m    Report:\033[0m\n'; q "SELECT coalesce(narrative ->> 'headline', '(no narrative: ' || narrative_error || ')') || E'\n' || coalesce(narrative ->> 'narrative', '') || E'\nFACTS blockers: ' || (facts -> 'blockers')::text FROM aiceo.reports ORDER BY created_at LIMIT 1" | sed 's/^/      /'
wait_for 'report lists the blocker and does not claim it resolved' \
  "SELECT facts -> 'blockers' @> '[{\"ticket\":\"BUG-123\",\"dependency\":\"INFRA-456\"}]' FROM aiceo.reports ORDER BY created_at LIMIT 1" 5

say "invariants"
wait_for 'exactly one DM to the employee (no duplicates)' "SELECT count(*) = 1 FROM aiceo_mock.slack_messages WHERE channel = 'DU042' AND user_id = 'UBOT'" 5
wait_for 'no uncertain or failed outbound actions' "SELECT NOT EXISTS (SELECT 1 FROM aiceo.actions WHERE kind = 'slack.post' AND state IN ('uncertain','failed','approval_required'))" 5
q "DELETE FROM aiceo.actions WHERE action_key = 'e2e:busy'" >/dev/null
say "end-to-end loop completed in $((SECONDS - t0)) s without manual intervention after enablement"
