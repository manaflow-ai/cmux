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
import ast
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

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from test_execution_registry import load_tree  # noqa: E402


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
# Files whose `__main__` delegates to tests/unittest_shard.py fan out across up to this many
# parallel `--shard K/N` workers when `--jobs > 1` so a long multi-case suite (such as
# tests/test_cmux_next_prepush_gate.py, which runs 4x sharded in cmux-next-slow-checks.txt)
# cannot bottleneck the lane past the step timeout.
DEFAULT_FILE_SHARDS = 4
# When a lane/shard runs only a single unittest_shard-capable suite (such as
# tests/test_cmux_next_prepush_gate.py in python-tests-reading-changes-1), allow up to
# MAX_SOLO_FILE_SHARDS workers so idle CPUs cut the straggler wall time.
MAX_SOLO_FILE_SHARDS = 6
# Optional sitecustomize shim that routes yaml.safe_load to CSafeLoader (~11x faster workflow parsing).
FAST_YAML_DIR = Path(__file__).resolve().parent / "fast_yaml"


@dataclass
class Result:
    path: str
    returncode: int
    seconds: float
    output: str
    budget_cut: bool = False  # killed by the --budget grace, not by its own timeout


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
RETRY_TIMEOUT_SECONDS = 120.0
RETRY_MIN_SECONDS = 30.0
# A test whose recorded time (SECONDS_FILE) is past RETRY_TIMEOUT_SECONDS gets this many times its record when it runs
# alone, or it can never pass the retry: test_app_ffi_release_workflow.py (319.7 s recorded) was killed at 120 s alone on
# cmux#81758, #81636, #81750 and #81541 (2026-12-12) and counted as a new red while the base ran it green in 237-321 s.
RETRY_RECORD_FACTOR = 1.5


def retry_timeout(path: str, seconds: dict[str, float], room: float | None) -> float:
    """Seconds a budget-killed test gets alone: the floor, or 1.5x its recorded time, never past the step's room."""
    want = max(RETRY_TIMEOUT_SECONDS, RETRY_RECORD_FACTOR * seconds.get(path, 0.0))
    return want if room is None else min(want, room)


def step_room() -> float | None:
    """Seconds left before CI_STEP_DEADLINE (epoch) less a margin; None when no deadline is set."""
    raw = os.environ.get("CI_STEP_DEADLINE", "")
    try:
        return float(raw) - time.time() - 60.0
    except ValueError:
        return None


def bounded_run(path: str, env: dict[str, str], log_path: Path, timeout: float, deadline: float | None,
                extra_args: tuple[str, ...] = ()) -> Result | None:
    """run_one, or None (not run) once DEADLINE (time.monotonic()) has passed; its timeout ends by the grace."""
    if deadline is not None:
        left = deadline - time.monotonic()
        if left <= 0:
            return None
        if left + BUDGET_GRACE_SECONDS < timeout:
            timeout = left + BUDGET_GRACE_SECONDS
            cut = True
        else:
            cut = False
    else:
        cut = False
    result = run_one(path, env, log_path, timeout, extra_args) if extra_args else run_one(path, env, log_path, timeout)
    result.budget_cut = cut and result.returncode == TIMEOUT_EXIT
    return result


def run_one(path: str, env: dict[str, str], log_path: Path, timeout: float,
            extra_args: tuple[str, ...] = ()) -> Result:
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
    if env.get("CMUX_FAST_YAML") != "0" and FAST_YAML_DIR.is_dir():
        shim = str(FAST_YAML_DIR)
        cur = env.get("PYTHONPATH", "")
        parts = [part for part in cur.split(os.pathsep) if part]
        if shim not in parts:
            env = {**env, "PYTHONPATH": os.pathsep.join([shim, *parts])}
    started = time.monotonic()
    try:
        with log_path.open("wb") as log:
            try:
                process = subprocess.Popen(
                    [sys.executable, str(ROOT / path), *extra_args],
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
                # nothing a test started outlives it (a lead Mac, 2026-11-10: a fake git spun for hours).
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


def _is_main_guard(node: ast.If) -> bool:
    test = node.test
    if not isinstance(test, ast.Compare) or len(test.ops) != 1 or not isinstance(test.ops[0], ast.Eq):
        return False
    if len(test.comparators) != 1:
        return False
    pair = (test.left, test.comparators[0])
    return any(
        isinstance(lhs, ast.Name) and lhs.id == "__name__"
        and isinstance(rhs, ast.Constant) and rhs.value == "__main__"
        for lhs, rhs in (pair, (pair[1], pair[0]))
    )


def supports_unittest_shard(path: Path) -> bool:
    """True when `path` invokes `unittest_shard.main()` inside its `if __name__ == '__main__':` body."""
    try:
        source = path.read_text(encoding="utf-8")
        # An ASCII source without this identifier cannot contain the call.
        # Non-ASCII identifiers can normalize to unittest_shard in the AST.
        if "unittest_shard" not in source and source.isascii():
            return False
        tree = ast.parse(source)
    except (OSError, UnicodeDecodeError, SyntaxError, ValueError):
        return False
    for node in tree.body:
        if not isinstance(node, ast.If) or not _is_main_guard(node):
            continue
        for stmt in node.body:
            for sub in ast.walk(stmt):
                if (
                    isinstance(sub, ast.Call)
                    and isinstance(sub.func, ast.Attribute)
                    and isinstance(sub.func.value, ast.Name)
                    and sub.func.value.id == "unittest_shard"
                    and sub.func.attr == "main"
                ):
                    return True
    return False


def file_shard_count(path: str, jobs: int, *, max_shards: int = DEFAULT_FILE_SHARDS) -> int:
    if jobs <= 1:
        return 1
    return min(max_shards, jobs) if supports_unittest_shard(ROOT / path) else 1


def combine_shard_results(path: str, shard_results: list[Result]) -> Result:
    returncode = 0
    for result in shard_results:
        if result.returncode == TIMEOUT_EXIT:
            returncode = TIMEOUT_EXIT
            break
        if result.returncode != 0 and returncode == 0:
            returncode = result.returncode
    seconds = max((result.seconds for result in shard_results), default=0.0)
    chunks = [
        result.output if result.output.endswith("\n") else f"{result.output}\n"
        for result in shard_results
        if result.output
    ]
    return Result(path, returncode, seconds, "".join(chunks),
                  budget_cut=any(result.budget_cut for result in shard_results))


def concurrent_submit_order(paths: list[str], seconds: dict[str, float],
                            sharded: set[str] | None = None) -> list[int]:
    """Indices into `paths` ordered sharded files first, then longest recorded runtime first, ties kept in registry order."""
    sharded = sharded or set()
    return sorted(
        range(len(paths)),
        key=lambda i: (0 if paths[i] in sharded else 1, -seconds.get(paths[i], UNKNOWN_SECONDS), i),
    )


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
        # (tests/fleet_test_host.py; a lead Mac, 2026-11-10).
        sys.path.insert(0, str(ROOT / "tests"))
        import fleet_test_host

        fleet_test_host.refuse_here()
    parser = argparse.ArgumentParser(description=__doc__)
    chosen_lanes = parser.add_mutually_exclusive_group(required=True)
    chosen_lanes.add_argument("--lane", action="append", help="lane to run; repeat to run several together")
    # The manual lane is inventory: no workflow step runs its files, so a red one stayed red unseen
    # (tests/test_ci_fork_runner_routing.py, parked manual while red). The post-merge batch sweeps it
    # at the merged tip (cmux-next-tooling-tests-batch.yml, job manual-lane); a pull request never does.
    chosen_lanes.add_argument("--manual-sweep", action="store_true",
                              help="run every manual-lane test (the post-merge sweep; --lane manual still refuses)")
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

    for lane in args.lane or []:
        if lane in NON_RUNNABLE_LANES:
            raise SystemExit(f"{lane!r} is inventory, not an executable lane")
    if args.manual_sweep:
        args.lane = ["manual"]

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
            if not result.budget_cut:
                report(result)
            results.append(result)

        seconds = recorded_seconds()
        max_file_shards = MAX_SOLO_FILE_SHARDS if len(concurrent) == 1 else DEFAULT_FILE_SHARDS
        shard_counts = {path: file_shard_count(path, args.jobs, max_shards=max_file_shards) for path, _, _ in concurrent}
        sharded_paths = {path for path, count in shard_counts.items() if count > 1}
        order = concurrent_submit_order([path for path, _, _ in concurrent], seconds, sharded_paths)
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            submitted = {}
            for i in order:
                path, env, _ = concurrent[i]
                count = shard_counts[path]
                if count > 1:
                    submitted[i] = [
                        pool.submit(bounded_run, path, env, slot(), args.timeout, deadline, ("--shard", f"{k}/{count}"))
                        for k in range(1, count + 1)
                    ]
                else:
                    submitted[i] = [pool.submit(bounded_run, path, env, slot(), args.timeout, deadline)]
            # Print in registry order so logs stay comparable between runs;
            # submitting sharded and longest recorded tests first prevents a late straggler
            # from holding one thread open after the rest of the pool finishes.
            for i in range(len(concurrent)):
                path = concurrent[i][0]
                part_results = [future.result() for future in submitted[i]]
                if any(part is None for part in part_results):
                    # A shard past the budget leaves the test's verdict incomplete: report it not run, not passed.
                    not_run.append(path)
                    continue
                result = combine_shard_results(path, part_results) if len(part_results) > 1 else part_results[0]
                if not result.budget_cut:
                    report(result)
                results.append(result)
        # A budget-grace kill may be contention. Retry alone after the pool drains and report one final result
        # per file, so the base comparison can attribute failures and ignore diagnostics from the cut attempt.
        envs = {path: env for path, env, _ in planned}
        for position, result in enumerate(results):
            if not result.budget_cut:
                continue
            alone_timeout = retry_timeout(result.path, seconds, step_room())
            if alone_timeout < RETRY_MIN_SECONDS:
                print(f"{result.path}: budget kill not retried (no room before the step deadline)")
                report(result)
                continue
            print(f"{result.path}: killed by the budget grace beside other tests; retrying once alone ({alone_timeout:.0f}s)")
            again = run_one(result.path, envs[result.path], slot(), alone_timeout)
            results[position] = again
            report(again)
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
