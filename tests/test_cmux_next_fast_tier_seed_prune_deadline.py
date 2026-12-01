#!/usr/bin/env python3
"""The fast-tier seed's prune stops before the job's deadline, so a saved seed ends green, not cancelled.

Seed run 46315225357 (11-29) ran the fast tier for 23 min and saved both seeds, then the 4 min prune ran into the
job's 30 min limit and the runner cancelled the job. The job now records JOB_END_EPOCH first, and the prune runs
for at most the time left less PRUNE_LEAVE_S: it is skipped below 30 s and cut, not cancelled, at its bound. Runs
the step's own script with a stand-in prune.
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-fast-tier-seed.yml"
FAILURES: list[str] = []


def check(ok: bool, message: str) -> None:
    if not ok:
        FAILURES.append(message)


def seed_job(doc: dict) -> dict:
    for job in doc["jobs"].values():
        if any(step.get("name") == "Prune seeds older than a day" for step in job.get("steps", [])):
            return job
    raise SystemExit("no job runs the prune")


def run_prune(script: str, *, end_in: int | None, prune_s: float, leave: int = 180) -> tuple[int, str, float]:
    """Runs the step with scripts/ci/r2_cache_prune.py replaced by a sleep of prune_s seconds."""
    with tempfile.TemporaryDirectory() as tmp:
        stand_in = Path(tmp) / "scripts" / "ci"
        stand_in.mkdir(parents=True)
        (stand_in / "r2_cache_prune.py").write_text(f"import time\ntime.sleep({prune_s})\nprint('pruned')\n")
        env = {"PATH": os.environ["PATH"], "PRUNE_LEAVE_S": str(leave), "CI_CACHE_R2_ENDPOINT": "https://x",
               "CI_CACHE_R2_BUCKET": "b"}
        if end_in is not None:
            env["JOB_END_EPOCH"] = str(int(time.time()) + end_in)
        began = time.monotonic()
        done = subprocess.run(["bash", "-eo", "pipefail", "-c", script], cwd=tmp, env=env,
                              capture_output=True, text=True, timeout=60)
        return done.returncode, done.stdout + done.stderr, time.monotonic() - began


def main() -> int:
    doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    job = seed_job(doc)
    steps = job["steps"]
    first = steps[0]
    check("JOB_END_EPOCH" in first.get("run", "") and "matrix.timeout" in first.get("run", ""),
          "the seed job's first step must record JOB_END_EPOCH from matrix.timeout")
    prune = next(step for step in steps if step.get("name") == "Prune seeds older than a day")
    check(prune.get("continue-on-error") is True, "the prune stays best effort (continue-on-error)")
    check(str(prune.get("env", {}).get("PRUNE_LEAVE_S", "")).isdigit(), "the prune names its PRUNE_LEAVE_S")
    script = prune["run"]

    code, out, took = run_prune(script, end_in=180 + 10, prune_s=5)
    check(code == 0 and "Prune skipped" in out and "pruned" not in out and took < 3,
          f"with 10 s left the prune must be skipped and exit 0 (code {code}, {took:.1f}s): {out}")

    code, out, took = run_prune(script, end_in=180 + 32, prune_s=50)
    check(code == 0 and "Prune cut at" in out and "pruned" not in out and took < 45,
          f"a prune longer than the time left must be cut and exit 0 (code {code}, {took:.1f}s): {out}")

    code, out, took = run_prune(script, end_in=3600, prune_s=0.1)
    check(code == 0 and "pruned" in out, f"with time to spare the prune runs (code {code}): {out}")

    code, out, took = run_prune(script, end_in=None, prune_s=0.1)
    check(code == 0 and "pruned" in out, f"with no known deadline the prune still runs (code {code}): {out}")

    if FAILURES:
        for failure in FAILURES:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    print("fast-tier seed prune deadline: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
