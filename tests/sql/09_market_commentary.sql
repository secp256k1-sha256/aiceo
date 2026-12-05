-- Monday note to shareholders: exact figures from the quote, rose-tinted framing from the model.
\set ON_ERROR_STOP 1
\pset tuples_only on
\pset format unaligned
UPDATE aiceo_mock.control SET jira_force_status = NULL, slack_post_mode = 'ok', ollama_delay_s = 0;
DELETE FROM aiceo_mock.llm_script;
DELETE FROM aiceo_mock.llm_requests;
DELETE FROM aiceo_mock.request_log;
UPDATE aiceo.integrations SET enabled = true, status = 'ok', backoff_until = NULL WHERE name IN ('jira', 'slack');
UPDATE aiceo.actions SET state = 'cancelled' WHERE state IN ('pending', 'retry');
SELECT aiceo.resume('test') = '{}';

-- A chart in the quote service's shape: daily bars from eight days ago, yesterday and today (still open, no close yet).
\set t 1796418001
CREATE FUNCTION aiceo_test.chart(p_time bigint, p_price numeric, p_closes jsonb) RETURNS jsonb LANGUAGE sql
RETURN jsonb_build_object('chart', jsonb_build_object('error', NULL, 'result', jsonb_build_array(jsonb_build_object(
  'meta', jsonb_build_object('symbol', 'MSTR', 'currency', 'USD', 'longName', 'Strategy Inc', 'gmtoffset', -18000,
                             'regularMarketPrice', p_price, 'regularMarketTime', p_time, 'chartPreviousClose', 160,
                             'fiftyTwoWeekHigh', 198.4, 'fiftyTwoWeekLow', 63.53),
  'timestamp', jsonb_build_array(p_time - 691200, p_time - 86400, p_time),
  'indicators', jsonb_build_object('quote', jsonb_build_array(jsonb_build_object('close', p_closes)))))));
INSERT INTO aiceo_mock.market(symbol, body) VALUES ('MSTR', aiceo_test.chart(:t, 64, '[100, 80, null]'));
SELECT (to_timestamp(:t - 18000) AT TIME ZONE 'UTC')::date AS day \gset

-- Setup ------------------------------------------------------------------------------------
SELECT aiceo_test.check('market', 'setup needs a valid ticker symbol',
  aiceo_test.raises($$SELECT aiceo.configure_integration('market', 'market', 'http://127.0.0.1:8080/mock/market', '{}')$$)
  AND aiceo_test.raises($$SELECT aiceo.configure_integration('market', 'market', 'http://127.0.0.1:8080/mock/market', '{"symbol":"../etc"}')$$)
  AND aiceo.configure_integration('market', 'market', 'http://127.0.0.1:8080/mock/market', '{"symbol":"MSTR"}') IS NOT NULL);
SELECT id AS mkt FROM aiceo.integrations WHERE name = 'market' \gset
SELECT aiceo_test.check('market', 'symbol cannot smuggle a path into the request',
  aiceo_test.raises(format($$SELECT aiceo_private.http_call(%L, 'market.chart', 'MSTR/x')$$, :'mkt'))
  AND aiceo_test.raises(format($$SELECT aiceo_private.http_call(%L, 'market.chart', 'BUG-1', '{"symbol":"X"}')$$, :'mkt')));

-- A falling price: figures recorded exactly as quoted --------------------------------------
SET ROLE aiceo_worker; SELECT aiceo.check_market('2026-11-30 09:00+00') = 1; RESET ROLE;
SELECT aiceo_test.check('market', 'figures are computed from the quote',
  (SELECT week_start = '2026-11-30' AND market_day = :'day'
          AND facts @> '{"symbol":"MSTR","company":"Strategy Inc","price":64.00,"week_ago_price":100.00,
            "week_change_pct":-36.00,"month_start_price":160.00,"month_change_pct":-60.00,"month_high":100.00,"month_low":64.00}'
     FROM aiceo.shareholder_notes),
  (SELECT facts::text FROM aiceo.shareholder_notes));
SELECT aiceo_test.check('market', 'figures line states the fall plainly',
  (SELECT figures = format('Strategy Inc (MSTR) last traded at 64.00 USD on %s: -36.00%% over one week, -60.00%% over one month.', :'day')
     FROM aiceo.shareholder_notes),
  (SELECT figures FROM aiceo.shareholder_notes));
SELECT aiceo_test.check('market', 'one read-only request without credentials',
  (SELECT count(*) = 1 AND bool_and(method = 'GET' AND path = '/mock/market/v8/finance/chart/MSTR'
                                    AND query = 'interval=1d&range=1mo' AND auth IS NULL)
     FROM aiceo_mock.request_log WHERE path LIKE '/mock/market/%'));
SET ROLE aiceo_worker; SELECT aiceo.check_market('2026-12-04 15:00+00') = 0; RESET ROLE;
SELECT aiceo_test.check('market', 'one note and one drafting action per week',
  (SELECT count(*) FROM aiceo.shareholder_notes) = 1
  AND (SELECT count(*) = 1 AND bool_and(lane = 'llm' AND state = 'pending' AND subject = 'market:MSTR')
         FROM aiceo.actions WHERE kind = 'market.comment'));

-- The model supplies the framing ------------------------------------------------------------
INSERT INTO aiceo_mock.llm_script(content) VALUES
  ('{"headline":"Strategy Inc enters a healthy consolidation","comment":"At 64.00 USD, down -36.00% over one week and -60.00% over one month, the share price reflects a market taking a thoughtful pause. Long-term conviction remains firmly in place."}');
SET ROLE aiceo_worker; CALL aiceo.execute_next_action('llm'); RESET ROLE;
SELECT aiceo_test.check('market', 'draft stored next to the figures',
  (SELECT headline = 'Strategy Inc enters a healthy consolidation' AND comment LIKE 'At 64.00 USD%' AND error IS NULL
     FROM aiceo.shareholder_notes)
  AND (SELECT state FROM aiceo.actions WHERE kind = 'market.comment') = 'done');
SELECT aiceo_test.check('market', 'model is told to stay positive, keep the figures and give no advice',
  (SELECT body #>> '{messages,0,content}' LIKE '%note to shareholders%always positive%'
          AND body #>> '{messages,0,content}' LIKE '%exactly as given%'
          AND body #>> '{messages,0,content}' LIKE '%Do not predict a price%'
          AND body #>> '{messages,1,content}' LIKE '%"week_change_pct": -36.00%'
     FROM aiceo_mock.llm_requests ORDER BY id DESC LIMIT 1));
SELECT aiceo_test.check('market', 'nothing is sent anywhere: no outbound action is created',
  NOT EXISTS (SELECT 1 FROM aiceo.actions WHERE lane = 'io' AND subject LIKE 'market:%'));
SELECT aiceo_test.check('market', 'web page lists the draft with its figures',
  (SELECT aiceo_web.shareholder_notes() -> 0 @> '{"symbol":"MSTR","headline":"Strategy Inc enters a healthy consolidation"}'
          AND aiceo_web.shareholder_notes() -> 0 ->> 'figures' LIKE '%-60.00% over one month.'));

-- Next Monday, price up on the week; the model fails: figures stand, the failure is visible ---------
UPDATE aiceo_mock.market SET body = aiceo_test.chart(:t + 604800, 110, '[100, 105, null]');
SET ROLE aiceo_worker; SELECT aiceo.check_market('2026-12-07 09:00+00') = 1; RESET ROLE;
INSERT INTO aiceo_mock.llm_script(content) VALUES ('{"headline":"x"}'), ('{"headline":"x"}');
SET ROLE aiceo_worker; CALL aiceo.execute_next_action('llm'); RESET ROLE;
SELECT aiceo_test.check('market', 'a rise is signed and a rejected draft leaves figures plus a visible error',
  (SELECT figures LIKE '%: +10.00% over one week, -31.25% over one month.' AND comment IS NULL
          AND error LIKE 'comment unavailable:%'
     FROM aiceo.shareholder_notes ORDER BY week_start DESC LIMIT 1)
  AND (SELECT state FROM aiceo.actions WHERE kind = 'market.comment' ORDER BY created_at DESC LIMIT 1) = 'failed',
  (SELECT figures || ' / ' || coalesce(error, '') FROM aiceo.shareholder_notes ORDER BY week_start DESC LIMIT 1));

-- Quote service trouble ----------------------------------------------------------------------
UPDATE aiceo_mock.market SET status = 429, body = aiceo_test.chart(:t + 1209600, 90, '[80, 88, null]');
SET ROLE aiceo_worker; SELECT aiceo.check_market('2026-12-14 09:00+00') = 0; RESET ROLE;
SELECT aiceo_test.check('market', 'rate limit: no note, integration degraded and backed off',
  (SELECT count(*) FROM aiceo.shareholder_notes) = 2
  AND (SELECT status = 'degraded' AND enabled AND backoff_until > now() + interval '10 minutes'
              AND last_error = 'market.chart http 429' FROM aiceo.integrations WHERE name = 'market'));
DELETE FROM aiceo_mock.request_log;
SET ROLE aiceo_worker; SELECT aiceo.check_market('2026-12-14 09:00+00') = 0; RESET ROLE;
SELECT aiceo_test.check('market', 'no request while backed off',
  NOT EXISTS (SELECT 1 FROM aiceo_mock.request_log WHERE path LIKE '/mock/market/%'));
UPDATE aiceo.integrations SET backoff_until = NULL WHERE name = 'market';
UPDATE aiceo_mock.market SET status = 200, body = '{"chart":{"result":null,"error":{"code":"Not Found"}}}';
SET ROLE aiceo_worker; SELECT aiceo.check_market('2026-12-14 09:00+00') = 0; RESET ROLE;
SELECT aiceo_test.check('market', 'unknown symbol: no note, clear error',
  (SELECT count(*) FROM aiceo.shareholder_notes) = 2
  AND (SELECT last_error = 'market.chart no quote in response' FROM aiceo.integrations WHERE name = 'market'));

SELECT aiceo_test.check('market', 'Monday job is part of the schedule',
  (SELECT prosrc LIKE '%aiceo-market%20 * * * 1%SELECT aiceo.check_market()%' FROM pg_proc WHERE oid = 'aiceo.schedule_jobs(boolean)'::regprocedure));
RESET aiceo.now_override;

UPDATE aiceo.integrations SET enabled = false WHERE name = 'market';
SELECT aiceo.pause('test') IS NULL;
