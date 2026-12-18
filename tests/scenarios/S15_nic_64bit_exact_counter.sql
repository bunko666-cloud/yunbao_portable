-- S15: Linux 64-bit NIC byte counter > 2^53 (exact bigint overload vs float8 precision loss)
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL temp_file_limit = '64MB';
SET LOCAL TIME ZONE 'Asia/Taipei';

DO $$
DECLARE
  exact_delta numeric;
  f8_delta float8;
BEGIN
  -- Values above 2^53 (9007199254740992): +1, +1, +1 = exact 3 bytes
  -- In IEEE-754 float8, 9007199254740992 + 1 rounds back to 9007199254740992!
  WITH rx(ts, bytes) AS (
    VALUES
      ('2026-12-17 00:00+08'::timestamptz, 9007199254740992::bigint),
      ('2026-12-17 00:01+08',              9007199254740993::bigint),
      ('2026-12-17 00:02+08',              9007199254740994::bigint),
      ('2026-12-17 00:03+08',              9007199254740995::bigint)
  )
  SELECT
    yunbao.delta(yunbao.counter_agg(ts, bytes)),
    yunbao.delta(yunbao.counter_agg(ts, bytes::float8))
  INTO exact_delta, f8_delta
  FROM rx;

  IF exact_delta <> 3 THEN
    RAISE EXCEPTION 'S15 exact bigint delta expected 3, got %', exact_delta;
  END IF;
  IF f8_delta = 3 THEN
    RAISE EXCEPTION 'S15 expected float8 to lose precision >2^53, got %', f8_delta;
  END IF;

  RAISE NOTICE 'S15 PASS: 64-bit NIC >2^53 exact bigint delta=% bytes (vs float8 rounded=%)',
    exact_delta, f8_delta;
END $$;
COMMIT;
