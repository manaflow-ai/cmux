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


if __name__ == "__main__":
    unittest.main()
