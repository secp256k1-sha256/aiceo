-- Install contract, migrations and privilege boundaries.
\set ON_ERROR_STOP 1
\pset tuples_only on
\pset format unaligned

SELECT aiceo_test.check('install', 'all 12 migrations recorded', count(*) = 12) FROM aiceo.migrations;
SELECT aiceo_test.check('install', 'checksum drift fails closed',
  aiceo_test.raises($$SELECT aiceo.migration_decision('0001_schema', 'deadbeef')$$));
SELECT aiceo_test.check('install', 'PgQue pinned version', pgque.version() = '0.2.2');
SELECT aiceo_test.check('install', 'extensions present',
  (SELECT count(*) FROM pg_extension WHERE extname IN ('omni','omni_httpd','omni_httpc','pg_cron','pgcrypto')) = 5);
SELECT aiceo_test.check('install', 'assets loaded', count(*) = 3) FROM aiceo.assets;
SELECT aiceo_test.check('install', 'prompts loaded', count(*) >= 2) FROM aiceo.prompts;
SELECT aiceo_test.check('install', 'outbound disabled by default', NOT aiceo.flag('outbound_enabled'));
SELECT aiceo_test.check('install', 'no AiCeo cron job runs as a privileged role',
  NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname LIKE 'aiceo-%' AND username <> 'aiceo_worker'));
SELECT aiceo_test.check('install', 'PgQue ticker scheduled by upstream start()',
  EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'pgque_ticker' AND active));
SELECT aiceo_test.check('install', 'setup token stored only as a hash',
  NOT EXISTS (SELECT 1 FROM aiceo_private.auth_tokens WHERE length(token_hash) <> 32));
SELECT aiceo_test.check('install', 'listener bound to loopback',
  (SELECT bool_and(address = '127.0.0.1'::inet) FROM omni_httpd.listeners));

-- HTTP role: no tables, no secrets, no outbound HTTP, no queue.
SET ROLE aiceo_http;
SELECT aiceo_test.check('security', 'http cannot read secrets',
  aiceo_test.raises('SELECT * FROM aiceo_private.secrets'));
SELECT aiceo_test.check('security', 'http cannot read auth tokens',
  aiceo_test.raises('SELECT * FROM aiceo_private.auth_tokens'));
SELECT aiceo_test.check('security', 'http cannot read domain tables',
  aiceo_test.raises('SELECT * FROM aiceo.tickets'));
SELECT aiceo_test.check('security', 'http cannot call omni_httpc',
  aiceo_test.raises($$SELECT * FROM omni_httpc.http_execute(omni_httpc.http_request('http://127.0.0.1:8080/healthz'))$$));
SELECT aiceo_test.check('security', 'http cannot call the transport wrapper',
  aiceo_test.raises($$SELECT aiceo_private.http_call(gen_random_uuid(), 'jira.myself')$$));
SELECT aiceo_test.check('security', 'http cannot send to the queue',
  aiceo_test.raises($$SELECT pgque.send('aiceo_events', '{}'::jsonb)$$));
SELECT aiceo_test.check('security', 'http cannot receive from the queue',
  aiceo_test.raises($$SELECT * FROM pgque.receive('aiceo_events', 'management', 10)$$));
SELECT aiceo_test.check('security', 'http cannot change settings',
  aiceo_test.raises($$UPDATE aiceo.settings SET value = 'true' WHERE key = 'outbound_enabled'$$));
SELECT aiceo_test.check('security', 'http cannot call admin functions',
  aiceo_test.raises($$SELECT aiceo.resume('x')$$));
SELECT aiceo_test.check('security', 'http cannot proxy',
  aiceo_test.raises($$SELECT omni_httpd.http_proxy('http://169.254.169.254/')$$));
RESET ROLE;

-- Worker: may read secrets, but not authentication material, and cannot edit audit.
SET ROLE aiceo_worker;
SELECT aiceo_test.check('security', 'worker cannot read auth tokens',
  aiceo_test.raises('SELECT * FROM aiceo_private.auth_tokens'));
SELECT aiceo_test.check('security', 'audit is append-only for the worker',
  aiceo_test.raises('DELETE FROM aiceo.audit') AND aiceo_test.raises($$UPDATE aiceo.audit SET detail = '{}'$$));
SELECT aiceo_test.check('security', 'worker cannot write secrets',
  aiceo_test.raises($$INSERT INTO aiceo_private.secrets VALUES (gen_random_uuid(), 'token', 'x')$$));
SELECT aiceo_test.check('security', 'worker cannot flip the kill switch directly via admin API',
  aiceo_test.raises($$SELECT aiceo.resume('worker')$$));
RESET ROLE;

-- Transport allowlist: base URLs, operations, parameters.
SELECT aiceo_test.check('http', 'rejects credentials in URL', aiceo.base_url_problem('https://user:pw@example.com') IS NOT NULL);
SELECT aiceo_test.check('http', 'rejects query strings', aiceo.base_url_problem('https://example.com/a?x=1') IS NOT NULL);
SELECT aiceo_test.check('http', 'rejects plain http to unlisted hosts', aiceo.base_url_problem('http://169.254.169.254') IS NOT NULL);
SELECT aiceo_test.check('http', 'rejects dot segments', aiceo.base_url_problem('https://example.com/a/..') IS NOT NULL);
SELECT aiceo_test.check('http', 'accepts https site', aiceo.base_url_problem('https://acme.atlassian.net') IS NULL);
SELECT aiceo_test.check('http', 'unknown operation rejected',
  aiceo_test.raises($$SELECT aiceo_private.http_call((SELECT id FROM aiceo.integrations LIMIT 1), 'jira.delete_everything')$$));
SELECT aiceo_test.check('http', 'urlencode', aiceo.urlencode('a b&c=d/é') = 'a%20b%26c%3Dd%2F%C3%A9');
