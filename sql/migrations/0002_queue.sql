-- 0002: PgQue event stream. Requires vendor/pgque/pgque.sql installed beforehand.
-- Queue creation runs as the install role (PgQue admin API).
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pgque.get_queue_info() WHERE queue_name = 'aiceo_events') THEN
    PERFORM pgque.create_queue('aiceo_events');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pgque.get_consumer_info('aiceo_events', 'management')) THEN
    PERFORM pgque.subscribe('aiceo_events', 'management');
  END IF;
END $$;
-- The worker produces and consumes. Never grant these roles to HTTP clients.
GRANT pgque_reader, pgque_writer TO aiceo_worker;

SET LOCAL ROLE aiceo_owner;

-- Emit one event inside the caller's transaction, so it commits atomically
-- with the domain change it describes. Payloads carry ids only, never tokens
-- or employee message text.
CREATE FUNCTION aiceo.emit(p_event_type text, p_subject_id uuid, p_extra jsonb DEFAULT '{}',
                           p_correlation_id uuid DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v_payload jsonb;
BEGIN
  IF p_event_type NOT IN ('ticket.synced','ticket.stale','reply.received','blocker.detected',
                          'report.requested','action.completed') THEN
    RAISE EXCEPTION 'unknown event type %', p_event_type;
  END IF;
  v_payload := jsonb_build_object(
    'schema_version', 1,
    'event_id', gen_random_uuid(),
    'event_type', p_event_type,
    'subject_id', p_subject_id,
    'occurred_at', now(),
    'correlation_id', coalesce(p_correlation_id, gen_random_uuid())) || coalesce(p_extra, '{}');
  RETURN pgque.send('aiceo_events', p_event_type, v_payload);
END $$;
GRANT EXECUTE ON FUNCTION aiceo.emit(text, uuid, jsonb, uuid) TO aiceo_worker;
