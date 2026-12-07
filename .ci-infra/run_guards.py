#!/usr/bin/env python3
"""Run cmux's CI guard tests from this repository against a manaflow-ai/cmux checkout.

Leo, 2026-12-07: "i merged all those things. those 99% feel like infra/ci. so idk why it's still going in the
monorepo." cmux's CI scripts (scripts/ci/**) and the tests that guard its workflows live here (cmux/), so a CI fix
lands in cmux-infra on green and never needs a product PR. GitHub reads workflow YAML only from the repository it
runs in, so .github/workflows stays in cmux; these tests read it from the cmux checkout they are given.

How a run works:
  1. overlay: cmux/scripts/ci/** and cmux/tests/** from this repository are copied over the cmux checkout
     (ROOT = parents[1] in every test, so a test reads the cmux tree it sits in);
  2. each file in cmux/guards.txt runs by itself from the cmux root (python3 FILE or bash FILE), in parallel, each
     inside --timeout;
  3. a failed file runs again on the base: the same cmux commit with --base-infra's copy over it (the pull request's
     base of this repository), or cmux's own files when the base has none. A file red on the base too is base red:
     named, not this change's. The run fails only on a file that passes on the base and fails here.

  run_guards.py --cmux PATH [--base-infra PATH] [--jobs N] [--timeout S] [--only FILE...]

--cmux is overwritten in place (a disposable CI checkout, or a `git worktree add`); the base rerun uses a
`git worktree` of the same commit next to it.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent  # cmux-infra/cmux


def overlay(src: Path, cmux: Path) -> None:
    """Copy src/scripts/ci and src/tests over cmux, keeping modes. Files cmux has and src lacks stay."""
    for sub in ("scripts/ci", "tests"):
        s = src / sub
        if not s.is_dir():
            continue
        shutil.copytree(s, cmux / sub, dirs_exist_ok=True, symlinks=True,
                        ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))


def guards(src: Path) -> list[str]:
    return [line.strip() for line in (src / "guards.txt").read_text().splitlines()
            if line.strip() and not line.startswith("#")]


def run_one(path: str, root: Path, timeout: int) -> tuple[str, bool, float, str]:
    cmd = ["bash", path] if path.endswith(".sh") else [sys.executable, path]
    t = time.monotonic()
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    try:
        p = subprocess.run(cmd, cwd=root, capture_output=True, text=True, timeout=timeout, env=env,
                           stdin=subprocess.DEVNULL)
        ok, out = p.returncode == 0, (p.stdout + p.stderr)
    except subprocess.TimeoutExpired as e:
        ok, out = False, f"timed out after {timeout}s\n{(e.stdout or b'')[-2000:]!r}"
    return path, ok, time.monotonic() - t, out


def run_all(paths: list[str], root: Path, jobs: int, timeout: int) -> dict[str, tuple[bool, float, str]]:
    res = {}
    with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
        for path, ok, dt, out in pool.map(lambda p: run_one(p, root, timeout), paths):
            res[path] = (ok, dt, out)
            print(f"{'ok  ' if ok else 'FAIL'} {dt:6.1f}s {path}", flush=True)
    return res


def base_tree(cmux: Path, base_infra: Path | None) -> Path:
    tmp = Path(tempfile.mkdtemp(prefix="cmux-guards-base."))
    tree = tmp / "cmux"
    subprocess.run(["git", "-C", str(cmux), "worktree", "add", "-q", "--detach", str(tree), "HEAD"], check=True)
    if base_infra is not None and (base_infra / "guards.txt").is_file():
        overlay(base_infra, tree)
    return tree


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--cmux", type=Path, required=True)
    ap.add_argument("--base-infra", type=Path, help="the base's cmux/ folder of this repository")
    ap.add_argument("--jobs", type=int, default=os.cpu_count() or 4)
    ap.add_argument("--timeout", type=int, default=600)
    ap.add_argument("--only", nargs="*", help="run these guard files only")
    a = ap.parse_args(argv)
    cmux = a.cmux.resolve()
    if not (cmux / ".github" / "workflows").is_dir():
        print(f"{cmux}: not a cmux checkout (no .github/workflows)", file=sys.stderr)
        return 2
    paths = a.only or guards(HERE)
    overlay(HERE, cmux)
    head = run_all(paths, cmux, a.jobs, a.timeout)
    failed = [p for p, (ok, _, _) in head.items() if not ok]
    new_reds, base_reds = [], []
    if failed:
        tree = base_tree(cmux, a.base_infra.resolve() if a.base_infra else None)
        base = run_all([p for p in failed if (tree / p).exists()], tree, a.jobs, a.timeout)
        for p in failed:
            (base_reds if p in base and not base[p][0] else new_reds).append(p)
    for p in new_reds:
        print(f"\n===== {p} (red here, green on the base) =====\n{head[p][2][-6000:]}")
    sha = subprocess.run(["git", "-C", str(cmux), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    print(f"\ncmux {sha}: {len(paths) - len(failed)} of {len(paths)} guard files passed; "
          f"base red ({len(base_reds)}): {base_reds}; new red ({len(new_reds)}): {new_reds}")
    return 1 if new_reds else 0


if __name__ == "__main__":
    sys.exit(main())
