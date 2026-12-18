-- S21: Per-bucket OHLC & continuous time-weighted statistics (bucket_ohlc + time_weighted_stats)
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TIME ZONE 'Asia/Taipei';

DO $$
DECLARE
  s yunbao.series_state;
  b1 record;
  b2 record;
  b3 record;
  st_lin record;
  st_locf record;
BEGIN
  -- Bucket 1 [00:00, 01:00): 10, 30, 5, 20 -> O=10, H=30, L=5, C=20, readings=4, status='ok'
  -- Bucket 2 [01:00, 02:00): empty -> readings=0, status='empty'
  -- Bucket 3 [02:00, 03:00): 25 -> O=25, H=25, L=25, C=25, readings=1, status='ok'
  SELECT yunbao.series_agg(ts, v) INTO s
  FROM (VALUES
    ('2026-12-17 00:05+08'::timestamptz, 10.0::float8),
    ('2026-12-17 00:20+08',              30.0),
    ('2026-12-17 00:40+08',               5.0),
    ('2026-12-17 00:55+08',              20.0),
    ('2026-12-17 02:10+08',              25.0)
  ) t(ts, v);

  SELECT * INTO b1 FROM yunbao.bucket_ohlc(s, '2026-12-17 00:00+08', '2026-12-17 03:00+08', '1 hour')
  WHERE bucket_start = '2026-12-17 00:00+08';
  SELECT * INTO b2 FROM yunbao.bucket_ohlc(s, '2026-12-17 00:00+08', '2026-12-17 03:00+08', '1 hour')
  WHERE bucket_start = '2026-12-17 01:00+08';
  SELECT * INTO b3 FROM yunbao.bucket_ohlc(s, '2026-12-17 00:00+08', '2026-12-17 03:00+08', '1 hour')
  WHERE bucket_start = '2026-12-17 02:00+08';

  IF b1.open <> 10 OR b1.high <> 30 OR b1.low <> 5 OR b1.close <> 20 OR b1.readings <> 4 OR b1.status <> 'ok' THEN
    RAISE EXCEPTION 'S21 b1 mismatch: %', b1;
  END IF;
  IF b2.readings <> 0 OR b2.status <> 'empty' OR b2.open IS NOT NULL THEN
    RAISE EXCEPTION 'S21 b2 mismatch: %', b2;
  END IF;
  IF b3.open <> 25 OR b3.close <> 25 OR b3.readings <> 1 OR b3.status <> 'ok' THEN
    RAISE EXCEPTION 'S21 b3 mismatch: %', b3;
  END IF;

  -- Continuous linear ramp 0 -> 12 over 12 seconds: uniform on [0, 12]
  -- Exact continuous mean = 6, variance = (12^2)/12 = 12, stddev = sqrt(12)
  SELECT * INTO st_lin
  FROM yunbao.time_weighted_stats(
    (SELECT yunbao.series_agg(ts, v) FROM (VALUES
      ('2026-12-17 00:00:00+08'::timestamptz, 0.0::float8),
      ('2026-12-17 00:00:12+08',              12.0)
    ) r(ts, v)),
    method => 'linear'
  );
  IF abs(st_lin.twa - 6.0) > 1e-9 OR abs(st_lin.stddev - sqrt(12.0)) > 1e-9
     OR st_lin.covered_seconds <> 12.0 OR st_lin.gap_seconds <> 0.0 THEN
    RAISE EXCEPTION 'S21 linear stats mismatch: %', st_lin;
  END IF;

  -- LOCF two equal-duration steps: 10 for 10s, 20 for 10s, then 100s gap (> max_gap 30s)
  SELECT * INTO st_locf
  FROM yunbao.time_weighted_stats(
    (SELECT yunbao.series_agg(ts, v) FROM (VALUES
      ('2026-12-17 00:00:00+08'::timestamptz, 10.0::float8),
      ('2026-12-17 00:00:10+08',              20.0),
      ('2026-12-17 00:00:20+08',              99.0),
      ('2026-12-17 00:02:00+08',              99.0)
    ) r(ts, v)),
    method => 'locf',
    max_gap => '30 seconds'
  );
  IF abs(st_locf.twa - 15.0) > 1e-9 OR abs(st_locf.stddev - 5.0) > 1e-9
     OR abs(st_locf.covered_seconds - 20.0) > 1e-9 OR abs(st_locf.gap_seconds - 100.0) > 1e-9 THEN
    RAISE EXCEPTION 'S21 locf stats mismatch: %', st_locf;
  END IF;

  RAISE NOTICE 'S21 PASS: bucket_ohlc (ok/empty) + time_weighted_stats (linear stddev=sqrt(12), locf stddev=5 with max_gap)';
END $$;
COMMIT;
