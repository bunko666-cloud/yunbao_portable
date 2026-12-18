-- S01: Meter timestamp jitter — snapping to a 15-minute grid
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TimeZone = 'Asia/Taipei';

CREATE TEMP TABLE readings (ts timestamptz, kwh float8);
INSERT INTO readings VALUES
  ('2026-12-01 10:00:18+08', 100.0),
  ('2026-12-01 10:14:58+08', 102.0), -- 2 seconds early; date_bin floors this into 10:00!
  ('2026-12-01 10:30:12+08', 105.0),
  ('2026-12-01 10:45:05+08', 109.0),
  ('2026-12-01 11:00:09+08', 110.0);

DO $$
DECLARE
  u1 float8; u2 float8; u3 float8; u4 float8; outliers bigint;
BEGIN
  SELECT yunbao.snap_outliers(s) INTO outliers
  FROM (SELECT yunbao.counter_series_agg(ts, kwh, 'reset', NULL, '15 minutes', '2 minutes') s FROM readings) q;
  IF outliers <> 0 THEN RAISE EXCEPTION 'S01: expected 0 outliers, got %', outliers; END IF;

  SELECT
    max(usage) FILTER (WHERE bucket_start = '2026-12-01 10:00+08'),
    max(usage) FILTER (WHERE bucket_start = '2026-12-01 10:15+08'),
    max(usage) FILTER (WHERE bucket_start = '2026-12-01 10:30+08'),
    max(usage) FILTER (WHERE bucket_start = '2026-12-01 10:45+08')
  INTO u1, u2, u3, u4
  FROM (SELECT yunbao.counter_series_agg(ts, kwh, 'reset', NULL, '15 minutes', '2 minutes') s FROM readings) q,
       LATERAL yunbao.bucket_usage(q.s, '2026-12-01 10:00+08', '2026-12-01 11:00+08', '15 minutes');

  IF abs(u1 - 2.0) > 1e-9 OR abs(u2 - 3.0) > 1e-9 OR abs(u3 - 4.0) > 1e-9 OR abs(u4 - 1.0) > 1e-9 THEN
    RAISE EXCEPTION 'S01 failed: got %, %, %, %', u1, u2, u3, u4;
  END IF;
  RAISE NOTICE 'S01 PASS: snapped 15m usages = %, %, %, % (sum=10.0)', u1, u2, u3, u4;
END $$;
COMMIT;
