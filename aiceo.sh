#!/bin/bash
# AiCeo — one command to install and run.
#
#   ./aiceo.sh up            Docker: PostgreSQL 18 + Ollama (two containers)
#   ./aiceo.sh up --external Docker: PostgreSQL only (you configure a remote model)
#   sudo ./aiceo.sh native   Debian/Ubuntu: native PostgreSQL 18 cluster + Ollama
#   ./aiceo.sh demo          load simulated Jira/Slack so you can watch the loop
#   ./aiceo.sh status | token | smoke | backup | down | help
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

C_P=$'\033[1;35m'; C_G=$'\033[1;32m'; C_Y=$'\033[1;33m'; C_R=$'\033[1;31m'; C_C=$'\033[1;36m'; C_0=$'\033[0m'
say()  { printf '%s▸%s %s\n' "$C_P" "$C_0" "$*"; }
ok()   { printf '%s✔%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s!%s %s\n' "$C_Y" "$C_0" "$*"; }
die()  { printf '%s✖ %s%s\n' "$C_R" "$*" "$C_0" >&2; exit 1; }
lock() { grep -E "^$1=" "$HERE/versions.lock" | head -1 | cut -d= -f2- | tr -d '[:space:]'; }
banner() {
  printf '%s' "$C_C"
  cat <<'EOF'
     _    _  ____
    / \  (_)/ ___|___  ___
   / _ \ | | |   / _ \/ _ \     They wanted AI to replace their employees.
  / ___ \| | |__|  __/ (_) |    We automated management instead.
 /_/   \_\_|\____\___|\___/
EOF
  printf '%s\n' "$C_0"
}

MODE_FILE="$HERE/secrets/.mode"
NATIVE_PORT="${AICEO_PGPORT:-$(cat "$HERE/secrets/.port" 2>/dev/null || echo 5433)}"
HTTP_PORT="${AICEO_HTTP_PORT:-8080}"
NATIVE_TOKEN=/var/lib/aiceo/setup_token

mode() { cat "$MODE_FILE" 2>/dev/null || echo none; }
psql_native() { (cd /tmp && runuser -u postgres -- psql -X -q -p "$NATIVE_PORT" -d aiceo "$@"); }
psql_any() {
  case "$(mode)" in
    docker*) docker compose $(compose_files) exec -T db psql -X -q -U postgres -d aiceo "$@" ;;
    native)  psql_native "$@" ;;
    *) die "AiCeo is not installed here yet. Run ./aiceo.sh up (Docker) or sudo ./aiceo.sh native." ;;
  esac
}
compose_files() { [ "$(mode)" = docker-external ] && echo "-f compose.external.yaml" || echo "-f compose.yaml"; }
wait_http() {
  local i=0
  until curl -fsS -m 3 "http://127.0.0.1:$HTTP_PORT/healthz" >/dev/null 2>&1; do
    i=$((i + 1)); [ $i -lt 90 ] || die "AiCeo did not answer on http://127.0.0.1:$HTTP_PORT/healthz (see logs)"
    sleep 2
  done
}
finish_banner() {
  echo
  ok "AiCeo is running:  ${C_C}http://127.0.0.1:$HTTP_PORT/${C_0}"
  ok "Sign-in token:     ${C_C}$1${C_0}  (show it with ./aiceo.sh token)"
  warn "Outbound messages are OFF until Jira, Slack and the model pass setup checks"
  warn "and an operator presses Resume. Configure integrations: see README.md → Configure."
  echo "  Try it without Jira/Slack first:  ./aiceo.sh demo"
}

new_secret() { [ -s "$1" ] || (umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$1"); }

cmd_up() {
  banner
  command -v docker >/dev/null || die "Docker is required (Docker Engine + Compose v2), or use: sudo ./aiceo.sh native"
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required (docker compose ...)"
  # The image needs the checksum-pinned Omnigres package, which is not kept in git.
  if ! ls vendor/debs/postgresql-18-omnigres_*_amd64.deb >/dev/null 2>&1; then
    say "fetching Omnigres $(lock OMNIGRES_VERSION) (checksum verified)"
    bash scripts/fetch-deps.sh debs
  fi
  mkdir -p secrets && chmod 700 secrets
  new_secret secrets/db_password
  new_secret secrets/setup_token
  # Compose bind-mounts file secrets with their host mode, and the database init runs as
  # the container's postgres user: the token must be readable there. The 700 directory
  # keeps it private on the host.
  chmod 644 secrets/setup_token
  local files="-f compose.yaml" m=docker
  if [ "${1:-}" = "--external" ]; then files="-f compose.external.yaml"; m=docker-external; fi
  echo "$m" > "$MODE_FILE"
  say "building and starting containers ($files)"
  docker compose $files up -d --build
  say "waiting for PostgreSQL to finish first-time setup (the model downloads in the background)"
  wait_http
  # The listener answers as soon as the schema exists; the schedules are the last install step.
  local i=0
  until [ "$(docker compose $files exec -T db psql -X -q -U postgres -d aiceo -tAc              "SELECT count(*) > 0 FROM cron.job WHERE jobname LIKE 'aiceo-%'" 2>/dev/null)" = t ]; do
    i=$((i + 1))
    [ $i -lt 30 ] || die "first-time setup did not finish. See: docker compose $files logs db  (fix the cause, then: docker compose $files down -v && ./aiceo.sh up)"
    sleep 2
  done
  ok "database online"
  finish_banner "secrets/setup_token"
}

cmd_native() {
  banner
  [ "$(id -u)" = 0 ] || die "run as root: sudo ./aiceo.sh native"
  . /etc/os-release
  local codename="${VERSION_CODENAME:-}" arch
  arch="$(dpkg --print-architecture)"
  [ "$arch" = amd64 ] || die "native install is validated on amd64 only (found $arch)"
  local shakey="OMNIGRES_DEB_SHA256_$(echo "$codename" | tr '[:lower:]' '[:upper:]')_AMD64"
  local want; want="$(lock "$shakey")"
  [ -n "$want" ] || die "no pinned Omnigres package for '$codename' (supported: bookworm, noble, resolute)"

  say "PostgreSQL 18 from the official PGDG repository"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates postgresql-common zstd >/dev/null
  if ! apt-cache policy postgresql-18 | grep -q 'Candidate: [0-9]'; then
    /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y >/dev/null
  fi
  apt-get install -y -qq postgresql-18 postgresql-18-cron >/dev/null
  ok "postgresql-18 $(dpkg-query -W -f='${Version}' postgresql-18), pg_cron $(dpkg-query -W -f='${Version}' postgresql-18-cron)"

  say "Omnigres $(lock OMNIGRES_VERSION) (checksum-pinned package, no unsigned repo added)"
  if ! dpkg-query -W postgresql-18-omnigres >/dev/null 2>&1; then
    local deb="/tmp/postgresql-18-omnigres_${codename}.deb"
    curl -fsSL -m 600 -o "$deb" \
      "$(lock OMNIGRES_REPO)/${codename}/pool/main/o/omnigres/postgresql-18-omnigres_$(lock OMNIGRES_VERSION)~${codename}_amd64.deb"
    echo "$want  $deb" | sha256sum -c --quiet - || die "Omnigres package checksum mismatch"
    apt-get install -y -qq "$deb" >/dev/null
    rm -f "$deb"
  fi
  ok "omni $(lock OMNI_PRELOAD)"

  say "dedicated PostgreSQL cluster 'aiceo' on port $NATIVE_PORT (HTTP on 127.0.0.1:$HTTP_PORT)"
  if pg_lsclusters -h | awk '{print $1" "$2}' | grep -q '^18 aiceo$'; then
    NATIVE_PORT="$(pg_lsclusters -h | awk '$1 == "18" && $2 == "aiceo" {print $3}')"
    warn "reusing existing cluster 18/aiceo on port $NATIVE_PORT"
  else
    pg_createcluster 18 aiceo -p "$NATIVE_PORT" >/dev/null
  fi
  mkdir -p secrets && echo "$NATIVE_PORT" > secrets/.port
  cat > /etc/postgresql/18/aiceo/conf.d/aiceo.conf <<CONF
shared_preload_libraries = '$(lock OMNI_PRELOAD),pg_cron'
cron.database_name = 'aiceo'
cron.use_background_workers = on
cron.max_running_jobs = 8
max_worker_processes = 24
omni_httpd.http_workers = 2
timezone = 'UTC'
cron.timezone = 'UTC'
listen_addresses = 'localhost'
CONF
  pg_ctlcluster 18 aiceo start 2>/dev/null || true
  psql_native -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = 'aiceo'" | grep -q 1 \
    || (cd /tmp && runuser -u postgres -- createdb -p "$NATIVE_PORT" aiceo)
  pg_ctlcluster 18 aiceo restart
  ok "cluster online"

  say "AiCeo files → /opt/aiceo"
  install -d -m 755 /opt/aiceo
  cp -r sql web prompts vendor scripts versions.lock /opt/aiceo/
  install -d -o postgres -g postgres -m 700 /var/lib/aiceo

  if [ "${AICEO_SKIP_OLLAMA:-0}" != 1 ]; then install_ollama; fi

  say "database bootstrap, PgQue, migrations, schedules"
  (cd /tmp && runuser -u postgres -- env PGPORT="$NATIVE_PORT" PGDATABASE=aiceo PGUSER=postgres \
     AICEO_HOME=/opt/aiceo AICEO_HTTP_PORT="$HTTP_PORT" AICEO_SETUP_TOKEN_FILE="$NATIVE_TOKEN" \
     AICEO_OLLAMA_URL="${AICEO_OLLAMA_URL:-http://127.0.0.1:11434}" AICEO_MODEL="${AICEO_MODEL:-$(lock OLLAMA_MODEL)}" \
     bash /opt/aiceo/scripts/install.sh)
  mkdir -p secrets && echo native > "$MODE_FILE"
  wait_http
  finish_banner "$NATIVE_TOKEN"
}

install_ollama() {
  if command -v ollama >/dev/null; then
    ok "Ollama already installed ($(command -v ollama))"
  else
    local tag; tag="$(lock OLLAMA_VALIDATED)"
    say "Ollama $tag (release checksum verified)"
    local base="https://github.com/ollama/ollama/releases/download/$tag" d; d="$(mktemp -d)"
    curl -fsSL -m 120 -o "$d/sha256sum.txt" "$base/sha256sum.txt"
    curl -fsSL -m 1800 -o "$d/ollama-linux-amd64.tar.zst" "$base/ollama-linux-amd64.tar.zst"
    (cd "$d" && grep -E ' \./?ollama-linux-amd64\.tar\.zst$' sha256sum.txt | sed 's# \./# #' | sha256sum -c --quiet -) \
      || die "Ollama checksum mismatch"
    install -d /opt/ollama && tar --zstd -xf "$d/ollama-linux-amd64.tar.zst" -C /opt/ollama
    ln -sf /opt/ollama/bin/ollama /usr/local/bin/ollama
    rm -rf "$d"
  fi
  if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then
    cat > /etc/systemd/system/aiceo-ollama.service <<UNIT
[Unit]
Description=AiCeo local model (Ollama)
After=network-online.target

[Service]
Environment=OLLAMA_HOST=127.0.0.1:11434
Environment=AICEO_MODEL=${AICEO_MODEL:-$(lock OLLAMA_MODEL)}
Environment=OLLAMA_NUM_PARALLEL=1
Environment=HOME=/var/lib/aiceo-ollama
ExecStart=/bin/sh /opt/aiceo/scripts/ollama-start.sh
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
    install -d /var/lib/aiceo-ollama
    systemctl daemon-reload
    systemctl enable --now aiceo-ollama >/dev/null 2>&1 || warn "could not start aiceo-ollama.service"
    ok "Ollama service enabled (model download continues in the background)"
  else
    warn "no systemd: start the model yourself: AICEO_MODEL=$(lock OLLAMA_MODEL) sh /opt/aiceo/scripts/ollama-start.sh &"
  fi
}

cmd_demo() {
  banner
  warn "DEMO MODE: loads simulated Jira and Slack endpoints served by PostgreSQL (tests/fixtures)."
  warn "Use a throw-away installation. Do not run this on a deployment with real integrations."
  local tok
  case "$(mode)" in
    native) tok="$NATIVE_TOKEN" ;;
    docker*) tok="secrets/setup_token" ;;
    *) die "install first: ./aiceo.sh up or sudo ./aiceo.sh native" ;;
  esac
  psql_any -v ON_ERROR_STOP=1 < tests/fixtures/mock_services.sql >/dev/null
  psql_any -v ON_ERROR_STOP=1 -c "SELECT aiceo_mock.configure(true)" \
           -c "UPDATE aiceo.settings SET value = jsonb_set(value, '{report_local_hour}', '0') WHERE key = 'policy'" \
           -c "SELECT aiceo.schedule_jobs(true)" >/dev/null
  ok "demo data loaded: BUG-123 has been 'strategically in progress' for 12 days."
  echo "  1. Open http://127.0.0.1:$HTTP_PORT/ and sign in with the token ($tok)."
  echo "  2. Wait for the readiness chips to turn green, then press Resume."
  echo "  3. Within a minute or two AiCeo drafts a DM to Erin Example. Reply as Erin with:"
  echo "       ./aiceo.sh demo-reply 'Waiting for INFRA-456 to provision the test DB.'"
}

cmd_demo_reply() {
  local text="${1:?usage: ./aiceo.sh demo-reply 'message'}"
  psql_any -v ON_ERROR_STOP=1 -v txt="$text" <<'SQL'
INSERT INTO aiceo_mock.slack_messages(channel, ts, user_id, text, thread_ts)
SELECT 'DU042', (extract(epoch FROM now())::bigint)::text || '.' || lpad((floor(random() * 999999))::text, 6, '0'),
       'U042', :'txt', (SELECT ts FROM aiceo_mock.slack_messages WHERE channel = 'DU042' AND user_id = 'UBOT' ORDER BY ts::numeric DESC LIMIT 1);
SQL
  ok "Erin replied. AiCeo will poll, interpret and update the dashboard shortly."
}

cmd_status() {
  psql_any -c "SELECT jsonb_pretty(aiceo.readiness())"
  psql_any -c "SELECT kind, state, count(*) FROM aiceo.actions GROUP BY 1, 2 ORDER BY 1, 2"
}
cmd_token() {
  case "$(mode)" in
    native) cat "$NATIVE_TOKEN"; echo ;;
    docker*) cat secrets/setup_token; echo ;;
    *) die "not installed" ;;
  esac
}
cmd_backup() {
  local f="aiceo-$(date -u +%Y%m%dT%H%M%SZ).dump"
  (umask 077
   case "$(mode)" in
     native) psql_native -c "SELECT 1" >/dev/null; (cd /tmp && runuser -u postgres -- pg_dump -p "$NATIVE_PORT" -Fc aiceo) > "$f" ;;
     docker*) docker compose $(compose_files) exec -T db pg_dump -U postgres -d aiceo -Fc > "$f" ;;
   esac)
  ok "backup written to $f (contains credentials: keep it protected)"
}
cmd_down() {
  case "$(mode)" in
    docker*) docker compose $(compose_files) down ;;
    native) pg_ctlcluster 18 aiceo stop; systemctl stop aiceo-ollama 2>/dev/null || true ;;
  esac
  ok "stopped (data kept)"
}

case "${1:-help}" in
  up) shift; cmd_up "$@" ;;
  native) cmd_native ;;
  demo) cmd_demo ;;
  demo-reply) shift; cmd_demo_reply "$@" ;;
  status) cmd_status ;;
  token) cmd_token ;;
  smoke) bash scripts/smoke.sh ;;
  backup) cmd_backup ;;
  down) cmd_down ;;
  *) banner; sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
