#!/usr/bin/env python3
"""The web bundle jobs restore the React Compiler output cache before they build.

Without CMUX_VITE_TRANSFORM_CACHE every run compiled ~1540 functions with Babel from cold, and
"cmux-next web bundles (source-keyed cache)" and "build the web bundles for this source key"
were cancelled at timeout-minutes. The pane build in cmux-tui-build-package.yml is the pattern.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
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


class NightlySourceKey(unittest.TestCase):
    """Execute the real key step against a temporary, network-free source tree."""

    def run_key(self, key_script: str, cleanup_code: int = 0) -> tuple[subprocess.CompletedProcess, str]:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "scripts/cmux-next").mkdir()
            cleanup = root / "scripts/ci/clear-dirs.sh"
            cleanup.write_text(f"#!/bin/sh\nexit {cleanup_code}\n")
            cleanup.chmod(0o755)
            (root / "scripts/cmux-next/web-bundle-key.py").write_text(key_script)
            output = root / "output"
            result = subprocess.run(
                ["bash", str(ROOT / "scripts/ci/nightly-steps/inputs-web-bundles.sh"), "key"],
                cwd=root, env={**os.environ, "GITHUB_OUTPUT": str(output)},
                capture_output=True, text=True, timeout=15,
            )
            return result, output.read_text() if output.exists() else ""

    def test_success_writes_one_key_and_reports_both_phases(self) -> None:
        result, output = self.run_key('print("a" * 64)\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, "key=" + "a" * 64 + "\n")
        self.assertIn("web-bundle-key: cleanup took ", result.stderr)
        self.assertIn("web-bundle-key: source key took ", result.stderr)

    def test_key_failure_propagates_even_with_partial_stdout(self) -> None:
        result, output = self.run_key('print("a" * 64)\nraise SystemExit(7)\n')
        self.assertEqual(result.returncode, 7)
        self.assertEqual(output, "")

    def test_invalid_keys_do_not_become_cache_outputs(self) -> None:
        for data in ("", "invalid", "a" * 64 + "\nextra"):
            with self.subTest(data=data):
                result, output = self.run_key(f"print({data!r})\n")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(output, "")

    def test_cleanup_failure_stops_key_generation(self) -> None:
        result, output = self.run_key('print("a" * 64)\n', cleanup_code=9)
        self.assertEqual(result.returncode, 9)
        self.assertEqual(output, "")


if __name__ == "__main__":
    unittest.main()
