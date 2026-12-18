-- S17: ASOF point-in-time lookup (tariff / temperature / host state at event time)
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TIME ZONE 'Asia/Taipei';

DO $$
DECLARE
  s yunbao.series_state;
  st yunbao.state_state;
  v_locf float8;
  v_lin float8;
  v_stale float8;
  v_batch_cnt int;
  h_ok text;
  h_stale text;
BEGIN
  SELECT yunbao.series_agg(ts, temp) INTO s
  FROM (VALUES
    ('2026-12-17 00:00+08'::timestamptz, 20.0::float8),
    ('2026-12-17 00:20+08',              30.0),
    ('2026-12-17 02:00+08',              24.0)  -- 100m gap
  ) v(ts, temp);

  -- At 00:10: locf=20.0, linear=25.0
  v_locf := yunbao.value_at(s, '2026-12-17 00:10+08', 'locf',   '30 minutes');
  v_lin  := yunbao.value_at(s, '2026-12-17 00:10+08', 'linear', '30 minutes');
  -- At 01:00: 40m after 00:20 (> 30m max_gap) -> NULL
  v_stale := yunbao.value_at(s, '2026-12-17 01:00+08', 'locf',  '30 minutes');

  IF abs(v_locf - 20.0) > 1e-12 OR abs(v_lin - 25.0) > 1e-12 OR v_stale IS NOT NULL THEN
    RAISE EXCEPTION 'S17 value_at mismatch: locf=% lin=% stale=%', v_locf, v_lin, v_stale;
  END IF;

  -- Batch values_at
  SELECT count(*) FILTER (WHERE val IS NOT NULL) INTO v_batch_cnt
  FROM yunbao.values_at(
    s,
    ARRAY['2026-12-17 00:00+08'::timestamptz, '2026-12-17 00:10+08', '2026-12-17 01:00+08'],
    'linear', '30 minutes'
  );
  IF v_batch_cnt <> 2 THEN
    RAISE EXCEPTION 'S17 values_at expected 2 non-null, got %', v_batch_cnt;
  END IF;

  -- state_at
  SELECT yunbao.state_agg(ts, host_state) INTO st
  FROM (VALUES
    ('2026-12-17 00:00+08'::timestamptz, 'UP'),
    ('2026-12-17 00:15+08',              'DEGRADED')
  ) v(ts, host_state);

  h_ok    := yunbao.state_at(st, '2026-12-17 00:25+08', '30 minutes');
  h_stale := yunbao.state_at(st, '2026-12-17 01:00+08', '30 minutes');
  IF h_ok <> 'DEGRADED' OR h_stale IS NOT NULL THEN
    RAISE EXCEPTION 'S17 state_at mismatch: ok=% stale=%', h_ok, h_stale;
  END IF;

  RAISE NOTICE 'S17 PASS: ASOF value_at locf=%, linear=%, stale=NULL; state_at=%', v_locf, v_lin, h_ok;
END $$;
COMMIT;
