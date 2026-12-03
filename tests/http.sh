#!/bin/bash
# HTTP interface tests with curl: auth, CSRF/origin, headers, routing, input handling.
#   AICEO_URL (default http://127.0.0.1:8080), AICEO_SETUP_TOKEN_FILE (required)
set -uo pipefail
URL="${AICEO_URL:-http://127.0.0.1:8080}"
TOKEN="$(cat "${AICEO_SETUP_TOKEN_FILE:?set AICEO_SETUP_TOKEN_FILE}")"
jar="$(mktemp)"; hdr="$(mktemp)"; body="$(mktemp)"
trap 'rm -f "$jar" "$hdr" "$body"' EXIT
pass=0; fail=0
ok()  { printf '  \033[1;32m✔\033[0m PASS [http] %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  \033[1;31m✖\033[0m FAIL [http] %s (%s)\n' "$1" "$2"; fail=$((fail + 1)); }
expect() { # name expected actual
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected $2, got $3"; fi
}
req() { # method path [extra curl args...] -> prints status; headers in $hdr, body in $body
  local m="$1" p="$2"; shift 2
  curl -s -o "$body" -D "$hdr" -w '%{http_code}' -X "$m" "$@" "$URL$p"
}
csrf=""

printf '\033[1;35m== http.sh\033[0m\n'
expect 'liveness is public' 200 "$(req GET /healthz)"
expect 'API requires a session' 401 "$(req GET /api/dashboard)"
expect 'writes require a session' 401 "$(req POST /api/pause -H 'Content-Type: application/json' -d '{}')"
expect 'unknown routes are JSON 404' 404 "$(req GET /etc/passwd)"
who="$(curl -s "$URL/mock/whoami")"; case "$who" in aiceo_http*) ok "handlers execute as aiceo_http ($who)";; *) bad "handler role" "$who";; esac
expect 'no path traversal into assets' 404 "$(req GET '/static/../index.html' --path-as-is)"
expect 'wrong method is not routed' 404 "$(req DELETE /api/dashboard)"
expect 'bad token rejected' 401 "$(req POST /api/login -H 'Content-Type: application/json' -d '{"token":"0000000000000000000000000000000000000000000000000000000000000000"}')"
expect 'malformed login body rejected' 400 "$(req POST /api/login -H 'Content-Type: application/json' -d '{oops')"

st="$(req POST /api/login -c "$jar" -H 'Content-Type: application/json' -d "{\"token\":\"$TOKEN\"}")"
expect 'setup token exchanges for a session' 200 "$st"
csrf="$(sed -E 's/.*"csrf": ?"([0-9a-f]{64})".*/\1/' "$body")"
cookie="$(grep -i '^set-cookie:' "$hdr" | tr -d '\r')"
case "$cookie" in *HttpOnly*SameSite=Strict*) ok 'session cookie is HttpOnly + SameSite=Strict';; *) bad 'cookie flags' "$cookie";; esac
case "$(cat "$body")" in *"$TOKEN"*) bad 'login response must not echo the token' 'echoed';; *) ok 'token never echoed';; esac

expect 'dashboard with session' 200 "$(req GET /api/dashboard -b "$jar")"
grep -qi '^content-type: application/json' "$hdr" && ok 'API responses are JSON' || bad 'API content type' "$(grep -i content-type "$hdr")"
grep -qi '^x-content-type-options: nosniff' "$hdr" && ok 'nosniff header' || bad 'nosniff header' missing
grep -qi "^content-security-policy: default-src 'none'; script-src 'self'" "$hdr" && ok 'strict CSP' || bad 'CSP' missing
grep -qi '^cache-control: no-store' "$hdr" && ok 'no-store on API' || bad 'cache-control' missing
grep -qE 'xoxb-|jira-test-token|Bearer|Basic ' "$body" && bad 'dashboard leaks secrets' found || ok 'dashboard contains no secrets'
expect 'integrations view (redacted)' 200 "$(req GET /api/integrations -b "$jar")"
grep -qE 'xoxb-|jira-test-token' "$body" && bad 'integrations leak secrets' found || ok 'integrations are redacted'
expect 'actions page' 200 "$(req GET '/api/actions?offset=0' -b "$jar")"
expect 'reports page' 200 "$(req GET /api/reports -b "$jar")"

expect 'POST without CSRF token is rejected' 403 "$(req POST /api/pause -b "$jar" -H "Origin: $URL" -H 'Content-Type: application/json' -d '{}')"
expect 'POST from a foreign origin is rejected' 403 "$(req POST /api/pause -b "$jar" -H 'Origin: https://evil.example' -H "X-CSRF-Token: $csrf" -H 'Content-Type: application/json' -d '{}')"
expect 'POST with a wrong CSRF token is rejected' 403 "$(req POST /api/pause -b "$jar" -H "Origin: $URL" -H "X-CSRF-Token: $(printf '%064d' 7)" -H 'Content-Type: application/json' -d '{}')"
expect 'pause with session + CSRF + origin' 200 "$(req POST /api/pause -b "$jar" -H "Origin: $URL" -H "X-CSRF-Token: $csrf" -H 'Content-Type: application/json' -d '{}')"
expect 'resume requires explicit enable_outbound' 400 "$(req POST /api/resume -b "$jar" -H "Origin: $URL" -H "X-CSRF-Token: $csrf" -H 'Content-Type: application/json' -d '{}')"
expect 'invalid policy rejected with 422' 422 "$(req POST /api/config -b "$jar" -H "Origin: $URL" -H "X-CSRF-Token: $csrf" -H 'Content-Type: application/json' -d '{"policy":{"cooldown_hours":-5}}')"
expect 'policy injection of unknown keys rejected' 422 "$(req POST /api/config -b "$jar" -H "Origin: $URL" -H "X-CSRF-Token: $csrf" -H 'Content-Type: application/json' -d '{"policy":{"base_url":"http://169.254.169.254"}}')"
expect 'SQL in JSON is just data' 400 "$(req POST /api/approve -b "$jar" -H "Origin: $URL" -H "X-CSRF-Token: $csrf" -H 'Content-Type: application/json' -d "{\"action_id\":\"1'; DROP TABLE aiceo.actions; --\"}")"
expect 'oversized body rejected' 413 "$(req POST /api/config -b "$jar" -H "Origin: $URL" -H "X-CSRF-Token: $csrf" -H 'Content-Type: application/json' --data-binary @<(head -c 20000 /dev/zero | tr '\0' 'a'))"
expect 'CSRF rotates via /api/session' 200 "$(req GET /api/session -b "$jar")"
csrf2="$(sed -E 's/.*"csrf": ?"([0-9a-f]{64})".*/\1/' "$body")"
expect 'old CSRF token no longer valid' 403 "$(req POST /api/pause -b "$jar" -H "Origin: $URL" -H "X-CSRF-Token: $csrf" -H 'Content-Type: application/json' -d '{}')"
expect 'logout' 200 "$(req POST /api/logout -b "$jar" -H "Origin: $URL" -H "X-CSRF-Token: $csrf2" -H 'Content-Type: application/json' -d '{}')"
expect 'revoked session is rejected' 401 "$(req GET /api/dashboard -b "$jar")"

# Brute force: global failed-login budget (run last; it locks logins for a minute).
for i in $(seq 1 11); do last="$(req POST /api/login -H 'Content-Type: application/json' -d '{"token":"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"}')"; done
expect 'failed logins are rate limited' 429 "$last"

printf '%s%s passed, %s failed\033[0m\n' "$([ $fail -eq 0 ] && printf '\033[1;32m' || printf '\033[1;31m')" "$pass" "$fail"
[ $fail -eq 0 ]
