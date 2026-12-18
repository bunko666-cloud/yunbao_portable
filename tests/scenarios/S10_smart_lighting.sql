-- S10: Smart lighting controller — wireless out-of-order, reboot, power outage
-- Both cumulative (Wh) and non-cumulative (W) produce 225 Wh
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TimeZone = 'Asia/Taipei';

CREATE TEMP TABLE lamp_cum (ts timestamptz, wh float8, boot_id bigint);
INSERT INTO lamp_cum VALUES
  ('2026-12-17 03:30+08',  25, 2),
  ('2026-12-17 00:30+08', 175, 1),
  ('2026-12-17 04:00+08',  50, 2),
  ('2026-12-17 00:00+08', 100, 1),
  ('2026-12-17 03:00+08',   0, 2),
  ('2026-12-17 01:00+08', 275, 1);

CREATE TEMP TABLE lamp_watts (ts timestamptz, watts float8);
INSERT INTO lamp_watts VALUES
  ('2026-12-17 03:30+08',  50),
  ('2026-12-17 00:30+08', 200),
  ('2026-12-17 04:00+08',  50),
  ('2026-12-17 00:00+08', 100),
  ('2026-12-17 03:00+08',  50),
  ('2026-12-17 01:00+08', 200);

DO $$
DECLARE
  cum_wh float8; gauge_wh float8; twa float8;
BEGIN
  SELECT yunbao.delta(yunbao.counter_agg(ts, wh, 'reset', boot_id)) INTO cum_wh FROM lamp_cum;
  SELECT yunbao.integral(s, 'linear', '45 minutes', '1 hour'),
         yunbao.time_weighted_avg(s, 'linear', '45 minutes')
  INTO gauge_wh, twa
  FROM (SELECT yunbao.series_agg(ts, watts) s FROM lamp_watts) q;

  IF abs(cum_wh - 225.0) > 1e-9 OR abs(gauge_wh - 225.0) > 1e-9 OR abs(twa - 112.5) > 1e-9 THEN
    RAISE EXCEPTION 'S10 failed: cum=% gauge=% twa=%', cum_wh, gauge_wh, twa;
  END IF;
  RAISE NOTICE 'S10 PASS: smart lighting cumulative=% Wh, gauge integral=% Wh (TWA=% W)', cum_wh, gauge_wh, twa;
END $$;
COMMIT;
