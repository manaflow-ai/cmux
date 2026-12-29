#!/usr/bin/env python3
"""A pull request that adds a path anywhere runs the relevance-map guard before it lands.

#70655 (docs/lifecycle/) and #70854 (.github/cloud-prod-test-sweep/) added folders with no
docs/benches/relevance-map.toml unit and merged green; tests/test_bench_relevance_map.py then went red on the base,
and #75327 fixed the next one by hand. The step running that test routes on the map's own files, so the pull request
that added the folder never ran it. scripts/ci/fast_gate_static_checks.py now carries the guard with an ADDED input:
any added path selects it, on the route step's merge commit too.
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


def names(changed, added=()):
    return [g[0] for g in mod.selected(list(changed), list(added))]


def git(repo, *args):
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", "-c", "user.name=t", "-c", "user.email=t@t", *args],
                          check=True, capture_output=True, text=True, env=env).stdout


class RelevanceMapGuardRoutes(unittest.TestCase):
    def test_an_added_folder_anywhere_selects_it(self):
        self.assertIn(mod.MAPPED_GUARD, names(["docs/lifecycle/machines.md"], ["docs/lifecycle/machines.md"]))
        self.assertIn(mod.MAPPED_GUARD, names([".github/cloud-prod-test-sweep/request"],
                                              [".github/cloud-prod-test-sweep/request"]))

    def test_the_maps_own_inputs_select_it_and_an_edit_does_not(self):
        self.assertIn(mod.MAPPED_GUARD, names(["docs/benches/relevance-map.toml"]))
        self.assertIn(mod.MAPPED_GUARD, names(["scripts/bench/benchlib/relevance.py"]))
        self.assertNotIn(mod.MAPPED_GUARD, names(["docs/x.md"]))

    def test_the_added_marker_is_no_prefix(self):
        # "(any added path)" must never match a changed path by prefix, or every change would run the guard.
        self.assertNotIn(mod.MAPPED_GUARD, names([mod.ADDED + "x"]))

    def test_the_route_on_a_merge_commit_reads_the_adds_from_git(self):
        # The fast gates' route step passes --changed only; on its merge commit the adds come from git.
        env_p = unittest.mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            git(repo, "init", "-q", "-b", "main")
            (repo / "README.md").write_text("x\n")
            git(repo, "add", "-A")
            git(repo, "commit", "-qm", "base")
            git(repo, "checkout", "-qb", "lane")
            (repo / "lifecycle").mkdir()
            (repo / "lifecycle/machines.md").write_text("x\n")
            git(repo, "add", "-A")
            git(repo, "commit", "-qm", "add a folder")
            git(repo, "checkout", "-q", "main")
            (repo / "README.md").write_text("y\n")
            git(repo, "commit", "-qam", "base moves")
            git(repo, "merge", "-q", "--no-ff", "-m", "merge", "lane")
            changed = repo / "changed.txt"
            changed.write_text("lifecycle/machines.md\n")
            route = lambda: subprocess.run(
                [sys.executable, "-I", str(ROOT / "scripts/ci/fast_gate_static_checks.py"), "--repo", str(repo),
                 "--changed", str(changed), "--list"], capture_output=True, text=True, timeout=120)
            out = route()
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertIn(mod.MAPPED_GUARD, out.stdout)
            # The same --changed file on a plain (non-merge) head reads no adds from git: unchanged behavior.
            git(repo, "reset", "-q", "--hard", "HEAD^1")
            self.assertNotIn(mod.MAPPED_GUARD, route().stdout)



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
        or _os.environ.get("TEST_FAST_GATE_RELEVANCE_MAP_GUARD_SERIAL") == "1"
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
