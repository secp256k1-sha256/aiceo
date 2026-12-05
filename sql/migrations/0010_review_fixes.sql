-- 0010: review fixes.
--   1. The first Jira scan imports every unresolved ticket, however old.
--   2. Unanswered follow-ups expire; stranded planned follow-ups are released.
--   3. The follow-up asks for a plain reply (nobody threads in a direct message).
SET LOCAL ROLE aiceo_owner;

-- Schema and settings ------------------------------------------------------------------
ALTER TABLE aiceo.followups DROP CONSTRAINT followups_state_check;
ALTER TABLE aiceo.followups ADD CONSTRAINT followups_state_check
  CHECK (state IN ('planned','asked','answered','cancelled','expired'));

UPDATE aiceo.settings SET value = jsonb_build_object('unanswered_timeout_hours', 48) || value
 WHERE key = 'policy';

-- Existing installations backfill unresolved tickets once. A scan in flight is
-- restarted so that it cannot finish with the old query and clear the flag.
ALTER TABLE aiceo.sync_state ADD COLUMN needs_backfill boolean NOT NULL DEFAULT false;
UPDATE aiceo.sync_state
   SET needs_backfill = (watermark IS NOT NULL), page_token = NULL, scan_query = NULL,
       scan_started_at = NULL, pages_in_scan = 0
 WHERE stream = 'issues';

-- Jira: one bounded page of the scan. Returns 'more', 'done' or 'stop'. -------------------
CREATE OR REPLACE FUNCTION aiceo.jira_sync_page(p_integration_id uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  i          aiceo.integrations%ROWTYPE;
  s          aiceo.sync_state%ROWTYPE;
  v_projects text;
  v_minutes  integer;
  v_res      aiceo_private.http_result;
  v_j        jsonb;
  v_issue    jsonb;
  v_n        integer := 0;
BEGIN
  SELECT * INTO i FROM aiceo.integrations WHERE id = p_integration_id AND kind = 'jira' FOR UPDATE;
  INSERT INTO aiceo.sync_state(integration_id, stream) VALUES (i.id, 'issues') ON CONFLICT DO NOTHING;
  SELECT * INTO s FROM aiceo.sync_state WHERE integration_id = i.id AND stream = 'issues' FOR UPDATE;

  IF s.page_token IS NULL THEN
    SELECT string_agg(format('"%s"', p), ',') INTO v_projects
      FROM jsonb_array_elements_text(coalesce(i.config -> 'projects', '[]')) p
     WHERE p ~ '^[A-Z][A-Z0-9_]*$';
    IF v_projects IS NULL THEN
      PERFORM aiceo_private.note_result(i.id, false, 'no valid projects configured');
      RETURN 'stop';
    END IF;
    -- Overlapping relative window; re-reading is harmless (upsert on issue id).
    v_minutes := CASE WHEN s.watermark IS NULL
                      THEN coalesce((i.config ->> 'lookback_days')::int, 7) * 1440
                      ELSE ceil(extract(epoch FROM now() - s.watermark) / 60)::int
                           + coalesce((i.config ->> 'overlap_minutes')::int, 10) END;
    -- First scan and the one-time backfill also take every unresolved ticket:
    -- a ticket untouched for a month is exactly what must be noticed.
    s.scan_query := format('project in (%s) AND %s ORDER BY updated ASC, key ASC', v_projects,
                      CASE WHEN s.watermark IS NULL OR s.needs_backfill
                           THEN format('(statusCategory != Done OR updated >= "-%sm")', v_minutes)
                           ELSE format('updated >= "-%sm"', v_minutes) END);
    s.scan_started_at := now();
    s.pages_in_scan := 0;
  END IF;

  v_res := aiceo_private.http_call(i.id, 'jira.search', NULL, NULL,
    jsonb_strip_nulls(jsonb_build_object(
      'jql', s.scan_query,
      'fields', jsonb_build_array('summary','status','assignee','updated','created','priority',
                                  'description','issuelinks','comment'),
      'expand', 'changelog',
      'maxResults', least(100, coalesce((i.config ->> 'page_size')::int, 50)),
      'nextPageToken', s.page_token)));
  v_j := aiceo_private.json_body(v_res);

  IF v_res.error IS NOT NULL OR v_res.status IS DISTINCT FROM 200 OR coalesce(jsonb_typeof(v_j -> 'issues'), '') <> 'array' THEN
    UPDATE aiceo.sync_state SET last_run_at = now(),
           last_error = coalesce(v_res.error, format('http %s', v_res.status))
     WHERE integration_id = i.id AND stream = 'issues';
    PERFORM aiceo_private.note_result(i.id, false,
      'jira.search ' || coalesce(v_res.error, format('http %s', v_res.status)),
      coalesce(v_res.status IN (401, 403), false),
      CASE WHEN v_res.status = 429 OR v_res.status >= 500 THEN aiceo_private.retry_after_s(v_res, 60) END);
    RETURN 'stop';
  END IF;

  FOR v_issue IN SELECT jsonb_array_elements(v_j -> 'issues') LOOP
    BEGIN
      PERFORM aiceo.jira_upsert_issue(i.id, v_issue);
      v_n := v_n + 1;
    EXCEPTION WHEN others THEN
      -- One malformed issue must not stall the scan; it is surfaced to operators.
      PERFORM aiceo.log('jira.issue_rejected', jsonb_build_object('key', left(v_issue ->> 'key', 40),
                        'error', left(SQLERRM, 200)), 'alert');
    END;
  END LOOP;

  IF coalesce((v_j ->> 'isLast')::boolean, (v_j ->> 'nextPageToken') IS NULL) THEN
    -- Cursor advances only after every page of the scan has been committed.
    UPDATE aiceo.sync_state SET watermark = s.scan_started_at, page_token = NULL, scan_query = NULL,
           scan_started_at = NULL, pages_in_scan = 0, last_run_at = now(), last_success_at = now(), last_error = NULL,
           needs_backfill = false
     WHERE integration_id = i.id AND stream = 'issues';
    PERFORM aiceo_private.note_result(i.id, true);
    RETURN 'done';
  END IF;
  UPDATE aiceo.sync_state SET page_token = v_j ->> 'nextPageToken', scan_query = s.scan_query,
         scan_started_at = s.scan_started_at, pages_in_scan = s.pages_in_scan + 1, last_run_at = now(),
         last_error = NULL
   WHERE integration_id = i.id AND stream = 'issues';
  RETURN 'more';
END $$;

-- Follow-up eligibility: expired questions still count toward the weekly limit. ---------
CREATE OR REPLACE FUNCTION aiceo.followup_blockers(p_ticket_id uuid, p_now timestamptz DEFAULT aiceo.clock(),
                                                   p_for_send boolean DEFAULT false, p_purpose text DEFAULT 'stale')
RETURNS text[] LANGUAGE plpgsql STABLE AS $$
DECLARE
  t   aiceo.tickets%ROWTYPE;
  p   aiceo.people%ROWTYPE;
  j   aiceo.integrations%ROWTYPE;
  v_mgr uuid;
  pol jsonb;
  v_slack uuid := aiceo.slack_integration();
  r   text[] := '{}';
BEGIN
  SELECT * INTO t FROM aiceo.tickets WHERE id = p_ticket_id;
  IF NOT FOUND THEN RETURN ARRAY['ticket_unknown']; END IF;
  IF t.assignee_id IS NULL THEN RETURN ARRAY['unassigned_or_unmapped']; END IF;
  SELECT * INTO p FROM aiceo.people WHERE id = t.assignee_id;
  SELECT * INTO j FROM aiceo.integrations WHERE id = t.integration_id;
  v_mgr := aiceo.manager_for(p.id);
  pol := aiceo.policy(v_mgr);

  IF v_mgr IS NULL THEN r := r || 'no_enabled_manager'::text; END IF;
  IF NOT p.active THEN r := r || 'person_inactive'::text; END IF;
  IF p.opted_out THEN r := r || 'person_opted_out'::text; END IF;
  IF p.snoozed_until > p_now THEN r := r || 'person_snoozed'::text; END IF;
  IF v_slack IS NULL OR NOT EXISTS (SELECT 1 FROM aiceo.identities
                                     WHERE person_id = p.id AND integration_id = v_slack AND verified_at IS NOT NULL) THEN
    r := r || 'no_verified_slack_identity'::text;
  END IF;
  IF NOT j.enabled OR j.last_success_at IS NULL
     OR j.last_success_at < now() - make_interval(mins => (pol ->> 'sync_freshness_minutes')::int) THEN
    r := r || 'jira_sync_stale'::text;  -- missing data is not evidence of no work
  END IF;
  IF t.missing_since IS NOT NULL THEN r := r || 'ticket_missing'::text; END IF;
  IF NOT (coalesce(j.config -> 'projects', '[]') ? t.project_key) THEN r := r || 'project_out_of_scope'::text; END IF;
  IF t.status_category <> 'indeterminate' THEN r := r || 'not_in_progress'::text; END IF;
  IF p_purpose = 'stale' AND EXISTS (SELECT 1 FROM aiceo.dependencies d
                                      WHERE d.source_ticket_id = t.id AND d.resolved_at IS NULL) THEN
    r := r || 'blocked_by_known_dependency'::text;
  END IF;
  IF p_purpose = 'stale' AND aiceo.business_days_since(coalesce(t.last_progress_at, t.created_at_source, p_now), p_now,
                              p.timezone, p.team_id, pol) < (pol ->> 'inactivity_business_days')::int THEN
    r := r || 'recent_progress'::text;
  END IF;
  IF NOT aiceo.in_working_hours(p_now, p.timezone, p.team_id, pol) THEN r := r || 'outside_working_hours'::text; END IF;

  IF NOT p_for_send THEN
    IF EXISTS (SELECT 1 FROM aiceo.followups f WHERE f.ticket_id = t.id AND f.state IN ('planned','asked')) THEN
      r := r || 'followup_open'::text;
    END IF;
    IF EXISTS (SELECT 1 FROM aiceo.followups f WHERE f.ticket_id = t.id AND f.state <> 'cancelled'
                  AND f.created_at > p_now - make_interval(hours => (pol ->> 'cooldown_hours')::int)) THEN
      r := r || 'cooldown'::text;
    END IF;
    IF (SELECT count(*) FROM aiceo.followups f WHERE f.ticket_id = t.id AND f.state IN ('asked','answered','expired')
          AND f.asked_at > p_now - interval '7 days') >= (pol ->> 'max_followups_per_ticket_7d')::int THEN
      r := r || 'weekly_limit'::text;
    END IF;
  END IF;
  RETURN r;
END $$;

-- Close questions nobody answered and release follow-ups whose message will never be
-- sent, so that the normal stale scan can ask again under the existing limits.
-- A reply that arrives after expiry is stored but not interpreted: only 'asked'
-- questions are candidates in run_reply_interpret.
CREATE FUNCTION aiceo.expire_followups(p_now timestamptz DEFAULT aiceo.clock()) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE v_exp integer; v_rel integer;
BEGIN
  WITH x AS (
    UPDATE aiceo.followups f SET state = 'expired'
     WHERE f.state = 'asked'
       AND f.asked_at < p_now - make_interval(hours =>
             coalesce((aiceo.policy(aiceo.manager_for(f.person_id)) ->> 'unanswered_timeout_hours')::int, 48))
       -- A reply that is still waiting for interpretation is not "unanswered".
       AND NOT EXISTS (SELECT 1 FROM aiceo.actions a JOIN aiceo.messages m ON m.id = (a.input ->> 'message_id')::uuid
                        WHERE a.kind = 'reply.interpret' AND a.state IN ('pending','retry','claimed')
                          AND m.conversation_id = f.conversation_id)
    RETURNING 1)
  SELECT count(*) INTO v_exp FROM x;

  -- Terminal only: sending, uncertain and approval_required are left alone.
  WITH x AS (
    UPDATE aiceo.followups f SET state = 'cancelled'
     WHERE f.state = 'planned'
       AND ((f.action_id IS NULL AND f.created_at < now() - interval '1 day')
         OR EXISTS (SELECT 1 FROM aiceo.actions d WHERE d.id = f.action_id AND d.state IN ('failed','cancelled'))
         OR EXISTS (SELECT 1 FROM aiceo.actions d JOIN aiceo.actions s ON s.action_key = 'slack.post:' || d.id
                     WHERE d.id = f.action_id AND d.state = 'done' AND s.state IN ('failed','cancelled')))
    RETURNING 1)
  SELECT count(*) INTO v_rel FROM x;

  IF v_exp + v_rel > 0 THEN
    PERFORM aiceo.log('followup.expired', jsonb_build_object('unanswered', v_exp, 'released', v_rel));
  END IF;
  RETURN v_exp + v_rel;
END $$;
GRANT EXECUTE ON FUNCTION aiceo.expire_followups(timestamptz) TO aiceo_worker;

-- The existing recovery job also expires follow-ups (no new schedule).
CREATE OR REPLACE FUNCTION aiceo.recover_expired_actions() RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE v_n integer; v_m integer;
BEGIN
  WITH x AS (
    UPDATE aiceo.actions
       SET state = CASE WHEN attempt >= max_attempts THEN 'failed' ELSE 'retry' END,
           claim_token = NULL, lease_until = NULL, last_error = 'lease expired before any side effect',
           available_at = now() + interval '1 minute', updated_at = now()
     WHERE state = 'claimed' AND lease_until < now() RETURNING id)
  SELECT count(*) INTO v_n FROM x;
  WITH x AS (
    UPDATE aiceo.actions
       SET state = 'uncertain', claim_token = NULL, lease_until = NULL,
           last_error = 'lease expired while sending', available_at = now(), updated_at = now()
     WHERE state = 'sending' AND lease_until < now() RETURNING id)
  SELECT count(*) INTO v_m FROM x;
  IF v_n + v_m > 0 THEN
    PERFORM aiceo.log('action.recovered', jsonb_build_object('claimed_to_retry', v_n, 'sending_to_uncertain', v_m),
                      CASE WHEN v_m > 0 THEN 'alert' ELSE 'warning' END);
  END IF;
  PERFORM aiceo.expire_followups();
  RETURN v_n + v_m;
END $$;

-- Fixed-schema policy update, now including the unanswered timeout.
CREATE OR REPLACE FUNCTION aiceo.update_policy(p_patch jsonb, p_actor text DEFAULT current_user) RETURNS text[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  v_schema jsonb := '{"type":"object","additionalProperties":false,"properties":{
    "inactivity_business_days":{"type":"integer"},"cooldown_hours":{"type":"integer"},
    "max_followups_per_ticket_7d":{"type":"integer"},"max_reminders_per_person_day":{"type":"integer"},
    "working_hours_start":{"type":"string","maxLength":5},"working_hours_end":{"type":"string","maxLength":5},
    "contact_dependency_owner":{"type":"boolean"},"report_local_hour":{"type":"integer"},
    "unanswered_timeout_hours":{"type":"integer"}}}';
  v_p text[] := aiceo.json_problems(v_schema, p_patch);
  v_new jsonb;
BEGIN
  IF cardinality(v_p) > 0 THEN RETURN v_p; END IF;
  v_new := aiceo.setting('policy') || p_patch;
  IF (v_new ->> 'inactivity_business_days')::int NOT BETWEEN 1 AND 60 THEN v_p := v_p || 'inactivity_business_days 1..60'::text; END IF;
  IF (v_new ->> 'cooldown_hours')::int NOT BETWEEN 1 AND 720 THEN v_p := v_p || 'cooldown_hours 1..720'::text; END IF;
  IF (v_new ->> 'max_followups_per_ticket_7d')::int NOT BETWEEN 0 AND 10 THEN v_p := v_p || 'max_followups_per_ticket_7d 0..10'::text; END IF;
  IF (v_new ->> 'max_reminders_per_person_day')::int NOT BETWEEN 0 AND 10 THEN v_p := v_p || 'max_reminders_per_person_day 0..10'::text; END IF;
  IF (v_new ->> 'report_local_hour')::int NOT BETWEEN 0 AND 23 THEN v_p := v_p || 'report_local_hour 0..23'::text; END IF;
  IF (v_new ->> 'unanswered_timeout_hours')::int NOT BETWEEN 1 AND 720 THEN v_p := v_p || 'unanswered_timeout_hours 1..720'::text; END IF;
  IF v_new ->> 'working_hours_start' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
     OR v_new ->> 'working_hours_end' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
     OR (v_new ->> 'working_hours_start')::time >= (v_new ->> 'working_hours_end')::time THEN
    v_p := v_p || 'working hours must be HH:MM with start < end'::text;
  END IF;
  IF cardinality(v_p) > 0 THEN RETURN v_p; END IF;
  UPDATE aiceo.settings SET value = v_new, updated_at = now() WHERE key = 'policy';
  PERFORM aiceo.log('admin.policy_updated', jsonb_build_object('actor', p_actor, 'patch', p_patch), 'warning');
  RETURN '{}';
END $$;

-- Follow-up draft: ask for a plain reply that names the ticket. People do not use threads
-- in a direct message; a threaded reply is still read and matched to its question.
CREATE OR REPLACE FUNCTION aiceo.run_followup_draft(p_id uuid, p_token uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  a        aiceo.actions%ROWTYPE;
  v_person aiceo.people%ROWTYPE;
  v_mgr    uuid;
  v_fids   uuid[];
  v_tix    jsonb;
  v_keys   text[];
  v_schema jsonb := '{"type":"object","properties":{"message":{"type":"string","minLength":10,"maxLength":600}},
                      "required":["message"],"additionalProperties":false}';
  v_task   text;
  r        jsonb;
  v_text   text;
  v_blocked jsonb;
BEGIN
  SELECT * INTO a FROM aiceo.actions WHERE id = p_id AND claim_token = p_token AND state = 'claimed';
  IF NOT FOUND THEN RETURN 'lost'; END IF;
  SELECT * INTO v_person FROM aiceo.people WHERE id = (a.input ->> 'person_id')::uuid;
  v_mgr := aiceo.manager_for(v_person.id);
  SELECT array_agg(x::uuid) INTO v_fids FROM jsonb_array_elements_text(a.input -> 'followup_ids') x;

  -- Bounded snapshot of facts. Only still-eligible tickets are included.
  SELECT jsonb_agg(jsonb_build_object('key', t.key, 'title', left(t.title, 200), 'status', t.status,
                     'business_days_without_progress',
                     aiceo.business_days_since(coalesce(t.last_progress_at, t.created_at_source), aiceo.clock(),
                                               v_person.timezone, v_person.team_id, aiceo.policy(v_mgr)))
                   ORDER BY t.key),
         array_agg(t.key ORDER BY t.key)
    INTO v_tix, v_keys
    FROM aiceo.followups f JOIN aiceo.tickets t ON t.id = f.ticket_id
   WHERE f.id = ANY (v_fids) AND f.state = 'planned'
     AND cardinality(aiceo.followup_blockers(t.id, aiceo.clock(), true, f.purpose)) = 0;

  IF v_tix IS NULL THEN
    UPDATE aiceo.followups SET state = 'cancelled' WHERE id = ANY (v_fids) AND state = 'planned';
    PERFORM aiceo.finish_action(p_id, p_token, 'cancelled', jsonb_build_object('reason', 'no eligible tickets'));
    RETURN 'cancelled';
  END IF;

  IF a.input ->> 'purpose' = 'dependency' THEN
    SELECT jsonb_build_object('key', key, 'title', left(title, 200)) INTO v_blocked
      FROM aiceo.tickets WHERE id = (a.input ->> 'blocked_ticket_id')::uuid;
    v_task := 'Write one short, polite direct message to the owner of the ticket(s) below, explaining that another '
           || 'ticket is waiting on it and asking for an expected date or any blocker. Mention ticket keys exactly. '
           || 'Under 80 words. Return JSON {"message": "..."}.';
  ELSE
    v_task := 'Write one short, polite direct message asking the person for a status update on the ticket(s) below, '
           || 'and whether anything is blocking progress. Mention every ticket key exactly once. Ask them to reply '
           || 'to this message and to name the ticket key in the answer. Under 80 words. Do not claim anything about progress. Return JSON {"message": "..."}.';
  END IF;

  r := aiceo_private.generate_validated(aiceo.provider_for(v_mgr), jsonb_build_array(
         jsonb_build_object('role', 'system', 'content', aiceo.system_prompt(v_mgr, v_task)),
         jsonb_build_object('role', 'user', 'content', 'EVIDENCE: ' || jsonb_build_object(
           'recipient_first_name', split_part(v_person.display_name, ' ', 1),
           'tickets', v_tix, 'blocked_ticket', v_blocked)::text)),
       v_schema, 'followup.draft', p_id, ARRAY['message']);

  IF NOT (r ->> 'ok')::boolean THEN
    IF coalesce((r ->> 'retryable')::boolean, false) THEN
      PERFORM aiceo.finish_action(p_id, p_token, 'retry', NULL, r ->> 'error',
                                  make_interval(secs => least(3600, 60 * power(2, a.attempt))::int));
      RETURN 'retry';
    END IF;
    UPDATE aiceo.followups SET state = 'cancelled' WHERE id = ANY (v_fids) AND state = 'planned';
    PERFORM aiceo.finish_action(p_id, p_token, 'failed', jsonb_build_object('model_error', r), r ->> 'error');
    RETURN 'failed';
  END IF;

  -- Deterministic envelope: label, model wording, then SQL-generated ticket list.
  v_text := 'AiCeo follow-up' || E'\n' || aiceo.slack_escape(r #>> '{structured,message}') || E'\n'
         || (SELECT string_agg('- ' || (x ->> 'key') || ': ' || aiceo.slack_escape(x ->> 'title'), E'\n')
               FROM jsonb_array_elements(v_tix) x);

  -- Tickets that dropped out are released for a later window.
  UPDATE aiceo.followups f SET state = 'cancelled'
    FROM aiceo.tickets t WHERE t.id = f.ticket_id AND f.id = ANY (v_fids) AND f.state = 'planned'
     AND NOT t.key = ANY (v_keys);

  PERFORM aiceo.create_action('slack.post:' || p_id, 'slack.post', a.subject,
    jsonb_build_object('person_id', v_person.id, 'purpose', coalesce(a.input ->> 'purpose', 'stale'),
                       'followup_ids', (SELECT jsonb_agg(f.id) FROM aiceo.followups f
                                         WHERE f.id = ANY (v_fids) AND f.state = 'planned'),
                       'ticket_keys', to_jsonb(v_keys), 'text', v_text, 'draft_action_id', p_id),
    a.correlation_id);
  PERFORM aiceo.finish_action(p_id, p_token, 'done',
    jsonb_build_object('model', r ->> 'model', 'request_id', r ->> 'request_id', 'ticket_keys', to_jsonb(v_keys)));
  RETURN 'done';
END $$;
