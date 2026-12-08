#!/usr/bin/env python3
"""scripts/ci/overflow_memory_floor.py reads a reusable workflow's jobs under their caller, and pins pr-pipeline linux.

cmux#77190's `pr pipeline / linux` (jobs 147499068051 and 147687324002, 2026-12-08) ran on a Namespace 4x8 (8 GiB),
the shape CI_OVERFLOW_LINUX named, and its webviews typecheck was SIGKILLed twice, alone the second time: `vp check`'s
tsgolint peaks at 8.3 GB RSS on 4 cores (7.1 GB even under GOMEMLIMIT=4GiB). The job is measured as pr-router.yml's
"pr pipeline / linux" (11.3 GiB p95, class l), so the guard, reading only pr-pipeline.yml's own job name, missed it.
"""
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import overflow_memory_floor as omf  # noqa: E402

VOCAB = json.loads((ROOT / ".github/runner-vocabulary.json").read_text())


class OverflowMemoryFloorTest(unittest.TestCase):
    def test_the_tree_fits(self):
        self.assertEqual(omf.misfits(ROOT), [])

    def test_the_pr_pipeline_linux_job_never_lands_on_8_gib(self):
        doc = omf.yaml.safe_load((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        tier = omf.tier_of(str(doc["jobs"]["linux"]["runs-on"]))
        self.assertIn(tier, ("_L", "_XL"))
        self.assertGreaterEqual(omf.caps(VOCAB)[tier], 16)

    @unittest.skipUnless(hasattr(omf, "callers"), "cmux-infra#2603 reaches scripts/ci with its pin bump")
    def test_a_reusable_workflow_job_is_measured_under_its_caller(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / ".github/workflows").mkdir(parents=True)
            (root / ".github/runner-vocabulary.json").write_text(json.dumps(VOCAB))
            (root / ".github/job-size-classes.json").write_text(json.dumps({"jobs": {
                ".github/workflows/caller.yml|pipe / build (2/3)": {"mem_gib": 11.3, "oom": 11},
                ".github/workflows/caller.yml|pipe / build (1/3)": {"mem_gib": 2.0, "oom": 0},
            }}))
            (root / ".github/workflows/caller.yml").write_text(
                "jobs:\n  pipe:\n    name: pipe\n    uses: ./.github/workflows/callee.yml\n")
            callee = root / ".github/workflows/callee.yml"
            bare = "${{ vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}"
            callee.write_text(f"jobs:\n  build:\n    name: build\n    runs-on: \"{bare}\"\n")
            self.assertEqual([(f, j, m) for f, j, m, *_ in omf.misfits(root)], [("callee.yml", "build", 11.3)])
            sized = "${{ vars.CI_OVERFLOW_LINUX && vars.CI_OVERFLOW_LINUX_L || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}"
            callee.write_text(f"jobs:\n  build:\n    name: build\n    runs-on: \"{sized}\"\n")
            self.assertEqual(omf.misfits(root), [])


if __name__ == "__main__":
    unittest.main()
