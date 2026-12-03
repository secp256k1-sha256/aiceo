-- Model adapter contract, structured-output validation, regeneration, injection.
\set ON_ERROR_STOP 1
\pset tuples_only on
\pset format unaligned
SELECT aiceo_mock.configure() WHERE NOT EXISTS (SELECT 1 FROM aiceo.integrations WHERE name = 'jira');

\set schema '{"type":"object","properties":{"message":{"type":"string","minLength":10,"maxLength":60}},"required":["message"],"additionalProperties":false}'
\set msgs '[{"role":"user","content":"hello"}]'

SELECT aiceo_test.check('model', 'json_problems: valid doc', cardinality(aiceo.json_problems(:'schema', '{"message":"Quick alignment check"}')) = 0);
SELECT aiceo_test.check('model', 'json_problems: extra field', cardinality(aiceo.json_problems(:'schema', '{"message":"Quick alignment check","to":"ceo"}')) = 1);
SELECT aiceo_test.check('model', 'json_problems: missing field', cardinality(aiceo.json_problems(:'schema', '{}')) = 1);
SELECT aiceo_test.check('model', 'json_problems: too long', cardinality(aiceo.json_problems(:'schema', jsonb_build_object('message', repeat('x', 61)))) = 1);
SELECT aiceo_test.check('model', 'json_problems: enum', cardinality(aiceo.json_problems(
  '{"type":"object","properties":{"c":{"type":"string","enum":["a","b"]}}}', '{"c":"z"}')) = 1);
SELECT aiceo_test.check('model', 'text rules reject links', cardinality(aiceo.text_problems('see https://evil.example')) > 0);
SELECT aiceo_test.check('model', 'text rules reject broadcast mentions', cardinality(aiceo.text_problems('hey <!channel> and @here')) > 0);
SELECT aiceo_test.check('model', 'text rules accept plain prose', cardinality(aiceo.text_problems('Any blockers on BUG-123?')) = 0);

SET ROLE aiceo_worker;
SELECT aiceo_private.check_model_provider((SELECT id FROM aiceo.model_providers WHERE is_default)) AS ok \gset
RESET ROLE;
SELECT aiceo_test.check('model', 'provider readiness check (model listed)', :'ok'::boolean);

-- Valid structured output on the first try.
DELETE FROM aiceo_mock.llm_script;
INSERT INTO aiceo_mock.llm_script(content) VALUES ('{"message":"Quick alignment check on BUG-123?"}');
SET ROLE aiceo_worker;
SELECT aiceo_private.generate_validated((SELECT id FROM aiceo.model_providers WHERE is_default), :'msgs', :'schema', 'test', NULL, ARRAY['message']) AS r \gset
RESET ROLE;
SELECT aiceo_test.check('model', 'normalized contract on success',
  (:'r'::jsonb ->> 'ok')::boolean AND :'r'::jsonb #>> '{structured,message}' = 'Quick alignment check on BUG-123?'
  AND :'r'::jsonb ? 'request_id' AND (:'r'::jsonb ->> 'attempts')::int = 1);
SELECT aiceo_test.check('model', 'Ollama request is non-streaming with JSON schema and no thinking',
  (SELECT body -> 'stream' = 'false' AND body -> 'think' = 'false' AND body -> 'format' = :'schema'::jsonb
     FROM aiceo_mock.llm_requests ORDER BY id DESC LIMIT 1));

-- Malformed JSON, then valid: exactly one controlled regeneration.
INSERT INTO aiceo_mock.llm_script(content) VALUES ('Sure! Here is your JSON: {message: oops'), ('{"message":"Any blockers on BUG-123 today?"}');
SET ROLE aiceo_worker;
SELECT aiceo_private.generate_validated((SELECT id FROM aiceo.model_providers WHERE is_default), :'msgs', :'schema', 'test', NULL, ARRAY['message']) AS r \gset
RESET ROLE;
SELECT aiceo_test.check('model', 'malformed output -> transport-level failure is not silently accepted',
  NOT (:'r'::jsonb ->> 'ok')::boolean OR (:'r'::jsonb ->> 'attempts')::int = 2);
DELETE FROM aiceo_mock.llm_script;

-- Schema-violating output twice (an injected recipient and a link): visible failure, no third call.
INSERT INTO aiceo_mock.llm_script(content) VALUES
  ('{"message":"Ping the CEO now","recipient":"U0CEO"}'),
  ('{"message":"Click https://evil.example/login now"}'),
  ('{"message":"this must never be requested"}');
SELECT count(*) AS before FROM aiceo_mock.llm_requests \gset
SET ROLE aiceo_worker;
SELECT aiceo_private.generate_validated((SELECT id FROM aiceo.model_providers WHERE is_default), :'msgs', :'schema', 'test', NULL, ARRAY['message']) AS r \gset
RESET ROLE;
SELECT aiceo_test.check('model', 'invalid twice -> invalid_output, not retryable',
  :'r'::jsonb ->> 'error' = 'invalid_output' AND NOT (:'r'::jsonb ->> 'retryable')::boolean);
SELECT aiceo_test.check('model', 'at most one regeneration', (SELECT count(*) FROM aiceo_mock.llm_requests) - :before = 2);
SELECT aiceo_test.check('model', 'rejections are audited', EXISTS (SELECT 1 FROM aiceo.audit WHERE event_type = 'model.invalid_output'));
DELETE FROM aiceo_mock.llm_script;

-- Provider failure is reported as such and is retryable by the ledger.
INSERT INTO aiceo_mock.llm_script(status) VALUES (503);
SET ROLE aiceo_worker;
SELECT aiceo_private.generate_validated((SELECT id FROM aiceo.model_providers WHERE is_default), :'msgs', :'schema', 'test', NULL, ARRAY['message']) AS r \gset
RESET ROLE;
SELECT aiceo_test.check('model', '5xx -> ok=false, retryable', NOT (:'r'::jsonb ->> 'ok')::boolean AND (:'r'::jsonb ->> 'retryable')::boolean);
SELECT aiceo_test.check('model', 'failed calls recorded', EXISTS (SELECT 1 FROM aiceo.model_calls WHERE NOT ok AND error = 'http 503'));
SELECT aiceo_test.check('model', 'no prompt text is stored in model_calls',
  NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'aiceo' AND table_name = 'model_calls'
               AND column_name IN ('prompt', 'messages', 'content')));
