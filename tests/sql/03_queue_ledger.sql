-- PgQue integration, ack semantics, dedupe, quarantine, action ledger and recovery.
\set ON_ERROR_STOP 1
\pset tuples_only on
\pset format unaligned

-- Drain anything pending from earlier activity.
SELECT aiceo_test.tick();
SET ROLE aiceo_worker; SELECT aiceo.consume_events() >= 0; RESET ROLE;

-- 1. An event emitted in a rolled-back transaction is never delivered.
BEGIN;
SET LOCAL ROLE aiceo_worker;
SELECT aiceo.emit('report.requested', '00000000-0000-0000-0000-00000000aaaa') > 0;
ROLLBACK;
SELECT aiceo_test.tick();
SET ROLE aiceo_worker; SELECT aiceo.consume_events() >= 0; RESET ROLE;
SELECT aiceo_test.check('queue', 'rolled-back emit is not delivered',
  NOT EXISTS (SELECT 1 FROM aiceo.actions WHERE action_key = 'report:00000000-0000-0000-0000-00000000aaaa'));

-- 2. Rollback before ack: local changes and the ack disappear together; redelivery follows.
SET ROLE aiceo_worker;
SELECT aiceo.emit('report.requested', '00000000-0000-0000-0000-00000000bbbb') > 0;
RESET ROLE;
SELECT aiceo_test.tick();
BEGIN;
SET LOCAL ROLE aiceo_worker;
SELECT aiceo.consume_events() > 0;
SELECT aiceo_test.check('queue', 'consumer creates the action inside its transaction',
  EXISTS (SELECT 1 FROM aiceo.actions WHERE action_key = 'report:00000000-0000-0000-0000-00000000bbbb'));
ROLLBACK;
SELECT aiceo_test.check('queue', 'crash before commit leaves no action',
  NOT EXISTS (SELECT 1 FROM aiceo.actions WHERE action_key = 'report:00000000-0000-0000-0000-00000000bbbb'));
SET ROLE aiceo_worker; SELECT aiceo.consume_events() > 0; RESET ROLE;
SELECT aiceo_test.check('queue', 'unacked batch is redelivered and processed once',
  (SELECT count(*) FROM aiceo.actions WHERE action_key = 'report:00000000-0000-0000-0000-00000000bbbb') = 1);

-- 3. Replay of the same domain event is idempotent through the action key.
SET ROLE aiceo_worker;
SELECT aiceo.emit('report.requested', '00000000-0000-0000-0000-00000000bbbb') > 0;
SELECT aiceo.emit('report.requested', '00000000-0000-0000-0000-00000000bbbb') > 0;
RESET ROLE;
SELECT aiceo_test.tick();
SET ROLE aiceo_worker; SELECT aiceo.consume_events() >= 2; RESET ROLE;
SELECT aiceo_test.check('queue', 'replays create no duplicate actions',
  (SELECT count(*) FROM aiceo.actions WHERE action_key LIKE 'report:00000000-0000-0000-0000-00000000bbbb') = 1);

-- 4. Invalid payloads are quarantined (audited) and the batch is still acked.
SELECT pgque.send('aiceo_events', 'ticket.stale', '{"schema_version":99}'::jsonb) > 0;
SELECT pgque.send('aiceo_events', 'ticket.stale', 'not json at all'::text) > 0;
SELECT aiceo_test.tick();
SET ROLE aiceo_worker; SELECT aiceo.consume_events() >= 2; RESET ROLE;
SELECT aiceo_test.check('queue', 'invalid events quarantined',
  (SELECT count(*) FROM aiceo.audit WHERE event_type = 'event.quarantined') >= 2);
SELECT aiceo_test.check('queue', 'batch acked after quarantine (nothing pending)',
  (SELECT pending_events FROM pgque.get_consumer_info('aiceo_events', 'management')) = 0);

-- 5. A handler failure is nacked for PgQue retry instead of being acked as done.
SELECT pgque.send('aiceo_events', 'ticket.stale', jsonb_build_object('schema_version', 1, 'event_type', 'ticket.stale',
  'subject_id', gen_random_uuid(), 'followup_id', 'not-a-uuid')) > 0;
SELECT aiceo_test.tick();
SET ROLE aiceo_worker; SELECT aiceo.consume_events() >= 1; RESET ROLE;
SELECT aiceo_test.check('queue', 'handler error goes to PgQue retry (nack)',
  EXISTS (SELECT 1 FROM aiceo.audit WHERE event_type = 'event.retry'));

-- 6. Action ledger claims, guarded transitions and lease recovery.
DELETE FROM aiceo.actions WHERE action_key LIKE 'report:00000000-%' OR action_key LIKE 'test:%';
SET ROLE aiceo_worker;
SELECT aiceo.create_action('test:claim', 'report.narrative', 'test', '{}') IS NOT NULL;
SELECT aiceo_test.check('ledger', 'create_action is idempotent',
  aiceo.create_action('test:claim', 'report.narrative', 'test', '{}') = (SELECT id FROM aiceo.actions WHERE action_key = 'test:claim'));
SELECT id AS cid, claim_token AS ctok FROM aiceo.claim_next_action('llm') \gset
SELECT aiceo_test.check('ledger', 'claim marks claimed with token and lease',
  (SELECT state = 'claimed' AND claim_token = :'ctok'::uuid AND lease_until > now()
     FROM aiceo.actions WHERE id = :'cid'::uuid));
SELECT aiceo_test.check('ledger', 'a stale token cannot finish the action',
  NOT aiceo.finish_action(:'cid'::uuid, gen_random_uuid(), 'done'));
RESET ROLE;
UPDATE aiceo.actions SET lease_until = now() - interval '1 second' WHERE id = :'cid'::uuid;
SET ROLE aiceo_worker;
SELECT aiceo.recover_expired_actions() >= 1;
SELECT aiceo_test.check('ledger', 'expired claim (no side effect) becomes retry',
  (SELECT state FROM aiceo.actions WHERE action_key = 'test:claim') = 'retry');
RESET ROLE;
UPDATE aiceo.actions SET state = 'sending', claim_token = gen_random_uuid(), lease_until = now() - interval '1 second'
 WHERE action_key = 'test:claim';
SET ROLE aiceo_worker;
SELECT aiceo.recover_expired_actions() >= 1;
SELECT aiceo_test.check('ledger', 'expired send becomes uncertain, never retried blindly',
  (SELECT state FROM aiceo.actions WHERE action_key = 'test:claim') = 'uncertain');
SELECT aiceo_test.check('ledger', 'kill switch: io lane claims nothing while outbound is disabled',
  (SELECT id FROM aiceo.claim_next_action('io')) IS NULL);
RESET ROLE;
DELETE FROM aiceo.actions WHERE action_key LIKE 'test:%';
SELECT aiceo_test.check('ledger', 'unique action keys hold',
  (SELECT count(*) = count(DISTINCT action_key) FROM aiceo.actions));
