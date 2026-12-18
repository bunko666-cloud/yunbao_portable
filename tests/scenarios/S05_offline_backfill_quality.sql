-- S05: Offline backfill — spike_mode 'rate' vs 'delta'
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TimeZone = 'Asia/Taipei';

CREATE TEMP TABLE meter_q (ts timestamptz, kwh float8);
-- Normal rate is 4 kW (1 kWh per 15m). Offline 2h -> +8 kWh backfill is normal (4 kW), NOT a spike.
-- At 03:15 a real +50 kWh single-point spike occurs.
INSERT INTO meter_q VALUES
  ('2026-12-01 00:00+08', 100.0),
  ('2026-12-01 00:15+08', 101.0),
  ('2026-12-01 02:15+08', 109.0), -- 2h offline, +8 kWh = 4 kW (normal rate)
  ('2026-12-01 02:30+08', 110.0),
  ('2026-12-01 02:45+08', 160.0), -- real spike (+50 kWh in 15m = 200 kW)
  ('2026-12-01 03:00+08', 112.0);

DO $$
DECLARE
  q_delta jsonb; q_rate jsonb;
BEGIN
  SELECT yunbao.quality_agg(ts, kwh, '30 minutes', 5.0, 'delta'),
         yunbao.quality_agg(ts, kwh, '30 minutes', 20.0, 'rate')
  INTO q_delta, q_rate FROM meter_q;
  IF (q_rate->>'gaps')::int <> 1 OR (q_rate->>'spikes')::int <> 1 THEN
    RAISE EXCEPTION 'S05 failed: rate=% delta=%', q_rate, q_delta;
  END IF;
  RAISE NOTICE 'S05 PASS: rate mode gaps=%, spikes=%, neg_unexplained=%',
    q_rate->>'gaps', q_rate->>'spikes', q_rate->>'negative_deltas_unexplained';
END $$;
COMMIT;
