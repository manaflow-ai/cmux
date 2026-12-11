#!/usr/bin/env python3
"""scripts/lib/plist-edit.py: the batched Info.plist edits reload.sh applies to a tagged DEV app in one process
(it ran about 50 PlistBuddy processes per tagged build). Each op must do what the PlistBuddy command it replaced did."""
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EDIT = ROOT / "scripts" / "lib" / "plist-edit.py"
RELOAD = ROOT / "scripts" / "reload.sh"


def run(plist, *ops):
    return subprocess.run([sys.executable, "-I", str(EDIT), str(plist), *ops], capture_output=True, text=True)


class PlistEdit(unittest.TestCase):
    def plist(self, data, fmt=plistlib.FMT_XML):
        path = Path(tempfile.mkdtemp()) / "Info.plist"
        path.write_bytes(plistlib.dumps(data, fmt=fmt))
        return path

    def test_the_tagged_app_edits_land_in_order_and_keep_the_format(self):
        for fmt in (plistlib.FMT_XML, plistlib.FMT_BINARY):
            path = self.plist({"CFBundleName": "cmux DEV", "CMUXCommit": "old",
                               "CFBundleURLTypes": [{"CFBundleURLSchemes": ["cmux"]}, {"CFBundleURLSchemes": ["cmux-dev"]}]}, fmt)
            done = run(path, "set-string", "CFBundleName", "cmux DEV my tag", "set-string", "CFBundleIdentifier", "com.x.tag",
                       "delete", "CMUXCommit", "delete", "CMUXCommitDirty", "set-string", "CMUXCommit", "abc",
                       "set-bool", "CMUXCommitDirty", "false", "ensure-dict", "LSEnvironment",
                       "set-if-present", "CFBundleURLTypes:1:CFBundleURLSchemes:0", "cmux-dev-tag",
                       "set-string", "LSEnvironment:CMUX_TAG", "my tag", "set-string", "LSEnvironment:CMUX_TAG", "tag",
                       "set-bool", "CMUXCloudDogfoodEnabled", "1")
            self.assertEqual(done.returncode, 0, done.stderr)
            raw = path.read_bytes()
            self.assertEqual(raw.startswith(b"bplist"), fmt == plistlib.FMT_BINARY)
            got = plistlib.loads(raw)
            self.assertEqual(got["CFBundleName"], "cmux DEV my tag")
            self.assertEqual(got["CFBundleIdentifier"], "com.x.tag")
            self.assertEqual(got["CMUXCommit"], "abc")
            self.assertIs(got["CMUXCommitDirty"], False)
            self.assertIs(got["CMUXCloudDogfoodEnabled"], True)
            self.assertEqual(got["LSEnvironment"], {"CMUX_TAG": "tag"})
            self.assertEqual(got["CFBundleURLTypes"][1]["CFBundleURLSchemes"], ["cmux-dev-tag"])
            self.assertEqual(got["CFBundleURLTypes"][0]["CFBundleURLSchemes"], ["cmux"])

    def test_a_missing_entry_is_skipped_where_reload_ignored_plistbuddy_failing(self):
        path = self.plist({"LSEnvironment": {"A": "1"}})
        done = run(path, "set-if-present", "CFBundleURLTypes:1:CFBundleURLSchemes:0", "x", "delete", "Nope",
                   "ensure-dict", "LSEnvironment")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(plistlib.loads(path.read_bytes()), {"LSEnvironment": {"A": "1"}})

    def test_a_bad_op_fails_the_reload_and_writes_nothing(self):
        path = self.plist({"A": "1"})
        before = path.read_bytes()
        for ops in (("set-bool", "B", "maybe"), ("set-string", "B"), ("frobnicate", "B"),
                    ("set-string", "B", "1", "set-string", "Missing:C", "2")):
            done = run(path, *ops)
            self.assertNotEqual(done.returncode, 0, ops)
            self.assertEqual(path.read_bytes(), before, ops)

    def test_reload_runs_no_plistbuddy_write_per_key(self):
        text = RELOAD.read_text()
        self.assertNotIn('/usr/libexec/PlistBuddy -c "Set', text)
        self.assertNotIn('/usr/libexec/PlistBuddy -c "Add', text)
        self.assertNotIn("/usr/libexec/PlistBuddy -c 'Delete", text)
        self.assertIn('plist_edits_apply "$INFO_PLIST"', text)


if __name__ == "__main__":
    unittest.main()
