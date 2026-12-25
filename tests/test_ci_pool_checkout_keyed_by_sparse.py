#!/usr/bin/env python3
"""Each pool mirror checkout keeps one reused workspace per sparse list (rnd rc-454d007c).

Jobs with different sparse lists took turns with one reused .git per runner, so a fast-gates job after a guards job
widened the tree first: median 6.4 s widening, against 1.8 s reusing the same list and 5.1 s fresh (bench run
46133992029, 4 runs each on cmux-linux pool runners). Each list now keeps its own workspace beside
$GITHUB_WORKSPACE, moved in and out by a rename.

This runs every "Pool mirror" checkout step whole against a local mirror: list A, list B, then A again must bring
back A's own workspace (same inodes, nothing rewritten), and the stash keeps at most 4 lists.
"""
from __future__ import annotations

import functools
import os
import subprocess
import tempfile
import io
import multiprocessing
import threading
import time
import sys
import unittest
from pathlib import Path

import yaml

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
MIRROR = "/var/lib/cmux-git/cmux.git/objects"


_BASE_LOADER = getattr(yaml, "CBaseLoader", yaml.BaseLoader)


@functools.lru_cache(maxsize=1)
def _pool_steps_cached() -> tuple[tuple[str, str], ...]:
    found = []
    for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
        text = path.read_text(encoding="utf-8")
        if "\\" not in text and (MIRROR not in text or "workspace=$reuse" not in text):
            continue
        for job_name, job in (yaml.load(text, Loader=_BASE_LOADER).get("jobs") or {}).items():
            for step in job.get("steps") or []:
                run = step.get("run") or ""
                if MIRROR in run and "workspace=$reuse" in run:
                    found.append((f"{path.name}:{job_name}:{step.get('name')}", run))
    return tuple(found)


def pool_steps() -> list[tuple[str, str]]:
    return list(_pool_steps_cached())


GIT_ENV = {**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"}


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t", *args], cwd=cwd, env=GIT_ENV, check=True,
                          capture_output=True, text=True).stdout


class KeyedBySparse(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="pool-keyed-"))
        self.addCleanup(subprocess.run, ["rm", "-rf", str(self.tmp)])
        seed = self.tmp / "seed"
        git(self.tmp, "init", "-q", "-b", "main", str(seed))
        for rel in ("a/x", "b/y", "c/z", "top.txt"):
            (seed / rel).parent.mkdir(parents=True, exist_ok=True)
            (seed / rel).write_text(rel)
        git(seed, "add", "-A")
        git(seed, "commit", "-qm", "one")
        (seed / "a/w").write_text("w")
        git(seed, "add", "-A")
        git(seed, "commit", "-qm", "two")
        self.seed, self.sha = seed, git(seed, "rev-parse", "HEAD").strip()
        git_fixture_env.clone_repo(seed, self.tmp / "mirror.git", "--bare", cwd=self.tmp, env=GIT_ENV)
        self.parent = self.tmp / "work"
        self.ws = self.parent / "ws"
        self.ws.mkdir(parents=True)

    def run_step(self, run: str, sparse: str) -> str:
        script = run.replace(MIRROR, str(self.tmp / "mirror.git/objects")).replace(
            "https://github.com/$GITHUB_REPOSITORY", "file://" + str(self.seed))
        env = {**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GITHUB_WORKSPACE": str(self.ws),
               "GITHUB_REPOSITORY": "o/r", "SHA": self.sha, "TOKEN": "t", "SPARSE": sparse}
        result = subprocess.run(["bash", "-c", script], cwd=self.ws, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_each_list_gets_its_own_workspace_back(self) -> None:
        steps = pool_steps()
        self.assertGreaterEqual(len(steps), 11, steps)
        for label, run in steps:
            with self.subTest(step=label):
                # a fresh workspace per step: one step's layout is not another's
                subprocess.run(["rm", "-rf", str(self.parent)], check=True)
                self.ws.mkdir(parents=True)
                a, b = "/*\n!/*/\n/a/\n", "/*\n!/*/\n/b/\n"
                self.assertIn("workspace=fresh", self.run_step(run, a))
                inode = (self.ws / "a/x").stat().st_ino
                self.assertIn("workspace=fresh", self.run_step(run, b))
                if "git config core.sparseCheckout true" in run:  # a step without patterns checks out every path
                    self.assertFalse((self.ws / "a/x").exists())
                out = self.run_step(run, a)
                self.assertIn("workspace=reused", out)
                self.assertEqual((self.ws / "a/x").stat().st_ino, inode, "A's workspace came back, not rewritten")
                self.assertEqual(git(self.ws, "rev-parse", "HEAD").strip(), self.sha)
                stash = self.parent / ".pool-ws"
                self.assertEqual(len(list(stash.iterdir())), 1)
                self.assertTrue(next(stash.iterdir()).joinpath("b/y").exists())

    def test_stash_keeps_four_lists(self) -> None:
        run = next(r for label, r in pool_steps() if label.startswith("cmux-next-fast-gates.yml"))
        for n in range(7):
            self.run_step(run, f"/*\n!/*/\n/a/\n# list {n}\n")
        self.assertLessEqual(len(list((self.parent / ".pool-ws").iterdir())), 4)

    def test_a_workspace_this_step_did_not_key_is_left_to_the_reuse_check(self) -> None:
        # The first job after this lands finds an unkeyed .git: it is reused in place, not thrown away.
        run = next(r for label, r in pool_steps() if label.startswith("cmux-next-fast-gates.yml"))
        self.run_step(run, "/*\n!/*/\n/a/\n")
        (self.ws / ".git/cmux-pool-key").unlink()
        self.assertIn("workspace=reused", self.run_step(run, "/*\n!/*/\n/b/\n"))
        self.assertFalse((self.parent / ".pool-ws").exists())



def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_test_worker(method_name: str) -> tuple[str, bool, str]:
    suite = unittest.TestSuite([KeyedBySparse(method_name)])
    stream = io.StringIO()
    result = unittest.TextTestRunner(stream=stream, verbosity=1).run(suite)
    return method_name, result.wasSuccessful(), stream.getvalue()


def _maybe_run_parallel() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get("TEST_CI_POOL_CHECKOUT_KEYED_BY_SPARSE_SERIAL") == "1"
        or sys.platform == "win32"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
    ):
        return
    names = sorted(unittest.defaultTestLoader.getTestCaseNames(KeyedBySparse))
    workers = min(len(names), 3, _available_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    started = time.monotonic()
    pool = ctx.Pool(processes=workers)
    try:
        results = pool.map(_run_test_worker, names, chunksize=1)
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated
        raise
    else:
        pool.close()
        pool.join()  # bounded: all map tasks completed and pool closed
    failed = [(name, output) for name, ok, output in results if not ok]
    elapsed = time.monotonic() - started
    for name, output in failed:
        sys.stderr.write(f"=== FAIL {name} ===\n{output}\n")
    sys.stderr.write(f"Ran {len(results)} tests in {elapsed:.3f}s (parallel x{workers})\n\n")
    sys.stderr.write("OK\n" if not failed else f"FAILED (failures={len(failed)})\n")
    raise SystemExit(0 if not failed else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
