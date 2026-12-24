#!/usr/bin/env python3
"""scripts/ci/verify-release-auth-origins.py refuses an app that names a staging or local sign-in."""

import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/verify-release-auth-origins.py"
STAGING = "https://cmux-staging.vercel.app"


class VerifyReleaseAuthOriginsTests(unittest.TestCase):
    def verify(self, values):
        """Runs the gate as the workflows do, on an app whose Info.plist holds `values`."""
        with tempfile.TemporaryDirectory() as root:
            app = Path(root) / "cmux.app"
            if values is not None:
                (app / "Contents").mkdir(parents=True)
                (app / "Contents/Info.plist").write_bytes(plistlib.dumps(values))
            return subprocess.run(
                [sys.executable, "-I", str(SCRIPT), str(app)], capture_output=True, text=True
            )

    def test_production_apps_pass(self):
        for values in (
            {"CFBundleIdentifier": "com.cmuxterm.app"},
            {"LSEnvironment": {"CMUX_API_BASE_URL": "https://cmux.com"}},
            {"LSEnvironment": {"CMUX_AUTH_WWW_ORIGIN": "https://cmux.com/"}},
        ):
            with self.subTest(values=values):
                result = self.verify(values)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_staging_and_local_origins_are_refused(self):
        for values in (
            {"LSEnvironment": {"CMUX_AUTH_WWW_ORIGIN": STAGING}},
            {"LSEnvironment": {"CMUX_API_BASE_URL": "http://localhost:3777"}},
            {"LSEnvironment": {"CMUX_WWW_ORIGIN": "https://preview.example"}},
            {"CMUXNotes": STAGING},
        ):
            with self.subTest(values=values):
                self.assertEqual(self.verify(values).returncode, 1)

    def test_an_app_without_metadata_is_refused(self):
        self.assertEqual(self.verify(None).returncode, 1)

    def test_the_signed_app_checks_refuse_a_staging_app(self):
        """signed-app-checks.sh, which every NIGHTLY and RC build passes before it is published."""
        for origin, code in (("https://cmux.com", 0), (STAGING, 1)):
            with self.subTest(origin=origin), tempfile.TemporaryDirectory() as root:
                tree = Path(root)
                # The other checks read real binaries: stand-ins that pass.
                (tree / "scripts").mkdir()
                for name in ("verify-bundle-load-commands.sh", "verify-app-bundle-licenses.sh"):
                    (tree / "scripts" / name).write_text("#!/bin/sh\nexit 0\n")
                    (tree / "scripts" / name).chmod(0o755)
                contents = tree / "cmux.app/Contents"
                contents.mkdir(parents=True)
                (contents / "Info.plist").write_bytes(
                    plistlib.dumps({"LSEnvironment": {"CMUX_AUTH_WWW_ORIGIN": origin}})
                )
                result = subprocess.run(
                    ["bash", str(SCRIPT.with_name("signed-app-checks.sh")), "run", "cmux.app"],
                    cwd=tree, env={**os.environ, "RUNNER_TEMP": root},
                    capture_output=True, text=True,
                )
                self.assertEqual(result.returncode, code, result.stdout + result.stderr)
                self.assertEqual("failed: Verify release auth origins" in result.stdout, code == 1)


if __name__ == "__main__":
    unittest.main()
