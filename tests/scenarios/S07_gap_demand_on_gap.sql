-- S07: Demand during outage — on_gap 'interpolate' vs 'null'
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TimeZone = 'Asia/Taipei';

CREATE TEMP TABLE demand_kwh (ts timestamptz, kwh float8);
INSERT INTO demand_kwh VALUES
  ('2026-12-01 00:00+08', 100.0),
  ('2026-12-01 00:15+08', 102.0), -- 8 kW
  ('2026-12-01 01:00+08', 108.0); -- 45m gap (> 20m max_gap)

DO $$
DECLARE
  sum_interp float8; null_cnt int;
BEGIN
  SELECT sum(usage) INTO sum_interp
  FROM (SELECT yunbao.counter_series_agg(ts, kwh) s FROM demand_kwh) q,
       LATERAL yunbao.bucket_usage(q.s, '2026-12-01 00:00+08', '2026-12-01 01:00+08', '15 minutes', '20 minutes', 'interpolate');
  SELECT count(*) FILTER (WHERE demand IS NULL AND status = 'gap') INTO null_cnt
  FROM (SELECT yunbao.counter_series_agg(ts, kwh) s FROM demand_kwh) q,
       LATERAL yunbao.bucket_demand(q.s, '2026-12-01 00:00+08', '2026-12-01 01:00+08', '15 minutes', '20 minutes', 'null');
  IF abs(sum_interp - 8.0) > 1e-9 OR null_cnt <> 3 THEN
    RAISE EXCEPTION 'S07 failed: sum_interp=% null_cnt=%', sum_interp, null_cnt;
  END IF;
  RAISE NOTICE 'S07 PASS: interpolate conserves total = % kWh; null mode leaves % gap buckets NULL', sum_interp, null_cnt;
END $$;
COMMIT;
