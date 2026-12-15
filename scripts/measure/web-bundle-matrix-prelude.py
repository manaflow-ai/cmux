#!/usr/bin/env python3
"""Measure the cost of reinstalling dependencies inside the web bundle matrix.

    cmux-ci test --setup webviews --not-tests -- python3 scripts/measure/web-bundle-matrix-prelude.py

Use a checkout with webviews dependencies already installed and Bun and Node on PATH.
Both arms run the matrix prelude. Only the reinstall arm checks the frozen lockfile
again. No bundle jobs run. The paired rounds alternate the order to reduce warm-up bias.
"""
from pathlib import Path
import statistics
import subprocess
import time


def main() -> None:
    root = Path(__file__).resolve().parents[2]
    if not (root / "webviews/node_modules/.bin/vp").is_file():
        raise SystemExit("webviews dependencies must be installed before measuring the warm prelude")
    matrix = ["bash", "scripts/ci/web-bundle-matrix.sh"]
    rows = subprocess.check_output([*matrix, "--list"], cwd=root, text=True).splitlines()
    if not rows:
        raise SystemExit("the bundle matrix listed no jobs")
    skips = [arg for row in rows for arg in ("--skip", row.split("\t", 1)[0])]
    arms = {"reinstall": [], "installed": ["--no-install"]}
    deltas = []
    for round_number in range(1, 5):
        times = {}
        order = list(arms) if round_number % 2 else list(reversed(arms))
        for arm in order:
            started = time.perf_counter()
            subprocess.run([*matrix, *skips, *arms[arm]], cwd=root, check=True)
            times[arm] = time.perf_counter() - started
        delta = times["reinstall"] - times["installed"]
        deltas.append(delta)
        print(f"round {round_number}: reinstall {times['reinstall']:.3f}s, installed {times['installed']:.3f}s, "
              f"difference {delta:.3f}s", flush=True)
    print(f"median paired difference: {statistics.median(deltas):.3f}s")


if __name__ == "__main__":
    main()
