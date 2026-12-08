#!/usr/bin/env python3
"""Run declared Python regression lanes.

Each test runs as its own process. With `--jobs N` the lane runs N tests at a
time, so a test must keep its files and sockets in its own temporary
directory or pid-scoped names; entries marked `serial = true` in the
registry run first, alone, because they assert wall-clock bounds that a busy
machine could miss. Every test runs even after a failure so one red run names
every failing file, and each test's output prints as one block when it ends.

With `--shard K/N` it runs only the K-th of N parts of the lanes' tests, so N
machines can share a lane. With `--budget S` no test starts once S seconds have passed: the ones left are named
as not run (a warning, not a failure), and a test still running then gets BUDGET_GRACE_SECONDS more before it is
killed, so a wide selection ends with a verdict on what ran instead of its step's timeout (BUDGET, below). The parts are balanced by the seconds each test took
in CI (SECONDS_FILE; a test without a record counts UNKNOWN_SECONDS), longest
first onto the least loaded part, and each part keeps registry order.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

from test_execution_registry import load_tree


ROOT = Path(__file__).resolve().parents[2]
NON_RUNNABLE_LANES = {"legacy", "manual"}
SUPPORTED_REQUIREMENTS = {"fish"}
# A hung test must fail on its own rather than hold every later test's
# output until the job times out.
DEFAULT_TIMEOUT_SECONDS = 900
TIMEOUT_EXIT = 124
# Seconds per test on an owned Mac (CI logs' "==> path ok in Ns"); only balances shards.
SECONDS_FILE = ROOT / "scripts" / "ci" / "python-test-lane-seconds.json"
UNKNOWN_SECONDS = 5.0


@dataclass
class Result:
    path: str
    returncode: int
    seconds: float
    output: str


def environment_for(entry: dict[str, object]) -> dict[str, str]:
    requirements = entry.get("requirements", [])
    if not isinstance(requirements, list) or not all(isinstance(value, str) for value in requirements):
        raise SystemExit(f"{entry.get('path')}: requirements must be a list of strings")
    unknown = sorted(set(requirements) - SUPPORTED_REQUIREMENTS)
    if unknown:
        raise SystemExit(f"{entry.get('path')}: unsupported requirements: {', '.join(unknown)}")

    env = os.environ.copy()
    if "fish" in requirements and shutil.which("fish", path=env.get("PATH")) is None:
        raise SystemExit(f"{entry.get('path')}: lane requires fish on PATH")
    return env


# --budget: a running test's grace past the budget before it is killed (a failure, as any timeout). Why: on the base
# tier python-tests-reading-changes selects by every path changed since the last green tip, so a red streak widened
# the selection until it ran past the step's 900 s with no verdict at all (base linux run 46582641561, 2026-12-01:
# test_app_ffi_release_workflow.py alone took 327 s, then new_red_only.sh ran the whole selection again on the base).
BUDGET_GRACE_SECONDS = 60.0


def bounded_run(path: str, env: dict[str, str], log_path: Path, timeout: float, deadline: float | None) -> Result | None:
    """run_one, or None (not run) once DEADLINE (time.monotonic()) has passed; its timeout ends by the grace."""
    if deadline is not None:
        left = deadline - time.monotonic()
        if left <= 0:
            return None
        timeout = min(timeout, left + BUDGET_GRACE_SECONDS)
    return run_one(path, env, log_path, timeout)


def run_one(path: str, env: dict[str, str], log_path: Path, timeout: float) -> Result:
    # TMPDIR stays the inherited private per-user directory: tests keep Unix
    # sockets under it within macOS's 104-byte limit, and the Codex wrapper
    # refuses helpers below a world-writable ancestor such as /tmp.
    # Output goes to a file, not a pipe: a background process the test leaves
    # behind cannot hold the runner open by keeping the pipe's write end.
    # The CLI finds its socket password under Foundation's home directory,
    # which follows CFFIXED_USER_HOME rather than HOME. A runner account that
    # also runs cmux keeps a real password there, and the CLI then sends
    # `auth` to every fake socket fixture first. Give each test an empty home
    # unless the job already sets one; tests may still override it for their
    # own subprocesses.
    if "CFFIXED_USER_HOME" not in env:
        home = log_path.with_suffix(".home")
        home.mkdir(mode=0o700, exist_ok=True)
        env = {**env, "CFFIXED_USER_HOME": str(home)}
    started = time.monotonic()
    try:
        with log_path.open("wb") as log:
            try:
                process = subprocess.Popen(
                    [sys.executable, str(ROOT / path)],
                    cwd=ROOT,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                )
            except OSError as error:
                return Result(
                    path, 1, time.monotonic() - started,
                    f"run_python_test_lane: could not start test process: {error}\n",
                )
            try:
                returncode = process.wait(timeout=timeout)
                note = ""
                # Whatever the test left running in its group (a fixture's child that never ended) goes with it:
                # nothing a test started outlives it (cosmic-gray, 2026-11-10: a fake git spun for hours).
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
                process.wait()
                returncode = TIMEOUT_EXIT
                note = f"\nrun_python_test_lane: killed after {timeout:.0f}s timeout\n"
        output = log_path.read_text(encoding="utf-8", errors="replace") + note
    finally:
        log_path.unlink(missing_ok=True)
    return Result(path, returncode, time.monotonic() - started, output)


def shard(paths: list[str], seconds: dict[str, float], index: int, count: int) -> list[str]:
    """The `index`-th (1-based) of `count` parts of `paths`, balanced by `seconds`, in the order of `paths`."""
    loads = [0.0] * count
    part: dict[str, int] = {}
    for path in sorted(set(paths), key=lambda path: (-seconds.get(path, UNKNOWN_SECONDS), path)):
        lightest = min(range(count), key=lambda candidate: (loads[candidate], candidate))
        part[path] = lightest
        loads[lightest] += seconds.get(path, UNKNOWN_SECONDS)
    return [path for path in paths if part[path] == index - 1]


def shard_argument(value: str) -> tuple[int, int]:
    index, _, count = value.partition("/")
    if not (index.isdigit() and count.isdigit()) or not 1 <= int(index) <= int(count):
        raise argparse.ArgumentTypeError(f"--shard takes K/N with 1 <= K <= N, got {value!r}")
    return int(index), int(count)


def recorded_seconds() -> dict[str, float]:
    try:
        return {str(path): float(value) for path, value in json.loads(SECONDS_FILE.read_text()).items()}
    except (OSError, ValueError, AttributeError):
        return {}


def concurrent_submit_order(paths: list[str], seconds: dict[str, float]) -> list[int]:
    """Indices into `paths` ordered longest recorded runtime first, ties kept in registry order."""
    return sorted(range(len(paths)), key=lambda i: (-seconds.get(paths[i], UNKNOWN_SECONDS), i))


def report(result: Result) -> None:
    status = "ok" if result.returncode == 0 else f"FAILED (exit {result.returncode})"
    sys.stdout.write(f"==> {result.path} {status} in {result.seconds:.1f}s\n")
    sys.stdout.write(result.output)
    if result.output and not result.output.endswith("\n"):
        sys.stdout.write("\n")
    sys.stdout.flush()


def main(argv: list[str]) -> int:
    if "--list" not in argv:
        # A fleet host that runs no tests (a person's own Mac) refuses and names the fleet command
        # (tests/fleet_test_host.py; cosmic-gray, 2026-11-10).
        sys.path.insert(0, str(ROOT / "tests"))
        import fleet_test_host

        fleet_test_host.refuse_here()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lane", action="append", required=True, help="lane to run; repeat to run several together")
    parser.add_argument("--jobs", type=int, default=1, help="tests to run at once (serial entries always run alone)")
    parser.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT_SECONDS, help="seconds before one test is killed")
    parser.add_argument("--budget", type=float, help="seconds after which no test starts (the rest: not run, a warning)")
    parser.add_argument("--list", action="store_true", help="print lane members without executing them")
    parser.add_argument("--shard", type=shard_argument, help="K/N: run only the K-th of N balanced parts")
    parser.add_argument("--path", action="append", default=[],
                        help="run only this registered test (repeatable; before --shard splits them). "
                             "scripts/ci/affected_tests.py passes the tests a change selects")
    args = parser.parse_args(argv)
    if args.jobs < 1:
        raise SystemExit("--jobs must be at least 1")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        raise SystemExit("--timeout must be a positive finite number")
    if args.budget is not None and (not math.isfinite(args.budget) or args.budget <= 0):
        raise SystemExit("--budget must be a positive finite number")

    for lane in args.lane:
        if lane in NON_RUNNABLE_LANES:
            raise SystemExit(f"{lane!r} is inventory, not an executable lane")

    try:
        entries = load_tree(ROOT)
    except (OSError, ValueError) as error:
        raise SystemExit(str(error)) from error

    tests: list[dict[str, object]] = []
    for lane in args.lane:
        members = [entry for entry in entries if entry.get("lane") == lane]
        if not members:
            raise SystemExit(f"no tests registered for lane {lane!r}")
        tests.extend(members)

    for entry in tests:
        if not isinstance(entry.get("path"), str):
            raise SystemExit(f"lane {entry.get('lane')!r} contains an entry without a string path")
    if args.path:
        unknown = sorted(set(args.path) - {str(entry["path"]) for entry in tests})
        if unknown:
            raise SystemExit(f"not in lanes {', '.join(args.lane)}: {' '.join(unknown)}")
        wanted = set(args.path)
        tests = [entry for entry in tests if entry["path"] in wanted]
    if args.shard:
        chosen = set(shard([str(entry["path"]) for entry in tests], recorded_seconds(), *args.shard))
        tests = [entry for entry in tests if entry["path"] in chosen]
    if args.list:
        for entry in tests:
            print(entry["path"])
        return 0

    # Resolve every environment before starting anything so a missing
    # requirement fails fast instead of after minutes of other tests.
    planned = [(str(entry["path"]), environment_for(entry), entry.get("serial") is True) for entry in tests]
    serial = [item for item in planned if item[2]]
    concurrent = [item for item in planned if not item[2]]

    base = Path(tempfile.mkdtemp(prefix="cmux-lane-logs-"))
    started = time.monotonic()
    deadline = None if args.budget is None else started + args.budget
    results: list[Result] = []
    not_run: list[str] = []
    try:
        index = 0

        def slot() -> Path:
            nonlocal index
            index += 1
            return base / f"{index:03d}.log"

        for path, env, _ in serial:
            result = bounded_run(path, env, slot(), args.timeout, deadline)
            if result is None:
                not_run.append(path)
                continue
            report(result)
            results.append(result)

        seconds = recorded_seconds()
        order = concurrent_submit_order([path for path, _, _ in concurrent], seconds)
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            submitted = {}
            for i in order:
                path, env, _ = concurrent[i]
                submitted[i] = pool.submit(bounded_run, path, env, slot(), args.timeout, deadline)
            # Print in registry order so logs stay comparable between runs;
            # submitting longest recorded tests first prevents a late straggler
            # from holding one thread open after the rest of the pool finishes.
            for i in range(len(concurrent)):
                result = submitted[i].result()
                if result is None:
                    not_run.append(concurrent[i][0])
                    continue
                report(result)
                results.append(result)
    finally:
        shutil.rmtree(base, ignore_errors=True)

    failed = [result for result in results if result.returncode != 0]
    print(
        f"==> {len(results)} tests in {time.monotonic() - started:.1f}s "
        f"(jobs={args.jobs}, serial={len(serial)}); {len(failed)} failed"
    )
    for result in failed:
        print(f"FAILED: {result.path} (exit {result.returncode})")
    if not_run:
        print(f"::warning title=test budget::{len(not_run)} of {len(not_run) + len(results)} tests not run: "
              f"past the {args.budget:.0f} s budget")
        for path in not_run:
            print(f"not run (past the budget): {path}")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
