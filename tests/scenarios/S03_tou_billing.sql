-- S03: Time-of-Use (TOU) billing with bucket_usage_ranges
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TimeZone = 'Asia/Taipei';

CREATE TEMP TABLE meter_kwh (ts timestamptz, kwh float8);
INSERT INTO meter_kwh VALUES
  ('2026-12-01 00:00+08', 100.0),
  ('2026-12-01 07:30+08', 115.0), -- off-peak 00:00..07:30 = 15 kWh
  ('2026-12-01 22:30+08', 175.0), -- peak     07:30..22:30 = 60 kWh
  ('2026-12-02 00:00+08', 180.0); -- off-peak 22:30..24:00 =  5 kWh

DO $$
DECLARE
  s yunbao.counter_series_state;
  total_bucket float8; total_delta float8;
BEGIN
  SELECT yunbao.counter_series_agg(ts, kwh) INTO s FROM meter_kwh;
  SELECT yunbao.delta(yunbao.counter_agg(ts, kwh)) INTO total_delta FROM meter_kwh;
  SELECT sum(usage) INTO total_bucket
  FROM yunbao.bucket_usage_ranges(
    s,
    ARRAY[
      tstzrange('2026-12-01 00:00+08', '2026-12-01 07:30+08', '[)'),
      tstzrange('2026-12-01 07:30+08', '2026-12-01 22:30+08', '[)'),
      tstzrange('2026-12-01 22:30+08', '2026-12-02 00:00+08', '[)')
    ],
    NULL,
    'interpolate'
  );
  IF abs(total_bucket - 80.0) > 1e-9 OR abs(total_bucket - total_delta) > 1e-9 THEN
    RAISE EXCEPTION 'S03 failed: bucket sum %, delta %', total_bucket, total_delta;
  END IF;
  RAISE NOTICE 'S03 PASS: TOU bucket sum = % kWh = counter_agg delta (%)', total_bucket, total_delta;
END $$;
COMMIT;
