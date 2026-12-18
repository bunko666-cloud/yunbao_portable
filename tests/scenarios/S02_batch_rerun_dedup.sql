-- S02: Batch rerun inserts duplicate daily counter_state rows
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TimeZone = 'Asia/Taipei';

CREATE TEMP TABLE daily_states (day date, cs yunbao.counter_state);
INSERT INTO daily_states
SELECT '2026-12-01', yunbao.counter_agg(ts, kwh, 'reset', NULL, tstzrange('2026-12-01 00:00+08', '2026-12-02 00:00+08', '[)'))
FROM (VALUES ('2026-12-01 00:00+08'::timestamptz, 100.0), ('2026-12-01 23:45+08', 120.0)) v(ts, kwh);
-- duplicate rerun of 2026-12-01
INSERT INTO daily_states SELECT * FROM daily_states WHERE day = '2026-12-01';
INSERT INTO daily_states
SELECT '2026-12-02', yunbao.counter_agg(ts, kwh, 'reset', NULL, tstzrange('2026-12-02 00:00+08', '2026-12-03 00:00+08', '[)'))
FROM (VALUES ('2026-12-02 00:00+08'::timestamptz, 121.0), ('2026-12-02 23:45+08', 150.0)) v(ts, kwh);

DO $$
DECLARE
  d float8; got_err boolean := false;
BEGIN
  BEGIN
    PERFORM yunbao.rollup(cs) FROM daily_states;
  EXCEPTION WHEN OTHERS THEN
    got_err := true;
  END;
  IF NOT got_err THEN RAISE EXCEPTION 'S02: default rollup should reject duplicate state'; END IF;

  SELECT yunbao.delta(yunbao.rollup(cs, 'skip_identical', NULL)) INTO d FROM daily_states;
  IF abs(d - 50.0) > 1e-9 THEN RAISE EXCEPTION 'S02: expected 50.0, got %', d; END IF;
  RAISE NOTICE 'S02 PASS: default errors on duplicate; skip_identical delta = %', d;
END $$;
COMMIT;
