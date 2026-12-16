"""The L5 receipt describes the installed bundle, including abbreviated or missing source stamps."""
from __future__ import annotations

import contextlib
import io
import json
import plistlib
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import relaunch_restore_check as l5  # noqa: E402
from relaunch_restore_check import bundle_identity  # noqa: E402


class RelaunchArtifactIdentityTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.app = Path(tmp.name) / "installed.app"
        self.plist = self.app / "Contents" / "Info.plist"
        self.plist.parent.mkdir(parents=True)

    def identity(self, info, fmt=plistlib.FMT_XML):
        self.plist.write_bytes(plistlib.dumps(info, fmt=fmt))
        return bundle_identity(self.app)

    def test_short_commit_is_a_prefix_even_with_exact_build(self):
        self.assertEqual(self.identity({"CFBundleVersion": "1234567801", "CFBundleIdentifier": "com.cmuxterm.app.nightly",
                                        "CMUXCommit": "0123456"}),
                         {"build": "1234567801", "bundle_id": "com.cmuxterm.app.nightly",
                          "bundle_commit": "0123456", "source_precision": "prefix"})

    def test_full_commit_in_binary_plist(self):
        sha = "a" * 40
        r = self.identity({"CFBundleVersion": "1.2.3", "CMUXCommit": sha}, plistlib.FMT_BINARY)
        self.assertEqual((r["build"], r["bundle_commit"], r["source_precision"]), ("1.2.3", sha, "full"))

    def test_missing_file_and_invalid_plist_are_unavailable(self):
        expected = {"build": None, "bundle_id": None, "bundle_commit": None, "source_precision": "unavailable"}
        self.assertEqual(bundle_identity(self.app), expected)
        self.plist.write_bytes(b"<plist><dict>")
        self.assertEqual(bundle_identity(self.app), expected)
        self.assertEqual(self.identity(["not a dict"]), expected)

    def test_bad_stamps_are_never_substituted_or_echoed(self):
        for bad in ("abc", "g" * 40, "a" * 41, 123, "a" * 40 + "\n"):
            with self.subTest(bad=bad):
                r = self.identity({"CFBundleVersion": "1234", "CMUXCommit": bad, "OtherCommit": "b" * 40,
                                   "CFBundleIdentifier": "private value\n"})
                self.assertEqual((r["build"], r["bundle_id"], r["bundle_commit"], r["source_precision"]),
                                 ("1234", None, None, "unavailable"))

    def test_separate_bundles_never_share_identity(self):
        self.identity({"CFBundleVersion": "1001", "CMUXCommit": "aaaaaaa"})
        other = self.app.parent / "other.app"
        (other / "Contents").mkdir(parents=True)
        (other / "Contents" / "Info.plist").write_bytes(plistlib.dumps({"CFBundleVersion": "2001", "CMUXCommit": "bbbbbbb"}))
        self.assertEqual(bundle_identity(other)["bundle_commit"], "bbbbbbb")
        self.assertEqual(bundle_identity(self.app)["bundle_commit"], "aaaaaaa")

    def run_check(self, launch_reaches_journey):
        smoke = types.ModuleType("fresh_home_launch_smoke")
        args = types.SimpleNamespace(dmg=None, app=str(self.app), out=str(self.app.parent),
                                     fake_agent="fixture", budget_ms=3000, rounds=1)

        def main(_argv):
            if launch_reaches_journey:
                failures = smoke.AFTER_RENDER(None, "fixture.sock", {"HOME": args.out}, self.app, args.out, {})
                self.assertEqual(failures, ["seed: fixture failure"])
            return 1

        smoke.main = main
        captured = io.StringIO()
        with mock.patch.dict(sys.modules, {"fresh_home_launch_smoke": smoke,
                                          "stable_next_ui_journey": types.ModuleType("stable_next_ui_journey")}), \
                mock.patch.object(l5, "Instance"), mock.patch.object(l5, "seed", side_effect=RuntimeError("fixture failure")), \
                contextlib.redirect_stdout(captured):
            self.assertEqual(l5.check(args), 1)
        lines = captured.getvalue().splitlines()
        summary = json.loads(next(line[3:] for line in lines if line.startswith("L5 ")))
        early = [json.loads(line[len("L5-ARTIFACT "):]) for line in lines if line.startswith("L5-ARTIFACT ")]
        saved = json.loads((Path(args.out) / "l5.json").read_text())
        self.assertEqual(summary["verdict"], "fail")
        self.assertEqual(saved["rounds"], [])
        return early, summary, saved

    def test_seed_failure_retains_same_observed_identity(self):
        expected = self.identity({"CFBundleVersion": "12301", "CMUXCommit": "0123456"})
        early, summary, saved = self.run_check(True)
        self.assertEqual(early, [expected])
        self.assertEqual(summary["artifact"], expected)
        self.assertEqual(saved["artifact"], expected)
        self.assertEqual(summary["seed_error"], "fixture failure")

    def test_prejourney_failure_has_no_observed_artifact(self):
        self.identity({"CFBundleVersion": "12302", "CMUXCommit": "abcdef0"})
        early, summary, saved = self.run_check(False)
        self.assertEqual(early, [])
        self.assertIsNone(summary["artifact"])
        self.assertIsNone(saved["artifact"])


if __name__ == "__main__":
    unittest.main()
