#!/bin/bash
# Fetch and verify the artifacts named in versions.lock. Never run at container start.
#   scripts/fetch-deps.sh        maintainer: refresh vendored PgQue and the Omnigres package
#   scripts/fetch-deps.sh debs   only the Omnigres package for the Docker image
#                                (not kept in git; ./aiceo.sh up calls this when it is missing)
set -euo pipefail
cd "$(dirname "$0")/.."
lock() { grep -E "^$1=" versions.lock | head -1 | cut -d= -f2- | tr -d '[:space:]'; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

if [ "${1:-all}" != debs ]; then
echo "[fetch] PgQue $(lock PGQUE_VERSION) @ $(lock PGQUE_COMMIT)"
git clone -q https://github.com/NikolayS/pgque.git "$tmp/pgque"
git -C "$tmp/pgque" cat-file -e "$(lock PGQUE_COMMIT)^{commit}"
mkdir -p vendor/pgque
for f in sql/pgque.sql LICENSE NOTICE; do git -C "$tmp/pgque" show "$(lock PGQUE_COMMIT):$f" > "vendor/pgque/$(basename "$f")"; done
echo "$(lock PGQUE_SQL_SHA256)  vendor/pgque/pgque.sql" | sha256sum -c -
fi

echo "[fetch] Omnigres $(lock OMNIGRES_VERSION) for Debian bookworm amd64 (Docker image)"
mkdir -p vendor/debs
deb="vendor/debs/postgresql-18-omnigres_$(lock OMNIGRES_VERSION)~bookworm_amd64.deb"
curl -fsSL -m 600 -o "$deb" "$(lock OMNIGRES_REPO)/bookworm/pool/main/o/omnigres/$(basename "$deb")"
echo "$(lock OMNIGRES_DEB_SHA256_BOOKWORM_AMD64)  $deb" | sha256sum -c -
echo "[fetch] ok"
