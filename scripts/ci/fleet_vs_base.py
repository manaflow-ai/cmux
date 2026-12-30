#!/usr/bin/env python3
"""Run one fleet step at a change's base and at its head at once, and print only the failures the head adds.

    python3 scripts/ci/fleet_vs_base.py [--base SHA] [--head SHA] [--out DIR] -- CMUX_CI_RUN_ARGS...

  e.g. python3 scripts/ci/fleet_vs_base.py -- --step package-test-lane --arg=CmuxNextSidebarTests

Both `cmux-ci run --ref SHA --no-supersede CMUX_CI_RUN_ARGS` steps are submitted together, so the fleet runs them
side by side and the wall time is the slower of the two, not their sum. Their logs go to DIR (default a new temp
directory) as base.log and head.log. Then scripts/ci/test_reds.py's classify, the same per-test judge
base_red_excuse.py uses on a CI run, compares the head's failing tests with the base's. It prints the tests
that fail only at the head, the tests that also fail at the base, and the tests that fail only at the base.

--head defaults to HEAD and --base to its merge-base with origin/feat-cmux-next. Both must be pushed, because
cmux-ci takes a 40-hex SHA that GitHub has. CMUX_CI names the cmux-ci binary (default: cmux-ci on PATH).

Exit 0: the head adds no failing test (green, or every red is the base's). Exit 1: the head adds one, or crashes, or
its results are cut short. Exit 2: no verdict, because a step did not start or its log names no test.

Why (Leo, 2026-11-28, ask-3ff6f851cf): "i felt like aziz was taking too long in his own verification loops so we
can scrutinize what exactly that loop was and how we can make those better". On cmux#64304 the loop ran
CmuxNextSidebarTests at the head and at the base 072d46d1 on two fleet Macs, one after the other. It then
matched 4 red suites and 364 issues by hand ("identical fingerprint, so this PR adds no red"), and the whole loop
took 2 h 16 m. cmux#64301 took 4.5 h the same way. No tool ran a fleet step at both commits and compared them;
base_red_excuse.py only reads GitHub Actions runs.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
BASE_BRANCH = "origin/feat-cmux-next"


def load_test_reds():
    module = sys.modules.get("test_reds")  # one module object per file, whichever loads it first (tests/test_script_module_loads.py)
    if module is None:
        spec = importlib.util.spec_from_file_location("test_reds", ROOT / "scripts/ci/test_reds.py")
        module = importlib.util.module_from_spec(spec)
        sys.modules["test_reds"] = module
        spec.loader.exec_module(module)
    return module


def git(*args: str) -> str:
    return run_bounded(["git", *args], cwd=ROOT, check=True, capture_output=True, text=True,
                          timeout=60).stdout.strip()


def resolve(head: str, base: str) -> tuple[str, str]:
    if base:
        with ThreadPoolExecutor(max_workers=2) as pool:
            head_fut = pool.submit(git, "rev-parse", head or "HEAD")
            base_fut = pool.submit(git, "rev-parse", base)
            return base_fut.result(), head_fut.result()
    head_sha = git("rev-parse", head or "HEAD")
    base_sha = git("merge-base", head_sha, BASE_BRANCH)
    return base_sha, head_sha


def step_argv(cmux_ci: str, sha: str, run_args: list[str]) -> list[str]:
    # --no-supersede: the two steps come from one worktree, so without it the newer one would replace the other.
    return [cmux_ci, "run", "--ref", sha, "--no-supersede", *run_args]


def run_both(argvs: dict[str, list[str]], out: Path, popen=subprocess.Popen) -> dict[str, tuple[int, float]]:
    """Start every step at once and wait for all of them. Returns {name: (exit code, seconds)}; logs land in out."""
    started, procs, files = time.monotonic(), {}, {}
    try:
        for name, argv in argvs.items():
            files[name] = open(out / f"{name}.log", "wb")
            procs[name] = popen(argv, stdout=files[name], stderr=subprocess.STDOUT)
        if len(procs) > 1:
            def _wait_one(item: tuple[str, subprocess.Popen]) -> tuple[str, tuple[int, float]]:
                name, proc = item
                return name, (proc.wait(), time.monotonic() - started)

            with ThreadPoolExecutor(max_workers=len(procs)) as pool:
                done = dict(pool.map(_wait_one, procs.items()))
        else:
            done = {name: (proc.wait(), time.monotonic() - started) for name, proc in procs.items()}
    finally:
        for f in files.values():
            f.close()
    return done


def judge(reds, head_log: str, base_log: str, head_code: int, base_code: int, base: str) -> tuple[int, list[str]]:
    with ThreadPoolExecutor(max_workers=2) as pool:
        head_fut = pool.submit(reds.read, head_log)
        base_fut = pool.submit(reds.read, base_log)
        head_failed = head_fut.result().failed
        base_failed = base_fut.result().failed
    only_base = sorted(base_failed - head_failed)
    tail = [f"fail only at {base} (fixed or not run at the head): {len(only_base)}"
            + (f": {'; '.join(only_base)[:400]}" if only_base else "")]
    if head_code == 0:
        return 0, ["head green: the step passed at the head", *tail]
    verdict = reds.classify(head_log, base_log, "the step", base)
    if verdict is None:
        why = "the base's step did not finish either" if base_code else "the base's step passed"
        return 2, [f"no verdict: the head's step failed (exit {head_code}) but its log names no failing test, crash "
                   f"or cut-short run ({why}); read head.log", *tail]
    shared = [f"also fail at {base}: {len(verdict.shared)}"
              + (f": {'; '.join(verdict.shared)[:400]}" if verdict.shared else "")]
    if verdict.own:
        return 1, ["new at the head:", *[f"  {r}" for r in verdict.reasons], *shared, *tail]
    return 0, [f"no new failure: every failing test at the head fails at {base} too", *shared, *tail]


def main(argv: list[str] | None = None, popen=subprocess.Popen) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if "--" not in argv:
        print("fleet_vs_base: give the cmux-ci run arguments after --, e.g. -- --step package-test-lane "
              "--arg=CmuxNextSidebarTests", file=sys.stderr)
        return 2
    cut = argv.index("--")
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", default="", help=f"base commit (default: merge-base with {BASE_BRANCH})")
    parser.add_argument("--head", default="", help="head commit (default: HEAD)")
    parser.add_argument("--out", default="", help="directory for base.log and head.log (default: a new temp dir)")
    args = parser.parse_args(argv[:cut])
    run_args = argv[cut + 1:]
    if not run_args or any(a == "--ref" or a.startswith("--ref=") for a in run_args):
        print("fleet_vs_base: name the step after -- (no --ref: this script sets it per side)", file=sys.stderr)
        return 2
    base, head = resolve(args.head, args.base)
    out = Path(args.out).expanduser() if args.out else Path(tempfile.mkdtemp(prefix="fleet-vs-base-"))
    out.mkdir(parents=True, exist_ok=True)
    cmux_ci = os.environ.get("CMUX_CI") or "cmux-ci"
    print(f"fleet_vs_base: base {base[:12]} and head {head[:12]} at once; logs in {out}", file=sys.stderr)
    done = run_both({"base": step_argv(cmux_ci, base, run_args), "head": step_argv(cmux_ci, head, run_args)},
                    out, popen=popen)
    for name in ("base", "head"):
        print(f"fleet_vs_base: {name} exit {done[name][0]} after {done[name][1] / 60:.1f} min", file=sys.stderr)
    read = lambda name: (out / f"{name}.log").read_text(encoding="utf-8", errors="replace")
    code, lines = judge(load_test_reds(), read("head"), read("base"), done["head"][0], done["base"][0],
                        f"the base {base[:12]}")
    print("\n".join(lines))
    return code


if __name__ == "__main__":
    raise SystemExit(main())
