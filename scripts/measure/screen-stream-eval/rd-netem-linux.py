#!/usr/bin/env python3
"""cmux.rd/1 under kernel netem jitter on one Linux machine, no Mac.

  rd-netem-linux.py --commit SHA [--commit SHA ...] --out DIR [--deps]
  rd-netem-linux.py --bin LABEL=PATH [--bin ...] --out DIR
  rd-netem-linux.py table RESULTS.jsonl
  rd-netem-linux.py holds [SEED [SECONDS]]

For each cmux commit it builds `cmux-rd` (`cmux-tui/crates/cmux-rd-host`, release, features
`bench,openh264,link`) in a fresh sparse source tree, then runs the real host and viewer in two network
namespaces joined by a veth whose two ends each carry `tc netem`:

  host ns:   Xvfb, `cmux-rd testapp --workload motion`, `cmux-rd host --profile baseline`
  viewer ns: `cmux-rd bench --carrier udp` (OpenH264 decode, hence the baseline profile)

The host encodes with Cisco's OpenH264 binary, the one shipped hosts load, fetched by the measured
binary's `cmux-rd openh264-install` (--openh264 cisco, the default) or given as a path.
`--openh264 source` keeps the bench feature's source build, which compiles without its assembly and
encodes about 3x slower; the tables mark its rows "source-built, about 3x slower", and so rows
written before this flag existed, which were all source-built.

Profiles (the netem line is applied to each direction's egress, so media and feedback both
see it; jitter is netem's default distribution, which reorders packets):

  clean            delay 0ms
  jitter-5         delay 5ms 5ms
  jitter-15-burst  delay 15ms 15ms, Gilbert-Elliott loss averaging 1 % in bursts of ~4 packets
  jitter-30-loss2  delay 30ms 30ms, 2 % random loss
  stall            delay 4ms, and every 5 s every packet held 0.6 s, then released at once (a Wi-Fi
                   leg). It runs host and viewer in the host namespace over its own `lo`, so the
                   bench's --eval-local decode records give, per stall, the first frame captured
                   after the release and when it decoded; it runs the passive session only.
  wifi-away        Leo's radio away from the access point: delay 4ms, 2 % loss, short 50-100 ms holds
                   every 0.53 s and long 300-580 ms holds at irregular gaps, from the seeded
                   wifi-away-holds.json (`rd-netem-linux.py holds [SEED [SECONDS]]` prints it).
                   Ablations: wifi-away-short, wifi-away-long, wifi-away-loss. Same `lo` topology;
                   passive then key session; reports the target's largest fall and its recovery,
                   gate wait, and the share of key samples over 50 ms. Opt-in (--profile).

Each profile starts a fresh host and runs two viewer sessions against it:
  passive  `bench --input none --duration-s N`: received Mbps per second and the host's target
           bitrate per second (the `kbps` of the host's newest stats message in that second); the host
           sends stats every 100 ms (--stats-ms 100), so the bench's 100 ms rows give the seconds to
           15 Mbps for the target, the received rate and both (HQ NOW's rate_s_to_15mbps definition),
           and how many rows the target sat at the 1 Mbps floor
  key      `bench --input key --samples N`: key press to decoded marker, p50/p95, lost
IDRs are the host's own per-frame timing records (CMUX_RD_TIMING_LOG) during each session.
`stage_ledger` (schema cmux.rd-stage-ledger/1) is copied from each bench line that has it.

Writes DIR/results.jsonl (one line per commit and profile, also printed) and DIR/results.md.
Needs root for `ip netns` and `tc` (it prefixes `sudo -n` when not root) and a kernel with
sch_netem. On the fleet: cmuxterm-hq `cmux-ci test --setup netem` (README.md here).
"""

from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import json
import math
import os
import random
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

SCHEMA = "cmux.rd-netem-linux/1"
LEDGER_SCHEMA = "cmux.rd-stage-ledger/1"
REPO_URL = "https://github.com/manaflow-ai/cmux.git"
BUILD_FEATURES = "bench,openh264,link"
HOST_IP, VIEW_IP, PORT ="10.78.0.1", "10.78.0.2", 4103

# name -> netem arguments for each direction's egress (after `netem`).
PROFILES = {
    "clean": "delay 0ms",
    "jitter-5": "delay 5ms 5ms",
    # Gilbert-Elliott: p=0.25 % into the bad state, r=25 % out (mean burst 4 packets), every
    # packet lost in the bad state and none in the good one: p/(p+r) = 0.99 % lost on average.
    "jitter-15-burst": "delay 15ms 15ms loss gemodel 0.25% 25% 100% 0%",
    "jitter-30-loss2": "delay 30ms 30ms loss random 2%",
    # A Wi-Fi leg: 4 ms steady, then every STALL_PERIOD_S every packet is held for STALL_HOLD_S and
    # released as one burst (StallDriver). Runs on the host namespace's own `lo` (below).
    "stall": "delay 4ms",
    # Leo's radio away from the access point (a fleet host capture): 4 ms, short 50-100 ms holds every
    # 0.53 s, long 300-580 ms holds at irregular gaps, 2 % loss. The holds come from
    # wifi-away-holds.json (seeded, WIFI_AWAY_SEED); the three ablations split it.
    "wifi-away": "delay 4ms loss random 2%",
    "wifi-away-short": "delay 4ms",
    "wifi-away-long": "delay 4ms",
    "wifi-away-loss": "delay 4ms loss random 2%",
    # The receiver-FEC loss sweep (goal screen-share-receiver-fec): 10 ms each way (20 ms RTT), no
    # jitter, uniform loss, so the Reassembly p95 minus RTT column reads only what loss costs.
    "loss-0.5": "delay 10ms loss random 0.5%",
    "loss-1": "delay 10ms loss random 1%",
    "loss-2": "delay 10ms loss random 2%",
    "loss-5": "delay 10ms loss random 5%",
}
STALL_PERIOD_S, STALL_HOLD_S = 5.0, 0.6
# Profiles that run host and viewer in the host namespace over its own `lo` (one qdisc, each
# direction crosses it once), with HoldDriver applying their holds.
LO_PROFILES = ("stall", "wifi-away", "wifi-away-short", "wifi-away-long", "wifi-away-loss")
WIFI_AWAY_SEED, WIFI_AWAY_SECONDS = 7, 120.0
HOLDS_FILE = Path(__file__).with_name("wifi-away-holds.json")
# Extra `cmux-rd host` flags for every host this run starts (--host-arg, e.g. an encode profile).
HOST_ARGS: list[str] = []
# The host's stats cadence: the bench's `series_100ms` rows carry the host's newest target, which is fresh
# every 100 ms only when the host sends stats that often (`cmux-rd host --stats-ms`, default 1000), so the
# time to a rate reads below one second (goals/screen-share-rate-control.md). 100 ms is the host's floor.
HOST_STATS_ARGS = ["--stats-ms", "100"]
# The OpenH264 every host encodes with (--openh264): "cisco", Cisco's binary that shipped hosts load,
# fetched with the measured cmux-rd's own `openh264-install`; "source", the bench feature's source
# build, compiled without its assembly; or a path to Cisco's library.
OPENH264 = ["cisco"]
# The `--openh264-lib PATH` the binary being measured passes its hosts, empty for the source build.
LIB_ARGS: list[str] = []
# How a table marks a row whose host encoded with the source build. A row without an `openh264`
# field predates the flag and was source-built too.
SOURCE_BUILT = "source-built, about 3x slower"
PROFILE_LABELS = {
    "clean": "clean",
    "jitter-5": "5±5 ms",
    "jitter-15-burst": "15±15 ms, 1% burst loss",
    "jitter-30-loss2": "30±30 ms, 2% loss",
    "stall": "4 ms, 0.6 s hold every 5 s",
    "wifi-away": "Wi-Fi away: short + long holds, 2% loss",
    "wifi-away-short": "Wi-Fi away: short holds only",
    "wifi-away-long": "Wi-Fi away: long holds only",
    "wifi-away-loss": "Wi-Fi away: 2% loss only",
    "loss-0.5": "20 ms RTT, 0.5% loss",
    "loss-1": "20 ms RTT, 1% loss",
    "loss-2": "20 ms RTT, 2% loss",
    "loss-5": "20 ms RTT, 5% loss",
}


# ---------------------------------------------------------------- pure parsing and table


def netem_args(profile: str) -> list[str]:
    return ["netem", *PROFILES[profile].split(), "limit", "100000"]


def last_json_line(text: str) -> dict | None:
    """The bench prints one JSON report as its last stdout line."""
    for line in reversed(text.strip().splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                value = json.loads(line)
            except ValueError:
                continue
            if isinstance(value, dict):
                return value
    return None


def _num(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def nominal_rtt_ms(profile: str):
    """The round trip netem adds for a two-namespace profile: its delay on each direction's egress."""
    words = PROFILES.get(profile, "").split()
    if profile in LO_PROFILES or "delay" not in words:
        return None
    d = words[words.index("delay") + 1]
    return 2 * float(d[:-2]) if d.endswith("ms") else None


def stage_p95(ledger, stage: str):
    """One stage's p95 ms from a cmux.rd-stage-ledger/1 summary, or None."""
    for row in (ledger or {}).get("stages") or []:
        if isinstance(row, dict) and row.get("stage") == stage:
            return _num(row.get("p95_ms"))
    return None


def reassembly_over_rtt(ledger, rtt_ms):
    """Reassembly p95 minus RTT, ms: the screen_share_fast.reassembly_over_rtt_ms reading."""
    p95 = stage_p95(ledger, "Reassembly")
    return round(p95 - rtt_ms, 2) if p95 is not None and rtt_ms is not None else None


def reassembly_row(profile: str, passive: dict) -> dict:
    """The passive session's Reassembly p95 against the profile's netem RTT (the bench's own
    measured repair RTT kept beside it)."""
    rtt = nominal_rtt_ms(profile)
    ledger = passive.get("stage_ledger")
    return {"p95_ms": stage_p95(ledger, "Reassembly"), "rtt_ms": rtt,
            "repair_rtt_ms": passive.get("repair_rtt_ms"), "over_rtt_ms": reassembly_over_rtt(ledger, rtt)}


def ledger_of(report: dict | None):
    """The bench line's stage ledger, or None when this commit's bench has none."""
    ledger = (report or {}).get("stage_ledger")
    return ledger if isinstance(ledger, dict) else None


def summarize_passive(report: dict | None) -> dict:
    """Per-second received Mbps and host target kbps from a `--input none` bench line."""
    if not report:
        return {"ok": False}
    mbps, target, keyframes, fps = [], [], [], []
    for row in report.get("series") or []:
        b, ms = _num(row.get("bytes")), _num(row.get("duration_ms"))
        mbps.append(round(b * 8 / (ms / 1000) / 1e6, 3) if b is not None and ms else None)
        n = _num(row.get("decoded_frames"))
        fps.append(round(n / (ms / 1000), 2) if n is not None and ms else None)
        stats = row.get("host_stats") or {}
        target.append(_num(stats.get("kbps")))
        keyframes.append(_num(stats.get("keyframes")))
    seen = [k for k in keyframes if k is not None]
    seconds = _num(report.get("seconds"))
    total = _num(report.get("bytes"))
    return {
        "ok": bool(mbps) and report.get("ended") is None,
        "seconds": seconds,
        "mbps_per_s": mbps,
        "mbps_mean": round(total * 8 / seconds / 1e6, 3) if total is not None and seconds else None,
        "target_kbps_per_s": target,
        "decoded_fps_per_s": fps,
        "target_s_to_15mbps": seconds_to(target, 15_000),
        "received_s_to_15mbps": seconds_to(mbps, 15),
        **fine_rate(report.get("series_100ms")),
        "host_keyframes_delta": (seen[-1] - seen[0]) if len(seen) >= 2 else None,
        "fps": _num(report.get("fps")),
        "decoded_frames": _num(report.get("decoded_frames")),
        "decode_errors": report.get("decode_errors"),
        "first_frame_ms": _num(report.get("first_frame_ms")),
        "ended": report.get("ended"),
        "repair_rtt_ms": _num(report.get("repair_rtt_ms")),
        "stage_ledger": ledger_of(report),
    }


RATE_KBPS = 15_000  # the rate goal's line (goals/screen-share-rate-control.md), as HQ's NOW reads it
FLOOR_KBPS = 1_000  # the controller's floor: a target at or below it after the line is a fall to the floor


def fine_rate(rows) -> dict:
    """The bench's `series_100ms` rows ([ms into the window, bytes in the 100 ms bucket, host target kbps or
    null]) read the way HQ's now_screen_share_fast.time_to_rate reads a pair run's `fine` rows: seconds to the
    end of the first row whose target is at RATE_KBPS, of the first whose received rate is, and of the first
    where both are (`s_to_15mbps_100ms`, the goal's number), the lowest target from that row on, and how many
    rows after the first target sit at or below FLOOR_KBPS. Empty when the bench has no 100 ms rows."""
    if not isinstance(rows, list) or not rows:
        return {}
    fine, prev = [], 0
    for row in rows:
        if not isinstance(row, list) or len(row) != 3:
            return {}
        ms, nbytes, kbps = _num(row[0]), _num(row[1]), _num(row[2])
        if ms is None or nbytes is None:
            return {}
        fine.append((ms, round(nbytes * 8 / max(ms - prev, 1) / 1e3, 2), kbps))
        prev = ms

    def first(ok):
        return next((i for i, row in enumerate(fine) if ok(*row)), None)

    at_t = first(lambda _, m, k: k is not None and k >= RATE_KBPS)
    at_r = first(lambda _, m, k: m >= RATE_KBPS / 1000)
    both = first(lambda _, m, k: k is not None and k >= RATE_KBPS and m >= RATE_KBPS / 1000)
    seen = first(lambda _, m, k: k is not None)
    after = [k for _, _, k in fine[both:] if k is not None] if both is not None else []
    return {
        "target_s_to_15mbps_100ms": round(fine[at_t][0] / 1000, 2) if at_t is not None else None,
        "received_s_to_15mbps_100ms": round(fine[at_r][0] / 1000, 2) if at_r is not None else None,
        "s_to_15mbps_100ms": round(fine[both][0] / 1000, 2) if both is not None else None,
        "min_target_kbps_after_15mbps": min(after) if after else None,
        "floor_rows": sum(1 for _, _, k in fine[seen:] if k is not None and k <= FLOOR_KBPS) if seen is not None else 0,
        "fine_rows": len(fine),
    }


def seconds_to(series: list, level: float):
    """The 1-based second in which a per-second series first reaches level, or None."""
    return next((i + 1 for i, v in enumerate(series) if v is not None and v >= level), None)


def pct_over(sample_times, ms: float):
    """Percent of shown key samples whose key-to-decoded time exceeded ms (bench `sample_times`)."""
    g2g = [(t["decoded_ns"] - t["sent_ns"]) / 1e6 for t in sample_times or []
           if _num(t.get("decoded_ns")) is not None and _num(t.get("sent_ns")) is not None]
    return round(sum(v > ms for v in g2g) * 100 / len(g2g), 1) if g2g else None


def first_seconds_max(sample_times, seconds: float = 2.0):
    """The slowest key-to-decoded time, ms, among the presses sent in the session's first `seconds`
    (from its first press): what a new session's start keyframe costs. None without samples."""
    rows = [(t["sent_ns"], (t["decoded_ns"] - t["sent_ns"]) / 1e6) for t in sample_times or []
            if _num(t.get("decoded_ns")) is not None and _num(t.get("sent_ns")) is not None]
    if not rows:
        return None
    first = min(sent for sent, _ in rows)
    return round(max(ms for sent, ms in rows if sent - first < seconds * 1e9), 1)


def summarize_key(report: dict | None) -> dict:
    """Key press to decoded marker from a `--input key` bench line."""
    if not report:
        return {"ok": False}
    g2g = report.get("g2g_ms") or {}
    stats = report.get("host_stats_last") or {}
    return {
        "ok": bool(g2g.get("n")),
        "n": g2g.get("n"),
        "p50_ms": _num(g2g.get("p50")),
        "p95_ms": _num(g2g.get("p95")),
        "lost": report.get("lost"),
        "stalls_ms": report.get("stalls_ms"),
        "mbit_per_s": _num(report.get("mbit_per_s")),
        "frames_per_s": _num(report.get("frames_per_s")),
        "pct_over_50ms": pct_over(report.get("sample_times"), 50),
        "first_2s_max_ms": first_seconds_max(report.get("sample_times")),
        "target_kbps_last": _num(stats.get("kbps")),
        "host_loss_pct_last": _num(stats.get("loss_pct")),
        "ended": report.get("ended"),
        "stage_ledger": ledger_of(report),
    }


def wire_summary(samples: list[tuple[float, int, int]]) -> dict:
    """Per-second Mbps from (monotonic s, viewer rx bytes, viewer tx bytes) veth counter samples.

    The viewer veth's counters are every byte on the wire after netem, all kinds together
    (media, FEC, probes, control, feedback and IP/UDP headers). The bench's own media + FEC
    count is `passive.mbps_per_s`; the difference is the rest."""
    down, up = [], []
    for (t0, r0, x0), (t1, r1, x1) in zip(samples, samples[1:]):
        dt = t1 - t0
        if dt > 0:
            down.append(round((r1 - r0) * 8 / dt / 1e6, 3))
            up.append(round((x1 - x0) * 8 / dt / 1e6, 3))
    return {"down_mbps_per_s": down, "up_mbps_per_s": up,
            "source": "viewer veth rx/tx bytes (all datagram kinds, with headers)"}


def wifi_away_schedule(seed: int = WIFI_AWAY_SEED, seconds: float = WIFI_AWAY_SECONDS) -> dict:
    """The wifi-away hold schedule: [start s, length s] pairs, the same for every run of a seed.

    Short holds: every 0.53 s, 50-100 ms (uniform). Long holds: gaps lognormal with median 3.4 s
    clipped to 0.5-11 s, lengths normal around 455 ms clipped to 300-580 ms."""
    rng = random.Random(seed)
    short, t = [], 0.53
    while t < seconds:
        short.append([round(t, 3), round(rng.uniform(0.05, 0.10), 3)])
        t += 0.53
    long, t = [], 0.0
    while True:
        t += min(11.0, max(0.5, rng.lognormvariate(math.log(3.4), 0.8)))
        if t >= seconds:
            break
        length = min(0.58, max(0.30, rng.gauss(0.455, 0.07)))
        long.append([round(t, 3), round(length, 3)])
        t += length
    return {"schema": "cmux.rd-netem-holds/1", "seed": seed, "seconds": seconds, "base_delay_ms": 4,
            "loss_pct": 2.0, "short": short, "long": long}


def merge_holds(pairs: list) -> list[tuple[float, float]]:
    """[start, length] pairs as non-overlapping (start, end) intervals, in order."""
    out: list[list[float]] = []
    for start, end in sorted((a, a + b) for a, b in pairs):
        if out and start <= out[-1][1]:
            out[-1][1] = max(out[-1][1], end)
        else:
            out.append([start, end])
    return [(a, b) for a, b in out]


def profile_holds(profile: str, schedule: dict | None = None) -> tuple[list[tuple[float, float]], float, float]:
    """(holds as (start, end) s, schedule period s, loss %) for a LO_PROFILES profile."""
    if profile == "stall":
        return [(k * STALL_PERIOD_S, k * STALL_PERIOD_S + STALL_HOLD_S) for k in range(1, 2)], STALL_PERIOD_S, 0.0
    schedule = schedule or json.loads(HOLDS_FILE.read_text())
    pick = {"wifi-away": ("short", "long"), "wifi-away-short": ("short",), "wifi-away-long": ("long",),
            "wifi-away-loss": ()}[profile]
    loss = schedule["loss_pct"] if profile in ("wifi-away", "wifi-away-loss") else 0.0
    return merge_holds([h for kind in pick for h in schedule[kind]]), schedule["seconds"], loss


def target_drawdown(target: list) -> dict:
    """The largest fall of a per-second target series: from its running peak to the lowest value
    after it, how many seconds the fall took, and how many seconds until it was back at the peak."""
    values = [v for v in target if v is not None]
    best = {"peak_kbps": None, "trough_kbps": None, "drop_pct": 0.0, "fall_s": None, "recover_s": None,
            "seconds_falling": sum(b < a for a, b in zip(values, values[1:]))}
    peak_i = 0
    for i, v in enumerate(values):
        if v > values[peak_i]:
            peak_i = i
        drop = (values[peak_i] - v) / values[peak_i] * 100 if values[peak_i] else 0.0
        if drop > best["drop_pct"]:
            back = next((j for j in range(i + 1, len(values)) if values[j] >= values[peak_i]), None)
            best.update(peak_kbps=values[peak_i], trough_kbps=v, drop_pct=round(drop, 1), fall_s=i - peak_i,
                        recover_s=(back - i) if back is not None else None)
    return best


def gate_wait(timing_text: str) -> dict | None:
    """Gate wait (damage seen until the gate released the encode), ms, from the host's timing log."""
    waits = []
    for line in timing_text.splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if isinstance(row, dict) and _num(row.get("damage_us")) is not None and _num(row.get("release_us")) is not None:
            waits.append((row["release_us"] - row["damage_us"]) / 1000)
    waits.sort()
    if not waits:
        return None
    return {"n": len(waits), "p50_ms": round(waits[len(waits) // 2], 2),
            "p95_ms": round(waits[min(len(waits) - 1, int(len(waits) * 0.95))], 2)}


def lo_table(rows: list[dict]) -> str:
    out = ["| cmux-rd | profile | target: peak → trough kbps (drop %), fall s, back to peak s, seconds falling "
           "| decoded fps median | gate wait p50 / p95 ms | key p50 / p95 ms | keys > 50 ms | holds |",
           "|" + "---|" * 8]
    for r in rows:
        if not str(r.get("profile", "")).startswith("wifi-away") or r.get("error"):
            continue
        d, key, passive = r.get("drawdown") or {}, r.get("key") or {}, r.get("passive") or {}
        fps = [v for v in passive.get("decoded_fps_per_s") or [] if v is not None]
        gate = r.get("gate_wait") or {}
        out.append(f"| {rd_cell(r)} | {PROFILE_LABELS.get(r['profile'], r['profile'])} "
                   f"| {_fmt(d.get('peak_kbps'))} → {_fmt(d.get('trough_kbps'))} ({_fmt(d.get('drop_pct'))}%), "
                   f"{_fmt(d.get('fall_s'))}, {_fmt(d.get('recover_s'))}, {_fmt(d.get('seconds_falling'))} "
                   f"| {f'{statistics.median(fps):.1f}' if fps else '–'} "
                   f"| {_fmt(gate.get('p50_ms'))} / {_fmt(gate.get('p95_ms'))} "
                   f"| {_fmt(key.get('p50_ms'))} / {_fmt(key.get('p95_ms'))} | {_fmt(key.get('pct_over_50ms'))}% "
                   f"| {_fmt(r.get('holds_applied'))} |")
    return "\n".join(out) + "\n" if len(out) > 2 else ""


def stall_metrics(report: dict | None, stalls: list[dict]) -> list[dict]:
    """Per stall: the host target just before and after, the first fresh decoded frame, fps after.

    `stalls` are {"start_us", "end_us"} on CLOCK_MONOTONIC and {"start_ms", "end_ms"} on the wall
    clock. The bench's `decode_records` ({"release_us": host capture time, "decoded_us"}) and its
    per-second `series` ({"unix_ms": the second's end, "host_stats": {"kbps"}}) give the rest.
    A frame is fresh when the host captured it at or after the stall's end."""
    report = report or {}
    records = sorted((r for r in report.get("decode_records") or []
                      if _num(r.get("release_us")) is not None and _num(r.get("decoded_us")) is not None),
                     key=lambda r: r["decoded_us"])
    series = [r for r in report.get("series") or [] if _num(r.get("unix_ms")) is not None]
    def target_at_or_before(ms):
        rows = [r for r in series if r["unix_ms"] <= ms]
        return _num((rows[-1].get("host_stats") or {}).get("kbps")) if rows else None
    def targets_between(a, b):
        return [_num((r.get("host_stats") or {}).get("kbps")) for r in series if a < r["unix_ms"] <= b]
    out = []
    for st in stalls:
        start, end = st["start_us"], st["end_us"]
        fresh = next((r for r in records if r["release_us"] >= end), None)
        after = [t for t in targets_between(st["end_ms"] + 1000, st["end_ms"] + 2000) if t is not None]
        window = [t for t in targets_between(st["start_ms"], st["end_ms"] + 3000) if t is not None]
        out.append({
            "start_us": start, "end_us": end,
            "target_before_kbps": target_at_or_before(st["start_ms"]),
            "target_after_kbps": after[0] if after else None,
            "target_min_within_3s_kbps": min(window) if window else None,
            "fresh_frame_ms": round((fresh["decoded_us"] - end) / 1000, 2) if fresh else None,
            "fps_second_after": sum(end <= r["decoded_us"] < end + 1_000_000 for r in records),
            # Evidence the hold happened: decodes inside the hold (after its first 50 ms) and the burst.
            "decoded_during_hold": sum(start + 50_000 <= r["decoded_us"] < end for r in records),
            "decoded_in_100ms_after": sum(end <= r["decoded_us"] < end + 100_000 for r in records),
        })
    return out


def stall_table(rows: list[dict]) -> str:
    out = ["| cmux-rd | stall | target kbps before → after (min in 3 s) | first fresh frame ms after release "
           "| fps in the second after | decodes during hold / in 100 ms after |", "|" + "---|" * 6]
    for r in rows:
        for i, st in enumerate(r.get("stalls") or [], 1):
            out.append(f"| {rd_cell(r)} | {i} | {_fmt(st.get('target_before_kbps'))} → "
                       f"{_fmt(st.get('target_after_kbps'))} ({_fmt(st.get('target_min_within_3s_kbps'))}) "
                       f"| {_fmt(st.get('fresh_frame_ms'))} | {_fmt(st.get('fps_second_after'))} "
                       f"| {_fmt(st.get('decoded_during_hold'))} / {_fmt(st.get('decoded_in_100ms_after'))} |")
    return "\n".join(out) + "\n" if len(out) > 2 else ""


def count_idrs(timing_text: str) -> dict:
    """Encoded frames and IDRs in a slice of the host's CMUX_RD_TIMING_LOG.

    `reasons` counts each IDR's `idr_reason` (or `force_idr`) for a host that logs one. No host
    does yet (`Timing::frame` in cmux-rd-host's stream.rs writes only `idr`), so today every IDR
    counts under "unlogged"."""
    frames = idrs = 0
    reasons: dict[str, int] = {}
    for line in timing_text.splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue  # a line the host was still writing
        if not isinstance(row, dict) or not isinstance(row.get("idr"), bool):
            continue  # input lines carry no encode
        if (_num(row.get("encoded_bytes")) or 0) <= 0:
            continue
        frames += 1
        idrs += row["idr"]
        if row["idr"]:
            reason = row.get("idr_reason")
            if reason is None and isinstance(row.get("force_idr"), bool):
                reason = "requested" if row["force_idr"] else "encoder"
            reason = str(reason) if reason is not None else "unlogged"
            reasons[reason] = reasons.get(reason, 0) + 1
    return {"frames": frames, "idrs": idrs, "reasons": reasons}


def _fmt(value, digits=1):
    if value is None:
        return "–"
    if isinstance(value, float):
        return f"{value:.{digits}f}"
    return str(value)


def rd_cell(r: dict) -> str:
    """The cmux-rd column: the commit, marked when its host encoded with the source build."""
    commit = f"`{str(r.get('commit', '?'))[:12]}`"
    return commit if r.get("openh264") == "cisco" else f"{commit} ({SOURCE_BUILT})"


def _series(values, digits=1, limit=30):
    shown = [_fmt(v, digits) for v in values[:limit]]
    return " ".join(shown) + (" …" if len(values) > limit else "") if shown else "–"


def markdown_table(rows: list[dict]) -> str:
    head = ("| cmux-rd | profile | key p50 / p95 ms (lost) | Mbps median (min–max) | Mbps per second "
            "| target kbps per second | wire Mbps down median (all kinds) | s to 15 Mbps target / received "
            "| decoded fps median "
            "| IDRs / frames passive, key (reasons) | stage ledger | Reassembly p95 − RTT ms (p95, RTT) |")
    out = [head, "|" + "---|" * 12]
    for r in rows:
        if r.get("error"):
            out.append(f"| `{r.get('commit', '?')[:12]}` | {PROFILE_LABELS.get(r.get('profile'), r.get('profile'))} "
                       f"| error: {' '.join(str(r['error']).split())[:120]} | | | | | | | | | |")
            continue
        key, passive = r.get("key") or {}, r.get("passive") or {}
        mbps = [v for v in passive.get("mbps_per_s") or [] if v is not None]
        target = [v for v in passive.get("target_kbps_per_s") or []]
        spread = (f"{statistics.median(mbps):.2f} ({min(mbps):.2f}–{max(mbps):.2f})" if mbps else "–")
        def idr_cell(c):
            c = c or {}
            why = ", ".join(f"{k} {v}" for k, v in sorted((c.get("reasons") or {}).items()))
            return f"{_fmt(c.get('idrs'))}/{_fmt(c.get('frames'))}" + (f" ({why})" if why else "")
        idr = f"{idr_cell(r.get('idr_passive'))}, {idr_cell(r.get('idr_key'))}"
        fps = [v for v in passive.get("decoded_fps_per_s") or [] if v is not None]
        fps_cell = f"{statistics.median(fps):.1f}" if fps else _fmt(passive.get("fps"))
        down = (r.get("wire") or {}).get("down_mbps_per_s") or []
        wire_cell = f"{statistics.median(down):.2f}" if down else "–"
        t15 = f"{_fmt(passive.get('target_s_to_15mbps'))} / {_fmt(passive.get('received_s_to_15mbps'))}"
        if passive.get("fine_rows"):
            t15 += (f" (100 ms: {_fmt(passive.get('target_s_to_15mbps_100ms'), 2)} / "
                    f"{_fmt(passive.get('received_s_to_15mbps_100ms'), 2)}, both {_fmt(passive.get('s_to_15mbps_100ms'), 2)}"
                    f"; floor {passive.get('floor_rows')})")
        ledgers = [x for x in (passive.get("stage_ledger"), key.get("stage_ledger")) if x]
        ledger = "yes" if ledgers else "no"
        reasm = r.get("reassembly") or {}
        reasm_cell = (f"{_fmt(reasm.get('over_rtt_ms'), 2)} ({_fmt(reasm.get('p95_ms'), 2)}, "
                      f"{_fmt(reasm.get('rtt_ms'), 1)})" if reasm.get("p95_ms") is not None else "–")
        out.append(
            f"| {rd_cell(r)} | {PROFILE_LABELS.get(r['profile'], r['profile'])} "
            f"| {_fmt(key.get('p50_ms'))} / {_fmt(key.get('p95_ms'))} ({_fmt(key.get('lost'))}) "
            f"| {spread} | {_series(passive.get('mbps_per_s') or [], 1)} "
            f"| {_series(target, 0)} | {wire_cell} | {t15} | {fps_cell} | {idr} | {ledger} | {reasm_cell} |")
    return "\n".join(out) + "\n"


def read_rows(path: Path) -> list[dict]:
    rows = []
    for line in path.read_text().splitlines():
        if line.strip():
            rows.append(json.loads(line))
    return rows


# ---------------------------------------------------------------- privileged plumbing


def priv(cmd: list[str]) -> list[str]:
    return cmd if os.geteuid() == 0 else ["sudo", "-n", *cmd]


def run(cmd, check=True, **kw):
    return subprocess.run(cmd, check=check, capture_output=True, text=True, **kw)


class Rig:
    """Two namespaces and a veth, named after this process so parallel runs never collide."""

    def __init__(self):
        tag = os.getpid()
        self.host_ns, self.view_ns = f"rdnh-{tag}", f"rdnv-{tag}"
        self.host_dev, self.view_dev = f"rdh{tag % 100000}", f"rdv{tag % 100000}"

    def up(self):
        run(priv(["ip", "netns", "add", self.host_ns]))
        run(priv(["ip", "netns", "add", self.view_ns]))
        run(priv(["ip", "link", "add", self.host_dev, "netns", self.host_ns, "type", "veth",
                  "peer", "name", self.view_dev, "netns", self.view_ns]))
        for ns, dev, ip in ((self.host_ns, self.host_dev, HOST_IP), (self.view_ns, self.view_dev, VIEW_IP)):
            run(priv(["ip", "netns", "exec", ns, "ip", "link", "set", "lo", "up"]))
            run(priv(["ip", "netns", "exec", ns, "ip", "addr", "add", f"{ip}/24", "dev", dev]))
            run(priv(["ip", "netns", "exec", ns, "ip", "link", "set", dev, "mtu", "1500", "up"]))
            # Segmentation offload would hand netem 64 KB super-packets instead of datagrams.
            run(priv(["ip", "netns", "exec", ns, "ethtool", "-K", dev, "gso", "off", "tso", "off", "gro", "off"]),
                check=False)

    def shape(self, profile: str) -> list[str]:
        lines = []
        links = (((self.host_ns, "lo"),) if profile in LO_PROFILES
                 else ((self.host_ns, self.host_dev), (self.view_ns, self.view_dev)))
        for ns, dev in links:
            run(priv(["ip", "netns", "exec", ns, "tc", "qdisc", "replace", "dev", dev, "root", *netem_args(profile)]))
            lines.append(run(priv(["ip", "netns", "exec", ns, "tc", "qdisc", "show", "dev", dev])).stdout.strip())
        return lines

    def down(self):
        for ns in (self.host_ns, self.view_ns):
            run(priv(["ip", "netns", "del", ns]), check=False)

    def unshape_lo(self):
        run(priv(["ip", "netns", "exec", self.host_ns, "tc", "qdisc", "del", "dev", "lo", "root"]), check=False)

    def spawn(self, ns: str, argv: list[str], env: dict | None = None, token: Path | None = None,
              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) -> subprocess.Popen:
        # sudo closes inherited descriptors, so the token reaches fd 3 inside the namespace, as a
        # pipe: cmux-rd refuses a token fd that is a file.
        inner = ["env", *(f"{k}={v}" for k, v in (env or {}).items())]
        if token is not None:
            inner += ["bash", "-c", 'exec "$@" 3< <(cat "$0")', str(token)]
        return subprocess.Popen(priv(["ip", "netns", "exec", ns, *inner, *argv]),
                                stdout=stdout, stderr=stderr, start_new_session=True)


class HoldDriver:
    """Holds every packet on the host namespace's `lo` during each (start, end) interval of
    `holds` (seconds from start(), repeating every `period_s`), then releases them at once, by
    toggling netem's delay: during a hold it lowers the delay every 10 ms to (hold end - now) +
    4 ms, so each held packet is due at the hold's end. `loss_pct` stays on throughout. One
    `tc -batch -` process takes the changes; each applied hold lands in `stalls`."""

    def __init__(self, rig: "Rig", holds: list[tuple[float, float]], period_s: float, loss_pct: float = 0.0):
        self.rig, self.holds, self.period_s, self.loss = rig, holds, period_s, loss_pct
        self.stalls, self.done = [], threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.tc = None

    def set_delay(self, ms: float):
        loss = f" loss random {self.loss:g}%" if self.loss else ""
        self.tc.stdin.write(f"qdisc change dev lo root netem delay {ms:.1f}ms{loss} limit 100000\n".encode())
        self.tc.stdin.flush()

    def run(self):
        self.tc = subprocess.Popen(priv(["ip", "netns", "exec", self.rig.host_ns, "tc", "-force", "-batch", "-"]),
                                   stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        t0 = time.monotonic_ns()
        try:
            for cycle in range(10_000):
                for a, b in self.holds:
                    start_ns = t0 + int((cycle * self.period_s + a) * 1e9)
                    end_ns = t0 + int((cycle * self.period_s + b) * 1e9)
                    if self.done.wait(max(0.0, (start_ns - time.monotonic_ns()) / 1e9)):
                        return
                    start_ms = time.time() * 1000 - (time.monotonic_ns() - start_ns) / 1e6
                    while (left := end_ns - time.monotonic_ns()) > 0:
                        self.set_delay(4 + left / 1e6)
                        time.sleep(0.01)
                    self.set_delay(4)
                    self.stalls.append({"start_us": start_ns // 1000, "end_us": end_ns // 1000, "start_ms": start_ms,
                                        "end_ms": start_ms + (end_ns - start_ns) / 1e6})
                if not self.holds and self.done.wait(self.period_s):
                    return
        finally:
            self.tc.stdin.close()
            self.tc.wait(timeout=10)

    def start(self):
        self.thread.start()

    def stop(self):
        self.done.set()
        if self.thread.ident is not None:
            self.thread.join(timeout=10)


class WireSampler:
    """Reads the viewer veth's byte counters once a second while a bench session runs."""

    def __init__(self, rig: "Rig"):
        self.rig, self.samples, self.done = rig, [], threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)

    def read(self):
        out = run(priv(["ip", "netns", "exec", self.rig.view_ns, "cat",
                        f"/sys/class/net/{self.rig.view_dev}/statistics/rx_bytes",
                        f"/sys/class/net/{self.rig.view_dev}/statistics/tx_bytes"]), check=False).stdout.split()
        if len(out) == 2:
            self.samples.append((time.monotonic(), int(out[0]), int(out[1])))

    def run(self):
        while not self.done.is_set():
            self.read()
            self.done.wait(1.0)

    def start(self):
        self.thread.start()

    def stop(self):
        self.done.set()
        self.thread.join(timeout=5)


def stop(proc: subprocess.Popen | None):
    """Stops a child this script started (by its own pid; sudo forwards the signal)."""
    if proc is None or proc.poll() is not None:
        return
    proc.send_signal(signal.SIGTERM)
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


# ---------------------------------------------------------------- build


def ensure_deps():
    run(priv(["apt-get", "update", "-qq"]))
    run(priv(["apt-get", "install", "-y", "-qq", "--no-install-recommends", "build-essential", "pkg-config",
              "libssl-dev", "nasm", "curl", "iproute2", "ethtool", "xvfb", "x11-xkb-utils"]))


# What the build checks out: the crates, the vendored crates cmux-tui/Cargo.toml points at by path
# (smoltcp, crossterm) and the build-support sources build scripts read; a sparse set without one
# fails cargo's dependency load.
SPARSE_PATHS = ("cmux-tui/crates", "cmux-tui/vendor", "cmux-tui/build-support")


def build(commit: str, work: Path, repo_url: str) -> Path:
    src = work / f"src-{commit[:12]}"
    if src.exists():
        shutil.rmtree(src)
    src.mkdir(parents=True)
    git = ["git", "-C", str(src)]
    run(git + ["init", "-q"])
    run(git + ["remote", "add", "origin", repo_url])
    run(git + ["fetch", "-q", "--depth=1", "--filter=blob:none", "origin", commit])
    run(git + ["sparse-checkout", "set", *SPARSE_PATHS])
    run(git + ["checkout", "-q", "--detach", commit])
    full = run(git + ["rev-parse", "HEAD"]).stdout.strip()
    if not full.startswith(commit):
        raise SystemExit(f"fetched {full}, asked for {commit}")
    found = re.search(r'channel\s*=\s*"([^"]+)"', (src / "cmux-tui/rust-toolchain.toml").read_text())
    if not found:
        raise SystemExit(f"{commit}: no toolchain channel in cmux-tui/rust-toolchain.toml")
    toolchain = found.group(1)
    env = dict(os.environ, RUSTUP_TOOLCHAIN=toolchain, CARGO_TARGET_DIR=str(work / "target"))
    cargo_bin = Path(os.environ.get("CARGO_HOME", Path.home() / ".cargo")) / "bin"
    env["PATH"] = f"{cargo_bin}:{env['PATH']}"
    if not shutil.which("rustup", path=env["PATH"]):
        installer = work / "rustup-init.sh"
        subprocess.run(["curl", "--fail", "-sS", "https://sh.rustup.rs", "-o", str(installer)], check=True)
        subprocess.run(["sh", str(installer), "-y", "--profile", "minimal", "--default-toolchain", "none",
                        "--no-modify-path"], check=True)
    subprocess.run(["rustup", "toolchain", "install", toolchain, "--profile", "minimal"], check=True, env=env)
    t0 = time.time()
    # The release build's features plus the bench viewer; `portal` (Wayland capture through PipeWire)
    # is left out like cmux-rd-release.yml does: Xvfb needs none of it.
    subprocess.run(["cargo", "build", "--release", "--locked", "--bin", "cmux-rd", "--no-default-features",
                    "--features", BUILD_FEATURES, "--manifest-path",
                    str(src / "cmux-tui/crates/cmux-rd-host/Cargo.toml")], check=True, env=env)
    print(f"rd-netem-linux: built {full[:12]} in {time.time() - t0:.0f} s", file=sys.stderr, flush=True)
    out = work / "bin" / f"cmux-rd-{full}"
    out.parent.mkdir(exist_ok=True)
    shutil.copy2(work / "target/release/cmux-rd", out)
    shutil.rmtree(src)
    return out


# ---------------------------------------------------------------- measure


def wait_for(path: Path, needle: str, proc: subprocess.Popen, seconds: float) -> bool:
    deadline = time.time() + seconds
    while time.time() < deadline:
        if path.exists() and needle in path.read_text(errors="replace"):
            return True
        if proc.poll() is not None:
            return False
        time.sleep(0.1)
    return False


def x_root_children(display: str) -> int | None:
    """How many windows the X server at DISPLAY has under its root, through libX11; None while it does not
    accept a connection."""
    x = ctypes.CDLL(ctypes.util.find_library("X11") or "libX11.so.6")
    x.XOpenDisplay.restype = ctypes.c_void_p
    x.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x.XDefaultRootWindow.restype = ctypes.c_ulong
    x.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
    x.XQueryTree.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong),
                             ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_void_p),
                             ctypes.POINTER(ctypes.c_uint)]
    x.XFree.argtypes = [ctypes.c_void_p]
    x.XCloseDisplay.argtypes = [ctypes.c_void_p]
    dpy = x.XOpenDisplay(display.encode())
    if not dpy:
        return None
    try:
        root, parent, children, count = ctypes.c_ulong(), ctypes.c_ulong(), ctypes.c_void_p(), ctypes.c_uint()
        if not x.XQueryTree(dpy, x.XDefaultRootWindow(dpy), ctypes.byref(root), ctypes.byref(parent),
                            ctypes.byref(children), ctypes.byref(count)):
            return 0
        if children:
            x.XFree(children)
        return count.value
    finally:
        x.XCloseDisplay(dpy)


def wait_x(display: str, proc: subprocess.Popen, seconds: float, window: bool = False) -> str | None:
    """Until the X server at DISPLAY accepts a connection (and, with WINDOW, has a window under its root: the
    testapp's). None when it did; else what never happened."""
    deadline = time.time() + seconds
    while time.time() < deadline:
        if proc.poll() is not None:
            return f"{'testapp' if window else 'Xvfb'} on {display} exited ({proc.returncode})"
        count = x_root_children(display)
        if count is not None and (not window or count > 0):
            return None
        time.sleep(0.05)
    return (f"no window on {display} in {seconds:g} s (the testapp never mapped one)" if window
            else f"Xvfb on {display} accepted no connection in {seconds:g} s")


def wait_port_free(rig: Rig, seconds: float = 10.0) -> bool:
    """Until nothing in the host namespace listens on PORT (the stopped host let it go)."""
    deadline = time.time() + seconds
    while time.time() < deadline:
        listed = run(priv(["ip", "netns", "exec", rig.host_ns, "ss", "-Hlntu", f"sport = :{PORT}"]), check=False)
        if listed.returncode == 0 and not listed.stdout.strip():
            return True
        time.sleep(0.05)
    print(f"rd-netem-linux: port {PORT} still bound {seconds:g} s after the host stopped", file=sys.stderr, flush=True)
    return False


def bench(rig: Rig, binary: Path, token: Path, args: list[str], timeout: float,
          loopback: bool = False) -> tuple[dict | None, str]:
    addr = f"127.0.0.1:{PORT}" if loopback else f"{HOST_IP}:{PORT}"
    argv = [str(binary), "bench", "--addr", addr, "--carrier", "udp", "--user", "owner",
            "--token-fd", "3", *(["--eval-local", "1"] if loopback else []), *args]
    proc = rig.spawn(rig.host_ns if loopback else rig.view_ns, argv, token=token,
                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        out, err = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        stop(proc)
        out, err = proc.communicate()
        err = (err or b"") + b"\nrd-netem-linux: bench timed out"
    return last_json_line(out.decode(errors="replace")), err.decode(errors="replace")[-800:]


def measure_profile(rig: Rig, binary: Path, commit: str, profile: str, scratch: Path, display: str,
                    passive_s: int, samples: int) -> dict:
    row = {"schema": SCHEMA, "commit": commit, "profile": profile, "netem_each_direction": PROFILES[profile],
           "workload": "motion", "carrier": "udp", "host_args": HOST_ARGS,
           "openh264": "cisco" if LIB_ARGS else "source"}
    row["qdisc"] = rig.shape(profile)
    if profile in LO_PROFILES:
        return measure_lo(rig, binary, row, scratch, display, passive_s, samples)
    # The token lives in the private 0700 scratch, never under --out (an uploaded artifact).
    token = scratch / "token"
    token.write_text(os.urandom(32).hex())
    token.chmod(0o600)
    timing = scratch / f"timing-{profile}.jsonl"
    host_log = scratch / f"host-{profile}.log"
    timing.touch()
    host_log.touch()
    with open(host_log, "wb") as log:
        host = rig.spawn(rig.host_ns, [str(binary), "host", "--owner", "owner", "--bind", HOST_IP,
                                       "--single-tenant-overlay", "1", "--display", display, "--port", str(PORT),
                                       "--profile", "baseline", "--token-fd", "3", *LIB_ARGS, *HOST_STATS_ARGS, *HOST_ARGS],
                         env={"CMUX_RD_TIMING_LOG": str(timing)}, token=token, stdout=log, stderr=log)
    try:
        if not wait_for(host_log, "listening", host, 20):
            row["error"] = "host did not listen: " + host_log.read_text(errors="replace")[-600:]
            return row
        start = timing.stat().st_size
        wire = WireSampler(rig)
        wire.start()
        passive, perr = bench(rig, binary, token, ["--input", "none", "--duration-s", str(passive_s)], passive_s + 60)
        wire.stop()
        row["wire"] = wire_summary(wire.samples)
        mid = timing.stat().st_size
        key, kerr = bench(rig, binary, token, ["--input", "key", "--samples", str(samples)], samples * 3 + 90)
        end = timing.stat().st_size
        data = timing.read_bytes()  # st_size offsets are bytes: slice bytes, then decode
        row["passive"] = summarize_passive(passive)
        row["key"] = summarize_key(key)
        row["idr_passive"] = count_idrs(data[start:mid].decode(errors="replace"))
        row["idr_key"] = count_idrs(data[mid:end].decode(errors="replace"))
        row["reassembly"] = reassembly_row(row["profile"], row["passive"])
        if not row["passive"]["ok"]:
            row["passive"]["stderr"] = perr
        if not row["key"]["ok"]:
            row["key"]["stderr"] = kerr
        return row
    finally:
        stop(host)
        wait_port_free(rig)  # the next host binds the same port


def measure_lo(rig: Rig, binary: Path, row: dict, scratch: Path, display: str, passive_s: int,
               samples: int) -> dict:
    """LO_PROFILES: host and viewer in the host namespace over its own `lo` (netem there delays each
    direction once, 4 ms), so the bench's `--eval-local` decode records share the host's clock.
    `stall` runs the passive session and times the first fresh frame after each release; the
    wifi-away profiles run the passive and then the key session, both under the holds."""
    profile = row["profile"]
    row["topology"] = "host namespace lo (one netem qdisc; each direction crosses it once)"
    holds, period, loss = profile_holds(profile)
    row["hold_method"] = "netem delay lowered every 10 ms to (hold end - now) + 4 ms: held, then one burst"
    if profile != "stall":
        row["holds_file"] = {"path": HOLDS_FILE.name, "seed": json.loads(HOLDS_FILE.read_text())["seed"]}
    token = scratch / "token"
    token.write_text(os.urandom(32).hex())
    token.chmod(0o600)
    timing, host_log = scratch / f"timing-{profile}.jsonl", scratch / f"host-{profile}.log"
    timing.touch()
    with open(host_log, "wb") as log:
        host = rig.spawn(rig.host_ns, [str(binary), "host", "--owner", "owner", "--bind", "127.0.0.1",
                                       "--display", display, "--port", str(PORT), "--profile", "baseline",
                                       "--token-fd", "3", *LIB_ARGS, *HOST_STATS_ARGS, *HOST_ARGS],
                         env={"CMUX_RD_TIMING_LOG": str(timing)}, token=token, stdout=log, stderr=log)
    driver = HoldDriver(rig, holds, period, loss)
    try:
        if not wait_for(host_log, "listening", host, 20):
            row["error"] = "host did not listen: " + host_log.read_text(errors="replace")[-600:]
            return row
        seconds = max(passive_s, 32 if profile == "stall" else 40)
        driver.start()
        passive, perr = bench(rig, binary, token, ["--input", "none", "--duration-s", str(seconds)],
                              seconds + 60, loopback=True)
        mid = timing.stat().st_size
        row["passive"] = summarize_passive(passive)
        if not row["passive"]["ok"]:
            row["passive"]["stderr"] = perr
        if profile == "stall":
            driver.stop()
            row["stall_period_s"], row["stall_hold_s"] = STALL_PERIOD_S, STALL_HOLD_S
            row["stalls"] = stall_metrics(passive, driver.stalls)
            row["key"] = {"skipped": "the stall profile measures the passive session only"}
        else:
            key, kerr = bench(rig, binary, token, ["--input", "key", "--samples", str(samples)],
                              samples * 3 + 90, loopback=True)
            driver.stop()
            row["key"] = summarize_key(key)
            if not row["key"]["ok"]:
                row["key"]["stderr"] = kerr
            row["drawdown"] = target_drawdown(row["passive"].get("target_kbps_per_s") or [])
            row["holds_applied"] = len(driver.stalls)
        data = timing.read_bytes()
        row["idr_passive"] = count_idrs(data[:mid].decode(errors="replace"))
        row["gate_wait"] = gate_wait(data[:mid].decode(errors="replace"))
        return row
    finally:
        driver.stop()
        stop(host)
        rig.unshape_lo()
        wait_port_free(rig)  # the next host binds the same port


def openh264_lib(binary: Path, scratch: Path) -> list[str]:
    """The `cmux-rd host` flags for OPENH264: Cisco's library, through the measured binary's own
    installer (it checks the pinned SHA-256) or at a given path, or none for the source build."""
    choice = OPENH264[0]
    if choice == "source":
        return []
    if choice == "cisco":
        cmd = [str(binary), "openh264-install", "--dir", str(scratch / "openh264")]
        printed = [line for line in run(cmd, timeout=300).stdout.splitlines() if line.strip()]
        if not printed:
            raise subprocess.CalledProcessError(0, cmd, stderr="printed no library path")
        choice = printed[-1]
    return ["--openh264-lib", choice]


def measure_binary(binary: Path, commit: str, profiles: list[str], out: Path, args) -> list[dict]:
    rig = Rig()
    rig.down()
    # Private scratch (token, logs); --keep-logs copies only the logs into --out afterwards.
    scratch = Path(tempfile.mkdtemp(prefix=f"rd-netem-{commit[:12]}-"))
    rows, procs = [], []
    try:
        try:
            LIB_ARGS[:] = openh264_lib(binary, scratch)
            rig.up()
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            step = "openh264" if error.cmd[:2] == [str(binary), "openh264-install"] else "netns setup"
            for profile in profiles:
                row = {"schema": SCHEMA, "commit": commit, "profile": profile,
                       "error": f"{step}: {error.cmd}: {(error.stderr or '').strip()}"}
                print(json.dumps(row), flush=True)
                with open(out / "results.jsonl", "a") as f:
                    f.write(json.dumps(row) + "\n")
                rows.append(row)
            return rows
        display = f":{170 + os.getpid() % 50}"
        procs.append(rig.spawn(rig.host_ns, ["Xvfb", display, "-screen", "0", "1920x1080x24", "-nolisten", "tcp"]))
        x_error = wait_x(display, procs[-1], 20)
        if x_error is None:
            procs.append(rig.spawn(rig.host_ns, [str(binary), "testapp", "--display", display, "--workload",
                                                 "motion"]))
            x_error = wait_x(display, procs[-1], 20, window=True)
        for profile in profiles:
            try:
                if x_error:
                    raise RuntimeError(x_error)
                row = measure_profile(rig, binary, commit, profile, scratch, display, args.passive_s, args.samples)
            except Exception as error:  # noqa: BLE001 - one profile's failure is that row's data
                row = {"schema": SCHEMA, "commit": commit, "profile": profile, "error": repr(error)}
            row["kernel"] = os.uname().release
            line = json.dumps(row)
            print(line, flush=True)
            with open(out / "results.jsonl", "a") as f:
                f.write(line + "\n")
            rows.append(row)
    finally:
        for proc in reversed(procs):
            stop(proc)
        rig.down()
        if args.keep_logs:
            keep = out / f"logs-{commit[:12]}"
            keep.mkdir(exist_ok=True)
            for log in scratch.glob("*.log*"):
                shutil.copy2(log, keep / log.name)
            for log in scratch.glob("timing-*.jsonl"):
                shutil.copy2(log, keep / log.name)
        shutil.rmtree(scratch, ignore_errors=True)
    return rows


def main(argv: list[str]) -> int:
    if argv[:1] == ["holds"]:
        # holds [SEED [SECONDS]]: print the wifi-away schedule (wifi-away-holds.json is seed 7, 120 s).
        seed = int(argv[1]) if len(argv) > 1 else WIFI_AWAY_SEED
        seconds = float(argv[2]) if len(argv) > 2 else WIFI_AWAY_SECONDS
        print(json.dumps(wifi_away_schedule(seed, seconds), indent=1))
        return 0
    if argv[:1] == ["table"]:
        if len(argv) != 2:
            raise SystemExit("usage: rd-netem-linux.py table RESULTS.jsonl")
        rows = read_rows(Path(argv[1]))
        sys.stdout.write(markdown_table(rows) + "\n" + stall_table(rows) + "\n" + lo_table(rows))
        return 0
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--commit", action="append", default=[], help="full cmux commit to build and measure")
    ap.add_argument("--bin", action="append", default=[], metavar="COMMIT=PATH", help="a prebuilt cmux-rd")
    ap.add_argument("--profile", action="append", choices=sorted(PROFILES),
                    help="default: clean, jitter-5, jitter-15-burst, jitter-30-loss2, stall")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--repo-url", default=REPO_URL)
    ap.add_argument("--host-arg", action="append", default=[], metavar="ARG",
                    help="pass ARG to every `cmux-rd host` (repeat per word: --host-arg=--encode-profile --host-arg=ultra)")
    ap.add_argument("--openh264", default="cisco", metavar="cisco|source|PATH",
                    help="the OpenH264 hosts encode with: Cisco's binary, as shipped hosts load it (default), "
                         f"the bench feature's source build ({SOURCE_BUILT}), or Cisco's library at PATH")
    ap.add_argument("--passive-s", type=int, default=20)
    ap.add_argument("--samples", type=int, default=60)
    ap.add_argument("--deps", action="store_true", help="apt-get the build and rig packages first")
    ap.add_argument("--keep-logs", action="store_true", help="keep host logs and timing records under --out")
    ap.add_argument("--build-only", type=Path, metavar="PATH",
                    help="build the one --commit's cmux-rd (bench,openh264,link), copy it to PATH and measure nothing "
                         "(the nightly netem probe, screen-share-netem.py --probe, runs that binary)")
    args = ap.parse_args(argv)
    if not args.commit and not args.bin:
        ap.error("give --commit or --bin")
    if args.build_only and (len(args.commit) != 1 or args.bin):
        ap.error("--build-only takes exactly one --commit and no --bin")
    if any("=" not in b for b in args.bin):
        ap.error("--bin takes LABEL=PATH")
    for c in args.commit:
        if not re.fullmatch(r"[0-9a-f]{40}", c):
            ap.error(f"--commit {c}: a full 40-hex sha")
    profiles = args.profile or ["clean", "jitter-5", "jitter-15-burst", "jitter-30-loss2", "stall"]
    HOST_ARGS[:] = args.host_arg
    OPENH264[:] = [args.openh264]
    args.out.mkdir(parents=True, exist_ok=True)
    if args.deps:
        ensure_deps()
    preflight = run(priv(["modprobe", "sch_netem"]), check=False)
    if preflight.returncode:
        print(f"rd-netem-linux: modprobe sch_netem failed: {preflight.stderr.strip()} (the kernel needs sch_netem; "
              "cmuxterm-hq docs/handbook/netem-route-without-host-module.md)", file=sys.stderr)
        return 3
    work = Path(tempfile.mkdtemp(prefix="rd-netem-build-"))
    if args.build_only:
        try:
            binary = build(args.commit[0], work, args.repo_url)
            args.build_only.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(binary, args.build_only)
        finally:
            shutil.rmtree(work, ignore_errors=True)
        print(f"rd-netem-linux: cmux-rd {args.commit[0][:12]} at {args.build_only}", file=sys.stderr, flush=True)
        return 0
    rows = []
    try:
        targets = [(label, Path(path)) for label, path in (b.split("=", 1) for b in args.bin)]
        for label, path in targets:
            rows += measure_binary(path, label, profiles, args.out, args)
        for commit in args.commit:
            try:
                binary = build(commit, work, args.repo_url)
            except (subprocess.CalledProcessError, SystemExit, OSError) as error:
                for profile in profiles:
                    row = {"schema": SCHEMA, "commit": commit, "profile": profile, "error": f"build: {error!r}"}
                    print(json.dumps(row), flush=True)
                    with open(args.out / "results.jsonl", "a") as f:
                        f.write(json.dumps(row) + "\n")
                    rows.append(row)
                continue
            rows += measure_binary(binary, commit, profiles, args.out, args)
            mine = [r for r in rows if r["commit"] == commit]
            print(markdown_table(mine) + "\n" + stall_table(mine) + "\n" + lo_table(mine), file=sys.stderr, flush=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    table = markdown_table(rows) + "\n" + stall_table(rows) + "\n" + lo_table(rows)
    (args.out / "results.md").write_text(table)
    print(table)
    return 0 if rows and not any(r.get("error") for r in rows) else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
