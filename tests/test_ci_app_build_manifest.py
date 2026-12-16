#!/usr/bin/env python3
"""scripts/ci/app_build_manifest.py: manifest fields, write-once, and every error exits 0."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "scripts" / "ci" / "app_build_manifest.py"
DIGEST = "ab" * 32
# A fake store: a directory; the fake uploader writes the key only if absent, exit 3 if present.
FAKE = """import sys, os
src, key = sys.argv[1], sys.argv[2]
dest = os.path.join(os.environ["STORE"], key.replace("/", "__"))
if os.path.exists(dest): sys.exit(3)
open(dest, "wb").write(open(src, "rb").read())
"""


class ManifestTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.store = root / "store"
        self.store.mkdir()
        (root / "fake.py").write_text(FAKE)
        self.dmg = root / "cmux-arm64-7.dmg"
        self.dmg.write_bytes(b"dmg bytes")
        self.env = {**os.environ, "STORE": str(self.store), "APP_INPUT_DIGEST": DIGEST, "HEAD_SHA": "c" * 40,
                    "BUILD_SHA": "c" * 40, "DMG": str(self.dmg), "RUN_ID": "99",
                    "NIGHTLY_NEXT_R2_PREFIX": "nightly-next/",
                    "MANIFEST_UPLOADER": f"{sys.executable} {root / 'fake.py'}"}

    def run_script(self, **override):
        env = {**self.env, **override}
        return subprocess.run([sys.executable, str(SCRIPT)], env=env, capture_output=True, text=True, timeout=60)

    def stored(self):
        return self.store / f"nightly-next__builds__app__{DIGEST}__manifest.json"

    def one_job(self):
        self.dmg = self.dmg.with_name("cmux-nightly-next-macos-arm64-9901.dmg")
        self.dmg.write_bytes(b"published fixture")
        self.env.update(DMG=str(self.dmg), NOTARY_SUBMISSION_ID="", GITHUB_RUN_ID="99", GITHUB_RUN_ATTEMPT="1",
                        GITHUB_JOB="nightly-next-one", GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/nightly-next",
                        GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_SHA=self.env["BUILD_SHA"],
                        NIGHTLY_BUILD="9901", RUNNER_TEMP=self.tmp.name)
        return Path(self.tmp.name) / "accepted-dmg-9901"

    def test_one_job_reports_its_accepted_dmg_receipt(self):
        receipt = self.one_job()
        submission = "05b42118-ef2d-420f-a033-47839bb7d710"
        receipt.write_text(submission + "\n")
        self.assertEqual(self.run_script().returncode, 0)
        self.assertEqual(json.loads(self.stored().read_text())["notarization_submission_id"], submission)

    def test_receipt_is_optional_and_bound_to_one_fresh_push(self):
        receipt = self.one_job()
        receipt.write_text("05b42118-ef2d-420f-a033-47839bb7d710\n")
        for override in ({"GITHUB_RUN_ATTEMPT": "2"}, {"GITHUB_RUN_ID": "98"}, {"NIGHTLY_BUILD": "9801"},
                         {"GITHUB_JOB": "publish-nightly"}, {"GITHUB_SHA": "d" * 40},
                         {"GITHUB_EVENT_NAME": "workflow_dispatch"}, {"GITHUB_REF": "refs/heads/main"},
                         {"DMG": str(receipt.parent / "cmux-arm64-7.dmg")}, {"RUNNER_TEMP": ""}):
            with self.subTest(override=override):
                self.assertEqual(self.run_script(**override).returncode, 0)
                self.assertIsNone(json.loads(self.stored().read_text())["notarization_submission_id"])
                self.stored().unlink()
        receipt.write_text("invalid receipt")
        self.assertEqual(self.run_script().returncode, 0)
        self.assertIsNone(json.loads(self.stored().read_text())["notarization_submission_id"])
        self.stored().unlink()
        receipt.unlink()
        self.assertEqual(self.run_script().returncode, 0)
        self.assertIsNone(json.loads(self.stored().read_text())["notarization_submission_id"])

    def test_fields(self):
        result = self.run_script(NOTARY_SUBMISSION_ID="sub-1")
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(self.stored().read_text())
        import hashlib
        self.assertEqual(manifest["schema"], 1)
        self.assertEqual(manifest["app_input_digest"], DIGEST)
        self.assertEqual(manifest["commit"], "c" * 40)
        self.assertEqual(manifest["bundle_sha256"], hashlib.sha256(b"dmg bytes").hexdigest())
        self.assertEqual(manifest["notarization_submission_id"], "sub-1")
        self.assertEqual(manifest["run_id"], "99")
        self.assertRegex(manifest["built_at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")

    def test_write_once(self):
        self.run_script(RUN_ID="1")
        first = self.stored().read_text()
        result = self.run_script(RUN_ID="2")
        self.assertEqual(result.returncode, 0)
        self.assertIn("exists", result.stdout)
        self.assertEqual(self.stored().read_text(), first)

    def test_errors_exit_zero(self):
        for override in ({"MANIFEST_UPLOADER": f"{sys.executable} -c raise SystemExit(7)"},
                         {"MANIFEST_UPLOADER": "/nonexistent/uploader"},
                         {"DMG": "/nonexistent.dmg"}, {"APP_INPUT_DIGEST": "unknown"},
                         {"BUILD_SHA": "d" * 40}):
            result = self.run_script(**override)
            self.assertEqual(result.returncode, 0, (override, result.stderr))
            self.assertIn("skipped", result.stdout)
        self.assertFalse(self.stored().exists())


class WorkflowTest(unittest.TestCase):
    """Every job that publishes the nightly-next download writes the manifest right after it. 2026-11-28: only
    publish-nightly had the step, and NEXT publishes from nightly-next-one, so no manifest was ever stored."""

    def test_every_next_publish_writes_the_manifest(self):
        import yaml

        jobs = yaml.safe_load((HERE.parent / ".github" / "workflows" / "nightly.yml").read_text())["jobs"]
        publishers = []
        for name, job in jobs.items():
            steps = [step.get("name") for step in job.get("steps", [])]
            if "Publish the nightly-next download to R2" in steps:
                publishers.append(name)
                after = steps[steps.index("Publish the nightly-next download to R2") + 1]
                self.assertEqual(after, "Write the build manifest for this app-input digest", name)
        self.assertIn("nightly-next-one", publishers)


if __name__ == "__main__":
    unittest.main()
