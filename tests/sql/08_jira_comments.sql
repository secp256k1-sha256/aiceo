-- Optional Jira comments: off by default, posted from an interpreted reply when enabled.
-- Runs after 07_review_fixes (uses BUG-900, Erin and her conversation).
\set ON_ERROR_STOP 1
\pset tuples_only on
\pset format unaligned
UPDATE aiceo_mock.control SET jira_force_status = NULL, slack_post_mode = 'ok', ollama_delay_s = 0;
DELETE FROM aiceo_mock.llm_script;
UPDATE aiceo.integrations SET enabled = true, status = 'ok', backoff_until = NULL WHERE name IN ('jira', 'slack');
UPDATE aiceo.actions SET state = 'cancelled' WHERE state IN ('pending', 'retry');
SELECT id AS erin FROM aiceo.people WHERE display_name = 'Erin Example' \gset
SELECT id AS conv FROM aiceo.conversations WHERE person_id = :'erin' \gset
SELECT id AS t900 FROM aiceo.tickets WHERE key = 'BUG-900' \gset
SELECT aiceo.resume('test') = '{}';

-- One asked question plus the employee's reply, interpreted by the (mock) model.
CREATE FUNCTION aiceo_test.reply(p_n integer, p_conv uuid, p_person uuid, p_ticket uuid, p_text text, p_model_json text)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_msg uuid; v_ts text := format('3.%s', lpad(p_n::text, 6, '0'));
BEGIN
  INSERT INTO aiceo.followups(ticket_id, person_id, window_key, state, conversation_id, slack_ts, asked_at)
  VALUES (p_ticket, p_person, 'test-jc-' || p_n, 'asked', p_conv, v_ts, now());
  INSERT INTO aiceo.messages(conversation_id, external_ts, thread_ts, sender_external_id, text)
  VALUES (p_conv, format('3.%s', lpad((p_n + 500)::text, 6, '0')), v_ts, 'U042', p_text) RETURNING id INTO v_msg;
  INSERT INTO aiceo_mock.llm_script(content) VALUES (p_model_json);
  PERFORM aiceo.create_action('interpret:' || v_msg, 'reply.interpret', 'message:' || v_msg,
                              jsonb_build_object('message_id', v_msg));
  RETURN v_msg;
END $$;

-- Default: AiCeo does not write to Jira ------------------------------------------------------
SELECT aiceo_test.check('jira-comment', 'Jira updates are off by default',
  NOT (aiceo.policy() ->> 'post_updates_to_jira')::boolean);
SELECT aiceo_test.reply(1, :'conv', :'erin', :'t900', 'BUG-900: fix is merged, running the regression suite now.',
  '{"classification":"progress","ticket_key":"BUG-900","summary":"The fix is merged and the regression suite is running.","dependency_key":null,"suggested_reply":"Thanks."}') IS NOT NULL;
SET ROLE aiceo_worker; CALL aiceo.execute_next_action('llm'); RESET ROLE;
SELECT aiceo_test.tick();
SET ROLE aiceo_worker; SELECT aiceo.consume_events() >= 1; RESET ROLE;
SELECT aiceo_test.check('jira-comment', 'reply is recorded but nothing is planned for Jira while off',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-jc-1') = 'answered'
  AND NOT EXISTS (SELECT 1 FROM aiceo.actions WHERE kind = 'jira.comment'));

-- Enabled: an interpreted reply becomes one comment --------------------------------------------
SELECT aiceo_test.check('jira-comment', 'switch is a validated policy setting',
  aiceo.update_policy('{"post_updates_to_jira":"yes"}') <> '{}'
  AND aiceo.update_policy('{"post_updates_to_jira":true}') = '{}');
SELECT aiceo_test.reply(2, :'conv', :'erin', :'t900', 'BUG-900 is blocked, waiting for INFRA-456.',
  '{"classification":"blocked","ticket_key":"BUG-900","summary":"Work is waiting for the test database from INFRA-456.","dependency_key":"INFRA-456","suggested_reply":"Noted."}') IS NOT NULL;
SET ROLE aiceo_worker; CALL aiceo.execute_next_action('llm'); RESET ROLE;
SELECT aiceo_test.tick();
SET ROLE aiceo_worker; SELECT aiceo.consume_events() >= 1; RESET ROLE;
SELECT aiceo_test.check('jira-comment', 'comment planned in the outbound lane with SQL-assembled wording',
  (SELECT lane = 'io' AND state = 'pending' AND subject = 'ticket:BUG-900'
          AND input ->> 'text' LIKE E'AiCeo update\nErin replied on Slack: Work is waiting for the test database from INFRA-456.\nReported status: blocked, waiting on INFRA-456.'
     FROM aiceo.actions WHERE kind = 'jira.comment'),
  (SELECT input ->> 'text' FROM aiceo.actions WHERE kind = 'jira.comment'));

-- Kill switch covers Jira comments too.
SELECT aiceo.pause('test') IS NULL;
SET ROLE aiceo_worker; CALL aiceo.execute_next_action('io'); RESET ROLE;
SELECT aiceo_test.check('jira-comment', 'nothing is posted while paused',
  (SELECT state FROM aiceo.actions WHERE kind = 'jira.comment') = 'pending'
  AND (SELECT jsonb_array_length(comments) FROM aiceo_mock.jira_issues WHERE key = 'BUG-900') = 0);
SELECT aiceo.resume('test') = '{}';

-- Rate limit: retried later, not lost and not doubled.
UPDATE aiceo_mock.control SET jira_force_status = 429;
SET ROLE aiceo_worker; CALL aiceo.execute_next_action('io'); RESET ROLE;
SELECT aiceo_test.check('jira-comment', '429 -> retry after Retry-After',
  (SELECT state = 'retry' AND available_at BETWEEN now() + interval '4 seconds' AND now() + interval '9 seconds'
     FROM aiceo.actions WHERE kind = 'jira.comment'));
UPDATE aiceo_mock.control SET jira_force_status = NULL;
UPDATE aiceo.actions SET available_at = now() WHERE kind = 'jira.comment';
SET ROLE aiceo_worker; CALL aiceo.execute_next_action('io'); RESET ROLE;
SELECT aiceo_test.check('jira-comment', 'comment posted to the ticket exactly once',
  (SELECT state = 'done' AND output ->> 'comment_id' IS NOT NULL FROM aiceo.actions WHERE kind = 'jira.comment')
  AND (SELECT jsonb_array_length(comments) = 1
              AND comments #>> '{0,body,content,1,content,0,text}' = 'Erin replied on Slack: Work is waiting for the test database from INFRA-456.'
         FROM aiceo_mock.jira_issues WHERE key = 'BUG-900'));
SELECT aiceo_test.check('jira-comment', 'only the comment endpoint is written to',
  NOT EXISTS (SELECT 1 FROM aiceo_mock.request_log WHERE path LIKE '/mock/jira/%' AND method <> 'GET'
                 AND path NOT LIKE '%/search/jql' AND path NOT LIKE '%/issue/BUG-900/comment'));

-- Replaying the completion event plans nothing new.
SET ROLE aiceo_worker;
SELECT aiceo_test.check('jira-comment', 'planning is idempotent per interpreted reply',
  aiceo.plan_jira_comment((SELECT (input ->> 'interpret_action_id')::uuid FROM aiceo.actions WHERE kind = 'jira.comment')) IS NOT NULL
  AND (SELECT count(*) FROM aiceo.actions WHERE kind = 'jira.comment') = 1);
RESET ROLE;

-- The comment is real progress: the ticket is no longer stale after the next sync.
SET ROLE aiceo_worker; CALL aiceo.sync_jira(20); RESET ROLE;
SELECT aiceo_test.check('jira-comment', 'posted update counts as progress on the ticket',
  (SELECT last_progress_at > now() - interval '5 minutes' FROM aiceo.tickets WHERE key = 'BUG-900')
  AND 'recent_progress' = ANY (aiceo.followup_blockers(:'t900')));

-- Unclear replies are never posted.
SELECT aiceo_test.reply(3, :'conv', :'erin', :'t900', 'hmm, which one do you mean?',
  '{"classification":"needs_clarification","ticket_key":"BUG-900","summary":"The employee asks which ticket is meant.","dependency_key":null,"suggested_reply":"BUG-900."}') IS NOT NULL;
SET ROLE aiceo_worker; CALL aiceo.execute_next_action('llm'); RESET ROLE;
SELECT aiceo_test.tick();
SET ROLE aiceo_worker; SELECT aiceo.consume_events() >= 1; RESET ROLE;
SELECT aiceo_test.check('jira-comment', 'needs_clarification is not posted',
  (SELECT count(*) FROM aiceo.actions WHERE kind = 'jira.comment') = 1);
UPDATE aiceo.followups SET state = 'cancelled' WHERE window_key = 'test-jc-3';

-- An account without comment permission: visible failure, Jira reading keeps working.
SELECT aiceo_test.reply(4, :'conv', :'erin', :'t900', 'BUG-900 is done on my side.',
  '{"classification":"resolved","ticket_key":"BUG-900","summary":"The work is finished and waiting for sign-off.","dependency_key":null,"suggested_reply":"Great."}') IS NOT NULL;
SET ROLE aiceo_worker; CALL aiceo.execute_next_action('llm'); RESET ROLE;
SELECT aiceo_test.tick();
SET ROLE aiceo_worker; SELECT aiceo.consume_events() >= 1; RESET ROLE;
UPDATE aiceo_mock.control SET jira_force_status = 403;
SET ROLE aiceo_worker; CALL aiceo.execute_next_action('io'); RESET ROLE;
UPDATE aiceo_mock.control SET jira_force_status = NULL;
SELECT aiceo_test.check('jira-comment', '403 fails the comment with an alert and keeps the Jira integration enabled',
  (SELECT state = 'failed' AND last_error = 'jira.comment http 403' AND input ->> 'text' LIKE '%Reported status: finished on their side.'
     FROM aiceo.actions WHERE kind = 'jira.comment' ORDER BY created_at DESC LIMIT 1)
  AND (SELECT enabled FROM aiceo.integrations WHERE name = 'jira')
  AND (SELECT jsonb_array_length(comments) FROM aiceo_mock.jira_issues WHERE key = 'BUG-900') = 1);

SELECT aiceo.update_policy('{"post_updates_to_jira":false}') = '{}';
SELECT aiceo.pause('test') IS NULL;
