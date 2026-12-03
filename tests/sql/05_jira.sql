-- Jira connector: paging, cursor, idempotency, progress, scope, errors.
\set ON_ERROR_STOP 1
\pset tuples_only on
\pset format unaligned
SELECT aiceo_mock.configure() WHERE NOT EXISTS (SELECT 1 FROM aiceo.integrations WHERE name = 'jira');
UPDATE aiceo_mock.control SET jira_force_status = NULL;

SET ROLE aiceo_worker;
CALL aiceo.sync_jira();
RESET ROLE;
SELECT aiceo_test.check('jira', 'in-scope issues synced across pages (page size 2)',
  (SELECT count(*) FROM aiceo.tickets) = 4);
SELECT aiceo_test.check('jira', 'out-of-scope project not requested',
  NOT EXISTS (SELECT 1 FROM aiceo.tickets WHERE key = 'OTHER-1'));
SELECT aiceo_test.check('jira', 'multiple search pages were used',
  (SELECT count(*) FROM aiceo_mock.request_log WHERE path LIKE '%/search/jql') >= 2);
SELECT aiceo_test.check('jira', 'cursor committed after the full scan',
  (SELECT watermark IS NOT NULL AND page_token IS NULL FROM aiceo.sync_state WHERE stream = 'issues'));
SELECT aiceo_test.check('jira', 'last_progress_at uses comments/status changes, not updated',
  (SELECT last_progress_at < now() - interval '11 days' AND updated_at > now() - interval '2 hours'
     FROM aiceo.tickets WHERE key = 'BUG-123'));
SELECT aiceo_test.check('jira', 'ADF description converted to plain text',
  (SELECT description = 'Totals are off by one cent.' FROM aiceo.tickets WHERE key = 'BUG-123'));
SELECT aiceo_test.check('jira', 'assignee linked to verified person',
  (SELECT p.display_name = 'Erin Example' FROM aiceo.tickets t JOIN aiceo.people p ON p.id = t.assignee_id WHERE t.key = 'BUG-123'));
SELECT aiceo_test.check('jira', 'basic auth header built server-side',
  (SELECT bool_and(auth LIKE 'Basic %') FROM aiceo_mock.request_log WHERE path LIKE '/mock/jira/%'));
SELECT aiceo_test.check('jira', 'integration healthy', (SELECT status = 'ok' FROM aiceo.integrations WHERE name = 'jira'));

-- Re-sync: harmless upsert, no duplicates.
UPDATE aiceo.sync_state SET watermark = now() - interval '30 days';
SET ROLE aiceo_worker; CALL aiceo.sync_jira(); RESET ROLE;
SELECT aiceo_test.check('jira', 'rescan creates no duplicates', (SELECT count(*) FROM aiceo.tickets) = 4);

-- Status change and links are picked up.
UPDATE aiceo_mock.jira_issues SET status = 'Done', status_cat = 'done', updated = now() WHERE key = 'BUG-125';
SET ROLE aiceo_worker; CALL aiceo.sync_jira(); RESET ROLE;
SELECT aiceo_test.check('jira', 'done ticket is not followed up',
  'not_in_progress' = ANY (aiceo.followup_blockers((SELECT id FROM aiceo.tickets WHERE key = 'BUG-125'))));

-- 429: backoff honoring Retry-After, cursor untouched.
UPDATE aiceo_mock.control SET jira_force_status = 429;
UPDATE aiceo.sync_state SET watermark = now() - interval '1 day';
SET ROLE aiceo_worker; CALL aiceo.sync_jira(); RESET ROLE;
SELECT aiceo_test.check('jira', '429 sets backoff from Retry-After',
  (SELECT backoff_until BETWEEN now() + interval '5 seconds' AND now() + interval '9 seconds' FROM aiceo.integrations WHERE name = 'jira'));
SELECT aiceo_test.check('jira', '429 does not advance the cursor',
  (SELECT watermark < now() - interval '23 hours' FROM aiceo.sync_state WHERE stream = 'issues'));

-- Stale sync blocks follow-ups ("missing data is not evidence of no work").
UPDATE aiceo.integrations SET last_success_at = now() - interval '2 hours' WHERE name = 'jira';
SELECT aiceo_test.check('jira', 'stale sync blocks follow-ups',
  'jira_sync_stale' = ANY (aiceo.followup_blockers((SELECT id FROM aiceo.tickets WHERE key = 'BUG-123'))));

-- 401: integration disabled, operator alert.
UPDATE aiceo.integrations SET backoff_until = NULL WHERE name = 'jira';
UPDATE aiceo_mock.control SET jira_force_status = 401;
SET ROLE aiceo_worker; CALL aiceo.sync_jira(); RESET ROLE;
SELECT aiceo_test.check('jira', '401 disables the integration',
  (SELECT NOT enabled AND status = 'auth_failed' FROM aiceo.integrations WHERE name = 'jira'));
SELECT aiceo_test.check('jira', 'auth failure raises an alert',
  EXISTS (SELECT 1 FROM aiceo.audit WHERE event_type = 'integration.auth_failed' AND severity = 'alert'));
SELECT aiceo_test.check('jira', 'no token or header text in audit',
  NOT EXISTS (SELECT 1 FROM aiceo.audit WHERE detail::text ~* '(jira-test-token|xoxb-|Basic )'));

-- Restore for later suites.
UPDATE aiceo_mock.control SET jira_force_status = NULL;
SELECT aiceo.configure_integration('jira', 'jira', 'http://127.0.0.1:8080/mock/jira', '{}', true) IS NOT NULL;
UPDATE aiceo.sync_state SET watermark = NULL;
SET ROLE aiceo_worker; CALL aiceo.sync_jira(); RESET ROLE;
SELECT aiceo_test.check('jira', 're-enabled integration syncs again', (SELECT status = 'ok' FROM aiceo.integrations WHERE name = 'jira'));

-- Deleted / hidden ticket: recheck marks it missing.
UPDATE aiceo_mock.jira_issues SET visible = false WHERE key = 'BUG-125';
SET ROLE aiceo_worker;
SELECT aiceo_test.check('jira', 'refresh of a deleted ticket returns missing',
  aiceo.jira_refresh_issue((SELECT id FROM aiceo.tickets WHERE key = 'BUG-125')) = 'missing');
RESET ROLE;
SELECT aiceo_test.check('jira', 'missing ticket is never followed up',
  'ticket_missing' = ANY (aiceo.followup_blockers((SELECT id FROM aiceo.tickets WHERE key = 'BUG-125'))));
