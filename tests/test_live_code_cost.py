#!/usr/bin/env python3
"""scripts/measure/live-code-cost.py: the report from two fake builds and fake instant-create runs."""
import json
import multiprocessing
import os
import random
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), ".."))
SCRIPT = os.path.join(ROOT, "scripts", "measure", "live-code-cost.py")
SHA = "0123456789abcdef0123456789abcdef01234567"


def read(path):
    with open(path) as f:
        return f.read()


def fake_app(root, name, binary_bytes):
    macos = os.path.join(root, name, "Contents", "MacOS")
    os.makedirs(macos)
    with open(os.path.join(macos, "cmux"), "wb") as f:
        f.write(b"\0" * binary_bytes)
    with open(os.path.join(macos, "libextra.dylib"), "wb") as f:
        f.write(b"\0" * 10)
    return os.path.join(root, name)


def fake_run(out, rnd, arm, visible, rng):
    runs = [{"command": "split_right", "phase": "idle", "visible_ms": visible + rng.random(), "key_ms": 1.0}
            for _ in range(40)]
    with open(os.path.join(out, f"bench-instant-r{rnd}-{arm}-{SHA[:8]}.json"), "w") as f:
        json.dump({"runs": runs}, f)


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class LiveCodeCostReport(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is LiveCodeCostReport:
            _ensure_fork_pool()

    @_fork_case("LiveCodeCostReport")
    def test_builds_sizes_and_a_slower_live_build(self):
        rng = random.Random(1)
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "out")
            os.makedirs(out)
            regular = fake_app(tmp, "regular.app", 1000)
            live = fake_app(tmp, "live.app", 3000)
            for rnd in range(1, 5):
                fake_run(out, rnd, "before", 10.0, rng)
                fake_run(out, rnd, "after", 20.0, rng)
            # An earlier commit's file in the folder never joins an arm.
            with open(os.path.join(out, "bench-instant-r9-after-ffffffff.json"), "w") as f:
                json.dump({"runs": [{"command": "split_right", "phase": "idle", "visible_ms": 1.0}]}, f)
            p = subprocess.run([sys.executable, SCRIPT, "--out", out, "--sha", SHA, "--regular-app", regular,
                                "--regular-build-s", "100", "--live-app", live, "--live-build-s", "250", "--rounds", "4"],
                               capture_output=True, text=True)
            self.assertEqual(p.returncode, 0, p.stderr)
            result = json.loads(read(os.path.join(out, "result.json")))
            self.assertEqual(result["builds"]["regular"]["binary_bytes"], 1000)
            self.assertEqual(result["builds"]["live"]["binary_bytes"], 3000)
            self.assertEqual(result["builds"]["live"]["app_bytes"], 3010)
            self.assertEqual((result["bench"]["jobs_a"], result["bench"]["jobs_b"]), (4, 4))
            report = read(os.path.join(out, "REPORT.md"))
            self.assertIn("| build, s | 100 | 250 | 2.5 |", report)
            row = next(r for r in result["bench"]["rows"] if r["metric"] == "visible_ms")
            self.assertEqual(row["verdict"]["p50"], "REGRESSION")
            self.assertIn("| split_right/idle | visible_ms | p50 |", report)
            self.assertIn("LIVE-CODE-COST", p.stdout)

    @_fork_case("LiveCodeCostReport")
    def test_no_runs_still_reports_the_builds(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "out")
            os.makedirs(out)
            app = fake_app(tmp, "a.app", 5)
            p = subprocess.run([sys.executable, SCRIPT, "--out", out, "--sha", SHA, "--regular-app", app,
                                "--regular-build-s", "1", "--live-app", app, "--live-build-s", "2"],
                               capture_output=True, text=True)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn("Verdicts: none", read(os.path.join(out, "REPORT.md")))

    @_fork_case("LiveCodeCostReport")
    def test_a_missing_or_failed_run_fails_after_the_report(self):
        rng = random.Random(2)
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "out")
            os.makedirs(out)
            app = fake_app(tmp, "a.app", 5)
            for rnd in (1, 2):
                fake_run(out, rnd, "before", 10.0, rng)
            fake_run(out, 1, "after", 10.0, rng)
            base = [sys.executable, SCRIPT, "--out", out, "--sha", SHA, "--regular-app", app,
                    "--regular-build-s", "1", "--live-app", app, "--live-build-s", "2", "--rounds", "2"]
            p = subprocess.run(base, capture_output=True, text=True)
            self.assertNotEqual(p.returncode, 0)
            self.assertIn("runs read A 2, B 1 of 2", p.stderr)
            self.assertTrue(os.path.exists(os.path.join(out, "REPORT.md")))
            fake_run(out, 2, "after", 10.0, rng)
            self.assertEqual(subprocess.run(base, capture_output=True).returncode, 0)
            self.assertNotEqual(subprocess.run(base + ["--failed", "1"], capture_output=True).returncode, 0)


_FORK_CLASSES["LiveCodeCostReport"] = LiveCodeCostReport


if __name__ == "__main__":
    unittest.main()
