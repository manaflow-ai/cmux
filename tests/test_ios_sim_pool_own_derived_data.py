#!/usr/bin/env python3
"""The fleet pool's simulator build never shares a DerivedData folder with the Mac's own simulator test build.

The pool build (scripts/ci/ios-sim-pool.sh pack, pr-pipeline.yml's "Fleet pool, build the kit's simulator tests";
cmux-next-ios-kit.yml's sim-pack) runs under a step timeout with continue-on-error. When it timed out mid-build its
xcodebuild still held build.db, and the Mac fallback's `xcodebuild test` (ci/steps.toml ios-kit) into the same folder
failed 30 s later with "unable to attach DB ... dd-ios-sim/.../build.db: database is locked", so the kit's simulator
tests never ran (pr-pipeline ios job 152636401901, 2026-12-15). The shared folder came in with #56945.
The pool build now writes `<the Mac's DerivedData>/pool-build`; a Mac step reads it only after the pool build
succeeded, and only with `test-without-building`, which builds nothing.

  python3 tests/test_ios_sim_pool_own_derived_data.py
"""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
POOL = ROOT / "scripts/ci/ios-sim-pool.sh"
KIT_WORKFLOW = ROOT / ".github/workflows/cmux-next-ios-kit.yml"
STEPS = ROOT / "ci/steps.toml"
MAC_TEST = ROOT / "scripts/ci/ios-kit-sim-mac-test.sh"

# Every DerivedData expression a build in these files uses: `derived="..."` assignments and inline -derivedDataPath.
ASSIGN = re.compile(r'^\s*derived="([^"]+)"', re.M)
INLINE = re.compile(r'-derivedDataPath "(\$\{[^"]+\})"')


def expand(expr: str, slot: str | None) -> str:
    env = {"PATH": os.environ["PATH"], "RUNNER_TEMP": "/rt", "CI_TOOLS": "/ci"}
    if slot:
        env["CMUX_DERIVED_DATA_SLOT"] = slot
    return subprocess.run(["bash", "-c", f'printf %s "{expr}"'], env=env, capture_output=True, text=True,
                          check=True).stdout


def pool_exprs() -> list[str]:
    pack = POOL.read_text(encoding="utf-8").split("\npack)", 1)[1].split("\n  ;;", 1)[0]
    kit = KIT_WORKFLOW.read_text(encoding="utf-8")
    sim_pack = kit.split("id: sim-pack", 1)[1].split("- name:", 1)[0]
    found = ASSIGN.findall(pack) + ASSIGN.findall(sim_pack)
    if len(found) != 2:
        raise AssertionError(f"expected one pool build DerivedData in each of pack and sim-pack, found {found}")
    return found


def mac_exprs() -> list[str]:
    """The Mac's own simulator builds: the ios-kit fallback and the phone cells (steps.toml), the kit job's Mac
    simulator script, and the kit job's bench (its default DerivedData, before any pool-build switch)."""
    found = INLINE.findall(STEPS.read_text(encoding="utf-8"))
    found += ASSIGN.findall(MAC_TEST.read_text(encoding="utf-8"))[:1]
    bench = KIT_WORKFLOW.read_text(encoding="utf-8").split("id: bench-ios", 1)[1]
    found += ASSIGN.findall(bench)[:1]
    if len(found) < 4:
        raise AssertionError(f"expected the Mac's simulator DerivedData in 4 places, found {found}")
    return found


class OwnFolderTest(unittest.TestCase):
    def test_pool_build_never_writes_a_mac_build_folder(self):
        for slot in (None, "/slots/s1"):
            macs = {expand(e, slot) for e in mac_exprs()}
            for expr in pool_exprs():
                pool = expand(expr, slot)
                self.assertNotIn(pool, macs, f"pool build {expr!r} shares {pool} with a Mac build (slot={slot})")
                for mac in macs:
                    self.assertFalse(mac.startswith(pool + "/"), f"a Mac build {mac} lives inside the pool's {pool}")


FAKE_XCRUN = """#!/bin/bash
if [[ "$1 $2" == "simctl list" ]]; then
  echo '{"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-26-0": [{"name": "iPhone 17", "udid": "U-1"}]}}'
fi
exit 0
"""
# Logs the action and its -derivedDataPath.
FAKE_XCODEBUILD = """#!/bin/bash
action="$1"; dd=""
while [[ $# -gt 0 ]]; do [[ "$1" == -derivedDataPath ]] && dd="$2"; shift; done
echo "$action $dd" >> "$XCB_LOG"
exit 0
"""


class MacScriptTest(unittest.TestCase):
    def run_script(self, prebuilt: str) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()
            for name, body in (("xcrun", FAKE_XCRUN), ("xcodebuild", FAKE_XCODEBUILD)):
                (bin_dir / name).write_text(body, encoding="utf-8")
                (bin_dir / name).chmod(0o755)
            # A pool build's products are there either way: a pool build that timed out can leave a partial one.
            products = tmp_path / "dd/pool-build/Build/Products"
            products.mkdir(parents=True)
            (products / "CmuxMobileKit-Package_iphonesimulator26.0-arm64.xctestrun").write_text("", encoding="utf-8")
            log = tmp_path / "xcb.log"
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", RUNNER_TEMP=tmp,
                       CMUX_DERIVED_DATA_SLOT=str(tmp_path / "dd"), GITHUB_OUTPUT=str(tmp_path / "out"),
                       GITHUB_STEP_SUMMARY=str(tmp_path / "summary"), XCB_LOG=str(log), KIT_SIM_PART="mac",
                       CMUX_IOS_SIM_LINUX="shadow", KIT_SIM_PREBUILT=prebuilt, KIT_SIM_BOUND_S="1")
            # Only the first xcodebuild matters here; the measured pass after it may end either way.
            subprocess.run(["bash", str(MAC_TEST)], cwd=ROOT / "cmux-next-ios/CmuxMobileKit", env=env, capture_output=True, text=True, timeout=60)
            first = log.read_text(encoding="utf-8").splitlines()[0].split()
            return [first[0], os.path.relpath(first[1], tmp)]

    def test_a_failed_pool_build_is_never_built_into(self):
        for outcome in ("failure", "cancelled", "skipped", ""):
            self.assertEqual(self.run_script(outcome), ["test", "dd"], outcome)

    def test_a_finished_pool_build_runs_without_building(self):
        self.assertEqual(self.run_script("success"), ["test-without-building", "dd/pool-build"])


if __name__ == "__main__":
    unittest.main()
