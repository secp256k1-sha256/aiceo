-- 0006: Slack Web API over REST polling (bot token, DMs only, no websockets).
SET LOCAL ROLE aiceo_owner;

-- Slack mrkdwn control characters.
CREATE FUNCTION aiceo.slack_escape(p text) RETURNS text LANGUAGE sql IMMUTABLE
RETURN replace(replace(replace(p, '&', '&amp;'), '<', '&lt;'), '>', '&gt;');

CREATE TYPE aiceo_private.slack_result AS (
  ok        boolean,
  body      jsonb,
  error     text,
  status    integer,
  retry_s   integer,
  auth_fail boolean,
  sent_unknown boolean   -- the request may have been processed (timeout / 5xx)
);

-- HTTP status AND the JSON ok flag; HTTP 200 may still carry an API error.
CREATE FUNCTION aiceo_private.slack_call(p_integration_id uuid, p_op text, p_query jsonb DEFAULT NULL,
                                         p_body jsonb DEFAULT NULL, p_allow_disabled boolean DEFAULT false)
RETURNS aiceo_private.slack_result LANGUAGE plpgsql AS $$
DECLARE
  v_res aiceo_private.http_result;
  v_j   jsonb;
  r     aiceo_private.slack_result;
BEGIN
  v_res := aiceo_private.http_call(p_integration_id, p_op, NULL, p_query, p_body, 20000, 10000, p_allow_disabled);
  v_j := aiceo_private.json_body(v_res);
  r.status := v_res.status;
  r.body := v_j;
  r.auth_fail := false;
  r.sent_unknown := false;
  IF v_res.error IS NOT NULL THEN
    r.ok := false; r.error := 'transport: ' || v_res.error;
    -- Refused/failed connections never reached Slack; timeouts might have.
    r.sent_unknown := v_res.error !~* '(refused|resolve|dns|integration_disabled|base_url_rejected|ca_bundle|connection failure)';
  ELSIF v_res.status = 429 THEN
    r.ok := false; r.error := 'ratelimited'; r.retry_s := aiceo_private.retry_after_s(v_res, 30);
  ELSIF v_res.status >= 500 THEN
    r.ok := false; r.error := format('http %s', v_res.status); r.sent_unknown := true; r.retry_s := 60;
  ELSIF v_res.status <> 200 OR v_j IS NULL THEN
    r.ok := false; r.error := format('http %s', v_res.status);
  ELSIF coalesce((v_j ->> 'ok')::boolean, false) THEN
    r.ok := true;
  ELSE
    r.ok := false; r.error := coalesce(v_j ->> 'error', 'unknown_error');
    IF r.error = 'ratelimited' THEN r.retry_s := aiceo_private.retry_after_s(v_res, 30); END IF;
    r.auth_fail := r.error IN ('invalid_auth','not_authed','account_inactive','token_revoked','token_expired',
                               'missing_scope','no_permission','not_allowed_token_type','ekm_access_denied');
  END IF;
  IF NOT r.ok THEN
    PERFORM aiceo_private.note_result(p_integration_id, false, p_op || ' ' || r.error, r.auth_fail, r.retry_s);
  ELSE
    PERFORM aiceo_private.note_result(p_integration_id, true);
  END IF;
  RETURN r;
END $$;

-- Verify the bot token and record workspace / bot identity.
CREATE FUNCTION aiceo_private.slack_auth_test(p_integration_id uuid) RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE r aiceo_private.slack_result;
BEGIN
  r := aiceo_private.slack_call(p_integration_id, 'slack.auth_test', NULL, '{}'::jsonb, true);
  IF r.ok THEN
    UPDATE aiceo.integrations
       SET config = config || jsonb_build_object('team_id', r.body ->> 'team_id', 'bot_user_id', r.body ->> 'user_id',
                                                 'bot_id', r.body ->> 'bot_id', 'verified_at', now())
     WHERE id = p_integration_id;
  END IF;
  RETURN r.ok;
END $$;

-- Open (or reuse) the bot DM with a verified, mapped person.
CREATE FUNCTION aiceo_private.slack_open_dm(p_integration_id uuid, p_person_id uuid) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  v_user text;
  v_conv uuid;
  r      aiceo_private.slack_result;
BEGIN
  SELECT external_id INTO v_user FROM aiceo.identities
   WHERE person_id = p_person_id AND integration_id = p_integration_id AND verified_at IS NOT NULL;
  IF v_user IS NULL THEN RETURN NULL; END IF;
  SELECT id INTO v_conv FROM aiceo.conversations WHERE integration_id = p_integration_id AND person_id = p_person_id;
  IF v_conv IS NOT NULL THEN RETURN v_conv; END IF;
  r := aiceo_private.slack_call(p_integration_id, 'slack.conversations_open', NULL, jsonb_build_object('users', v_user));
  IF NOT r.ok OR (r.body #>> '{channel,id}') IS NULL THEN RETURN NULL; END IF;
  INSERT INTO aiceo.conversations(integration_id, person_id, external_channel_id)
  VALUES (p_integration_id, p_person_id, r.body #>> '{channel,id}')
  ON CONFLICT (integration_id, external_channel_id) DO UPDATE SET person_id = EXCLUDED.person_id
  RETURNING id INTO v_conv;
  RETURN v_conv;
END $$;

-- Fetch every page of a history/replies listing. NULL when any page failed,
-- so a poll is never marked complete after a pagination failure.
CREATE FUNCTION aiceo_private.slack_list_all(p_integration_id uuid, p_op text, p_query jsonb, p_max_pages integer DEFAULT 5)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_all    jsonb := '[]';
  v_cursor text;
  v_page   integer := 0;
  r        aiceo_private.slack_result;
BEGIN
  LOOP
    r := aiceo_private.slack_call(p_integration_id, p_op, p_query || jsonb_strip_nulls(jsonb_build_object('cursor', v_cursor)));
    IF NOT r.ok THEN RETURN NULL; END IF;
    v_all := v_all || coalesce(r.body -> 'messages', '[]');
    v_cursor := nullif(r.body #>> '{response_metadata,next_cursor}', '');
    v_page := v_page + 1;
    EXIT WHEN v_cursor IS NULL;
    IF v_page >= p_max_pages THEN RETURN NULL; END IF;
  END LOOP;
  RETURN v_all;
END $$;

-- Store new human messages of one conversation; emits reply.received per message.
CREATE FUNCTION aiceo.slack_ingest(p_conversation_id uuid, p_messages jsonb) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE
  c      aiceo.conversations%ROWTYPE;
  v_bot  text;
  m      jsonb;
  v_id   uuid;
  v_n    integer := 0;
BEGIN
  SELECT * INTO c FROM aiceo.conversations WHERE id = p_conversation_id;
  SELECT config ->> 'bot_user_id' INTO v_bot FROM aiceo.integrations WHERE id = c.integration_id;
  FOR m IN SELECT x FROM jsonb_array_elements(p_messages) x
            WHERE x ->> 'ts' ~ '^[0-9]+\.[0-9]+$'
            ORDER BY (x ->> 'ts')::numeric LOOP
    -- Ignore our own bot, other bots and system subtypes.
    CONTINUE WHEN m ? 'bot_id' OR m ->> 'user' IS NOT DISTINCT FROM v_bot OR m ? 'subtype';
    -- Only the mapped person's messages belong to this DM conversation.
    CONTINUE WHEN NOT EXISTS (SELECT 1 FROM aiceo.identities
                               WHERE person_id = c.person_id AND integration_id = c.integration_id
                                 AND external_id = m ->> 'user');
    -- Thread parent returned by conversations.replies is our own post; skip it above.
    INSERT INTO aiceo.messages(conversation_id, external_ts, thread_ts, sender_external_id, text)
    VALUES (c.id, m ->> 'ts', CASE WHEN m ->> 'thread_ts' IS DISTINCT FROM m ->> 'ts' THEN m ->> 'thread_ts' END,
            m ->> 'user', left(coalesce(m ->> 'text', ''), 4000))
    ON CONFLICT (conversation_id, external_ts) DO NOTHING
    RETURNING id INTO v_id;
    IF FOUND THEN
      PERFORM aiceo.emit('reply.received', v_id, jsonb_build_object('conversation_id', c.id));
      v_n := v_n + 1;
    END IF;
  END LOOP;
  RETURN v_n;
END $$;

-- Poll one active conversation (main history plus open follow-up threads).
CREATE FUNCTION aiceo.slack_poll_conversation(p_conversation_id uuid) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE
  c       aiceo.conversations%ROWTYPE;
  v_hist  jsonb;
  v_rep   jsonb;
  v_all   jsonb := '[]';
  v_max   text;
  f       record;
  v_n     integer;
BEGIN
  SELECT * INTO c FROM aiceo.conversations WHERE id = p_conversation_id FOR UPDATE SKIP LOCKED;
  IF NOT FOUND THEN RETURN 0; END IF;

  v_hist := aiceo_private.slack_list_all(c.integration_id, 'slack.history',
              jsonb_strip_nulls(jsonb_build_object('channel', c.external_channel_id, 'oldest', c.last_cursor,
                                                   'limit', '100')));
  IF v_hist IS NULL THEN
    UPDATE aiceo.conversations SET next_poll_at = now() + interval '5 minutes', last_polled_at = now() WHERE id = c.id;
    RETURN 0;
  END IF;
  v_all := v_hist;

  FOR f IN SELECT DISTINCT slack_ts FROM aiceo.followups
            WHERE conversation_id = c.id AND state = 'asked' AND slack_ts IS NOT NULL LOOP
    v_rep := aiceo_private.slack_list_all(c.integration_id, 'slack.replies',
               jsonb_build_object('channel', c.external_channel_id, 'ts', f.slack_ts, 'limit', '100'));
    IF v_rep IS NULL THEN
      UPDATE aiceo.conversations SET next_poll_at = now() + interval '5 minutes', last_polled_at = now() WHERE id = c.id;
      RETURN 0;
    END IF;
    v_all := v_all || (SELECT coalesce(jsonb_agg(x), '[]') FROM jsonb_array_elements(v_rep) x WHERE x ->> 'ts' <> f.slack_ts);
  END LOOP;

  v_n := aiceo.slack_ingest(c.id, v_all);
  SELECT max(x ->> 'ts') FILTER (WHERE x ->> 'ts' ~ '^[0-9]+\.[0-9]+$')
    INTO v_max FROM jsonb_array_elements(v_hist) x;
  UPDATE aiceo.conversations
     SET last_cursor = CASE WHEN v_max IS NOT NULL AND (last_cursor IS NULL OR v_max::numeric > last_cursor::numeric)
                            THEN v_max ELSE last_cursor END,
         poll_interval_s = CASE WHEN v_n > 0 THEN 120 ELSE least(poll_interval_s * 2, 1800) END,
         next_poll_at = now() + make_interval(secs => CASE WHEN v_n > 0 THEN 120 ELSE least(poll_interval_s * 2, 1800) END),
         last_polled_at = now()
   WHERE id = c.id;
  RETURN v_n;
END $$;

-- Scheduled: poll only conversations with a pending question, bounded per run.
CREATE PROCEDURE aiceo.poll_slack(p_max_conversations integer DEFAULT 20)
LANGUAGE plpgsql AS $$
DECLARE
  v_ids uuid[];
  v_id  uuid;
BEGIN
  SELECT array_agg(c.id ORDER BY c.next_poll_at) INTO v_ids
    FROM (SELECT c.id, c.next_poll_at FROM aiceo.conversations c
            JOIN aiceo.integrations i ON i.id = c.integration_id
           WHERE i.enabled AND (i.backoff_until IS NULL OR i.backoff_until <= now())
             AND c.active_until > now() AND c.next_poll_at <= now()
           ORDER BY c.next_poll_at LIMIT p_max_conversations) c;
  COMMIT;
  FOREACH v_id IN ARRAY coalesce(v_ids, '{}') LOOP
    PERFORM aiceo.slack_poll_conversation(v_id);
    COMMIT;
  END LOOP;
END $$;

GRANT EXECUTE ON FUNCTION aiceo.slack_escape(text), aiceo.slack_ingest(uuid, jsonb),
  aiceo.slack_poll_conversation(uuid) TO aiceo_worker;
GRANT EXECUTE ON FUNCTION aiceo_private.slack_call(uuid, text, jsonb, jsonb, boolean),
  aiceo_private.slack_auth_test(uuid), aiceo_private.slack_open_dm(uuid, uuid),
  aiceo_private.slack_list_all(uuid, text, jsonb, integer) TO aiceo_worker;
GRANT EXECUTE ON PROCEDURE aiceo.poll_slack(integer) TO aiceo_worker;
