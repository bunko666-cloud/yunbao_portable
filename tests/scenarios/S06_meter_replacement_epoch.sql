-- S06: Meter replacement with epoch and unknown_seconds
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TimeZone = 'Asia/Taipei';

CREATE TEMP TABLE swap_kwh (ts timestamptz, kwh float8, meter_gen bigint);
INSERT INTO swap_kwh VALUES
  ('2026-12-01 10:00+08', 500.0, 1),
  ('2026-12-01 10:15+08', 503.0, 1), -- +3 kWh
  ('2026-12-01 10:30+08',   0.0, 2), -- meter replaced during 10:15..10:30 (900s unknown)
  ('2026-12-01 11:00+08',   6.0, 2); -- +6 kWh

DO $$
DECLARE
  u float8; unk float8; st text;
BEGIN
  SELECT usage, unknown_seconds, status INTO u, unk, st
  FROM (SELECT yunbao.counter_series_agg(ts, kwh, 'reset', meter_gen) s FROM swap_kwh) q,
       LATERAL yunbao.bucket_usage(q.s, '2026-12-01 10:00+08', '2026-12-01 11:00+08', '1 hour');
  IF abs(u - 9.0) > 1e-9 OR abs(unk - 900.0) > 1e-9 OR st <> 'epoch_change' THEN
    RAISE EXCEPTION 'S06 failed: usage=% unk=% status=%', u, unk, st;
  END IF;
  RAISE NOTICE 'S06 PASS: meter swap bucket usage=% kWh, unknown_seconds=%, status=%', u, unk, st;
END $$;
COMMIT;
