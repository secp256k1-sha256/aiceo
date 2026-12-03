-- 0004: model adapters (Ollama, OpenAI-compatible) and structured-output validation.
SET LOCAL ROLE aiceo_owner;

-- Validate a JSON document against the small JSON-Schema subset we emit:
-- type (string or array incl. "null"), properties, required,
-- additionalProperties=false, enum, maxLength, minLength. Returns problems.
CREATE FUNCTION aiceo.json_problems(p_schema jsonb, p_doc jsonb, p_path text DEFAULT '$')
RETURNS text[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  v_types text[];
  v_type  text := jsonb_typeof(p_doc);
  v_out   text[] := '{}';
  k       text;
BEGIN
  IF p_schema ? 'type' THEN
    v_types := CASE jsonb_typeof(p_schema -> 'type')
                 WHEN 'array' THEN ARRAY(SELECT jsonb_array_elements_text(p_schema -> 'type'))
                 ELSE ARRAY[p_schema ->> 'type'] END;
    IF v_type = 'number' AND 'integer' = ANY (v_types) AND (p_doc #>> '{}')::numeric % 1 = 0 THEN
      v_type := 'integer';
    END IF;
    IF NOT v_type = ANY (v_types) THEN
      RETURN ARRAY[format('%s: expected %s, got %s', p_path, array_to_string(v_types, '|'), v_type)];
    END IF;
  END IF;
  IF p_schema ? 'enum' AND v_type <> 'null' AND NOT (p_schema -> 'enum') @> jsonb_build_array(p_doc) THEN
    v_out := v_out || format('%s: value not in enum', p_path);
  END IF;
  IF v_type = 'string' THEN
    IF p_schema ? 'maxLength' AND char_length(p_doc #>> '{}') > (p_schema ->> 'maxLength')::int THEN
      v_out := v_out || format('%s: longer than %s', p_path, p_schema ->> 'maxLength');
    END IF;
    IF p_schema ? 'minLength' AND char_length(p_doc #>> '{}') < (p_schema ->> 'minLength')::int THEN
      v_out := v_out || format('%s: shorter than %s', p_path, p_schema ->> 'minLength');
    END IF;
  ELSIF v_type = 'object' THEN
    FOR k IN SELECT jsonb_array_elements_text(coalesce(p_schema -> 'required', '[]')) LOOP
      IF NOT p_doc ? k THEN v_out := v_out || format('%s.%s: required', p_path, k); END IF;
    END LOOP;
    FOR k IN SELECT jsonb_object_keys(p_doc) LOOP
      IF p_schema -> 'properties' ? k THEN
        v_out := v_out || aiceo.json_problems(p_schema -> 'properties' -> k, p_doc -> k, p_path || '.' || k);
      ELSIF (p_schema -> 'additionalProperties') = 'false'::jsonb THEN
        v_out := v_out || format('%s.%s: not allowed', p_path, k);
      END IF;
    END LOOP;
  END IF;
  RETURN v_out;
END $$;

-- Content rules applied to any model-written text that may reach people:
-- no links, no Slack mention/broadcast markup, no HTML.
CREATE FUNCTION aiceo.text_problems(p_text text) RETURNS text[] LANGUAGE sql IMMUTABLE
RETURN array_remove(ARRAY[
  CASE WHEN p_text ~* '(https?://|www\.|ftp://|mailto:)' THEN 'contains a link' END,
  CASE WHEN p_text ~ '<[!@#]' OR p_text ~* '@(channel|here|everyone)\M' THEN 'contains mention markup' END,
  CASE WHEN p_text ~ '<[a-zA-Z/][^>]*>' THEN 'contains markup' END
], NULL);

-- Normalized contract:
-- {ok, text, structured, model, usage, request_id, latency_ms, error}
CREATE FUNCTION aiceo_private.generate(p_provider_id uuid, p_messages jsonb, p_output_schema jsonb,
                                       p_purpose text DEFAULT 'generate', p_action_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  p        aiceo.model_providers%ROWTYPE;
  v_req    jsonb;
  v_res    aiceo_private.http_result;
  v_json   jsonb;
  v_text   text;
  v_struct jsonb;
  v_usage  jsonb := '{}';
  v_rid    uuid := gen_random_uuid();
  v_err    text;
BEGIN
  SELECT * INTO p FROM aiceo.model_providers WHERE id = p_provider_id AND enabled;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'provider_unavailable', 'request_id', v_rid);
  END IF;

  -- Static dispatch on provider kind; never dynamic SQL from configuration.
  IF p.kind = 'ollama' THEN
    v_req := jsonb_build_object(
      'model', p.model, 'stream', false, 'think', false, 'messages', p_messages,
      'options', jsonb_build_object('temperature', p.temperature, 'num_predict', p.max_output_tokens, 'num_ctx', 4096),
      'keep_alive', '30m');
    IF p_output_schema IS NOT NULL THEN v_req := v_req || jsonb_build_object('format', p_output_schema); END IF;
    v_res := aiceo_private.http_call(p.integration_id, 'ollama.chat', NULL, NULL, v_req,
                                     p.timeout_ms, p.first_byte_timeout_ms);
  ELSIF p.kind = 'openai' THEN
    v_req := jsonb_build_object(
      'model', p.model, 'messages', p_messages, 'temperature', p.temperature, 'max_tokens', p.max_output_tokens);
    IF p_output_schema IS NOT NULL THEN
      v_req := v_req || jsonb_build_object('response_format', jsonb_build_object(
        'type', 'json_schema',
        'json_schema', jsonb_build_object('name', 'aiceo_output', 'strict', true, 'schema', p_output_schema)));
    END IF;
    v_res := aiceo_private.http_call(p.integration_id, 'openai.chat', NULL, NULL, v_req,
                                     p.timeout_ms, p.first_byte_timeout_ms);
  ELSE
    RAISE EXCEPTION 'unsupported provider kind %', p.kind;
  END IF;

  v_json := aiceo_private.json_body(v_res);
  IF v_res.error IS NOT NULL THEN
    v_err := 'transport: ' || v_res.error;
  ELSIF v_res.status <> 200 THEN
    v_err := format('http %s', v_res.status);
  ELSIF v_json IS NULL THEN
    v_err := 'response is not JSON';
  ELSIF p.kind = 'ollama' THEN
    v_text := v_json #>> '{message,content}';
    v_usage := jsonb_build_object('prompt_tokens', v_json -> 'prompt_eval_count', 'completion_tokens', v_json -> 'eval_count');
  ELSE
    v_text := v_json #>> '{choices,0,message,content}';
    v_usage := jsonb_build_object('prompt_tokens', v_json #> '{usage,prompt_tokens}',
                                  'completion_tokens', v_json #> '{usage,completion_tokens}');
  END IF;

  IF v_err IS NULL AND v_text IS NULL THEN v_err := 'response has no message content'; END IF;
  IF v_err IS NULL AND p_output_schema IS NOT NULL THEN
    BEGIN
      v_struct := v_text::jsonb;
    EXCEPTION WHEN others THEN
      v_err := 'model output is not valid JSON';
    END;
  END IF;

  INSERT INTO aiceo.model_calls(provider_id, action_id, purpose, ok, error, latency_ms,
                                prompt_tokens, completion_tokens, request_id)
  VALUES (p.id, p_action_id, p_purpose, v_err IS NULL, v_err, v_res.elapsed_ms,
          (v_usage ->> 'prompt_tokens')::int, (v_usage ->> 'completion_tokens')::int, v_rid);

  IF v_err IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', v_err, 'model', p.model, 'request_id', v_rid,
                              'latency_ms', v_res.elapsed_ms, 'retryable',
                              (v_res.error IS NOT NULL OR coalesce(v_res.status, 0) >= 500 OR v_res.status = 429));
  END IF;
  RETURN jsonb_build_object('ok', true, 'text', left(v_text, 8000), 'structured', v_struct, 'model', p.model,
                            'usage', v_usage, 'request_id', v_rid, 'latency_ms', v_res.elapsed_ms);
END $$;

-- Generate and validate structured output; at most one controlled regeneration.
CREATE FUNCTION aiceo_private.generate_validated(p_provider_id uuid, p_messages jsonb, p_schema jsonb,
                                                 p_purpose text, p_action_id uuid,
                                                 p_text_fields text[] DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  r        jsonb;
  v_probs  text[];
  f        text;
  v_try    int;
  v_msgs   jsonb := p_messages;
BEGIN
  FOR v_try IN 1..2 LOOP
    r := aiceo_private.generate(p_provider_id, v_msgs, p_schema, p_purpose, p_action_id);
    IF NOT (r ->> 'ok')::boolean THEN
      -- Transport/provider failures are not regenerated here; the ledger retries them.
      RETURN r || jsonb_build_object('attempts', v_try);
    END IF;
    v_probs := aiceo.json_problems(p_schema, r -> 'structured');
    FOREACH f IN ARRAY p_text_fields LOOP
      IF jsonb_typeof(r -> 'structured' -> f) = 'string' THEN
        v_probs := v_probs || aiceo.text_problems(r -> 'structured' ->> f);
      END IF;
    END LOOP;
    IF cardinality(v_probs) = 0 THEN
      RETURN r || jsonb_build_object('attempts', v_try);
    END IF;
    PERFORM aiceo.log('model.invalid_output',
      jsonb_build_object('purpose', p_purpose, 'action_id', p_action_id, 'attempt', v_try,
                         'problems', to_jsonb(v_probs)), 'warning');
    v_msgs := p_messages || jsonb_build_array(jsonb_build_object('role', 'user', 'content',
      'Your previous answer was rejected by validation: ' || array_to_string(v_probs, '; ') ||
      '. Return only JSON matching the schema. Do not include links or mentions.'));
  END LOOP;
  RETURN jsonb_build_object('ok', false, 'error', 'invalid_output', 'problems', to_jsonb(v_probs),
                            'retryable', false, 'attempts', 2);
END $$;

-- Provider readiness: the configured model must be listed by the provider.
CREATE FUNCTION aiceo_private.check_model_provider(p_provider_id uuid) RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE
  p     aiceo.model_providers%ROWTYPE;
  v_res aiceo_private.http_result;
  v_j   jsonb;
  v_ok  boolean := false;
  v_err text;
BEGIN
  SELECT * INTO p FROM aiceo.model_providers WHERE id = p_provider_id;
  IF p.kind = 'ollama' THEN
    v_res := aiceo_private.http_call(p.integration_id, 'ollama.tags', NULL, NULL, NULL, 10000, 5000, true);
    v_j := aiceo_private.json_body(v_res);
    v_ok := v_res.status = 200 AND EXISTS (
      SELECT 1 FROM jsonb_array_elements(coalesce(v_j -> 'models', '[]')) m
       WHERE m ->> 'name' = p.model OR m ->> 'model' = p.model
          OR m ->> 'name' = p.model || ':latest');
  ELSE
    v_res := aiceo_private.http_call(p.integration_id, 'openai.models', NULL, NULL, NULL, 10000, 5000, true);
    v_j := aiceo_private.json_body(v_res);
    v_ok := v_res.status = 200 AND EXISTS (
      SELECT 1 FROM jsonb_array_elements(coalesce(v_j -> 'data', '[]')) m WHERE m ->> 'id' = p.model);
  END IF;
  v_err := CASE WHEN v_ok THEN NULL
                WHEN v_res.error IS NOT NULL THEN v_res.error
                WHEN v_res.status = 200 THEN format('model %s not available at provider', p.model)
                ELSE format('http %s', v_res.status) END;
  UPDATE aiceo.model_providers SET last_check_ok = v_ok, last_check_at = now(), last_error = v_err
   WHERE id = p.id;
  PERFORM aiceo_private.note_result(p.integration_id, v_ok, v_err, coalesce(v_res.status IN (401, 403), false));
  RETURN v_ok;
END $$;

GRANT EXECUTE ON FUNCTION aiceo.json_problems(jsonb, jsonb, text), aiceo.text_problems(text) TO aiceo_worker, aiceo_admin;
GRANT EXECUTE ON FUNCTION aiceo_private.generate(uuid, jsonb, jsonb, text, uuid),
  aiceo_private.generate_validated(uuid, jsonb, jsonb, text, uuid, text[]),
  aiceo_private.check_model_provider(uuid) TO aiceo_worker;
