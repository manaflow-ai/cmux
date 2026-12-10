#!/usr/bin/env python3
"""The web bundle jobs restore the React Compiler output cache before they build.

Without CMUX_VITE_TRANSFORM_CACHE every run compiled ~1540 functions with Babel from cold, and
"cmux-next web bundles (source-keyed cache)" and "build the web bundles for this source key"
were cancelled at timeout-minutes. The pane build in cmux-tui-build-package.yml is the pattern.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
JOBS = {
    "cmux-next.yml": ("web-bundles", "Build the web bundles for this source key"),
    "cmux-next-web-bundle-publish.yml": ("build", "Build the web bundles"),
}


def steps(workflow: str, job: str) -> list[dict]:
    doc = yaml.safe_load((ROOT / ".github/workflows" / workflow).read_text())
    return doc["jobs"][job]["steps"]


class CompilerCache(unittest.TestCase):
    def test_build_reads_the_restored_cache(self) -> None:
        for workflow, (job, build) in JOBS.items():
            with self.subTest(workflow=workflow):
                names = [s.get("name") for s in steps(workflow, job)]
                self.assertIn("Restore the React Compiler cache", names)
                restore = names.index("Restore the React Compiler cache")
                at = names.index(build)
                self.assertLess(restore, at, "the cache is restored before the build")
                step = steps(workflow, job)[at]
                self.assertEqual(step.get("env", {}).get("CMUX_VITE_TRANSFORM_CACHE"),
                                 "${{ steps.compiler-cache.outputs.dir }}")
                r = steps(workflow, job)[restore]
                self.assertTrue(r.get("continue-on-error"), "a miss is the cold build, never a failure")
                self.assertIn("timeout-minutes", r)

    def test_only_feat_pushes_write_the_cache(self) -> None:
        for workflow, (job, _) in JOBS.items():
            for s in steps(workflow, job):
                if s.get("name") == "Save the React Compiler cache":
                    self.assertIn("github.event_name == 'push'", s["if"])
                    self.assertIn("refs/heads/feat-cmux-next", s["if"])


if __name__ == "__main__":
    unittest.main()
