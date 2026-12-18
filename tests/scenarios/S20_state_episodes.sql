-- S20: Contiguous state episodes (host UP/DOWN/unknown gaps-and-islands)
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TIME ZONE 'Asia/Taipei';

DO $$
DECLARE
  s yunbao.state_state;
  ep_cnt int;
  down_dur float8;
  down_rds bigint;
  unk_dur float8;
  mismatch_cnt int;
BEGIN
  -- 00:00 UP -> 00:05 DOWN -> 00:10 DOWN -> 00:15 UP -> 00:20 UP -> 00:40 UP (gap 20m > 10m -> unknown) -> 00:45 UP
  SELECT yunbao.state_agg(ts, st) INTO s
  FROM (VALUES
    ('2026-12-17 00:00+08'::timestamptz, 'UP'),
    ('2026-12-17 00:05+08',              'DOWN'),
    ('2026-12-17 00:10+08',              'DOWN'),
    ('2026-12-17 00:15+08',              'UP'),
    ('2026-12-17 00:20+08',              'UP'),
    ('2026-12-17 00:40+08',              'UP'),
    ('2026-12-17 00:45+08',              'UP')
  ) v(ts, st);

  -- Expected 5 episodes:
  -- 1) UP      00:00..00:05 (5m, 1)
  -- 2) DOWN    00:05..00:15 (10m, 2)
  -- 3) UP      00:15..00:20 (5m, 1)
  -- 4) unknown 00:20..00:40 (20m, 1)
  -- 5) UP      00:40..00:45 (5m, 1)
  SELECT count(*) INTO ep_cnt
  FROM yunbao.state_episodes(s, max_gap => '10 minutes', unit => '1 minute');

  SELECT duration, readings INTO down_dur, down_rds
  FROM yunbao.state_episodes(s, max_gap => '10 minutes', unit => '1 minute')
  WHERE state = 'DOWN';

  SELECT duration INTO unk_dur
  FROM yunbao.state_episodes(s, max_gap => '10 minutes', unit => '1 minute')
  WHERE is_unknown;

  IF ep_cnt <> 5 OR abs(down_dur - 10.0) > 1e-9 OR down_rds <> 2 OR abs(unk_dur - 20.0) > 1e-9 THEN
    RAISE EXCEPTION 'S20 mismatch: ep_cnt=% down=(%,%) unk=%', ep_cnt, down_dur, down_rds, unk_dur;
  END IF;

  -- Invariant: grouped sum of state_episodes must exactly match state_duration
  WITH ep AS (
    SELECT state, is_unknown, sum(duration) AS d
    FROM yunbao.state_episodes(s, max_gap => '10 minutes', unit => '1 minute')
    GROUP BY state, is_unknown
  ),
  sd AS (
    SELECT state, is_unknown, duration AS d
    FROM yunbao.state_duration(s, max_gap => '10 minutes', unit => '1 minute')
  )
  SELECT count(*) INTO mismatch_cnt
  FROM ep FULL OUTER JOIN sd
    ON ep.state IS NOT DISTINCT FROM sd.state AND ep.is_unknown = sd.is_unknown
  WHERE ep.d IS NULL OR sd.d IS NULL OR abs(ep.d - sd.d) > 1e-9;

  IF mismatch_cnt <> 0 THEN
    RAISE EXCEPTION 'S20 invariant violated: % mismatches vs state_duration', mismatch_cnt;
  END IF;

  RAISE NOTICE 'S20 PASS: 5 contiguous episodes (DOWN=10m/2 readings, unknown=20m), exact sum match with state_duration';
END $$;
COMMIT;
