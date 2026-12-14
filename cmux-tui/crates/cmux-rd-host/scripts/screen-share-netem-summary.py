#!/usr/bin/env python3
"""Summarizes screen-share-netem.py JSON lines into one row per build, scenario, RTT and loss."""
import json, statistics, sys
from bisect import bisect_left

def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(q / 100 * (len(xs) - 1))))] if xs else None

def input_latency_cell(ds):
    """Pool shown samples only when every contributing attempt has complete durations."""
    attempts = [d for d in ds if d.get("g2g_ms")]
    if not attempts:
        return "-/-"
    pooled = []
    for d in attempts:
        samples = d.get("g2g_samples_ms")
        if (not isinstance(samples, list) or len(samples) != d["g2g_ms"]["n"]
                or not all(type(v) in (int, float) and 0 <= v < float("inf") for v in samples)):
            # Old or incomplete logs can describe attempts, but cannot give a pooled percentile.
            g50 = [a["g2g_ms"]["p50"] for a in attempts]
            g95 = [a["g2g_ms"]["p95"] for a in attempts]
            return f"{fmt(statistics.median(g50))}/{fmt(pct(g95,95))} (attempt aggregates)"
        pooled.extend(samples)
    if not pooled:
        return "-/-"
    pooled.sort()
    # Match bench.rs: rounded index, with ties rounded up.
    return f"{fmt(pooled[int(0.50 * (len(pooled) - 1) + 0.5)])}/{fmt(pooled[int(0.95 * (len(pooled) - 1) + 0.5)])}"


def loss_tail_cell(ds):
    """Pool reported inputs, assigning each lost input its viewer's wait bound."""
    if not any(d.get("g2g_with_lost_ms") is not None for d in ds):
        return ""
    unavailable = "; loss-inclusive tail unavailable"
    shown, lost_total, bound = [], 0, None
    for d in ds:
        n = (d.get("g2g_ms") or {}).get("n", 0)
        lost = d.get("lost")
        tail = d.get("g2g_with_lost_ms")
        if n == 0 and lost in (None, 0) and tail is None:
            continue  # No reported input samples; failed attempts still count in other columns.
        if (type(n) is not int or n < 0 or type(lost) is not int or lost < 0
                or not isinstance(tail, dict) or tail.get("n") != n + lost
                or tail.get("lost") != lost):
            return unavailable
        limit = tail.get("bound_ms")
        samples = d.get("g2g_samples_ms", [])
        if (type(limit) not in (int, float) or not 0 < limit < float("inf")
                or (bound is not None and limit != bound)
                or not isinstance(samples, list) or len(samples) != n
                or not all(type(v) in (int, float) and 0 <= v < float("inf") for v in samples)):
            return unavailable
        bound = limit
        shown.extend(samples)
        lost_total += lost
    total = len(shown) + lost_total
    if not total or bound is None:
        return unavailable
    shown.sort()
    # Rank the repeated timeout bound without allocating one item per lost input.
    insert = bisect_left(shown, bound)

    def quantile(q):
        rank = (q * (total - 1) + 50) // 100
        if rank < insert:
            return shown[rank]
        if rank < insert + lost_total:
            return bound
        return shown[rank - lost_total]

    return f"; loss-inclusive p95/p99 {fmt(quantile(95))}/{fmt(quantile(99))} (lost at {bound:g} ms)"


def sort_key(key):
    label, row, rtt, loss = key
    return label, row, (rtt is None, rtt or 0), (loss is None, loss or 0)

def condition(value, unit):
    return "unknown" if value is None else f"{value}{unit}"

rows = {}
for path in sys.argv[1:]:
    for line in open(path):
        if not line.startswith("{"):
            continue
        d = json.loads(line)
        if "stages" in d:
            continue  # The timing footer describes the run, not another attempt.
        row = d.get("row", "")
        if not row and d.get("drop_s") is not None:
            row = f"drop-{d['drop_s']:g}s"
        key = (d.get("label", ""), row, d.get("rtt_ms"), d.get("loss_pct"))
        rows.setdefault(key, []).append(d)
fmt = lambda v: "-" if v is None else f"{v:.0f}"
print("| build | row | connected | recovered | keys arrived | connect p50/p95 ms | first frame p50/p95 ms | shown input-to-photon ms (pooled p50/p95; fallback median p50/p95 of p95); loss-inclusive tail for reported inputs when available | stall after full drop p50/max ms | back after the network p50/max ms | fps | Mbit/s |")
print("|---|---|---|---|---|---|---|---|---|---|---|---|")
for key in sorted(rows, key=sort_key):
    label, row, rtt, loss = key
    ds = rows[key]
    if rtt is not None or loss is not None:
        row = f"{row} (RTT {condition(rtt, ' ms')}, loss {condition(loss, '%')})"
    conn = [d["connect_ms"] for d in ds if d.get("connect_ms") is not None]
    ff = [d["first_frame_ms"] for d in ds if d.get("first_frame_ms") is not None]
    n_keys = sum(d["g2g_ms"]["n"] for d in ds if d.get("g2g_ms"))
    lost = sum(d.get("lost") or 0 for d in ds)
    recovered = sum(1 for d in ds if d.get("recovered_after_drop", d.get("ok", False)))
    stalls = [s for d in ds for s in (d.get("stalls_ms") or [])]
    back = [d["recovery_ms"] for d in ds if d.get("recovery_ms") is not None]
    fps = [d["frames_per_s"] for d in ds if d.get("frames_per_s") is not None]
    mbit = [d["mbit_per_s"] for d in ds if d.get("mbit_per_s") is not None]
    bitrate = f"{statistics.median(mbit):.2f}" if mbit else "-"
    print(f"| {label} | {row} | {len(conn)}/{len(ds)} | {recovered}/{len(ds)} | {n_keys}/{n_keys + lost} | {fmt(pct(conn,50))}/{fmt(pct(conn,95))} "
          f"| {fmt(pct(ff,50))}/{fmt(pct(ff,95))} | {input_latency_cell(ds)}{loss_tail_cell(ds)} "
          f"| {fmt(pct(stalls,50))}/{fmt(max(stalls) if stalls else None)} "
          f"| {fmt(pct(back,50))}/{fmt(max(back) if back else None)} | {fmt(statistics.median(fps) if fps else None)} "
          f"| {bitrate} |")
