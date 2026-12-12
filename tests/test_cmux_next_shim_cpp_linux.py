#!/usr/bin/env python3
"""The CEF shim C++ tests run on Linux, not a Mac.

Every scripts/cmux-next/test-*-cpp.sh compiles one header-only rule with no
CEF and no Apple SDK, so cmux-next-shim-cpp.yml runs them on Blacksmith Linux.
These contracts keep it that way: each script takes its compiler from
scripts/cmux-next/lib/cxx.sh (CXX, else xcrun clang++ on a Mac, else clang++)
instead of calling xcrun itself, the workflow runs every script, and its job
keeps the name required checks and the stall tools match on.
"""

import re
import unittest
from pathlib import Path

import yaml
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-shim-cpp.yml"
SCRIPTS = sorted((ROOT / "scripts" / "cmux-next").glob("test-*-cpp.sh"))
JOB_NAME = "CEF shim download state (C++)"


def job() -> dict:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["shim-downloads-cpp"]


class ShimCppLinuxTests(unittest.TestCase):
    def test_scripts_exist(self) -> None:
        self.assertGreaterEqual(len(SCRIPTS), 10)

    def test_scripts_take_the_shared_compiler(self) -> None:
        for script in SCRIPTS:
            text = script.read_text(encoding="utf-8")
            with self.subTest(script=script.name):
                self.assertIn('source "$root/scripts/cmux-next/lib/cxx.sh"', text)
                self.assertIsNone(re.search(r"^\s*[^#\n]*\bxcrun\b", text, re.M))

    def test_workflow_runs_every_script(self) -> None:
        runs = "\n".join(step.get("run", "") for step in job()["steps"])
        for script in SCRIPTS:
            with self.subTest(script=script.name):
                self.assertIn(f"./scripts/cmux-next/{script.name}", runs)

    def test_job_builds_zlib_before_the_cmux_page_test(self) -> None:
        # 2026-11-29: the cmux-linux runner has no zlib.h; every push run failed at cmux_page_packed.h while the
        # PR pipeline's shim-cpp step (needs = ["zlib"]) passed.
        runs = [step.get("run", "") for step in job()["steps"]]
        zlib = next(i for i, r in enumerate(runs) if '["tools"]["zlib"]' in r)
        page = next(i for i, r in enumerate(runs) if "test-cmux-page-path-cpp.sh" in r)
        self.assertLess(zlib, page)
        self.assertIn('"$GITHUB_ENV"', runs[zlib])

    def test_job_runs_on_linux_and_keeps_its_name(self) -> None:
        shim = job()
        self.assertEqual(shim["name"], JOB_NAME)
        runs_on = workflow_jobs.single_runs_on(shim)
        self.assertIn("ubuntu", runs_on)
        self.assertNotIn("macos", runs_on)
        self.assertNotIn("LANE_RUNNER", runs_on)
        steps = "\n".join(step.get("run", "") for step in shim["steps"])
        self.assertNotIn("select-ci-xcode", steps)

    def test_packed_page_test_gets_the_tables_zlib_first(self) -> None:
        # Run 46278466830: the runner image has no zlib.h, and only the pipeline's shim-cpp step got the
        # table's zlib tool. This job runs the same tool before the packed-page test.
        steps = job()["steps"]
        runs = [step.get("run", "") for step in steps]
        page = next(i for i, run in enumerate(runs) if "test-cmux-page-path-cpp.sh" in run)
        tool = next(i for i, run in enumerate(runs) if "['tools']['zlib']" in run)
        self.assertLess(tool, page)
        self.assertIn('CI_TOOLS=$CI_TOOLS" >> "$GITHUB_ENV"', runs[tool])


if __name__ == "__main__":
    unittest.main()
