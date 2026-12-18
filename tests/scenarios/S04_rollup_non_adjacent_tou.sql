-- S04: Summing peak-only states with rollup gap => 'skip' vs 'bridge' trap
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TimeZone = 'Asia/Taipei';

CREATE TEMP TABLE peak_states (cs yunbao.counter_state);
-- Day 1 peak 08:00..12:00: 100 -> 110 (10 kWh)
INSERT INTO peak_states
SELECT yunbao.counter_agg(ts, kwh, 'reset', NULL, tstzrange('2026-12-01 08:00+08', '2026-12-01 12:00+08', '[)'))
FROM (VALUES ('2026-12-01 08:00+08'::timestamptz, 100.0), ('2026-12-01 12:00+08', 110.0)) v(ts, kwh);
-- Day 2 peak 08:00..12:00: 200 -> 215 (15 kWh; 90 kWh between them is non-peak!)
INSERT INTO peak_states
SELECT yunbao.counter_agg(ts, kwh, 'reset', NULL, tstzrange('2026-12-02 08:00+08', '2026-12-02 12:00+08', '[)'))
FROM (VALUES ('2026-12-02 08:00+08'::timestamptz, 200.0), ('2026-12-02 12:00+08', 215.0)) v(ts, kwh);

DO $$
DECLARE
  d_skip float8; d_bridge float8; gaps bigint;
BEGIN
  SELECT yunbao.delta(r), yunbao.skipped_gaps(r) INTO d_skip, gaps
  FROM (SELECT yunbao.rollup(cs, NULL, 'skip') r FROM peak_states) q;
  SELECT yunbao.delta(yunbao.rollup(cs, NULL, 'bridge')) INTO d_bridge FROM peak_states;
  IF abs(d_skip - 25.0) > 1e-9 OR gaps <> 1 OR abs(d_bridge - 115.0) > 1e-9 THEN
    RAISE EXCEPTION 'S04 failed: skip=% gaps=% bridge=%', d_skip, gaps, d_bridge;
  END IF;
  RAISE NOTICE 'S04 PASS: peak-only skip = % (gaps=%), bridge wrongly includes off-peak = % (4.6x)', d_skip, gaps, d_bridge;
END $$;
COMMIT;
