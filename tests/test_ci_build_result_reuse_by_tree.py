#!/usr/bin/env python3
"""scripts/ci/build_result.py keys a leg on its source tree only when its caller sets reuse_by_tree (a test or check
leg, or the tree-addressed machine channel); every other leg keeps its own commit in the key, and a hit names both
the build commit and the commit that reused it."""
from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("build_result_reuse", ROOT / "scripts" / "ci" / "build_result.py")
build_result = importlib.util.module_from_spec(SPEC)
sys.modules["build_result_reuse"] = build_result
SPEC.loader.exec_module(build_result)

COMMIT, OTHER = "a" * 40, "b" * 40


def env(commit, reuse):
    inputs = {"version": f"0.0.0-r2.sha-{commit}", "package_npm": False}
    if reuse is not None:
        inputs["reuse_by_tree"] = reuse
    return {"BUILD_RESULT_COMMIT": commit, "BUILD_RESULT_WORKFLOW_SHA": commit, "BUILD_RESULT_TREE_KEY": "c" * 40,
            "BUILD_RESULT_INPUTS": json.dumps(inputs), "BUILD_RESULT_MATRIX": "{}"}


class ReuseByTree(unittest.TestCase):
    def test_an_opted_in_leg_shares_the_key_across_same_tree_commits(self):
        self.assertEqual(build_result.key(env(COMMIT, True)), build_result.key(env(OTHER, True)))

    def test_every_other_leg_keeps_its_commit(self):
        for reuse in (False, None):
            with self.subTest(reuse=reuse):
                self.assertNotEqual(build_result.key(env(COMMIT, reuse)), build_result.key(env(OTHER, reuse)))

    def test_a_packaging_leg_keeps_its_commit_even_opted_in(self):
        for name in build_result.COMMIT_BOUND:
            with self.subTest(name=name):
                a, b = env(COMMIT, True), env(OTHER, True)
                for e in (a, b):
                    e["BUILD_RESULT_INPUTS"] = json.dumps(json.loads(e["BUILD_RESULT_INPUTS"]) | {name: True})
                self.assertNotEqual(build_result.key(a), build_result.key(b))

    def test_a_hit_names_the_build_commit_and_the_reusing_commit(self):
        with tempfile.TemporaryDirectory() as d:
            root, store, out = Path(d) / "src", Path(d) / "store", Path(d) / "out"
            (root / "dist").mkdir(parents=True)
            (root / "dist" / "bin").write_bytes(b"x")
            key = build_result.key(env(COMMIT, True))
            build_result.pack(store, key, ["dist"], root, env(COMMIT, True))
            dest = Path(d) / "dest"
            dest.mkdir()
            out.write_text("")
            build_result.main.__globals__["os"].environ.update(
                {"BUILD_RESULT_COMMIT": OTHER, "GITHUB_OUTPUT": str(out)})
            try:
                build_result.main(["unpack", "--dir", str(store), "--key", key, "--root", str(dest)])
            finally:
                for k in ("BUILD_RESULT_COMMIT", "GITHUB_OUTPUT"):
                    build_result.main.__globals__["os"].environ.pop(k, None)
            lines = out.read_text().splitlines()
            self.assertIn("hit=true", lines)
            self.assertIn(f"commit={COMMIT}", lines)
            self.assertIn(f"reused_at={OTHER}", lines)


if __name__ == "__main__":
    unittest.main()
