-- 0003: the only outbound HTTP path. Enumerated operations, server-side URLs.
SET LOCAL ROLE aiceo_owner;

CREATE TYPE aiceo_private.http_result AS (
  status     integer,
  headers    jsonb,
  body       bytea,
  error      text,
  elapsed_ms integer
);

CREATE FUNCTION aiceo.urlencode(p text) RETURNS text LANGUAGE sql IMMUTABLE STRICT
RETURN (
  SELECT coalesce(string_agg(
           CASE WHEN b BETWEEN 48 AND 57 OR b BETWEEN 65 AND 90 OR b BETWEEN 97 AND 122
                     OR b IN (45, 46, 95, 126)
                THEN chr(b)
                ELSE '%' || upper(lpad(to_hex(b), 2, '0')) END, '' ORDER BY i), '')
  FROM (SELECT i, get_byte(convert_to(p, 'UTF8'), i) AS b
          FROM generate_series(0, octet_length(convert_to(p, 'UTF8')) - 1) AS i) x);

-- Approved base URL shape: scheme, host, optional port and path prefix only.
CREATE FUNCTION aiceo.base_url_problem(p_url text) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE m text[]; v_insecure jsonb;
BEGIN
  m := regexp_match(p_url, '^(https?)://([a-z0-9]([a-z0-9.-]*[a-z0-9])?)(:[0-9]{1,5})?(/[A-Za-z0-9._~-]+)*$');
  IF m IS NULL THEN
    RETURN 'base URL must be scheme://host[:port][/prefix] without credentials, query, fragment or trailing slash';
  END IF;
  IF p_url ~ '/\.\.?(/|$)' THEN RETURN 'dot path segments are not allowed'; END IF;
  IF m[1] = 'http' THEN
    v_insecure := coalesce(aiceo.setting('http') -> 'insecure_hosts', '[]');
    IF NOT v_insecure ? m[2] THEN
      RETURN format('plain http is only allowed for hosts listed in settings.http.insecure_hosts (got %s)', m[2]);
    END IF;
  END IF;
  RETURN NULL;
END $$;

-- Operation registry: (integration kind, method, path). Static, never data-driven.
CREATE FUNCTION aiceo_private.operation(p_op text, OUT kind text, OUT method text, OUT path text,
                                        OUT allowed_query text[])
LANGUAGE sql IMMUTABLE AS $$
  SELECT o.kind, o.method, o.path, o.q FROM (VALUES
    ('jira.myself',              'jira',   'GET',  '/rest/api/3/myself',            '{}'::text[]),
    ('jira.search',              'jira',   'POST', '/rest/api/3/search/jql',        '{}'),
    ('jira.issue',               'jira',   'GET',  '/rest/api/3/issue/{key}',       '{fields}'),
    ('slack.auth_test',          'slack',  'POST', '/api/auth.test',                '{}'),
    ('slack.conversations_open', 'slack',  'POST', '/api/conversations.open',       '{}'),
    ('slack.post_message',       'slack',  'POST', '/api/chat.postMessage',         '{}'),
    ('slack.history',            'slack',  'GET',  '/api/conversations.history',    '{channel,oldest,latest,limit,cursor,inclusive,include_all_metadata}'),
    ('slack.replies',            'slack',  'GET',  '/api/conversations.replies',    '{channel,ts,oldest,limit,cursor}'),
    ('ollama.tags',              'ollama', 'GET',  '/api/tags',                     '{}'),
    ('ollama.chat',              'ollama', 'POST', '/api/chat',                     '{}'),
    ('openai.models',            'openai', 'GET',  '/v1/models',                    '{}'),
    ('openai.chat',              'openai', 'POST', '/v1/chat/completions',          '{}')
  ) AS o(op, kind, method, path, q)
  WHERE o.op = p_op;
$$;

CREATE FUNCTION aiceo_private.header(p_res aiceo_private.http_result, p_name text) RETURNS text
LANGUAGE sql IMMUTABLE RETURN (p_res).headers ->> lower(p_name);

-- Parse a response body as JSON; NULL when absent or not JSON.
CREATE FUNCTION aiceo_private.json_body(p_res aiceo_private.http_result) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  IF (p_res).body IS NULL THEN RETURN NULL; END IF;
  RETURN convert_from((p_res).body, 'UTF8')::jsonb;
EXCEPTION WHEN others THEN
  RETURN NULL;
END $$;

-- Seconds to wait from a Retry-After header (seconds form), bounded.
CREATE FUNCTION aiceo_private.retry_after_s(p_res aiceo_private.http_result, p_default integer DEFAULT 60)
RETURNS integer LANGUAGE sql IMMUTABLE
RETURN least(3600, greatest(1, coalesce(
  CASE WHEN aiceo_private.header(p_res, 'retry-after') ~ '^\s*[0-9]{1,6}\s*$'
       THEN trim(aiceo_private.header(p_res, 'retry-after'))::integer END, p_default)));

CREATE FUNCTION aiceo_private.http_call(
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

-- Record integration health without exposing request details.
CREATE FUNCTION aiceo_private.note_result(p_integration_id uuid, p_ok boolean, p_error text DEFAULT NULL,
                                          p_auth_failed boolean DEFAULT false, p_backoff_s integer DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok THEN
    UPDATE aiceo.integrations
       SET last_success_at = now(), status = 'ok', backoff_until = NULL
     WHERE id = p_integration_id;
  ELSE
    UPDATE aiceo.integrations
       SET last_error = left(p_error, 500), last_error_at = now(),
           status = CASE WHEN p_auth_failed THEN 'auth_failed' ELSE 'degraded' END,
           enabled = CASE WHEN p_auth_failed THEN false ELSE enabled END,
           backoff_until = CASE WHEN p_backoff_s IS NOT NULL THEN now() + make_interval(secs => p_backoff_s)
                                ELSE backoff_until END
     WHERE id = p_integration_id;
    IF p_auth_failed THEN
      PERFORM aiceo.log('integration.auth_failed',
        jsonb_build_object('integration_id', p_integration_id, 'error', left(p_error, 200)), 'alert');
    END IF;
  END IF;
END $$;

GRANT EXECUTE ON FUNCTION aiceo.urlencode(text), aiceo.base_url_problem(text) TO aiceo_worker, aiceo_admin;
GRANT EXECUTE ON FUNCTION aiceo_private.operation(text), aiceo_private.header(aiceo_private.http_result, text),
  aiceo_private.json_body(aiceo_private.http_result), aiceo_private.retry_after_s(aiceo_private.http_result, integer),
  aiceo_private.http_call(uuid, text, text, jsonb, jsonb, integer, integer, boolean),
  aiceo_private.note_result(uuid, boolean, text, boolean, integer) TO aiceo_worker;
