#!/usr/bin/env python3
"""Run selected existing real-script regression tests alongside nightly-sim.

Every case gets its own empty HOME and temp dir. No GitHub, Apple, Sparkle,
R2, runner or Actions credentials are inherited. Local Git and loopback HTTP
fixtures are allowed. External HTTP proxies point at a closed loopback port.
This is fixture hygiene, not an OS-level network sandbox.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
MATRIX = HERE / "fault-matrix.json"
TIMEOUT = 35


def run_case(case):
    with tempfile.TemporaryDirectory(prefix="cmux-fault-") as scratch:
        work = Path(scratch)
        home = work / "home"
        tmp = work / "tmp"
        home.mkdir()
        tmp.mkdir()
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(home),
            "XDG_CONFIG_HOME": str(home / ".config"),
            "TMPDIR": str(tmp),
            "LANG": "C.UTF-8",
            "PYTHONDONTWRITEBYTECODE": "1",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ALLOW_PROTOCOL": "file",
            "HTTP_PROXY": "http://127.0.0.1:1",
            "HTTPS_PROXY": "http://127.0.0.1:1",
            "ALL_PROXY": "http://127.0.0.1:1",
            "http_proxy": "http://127.0.0.1:1",
            "https_proxy": "http://127.0.0.1:1",
            "all_proxy": "http://127.0.0.1:1",
            "NO_PROXY": "localhost,127.0.0.1,::1",
            "no_proxy": "localhost,127.0.0.1,::1",
        }
        script = ROOT / case["path"]
        if not script.is_file():
            raise RuntimeError(f"missing test: {script}")
        cmd = [sys.executable, str(script), "-v", *case["tests"]]
        started = time.monotonic()
        proc = subprocess.Popen(
            cmd, cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, start_new_session=True,
        )
        try:
            output, _ = proc.communicate(timeout=TIMEOUT)
            # An unexpected skip is a loss of coverage, even with exit status zero.
            ok = proc.returncode == 0 and "skipped=" not in output and "Ran 0 tests" not in output
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            output, _ = proc.communicate()
            output += f"\ncase exceeded {TIMEOUT}s\n"
            ok = False
        print(f"::group::{case['id']} ({time.monotonic() - started:.1f}s)")
        # Keep fixture annotations from being interpreted as real workflow commands.
        for line in output.splitlines():
            print("  " + line)
        print("::endgroup::")
        return ok


def main():
    matrix = json.loads(MATRIX.read_text())
    cases = matrix["runtime"]
    ids = {case["id"] for case in cases}
    if len(ids) != len(cases):
        raise ValueError("duplicate runtime case id")
    rows = matrix["coverage"]
    if len({row["id"] for row in rows}) != len(rows):
        raise ValueError("duplicate failure class")
    for row in rows:
        if row["level"] == "runtime":
            if not set(row["checks"].split(", ")) <= ids:
                raise ValueError(f"unknown runtime case for {row['id']}")
        if row["level"] == "graph":
            for scenario in row["checks"].split(", "):
                if not (HERE / "scenarios" / scenario).is_file():
                    raise ValueError(f"missing scenario {scenario}")
    results = {case["id"]: run_case(case) for case in cases}
    runtime_rows = [row for row in rows if row["level"] == "runtime"]
    passed = sum(all(results[key] for key in row["checks"].split(", ")) for row in runtime_rows)
    print(f"fault-matrix: {sum(results.values())}/{len(cases)} executable groups passed; "
          f"{passed}/{len(rows)} classes have passing runtime fixture coverage in this gate")
    print("Other levels are graph-only, existing outside this gate, or pending; "
          "runtime coverage is partial where the gap column says so.")
    for row in rows:
        print(f"{row['id']}: {row['level']} — {row['gap']}")
    return 0 if all(results.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
