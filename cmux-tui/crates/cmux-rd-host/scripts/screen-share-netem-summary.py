#!/usr/bin/env python3
"""Summarizes screen-share-netem.py JSON lines into one row per build, scenario, RTT, loss and benchmark profile."""
import bisect, json, statistics, sys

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


def timeout_evidence(d):
    """Return complete input evidence, or None when a loss-aware pool is unsupported."""
    samples = d.get("g2g_samples_ms")
    sent, lost = d.get("input_sent"), d.get("lost")
    shown = (d.get("g2g_ms") or {}).get("n", 0)
    stats = d.get("g2g_with_lost_ms")
    if (not isinstance(samples, list) or not isinstance(stats, dict)
            or any(type(n) is not int or n < 0 for n in (sent, lost, shown))
            or not sent or len(samples) != shown or shown + lost != sent
            or stats.get("n") != sent or stats.get("lost") != lost
            or any(type(v) not in (int, float) or not 0 <= v < float("inf") for v in samples)):
        return None
    bound = stats.get("bound_ms")
    if type(bound) not in (int, float) or not 0 < bound < float("inf"):
        return None
    return samples, lost, bound


def timeout_latency_cell(ds):
    evidence = [timeout_evidence(d) for d in ds]
    complete = sum(e is not None for e in evidence)
    coverage = f"{complete}/{len(ds)} complete"
    if complete != len(ds):
        return f"-/-/- ({coverage})"
    bounds = {e[2] for e in evidence}
    if len(bounds) != 1:
        return f"-/-/- ({coverage}; mixed bounds)"
    bound = next(iter(bounds))
    pooled = sorted(v for samples, _, _ in evidence for v in samples)
    lost = sum(e[1] for e in evidence)
    # Insert the repeated timeout bound by rank, without allocating one value per loss.
    before = bisect.bisect_left(pooled, bound)
    total = len(pooled) + lost
    def quantile(q):
        rank = int(q / 100 * (total - 1) + 0.5)
        if rank < before:
            return pooled[rank]
        if rank < before + lost:
            return bound
        return pooled[rank - lost]
    return f"{'/'.join(fmt(quantile(q)) for q in (50, 95, 99))} ({coverage}; bound {bound:g})"


def first_frame_cell(ds):
    """Report first-frame and phase percentiles with per-attempt coverage."""
    def describe(values):
        samples = [v for v in values if type(v) in (int, float) and 0 <= v < float("inf")]
        return f"{fmt(pct(samples,50))}/{fmt(pct(samples,95))} ({len(samples)}/{len(ds)})"

    total = describe(d.get("first_frame_ms") for d in ds)
    stages = [d.get("first_frame_stages_ms") for d in ds]
    if not any(isinstance(s, dict) and s for s in stages):
        return total
    for name, label in (
        ("wait_to_first_receive", "wait"),
        ("first_receive_to_complete", "receive"),
        ("complete_to_decode", "decode"),
    ):
        total += f"; {label} " + describe(s.get(name) if isinstance(s, dict) else None for s in stages)
    return total


def sort_key(key):
    label, row, rtt, loss, profile = key
    return label, row, (rtt is None, rtt or 0), (loss is None, loss or 0), profile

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
        metadata = d.get("benchmark_profile")
        profile = json.dumps(metadata, sort_keys=True, separators=(",", ":")) if isinstance(metadata, dict) and metadata else ""
        key = (d.get("label", ""), row, d.get("rtt_ms"), d.get("loss_pct"), profile)
        rows.setdefault(key, []).append(d)
fmt = lambda v: "-" if v is None else f"{v:.0f}"
header = "| build | row | connected | recovered | keys arrived | connect p50/p95 ms | first frame p50/p95 ms (reported/attempts; viewer phases when available) | shown input-to-photon ms (pooled p50/p95; fallback median p50/p95 of p95) | stall after full drop p50/max ms | back after the network p50/max ms | timeout-inclusive input p50/p95/p99 ms (coverage; bound ms) | fps | Mbit/s |"
print(header)
print("|" + "---|" * (header.count("|") - 1))
for key in sorted(rows, key=sort_key):
    label, row, rtt, loss, profile = key
    ds = rows[key]
    if rtt is not None or loss is not None:
        row = f"{row} (RTT {condition(rtt, ' ms')}, loss {condition(loss, '%')})"
    if profile:
        row += " [profile " + profile.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("|", "&#124;") + "]"
    conn = [d["connect_ms"] for d in ds if d.get("connect_ms") is not None]
    n_keys = sum(d["g2g_ms"]["n"] for d in ds if d.get("g2g_ms"))
    lost = sum(d.get("lost") or 0 for d in ds)
    recovered = sum(1 for d in ds if d.get("recovered_after_drop", d.get("ok", False)))
    stalls = [s for d in ds for s in (d.get("stalls_ms") or [])]
    back = [d["recovery_ms"] for d in ds if d.get("recovery_ms") is not None]
    fps = [d["frames_per_s"] for d in ds if d.get("frames_per_s") is not None]
    mbit = [d["mbit_per_s"] for d in ds if d.get("mbit_per_s") is not None]
    bitrate = f"{statistics.median(mbit):.2f}" if mbit else "-"
    print(f"| {label} | {row} | {len(conn)}/{len(ds)} | {recovered}/{len(ds)} | {n_keys}/{n_keys + lost} | {fmt(pct(conn,50))}/{fmt(pct(conn,95))} "
          f"| {first_frame_cell(ds)} | {input_latency_cell(ds)} "
          f"| {fmt(pct(stalls,50))}/{fmt(max(stalls) if stalls else None)} "
          f"| {fmt(pct(back,50))}/{fmt(max(back) if back else None)} | {timeout_latency_cell(ds)} | {fmt(statistics.median(fps) if fps else None)} "
          f"| {bitrate} |")
