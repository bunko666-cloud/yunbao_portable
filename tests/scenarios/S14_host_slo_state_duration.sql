-- S14: DBGuard host SLO availability & discrete state duration with honest unknown gap
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TIME ZONE 'Asia/Taipei';

DO $$
DECLARE
  s yunbao.state_state;
  up_min float8;
  deg_min float8;
  down_min float8;
  unk_min float8;
  slo_known float8;
BEGIN
  SELECT yunbao.state_agg(ts, host_state) INTO s
  FROM (VALUES
    ('2026-12-17 00:00+08'::timestamptz, 'UP'),
    ('2026-12-17 00:40+08',              'DEGRADED'), -- 40m UP
    ('2026-12-17 00:50+08',              'DOWN'),     -- 10m DEGRADED
    ('2026-12-17 01:00+08',              'UP'),       -- 10m DOWN
    -- 01:00..02:00 monitoring collector offline (> max_gap 45m -> 60m unknown)
    ('2026-12-17 02:00+08',              'UP'),
    ('2026-12-17 02:40+08',              'UP')        -- 40m UP
  ) v(ts, host_state);

  SELECT
    max(duration) FILTER (WHERE state = 'UP'),
    max(duration) FILTER (WHERE state = 'DEGRADED'),
    max(duration) FILTER (WHERE state = 'DOWN'),
    max(duration) FILTER (WHERE is_unknown)
  INTO up_min, deg_min, down_min, unk_min
  FROM yunbao.state_duration(s, '45 minutes', '1 minute');

  slo_known := up_min / (up_min + deg_min + down_min);

  IF abs(up_min - 80.0) > 1e-9 OR abs(deg_min - 10.0) > 1e-9
     OR abs(down_min - 10.0) > 1e-9 OR abs(unk_min - 60.0) > 1e-9 THEN
    RAISE EXCEPTION 'S14 mismatch: up=% deg=% down=% unk=%', up_min, deg_min, down_min, unk_min;
  END IF;

  RAISE NOTICE 'S14 PASS: host SLO UP=%m DEGRADED=%m DOWN=%m unknown=%m (known uptime=% %%)',
    up_min, deg_min, down_min, unk_min, round((slo_known * 100)::numeric, 1);
END $$;
COMMIT;
