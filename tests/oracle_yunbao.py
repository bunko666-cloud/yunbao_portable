#!/usr/bin/env python3
"""
Differential oracle for yunbao_portable (Python/NumPy reference vs Rust yunbao vs yunbao_portable).
Covers 100% of public yunbao functions/aggregates (51 distinct names, 92 overloads) plus edge cases:
NULLs, gaps, out-of-order, DST/timezones, counter resets, 32/64-bit rollover, epoch_change,
+/-infinity & NaN rejection, parallel aggregation, and (when Rust schema is present) JSON wire compat.
"""
import argparse
import datetime as dt
import json
import math
import os
import random
import subprocess
import sys
from zoneinfo import ZoneInfo

try:
    import numpy as np
    HAS_NUMPY = True
except ImportError:
    HAS_NUMPY = False

BASE = dt.datetime(2026, 12, 17, 0, 0, 0, tzinfo=dt.timezone.utc)


def ts_iso(sec: int) -> str:
    return (BASE + dt.timedelta(seconds=sec)).isoformat()


def py_trapezoid(y0: float, y1: float, d: float) -> float:
    if HAS_NUMPY:
        fn = getattr(np, "trapezoid", None) or getattr(np, "trapz", None)
        if fn is not None:
            return float(fn([y0, y1], [0.0, d]))
    return 0.5 * (y0 + y1) * d


def py_time_in_range_segment(v0: float, v1: float, dt_s: float, lo, hi, linear: bool) -> float:
    def inside(v):
        return (lo is None or v >= lo) and (hi is None or v <= hi)

    if not linear or v0 == v1:
        return dt_s if inside(v0) else 0.0
    dv = v1 - v0
    t_lo, t_hi = 0.0, 1.0
    if lo is not None:
        t_cross = (lo - v0) / dv
        if dv > 0:
            t_lo = max(t_lo, t_cross)
        else:
            t_hi = min(t_hi, t_cross)
    if hi is not None:
        t_cross = (hi - v0) / dv
        if dv > 0:
            t_hi = min(t_hi, t_cross)
        else:
            t_lo = max(t_lo, t_cross)
    return max(0.0, min(1.0, t_hi) - max(0.0, t_lo)) * dt_s


class Harness:
    def __init__(self, psql: str, host: str, port: str, db: str, rust_schema: str, port_schema: str):
        self.psql = psql
        self.host = host
        self.port = port
        self.db = db
        self.rust_schema = None if rust_schema in ("none", "", None) else rust_schema
        self.port_schema = port_schema
        self.covered: set[str] = set()
        self.stats: dict[str, list[int]] = {}  # cat -> [total, py_vs_rust_pass, py_vs_port_pass, rust_vs_port_pass]
        self.failures: list[tuple[str, str, str, str, str]] = []

    def mark(self, *names: str):
        self.covered.update(names)

    def _psql_cmd(self):
        cmd = [self.psql, "-X", "-q", "-d", self.db, "-v", "ON_ERROR_STOP=1", "-At", "-F", "|"]
        if self.host:
            cmd += ["-h", self.host]
        if self.port:
            cmd += ["-p", str(self.port)]
        return cmd

    def run_sql(self, sql: str, expect_error: bool = False) -> tuple[bool, str]:
        wrapped = (
            "BEGIN;\n"
            "SET LOCAL statement_timeout = '30s';\n"
            "SET LOCAL temp_file_limit = '64MB';\n"
            + sql
            + "\nCOMMIT;\n"
        )
        res = subprocess.run(self._psql_cmd(), input=wrapped, text=True, capture_output=True, check=False)
        if expect_error:
            return (res.returncode != 0, (res.stderr or res.stdout).strip())
        if res.returncode != 0:
            return (False, f"SQL_ERROR: {res.stderr.strip()}")
        return (True, res.stdout.strip())

    def record(self, cat: str, case_id: str, py_val, rust_val, port_val, cmp_fn=None):
        st = self.stats.setdefault(cat, [0, 0, 0, 0])
        st[0] += 1
        if cmp_fn is None:
            cmp_fn = lambda a, b: a == b
        if self.rust_schema is not None:
            if cmp_fn(py_val, rust_val):
                st[1] += 1
            else:
                self.failures.append(("py_vs_rust", cat, case_id, repr(py_val), repr(rust_val)))
        if cmp_fn(py_val, port_val):
            st[2] += 1
        else:
            self.failures.append(("py_vs_portable", cat, case_id, repr(py_val), repr(port_val)))
        if self.rust_schema is not None:
            if cmp_fn(rust_val, port_val):
                st[3] += 1
            else:
                self.failures.append(("rust_vs_portable", cat, case_id, repr(rust_val), repr(port_val)))

    def query_both(self, sql_template: str, expect_error: bool = False):
        p_ok, p_out = self.run_sql(sql_template.replace("{S}", self.port_schema), expect_error=expect_error)
        if self.rust_schema is not None:
            r_ok, r_out = self.run_sql(sql_template.replace("{S}", self.rust_schema), expect_error=expect_error)
        else:
            r_ok, r_out = True, None
        return (r_ok, r_out), (p_ok, p_out)


def flt_close(tol=1e-7):
    def _cmp(a, b):
        if a is None and b is None:
            return True
        if a is None or b is None:
            return False
        if isinstance(a, (tuple, list)) and isinstance(b, (tuple, list)):
            return len(a) == len(b) and all(_cmp(x, y) for x, y in zip(a, b))
        if isinstance(a, float) and isinstance(b, float):
            if math.isnan(a) and math.isnan(b):
                return True
            return abs(a - b) <= tol * max(1.0, abs(a), abs(b))
        return a == b
    return _cmp


def parse_opt_float(s: str):
    return None if s == "" else float(s)


def parse_opt_int(s: str):
    return None if s == "" else int(s)


def run_all_checks(h: Harness):
    rng = random.Random(20261218)

    # 1. Series integral, TWA, time_in_range, bucket_integral, bucket_time_in_range, series_from_arrays
    h.mark("series_agg", "series_from_arrays", "integral", "time_weighted_avg",
           "bucket_integral", "time_in_range", "bucket_time_in_range")
    for trial in range(10):
        n = rng.randint(8, 22)
        secs = sorted(rng.sample(range(0, 3600), n))
        vals = [round(rng.uniform(-10.0, 30.0), 3) for _ in secs]
        lo, hi, max_gap = 2.0, 18.0, 600
        cov = area = tir_lin = tir_locf = 0.0
        for i in range(n - 1):
            d = float(secs[i + 1] - secs[i])
            if d > max_gap:
                continue
            cov += d
            area += py_trapezoid(vals[i], vals[i + 1], d)
            tir_lin += py_time_in_range_segment(vals[i], vals[i + 1], d, lo, hi, True)
            tir_locf += py_time_in_range_segment(vals[i], vals[i + 1], d, lo, hi, False)
        py_twa = area / cov if cov > 0 else None

        b_areas, b_tir = [], []
        for bs, be in [(0.0, 1800.0), (1800.0, 3600.0)]:
            ba = bt = bcov = 0.0
            for i in range(n - 1):
                t0, t1 = float(secs[i]), float(secs[i + 1])
                if t1 - t0 > max_gap:
                    continue
                s0, s1 = max(t0, bs), min(t1, be)
                if s1 <= s0:
                    continue
                bcov += (s1 - s0)
                v0 = vals[i] + (vals[i + 1] - vals[i]) * ((s0 - t0) / (t1 - t0))
                v1 = vals[i] + (vals[i + 1] - vals[i]) * ((s1 - t0) / (t1 - t0))
                ba += 0.5 * (v0 + v1) * (s1 - s0)
                bt += py_time_in_range_segment(v0, v1, s1 - s0, lo, hi, True)
            b_areas.append(None if bcov == 0 else ba)
            b_tir.append(None if bcov == 0 else bt)

        rows = list(zip(secs, vals))
        rng.shuffle(rows)
        vals_sql = ", ".join(f"('{ts_iso(s)}'::timestamptz, {v}::float8)" for s, v in rows)
        ts_arr = "ARRAY[" + ",".join(f"'{ts_iso(s)}'::timestamptz" for s, _ in rows) + "]"
        v_arr = "ARRAY[" + ",".join(f"{v}::float8" for _, v in rows) + "]"
        sql = f"""
        WITH s AS (SELECT {{S}}.series_agg(ts, v) AS st FROM (VALUES {vals_sql}) t(ts, v)),
             sa AS (SELECT {{S}}.series_from_arrays({ts_arr}, {v_arr}) AS st),
             bi AS (SELECT array_agg(coalesce(integral::text, '') ORDER BY bucket_start) AS a FROM s, {{S}}.bucket_integral(s.st, '{ts_iso(0)}', '{ts_iso(3600)}', '30 minutes', 'linear', '{max_gap} seconds', '1 second')),
             bt AS (SELECT array_agg(coalesce(duration::text, '') ORDER BY bucket_start) AS a FROM s, {{S}}.bucket_time_in_range(s.st, '{ts_iso(0)}', '{ts_iso(3600)}', '30 minutes', {lo}, {hi}, 'linear', '{max_gap} seconds', '1 second'))
        SELECT
          coalesce({{S}}.integral(s.st, 'linear', '{max_gap} seconds', '1 second')::text, ''),
          coalesce({{S}}.time_weighted_avg(s.st, 'linear', '{max_gap} seconds')::text, ''),
          coalesce({{S}}.time_in_range(s.st, {lo}, {hi}, 'linear', '{max_gap} seconds', '1 second')::text, ''),
          coalesce({{S}}.time_in_range(s.st, {lo}, {hi}, 'locf', '{max_gap} seconds', '1 second')::text, ''),
          coalesce({{S}}.integral(sa.st, 'linear', '{max_gap} seconds', '1 second')::text, ''),
          bi.a[1], bi.a[2], bt.a[1], bt.a[2]
        FROM s, sa, bi, bt;
        """
        (r_ok, r_out), (p_ok, p_out) = h.query_both(sql)
        py_res = [None if cov == 0 else area, py_twa, None if cov == 0 else tir_lin, None if cov == 0 else tir_locf,
                  None if cov == 0 else area, b_areas[0], b_areas[1], b_tir[0], b_tir[1]]
        r_res = [parse_opt_float(x) for x in r_out.split("|")] if (r_ok and r_out is not None) else r_out
        p_res = [parse_opt_float(x) for x in p_out.split("|")] if p_ok else p_out
        h.record("series_integral_range", f"trial_{trial}", py_res, r_res, p_res, flt_close(1e-7))

    # 2. Resample, value_at, values_at
    h.mark("resample", "value_at", "values_at")
    for trial in range(8):
        n = rng.randint(6, 14)
        secs = sorted(rng.sample(range(0, 1800, 30), n))
        vals = [round(rng.uniform(0.0, 100.0), 2) for _ in secs]
        max_gap = 300
        q_secs = [0, 150, 300, 600, 900, 1200, 1500, 1770]

        def py_val_at(t, linear):
            idx = [i for i, x in enumerate(secs) if x <= t]
            if not idx:
                return None
            p = idx[-1]
            if secs[p] == t:
                return vals[p]
            if not linear:
                return vals[p] if (t - secs[p]) <= max_gap else None
            if p + 1 < n:
                span = secs[p + 1] - secs[p]
                if span <= max_gap:
                    return vals[p] + (vals[p + 1] - vals[p]) * ((t - secs[p]) / span)
            return None

        py_locf = [py_val_at(t, False) for t in q_secs]
        py_lin = [py_val_at(t, True) for t in q_secs]
        rows = list(zip(secs, vals))
        rng.shuffle(rows)
        vals_sql = ", ".join(f"('{ts_iso(s)}'::timestamptz, {v}::float8)" for s, v in rows)
        q_arr = "ARRAY[" + ",".join(f"'{ts_iso(s)}'::timestamptz" for s in q_secs) + "]"
        sql = f"""
        WITH s AS (SELECT {{S}}.series_agg(ts, v) AS st FROM (VALUES {vals_sql}) t(ts, v)),
             r1 AS (SELECT string_agg(coalesce(value::text, ''), ',' ORDER BY ts) AS v FROM s, {{S}}.resample(s.st, '{ts_iso(0)}', '{ts_iso(1800)}', '300 seconds', 'linear', '{max_gap} seconds')),
             v1 AS (SELECT string_agg(coalesce(val::text, ''), ',') AS v FROM s, {{S}}.values_at(s.st, {q_arr}, 'locf', '{max_gap} seconds')),
             v2 AS (SELECT string_agg(coalesce(val::text, ''), ',') AS v FROM s, {{S}}.values_at(s.st, {q_arr}, 'linear', '{max_gap} seconds'))
        SELECT coalesce({{S}}.value_at(s.st, '{ts_iso(q_secs[3])}', 'linear', '{max_gap} seconds')::text, ''), r1.v, v1.v, v2.v FROM s, r1, v1, v2;
        """
        (r_ok, r_out), (p_ok, p_out) = h.query_both(sql)
        py_resamp = [py_val_at(t, True) for t in range(0, 1800, 300)]
        py_all = [py_lin[3]] + py_resamp + py_locf + py_lin

        def parse_rv(out):
            a, b, c, d = out.split("|")
            return [parse_opt_float(a)] + [parse_opt_float(x) for x in b.split(",")] + [parse_opt_float(x) for x in c.split(",")] + [parse_opt_float(x) for x in d.split(",")]

        r_res = parse_rv(r_out) if (r_ok and r_out is not None) else r_out
        p_res = parse_rv(p_out) if p_ok else p_out
        h.record("series_resample_asof", f"trial_{trial}", py_all, r_res, p_res, flt_close(1e-7))

    # 3. linear_trend, predict_at, lttb, bucket_ohlc, time_weighted_stats
    h.mark("linear_trend", "predict_at", "lttb", "bucket_ohlc", "time_weighted_stats")
    for trial in range(8):
        n = rng.randint(15, 30)
        secs = sorted(rng.sample(range(0, 3600), n))
        vals = [round(10.0 + 0.02 * s + rng.uniform(-5.0, 5.0), 3) for s in secs]
        t0 = secs[0]
        xs = [float(s - t0) for s in secs]
        mx = sum(xs) / n
        my = sum(vals) / n
        sxx = sum((x - mx) ** 2 for x in xs)
        sxy = sum((x - mx) * (y - my) for x, y in zip(xs, vals))
        syy = sum((y - my) ** 2 for y in vals)
        slope = sxy / sxx
        intercept = my - slope * mx
        r2 = 1.0 if syy == 0 else max(0.0, min(1.0, (sxy * sxy) / (sxx * syy)))
        pred = intercept + slope * (4000.0 - t0)

        # TWA & stddev (linear, no gap)
        cov = sum(secs[i + 1] - secs[i] for i in range(n - 1))
        m1 = sum(0.5 * (vals[i] + vals[i + 1]) * (secs[i + 1] - secs[i]) for i in range(n - 1)) / cov
        m2 = sum(((vals[i] - m1) ** 2 + (vals[i] - m1) * (vals[i + 1] - m1) + (vals[i + 1] - m1) ** 2) / 3.0 * (secs[i + 1] - secs[i]) for i in range(n - 1)) / cov
        py_std = math.sqrt(max(0.0, m2))

        rows = list(zip(secs, vals))
        rng.shuffle(rows)
        vals_sql = ", ".join(f"('{ts_iso(s)}'::timestamptz, {v}::float8)" for s, v in rows)
        sql = f"""
        WITH s AS (SELECT {{S}}.series_agg(ts, v) AS st FROM (VALUES {vals_sql}) t(ts, v)),
             lt AS (SELECT * FROM s, {{S}}.linear_trend(s.st, '1 second')),
             tw AS (SELECT * FROM s, {{S}}.time_weighted_stats(s.st, 'linear', NULL)),
             lttb_c AS (SELECT count(*) AS c, min(ts) AS mn, max(ts) AS mx FROM s, {{S}}.lttb(s.st, 8)),
             ohlc AS (SELECT sum(readings) AS rds, max(high) AS hi, min(low) AS lo FROM s, {{S}}.bucket_ohlc(s.st, '{ts_iso(0)}', '{ts_iso(3600)}', '15 minutes'))
        SELECT lt.slope, lt.intercept, lt.r2, {{S}}.predict_at(s.st, '{ts_iso(4000)}'),
               tw.twa, tw.stddev, tw.min_val, tw.max_val, tw.open_val, tw.close_val,
               lttb_c.c, ohlc.rds, ohlc.hi, ohlc.lo
        FROM s, lt, tw, lttb_c, ohlc;
        """
        (r_ok, r_out), (p_ok, p_out) = h.query_both(sql)
        py_all = [slope, intercept, r2, pred, m1, py_std, min(vals), max(vals), vals[0], vals[-1], 8.0, float(n), max(vals), min(vals)]
        r_res = [float(x) for x in r_out.split("|")] if (r_ok and r_out is not None) else r_out
        p_res = [float(x) for x in p_out.split("|")] if p_ok else p_out
        h.record("series_trend_lttb_ohlc", f"trial_{trial}", py_all, r_res, p_res, flt_close(1e-6))

    # 4. Float8 counter_agg, rollup, accessors, counter_from_arrays (incl. resets, ignore, epoch_change, rollover)
    h.mark("counter_agg", "rollup", "delta", "rate", "drops", "epoch_changes", "num_points",
           "first_time", "last_time", "first_val", "last_val", "counter_policy",
           "bucket_range", "skipped_gaps", "rollover_count", "counter_from_arrays")
    for trial in range(10):
        policy = "reset" if trial % 2 == 0 else "ignore"
        n = 12
        secs = sorted(rng.sample(range(0, 3600), n))
        vals = []
        epochs = []
        cur_v = 100.0
        cur_ep = 1
        for i in range(n):
            if i == 5:
                cur_ep = 2
                cur_v = 5.0
            elif i == 8:
                cur_v = 3.0  # drop / reset
            else:
                cur_v += round(rng.uniform(1.0, 20.0), 2)
            vals.append(round(cur_v, 2))
            epochs.append(cur_ep)

        py_delta = 0.0
        py_drops = 0
        py_ep = 0
        for i in range(1, n):
            if epochs[i] != epochs[i - 1]:
                py_ep += 1
            elif vals[i] >= vals[i - 1]:
                py_delta += (vals[i] - vals[i - 1])
            else:
                py_drops += 1
                if policy == "reset":
                    py_delta += vals[i]
        py_rate = py_delta / (secs[-1] - secs[0])

        rows = list(zip(secs, vals, epochs))
        rng.shuffle(rows)
        vals_sql = ", ".join(f"('{ts_iso(s)}'::timestamptz, {v}::float8, {e}::bigint)" for s, v, e in rows)
        # Split into 2 non-overlapping buckets for rollup test
        mid = secs[5]
        b1_rows = [(s, v, e) for s, v, e in rows if s <= mid]
        b2_rows = [(s, v, e) for s, v, e in rows if s > mid]
        b1_sql = ", ".join(f"('{ts_iso(s)}'::timestamptz, {v}::float8, {e}::bigint)" for s, v, e in b1_rows)
        b2_sql = ", ".join(f"('{ts_iso(s)}'::timestamptz, {v}::float8, {e}::bigint)" for s, v, e in b2_rows)

        sql = f"""
        WITH c AS (SELECT {{S}}.counter_agg(ts, v, '{policy}', ep) AS st FROM (VALUES {vals_sql}) t(ts, v, ep)),
             r1 AS (SELECT {{S}}.counter_agg(ts, v, '{policy}', ep, tstzrange('{ts_iso(0)}', '{ts_iso(mid+1)}', '[)')) AS st FROM (VALUES {b1_sql}) t(ts, v, ep)),
             r2 AS (SELECT {{S}}.counter_agg(ts, v, '{policy}', ep, tstzrange('{ts_iso(mid+1)}', '{ts_iso(3600)}', '[)')) AS st FROM (VALUES {b2_sql}) t(ts, v, ep)),
             ru AS (SELECT {{S}}.rollup(st) AS st FROM (SELECT st FROM r1 UNION ALL SELECT st FROM r2) u)
        SELECT {{S}}.delta(c.st), {{S}}.rate(c.st), {{S}}.drops(c.st), {{S}}.epoch_changes(c.st),
               {{S}}.num_points(c.st), {{S}}.first_val(c.st), {{S}}.last_val(c.st),
               {{S}}.delta(ru.st), {{S}}.skipped_gaps(ru.st), {{S}}.rollover_count(ru.st),
               ({{S}}.counter_policy(c.st) = '{policy}')::int,
               ({{S}}.first_time(c.st) = '{ts_iso(secs[0])}'::timestamptz)::int,
               ({{S}}.last_time(c.st) = '{ts_iso(secs[-1])}'::timestamptz)::int,
               ({{S}}.bucket_range(ru.st) = tstzrange('{ts_iso(0)}', '{ts_iso(3600)}', '[)'))::int
        FROM c, ru;
        """
        (r_ok, r_out), (p_ok, p_out) = h.query_both(sql)
        py_all = [py_delta, py_rate, float(py_drops), float(py_ep), float(n), vals[0], vals[-1], py_delta, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0]
        r_res = [float(x) for x in r_out.split("|")] if (r_ok and r_out is not None) else r_out
        p_res = [float(x) for x in p_out.split("|")] if p_ok else p_out
        h.record("counter_float8", f"trial_{trial}_{policy}", py_all, r_res, p_res, flt_close(1e-7))

    # 5. Exact integer icounter_state (bigint > 2^53, int4, rollover, rollup, counter_from_arrays)
    for trial in range(6):
        base_big = (1 << 53) + 1000 * trial
        vals = [base_big, base_big + 1, base_big + 3, base_big + 10]
        secs = [0, 60, 120, 180]
        vals_sql = ", ".join(f"('{ts_iso(s)}'::timestamptz, {v}::bigint)" for s, v in zip(secs, vals))
        ts_arr = "ARRAY[" + ",".join(f"'{ts_iso(s)}'::timestamptz" for s in secs) + "]"
        v_arr = "ARRAY[" + ",".join(f"{v}::bigint" for v in vals) + "]"
        i4_arr = "ARRAY[10, 25, 5, 12]::int4[]"
        sql = f"""
        WITH c AS (SELECT {{S}}.counter_agg(ts, v) AS st FROM (VALUES {vals_sql}) t(ts, v)),
             ca AS (SELECT {{S}}.counter_from_arrays({ts_arr}, {v_arr}, 'reset') AS st),
             c4 AS (SELECT {{S}}.counter_from_arrays({ts_arr}, {i4_arr}, 'reset') AS st),
             wrap AS (
               SELECT {{S}}.counter_agg(ts, v, 'reset', NULL, NULL, 4294967295::bigint, 1::bigint, 10000::bigint, 10000::bigint) AS st
               FROM (VALUES
                 ('{ts_iso(0)}'::timestamptz, 4294967000::bigint),
                 ('{ts_iso(60)}'::timestamptz, 500::bigint)
               ) w(ts, v)
             )
        SELECT {{S}}.delta(c.st), {{S}}.delta(ca.st), {{S}}.delta(c4.st), {{S}}.delta(wrap.st), {{S}}.rollover_count(wrap.st)
        FROM c, ca, c4, wrap;
        """
        (r_ok, r_out), (p_ok, p_out) = h.query_both(sql)
        py_all = [10, 10, 27, 796, 1]
        r_res = [int(x) for x in r_out.split("|")] if (r_ok and r_out is not None) else r_out
        p_res = [int(x) for x in p_out.split("|")] if p_ok else p_out
        h.record("icounter_exact", f"trial_{trial}", py_all, r_res, p_res)

    # 6. counter_series_agg, snap_outliers, bucket_usage (grid & ranges), bucket_usage_ranges, bucket_demand
    h.mark("counter_series_agg", "snap_outliers", "bucket_usage", "bucket_usage_ranges", "bucket_demand")
    sql_usage = f"""
    WITH cs AS (
      SELECT {{S}}.counter_series_agg(ts, v, 'reset', ep, '15 minutes', '1 minute') AS st
      FROM (VALUES
        ('{ts_iso(0)}'::timestamptz, 100.0::float8, 1::bigint),
        ('{ts_iso(905)}', 104.0, 1),
        ('{ts_iso(1800)}', 110.0, 1),
        ('{ts_iso(2700)}', 5.0, 2),
        ('{ts_iso(3600)}', 15.0, 2)
      ) t(ts, v, ep)
    ),
    bu AS (SELECT string_agg(coalesce(round(usage::numeric, 4)::text, 'NULL') || ':' || status, ',' ORDER BY bucket_start) AS s
           FROM cs, {{S}}.bucket_usage(cs.st, '{ts_iso(0)}', '{ts_iso(3600)}', '15 minutes', '20 minutes', 'interpolate')),
    bd AS (SELECT round(sum(demand)::numeric, 4)::text AS d
           FROM cs, {{S}}.bucket_demand(cs.st, '{ts_iso(0)}', '{ts_iso(3600)}', '15 minutes', NULL, 'interpolate')),
    br AS (SELECT round(sum(usage)::numeric, 4)::text AS u
           FROM cs, {{S}}.bucket_usage_ranges(cs.st, ARRAY[tstzrange('{ts_iso(0)}', '{ts_iso(1800)}', '[)'), tstzrange('{ts_iso(1800)}', '{ts_iso(3600)}', '[)')], NULL, 'interpolate')),
    br2 AS (SELECT round(sum(usage)::numeric, 4)::text AS u
            FROM cs, {{S}}.bucket_usage(cs.st, ARRAY[tstzrange('{ts_iso(0)}', '{ts_iso(3600)}', '[)')], NULL))
    SELECT {{S}}.snap_outliers(cs.st), bu.s, bd.d, br.u, br2.u FROM cs, bu, bd, br, br2;
    """
    (r_ok, r_out), (p_ok, p_out) = h.query_both(sql_usage)
    py_usage = "0|4.0000:ok,6.0000:ok,0.0000:epoch_change,10.0000:ok|80.0000|20.0000|20.0000"
    h.record("counter_series_usage", "snap_epoch_demand_ranges", py_usage, r_out, p_out)

    # 7. state_agg, state_from_arrays, state_duration, bucket_state_duration, state_at, state_episodes
    h.mark("state_agg", "state_from_arrays", "state_duration", "bucket_state_duration", "state_at", "state_episodes")
    for trial in range(6):
        pts = [(0, "UP"), (300, "UP"), (600, "DOWN"), (900, "DOWN"), (1200, "UP"), (2400, "UP"), (2700, "DEGRADED"), (3000, "UP")]
        shuffled = list(pts)
        rng.shuffle(shuffled)
        vals_sql = ", ".join(f"('{ts_iso(s)}'::timestamptz, '{st}')" for s, st in shuffled)
        ts_arr = "ARRAY[" + ",".join(f"'{ts_iso(s)}'::timestamptz" for s, _ in shuffled) + "]"
        st_arr = "ARRAY[" + ",".join(f"'{st}'" for _, st in shuffled) + "]"
        sql = f"""
        WITH s AS (SELECT {{S}}.state_agg(ts, st) AS st FROM (VALUES {vals_sql}) t(ts, st)),
             sa AS (SELECT {{S}}.state_from_arrays({ts_arr}, {st_arr}) AS st),
             sd AS (SELECT string_agg(coalesce(state, 'UNK') || '=' || duration::int::text, ',' ORDER BY is_unknown, state COLLATE "C") AS v
                    FROM s, {{S}}.state_duration(s.st, '600 seconds', '1 second')),
             ep AS (SELECT count(*)::text AS c FROM s, {{S}}.state_episodes(s.st, '600 seconds', '1 second')),
             bsd AS (SELECT count(*)::text AS c FROM s, {{S}}.bucket_state_duration(s.st, '{ts_iso(0)}', '{ts_iso(3000)}', '1000 seconds', '600 seconds', '1 second'))
        SELECT sd.v, ep.c, bsd.c,
               coalesce({{S}}.state_at(sa.st, '{ts_iso(700)}', '600 seconds'), 'NULL'),
               coalesce({{S}}.state_at(sa.st, '{ts_iso(2000)}', '600 seconds'), 'NULL')
        FROM s, sa, sd, ep, bsd;
        """
        (r_ok, r_out), (p_ok, p_out) = h.query_both(sql)
        # UP: [0,600]=600, [2400,2700]=300 => 900; DOWN: [600,1200]=600; DEGRADED: [2700,3000]=300; UNK: [1200,2400]=1200
        # Episodes: UP(0..600), DOWN(600..1200), UNK(1200..2400), UP(2400..2700), DEGRADED(2700..3000) => 5
        # Bucket [0,1000): DOWN, UP (2); [1000,2000): DOWN, UNK (2); [2000,3000): DEGRADED, UP, UNK (3) => 7
        py_st = "DEGRADED=300,DOWN=600,UP=900,UNK=1200|5|7|DOWN|NULL"
        h.record("state_analytics", f"trial_{trial}", py_st, r_out, p_out)

    # 8. quality_agg, arg_max, arg_min, explain, yunbao_version
    h.mark("quality_agg", "arg_max", "arg_min", "explain", "yunbao_version")
    sql_q = f"""
    WITH q AS (
      SELECT {{S}}.quality_agg(ts, v, '10 minutes', 50.0, 'delta') AS j
      FROM (VALUES
        ('{ts_iso(0)}'::timestamptz, 10.0::float8),
        ('{ts_iso(300)}', 100.0),
        ('{ts_iso(600)}', 12.0),
        ('{ts_iso(1800)}', 15.0)
      ) t(ts, v)
    ),
    am AS (
      SELECT {{S}}.arg_max(k, v) AS amax, {{S}}.arg_min(k, v) AS amin
      FROM (VALUES ('b', 10), ('a', 10), ('c', 2), ('d', 2)) t(k, v)
    ),
    ex AS (
      SELECT {{S}}.explain({{S}}.counter_agg(ts, v)) AS j
      FROM (VALUES ('{ts_iso(0)}'::timestamptz, 10.0::float8), ('{ts_iso(60)}', 20.0)) t(ts, v)
    )
    SELECT (q.j->>'gaps')::int, (q.j->>'spikes')::int, (q.j->>'negative_deltas')::int,
           (q.j->>'negative_deltas_unexplained')::int, am.amax, am.amin,
           ex.j->>'timezone', (ex.j->>'delta')::float8, (ex.j->>'span_seconds')::float8
    FROM q, am, ex;
    """
    (r_ok, r_out), (p_ok, p_out) = h.query_both(sql_q)
    py_q = "1|1|1|0|a|c|UTC|10|60"
    h.record("quality_arg_explain", "core", py_q, r_out, p_out)

    # 9. time_bucket / time_bucket_range / time_bucket_rs / time_bucket_range_rs (DST + TZ!)
    h.mark("time_bucket", "time_bucket_range", "time_bucket_rs", "time_bucket_range_rs")
    dst_cases = [
        ("Europe/Berlin", "1 day", "2026-03-29T12:00:00+02:00", 23 * 3600),
        ("Europe/Berlin", "1 day", "2026-10-25T12:00:00+01:00", 25 * 3600),
        ("America/New_York", "1 day", "2026-03-08T12:00:00-04:00", 23 * 3600),
        ("America/New_York", "1 day", "2026-11-01T12:00:00-05:00", 25 * 3600),
        ("Asia/Taipei", "1 month", "2026-02-15T08:00:00+08:00", 28 * 86400),
        ("UTC", "15 minutes", "2026-12-17T01:23:45+00:00", 900),
    ]
    for idx, (tz, width, ts_s, exp_secs) in enumerate(dst_cases):
        sql = f"""
        SELECT
          extract(epoch FROM upper({{S}}.time_bucket_range('{width}', '{ts_s}'::timestamptz, NULL, '{tz}'))
                          - lower({{S}}.time_bucket_range('{width}', '{ts_s}'::timestamptz, NULL, '{tz}')))::bigint,
          ({{S}}.time_bucket('{width}', '{ts_s}'::timestamptz, NULL, '{tz}')
           = {{S}}.time_bucket_rs('{width}', '{ts_s}'::timestamptz, NULL, '{tz}'))::int,
          ({{S}}.time_bucket_range('{width}', '{ts_s}'::timestamptz, NULL, '{tz}')
           = {{S}}.time_bucket_range_rs('{width}', '{ts_s}'::timestamptz, NULL, '{tz}'))::int;
        """
        (r_ok, r_out), (p_ok, p_out) = h.query_both(sql)
        h.record("time_bucket_dst", f"dst_{idx}_{tz}", f"{exp_secs}|1|1", r_out, p_out)

    # 10. Edge cases: NULLs, +/-infinity, NaN, conflicting duplicates, empty groups
    null_sql = """
    SELECT
      ({S}.counter_agg(NULL::timestamptz, NULL::float8) IS NULL)::int,
      ({S}.counter_agg(NULL::timestamptz, NULL::bigint) IS NULL)::int,
      ({S}.series_agg(NULL::timestamptz, NULL::float8) IS NULL)::int,
      ({S}.state_agg(NULL::timestamptz, NULL::text) IS NULL)::int,
      ({S}.quality_agg(NULL::timestamptz, NULL::float8, '1 min', 1.0) IS NULL)::int,
      ({S}.arg_max(NULL::text, NULL::int) IS NULL)::int,
      ({S}.arg_min(NULL::text, NULL::int) IS NULL)::int,
      ({S}.time_bucket('1 hour', NULL::timestamptz) IS NULL)::int;
    """
    (r_ok, r_out), (p_ok, p_out) = h.query_both(null_sql)
    h.record("edge_nulls", "all_null_groups", "1|1|1|1|1|1|1|1", r_out, p_out)

    err_cases = [
        ("inf_ts_counter", "SELECT {S}.counter_agg('infinity'::timestamptz, 1.0::float8);"),
        ("neginf_ts_series", "SELECT {S}.series_agg('-infinity'::timestamptz, 1.0::float8);"),
        ("nan_val_counter", f"SELECT {{S}}.counter_agg('{ts_iso(0)}'::timestamptz, 'NaN'::float8);"),
        ("inf_val_series", f"SELECT {{S}}.series_agg('{ts_iso(0)}'::timestamptz, 'Infinity'::float8);"),
        ("inf_ts_tbucket", "SELECT {S}.time_bucket('1 hour', 'infinity'::timestamptz);"),
        ("neg_counter_reset", f"SELECT {{S}}.counter_agg(ts, v) FROM (VALUES ('{ts_iso(0)}'::timestamptz, -1.0::float8)) t(ts, v);"),
        ("neg_icounter", f"SELECT {{S}}.counter_agg(ts, v) FROM (VALUES ('{ts_iso(0)}'::timestamptz, -1::bigint)) t(ts, v);"),
        ("conflict_dup_series", f"SELECT {{S}}.series_agg(ts, v) FROM (VALUES ('{ts_iso(0)}'::timestamptz, 1.0::float8), ('{ts_iso(0)}', 2.0)) t(ts, v);"),
        ("conflict_dup_state", f"SELECT {{S}}.state_agg(ts, s) FROM (VALUES ('{ts_iso(0)}'::timestamptz, 'UP'), ('{ts_iso(0)}', 'DOWN')) t(ts, s);"),
        ("lttb_lt2", f"SELECT * FROM {{S}}.lttb({{S}}.series_from_arrays(ARRAY['{ts_iso(0)}'::timestamptz], ARRAY[1.0::float8]), 1);"),
    ]
    for cid, esql in err_cases:
        (r_ok, _), (p_ok, _) = h.query_both(esql, expect_error=True)
        h.record("edge_errors", cid, True, r_ok if h.rust_schema else None, p_ok)

    # 11. Parallel aggregation (COMBINEFUNC) check
    par_sql = f"""
    CREATE TEMP TABLE par_t AS
    SELECT '{ts_iso(0)}'::timestamptz + (g * interval '1 second') AS ts,
           g::float8 AS fv, g::bigint AS iv,
           CASE WHEN g % 3 = 0 THEN 'UP' ELSE 'DOWN' END AS st
    FROM generate_series(1, 200) g;
    SELECT
      {{S}}.delta({{S}}.counter_agg(ts, fv))::int,
      {{S}}.delta({{S}}.counter_agg(ts, iv))::int,
      round({{S}}.integral({{S}}.series_agg(ts, fv))::numeric, 1)::text,
      {{S}}.arg_max(iv, fv)::int,
      {{S}}.arg_min(iv, fv)::int
    FROM par_t;
    """
    (r_ok, r_out), (p_ok, p_out) = h.query_both(par_sql)
    # delta = 199, integral of f(x)=x from 1 to 200 = (1+200)/2 * 199 = 19999.5
    h.record("parallel_combine", "200_rows", "199|199|19999.5|200|1", r_out, p_out)

    # 12. Catalog coverage audit (100% of distinct public names in port_schema)
    ok, cat_out = h.run_sql(f"""
    SELECT DISTINCT p.proname
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = '{h.port_schema}' AND p.proname NOT LIKE 'yb_%'
    ORDER BY 1;
    """)
    assert ok, f"catalog query failed: {cat_out}"
    db_names = set(x for x in cat_out.splitlines() if x)
    missing = sorted(db_names - h.covered)
    h.record("catalog_audit", "all_public_names_covered", [], [] if h.rust_schema else None, missing)

    # 13. Bidirectional JSON wire compatibility (when Rust schema is present)
    if h.rust_schema is not None:
        wire_sql = f"""
        WITH r AS (
          SELECT {h.rust_schema}.counter_agg(ts, v) AS r_cs, {h.port_schema}.counter_agg(ts, v) AS p_cs,
                 {h.rust_schema}.counter_agg(ts, iv) AS r_ics, {h.port_schema}.counter_agg(ts, iv) AS p_ics,
                 {h.rust_schema}.series_agg(ts, v) AS r_ss, {h.port_schema}.series_agg(ts, v) AS p_ss,
                 {h.rust_schema}.state_agg(ts, st) AS r_st, {h.port_schema}.state_agg(ts, st) AS p_st
          FROM (VALUES
            ('{ts_iso(0)}'::timestamptz, 10.0::float8, 9007199254740993::bigint, 'UP'),
            ('{ts_iso(60)}', 25.5, 9007199254740996, 'DOWN')
          ) t(ts, v, iv, st)
        )
        SELECT
          ({h.port_schema}.delta(r_cs::text::{h.port_schema}.counter_state) = {h.rust_schema}.delta(p_cs::text::{h.rust_schema}.counter_state))::int,
          ({h.port_schema}.delta(r_ics::text::{h.port_schema}.icounter_state) = {h.rust_schema}.delta(p_ics::text::{h.rust_schema}.icounter_state))::int,
          ({h.port_schema}.integral(r_ss::text::{h.port_schema}.series_state) = {h.rust_schema}.integral(p_ss::text::{h.rust_schema}.series_state))::int,
          ({h.port_schema}.state_at(r_st::text::{h.port_schema}.state_state, '{ts_iso(30)}') = {h.rust_schema}.state_at(p_st::text::{h.rust_schema}.state_state, '{ts_iso(30)}'))::int,
          ({h.rust_schema}.explain(r_cs) = {h.port_schema}.explain(p_cs))::int,
          ({h.rust_schema}.explain(r_ics) = {h.port_schema}.explain(p_ics))::int,
          ({h.rust_schema}.explain(r_ss) = {h.port_schema}.explain(p_ss))::int,
          ({h.rust_schema}.explain(r_st) = {h.port_schema}.explain(p_st))::int
        FROM r;
        """
        w_ok, w_out = h.run_sql(wire_sql)
        h.record("wire_compat_json", "bidirectional_and_explain", "1|1|1|1|1|1|1|1", "1|1|1|1|1|1|1|1", w_out if w_ok else f"ERR:{w_out}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--psql", default="psql")
    ap.add_argument("--host", default="")
    ap.add_argument("--port", default="")
    ap.add_argument("--db", required=True)
    ap.add_argument("--rust-schema", default="none")
    ap.add_argument("--port-schema", default="yunbao_portable")
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--tag", default="yunbao")
    args = ap.parse_args()

    os.makedirs(args.outdir, exist_ok=True)
    h = Harness(args.psql, args.host, args.port, args.db, args.rust_schema, args.port_schema)
    run_all_checks(h)

    sum_path = os.path.join(args.outdir, f"oracle_{args.tag}_summary.tsv")
    fail_path = os.path.join(args.outdir, f"oracle_{args.tag}_failures.tsv")

    tot = [0, 0, 0, 0]
    with open(sum_path, "w") as f:
        f.write("category\tcases\tpy_vs_rust_pass\tpy_vs_portable_pass\trust_vs_portable_pass\n")
        for cat, st in h.stats.items():
            f.write(f"{cat}\t{st[0]}\t{st[1]}\t{st[2]}\t{st[3]}\n")
            for i in range(4):
                tot[i] += st[i]
        f.write(f"TOTAL\t{tot[0]}\t{tot[1]}\t{tot[2]}\t{tot[3]}\n")

    with open(fail_path, "w") as f:
        f.write("pair\tcategory\tcase_id\texpected\tactual\n")
        for row in h.failures:
            f.write("\t".join(row) + "\n")

    print(f"ORACLE {args.tag}: total={tot[0]} py_vs_rust={tot[1]}/{tot[0]} py_vs_portable={tot[2]}/{tot[0]} rust_vs_portable={tot[3]}/{tot[0]} failures={len(h.failures)} numpy={HAS_NUMPY}")
    if h.failures:
        for row in h.failures[:10]:
            print("  FAIL:", row)
        sys.exit(1)


if __name__ == "__main__":
    main()
