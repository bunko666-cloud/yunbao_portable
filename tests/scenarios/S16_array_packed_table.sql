-- S16: Space-saving array-packed table (array_agg storage) queried directly via *_from_arrays
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TIME ZONE 'Asia/Taipei';

CREATE TEMP TABLE packed_hourly (
  device_id text,
  hour_start timestamptz,
  ts_arr timestamptz[],
  watts_arr float8[],
  state_arr text[],
  rx_bytes_arr bigint[]
) ON COMMIT DROP;

-- Pack raw rows into one row per device-hour using array_agg()
WITH raw(device_id, ts, watts, st, rx_bytes) AS (
  VALUES
    ('node-01', '2026-12-17 00:00+08'::timestamptz, 100.0::float8, 'UP',       9007199254740992::bigint),
    ('node-01', '2026-12-17 00:30+08',              200.0,         'DEGRADED', 9007199254740995::bigint),
    ('node-01', '2026-12-17 01:00+08',              200.0,         'UP',       9007199254740999::bigint)
)
INSERT INTO packed_hourly
SELECT
  device_id,
  yunbao.time_bucket('1 hour', min(ts)),
  array_agg(ts ORDER BY ts),
  array_agg(watts ORDER BY ts),
  array_agg(st ORDER BY ts),
  array_agg(rx_bytes ORDER BY ts)
FROM raw
GROUP BY device_id;

DO $$
DECLARE
  wh float8;
  hi_min float8;
  up_min float8;
  rx_delta numeric;
BEGIN
  -- Query packed arrays directly without unnest() + GROUP BY
  SELECT
    yunbao.integral(yunbao.series_from_arrays(ts_arr, watts_arr), 'linear', NULL, '1 hour'),
    yunbao.time_in_range(yunbao.series_from_arrays(ts_arr, watts_arr), 150.0, NULL, 'linear', NULL, '1 minute'),
    (SELECT duration FROM yunbao.state_duration(yunbao.state_from_arrays(ts_arr, state_arr), NULL, '1 minute') WHERE state = 'UP'),
    yunbao.delta(yunbao.counter_from_arrays(ts_arr, rx_bytes_arr, 'reset'))
  INTO wh, hi_min, up_min, rx_delta
  FROM packed_hourly
  WHERE device_id = 'node-01';

  -- Hand check:
  --   Wh: [00:00..00:30] 100->200 = 75 Wh; [00:30..01:00] 200->200 = 100 Wh => 175 Wh
  --   >=150W: crosses 150W at 00:15 => 15m + 30m = 45 min
  --   UP: [00:00..00:30] = 30 min
  --   rx_bytes: 9007199254740999 - 9007199254740992 = 7 bytes exact
  IF abs(wh - 175.0) > 1e-9 OR abs(hi_min - 45.0) > 1e-9
     OR abs(up_min - 30.0) > 1e-9 OR rx_delta <> 7 THEN
    RAISE EXCEPTION 'S16 mismatch: wh=% hi_min=% up_min=% rx=%', wh, hi_min, up_min, rx_delta;
  END IF;

  RAISE NOTICE 'S16 PASS: array-packed row direct query -> Wh=%, >=150W=% min, UP=% min, 64-bit rx=% bytes',
    wh, hi_min, up_min, rx_delta;
END $$;
COMMIT;
