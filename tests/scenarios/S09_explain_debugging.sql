-- S09: Debugging states with explain() (fixed UTC, v1/v2 compatibility, - 'points')
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TimeZone = 'Asia/Taipei';

DO $$
DECLARE
  j jsonb; d_v1 float8; has_pts boolean;
BEGIN
  SELECT yunbao.explain(yunbao.counter_agg(ts, kwh)) INTO j
  FROM (VALUES ('2026-12-01 00:00+08'::timestamptz, 100.0), ('2026-12-01 01:00+08', 105.0)) v(ts, kwh);
  IF j->>'timezone' <> 'UTC' OR j->>'first_ts' <> '2026-11-30T16:00:00+00:00' THEN
    RAISE EXCEPTION 'S09 failed: explain=%', j;
  END IF;

  -- v1 state JSON literal remains readable
  SELECT yunbao.delta('{"v":1,"policy":"reset","n":2,"first_ts":849456000000000,"first_val":10.0,"first_epoch":null,"last_ts":849459600000000,"last_val":12.5,"last_epoch":null,"delta":2.5,"drops":0,"epoch_changes":0}'::yunbao.counter_state)
  INTO d_v1;
  IF abs(d_v1 - 2.5) > 1e-9 THEN RAISE EXCEPTION 'S09 v1 failed: %', d_v1; END IF;

  SELECT (yunbao.explain(yunbao.counter_series_agg(ts, kwh)) - 'points') ? 'points' INTO has_pts
  FROM (VALUES ('2026-12-01 00:00+08'::timestamptz, 100.0), ('2026-12-01 01:00+08', 105.0)) v(ts, kwh);
  IF has_pts THEN RAISE EXCEPTION 'S09 points strip failed'; END IF;

  RAISE NOTICE 'S09 PASS: explain fixed UTC (%), v1 readable (delta=%), -points strips points', j->>'first_ts', d_v1;
END $$;
COMMIT;
