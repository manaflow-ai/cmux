#!/usr/bin/env python3
"""The perf cron's memory-agents part (split-spring-terminal.py --suite=memory-agents): the app's idle memory, empty and
with idle agent chats open, as perf-cron rows (CMUX-571).

Leo, 2026-11-14: "all those perf things shouldve merged and been in a while ago... the other related goals should also
have been started and raised too". Goal ram-baseline checks the empty app's footprint, and goal memory-per-chat checks
what open chats cost against it. Until now the numbers came only from hand runs of scripts/measure/perf-10x-idle.sh
(its PERF-IDLE app-agents lines), which nothing stored.

This runs the same measurement perf-10x-idle.sh's agents step runs: scripts/cmux-next/bench_memory.py on the cron's
app, one idle chat per workspace on the acpmux test agent (its first turn answered). It writes report.json's `rows`
(perf-cron.py's budgets kind), each phys_footprint summed over every process of the app:
- memory.app_agents.empty.total_footprint_mb: the launch sample (bench_memory's idle-launch, no chat open);
- memory.app_agents.<N>.total_footprint_mb: N chats open and idle;
- memory.app_agents.ratio_vs_empty: the highest N's total / the empty total, both from this one run.
- memory.app_agents.idle_gpu_device_pct and .idle_disk_write_mb_per_h (goal idle-gpu-disk, idle_rows): the worst idle
  window's GPU Device Utilization % over the same Mac with no app open, and its disk bytes written per hour, read
  from the settled empty app and ten open agent chats. Ten chats are eleven workspaces with the launch workspace.
These sample --settle seconds (20) after the launch and after the last open, before hidden chat pages are released
(60 s) and idle harnesses hibernate (120 s). So the run samples the empty app and each count once more, --settled-at
seconds (150) after the launch and after the last open (bench_memory's settled-launch and settled-N), and writes the
same rows for them under memory.app_agents.settled.: what the app holds once its idle work is done. The rows above
keep what they read.
A count whose chats did not all open (fewer workspaces than asked, or a pane failure) gets no row and no ratio: a
partial sample is not that count's cost.

What the total counts (bench_memory.owned): every process whose command lies in the app bundle (the app, its Chromium
helpers, cmux-tui daemons and terminal hosts, acpmux and its helpers) and the WebKit processes the app is responsible
for. The chats' agent (fake_agent.py under the bench's own python, outside the bundle) is not in it, nor would a real
Claude Code or Codex CLI be. N counts the launch workspace: N=10 is 9 chat workspaces, each a chat and a terminal.

So every run also says where the memory is (report.json `breakdown`, and report-only rows under
memory.app_agents.breakdown., perf-cron.py REPORT_ONLY_ROW_RE): the footprint per process kind empty and at each full
count, each kind's cost per chat workspace ((N - empty) / (N - 1)), the largest processes, and the V8 heap of the renderers
that host cmux's pages, each renderer once, and the pages' live DOM nodes and decoded images per chat (bench_memory
--js-heap).
"""
from __future__ import annotations

import argparse
import json
import math
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
FAKE_AGENT = "cmux-tui/crates/acpmux/tests/fake_agent.py"
TOTAL_FLOOR_MB = 50.0  # the empty app's launch-to-launch spread was 849-941 MB (ram-baseline, 2026-11-08)


# The two samples of each count (bench_memory's labels): `idle` --settle seconds after the open, `settled`
# --settled-at seconds after it. Each phase's rows go under its own name part ("" for idle: the rows goals read).
PHASES = {"idle": "", "settled": "settled."}


def rows_from(report: dict, phase: str = "idle") -> list[dict]:
    """perf-cron rows from bench_memory.py's report, for one phase's samples (pure)."""
    part = PHASES[phase]
    samples = [s for s in report.get("samples") or [] if isinstance(s, dict)]
    empty = next((s for s in samples if s.get("label") == f"{phase}-launch"), None)
    total = (empty or {}).get("total_footprint_mb")
    if not isinstance(total, (int, float)) or total <= 0:
        return []
    rows = [{"name": f"memory.app_agents.{part}empty.total_footprint_mb", "p50": total, "p95": total, "unit": "MB",
             "floor": TOTAL_FLOOR_MB}]
    full = []
    for s in samples:
        label = str(s.get("label") or "")
        if not label.startswith(f"{phase}-") or label == f"{phase}-launch":
            continue
        try:
            asked = int(label.split("-", 1)[1])
        except ValueError:
            continue
        value = s.get("total_footprint_mb")
        if s.get("workspaces") != asked or s.get("pane_failures") or not isinstance(value, (int, float)):
            continue
        rows.append({"name": f"memory.app_agents.{part}{asked}.total_footprint_mb", "p50": value, "p95": value, "unit": "MB",
                     "floor": TOTAL_FLOOR_MB})
        full.append((asked, value))
    if full:
        asked, value = max(full)
        ratio = round(value / total, 3)
        rows.append({"name": f"memory.app_agents.{part}ratio_vs_empty", "p50": ratio, "p95": ratio, "unit": "x", "floor": 0.1,
                     "agents": asked})
    return rows


BREAKDOWN_PREFIX = "memory.app_agents.breakdown."
# Goal idle-gpu-disk (cmuxterm-hq goals/idle-gpu-disk.md): the same idle windows' GPU and disk writes.
GPU_ROW = "memory.app_agents.idle_gpu_device_pct"
DISK_ROW = "memory.app_agents.idle_disk_write_mb_per_h"
IDLE_COVERAGE_ROW = BREAKDOWN_PREFIX + "idle_gpu_disk_settled_windows"
# The scored windows' shortest length in seconds: NOW (cmuxterm-hq now_benches) scores a capture only with this row at
# GOAL_WINDOW_S or more, so a capture from a cron that ran short windows reads "too short to score", not a value.
IDLE_WINDOW_ROW = BREAKDOWN_PREFIX + "idle_gpu_disk_window_s"
IDLE_GOAL_WORKSPACES = 11  # the launch workspace plus ten agent chats
IDLE_GOAL_LABELS = {"settled-launch": 1, f"settled-{IDLE_GOAL_WORKSPACES}": IDLE_GOAL_WORKSPACES}
GPU_FLOOR_PCT = 1.0  # ioreg's Device Utilization % is a whole number: one step of it is noise, not a regression
DISK_FLOOR_MB_PER_H = 1.0  # the goal's own line: below it a change is not one a person's disk sees


def idle_windows(report: dict, phase: str) -> list[dict]:
    """The measured samples of one phase (`idle` or `settled`) that count as idle windows: the empty app and each count
    whose chats all opened (pure)."""
    windows = []
    for s in report.get("samples") or []:
        if not isinstance(s, dict) or not s.get("measure_s"):
            continue
        label = str(s.get("label") or "")
        if label == f"{phase}-launch":
            windows.append(s)
            continue
        try:
            asked = int(label.split("-", 1)[1]) if label.startswith(f"{phase}-") else None
        except ValueError:
            asked = None
        if asked is not None and s.get("workspaces") == asked and not s.get("pane_failures"):
            windows.append(s)
    return windows


def window_disk(s: dict) -> float | None:
    """MB/h every process of the app wrote to the storage device over one window, or None when none was read."""
    values = [k.get("disk_write_mb_per_h") for k in (s.get("kinds") or {}).values() if isinstance(k, dict)]
    values = [v for v in values if isinstance(v, (int, float))]
    return round(sum(values), 2) if values else None


def disk_kind_rows(s: dict) -> list[dict]:
    """The worst idle window's writer split (pure), report-only: each process kind's MB/h to the storage device
    (disk_write_mb_per_h.KIND, ri_diskio_byteswritten) and what it wrote itself (logical_write_mb_per_h.KIND,
    ri_logical_writes). At 10 idle chats the daemons' physical and logical bytes differ several times over
    (2026-11-22, cmux21: acpmux-daemon 5.86 physical, 22.1 logical), so which writer to cut, and whether the cut is
    fewer commits or less amplification, needs both, per kind, from every run, not one hand-read report."""
    rows = []
    for kind, k in sorted((s.get("kinds") or {}).items()):
        if not isinstance(k, dict):
            continue
        for key in ("disk_write_mb_per_h", "logical_write_mb_per_h"):
            value = k.get(key)
            if isinstance(value, (int, float)):
                rows.append({"name": f"{BREAKDOWN_PREFIX}{key}.{row_key(kind)}", "p50": value, "p95": value,
                             "unit": "MB/h", "floor": DISK_FLOOR_MB_PER_H, "window": s["label"]})
    return rows


def idle_files_written(report: dict) -> dict | None:
    """The worst idle window's file census (bench_memory's files_written: the files that grew, the files each process
    holds open for writing, the ones rewritten in place), or None when the run took none (pure). The disk row says how
    many bytes; this says which files, so the next cut names its writer from the cron's own report.json."""
    windows = idle_windows(report, "settled") or idle_windows(report, "idle")
    disks = [(window_disk(s), s["label"]) for s in windows if s.get("files_written")]
    disks = [(v, label) for v, label in disks if v is not None]
    if not disks:
        return None
    _, label = max(disks)
    return {"window": label, **next(s for s in windows if s["label"] == label)["files_written"]}


def gpu_pct(summary: dict) -> float | None:
    value = summary.get("device_utilization_pct")
    samples = summary.get("samples")
    if (type(value) in (int, float) and math.isfinite(value) and 0 <= value <= 100
            and type(samples) is int and samples > 0):
        return value
    return None


# The shortest settled window the goal scores. The disk side's target is 1 MB/h, and a window resolves only whole
# page-cache flushes: one 64 KiB write in a 30 s window reads 7.9 MB/h, so 30 s windows of the same commit read from
# 0 to 37x (e4d6c700 and 6de5e715). 600 s resolves 0.39 MB/h per flush, under the target.
GOAL_WINDOW_S = 600


def scored_idle_windows(report: dict, base: float | None) -> list[tuple[str, float, float]]:
    """The required settled windows' (label, incremental GPU %, physical MB/h), or none for partial coverage."""
    if base is None or engine_missing(report):
        return []
    scored = []
    for s in idle_windows(report, "settled"):
        label = s["label"]
        if label not in IDLE_GOAL_LABELS or s.get("workspaces") != IDLE_GOAL_LABELS[label] or s.get("pane_failures") != 0:
            continue
        gpu = gpu_pct(s.get("gpu") or {})
        seconds = s["measure_s"]
        processes = s.get("processes") or []
        writes = [p.get("disk_write_bytes") for p in processes]
        if (gpu is None or type(seconds) not in (int, float) or not math.isfinite(seconds) or seconds < GOAL_WINDOW_S
                or s.get("disk_write_unmeasured_pids") != []
                or not any(p.get("kind") == "app" for p in processes)
                or not any(str(p.get("kind", "")).startswith("cef-") for p in processes)
                or any(type(v) is not int or v < 0 for v in writes)):
            continue
        scored.append((label, max(round(gpu - base, 2), 0.0), sum(writes) * 3600 / seconds / 1_000_000))
    return scored if sorted(label for label, _, _ in scored) == sorted(IDLE_GOAL_LABELS) else []


def score_refusal(report: dict, base: float | None) -> list[str]:
    """The strict settled-window gates that kept the goal rows from being written (pure).

    Diagnostics rows deliberately survive a partial capture, but before this list a run that
    produced those rows only said "settled windows unrecorded". Keep the scorer strict and
    expose each refused input in the part report so the next fleet run names the source failure.
    """
    reasons = []
    if base is None:
        reasons.append("missing valid no-app GPU baseline")
    engine = engine_missing(report)
    if engine:
        reasons.append("no Chromium app/CEF engine")
    samples = [s for s in report.get("samples") or [] if isinstance(s, dict)]
    for label, expected_workspaces in IDLE_GOAL_LABELS.items():
        matches = [s for s in samples if s.get("label") == label]
        if not matches:
            reasons.append(f"{label}: missing settled sample")
            continue
        sample = matches[-1]
        if sample.get("workspaces") != expected_workspaces:
            reasons.append(f"{label}: expected {expected_workspaces} workspaces, got {sample.get('workspaces')!r}")
        if sample.get("pane_failures") != 0:
            reasons.append(f"{label}: pane failures {sample.get('pane_failures')!r}")
        if gpu_pct(sample.get("gpu") or {}) is None:
            reasons.append(f"{label}: missing or invalid GPU sample")
        seconds = sample.get("measure_s")
        if type(seconds) not in (int, float) or not math.isfinite(seconds) or seconds < GOAL_WINDOW_S:
            reasons.append(f"{label}: measure_s {seconds!r} is below {GOAL_WINDOW_S} s or invalid")
        if sample.get("disk_write_unmeasured_pids") != []:
            reasons.append(f"{label}: disk write attribution incomplete")
        processes = sample.get("processes") or []
        if not any(p.get("kind") == "app" for p in processes if isinstance(p, dict)):
            reasons.append(f"{label}: app process missing")
        if not any(str(p.get("kind", "")).startswith("cef-") for p in processes if isinstance(p, dict)):
            reasons.append(f"{label}: CEF process missing")
        writes = [p.get("disk_write_bytes") for p in processes if isinstance(p, dict)]
        if any(type(value) is not int or value < 0 for value in writes):
            reasons.append(f"{label}: disk write counter missing or invalid")
    return reasons


def idle_rows(report: dict, *, score: bool = True) -> list[dict]:
    """Goal idle-gpu-disk's rows from bench_memory.py's report (pure), scored only with both required settled windows:
    - GPU_ROW: the Mac's GPU Device Utilization % over the window (ioreg, whole Mac) minus the same Mac's with no app
      open (bench_memory's gpu_no_app, measured just before the launch), at least 0. No baseline, no row: a whole-Mac
      reading alone would count whatever else the Mac draws.
    - DISK_ROW: bytes the app's processes wrote to the storage device (proc_pid_rusage ri_diskio_byteswritten, every
      process bench_memory.owned counts) over the window, as MB per hour.
    Diagnostics still use the worst settled sample the run took, or the --settle samples when none settled.
    A --settle window starts 20 s after the launch, inside it: on cmux17
    (2026-11-26, step 6b4a829c) its 30 s read 577.5 MB/h, a fresh profile's first fill (the built-in uBlock Origin's
    lists, Chromium's databases and shader caches), which no idle hour repeats. Those launch writes stay in the
    report as the breakdown row launch_disk_write_mb_per_h, so a launch that writes more is still seen.
    The raw GPU reading and the baseline are report-only breakdown rows beside them."""
    windows = idle_windows(report, "settled") or idle_windows(report, "idle")
    rows = []
    disks = [(window_disk(s), s["label"]) for s in windows]
    disks = [(v, label) for v, label in disks if v is not None]
    if disks:
        value, label = max(disks)
        rows.append({"name": BREAKDOWN_PREFIX + "idle_disk_write_mb_per_h", "p50": value, "p95": value,
                     "unit": "MiB/h", "floor": DISK_FLOOR_MB_PER_H,
                     "window": label})
        rows += disk_kind_rows(next(s for s in windows if s["label"] == label))
    launch = [(window_disk(s), s["label"]) for s in idle_windows(report, "idle")]
    launch = [(v, label) for v, label in launch if v is not None]
    if launch and windows and windows[0]["label"].startswith("settled-"):
        value, label = max(launch)
        rows.append({"name": BREAKDOWN_PREFIX + "launch_disk_write_mb_per_h", "p50": value, "p95": value,
                     "unit": "MB/h", "floor": DISK_FLOOR_MB_PER_H, "window": label})
    base = gpu_pct(report.get("gpu_no_app") or {})
    gpus = [(gpu_pct(s.get("gpu") or {}), s["label"]) for s in windows]
    gpus = [(v, label) for v, label in gpus if v is not None]
    if gpus:
        raw, label = max(gpus)
        rows.append({"name": BREAKDOWN_PREFIX + "gpu_device_pct_raw", "p50": raw, "p95": raw, "unit": "pct",
                     "floor": GPU_FLOOR_PCT, "window": label})
        if base is not None:
            rows.append({"name": BREAKDOWN_PREFIX + "gpu_no_app_pct", "p50": base, "p95": base, "unit": "pct",
                         "floor": GPU_FLOOR_PCT})
            value = round(max(raw - base, 0.0), 2)
            rows.append({"name": BREAKDOWN_PREFIX + "idle_gpu_device_pct", "p50": value, "p95": value,
                         "unit": "pct", "floor": GPU_FLOOR_PCT,
                         "window": label})
    scored = scored_idle_windows(report, base) if score else []
    if scored:
        for index, (name, unit, floor) in enumerate(((GPU_ROW, "pct", GPU_FLOOR_PCT),
                                                    (DISK_ROW, "MB/h", DISK_FLOOR_MB_PER_H)), start=1):
            worst = max(scored, key=lambda s: s[index])
            rows.append({"name": name, "p50": worst[index], "p95": worst[index], "unit": unit, "floor": floor,
                         "window": worst[0]})
        rows.append({"name": IDLE_COVERAGE_ROW, "p50": len(scored), "p95": len(scored), "unit": "windows"})
        shortest = min(s["measure_s"] for s in idle_windows(report, "settled") if s.get("label") in IDLE_GOAL_LABELS
                       and s.get("workspaces") == IDLE_GOAL_LABELS[s["label"]])
        rows.append({"name": IDLE_WINDOW_ROW, "p50": shortest, "p95": shortest, "unit": "s"})
    return rows
KIND_FLOOR_MB = 1.0  # kinds under this at every sample fold into "other": a row each would only be noise


def engine_missing(report: dict) -> str | None:
    """Why this run did not measure the product's engine, or None (pure). Chat and cmux pages run in Chromium (CEF);
    when CEF does not load (no runtime on the Mac, a failed start, a download still running) the app falls back to
    WebKit and every page runs there. That run's ratio measures the fallback, not the app a person has: step
    372cc9714f37ced75742122e (cmux27, 2026-11-30) read 1.746x idle with 0 cef processes and 3 to 6 webkit-webcontent,
    where 42bb44c2 on the same commit read 1.338x with 4 cef-renderer. The empty sample decides it."""
    empty = next((s for s in report.get("samples") or [] if isinstance(s, dict) and s.get("label") == "idle-launch"), None)
    kinds = (empty or {}).get("kinds") or {}
    if not kinds or any(str(k).startswith("cef-") for k in kinds):
        return None
    webkit = (kinds.get("webkit-webcontent") or {}).get("count") if isinstance(kinds.get("webkit-webcontent"), dict) else None
    why = ((empty or {}).get("cef") or {}).get("unavailable")
    because = f", debug.cef unavailable: {json.dumps(why)}" if why else ""
    return (f"no Chromium in the empty app (0 cef processes, {webkit or 0} webkit-webcontent{because}): pages ran in the "
            "WebKit fallback, so ratio_vs_empty is not the app's")


def row_key(name: str) -> str:
    """A process kind as a row name part: lowercase, [a-z0-9_-] only."""
    out = re.sub(r"[^a-z0-9_-]+", "_", str(name).lower()).strip("_")
    return out or "unknown"


def full_samples(report: dict, phase: str = "idle") -> tuple[dict | None, list[tuple[int, dict]]]:
    """(the empty sample, [(N, sample)] for each count whose chats all opened), of one phase, from bench_memory's report
    (pure)."""
    samples = [s for s in report.get("samples") or [] if isinstance(s, dict)]
    empty = next((s for s in samples if s.get("label") == f"{phase}-launch"), None)
    full = []
    for s in samples:
        label = str(s.get("label") or "")
        if not label.startswith(f"{phase}-") or label == f"{phase}-launch":
            continue
        try:
            asked = int(label.split("-", 1)[1])
        except ValueError:
            continue
        if s.get("workspaces") != asked or s.get("pane_failures") or not isinstance(s.get("total_footprint_mb"), (int, float)):
            continue
        full.append((asked, s))
    return empty, full


def kind_mb(sample: dict) -> dict[str, float]:
    out: dict[str, float] = {}
    for kind, entry in (sample.get("kinds") or {}).items():
        value = (entry or {}).get("footprint_mb") if isinstance(entry, dict) else None
        if isinstance(value, (int, float)):
            out[row_key(kind)] = round(out.get(row_key(kind), 0.0) + value, 1)
    return out


def folded(kinds: dict[str, float], keep: set[str]) -> dict[str, float]:
    out = {k: v for k, v in kinds.items() if k in keep}
    rest = round(sum(v for k, v in kinds.items() if k not in keep), 1)
    if rest:
        out["other"] = round(out.get("other", 0.0) + rest, 1)
    return out


def sample_view(sample: dict, keep: set[str], top: int = 8) -> dict:
    view = {"total_footprint_mb": sample.get("total_footprint_mb"), "kinds": folded(kind_mb(sample), keep),
            "counts": {row_key(k): (e or {}).get("count") for k, e in (sample.get("kinds") or {}).items() if isinstance(e, dict)},
            "top": [{"kind": p.get("kind"), "pid": p.get("pid"), "footprint_mb": p.get("footprint_mb")}
                    for p in (sample.get("processes") or [])[:top] if isinstance(p, dict)]}
    heap = sample.get("js_heap")
    if isinstance(heap, dict):
        view["js_heap"] = {k: heap[k] for k in ("pages", "hidden_pages", "renderers", "used_mb", "total_mb", "by_renderer", "by_path", "error", "error_count") if k in heap}
        dom = heap.get("dom")
        if isinstance(dom, dict):
            view["js_heap"]["dom"] = {k: dom[k] for k in ("pages", "hidden_pages", "nodes", "images", "decoded_images", "decoded_mb",
                                                          "per_hidden_page", "by_renderer", "error_count") if k in dom}
    return view


def breakdown_from(report: dict, phase: str = "idle") -> tuple[dict, list[dict]]:
    """Where the memory is (pure): report.json's `breakdown` and its report-only rows. Per chat is each kind's growth
    from the empty app to the highest full count over that count's chat workspaces (N - 1: the launch workspace
    counts in N). The settled phase's rows go under memory.app_agents.breakdown.settled."""
    empty, full = full_samples(report, phase)
    if empty is None or not isinstance(empty.get("total_footprint_mb"), (int, float)):
        return {}, []
    samples = [empty] + [s for _, s in full]
    keep = {k for s in samples for k, v in kind_mb(s).items() if v >= KIND_FLOOR_MB}
    out = {"empty": sample_view(empty, keep)}
    rows = []

    def row(name, value, unit="MB"):
        rows.append({"name": BREAKDOWN_PREFIX + PHASES[phase] + name, "p50": value, "p95": value, "unit": unit, "floor": TOTAL_FLOOR_MB})

    for kind, value in sorted(out["empty"]["kinds"].items()):
        row(f"empty.{kind}.footprint_mb", value)
    heap = out["empty"].get("js_heap") or {}
    if isinstance(heap.get("total_mb"), (int, float)) and heap.get("pages"):
        row("empty.js_heap_total_mb", heap["total_mb"])
    for asked, sample in full:
        view = out[str(asked)] = sample_view(sample, keep)
        for kind, value in sorted(view["kinds"].items()):
            row(f"{asked}.{kind}.footprint_mb", value)
        heap = view.get("js_heap") or {}
        if isinstance(heap.get("total_mb"), (int, float)) and heap.get("pages"):
            row(f"{asked}.js_heap_total_mb", heap["total_mb"])
    if full:
        asked, _ = max(full, key=lambda item: item[0])
        chats = asked - 1
        if chats > 0:
            high, low = out[str(asked)], out["empty"]
            per_chat = {k: round((high["kinds"].get(k, 0.0) - low["kinds"].get(k, 0.0)) / chats, 1)
                        for k in set(high["kinds"]) | set(low["kinds"])}
            per_chat = dict(sorted(per_chat.items(), key=lambda item: -item[1]))
            total = round((high["total_footprint_mb"] - low["total_footprint_mb"]) / chats, 1)
            out["per_chat"] = {"chats": chats, "total_mb": total, "kinds": per_chat}
            row("per_chat.total_mb", total)
            for kind, value in per_chat.items():
                row(f"per_chat.{kind}.footprint_mb", value)
            heaps = (high.get("js_heap") or {}, low.get("js_heap") or {})
            if all(isinstance(h.get("total_mb"), (int, float)) and h.get("pages") for h in heaps):
                value = round((heaps[0]["total_mb"] - heaps[1]["total_mb"]) / chats, 1)
                out["per_chat"]["js_heap_total_mb"] = value
                row("per_chat.js_heap_total_mb", value)
            # DOM per idle chat: the growth of every cmux page's live DOM nodes and decoded images (bench_memory
            # js_heap.dom), only when both samples read every page.
            doms = [(h.get("js_heap") or {}).get("dom") or {} for h in (high, low)]
            if all(d.get("pages") and not d.get("error_count") for d in doms):
                for key, unit in (("nodes", "count"), ("decoded_images", "count"), ("decoded_mb", "MB")):
                    value = round((doms[0].get(key, 0) - doms[1].get(key, 0)) / chats, 1)
                    out["per_chat"][f"dom_{key}"] = value
                    row(f"per_chat.dom_{key}", value, unit)
    return out, rows


# The features goal memory-per-chat's rows depend on, and how the app resolves each (it must match the app's own read:
# CEFChatRendererRecycle.isEnabled, on unless the variable is "0"). A run with one off writes no rows unless
# --allow-gate-off says it is meant to (an A/B), so a number measured with the feature off is never recorded as the
# feature's number (memory-per-chat, 2026-11-28: the gate read == "1" while its doc said on by default, and the
# bench recorded 1.357x with recycling off).
GATES = {"CMUX_NEXT_CHAT_RENDERER_RECYCLE": lambda value: value != "0"}


def gate_states(values: dict) -> dict[str, bool]:
    """Each gate on or off for these environment values (pure; None is unset)."""
    return {name: rule(values.get(name)) for name, rule in GATES.items()}


def gate_line(where: str, values: dict) -> str:
    """The run's gate line (pure), e.g. `memory-agents: gates (launch) CMUX_NEXT_CHAT_RENDERER_RECYCLE=unset -> on`."""
    states = gate_states(values)
    return f"memory-agents: gates ({where}) " + ", ".join(
        f"{name}={'unset' if values.get(name) is None else values[name]} -> {'on' if on else 'off'}"
        for name, on in states.items())


def launch_gates(env_args: list[str]) -> dict:
    """The gates' values the app will launch with: this run's --env, else launchd's (`open` merges them in)."""
    given = dict(pair.split("=", 1) for pair in env_args if "=" in pair)
    values = {}
    for name in GATES:
        value = given.get(name)
        if value is None and sys.platform == "darwin":
            try:  # check_output, not run: main's bench call is the one `run`
                value = subprocess.check_output(["launchctl", "getenv", name], text=True).strip() or None
            except (OSError, subprocess.CalledProcessError):
                value = None
        values[name] = value
    return values


def bench_env(environ) -> dict:
    """The bench's environment: this one, with the per-window writer trace on unless the caller set it."""
    return {**environ, "CMUX_BENCH_FS_USAGE": environ.get("CMUX_BENCH_FS_USAGE", "1")}


def bench_cmd(args: argparse.Namespace, raw: str) -> list[str]:
    """bench_memory.py's command for this part (pure). The empty app process's own split (--app-vm) is on unless
    --no-app-vm: the app process is the largest kind of the empty app (ram-baseline, CMUX-571), and only a stored
    vmmap says which of its regions grew."""
    counts = args.agents
    if goal_adds_workspace(args):
        counts += f",{IDLE_GOAL_WORKSPACES}"
    cmd = [sys.executable, os.path.join(HERE, "bench_memory.py"), "--app", args.app, "--workspaces", counts,
           "--mix", "terminal+chat", "--fake-agent", os.path.join(ROOT, FAKE_AGENT), "--settle", args.settle,
           "--measure", args.measure, "--top", "8", "--js-heap", "--gpu", "--out", raw]
    if float(args.settled_at or 0) > 0:
        cmd += ["--settled-at", args.settled_at]
        if float(getattr(args, "settled_measure", 0) or 0) > 0:
            cmd += ["--settled-measure", args.settled_measure]
    if not args.no_app_vm or args.app_vm_stacks:
        cmd.append("--app-vm")
    if args.app_vm_stacks:
        cmd += ["--app-vm-stacks", args.app_vm_stacks]
    for pair in getattr(args, "env", None) or []:
        cmd += ["--env", pair]
    return cmd


def app_build_problem(app: str) -> str | None:
    """Why this app is no Release (bench) build, or None (pure on the bundle's files). A Debug build keeps its code in
    `<name>.debug.dylib` beside the executable; the optimized bench build does not. The rows are the Release app's
    (CMUX-571, #44669): a Debug app read 1035.4 MB where a Release app reads 807-847 MB, so a part that was handed a
    Debug app (the cached app of the default build) stores no row."""
    macos = os.path.join(app, "Contents", "MacOS")
    try:
        names = sorted(os.listdir(macos))
    except OSError:
        return None  # no bundle to read (a test double): the bench's own launch says so
    debug = [n for n in names if n.endswith(".debug.dylib")]
    if debug:
        return f"the app is a Debug build ({debug[0]} in {os.path.basename(app)}), not the Release (bench) app: no memory row stored"
    return None
def goal_adds_workspace(args: argparse.Namespace) -> bool:
    counts = {int(n) for n in args.agents.split(",") if n.strip().isdigit()}
    return (float(args.settled_at or 0) > 0 and IDLE_GOAL_WORKSPACES - 1 in counts
            and IDLE_GOAL_WORKSPACES not in counts)


def chat_counts(report: dict, agents: str, phase: str = "idle") -> list[dict]:
    """How many chat workspaces each asked count opened (pure): {"expected", "opened", "pane_failures"} per count in
    --agents. `opened` is the idle-N sample's workspaces (the launch workspace counts in N, as in rows_from); with no
    idle-N sample, the most workspaces any sample of the phase saw (the run stopped before N), else 0. The part prints
    and stores it every run, so "not every chat opened" names how many did (memory-per-chat, 2026-11-26: the row went
    without a value for days and the report said only that the count was missing)."""
    samples = [s for s in report.get("samples") or [] if isinstance(s, dict)
               and str(s.get("label") or "").startswith(f"{phase}-")]
    counts = []
    for n in sorted({int(x) for x in agents.split(",") if x.strip().isdigit()}):
        at_n = next((s for s in samples if s.get("label") == f"{phase}-{n}"), None)
        seen = [s.get("workspaces") for s in ([at_n] if at_n else samples) if isinstance(s.get("workspaces"), int)]
        failures = [s.get("pane_failures") for s in samples if isinstance(s.get("pane_failures"), int)]
        counts.append({"expected": n, "opened": max(seen) if seen else 0, "pane_failures": max(failures or [0])})
    return counts


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", required=True)
    parser.add_argument("--json", required=True, help="the part's report.json")
    parser.add_argument("--out", default=None, help="split-spring's artifact folder (bench_memory's own report goes there)")
    parser.add_argument("--agents", default="10", help="agent chat counts, e.g. 10 or 10,20")
    parser.add_argument("--settle", default="20")
    parser.add_argument("--measure", default="30")
    parser.add_argument("--settled-at", default="150",
                        help="the second sample, seconds after the launch and the last open (0: none)")
    parser.add_argument("--settled-measure", default=str(GOAL_WINDOW_S),
                        help="the settled samples' window in seconds (bench_memory --settled-measure); the goal scores "
                             f"only windows of at least {GOAL_WINDOW_S} s")
    parser.add_argument("--no-app-vm", action="store_true",
                        help="skip bench_memory --app-vm (by default every run stores the empty app process's vmmap "
                             "summary, footprint and heap in report.json app_vm)")
    parser.add_argument("--app-vm-stacks", metavar="PATTERN", help="bench_memory --app-vm-stacks (a diagnostic run)")
    parser.add_argument("--env", action="append", default=[], metavar="NAME=VALUE",
                        help="an environment variable for the app (bench_memory --env), e.g. "
                             "CMUX_NEXT_CHAT_RENDERER_RECYCLE=0 with --allow-gate-off for an A/B")
    parser.add_argument("--allow-gate-off", action="store_true",
                        help="keep the rows when a gate in GATES is off (an A/B run); by default such a run writes none")
    args, _rest = parser.parse_known_args(argv)  # split-spring's own args (--tag) are not this suite's
    out_dir = args.out or os.path.dirname(os.path.abspath(args.json))
    os.makedirs(out_dir, exist_ok=True)
    launch_values = launch_gates(args.env)
    print(gate_line("launch", launch_values), flush=True)  # the run's first line
    launch_off = [name for name, on in gate_states(launch_values).items() if not on]
    if launch_off and not args.allow_gate_off:
        why = f"gate off at launch: {', '.join(launch_off)} (--allow-gate-off for an A/B run): no rows"
        with open(args.json, "w") as f:
            json.dump({"rows": [], "agents": args.agents, "gates": {"launch": launch_values}, "incomplete": [why]}, f, indent=1)
        print("memory-agents: FAILED: " + why, file=sys.stderr)
        return 2
    raw = os.path.join(out_dir, "memory-agents.json")
    problem = app_build_problem(args.app)
    if problem:
        print(f"memory-agents: {problem}", file=sys.stderr)
        with open(args.json, "w") as f:
            json.dump({"rows": [], "agents": args.agents, "bench_status": None, "incomplete": [problem]}, f, indent=1)
        return 1
    if os.path.abspath(raw) == os.path.abspath(args.json):
        raw = os.path.join(out_dir, "memory-agents.raw.json")
    try:
        os.unlink(raw)
    except FileNotFoundError:
        pass
    cmd = bench_cmd(args, raw)
    # fs_usage over each measured window (bench_memory FsUsage; it records why when the host denies `sudo -n`): the
    # settled windows' disk is the goal's number, and a write whose file moves no mtime (unlinked, mapped, a page-out)
    # left files_written empty while the app wrote 35 MB/h over 600 s (step 844cc0d9).
    status = subprocess.run(cmd, cwd=ROOT, env=bench_env(os.environ)).returncode
    try:
        with open(raw) as f:
            report = json.load(f)
    except (OSError, ValueError):
        report = {}
    app_read = report.get("app_gates") or {}
    app_values = app_read.get("values") if isinstance(app_read.get("values"), dict) else None
    app_off = []
    if app_values is not None:
        print(gate_line(f"app, {app_read.get('source', '?')}", app_values), flush=True)
        app_off = [name for name, on in gate_states(app_values).items() if not on]
        if app_off and not args.allow_gate_off:
            report = {"app_gates": app_read}  # no samples: no rows from a run with the feature off
            print(f"memory-agents: FAILED: gate off in the app: {', '.join(app_off)}: rows dropped", file=sys.stderr)
            status = status or 2
    memory_report = report
    if goal_adds_workspace(args):
        goal_labels = {f"idle-{IDLE_GOAL_WORKSPACES}", f"settled-{IDLE_GOAL_WORKSPACES}"}
        memory_report = {**report, "samples": [s for s in report.get("samples") or []
                                              if isinstance(s, dict) and s.get("label") not in goal_labels]}
    rows = rows_from(memory_report)
    breakdown, breakdown_rows = breakdown_from(memory_report)
    settled_rows = rows_from(memory_report, "settled")
    settled, settled_breakdown_rows = breakdown_from(memory_report, "settled")
    rows += idle_rows(report, score=not (launch_off or app_off))
    out = {"rows": rows + breakdown_rows + settled_rows + settled_breakdown_rows, "agents": args.agents,
           "bench_status": status, "gates": {"launch": launch_values, "app": app_read or None}}
    if report.get("gpu_no_app"):
        out["gpu_no_app"] = report["gpu_no_app"]
    if breakdown:
        out["breakdown"] = breakdown
    if settled:
        out["settled_breakdown"] = settled
    files = idle_files_written(report)
    if files:
        out["idle_files_written"] = files
    empty = next((s for s in report.get("samples") or [] if isinstance(s, dict) and s.get("label") == "idle-launch"), {})
    if empty.get("app_vm"):
        out["app_vm"] = empty["app_vm"]
    # perf-cron.py: an incomplete report keeps its rows for diagnostics but is no done part (incomplete_why names it).
    missing = [] if any(r["name"].endswith(".empty.total_footprint_mb") for r in rows) else \
        [f"no empty-app sample (bench_memory.py exit {status})"]
    engine = engine_missing(report)
    if engine:
        missing.append(engine)
    # Only a run that asked for the settled windows can miss them: --settled-at 0 takes none by request.
    if float(args.settled_at or 0) > 0 and not (launch_off or app_off) and report.get("samples") and not any(
            r["name"] in (GPU_ROW, DISK_ROW) for r in rows):
        missing.extend(f"idle-gpu-disk score: {reason}" for reason in score_refusal(
            report, gpu_pct(report.get("gpu_no_app") or {})))
    out["chats"] = chat_counts(memory_report, args.agents)
    for c in out["chats"]:
        n = c["expected"]
        print(f"memory-agents: chats opened {c['opened']} of {n} expected (pane failures {c['pane_failures']})")
        if not any(r["name"] == f"memory.app_agents.{n}.total_footprint_mb" for r in rows):
            missing.append(f"agents {n}: opened {c['opened']} of {n} chat workspaces, pane failures "
                           f"{c['pane_failures']} (bench_memory.py exit {status}): no memory.app_agents.ratio_vs_empty")
    if missing:
        out["incomplete"] = missing
    with open(args.json, "w") as f:
        json.dump(out, f, indent=1)
    for r in rows + settled_rows:
        print(f"memory-agents: {r['name']} = {r['p95']} {r['unit']}")
    for name, view in (("", breakdown), ("settled ", settled)):
        per_chat = view.get("per_chat") or {}
        if per_chat:
            print(f"memory-agents: {name}per chat workspace ({per_chat['chats']} chats) {per_chat['total_mb']} MB: "
                  + ", ".join(f"{k} {v}" for k, v in per_chat["kinds"].items()))
    if missing:
        print("memory-agents: FAILED: " + "; ".join(missing), file=sys.stderr)
    return status or (1 if missing else 0)


if __name__ == "__main__":
    raise SystemExit(main())
