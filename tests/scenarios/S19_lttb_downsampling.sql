-- S19: LTTB visual downsampling preserves endpoints, extreme spike (+95) and dip (-40)
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TIME ZONE 'Asia/Taipei';

DO $$
DECLARE
  s yunbao.series_state;
  cnt int;
  mx float8;
  mn float8;
  first_ts timestamptz;
  last_ts timestamptz;
BEGIN
  WITH raw AS (
    SELECT
      '2026-12-17 00:00:00+08'::timestamptz + make_interval(mins => i) AS ts,
      CASE
        WHEN i = 33 THEN 95.0::float8
        WHEN i = 71 THEN -40.0::float8
        ELSE (10.0 + sin(i / 5.0))::float8
      END AS val
    FROM generate_series(0, 99) i
  )
  SELECT yunbao.series_agg(ts, val) INTO s FROM raw;

  SELECT count(*), max(val), min(val), min(ts), max(ts)
  INTO cnt, mx, mn, first_ts, last_ts
  FROM yunbao.lttb(s, 12);

  IF cnt <> 12 THEN
    RAISE EXCEPTION 'S19 expected 12 points, got %', cnt;
  END IF;
  IF mx <> 95.0 OR mn <> -40.0 THEN
    RAISE EXCEPTION 'S19 failed to preserve spike/dip: max=% min=%', mx, mn;
  END IF;
  IF first_ts <> '2026-12-17 00:00:00+08'::timestamptz
     OR last_ts <> '2026-12-17 01:39:00+08'::timestamptz THEN
    RAISE EXCEPTION 'S19 endpoints mismatch: first=% last=%', first_ts, last_ts;
  END IF;

  -- target_points < 2 should raise error
  BEGIN
    PERFORM * FROM yunbao.lttb(s, 1);
    RAISE EXCEPTION 'S19 expected error for target_points=1';
  EXCEPTION WHEN OTHERS THEN
    IF position('target_points' IN SQLERRM) = 0 THEN
      RAISE;
    END IF;
  END;

  RAISE NOTICE 'S19 PASS: 100 pts -> 12 pts via LTTB, preserved endpoints, spike (+95) and dip (-40)';
END $$;
COMMIT;
