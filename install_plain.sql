-- yunbao_portable 0.1.0 plain psql installer (no extension directory access needed; no superuser needed if you may CREATE in the database)
-- Usage: psql -X -d YOURDB -f install_plain.sql
-- Creates schema "yunbao_portable" and installs all types, functions and aggregates there directly.
\set ON_ERROR_STOP on
BEGIN;
CREATE SCHEMA IF NOT EXISTS yunbao_portable;
SET LOCAL search_path = yunbao_portable, pg_catalog;

-- ============================================================================
-- Part 1: Types & Core Helpers
-- ============================================================================

CREATE TYPE yunbao_portable.yb_pt AS (
  ts bigint,
  v double precision,
  epoch bigint
);

CREATE TYPE yunbao_portable.yb_ipt AS (
  ts bigint,
  v bigint,
  epoch bigint
);

CREATE TYPE yunbao_portable.yb_spt AS (
  ts bigint,
  st text
);

-- Public 5 state types (composite types, pg_tle-compatible)
CREATE TYPE yunbao_portable.yb_counter_rec AS (
  v integer,
  policy text,
  n bigint,
  first_ts bigint,
  first_val double precision,
  first_epoch bigint,
  last_ts bigint,
  last_val double precision,
  last_epoch bigint,
  delta double precision,
  drops bigint,
  epoch_changes bigint,
  bucket_start bigint,
  bucket_end bigint,
  skipped_gaps bigint,
  rollover_count bigint,
  rollover_max double precision,
  rollover_step double precision,
  rollover_near_max double precision,
  rollover_near_zero double precision
);

CREATE TYPE yunbao_portable.yb_icounter_rec AS (
  v integer,
  policy text,
  n bigint,
  first_ts bigint,
  first_val bigint,
  first_epoch bigint,
  last_ts bigint,
  last_val bigint,
  last_epoch bigint,
  delta numeric,
  drops bigint,
  epoch_changes bigint,
  bucket_start bigint,
  bucket_end bigint,
  skipped_gaps bigint,
  rollover_count bigint,
  rollover_max bigint,
  rollover_step bigint,
  rollover_near_max bigint,
  rollover_near_zero bigint
);

CREATE TYPE yunbao_portable.yb_series_rec AS (
  v integer,
  ts bigint[],
  vals double precision[]
);

CREATE TYPE yunbao_portable.yb_state_rec AS (
  v integer,
  ts bigint[],
  states text[]
);

CREATE TYPE yunbao_portable.yb_cseries_rec AS (
  v integer,
  policy text,
  ts bigint[],
  vals double precision[],
  epochs bigint[],
  snap_us bigint,
  snap_tolerance_us bigint,
  snapped bigint,
  snap_outliers bigint,
  snap_merged bigint,
  rollover_max double precision,
  rollover_step double precision,
  rollover_near_max double precision,
  rollover_near_zero double precision
);

-- Internal aggregate accumulator types
CREATE TYPE yunbao_portable.yb_points_acc AS (
  pts yunbao_portable.yb_pt[],
  policy text,
  gap_us bigint,
  thr double precision,
  mode text,
  snap_us bigint,
  snap_tol_us bigint,
  bucket_start bigint,
  bucket_end bigint,
  rollover_max double precision,
  rollover_step double precision,
  rollover_near_max double precision,
  rollover_near_zero double precision
);

CREATE TYPE yunbao_portable.yb_ipoints_acc AS (
  pts yunbao_portable.yb_ipt[],
  policy text,
  bucket_start bigint,
  bucket_end bigint,
  rollover_max bigint,
  rollover_step bigint,
  rollover_near_max bigint,
  rollover_near_zero bigint
);

CREATE TYPE yunbao_portable.yb_state_acc AS (
  pts yunbao_portable.yb_spt[]
);

CREATE TYPE yunbao_portable.yb_rollup_acc AS (
  items yunbao_portable.yb_counter_rec[],
  on_overlap text,
  gap text
);

CREATE TYPE yunbao_portable.yb_irollup_acc AS (
  items yunbao_portable.yb_icounter_rec[],
  on_overlap text,
  gap text
);

CREATE TYPE yunbao_portable.yb_arg_acc AS (
  arg_text text,
  val_text text,
  arg_type text,
  val_type text
);

-- Version
CREATE FUNCTION yunbao_portable.yunbao_version()
RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT '0.1.0'::text
$f$;

-- Microsecond timestamp helpers (exact, no float8 rounding)
CREATE FUNCTION yunbao_portable.yb_ts_us(ts timestamptz)
RETURNS bigint LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
BEGIN
  IF ts IS NULL THEN RETURN NULL; END IF;
  IF NOT isfinite(ts) THEN
    RAISE EXCEPTION 'yunbao: infinite timestamps are not supported';
  END IF;
  RETURN (extract(epoch FROM (ts - timestamptz '2000-01-01 00:00:00+00')) * 1000000)::bigint;
END $f$;

CREATE FUNCTION yunbao_portable.yb_us_ts(us bigint)
RETURNS timestamptz LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT CASE WHEN us IS NULL THEN NULL
    ELSE timestamptz '2000-01-01 00:00:00+00'
         + ((us / 86400000000)::int * interval '1 day')
         + (((us % 86400000000) / 1000000)::int * interval '1 second')
         + ((us % 1000000)::int * interval '1 microsecond')
  END
$f$;

CREATE FUNCTION yunbao_portable.yb_ts_utc(us bigint)
RETURNS text LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  t timestamptz;
  frac bigint;
  base text;
  fstr text;
BEGIN
  IF us IS NULL THEN RETURN NULL; END IF;
  t := yunbao_portable.yb_us_ts(us);
  frac := abs(us % 1000000);
  IF us < 0 AND frac <> 0 THEN
    frac := 1000000 - frac;
  END IF;
  base := to_char(t AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS');
  IF frac = 0 THEN
    RETURN base || '+00:00';
  ELSE
    fstr := rtrim(lpad(frac::text, 6, '0'), '0');
    RETURN base || '.' || fstr || '+00:00';
  END IF;
END $f$;

CREATE FUNCTION yunbao_portable.yb_interval_us(iv interval, what text)
RETURNS bigint LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  m numeric;
  d bigint;
  rem interval;
BEGIN
  IF iv IS NULL THEN RETURN NULL; END IF;
  m := extract(year FROM iv) * 12 + extract(month FROM iv);
  IF m <> 0 THEN
    RAISE EXCEPTION 'yunbao: % must not contain months or years (fixed-length interval required)', what;
  END IF;
  d := extract(day FROM iv)::bigint;
  rem := iv - make_interval(days => d::int);
  RETURN d * 86400000000 + (extract(epoch FROM rem) * 1000000)::bigint;
END $f$;

CREATE FUNCTION yunbao_portable.yb_check_val(v double precision)
RETURNS double precision LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
BEGIN
  IF v IS NULL THEN RETURN NULL; END IF;
  IF v = 'NaN'::double precision OR v = 'Infinity'::double precision OR v = '-Infinity'::double precision THEN
    RAISE EXCEPTION 'yunbao: value must be finite (NaN/Infinity not supported)';
  END IF;
  RETURN v;
END $f$;

CREATE FUNCTION yunbao_portable.yb_parse_policy(p text)
RETURNS text LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  x text;
BEGIN
  IF p IS NULL THEN RETURN 'reset'; END IF;
  x := lower(btrim(p));
  IF x = 'reset' OR x = 'ignore' THEN
    RETURN x;
  END IF;
  RAISE EXCEPTION 'yunbao: unknown counter policy "%" (expected ''reset'' or ''ignore'')', x
    USING HINT = 'Use policy ''reset'' or ''ignore''.';
END $f$;

CREATE FUNCTION yunbao_portable.yb_parse_bucket(r tstzrange, what text)
RETURNS bigint[] LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  lo bigint;
  hi bigint;
BEGIN
  IF r IS NULL THEN RETURN NULL; END IF;
  IF isempty(r) OR lower_inf(r) OR upper_inf(r) THEN
    RAISE EXCEPTION 'yunbao: % must be a finite, non-empty range [start, end)', what;
  END IF;
  IF NOT lower_inc(r) OR upper_inc(r) THEN
    RAISE EXCEPTION 'yunbao: % must be a finite, non-empty range [start, end) (lower bound inclusive, upper bound exclusive)', what;
  END IF;
  lo := yunbao_portable.yb_ts_us(lower(r));
  hi := yunbao_portable.yb_ts_us(upper(r));
  IF hi <= lo THEN
    RAISE EXCEPTION 'yunbao: % must be a finite, non-empty range [start, end)', what;
  END IF;
  RETURN ARRAY[lo, hi];
END $f$;

CREATE FUNCTION yunbao_portable.yb_parse_rollover(
  rmax double precision, rstep double precision, rnm double precision, rnz double precision
) RETURNS double precision[] LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  st double precision;
BEGIN
  IF rmax IS NULL THEN
    IF rstep IS NOT NULL OR rnm IS NOT NULL OR rnz IS NOT NULL THEN
      RAISE EXCEPTION 'yunbao: rollover_step, rollover_near_max and rollover_near_zero require rollover_max'
        USING HINT = 'Set rollover_max to the meter''s maximum reading, or leave all rollover arguments NULL.';
    END IF;
    RETURN NULL;
  END IF;
  IF rmax = 'NaN'::float8 OR rmax = 'Infinity'::float8 OR rmax = '-Infinity'::float8 OR rmax <= 0 THEN
    RAISE EXCEPTION 'yunbao: invalid rollover_max % (must be a finite number > 0)', rmax;
  END IF;
  st := coalesce(rstep, 1.0);
  IF st = 'NaN'::float8 OR st = 'Infinity'::float8 OR st = '-Infinity'::float8 OR st <= 0 THEN
    RAISE EXCEPTION 'yunbao: invalid rollover_step % (must be a finite number > 0)', st;
  END IF;
  IF rnm IS NULL OR rnz IS NULL THEN
    RAISE EXCEPTION 'yunbao: rollover_max requires rollover_near_max and rollover_near_zero';
  END IF;
  IF rnm = 'NaN'::float8 OR rnm = 'Infinity'::float8 OR rnm = '-Infinity'::float8 OR rnm < 0 THEN
    RAISE EXCEPTION 'yunbao: invalid rollover_near_max % (must be a finite number >= 0)', rnm;
  END IF;
  IF rnz = 'NaN'::float8 OR rnz = 'Infinity'::float8 OR rnz = '-Infinity'::float8 OR rnz < 0 THEN
    RAISE EXCEPTION 'yunbao: invalid rollover_near_zero % (must be a finite number >= 0)', rnz;
  END IF;
  RETURN ARRAY[rmax, st, rnm, rnz];
END $f$;

CREATE FUNCTION yunbao_portable.yb_parse_irollover(
  rmax bigint, rstep bigint, rnm bigint, rnz bigint
) RETURNS bigint[] LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
BEGIN
  IF rmax IS NULL AND rstep IS NULL AND rnm IS NULL AND rnz IS NULL THEN
    RETURN NULL;
  END IF;
  IF rmax IS NULL OR rstep IS NULL OR rnm IS NULL OR rnz IS NULL THEN
    RAISE EXCEPTION 'yunbao: all four rollover parameters (max, step, near_max, near_zero) must be either all provided or all NULL'
      USING HINT = 'Pass rollover_max, rollover_step, rollover_near_max, and rollover_near_zero together.';
  END IF;
  IF rmax <= 0 OR rstep <= 0 OR rnm < 0 OR rnz < 0 THEN
    RAISE EXCEPTION 'yunbao: rollover_max and rollover_step must be > 0; near_max and near_zero must be >= 0';
  END IF;
  IF rnm > rmax OR rnz > rmax THEN
    RAISE EXCEPTION 'yunbao: rollover_near_max and rollover_near_zero must be <= rollover_max';
  END IF;
  RETURN ARRAY[rmax, rstep, rnm, rnz];
END $f$;

-- Sort and deduplicate float8 points
CREATE FUNCTION yunbao_portable.yb_sort_dedup_pts(
  input_pts yunbao_portable.yb_pt[],
  conflict_is_error boolean,
  OUT pts yunbao_portable.yb_pt[],
  OUT duplicates bigint,
  OUT conflicts bigint
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  rec record;
  has_last boolean := false;
  last_ts bigint;
  last_v double precision;
  last_ep bigint;
  out_arr yunbao_portable.yb_pt[] := ARRAY[]::yunbao_portable.yb_pt[];
BEGIN
  duplicates := 0;
  conflicts := 0;
  IF input_pts IS NULL OR array_length(input_pts, 1) IS NULL THEN
    pts := out_arr;
    RETURN;
  END IF;
  FOR rec IN
    SELECT p.ts, p.v, p.epoch
    FROM unnest(input_pts) AS p
    ORDER BY p.ts ASC, p.v ASC, p.epoch ASC NULLS FIRST
  LOOP
    IF has_last AND rec.ts = last_ts THEN
      IF rec.v = last_v AND rec.epoch IS NOT DISTINCT FROM last_ep THEN
        duplicates := duplicates + 1;
      ELSE
        IF conflict_is_error THEN
          RAISE EXCEPTION 'yunbao: duplicate timestamp % with different values or epochs (% vs %)',
            yunbao_portable.yb_ts_utc(rec.ts), last_v, rec.v;
        END IF;
        conflicts := conflicts + 1;
      END IF;
    ELSE
      out_arr := array_append(out_arr, ROW(rec.ts, rec.v, rec.epoch)::yunbao_portable.yb_pt);
      has_last := true;
      last_ts := rec.ts;
      last_v := rec.v;
      last_ep := rec.epoch;
    END IF;
  END LOOP;
  pts := out_arr;
END $f$;


-- Public 5 state types as DOMAIN AS jsonb (wire-compatible with Rust yunbao JSON I/O,
-- scalar in PL/pgSQL SELECT ... INTO, distinct for overload resolution, pg_tle-compatible).
CREATE DOMAIN yunbao_portable.counter_state AS jsonb;
CREATE DOMAIN yunbao_portable.icounter_state AS json;
CREATE DOMAIN yunbao_portable.series_state AS jsonb;
CREATE DOMAIN yunbao_portable.state_state AS jsonb;
CREATE DOMAIN yunbao_portable.counter_series_state AS jsonb;

-- JSONB <-> internal record codecs
CREATE FUNCTION yunbao_portable.yb_cs_pack(r yunbao_portable.yb_counter_rec)
RETURNS yunbao_portable.counter_state LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT jsonb_build_object(
    'v', r.v, 'policy', r.policy, 'n', r.n,
    'first_ts', r.first_ts, 'first_val', r.first_val, 'first_epoch', r.first_epoch,
    'last_ts', r.last_ts, 'last_val', r.last_val, 'last_epoch', r.last_epoch,
    'delta', r.delta, 'drops', r.drops, 'epoch_changes', r.epoch_changes,
    'bucket_start', r.bucket_start, 'bucket_end', r.bucket_end,
    'skipped_gaps', r.skipped_gaps, 'rollover_count', r.rollover_count,
    'rollover_max', r.rollover_max, 'rollover_step', r.rollover_step,
    'rollover_near_max', r.rollover_near_max, 'rollover_near_zero', r.rollover_near_zero
  )::yunbao_portable.counter_state
$f$;

CREATE FUNCTION yunbao_portable.yb_cs_unpack(j yunbao_portable.counter_state)
RETURNS yunbao_portable.yb_counter_rec LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT ROW(
    (j->>'v')::int4, j->>'policy', (j->>'n')::bigint,
    (j->>'first_ts')::bigint, (j->>'first_val')::double precision, (j->>'first_epoch')::bigint,
    (j->>'last_ts')::bigint, (j->>'last_val')::double precision, (j->>'last_epoch')::bigint,
    (j->>'delta')::double precision, coalesce((j->>'drops')::bigint, 0), coalesce((j->>'epoch_changes')::bigint, 0),
    (j->>'bucket_start')::bigint, (j->>'bucket_end')::bigint,
    coalesce((j->>'skipped_gaps')::bigint, 0), coalesce((j->>'rollover_count')::bigint, 0),
    (j->>'rollover_max')::double precision, (j->>'rollover_step')::double precision,
    (j->>'rollover_near_max')::double precision, (j->>'rollover_near_zero')::double precision
  )::yunbao_portable.yb_counter_rec
$f$;

CREATE FUNCTION yunbao_portable.yb_ics_pack(r yunbao_portable.yb_icounter_rec)
RETURNS yunbao_portable.icounter_state LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT jsonb_build_object(
    'v', r.v, 'policy', r.policy, 'n', r.n,
    'first_ts', r.first_ts, 'first_val', r.first_val, 'first_epoch', r.first_epoch,
    'last_ts', r.last_ts, 'last_val', r.last_val, 'last_epoch', r.last_epoch,
    'delta', r.delta, 'drops', r.drops, 'epoch_changes', r.epoch_changes,
    'bucket_start', r.bucket_start, 'bucket_end', r.bucket_end,
    'skipped_gaps', r.skipped_gaps, 'rollover_count', r.rollover_count,
    'rollover_max', r.rollover_max, 'rollover_step', r.rollover_step,
    'rollover_near_max', r.rollover_near_max, 'rollover_near_zero', r.rollover_near_zero
  )::json::yunbao_portable.icounter_state
$f$;

CREATE FUNCTION yunbao_portable.yb_ics_unpack(j yunbao_portable.icounter_state)
RETURNS yunbao_portable.yb_icounter_rec LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT ROW(
    (j->>'v')::int4, j->>'policy', (j->>'n')::bigint,
    (j->>'first_ts')::bigint, (j->>'first_val')::bigint, (j->>'first_epoch')::bigint,
    (j->>'last_ts')::bigint, (j->>'last_val')::bigint, (j->>'last_epoch')::bigint,
    (j->>'delta')::numeric, coalesce((j->>'drops')::bigint, 0), coalesce((j->>'epoch_changes')::bigint, 0),
    (j->>'bucket_start')::bigint, (j->>'bucket_end')::bigint,
    coalesce((j->>'skipped_gaps')::bigint, 0), coalesce((j->>'rollover_count')::bigint, 0),
    (j->>'rollover_max')::bigint, (j->>'rollover_step')::bigint,
    (j->>'rollover_near_max')::bigint, (j->>'rollover_near_zero')::bigint
  )::yunbao_portable.yb_icounter_rec
$f$;

CREATE FUNCTION yunbao_portable.yb_ser_pack(r yunbao_portable.yb_series_rec)
RETURNS yunbao_portable.series_state LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT jsonb_build_object('v', r.v, 'ts', to_jsonb(r.ts), 'vals', to_jsonb(r.vals))::yunbao_portable.series_state
$f$;

CREATE FUNCTION yunbao_portable.yb_ser_unpack(j yunbao_portable.series_state)
RETURNS yunbao_portable.yb_series_rec LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT ROW(
    (j->>'v')::int4,
    ARRAY(SELECT elem::bigint FROM jsonb_array_elements_text(j->'ts') WITH ORDINALITY u(elem, o) ORDER BY o),
    ARRAY(SELECT elem::double precision FROM jsonb_array_elements_text(j->'vals') WITH ORDINALITY u(elem, o) ORDER BY o)
  )::yunbao_portable.yb_series_rec
$f$;

CREATE FUNCTION yunbao_portable.yb_st_pack(r yunbao_portable.yb_state_rec)
RETURNS yunbao_portable.state_state LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT jsonb_build_object('v', r.v, 'ts', to_jsonb(r.ts), 'states', to_jsonb(r.states))::yunbao_portable.state_state
$f$;

CREATE FUNCTION yunbao_portable.yb_st_unpack(j yunbao_portable.state_state)
RETURNS yunbao_portable.yb_state_rec LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT ROW(
    (j->>'v')::int4,
    ARRAY(SELECT elem::bigint FROM jsonb_array_elements_text(j->'ts') WITH ORDINALITY u(elem, o) ORDER BY o),
    ARRAY(SELECT elem FROM jsonb_array_elements_text(j->'states') WITH ORDINALITY u(elem, o) ORDER BY o)
  )::yunbao_portable.yb_state_rec
$f$;

CREATE FUNCTION yunbao_portable.yb_cser_pack(r yunbao_portable.yb_cseries_rec)
RETURNS yunbao_portable.counter_series_state LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT jsonb_build_object(
    'v', r.v, 'policy', r.policy,
    'ts', to_jsonb(r.ts), 'vals', to_jsonb(r.vals), 'epochs', to_jsonb(r.epochs),
    'snap_us', r.snap_us, 'snap_tolerance_us', r.snap_tolerance_us,
    'snapped', r.snapped, 'snap_outliers', r.snap_outliers, 'snap_merged', r.snap_merged,
    'rollover_max', r.rollover_max, 'rollover_step', r.rollover_step,
    'rollover_near_max', r.rollover_near_max, 'rollover_near_zero', r.rollover_near_zero
  )::yunbao_portable.counter_series_state
$f$;

CREATE FUNCTION yunbao_portable.yb_cser_unpack(j yunbao_portable.counter_series_state)
RETURNS yunbao_portable.yb_cseries_rec LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT ROW(
    (j->>'v')::int4, j->>'policy',
    ARRAY(SELECT elem::bigint FROM jsonb_array_elements_text(j->'ts') WITH ORDINALITY u(elem, o) ORDER BY o),
    ARRAY(SELECT elem::double precision FROM jsonb_array_elements_text(j->'vals') WITH ORDINALITY u(elem, o) ORDER BY o),
    ARRAY(SELECT CASE WHEN elem = 'null'::jsonb THEN NULL ELSE (elem#>>'{}')::bigint END FROM jsonb_array_elements(j->'epochs') WITH ORDINALITY u(elem, o) ORDER BY o),
    (j->>'snap_us')::bigint, (j->>'snap_tolerance_us')::bigint,
    coalesce((j->>'snapped')::bigint, 0), coalesce((j->>'snap_outliers')::bigint, 0), coalesce((j->>'snap_merged')::bigint, 0),
    (j->>'rollover_max')::double precision, (j->>'rollover_step')::double precision,
    (j->>'rollover_near_max')::double precision, (j->>'rollover_near_zero')::double precision
  )::yunbao_portable.yb_cseries_rec
$f$;

-- ============================================================================
-- Part 2: Float8 counter_agg, rollup(counter_state), accessors, counter_from_arrays
-- ============================================================================

CREATE FUNCTION yunbao_portable.yb_points_push(
  st yunbao_portable.yb_points_acc,
  ts timestamptz,
  val double precision,
  epoch bigint,
  policy text,
  gap_us bigint,
  thr double precision,
  mode text,
  snap_us bigint,
  snap_tol_us bigint,
  bucket_start bigint,
  bucket_end bigint,
  rmax double precision,
  rstep double precision,
  rnm double precision,
  rnz double precision
) RETURNS yunbao_portable.yb_points_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  acc yunbao_portable.yb_points_acc;
  t_us bigint;
  v double precision;
BEGIN
  IF ts IS NULL OR val IS NULL THEN
    RETURN st;
  END IF;
  t_us := yunbao_portable.yb_ts_us(ts);
  v := yunbao_portable.yb_check_val(val);
  IF st IS NULL THEN
    acc := ROW(
      ARRAY[]::yunbao_portable.yb_pt[],
      NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
    )::yunbao_portable.yb_points_acc;
  ELSE
    acc := st;
  END IF;

  IF policy IS NOT NULL THEN
    IF acc.policy IS NULL THEN acc.policy := policy;
    ELSIF acc.policy <> policy THEN RAISE EXCEPTION 'yunbao: policy must be the same for all rows of a group (% vs %)', acc.policy, policy;
    END IF;
  END IF;
  IF gap_us IS NOT NULL THEN
    IF acc.gap_us IS NULL THEN acc.gap_us := gap_us;
    ELSIF acc.gap_us <> gap_us THEN RAISE EXCEPTION 'yunbao: max_gap must be the same for all rows of a group';
    END IF;
  END IF;
  IF thr IS NOT NULL THEN
    IF acc.thr IS NULL THEN acc.thr := thr;
    ELSIF acc.thr <> thr THEN RAISE EXCEPTION 'yunbao: spike_threshold must be the same for all rows of a group';
    END IF;
  END IF;
  IF mode IS NOT NULL THEN
    IF acc.mode IS NULL THEN acc.mode := mode;
    ELSIF acc.mode <> mode THEN RAISE EXCEPTION 'yunbao: spike_mode must be the same for all rows of a group';
    END IF;
  END IF;
  IF snap_us IS NOT NULL THEN
    IF acc.snap_us IS NULL THEN
      acc.snap_us := snap_us;
      acc.snap_tol_us := snap_tol_us;
    ELSIF acc.snap_us <> snap_us OR acc.snap_tol_us <> snap_tol_us THEN
      RAISE EXCEPTION 'yunbao: snap / snap_tolerance must be the same for all rows of a group';
    END IF;
  END IF;
  IF bucket_start IS NOT NULL THEN
    IF acc.bucket_start IS NULL THEN
      acc.bucket_start := bucket_start;
      acc.bucket_end := bucket_end;
    ELSIF acc.bucket_start <> bucket_start OR acc.bucket_end <> bucket_end THEN
      RAISE EXCEPTION 'yunbao: bucket must be the same for all rows of a group';
    END IF;
  END IF;
  IF rmax IS NOT NULL THEN
    IF acc.rollover_max IS NULL THEN
      acc.rollover_max := rmax;
      acc.rollover_step := rstep;
      acc.rollover_near_max := rnm;
      acc.rollover_near_zero := rnz;
    ELSIF acc.rollover_max <> rmax OR acc.rollover_step <> rstep OR acc.rollover_near_max <> rnm OR acc.rollover_near_zero <> rnz THEN
      RAISE EXCEPTION 'yunbao: rollover must be the same for all rows of a group';
    END IF;
  END IF;
  IF acc.rollover_max IS NOT NULL AND v > acc.rollover_max THEN
    RAISE EXCEPTION 'yunbao: reading % at % is above rollover_max %', v, yunbao_portable.yb_ts_utc(t_us), acc.rollover_max;
  END IF;

  acc.pts := array_append(acc.pts, ROW(t_us, v, epoch)::yunbao_portable.yb_pt);
  RETURN acc;
END $f$;

CREATE FUNCTION yunbao_portable.yb_points_trans(
  st yunbao_portable.yb_points_acc, ts timestamptz, val double precision
) RETURNS yunbao_portable.yb_points_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_points_push(st, ts, val, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
$f$;

CREATE FUNCTION yunbao_portable.yb_points_combine(
  a yunbao_portable.yb_points_acc, b yunbao_portable.yb_points_acc
) RETURNS yunbao_portable.yb_points_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  res yunbao_portable.yb_points_acc;
BEGIN
  IF b IS NULL THEN RETURN a; END IF;
  IF a IS NULL THEN RETURN b; END IF;
  res := a;
  IF b.policy IS NOT NULL THEN
    IF res.policy IS NULL THEN res.policy := b.policy;
    ELSIF res.policy <> b.policy THEN RAISE EXCEPTION 'yunbao: policy must be the same for all rows of a group';
    END IF;
  END IF;
  IF b.gap_us IS NOT NULL THEN
    IF res.gap_us IS NULL THEN res.gap_us := b.gap_us;
    ELSIF res.gap_us <> b.gap_us THEN RAISE EXCEPTION 'yunbao: max_gap must be the same for all rows of a group';
    END IF;
  END IF;
  IF b.thr IS NOT NULL THEN
    IF res.thr IS NULL THEN res.thr := b.thr;
    ELSIF res.thr <> b.thr THEN RAISE EXCEPTION 'yunbao: spike_threshold must be the same for all rows of a group';
    END IF;
  END IF;
  IF b.mode IS NOT NULL THEN
    IF res.mode IS NULL THEN res.mode := b.mode;
    ELSIF res.mode <> b.mode THEN RAISE EXCEPTION 'yunbao: spike_mode must be the same for all rows of a group';
    END IF;
  END IF;
  IF b.snap_us IS NOT NULL THEN
    IF res.snap_us IS NULL THEN res.snap_us := b.snap_us; res.snap_tol_us := b.snap_tol_us;
    ELSIF res.snap_us <> b.snap_us OR res.snap_tol_us <> b.snap_tol_us THEN RAISE EXCEPTION 'yunbao: snap / snap_tolerance must be the same for all rows of a group';
    END IF;
  END IF;
  IF b.bucket_start IS NOT NULL THEN
    IF res.bucket_start IS NULL THEN res.bucket_start := b.bucket_start; res.bucket_end := b.bucket_end;
    ELSIF res.bucket_start <> b.bucket_start OR res.bucket_end <> b.bucket_end THEN RAISE EXCEPTION 'yunbao: bucket must be the same for all rows of a group';
    END IF;
  END IF;
  IF b.rollover_max IS NOT NULL THEN
    IF res.rollover_max IS NULL THEN
      res.rollover_max := b.rollover_max; res.rollover_step := b.rollover_step;
      res.rollover_near_max := b.rollover_near_max; res.rollover_near_zero := b.rollover_near_zero;
    ELSIF res.rollover_max <> b.rollover_max OR res.rollover_step <> b.rollover_step
       OR res.rollover_near_max <> b.rollover_near_max OR res.rollover_near_zero <> b.rollover_near_zero THEN
      RAISE EXCEPTION 'yunbao: rollover must be the same for all rows of a group';
    END IF;
  END IF;
  res.pts := res.pts || b.pts;
  RETURN res;
END $f$;

CREATE FUNCTION yunbao_portable.yb_counter_trans_p(
  st yunbao_portable.yb_points_acc, ts timestamptz, val double precision, policy text
) RETURNS yunbao_portable.yb_points_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_points_push(st, ts, val, NULL, yunbao_portable.yb_parse_policy(policy), NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
$f$;

CREATE FUNCTION yunbao_portable.yb_counter_trans_pe(
  st yunbao_portable.yb_points_acc, ts timestamptz, val double precision, policy text, epoch bigint
) RETURNS yunbao_portable.yb_points_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_points_push(st, ts, val, epoch, yunbao_portable.yb_parse_policy(policy), NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
$f$;

CREATE FUNCTION yunbao_portable.yb_counter_trans_peb(
  st yunbao_portable.yb_points_acc, ts timestamptz, val double precision, policy text, epoch bigint, bucket tstzrange
) RETURNS yunbao_portable.yb_points_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  pol text := yunbao_portable.yb_parse_policy(policy);
  b bigint[] := yunbao_portable.yb_parse_bucket(bucket, 'bucket');
BEGIN
  RETURN yunbao_portable.yb_points_push(st, ts, val, epoch, pol, NULL, NULL, NULL, NULL, NULL, b[1], b[2], NULL, NULL, NULL, NULL);
END $f$;

CREATE FUNCTION yunbao_portable.yb_counter_trans_roll(
  st yunbao_portable.yb_points_acc, ts timestamptz, val double precision, policy text, epoch bigint, bucket tstzrange,
  rollover_max double precision, rollover_step double precision, rollover_near_max double precision, rollover_near_zero double precision
) RETURNS yunbao_portable.yb_points_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  pol text := yunbao_portable.yb_parse_policy(policy);
  b bigint[] := yunbao_portable.yb_parse_bucket(bucket, 'bucket');
  r double precision[] := yunbao_portable.yb_parse_rollover(rollover_max, rollover_step, rollover_near_max, rollover_near_zero);
BEGIN
  RETURN yunbao_portable.yb_points_push(st, ts, val, epoch, pol, NULL, NULL, NULL, NULL, NULL, b[1], b[2], r[1], r[2], r[3], r[4]);
END $f$;

CREATE FUNCTION yunbao_portable.yb_counter_summarize(
  input_pts yunbao_portable.yb_pt[],
  pol text,
  b_start bigint,
  b_end bigint,
  rmax double precision,
  rstep double precision,
  rnm double precision,
  rnz double precision
) RETURNS yunbao_portable.yb_counter_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  sd record;
  pts yunbao_portable.yb_pt[];
  n int;
  i int;
  pv double precision;
  pe bigint;
  cv double precision;
  ce bigint;
  d double precision;
  v_delta double precision := 0.0;
  v_drops bigint := 0;
  v_epchg bigint := 0;
  v_rcnt bigint := 0;
BEGIN
  sd := yunbao_portable.yb_sort_dedup_pts(input_pts, true);
  pts := sd.pts;
  n := coalesce(array_length(pts, 1), 0);
  IF n = 0 THEN RETURN NULL; END IF;

  IF pol = 'reset' THEN
    FOR i IN 1..n LOOP
      IF pts[i].v < 0.0 THEN
        RAISE EXCEPTION 'yunbao: counter value % at % is negative; policy ''reset'' requires values >= 0',
          pts[i].v, yunbao_portable.yb_ts_utc(pts[i].ts);
      END IF;
    END LOOP;
  END IF;

  IF b_start IS NOT NULL THEN
    IF pts[1].ts < b_start OR pts[n].ts > b_end THEN
      RAISE EXCEPTION 'yunbao: reading is outside its bucket [%, %) (readings must satisfy bucket_start <= ts <= bucket_end)',
        yunbao_portable.yb_ts_utc(b_start), yunbao_portable.yb_ts_utc(b_end);
    END IF;
  END IF;

  IF rmax IS NOT NULL THEN
    FOR i IN 1..n LOOP
      IF pts[i].v > rmax THEN
        RAISE EXCEPTION 'yunbao: reading % at % is above rollover_max %',
          pts[i].v, yunbao_portable.yb_ts_utc(pts[i].ts), rmax;
      END IF;
    END LOOP;
  END IF;

  FOR i IN 2..n LOOP
    pv := pts[i-1].v; pe := pts[i-1].epoch;
    cv := pts[i].v;   ce := pts[i].epoch;
    IF pe IS DISTINCT FROM ce THEN
      v_epchg := v_epchg + 1;
    ELSE
      d := cv - pv;
      IF d >= 0.0 THEN
        v_delta := v_delta + d;
      ELSIF rmax IS NOT NULL AND cv < pv AND pv >= rmax - rnm AND cv <= rnz THEN
        v_delta := v_delta + (rmax - pv) + rstep + cv;
        v_rcnt := v_rcnt + 1;
      ELSE
        v_drops := v_drops + 1;
        IF pol = 'reset' THEN
          v_delta := v_delta + cv;
        END IF;
      END IF;
    END IF;
  END LOOP;

  RETURN ROW(
    3, pol, n::bigint,
    pts[1].ts, pts[1].v, pts[1].epoch,
    pts[n].ts, pts[n].v, pts[n].epoch,
    v_delta, v_drops, v_epchg,
    b_start, b_end, 0::bigint, v_rcnt,
    rmax, rstep, rnm, rnz
  )::yunbao_portable.yb_counter_rec;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_counter_final(st yunbao_portable.yb_points_acc)
RETURNS yunbao_portable.yb_counter_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
BEGIN
  IF st IS NULL THEN RETURN NULL; END IF;
  RETURN yunbao_portable.yb_counter_summarize(
    st.pts, coalesce(st.policy, 'reset'),
    st.bucket_start, st.bucket_end,
    st.rollover_max, st.rollover_step, st.rollover_near_max, st.rollover_near_zero
  );
END $f$;

CREATE FUNCTION yunbao_portable.yb_validate_counter(cs yunbao_portable.yb_counter_rec)
RETURNS void LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
BEGIN
  IF cs.v NOT IN (1, 2, 3) THEN
    RAISE EXCEPTION 'yunbao: unsupported counter_state version %', cs.v;
  END IF;
  IF cs.n < 1 OR cs.first_ts > cs.last_ts THEN
    RAISE EXCEPTION 'yunbao: invalid counter_state (n=%, first_ts > last_ts?)', cs.n;
  END IF;
  IF (cs.bucket_start IS NULL) <> (cs.bucket_end IS NULL)
     OR (cs.bucket_start IS NOT NULL AND NOT (cs.bucket_start < cs.bucket_end AND cs.bucket_start <= cs.first_ts AND cs.last_ts <= cs.bucket_end)) THEN
    RAISE EXCEPTION 'yunbao: invalid counter_state bucket (need bucket_start < bucket_end and readings inside)';
  END IF;
  PERFORM yunbao_portable.yb_parse_policy(cs.policy);
END $f$;

-- Rollup for counter_state
CREATE FUNCTION yunbao_portable.yb_parse_on_overlap(s text)
RETURNS text LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE x text;
BEGIN
  IF s IS NULL THEN RETURN 'error'; END IF;
  x := lower(btrim(s));
  IF x IN ('error', 'skip_identical') THEN RETURN x; END IF;
  RAISE EXCEPTION 'yunbao: unknown on_overlap "%" (expected ''error'' or ''skip_identical'')', x;
END $f$;

CREATE FUNCTION yunbao_portable.yb_parse_gap(s text)
RETURNS text LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE x text;
BEGIN
  IF s IS NULL THEN RETURN 'error'; END IF;
  x := lower(btrim(s));
  IF x IN ('error', 'bridge', 'skip') THEN RETURN x; END IF;
  RAISE EXCEPTION 'yunbao: unknown gap mode "%" (expected ''error'', ''bridge'' or ''skip'')', x;
END $f$;

CREATE FUNCTION yunbao_portable.yb_counter_rollup_push(
  st yunbao_portable.yb_rollup_acc, cs yunbao_portable.yb_counter_rec, on_ov text, g text
) RETURNS yunbao_portable.yb_rollup_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE acc yunbao_portable.yb_rollup_acc;
BEGIN
  IF cs IS NULL THEN RETURN st; END IF;
  PERFORM yunbao_portable.yb_validate_counter(cs);
  IF st IS NULL THEN
    acc := ROW(ARRAY[cs], on_ov, g)::yunbao_portable.yb_rollup_acc;
  ELSE
    acc := st;
    IF on_ov IS NOT NULL THEN
      IF acc.on_overlap IS NULL THEN acc.on_overlap := on_ov;
      ELSIF acc.on_overlap <> on_ov THEN RAISE EXCEPTION 'yunbao: on_overlap must be the same for all rows of a group';
      END IF;
    END IF;
    IF g IS NOT NULL THEN
      IF acc.gap IS NULL THEN acc.gap := g;
      ELSIF acc.gap <> g THEN RAISE EXCEPTION 'yunbao: gap must be the same for all rows of a group';
      END IF;
    END IF;
    acc.items := array_append(acc.items, cs);
  END IF;
  RETURN acc;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_counter_rollup_trans(st yunbao_portable.yb_rollup_acc, cs yunbao_portable.yb_counter_rec)
RETURNS yunbao_portable.yb_rollup_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_counter_rollup_push(st, cs, NULL, NULL)
$f$;

CREATE FUNCTION yunbao_portable.yb_r_counter_rollup_trans2(st yunbao_portable.yb_rollup_acc, cs yunbao_portable.yb_counter_rec, on_overlap text, gap text)
RETURNS yunbao_portable.yb_rollup_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_counter_rollup_push(st, cs, yunbao_portable.yb_parse_on_overlap(on_overlap), yunbao_portable.yb_parse_gap(gap))
$f$;

CREATE FUNCTION yunbao_portable.yb_counter_rollup_combine(a yunbao_portable.yb_rollup_acc, b yunbao_portable.yb_rollup_acc)
RETURNS yunbao_portable.yb_rollup_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE res yunbao_portable.yb_rollup_acc;
BEGIN
  IF b IS NULL THEN RETURN a; END IF;
  IF a IS NULL THEN RETURN b; END IF;
  res := a;
  IF b.on_overlap IS NOT NULL THEN
    IF res.on_overlap IS NULL THEN res.on_overlap := b.on_overlap;
    ELSIF res.on_overlap <> b.on_overlap THEN RAISE EXCEPTION 'yunbao: on_overlap must be the same for all rows of a group';
    END IF;
  END IF;
  IF b.gap IS NOT NULL THEN
    IF res.gap IS NULL THEN res.gap := b.gap;
    ELSIF res.gap <> b.gap THEN RAISE EXCEPTION 'yunbao: gap must be the same for all rows of a group';
    END IF;
  END IF;
  res.items := res.items || b.items;
  RETURN res;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_counter_rollup_final(st yunbao_portable.yb_rollup_acc)
RETURNS yunbao_portable.yb_counter_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  on_ov text;
  g text;
  rec yunbao_portable.yb_counter_rec;
  acc yunbao_portable.yb_counter_rec;
  prev yunbao_portable.yb_counter_rec;
  first_row boolean := true;
  all_ranges boolean := false;
  both_r boolean;
  bucket_ov boolean;
  not_adj boolean;
  d double precision;
BEGIN
  IF st IS NULL OR st.items IS NULL OR array_length(st.items, 1) IS NULL THEN
    RETURN NULL;
  END IF;
  on_ov := coalesce(st.on_overlap, 'error');
  g := coalesce(st.gap, 'error');

  FOR rec IN
    SELECT x.*
    FROM unnest(st.items) AS x
    ORDER BY coalesce(x.bucket_start, x.first_ts) ASC, x.first_ts ASC, x.last_ts ASC
  LOOP
    PERFORM yunbao_portable.yb_validate_counter(rec);
    IF first_row THEN
      acc := rec;
      acc.v := 3;
      prev := rec;
      all_ranges := (acc.bucket_start IS NOT NULL);
      first_row := false;
      CONTINUE;
    END IF;

    IF rec.policy <> acc.policy THEN
      RAISE EXCEPTION 'yunbao: cannot roll up counter states with different policies (% vs %)', acc.policy, rec.policy;
    END IF;
    IF rec.rollover_max IS DISTINCT FROM acc.rollover_max
       OR rec.rollover_step IS DISTINCT FROM acc.rollover_step
       OR rec.rollover_near_max IS DISTINCT FROM acc.rollover_near_max
       OR rec.rollover_near_zero IS DISTINCT FROM acc.rollover_near_zero THEN
      RAISE EXCEPTION 'yunbao: cannot roll up counter states with different rollover settings';
    END IF;
    IF on_ov = 'skip_identical' AND rec IS NOT DISTINCT FROM prev THEN
      CONTINUE;
    END IF;

    both_r := (prev.bucket_end IS NOT NULL AND rec.bucket_start IS NOT NULL);
    bucket_ov := both_r AND (rec.bucket_start < prev.bucket_end);
    IF acc.last_ts > rec.first_ts OR bucket_ov THEN
      RAISE EXCEPTION 'yunbao: overlapping counter states cannot be rolled up';
    END IF;

    not_adj := both_r AND (prev.bucket_end < rec.bucket_start);
    IF not_adj AND g = 'error' THEN
      RAISE EXCEPTION 'yunbao: counter states are not adjacent: gap of % s', (rec.bucket_start - prev.bucket_end)::double precision / 1e6;
    END IF;

    IF not_adj AND g = 'skip' THEN
      acc.n := acc.n + rec.n;
      acc.skipped_gaps := acc.skipped_gaps + 1;
    ELSIF acc.last_ts = rec.first_ts THEN
      IF acc.last_val = rec.first_val AND acc.last_epoch IS NOT DISTINCT FROM rec.first_epoch THEN
        acc.n := acc.n + rec.n - 1;
      ELSE
        RAISE EXCEPTION 'yunbao: counter states share boundary % with different values', yunbao_portable.yb_ts_utc(rec.first_ts);
      END IF;
    ELSE
      IF acc.last_epoch IS DISTINCT FROM rec.first_epoch THEN
        acc.epoch_changes := acc.epoch_changes + 1;
      ELSE
        d := rec.first_val - acc.last_val;
        IF d >= 0.0 THEN
          acc.delta := acc.delta + d;
        ELSIF acc.rollover_max IS NOT NULL AND rec.first_val < acc.last_val
              AND acc.last_val >= acc.rollover_max - acc.rollover_near_max
              AND rec.first_val <= acc.rollover_near_zero THEN
          acc.delta := acc.delta + (acc.rollover_max - acc.last_val) + acc.rollover_step + rec.first_val;
          acc.rollover_count := acc.rollover_count + 1;
        ELSE
          acc.drops := acc.drops + 1;
          IF acc.policy = 'reset' THEN
            acc.delta := acc.delta + rec.first_val;
          END IF;
        END IF;
      END IF;
      acc.n := acc.n + rec.n;
    END IF;

    acc.delta := acc.delta + rec.delta;
    acc.drops := acc.drops + rec.drops;
    acc.epoch_changes := acc.epoch_changes + rec.epoch_changes;
    acc.skipped_gaps := acc.skipped_gaps + rec.skipped_gaps;
    acc.rollover_count := acc.rollover_count + rec.rollover_count;
    acc.last_ts := rec.last_ts;
    acc.last_val := rec.last_val;
    acc.last_epoch := rec.last_epoch;
    all_ranges := all_ranges AND (rec.bucket_start IS NOT NULL);
    IF all_ranges THEN
      acc.bucket_start := least(acc.bucket_start, rec.bucket_start);
      acc.bucket_end := greatest(acc.bucket_end, rec.bucket_end);
    ELSE
      acc.bucket_start := NULL;
      acc.bucket_end := NULL;
    END IF;
    prev := rec;
  END LOOP;
  RETURN acc;
END $f$;

-- Accessors for counter_state
CREATE FUNCTION yunbao_portable.yb_r_delta(cs yunbao_portable.yb_counter_rec) RETURNS double precision LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_counter(cs); RETURN cs.delta; END $f$;

CREATE FUNCTION yunbao_portable.yb_r_rate(cs yunbao_portable.yb_counter_rec) RETURNS double precision LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
DECLARE span bigint;
BEGIN
  PERFORM yunbao_portable.yb_validate_counter(cs);
  span := cs.last_ts - cs.first_ts;
  IF span <= 0 THEN RETURN NULL; END IF;
  RETURN cs.delta / (span::double precision / 1000000.0);
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_drops(cs yunbao_portable.yb_counter_rec) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT cs.drops $f$;
CREATE FUNCTION yunbao_portable.yb_r_epoch_changes(cs yunbao_portable.yb_counter_rec) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT cs.epoch_changes $f$;
CREATE FUNCTION yunbao_portable.yb_r_num_points(cs yunbao_portable.yb_counter_rec) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT cs.n $f$;
CREATE FUNCTION yunbao_portable.yb_r_first_time(cs yunbao_portable.yb_counter_rec) RETURNS timestamptz LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_us_ts(cs.first_ts) $f$;
CREATE FUNCTION yunbao_portable.yb_r_last_time(cs yunbao_portable.yb_counter_rec) RETURNS timestamptz LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_us_ts(cs.last_ts) $f$;
CREATE FUNCTION yunbao_portable.yb_r_first_val(cs yunbao_portable.yb_counter_rec) RETURNS double precision LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT cs.first_val $f$;
CREATE FUNCTION yunbao_portable.yb_r_last_val(cs yunbao_portable.yb_counter_rec) RETURNS double precision LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT cs.last_val $f$;
CREATE FUNCTION yunbao_portable.yb_r_counter_policy(cs yunbao_portable.yb_counter_rec) RETURNS text LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT cs.policy $f$;

CREATE FUNCTION yunbao_portable.yb_r_bucket_range(cs yunbao_portable.yb_counter_rec) RETURNS tstzrange LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN
  PERFORM yunbao_portable.yb_validate_counter(cs);
  IF cs.bucket_start IS NULL THEN RETURN NULL; END IF;
  RETURN tstzrange(yunbao_portable.yb_us_ts(cs.bucket_start), yunbao_portable.yb_us_ts(cs.bucket_end), '[)');
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_skipped_gaps(cs yunbao_portable.yb_counter_rec) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT cs.skipped_gaps $f$;

CREATE FUNCTION yunbao_portable.yb_r_rollover_count(cs yunbao_portable.yb_counter_rec) RETURNS bigint LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_counter(cs); RETURN cs.rollover_count; END $f$;

CREATE FUNCTION yunbao_portable.yb_r_counter_from_arrays(
  ts timestamptz[], vals double precision[], policy text DEFAULT 'reset'
) RETURNS yunbao_portable.yb_counter_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int;
  m int;
  pol text;
  i int;
  pts yunbao_portable.yb_pt[] := ARRAY[]::yunbao_portable.yb_pt[];
  v double precision;
BEGIN
  IF ts IS NULL OR vals IS NULL THEN RETURN NULL; END IF;
  n := coalesce(array_length(ts, 1), 0);
  m := coalesce(array_length(vals, 1), 0);
  IF n <> m THEN
    RAISE EXCEPTION 'yunbao: counter_from_arrays array length mismatch (% vs %)', n, m;
  END IF;
  pol := yunbao_portable.yb_parse_policy(policy);
  FOR i IN 1..n LOOP
    IF ts[i] IS NOT NULL AND vals[i] IS NOT NULL THEN
      v := yunbao_portable.yb_check_val(vals[i]);
      IF v < 0.0 THEN
        RAISE EXCEPTION 'yunbao: counter value (%) must be finite and >= 0', v;
      END IF;
      pts := array_append(pts, ROW(yunbao_portable.yb_ts_us(ts[i]), v, NULL::bigint)::yunbao_portable.yb_pt);
    END IF;
  END LOOP;
  RETURN yunbao_portable.yb_counter_summarize(pts, pol, NULL, NULL, NULL, NULL, NULL, NULL);
END $f$;

-- ============================================================================
-- Part 3: Exact Integer icounter_state (bigint & integer overloads, numeric delta)
-- ============================================================================

CREATE FUNCTION yunbao_portable.yb_validate_icounter(cs yunbao_portable.yb_icounter_rec)
RETURNS void LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
BEGIN
  IF cs.v <> 1 THEN
    RAISE EXCEPTION 'yunbao: unsupported icounter_state version %', cs.v;
  END IF;
  IF cs.n <= 0 OR cs.last_ts < cs.first_ts THEN
    RAISE EXCEPTION 'yunbao: invalid icounter_state';
  END IF;
END $f$;

CREATE FUNCTION yunbao_portable.yb_icounter_push(
  st yunbao_portable.yb_ipoints_acc,
  ts timestamptz,
  val bigint,
  policy text,
  epoch bigint,
  bucket tstzrange,
  rmax bigint,
  rstep bigint,
  rnm bigint,
  rnz bigint
) RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  acc yunbao_portable.yb_ipoints_acc;
  pol text;
  b bigint[];
  r bigint[];
  t_us bigint;
BEGIN
  IF policy IS NOT NULL THEN pol := yunbao_portable.yb_parse_policy(policy); END IF;
  IF bucket IS NOT NULL THEN b := yunbao_portable.yb_parse_bucket(bucket, 'bucket'); END IF;
  r := yunbao_portable.yb_parse_irollover(rmax, rstep, rnm, rnz);

  IF st IS NULL THEN
    acc := ROW(ARRAY[]::yunbao_portable.yb_ipt[], NULL, NULL, NULL, NULL, NULL, NULL, NULL)::yunbao_portable.yb_ipoints_acc;
  ELSE
    acc := st;
  END IF;

  IF pol IS NOT NULL THEN
    IF acc.policy IS NULL THEN acc.policy := pol;
    ELSIF acc.policy <> pol THEN RAISE EXCEPTION 'yunbao: policy must be constant within one aggregate group';
    END IF;
  END IF;
  IF b IS NOT NULL THEN
    IF acc.bucket_start IS NULL THEN acc.bucket_start := b[1]; acc.bucket_end := b[2];
    ELSIF acc.bucket_start <> b[1] OR acc.bucket_end <> b[2] THEN RAISE EXCEPTION 'yunbao: bucket must be constant within one aggregate group';
    END IF;
  END IF;
  IF r IS NOT NULL THEN
    IF acc.rollover_max IS NULL THEN
      acc.rollover_max := r[1]; acc.rollover_step := r[2]; acc.rollover_near_max := r[3]; acc.rollover_near_zero := r[4];
    ELSIF acc.rollover_max <> r[1] OR acc.rollover_step <> r[2] OR acc.rollover_near_max <> r[3] OR acc.rollover_near_zero <> r[4] THEN
      RAISE EXCEPTION 'yunbao: rollover must be constant within one aggregate group';
    END IF;
  END IF;

  IF ts IS NOT NULL AND val IS NOT NULL THEN
    IF val < 0 THEN
      RAISE EXCEPTION 'yunbao: integer counter value (%) must be >= 0', val;
    END IF;
    t_us := yunbao_portable.yb_ts_us(ts);
    acc.pts := array_append(acc.pts, ROW(t_us, val, epoch)::yunbao_portable.yb_ipt);
  END IF;
  RETURN acc;
END $f$;

CREATE FUNCTION yunbao_portable.yb_icounter_trans(st yunbao_portable.yb_ipoints_acc, ts timestamptz, v bigint)
RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_push(st, ts, v, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
$f$;
CREATE FUNCTION yunbao_portable.yb_icounter_trans_p(st yunbao_portable.yb_ipoints_acc, ts timestamptz, v bigint, p text)
RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_push(st, ts, v, p, NULL, NULL, NULL, NULL, NULL, NULL)
$f$;
CREATE FUNCTION yunbao_portable.yb_icounter_trans_pe(st yunbao_portable.yb_ipoints_acc, ts timestamptz, v bigint, p text, ep bigint)
RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_push(st, ts, v, p, ep, NULL, NULL, NULL, NULL, NULL)
$f$;
CREATE FUNCTION yunbao_portable.yb_icounter_trans_peb(st yunbao_portable.yb_ipoints_acc, ts timestamptz, v bigint, p text, ep bigint, b tstzrange)
RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_push(st, ts, v, p, ep, b, NULL, NULL, NULL, NULL)
$f$;
CREATE FUNCTION yunbao_portable.yb_icounter_trans_roll(
  st yunbao_portable.yb_ipoints_acc, ts timestamptz, v bigint, p text, ep bigint, b tstzrange,
  rmax bigint, rstep bigint, rnm bigint, rnz bigint
) RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_push(st, ts, v, p, ep, b, rmax, rstep, rnm, rnz)
$f$;

-- int4 overloads
CREATE FUNCTION yunbao_portable.yb_i4counter_trans(st yunbao_portable.yb_ipoints_acc, ts timestamptz, v integer)
RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_push(st, ts, v::bigint, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
$f$;
CREATE FUNCTION yunbao_portable.yb_i4counter_trans_p(st yunbao_portable.yb_ipoints_acc, ts timestamptz, v integer, p text)
RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_push(st, ts, v::bigint, p, NULL, NULL, NULL, NULL, NULL, NULL)
$f$;
CREATE FUNCTION yunbao_portable.yb_i4counter_trans_pe(st yunbao_portable.yb_ipoints_acc, ts timestamptz, v integer, p text, ep bigint)
RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_push(st, ts, v::bigint, p, ep, NULL, NULL, NULL, NULL, NULL)
$f$;
CREATE FUNCTION yunbao_portable.yb_i4counter_trans_peb(st yunbao_portable.yb_ipoints_acc, ts timestamptz, v integer, p text, ep bigint, b tstzrange)
RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_push(st, ts, v::bigint, p, ep, b, NULL, NULL, NULL, NULL)
$f$;

CREATE FUNCTION yunbao_portable.yb_icounter_combine(a yunbao_portable.yb_ipoints_acc, b yunbao_portable.yb_ipoints_acc)
RETURNS yunbao_portable.yb_ipoints_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE res yunbao_portable.yb_ipoints_acc;
BEGIN
  IF b IS NULL THEN RETURN a; END IF;
  IF a IS NULL THEN RETURN b; END IF;
  res := a;
  IF b.policy IS NOT NULL THEN
    IF res.policy IS NULL THEN res.policy := b.policy;
    ELSIF res.policy <> b.policy THEN RAISE EXCEPTION 'yunbao: policy must be constant within one aggregate group';
    END IF;
  END IF;
  IF b.bucket_start IS NOT NULL THEN
    IF res.bucket_start IS NULL THEN res.bucket_start := b.bucket_start; res.bucket_end := b.bucket_end;
    ELSIF res.bucket_start <> b.bucket_start OR res.bucket_end <> b.bucket_end THEN RAISE EXCEPTION 'yunbao: bucket must be constant within one aggregate group';
    END IF;
  END IF;
  IF b.rollover_max IS NOT NULL THEN
    IF res.rollover_max IS NULL THEN
      res.rollover_max := b.rollover_max; res.rollover_step := b.rollover_step;
      res.rollover_near_max := b.rollover_near_max; res.rollover_near_zero := b.rollover_near_zero;
    ELSIF res.rollover_max <> b.rollover_max OR res.rollover_step <> b.rollover_step
       OR res.rollover_near_max <> b.rollover_near_max OR res.rollover_near_zero <> b.rollover_near_zero THEN
      RAISE EXCEPTION 'yunbao: rollover must be constant within one aggregate group';
    END IF;
  END IF;
  res.pts := res.pts || b.pts;
  RETURN res;
END $f$;

CREATE FUNCTION yunbao_portable.yb_icounter_summarize(
  input_pts yunbao_portable.yb_ipt[],
  pol text,
  b_start bigint,
  b_end bigint,
  rmax bigint,
  rstep bigint,
  rnm bigint,
  rnz bigint
) RETURNS yunbao_portable.yb_icounter_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  rec record;
  pts yunbao_portable.yb_ipt[] := ARRAY[]::yunbao_portable.yb_ipt[];
  has_last boolean := false;
  last_ts bigint;
  last_v bigint;
  last_ep bigint;
  n int;
  i int;
  pv bigint; pe bigint; cv bigint; ce bigint;
  v_delta numeric := 0;
  v_drops bigint := 0;
  v_epchg bigint := 0;
  v_rcnt bigint := 0;
BEGIN
  IF input_pts IS NULL OR array_length(input_pts, 1) IS NULL THEN RETURN NULL; END IF;
  FOR rec IN
    SELECT p.ts, p.v, p.epoch
    FROM unnest(input_pts) AS p
    ORDER BY p.ts ASC, p.v ASC, p.epoch ASC NULLS FIRST
  LOOP
    IF has_last AND rec.ts = last_ts THEN
      IF rec.v = last_v AND rec.epoch IS NOT DISTINCT FROM last_ep THEN
        CONTINUE;
      ELSE
        RAISE EXCEPTION 'yunbao: duplicate timestamp % with different values or epochs (% vs %)',
          yunbao_portable.yb_ts_utc(rec.ts), last_v, rec.v;
      END IF;
    END IF;
    pts := array_append(pts, ROW(rec.ts, rec.v, rec.epoch)::yunbao_portable.yb_ipt);
    has_last := true; last_ts := rec.ts; last_v := rec.v; last_ep := rec.epoch;
  END LOOP;

  n := coalesce(array_length(pts, 1), 0);
  IF n = 0 THEN RETURN NULL; END IF;

  FOR i IN 2..n LOOP
    pv := pts[i-1].v; pe := pts[i-1].epoch;
    cv := pts[i].v;   ce := pts[i].epoch;
    IF pe IS DISTINCT FROM ce THEN
      v_epchg := v_epchg + 1;
    ELSIF cv >= pv THEN
      v_delta := v_delta + (cv::numeric - pv::numeric);
    ELSIF rmax IS NOT NULL AND pv <= rmax AND pv::numeric >= rmax::numeric - rnm::numeric AND cv <= rnz THEN
      v_delta := v_delta + (rmax::numeric - pv::numeric) + rstep::numeric + cv::numeric;
      v_rcnt := v_rcnt + 1;
    ELSE
      v_drops := v_drops + 1;
      IF pol = 'reset' THEN
        v_delta := v_delta + cv::numeric;
      END IF;
    END IF;
  END LOOP;

  RETURN ROW(
    1, pol, n::bigint,
    pts[1].ts, pts[1].v, pts[1].epoch,
    pts[n].ts, pts[n].v, pts[n].epoch,
    v_delta, v_drops, v_epchg,
    b_start, b_end, 0::bigint, v_rcnt,
    rmax, rstep, rnm, rnz
  )::yunbao_portable.yb_icounter_rec;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_icounter_final(st yunbao_portable.yb_ipoints_acc)
RETURNS yunbao_portable.yb_icounter_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
BEGIN
  IF st IS NULL THEN RETURN NULL; END IF;
  RETURN yunbao_portable.yb_icounter_summarize(
    st.pts, coalesce(st.policy, 'reset'),
    st.bucket_start, st.bucket_end,
    st.rollover_max, st.rollover_step, st.rollover_near_max, st.rollover_near_zero
  );
END $f$;

-- Rollup for icounter_state
CREATE FUNCTION yunbao_portable.yb_icounter_rollup_push(
  st yunbao_portable.yb_irollup_acc, cs yunbao_portable.yb_icounter_rec, on_ov text, g text
) RETURNS yunbao_portable.yb_irollup_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE acc yunbao_portable.yb_irollup_acc;
BEGIN
  IF cs IS NULL THEN RETURN st; END IF;
  PERFORM yunbao_portable.yb_validate_icounter(cs);
  IF st IS NULL THEN
    acc := ROW(ARRAY[cs], on_ov, g)::yunbao_portable.yb_irollup_acc;
  ELSE
    acc := st;
    IF on_ov IS NOT NULL THEN
      IF acc.on_overlap IS NULL THEN acc.on_overlap := on_ov;
      ELSIF acc.on_overlap <> on_ov THEN RAISE EXCEPTION 'yunbao: on_overlap must be constant within one aggregate group';
      END IF;
    END IF;
    IF g IS NOT NULL THEN
      IF acc.gap IS NULL THEN acc.gap := g;
      ELSIF acc.gap <> g THEN RAISE EXCEPTION 'yunbao: gap must be constant within one aggregate group';
      END IF;
    END IF;
    acc.items := array_append(acc.items, cs);
  END IF;
  RETURN acc;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_icounter_rollup_trans(st yunbao_portable.yb_irollup_acc, cs yunbao_portable.yb_icounter_rec)
RETURNS yunbao_portable.yb_irollup_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_rollup_push(st, cs, NULL, NULL)
$f$;

CREATE FUNCTION yunbao_portable.yb_r_icounter_rollup_trans2(st yunbao_portable.yb_irollup_acc, cs yunbao_portable.yb_icounter_rec, on_overlap text, gap text)
RETURNS yunbao_portable.yb_irollup_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_icounter_rollup_push(st, cs, yunbao_portable.yb_parse_on_overlap(on_overlap), yunbao_portable.yb_parse_gap(gap))
$f$;

CREATE FUNCTION yunbao_portable.yb_icounter_rollup_combine(a yunbao_portable.yb_irollup_acc, b yunbao_portable.yb_irollup_acc)
RETURNS yunbao_portable.yb_irollup_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE res yunbao_portable.yb_irollup_acc;
BEGIN
  IF b IS NULL THEN RETURN a; END IF;
  IF a IS NULL THEN RETURN b; END IF;
  res := a;
  IF b.on_overlap IS NOT NULL THEN
    IF res.on_overlap IS NULL THEN res.on_overlap := b.on_overlap;
    ELSIF res.on_overlap <> b.on_overlap THEN RAISE EXCEPTION 'yunbao: on_overlap must be constant within one aggregate group';
    END IF;
  END IF;
  IF b.gap IS NOT NULL THEN
    IF res.gap IS NULL THEN res.gap := b.gap;
    ELSIF res.gap <> b.gap THEN RAISE EXCEPTION 'yunbao: gap must be constant within one aggregate group';
    END IF;
  END IF;
  res.items := res.items || b.items;
  RETURN res;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_icounter_rollup_final(st yunbao_portable.yb_irollup_acc)
RETURNS yunbao_portable.yb_icounter_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  on_ov text;
  g text;
  rec yunbao_portable.yb_icounter_rec;
  acc yunbao_portable.yb_icounter_rec;
  prev yunbao_portable.yb_icounter_rec;
  first_row boolean := true;
  all_ranges boolean := false;
  both_r boolean;
  bucket_ov boolean;
  not_adj boolean;
BEGIN
  IF st IS NULL OR st.items IS NULL OR array_length(st.items, 1) IS NULL THEN
    RETURN NULL;
  END IF;
  on_ov := coalesce(st.on_overlap, 'error');
  g := coalesce(st.gap, 'error');

  FOR rec IN
    SELECT x.*
    FROM unnest(st.items) AS x
    ORDER BY coalesce(x.bucket_start, x.first_ts) ASC, x.first_ts ASC, x.last_ts ASC
  LOOP
    PERFORM yunbao_portable.yb_validate_icounter(rec);
    IF first_row THEN
      acc := rec;
      prev := rec;
      all_ranges := (acc.bucket_start IS NOT NULL);
      first_row := false;
      CONTINUE;
    END IF;

    IF rec.policy <> acc.policy THEN
      RAISE EXCEPTION 'yunbao: cannot roll up icounter states with different policies (% vs %)', acc.policy, rec.policy;
    END IF;
    IF rec.rollover_max IS DISTINCT FROM acc.rollover_max
       OR rec.rollover_step IS DISTINCT FROM acc.rollover_step
       OR rec.rollover_near_max IS DISTINCT FROM acc.rollover_near_max
       OR rec.rollover_near_zero IS DISTINCT FROM acc.rollover_near_zero THEN
      RAISE EXCEPTION 'yunbao: cannot roll up icounter states with different rollover settings';
    END IF;
    IF on_ov = 'skip_identical' AND rec IS NOT DISTINCT FROM prev THEN
      CONTINUE;
    END IF;

    both_r := (prev.bucket_end IS NOT NULL AND rec.bucket_start IS NOT NULL);
    bucket_ov := both_r AND (rec.bucket_start < prev.bucket_end);
    IF acc.last_ts > rec.first_ts OR bucket_ov THEN
      RAISE EXCEPTION 'yunbao: overlapping icounter states cannot be rolled up';
    END IF;

    not_adj := both_r AND (prev.bucket_end < rec.bucket_start);
    IF not_adj AND g = 'error' THEN
      RAISE EXCEPTION 'yunbao: icounter states are not adjacent';
    END IF;

    IF not_adj AND g = 'skip' THEN
      acc.n := acc.n + rec.n;
      acc.skipped_gaps := acc.skipped_gaps + 1;
    ELSIF acc.last_ts = rec.first_ts THEN
      IF acc.last_val = rec.first_val AND acc.last_epoch IS NOT DISTINCT FROM rec.first_epoch THEN
        acc.n := acc.n + rec.n - 1;
      ELSE
        RAISE EXCEPTION 'yunbao: icounter states share boundary % with different values', yunbao_portable.yb_ts_utc(rec.first_ts);
      END IF;
    ELSE
      IF acc.last_epoch IS DISTINCT FROM rec.first_epoch THEN
        acc.epoch_changes := acc.epoch_changes + 1;
      ELSIF rec.first_val >= acc.last_val THEN
        acc.delta := acc.delta + (rec.first_val::numeric - acc.last_val::numeric);
      ELSIF acc.rollover_max IS NOT NULL AND acc.last_val <= acc.rollover_max
            AND acc.last_val::numeric >= acc.rollover_max::numeric - acc.rollover_near_max::numeric
            AND rec.first_val <= acc.rollover_near_zero THEN
        acc.delta := acc.delta + (acc.rollover_max::numeric - acc.last_val::numeric) + acc.rollover_step::numeric + rec.first_val::numeric;
        acc.rollover_count := acc.rollover_count + 1;
      ELSE
        acc.drops := acc.drops + 1;
        IF acc.policy = 'reset' THEN
          acc.delta := acc.delta + rec.first_val::numeric;
        END IF;
      END IF;
      acc.n := acc.n + rec.n;
    END IF;

    acc.delta := acc.delta + rec.delta;
    acc.drops := acc.drops + rec.drops;
    acc.epoch_changes := acc.epoch_changes + rec.epoch_changes;
    acc.skipped_gaps := acc.skipped_gaps + rec.skipped_gaps;
    acc.rollover_count := acc.rollover_count + rec.rollover_count;
    acc.last_ts := rec.last_ts;
    acc.last_val := rec.last_val;
    acc.last_epoch := rec.last_epoch;
    all_ranges := all_ranges AND (rec.bucket_start IS NOT NULL);
    IF all_ranges THEN
      acc.bucket_start := least(acc.bucket_start, rec.bucket_start);
      acc.bucket_end := greatest(acc.bucket_end, rec.bucket_end);
    ELSE
      acc.bucket_start := NULL;
      acc.bucket_end := NULL;
    END IF;
    prev := rec;
  END LOOP;
  RETURN acc;
END $f$;

-- Accessors for icounter_state
CREATE FUNCTION yunbao_portable.yb_r_delta(cs yunbao_portable.yb_icounter_rec) RETURNS numeric LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN cs.delta; END $f$;

CREATE FUNCTION yunbao_portable.yb_r_rate(cs yunbao_portable.yb_icounter_rec) RETURNS double precision LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
DECLARE span bigint;
BEGIN
  PERFORM yunbao_portable.yb_validate_icounter(cs);
  span := cs.last_ts - cs.first_ts;
  IF span <= 0 THEN RETURN NULL; END IF;
  RETURN cs.delta::double precision / (span::double precision / 1000000.0);
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_drops(cs yunbao_portable.yb_icounter_rec) RETURNS bigint LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN cs.drops; END $f$;
CREATE FUNCTION yunbao_portable.yb_r_epoch_changes(cs yunbao_portable.yb_icounter_rec) RETURNS bigint LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN cs.epoch_changes; END $f$;
CREATE FUNCTION yunbao_portable.yb_r_num_points(cs yunbao_portable.yb_icounter_rec) RETURNS bigint LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN cs.n; END $f$;
CREATE FUNCTION yunbao_portable.yb_r_first_time(cs yunbao_portable.yb_icounter_rec) RETURNS timestamptz LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN yunbao_portable.yb_us_ts(cs.first_ts); END $f$;
CREATE FUNCTION yunbao_portable.yb_r_last_time(cs yunbao_portable.yb_icounter_rec) RETURNS timestamptz LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN yunbao_portable.yb_us_ts(cs.last_ts); END $f$;
CREATE FUNCTION yunbao_portable.yb_r_first_val(cs yunbao_portable.yb_icounter_rec) RETURNS bigint LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN cs.first_val; END $f$;
CREATE FUNCTION yunbao_portable.yb_r_last_val(cs yunbao_portable.yb_icounter_rec) RETURNS bigint LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN cs.last_val; END $f$;
CREATE FUNCTION yunbao_portable.yb_r_counter_policy(cs yunbao_portable.yb_icounter_rec) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN cs.policy; END $f$;

CREATE FUNCTION yunbao_portable.yb_r_bucket_range(cs yunbao_portable.yb_icounter_rec) RETURNS tstzrange LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN
  PERFORM yunbao_portable.yb_validate_icounter(cs);
  IF cs.bucket_start IS NULL THEN RETURN NULL; END IF;
  RETURN tstzrange(yunbao_portable.yb_us_ts(cs.bucket_start), yunbao_portable.yb_us_ts(cs.bucket_end), '[)');
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_skipped_gaps(cs yunbao_portable.yb_icounter_rec) RETURNS bigint LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN cs.skipped_gaps; END $f$;
CREATE FUNCTION yunbao_portable.yb_r_rollover_count(cs yunbao_portable.yb_icounter_rec) RETURNS bigint LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN PERFORM yunbao_portable.yb_validate_icounter(cs); RETURN cs.rollover_count; END $f$;

CREATE FUNCTION yunbao_portable.yb_r_counter_from_arrays(
  ts timestamptz[], vals bigint[], policy text DEFAULT 'reset'
) RETURNS yunbao_portable.yb_icounter_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int; m int; pol text; i int;
  pts yunbao_portable.yb_ipt[] := ARRAY[]::yunbao_portable.yb_ipt[];
BEGIN
  IF ts IS NULL OR vals IS NULL THEN RETURN NULL; END IF;
  n := coalesce(array_length(ts, 1), 0);
  m := coalesce(array_length(vals, 1), 0);
  IF n <> m THEN RAISE EXCEPTION 'yunbao: counter_from_arrays array length mismatch (% vs %)', n, m; END IF;
  pol := yunbao_portable.yb_parse_policy(policy);
  FOR i IN 1..n LOOP
    IF ts[i] IS NOT NULL AND vals[i] IS NOT NULL THEN
      IF vals[i] < 0 THEN RAISE EXCEPTION 'yunbao: integer counter value (%) must be >= 0', vals[i]; END IF;
      pts := array_append(pts, ROW(yunbao_portable.yb_ts_us(ts[i]), vals[i], NULL::bigint)::yunbao_portable.yb_ipt);
    END IF;
  END LOOP;
  RETURN yunbao_portable.yb_icounter_summarize(pts, pol, NULL, NULL, NULL, NULL, NULL, NULL);
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_counter_from_arrays(
  ts timestamptz[], vals integer[], policy text DEFAULT 'reset'
) RETURNS yunbao_portable.yb_icounter_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int; m int; pol text; i int;
  pts yunbao_portable.yb_ipt[] := ARRAY[]::yunbao_portable.yb_ipt[];
BEGIN
  IF ts IS NULL OR vals IS NULL THEN RETURN NULL; END IF;
  n := coalesce(array_length(ts, 1), 0);
  m := coalesce(array_length(vals, 1), 0);
  IF n <> m THEN RAISE EXCEPTION 'yunbao: counter_from_arrays array length mismatch (% vs %)', n, m; END IF;
  pol := yunbao_portable.yb_parse_policy(policy);
  FOR i IN 1..n LOOP
    IF ts[i] IS NOT NULL AND vals[i] IS NOT NULL THEN
      IF vals[i] < 0 THEN RAISE EXCEPTION 'yunbao: integer counter value (%) must be >= 0', vals[i]; END IF;
      pts := array_append(pts, ROW(yunbao_portable.yb_ts_us(ts[i]), vals[i]::bigint, NULL::bigint)::yunbao_portable.yb_ipt);
    END IF;
  END LOOP;
  RETURN yunbao_portable.yb_icounter_summarize(pts, pol, NULL, NULL, NULL, NULL, NULL, NULL);
END $f$;

-- ============================================================================
-- Part 4: counter_series_agg, snap_outliers, bucket_usage, bucket_usage_ranges, bucket_demand
-- ============================================================================

CREATE FUNCTION yunbao_portable.yb_counter_series_trans_snap(
  st yunbao_portable.yb_points_acc, ts timestamptz, val double precision, policy text, epoch bigint,
  snap interval, snap_tolerance interval
) RETURNS yunbao_portable.yb_points_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  pol text := yunbao_portable.yb_parse_policy(policy);
  g bigint := NULL;
  tol bigint := NULL;
BEGIN
  IF (snap IS NULL) <> (snap_tolerance IS NULL) THEN
    RAISE EXCEPTION 'yunbao: snap and snap_tolerance must be given together (both NULL = no snapping)';
  END IF;
  IF snap IS NOT NULL THEN
    g := yunbao_portable.yb_interval_us(snap, 'snap');
    IF g <= 0 THEN RAISE EXCEPTION 'yunbao: snap must be > 0'; END IF;
    tol := yunbao_portable.yb_interval_us(snap_tolerance, 'snap_tolerance');
    IF tol < 0 THEN RAISE EXCEPTION 'yunbao: snap_tolerance must be >= 0'; END IF;
  END IF;
  RETURN yunbao_portable.yb_points_push(st, ts, val, epoch, pol, NULL, NULL, NULL, g, tol, NULL, NULL, NULL, NULL, NULL, NULL);
END $f$;

CREATE FUNCTION yunbao_portable.yb_counter_series_trans_roll(
  st yunbao_portable.yb_points_acc, ts timestamptz, val double precision, policy text, epoch bigint,
  snap interval, snap_tolerance interval,
  rollover_max double precision, rollover_step double precision, rollover_near_max double precision, rollover_near_zero double precision
) RETURNS yunbao_portable.yb_points_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  pol text := yunbao_portable.yb_parse_policy(policy);
  g bigint := NULL;
  tol bigint := NULL;
  r double precision[];
BEGIN
  IF (snap IS NULL) <> (snap_tolerance IS NULL) THEN
    RAISE EXCEPTION 'yunbao: snap and snap_tolerance must be given together (both NULL = no snapping)';
  END IF;
  IF snap IS NOT NULL THEN
    g := yunbao_portable.yb_interval_us(snap, 'snap');
    IF g <= 0 THEN RAISE EXCEPTION 'yunbao: snap must be > 0'; END IF;
    tol := yunbao_portable.yb_interval_us(snap_tolerance, 'snap_tolerance');
    IF tol < 0 THEN RAISE EXCEPTION 'yunbao: snap_tolerance must be >= 0'; END IF;
  END IF;
  r := yunbao_portable.yb_parse_rollover(rollover_max, rollover_step, rollover_near_max, rollover_near_zero);
  RETURN yunbao_portable.yb_points_push(st, ts, val, epoch, pol, NULL, NULL, NULL, g, tol, NULL, NULL, r[1], r[2], r[3], r[4]);
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_counter_series_final(st yunbao_portable.yb_points_acc)
RETURNS yunbao_portable.yb_cseries_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  pol text;
  work_pts yunbao_portable.yb_pt[];
  v_snapped bigint := 0;
  v_outliers bigint := 0;
  v_merged bigint := 0;
  rec record;
  g bigint;
  tol bigint;
  rem bigint;
  grid_ts bigint;
  dist bigint;
  snapped_ts bigint[];
  orig_ts bigint[];
  snapped_v double precision[];
  snapped_ep bigint[];
  has_last boolean := false;
  last_ts bigint;
  last_orig bigint;
  last_v double precision;
  last_ep bigint;
  sd record;
  n int;
  i int;
  out_ts bigint[] := ARRAY[]::bigint[];
  out_v double precision[] := ARRAY[]::double precision[];
  out_ep bigint[] := ARRAY[]::bigint[];
BEGIN
  IF st IS NULL OR st.pts IS NULL OR array_length(st.pts, 1) IS NULL THEN RETURN NULL; END IF;
  pol := coalesce(st.policy, 'reset');

  IF st.snap_us IS NOT NULL THEN
    g := st.snap_us;
    tol := st.snap_tol_us;
    snapped_ts := ARRAY[]::bigint[];
    orig_ts := ARRAY[]::bigint[];
    snapped_v := ARRAY[]::double precision[];
    snapped_ep := ARRAY[]::bigint[];
    FOR i IN 1..array_length(st.pts, 1) LOOP
      rem := ((st.pts[i].ts % g) + g) % g;
      IF rem * 2 <= g THEN
        grid_ts := st.pts[i].ts - rem;
        dist := rem;
      ELSE
        grid_ts := st.pts[i].ts - rem + g;
        dist := g - rem;
      END IF;
      IF dist <= tol THEN
        IF dist <> 0 THEN v_snapped := v_snapped + 1; END IF;
        snapped_ts := array_append(snapped_ts, grid_ts);
      ELSE
        v_outliers := v_outliers + 1;
        snapped_ts := array_append(snapped_ts, st.pts[i].ts);
      END IF;
      orig_ts := array_append(orig_ts, st.pts[i].ts);
      snapped_v := array_append(snapped_v, st.pts[i].v);
      snapped_ep := array_append(snapped_ep, st.pts[i].epoch);
    END LOOP;

    work_pts := ARRAY[]::yunbao_portable.yb_pt[];
    FOR rec IN
      SELECT s_ts, o_ts, sv, sep
      FROM unnest(snapped_ts, orig_ts, snapped_v, snapped_ep) AS u(s_ts, o_ts, sv, sep)
      ORDER BY s_ts ASC, o_ts ASC
    LOOP
      IF has_last AND rec.s_ts = last_ts AND rec.o_ts <> last_orig THEN
        IF rec.sv = last_v AND rec.sep IS NOT DISTINCT FROM last_ep THEN
          v_merged := v_merged + 1;
          CONTINUE;
        ELSIF rec.sv = last_v THEN
          RAISE EXCEPTION 'yunbao: readings at % and % both snap to % with the same value % but different epochs',
            yunbao_portable.yb_ts_utc(last_orig), yunbao_portable.yb_ts_utc(rec.o_ts), yunbao_portable.yb_ts_utc(rec.s_ts), rec.sv;
        ELSE
          RAISE EXCEPTION 'yunbao: readings at % and % both snap to % with different values (% vs %)',
            yunbao_portable.yb_ts_utc(last_orig), yunbao_portable.yb_ts_utc(rec.o_ts), yunbao_portable.yb_ts_utc(rec.s_ts), last_v, rec.sv;
        END IF;
      END IF;
      work_pts := array_append(work_pts, ROW(rec.s_ts, rec.sv, rec.sep)::yunbao_portable.yb_pt);
      has_last := true; last_ts := rec.s_ts; last_orig := rec.o_ts; last_v := rec.sv; last_ep := rec.sep;
    END LOOP;
  ELSE
    work_pts := st.pts;
  END IF;

  sd := yunbao_portable.yb_sort_dedup_pts(work_pts, true);
  n := coalesce(array_length(sd.pts, 1), 0);
  IF n = 0 THEN RETURN NULL; END IF;

  IF pol = 'reset' THEN
    FOR i IN 1..n LOOP
      IF sd.pts[i].v < 0.0 THEN
        RAISE EXCEPTION 'yunbao: counter value % at % is negative; policy ''reset'' requires values >= 0',
          sd.pts[i].v, yunbao_portable.yb_ts_utc(sd.pts[i].ts);
      END IF;
    END LOOP;
  END IF;

  FOR i IN 1..n LOOP
    out_ts := array_append(out_ts, sd.pts[i].ts);
    out_v := array_append(out_v, sd.pts[i].v);
    out_ep := array_append(out_ep, sd.pts[i].epoch);
  END LOOP;

  RETURN ROW(
    1, pol, out_ts, out_v, out_ep,
    st.snap_us, st.snap_tol_us, v_snapped, v_outliers, v_merged,
    st.rollover_max, st.rollover_step, st.rollover_near_max, st.rollover_near_zero
  )::yunbao_portable.yb_cseries_rec;
END $f$;

CREATE FUNCTION yunbao_portable.yb_validate_cseries(s yunbao_portable.yb_cseries_rec)
RETURNS text LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int;
  i int;
BEGIN
  IF s.v <> 1 THEN
    RAISE EXCEPTION 'yunbao: unsupported counter_series_state version %', s.v;
  END IF;
  n := coalesce(array_length(s.ts, 1), 0);
  IF n = 0 OR coalesce(array_length(s.vals, 1), 0) <> n OR coalesce(array_length(s.epochs, 1), 0) <> n THEN
    RAISE EXCEPTION 'yunbao: invalid counter_series_state (ts must be strictly increasing; arrays of equal non-zero length)';
  END IF;
  FOR i IN 2..n LOOP
    IF s.ts[i-1] >= s.ts[i] THEN
      RAISE EXCEPTION 'yunbao: invalid counter_series_state (ts must be strictly increasing; arrays of equal non-zero length)';
    END IF;
  END LOOP;
  RETURN yunbao_portable.yb_parse_policy(s.policy);
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_snap_outliers(s yunbao_portable.yb_cseries_rec)
RETURNS bigint LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $f$
BEGIN
  PERFORM yunbao_portable.yb_validate_cseries(s);
  RETURN s.snap_outliers;
END $f$;

CREATE FUNCTION yunbao_portable.yb_parse_on_gap(on_gap text, max_gap_us bigint)
RETURNS text LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE m text;
BEGIN
  IF on_gap IS NULL THEN m := 'interpolate';
  ELSE m := lower(btrim(on_gap));
  END IF;
  IF m NOT IN ('interpolate', 'null') THEN
    RAISE EXCEPTION 'yunbao: unknown on_gap "%" (expected ''interpolate'' or ''null'')', m;
  END IF;
  IF m = 'null' AND max_gap_us IS NULL THEN
    RAISE EXCEPTION 'yunbao: on_gap => ''null'' requires max_gap (without a threshold there is no gap)';
  END IF;
  RETURN m;
END $f$;

-- Binary search helper: first index in 1..n with arr[idx] > target (returns n+1 if all <= target)
CREATE FUNCTION yunbao_portable.yb_upper_bound(arr bigint[], target bigint)
RETURNS int LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  lo int := 1;
  hi int := coalesce(array_length(arr, 1), 0) + 1;
  mid int;
BEGIN
  WHILE lo < hi LOOP
    mid := (lo + hi) / 2;
    IF arr[mid] <= target THEN lo := mid + 1;
    ELSE hi := mid;
    END IF;
  END LOOP;
  RETURN lo;
END $f$;

-- Binary search helper: first index in 1..n with arr[idx] >= target (returns n+1 if all < target)
CREATE FUNCTION yunbao_portable.yb_lower_bound(arr bigint[], target bigint)
RETURNS int LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  lo int := 1;
  hi int := coalesce(array_length(arr, 1), 0) + 1;
  mid int;
BEGIN
  WHILE lo < hi LOOP
    mid := (lo + hi) / 2;
    IF arr[mid] < target THEN lo := mid + 1;
    ELSE hi := mid;
    END IF;
  END LOOP;
  RETURN lo;
END $f$;

CREATE FUNCTION yunbao_portable.yb_u_at(ts bigint[], a double precision[], t bigint)
RETURNS double precision LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int := array_length(ts, 1);
  i int;
  t0 bigint;
  t1 bigint;
BEGIN
  IF t <= ts[1] THEN RETURN a[1]; END IF;
  IF t >= ts[n] THEN RETURN a[n]; END IF;
  i := yunbao_portable.yb_upper_bound(ts, t); -- ts[i-1] <= t < ts[i]
  t0 := ts[i-1]; t1 := ts[i];
  IF t = t0 THEN RETURN a[i-1]; END IF;
  RETURN a[i-1] + (a[i] - a[i-1]) * ((t - t0)::double precision / (t1 - t0)::double precision);
END $f$;

CREATE FUNCTION yunbao_portable.yb_eval_counter_bucket(
  ts bigint[], a double precision[], epochs bigint[], rolled boolean[],
  b_start bigint, b_end bigint, max_gap_us bigint, on_gap text,
  OUT usage double precision,
  OUT readings bigint,
  OUT max_span_seconds double precision,
  OUT unknown_seconds double precision,
  OUT rollover_count bigint,
  OUT status text
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int := array_length(ts, 1);
  lo int; hi int;
  i_lo int; i_hi int;
  i int;
  span bigint := 0;
  unk bigint := 0;
  ov bigint;
  crosses_gap boolean;
  partial boolean;
  has_epoch_step boolean := false;
BEGIN
  IF b_end <= b_start THEN
    RAISE EXCEPTION 'yunbao: bucket end must be after bucket start';
  END IF;
  lo := yunbao_portable.yb_lower_bound(ts, b_start);
  hi := yunbao_portable.yb_lower_bound(ts, b_end);
  readings := (hi - lo)::bigint;
  IF b_end <= ts[1] OR b_start >= ts[n] THEN
    usage := NULL; max_span_seconds := NULL; unknown_seconds := NULL;
    rollover_count := 0; status := 'no_data';
    RETURN;
  END IF;

  usage := yunbao_portable.yb_u_at(ts, a, b_end) - yunbao_portable.yb_u_at(ts, a, b_start);
  i_lo := greatest(yunbao_portable.yb_upper_bound(ts, b_start), 2);
  i_hi := least(yunbao_portable.yb_lower_bound(ts, b_end), n);

  FOR i IN i_lo..i_hi LOOP
    IF ts[i] - ts[i-1] > span THEN span := ts[i] - ts[i-1]; END IF;
    IF epochs[i] IS DISTINCT FROM epochs[i-1] THEN
      has_epoch_step := true;
      ov := least(ts[i], b_end) - greatest(ts[i-1], b_start);
      IF ov > 0 THEN unk := unk + ov; END IF;
    END IF;
  END LOOP;

  crosses_gap := (max_gap_us IS NOT NULL AND span > max_gap_us);
  partial := (b_start < ts[1] OR b_end > ts[n]);
  IF has_epoch_step THEN status := 'epoch_change';
  ELSIF crosses_gap THEN status := 'gap';
  ELSIF partial THEN status := 'partial';
  ELSE status := 'ok';
  END IF;
  IF crosses_gap AND on_gap = 'null' THEN usage := NULL; END IF;

  rollover_count := 0;
  FOR i IN 1..n LOOP
    IF rolled[i] AND b_start < ts[i] AND ts[i] <= b_end THEN
      rollover_count := rollover_count + 1;
    END IF;
  END LOOP;
  max_span_seconds := span::double precision / 1000000.0;
  unknown_seconds := unk::double precision / 1000000.0;
END $f$;

CREATE FUNCTION yunbao_portable.yb_build_cumulative(
  s yunbao_portable.yb_cseries_rec,
  OUT a double precision[],
  OUT rolled boolean[]
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  pol text;
  n int;
  i int;
  acc double precision := 0.0;
  d double precision;
  rstep double precision;
  rnm double precision;
  rnz double precision;
BEGIN
  pol := yunbao_portable.yb_validate_cseries(s);
  n := array_length(s.vals, 1);
  a := ARRAY[0.0::double precision];
  rolled := ARRAY[false];
  rstep := coalesce(s.rollover_step, 1.0);
  rnm := coalesce(s.rollover_near_max, 0.0);
  rnz := coalesce(s.rollover_near_zero, 0.0);

  FOR i IN 2..n LOOP
    IF s.epochs[i] IS NOT DISTINCT FROM s.epochs[i-1] THEN
      d := s.vals[i] - s.vals[i-1];
      IF d >= 0.0 THEN
        acc := acc + d;
        rolled := array_append(rolled, false);
      ELSIF s.rollover_max IS NOT NULL AND s.vals[i] < s.vals[i-1]
            AND s.vals[i-1] >= s.rollover_max - rnm AND s.vals[i] <= rnz THEN
        acc := acc + (s.rollover_max - s.vals[i-1]) + rstep + s.vals[i];
        rolled := array_append(rolled, true);
      ELSE
        IF pol = 'reset' THEN acc := acc + s.vals[i]; END IF;
        rolled := array_append(rolled, false);
      END IF;
    ELSE
      rolled := array_append(rolled, false);
    END IF;
    a := array_append(a, acc);
  END LOOP;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_bucket_usage(
  s yunbao_portable.yb_cseries_rec,
  start timestamptz,
  stop timestamptz,
  width interval,
  max_gap interval DEFAULT NULL,
  on_gap text DEFAULT 'interpolate'
) RETURNS TABLE (
  bucket_start timestamptz,
  bucket_end timestamptz,
  usage double precision,
  readings bigint,
  max_span_seconds double precision,
  unknown_seconds double precision,
  rollover_count bigint,
  status text
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  w bigint;
  a0 bigint; b0 bigint;
  g bigint := NULL;
  og text;
  cum record;
  t bigint; e bigint;
  ev record;
BEGIN
  IF s IS NULL OR start IS NULL OR stop IS NULL OR width IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_cseries(s);
  w := yunbao_portable.yb_interval_us(width, 'width');
  IF w <= 0 THEN RAISE EXCEPTION 'yunbao: width must be > 0'; END IF;
  a0 := yunbao_portable.yb_ts_us(start);
  b0 := yunbao_portable.yb_ts_us(stop);
  IF b0 > a0 AND (b0 - a0) / w > 10000000 THEN
    RAISE EXCEPTION 'yunbao: bucket grid would exceed 10,000,000 buckets';
  END IF;
  IF max_gap IS NOT NULL THEN
    g := yunbao_portable.yb_interval_us(max_gap, 'max_gap');
    IF g <= 0 THEN RAISE EXCEPTION 'yunbao: max_gap must be > 0'; END IF;
  END IF;
  og := yunbao_portable.yb_parse_on_gap(on_gap, g);
  cum := yunbao_portable.yb_build_cumulative(s);
  t := a0;
  WHILE t < b0 LOOP
    e := t + w;
    ev := yunbao_portable.yb_eval_counter_bucket(s.ts, cum.a, s.epochs, cum.rolled, t, e, g, og);
    bucket_start := yunbao_portable.yb_us_ts(t);
    bucket_end := yunbao_portable.yb_us_ts(e);
    usage := ev.usage;
    readings := ev.readings;
    max_span_seconds := ev.max_span_seconds;
    unknown_seconds := ev.unknown_seconds;
    rollover_count := ev.rollover_count;
    status := ev.status;
    RETURN NEXT;
    t := e;
  END LOOP;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_bucket_demand(
  s yunbao_portable.yb_cseries_rec,
  start timestamptz,
  stop timestamptz,
  width interval DEFAULT '15 minutes',
  max_gap interval DEFAULT NULL,
  on_gap text DEFAULT 'interpolate'
) RETURNS TABLE (
  bucket_start timestamptz,
  bucket_end timestamptz,
  demand double precision,
  status text
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  hours double precision;
  rec record;
BEGIN
  IF s IS NULL OR start IS NULL OR stop IS NULL OR width IS NULL THEN RETURN; END IF;
  hours := yunbao_portable.yb_interval_us(width, 'width')::double precision / 3600000000.0;
  FOR rec IN SELECT * FROM yunbao_portable.yb_r_bucket_usage(s, start, stop, width, max_gap, on_gap) LOOP
    bucket_start := rec.bucket_start;
    bucket_end := rec.bucket_end;
    demand := CASE WHEN rec.usage IS NULL THEN NULL ELSE rec.usage / hours END;
    status := rec.status;
    RETURN NEXT;
  END LOOP;
END $f$;

CREATE FUNCTION yunbao_portable.yb_bucket_usage_arrays(
  s yunbao_portable.yb_cseries_rec,
  starts timestamptz[],
  ends timestamptz[],
  max_gap interval,
  on_gap text
) RETURNS TABLE (
  idx integer,
  bucket_start timestamptz,
  bucket_end timestamptz,
  usage double precision,
  readings bigint,
  max_span_seconds double precision,
  unknown_seconds double precision,
  rollover_count bigint,
  status text
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  ns int; ne int;
  g bigint := NULL;
  og text;
  cum record;
  k int;
  ev record;
BEGIN
  IF s IS NULL OR starts IS NULL OR ends IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_cseries(s);
  ns := coalesce(array_length(starts, 1), 0);
  ne := coalesce(array_length(ends, 1), 0);
  IF ns <> ne THEN RAISE EXCEPTION 'yunbao: starts and ends must have the same length'; END IF;
  IF max_gap IS NOT NULL THEN
    g := yunbao_portable.yb_interval_us(max_gap, 'max_gap');
    IF g <= 0 THEN RAISE EXCEPTION 'yunbao: max_gap must be > 0'; END IF;
  END IF;
  og := yunbao_portable.yb_parse_on_gap(on_gap, g);
  cum := yunbao_portable.yb_build_cumulative(s);
  FOR k IN 1..ns LOOP
    IF starts[k] IS NULL OR ends[k] IS NULL THEN
      RAISE EXCEPTION 'yunbao: bucket % has a NULL or infinite bound (ranges must be finite and non-empty)', k;
    END IF;
    ev := yunbao_portable.yb_eval_counter_bucket(s.ts, cum.a, s.epochs, cum.rolled, yunbao_portable.yb_ts_us(starts[k]), yunbao_portable.yb_ts_us(ends[k]), g, og);
    idx := k;
    bucket_start := starts[k];
    bucket_end := ends[k];
    usage := ev.usage;
    readings := ev.readings;
    max_span_seconds := ev.max_span_seconds;
    unknown_seconds := ev.unknown_seconds;
    rollover_count := ev.rollover_count;
    status := ev.status;
    RETURN NEXT;
  END LOOP;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_bucket_usage_ranges(
  s yunbao_portable.yb_cseries_rec,
  buckets tstzrange[],
  max_gap interval DEFAULT NULL,
  on_gap text DEFAULT 'interpolate'
) RETURNS TABLE (
  idx int,
  bucket_start timestamptz,
  bucket_end timestamptz,
  usage double precision,
  readings bigint,
  max_span_seconds double precision,
  unknown_seconds double precision,
  rollover_count bigint,
  status text
) LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_bucket_usage_arrays(s,
    ARRAY(SELECT CASE WHEN isempty(b) OR lower_inf(b) THEN NULL ELSE lower(b) END FROM unnest(buckets) WITH ORDINALITY u(b, o) ORDER BY o),
    ARRAY(SELECT CASE WHEN isempty(b) OR upper_inf(b) THEN NULL ELSE upper(b) END FROM unnest(buckets) WITH ORDINALITY u(b, o) ORDER BY o),
    max_gap, on_gap)
$f$;

CREATE FUNCTION yunbao_portable.yb_r_bucket_usage(
  s yunbao_portable.yb_cseries_rec,
  buckets tstzrange[],
  max_gap interval DEFAULT NULL
) RETURNS TABLE (
  idx int,
  bucket_start timestamptz,
  bucket_end timestamptz,
  usage double precision,
  readings bigint,
  max_span_seconds double precision,
  unknown_seconds double precision,
  rollover_count bigint,
  status text
) LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_bucket_usage_ranges(s, buckets, max_gap, 'interpolate')
$f$;

-- ============================================================================
-- Part 5: series_agg & series_state analytics (14 functions)
-- ============================================================================

CREATE FUNCTION yunbao_portable.yb_r_series_final(st yunbao_portable.yb_points_acc)
RETURNS yunbao_portable.yb_series_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  sd record;
  n int; i int;
  out_ts bigint[] := ARRAY[]::bigint[];
  out_v double precision[] := ARRAY[]::double precision[];
BEGIN
  IF st IS NULL OR st.pts IS NULL THEN RETURN NULL; END IF;
  sd := yunbao_portable.yb_sort_dedup_pts(st.pts, true);
  n := coalesce(array_length(sd.pts, 1), 0);
  IF n = 0 THEN RETURN NULL; END IF;
  FOR i IN 1..n LOOP
    out_ts := array_append(out_ts, sd.pts[i].ts);
    out_v := array_append(out_v, sd.pts[i].v);
  END LOOP;
  RETURN ROW(1, out_ts, out_v)::yunbao_portable.yb_series_rec;
END $f$;

CREATE FUNCTION yunbao_portable.yb_validate_series(s yunbao_portable.yb_series_rec)
RETURNS void LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE n int; i int;
BEGIN
  IF s.v <> 1 THEN
    RAISE EXCEPTION 'yunbao: unsupported series_state version %', s.v;
  END IF;
  n := coalesce(array_length(s.ts, 1), 0);
  IF coalesce(array_length(s.vals, 1), 0) <> n THEN
    RAISE EXCEPTION 'yunbao: invalid series_state (ts must be strictly increasing and match vals)';
  END IF;
  FOR i IN 2..n LOOP
    IF s.ts[i-1] >= s.ts[i] THEN
      RAISE EXCEPTION 'yunbao: invalid series_state (ts must be strictly increasing and match vals)';
    END IF;
  END LOOP;
END $f$;

CREATE FUNCTION yunbao_portable.yb_parse_series_method(method text, what text)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE m text := lower(btrim(coalesce(method, 'linear')));
BEGIN
  IF m = 'linear' THEN RETURN true;
  ELSIF m = 'locf' THEN RETURN false;
  ELSE RAISE EXCEPTION 'yunbao: unknown % method "%" (expected ''linear'' or ''locf'')', what, m;
  END IF;
END $f$;

CREATE FUNCTION yunbao_portable.yb_parse_max_gap_ge0(max_gap interval)
RETURNS bigint LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE g bigint;
BEGIN
  IF max_gap IS NULL THEN RETURN NULL; END IF;
  g := yunbao_portable.yb_interval_us(max_gap, 'max_gap');
  IF g < 0 THEN RAISE EXCEPTION 'yunbao: max_gap must be >= 0'; END IF;
  RETURN g;
END $f$;

CREATE FUNCTION yunbao_portable.yb_parse_unit_pos(unit interval)
RETURNS bigint LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE u bigint;
BEGIN
  u := yunbao_portable.yb_interval_us(coalesce(unit, interval '1 second'), 'unit');
  IF u <= 0 THEN RAISE EXCEPTION 'yunbao: unit must be > 0'; END IF;
  RETURN u;
END $f$;

-- 1. resample
CREATE FUNCTION yunbao_portable.yb_r_resample(
  s yunbao_portable.yb_series_rec,
  start timestamptz,
  stop timestamptz,
  step interval,
  method text,
  max_stale interval
) RETURNS TABLE (ts timestamptz, value double precision)
LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  linear boolean;
  step_us bigint;
  stale bigint := NULL;
  a bigint; b bigint;
  n int;
  j int := 0;
  t bigint;
  p int;
  span bigint;
BEGIN
  IF s IS NULL OR start IS NULL OR stop IS NULL OR step IS NULL OR method IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  linear := yunbao_portable.yb_parse_series_method(method, 'resample');
  step_us := yunbao_portable.yb_interval_us(step, 'step');
  IF step_us <= 0 THEN RAISE EXCEPTION 'yunbao: step must be > 0'; END IF;
  IF max_stale IS NOT NULL THEN
    stale := yunbao_portable.yb_interval_us(max_stale, 'max_stale');
    IF stale < 0 THEN RAISE EXCEPTION 'yunbao: max_stale must be >= 0'; END IF;
  END IF;
  a := yunbao_portable.yb_ts_us(start);
  b := yunbao_portable.yb_ts_us(stop);
  IF b > a AND (b - a) / step_us > 10000000 THEN
    RAISE EXCEPTION 'yunbao: resample grid would exceed 10,000,000 points';
  END IF;
  n := coalesce(array_length(s.ts, 1), 0);
  t := a;
  WHILE t < b LOOP
    WHILE j < n AND s.ts[j + 1] <= t LOOP
      j := j + 1;
    END LOOP;
    IF j = 0 THEN
      value := NULL;
    ELSE
      p := j; -- 1-based index of last point <= t
      IF s.ts[p] = t THEN
        value := s.vals[p];
      ELSIF NOT linear THEN
        IF stale IS NULL OR (t - s.ts[p]) <= stale THEN value := s.vals[p];
        ELSE value := NULL;
        END IF;
      ELSIF j < n THEN
        span := s.ts[j + 1] - s.ts[p];
        IF stale IS NULL OR span <= stale THEN
          value := s.vals[p] + (s.vals[j + 1] - s.vals[p]) * ((t - s.ts[p])::double precision / span::double precision);
        ELSE
          value := NULL;
        END IF;
      ELSE
        value := NULL;
      END IF;
    END IF;
    ts := yunbao_portable.yb_us_ts(t);
    RETURN NEXT;
    t := t + step_us;
  END LOOP;
END $f$;

-- 2. integral
CREATE FUNCTION yunbao_portable.yb_r_integral(
  s yunbao_portable.yb_series_rec,
  method text DEFAULT 'linear',
  max_gap interval DEFAULT NULL,
  unit interval DEFAULT '1 second'
) RETURNS double precision LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  linear boolean;
  gap_us bigint;
  unit_us bigint;
  n int; i int;
  dt bigint;
  area_us double precision := 0.0;
  cov_us bigint := 0;
BEGIN
  IF s IS NULL THEN RETURN NULL; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  linear := yunbao_portable.yb_parse_series_method(method, 'integral');
  gap_us := yunbao_portable.yb_parse_max_gap_ge0(max_gap);
  unit_us := yunbao_portable.yb_parse_unit_pos(unit);
  n := coalesce(array_length(s.ts, 1), 0);
  IF n < 2 THEN RETURN NULL; END IF;
  FOR i IN 1..(n - 1) LOOP
    dt := s.ts[i+1] - s.ts[i];
    IF gap_us IS NOT NULL AND dt > gap_us THEN CONTINUE; END IF;
    IF linear THEN
      area_us := area_us + 0.5 * (s.vals[i] + s.vals[i+1]) * dt::double precision;
    ELSE
      area_us := area_us + s.vals[i] * dt::double precision;
    END IF;
    cov_us := cov_us + dt;
  END LOOP;
  IF cov_us = 0 THEN RETURN NULL; END IF;
  RETURN area_us / unit_us::double precision;
END $f$;

-- 3. time_weighted_avg
CREATE FUNCTION yunbao_portable.yb_r_time_weighted_avg(
  s yunbao_portable.yb_series_rec,
  method text DEFAULT 'linear',
  max_gap interval DEFAULT NULL
) RETURNS double precision LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  linear boolean;
  gap_us bigint;
  n int; i int;
  dt bigint;
  area_us double precision := 0.0;
  cov_us bigint := 0;
BEGIN
  IF s IS NULL THEN RETURN NULL; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  linear := yunbao_portable.yb_parse_series_method(method, 'integral');
  gap_us := yunbao_portable.yb_parse_max_gap_ge0(max_gap);
  n := coalesce(array_length(s.ts, 1), 0);
  IF n < 2 THEN RETURN NULL; END IF;
  FOR i IN 1..(n - 1) LOOP
    dt := s.ts[i+1] - s.ts[i];
    IF gap_us IS NOT NULL AND dt > gap_us THEN CONTINUE; END IF;
    IF linear THEN
      area_us := area_us + 0.5 * (s.vals[i] + s.vals[i+1]) * dt::double precision;
    ELSE
      area_us := area_us + s.vals[i] * dt::double precision;
    END IF;
    cov_us := cov_us + dt;
  END LOOP;
  IF cov_us = 0 THEN RETURN NULL; END IF;
  RETURN area_us / cov_us::double precision;
END $f$;

-- 4. bucket_integral
CREATE FUNCTION yunbao_portable.yb_r_bucket_integral(
  s yunbao_portable.yb_series_rec,
  start timestamptz,
  stop timestamptz,
  width interval,
  method text DEFAULT 'linear',
  max_gap interval DEFAULT NULL,
  unit interval DEFAULT '1 second'
) RETURNS TABLE (
  bucket_start timestamptz,
  bucket_end timestamptz,
  integral double precision,
  covered_seconds double precision,
  gap_seconds double precision,
  readings bigint,
  status text
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  linear boolean;
  gap_us bigint;
  unit_us bigint;
  w bigint;
  a0 bigint; b0 bigint;
  n int;
  t bigint; e bigint;
  lo_idx int; hi_idx int; first_seg int; i int;
  t0 bigint; t1 bigint; ov0 bigint; ov1 bigint; ov bigint; dt bigint;
  dv double precision; v0 double precision; v1 double precision;
  area_us double precision; cov_us bigint; g_us bigint;
BEGIN
  IF s IS NULL OR start IS NULL OR stop IS NULL OR width IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  linear := yunbao_portable.yb_parse_series_method(method, 'integral');
  gap_us := yunbao_portable.yb_parse_max_gap_ge0(max_gap);
  unit_us := yunbao_portable.yb_parse_unit_pos(unit);
  w := yunbao_portable.yb_interval_us(width, 'width');
  IF w <= 0 THEN RAISE EXCEPTION 'yunbao: width must be > 0'; END IF;
  a0 := yunbao_portable.yb_ts_us(start);
  b0 := yunbao_portable.yb_ts_us(stop);
  IF b0 > a0 AND (b0 - a0) / w > 10000000 THEN
    RAISE EXCEPTION 'yunbao: bucket_integral grid would exceed 10,000,000 buckets';
  END IF;
  n := coalesce(array_length(s.ts, 1), 0);
  t := a0;
  WHILE t < b0 LOOP
    e := t + w;
    lo_idx := yunbao_portable.yb_lower_bound(s.ts, t);
    hi_idx := yunbao_portable.yb_lower_bound(s.ts, e);
    readings := (hi_idx - lo_idx)::bigint;
    area_us := 0.0; cov_us := 0; g_us := 0;
    IF n >= 2 THEN
      first_seg := greatest(yunbao_portable.yb_upper_bound(s.ts, t) - 1, 1);
      FOR i IN first_seg..(n - 1) LOOP
        t0 := s.ts[i]; t1 := s.ts[i+1];
        IF t0 >= e THEN EXIT; END IF;
        IF t1 <= t THEN CONTINUE; END IF;
        ov0 := greatest(t0, t); ov1 := least(t1, e);
        ov := ov1 - ov0;
        IF ov <= 0 THEN CONTINUE; END IF;
        dt := t1 - t0;
        IF gap_us IS NOT NULL AND dt > gap_us THEN
          g_us := g_us + ov;
          CONTINUE;
        END IF;
        cov_us := cov_us + ov;
        IF linear THEN
          dv := s.vals[i+1] - s.vals[i];
          v0 := s.vals[i] + dv * ((ov0 - t0)::double precision / dt::double precision);
          v1 := s.vals[i] + dv * ((ov1 - t0)::double precision / dt::double precision);
          area_us := area_us + 0.5 * (v0 + v1) * ov::double precision;
        ELSE
          area_us := area_us + s.vals[i] * ov::double precision;
        END IF;
      END LOOP;
    END IF;
    bucket_start := yunbao_portable.yb_us_ts(t);
    bucket_end := yunbao_portable.yb_us_ts(e);
    integral := CASE WHEN cov_us = 0 THEN NULL ELSE area_us / unit_us::double precision END;
    covered_seconds := cov_us::double precision / 1000000.0;
    gap_seconds := g_us::double precision / 1000000.0;
    status := CASE
      WHEN cov_us = 0 THEN 'no_data'
      WHEN g_us > 0 THEN 'gap'
      WHEN cov_us < (e - t) THEN 'partial'
      ELSE 'ok'
    END;
    RETURN NEXT;
    t := e;
  END LOOP;
END $f$;

-- Range helpers for time_in_range / bucket_time_in_range
CREATE FUNCTION yunbao_portable.yb_validate_range_bounds(lower_v double precision, upper_v double precision)
RETURNS void LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
BEGIN
  IF lower_v IS NULL AND upper_v IS NULL THEN
    RAISE EXCEPTION 'yunbao: time_in_range requires at least one of lower or upper';
  END IF;
  IF lower_v IS NOT NULL THEN PERFORM yunbao_portable.yb_check_val(lower_v); END IF;
  IF upper_v IS NOT NULL THEN PERFORM yunbao_portable.yb_check_val(upper_v); END IF;
  IF lower_v IS NOT NULL AND upper_v IS NOT NULL AND lower_v > upper_v THEN
    RAISE EXCEPTION 'yunbao: lower (%) must be <= upper (%)', lower_v, upper_v;
  END IF;
END $f$;

CREATE FUNCTION yunbao_portable.yb_seg_in_range_frac(
  v0 double precision, v1 double precision, lower_v double precision, upper_v double precision, linear boolean
) RETURNS double precision LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  lo_v double precision; hi_v double precision; dv double precision;
  u_a double precision; u_b double precision;
BEGIN
  IF NOT linear OR abs(v1 - v0) = 0.0 THEN
    IF (lower_v IS NULL OR v0 >= lower_v) AND (upper_v IS NULL OR v0 <= upper_v) THEN
      RETURN 1.0;
    ELSE
      RETURN 0.0;
    END IF;
  END IF;
  IF v0 < v1 THEN lo_v := v0; hi_v := v1; ELSE lo_v := v1; hi_v := v0; END IF;
  dv := hi_v - lo_v;
  u_a := CASE WHEN lower_v IS NULL THEN 0.0 ELSE greatest((lower_v - lo_v) / dv, 0.0) END;
  u_b := CASE WHEN upper_v IS NULL THEN 1.0 ELSE least((upper_v - lo_v) / dv, 1.0) END;
  RETURN greatest(u_b - u_a, 0.0);
END $f$;

-- 5. time_in_range
CREATE FUNCTION yunbao_portable.yb_r_time_in_range(
  s yunbao_portable.yb_series_rec,
  lower double precision DEFAULT NULL,
  upper double precision DEFAULT NULL,
  method text DEFAULT 'linear',
  max_gap interval DEFAULT NULL,
  unit interval DEFAULT '1 second'
) RETURNS double precision LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  linear boolean;
  gap_us bigint;
  unit_us bigint;
  n int; i int;
  dt bigint;
  in_us double precision := 0.0;
  cov_us bigint := 0;
BEGIN
  PERFORM yunbao_portable.yb_validate_range_bounds(lower, upper);
  IF s IS NULL THEN RETURN NULL; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  linear := yunbao_portable.yb_parse_series_method(method, 'integral');
  gap_us := yunbao_portable.yb_parse_max_gap_ge0(max_gap);
  unit_us := yunbao_portable.yb_parse_unit_pos(unit);
  n := coalesce(array_length(s.ts, 1), 0);
  IF n < 2 THEN RETURN NULL; END IF;
  FOR i IN 1..(n - 1) LOOP
    dt := s.ts[i+1] - s.ts[i];
    IF dt <= 0 THEN CONTINUE; END IF;
    IF gap_us IS NOT NULL AND dt > gap_us THEN CONTINUE; END IF;
    cov_us := cov_us + dt;
    in_us := in_us + yunbao_portable.yb_seg_in_range_frac(s.vals[i], s.vals[i+1], lower, upper, linear) * dt::double precision;
  END LOOP;
  IF cov_us = 0 THEN RETURN NULL; END IF;
  RETURN in_us / unit_us::double precision;
END $f$;

-- 6. bucket_time_in_range
CREATE FUNCTION yunbao_portable.yb_r_bucket_time_in_range(
  s yunbao_portable.yb_series_rec,
  start timestamptz,
  stop timestamptz,
  width interval,
  lower double precision DEFAULT NULL,
  upper double precision DEFAULT NULL,
  method text DEFAULT 'linear',
  max_gap interval DEFAULT NULL,
  unit interval DEFAULT '1 second'
) RETURNS TABLE (
  bucket_start timestamptz,
  bucket_end timestamptz,
  duration double precision,
  covered_seconds double precision,
  gap_seconds double precision,
  readings bigint,
  status text
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  linear boolean;
  gap_us bigint;
  unit_us bigint;
  w bigint;
  a0 bigint; b0 bigint;
  n int;
  t bigint; e bigint;
  first_seg int; i int;
  t0 bigint; t1 bigint; ov0 bigint; ov1 bigint; ov bigint; dt bigint;
  dv double precision; va double precision; vb double precision;
  in_us double precision; cov_us bigint; g_us bigint;
BEGIN
  PERFORM yunbao_portable.yb_validate_range_bounds(lower, upper);
  IF s IS NULL OR start IS NULL OR stop IS NULL OR width IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  linear := yunbao_portable.yb_parse_series_method(method, 'integral');
  gap_us := yunbao_portable.yb_parse_max_gap_ge0(max_gap);
  unit_us := yunbao_portable.yb_parse_unit_pos(unit);
  w := yunbao_portable.yb_interval_us(width, 'width');
  IF w <= 0 THEN RAISE EXCEPTION 'yunbao: width must be > 0'; END IF;
  a0 := yunbao_portable.yb_ts_us(start);
  b0 := yunbao_portable.yb_ts_us(stop);
  IF b0 > a0 AND (b0 - a0) / w > 10000000 THEN
    RAISE EXCEPTION 'yunbao: bucket_time_in_range grid would exceed 10,000,000 buckets';
  END IF;
  n := coalesce(array_length(s.ts, 1), 0);
  t := a0;
  WHILE t < b0 LOOP
    e := t + w;
    readings := (yunbao_portable.yb_lower_bound(s.ts, e) - yunbao_portable.yb_lower_bound(s.ts, t))::bigint;
    in_us := 0.0; cov_us := 0; g_us := 0;
    IF n >= 2 THEN
      first_seg := greatest(yunbao_portable.yb_upper_bound(s.ts, t) - 1, 1);
      FOR i IN first_seg..(n - 1) LOOP
        t0 := s.ts[i]; t1 := s.ts[i+1];
        IF t0 >= e THEN EXIT; END IF;
        IF t1 <= t THEN CONTINUE; END IF;
        ov0 := greatest(t0, t); ov1 := least(t1, e);
        ov := ov1 - ov0;
        IF ov <= 0 THEN CONTINUE; END IF;
        dt := t1 - t0;
        IF gap_us IS NOT NULL AND dt > gap_us THEN
          g_us := g_us + ov;
          CONTINUE;
        END IF;
        cov_us := cov_us + ov;
        IF linear THEN
          dv := s.vals[i+1] - s.vals[i];
          va := s.vals[i] + dv * ((ov0 - t0)::double precision / dt::double precision);
          vb := s.vals[i] + dv * ((ov1 - t0)::double precision / dt::double precision);
          in_us := in_us + yunbao_portable.yb_seg_in_range_frac(va, vb, lower, upper, true) * ov::double precision;
        ELSE
          in_us := in_us + yunbao_portable.yb_seg_in_range_frac(s.vals[i], s.vals[i+1], lower, upper, false) * ov::double precision;
        END IF;
      END LOOP;
    END IF;
    bucket_start := yunbao_portable.yb_us_ts(t);
    bucket_end := yunbao_portable.yb_us_ts(e);
    duration := CASE WHEN cov_us = 0 THEN NULL ELSE in_us / unit_us::double precision END;
    covered_seconds := cov_us::double precision / 1000000.0;
    gap_seconds := g_us::double precision / 1000000.0;
    status := CASE
      WHEN cov_us = 0 THEN 'no_data'
      WHEN g_us > 0 THEN 'gap'
      WHEN cov_us < (e - t) THEN 'partial'
      ELSE 'ok'
    END;
    RETURN NEXT;
    t := e;
  END LOOP;
END $f$;

-- 7. series_from_arrays
CREATE FUNCTION yunbao_portable.yb_r_series_from_arrays(
  ts timestamptz[], vals double precision[]
) RETURNS yunbao_portable.yb_series_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int; m int; i int;
  pts yunbao_portable.yb_pt[] := ARRAY[]::yunbao_portable.yb_pt[];
  sd record;
  out_ts bigint[] := ARRAY[]::bigint[];
  out_v double precision[] := ARRAY[]::double precision[];
BEGIN
  IF ts IS NULL OR vals IS NULL THEN RETURN NULL; END IF;
  n := coalesce(array_length(ts, 1), 0);
  m := coalesce(array_length(vals, 1), 0);
  IF n <> m THEN RAISE EXCEPTION 'yunbao: series_from_arrays array length mismatch (% vs %)', n, m; END IF;
  FOR i IN 1..n LOOP
    IF ts[i] IS NOT NULL AND vals[i] IS NOT NULL THEN
      pts := array_append(pts, ROW(yunbao_portable.yb_ts_us(ts[i]), yunbao_portable.yb_check_val(vals[i]), NULL::bigint)::yunbao_portable.yb_pt);
    END IF;
  END LOOP;
  sd := yunbao_portable.yb_sort_dedup_pts(pts, true);
  n := coalesce(array_length(sd.pts, 1), 0);
  IF n = 0 THEN RETURN NULL; END IF;
  FOR i IN 1..n LOOP
    out_ts := array_append(out_ts, sd.pts[i].ts);
    out_v := array_append(out_v, sd.pts[i].v);
  END LOOP;
  RETURN ROW(1, out_ts, out_v)::yunbao_portable.yb_series_rec;
END $f$;

-- 8 & 9. value_at & values_at
CREATE FUNCTION yunbao_portable.yb_eval_value_at(
  ts bigint[], vals double precision[], t bigint, linear boolean, gap_us bigint
) RETURNS double precision LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int := coalesce(array_length(ts, 1), 0);
  j int; p int; span bigint;
BEGIN
  IF n = 0 THEN RETURN NULL; END IF;
  j := yunbao_portable.yb_upper_bound(ts, t); -- first index > t (1..n+1)
  IF j = 1 THEN RETURN NULL; END IF;
  p := j - 1; -- last index <= t
  IF ts[p] = t THEN RETURN vals[p]; END IF;
  IF NOT linear THEN
    IF gap_us IS NULL OR (t - ts[p]) <= gap_us THEN RETURN vals[p];
    ELSE RETURN NULL;
    END IF;
  ELSIF j <= n THEN
    span := ts[j] - ts[p];
    IF gap_us IS NULL OR span <= gap_us THEN
      RETURN vals[p] + (vals[j] - vals[p]) * ((t - ts[p])::double precision / span::double precision);
    ELSE
      RETURN NULL;
    END IF;
  ELSE
    RETURN NULL;
  END IF;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_value_at(
  s yunbao_portable.yb_series_rec,
  at timestamptz,
  method text DEFAULT 'locf',
  max_gap interval DEFAULT NULL
) RETURNS double precision LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  linear boolean;
  gap_us bigint;
BEGIN
  IF s IS NULL OR at IS NULL THEN RETURN NULL; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  linear := yunbao_portable.yb_parse_series_method(coalesce(method, 'locf'), 'integral');
  gap_us := yunbao_portable.yb_parse_max_gap_ge0(max_gap);
  RETURN yunbao_portable.yb_eval_value_at(s.ts, s.vals, yunbao_portable.yb_ts_us(at), linear, gap_us);
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_values_at(
  s yunbao_portable.yb_series_rec,
  ats timestamptz[],
  method text DEFAULT 'locf',
  max_gap interval DEFAULT NULL
) RETURNS TABLE (ts timestamptz, val double precision)
LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  linear boolean;
  gap_us bigint;
  n int; i int;
BEGIN
  IF s IS NULL OR ats IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  linear := yunbao_portable.yb_parse_series_method(coalesce(method, 'locf'), 'integral');
  gap_us := yunbao_portable.yb_parse_max_gap_ge0(max_gap);
  n := coalesce(array_length(ats, 1), 0);
  FOR i IN 1..n LOOP
    IF ats[i] IS NOT NULL THEN
      ts := ats[i];
      val := yunbao_portable.yb_eval_value_at(s.ts, s.vals, yunbao_portable.yb_ts_us(ats[i]), linear, gap_us);
      RETURN NEXT;
    END IF;
  END LOOP;
END $f$;

-- 10 & 11. linear_trend & predict_at
CREATE FUNCTION yunbao_portable.yb_r_linear_trend(
  s yunbao_portable.yb_series_rec,
  unit interval DEFAULT '1 second'
) RETURNS TABLE (
  slope double precision,
  intercept double precision,
  r2 double precision,
  n bigint,
  origin_ts timestamptz
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  unit_us bigint;
  cnt int; i int;
  t0 bigint;
  u double precision;
  sum_x double precision := 0.0;
  sum_y double precision := 0.0;
  mx double precision; my double precision;
  sxx double precision := 0.0;
  sxy double precision := 0.0;
  syy double precision := 0.0;
  dx double precision; dy double precision;
BEGIN
  IF s IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  unit_us := yunbao_portable.yb_parse_unit_pos(unit);
  cnt := coalesce(array_length(s.ts, 1), 0);
  IF cnt < 2 THEN RETURN; END IF;
  t0 := s.ts[1];
  u := unit_us::double precision;
  FOR i IN 1..cnt LOOP
    sum_x := sum_x + (s.ts[i] - t0)::double precision / u;
    sum_y := sum_y + s.vals[i];
  END LOOP;
  mx := sum_x / cnt::double precision;
  my := sum_y / cnt::double precision;
  FOR i IN 1..cnt LOOP
    dx := (s.ts[i] - t0)::double precision / u - mx;
    dy := s.vals[i] - my;
    sxx := sxx + dx * dx;
    sxy := sxy + dx * dy;
    syy := syy + dy * dy;
  END LOOP;
  IF sxx = 0.0 THEN RETURN; END IF;
  slope := sxy / sxx;
  intercept := my - slope * mx;
  r2 := CASE WHEN syy = 0.0 THEN 1.0 ELSE least(greatest((sxy * sxy) / (sxx * syy), 0.0), 1.0) END;
  n := cnt::bigint;
  origin_ts := yunbao_portable.yb_us_ts(t0);
  RETURN NEXT;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_predict_at(
  s yunbao_portable.yb_series_rec,
  target_ts timestamptz
) RETURNS double precision LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  tr record;
  x double precision;
BEGIN
  IF s IS NULL OR target_ts IS NULL THEN RETURN NULL; END IF;
  SELECT * INTO tr FROM yunbao_portable.yb_r_linear_trend(s, interval '1 second');
  IF NOT FOUND THEN RETURN NULL; END IF;
  x := (yunbao_portable.yb_ts_us(target_ts) - yunbao_portable.yb_ts_us(tr.origin_ts))::double precision / 1000000.0;
  RETURN tr.intercept + tr.slope * x;
END $f$;

-- 12. lttb
CREATE FUNCTION yunbao_portable.yb_r_lttb(
  s yunbao_portable.yb_series_rec,
  target_points integer
) RETURNS TABLE (ts timestamptz, val double precision)
LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int; k int; i int; j int;
  t0 bigint;
  a_idx int;
  bucket_size double precision;
  avg_start int; avg_end int;
  avg_x double precision; avg_y double precision;
  sx double precision; sy double precision; cnt double precision;
  range_offs int; range_to int;
  ax double precision; ay double precision;
  best_idx int; max_area double precision; area double precision;
BEGIN
  IF s IS NULL OR target_points IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  IF target_points < 2 THEN
    RAISE EXCEPTION 'yunbao.lttb: target_points must be at least 2 (got %); pass >= 2 so endpoints are preserved', target_points;
  END IF;
  n := coalesce(array_length(s.ts, 1), 0);
  IF n = 0 THEN RETURN; END IF;
  k := target_points;
  IF n <= k THEN
    FOR i IN 1..n LOOP
      ts := yunbao_portable.yb_us_ts(s.ts[i]);
      val := s.vals[i];
      RETURN NEXT;
    END LOOP;
    RETURN;
  END IF;

  t0 := s.ts[1];
  ts := yunbao_portable.yb_us_ts(s.ts[1]); val := s.vals[1]; RETURN NEXT;
  a_idx := 1;
  bucket_size := (n - 2)::double precision / (k - 2)::double precision;

  FOR i IN 0..(k - 3) LOOP
    -- Convert Rust 0-based indices to 1-based PG array indices (+1)
    avg_start := floor((i + 1)::double precision * bucket_size)::int + 2;
    avg_end := least(floor((i + 2)::double precision * bucket_size)::int + 2, n + 1); -- exclusive
    IF avg_start >= n OR avg_start >= avg_end THEN
      avg_x := (s.ts[n] - t0)::double precision;
      avg_y := s.vals[n];
    ELSE
      sx := 0.0; sy := 0.0; cnt := (avg_end - avg_start)::double precision;
      FOR j IN avg_start..(avg_end - 1) LOOP
        sx := sx + (s.ts[j] - t0)::double precision;
        sy := sy + s.vals[j];
      END LOOP;
      avg_x := sx / cnt; avg_y := sy / cnt;
    END IF;

    range_offs := floor(i::double precision * bucket_size)::int + 2;
    range_to := least(floor((i + 1)::double precision * bucket_size)::int + 2, n); -- exclusive

    ax := (s.ts[a_idx] - t0)::double precision;
    ay := s.vals[a_idx];
    best_idx := range_offs;
    max_area := -1.0;

    FOR j IN range_offs..(range_to - 1) LOOP
      area := abs((ax - avg_x) * (s.vals[j] - ay) - (ax - (s.ts[j] - t0)::double precision) * (avg_y - ay));
      IF area > max_area THEN
        max_area := area;
        best_idx := j;
      END IF;
    END LOOP;

    ts := yunbao_portable.yb_us_ts(s.ts[best_idx]); val := s.vals[best_idx]; RETURN NEXT;
    a_idx := best_idx;
  END LOOP;

  ts := yunbao_portable.yb_us_ts(s.ts[n]); val := s.vals[n]; RETURN NEXT;
END $f$;

-- 13. bucket_ohlc
CREATE FUNCTION yunbao_portable.yb_r_bucket_ohlc(
  s yunbao_portable.yb_series_rec,
  start timestamptz,
  stop timestamptz,
  width interval
) RETURNS TABLE (
  bucket_start timestamptz,
  bucket_end timestamptz,
  open double precision,
  high double precision,
  low double precision,
  close double precision,
  readings bigint,
  status text
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  step bigint;
  start_us bigint; stop_us bigint;
  n int; idx int; cur bigint; b_end bigint;
  o_v double precision; h_v double precision; l_v double precision; c_v double precision;
  cnt bigint; v double precision;
BEGIN
  IF s IS NULL OR start IS NULL OR stop IS NULL OR width IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  step := yunbao_portable.yb_parse_unit_pos(width);
  start_us := yunbao_portable.yb_ts_us(start);
  stop_us := yunbao_portable.yb_ts_us(stop);
  IF stop_us <= start_us THEN RAISE EXCEPTION 'yunbao.bucket_ohlc: stop must be greater than start'; END IF;
  n := coalesce(array_length(s.ts, 1), 0);
  idx := yunbao_portable.yb_lower_bound(s.ts, start_us);
  cur := start_us;
  WHILE cur < stop_us LOOP
    b_end := least(cur + step, stop_us);
    WHILE idx <= n AND s.ts[idx] < cur LOOP idx := idx + 1; END LOOP;
    o_v := NULL; h_v := '-Infinity'::double precision; l_v := 'Infinity'::double precision; c_v := NULL; cnt := 0;
    WHILE idx <= n AND s.ts[idx] < b_end LOOP
      v := s.vals[idx];
      IF o_v IS NULL THEN o_v := v; END IF;
      IF v > h_v THEN h_v := v; END IF;
      IF v < l_v THEN l_v := v; END IF;
      c_v := v;
      cnt := cnt + 1;
      idx := idx + 1;
    END LOOP;
    bucket_start := yunbao_portable.yb_us_ts(cur);
    bucket_end := yunbao_portable.yb_us_ts(b_end);
    IF cnt > 0 THEN
      open := o_v; high := h_v; low := l_v; close := c_v; readings := cnt; status := 'ok';
    ELSE
      open := NULL; high := NULL; low := NULL; close := NULL; readings := 0; status := 'empty';
    END IF;
    RETURN NEXT;
    cur := b_end;
  END LOOP;
END $f$;

-- 14. time_weighted_stats
CREATE FUNCTION yunbao_portable.yb_r_time_weighted_stats(
  s yunbao_portable.yb_series_rec,
  method text DEFAULT 'linear',
  max_gap interval DEFAULT NULL
) RETURNS TABLE (
  twa double precision,
  stddev double precision,
  min_val double precision,
  max_val double precision,
  open_val double precision,
  close_val double precision,
  covered_seconds double precision,
  gap_seconds double precision,
  readings bigint
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int; i int;
  linear boolean;
  gap_us bigint;
  v_ref double precision;
  cov_us numeric := 0;
  g_us numeric := 0;
  sum_m1 double precision := 0.0;
  sum_m2 double precision := 0.0;
  dt bigint; dt_s double precision; d0 double precision; d1 double precision;
  mean_d double precision; var_v double precision;
BEGIN
  IF s IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_series(s);
  n := coalesce(array_length(s.ts, 1), 0);
  IF n = 0 THEN RETURN; END IF;
  linear := yunbao_portable.yb_parse_series_method(method, 'integral');
  gap_us := yunbao_portable.yb_parse_max_gap_ge0(max_gap);

  open_val := s.vals[1];
  close_val := s.vals[n];
  min_val := open_val;
  max_val := open_val;
  FOR i IN 2..n LOOP
    IF s.vals[i] < min_val THEN min_val := s.vals[i]; END IF;
    IF s.vals[i] > max_val THEN max_val := s.vals[i]; END IF;
  END LOOP;

  v_ref := open_val;
  FOR i IN 1..(n - 1) LOOP
    dt := s.ts[i+1] - s.ts[i];
    IF dt <= 0 THEN CONTINUE; END IF;
    IF gap_us IS NOT NULL AND dt > gap_us THEN
      g_us := g_us + dt::numeric;
      CONTINUE;
    END IF;
    cov_us := cov_us + dt::numeric;
    dt_s := dt::double precision / 1000000.0;
    d0 := s.vals[i] - v_ref;
    d1 := s.vals[i+1] - v_ref;
    IF linear THEN
      sum_m1 := sum_m1 + 0.5 * (d0 + d1) * dt_s;
      sum_m2 := sum_m2 + ((d0 * d0 + d0 * d1 + d1 * d1) / 3.0) * dt_s;
    ELSE
      sum_m1 := sum_m1 + d0 * dt_s;
      sum_m2 := sum_m2 + d0 * d0 * dt_s;
    END IF;
  END LOOP;

  covered_seconds := cov_us::double precision / 1000000.0;
  gap_seconds := g_us::double precision / 1000000.0;
  IF cov_us > 0 THEN
    mean_d := sum_m1 / covered_seconds;
    var_v := greatest(sum_m2 / covered_seconds - mean_d * mean_d, 0.0);
    twa := v_ref + mean_d;
    stddev := sqrt(var_v);
  ELSE
    twa := NULL;
    stddev := NULL;
  END IF;
  readings := n::bigint;
  RETURN NEXT;
END $f$;

-- ============================================================================
-- Part 6: state_agg & state_state analytics (5 functions)
-- ============================================================================

CREATE FUNCTION yunbao_portable.yb_validate_state(s yunbao_portable.yb_state_rec)
RETURNS void LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE n int; i int;
BEGIN
  IF s.v <> 1 THEN RAISE EXCEPTION 'yunbao: unsupported state_state version %', s.v; END IF;
  n := coalesce(array_length(s.ts, 1), 0);
  IF n = 0 OR coalesce(array_length(s.states, 1), 0) <> n THEN
    RAISE EXCEPTION 'yunbao: invalid state_state (ts must be strictly increasing and match states)';
  END IF;
  FOR i IN 2..n LOOP
    IF s.ts[i-1] >= s.ts[i] THEN
      RAISE EXCEPTION 'yunbao: invalid state_state (ts must be strictly increasing and match states)';
    END IF;
  END LOOP;
END $f$;

CREATE FUNCTION yunbao_portable.yb_parse_max_gap_pos(max_gap interval)
RETURNS bigint LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE g bigint;
BEGIN
  IF max_gap IS NULL THEN RETURN NULL; END IF;
  g := yunbao_portable.yb_interval_us(max_gap, 'max_gap');
  IF g <= 0 THEN RAISE EXCEPTION 'yunbao: max_gap must be > 0'; END IF;
  RETURN g;
END $f$;

CREATE FUNCTION yunbao_portable.yb_state_trans(st yunbao_portable.yb_state_acc, ts timestamptz, val text)
RETURNS yunbao_portable.yb_state_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE acc yunbao_portable.yb_state_acc;
BEGIN
  IF ts IS NULL OR val IS NULL THEN RETURN st; END IF;
  IF st IS NULL THEN
    acc := ROW(ARRAY[ROW(yunbao_portable.yb_ts_us(ts), val)::yunbao_portable.yb_spt])::yunbao_portable.yb_state_acc;
  ELSE
    acc := st;
    acc.pts := array_append(acc.pts, ROW(yunbao_portable.yb_ts_us(ts), val)::yunbao_portable.yb_spt);
  END IF;
  RETURN acc;
END $f$;

CREATE FUNCTION yunbao_portable.yb_state_combine(a yunbao_portable.yb_state_acc, b yunbao_portable.yb_state_acc)
RETURNS yunbao_portable.yb_state_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE res yunbao_portable.yb_state_acc;
BEGIN
  IF b IS NULL THEN RETURN a; END IF;
  IF a IS NULL THEN RETURN b; END IF;
  res := a;
  res.pts := res.pts || b.pts;
  RETURN res;
END $f$;

CREATE FUNCTION yunbao_portable.yb_state_build(pts yunbao_portable.yb_spt[])
RETURNS yunbao_portable.yb_state_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  rec record;
  out_ts bigint[] := ARRAY[]::bigint[];
  out_st text[] := ARRAY[]::text[];
  has_last boolean := false;
  last_ts bigint;
  last_st text;
BEGIN
  IF pts IS NULL OR array_length(pts, 1) IS NULL THEN RETURN NULL; END IF;
  FOR rec IN
    SELECT p.ts, p.st FROM unnest(pts) AS p ORDER BY p.ts ASC, p.st COLLATE "C" ASC
  LOOP
    IF has_last AND rec.ts = last_ts THEN
      IF rec.st = last_st THEN CONTINUE;
      ELSE
        RAISE EXCEPTION 'yunbao: duplicate timestamp % with different states (''%'' vs ''%'')',
          yunbao_portable.yb_ts_utc(rec.ts), last_st, rec.st;
      END IF;
    END IF;
    out_ts := array_append(out_ts, rec.ts);
    out_st := array_append(out_st, rec.st);
    has_last := true; last_ts := rec.ts; last_st := rec.st;
  END LOOP;
  IF array_length(out_ts, 1) IS NULL THEN RETURN NULL; END IF;
  RETURN ROW(1, out_ts, out_st)::yunbao_portable.yb_state_rec;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_state_final(st yunbao_portable.yb_state_acc)
RETURNS yunbao_portable.yb_state_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
BEGIN
  IF st IS NULL THEN RETURN NULL; END IF;
  RETURN yunbao_portable.yb_state_build(st.pts);
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_state_from_arrays(ts timestamptz[], states text[])
RETURNS yunbao_portable.yb_state_rec LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  n int; m int; i int;
  pts yunbao_portable.yb_spt[] := ARRAY[]::yunbao_portable.yb_spt[];
BEGIN
  IF ts IS NULL OR states IS NULL THEN RETURN NULL; END IF;
  n := coalesce(array_length(ts, 1), 0);
  m := coalesce(array_length(states, 1), 0);
  IF n <> m THEN RAISE EXCEPTION 'yunbao: state_from_arrays array length mismatch (% vs %)', n, m; END IF;
  FOR i IN 1..n LOOP
    IF ts[i] IS NOT NULL AND states[i] IS NOT NULL THEN
      pts := array_append(pts, ROW(yunbao_portable.yb_ts_us(ts[i]), states[i])::yunbao_portable.yb_spt);
    END IF;
  END LOOP;
  RETURN yunbao_portable.yb_state_build(pts);
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_state_duration(
  s yunbao_portable.yb_state_rec,
  max_gap interval DEFAULT NULL,
  unit interval DEFAULT '1 second'
) RETURNS TABLE (
  state text,
  is_unknown boolean,
  duration double precision,
  pct double precision,
  segments bigint
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  gap_us bigint;
  unit_us bigint;
  n int;
  total_us bigint;
  rec record;
BEGIN
  IF s IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_state(s);
  gap_us := yunbao_portable.yb_parse_max_gap_pos(max_gap);
  unit_us := yunbao_portable.yb_parse_unit_pos(unit);
  n := array_length(s.ts, 1);
  IF n < 2 THEN RETURN; END IF;

  SELECT sum(s.ts[i+1] - s.ts[i])::bigint INTO total_us
  FROM generate_series(1, n - 1) AS i
  WHERE s.ts[i+1] > s.ts[i];

  IF total_us IS NULL OR total_us = 0 THEN RETURN; END IF;

  FOR rec IN
    WITH segs AS (
      SELECT
        CASE WHEN gap_us IS NOT NULL AND (s.ts[i+1] - s.ts[i]) > gap_us THEN NULL ELSE s.states[i] END AS st,
        (gap_us IS NOT NULL AND (s.ts[i+1] - s.ts[i]) > gap_us) AS unk,
        (s.ts[i+1] - s.ts[i]) AS dt
      FROM generate_series(1, n - 1) AS i
      WHERE s.ts[i+1] > s.ts[i]
    )
    SELECT st, unk, sum(dt)::bigint AS dur_us, count(*)::bigint AS seg_cnt
    FROM segs
    GROUP BY st, unk
    ORDER BY unk ASC, st COLLATE "C" ASC NULLS LAST
  LOOP
    state := rec.st;
    is_unknown := rec.unk;
    duration := rec.dur_us::double precision / unit_us::double precision;
    pct := rec.dur_us::double precision / total_us::double precision;
    segments := rec.seg_cnt;
    RETURN NEXT;
  END LOOP;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_bucket_state_duration(
  s yunbao_portable.yb_state_rec,
  start timestamptz,
  stop timestamptz,
  width interval,
  max_gap interval DEFAULT NULL,
  unit interval DEFAULT '1 second'
) RETURNS TABLE (
  bucket_start timestamptz,
  bucket_end timestamptz,
  state text,
  is_unknown boolean,
  duration double precision,
  covered_seconds double precision,
  unknown_seconds double precision,
  readings bigint,
  status text
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  gap_us bigint;
  unit_us bigint;
  w bigint;
  a0 bigint; b0 bigint;
  n int;
  t bigint; e bigint;
  rds bigint;
  cov_us bigint; unk_us bigint;
  st_status text;
  rec record;
  emitted boolean;
BEGIN
  IF s IS NULL OR start IS NULL OR stop IS NULL OR width IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_state(s);
  gap_us := yunbao_portable.yb_parse_max_gap_pos(max_gap);
  unit_us := yunbao_portable.yb_parse_unit_pos(unit);
  w := yunbao_portable.yb_interval_us(width, 'width');
  IF w <= 0 THEN RAISE EXCEPTION 'yunbao: width must be > 0'; END IF;
  a0 := yunbao_portable.yb_ts_us(start);
  b0 := yunbao_portable.yb_ts_us(stop);
  IF b0 > a0 AND (b0 - a0) / w > 10000000 THEN
    RAISE EXCEPTION 'yunbao: bucket_state_duration grid would exceed 10,000,000 buckets';
  END IF;
  n := array_length(s.ts, 1);
  t := a0;
  WHILE t < b0 LOOP
    e := t + w;
    rds := (yunbao_portable.yb_lower_bound(s.ts, e) - yunbao_portable.yb_lower_bound(s.ts, t))::bigint;
    cov_us := 0; unk_us := 0;
    IF n >= 2 THEN
      SELECT
        coalesce(sum(ov) FILTER (WHERE NOT is_unk), 0)::bigint,
        coalesce(sum(ov) FILTER (WHERE is_unk), 0)::bigint
      INTO cov_us, unk_us
      FROM (
        SELECT
          least(s.ts[i+1], e) - greatest(s.ts[i], t) AS ov,
          (gap_us IS NOT NULL AND (s.ts[i+1] - s.ts[i]) > gap_us) AS is_unk
        FROM generate_series(greatest(yunbao_portable.yb_upper_bound(s.ts, t) - 1, 1), n - 1) AS i
        WHERE s.ts[i] < e AND s.ts[i+1] > t
      ) q
      WHERE ov > 0;
    END IF;

    st_status := CASE
      WHEN cov_us = 0 AND unk_us = 0 THEN 'no_data'
      WHEN unk_us > 0 THEN 'gap'
      WHEN cov_us < (e - t) THEN 'partial'
      ELSE 'ok'
    END;

    IF cov_us = 0 AND unk_us = 0 THEN
      bucket_start := yunbao_portable.yb_us_ts(t);
      bucket_end := yunbao_portable.yb_us_ts(e);
      state := NULL; is_unknown := true; duration := NULL;
      covered_seconds := 0.0; unknown_seconds := 0.0;
      readings := rds; status := st_status;
      RETURN NEXT;
    ELSE
      FOR rec IN
        WITH ovs AS (
          SELECT
            CASE WHEN gap_us IS NOT NULL AND (s.ts[i+1] - s.ts[i]) > gap_us THEN NULL ELSE s.states[i] END AS st,
            (gap_us IS NOT NULL AND (s.ts[i+1] - s.ts[i]) > gap_us) AS unk,
            least(s.ts[i+1], e) - greatest(s.ts[i], t) AS ov
          FROM generate_series(greatest(yunbao_portable.yb_upper_bound(s.ts, t) - 1, 1), n - 1) AS i
          WHERE s.ts[i] < e AND s.ts[i+1] > t
        )
        SELECT st, unk, sum(ov)::bigint AS dur_us
        FROM ovs
        WHERE ov > 0
        GROUP BY st, unk
        ORDER BY unk ASC, st COLLATE "C" ASC NULLS LAST
      LOOP
        bucket_start := yunbao_portable.yb_us_ts(t);
        bucket_end := yunbao_portable.yb_us_ts(e);
        state := rec.st;
        is_unknown := rec.unk;
        duration := rec.dur_us::double precision / unit_us::double precision;
        covered_seconds := cov_us::double precision / 1000000.0;
        unknown_seconds := unk_us::double precision / 1000000.0;
        readings := rds;
        status := st_status;
        RETURN NEXT;
      END LOOP;
    END IF;
    t := e;
  END LOOP;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_state_at(
  s yunbao_portable.yb_state_rec,
  at timestamptz,
  max_gap interval DEFAULT NULL
) RETURNS text LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  gap_us bigint;
  t bigint;
  j int; p int;
BEGIN
  IF s IS NULL OR at IS NULL THEN RETURN NULL; END IF;
  PERFORM yunbao_portable.yb_validate_state(s);
  gap_us := yunbao_portable.yb_parse_max_gap_pos(max_gap);
  t := yunbao_portable.yb_ts_us(at);
  j := yunbao_portable.yb_upper_bound(s.ts, t);
  IF j = 1 THEN RETURN NULL; END IF;
  p := j - 1;
  IF gap_us IS NULL OR (t - s.ts[p]) <= gap_us THEN
    RETURN s.states[p];
  ELSE
    RETURN NULL;
  END IF;
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_state_episodes(
  s yunbao_portable.yb_state_rec,
  max_gap interval DEFAULT NULL,
  unit interval DEFAULT '1 second'
) RETURNS TABLE (
  state text,
  is_unknown boolean,
  start_ts timestamptz,
  end_ts timestamptz,
  duration double precision,
  readings bigint
) LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  gap_us bigint;
  unit_us bigint;
  n int; i int;
  t0 bigint; t1 bigint; dt bigint;
  seg_unk boolean; seg_st text;
  has_ep boolean := false;
  cur_st text; cur_unk boolean; cur_start bigint; cur_end bigint; cur_dur numeric; cur_rds bigint;
BEGIN
  IF s IS NULL THEN RETURN; END IF;
  PERFORM yunbao_portable.yb_validate_state(s);
  n := array_length(s.ts, 1);
  IF n < 2 THEN RETURN; END IF;
  gap_us := yunbao_portable.yb_parse_max_gap_pos(max_gap);
  unit_us := yunbao_portable.yb_parse_unit_pos(unit);

  FOR i IN 1..(n - 1) LOOP
    t0 := s.ts[i]; t1 := s.ts[i+1]; dt := t1 - t0;
    IF dt <= 0 THEN CONTINUE; END IF;
    seg_unk := (gap_us IS NOT NULL AND dt > gap_us);
    seg_st := CASE WHEN seg_unk THEN NULL ELSE s.states[i] END;
    IF has_ep AND cur_unk = seg_unk AND cur_st IS NOT DISTINCT FROM seg_st THEN
      cur_end := t1;
      cur_dur := cur_dur + dt::numeric;
      cur_rds := cur_rds + 1;
    ELSE
      IF has_ep THEN
        state := cur_st; is_unknown := cur_unk;
        start_ts := yunbao_portable.yb_us_ts(cur_start); end_ts := yunbao_portable.yb_us_ts(cur_end);
        duration := cur_dur::double precision / unit_us::double precision;
        readings := cur_rds;
        RETURN NEXT;
      END IF;
      has_ep := true;
      cur_st := seg_st; cur_unk := seg_unk;
      cur_start := t0; cur_end := t1; cur_dur := dt::numeric; cur_rds := 1;
    END IF;
  END LOOP;

  IF has_ep THEN
    state := cur_st; is_unknown := cur_unk;
    start_ts := yunbao_portable.yb_us_ts(cur_start); end_ts := yunbao_portable.yb_us_ts(cur_end);
    duration := cur_dur::double precision / unit_us::double precision;
    readings := cur_rds;
    RETURN NEXT;
  END IF;
END $f$;

-- ============================================================================
-- Part 7: quality_agg, arg_max / arg_min, explain (5), time_bucket (4)
-- ============================================================================

CREATE FUNCTION yunbao_portable.yb_parse_spike_mode(m text)
RETURNS text LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE x text;
BEGIN
  IF m IS NULL THEN RETURN 'delta'; END IF;
  x := lower(btrim(m));
  IF x IN ('delta', 'rate') THEN RETURN x; END IF;
  RAISE EXCEPTION 'yunbao: unknown spike_mode "%" (expected ''delta'' or ''rate'')', x;
END $f$;

CREATE FUNCTION yunbao_portable.yb_quality_trans(
  st yunbao_portable.yb_points_acc, ts timestamptz, val double precision, max_gap interval, spike_threshold double precision
) RETURNS yunbao_portable.yb_points_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  g bigint := NULL;
  th double precision := NULL;
BEGIN
  IF max_gap IS NOT NULL THEN
    g := yunbao_portable.yb_interval_us(max_gap, 'max_gap');
    IF g <= 0 THEN RAISE EXCEPTION 'yunbao: max_gap must be > 0'; END IF;
  END IF;
  IF spike_threshold IS NOT NULL THEN
    th := yunbao_portable.yb_check_val(spike_threshold);
    IF th <= 0.0 THEN RAISE EXCEPTION 'yunbao: spike_threshold must be a finite value > 0'; END IF;
  END IF;
  RETURN yunbao_portable.yb_points_push(st, ts, val, NULL, NULL, g, th, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
END $f$;

CREATE FUNCTION yunbao_portable.yb_quality_trans_m(
  st yunbao_portable.yb_points_acc, ts timestamptz, val double precision, max_gap interval, spike_threshold double precision, spike_mode text
) RETURNS yunbao_portable.yb_points_acc LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  g bigint := NULL;
  th double precision := NULL;
  md text := yunbao_portable.yb_parse_spike_mode(spike_mode);
BEGIN
  IF max_gap IS NOT NULL THEN
    g := yunbao_portable.yb_interval_us(max_gap, 'max_gap');
    IF g <= 0 THEN RAISE EXCEPTION 'yunbao: max_gap must be > 0'; END IF;
  END IF;
  IF spike_threshold IS NOT NULL THEN
    th := yunbao_portable.yb_check_val(spike_threshold);
    IF th <= 0.0 THEN RAISE EXCEPTION 'yunbao: spike_threshold must be a finite value > 0'; END IF;
  END IF;
  RETURN yunbao_portable.yb_points_push(st, ts, val, NULL, NULL, g, th, md, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
END $f$;

CREATE FUNCTION yunbao_portable.yb_quality_final(st yunbao_portable.yb_points_acc)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $f$
DECLARE
  rows_cnt bigint;
  sd record;
  p yunbao_portable.yb_pt[];
  n int; i int;
  max_g bigint := 0;
  gaps_cnt bigint := 0;
  dt bigint;
  spike boolean[];
  dip boolean[];
  md text;
  h1 double precision; h2 double precision;
  a double precision; b double precision; c double precision;
  neg bigint := 0;
  neg_other bigint := 0;
  spikes_cnt bigint := 0;
  dips_cnt bigint := 0;
BEGIN
  IF st IS NULL OR st.pts IS NULL THEN RETURN NULL; END IF;
  rows_cnt := coalesce(array_length(st.pts, 1), 0);
  sd := yunbao_portable.yb_sort_dedup_pts(st.pts, false);
  p := sd.pts;
  n := coalesce(array_length(p, 1), 0);
  IF n = 0 THEN RETURN NULL; END IF;

  FOR i IN 2..n LOOP
    dt := p[i].ts - p[i-1].ts;
    IF dt > max_g THEN max_g := dt; END IF;
    IF st.gap_us IS NOT NULL AND dt > st.gap_us THEN
      gaps_cnt := gaps_cnt + 1;
    END IF;
  END LOOP;

  spike := array_fill(false, ARRAY[n]);
  dip := array_fill(false, ARRAY[n]);
  md := coalesce(st.mode, 'delta');

  IF st.thr IS NOT NULL AND n >= 3 THEN
    FOR i IN 2..(n - 1) LOOP
      a := p[i-1].v; b := p[i].v; c := p[i+1].v;
      IF md = 'rate' THEN
        h1 := (p[i].ts - p[i-1].ts)::double precision / 3600000000.0;
        h2 := (p[i+1].ts - p[i].ts)::double precision / 3600000000.0;
      ELSE
        h1 := 1.0; h2 := 1.0;
      END IF;
      spike[i] := ((b - a) / h1 > st.thr AND (b - c) / h2 > st.thr);
      dip[i] := ((a - b) / h1 > st.thr AND (c - b) / h2 > st.thr);
      IF spike[i] THEN spikes_cnt := spikes_cnt + 1; END IF;
      IF dip[i] THEN dips_cnt := dips_cnt + 1; END IF;
    END LOOP;
  END IF;

  FOR i IN 2..n LOOP
    IF p[i].v < p[i-1].v THEN
      neg := neg + 1;
      IF NOT (dip[i] OR spike[i-1]) THEN
        neg_other := neg_other + 1;
      END IF;
    END IF;
  END LOOP;

  RETURN jsonb_build_object(
    'v', 1,
    'rows', rows_cnt,
    'points', n,
    'duplicates', sd.duplicates,
    'conflicts', sd.conflicts,
    'first_ts', yunbao_portable.yb_ts_utc(p[1].ts),
    'last_ts', yunbao_portable.yb_ts_utc(p[n].ts),
    'max_gap_seconds', max_g::double precision / 1000000.0,
    'gap_threshold_seconds', CASE WHEN st.gap_us IS NULL THEN NULL ELSE st.gap_us::double precision / 1000000.0 END,
    'gaps', CASE WHEN st.gap_us IS NULL THEN NULL ELSE gaps_cnt END,
    'spike_threshold', st.thr,
    'spike_mode', md,
    'spikes', CASE WHEN st.thr IS NULL THEN NULL ELSE spikes_cnt END,
    'dips', CASE WHEN st.thr IS NULL THEN NULL ELSE dips_cnt END,
    'negative_deltas', neg,
    'negative_deltas_unexplained', CASE WHEN st.thr IS NULL THEN NULL ELSE neg_other END
  );
END $f$;

-- arg_max / arg_min (polymorphic anyelement, anycompatible)
CREATE FUNCTION yunbao_portable.yb_arg_trans(
  st yunbao_portable.yb_arg_acc, arg anyelement, val anycompatible, want_max boolean
) RETURNS yunbao_portable.yb_arg_acc LANGUAGE plpgsql STABLE PARALLEL SAFE AS $f$
DECLARE
  a_type text;
  v_type text;
  better boolean;
BEGIN
  IF arg IS NULL OR val IS NULL THEN RETURN st; END IF;
  a_type := pg_typeof(arg)::text;
  v_type := pg_typeof(val)::text;
  IF st IS NULL THEN
    RETURN ROW(arg::text, val::text, a_type, v_type)::yunbao_portable.yb_arg_acc;
  END IF;
  IF want_max THEN
    EXECUTE format(
      'SELECT CASE WHEN $1 = %L::%s THEN ($2 < %L::%s) ELSE ($1 > %L::%s) END',
      st.val_text, st.val_type, st.arg_text, st.arg_type, st.val_text, st.val_type
    ) INTO better USING val, arg;
  ELSE
    EXECUTE format(
      'SELECT CASE WHEN $1 = %L::%s THEN ($2 < %L::%s) ELSE ($1 < %L::%s) END',
      st.val_text, st.val_type, st.arg_text, st.arg_type, st.val_text, st.val_type
    ) INTO better USING val, arg;
  END IF;
  IF better THEN
    RETURN ROW(arg::text, val::text, a_type, v_type)::yunbao_portable.yb_arg_acc;
  END IF;
  RETURN st;
END $f$;

CREATE FUNCTION yunbao_portable.yb_arg_max_trans(st yunbao_portable.yb_arg_acc, arg anyelement, val anycompatible)
RETURNS yunbao_portable.yb_arg_acc LANGUAGE sql STABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_arg_trans(st, arg, val, true)
$f$;

CREATE FUNCTION yunbao_portable.yb_arg_min_trans(st yunbao_portable.yb_arg_acc, arg anyelement, val anycompatible)
RETURNS yunbao_portable.yb_arg_acc LANGUAGE sql STABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_arg_trans(st, arg, val, false)
$f$;

CREATE FUNCTION yunbao_portable.yb_arg_combine(a yunbao_portable.yb_arg_acc, b yunbao_portable.yb_arg_acc, want_max boolean)
RETURNS yunbao_portable.yb_arg_acc LANGUAGE plpgsql STABLE PARALLEL SAFE AS $f$
DECLARE better boolean;
BEGIN
  IF b IS NULL THEN RETURN a; END IF;
  IF a IS NULL THEN RETURN b; END IF;
  IF want_max THEN
    EXECUTE format(
      'SELECT CASE WHEN %L::%s = %L::%s THEN (%L::%s < %L::%s) ELSE (%L::%s > %L::%s) END',
      b.val_text, b.val_type, a.val_text, a.val_type,
      b.arg_text, b.arg_type, a.arg_text, a.arg_type,
      b.val_text, b.val_type, a.val_text, a.val_type
    ) INTO better;
  ELSE
    EXECUTE format(
      'SELECT CASE WHEN %L::%s = %L::%s THEN (%L::%s < %L::%s) ELSE (%L::%s < %L::%s) END',
      b.val_text, b.val_type, a.val_text, a.val_type,
      b.arg_text, b.arg_type, a.arg_text, a.arg_type,
      b.val_text, b.val_type, a.val_text, a.val_type
    ) INTO better;
  END IF;
  IF better THEN RETURN b; END IF;
  RETURN a;
END $f$;

CREATE FUNCTION yunbao_portable.yb_arg_max_combine(a yunbao_portable.yb_arg_acc, b yunbao_portable.yb_arg_acc)
RETURNS yunbao_portable.yb_arg_acc LANGUAGE sql STABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_arg_combine(a, b, true)
$f$;

CREATE FUNCTION yunbao_portable.yb_arg_min_combine(a yunbao_portable.yb_arg_acc, b yunbao_portable.yb_arg_acc)
RETURNS yunbao_portable.yb_arg_acc LANGUAGE sql STABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_arg_combine(a, b, false)
$f$;

CREATE FUNCTION yunbao_portable.yb_arg_final(st yunbao_portable.yb_arg_acc, dummy_arg anyelement, dummy_val anycompatible)
RETURNS anyelement LANGUAGE plpgsql STABLE PARALLEL SAFE AS $f$
DECLARE res ALIAS FOR $0;
BEGIN
  IF st IS NULL THEN RETURN NULL; END IF;
  EXECUTE format('SELECT %L::%s', st.arg_text, st.arg_type) INTO res;
  RETURN res;
END $f$;

-- explain (5 overloads, UTC JSONB)
CREATE FUNCTION yunbao_portable.yb_r_explain(cs yunbao_portable.yb_counter_rec)
RETURNS jsonb LANGUAGE plpgsql STABLE STRICT PARALLEL SAFE AS $f$
BEGIN
  PERFORM yunbao_portable.yb_validate_counter(cs);
  RETURN jsonb_build_object(
    'type', 'counter_state',
    'timezone', 'UTC',
    'v', cs.v,
    'policy', cs.policy,
    'n', cs.n,
    'first_ts', yunbao_portable.yb_ts_utc(cs.first_ts),
    'first_val', cs.first_val,
    'first_epoch', cs.first_epoch,
    'last_ts', yunbao_portable.yb_ts_utc(cs.last_ts),
    'last_val', cs.last_val,
    'last_epoch', cs.last_epoch,
    'span_seconds', (cs.last_ts - cs.first_ts)::double precision / 1000000.0,
    'delta', cs.delta,
    'drops', cs.drops,
    'epoch_changes', cs.epoch_changes,
    'bucket_start', yunbao_portable.yb_ts_utc(cs.bucket_start),
    'bucket_end', yunbao_portable.yb_ts_utc(cs.bucket_end),
    'skipped_gaps', cs.skipped_gaps,
    'rollover_count', cs.rollover_count,
    'rollover_max', cs.rollover_max,
    'rollover_step', cs.rollover_step,
    'rollover_near_max', cs.rollover_near_max,
    'rollover_near_zero', cs.rollover_near_zero
  );
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_explain(cs yunbao_portable.yb_icounter_rec)
RETURNS jsonb LANGUAGE plpgsql STABLE STRICT PARALLEL SAFE AS $f$
BEGIN
  PERFORM yunbao_portable.yb_validate_icounter(cs);
  RETURN jsonb_build_object(
    'type', 'icounter_state',
    'timezone', 'UTC',
    'v', cs.v,
    'policy', cs.policy,
    'n', cs.n,
    'first_ts', yunbao_portable.yb_ts_utc(cs.first_ts),
    'first_val', cs.first_val,
    'first_epoch', cs.first_epoch,
    'last_ts', yunbao_portable.yb_ts_utc(cs.last_ts),
    'last_val', cs.last_val,
    'last_epoch', cs.last_epoch,
    'span_seconds', (cs.last_ts - cs.first_ts)::double precision / 1000000.0,
    'delta', cs.delta::text,
    'drops', cs.drops,
    'epoch_changes', cs.epoch_changes,
    'bucket_start', yunbao_portable.yb_ts_utc(cs.bucket_start),
    'bucket_end', yunbao_portable.yb_ts_utc(cs.bucket_end),
    'skipped_gaps', cs.skipped_gaps,
    'rollover_count', cs.rollover_count,
    'rollover_max', cs.rollover_max,
    'rollover_step', cs.rollover_step,
    'rollover_near_max', cs.rollover_near_max,
    'rollover_near_zero', cs.rollover_near_zero
  );
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_explain(s yunbao_portable.yb_cseries_rec)
RETURNS jsonb LANGUAGE plpgsql STABLE STRICT PARALLEL SAFE AS $f$
DECLARE
  n int;
  ep_cnt bigint;
  pts_json jsonb;
  snap_json jsonb;
BEGIN
  PERFORM yunbao_portable.yb_validate_cseries(s);
  n := array_length(s.ts, 1);
  SELECT count(*) INTO ep_cnt FROM (SELECT DISTINCT e FROM unnest(s.epochs) AS e) d;
  SELECT coalesce(jsonb_agg(jsonb_build_object('ts', yunbao_portable.yb_ts_utc(s.ts[i]), 'val', s.vals[i], 'epoch', s.epochs[i]) ORDER BY i), '[]'::jsonb)
  INTO pts_json
  FROM generate_series(1, n) AS i;
  IF s.snap_us IS NOT NULL THEN
    snap_json := jsonb_build_object(
      'grid_seconds', s.snap_us::double precision / 1000000.0,
      'tolerance_seconds', CASE WHEN s.snap_tolerance_us IS NULL THEN NULL ELSE s.snap_tolerance_us::double precision / 1000000.0 END,
      'snapped', s.snapped,
      'outliers', s.snap_outliers,
      'merged', s.snap_merged
    );
  ELSE
    snap_json := NULL;
  END IF;
  RETURN jsonb_build_object(
    'type', 'counter_series_state',
    'timezone', 'UTC',
    'v', s.v,
    'policy', s.policy,
    'n', n,
    'first_ts', yunbao_portable.yb_ts_utc(s.ts[1]),
    'last_ts', yunbao_portable.yb_ts_utc(s.ts[n]),
    'span_seconds', (s.ts[n] - s.ts[1])::double precision / 1000000.0,
    'epochs', ep_cnt,
    'snap', snap_json,
    'rollover_max', s.rollover_max,
    'rollover_step', s.rollover_step,
    'rollover_near_max', s.rollover_near_max,
    'rollover_near_zero', s.rollover_near_zero,
    'points', pts_json
  );
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_explain(s yunbao_portable.yb_series_rec)
RETURNS jsonb LANGUAGE plpgsql STABLE STRICT PARALLEL SAFE AS $f$
DECLARE
  n int;
  pts_json jsonb;
BEGIN
  PERFORM yunbao_portable.yb_validate_series(s);
  n := coalesce(array_length(s.ts, 1), 0);
  IF n = 0 THEN RAISE EXCEPTION 'yunbao: invalid series_state (ts must be strictly increasing and match vals)'; END IF;
  SELECT jsonb_agg(jsonb_build_object('ts', yunbao_portable.yb_ts_utc(s.ts[i]), 'val', s.vals[i]) ORDER BY i)
  INTO pts_json
  FROM generate_series(1, n) AS i;
  RETURN jsonb_build_object(
    'type', 'series_state',
    'timezone', 'UTC',
    'v', s.v,
    'n', n,
    'first_ts', yunbao_portable.yb_ts_utc(s.ts[1]),
    'last_ts', yunbao_portable.yb_ts_utc(s.ts[n]),
    'span_seconds', (s.ts[n] - s.ts[1])::double precision / 1000000.0,
    'points', pts_json
  );
END $f$;

CREATE FUNCTION yunbao_portable.yb_r_explain(s yunbao_portable.yb_state_rec)
RETURNS jsonb LANGUAGE plpgsql STABLE STRICT PARALLEL SAFE AS $f$
DECLARE
  n int;
  pts_json jsonb;
BEGIN
  PERFORM yunbao_portable.yb_validate_state(s);
  n := array_length(s.ts, 1);
  SELECT jsonb_agg(jsonb_build_object('ts', yunbao_portable.yb_ts_utc(s.ts[i]), 'state', s.states[i]) ORDER BY i)
  INTO pts_json
  FROM generate_series(1, n) AS i;
  RETURN jsonb_build_object(
    'type', 'state_state',
    'timezone', 'UTC',
    'v', s.v,
    'n', n,
    'first_ts', yunbao_portable.yb_ts_utc(s.ts[1]),
    'last_ts', yunbao_portable.yb_ts_utc(s.ts[n]),
    'span_seconds', (s.ts[n] - s.ts[1])::double precision / 1000000.0,
    'points', pts_json
  );
END $f$;

-- time_bucket family (4 functions)
CREATE FUNCTION yunbao_portable.time_bucket_range(width interval, ts timestamptz, origin timestamptz DEFAULT NULL, tz text DEFAULT NULL)
RETURNS tstzrange LANGUAGE plpgsql STABLE PARALLEL SAFE AS $f$
DECLARE
  z text := coalesce(tz, current_setting('TimeZone'));
  m int; d int; tp interval; lo timestamp; o timestamp; md int; k int; s timestamp; oa timestamptz; sa timestamptz;
BEGIN
  IF width IS NULL OR ts IS NULL THEN RETURN NULL; END IF;
  IF NOT isfinite(ts) THEN RAISE EXCEPTION 'yunbao: time_bucket does not accept infinite timestamps'; END IF;
  m := (extract(year FROM width) * 12 + extract(month FROM width))::int;
  d := extract(day FROM width)::int;
  tp := width - make_interval(months => m, days => d);
  IF m <> 0 THEN
    IF d <> 0 OR tp <> interval '0' THEN
      RAISE EXCEPTION 'yunbao: time_bucket width cannot mix months/years with days or time (got %)', width;
    END IF;
    IF m < 0 THEN RAISE EXCEPTION 'yunbao: time_bucket width must be positive (got %)', width; END IF;
    lo := ts AT TIME ZONE z;
    o := coalesce(origin AT TIME ZONE z, timestamp '2000-01-01 00:00');
    md := (extract(year FROM lo)::int - extract(year FROM o)::int) * 12 + (extract(month FROM lo)::int - extract(month FROM o)::int);
    IF o + make_interval(months => md) > lo THEN md := md - 1; END IF;
    k := floor(md::numeric / m)::int * m;
    s := o + make_interval(months => k);
    RETURN tstzrange(s AT TIME ZONE z, (s + make_interval(months => m)) AT TIME ZONE z, '[)');
  ELSIF d <> 0 THEN
    IF d < 0 OR tp < interval '0' THEN RAISE EXCEPTION 'yunbao: time_bucket width must be positive (got %)', width; END IF;
    lo := ts AT TIME ZONE z;
    o := coalesce(origin AT TIME ZONE z, timestamp '2000-01-03 00:00');
    s := date_bin(width, lo, o);
    RETURN tstzrange(s AT TIME ZONE z, (s + width) AT TIME ZONE z, '[)');
  ELSE
    IF tp <= interval '0' THEN RAISE EXCEPTION 'yunbao: time_bucket width must be positive (got %)', width; END IF;
    oa := coalesce(origin, timestamp '2000-01-03 00:00' AT TIME ZONE z);
    sa := date_bin(width, ts, oa);
    RETURN tstzrange(sa, sa + width, '[)');
  END IF;
END $f$;

CREATE FUNCTION yunbao_portable.time_bucket(width interval, ts timestamptz, origin timestamptz DEFAULT NULL, tz text DEFAULT NULL)
RETURNS timestamptz LANGUAGE sql STABLE PARALLEL SAFE AS $f$
  SELECT lower(yunbao_portable.time_bucket_range(width, ts, origin, tz))
$f$;

-- In yunbao_portable, *_rs aliases delegate to the PL/pgSQL implementation.
CREATE FUNCTION yunbao_portable.time_bucket_range_rs(width interval, ts timestamptz, origin timestamptz DEFAULT NULL, tz text DEFAULT NULL)
RETURNS tstzrange LANGUAGE sql STABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.time_bucket_range(width, ts, origin, tz)
$f$;

CREATE FUNCTION yunbao_portable.time_bucket_rs(width interval, ts timestamptz, origin timestamptz DEFAULT NULL, tz text DEFAULT NULL)
RETURNS timestamptz LANGUAGE sql STABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.time_bucket(width, ts, origin, tz)
$f$;



-- ============================================================================
-- Public DOMAIN AS jsonb wrappers (wire-compatible with Rust yunbao)
-- ============================================================================

-- counter_state aggregate hooks & accessors
CREATE FUNCTION yunbao_portable.yb_counter_final(st yunbao_portable.yb_points_acc)
RETURNS yunbao_portable.counter_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_cs_pack(yunbao_portable.yb_r_counter_final(st))
$f$;
CREATE FUNCTION yunbao_portable.yb_counter_rollup_trans(st yunbao_portable.yb_rollup_acc, cs yunbao_portable.counter_state)
RETURNS yunbao_portable.yb_rollup_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_counter_rollup_trans(st, yunbao_portable.yb_cs_unpack(cs))
$f$;
CREATE FUNCTION yunbao_portable.yb_counter_rollup_trans2(st yunbao_portable.yb_rollup_acc, cs yunbao_portable.counter_state, on_overlap text, gap text)
RETURNS yunbao_portable.yb_rollup_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_counter_rollup_trans2(st, yunbao_portable.yb_cs_unpack(cs), on_overlap, gap)
$f$;
CREATE FUNCTION yunbao_portable.yb_counter_rollup_final(st yunbao_portable.yb_rollup_acc)
RETURNS yunbao_portable.counter_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_cs_pack(yunbao_portable.yb_r_counter_rollup_final(st))
$f$;

CREATE FUNCTION yunbao_portable.delta(cs yunbao_portable.counter_state) RETURNS double precision LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_delta(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.rate(cs yunbao_portable.counter_state) RETURNS double precision LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_rate(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.drops(cs yunbao_portable.counter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_drops(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.epoch_changes(cs yunbao_portable.counter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_epoch_changes(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.num_points(cs yunbao_portable.counter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_num_points(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.first_time(cs yunbao_portable.counter_state) RETURNS timestamptz LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_first_time(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.last_time(cs yunbao_portable.counter_state) RETURNS timestamptz LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_last_time(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.first_val(cs yunbao_portable.counter_state) RETURNS double precision LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_first_val(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.last_val(cs yunbao_portable.counter_state) RETURNS double precision LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_last_val(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.counter_policy(cs yunbao_portable.counter_state) RETURNS text LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_counter_policy(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.bucket_range(cs yunbao_portable.counter_state) RETURNS tstzrange LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_bucket_range(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.skipped_gaps(cs yunbao_portable.counter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_skipped_gaps(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.rollover_count(cs yunbao_portable.counter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_rollover_count(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.counter_from_arrays(ts timestamptz[], vals double precision[], policy text DEFAULT 'reset')
RETURNS yunbao_portable.counter_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_cs_pack(yunbao_portable.yb_r_counter_from_arrays(ts, vals, policy)) $f$;

-- icounter_state aggregate hooks & accessors
CREATE FUNCTION yunbao_portable.yb_icounter_final(st yunbao_portable.yb_ipoints_acc)
RETURNS yunbao_portable.icounter_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_ics_pack(yunbao_portable.yb_r_icounter_final(st))
$f$;
CREATE FUNCTION yunbao_portable.yb_icounter_rollup_trans(st yunbao_portable.yb_irollup_acc, cs yunbao_portable.icounter_state)
RETURNS yunbao_portable.yb_irollup_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_icounter_rollup_trans(st, yunbao_portable.yb_ics_unpack(cs))
$f$;
CREATE FUNCTION yunbao_portable.yb_icounter_rollup_trans2(st yunbao_portable.yb_irollup_acc, cs yunbao_portable.icounter_state, on_overlap text, gap text)
RETURNS yunbao_portable.yb_irollup_acc LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_icounter_rollup_trans2(st, yunbao_portable.yb_ics_unpack(cs), on_overlap, gap)
$f$;
CREATE FUNCTION yunbao_portable.yb_icounter_rollup_final(st yunbao_portable.yb_irollup_acc)
RETURNS yunbao_portable.icounter_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_ics_pack(yunbao_portable.yb_r_icounter_rollup_final(st))
$f$;

CREATE FUNCTION yunbao_portable.delta(cs yunbao_portable.icounter_state) RETURNS numeric LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_delta(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.rate(cs yunbao_portable.icounter_state) RETURNS double precision LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_rate(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.drops(cs yunbao_portable.icounter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_drops(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.epoch_changes(cs yunbao_portable.icounter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_epoch_changes(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.num_points(cs yunbao_portable.icounter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_num_points(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.first_time(cs yunbao_portable.icounter_state) RETURNS timestamptz LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_first_time(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.last_time(cs yunbao_portable.icounter_state) RETURNS timestamptz LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_last_time(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.first_val(cs yunbao_portable.icounter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_first_val(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.last_val(cs yunbao_portable.icounter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_last_val(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.counter_policy(cs yunbao_portable.icounter_state) RETURNS text LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_counter_policy(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.bucket_range(cs yunbao_portable.icounter_state) RETURNS tstzrange LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_bucket_range(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.skipped_gaps(cs yunbao_portable.icounter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_skipped_gaps(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.rollover_count(cs yunbao_portable.icounter_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_rollover_count(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.counter_from_arrays(ts timestamptz[], vals bigint[], policy text DEFAULT 'reset')
RETURNS yunbao_portable.icounter_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_ics_pack(yunbao_portable.yb_r_counter_from_arrays(ts, vals, policy)) $f$;
CREATE FUNCTION yunbao_portable.counter_from_arrays(ts timestamptz[], vals integer[], policy text DEFAULT 'reset')
RETURNS yunbao_portable.icounter_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_ics_pack(yunbao_portable.yb_r_counter_from_arrays(ts, vals, policy)) $f$;

-- counter_series_state hooks & analytics
CREATE FUNCTION yunbao_portable.yb_counter_series_final(st yunbao_portable.yb_points_acc)
RETURNS yunbao_portable.counter_series_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_cser_pack(yunbao_portable.yb_r_counter_series_final(st))
$f$;
CREATE FUNCTION yunbao_portable.snap_outliers(s yunbao_portable.counter_series_state) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_snap_outliers(yunbao_portable.yb_cser_unpack(s))
$f$;
CREATE FUNCTION yunbao_portable.bucket_usage(
  s yunbao_portable.counter_series_state, start timestamptz, stop timestamptz, width interval, max_gap interval DEFAULT NULL, on_gap text DEFAULT 'interpolate'
) RETURNS TABLE (bucket_start timestamptz, bucket_end timestamptz, usage double precision, readings bigint, max_span_seconds double precision, unknown_seconds double precision, rollover_count bigint, status text)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_bucket_usage(yunbao_portable.yb_cser_unpack(s), start, stop, width, max_gap, on_gap)
$f$;
CREATE FUNCTION yunbao_portable.bucket_demand(
  s yunbao_portable.counter_series_state, start timestamptz, stop timestamptz, width interval DEFAULT '15 minutes', max_gap interval DEFAULT NULL, on_gap text DEFAULT 'interpolate'
) RETURNS TABLE (bucket_start timestamptz, bucket_end timestamptz, demand double precision, status text)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_bucket_demand(yunbao_portable.yb_cser_unpack(s), start, stop, width, max_gap, on_gap)
$f$;
CREATE FUNCTION yunbao_portable.bucket_usage_ranges(
  s yunbao_portable.counter_series_state, buckets tstzrange[], max_gap interval DEFAULT NULL, on_gap text DEFAULT 'interpolate'
) RETURNS TABLE (idx int, bucket_start timestamptz, bucket_end timestamptz, usage double precision, readings bigint, max_span_seconds double precision, unknown_seconds double precision, rollover_count bigint, status text)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_bucket_usage_ranges(yunbao_portable.yb_cser_unpack(s), buckets, max_gap, on_gap)
$f$;
CREATE FUNCTION yunbao_portable.bucket_usage(
  s yunbao_portable.counter_series_state, buckets tstzrange[], max_gap interval DEFAULT NULL
) RETURNS TABLE (idx int, bucket_start timestamptz, bucket_end timestamptz, usage double precision, readings bigint, max_span_seconds double precision, unknown_seconds double precision, rollover_count bigint, status text)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_bucket_usage(yunbao_portable.yb_cser_unpack(s), buckets, max_gap)
$f$;

-- series_state hooks & analytics
CREATE FUNCTION yunbao_portable.yb_series_final(st yunbao_portable.yb_points_acc)
RETURNS yunbao_portable.series_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_ser_pack(yunbao_portable.yb_r_series_final(st))
$f$;
CREATE FUNCTION yunbao_portable.series_from_arrays(ts timestamptz[], vals double precision[])
RETURNS yunbao_portable.series_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_ser_pack(yunbao_portable.yb_r_series_from_arrays(ts, vals))
$f$;
CREATE FUNCTION yunbao_portable.resample(s yunbao_portable.series_state, start timestamptz, stop timestamptz, step interval, method text, max_stale interval)
RETURNS TABLE (ts timestamptz, value double precision) LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_resample(yunbao_portable.yb_ser_unpack(s), start, stop, step, method, max_stale)
$f$;
CREATE FUNCTION yunbao_portable.integral(s yunbao_portable.series_state, method text DEFAULT 'linear', max_gap interval DEFAULT NULL, unit interval DEFAULT '1 second')
RETURNS double precision LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_integral(yunbao_portable.yb_ser_unpack(s), method, max_gap, unit)
$f$;
CREATE FUNCTION yunbao_portable.time_weighted_avg(s yunbao_portable.series_state, method text DEFAULT 'linear', max_gap interval DEFAULT NULL)
RETURNS double precision LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_time_weighted_avg(yunbao_portable.yb_ser_unpack(s), method, max_gap)
$f$;
CREATE FUNCTION yunbao_portable.bucket_integral(s yunbao_portable.series_state, start timestamptz, stop timestamptz, width interval, method text DEFAULT 'linear', max_gap interval DEFAULT NULL, unit interval DEFAULT '1 second')
RETURNS TABLE (bucket_start timestamptz, bucket_end timestamptz, integral double precision, covered_seconds double precision, gap_seconds double precision, readings bigint, status text)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_bucket_integral(yunbao_portable.yb_ser_unpack(s), start, stop, width, method, max_gap, unit)
$f$;
CREATE FUNCTION yunbao_portable.time_in_range(s yunbao_portable.series_state, lower double precision DEFAULT NULL, upper double precision DEFAULT NULL, method text DEFAULT 'linear', max_gap interval DEFAULT NULL, unit interval DEFAULT '1 second')
RETURNS double precision LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_time_in_range(yunbao_portable.yb_ser_unpack(s), lower, upper, method, max_gap, unit)
$f$;
CREATE FUNCTION yunbao_portable.bucket_time_in_range(s yunbao_portable.series_state, start timestamptz, stop timestamptz, width interval, lower double precision DEFAULT NULL, upper double precision DEFAULT NULL, method text DEFAULT 'linear', max_gap interval DEFAULT NULL, unit interval DEFAULT '1 second')
RETURNS TABLE (bucket_start timestamptz, bucket_end timestamptz, duration double precision, covered_seconds double precision, gap_seconds double precision, readings bigint, status text)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_bucket_time_in_range(yunbao_portable.yb_ser_unpack(s), start, stop, width, lower, upper, method, max_gap, unit)
$f$;
CREATE FUNCTION yunbao_portable.value_at(s yunbao_portable.series_state, at timestamptz, method text DEFAULT 'locf', max_gap interval DEFAULT NULL)
RETURNS double precision LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_value_at(yunbao_portable.yb_ser_unpack(s), at, method, max_gap)
$f$;
CREATE FUNCTION yunbao_portable.values_at(s yunbao_portable.series_state, ats timestamptz[], method text DEFAULT 'locf', max_gap interval DEFAULT NULL)
RETURNS TABLE (ts timestamptz, val double precision) LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_values_at(yunbao_portable.yb_ser_unpack(s), ats, method, max_gap)
$f$;
CREATE FUNCTION yunbao_portable.linear_trend(s yunbao_portable.series_state, unit interval DEFAULT '1 second')
RETURNS TABLE (slope double precision, intercept double precision, r2 double precision, n bigint, origin_ts timestamptz)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_linear_trend(yunbao_portable.yb_ser_unpack(s), unit)
$f$;
CREATE FUNCTION yunbao_portable.predict_at(s yunbao_portable.series_state, target_ts timestamptz)
RETURNS double precision LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_predict_at(yunbao_portable.yb_ser_unpack(s), target_ts)
$f$;
CREATE FUNCTION yunbao_portable.lttb(s yunbao_portable.series_state, target_points integer)
RETURNS TABLE (ts timestamptz, val double precision) LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_lttb(yunbao_portable.yb_ser_unpack(s), target_points)
$f$;
CREATE FUNCTION yunbao_portable.bucket_ohlc(s yunbao_portable.series_state, start timestamptz, stop timestamptz, width interval)
RETURNS TABLE (bucket_start timestamptz, bucket_end timestamptz, open double precision, high double precision, low double precision, close double precision, readings bigint, status text)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_bucket_ohlc(yunbao_portable.yb_ser_unpack(s), start, stop, width)
$f$;
CREATE FUNCTION yunbao_portable.time_weighted_stats(s yunbao_portable.series_state, method text DEFAULT 'linear', max_gap interval DEFAULT NULL)
RETURNS TABLE (twa double precision, stddev double precision, min_val double precision, max_val double precision, open_val double precision, close_val double precision, covered_seconds double precision, gap_seconds double precision, readings bigint)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_time_weighted_stats(yunbao_portable.yb_ser_unpack(s), method, max_gap)
$f$;

-- state_state hooks & analytics
CREATE FUNCTION yunbao_portable.yb_state_final(st yunbao_portable.yb_state_acc)
RETURNS yunbao_portable.state_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_st_pack(yunbao_portable.yb_r_state_final(st))
$f$;
CREATE FUNCTION yunbao_portable.state_from_arrays(ts timestamptz[], states text[])
RETURNS yunbao_portable.state_state LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_st_pack(yunbao_portable.yb_r_state_from_arrays(ts, states))
$f$;
CREATE FUNCTION yunbao_portable.state_duration(s yunbao_portable.state_state, max_gap interval DEFAULT NULL, unit interval DEFAULT '1 second')
RETURNS TABLE (state text, is_unknown boolean, duration double precision, pct double precision, segments bigint)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_state_duration(yunbao_portable.yb_st_unpack(s), max_gap, unit)
$f$;
CREATE FUNCTION yunbao_portable.bucket_state_duration(s yunbao_portable.state_state, start timestamptz, stop timestamptz, width interval, max_gap interval DEFAULT NULL, unit interval DEFAULT '1 second')
RETURNS TABLE (bucket_start timestamptz, bucket_end timestamptz, state text, is_unknown boolean, duration double precision, covered_seconds double precision, unknown_seconds double precision, readings bigint, status text)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_bucket_state_duration(yunbao_portable.yb_st_unpack(s), start, stop, width, max_gap, unit)
$f$;
CREATE FUNCTION yunbao_portable.state_at(s yunbao_portable.state_state, at timestamptz, max_gap interval DEFAULT NULL)
RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT yunbao_portable.yb_r_state_at(yunbao_portable.yb_st_unpack(s), at, max_gap)
$f$;
CREATE FUNCTION yunbao_portable.state_episodes(s yunbao_portable.state_state, max_gap interval DEFAULT NULL, unit interval DEFAULT '1 second')
RETURNS TABLE (state text, is_unknown boolean, start_ts timestamptz, end_ts timestamptz, duration double precision, readings bigint)
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$
  SELECT * FROM yunbao_portable.yb_r_state_episodes(yunbao_portable.yb_st_unpack(s), max_gap, unit)
$f$;

-- explain (5 overloads)
CREATE FUNCTION yunbao_portable.explain(cs yunbao_portable.counter_state) RETURNS jsonb LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_explain(yunbao_portable.yb_cs_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.explain(cs yunbao_portable.icounter_state) RETURNS jsonb LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_explain(yunbao_portable.yb_ics_unpack(cs)) $f$;
CREATE FUNCTION yunbao_portable.explain(s yunbao_portable.counter_series_state) RETURNS jsonb LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_explain(yunbao_portable.yb_cser_unpack(s)) $f$;
CREATE FUNCTION yunbao_portable.explain(s yunbao_portable.series_state) RETURNS jsonb LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_explain(yunbao_portable.yb_ser_unpack(s)) $f$;
CREATE FUNCTION yunbao_portable.explain(s yunbao_portable.state_state) RETURNS jsonb LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT yunbao_portable.yb_r_explain(yunbao_portable.yb_st_unpack(s)) $f$;

-- ============================================================================
-- Part 8: All 29 CREATE AGGREGATE statements
-- ============================================================================

-- counter_agg (float8, 5 overloads)
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value double precision) (
  SFUNC = yunbao_portable.yb_points_trans, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_counter_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value double precision, policy text) (
  SFUNC = yunbao_portable.yb_counter_trans_p, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_counter_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value double precision, policy text, epoch bigint) (
  SFUNC = yunbao_portable.yb_counter_trans_pe, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_counter_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value double precision, policy text, epoch bigint, bucket tstzrange) (
  SFUNC = yunbao_portable.yb_counter_trans_peb, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_counter_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(
  ts timestamptz, value double precision, policy text, epoch bigint, bucket tstzrange,
  rollover_max double precision, rollover_step double precision, rollover_near_max double precision, rollover_near_zero double precision
) (
  SFUNC = yunbao_portable.yb_counter_trans_roll, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_counter_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);

-- rollup(counter_state, 2 overloads)
CREATE AGGREGATE yunbao_portable.rollup(yunbao_portable.counter_state) (
  SFUNC = yunbao_portable.yb_counter_rollup_trans, STYPE = yunbao_portable.yb_rollup_acc,
  FINALFUNC = yunbao_portable.yb_counter_rollup_final, COMBINEFUNC = yunbao_portable.yb_counter_rollup_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.rollup(yunbao_portable.counter_state, on_overlap text, gap text) (
  SFUNC = yunbao_portable.yb_counter_rollup_trans2, STYPE = yunbao_portable.yb_rollup_acc,
  FINALFUNC = yunbao_portable.yb_counter_rollup_final, COMBINEFUNC = yunbao_portable.yb_counter_rollup_combine, PARALLEL = SAFE
);

-- counter_agg (bigint, 5 overloads)
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value bigint) (
  SFUNC = yunbao_portable.yb_icounter_trans, STYPE = yunbao_portable.yb_ipoints_acc,
  FINALFUNC = yunbao_portable.yb_icounter_final, COMBINEFUNC = yunbao_portable.yb_icounter_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value bigint, policy text) (
  SFUNC = yunbao_portable.yb_icounter_trans_p, STYPE = yunbao_portable.yb_ipoints_acc,
  FINALFUNC = yunbao_portable.yb_icounter_final, COMBINEFUNC = yunbao_portable.yb_icounter_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value bigint, policy text, epoch bigint) (
  SFUNC = yunbao_portable.yb_icounter_trans_pe, STYPE = yunbao_portable.yb_ipoints_acc,
  FINALFUNC = yunbao_portable.yb_icounter_final, COMBINEFUNC = yunbao_portable.yb_icounter_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value bigint, policy text, epoch bigint, bucket tstzrange) (
  SFUNC = yunbao_portable.yb_icounter_trans_peb, STYPE = yunbao_portable.yb_ipoints_acc,
  FINALFUNC = yunbao_portable.yb_icounter_final, COMBINEFUNC = yunbao_portable.yb_icounter_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(
  ts timestamptz, value bigint, policy text, epoch bigint, bucket tstzrange,
  rollover_max bigint, rollover_step bigint, rollover_near_max bigint, rollover_near_zero bigint
) (
  SFUNC = yunbao_portable.yb_icounter_trans_roll, STYPE = yunbao_portable.yb_ipoints_acc,
  FINALFUNC = yunbao_portable.yb_icounter_final, COMBINEFUNC = yunbao_portable.yb_icounter_combine, PARALLEL = SAFE
);

-- counter_agg (integer, 4 overloads)
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value integer) (
  SFUNC = yunbao_portable.yb_i4counter_trans, STYPE = yunbao_portable.yb_ipoints_acc,
  FINALFUNC = yunbao_portable.yb_icounter_final, COMBINEFUNC = yunbao_portable.yb_icounter_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value integer, policy text) (
  SFUNC = yunbao_portable.yb_i4counter_trans_p, STYPE = yunbao_portable.yb_ipoints_acc,
  FINALFUNC = yunbao_portable.yb_icounter_final, COMBINEFUNC = yunbao_portable.yb_icounter_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value integer, policy text, epoch bigint) (
  SFUNC = yunbao_portable.yb_i4counter_trans_pe, STYPE = yunbao_portable.yb_ipoints_acc,
  FINALFUNC = yunbao_portable.yb_icounter_final, COMBINEFUNC = yunbao_portable.yb_icounter_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_agg(ts timestamptz, value integer, policy text, epoch bigint, bucket tstzrange) (
  SFUNC = yunbao_portable.yb_i4counter_trans_peb, STYPE = yunbao_portable.yb_ipoints_acc,
  FINALFUNC = yunbao_portable.yb_icounter_final, COMBINEFUNC = yunbao_portable.yb_icounter_combine, PARALLEL = SAFE
);

-- rollup(icounter_state, 2 overloads)
CREATE AGGREGATE yunbao_portable.rollup(yunbao_portable.icounter_state) (
  SFUNC = yunbao_portable.yb_icounter_rollup_trans, STYPE = yunbao_portable.yb_irollup_acc,
  FINALFUNC = yunbao_portable.yb_icounter_rollup_final, COMBINEFUNC = yunbao_portable.yb_icounter_rollup_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.rollup(yunbao_portable.icounter_state, on_overlap text, gap text) (
  SFUNC = yunbao_portable.yb_icounter_rollup_trans2, STYPE = yunbao_portable.yb_irollup_acc,
  FINALFUNC = yunbao_portable.yb_icounter_rollup_final, COMBINEFUNC = yunbao_portable.yb_icounter_rollup_combine, PARALLEL = SAFE
);

-- series_agg, state_agg
CREATE AGGREGATE yunbao_portable.series_agg(ts timestamptz, value double precision) (
  SFUNC = yunbao_portable.yb_points_trans, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_series_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.state_agg(ts timestamptz, state text) (
  SFUNC = yunbao_portable.yb_state_trans, STYPE = yunbao_portable.yb_state_acc,
  FINALFUNC = yunbao_portable.yb_state_final, COMBINEFUNC = yunbao_portable.yb_state_combine, PARALLEL = SAFE
);

-- quality_agg (2 overloads)
CREATE AGGREGATE yunbao_portable.quality_agg(ts timestamptz, value double precision, max_gap interval, spike_threshold double precision) (
  SFUNC = yunbao_portable.yb_quality_trans, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_quality_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.quality_agg(ts timestamptz, value double precision, max_gap interval, spike_threshold double precision, spike_mode text) (
  SFUNC = yunbao_portable.yb_quality_trans_m, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_quality_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);

-- arg_max / arg_min (polymorphic)
CREATE AGGREGATE yunbao_portable.arg_max(arg anyelement, val anycompatible) (
  SFUNC = yunbao_portable.yb_arg_max_trans, STYPE = yunbao_portable.yb_arg_acc,
  FINALFUNC = yunbao_portable.yb_arg_final, FINALFUNC_EXTRA,
  COMBINEFUNC = yunbao_portable.yb_arg_max_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.arg_min(arg anyelement, val anycompatible) (
  SFUNC = yunbao_portable.yb_arg_min_trans, STYPE = yunbao_portable.yb_arg_acc,
  FINALFUNC = yunbao_portable.yb_arg_final, FINALFUNC_EXTRA,
  COMBINEFUNC = yunbao_portable.yb_arg_min_combine, PARALLEL = SAFE
);

-- counter_series_agg (5 overloads)
CREATE AGGREGATE yunbao_portable.counter_series_agg(ts timestamptz, value double precision) (
  SFUNC = yunbao_portable.yb_points_trans, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_counter_series_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_series_agg(ts timestamptz, value double precision, policy text) (
  SFUNC = yunbao_portable.yb_counter_trans_p, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_counter_series_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_series_agg(ts timestamptz, value double precision, policy text, epoch bigint) (
  SFUNC = yunbao_portable.yb_counter_trans_pe, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_counter_series_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_series_agg(ts timestamptz, value double precision, policy text, epoch bigint, snap interval, snap_tolerance interval) (
  SFUNC = yunbao_portable.yb_counter_series_trans_snap, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_counter_series_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);
CREATE AGGREGATE yunbao_portable.counter_series_agg(
  ts timestamptz, value double precision, policy text, epoch bigint, snap interval, snap_tolerance interval,
  rollover_max double precision, rollover_step double precision, rollover_near_max double precision, rollover_near_zero double precision
) (
  SFUNC = yunbao_portable.yb_counter_series_trans_roll, STYPE = yunbao_portable.yb_points_acc,
  FINALFUNC = yunbao_portable.yb_counter_series_final, COMBINEFUNC = yunbao_portable.yb_points_combine, PARALLEL = SAFE
);

COMMIT;
