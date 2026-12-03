#!/bin/bash
# Quick post-install / post-upgrade smoke test (curl only).
set -euo pipefail
URL="${AICEO_URL:-http://127.0.0.1:8080}"
g=$'\033[1;32m'; r=$'\033[1;31m'; o=$'\033[0m'
check() { if eval "$2"; then printf '%s✔%s %s\n' "$g" "$o" "$1"; else printf '%s✖%s %s\n' "$r" "$o" "$1"; exit 1; fi; }
check "liveness  $URL/healthz" "[ \"\$(curl -fsS -m 5 $URL/healthz)\" = ok ]"
ready="$(curl -sS -m 5 "$URL/readyz" || true)"
check "readiness $URL/readyz → $ready" "printf '%s' '$ready' | grep -q '\"migrations_ok\": true'"
check "API is protected" "[ \"\$(curl -s -o /dev/null -w '%{http_code}' -m 5 $URL/api/dashboard)\" = 401 ]"
check "dashboard page served" "curl -fsS -m 5 $URL/ | grep -q '<title>AiCeo</title>'"
