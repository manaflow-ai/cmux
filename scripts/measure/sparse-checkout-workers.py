#!/usr/bin/env python3
"""Compare serial and parallel materialization of a sparse Git checkout.

The same 2,400-file fixture is narrowed before every sample. Each wide checkout
shares the same local blobs and writes the same paths. Setup, narrowing and
validation run outside the timer so it measures worktree writes, not fetches.

cmux-ci run --repo manaflow-ai/cmux --script scripts/measure/sparse-checkout-workers.py --ref SHA --kinds linux --class light --measurement
"""

import json
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import time


GIT_ENV = {
    **os.environ,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": os.devnull,
}


def git(root: Path, *args: str, **extra_env: str) -> None:
    subprocess.run(
        ["git", *args], cwd=root, env={**GIT_ENV, **extra_env}, check=True, capture_output=True
    )


def measure(root: Path) -> None:
    git(root, "init", "-q")
    (root / "base").write_text("initial\n", encoding="utf-8")
    contents = {}
    for group in range(48):
        folder = root / "extra" / f"folder{group:02}"
        folder.mkdir(parents=True)
        for number in range(50):
            file = folder / f"fixture{number:02}.rs"
            data = f"// fixture {group} {number}\n" + "const TEST: u8 = 1;\n" * 50
            file.write_text(data, encoding="utf-8")
            contents[file] = data
    git(root, "add", "-A")
    git(root, "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
        "commit", "-qm", "fixture")

    samples = {1: [], 8: []}
    trace = root / ".git" / "workers.json"
    for count in [1, 8, 8, 1, 1, 8]:
        git(root, "sparse-checkout", "set", "--no-cone", "--", "/base")
        trace.write_text("", encoding="utf-8")
        start = time.perf_counter()
        git(root, "-c", f"checkout.workers={count}", "sparse-checkout", "set", "--no-cone",
            "--", "/base", "/extra/", GIT_TRACE2_EVENT=str(trace))
        elapsed = time.perf_counter() - start

        events = map(json.loads, trace.read_text(encoding="utf-8").splitlines())
        workers = sum(
            event["event"] == "child_start" and "checkout--worker" in event.get("argv", [])
            for event in events
        )
        if workers != (0 if count == 1 else count):
            raise RuntimeError(f"checkout.workers={count} spawned {workers} workers")
        if any(file.read_text(encoding="utf-8") != data for file, data in contents.items()):
            raise RuntimeError("Sparse checkout materialized unexpected bytes")
        samples[count].append(elapsed)
        print(f"workers={count} spawned={workers} files={len(contents)} seconds={elapsed:.4f}", flush=True)

    for count, times in samples.items():
        print(f"workers={count} runs={len(times)} median_seconds={statistics.median(times):.4f}")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="cmux-sparse-workers-fixture.") as fixture:
        measure(Path(fixture))
