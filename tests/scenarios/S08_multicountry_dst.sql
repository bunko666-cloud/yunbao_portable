-- S08: Multi-country DST — time_bucket vs time_bucket_rs cross-check
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';

DO $$
DECLARE
  diffs int; spring_h float8; fall_h float8;
BEGIN
  -- Berlin 2026 spring forward (2026-03-29: 23h) and fall back (2026-10-25: 25h)
  SELECT extract(epoch FROM upper(r) - lower(r)) / 3600.0 INTO spring_h
  FROM yunbao.time_bucket_range('1 day', '2026-03-29 12:00+02', NULL, 'Europe/Berlin') r;
  SELECT extract(epoch FROM upper(r) - lower(r)) / 3600.0 INTO fall_h
  FROM yunbao.time_bucket_range('1 day', '2026-10-25 12:00+01', NULL, 'Europe/Berlin') r;

  SELECT count(*) INTO diffs
  FROM generate_series('2026-03-28 00:00+00'::timestamptz, '2026-03-30 00:00+00', '30 minutes') g(ts)
  WHERE yunbao.time_bucket('1 day', ts, NULL, 'Europe/Berlin')
        IS DISTINCT FROM yunbao.time_bucket_rs('1 day', ts, NULL, 'Europe/Berlin');

  IF abs(spring_h - 23.0) > 1e-9 OR abs(fall_h - 25.0) > 1e-9 OR diffs <> 0 THEN
    RAISE EXCEPTION 'S08 failed: spring=% fall=% diffs=%', spring_h, fall_h, diffs;
  END IF;
  RAISE NOTICE 'S08 PASS: Berlin DST day widths = %h / %h; plpgsql vs Rust diffs = %', spring_h, fall_h, diffs;
END $$;
COMMIT;
