#!/bin/sh
# Serve Ollama and make sure the configured model is present.
# Pulls only when the model is absent, so a cached model restarts offline.
set -eu
: "${OLLAMA_HOST:=0.0.0.0:11434}"
export OLLAMA_HOST
MODEL="${AICEO_MODEL:-qwen3:4b}"
# The CLI talks to the server over loopback, whatever the bind address is.
CLIENT_HOST="127.0.0.1:${OLLAMA_HOST##*:}"

ollama serve &
pid=$!
trap 'kill -TERM "$pid" 2>/dev/null || true' INT TERM

i=0
until OLLAMA_HOST="$CLIENT_HOST" ollama list >/dev/null 2>&1; do
    kill -0 "$pid" 2>/dev/null || { echo "ollama-start: server exited" >&2; exit 1; }
    i=$((i+1)); [ "$i" -lt 120 ] || { echo "ollama-start: server not ready after 120 s" >&2; exit 1; }
    sleep 1
done

if OLLAMA_HOST="$CLIENT_HOST" ollama show "$MODEL" >/dev/null 2>&1; then
    echo "ollama-start: model $MODEL already cached; no registry access needed"
else
    echo "ollama-start: pulling $MODEL"
    if ! OLLAMA_HOST="$CLIENT_HOST" ollama pull "$MODEL"; then
        # Keep serving so the setup screen can show the failure instead of a restart loop.
        echo "ollama-start: ERROR pulling $MODEL; server keeps running without it" >&2
    fi
fi
wait "$pid"
