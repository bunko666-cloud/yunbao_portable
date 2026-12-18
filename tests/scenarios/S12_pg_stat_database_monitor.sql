-- S12: DBGuard / PostgreSQL pg_stat_database monitoring (bigint counters + PG restart)
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TIME ZONE 'Asia/Taipei';

DO $$
DECLARE
  d_xact numeric;
  d_hit  numeric;
  d_read numeric;
  hit_ratio float8;
  tps float8;
  drops_n bigint;
BEGIN
  -- Simulated 10-minute scrape of pg_stat_database (out-of-order + PG restart at 00:05)
  WITH samples(ts, xact_commit, blks_hit, blks_read) AS (
    VALUES
      ('2026-12-17 00:04+08'::timestamptz, 1000400::bigint, 50004000::bigint, 100400::bigint),
      ('2026-12-17 00:00+08',              1000000::bigint, 50000000::bigint, 100000::bigint),
      ('2026-12-17 00:02+08',              1000200::bigint, 50002000::bigint, 100200::bigint),
      -- PG restarted at 00:05 -> pg_stat_database reset to 0, then grew to 300 / 30000 / 300
      ('2026-12-17 00:06+08',                  300::bigint,    30000::bigint,    300::bigint),
      ('2026-12-17 00:10+08',                  700::bigint,    70000::bigint,    700::bigint)
  ),
  agg AS (
    SELECT
      yunbao.counter_agg(ts, xact_commit, 'reset') AS cx,
      yunbao.counter_agg(ts, blks_hit,    'reset') AS ch,
      yunbao.counter_agg(ts, blks_read,   'reset') AS cr
    FROM samples
  )
  SELECT
    yunbao.delta(cx), yunbao.delta(ch), yunbao.delta(cr),
    yunbao.rate(cx), yunbao.drops(cx)
  INTO d_xact, d_hit, d_read, tps, drops_n
  FROM agg;

  -- Expected:
  --   xact: (400) + (300 after reset) + (400) = 1100 over 600s -> 1.8333... TPS, 1 drop (restart)
  --   hit:  4000 + 30000 + 40000 = 74000
  --   read: 400 + 300 + 400 = 1100
  hit_ratio := d_hit::float8 / (d_hit + d_read)::float8;

  IF d_xact <> 1100 OR d_hit <> 74000 OR d_read <> 1100 OR drops_n <> 1 THEN
    RAISE EXCEPTION 'S12 mismatch: xact=% hit=% read=% drops=%', d_xact, d_hit, d_read, drops_n;
  END IF;
  IF abs(tps - (1100.0 / 600.0)) > 1e-9 THEN
    RAISE EXCEPTION 'S12 TPS mismatch: %', tps;
  END IF;

  RAISE NOTICE 'S12 PASS: PG pg_stat_database xact=% (TPS=%), cache hit ratio=%, restarts=%',
    d_xact, round(tps::numeric, 3), round((hit_ratio * 100)::numeric, 2), drops_n;
END $$;
COMMIT;
