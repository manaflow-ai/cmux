#!/usr/bin/env python3
"""Measure optional registry-history attribution time/RSS as history grows or stalls.

Run: cmux-ci run --class light --measurement --script scripts/measure/registry-attribution-bound.py --ref HEAD_SHA --arg --before --arg BASE_VALIDATOR --arg --after --arg scripts/ci/validate_test_execution_registry.py
Or: python3 scripts/measure/registry-attribution-bound.py --before BASE_VALIDATOR --after scripts/ci/validate_test_execution_registry.py
Both validator files need their adjacent registry modules. Output is JSON; fixtures are local
synthetic Git producers, never a network fetch. An outer deadline also bounds the old version.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys
import tempfile
import time
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass


PRODUCER = """#!{python}
import os, sys, time
mode, count = os.environ['HISTORY_CASE'], int(os.environ['HISTORY_RECORDS'])
if mode == 'silent':
    time.sleep(5)
else:
    os.write(1, b'\\x01' + b'a' * 40 + b'\\taddition\\0\\ntests/test_one.py\\0')
    if mode == 'partial':
        time.sleep(5)
    else:
        record = b'\\x01' + b'b' * 40 + b'\\tolder commit\\0\\nother/file.py\\0'
        for offset in range(0, count, 1000):
            os.write(1, record * min(1000, count - offset))
"""


def child(args) -> None:
    sys.path.insert(0, str(Path(args.validator).resolve().parent))
    import validate_test_execution_registry as validator
    validator.ATTRIBUTION_TIMEOUT_SECONDS = args.budget
    paths = {"tests/test_one.py"}
    if args.case in {"partial", "silent"}:
        paths.add("tests/test_missing.py")
    started = time.monotonic()
    found = validator.added_by_each(paths, Path(args.fixture), set())
    print(json.dumps({"seconds": time.monotonic() - started,
                      "maxrss": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
                      "rss_unit": "bytes" if sys.platform == "darwin" else "KiB",
                      "found": found}), flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before")
    parser.add_argument("--after")
    parser.add_argument("--records", default="1000,100000")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--budget", type=float, default=0.2)
    parser.add_argument("--outer-timeout", type=float, default=1.5)
    parser.add_argument("--child", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--validator", help=argparse.SUPPRESS)
    parser.add_argument("--fixture", help=argparse.SUPPRESS)
    parser.add_argument("--case", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.child:
        child(args)
        return 0
    if not args.before or not args.after:
        parser.error("--before and --after are required")
    results = []
    with tempfile.TemporaryDirectory(prefix="registry-history-measure-") as folder:
        fixture = Path(folder)
        git = fixture / "git"
        git.write_text(PRODUCER.format(python=sys.executable), encoding="utf-8")
        git.chmod(0o755)
        for version, validator in (("before", args.before), ("after", args.after)):
            for mode, count in [("resolved", int(n)) for n in args.records.split(",")] + [("silent", 0), ("partial", 0)]:
                for trial in range(args.rounds):
                    command = [sys.executable, __file__, "--child", "--validator", str(Path(validator).resolve()),
                               "--fixture", folder, "--case", mode, "--budget", str(args.budget)]
                    env = {**os.environ, "PATH": folder + os.pathsep + os.environ["PATH"],
                           "HISTORY_CASE": mode, "HISTORY_RECORDS": str(count)}
                    started = time.monotonic()
                    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                               env=env, start_new_session=True, text=True)
                    try:
                        stdout, stderr = process.communicate(timeout=args.outer_timeout)
                        result = json.loads(stdout) if process.returncode == 0 else {"error": stderr, "exit": process.returncode}
                    except subprocess.TimeoutExpired:
                        result = {"outer_timeout": True}
                    finally:
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        process.communicate()
                    results.append({"version": version, "case": mode, "records": count, "trial": trial,
                                    "wall_seconds": time.monotonic() - started, **result})
    safe_print(json.dumps({"budget_seconds": args.budget, "outer_timeout_seconds": args.outer_timeout,
                      "results": results}, indent=2))
    expected = {"tests/test_one.py": "aaaaaaaaaaaa (addition)"}
    return int(any(row.get("outer_timeout") or "error" in row or row.get("found") != (
        {} if row["case"] == "silent" else expected) for row in results if row["version"] == "after"))


if __name__ == "__main__":
    raise SystemExit(main())
