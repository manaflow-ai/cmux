#!/usr/bin/env python3
"""The static checks' base export runs the same CI overlay the merge checkout runs.

2026-12-13: the fleet worker laid cmux-infra's ci-stable scripts/ci over cmux#80844's checkout (4 Swift files changed),
while scripts/ci/fast_gate_static_checks.py exported the base with `git archive`, the base's own committed copy. A guard
whose script or linted file differs between the two ("Fleet rule lints" on scripts/ci/cmux_next_screen_sharing_host.py,
"Persisted formats") read as findings the pull request added, and four PRs on older bases failed "static checks
(changed inputs)" on controller placement. export() now lays the merge checkout's uncommitted scripts/ci and tests
files on the base, as guards_reached.sh (cmux-infra#6665) and new_red_only.sh do.
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest.mock
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import fast_gate_static_checks as mod  # noqa: E402


def git(repo, *args):
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", "-c", "user.name=t", "-c", "user.email=t@t", *args],
                          check=True, capture_output=True, text=True, env=env).stdout


class BaseExportCarriesTheOverlay(unittest.TestCase):
    def setUp(self):
        env_p = unittest.mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name) / "repo"
        (self.repo / "scripts" / "ci").mkdir(parents=True)
        (self.repo / "tests").mkdir()
        (self.repo / "app").mkdir()
        git(self.repo, "init", "-q")
        (self.repo / "scripts" / "ci" / "guard.py").write_text("committed guard\n")
        (self.repo / "tests" / "test_guard.py").write_text("committed test\n")
        (self.repo / "app" / "view.swift").write_text("base view\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "parent")
        (self.repo / "app" / "view.swift").write_text("base view 2\n")
        git(self.repo, "commit", "-q", "-am", "base")
        self.base = git(self.repo, "rev-parse", "HEAD").strip()
        # The pull request: a Swift-only change, committed.
        (self.repo / "app" / "view.swift").write_text("head view\n")
        git(self.repo, "commit", "-q", "-am", "head")
        # The overlay: ci-stable's copy laid over the checkout, uncommitted, plus a file new to the tree.
        (self.repo / "scripts" / "ci" / "guard.py").write_text("ci-stable guard\n")
        (self.repo / "scripts" / "ci" / "helper.py").write_text("ci-stable helper\n")
        (self.repo / "tests" / "test_guard.py").write_text("ci-stable test\n")
        # An uncommitted file outside the overlay roots is not the overlay and stays out of the base.
        (self.repo / "app" / "view.swift").write_text("scratch edit\n")

    def test_the_base_export_runs_the_merge_checkouts_ci_copy(self):
        into = Path(self.tmp.name) / "base"
        into.mkdir()
        mod.export(self.repo, self.base, into)
        self.assertEqual((into / "scripts" / "ci" / "guard.py").read_text(), "ci-stable guard\n")
        self.assertEqual((into / "scripts" / "ci" / "helper.py").read_text(), "ci-stable helper\n")
        self.assertEqual((into / "tests" / "test_guard.py").read_text(), "ci-stable test\n")
        self.assertEqual((into / "app" / "view.swift").read_text(), "base view 2\n")
        # The export is still the base's tree to git: HEAD is the base and HEAD^1 resolves.
        self.assertEqual(git(into, "rev-parse", "HEAD").strip(), self.base)
        git(into, "rev-parse", "--verify", "HEAD^1")

    def test_a_checkout_with_no_overlay_exports_the_base_as_committed(self):
        git(self.repo, "checkout", "-q", "--", ".")
        for extra in ("scripts/ci/helper.py",):
            (self.repo / extra).unlink()
        into = Path(self.tmp.name) / "base"
        into.mkdir()
        mod.export(self.repo, self.base, into)
        self.assertEqual((into / "scripts" / "ci" / "guard.py").read_text(), "committed guard\n")
        self.assertFalse((into / "scripts" / "ci" / "helper.py").exists())



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_FAST_GATE_STATIC_CHECKS_BASE_OVERLAY_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in errs:
        _sys.stderr.write("=" * 70 + f"\nERROR: {label}\n" + "-" * 70 + f"\n{tb}")
    for label, tb in fails:
        _sys.stderr.write("=" * 70 + f"\nFAIL: {label}\n" + "-" * 70 + f"\n{tb}")
    _sys.stderr.write("-" * 70 + f"\nRan {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        parts = []
        if fails:
            parts.append(f"failures={len(fails)}")
        if errs:
            parts.append(f"errors={len(errs)}")
        if skips:
            parts.append(f"skipped={len(skips)}")
        joined = ", ".join(parts)
        _sys.stderr.write(f"FAILED ({joined})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
