-- S13: Cold-chain vaccine fridge excursion minutes (time_in_range + bucket_time_in_range)
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TIME ZONE 'Asia/Taipei';

DO $$
DECLARE
  s yunbao.series_state;
  excursion_min float8;
  compliant_min float8;
  bucket_sum float8;
  gap_s float8;
BEGIN
  -- Compliance band: 2°C..8°C; alarm >= 8°C; sensor outage > 30m skipped honestly
  SELECT yunbao.series_agg(ts, temp_c) INTO s
  FROM (VALUES
    ('2026-12-17 00:00+08'::timestamptz,  6.0::float8),
    ('2026-12-17 00:20+08',              10.0), -- linear crosses 8°C at 00:10 -> 10m excursion, 10m ok
    ('2026-12-17 00:40+08',               6.0), -- linear crosses 8°C at 00:30 -> 10m excursion, 10m ok
    ('2026-12-17 01:00+08',               5.0), -- 20m ok
    -- 01:00..02:00 sensor offline (60m > max_gap 30m)
    ('2026-12-17 02:00+08',               9.0),
    ('2026-12-17 02:15+08',               9.0)  -- 15m excursion
  ) v(ts, temp_c);

  excursion_min := yunbao.time_in_range(s, 8.0, NULL, 'linear', '30 minutes', '1 minute');
  compliant_min := yunbao.time_in_range(s, 2.0, 8.0,  'linear', '30 minutes', '1 minute');

  SELECT sum(duration), sum(gap_seconds) INTO bucket_sum, gap_s
  FROM yunbao.bucket_time_in_range(
    s, '2026-12-17 00:00+08', '2026-12-17 03:00+08', '1 hour',
    8.0, NULL, 'linear', '30 minutes', '1 minute'
  );

  IF abs(excursion_min - 35.0) > 1e-9 OR abs(compliant_min - 40.0) > 1e-9 THEN
    RAISE EXCEPTION 'S13 mismatch: excursion=% compliant=%', excursion_min, compliant_min;
  END IF;
  IF abs(bucket_sum - excursion_min) > 1e-9 OR abs(gap_s - 3600.0) > 1e-6 THEN
    RAISE EXCEPTION 'S13 bucket mismatch: sum=% gap=%', bucket_sum, gap_s;
  END IF;

  RAISE NOTICE 'S13 PASS: cold-chain >=8C excursion=% min, 2..8C compliant=% min, offline gap=% s',
    excursion_min, compliant_min, gap_s;
END $$;
COMMIT;
