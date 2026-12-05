-- Review fixes: full first Jira scan / one-time backfill, and follow-up expiry.
-- Runs after 06_management_flow (uses its people, conversation and tickets).
\set ON_ERROR_STOP 1
\pset tuples_only on
\pset format unaligned
UPDATE aiceo_mock.control SET jira_force_status = NULL, slack_post_mode = 'ok', ollama_delay_s = 0;
UPDATE aiceo.integrations SET enabled = true, status = 'ok', backoff_until = NULL WHERE name IN ('jira', 'slack');
UPDATE aiceo.actions SET state = 'cancelled' WHERE state IN ('pending', 'retry');
SELECT id AS erin FROM aiceo.people WHERE display_name = 'Erin Example' \gset
SELECT id AS conv FROM aiceo.conversations WHERE person_id = :'erin' \gset

-- Jira: old untouched tickets ------------------------------------------------------------------
INSERT INTO aiceo_mock.jira_issues(key, id, project, summary, status, status_cat, assignee, created, updated, comments, changelog)
VALUES
  ('BUG-900', '10900', 'BUG', 'In progress, untouched for five weeks', 'In Progress', 'indeterminate', 'acc-e42',
   now() - interval '60 days', now() - interval '35 days', '[]', '[]'),
  ('BUG-901', '10901', 'BUG', 'Closed five weeks ago', 'Done', 'done', 'acc-e42',
   now() - interval '60 days', now() - interval '35 days', '[]', '[]'),
  ('OTHER-2', '30002', 'OTHER', 'Old ticket in an out-of-scope project', 'In Progress', 'indeterminate', 'acc-e42',
   now() - interval '60 days', now() - interval '35 days', '[]', '[]')
ON CONFLICT (key) DO NOTHING;

-- An installation that already synced: the incremental window alone never sees BUG-900.
UPDATE aiceo.sync_state SET watermark = now() - interval '1 hour', needs_backfill = false, page_token = NULL,
       scan_query = NULL WHERE stream = 'issues';
SET ROLE aiceo_worker; CALL aiceo.sync_jira(20); RESET ROLE;
SELECT aiceo_test.check('backfill', 'incremental scan alone does not import a ticket untouched for 35 days',
  NOT EXISTS (SELECT 1 FROM aiceo.tickets WHERE key = 'BUG-900'));

-- The upgrade marks one backfill; it keeps the watermark and existing tickets.
SELECT count(*) AS tickets_before FROM aiceo.tickets \gset
UPDATE aiceo.sync_state SET needs_backfill = true WHERE stream = 'issues';
SET ROLE aiceo_worker; CALL aiceo.sync_jira(20); RESET ROLE;
SELECT aiceo_test.check('backfill', 'backfill imports the old unresolved ticket',
  (SELECT status_category = 'indeterminate' AND last_progress_at < now() - interval '59 days'
     FROM aiceo.tickets WHERE key = 'BUG-900'));
SELECT aiceo_test.check('backfill', 'backfill adds exactly that ticket (nothing discarded or duplicated)',
  (SELECT count(*) FROM aiceo.tickets) = :tickets_before + 1);
SELECT aiceo_test.check('backfill', 'old Done ticket is not imported',
  NOT EXISTS (SELECT 1 FROM aiceo.tickets WHERE key = 'BUG-901'));
SELECT aiceo_test.check('backfill', 'out-of-scope project is not imported',
  NOT EXISTS (SELECT 1 FROM aiceo.tickets WHERE project_key = 'OTHER'));
SELECT aiceo_test.check('backfill', 'backfill flag cleared after the last page',
  (SELECT NOT needs_backfill AND watermark IS NOT NULL AND page_token IS NULL FROM aiceo.sync_state WHERE stream = 'issues'));
SELECT aiceo_test.check('backfill', 'old in-progress ticket is eligible under the existing policy',
  aiceo.followup_blockers((SELECT id FROM aiceo.tickets WHERE key = 'BUG-900')) = '{}',
  array_to_string(aiceo.followup_blockers((SELECT id FROM aiceo.tickets WHERE key = 'BUG-900')), ','));

-- The backfill runs once: the next scan is incremental again.
SELECT synced_at AS synced_900 FROM aiceo.tickets WHERE key = 'BUG-900' \gset
SET ROLE aiceo_worker; CALL aiceo.sync_jira(20); RESET ROLE;
SELECT aiceo_test.check('backfill', 'next scan is incremental (old ticket not re-read)',
  (SELECT synced_at = :'synced_900' FROM aiceo.tickets WHERE key = 'BUG-900'));

-- First scan of a new installation takes unresolved tickets too.
INSERT INTO aiceo_mock.jira_issues(key, id, project, summary, status, status_cat, assignee, created, updated, comments, changelog)
VALUES ('INFRA-902', '20902', 'INFRA', 'Forgotten since spring', 'In Progress', 'indeterminate', 'acc-ivan',
        now() - interval '200 days', now() - interval '190 days', '[]', '[]')
ON CONFLICT (key) DO NOTHING;
UPDATE aiceo.sync_state SET watermark = NULL, needs_backfill = false WHERE stream = 'issues';
SET ROLE aiceo_worker; CALL aiceo.sync_jira(20); RESET ROLE;
SELECT aiceo_test.check('backfill', 'first scan imports unresolved tickets older than the lookback',
  EXISTS (SELECT 1 FROM aiceo.tickets WHERE key = 'INFRA-902' AND status_category = 'indeterminate'));
SELECT aiceo_test.check('backfill', 'first scan creates no duplicates',
  (SELECT count(*) = count(DISTINCT key) FROM aiceo.tickets) AND NOT EXISTS (SELECT 1 FROM aiceo.tickets WHERE key = 'BUG-901'));

-- A change after the first scan is caught by the incremental scan, including -> Done.
UPDATE aiceo_mock.jira_issues SET status = 'Done', status_cat = 'done', updated = now() WHERE key = 'INFRA-902';
SET ROLE aiceo_worker; CALL aiceo.sync_jira(20); RESET ROLE;
SELECT aiceo_test.check('backfill', 'ticket resolved after the first scan is synced and never reminded',
  'not_in_progress' = ANY (aiceo.followup_blockers((SELECT id FROM aiceo.tickets WHERE key = 'INFRA-902'))));

-- Follow-up expiry -----------------------------------------------------------------------------
SELECT id AS t900 FROM aiceo.tickets WHERE key = 'BUG-900' \gset
SELECT id AS t124 FROM aiceo.tickets WHERE key = 'BUG-124' \gset
SELECT count(*) AS posts_before FROM aiceo_mock.slack_messages \gset

SELECT aiceo_test.check('expiry', 'timeout is a validated policy setting',
  aiceo.update_policy('{"unanswered_timeout_hours":0}') <> '{}'
  AND aiceo.update_policy('{"unanswered_timeout_hours":72}') = '{}');

-- Asked 49 hours ago, never answered.
INSERT INTO aiceo.followups(ticket_id, person_id, window_key, state, conversation_id, slack_ts, asked_at, created_at)
VALUES (:'t900', :'erin', 'test-exp-old', 'asked', :'conv', '2.000001', now() - interval '49 hours', now() - interval '49 hours');
-- Asked 10 hours ago; answered 5 days ago.
INSERT INTO aiceo.followups(ticket_id, person_id, window_key, state, conversation_id, slack_ts, asked_at, answered_at, created_at)
VALUES (:'t124', :'erin', 'test-exp-recent', 'asked', :'conv', '2.000002', now() - interval '10 hours', NULL, now() - interval '10 hours'),
       (:'t124', :'erin', 'test-exp-answered', 'answered', :'conv', '2.000003', now() - interval '5 days',
        now() - interval '4 days', now() - interval '5 days');

SELECT aiceo_test.check('expiry', 'an open question blocks further reminders',
  'followup_open' = ANY (aiceo.followup_blockers(:'t900')));
SET ROLE aiceo_worker; SELECT aiceo.expire_followups() >= 0; RESET ROLE;
SELECT aiceo_test.check('expiry', 'timeout comes from policy (72 h: a 49 h old question stays open)',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-exp-old') = 'asked');
SELECT aiceo.update_policy('{"unanswered_timeout_hours":48}') = '{}';

-- A reply still waiting for interpretation is not "unanswered".
INSERT INTO aiceo.messages(conversation_id, external_ts, thread_ts, sender_external_id, text)
VALUES (:'conv', '2.000009', '2.000001', 'U042', 'On it.') RETURNING id AS late_msg \gset
SET ROLE aiceo_worker;
SELECT aiceo.create_action('test:exp-pending-reply', 'reply.interpret', 'message:' || :'late_msg',
                           jsonb_build_object('message_id', :'late_msg')) IS NOT NULL;
SELECT aiceo.expire_followups() >= 0;
RESET ROLE;
SELECT aiceo_test.check('expiry', 'question with a reply awaiting interpretation is not expired',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-exp-old') = 'asked');
UPDATE aiceo.actions SET state = 'cancelled' WHERE action_key = 'test:exp-pending-reply';

-- The existing recovery job expires it.
SET ROLE aiceo_worker; SELECT aiceo.recover_expired_actions() >= 0; RESET ROLE;
SELECT aiceo_test.check('expiry', 'unanswered question expires through the recovery job, history kept',
  (SELECT state = 'expired' AND asked_at IS NOT NULL AND slack_ts = '2.000001' FROM aiceo.followups WHERE window_key = 'test-exp-old'));
SELECT aiceo_test.check('expiry', 'recent question is not expired',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-exp-recent') = 'asked');
SELECT aiceo_test.check('expiry', 'answered question is not expired',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-exp-answered') = 'answered');
SELECT aiceo_test.check('expiry', 'ticket is eligible for a later reminder after expiry',
  aiceo.followup_blockers(:'t900') = '{}', array_to_string(aiceo.followup_blockers(:'t900'), ','));
SELECT aiceo_test.check('expiry', 'expiry is logged', EXISTS (SELECT 1 FROM aiceo.audit WHERE event_type = 'followup.expired'));

-- Existing limits still hold.
INSERT INTO aiceo.followups(ticket_id, person_id, window_key, state, conversation_id, slack_ts, asked_at, created_at)
VALUES (:'t900', :'erin', 'test-exp-old2', 'expired', :'conv', '2.000004', now() - interval '4 days', now() - interval '4 days');
SELECT aiceo_test.check('expiry', 'expired questions count toward the weekly limit',
  'weekly_limit' = ANY (aiceo.followup_blockers(:'t900')));
DELETE FROM aiceo.followups WHERE window_key = 'test-exp-old2';
UPDATE aiceo.followups SET created_at = now() - interval '47 hours' WHERE window_key = 'test-exp-old';
SELECT aiceo_test.check('expiry', 'cooldown still applies to an expired question',
  'cooldown' = ANY (aiceo.followup_blockers(:'t900')));
UPDATE aiceo.followups SET created_at = now() - interval '49 hours' WHERE window_key = 'test-exp-old';
SET ROLE aiceo_worker;
SELECT aiceo_test.check('expiry', 'one reminder per person per day still holds (no new plan for Erin today)',
  aiceo.reminders_today(:'erin') >= 1 AND aiceo.find_stale_tickets() >= 0
  AND NOT EXISTS (SELECT 1 FROM aiceo.followups WHERE ticket_id = :'t900' AND state = 'planned'));
RESET ROLE;
SELECT aiceo_test.check('expiry', 'a verified blocked ticket is still not nagged',
  'blocked_by_known_dependency' = ANY (aiceo.followup_blockers((SELECT id FROM aiceo.tickets WHERE key = 'BUG-123'))));

-- A late reply in the expired thread is ignored and touches no other question.
SET ROLE aiceo_worker;
SELECT aiceo.create_action('test:exp-late-reply', 'reply.interpret', 'message:' || :'late_msg',
                           jsonb_build_object('message_id', :'late_msg')) IS NOT NULL;
CALL aiceo.execute_next_action('llm');
RESET ROLE;
SELECT aiceo_test.check('expiry', 'late reply to an expired question is ignored',
  (SELECT state = 'done' AND output ->> 'classification' = 'irrelevant' FROM aiceo.actions WHERE action_key = 'test:exp-late-reply')
  AND (SELECT state FROM aiceo.followups WHERE window_key = 'test-exp-old') = 'expired'
  AND (SELECT state FROM aiceo.followups WHERE window_key = 'test-exp-recent') = 'asked');

-- Planned follow-ups: released only when their message can never be sent.
SET ROLE aiceo_worker;
SELECT aiceo.create_action('test:exp-d-failed', 'followup.draft', 'test', '{}') AS d_failed \gset
SELECT aiceo.create_action('test:exp-d-postfail', 'followup.draft', 'test', '{}') AS d_postfail \gset
SELECT aiceo.create_action('test:exp-d-uncertain', 'followup.draft', 'test', '{}') AS d_uncertain \gset
SELECT aiceo.create_action('test:exp-d-approval', 'followup.draft', 'test', '{}') AS d_approval \gset
SELECT aiceo.create_action('test:exp-d-running', 'followup.draft', 'test', '{}') AS d_running \gset
SELECT aiceo.create_action('slack.post:' || :'d_postfail', 'slack.post', 'test', '{}') IS NOT NULL;
SELECT aiceo.create_action('slack.post:' || :'d_uncertain', 'slack.post', 'test', '{}') IS NOT NULL;
SELECT aiceo.create_action('slack.post:' || :'d_approval', 'slack.post', 'test', '{}') IS NOT NULL;
RESET ROLE;
UPDATE aiceo.actions SET state = 'failed' WHERE action_key IN ('test:exp-d-failed', 'slack.post:' || :'d_postfail');
UPDATE aiceo.actions SET state = 'done'
 WHERE action_key IN ('test:exp-d-postfail', 'test:exp-d-uncertain', 'test:exp-d-approval');
UPDATE aiceo.actions SET state = 'uncertain', available_at = now() + interval '1 hour'
 WHERE action_key = 'slack.post:' || :'d_uncertain';
UPDATE aiceo.actions SET state = 'approval_required' WHERE action_key = 'slack.post:' || :'d_approval';
UPDATE aiceo.actions SET state = 'retry', available_at = now() + interval '1 hour' WHERE action_key = 'test:exp-d-running';
INSERT INTO aiceo.followups(ticket_id, person_id, window_key, state, action_id) VALUES
  (:'t124', :'erin', 'test-rel-draft-failed', 'planned', :'d_failed'),
  (:'t124', :'erin', 'test-rel-post-failed', 'planned', :'d_postfail'),
  (:'t124', :'erin', 'test-rel-uncertain', 'planned', :'d_uncertain'),
  (:'t124', :'erin', 'test-rel-approval', 'planned', :'d_approval'),
  (:'t124', :'erin', 'test-rel-running', 'planned', :'d_running');
INSERT INTO aiceo.followups(ticket_id, person_id, window_key, state, created_at) VALUES
  (:'t124', :'erin', 'test-rel-orphan-old', 'planned', now() - interval '25 hours'),
  (:'t124', :'erin', 'test-rel-orphan-new', 'planned', now() - interval '1 hour');
SET ROLE aiceo_worker; SELECT aiceo.expire_followups() >= 0; RESET ROLE;
SELECT aiceo_test.check('expiry', 'terminally failed draft releases its planned follow-up',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-rel-draft-failed') = 'cancelled');
SELECT aiceo_test.check('expiry', 'terminally failed post releases its planned follow-up',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-rel-post-failed') = 'cancelled');
SELECT aiceo_test.check('expiry', 'uncertain delivery keeps its follow-up and is not reposted',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-rel-uncertain') = 'planned'
  AND (SELECT state FROM aiceo.actions WHERE action_key = 'slack.post:' || :'d_uncertain') = 'uncertain'
  AND (SELECT count(*) FROM aiceo_mock.slack_messages) = :posts_before);
SELECT aiceo_test.check('expiry', 'post awaiting operator approval keeps its follow-up',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-rel-approval') = 'planned');
SELECT aiceo_test.check('expiry', 'draft still being retried keeps its follow-up',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-rel-running') = 'planned');
SELECT aiceo_test.check('expiry', 'planned follow-up that never got an action is released after a day, not before',
  (SELECT state FROM aiceo.followups WHERE window_key = 'test-rel-orphan-old') = 'cancelled'
  AND (SELECT state FROM aiceo.followups WHERE window_key = 'test-rel-orphan-new') = 'planned');

-- Leave nothing open for whatever runs next.
UPDATE aiceo.followups SET state = 'cancelled' WHERE window_key LIKE 'test-rel-%' AND state = 'planned';
UPDATE aiceo.actions SET state = 'cancelled'
 WHERE (action_key LIKE 'test:exp-%' OR action_key LIKE 'slack.post:%') AND state IN ('pending','retry','uncertain','approval_required')
   AND subject = 'test';
SELECT aiceo.pause('test') IS NULL;
