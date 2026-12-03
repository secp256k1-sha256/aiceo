-- 0005: Jira Cloud read-only connector.
SET LOCAL ROLE aiceo_owner;

-- ADF (Atlassian Document Format) to bounded plain text. Never renders markup.
CREATE FUNCTION aiceo.adf_to_text(p_doc jsonb, p_max integer DEFAULT 4000) RETURNS text
LANGUAGE sql IMMUTABLE
RETURN left(CASE
  WHEN p_doc IS NULL OR jsonb_typeof(p_doc) = 'null' THEN ''
  WHEN jsonb_typeof(p_doc) = 'string' THEN p_doc #>> '{}'
  ELSE coalesce((SELECT string_agg(t #>> '{}', ' ')
                   FROM jsonb_path_query(p_doc, 'strict $.**.text') AS t
                  WHERE jsonb_typeof(t) = 'string'), '')
END, p_max);

-- Untrusted JSON: treat anything that is not an array as empty.
CREATE FUNCTION aiceo.jarr(p jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE
RETURN CASE WHEN jsonb_typeof(p) = 'array' THEN p ELSE '[]'::jsonb END;

CREATE FUNCTION aiceo.jira_ts(p text) RETURNS timestamptz LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  RETURN p::timestamptz;
EXCEPTION WHEN others THEN
  RETURN NULL;
END $$;

-- Upsert one issue from search/issue JSON. Returns the ticket id.
CREATE FUNCTION aiceo.jira_upsert_issue(p_integration_id uuid, p_issue jsonb) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  f          jsonb := coalesce(p_issue -> 'fields', '{}');
  v_key      text := p_issue ->> 'key';
  v_id       uuid;
  v_old_hash text;
  v_hash     text;
  v_cat      text;
  v_progress timestamptz;
  v_assignee text := f #>> '{assignee,accountId}';
  v_person   uuid;
  v_link     jsonb;
BEGIN
  IF v_key IS NULL OR v_key !~ '^[A-Z][A-Z0-9_]*-[0-9]+$' OR (p_issue ->> 'id') IS NULL THEN
    RAISE EXCEPTION 'malformed Jira issue' USING ERRCODE = 'AC001';
  END IF;
  v_cat := CASE f #>> '{status,statusCategory,key}'
             WHEN 'new' THEN 'new' WHEN 'indeterminate' THEN 'indeterminate' WHEN 'done' THEN 'done'
             ELSE 'unknown' END;

  -- Meaningful progress = creation, comments, status transitions. Not metadata edits.
  SELECT max(ts) INTO v_progress FROM (
    SELECT aiceo.jira_ts(f ->> 'created') AS ts
    UNION ALL
    SELECT aiceo.jira_ts(c ->> 'created') FROM jsonb_array_elements(aiceo.jarr(f #> '{comment,comments}')) c
    UNION ALL
    SELECT aiceo.jira_ts(h ->> 'created')
      FROM jsonb_array_elements(aiceo.jarr(p_issue #> '{changelog,histories}')) h
     WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(aiceo.jarr(h -> 'items')) it WHERE it ->> 'field' = 'status')
  ) s;

  SELECT person_id INTO v_person FROM aiceo.identities
   WHERE integration_id = p_integration_id AND external_id = v_assignee AND verified_at IS NOT NULL;

  v_hash := md5(concat_ws('|', v_key, f ->> 'summary', f #>> '{status,name}', v_assignee, v_progress::text,
                          f #>> '{priority,name}'));

  SELECT id, content_hash INTO v_id, v_old_hash FROM aiceo.tickets
   WHERE integration_id = p_integration_id AND external_id = p_issue ->> 'id';

  INSERT INTO aiceo.tickets AS t (integration_id, external_id, key, project_key, title, status, status_category,
         priority, assignee_external_id, assignee_id, created_at_source, updated_at, last_progress_at,
         description, payload, content_hash, synced_at, missing_since)
  VALUES (p_integration_id, p_issue ->> 'id', v_key, split_part(v_key, '-', 1), left(coalesce(f ->> 'summary', ''), 500),
          coalesce(f #>> '{status,name}', 'Unknown'), v_cat, f #>> '{priority,name}', v_assignee, v_person,
          aiceo.jira_ts(f ->> 'created'), aiceo.jira_ts(f ->> 'updated'), v_progress,
          aiceo.adf_to_text(f -> 'description'),
          jsonb_build_object('links', coalesce((
            SELECT jsonb_agg(jsonb_build_object('type', l #>> '{type,name}', 'inward', l #>> '{inwardIssue,key}',
                                                'outward', l #>> '{outwardIssue,key}'))
              FROM jsonb_array_elements(aiceo.jarr(f -> 'issuelinks')) l), '[]')),
          v_hash, now(), NULL)
  ON CONFLICT (integration_id, external_id) DO UPDATE SET
    key = EXCLUDED.key, project_key = EXCLUDED.project_key, title = EXCLUDED.title, status = EXCLUDED.status,
    status_category = EXCLUDED.status_category, priority = EXCLUDED.priority,
    assignee_external_id = EXCLUDED.assignee_external_id, assignee_id = EXCLUDED.assignee_id,
    created_at_source = EXCLUDED.created_at_source, updated_at = EXCLUDED.updated_at,
    last_progress_at = EXCLUDED.last_progress_at, description = EXCLUDED.description,
    payload = EXCLUDED.payload, content_hash = EXCLUDED.content_hash, synced_at = now(), missing_since = NULL
  RETURNING id INTO v_id;

  -- "is blocked by" links become dependencies when the blocker is known locally.
  FOR v_link IN SELECT l FROM jsonb_array_elements(aiceo.jarr(f -> 'issuelinks')) l
                 WHERE l #>> '{type,inward}' = 'is blocked by' AND l ? 'inwardIssue' LOOP
    INSERT INTO aiceo.dependencies(source_ticket_id, target_ticket_id, origin, evidence)
    SELECT v_id, t.id, 'jira_link', jsonb_build_object('link_type', v_link #>> '{type,name}')
      FROM aiceo.tickets t
     WHERE t.integration_id = p_integration_id AND t.key = v_link #>> '{inwardIssue,key}' AND t.id <> v_id
    ON CONFLICT (source_ticket_id, target_ticket_id) DO NOTHING;
  END LOOP;

  -- A dependency is resolved only when Jira confirms the blocker is done.
  UPDATE aiceo.dependencies SET resolved_at = now()
   WHERE target_ticket_id = v_id AND resolved_at IS NULL AND v_cat = 'done';
  UPDATE aiceo.dependencies SET resolved_at = NULL
   WHERE target_ticket_id = v_id AND resolved_at IS NOT NULL AND v_cat <> 'done';

  IF v_old_hash IS DISTINCT FROM v_hash THEN
    PERFORM aiceo.emit('ticket.synced', v_id, jsonb_build_object('key', v_key));
  END IF;
  RETURN v_id;
END $$;

-- One bounded page of the incremental scan. Returns 'more', 'done' or 'stop'.
CREATE FUNCTION aiceo.jira_sync_page(p_integration_id uuid) RETURNS text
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
    s.scan_query := format('project in (%s) AND updated >= "-%sm" ORDER BY updated ASC, key ASC', v_projects, v_minutes);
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
           scan_started_at = NULL, pages_in_scan = 0, last_run_at = now(), last_success_at = now(), last_error = NULL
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

-- Scheduled: bounded pages per integration per invocation, one commit per page.
CREATE PROCEDURE aiceo.sync_jira(p_max_pages integer DEFAULT 5)
LANGUAGE plpgsql AS $$
DECLARE
  v_ids uuid[];
  v_id  uuid;
  v_r   text;
  v_n   integer;
BEGIN
  SELECT array_agg(id) INTO v_ids FROM aiceo.integrations
   WHERE kind = 'jira' AND enabled AND (backoff_until IS NULL OR backoff_until <= now());
  COMMIT;
  FOREACH v_id IN ARRAY coalesce(v_ids, '{}') LOOP
    v_n := 0;
    LOOP
      v_r := aiceo.jira_sync_page(v_id);
      COMMIT;
      v_n := v_n + 1;
      EXIT WHEN v_r <> 'more' OR v_n >= p_max_pages;
    END LOOP;
  END LOOP;
END $$;

-- Re-read one issue just before a side effect. Returns 'ok', 'missing' or 'error'.
CREATE FUNCTION aiceo.jira_refresh_issue(p_ticket_id uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  t     aiceo.tickets%ROWTYPE;
  v_res aiceo_private.http_result;
  v_j   jsonb;
BEGIN
  SELECT * INTO t FROM aiceo.tickets WHERE id = p_ticket_id;
  v_res := aiceo_private.http_call(t.integration_id, 'jira.issue', t.key,
             jsonb_build_object('fields', 'summary,status,assignee,updated,created,priority,issuelinks,comment'));
  v_j := aiceo_private.json_body(v_res);
  IF v_res.status IN (404, 410) THEN
    -- Deleted or no longer visible: never evidence of "no work", just stop asking.
    UPDATE aiceo.tickets SET missing_since = coalesce(missing_since, now()) WHERE id = t.id;
    PERFORM aiceo.log('jira.ticket_missing', jsonb_build_object('ticket', t.key), 'warning');
    RETURN 'missing';
  ELSIF v_res.error IS NULL AND v_res.status = 200 AND v_j ? 'key' THEN
    PERFORM aiceo.jira_upsert_issue(t.integration_id, v_j);
    RETURN 'ok';
  END IF;
  PERFORM aiceo_private.note_result(t.integration_id, false,
    'jira.issue ' || coalesce(v_res.error, format('http %s', v_res.status)),
    coalesce(v_res.status IN (401, 403), false),
    CASE WHEN v_res.status = 429 THEN aiceo_private.retry_after_s(v_res, 60) END);
  RETURN 'error';
END $$;

GRANT EXECUTE ON FUNCTION aiceo.adf_to_text(jsonb, integer), aiceo.jira_ts(text), aiceo.jarr(jsonb),
  aiceo.jira_upsert_issue(uuid, jsonb), aiceo.jira_sync_page(uuid), aiceo.jira_refresh_issue(uuid) TO aiceo_worker;
GRANT EXECUTE ON PROCEDURE aiceo.sync_jira(integer) TO aiceo_worker;
