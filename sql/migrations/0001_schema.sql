-- 0001: core domain schema for v0.1 "Any Updates?".
SET LOCAL ROLE aiceo_owner;

-- Configuration ---------------------------------------------------------------
CREATE TABLE aiceo.settings (
  key        text PRIMARY KEY CHECK (key ~ '^[a-z][a-z0-9_]*$'),
  value      jsonb NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE aiceo.settings IS 'Non-secret settings only. Credentials live in aiceo_private.secrets.';

INSERT INTO aiceo.settings(key, value) VALUES
  ('outbound_enabled', 'false'),
  ('paused', 'false'),
  ('setup_complete', 'false'),
  ('policy', jsonb_build_object(
      'inactivity_business_days', 5,
      'cooldown_hours', 48,
      'max_followups_per_ticket_7d', 2,
      'max_reminders_per_person_day', 1,
      'working_hours_start', '09:00',
      'working_hours_end', '17:00',
      'working_days', jsonb_build_array(1,2,3,4,5),
      'sync_freshness_minutes', 30,
      'conversation_active_days', 3,
      'send_max_age_hours', 24,
      'contact_dependency_owner', false,
      'report_local_hour', 8)),
  ('http', jsonb_build_object(
      'insecure_hosts', jsonb_build_array('ollama'),
      'max_response_bytes', 2097152,
      'origins', jsonb_build_array('http://127.0.0.1:8080', 'http://localhost:8080'),
      'cookie_secure', false)),
  ('retention', jsonb_build_object('audit_days', 90, 'cron_run_days', 7, 'messages_days', 30));

CREATE TABLE aiceo.teams (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name           text NOT NULL UNIQUE,
  parent_team_id uuid REFERENCES aiceo.teams(id)
);

CREATE TABLE aiceo.integrations (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind            text NOT NULL CHECK (kind IN ('jira','slack','ollama','openai')),
  name            text NOT NULL UNIQUE,
  base_url        text NOT NULL,
  config          jsonb NOT NULL DEFAULT '{}',
  enabled         boolean NOT NULL DEFAULT false,
  status          text NOT NULL DEFAULT 'unconfigured'
                  CHECK (status IN ('unconfigured','ok','degraded','auth_failed','disabled')),
  last_success_at timestamptz,
  last_error      text,
  last_error_at   timestamptz,
  backoff_until   timestamptz,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE aiceo.model_providers (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  integration_id        uuid NOT NULL REFERENCES aiceo.integrations(id),
  kind                  text NOT NULL CHECK (kind IN ('ollama','openai')),
  model                 text NOT NULL,
  first_byte_timeout_ms integer NOT NULL DEFAULT 120000 CHECK (first_byte_timeout_ms BETWEEN 1000 AND 600000),
  timeout_ms            integer NOT NULL DEFAULT 150000 CHECK (timeout_ms BETWEEN 1000 AND 600000),
  max_output_tokens     integer NOT NULL DEFAULT 400 CHECK (max_output_tokens BETWEEN 16 AND 8192),
  temperature           numeric NOT NULL DEFAULT 0.2 CHECK (temperature BETWEEN 0 AND 2),
  api_version           text,
  capabilities          jsonb NOT NULL DEFAULT '{"structured_output": true}',
  enabled               boolean NOT NULL DEFAULT true,
  is_default            boolean NOT NULL DEFAULT false,
  last_check_ok         boolean,
  last_check_at         timestamptz,
  last_error            text
);
CREATE UNIQUE INDEX model_providers_one_default ON aiceo.model_providers((true)) WHERE is_default;

CREATE TABLE aiceo.people (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  display_name  text NOT NULL,
  timezone      text NOT NULL DEFAULT 'UTC',
  active        boolean NOT NULL DEFAULT true,
  team_id       uuid REFERENCES aiceo.teams(id),
  opted_out     boolean NOT NULL DEFAULT false,
  snoozed_until timestamptz,
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE aiceo.identities (
  person_id      uuid NOT NULL REFERENCES aiceo.people(id) ON DELETE CASCADE,
  integration_id uuid NOT NULL REFERENCES aiceo.integrations(id),
  external_id    text NOT NULL,
  verified_at    timestamptz,
  PRIMARY KEY (person_id, integration_id),
  UNIQUE (integration_id, external_id)
);

CREATE TABLE aiceo.prompts (
  name     text PRIMARY KEY CHECK (name ~ '^[a-z][a-z0-9_]*$'),
  body     text NOT NULL,
  checksum text NOT NULL
);

CREATE TABLE aiceo.managers (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  role        text NOT NULL CHECK (role IN ('engineering_manager','ceo','cto','cfo')),
  name        text NOT NULL UNIQUE,
  team_id     uuid REFERENCES aiceo.teams(id),
  provider_id uuid REFERENCES aiceo.model_providers(id),
  prompt      text NOT NULL REFERENCES aiceo.prompts(name),
  policy      jsonb NOT NULL DEFAULT '{}',
  timezone    text NOT NULL DEFAULT 'UTC',
  enabled     boolean NOT NULL DEFAULT false
);

CREATE TABLE aiceo.holidays (
  day     date NOT NULL,
  team_id uuid REFERENCES aiceo.teams(id),
  name    text NOT NULL DEFAULT 'holiday',
  UNIQUE NULLS NOT DISTINCT (day, team_id)
);

-- Work items ----------------------------------------------------------------------
CREATE TABLE aiceo.tickets (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  integration_id       uuid NOT NULL REFERENCES aiceo.integrations(id),
  external_id          text NOT NULL,
  key                  text NOT NULL CHECK (key ~ '^[A-Z][A-Z0-9_]*-[0-9]+$'),
  project_key          text NOT NULL,
  title                text NOT NULL DEFAULT '',
  status               text NOT NULL,
  status_category      text NOT NULL CHECK (status_category IN ('new','indeterminate','done','unknown')),
  priority             text,
  assignee_external_id text,
  assignee_id          uuid REFERENCES aiceo.people(id),
  created_at_source    timestamptz,
  updated_at           timestamptz,
  last_progress_at     timestamptz,
  description          text NOT NULL DEFAULT '',
  payload              jsonb NOT NULL DEFAULT '{}',
  content_hash         text,
  synced_at            timestamptz NOT NULL DEFAULT now(),
  missing_since        timestamptz,
  search_doc           tsvector GENERATED ALWAYS AS (to_tsvector('simple', coalesce(key,'') || ' ' || coalesce(title,''))) STORED,
  UNIQUE (integration_id, external_id),
  UNIQUE (integration_id, key)
);
CREATE INDEX tickets_fts_idx ON aiceo.tickets USING gin(search_doc);
CREATE INDEX tickets_assignee_idx ON aiceo.tickets(assignee_id) WHERE status_category <> 'done';

CREATE TABLE aiceo.dependencies (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  source_ticket_id uuid NOT NULL REFERENCES aiceo.tickets(id) ON DELETE CASCADE,
  target_ticket_id uuid NOT NULL REFERENCES aiceo.tickets(id) ON DELETE CASCADE,
  origin           text NOT NULL CHECK (origin IN ('slack_reply','jira_link')),
  evidence         jsonb NOT NULL DEFAULT '{}',
  detected_at      timestamptz NOT NULL DEFAULT now(),
  resolved_at      timestamptz,
  UNIQUE (source_ticket_id, target_ticket_id),
  CHECK (source_ticket_id <> target_ticket_id)
);

CREATE TABLE aiceo.sync_state (
  integration_id   uuid NOT NULL REFERENCES aiceo.integrations(id),
  stream           text NOT NULL,
  watermark        timestamptz,
  scan_started_at  timestamptz,
  page_token       text,
  scan_query       text,
  pages_in_scan    integer NOT NULL DEFAULT 0,
  last_run_at      timestamptz,
  last_success_at  timestamptz,
  last_error       text,
  PRIMARY KEY (integration_id, stream)
);

-- Conversations -------------------------------------------------------------------------
CREATE TABLE aiceo.conversations (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  integration_id      uuid NOT NULL REFERENCES aiceo.integrations(id),
  person_id           uuid NOT NULL REFERENCES aiceo.people(id),
  external_channel_id text NOT NULL,
  last_cursor         text,
  active_until        timestamptz,
  next_poll_at        timestamptz NOT NULL DEFAULT now(),
  poll_interval_s     integer NOT NULL DEFAULT 120,
  last_polled_at      timestamptz,
  UNIQUE (integration_id, external_channel_id)
);

CREATE TABLE aiceo.messages (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id    uuid NOT NULL REFERENCES aiceo.conversations(id),
  external_ts        text NOT NULL CHECK (external_ts ~ '^[0-9]+\.[0-9]+$'),
  thread_ts          text,
  sender_external_id text,
  is_bot             boolean NOT NULL DEFAULT false,
  text               text NOT NULL,
  received_at        timestamptz NOT NULL DEFAULT now(),
  UNIQUE (conversation_id, external_ts)
);

-- Action ledger: durable external side effects (not a second general queue).
CREATE TABLE aiceo.actions (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  action_key   text NOT NULL UNIQUE,
  kind         text NOT NULL CHECK (kind IN ('followup.draft','reply.interpret','report.narrative','slack.post')),
  lane         text NOT NULL CHECK (lane IN ('llm','io')),
  subject      text NOT NULL,
  state        text NOT NULL DEFAULT 'pending' CHECK (state IN
    ('pending','claimed','sending','done','retry','uncertain',
     'failed','cancelled','approval_required')),
  input        jsonb NOT NULL DEFAULT '{}',
  output       jsonb,
  last_error   text,
  available_at timestamptz NOT NULL DEFAULT now(),
  attempt      integer NOT NULL DEFAULT 0 CHECK (attempt >= 0),
  max_attempts integer NOT NULL DEFAULT 5,
  lease_until  timestamptz,
  claim_token  uuid,
  correlation_id uuid,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX actions_pending_idx ON aiceo.actions(lane, available_at, id)
  WHERE state IN ('pending','retry');
CREATE INDEX actions_lease_idx ON aiceo.actions(lease_until)
  WHERE state IN ('claimed','sending');
CREATE INDEX actions_uncertain_idx ON aiceo.actions(available_at) WHERE state = 'uncertain';

-- One follow-up question per ticket per window (the person's local work day).
CREATE TABLE aiceo.followups (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  ticket_id       uuid NOT NULL REFERENCES aiceo.tickets(id) ON DELETE CASCADE,
  person_id       uuid NOT NULL REFERENCES aiceo.people(id),
  window_key      text NOT NULL,
  purpose         text NOT NULL DEFAULT 'stale' CHECK (purpose IN ('stale','dependency')),
  state           text NOT NULL DEFAULT 'planned' CHECK (state IN ('planned','asked','answered','cancelled')),
  action_id       uuid REFERENCES aiceo.actions(id),
  conversation_id uuid REFERENCES aiceo.conversations(id),
  slack_ts        text,
  asked_at        timestamptz,
  answered_at     timestamptz,
  classification  text,
  summary         text,
  answer_message_id uuid REFERENCES aiceo.messages(id),
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (ticket_id, window_key, purpose)
);
CREATE INDEX followups_person_idx ON aiceo.followups(person_id, created_at);
CREATE INDEX followups_conv_idx ON aiceo.followups(conversation_id) WHERE state = 'asked';

CREATE TABLE aiceo.reports (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  manager_id       uuid NOT NULL REFERENCES aiceo.managers(id),
  local_date       date NOT NULL,
  period_start     timestamptz NOT NULL,
  period_end       timestamptz NOT NULL,
  facts            jsonb NOT NULL,
  narrative        jsonb,
  narrative_error  text,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (manager_id, local_date)
);

CREATE TABLE aiceo.model_calls (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  provider_id       uuid REFERENCES aiceo.model_providers(id),
  action_id         uuid,
  purpose           text NOT NULL,
  ok                boolean NOT NULL,
  error             text,
  latency_ms        integer,
  prompt_tokens     integer,
  completion_tokens integer,
  request_id        uuid NOT NULL,
  created_at        timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE aiceo.audit (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  event_type     text NOT NULL,
  severity       text NOT NULL DEFAULT 'info' CHECK (severity IN ('info','warning','alert')),
  actor          text NOT NULL DEFAULT current_user,
  correlation_id uuid,
  detail         jsonb NOT NULL DEFAULT '{}',
  created_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX audit_created_idx ON aiceo.audit(created_at);
CREATE INDEX audit_alert_idx ON aiceo.audit(created_at) WHERE severity <> 'info';

-- Scheduler liveness, written by scheduled routines; read by /readyz.
CREATE TABLE aiceo.heartbeats (
  job    text PRIMARY KEY,
  at     timestamptz NOT NULL DEFAULT now(),
  detail jsonb NOT NULL DEFAULT '{}'
);

CREATE TABLE aiceo.assets (
  path         text PRIMARY KEY CHECK (path ~ '^/[a-z0-9_./-]*$' AND path !~ '\.\.'),
  content_type text NOT NULL,
  body         bytea NOT NULL,
  checksum     text NOT NULL
);

-- Private: credentials, CA bundle, authentication material -------------------------
CREATE TABLE aiceo_private.secrets (
  integration_id uuid NOT NULL REFERENCES aiceo.integrations(id) ON DELETE CASCADE,
  name           text NOT NULL CHECK (name IN ('token','email','api_key')),
  value          text NOT NULL,
  created_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (integration_id, name)
);
COMMENT ON TABLE aiceo_private.secrets IS
  'Plaintext credentials. Readable by superusers and present in backups; protect volume and dumps.';

CREATE TABLE aiceo_private.ca_bundle (
  id   boolean PRIMARY KEY DEFAULT true CHECK (id),
  pem  text NOT NULL,
  loaded_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE aiceo_private.auth_tokens (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind         text NOT NULL CHECK (kind IN ('setup','session')),
  role         text NOT NULL DEFAULT 'admin' CHECK (role IN ('admin','viewer')),
  token_hash   bytea NOT NULL UNIQUE,
  csrf_hash    bytea,
  created_at   timestamptz NOT NULL DEFAULT now(),
  expires_at   timestamptz NOT NULL,
  last_used_at timestamptz,
  revoked_at   timestamptz
);

CREATE TABLE aiceo_private.login_attempts (
  id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  ok         boolean NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- Helpers ------------------------------------------------------------------------------
-- Policy clock. Production: now(). Tests may pin it per session/role with the
-- aiceo.now_override GUC; infrastructure timestamps (leases) always use now().
CREATE FUNCTION aiceo.clock() RETURNS timestamptz LANGUAGE sql STABLE
RETURN coalesce(nullif(current_setting('aiceo.now_override', true), '')::timestamptz, now());

CREATE FUNCTION aiceo.setting(p_key text) RETURNS jsonb LANGUAGE sql STABLE
RETURN (SELECT value FROM aiceo.settings WHERE key = p_key);

CREATE FUNCTION aiceo.flag(p_key text) RETURNS boolean LANGUAGE sql STABLE
RETURN coalesce((SELECT value = 'true'::jsonb FROM aiceo.settings WHERE key = p_key), false);

CREATE FUNCTION aiceo.log(p_event_type text, p_detail jsonb DEFAULT '{}', p_severity text DEFAULT 'info',
                          p_correlation_id uuid DEFAULT NULL)
RETURNS void LANGUAGE sql
BEGIN ATOMIC
  INSERT INTO aiceo.audit(event_type, severity, detail, correlation_id)
  VALUES (p_event_type, p_severity, coalesce(p_detail, '{}'), p_correlation_id);
END;

-- Grants -----------------------------------------------------------------------------
SET LOCAL client_min_messages = error;  -- aiceo.migrations belongs to the install role
GRANT SELECT ON ALL TABLES IN SCHEMA aiceo TO aiceo_worker, aiceo_admin;
RESET client_min_messages;
GRANT INSERT, UPDATE ON aiceo.tickets, aiceo.dependencies, aiceo.sync_state, aiceo.conversations,
  aiceo.messages, aiceo.actions, aiceo.followups, aiceo.reports, aiceo.integrations,
  aiceo.model_providers, aiceo.identities, aiceo.heartbeats TO aiceo_worker;
GRANT INSERT ON aiceo.model_calls, aiceo.audit TO aiceo_worker;
GRANT UPDATE (value, updated_at) ON aiceo.settings TO aiceo_worker;
GRANT DELETE ON aiceo.messages, aiceo.followups TO aiceo_worker;
GRANT SELECT ON aiceo_private.secrets, aiceo_private.ca_bundle TO aiceo_worker;
GRANT EXECUTE ON FUNCTION aiceo.clock(), aiceo.setting(text), aiceo.flag(text),
  aiceo.log(text, jsonb, text, uuid) TO aiceo_worker, aiceo_admin;
