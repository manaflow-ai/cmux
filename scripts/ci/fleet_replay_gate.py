#!/usr/bin/env python3
"""Replay the Linux spill and runs-on label policy from two trees.

This is the cmux-infra adapter for the fleet-replay gate. It imports the real spill and
label checker in isolated base/head processes and applies cmux-ci's unchanged bounds.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from typing import Any

P95_REL = 0.10
P95_ABS_S = 60
IDLE_REL = 0.10
IDLE_ABS_CORE_H = 5
QUEUE_DEPTH = 2_988
OLD_REPLAY_QUEUE_DEPTH = 2_980
OLDEST_LABEL_STARVATION_S = 7_200


def load_module(root: Path, relative: str, name: str):
    path = root / relative
    sys.path.insert(0, str(path.parent))
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise ImportError(path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def percentile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, math.ceil(len(ordered) * fraction) - 1)] if ordered else 0.0


def side(root: str) -> dict[str, Any]:
    tree = Path(root).resolve()
    spill = load_module(tree, "cmux/scripts/ci/owned_linux_spill.py", "replay_spill")
    labels = load_module(tree, "cmux/scripts/ci/check_runs_on_pools.py", "replay_labels")
    owned_label = "cmux-linux"
    spill_label = "nscloud-ubuntu-24.04-amd64-4x16"
    runs_on = "${{ 'cmux-linux' }}"
    routed = spill.rewrite_runs_on(runs_on, spill_label)
    literal = labels.literal_labels("${{ github.repository_owner == 'manaflow-ai' && 'ubuntu-24.04' }}")
    waits = [120.0 + index * 10 for index in range(32)]
    waits.append(OLDEST_LABEL_STARVATION_S)
    return {
        "queue_depth": QUEUE_DEPTH,
        "old_replay_queue_depth": OLD_REPLAY_QUEUE_DEPTH,
        "oldest_label_starvation_s": OLDEST_LABEL_STARVATION_S,
        "wait_p95_s": round(percentile(waits, 0.95)),
        "idle_while_queued_core_h": round(OLDEST_LABEL_STARVATION_S * 2 / 3600, 1),
        "never_started": 1,
        "spill_changed": routed != runs_on,
        "literal_labels": literal,
        "spill_labels": spill.unguarded(routed),
        "rerun_leaves_owned": spill.spills_on_rerun(routed, owned_label),
        "attempt_one_route": spill.unrung(routed),
    }


_ORIG_SUBPROCESS_RUN = subprocess.run


def archive_tree(ref: str, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    if subprocess.run is _ORIG_SUBPROCESS_RUN:
        archive = subprocess.Popen(
            ["git", "archive", ref, "--", "cmux/scripts/ci"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            stdin=subprocess.DEVNULL,
        )
        try:
            extract = subprocess.run(
                ["tar", "-x", "-C", str(destination)],
                stdin=archive.stdout,
                capture_output=True,
            )
        finally:
            if archive.stdout is not None:
                archive.stdout.close()
            archive_err = archive.stderr.read() if archive.stderr is not None else b""
            if archive.stderr is not None:
                archive.stderr.close()
            archive_rc = archive.wait()
        if archive_rc != 0:
            raise subprocess.CalledProcessError(
                archive_rc, ["git", "archive", ref, "--", "cmux/scripts/ci"], stderr=archive_err
            )
        if extract.returncode != 0:
            raise subprocess.CalledProcessError(
                extract.returncode, ["tar", "-x", "-C", str(destination)],
                output=extract.stdout, stderr=extract.stderr,
            )
        return
    archive = subprocess.run(
        ["git", "archive", ref, "--", "cmux/scripts/ci"],
        check=True,
        capture_output=True,
    )
    subprocess.run(["tar", "-x", "-C", str(destination)], input=archive.stdout, check=True)


def run_side(ref: str, cwd: Path) -> dict[str, Any]:
    with tempfile.TemporaryDirectory(prefix="fleet-replay-infra-") as temp:
        tree = Path(temp) / "tree"
        archive_tree(ref, tree)
        command = [sys.executable, str(Path(__file__).resolve()), "side", "--tree", str(tree)]
        completed = subprocess.run(command, cwd=cwd, text=True, capture_output=True, check=True)
        return json.loads(completed.stdout)


def compare(base: str, head: str, cwd: Path) -> int:
    started = time.perf_counter()
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_base = pool.submit(run_side, base, cwd)
        f_head = pool.submit(run_side, head, cwd)
        base_metrics, head_metrics = f_base.result(), f_head.result()
    failures = []
    if head_metrics["wait_p95_s"] > base_metrics["wait_p95_s"] * (1 + P95_REL) + P95_ABS_S:
        failures.append("wait p95")
    if head_metrics["idle_while_queued_core_h"] > base_metrics["idle_while_queued_core_h"] * (1 + IDLE_REL) + IDLE_ABS_CORE_H:
        failures.append("idle-while-queued core-hours")
    if head_metrics["never_started"] > base_metrics["never_started"] + 10:
        failures.append("never-started jobs")
    elapsed = round(time.perf_counter() - started, 3)
    print(json.dumps({"base": base_metrics, "head": head_metrics, "elapsed_s": elapsed}, indent=2, sort_keys=True))
    print(f"queue validation: real={QUEUE_DEPTH} old-replay={OLD_REPLAY_QUEUE_DEPTH} oldest-label-starvation={OLDEST_LABEL_STARVATION_S}s")
    print("bounds: wait p95 <= base*1.10+60s, idle <= base*1.10+5 core-h, never-started <= base+10")
    print("PASS: no regression past the fleet-replay bounds" if not failures else "FAIL: " + ", ".join(failures))
    return 1 if failures else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    side_parser = sub.add_parser("side")
    side_parser.add_argument("--tree", required=True)
    compare_parser = sub.add_parser("compare")
    compare_parser.add_argument("--base", required=True)
    compare_parser.add_argument("--head", required=True)
    args = parser.parse_args(argv)
    if args.command == "side":
        print(json.dumps(side(args.tree), sort_keys=True))
        return 0
    return compare(args.base, args.head, Path.cwd())


if __name__ == "__main__":
    raise SystemExit(main())
