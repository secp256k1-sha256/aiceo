# AiCeo database image: PostgreSQL 18 + pg_cron + Omnigres + PgQue + AiCeo SQL.
# Run scripts/fetch-deps.sh first (maintainer). Pin FROM to a digest when publishing.
FROM postgres:18-bookworm

COPY vendor/debs/ /tmp/debs/
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates postgresql-18-cron /tmp/debs/*.deb \
 && rm -rf /tmp/debs /var/lib/apt/lists/*

COPY versions.lock /opt/aiceo/versions.lock
COPY vendor/pgque/ /opt/aiceo/vendor/pgque/
COPY sql/ /opt/aiceo/sql/
COPY web/ /opt/aiceo/web/
COPY prompts/ /opt/aiceo/prompts/
COPY scripts/ /opt/aiceo/scripts/
COPY tests/fixtures/ /opt/aiceo/tests/fixtures/
# Executable init scripts are executed (not sourced) by the official entrypoint.
RUN install -m 755 /opt/aiceo/scripts/install.sh /docker-entrypoint-initdb.d/10-aiceo.sh

ENV AICEO_HOME=/opt/aiceo \
    AICEO_HTTP_LISTEN=0.0.0.0 \
    AICEO_OLLAMA_URL=http://ollama:11434 \
    AICEO_SETUP_TOKEN_FILE=/run/secrets/setup_token
EXPOSE 8080
