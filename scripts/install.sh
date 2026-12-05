#!/bin/bash
# AiCeo database bootstrap. Used as the Docker init script and for native installs.
# Exits on the first failure. Sources no configuration files: only environment
# variables listed below and the checksums in versions.lock are read.
#
#   POSTGRES_USER / POSTGRES_DB   (Docker) or PGUSER / PGDATABASE (native)
#   AICEO_HOME            repository or /opt/aiceo        (default: script dir/..)
#   AICEO_HTTP_LISTEN     omni_httpd listen address       (default 127.0.0.1)
#   AICEO_HTTP_PORT       omni_httpd port                 (default 8080)
#   AICEO_OLLAMA_URL      local model endpoint            (default http://127.0.0.1:11434)
#   AICEO_MODEL           local model name                (default qwen3:4b)
#   AICEO_SETUP_TOKEN_FILE  where the setup token is read/created
#   AICEO_CA_BUNDLE       PEM bundle for outbound TLS     (default /etc/ssl/certs/ca-certificates.crt)
#   AICEO_SKIP_SCHEDULE=1 install schema without activating cron jobs
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -z "${AICEO_HOME:-}" ]; then
  if [ -d "$here/../sql" ]; then AICEO_HOME="$(cd "$here/.." && pwd)"; else AICEO_HOME=/opt/aiceo; fi
fi
DB_USER="${POSTGRES_USER:-${PGUSER:-postgres}}"
DB_NAME="${POSTGRES_DB:-${PGDATABASE:-aiceo}}"
LISTEN="${AICEO_HTTP_LISTEN:-127.0.0.1}"
PORT="${AICEO_HTTP_PORT:-8080}"
OLLAMA_URL="${AICEO_OLLAMA_URL:-http://127.0.0.1:11434}"
MODEL="${AICEO_MODEL:-qwen3:4b}"
CA_BUNDLE="${AICEO_CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}"
TOKEN_FILE="${AICEO_SETUP_TOKEN_FILE:-$AICEO_HOME/secrets/setup_token}"

PSQL=(psql -X -q -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME")
log() { printf '\033[1;35m[aiceo]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[aiceo] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
lock_value() { grep -E "^$1=" "$AICEO_HOME/versions.lock" | head -1 | cut -d= -f2- | tr -d '[:space:]'; }
sha() { sha256sum "$1" | cut -d' ' -f1; }

[ -f "$AICEO_HOME/versions.lock" ] || die "versions.lock not found under $AICEO_HOME"
# Fail before anything is created: a half-finished first start is not retried by Docker.
if [ -e "$TOKEN_FILE" ] && [ ! -r "$TOKEN_FILE" ]; then
  die "setup token file $TOKEN_FILE is not readable by $(id -un) (Docker: chmod 644 secrets/setup_token)"
fi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# 1. Roles, schemas, extensions ---------------------------------------------------
log "bootstrap: roles, schemas, extensions (listener $LISTEN:$PORT)"
"${PSQL[@]}" -v listen_address="$LISTEN" -v http_port="$PORT" -f "$AICEO_HOME/sql/bootstrap.sql" >/dev/null

# 2. PgQue, pinned and verified, in its own transaction --------------------------------
pgque="$AICEO_HOME/vendor/pgque/pgque.sql"
want="$(lock_value PGQUE_SQL_SHA256)"
[ -f "$pgque" ] || die "missing $pgque (run scripts/fetch-deps.sh as a maintainer)"
[ "$(sha "$pgque")" = "$want" ] || die "pgque.sql checksum mismatch: expected $want"
log "PgQue $(lock_value PGQUE_VERSION) (sha256 verified)"
"${PSQL[@]}" --single-transaction -f "$pgque" >/dev/null

# 3. Versioned migrations: one session, advisory lock, fail closed on checksum drift ----
driver="$work/migrate.sql"
{
  echo "SELECT pg_advisory_lock(hashtext('aiceo.migrations')) \\gset"
  # omni_httpd refreshes its router catalog on every CREATE TABLE as the
  # creating role; our objects are created by the unprivileged owner, so the
  # refresh runs once, here, as the install role.
  echo "ALTER EVENT TRIGGER refresh_available_routers DISABLE;"
  for f in "$AICEO_HOME"/sql/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
    v="$(basename "$f" .sql)"; c="$(sha "$f")"
    cat <<EOF
SELECT aiceo.migration_decision('$v', '$c') = 'apply' AS do_apply \\gset
\\if :do_apply
BEGIN;
\\i $f
RESET ROLE;
INSERT INTO aiceo.migrations(version, checksum) VALUES ('$v', '$c');
COMMIT;
\\echo '  applied $v'
\\else
\\echo '  up to date $v'
\\endif
EOF
  done
  echo "ALTER EVENT TRIGGER refresh_available_routers ENABLE;"
  echo "REFRESH MATERIALIZED VIEW omni_httpd.available_routers;"
  echo "SELECT pg_advisory_unlock(hashtext('aiceo.migrations')) \\gset"
} > "$driver"
log "migrations"
"${PSQL[@]}" -f "$driver"

# 4. Static assets, prompts, CA bundle (client-side reads; no server file access) --------
assets="$work/assets.sql"
{
  echo "BEGIN;"
  for pair in "index.html:/index.html:text/html; charset=utf-8" \
              "style.css:/static/style.css:text/css; charset=utf-8" \
              "app.js:/static/app.js:text/javascript; charset=utf-8"; do
    file="${pair%%:*}"; rest="${pair#*:}"; path="${rest%%:*}"; ctype="${rest#*:}"
    src="$AICEO_HOME/web/$file"
    [ -f "$src" ] || die "missing $src"
    echo "\\set b64 \`base64 -w0 '$src'\`"
    echo "INSERT INTO aiceo.assets(path, content_type, body, checksum) VALUES ('$path', '$ctype', decode(:'b64', 'base64'), '$(sha "$src")')"
    echo "  ON CONFLICT (path) DO UPDATE SET content_type = EXCLUDED.content_type, body = EXCLUDED.body, checksum = EXCLUDED.checksum;"
  done
  for src in "$AICEO_HOME"/prompts/*.txt; do
    name="$(basename "$src" .txt)"
    echo "\\set body \`cat '$src'\`"
    echo "INSERT INTO aiceo.prompts(name, body, checksum) VALUES ('$name', :'body', '$(sha "$src")')"
    echo "  ON CONFLICT (name) DO UPDATE SET body = EXCLUDED.body, checksum = EXCLUDED.checksum;"
  done
  if [ -r "$CA_BUNDLE" ]; then
    echo "\\set pem \`cat '$CA_BUNDLE'\`"
    echo "INSERT INTO aiceo_private.ca_bundle(id, pem) VALUES (true, :'pem') ON CONFLICT (id) DO UPDATE SET pem = EXCLUDED.pem, loaded_at = now();"
  fi
  echo "COMMIT;"
} > "$assets"
log "assets, prompts$([ -r "$CA_BUNDLE" ] && echo ', CA bundle')"
"${PSQL[@]}" -f "$assets"

# 5. Local model provider (Ollama by default; remote providers are opt-in via psql) -------
ollama_host="$(printf '%s' "$OLLAMA_URL" | sed -E 's#^[a-z]+://([^:/]+).*#\1#')"
if [ "${AICEO_SKIP_LOCAL_MODEL:-0}" = "1" ]; then
  log "local model skipped (external provider profile); configure one with aiceo.configure_model()"
  need_local=false
else
  log "local model: $MODEL at $OLLAMA_URL"
  need_local=true
fi
"${PSQL[@]}" -v url="$OLLAMA_URL" -v host="$ollama_host" -v model="$MODEL" -v want_local="$need_local" >/dev/null <<'SQL'
SELECT :'want_local'::boolean AND NOT EXISTS (SELECT 1 FROM aiceo.model_providers WHERE is_default) AS need_model \gset
\if :need_model
UPDATE aiceo.settings
   SET value = jsonb_set(value, '{insecure_hosts}', (value -> 'insecure_hosts') || to_jsonb(:'host'::text))
 WHERE key = 'http' AND NOT (value -> 'insecure_hosts') ? :'host';
\endif
\if :need_model
SELECT aiceo.configure_integration('ollama', 'ollama', :'url', '{}', true);
SELECT aiceo.configure_model('ollama', :'model', true);
\endif
SELECT aiceo.add_manager('AiCeo Engineering Manager', 'engineering_manager', NULL, 'manager', 'UTC', true)
 WHERE NOT EXISTS (SELECT 1 FROM aiceo.managers);
SQL

# 6. Setup token: read from a protected file, created when absent ---------------------
if [ ! -s "$TOKEN_FILE" ]; then
  mkdir -p "$(dirname "$TOKEN_FILE")"
  (umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$TOKEN_FILE")
  log "created setup token file $TOKEN_FILE"
fi
token_sql="$work/token.sql"
printf '%s\n' "\\set tok \`cat '$TOKEN_FILE'\`" "SELECT aiceo.register_setup_token(:'tok');" > "$token_sql"
"${PSQL[@]}" -f "$token_sql" >/dev/null

# 7. Activate schedules last ---------------------------------------------------------------
if [ "${AICEO_SKIP_SCHEDULE:-0}" != "1" ]; then
  log "activating pg_cron schedules (PgQue ticker + AiCeo jobs, outbound stays disabled)"
  "${PSQL[@]}" -c "SELECT aiceo.schedule_jobs(${AICEO_FAST_SCHEDULE:-false});" >/dev/null
fi
log "done. Outbound messaging is OFF until setup checks pass and an operator resumes."
