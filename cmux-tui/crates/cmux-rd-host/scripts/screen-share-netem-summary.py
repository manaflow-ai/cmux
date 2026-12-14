#!/usr/bin/env python3
"""Summarizes screen-share-netem.py JSON lines into one row per build, scenario, RTT and loss."""
import json, statistics, sys

def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(q / 100 * (len(xs) - 1))))] if xs else None

def sort_key(key):
    label, row, rtt, loss = key
    return label, row, (rtt is None, rtt or 0), (loss is None, loss or 0)

def condition(value, unit):
    return "unknown" if value is None else f"{value}{unit}"

def complete_samples(record):
    """Return delivered durations only when the input accounting is complete."""
    samples = record.get("g2g_samples_ms")
    sent, lost = record.get("input_sent"), record.get("lost")
    shown = (record.get("g2g_ms") or {}).get("n", 0)
    if (not isinstance(samples, list)
            or any(type(n) is not int or n < 0 for n in (sent, lost, shown))
            or len(samples) != shown or shown + lost != sent
            or any(type(v) not in (int, float) or not 0 <= v < float("inf") for v in samples)):
        return None
    return samples


def pooled_latency(records):
    groups = [complete_samples(record) for record in records]
    complete = sum(group is not None for group in groups)
    coverage = f"{complete}/{len(records)}"
    if complete != len(records):
        return "-/-/-", coverage
    pooled = [v for group in groups for v in group]
    return "/".join(fmt(pct(pooled, q)) for q in (50, 95, 99)), coverage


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
print("| build | row | connected | recovered | keys arrived | connect p50/p95 ms | first frame p50/p95 ms | median session p50 / p95 of session p95 (ms) | pooled delivered input p50/p95/p99 ms | complete sample attempts | stall after full drop p50/max ms | back after the network p50/max ms | fps | Mbit/s |")
print("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
for key in sorted(rows, key=sort_key):
    label, row, rtt, loss = key
    ds = rows[key]
    if rtt is not None or loss is not None:
        row = f"{row} (RTT {condition(rtt, ' ms')}, loss {condition(loss, '%')})"
    conn = [d["connect_ms"] for d in ds if d.get("connect_ms") is not None]
    ff = [d["first_frame_ms"] for d in ds if d.get("first_frame_ms") is not None]
    g50 = [d["g2g_ms"]["p50"] for d in ds if d.get("g2g_ms")]
    g95 = [d["g2g_ms"]["p95"] for d in ds if d.get("g2g_ms")]
    n_keys = sum(d["g2g_ms"]["n"] for d in ds if d.get("g2g_ms"))
    lost = sum(d.get("lost") or 0 for d in ds)
    recovered = sum(1 for d in ds if d.get("recovered_after_drop", d.get("ok", False)))
    stalls = [s for d in ds for s in (d.get("stalls_ms") or [])]
    back = [d["recovery_ms"] for d in ds if d.get("recovery_ms") is not None]
    fps = [d["frames_per_s"] for d in ds if d.get("frames_per_s") is not None]
    mbit = [d["mbit_per_s"] for d in ds if d.get("mbit_per_s") is not None]
    pooled, coverage = pooled_latency(ds)
    bitrate = f"{statistics.median(mbit):.2f}" if mbit else "-"
    print(f"| {label} | {row} | {len(conn)}/{len(ds)} | {recovered}/{len(ds)} | {n_keys}/{n_keys + lost} | {fmt(pct(conn,50))}/{fmt(pct(conn,95))} "
          f"| {fmt(pct(ff,50))}/{fmt(pct(ff,95))} | {fmt(statistics.median(g50) if g50 else None)}/{fmt(pct(g95,95))} "
          f"| {pooled} | {coverage} "
          f"| {fmt(pct(stalls,50))}/{fmt(max(stalls) if stalls else None)} "
          f"| {fmt(pct(back,50))}/{fmt(max(back) if back else None)} | {fmt(statistics.median(fps) if fps else None)} "
          f"| {bitrate} |")
