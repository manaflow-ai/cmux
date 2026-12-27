#!/usr/bin/env python3
"""The kit job's simulator tests reuse the pool build (Xcode's build/test split) instead of building twice.

"Build the iOS simulator tests for the pool" runs `xcodebuild build-for-testing` into the job's DerivedData. The
simulator test step, its Mac fallback and the iOS bench then ran `xcodebuild test`, which built it all again for the
concrete destination: base run 46148625284 spent 209 s building, 478 s in the test step (200 to 260 s of tests) and
197 s in the bench step. With the products there, scripts/ci/ios-kit-sim-mac-test.sh and the bench run
`test-without-building`; without them they build and test as before.
Leo, 2026-11-27 (ask-3ff6f851cf): "potentially the build/test dichotomy that xcode sometimes have too...".

  python3 tests/test_ios_kit_sim_test_without_building.py
"""

from __future__ import annotations

import concurrent.futures
import functools
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/ios-kit-sim-mac-test.sh"
WORKFLOW = ROOT / ".github/workflows/cmux-next-ios-kit.yml"

MEASURED = ROOT / "scripts/ci/ios_kit_measured_alone.py"


@functools.lru_cache(maxsize=1)
def measured_tree() -> str:
    """xcresulttool's test tree with every measured test (`ios_kit_measured_alone.py ids`) passed, one bundle per
    target, so the measured pass after the main run (T43) sees each one run. Read from the script, not listed here:
    a test gated later (T54 gated seven) is in the tree without an edit to this file."""
    ids = subprocess.run(["python3", str(MEASURED), "ids"], capture_output=True, text=True, check=True, timeout=60).stdout.split()
    bundles: dict[str, list[dict]] = {}
    for item in ids:
        target, ident = item.removeprefix("-only-testing:").split("/", 1)
        bundles.setdefault(target, []).append(
            {"nodeType": "Test Case", "result": "Passed", "name": ident.rsplit("/", 1)[-1], "nodeIdentifier": ident})
    if not bundles:
        raise AssertionError("ios_kit_measured_alone.py ids listed no measured test")
    return json.dumps({"testNodes": [{"nodeType": "Unit test bundle", "name": target, "children": cases}
                                     for target, cases in bundles.items()]})


# xcresulttool: every result bundle holds every measured test, passed (measured_tree), so the measured pass after
# the main run (scripts/ci/ios_kit_measured_alone.py, T43) sees each one run.
FAKE_XCRUN = """#!/bin/bash
if [[ "$1 $2" == "simctl list" ]]; then
  echo '{"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-26-0": [{"name": "iPhone 17", "udid": "U-1"}]}}'
fi
if [[ "$1 $2 $3" == "xcresulttool get test-results" ]]; then
  cat "$FAKE_TREE"
fi
exit 0
"""
FAKE_XCODEBUILD = """#!/bin/bash
echo "$1" >> "$XCB_LOG"
exit 0
"""


@functools.lru_cache(maxsize=1)
def steps() -> dict:
    workflow = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=_YAML_SAFE_LOADER)
    return {s.get("id") or s.get("name"): s for s in workflow["jobs"]["kit-tests"]["steps"]}


class ScriptTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._bin_tmp = tempfile.TemporaryDirectory(prefix="ios-kit-sim-bin-")
        cls._bin_dir = Path(cls._bin_tmp.name)
        for name, body in (("xcrun", FAKE_XCRUN), ("xcodebuild", FAKE_XCODEBUILD)):
            (cls._bin_dir / name).write_text(body, encoding="utf-8")
            (cls._bin_dir / name).chmod(0o755)

    @classmethod
    def tearDownClass(cls) -> None:
        cls._bin_tmp.cleanup()

    def run_script(self, prebuilt: str, xctestrun: bool) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            bin_dir = self._bin_dir
            derived = tmp_path / "dd"
            # The pool build's own DerivedData (tests/test_ios_sim_pool_own_derived_data.py).
            (derived / "pool-build/Build/Products").mkdir(parents=True)
            if xctestrun:
                (derived / "pool-build/Build/Products/CmuxMobileKit-Package_iphonesimulator26.0-arm64.xctestrun").write_text(
                    "", encoding="utf-8")
            log = tmp_path / "xcb.log"
            tree = tmp_path / "tree.json"
            tree.write_text(measured_tree(), encoding="utf-8")
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", RUNNER_TEMP=tmp,
                       CMUX_DERIVED_DATA_SLOT=str(derived), GITHUB_OUTPUT=str(tmp_path / "out"),
                       GITHUB_STEP_SUMMARY=str(tmp_path / "summary"), XCB_LOG=str(log), FAKE_TREE=str(tree),
                       KIT_SIM_PART="mac", CMUX_IOS_SIM_LINUX="shadow", KIT_SIM_PREBUILT=prebuilt,
                       KIT_SIM_BOUND_S="1")  # the watchdog's sleep holds stdout open until it ends
            done = subprocess.run(["bash", str(SCRIPT)], cwd=ROOT / "cmux-next-ios/CmuxMobileKit", env=env,
                                  capture_output=True, text=True, timeout=60)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            return log.read_text(encoding="utf-8").split()

    # The second xcodebuild is the measured tests' own pass, on the products the first one built or reused.
    def test_pool_build_products_run_without_building(self):
        self.assertEqual(self.run_script("success", True), ["test-without-building", "test-without-building"])

    def test_no_products_build_and_test_as_before(self):
        measured_tree()
        cases = (("success", False), ("skipped", True), ("", True))
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(cases)) as pool:
            results = list(pool.map(lambda item: self.run_script(item[0], item[1]), cases))
        for res in results:
            self.assertEqual(res, ["test", "test-without-building"])


class WorkflowTest(unittest.TestCase):
    def test_each_simulator_step_reads_the_pool_build_outcome(self):
        by_id = steps()
        self.assertIn("build-for-testing", by_id["sim-pack"]["run"])
        for step_id in ("ios-sim", "ios-sim-fallback", "bench-ios"):
            self.assertEqual(by_id[step_id]["env"]["KIT_SIM_PREBUILT"], "${{ steps.sim-pack.outcome }}", step_id)
        self.assertIn('xcodebuild "$action"', by_id["bench-ios"]["run"])
        self.assertIn("test-without-building", by_id["bench-ios"]["run"])


if __name__ == "__main__":
    unittest.main()
