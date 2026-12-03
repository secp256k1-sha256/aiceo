-- 0009: scheduling. Defines the routines only; scripts/install.sh activates them
-- as the very last install step (after migrations, assets and prompts).
-- These routines belong to the install role (they create jobs for aiceo_worker).

CREATE FUNCTION aiceo.schedule_jobs(p_fast boolean DEFAULT false) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE
  j record;
  v_n integer := 0;
BEGIN
  PERFORM aiceo.unschedule_jobs();
  -- PgQue registers its own ticker, retry and rotation jobs; never recreate them.
  PERFORM pgque.start();
  FOR j IN SELECT * FROM (VALUES
      ('aiceo-jira-sync',   CASE WHEN p_fast THEN '20 seconds' ELSE '*/5 * * * *' END, 'CALL aiceo.sync_jira()'),
      ('aiceo-slack-poll',  CASE WHEN p_fast THEN '10 seconds' ELSE '*/2 * * * *' END, 'CALL aiceo.poll_slack()'),
      ('aiceo-stale',       CASE WHEN p_fast THEN '15 seconds' ELSE '0 * * * *' END,   'SELECT aiceo.find_stale_tickets()'),
      ('aiceo-consume',     CASE WHEN p_fast THEN '2 seconds'  ELSE '10 seconds' END,  'SELECT aiceo.consume_events()'),
      ('aiceo-execute-llm', CASE WHEN p_fast THEN '3 seconds'  ELSE '15 seconds' END,  'CALL aiceo.execute_next_action(''llm'')'),
      ('aiceo-execute-io',  CASE WHEN p_fast THEN '3 seconds'  ELSE '15 seconds' END,  'CALL aiceo.execute_next_action(''io'')'),
      ('aiceo-recover',     CASE WHEN p_fast THEN '30 seconds' ELSE '*/5 * * * *' END, 'SELECT aiceo.recover_expired_actions()'),
      ('aiceo-checks',      CASE WHEN p_fast THEN '30 seconds' ELSE '*/5 * * * *' END, 'CALL aiceo.check_integrations()'),
      -- Hourly; each manager's local reporting hour and DST are evaluated in SQL.
      ('aiceo-daily',       CASE WHEN p_fast THEN '30 seconds' ELSE '5 * * * *' END,                                               'SELECT aiceo.request_daily_report()'),
      ('aiceo-retention',   '30 3 * * *',                                              'SELECT aiceo.purge_old_data(), aiceo.purge_cron_history()')
    ) AS t(name, sched, cmd) LOOP
    PERFORM cron.schedule_in_database(j.name, j.sched, j.cmd, current_database(), 'aiceo_worker', true);
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END $$;

CREATE FUNCTION aiceo.unschedule_jobs(p_include_pgque boolean DEFAULT false) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE v_id bigint; v_n integer := 0;
BEGIN
  FOR v_id IN SELECT jobid FROM cron.job WHERE jobname LIKE 'aiceo-%' LOOP
    PERFORM cron.unschedule(v_id);
    v_n := v_n + 1;
  END LOOP;
  IF p_include_pgque THEN PERFORM pgque.stop(); END IF;
  RETURN v_n;
END $$;

REVOKE EXECUTE ON FUNCTION aiceo.schedule_jobs(boolean), aiceo.unschedule_jobs(boolean) FROM PUBLIC;
