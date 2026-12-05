-- 0011: optional Jira comments. When policy.post_updates_to_jira is true, an interpreted
-- Slack reply (progress, blocked or resolved) is posted to its ticket as a comment.
-- Off by default: without it AiCeo never writes to Jira. The comment is authored by the
-- account that owns the Jira token, so give AiCeo its own Jira account to see its name.
SET LOCAL ROLE aiceo_owner;

UPDATE aiceo.settings SET value = jsonb_build_object('post_updates_to_jira', false) || value
 WHERE key = 'policy';

ALTER TABLE aiceo.actions DROP CONSTRAINT actions_kind_check;
ALTER TABLE aiceo.actions ADD CONSTRAINT actions_kind_check
  CHECK (kind IN ('followup.draft','reply.interpret','report.narrative','slack.post','jira.comment'));

-- Operation registry: one more enumerated Jira call.
CREATE OR REPLACE FUNCTION aiceo_private.operation(p_op text, OUT kind text, OUT method text, OUT path text,
                                        OUT allowed_query text[])
LANGUAGE sql IMMUTABLE AS $$
  SELECT o.kind, o.method, o.path, o.q FROM (VALUES
    ('jira.myself',              'jira',   'GET',  '/rest/api/3/myself',            '{}'::text[]),
    ('jira.search',              'jira',   'POST', '/rest/api/3/search/jql',        '{}'),
    ('jira.issue',               'jira',   'GET',  '/rest/api/3/issue/{key}',       '{fields}'),
    ('jira.comment',             'jira',   'POST', '/rest/api/3/issue/{key}/comment', '{}'),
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

-- Jira comments travel in the outbound lane, behind the same kill switch as Slack posts.
CREATE OR REPLACE FUNCTION aiceo.create_action(p_key text, p_kind text, p_subject text, p_input jsonb,
                                    p_correlation uuid DEFAULT NULL, p_available_at timestamptz DEFAULT now())
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_id uuid;
BEGIN
  INSERT INTO aiceo.actions(action_key, kind, lane, subject, input, correlation_id, available_at)
  VALUES (p_key, p_kind, CASE WHEN p_kind IN ('slack.post', 'jira.comment') THEN 'io' ELSE 'llm' END, p_subject, p_input,
          p_correlation, p_available_at)
  ON CONFLICT (action_key) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN SELECT id INTO v_id FROM aiceo.actions WHERE action_key = p_key; END IF;
  RETURN v_id;
END $$;

-- Decide whether a finished reply interpretation becomes a comment. Wording is assembled
-- here from validated fields; the model never addresses Jira directly.
CREATE FUNCTION aiceo.plan_jira_comment(p_action_id uuid) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  a      aiceo.actions%ROWTYPE;
  t      aiceo.tickets%ROWTYPE;
  v_name text;
  v_pid  uuid;
  v_text text;
BEGIN
  SELECT * INTO a FROM aiceo.actions WHERE id = p_action_id AND kind = 'reply.interpret' AND state = 'done';
  IF NOT FOUND OR a.output ->> 'ticket_key' IS NULL
     OR coalesce(a.output ->> 'classification', '') NOT IN ('progress', 'blocked', 'resolved') THEN
    RETURN NULL;
  END IF;
  SELECT c.person_id, p.display_name INTO v_pid, v_name
    FROM aiceo.messages m JOIN aiceo.conversations c ON c.id = m.conversation_id
    JOIN aiceo.people p ON p.id = c.person_id
   WHERE m.id = (a.input ->> 'message_id')::uuid;
  IF NOT coalesce((aiceo.policy(aiceo.manager_for(v_pid)) ->> 'post_updates_to_jira')::boolean, false) THEN
    RETURN NULL;
  END IF;
  -- Only the ticket this reply was recorded against, still visible and in scope.
  SELECT tk.* INTO t FROM aiceo.tickets tk JOIN aiceo.integrations i ON i.id = tk.integration_id
   WHERE tk.key = a.output ->> 'ticket_key' AND tk.missing_since IS NULL
     AND coalesce(i.config -> 'projects', '[]') ? tk.project_key
     AND EXISTS (SELECT 1 FROM aiceo.followups f WHERE f.ticket_id = tk.id AND f.person_id = v_pid
                    AND f.answer_message_id = (a.input ->> 'message_id')::uuid);
  IF NOT FOUND THEN RETURN NULL; END IF;

  v_text := 'AiCeo update' || E'\n'
         || split_part(v_name, ' ', 1) || ' replied on Slack: ' || left(a.output ->> 'summary', 1000) || E'\n'
         || 'Reported status: ' || CASE a.output ->> 'classification'
              WHEN 'progress' THEN 'in progress.'
              WHEN 'resolved' THEN 'finished on their side.'
              ELSE 'blocked' || CASE WHEN coalesce((a.output ->> 'dependency_verified')::boolean, false)
                                     THEN ', waiting on ' || (a.output ->> 'dependency_key') || '.' ELSE '.' END END;
  RETURN aiceo.create_action('jira.comment:' || a.id, 'jira.comment', 'ticket:' || t.key,
           jsonb_build_object('ticket_id', t.id, 'ticket_key', t.key, 'person_id', v_pid, 'text', v_text,
                              'interpret_action_id', a.id), a.correlation_id);
END $$;

-- IO lane: post the comment. Jira has no idempotency key, so an ambiguous result is
-- never retried automatically; an operator decides.
CREATE FUNCTION aiceo.run_jira_comment(p_id uuid, p_token uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  a     aiceo.actions%ROWTYPE;
  t     aiceo.tickets%ROWTYPE;
  v_res aiceo_private.http_result;
  v_j   jsonb;
  v_err text;
BEGIN
  SELECT * INTO a FROM aiceo.actions WHERE id = p_id AND claim_token = p_token AND state = 'claimed';
  IF NOT FOUND THEN RETURN 'lost'; END IF;
  SELECT * INTO t FROM aiceo.tickets WHERE id = (a.input ->> 'ticket_id')::uuid;
  IF NOT FOUND OR t.missing_since IS NOT NULL
     OR NOT coalesce((aiceo.policy(aiceo.manager_for((a.input ->> 'person_id')::uuid)) ->> 'post_updates_to_jira')::boolean, false) THEN
    PERFORM aiceo.finish_action(p_id, p_token, 'cancelled',
                                jsonb_build_object('reason', 'ticket gone or Jira updates turned off'));
    RETURN 'cancelled';
  END IF;

  v_res := aiceo_private.http_call(t.integration_id, 'jira.comment', t.key, NULL,
    jsonb_build_object('body', jsonb_build_object('type', 'doc', 'version', 1, 'content',
      (SELECT jsonb_agg(jsonb_build_object('type', 'paragraph', 'content',
                 jsonb_build_array(jsonb_build_object('type', 'text', 'text', l.line))) ORDER BY l.n)
         FROM regexp_split_to_table(a.input ->> 'text', E'\n') WITH ORDINALITY AS l(line, n)
        WHERE l.line <> ''))));
  v_j := aiceo_private.json_body(v_res);
  v_err := coalesce(v_res.error, format('http %s', v_res.status));

  IF v_res.error IS NULL AND v_res.status = 201 THEN
    PERFORM aiceo.finish_action(p_id, p_token, 'done', jsonb_build_object('comment_id', v_j ->> 'id'));
    RETURN 'done';
  ELSIF v_res.error IS NOT NULL OR v_res.status IS NULL THEN
    PERFORM aiceo.finish_action(p_id, p_token, 'approval_required', NULL,
                                'jira.comment delivery uncertain: ' || v_err);
    RETURN 'approval_required';
  ELSIF v_res.status = 429 OR v_res.status >= 500 THEN
    PERFORM aiceo.finish_action(p_id, p_token, 'retry', NULL, 'jira.comment ' || v_err,
                                make_interval(secs => aiceo_private.retry_after_s(v_res, 60)));
    RETURN 'retry';
  END IF;
  -- 401: credentials. 403/404: this account may not comment, or the ticket is gone.
  IF v_res.status = 401 THEN
    PERFORM aiceo_private.note_result(t.integration_id, false, 'jira.comment ' || v_err, true);
  END IF;
  PERFORM aiceo.finish_action(p_id, p_token, 'failed', NULL, 'jira.comment ' || v_err);
  RETURN 'failed';
END $$;

GRANT EXECUTE ON FUNCTION aiceo.plan_jira_comment(uuid), aiceo.run_jira_comment(uuid, uuid) TO aiceo_worker;

-- Event consumer: a completed interpretation may plan a comment.
CREATE OR REPLACE FUNCTION aiceo.handle_event(p_type text, p jsonb) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  v_subject uuid;
  v_aid     uuid;
  v_key     text;
  f         aiceo.followups%ROWTYPE;
  d         record;
  v_corr    uuid;
BEGIN
  IF p IS NULL OR (p ->> 'schema_version') IS DISTINCT FROM '1' OR p ->> 'event_type' IS DISTINCT FROM p_type THEN
    RAISE EXCEPTION 'invalid event envelope' USING ERRCODE = 'AC001';
  END IF;
  BEGIN
    v_subject := (p ->> 'subject_id')::uuid;
    v_corr := (p ->> 'correlation_id')::uuid;
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'invalid subject id' USING ERRCODE = 'AC001';
  END;

  CASE p_type
  WHEN 'ticket.stale' THEN
    SELECT * INTO f FROM aiceo.followups WHERE id = (p ->> 'followup_id')::uuid AND state = 'planned';
    IF NOT FOUND THEN RETURN; END IF;
    -- One aggregated DM per person per local day.
    v_key := format('followup:%s:%s', f.person_id, f.window_key);
    v_aid := aiceo.create_action(v_key, 'followup.draft', 'person:' || f.person_id,
               jsonb_build_object('person_id', f.person_id, 'window', f.window_key, 'purpose', 'stale',
                                  'followup_ids', '[]'::jsonb), v_corr);
    UPDATE aiceo.actions SET input = jsonb_set(input, '{followup_ids}', (input -> 'followup_ids') || to_jsonb(f.id)),
           updated_at = now()
     WHERE id = v_aid AND state = 'pending' AND NOT (input -> 'followup_ids') @> to_jsonb(f.id);
    IF EXISTS (SELECT 1 FROM aiceo.actions WHERE id = v_aid AND (input -> 'followup_ids') @> to_jsonb(f.id)) THEN
      UPDATE aiceo.followups SET action_id = v_aid WHERE id = f.id;
    ELSE
      -- Today's message is already being written; this ticket waits for a later window.
      DELETE FROM aiceo.followups WHERE id = f.id;
    END IF;

  WHEN 'reply.received' THEN
    PERFORM aiceo.create_action('interpret:' || v_subject, 'reply.interpret', 'message:' || v_subject,
                                jsonb_build_object('message_id', v_subject), v_corr);

  WHEN 'blocker.detected' THEN
    IF NOT coalesce((aiceo.policy() ->> 'contact_dependency_owner')::boolean, false) THEN RETURN; END IF;
    SELECT dep.id, dep.source_ticket_id, dep.target_ticket_id, tt.assignee_id, st.assignee_id AS blocked_person,
           pp.timezone
      INTO d
      FROM aiceo.dependencies dep
      JOIN aiceo.tickets tt ON tt.id = dep.target_ticket_id
      JOIN aiceo.tickets st ON st.id = dep.source_ticket_id
      LEFT JOIN aiceo.people pp ON pp.id = tt.assignee_id
     WHERE dep.id = v_subject AND dep.resolved_at IS NULL;
    IF d.assignee_id IS NULL OR d.assignee_id = d.blocked_person THEN RETURN; END IF;
    IF cardinality(aiceo.followup_blockers(d.target_ticket_id, aiceo.clock(), true, 'dependency')) > 0 THEN
      PERFORM aiceo.log('blocker.owner_not_contacted', jsonb_build_object('dependency_id', d.id,
        'reasons', to_jsonb(aiceo.followup_blockers(d.target_ticket_id, aiceo.clock(), true, 'dependency'))));
      RETURN;
    END IF;
    INSERT INTO aiceo.followups(ticket_id, person_id, window_key, purpose)
    VALUES (d.target_ticket_id, d.assignee_id, 'dep:' || d.source_ticket_id, 'dependency')
    ON CONFLICT DO NOTHING RETURNING * INTO f;
    IF f.id IS NULL THEN RETURN; END IF;
    v_aid := aiceo.create_action(format('depcontact:%s:%s', d.target_ticket_id, d.source_ticket_id),
               'followup.draft', 'person:' || d.assignee_id,
               jsonb_build_object('person_id', d.assignee_id, 'purpose', 'dependency',
                                  'followup_ids', jsonb_build_array(f.id),
                                  'blocked_ticket_id', d.source_ticket_id), v_corr);
    UPDATE aiceo.followups SET action_id = v_aid WHERE id = f.id;

  WHEN 'report.requested' THEN
    PERFORM aiceo.create_action('report:' || v_subject, 'report.narrative', 'report:' || v_subject,
                                jsonb_build_object('report_id', v_subject), v_corr);

  WHEN 'action.completed' THEN
    -- An interpreted reply may become a Jira comment (off unless the policy enables it).
    PERFORM aiceo.plan_jira_comment(v_subject);

  WHEN 'ticket.synced' THEN
    NULL;  -- informational; reports read domain tables, not event replays
  ELSE
    RAISE EXCEPTION 'unknown event type %', p_type USING ERRCODE = 'AC001';
  END CASE;
END $$;

-- Executor: dispatch the new action kind.
CREATE OR REPLACE PROCEDURE aiceo.execute_next_action(p_lane text DEFAULT 'llm', p_max integer DEFAULT 1)
LANGUAGE plpgsql AS $$
DECLARE
  c   record;
  v_r text;
  i   integer;
BEGIN
  IF p_lane NOT IN ('llm', 'io') THEN RAISE EXCEPTION 'unknown lane %', p_lane; END IF;
  INSERT INTO aiceo.heartbeats(job, at) VALUES ('execute_' || p_lane, now())
  ON CONFLICT (job) DO UPDATE SET at = EXCLUDED.at;
  COMMIT;
  IF p_lane = 'io' AND aiceo.flag('outbound_enabled') AND NOT aiceo.flag('paused') THEN
    PERFORM aiceo.reconcile_uncertain();
    COMMIT;
  END IF;
  FOR i IN 1..p_max LOOP
    SELECT * INTO c FROM aiceo.claim_next_action(p_lane);
    COMMIT;
    EXIT WHEN c.id IS NULL;
    IF c.kind = 'followup.draft' THEN
      v_r := aiceo.run_followup_draft(c.id, c.claim_token);
    ELSIF c.kind = 'reply.interpret' THEN
      v_r := aiceo.run_reply_interpret(c.id, c.claim_token);
    ELSIF c.kind = 'report.narrative' THEN
      v_r := aiceo.run_report_narrative(c.id, c.claim_token);
    ELSIF c.kind = 'slack.post' THEN
      v_r := aiceo.prepare_slack_post(c.id, c.claim_token);
      COMMIT;
      IF v_r = 'sending' THEN
        v_r := aiceo.deliver_slack_post(c.id, c.claim_token);
      END IF;
    ELSIF c.kind = 'jira.comment' THEN
      v_r := aiceo.run_jira_comment(c.id, c.claim_token);
    END IF;
    COMMIT;
  END LOOP;
END $$;

-- Fixed-schema policy update, now including the Jira comment switch.
CREATE OR REPLACE FUNCTION aiceo.update_policy(p_patch jsonb, p_actor text DEFAULT current_user) RETURNS text[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  v_schema jsonb := '{"type":"object","additionalProperties":false,"properties":{
    "inactivity_business_days":{"type":"integer"},"cooldown_hours":{"type":"integer"},
    "max_followups_per_ticket_7d":{"type":"integer"},"max_reminders_per_person_day":{"type":"integer"},
    "working_hours_start":{"type":"string","maxLength":5},"working_hours_end":{"type":"string","maxLength":5},
    "contact_dependency_owner":{"type":"boolean"},"report_local_hour":{"type":"integer"},
    "unanswered_timeout_hours":{"type":"integer"},"post_updates_to_jira":{"type":"boolean"}}}';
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
