-- AiCeo bootstrap: roles, schemas, extensions and the migration ledger.
-- Run by the install role (superuser in the default dedicated cluster) with
--   psql -X -v ON_ERROR_STOP=1 -v listen_address=127.0.0.1 -f sql/bootstrap.sql
-- Idempotent: safe to re-run before migrations.

\if :{?listen_address}
\else
\set listen_address 127.0.0.1
\endif
\if :{?http_port}
\else
\set http_port 8080
\endif

SET client_min_messages = warning;

-- Roles ---------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'aiceo_owner') THEN
    CREATE ROLE aiceo_owner NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'aiceo_worker') THEN
    -- LOGIN is required for pg_cron background-worker connections; no password
    -- is set, so it cannot authenticate over the network with scram.
    CREATE ROLE aiceo_worker LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'aiceo_http') THEN
    CREATE ROLE aiceo_http NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'aiceo_admin') THEN
    CREATE ROLE aiceo_admin NOLOGIN;
  END IF;
END $$;

-- Database-level privileges --------------------------------------------------
SELECT format('REVOKE ALL ON DATABASE %I FROM PUBLIC', current_database()) \gexec
SELECT format('GRANT CONNECT ON DATABASE %I TO aiceo_worker, aiceo_admin', current_database()) \gexec
REVOKE CREATE ON SCHEMA public FROM PUBLIC;

-- Extensions -----------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pgcrypto;
-- omni_httpd creates its initial listener from these settings at CREATE time.
SELECT set_config('omni_httpd.init_listen_address', :'listen_address', false) \gset
SELECT set_config('omni_httpd.init_port', :'http_port', false) \gset
CREATE EXTENSION IF NOT EXISTS omni CASCADE;
CREATE EXTENSION IF NOT EXISTS omni_httpd CASCADE;
CREATE EXTENSION IF NOT EXISTS omni_httpc CASCADE;

-- Outbound HTTP is a worker-only capability.
REVOKE ALL ON SCHEMA omni_httpc FROM PUBLIC;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA omni_httpc FROM PUBLIC;
GRANT USAGE ON SCHEMA omni_httpc TO aiceo_worker;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA omni_httpc TO aiceo_worker;
-- HTTP types are shared by the owner (definitions), worker (client) and handlers.
GRANT USAGE ON SCHEMA omni_http, omni_httpd, omni_types TO aiceo_owner, aiceo_worker, aiceo_http;
-- Handlers must never proxy or mutate routing.
REVOKE EXECUTE ON FUNCTION omni_httpd.http_proxy(text, boolean) FROM PUBLIC;

-- Schemas ----------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS aiceo AUTHORIZATION aiceo_owner;
CREATE SCHEMA IF NOT EXISTS aiceo_private AUTHORIZATION aiceo_owner;
CREATE SCHEMA IF NOT EXISTS aiceo_web AUTHORIZATION aiceo_owner;
REVOKE ALL ON SCHEMA aiceo, aiceo_private, aiceo_web FROM PUBLIC;
GRANT USAGE ON SCHEMA aiceo TO aiceo_worker, aiceo_admin;
GRANT USAGE ON SCHEMA aiceo_private TO aiceo_worker;
GRANT USAGE ON SCHEMA aiceo_web TO aiceo_http;

-- Nothing we create is executable or readable by PUBLIC unless granted.
ALTER DEFAULT PRIVILEGES FOR ROLE aiceo_owner REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE aiceo_owner REVOKE ALL ON TABLES FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE aiceo_owner REVOKE ALL ON SEQUENCES FROM PUBLIC;

ALTER ROLE aiceo_worker SET search_path = pg_catalog, aiceo;
ALTER ROLE aiceo_worker SET statement_timeout = '300s';
ALTER ROLE aiceo_worker SET idle_in_transaction_session_timeout = '60s';

-- Migration ledger (owned by the install role; read by readiness checks) -----
CREATE TABLE IF NOT EXISTS aiceo.migrations (
  version    text PRIMARY KEY,
  checksum   text NOT NULL,
  applied_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON aiceo.migrations TO aiceo_owner, aiceo_worker, aiceo_admin;

-- Returns 'apply' or 'skip'; fails closed when an applied checksum differs.
CREATE OR REPLACE FUNCTION aiceo.migration_decision(p_version text, p_checksum text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_old text;
BEGIN
  SELECT checksum INTO v_old FROM aiceo.migrations WHERE version = p_version;
  IF NOT FOUND THEN RETURN 'apply'; END IF;
  IF v_old <> p_checksum THEN
    RAISE EXCEPTION 'migration % was applied with checksum % but file now has %; refusing to continue',
      p_version, v_old, p_checksum USING ERRCODE = 'AC100';
  END IF;
  RETURN 'skip';
END $$;
REVOKE EXECUTE ON FUNCTION aiceo.migration_decision(text, text) FROM PUBLIC;
