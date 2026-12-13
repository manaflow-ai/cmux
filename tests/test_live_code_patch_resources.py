#!/usr/bin/env python3
"""Unit tests for scripts/live-code/patch-resources.py: instant resource hot-overlay & rollback."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/live-code/patch-resources.py"


class PatchResourcesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="patch-resources-test."))
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmp)]))
        self.app = self.tmp / "cmux DEV test.app"
        self.browser_res = self.app / "Contents/Resources/CmuxNext_CmuxNextBrowser.bundle/Contents/Resources"
        self.apps_res = self.app / "Contents/Resources/CmuxNext_CmuxNextApps.bundle/Contents/Resources"
        self.browser_res.mkdir(parents=True)
        (self.apps_res / "AppPlatform/first-party/cloud/catalog").mkdir(parents=True)
        (self.browser_res / "BrowserDesignModeRuntime.js").write_text("console.log('old');\n")
        (self.apps_res / "AppPlatform/first-party/cloud/catalog/cloud-catalog.json").write_text('{"v":1}\n')
        self.tree = self.tmp / "tree"
        self.src_js = self.tree / "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/Resources/BrowserDesignModeRuntime.js"
        self.src_json = self.tree / "Packages/macOS/CmuxNext/Sources/CmuxNextApps/Resources/AppPlatform/first-party/cloud/catalog/cloud-catalog.json"
        self.src_new = self.tree / "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/Resources/ExtraHelper.js"
        self.src_js.parent.mkdir(parents=True)
        self.src_json.parent.mkdir(parents=True)
        self.src_js.write_text("console.log('new-magic');\n")
        self.src_json.write_text('{"v":2}\n')
        self.src_new.write_text("export const x = 42;\n")
        self.state = self.tmp / "state"

    def run_cli(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True)

    def test_apply_and_rollback_existing_and_new_resources(self):
        rel_js = "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/Resources/BrowserDesignModeRuntime.js"
        rel_json = "Packages/macOS/CmuxNext/Sources/CmuxNextApps/Resources/AppPlatform/first-party/cloud/catalog/cloud-catalog.json"
        rel_new = "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/Resources/ExtraHelper.js"

        plan = self.run_cli("plan", "--app", str(self.app), "--tree", str(self.tree), "--json", rel_js, rel_json, rel_new)
        self.assertEqual(plan.returncode, 0, plan.stderr)
        pdata = json.loads(plan.stdout)
        self.assertTrue(pdata["ok"])
        self.assertEqual(len(pdata["patchable"]), 3)

        applied = self.run_cli("apply", "--app", str(self.app), "--tree", str(self.tree),
                               "--state", str(self.state), "--json", rel_js, rel_json, rel_new)
        self.assertEqual(applied.returncode, 0, applied.stderr)
        adata = json.loads(applied.stdout)
        self.assertTrue(adata["ok"])
        self.assertEqual((self.browser_res / "BrowserDesignModeRuntime.js").read_text(), "console.log('new-magic');\n")
        self.assertEqual((self.apps_res / "AppPlatform/first-party/cloud/catalog/cloud-catalog.json").read_text(), '{"v":2}\n')
        self.assertEqual((self.browser_res / "ExtraHelper.js").read_text(), "export const x = 42;\n")

        rb = self.run_cli("rollback", "--app", str(self.app), "--state", str(self.state), "--json")
        self.assertEqual(rb.returncode, 0, rb.stderr)
        self.assertEqual((self.browser_res / "BrowserDesignModeRuntime.js").read_text(), "console.log('old');\n")
        self.assertEqual((self.apps_res / "AppPlatform/first-party/cloud/catalog/cloud-catalog.json").read_text(), '{"v":1}\n')
        self.assertFalse((self.browser_res / "ExtraHelper.js").exists())

    def test_refuses_compiled_resources_and_protected_nightly(self):
        xc = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/Resources/Localizable.xcstrings"
        plan = self.run_cli("plan", "--app", str(self.app), "--tree", str(self.tree), "--json", xc)
        self.assertEqual(plan.returncode, 3)
        self.assertIn("compiled resource", json.loads(plan.stdout)["refused"][0]["reason"])

        # Protected NIGHTLY path is refused even without --allow-sealed
        res = self.run_cli("apply", "--app", "/Applications/cmux NIGHTLY.app", str(self.src_js))
        self.assertEqual(res.returncode, 1)
        if Path("/Applications/cmux NIGHTLY.app").is_dir():
            self.assertIn("refusing to modify protected app", res.stderr)


if __name__ == "__main__":
    unittest.main()
