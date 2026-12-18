-- S11: 32-bit NIC packet counter wrap + reboot drop + out-of-order arrival
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TimeZone = 'Asia/Taipei';

CREATE TEMP TABLE nic_pkts (ts timestamptz, rx_pkts float8);
INSERT INTO nic_pkts VALUES
  ('2026-12-17 00:03+08', 500),
  ('2026-12-17 00:01+08', 4294966000),
  ('2026-12-17 00:04+08', 1200),
  ('2026-12-17 00:02+08', 4294966800),
  ('2026-12-17 00:05+08', 300);

DO $$
DECLARE
  tot float8; wraps bigint; drp bigint;
BEGIN
  SELECT yunbao.delta(cs), yunbao.rollover_count(cs), yunbao.drops(cs)
  INTO tot, wraps, drp
  FROM (
    SELECT yunbao.counter_agg(ts, rx_pkts, 'reset', NULL, NULL,
                              4294967295, 1, 100000, 100000) cs
    FROM nic_pkts
  ) q;
  -- 800 + ((4294967295 - 4294966800) + 1 + 500) + 700 + 300 = 2796
  IF abs(tot - 2796.0) > 1e-9 OR wraps <> 1 OR drp <> 1 THEN
    RAISE EXCEPTION 'S11 failed: tot=% wraps=% drops=%', tot, wraps, drp;
  END IF;
  RAISE NOTICE 'S11 PASS: 32-bit NIC wrap total=% pkts, wraps=%, non-wrap drops=%', tot, wraps, drp;
END $$;
COMMIT;
