#!/usr/bin/env python3
"""Every test suite cmux-next-ios/FlowSuite/flows.json (and flows/<id>.json) names exists in the tree.

`cmux ios verify` and cmux/ios-fast run the suites flows.json picks for a diff. A suite the manifest names but the
tree no longer has makes cmux-next-ios-sim.sh exit 2 before it builds ("no UI test suite class ..."), so every PR
whose diff selects that flow gets a red proof it cannot fix. cmux#68290 deleted TerminalKeyRowOnDemandUITests and
ComposerControlsGalleryUITests and left both in flows.json; every iOS terminal PR's proof failed in 17 s until the
manifest dropped them. select_flows.check() already finds this, but its test (FlowSuite/test_select_flows.py) runs
in no CI job and reads the Cargo graph (minutes). This runs the same check without the Cargo read, in the always-on
`ci` guard group, so the PR that deletes a suite goes red instead of every PR after it.

Run: python3 -I tests/test_ios_flow_manifest_suites.py
"""
import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FLOWS = ROOT / "cmux-next-ios" / "FlowSuite"

spec = importlib.util.spec_from_file_location("select_flows", FLOWS / "select_flows.py")
select_flows = importlib.util.module_from_spec(spec)
spec.loader.exec_module(select_flows)


def manifest_without_cargo_read() -> dict:
    manifest = select_flows.load_manifest(FLOWS / "flows.json")
    manifest.get("compile", {}).pop("ffi_closure", None)
    return manifest


class FlowManifestSuitesExist(unittest.TestCase):
    def test_every_named_suite_and_path_exists(self):
        self.assertEqual(select_flows.check(manifest_without_cargo_read(), ROOT), [])

    def test_a_deleted_ui_suite_is_reported(self):
        manifest = manifest_without_cargo_read()
        manifest["flows"][0] = dict(manifest["flows"][0], ui=["NoSuchSuiteUITests"])
        problems = select_flows.check(manifest, ROOT)
        self.assertTrue(any("UI suite NoSuchSuiteUITests not found" in p for p in problems), problems)

    def test_a_deleted_kit_suite_is_reported(self):
        manifest = manifest_without_cargo_read()
        target = next(t.partition("/")[0] for f in manifest["flows"] for t in f.get("kit", []))
        manifest["flows"][0] = dict(manifest["flows"][0], kit=[f"{target}/NoSuchSuiteTests"])
        problems = select_flows.check(manifest, ROOT)
        self.assertTrue(any(f"kit suite {target}/NoSuchSuiteTests not found" in p for p in problems), problems)


if __name__ == "__main__":
    unittest.main()
