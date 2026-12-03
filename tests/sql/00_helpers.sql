-- Test helpers (test database only).
\set ON_ERROR_STOP 1
SET client_min_messages = warning;
DROP SCHEMA IF EXISTS aiceo_test CASCADE;
CREATE SCHEMA aiceo_test;
GRANT USAGE ON SCHEMA aiceo_test TO aiceo_worker, aiceo_http;

CREATE TABLE aiceo_test.results (id serial, suite text, name text, ok boolean, detail text, at timestamptz DEFAULT now());
GRANT INSERT, SELECT ON aiceo_test.results TO aiceo_worker, aiceo_http;
GRANT USAGE ON SEQUENCE aiceo_test.results_id_seq TO aiceo_worker, aiceo_http;

CREATE FUNCTION aiceo_test.check(p_suite text, p_name text, p_ok boolean, p_detail text DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO aiceo_test.results(suite, name, ok, detail) VALUES (p_suite, p_name, coalesce(p_ok, false), p_detail);
  IF NOT coalesce(p_ok, false) THEN
    RAISE EXCEPTION 'FAIL [%] %: %', p_suite, p_name, coalesce(p_detail, '');
  END IF;
  RETURN format('PASS [%s] %s', p_suite, p_name);
END $$;
GRANT EXECUTE ON FUNCTION aiceo_test.check(text, text, boolean, text) TO aiceo_worker, aiceo_http;

-- Expect an error: returns true when p_sql raises.
CREATE FUNCTION aiceo_test.raises(p_sql text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN false;
EXCEPTION WHEN others THEN
  RETURN true;
END $$;
GRANT EXECUTE ON FUNCTION aiceo_test.raises(text) TO aiceo_worker, aiceo_http;

-- Make queued events visible to consumers immediately.
CREATE FUNCTION aiceo_test.tick() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pgque.force_next_tick('aiceo_events');
  PERFORM pgque.ticker();
END $$;
