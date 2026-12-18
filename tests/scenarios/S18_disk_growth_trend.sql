-- S18: DBGuard disk growth rate (GB/day) and 7-day forecast (linear_trend + predict_at)
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TIME ZONE 'Asia/Taipei';

DO $$
DECLARE
  s yunbao.series_state;
  sl float8;
  ic float8;
  r2 float8;
  pred_d7 float8;
BEGIN
  -- Exact +12.5 GB/day linear growth starting from 100 GB on Dec 10
  SELECT yunbao.series_agg(ts, used_gb) INTO s
  FROM (VALUES
    ('2026-12-10 00:00+08'::timestamptz, 100.0::float8),
    ('2026-12-12 00:00+08',              125.0),
    ('2026-12-14 00:00+08',              150.0),
    ('2026-12-16 00:00+08',              175.0)
  ) v(ts, used_gb);

  SELECT slope, intercept, t.r2 INTO sl, ic, r2
  FROM yunbao.linear_trend(s, '1 day') t;

  pred_d7 := yunbao.predict_at(s, '2026-12-23 00:00+08'); -- 13 days after Dec 10 -> 100 + 13*12.5 = 262.5 GB

  IF abs(sl - 12.5) > 1e-9 OR abs(ic - 100.0) > 1e-9 OR abs(r2 - 1.0) > 1e-12 THEN
    RAISE EXCEPTION 'S18 trend mismatch: slope=% intercept=% r2=%', sl, ic, r2;
  END IF;
  IF abs(pred_d7 - 262.5) > 1e-9 THEN
    RAISE EXCEPTION 'S18 predict_at expected 262.5 GB, got %', pred_d7;
  END IF;

  RAISE NOTICE 'S18 PASS: disk growth = % GB/day (R2=%), forecast Dec 23 = % GB', sl, r2, pred_d7;
END $$;
COMMIT;
