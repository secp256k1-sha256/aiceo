#!/bin/bash
# Explicit, versioned upgrade: stop schedules, back up, migrate, smoke test, resume.
# Never deletes PGDATA. Uses libpq variables (or POSTGRES_USER/POSTGRES_DB inside Docker).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
AICEO_HOME="${AICEO_HOME:-$(cd "$here/.." && pwd)}"; export AICEO_HOME
DB_USER="${POSTGRES_USER:-${PGUSER:-postgres}}"; DB_NAME="${POSTGRES_DB:-${PGDATABASE:-aiceo}}"
PSQL=(psql -X -q -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME")
backup="${AICEO_BACKUP_DIR:-.}/aiceo-pre-upgrade-$(date -u +%Y%m%dT%H%M%SZ).dump"
echo "[upgrade] pausing outbound actions and AiCeo schedules"
"${PSQL[@]}" -c "SELECT aiceo.pause('upgrade')" -c "SELECT aiceo.unschedule_jobs()" >/dev/null
echo "[upgrade] backup → $backup"
(umask 077; pg_dump -U "$DB_USER" -d "$DB_NAME" -Fc > "$backup")
echo "[upgrade] applying PgQue + new migrations (applied ones are checksum-verified)"
bash "$AICEO_HOME/scripts/install.sh"
bash "$AICEO_HOME/scripts/smoke.sh"
echo "[upgrade] done. Outbound stays PAUSED; resume from the dashboard after checking it."
