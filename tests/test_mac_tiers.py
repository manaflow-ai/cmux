#!/usr/bin/env python3
"""scripts/ci/mac_tiers.py: the Mac tiers the step table's `mac` steps ask for (ci/steps.toml)."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import functools
import json
import multiprocessing
import os
import subprocess
import sys
import tempfile
import threading
import traceback
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "mac_tiers.py"
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import mac_tiers  # noqa: E402

SWIFT = "Packages/macOS/CmuxNext/Sources/CmuxNextActions/ActionRegistry.swift"


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        outcome = self._case_results[fn.__name__]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


_FORK_CLS = None


def _run_fork_case(name: str):
    assert _FORK_CLS is not None
    inst = _FORK_CLS(methodName=name)
    inst._running_in_pool = True
    try:
        try:
            inst.setUp()
            try:
                getattr(inst, name)()
            finally:
                inst.tearDown()
        finally:
            inst.doCleanups()
        return name, None
    except unittest.SkipTest as exc:
        return name, ("skip", str(exc))
    except BaseException:
        return name, ("fail", traceback.format_exc())


def _run_cases_in_fork_pool(cls, case_names, max_workers: int):
    global _FORK_CLS
    prev = _FORK_CLS
    _FORK_CLS = cls
    try:
        workers = min(_usable_cpus(), len(case_names), max_workers)
        if (
            workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_run_fork_case", None) is _run_fork_case
        ):
            try:
                ctx = multiprocessing.get_context("fork")
                pool = ctx.Pool(processes=workers)
                try:
                    items = pool.map(_run_fork_case, case_names)
                    pool.close()
                    pool.join()
                except BaseException:
                    pool.terminate()
                    pool.join()
                    raise
                return dict(items)
            except (OSError, ValueError):
                pass
        return dict(_run_fork_case(name) for name in case_names)
    finally:
        _FORK_CLS = prev


class MacTiersTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        case_names = sorted(
            name for name, val in cls.__dict__.items()
            if getattr(val, "_is_fork_case", False)
        )
        cls._case_results = _run_cases_in_fork_pool(cls, case_names, max_workers=8)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False):
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def env(self, paths: list[str] | None, raw: bytes | None = None, **pr) -> dict[str, str]:
        tmp = Path(self.tmp.name)
        env = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
               "CI_IDLE_BASE_MERGE_SKIP": "0"}
        if raw is not None or paths is not None:
            listed = tmp / "paths"
            listed.write_bytes(raw if raw is not None else "".join(f"{p}\n" for p in paths).encode())
            env["CI_PATHS_FILE"] = str(listed)
        event = {"action": "synchronize",
                 "pull_request": {"draft": False, "labels": [], "head": {"repo": {"full_name": "manaflow-ai/cmux"}},
                                  **pr}}
        (tmp / "event.json").write_text(json.dumps(event))
        env["GITHUB_EVENT_PATH"] = str(tmp / "event.json")
        return env

    def tiers(self, env: dict[str, str]) -> dict[str, str]:
        return mac_tiers.tiers(ROOT, env)[0]

    @_fork_case
    def test_a_swift_source_routes_both_tiers(self) -> None:
        values = self.tiers(self.env([SWIFT]))
        self.assertEqual(values["fast_tier"], "true")
        self.assertEqual(values["swift_canary"], "true")
        self.assertIn("CmuxNextActions", values["swift_canary_targets"].split())

    @_fork_case
    def test_a_change_no_tier_reads_routes_none(self) -> None:
        for path in ("docs/x.md", "ci/steps.toml", "scripts/ci/mac_tiers.py", ".github/workflows/pr-pipeline.yml"):
            values = self.tiers(self.env([path]))
            self.assertEqual((values["fast_tier"], values["swift_canary"]), ("false", "false"), path)

    @_fork_case
    def test_an_unknown_change_routes_every_tier(self) -> None:
        values = self.tiers(self.env(None))
        self.assertEqual((values["fast_tier"], values["swift_canary"]), ("true", "false"))
        self.assertEqual(values["full"], "true")

    @_fork_case
    def test_the_paths_may_be_nul_separated(self) -> None:
        self.assertEqual(self.tiers(self.env(None, raw=f"{SWIFT}\0".encode()))["swift_canary"], "true")
        # Not one path: a Swift path and a doc read as one file would route nothing.
        self.assertEqual(self.tiers(self.env(None, raw=f"{SWIFT}\0docs/x.md\0".encode()))["fast_tier"], "true")

    @_fork_case
    def test_a_draft_routes_no_mac_tier(self) -> None:
        values = self.tiers(self.env([SWIFT], draft=True))
        self.assertEqual((values["fast_tier"], values["swift_canary"], values["macos"]), ("false", "false", "false"))
        # full-ci runs the Mac tiers on a draft (every tier: the full tier, not the small-diff canary).
        values = self.tiers(self.env([SWIFT], draft=True, labels=[{"name": "full-ci"}]))
        self.assertEqual((values["fast_tier"], values["full"]), ("true", "true"))

    @_fork_case
    def test_a_fork_runs_the_canary_only_with_full_ci(self) -> None:
        fork = {"head": {"repo": {"full_name": "someone/cmux"}}}
        values = self.tiers(self.env([SWIFT], **fork))
        self.assertEqual((values["fast_tier"], values["swift_canary"]), ("true", "false"))
        # With full-ci a fork's change runs the full tier, as a same-repository one does (the router's own rule).
        values = self.tiers(self.env([SWIFT], labels=[{"name": "full-ci"}], **fork))
        self.assertEqual((values["fast_tier"], values["full"]), ("true", "true"))

    @_fork_case
    def test_has_exits_by_the_tier(self) -> None:
        def has(tier: str, paths: list[str], tag: str) -> subprocess.CompletedProcess:
            sub = Path(self.tmp.name) / tag
            sub.mkdir()
            listed = sub / "paths"
            listed.write_bytes("".join(f"{p}\n" for p in paths).encode())
            event = {"action": "synchronize",
                     "pull_request": {"draft": False, "labels": [], "head": {"repo": {"full_name": "manaflow-ai/cmux"}}}}
            (sub / "event.json").write_text(json.dumps(event))
            env = {
                **os.environ,
                "GITHUB_EVENT_NAME": "pull_request",
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "CI_IDLE_BASE_MERGE_SKIP": "0",
                "CI_PATHS_FILE": str(listed),
                "GITHUB_EVENT_PATH": str(sub / "event.json"),
            }
            return subprocess.run([sys.executable, "-I", str(SCRIPT), "has", tier], env=env, capture_output=True,
                                  text=True, timeout=300)

        with ThreadPoolExecutor(max_workers=3) as pool:
            f_done = pool.submit(has, "swift_canary", [SWIFT], "has-canary")
            f_miss = pool.submit(has, "fast_tier", ["docs/x.md"], "has-miss")
            f_bad = pool.submit(
                subprocess.run, [sys.executable, "-I", str(SCRIPT), "has", "nope"],
                capture_output=True, text=True, timeout=60,
            )
            done = f_done.result()
            miss = f_miss.result()
            bad = f_bad.result()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("swift_canary=true", done.stdout.splitlines())
        self.assertEqual(miss.returncode, 1)
        self.assertNotEqual(bad.returncode, 0)

    @_fork_case
    def test_route_appends_to_the_github_output(self) -> None:
        out = Path(self.tmp.name) / "out"
        env = {**os.environ, **self.env([SWIFT])}
        done = subprocess.run([sys.executable, "-I", str(SCRIPT), "route", "--github-output", str(out)], env=env,
                              capture_output=True, text=True, timeout=300)
        self.assertEqual(done.returncode, 0, done.stderr)
        lines = out.read_text().splitlines()
        self.assertIn("fast_tier=true", lines)
        self.assertIn("swift_canary=true", lines)

    @_fork_case
    def test_anything_unread_routes_every_tier(self) -> None:
        env = {**os.environ, **self.env([SWIFT])}
        env["GITHUB_EVENT_PATH"] = str(Path(self.tmp.name) / "missing.json")
        # A missing event is read as no labels and no head facts: the paths still route.
        self.assertEqual(self.tiers(env)["swift_canary"], "true")


if __name__ == "__main__":
    unittest.main()
