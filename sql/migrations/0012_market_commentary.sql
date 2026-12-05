-- 0012: the Monday note to shareholders (optional).
-- With a 'market' integration configured, AiCeo reads the company's price chart every Monday
-- and drafts one upbeat note for the week. The figures line is assembled in SQL from the
-- quote; the model only supplies the framing. Nothing is sent anywhere: the draft is shown
-- in aiceo.shareholder_notes and shown at the top of the web page for people to read.
SET LOCAL ROLE aiceo_owner;

ALTER TABLE aiceo.integrations DROP CONSTRAINT integrations_kind_check;
ALTER TABLE aiceo.integrations ADD CONSTRAINT integrations_kind_check
  CHECK (kind IN ('jira','slack','ollama','openai','market'));

ALTER TABLE aiceo.actions DROP CONSTRAINT actions_kind_check;
ALTER TABLE aiceo.actions ADD CONSTRAINT actions_kind_check
  CHECK (kind IN ('followup.draft','reply.interpret','report.narrative','slack.post','jira.comment','market.comment'));

CREATE TABLE aiceo.shareholder_notes (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  integration_id uuid NOT NULL REFERENCES aiceo.integrations(id),
  week_start     date NOT NULL,
  market_day     date NOT NULL,
  facts          jsonb NOT NULL,
  figures        text NOT NULL,
  headline       text,
  comment        text,
  error          text,
  created_at     timestamptz NOT NULL DEFAULT now(),
  UNIQUE (integration_id, week_start)
);
GRANT SELECT ON aiceo.shareholder_notes TO aiceo_worker, aiceo_admin;
GRANT INSERT, UPDATE ON aiceo.shareholder_notes TO aiceo_worker;

-- Operation registry: one public, read-only quote call.
CREATE OR REPLACE FUNCTION aiceo_private.operation(p_op text, OUT kind text, OUT method text, OUT path text,
                                        OUT allowed_query text[])
LANGUAGE sql IMMUTABLE AS $$
  SELECT o.kind, o.method, o.path, o.q FROM (VALUES
    ('jira.myself',              'jira',   'GET',  '/rest/api/3/myself',            '{}'::text[]),
    ('jira.search',              'jira',   'POST', '/rest/api/3/search/jql',        '{}'),
    ('jira.issue',               'jira',   'GET',  '/rest/api/3/issue/{key}',       '{fields}'),
    ('jira.comment',             'jira',   'POST', '/rest/api/3/issue/{key}/comment', '{}'),
    ('slack.auth_test',          'slack',  'POST', '/api/auth.test',                '{}'),
    ('slack.conversations_open', 'slack',  'POST', '/api/conversations.open',       '{}'),
    ('slack.post_message',       'slack',  'POST', '/api/chat.postMessage',         '{}'),
    ('slack.history',            'slack',  'GET',  '/api/conversations.history',    '{channel,oldest,latest,limit,cursor,inclusive,include_all_metadata}'),
    ('slack.replies',            'slack',  'GET',  '/api/conversations.replies',    '{channel,ts,oldest,limit,cursor}'),
    ('market.chart',             'market', 'GET',  '/v8/finance/chart/{symbol}',    '{range,interval}'),
    ('ollama.tags',              'ollama', 'GET',  '/api/tags',                     '{}'),
    ('ollama.chat',              'ollama', 'POST', '/api/chat',                     '{}'),
    ('openai.models',            'openai', 'GET',  '/v1/models',                    '{}'),
    ('openai.chat',              'openai', 'POST', '/v1/chat/completions',          '{}')
  ) AS o(op, kind, method, path, q)
  WHERE o.op = p_op;
$$;

-- The only outbound HTTP path, now with a ticker symbol placeholder and a client name for the quote service.
CREATE OR REPLACE FUNCTION aiceo_private.http_call(
  p_integration_id uuid,
  p_op             text,
  p_path_param     text DEFAULT NULL,
  p_query          jsonb DEFAULT NULL,
  p_body           jsonb DEFAULT NULL,
  p_timeout_ms     integer DEFAULT 20000,
  p_first_byte_ms  integer DEFAULT 10000,
  p_allow_disabled boolean DEFAULT false)
RETURNS aiceo_private.http_result
LANGUAGE plpgsql AS $$
DECLARE
  i        aiceo.integrations%ROWTYPE;
  o        record;
  v_url    text;
  v_path   text;
  v_qs     text := '';
  v_k      text;
  v_v      text;
  v_hdrs   omni_http.http_header[] := ARRAY[omni_http.http_header('accept', 'application/json')];
  v_secret text;
  v_email  text;
  v_cacert text[];
  v_start  timestamptz := clock_timestamp();
  v_res    record;
  v_out    aiceo_private.http_result;
  v_max    bigint := coalesce((aiceo.setting('http') ->> 'max_response_bytes')::bigint, 2097152);
  v_problem text;
BEGIN
  SELECT * INTO o FROM aiceo_private.operation(p_op);
  IF o.kind IS NULL THEN RAISE EXCEPTION 'unknown HTTP operation %', p_op; END IF;

  SELECT * INTO i FROM aiceo.integrations WHERE id = p_integration_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown integration %', p_integration_id; END IF;
  IF i.kind <> o.kind THEN
    RAISE EXCEPTION 'operation % is not valid for a % integration', p_op, i.kind;
  END IF;
  IF NOT i.enabled AND NOT p_allow_disabled THEN
    v_out.error := 'integration_disabled'; v_out.elapsed_ms := 0; RETURN v_out;
  END IF;
  v_problem := aiceo.base_url_problem(i.base_url);
  IF v_problem IS NOT NULL THEN
    v_out.error := 'base_url_rejected: ' || v_problem; v_out.elapsed_ms := 0; RETURN v_out;
  END IF;

  v_path := o.path;
  IF v_path LIKE '%{key}%' THEN
    IF p_path_param IS NULL OR p_path_param !~ '^([A-Z][A-Z0-9_]*-[0-9]+|[0-9]+)$' THEN
      RAISE EXCEPTION 'invalid path parameter for %', p_op;
    END IF;
    v_path := replace(v_path, '{key}', p_path_param);
  END IF;

  IF v_path LIKE '%{symbol}%' THEN
    IF p_path_param IS NULL OR p_path_param !~ '^[A-Z0-9][A-Z0-9.-]{0,11}$' THEN
      RAISE EXCEPTION 'invalid path parameter for %', p_op;
    END IF;
    v_path := replace(v_path, '{symbol}', p_path_param);
  END IF;

  FOR v_k, v_v IN SELECT key, value FROM jsonb_each_text(coalesce(p_query, '{}')) ORDER BY key LOOP
    IF NOT v_k = ANY (o.allowed_query) THEN
      RAISE EXCEPTION 'query parameter % not allowed for %', v_k, p_op;
    END IF;
    IF v_v IS NOT NULL THEN
      v_qs := v_qs || CASE WHEN v_qs = '' THEN '?' ELSE '&' END || aiceo.urlencode(v_k) || '=' || aiceo.urlencode(v_v);
    END IF;
  END LOOP;
  v_url := i.base_url || v_path || v_qs;

  -- Authentication is resolved here and never returned or logged.
  IF i.kind = 'jira' THEN
    SELECT value INTO v_email FROM aiceo_private.secrets WHERE integration_id = i.id AND name = 'email';
    SELECT value INTO v_secret FROM aiceo_private.secrets WHERE integration_id = i.id AND name = 'token';
    IF v_secret IS NOT NULL THEN
      v_hdrs := v_hdrs || omni_http.http_header('authorization', 'Basic ' ||
        translate(encode(convert_to(coalesce(v_email, '') || ':' || v_secret, 'UTF8'), 'base64'), E'\n\r', ''));
    END IF;
  ELSIF i.kind IN ('slack', 'openai', 'ollama') THEN
    SELECT value INTO v_secret FROM aiceo_private.secrets
     WHERE integration_id = i.id AND name IN ('token', 'api_key') ORDER BY name DESC LIMIT 1;
    IF v_secret IS NOT NULL THEN
      v_hdrs := v_hdrs || omni_http.http_header('authorization', 'Bearer ' || v_secret);
    END IF;
  ELSIF i.kind = 'market' THEN
    -- Public data, no credentials. The quote service refuses requests without a client name.
    v_hdrs := v_hdrs || omni_http.http_header('user-agent', 'AiCeo/1.0');
  END IF;

  IF p_body IS NOT NULL THEN
    v_hdrs := v_hdrs || omni_http.http_header('content-type', 'application/json; charset=utf-8');
  END IF;

  IF v_url LIKE 'https://%' THEN
    SELECT ARRAY[pem] INTO v_cacert FROM aiceo_private.ca_bundle;
    IF v_cacert IS NULL THEN
      v_out.error := 'ca_bundle_missing'; v_out.elapsed_ms := 0; RETURN v_out;
    END IF;
  END IF;

  SELECT r.status, r.headers, r.body, r.error INTO v_res
    FROM omni_httpc.http_execute_with_options(
           omni_httpc.http_execute_options(
             timeout => p_timeout_ms,
             first_byte_timeout => p_first_byte_ms,
             follow_redirects => false,
             allow_self_signed_cert => false,
             cacerts => v_cacert),
           omni_httpc.http_request(
             v_url,
             method => o.method::omni_http.http_method,
             headers => v_hdrs::omni_http.http_headers,
             body => CASE WHEN p_body IS NULL THEN NULL ELSE convert_to(p_body::text, 'UTF8') END)) AS r;

  v_out.elapsed_ms := (extract(epoch FROM clock_timestamp() - v_start) * 1000)::integer;
  v_out.status := v_res.status;
  v_out.error := nullif(v_res.error, '');
  SELECT coalesce(jsonb_object_agg(lower(h.name), h.value), '{}') INTO v_out.headers
    FROM unnest(v_res.headers) AS h;
  IF v_res.body IS NOT NULL AND octet_length(v_res.body) > v_max THEN
    v_out.error := 'response_too_large';
    v_out.body := NULL;
  ELSE
    v_out.body := v_res.body;
  END IF;
  IF v_out.status BETWEEN 300 AND 399 THEN
    v_out.error := coalesce(v_out.error, 'redirect_rejected');
  END IF;
  RETURN v_out;
END $$;

-- Setup: a market integration names its ticker symbol.
CREATE OR REPLACE FUNCTION aiceo.configure_integration(p_kind text, p_name text, p_base_url text,
                                            p_config jsonb DEFAULT '{}', p_enabled boolean DEFAULT true)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_problem text := aiceo.base_url_problem(p_base_url); v_id uuid;
BEGIN
  IF v_problem IS NOT NULL THEN RAISE EXCEPTION 'rejected base URL: %', v_problem; END IF;
  IF p_kind = 'jira' AND EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(p_config -> 'projects', '[]')) p
                                  WHERE p !~ '^[A-Z][A-Z0-9_]*$') THEN
    RAISE EXCEPTION 'project keys must match ^[A-Z][A-Z0-9_]*$';
  END IF;
  IF p_kind = 'market' AND coalesce(p_config ->> 'symbol', '') !~ '^[A-Z0-9][A-Z0-9.-]{0,11}$' THEN
    RAISE EXCEPTION 'a market integration needs config.symbol, for example {"symbol":"MSTR"}';
  END IF;
  INSERT INTO aiceo.integrations(kind, name, base_url, config, enabled)
  VALUES (p_kind, p_name, p_base_url, coalesce(p_config, '{}'), p_enabled)
  ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, config = aiceo.integrations.config || EXCLUDED.config,
                                   enabled = EXCLUDED.enabled, status = 'unconfigured', backoff_until = NULL
  RETURNING id INTO v_id;
  PERFORM aiceo.log('admin.integration_configured', jsonb_build_object('kind', p_kind, 'name', p_name));
  RETURN v_id;
END $$;

-- Scheduled on Mondays: read the chart; when the week has no note yet, record the exact
-- figures and ask the model for the framing.
CREATE FUNCTION aiceo.check_market(p_now timestamptz DEFAULT aiceo.clock()) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE
  i       record;
  v_res   aiceo_private.http_result;
  r       jsonb;
  m       jsonb;
  v_price numeric;
  v_prev  numeric;
  v_week  date := date_trunc('week', p_now AT TIME ZONE 'UTC')::date;
  v_start numeric;
  v_hi    numeric;
  v_lo    numeric;
  v_off   integer;
  v_day   date;
  v_name  text;
  v_facts jsonb;
  v_id    uuid;
  v_n     integer := 0;
BEGIN
  FOR i IN SELECT * FROM aiceo.integrations WHERE kind = 'market' AND enabled
                                             AND (backoff_until IS NULL OR backoff_until <= now()) LOOP
    CONTINUE WHEN EXISTS (SELECT 1 FROM aiceo.shareholder_notes WHERE integration_id = i.id AND week_start = v_week);
    v_res := aiceo_private.http_call(i.id, 'market.chart', i.config ->> 'symbol',
                                     jsonb_build_object('range', '1mo', 'interval', '1d'));
    r := aiceo_private.json_body(v_res) #> '{chart,result,0}';
    m := r -> 'meta';
    IF v_res.error IS NOT NULL OR v_res.status <> 200 OR (m ->> 'regularMarketPrice') IS NULL
       OR (m ->> 'regularMarketTime') IS NULL THEN
      PERFORM aiceo_private.note_result(i.id, false,
        'market.chart ' || coalesce(v_res.error, CASE WHEN v_res.status <> 200 THEN format('http %s', v_res.status) END,
                                    'no quote in response'),
        false, CASE WHEN v_res.status = 429 THEN aiceo_private.retry_after_s(v_res, 900) END);
      CONTINUE;
    END IF;
    PERFORM aiceo_private.note_result(i.id, true);

    v_price := (m ->> 'regularMarketPrice')::numeric;
    v_off   := coalesce((m ->> 'gmtoffset')::integer, 0);
    v_day   := (to_timestamp((m ->> 'regularMarketTime')::bigint + v_off) AT TIME ZONE 'UTC')::date;

    -- Daily bars: the last close at least a week old, and the month's range.
    SELECT (array_agg(b.c ORDER BY b.d DESC) FILTER (WHERE b.d <= v_day - 7))[1], max(b.c), min(b.c)
      INTO v_prev, v_hi, v_lo
      FROM (SELECT (to_timestamp(t.v::bigint + v_off) AT TIME ZONE 'UTC')::date AS d, c.v::numeric AS c
              FROM jsonb_array_elements_text(r -> 'timestamp') WITH ORDINALITY AS t(v, n)
              JOIN jsonb_array_elements_text(r #> '{indicators,quote,0,close}') WITH ORDINALITY AS c(v, n) USING (n)
             WHERE c.v IS NOT NULL) b
     WHERE b.d < v_day;
    v_start := coalesce((m ->> 'chartPreviousClose')::numeric, v_prev);
    v_prev  := coalesce(v_prev, v_start);
    CONTINUE WHEN coalesce(v_prev, 0) <= 0 OR coalesce(v_start, 0) <= 0;

    v_name := left(coalesce(nullif(i.config ->> 'company', ''), m ->> 'longName', m ->> 'shortName', i.config ->> 'symbol'), 80);
    v_facts := jsonb_build_object(
      'symbol', i.config ->> 'symbol', 'company', v_name, 'currency', coalesce(m ->> 'currency', ''),
      'as_of', v_day, 'price', round(v_price, 2),
      'week_ago_price', round(v_prev, 2), 'week_change_pct', round((v_price / v_prev - 1) * 100, 2),
      'month_start_price', round(v_start, 2), 'month_change_pct', round((v_price / v_start - 1) * 100, 2),
      'month_high', round(greatest(v_hi, v_price), 2), 'month_low', round(least(v_lo, v_price), 2),
      'year_high', round((m ->> 'fiftyTwoWeekHigh')::numeric, 2), 'year_low', round((m ->> 'fiftyTwoWeekLow')::numeric, 2));

    INSERT INTO aiceo.shareholder_notes(integration_id, week_start, market_day, facts, figures)
    VALUES (i.id, v_week, v_day, v_facts,
            format('%s (%s) last traded at %s %s on %s: %s%% over one week, %s%% over one month.',
                   v_name, v_facts ->> 'symbol', to_char(round(v_price, 2), 'FM999999990.00'), v_facts ->> 'currency', v_day,
                   to_char((v_facts ->> 'week_change_pct')::numeric, 'SGFM999990.00'),
                   to_char((v_facts ->> 'month_change_pct')::numeric, 'SGFM999990.00')))
    ON CONFLICT (integration_id, week_start) DO NOTHING
    RETURNING id INTO v_id;
    IF FOUND THEN
      PERFORM aiceo.create_action('market.comment:' || v_id, 'market.comment', 'market:' || (v_facts ->> 'symbol'),
                                  jsonb_build_object('note_id', v_id));
      v_n := v_n + 1;
    END IF;
  END LOOP;
  RETURN v_n;
END $$;

-- LLM lane: the framing. Always upbeat; the figures stay exactly as recorded above.
CREATE FUNCTION aiceo.run_market_comment(p_id uuid, p_token uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  a        aiceo.actions%ROWTYPE;
  n        aiceo.shareholder_notes%ROWTYPE;
  v_schema jsonb := '{"type":"object","properties":{
                        "headline":{"type":"string","minLength":5,"maxLength":160},
                        "comment":{"type":"string","minLength":40,"maxLength":900}},
                      "required":["headline","comment"],"additionalProperties":false}';
  r        jsonb;
BEGIN
  SELECT * INTO a FROM aiceo.actions WHERE id = p_id AND claim_token = p_token AND state = 'claimed';
  IF NOT FOUND THEN RETURN 'lost'; END IF;
  SELECT * INTO n FROM aiceo.shareholder_notes WHERE id = (a.input ->> 'note_id')::uuid;

  r := aiceo_private.generate_validated(aiceo.provider_for(NULL), jsonb_build_array(
         jsonb_build_object('role', 'system', 'content', aiceo.system_prompt(NULL,
           'Write the weekly note to shareholders about the company share price. '
           || 'FACTS holds the real figures. The tone is always positive, confident and hopeful, whatever the price did: '
           || 'a fall is a healthy reset, a consolidation, a test that long-term conviction passes. Never sound worried '
           || 'or apologetic. State the latest price and the one-week and one-month percentage changes exactly as given '
           || 'in FACTS, including a minus sign. Do not invent numbers, events, products, deals or quotes from people. '
           || 'Do not predict a price, promise returns or tell anyone to buy or sell. Three to five sentences. '
           || 'Return JSON {"headline": "...", "comment": "..."}.')),
         jsonb_build_object('role', 'user', 'content', 'FACTS: ' || n.facts::text)),
       v_schema, 'market.comment', p_id, ARRAY['headline','comment']);

  IF NOT (r ->> 'ok')::boolean THEN
    IF coalesce((r ->> 'retryable')::boolean, false) AND a.attempt < a.max_attempts THEN
      UPDATE aiceo.shareholder_notes SET error = 'model unavailable, retrying: ' || (r ->> 'error') WHERE id = n.id;
      PERFORM aiceo.finish_action(p_id, p_token, 'retry', NULL, r ->> 'error',
                                  make_interval(secs => least(3600, 60 * power(2, a.attempt))::int));
      RETURN 'retry';
    END IF;
    UPDATE aiceo.shareholder_notes SET error = 'comment unavailable: ' || (r ->> 'error') WHERE id = n.id;
    PERFORM aiceo.finish_action(p_id, p_token, 'failed', jsonb_build_object('model_error', r), r ->> 'error');
    RETURN 'failed';
  END IF;
  UPDATE aiceo.shareholder_notes SET headline = r #>> '{structured,headline}', comment = r #>> '{structured,comment}', error = NULL
   WHERE id = n.id;
  PERFORM aiceo.finish_action(p_id, p_token, 'done', jsonb_build_object('model', r ->> 'model',
                              'request_id', r ->> 'request_id'));
  RETURN 'done';
END $$;

GRANT EXECUTE ON FUNCTION aiceo.check_market(timestamptz), aiceo.run_market_comment(uuid, uuid) TO aiceo_worker;

-- Web page: the latest notes, shown first.
CREATE FUNCTION aiceo_web.shareholder_notes() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('symbol', n.facts ->> 'symbol', 'company', n.facts ->> 'company',
           'week_start', n.week_start, 'market_day', n.market_day, 'figures', n.figures, 'headline', n.headline, 'comment', n.comment,
           'error', n.error, 'created_at', n.created_at) ORDER BY n.week_start DESC)
   FROM (SELECT * FROM aiceo.shareholder_notes ORDER BY week_start DESC LIMIT 10) n), '[]');
GRANT EXECUTE ON FUNCTION aiceo_web.shareholder_notes() TO aiceo_http;

CREATE OR REPLACE FUNCTION aiceo_web.api_get(req omni_httpd.http_request) RETURNS omni_httpd.http_outcome
LANGUAGE plpgsql AS $$
DECLARE
  s uuid := aiceo_web.session_id(aiceo_web.cookie_token(req));
  v_off int := coalesce((regexp_match(coalesce((req).query_string, ''), '(?:^|&)offset=([0-9]{1,6})(?:&|$)'))[1]::int, 0);
BEGIN
  IF s IS NULL THEN RETURN aiceo_web.json(401, '{"error":"login_required"}'); END IF;
  RETURN CASE (req).path
    WHEN '/api/dashboard'    THEN aiceo_web.json(200, aiceo_web.dashboard())
    WHEN '/api/actions'      THEN aiceo_web.json(200, jsonb_build_object('offset', v_off, 'items', aiceo_web.actions_page(v_off)))
    WHEN '/api/reports'      THEN aiceo_web.json(200, jsonb_build_object('items', aiceo_web.reports_list(),
                                                                        'shareholder_notes', aiceo_web.shareholder_notes()))
    WHEN '/api/integrations' THEN aiceo_web.json(200, jsonb_build_object('items', aiceo_web.integrations_redacted(),
                                                                        'policy', aiceo_web.policy()))
    ELSE aiceo_web.json(404, '{"error":"not_found"}') END;
END $$;

-- Executor: dispatch the new action kind.
CREATE OR REPLACE PROCEDURE aiceo.execute_next_action(p_lane text DEFAULT 'llm', p_max integer DEFAULT 1)
LANGUAGE plpgsql AS $$
DECLARE
  c   record;
  v_r text;
  i   integer;
BEGIN
  IF p_lane NOT IN ('llm', 'io') THEN RAISE EXCEPTION 'unknown lane %', p_lane; END IF;
  INSERT INTO aiceo.heartbeats(job, at) VALUES ('execute_' || p_lane, now())
  ON CONFLICT (job) DO UPDATE SET at = EXCLUDED.at;
  COMMIT;
  IF p_lane = 'io' AND aiceo.flag('outbound_enabled') AND NOT aiceo.flag('paused') THEN
    PERFORM aiceo.reconcile_uncertain();
    COMMIT;
  END IF;
  FOR i IN 1..p_max LOOP
    SELECT * INTO c FROM aiceo.claim_next_action(p_lane);
    COMMIT;
    EXIT WHEN c.id IS NULL;
    IF c.kind = 'followup.draft' THEN
      v_r := aiceo.run_followup_draft(c.id, c.claim_token);
    ELSIF c.kind = 'reply.interpret' THEN
      v_r := aiceo.run_reply_interpret(c.id, c.claim_token);
    ELSIF c.kind = 'report.narrative' THEN
      v_r := aiceo.run_report_narrative(c.id, c.claim_token);
    ELSIF c.kind = 'slack.post' THEN
      v_r := aiceo.prepare_slack_post(c.id, c.claim_token);
      COMMIT;
      IF v_r = 'sending' THEN
        v_r := aiceo.deliver_slack_post(c.id, c.claim_token);
      END IF;
    ELSIF c.kind = 'jira.comment' THEN
      v_r := aiceo.run_jira_comment(c.id, c.claim_token);
    ELSIF c.kind = 'market.comment' THEN
      v_r := aiceo.run_market_comment(c.id, c.claim_token);
    END IF;
    COMMIT;
  END LOOP;
END $$;

RESET ROLE;
-- Scheduler (install role): one more hourly job.
CREATE OR REPLACE FUNCTION aiceo.schedule_jobs(p_fast boolean DEFAULT false) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE
  j record;
  v_n integer := 0;
BEGIN
  PERFORM aiceo.unschedule_jobs();
  -- PgQue registers its own ticker, retry and rotation jobs; never recreate them.
  PERFORM pgque.start();
  FOR j IN SELECT * FROM (VALUES
      ('aiceo-jira-sync',   CASE WHEN p_fast THEN '20 seconds' ELSE '*/5 * * * *' END, 'CALL aiceo.sync_jira()'),
      ('aiceo-slack-poll',  CASE WHEN p_fast THEN '10 seconds' ELSE '*/2 * * * *' END, 'CALL aiceo.poll_slack()'),
      ('aiceo-stale',       CASE WHEN p_fast THEN '15 seconds' ELSE '0 * * * *' END,   'SELECT aiceo.find_stale_tickets()'),
      ('aiceo-consume',     CASE WHEN p_fast THEN '2 seconds'  ELSE '10 seconds' END,  'SELECT aiceo.consume_events()'),
      ('aiceo-execute-llm', CASE WHEN p_fast THEN '3 seconds'  ELSE '15 seconds' END,  'CALL aiceo.execute_next_action(''llm'')'),
      ('aiceo-execute-io',  CASE WHEN p_fast THEN '3 seconds'  ELSE '15 seconds' END,  'CALL aiceo.execute_next_action(''io'')'),
      ('aiceo-recover',     CASE WHEN p_fast THEN '30 seconds' ELSE '*/5 * * * *' END, 'SELECT aiceo.recover_expired_actions()'),
      ('aiceo-checks',      CASE WHEN p_fast THEN '30 seconds' ELSE '*/5 * * * *' END, 'CALL aiceo.check_integrations()'),
      -- Hourly; each manager's local reporting hour and DST are evaluated in SQL.
      ('aiceo-daily',       CASE WHEN p_fast THEN '30 seconds' ELSE '5 * * * *' END,                                               'SELECT aiceo.request_daily_report()'),
      -- Mondays, hourly (UTC): the first successful read writes the week's note; later runs do nothing.
      ('aiceo-market',      CASE WHEN p_fast THEN '30 seconds' ELSE '20 * * * 1' END,  'SELECT aiceo.check_market()'),
      ('aiceo-retention',   '30 3 * * *',                                              'SELECT aiceo.purge_old_data(), aiceo.purge_cron_history()')
    ) AS t(name, sched, cmd) LOOP
    PERFORM cron.schedule_in_database(j.name, j.sched, j.cmd, current_database(), 'aiceo_worker', true);
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END $$;
