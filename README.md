# yunbao_portable (雲豹可攜版)

[![PostgreSQL 14-19 tests](https://github.com/bunko666-cloud/yunbao_portable/actions/workflows/test.yml/badge.svg)](https://github.com/bunko666-cloud/yunbao_portable/actions/workflows/test.yml)

Pure SQL + PL/pgSQL portable edition of [yunbao (雲豹)](https://github.com/bunko666-cloud/yunbao) v0.4.0 — time-series aggregates, cumulative counters, resampling, state duration accounting, and timezone-aware `time_bucket` for PostgreSQL 14–19.

Designed for managed PostgreSQL services (**Amazon RDS**, **Aurora**, **Google Cloud SQL**, **Azure Database for PostgreSQL**, **Supabase**, **Neon**) where native C/Rust `.so` extensions cannot be uploaded. Zero external dependencies: only stock PostgreSQL `LANGUAGE sql` and `LANGUAGE plpgsql`.

## What Is Included (100% Public API Parity with yunbao 0.4.0)

- **5 custom state types** (JSON wire-compatible with Rust `yunbao`): `counter_state`, `icounter_state`, `series_state`, `state_state`, `counter_series_state`
- **29 aggregates** (all `PARALLEL = SAFE`): `counter_agg` (float8 / bigint / integer, with reset/ignore policy, epoch, bucket, rollover), `rollup`, `counter_series_agg` (with snap & rollover), `series_agg`, `state_agg`, `quality_agg`, `arg_max`, `arg_min`
- **63 public functions** (51 distinct public names, 92 total overloads):
  - Counter accessors & array builders: `delta`, `rate`, `drops`, `epoch_changes`, `num_points`, `first_time`, `last_time`, `first_val`, `last_val`, `counter_policy`, `bucket_range`, `skipped_gaps`, `rollover_count`, `counter_from_arrays`
  - Bucketed counter usage & demand: `bucket_usage`, `bucket_usage_ranges`, `bucket_demand`, `snap_outliers`
  - Continuous gauge series analytics: `resample`, `integral`, `time_weighted_avg`, `bucket_integral`, `time_in_range`, `bucket_time_in_range`, `series_from_arrays`, `value_at`, `values_at`, `linear_trend`, `predict_at`, `lttb`, `bucket_ohlc`, `time_weighted_stats`
  - Discrete state analytics: `state_duration`, `bucket_state_duration`, `state_from_arrays`, `state_at`, `state_episodes`
  - Diagnostics & bucketing: `explain` (5 overloads, UTC `jsonb`), `time_bucket`, `time_bucket_range`, `time_bucket_rs`, `time_bucket_range_rs`, `yunbao_version`

## Installation (Three Ways)

### 1. Plain SQL (no superuser, works on any managed PostgreSQL)

```bash
psql -X -d YOURDB -f install_plain.sql
```

Creates schema `yunbao_portable` and installs all types, functions, and aggregates directly. Remove with `psql -X -d YOURDB -f uninstall_plain.sql`.

### 2. `pg_tle` (Amazon RDS / Aurora Trusted Language Extensions)

```bash
psql -X -d YOURDB -f pgtle_install_yunbao_portable.sql
psql -X -d YOURDB -c "CREATE SCHEMA yunbao_portable; CREATE EXTENSION yunbao_portable SCHEMA yunbao_portable;"
```

### 3. Standard Filesystem `CREATE EXTENSION`

Copy `yunbao_portable.control` and `yunbao_portable--0.1.0.sql` to `$(pg_config --sharedir)/extension/`, then:

```sql
CREATE SCHEMA yunbao_portable;
CREATE EXTENSION yunbao_portable SCHEMA yunbao_portable;
```

## Quick Example

```sql
WITH readings(ts, kwh) AS (
  VALUES
    ('2026-12-01 00:00+08'::timestamptz, 100.0::float8),
    ('2026-12-01 00:15+08', 102.5),
    ('2026-12-01 00:30+08', 106.0)
)
SELECT
  yunbao_portable.delta(yunbao_portable.counter_agg(ts, kwh)) AS total_kwh,
  yunbao_portable.explain(yunbao_portable.counter_agg(ts, kwh))->>'timezone' AS tz
FROM readings;
```

## Documented Differences vs Rust `yunbao` 0.4.0

1. **State types (`DOMAIN` over `jsonb` / `json`)**: Because `pg_tle` disallows C base types, `counter_state`, `series_state`, `state_state`, and `counter_series_state` are `DOMAIN AS jsonb`, and `icounter_state` is `DOMAIN AS json` (distinct base type so `rollup(counter_state, unknown, unknown)` and `rollup(icounter_state, unknown, unknown)` resolve unambiguously). All five types remain scalar in PL/pgSQL `SELECT ... INTO` and **JSON wire-compatible** with Rust `yunbao`.
2. **Exact integer counter arithmetic**: `icounter_state.delta` uses PostgreSQL `numeric` instead of Rust `i128`. Both produce exact integer results with zero float8 rounding across 64-bit and 128-bit counter ranges, and `delta(icounter_state)` returns `numeric` in both editions.
3. **`time_bucket_rs` / `time_bucket_range_rs`**: Delegate to the pure PL/pgSQL `time_bucket` / `time_bucket_range` functions (which are already the primary implementation in Rust `yunbao`).
4. **`arg_max` / `arg_min`**: Pure PL/pgSQL polymorphic aggregates (`anyelement, anycompatible`) using `FINALFUNC_EXTRA` and typed dynamic comparison (`EXECUTE format(...)`), preserving tie-breaking (smaller `arg` wins) and NULL-ignoring semantics.
5. **Version & error SQLSTATE**: `yunbao_version()` returns `'0.1.0'`. Validation errors raise PL/pgSQL `P0001` (`raise_exception`) instead of Rust pgrx `XX000`.

## Verification

- **PostgreSQL 14–19 × 3 install modes (18 combinations)**: tested in CI on PG 14, 15, 16, 17, 18, and 19 with plain SQL, filesystem `CREATE EXTENSION`, and `pg_tle` 1.5.3.
- **Differential oracle**: 69/69 Python/NumPy cases pass on every PG 14–19 × 3 modes (70/70 3-way Python/NumPy vs Rust `yunbao` 0.4.0 vs `yunbao_portable` 0.1.0 on PG 19.0, including 100% public catalog audit and bidirectional JSON wire-compatibility).
- **End-to-end scenarios**: all 21 scenarios (`S01`–`S21`) pass unmodified across all 18 combinations.

## License

PostgreSQL License (see [LICENSE](LICENSE)).
