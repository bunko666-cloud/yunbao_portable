# Changelog

## 0.1.0 (2026-12-18)

- Initial pure SQL + PL/pgSQL portable release matching `yunbao` v0.4.0 public API:
  - 5 JSON wire-compatible state types (`counter_state`, `icounter_state`, `series_state`, `state_state`, `counter_series_state`)
  - 29 `PARALLEL = SAFE` aggregates
  - 63 public functions (51 distinct public names, 92 total overloads)
- Verified across PostgreSQL 14–19 in all three install modes (`install_plain.sql`, filesystem `CREATE EXTENSION`, `pg_tle` 1.5.3): 69/69 Python/NumPy oracle cases + 21/21 end-to-end scenarios (`S01`–`S21`) on all 18 combinations, and 70/70 3-way (Python/NumPy vs Rust `yunbao` 0.4.0 vs `yunbao_portable` 0.1.0) on PostgreSQL 19.0.
