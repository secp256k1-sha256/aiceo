-- 0008: administration API and the HTTP interface served by omni_httpd.
-- Handlers are plain SECURITY INVOKER functions mapped to aiceo_http, which
-- may only execute the narrow aiceo_web helpers below (no tables, no secrets,
-- no outbound HTTP, no queue access).
SET LOCAL ROLE aiceo_owner;

-- Administration (psql as an aiceo_admin member, or the install role) ------------------
CREATE FUNCTION aiceo.configure_integration(p_kind text, p_name text, p_base_url text,
                                            p_config jsonb DEFAULT '{}', p_enabled boolean DEFAULT true)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_problem text := aiceo.base_url_problem(p_base_url); v_id uuid;
BEGIN
  IF v_problem IS NOT NULL THEN RAISE EXCEPTION 'rejected base URL: %', v_problem; END IF;
  IF p_kind = 'jira' AND EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(p_config -> 'projects', '[]')) p
                                  WHERE p !~ '^[A-Z][A-Z0-9_]*$') THEN
    RAISE EXCEPTION 'project keys must match ^[A-Z][A-Z0-9_]*$';
  END IF;
  INSERT INTO aiceo.integrations(kind, name, base_url, config, enabled)
  VALUES (p_kind, p_name, p_base_url, coalesce(p_config, '{}'), p_enabled)
  ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, config = aiceo.integrations.config || EXCLUDED.config,
                                   enabled = EXCLUDED.enabled, status = 'unconfigured', backoff_until = NULL
  RETURNING id INTO v_id;
  PERFORM aiceo.log('admin.integration_configured', jsonb_build_object('kind', p_kind, 'name', p_name));
  RETURN v_id;
END $$;

CREATE FUNCTION aiceo.set_secret(p_integration_name text, p_name text, p_value text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_id uuid;
BEGIN
  SELECT id INTO v_id FROM aiceo.integrations WHERE name = p_integration_name;
  IF v_id IS NULL THEN RAISE EXCEPTION 'unknown integration %', p_integration_name; END IF;
  IF p_value IS NULL OR p_value = '' THEN
    DELETE FROM aiceo_private.secrets WHERE integration_id = v_id AND name = p_name;
  ELSE
    INSERT INTO aiceo_private.secrets(integration_id, name, value) VALUES (v_id, p_name, p_value)
    ON CONFLICT (integration_id, name) DO UPDATE SET value = EXCLUDED.value, created_at = now();
  END IF;
  -- Never log the value.
  PERFORM aiceo.log('admin.secret_set', jsonb_build_object('integration', p_integration_name, 'name', p_name));
END $$;

CREATE FUNCTION aiceo.configure_model(p_integration_name text, p_model text, p_is_default boolean DEFAULT true,
                                      p_options jsonb DEFAULT '{}')
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE i aiceo.integrations%ROWTYPE; v_id uuid;
BEGIN
  SELECT * INTO i FROM aiceo.integrations WHERE name = p_integration_name AND kind IN ('ollama','openai');
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown model integration %', p_integration_name; END IF;
  IF p_is_default THEN UPDATE aiceo.model_providers SET is_default = false WHERE is_default; END IF;
  SELECT id INTO v_id FROM aiceo.model_providers WHERE integration_id = i.id AND model = p_model;
  IF v_id IS NULL THEN
    INSERT INTO aiceo.model_providers(integration_id, kind, model, is_default)
    VALUES (i.id, i.kind, p_model, p_is_default) RETURNING id INTO v_id;
  ELSE
    UPDATE aiceo.model_providers SET is_default = p_is_default, enabled = true WHERE id = v_id;
  END IF;
  UPDATE aiceo.model_providers SET
    timeout_ms = coalesce((p_options ->> 'timeout_ms')::int, timeout_ms),
    first_byte_timeout_ms = coalesce((p_options ->> 'first_byte_timeout_ms')::int, first_byte_timeout_ms),
    max_output_tokens = coalesce((p_options ->> 'max_output_tokens')::int, max_output_tokens),
    temperature = coalesce((p_options ->> 'temperature')::numeric, temperature)
  WHERE id = v_id;
  PERFORM aiceo.log('admin.model_configured', jsonb_build_object('integration', p_integration_name, 'model', p_model,
                    'remote', i.kind <> 'ollama'));
  RETURN v_id;
END $$;

CREATE FUNCTION aiceo.add_person(p_display_name text, p_timezone text DEFAULT 'UTC', p_team text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_team uuid; v_id uuid;
BEGIN
  PERFORM now() AT TIME ZONE p_timezone;  -- validates the zone name
  IF p_team IS NOT NULL THEN
    INSERT INTO aiceo.teams(name) VALUES (p_team) ON CONFLICT (name) DO NOTHING;
    SELECT id INTO v_team FROM aiceo.teams WHERE name = p_team;
  END IF;
  INSERT INTO aiceo.people(display_name, timezone, team_id) VALUES (p_display_name, p_timezone, v_team)
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

-- Verified mapping only; never match people by display name.
CREATE FUNCTION aiceo.map_identity(p_person_id uuid, p_integration_name text, p_external_id text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_int uuid;
BEGIN
  SELECT id INTO v_int FROM aiceo.integrations WHERE name = p_integration_name;
  IF v_int IS NULL THEN RAISE EXCEPTION 'unknown integration %', p_integration_name; END IF;
  INSERT INTO aiceo.identities(person_id, integration_id, external_id, verified_at)
  VALUES (p_person_id, v_int, p_external_id, now())
  ON CONFLICT (person_id, integration_id) DO UPDATE SET external_id = EXCLUDED.external_id, verified_at = now();
  -- Re-link already synced tickets for this assignee.
  UPDATE aiceo.tickets SET assignee_id = p_person_id
   WHERE integration_id = v_int AND assignee_external_id = p_external_id;
  PERFORM aiceo.log('admin.identity_mapped', jsonb_build_object('person_id', p_person_id, 'integration', p_integration_name));
END $$;

CREATE FUNCTION aiceo.add_manager(p_name text, p_role text DEFAULT 'engineering_manager', p_team text DEFAULT NULL,
                                  p_prompt text DEFAULT 'manager', p_timezone text DEFAULT 'UTC',
                                  p_enabled boolean DEFAULT true)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_id uuid;
BEGIN
  INSERT INTO aiceo.managers(name, role, team_id, prompt, timezone, enabled)
  VALUES (p_name, p_role, (SELECT id FROM aiceo.teams WHERE name = p_team), p_prompt, p_timezone, p_enabled)
  ON CONFLICT (name) DO UPDATE SET role = EXCLUDED.role, team_id = EXCLUDED.team_id, prompt = EXCLUDED.prompt,
                                   timezone = EXCLUDED.timezone, enabled = EXCLUDED.enabled
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

CREATE FUNCTION aiceo.register_setup_token(p_token text, p_valid interval DEFAULT interval '30 days')
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  IF p_token !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'setup token must be 64 hex characters'; END IF;
  -- Only one setup token is valid; re-registering the same one (upgrade) renews it.
  UPDATE aiceo_private.auth_tokens SET revoked_at = now()
   WHERE kind = 'setup' AND revoked_at IS NULL AND token_hash <> sha256(convert_to(p_token, 'UTF8'));
  INSERT INTO aiceo_private.auth_tokens(kind, role, token_hash, expires_at)
  VALUES ('setup', 'admin', sha256(convert_to(p_token, 'UTF8')), now() + p_valid)
  ON CONFLICT (token_hash) DO UPDATE SET revoked_at = NULL, expires_at = EXCLUDED.expires_at
   WHERE aiceo_private.auth_tokens.kind = 'setup';
END $$;

-- Readiness: booleans only, no secrets or error text.
CREATE FUNCTION aiceo.readiness() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v jsonb;
BEGIN
  v := jsonb_build_object(
    'migrations_ok', EXISTS (SELECT 1 FROM aiceo.migrations WHERE version = '0009_scheduler'),
    'scheduler_ok', EXISTS (SELECT 1 FROM aiceo.heartbeats WHERE job = 'consume' AND at > now() - interval '2 minutes'),
    'queue_ok', coalesce((SELECT (detail ->> 'lag_s')::int < 300 FROM aiceo.heartbeats WHERE job = 'consume'), false),
    'model_ok', EXISTS (SELECT 1 FROM aiceo.model_providers WHERE is_default AND enabled AND last_check_ok
                          AND last_check_at > now() - interval '15 minutes'),
    'jira_ok', EXISTS (SELECT 1 FROM aiceo.integrations WHERE kind = 'jira' AND enabled AND status = 'ok'
                         AND last_success_at > now() - interval '30 minutes'),
    'slack_ok', EXISTS (SELECT 1 FROM aiceo.integrations WHERE kind = 'slack' AND enabled AND status = 'ok'
                          AND config ? 'bot_user_id'),
    'manager_ok', EXISTS (SELECT 1 FROM aiceo.managers WHERE enabled),
    'outbound_enabled', aiceo.flag('outbound_enabled'),
    'paused', aiceo.flag('paused'));
  RETURN v || jsonb_build_object('ready', (v ->> 'migrations_ok')::boolean AND (v ->> 'scheduler_ok')::boolean
                                          AND (v ->> 'queue_ok')::boolean);
END $$;

CREATE FUNCTION aiceo.pause(p_actor text DEFAULT current_user) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  UPDATE aiceo.settings SET value = 'true', updated_at = now() WHERE key = 'paused';
  PERFORM aiceo.log('admin.paused', jsonb_build_object('actor', p_actor), 'warning');
END $$;

-- Resume requires every setup check; returns the failing checks (empty = resumed).
CREATE FUNCTION aiceo.resume(p_actor text DEFAULT current_user) RETURNS text[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE r jsonb := aiceo.readiness(); v_fail text[];
BEGIN
  SELECT array_agg(k ORDER BY k) INTO v_fail
    FROM unnest(ARRAY['migrations_ok','scheduler_ok','queue_ok','model_ok','jira_ok','slack_ok','manager_ok']) k
   WHERE NOT (r ->> k)::boolean;
  IF v_fail IS NOT NULL THEN RETURN v_fail; END IF;
  UPDATE aiceo.settings SET value = 'false', updated_at = now() WHERE key = 'paused';
  UPDATE aiceo.settings SET value = 'true', updated_at = now() WHERE key IN ('outbound_enabled', 'setup_complete');
  PERFORM aiceo.log('admin.resumed', jsonb_build_object('actor', p_actor), 'warning');
  RETURN '{}';
END $$;

CREATE FUNCTION aiceo.approve_action(p_action_id uuid, p_actor text DEFAULT current_user) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  UPDATE aiceo.actions SET state = 'retry', available_at = now(), attempt = 0, updated_at = now(),
         input = input || jsonb_build_object('approved_by', p_actor, 'approved_at', now())
   WHERE id = p_action_id AND state = 'approval_required';
  IF FOUND THEN
    PERFORM aiceo.log('admin.action_approved', jsonb_build_object('action_id', p_action_id, 'actor', p_actor), 'warning');
  END IF;
  RETURN FOUND;
END $$;

-- Fixed-schema policy update. Unknown keys and out-of-range values are rejected.
CREATE FUNCTION aiceo.update_policy(p_patch jsonb, p_actor text DEFAULT current_user) RETURNS text[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  v_schema jsonb := '{"type":"object","additionalProperties":false,"properties":{
    "inactivity_business_days":{"type":"integer"},"cooldown_hours":{"type":"integer"},
    "max_followups_per_ticket_7d":{"type":"integer"},"max_reminders_per_person_day":{"type":"integer"},
    "working_hours_start":{"type":"string","maxLength":5},"working_hours_end":{"type":"string","maxLength":5},
    "contact_dependency_owner":{"type":"boolean"},"report_local_hour":{"type":"integer"}}}';
  v_p text[] := aiceo.json_problems(v_schema, p_patch);
  v_new jsonb;
BEGIN
  IF cardinality(v_p) > 0 THEN RETURN v_p; END IF;
  v_new := aiceo.setting('policy') || p_patch;
  IF (v_new ->> 'inactivity_business_days')::int NOT BETWEEN 1 AND 60 THEN v_p := v_p || 'inactivity_business_days 1..60'::text; END IF;
  IF (v_new ->> 'cooldown_hours')::int NOT BETWEEN 1 AND 720 THEN v_p := v_p || 'cooldown_hours 1..720'::text; END IF;
  IF (v_new ->> 'max_followups_per_ticket_7d')::int NOT BETWEEN 0 AND 10 THEN v_p := v_p || 'max_followups_per_ticket_7d 0..10'::text; END IF;
  IF (v_new ->> 'max_reminders_per_person_day')::int NOT BETWEEN 0 AND 10 THEN v_p := v_p || 'max_reminders_per_person_day 0..10'::text; END IF;
  IF (v_new ->> 'report_local_hour')::int NOT BETWEEN 0 AND 23 THEN v_p := v_p || 'report_local_hour 0..23'::text; END IF;
  IF v_new ->> 'working_hours_start' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
     OR v_new ->> 'working_hours_end' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
     OR (v_new ->> 'working_hours_start')::time >= (v_new ->> 'working_hours_end')::time THEN
    v_p := v_p || 'working hours must be HH:MM with start < end'::text;
  END IF;
  IF cardinality(v_p) > 0 THEN RETURN v_p; END IF;
  UPDATE aiceo.settings SET value = v_new, updated_at = now() WHERE key = 'policy';
  PERFORM aiceo.log('admin.policy_updated', jsonb_build_object('actor', p_actor, 'patch', p_patch), 'warning');
  RETURN '{}';
END $$;

GRANT EXECUTE ON FUNCTION aiceo.configure_integration(text, text, text, jsonb, boolean),
  aiceo.set_secret(text, text, text), aiceo.configure_model(text, text, boolean, jsonb),
  aiceo.add_person(text, text, text), aiceo.map_identity(uuid, text, text),
  aiceo.add_manager(text, text, text, text, text, boolean), aiceo.register_setup_token(text, interval),
  aiceo.readiness(), aiceo.pause(text), aiceo.resume(text), aiceo.approve_action(uuid, text),
  aiceo.update_policy(jsonb, text)
TO aiceo_admin;

-- Web helpers ----------------------------------------------------------------------------
CREATE FUNCTION aiceo_web.respond(p_status integer, p_body bytea, p_content_type text,
                                  p_extra omni_http.http_header[] DEFAULT '{}')
RETURNS omni_httpd.http_outcome LANGUAGE sql STABLE
RETURN omni_httpd.http_response(
  body => p_body, status => p_status,
  headers => (ARRAY[
    omni_http.http_header('content-type', p_content_type),
    omni_http.http_header('cache-control', 'no-store'),
    omni_http.http_header('x-content-type-options', 'nosniff'),
    omni_http.http_header('referrer-policy', 'no-referrer'),
    omni_http.http_header('x-frame-options', 'DENY'),
    omni_http.http_header('content-security-policy',
      'default-src ''none''; script-src ''self''; style-src ''self''; img-src ''self'' data:; '
      || 'connect-src ''self''; base-uri ''none''; form-action ''self''; frame-ancestors ''none''')
  ] || p_extra)::omni_http.http_headers);

CREATE FUNCTION aiceo_web.json(p_status integer, p_doc jsonb, p_extra omni_http.http_header[] DEFAULT '{}')
RETURNS omni_httpd.http_outcome LANGUAGE sql STABLE
RETURN aiceo_web.respond(p_status, convert_to(p_doc::text, 'UTF8'), 'application/json; charset=utf-8', p_extra);

CREATE FUNCTION aiceo_web.asset(p_path text, OUT content_type text, OUT body bytea)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT a.content_type, a.body FROM aiceo.assets a WHERE a.path = p_path;
$$;

CREATE FUNCTION aiceo_web.cookie_token(p_req omni_httpd.http_request) RETURNS text LANGUAGE sql IMMUTABLE
RETURN (regexp_match(coalesce(omni_http.http_header_get((p_req).headers, 'cookie'), ''),
                     '(?:^|;\s*)aiceo_session=([0-9a-f]{64})(?:;|$)'))[1];

-- Resolve the session cookie. Returns the session id or NULL.
CREATE FUNCTION aiceo_web.session_id(p_token text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_id uuid;
BEGIN
  IF p_token IS NULL THEN RETURN NULL; END IF;
  UPDATE aiceo_private.auth_tokens SET last_used_at = now()
   WHERE token_hash = sha256(convert_to(p_token, 'UTF8')) AND kind = 'session'
     AND revoked_at IS NULL AND expires_at > now()
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

-- Writes: same-origin and CSRF token bound to the session.
CREATE FUNCTION aiceo_web.write_allowed(p_session uuid, p_origin text, p_fetch_site text, p_csrf text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
RETURN p_session IS NOT NULL
   AND ((p_origin IS NOT NULL AND (aiceo.setting('http') -> 'origins') ? p_origin)
        OR (p_origin IS NULL AND p_fetch_site = 'same-origin'))
   AND p_csrf ~ '^[0-9a-f]{64}$'
   AND EXISTS (SELECT 1 FROM aiceo_private.auth_tokens
                WHERE id = p_session AND csrf_hash = sha256(convert_to(p_csrf, 'UTF8')));

CREATE FUNCTION aiceo_web.login(p_token text, OUT status integer, OUT session_token text, OUT csrf text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_ok boolean;
BEGIN
  -- Global failed-login budget (the HTTP layer exposes no client address).
  IF (SELECT count(*) FROM aiceo_private.login_attempts WHERE NOT ok AND created_at > now() - interval '1 minute') >= 10 THEN
    status := 429; RETURN;
  END IF;
  v_ok := p_token ~ '^[0-9a-f]{64}$' AND EXISTS (
    SELECT 1 FROM aiceo_private.auth_tokens WHERE kind = 'setup' AND revoked_at IS NULL AND expires_at > now()
       AND token_hash = sha256(convert_to(p_token, 'UTF8')));
  INSERT INTO aiceo_private.login_attempts(ok) VALUES (v_ok);
  DELETE FROM aiceo_private.login_attempts WHERE created_at < now() - interval '1 day';
  IF NOT v_ok THEN
    PERFORM aiceo.log('web.login_failed', '{}', 'warning');
    status := 401; RETURN;
  END IF;
  session_token := encode(public.gen_random_bytes(32), 'hex');
  csrf := encode(public.gen_random_bytes(32), 'hex');
  INSERT INTO aiceo_private.auth_tokens(kind, role, token_hash, csrf_hash, expires_at)
  VALUES ('session', 'admin', sha256(convert_to(session_token, 'UTF8')), sha256(convert_to(csrf, 'UTF8')),
          now() + interval '8 hours');
  PERFORM aiceo.log('web.login', '{}');
  status := 200;
END $$;

-- Rotate and return a CSRF token for an existing session (same-origin reads only).
CREATE FUNCTION aiceo_web.rotate_csrf(p_session uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v text := encode(public.gen_random_bytes(32), 'hex');
BEGIN
  UPDATE aiceo_private.auth_tokens SET csrf_hash = sha256(convert_to(v, 'UTF8')) WHERE id = p_session;
  RETURN v;
END $$;

CREATE FUNCTION aiceo_web.logout(p_session uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
BEGIN ATOMIC
  UPDATE aiceo_private.auth_tokens SET revoked_at = now() WHERE id = p_session;
END;

CREATE FUNCTION aiceo_web.dashboard() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
RETURN jsonb_build_object(
  'generated_at', now(),
  'readiness', aiceo.readiness(),
  'queue', (SELECT detail || jsonb_build_object('heartbeat_at', at) FROM aiceo.heartbeats WHERE job = 'consume'),
  'integrations', coalesce((SELECT jsonb_agg(jsonb_build_object('kind', kind, 'name', name, 'enabled', enabled,
                    'status', status, 'last_success_at', last_success_at, 'last_error_at', last_error_at,
                    'backoff_until', backoff_until) ORDER BY kind, name) FROM aiceo.integrations), '[]'),
  'model', jsonb_build_object(
    'provider', (SELECT jsonb_build_object('model', mp.model, 'kind', mp.kind, 'local', mp.kind = 'ollama',
                   'last_check_ok', mp.last_check_ok, 'last_check_at', mp.last_check_at)
                   FROM aiceo.model_providers mp WHERE is_default),
    'last_success_at', (SELECT max(created_at) FROM aiceo.model_calls WHERE ok),
    'calls_24h', (SELECT count(*) FROM aiceo.model_calls WHERE created_at > now() - interval '24 hours'),
    'failures_24h', (SELECT count(*) FROM aiceo.model_calls WHERE NOT ok AND created_at > now() - interval '24 hours'),
    'avg_latency_ms_24h', (SELECT round(avg(latency_ms)) FROM aiceo.model_calls WHERE ok AND created_at > now() - interval '24 hours')),
  'actions', coalesce((SELECT jsonb_object_agg(state, n) FROM (SELECT state, count(*) n FROM aiceo.actions GROUP BY state) s), '{}'),
  'messages', jsonb_build_object(
    'sent_24h', (SELECT count(*) FROM aiceo.actions WHERE kind = 'slack.post' AND state = 'done' AND updated_at > now() - interval '24 hours'),
    'replies_24h', (SELECT count(*) FROM aiceo.messages WHERE received_at > now() - interval '24 hours')),
  'tickets', jsonb_build_object(
    'tracked', (SELECT count(*) FROM aiceo.tickets WHERE missing_since IS NULL),
    'in_progress', (SELECT count(*) FROM aiceo.tickets WHERE status_category = 'indeterminate' AND missing_since IS NULL),
    'awaiting_answer', (SELECT count(*) FROM aiceo.followups WHERE state = 'asked')),
  'blockers', coalesce((SELECT jsonb_agg(jsonb_build_object('ticket', s.key, 'title', s.title, 'dependency', t.key,
                  'dependency_status', t.status, 'origin', d.origin, 'since', d.detected_at) ORDER BY d.detected_at)
                  FROM aiceo.dependencies d JOIN aiceo.tickets s ON s.id = d.source_ticket_id
                  JOIN aiceo.tickets t ON t.id = d.target_ticket_id
                 WHERE d.resolved_at IS NULL AND s.status_category <> 'done'), '[]'),
  'alerts', coalesce((SELECT jsonb_agg(jsonb_build_object('event', event_type, 'at', created_at, 'severity', severity))
                  FROM (SELECT * FROM aiceo.audit WHERE severity <> 'info' AND created_at > now() - interval '24 hours'
                         ORDER BY id DESC LIMIT 20) a), '[]'));

CREATE FUNCTION aiceo_web.actions_page(p_offset integer, p_limit integer DEFAULT 50) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'subject', subject, 'state', state,
           'attempt', attempt, 'last_error', last_error, 'created_at', created_at, 'updated_at', updated_at,
           'ticket_keys', coalesce(input -> 'ticket_keys', output -> 'ticket_keys'),
           'classification', output -> 'classification', 'dependency', output -> 'dependency_key',
           'summary', output -> 'summary') ORDER BY created_at DESC)
   FROM (SELECT * FROM aiceo.actions ORDER BY created_at DESC
         OFFSET greatest(p_offset, 0) LIMIT least(greatest(p_limit, 1), 100)) a), '[]');

CREATE FUNCTION aiceo_web.reports_list() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'manager', m.name, 'role', m.role,
           'local_date', r.local_date, 'facts', r.facts, 'narrative', r.narrative,
           'narrative_error', r.narrative_error, 'created_at', r.created_at) ORDER BY r.created_at DESC)
   FROM (SELECT * FROM aiceo.reports ORDER BY created_at DESC LIMIT 30) r
   JOIN aiceo.managers m ON m.id = r.manager_id), '[]');

CREATE FUNCTION aiceo_web.integrations_redacted() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('kind', i.kind, 'name', i.name, 'base_url', i.base_url,
           'enabled', i.enabled, 'status', i.status, 'last_success_at', i.last_success_at,
           'last_error', i.last_error, 'last_error_at', i.last_error_at,
           'projects', i.config -> 'projects', 'workspace', i.config -> 'team_id',
           'credentials_configured', EXISTS (SELECT 1 FROM aiceo_private.secrets s WHERE s.integration_id = i.id),
           'data_leaves_machine', i.kind IN ('jira','slack','openai')) ORDER BY i.kind)
   FROM aiceo.integrations i), '[]');

CREATE FUNCTION aiceo_web.readiness() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog RETURN aiceo.readiness();

CREATE FUNCTION aiceo_web.policy() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog RETURN aiceo.setting('policy');

-- Handlers (run as aiceo_http) -------------------------------------------------------------
CREATE FUNCTION aiceo_web.not_found(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE sql STABLE RETURN aiceo_web.json(404, '{"error":"not_found"}');

CREATE FUNCTION aiceo_web.healthz(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE sql STABLE RETURN aiceo_web.respond(200, convert_to('ok', 'UTF8'), 'text/plain; charset=utf-8');

CREATE FUNCTION aiceo_web.readyz(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE r jsonb := aiceo_web.readiness();
BEGIN
  RETURN aiceo_web.json(CASE WHEN (r ->> 'ready')::boolean THEN 200 ELSE 503 END, r);
END $$;

CREATE FUNCTION aiceo_web.static(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE a record; v_path text := CASE (req).path WHEN '/' THEN '/index.html' ELSE (req).path END;
BEGIN
  IF v_path NOT IN ('/index.html', '/static/style.css', '/static/app.js') THEN
    RETURN aiceo_web.json(404, '{"error":"not_found"}');
  END IF;
  SELECT * INTO a FROM aiceo_web.asset(v_path);
  IF a.body IS NULL THEN RETURN aiceo_web.json(404, '{"error":"not_found"}'); END IF;
  RETURN aiceo_web.respond(200, a.body, a.content_type);
END $$;

CREATE FUNCTION aiceo_web.api_login(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE b jsonb; l record; v_secure text := '';
BEGIN
  IF octet_length((req).body) > 4096 THEN RETURN aiceo_web.json(413, '{"error":"too_large"}'); END IF;
  BEGIN
    b := convert_from((req).body, 'UTF8')::jsonb;
  EXCEPTION WHEN others THEN
    RETURN aiceo_web.json(400, '{"error":"invalid_json"}');
  END;
  SELECT * INTO l FROM aiceo_web.login(b ->> 'token');
  IF l.status <> 200 THEN
    RETURN aiceo_web.json(l.status, jsonb_build_object('error', CASE l.status WHEN 429 THEN 'rate_limited' ELSE 'invalid_token' END));
  END IF;
  IF (aiceo_web.http_settings() ->> 'cookie_secure')::boolean THEN v_secure := '; Secure'; END IF;
  RETURN aiceo_web.json(200, jsonb_build_object('csrf', l.csrf),
    ARRAY[omni_http.http_header('set-cookie',
      'aiceo_session=' || l.session_token || '; HttpOnly; SameSite=Strict; Path=/; Max-Age=28800' || v_secure)]);
END $$;

CREATE FUNCTION aiceo_web.http_settings() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
RETURN jsonb_build_object('cookie_secure', coalesce(aiceo.setting('http') -> 'cookie_secure', 'false'));

CREATE FUNCTION aiceo_web.api_session(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE s uuid := aiceo_web.session_id(aiceo_web.cookie_token(req));
BEGIN
  IF s IS NULL THEN RETURN aiceo_web.json(401, '{"error":"login_required"}'); END IF;
  RETURN aiceo_web.json(200, jsonb_build_object('csrf', aiceo_web.rotate_csrf(s)));
END $$;

CREATE FUNCTION aiceo_web.api_get(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE
  s uuid := aiceo_web.session_id(aiceo_web.cookie_token(req));
  v_off int := coalesce((regexp_match(coalesce((req).query_string, ''), '(?:^|&)offset=([0-9]{1,6})(?:&|$)'))[1]::int, 0);
BEGIN
  IF s IS NULL THEN RETURN aiceo_web.json(401, '{"error":"login_required"}'); END IF;
  RETURN CASE (req).path
    WHEN '/api/dashboard'    THEN aiceo_web.json(200, aiceo_web.dashboard())
    WHEN '/api/actions'      THEN aiceo_web.json(200, jsonb_build_object('offset', v_off, 'items', aiceo_web.actions_page(v_off)))
    WHEN '/api/reports'      THEN aiceo_web.json(200, jsonb_build_object('items', aiceo_web.reports_list()))
    WHEN '/api/integrations' THEN aiceo_web.json(200, jsonb_build_object('items', aiceo_web.integrations_redacted(),
                                                                        'policy', aiceo_web.policy()))
    ELSE aiceo_web.json(404, '{"error":"not_found"}') END;
END $$;

CREATE FUNCTION aiceo_web.api_post(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE
  s    uuid := aiceo_web.session_id(aiceo_web.cookie_token(req));
  b    jsonb;
  v_p  text[];
  v_actor text;
BEGIN
  IF s IS NULL THEN RETURN aiceo_web.json(401, '{"error":"login_required"}'); END IF;
  IF NOT aiceo_web.write_allowed(s, omni_http.http_header_get((req).headers, 'origin'),
                                 omni_http.http_header_get((req).headers, 'sec-fetch-site'),
                                 omni_http.http_header_get((req).headers, 'x-csrf-token')) THEN
    RETURN aiceo_web.json(403, '{"error":"csrf_or_origin_rejected"}');
  END IF;
  IF (req).path = '/api/logout' THEN
    PERFORM aiceo_web.logout(s);
    RETURN aiceo_web.json(200, '{"ok":true}',
      ARRAY[omni_http.http_header('set-cookie', 'aiceo_session=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0')]);
  END IF;
  IF octet_length(coalesce((req).body, ''::bytea)) > 16384 THEN RETURN aiceo_web.json(413, '{"error":"too_large"}'); END IF;
  BEGIN
    b := coalesce(nullif(convert_from(coalesce((req).body, ''::bytea), 'UTF8'), ''), '{}')::jsonb;
  EXCEPTION WHEN others THEN
    RETURN aiceo_web.json(400, '{"error":"invalid_json"}');
  END;
  v_actor := 'web:' || s;
  CASE (req).path
  WHEN '/api/pause' THEN
    PERFORM aiceo_web.do_pause(v_actor);
    RETURN aiceo_web.json(200, '{"paused":true}');
  WHEN '/api/resume' THEN
    IF coalesce(b -> 'enable_outbound', 'false') <> 'true'::jsonb THEN
      RETURN aiceo_web.json(400, '{"error":"explicit enable_outbound=true required"}');
    END IF;
    v_p := aiceo_web.do_resume(v_actor);
    IF cardinality(v_p) > 0 THEN
      RETURN aiceo_web.json(409, jsonb_build_object('error', 'setup_checks_failed', 'failed', to_jsonb(v_p)));
    END IF;
    RETURN aiceo_web.json(200, '{"paused":false,"outbound_enabled":true}');
  WHEN '/api/approve' THEN
    IF coalesce(b ->> 'action_id', '') !~ '^[0-9a-f-]{36}$' THEN RETURN aiceo_web.json(400, '{"error":"action_id required"}'); END IF;
    IF aiceo_web.do_approve((b ->> 'action_id')::uuid, v_actor) THEN RETURN aiceo_web.json(200, '{"approved":true}'); END IF;
    RETURN aiceo_web.json(409, '{"error":"action is not awaiting approval"}');
  WHEN '/api/config' THEN
    IF jsonb_typeof(b -> 'policy') <> 'object' THEN RETURN aiceo_web.json(400, '{"error":"policy object required"}'); END IF;
    v_p := aiceo_web.do_update_policy(b -> 'policy', v_actor);
    IF cardinality(v_p) > 0 THEN RETURN aiceo_web.json(422, jsonb_build_object('error', 'invalid_policy', 'problems', to_jsonb(v_p))); END IF;
    RETURN aiceo_web.json(200, jsonb_build_object('policy', aiceo_web.policy()));
  ELSE
    RETURN aiceo_web.json(404, '{"error":"not_found"}');
  END CASE;
END $$;

-- Thin definer wrappers so aiceo_http never needs the admin role.
CREATE FUNCTION aiceo_web.do_pause(p_actor text) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
BEGIN ATOMIC SELECT aiceo.pause(p_actor); END;
CREATE FUNCTION aiceo_web.do_resume(p_actor text) RETURNS text[] LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
RETURN aiceo.resume(p_actor);
CREATE FUNCTION aiceo_web.do_approve(p_id uuid, p_actor text) RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
RETURN aiceo.approve_action(p_id, p_actor);
CREATE FUNCTION aiceo_web.do_update_policy(p jsonb, p_actor text) RETURNS text[] LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
RETURN aiceo.update_policy(p, p_actor);

GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA aiceo_web TO aiceo_http;

-- Routing -----------------------------------------------------------------------------------
CREATE TABLE aiceo_web.router (
  match    omni_httpd.urlpattern NOT NULL UNIQUE,
  handler  regprocedure NOT NULL,
  priority omni_httpd.route_priority NOT NULL DEFAULT 0
);

RESET ROLE;
-- Route registration and role mapping are migration-controlled, never user input.
INSERT INTO aiceo_web.router(match, handler, priority) VALUES
  (omni_httpd.urlpattern('/healthz', method => 'GET'),            'aiceo_web.healthz(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/readyz', method => 'GET'),             'aiceo_web.readyz(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/', method => 'GET'),                   'aiceo_web.static(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/static/style.css', method => 'GET'),   'aiceo_web.static(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/static/app.js', method => 'GET'),      'aiceo_web.static(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/login', method => 'POST'),         'aiceo_web.api_login(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/session', method => 'GET'),        'aiceo_web.api_session(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/dashboard', method => 'GET'),      'aiceo_web.api_get(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/actions', method => 'GET'),        'aiceo_web.api_get(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/reports', method => 'GET'),        'aiceo_web.api_get(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/integrations', method => 'GET'),   'aiceo_web.api_get(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/config', method => 'POST'),        'aiceo_web.api_post(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/pause', method => 'POST'),         'aiceo_web.api_post(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/resume', method => 'POST'),        'aiceo_web.api_post(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/approve', method => 'POST'),       'aiceo_web.api_post(omni_httpd.http_request)', 10),
  (omni_httpd.urlpattern('/api/logout', method => 'POST'),        'aiceo_web.api_post(omni_httpd.http_request)', 10),
  -- Everything else is a JSON 404 (shadows the extension's default page).
  (omni_httpd.urlpattern(),                                       'aiceo_web.not_found(omni_httpd.http_request)', -1000);

INSERT INTO omni_httpd.handler_role(handler, role)
SELECT DISTINCT handler, 'aiceo_http'::regrole FROM aiceo_web.router
ON CONFLICT (handler) DO UPDATE SET role = EXCLUDED.role;
