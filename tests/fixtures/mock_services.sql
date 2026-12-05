-- TEST-ONLY mock Jira Cloud, Slack Web API and Ollama, served by omni_httpd
-- under /mock/*. Never load this into a real deployment.
\set ON_ERROR_STOP 1
SET client_min_messages = warning;

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'aiceo_mock_http') THEN CREATE ROLE aiceo_mock_http NOLOGIN; END IF;
END $$;
DROP SCHEMA IF EXISTS aiceo_mock CASCADE;
CREATE SCHEMA aiceo_mock;
GRANT USAGE ON SCHEMA aiceo_mock TO aiceo_mock_http;
GRANT USAGE ON SCHEMA omni_http, omni_httpd, omni_types TO aiceo_mock_http;

CREATE TABLE aiceo_mock.control (
  id boolean PRIMARY KEY DEFAULT true,
  jira_force_status integer,          -- e.g. 429, 401, 500
  slack_post_mode text NOT NULL DEFAULT 'ok', -- ok | ratelimited | ok_false | invalid_auth | error_after_insert
  ollama_delay_s numeric NOT NULL DEFAULT 0
);
INSERT INTO aiceo_mock.control DEFAULT VALUES;

CREATE TABLE aiceo_mock.jira_issues (
  key        text PRIMARY KEY,
  id         text NOT NULL UNIQUE,
  project    text NOT NULL,
  summary    text NOT NULL,
  status     text NOT NULL,
  status_cat text NOT NULL,
  assignee   text,
  created    timestamptz NOT NULL,
  updated    timestamptz NOT NULL,
  description jsonb,
  links      jsonb NOT NULL DEFAULT '[]',
  comments   jsonb NOT NULL DEFAULT '[]',
  changelog  jsonb NOT NULL DEFAULT '[]',
  visible    boolean NOT NULL DEFAULT true
);

CREATE TABLE aiceo_mock.slack_messages (
  channel   text NOT NULL,
  ts        text NOT NULL,
  user_id   text,
  bot_id    text,
  text      text NOT NULL,
  thread_ts text,
  metadata  jsonb,
  PRIMARY KEY (channel, ts)
);
CREATE SEQUENCE aiceo_mock.slack_seq;

CREATE TABLE aiceo_mock.llm_script (
  id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  status  integer NOT NULL DEFAULT 200,
  content text
);
CREATE TABLE aiceo_mock.llm_requests (
  id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  body jsonb,
  at   timestamptz DEFAULT now()
);
CREATE TABLE aiceo_mock.request_log (
  id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  method text, path text, query text, auth text, body text, at timestamptz DEFAULT now()
);
-- Quote service: one canned chart response per symbol.
CREATE TABLE aiceo_mock.market (
  symbol text PRIMARY KEY,
  status integer NOT NULL DEFAULT 200,
  body   jsonb NOT NULL
);
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA aiceo_mock TO aiceo_mock_http;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA aiceo_mock TO aiceo_mock_http;

CREATE FUNCTION aiceo_mock.reply(p_status integer, p_body jsonb, p_extra omni_http.http_header[] DEFAULT '{}')
RETURNS omni_httpd.http_outcome LANGUAGE sql STABLE
RETURN omni_httpd.http_response(body => convert_to(p_body::text, 'UTF8'), status => p_status,
  headers => (ARRAY[omni_http.http_header('content-type', 'application/json')] || p_extra)::omni_http.http_headers);

CREATE FUNCTION aiceo_mock.qs(p_qs text, p_key text) RETURNS text LANGUAGE sql IMMUTABLE
RETURN (regexp_match('&' || coalesce(p_qs, ''), '&' || p_key || '=([^&]*)'))[1];

CREATE FUNCTION aiceo_mock.log(req omni_httpd.http_request) RETURNS void LANGUAGE sql
BEGIN ATOMIC
  INSERT INTO aiceo_mock.request_log(method, path, query, auth, body)
  VALUES ((req).method::text, (req).path, (req).query_string,
          omni_http.http_header_get((req).headers, 'authorization'),
          left(convert_from(coalesce((req).body, ''::bytea), 'UTF8'), 4000));
END;

CREATE FUNCTION aiceo_mock.issue_json(i aiceo_mock.jira_issues) RETURNS jsonb LANGUAGE sql STABLE
RETURN jsonb_build_object('id', i.id, 'key', i.key,
  'fields', jsonb_build_object(
    'summary', i.summary,
    'status', jsonb_build_object('name', i.status, 'statusCategory', jsonb_build_object('key', i.status_cat)),
    'assignee', CASE WHEN i.assignee IS NULL THEN NULL ELSE jsonb_build_object('accountId', i.assignee) END,
    'created', to_char(i.created AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"+0000"'),
    'updated', to_char(i.updated AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"+0000"'),
    'priority', jsonb_build_object('name', 'Medium'),
    'description', i.description,
    'issuelinks', i.links,
    'comment', jsonb_build_object('comments', i.comments)),
  'changelog', jsonb_build_object('histories', i.changelog));

CREATE FUNCTION aiceo_mock.jira(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE
  c aiceo_mock.control%ROWTYPE;
  b jsonb; v_jql text; v_projects text[]; v_minutes int; v_open boolean; v_max int; v_off int; v_items jsonb; v_total int;
  v_path text := substr((req).path, length('/mock/jira') + 1);
  i aiceo_mock.jira_issues%ROWTYPE;
BEGIN
  PERFORM aiceo_mock.log(req);
  SELECT * INTO c FROM aiceo_mock.control;
  IF c.jira_force_status IS NOT NULL THEN
    RETURN aiceo_mock.reply(c.jira_force_status, '{"errorMessages":["forced"]}',
                            ARRAY[omni_http.http_header('retry-after', '7')]);
  END IF;
  IF omni_http.http_header_get((req).headers, 'authorization') IS DISTINCT FROM
     'Basic ' || encode(convert_to('svc@example.com:jira-test-token', 'UTF8'), 'base64') THEN
    RETURN aiceo_mock.reply(401, '{"errorMessages":["unauthorized"]}');
  END IF;
  IF v_path = '/rest/api/3/myself' THEN
    RETURN aiceo_mock.reply(200, '{"accountId":"svc","displayName":"AiCeo service"}');
  ELSIF v_path = '/rest/api/3/search/jql' AND (req).method = 'POST' THEN
    b := convert_from((req).body, 'UTF8')::jsonb;
    v_jql := b ->> 'jql';
    SELECT array_agg(m[1]) INTO v_projects FROM regexp_matches(v_jql, '"([A-Z][A-Z0-9_]*)"', 'g') m;
    v_minutes := (regexp_match(v_jql, 'updated >= "-([0-9]+)m"'))[1]::int;
    v_open := v_jql LIKE '%statusCategory != Done OR %';
    v_max := coalesce((b ->> 'maxResults')::int, 50);
    v_off := coalesce((b ->> 'nextPageToken')::int, 0);
    SELECT count(*) INTO v_total FROM aiceo_mock.jira_issues
     WHERE visible AND project = ANY (v_projects) AND ((v_open AND status_cat <> 'done') OR updated >= now() - make_interval(mins => v_minutes));
    SELECT coalesce(jsonb_agg(aiceo_mock.issue_json(x) ORDER BY x.updated, x.key), '[]') INTO v_items
      FROM (SELECT * FROM aiceo_mock.jira_issues
             WHERE visible AND project = ANY (v_projects) AND ((v_open AND status_cat <> 'done') OR updated >= now() - make_interval(mins => v_minutes))
             ORDER BY updated, key OFFSET v_off LIMIT v_max) x;
    RETURN aiceo_mock.reply(200, jsonb_strip_nulls(jsonb_build_object('issues', v_items,
      'isLast', v_off + v_max >= v_total,
      'nextPageToken', CASE WHEN v_off + v_max < v_total THEN (v_off + v_max)::text END)));
  ELSIF v_path ~ '^/rest/api/3/issue/[A-Z0-9_-]+/comment$' AND (req).method = 'POST' THEN
    b := convert_from((req).body, 'UTF8')::jsonb;
    UPDATE aiceo_mock.jira_issues
       SET comments = comments || jsonb_build_object('id', (10000 + jsonb_array_length(comments))::text, 'body', b -> 'body',
             'created', to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"+0000"'),
             'author', '{"accountId":"svc"}'::jsonb),
           updated = now()
     WHERE key = split_part(v_path, '/', 6) AND visible
    RETURNING * INTO i;
    IF NOT FOUND THEN RETURN aiceo_mock.reply(404, '{"errorMessages":["Issue does not exist"]}'); END IF;
    RETURN aiceo_mock.reply(201, jsonb_build_object('id', i.comments -> -1 ->> 'id'));
  ELSIF v_path ~ '^/rest/api/3/issue/[A-Z0-9_-]+$' THEN
    SELECT * INTO i FROM aiceo_mock.jira_issues WHERE key = split_part(v_path, '/', 6) AND visible;
    IF NOT FOUND THEN RETURN aiceo_mock.reply(404, '{"errorMessages":["Issue does not exist"]}'); END IF;
    RETURN aiceo_mock.reply(200, aiceo_mock.issue_json(i));
  END IF;
  RETURN aiceo_mock.reply(404, '{"errorMessages":["no route"]}');
END $$;

CREATE FUNCTION aiceo_mock.slack(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE
  c aiceo_mock.control%ROWTYPE;
  b jsonb; v_ts text; v_m text := substr((req).path, length('/mock/slack/api/') + 1);
  v_ch text; v_oldest numeric; v_limit int; v_off int; v_items jsonb; v_total int; v_meta boolean;
BEGIN
  PERFORM aiceo_mock.log(req);
  SELECT * INTO c FROM aiceo_mock.control;
  IF omni_http.http_header_get((req).headers, 'authorization') IS DISTINCT FROM 'Bearer xoxb-test-token'
     OR (v_m = 'chat.postMessage' AND c.slack_post_mode = 'invalid_auth') THEN
    RETURN aiceo_mock.reply(200, '{"ok":false,"error":"invalid_auth"}');
  END IF;
  IF (req).method = 'POST' AND (req).body IS NOT NULL THEN b := convert_from((req).body, 'UTF8')::jsonb; END IF;
  CASE v_m
  WHEN 'auth.test' THEN
    RETURN aiceo_mock.reply(200, '{"ok":true,"user_id":"UBOT","team_id":"T0TEST","bot_id":"B0BOT"}');
  WHEN 'conversations.open' THEN
    RETURN aiceo_mock.reply(200, jsonb_build_object('ok', true, 'channel', jsonb_build_object('id', 'D' || (b ->> 'users'))));
  WHEN 'chat.postMessage' THEN
    IF c.slack_post_mode = 'ratelimited' THEN
      RETURN aiceo_mock.reply(429, '{"ok":false,"error":"ratelimited"}', ARRAY[omni_http.http_header('retry-after', '1')]);
    ELSIF c.slack_post_mode = 'ok_false' THEN
      RETURN aiceo_mock.reply(200, '{"ok":false,"error":"channel_not_found"}');
    END IF;
    v_ts := (extract(epoch FROM clock_timestamp())::bigint)::text || '.' || lpad(nextval('aiceo_mock.slack_seq')::text, 6, '0');
    INSERT INTO aiceo_mock.slack_messages(channel, ts, user_id, bot_id, text, metadata)
    VALUES (b ->> 'channel', v_ts, 'UBOT', 'B0BOT', b ->> 'text', b -> 'metadata');
    IF c.slack_post_mode = 'error_after_insert' THEN
      RETURN aiceo_mock.reply(503, '{"ok":false,"error":"service_unavailable"}');
    END IF;
    RETURN aiceo_mock.reply(200, jsonb_build_object('ok', true, 'channel', b ->> 'channel', 'ts', v_ts));
  WHEN 'conversations.history' THEN
    v_ch := aiceo_mock.qs((req).query_string, 'channel');
    v_oldest := coalesce(aiceo_mock.qs((req).query_string, 'oldest'), '0')::numeric;
    v_limit := coalesce(aiceo_mock.qs((req).query_string, 'limit'), '100')::int;
    v_off := coalesce(nullif(aiceo_mock.qs((req).query_string, 'cursor'), ''), '0')::int;
    v_meta := aiceo_mock.qs((req).query_string, 'include_all_metadata') = 'true';
    SELECT count(*) INTO v_total FROM aiceo_mock.slack_messages
     WHERE channel = v_ch AND ts::numeric > v_oldest AND (thread_ts IS NULL OR thread_ts = ts);
    SELECT coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('type', 'message', 'ts', ts, 'user', user_id,
             'bot_id', bot_id, 'text', text, 'metadata', CASE WHEN v_meta THEN metadata END)) ORDER BY ts::numeric DESC), '[]')
      INTO v_items
      FROM (SELECT * FROM aiceo_mock.slack_messages
             WHERE channel = v_ch AND ts::numeric > v_oldest AND (thread_ts IS NULL OR thread_ts = ts)
             ORDER BY ts::numeric DESC OFFSET v_off LIMIT v_limit) x;
    RETURN aiceo_mock.reply(200, jsonb_build_object('ok', true, 'messages', v_items, 'has_more', v_off + v_limit < v_total,
      'response_metadata', jsonb_build_object('next_cursor', CASE WHEN v_off + v_limit < v_total THEN (v_off + v_limit)::text ELSE '' END)));
  WHEN 'conversations.replies' THEN
    v_ch := aiceo_mock.qs((req).query_string, 'channel');
    v_ts := aiceo_mock.qs((req).query_string, 'ts');
    SELECT coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('type', 'message', 'ts', ts, 'user', user_id,
             'bot_id', bot_id, 'text', text, 'thread_ts', coalesce(thread_ts, ts))) ORDER BY ts::numeric), '[]')
      INTO v_items
      FROM aiceo_mock.slack_messages WHERE channel = v_ch AND (ts = v_ts OR thread_ts = v_ts);
    RETURN aiceo_mock.reply(200, jsonb_build_object('ok', true, 'messages', v_items,
                                                    'response_metadata', jsonb_build_object('next_cursor', '')));
  ELSE
    RETURN aiceo_mock.reply(200, '{"ok":false,"error":"unknown_method"}');
  END CASE;
END $$;

CREATE FUNCTION aiceo_mock.ollama(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE s aiceo_mock.llm_script%ROWTYPE; d numeric;
BEGIN
  IF (req).path = '/mock/ollama/api/tags' THEN
    RETURN aiceo_mock.reply(200, '{"models":[{"name":"mock:latest","model":"mock:latest"}]}');
  END IF;
  INSERT INTO aiceo_mock.llm_requests(body) VALUES (convert_from((req).body, 'UTF8')::jsonb);
  SELECT ollama_delay_s INTO d FROM aiceo_mock.control;
  IF d > 0 THEN PERFORM pg_sleep(d); END IF;
  DELETE FROM aiceo_mock.llm_script WHERE id = (SELECT min(id) FROM aiceo_mock.llm_script) RETURNING * INTO s;
  IF s.id IS NULL THEN RETURN aiceo_mock.reply(500, '{"error":"no scripted response"}'); END IF;
  IF s.status <> 200 THEN RETURN aiceo_mock.reply(s.status, '{"error":"scripted failure"}'); END IF;
  RETURN aiceo_mock.reply(200, jsonb_build_object('model', 'mock', 'done', true,
    'message', jsonb_build_object('role', 'assistant', 'content', s.content),
    'prompt_eval_count', 100, 'eval_count', 20));
END $$;

CREATE FUNCTION aiceo_mock.market(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE q aiceo_mock.market%ROWTYPE;
BEGIN
  PERFORM aiceo_mock.log(req);
  IF coalesce(omni_http.http_header_get((req).headers, 'user-agent'), '') NOT LIKE 'AiCeo/%' THEN
    RETURN aiceo_mock.reply(429, '{"error":"Too Many Requests"}');
  END IF;
  SELECT * INTO q FROM aiceo_mock.market
   WHERE symbol = substr((req).path, length('/mock/market/v8/finance/chart/') + 1);
  IF NOT FOUND THEN RETURN aiceo_mock.reply(404, '{"chart":{"result":null,"error":{"code":"Not Found"}}}'); END IF;
  RETURN aiceo_mock.reply(q.status, q.body);
END $$;

GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA aiceo_mock TO aiceo_mock_http;

INSERT INTO aiceo_web.router(match, handler, priority) VALUES
  (omni_httpd.urlpattern('/mock/jira/*'),   'aiceo_mock.jira(omni_httpd.http_request)', 20),
  (omni_httpd.urlpattern('/mock/slack/*'),  'aiceo_mock.slack(omni_httpd.http_request)', 20),
  (omni_httpd.urlpattern('/mock/ollama/*'), 'aiceo_mock.ollama(omni_httpd.http_request)', 20),
  (omni_httpd.urlpattern('/mock/market/*'), 'aiceo_mock.market(omni_httpd.http_request)', 20)
ON CONFLICT (match) DO UPDATE SET handler = EXCLUDED.handler;
INSERT INTO omni_httpd.handler_role(handler, role) VALUES
  ('aiceo_mock.jira(omni_httpd.http_request)', 'aiceo_mock_http'),
  ('aiceo_mock.slack(omni_httpd.http_request)', 'aiceo_mock_http'),
  ('aiceo_mock.ollama(omni_httpd.http_request)', 'aiceo_mock_http'),
  ('aiceo_mock.market(omni_httpd.http_request)', 'aiceo_mock_http')
ON CONFLICT (handler) DO UPDATE SET role = EXCLUDED.role;

-- A timezone in which "now" is a weekday between 10:00 and 15:00, so the
-- working-hours policy passes without faking the clock.
CREATE FUNCTION aiceo_mock.working_tz() RETURNS text LANGUAGE sql STABLE
RETURN (SELECT tz FROM (SELECT format('Etc/GMT%s%s', CASE WHEN n >= 0 THEN '+' ELSE '-' END, abs(n)) tz, abs(n) a
                          FROM generate_series(-12, 12) n) z
         WHERE extract(isodow FROM now() AT TIME ZONE tz) <= 5
           AND extract(hour FROM now() AT TIME ZONE tz) BETWEEN 10 AND 14
         ORDER BY a LIMIT 1);

-- Configure AiCeo against the mocks. p_real_model: use the real local Ollama.
CREATE FUNCTION aiceo_mock.configure(p_real_model boolean DEFAULT false) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_e42 uuid; v_ivan uuid; v_tz text := coalesce(aiceo_mock.working_tz(), 'UTC'); v_jira uuid;
BEGIN
  UPDATE aiceo.settings SET value = jsonb_set(value, '{insecure_hosts}', (value -> 'insecure_hosts') || '"127.0.0.1"')
   WHERE key = 'http' AND NOT (value -> 'insecure_hosts') ? '127.0.0.1';
  v_jira := aiceo.configure_integration('jira', 'jira', 'http://127.0.0.1:8080/mock/jira',
                                        '{"projects":["BUG","INFRA"],"page_size":2,"lookback_days":30}', true);
  PERFORM aiceo.set_secret('jira', 'email', 'svc@example.com');
  PERFORM aiceo.set_secret('jira', 'token', 'jira-test-token');
  PERFORM aiceo.configure_integration('slack', 'slack', 'http://127.0.0.1:8080/mock/slack', '{}', true);
  PERFORM aiceo.set_secret('slack', 'token', 'xoxb-test-token');
  IF NOT p_real_model THEN
    PERFORM aiceo.configure_integration('ollama', 'ollama-mock', 'http://127.0.0.1:8080/mock/ollama', '{}', true);
    PERFORM aiceo.configure_model('ollama-mock', 'mock', true, '{"timeout_ms":10000,"first_byte_timeout_ms":8000}');
  END IF;
  v_e42 := aiceo.add_person('Erin Example', v_tz, 'Platform');
  v_ivan := aiceo.add_person('Ivan Infra', v_tz, 'Infrastructure');
  PERFORM aiceo.map_identity(v_e42, 'jira', 'acc-e42');
  PERFORM aiceo.map_identity(v_e42, 'slack', 'U042');
  PERFORM aiceo.map_identity(v_ivan, 'jira', 'acc-ivan');
  PERFORM aiceo.map_identity(v_ivan, 'slack', 'U077');
  UPDATE aiceo.managers SET timezone = v_tz, enabled = true;
END $$;

-- Mock Jira content (re-seeded whenever the fixture is loaded).
CREATE FUNCTION aiceo_mock.seed_issues() RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM aiceo_mock.jira_issues;
  INSERT INTO aiceo_mock.jira_issues(key, id, project, summary, status, status_cat, assignee, created, updated,
                                     description, comments, changelog) VALUES
   ('BUG-123', '10123', 'BUG', 'Checkout fails for EUR invoices', 'In Progress', 'indeterminate', 'acc-e42',
    now() - interval '20 days', now() - interval '1 hour',
    '{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Totals are off by one cent."}]}]}',
    jsonb_build_array(jsonb_build_object('created', to_char((now() - interval '12 days') AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"+0000"'),
                                         'author', '{"accountId":"acc-e42"}'::jsonb)),
    jsonb_build_array(jsonb_build_object('created', to_char((now() - interval '14 days') AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"+0000"'),
                                         'items', '[{"field":"status","toString":"In Progress"}]'::jsonb))),
   ('BUG-124', '10124', 'BUG', 'Fresh work with recent progress', 'In Progress', 'indeterminate', 'acc-e42',
    now() - interval '3 days', now() - interval '2 hours', NULL,
    jsonb_build_array(jsonb_build_object('created', to_char((now() - interval '2 hours') AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"+0000"'))),
    '[]'),
   ('BUG-125', '10125', 'BUG', 'Closed long ago', 'Done', 'done', 'acc-e42',
    now() - interval '40 days', now() - interval '3 hours', NULL, '[]', '[]'),
   ('INFRA-456', '20456', 'INFRA', 'Provision the test database', 'In Progress', 'indeterminate', 'acc-ivan',
    now() - interval '2 days', now() - interval '30 minutes', NULL,
    jsonb_build_array(jsonb_build_object('created', to_char((now() - interval '1 day') AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"+0000"'))),
    '[]'),
   ('OTHER-1', '30001', 'OTHER', 'Out of scope project', 'In Progress', 'indeterminate', 'acc-e42',
    now() - interval '30 days', now() - interval '1 hour', NULL, '[]', '[]');
END $$;
SELECT aiceo_mock.seed_issues();

-- Probe: reports the effective role of a handler mapped exactly like production handlers.
CREATE FUNCTION aiceo_web.test_whoami(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE sql STABLE RETURN omni_httpd.http_response(body => current_user::text || ' ' || session_user::text);
GRANT EXECUTE ON FUNCTION aiceo_web.test_whoami(omni_httpd.http_request) TO aiceo_http;
INSERT INTO aiceo_web.router(match, handler, priority)
VALUES (omni_httpd.urlpattern('/mock/whoami'), 'aiceo_web.test_whoami(omni_httpd.http_request)', 30)
ON CONFLICT (match) DO NOTHING;
INSERT INTO omni_httpd.handler_role(handler, role)
VALUES ('aiceo_web.test_whoami(omni_httpd.http_request)', 'aiceo_http') ON CONFLICT (handler) DO NOTHING;
