import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / ".github/scripts"))
import compiled_product as product


class WorkflowTest(unittest.TestCase):
    def test_export_is_opt_in_and_precedes_packaging(self):
        import yaml
        jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
        steps = jobs["build-nightly-app"]["steps"]
        index = next(i for i, step in enumerate(steps) if step.get("id") == "app-release-build")
        gate = jobs["build-nightly-app"]["env"]["STABLE_COMPILE"]
        self.assertIn("vars.CMUX_EXPORT_COMPILED_SHA == github.sha", gate)
        self.assertIn("outputs.build_sha == github.sha", gate)
        self.assertIn("inputs.build_only", gate)
        self.assertIn("workflow_dispatch", gate)
        self.assertIn("bash scripts/ci/nightly-steps/app-build-release.sh", steps[index]["run"])
        upload = steps[index + 1]
        self.assertEqual(upload["if"], "steps.app-release-build.outputs.compiled_product != ''")
        self.assertNotIn("overwrite", upload["with"])


class CompiledProductTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.app = self.root / "cmux.app"
        self.exe = self.app / "Contents/MacOS/cmux"
        self.configure()

    def populate_app(self):
        self.exe.parent.mkdir(parents=True)
        self.exe.write_bytes(b"executable")
        self.exe.chmod(0o755)
        self.exe.with_name("link").symlink_to("cmux")

    def configure(self):
        sha = "1" * 40
        ref = "refs/heads/nightly-next"
        env = patch.dict(os.environ, {
            "GITHUB_SHA": sha, "GITHUB_WORKFLOW_SHA": sha, "GITHUB_REF": ref,
            "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_REPOSITORY_ID": "123",
            "GITHUB_WORKFLOW_REF": f"manaflow-ai/cmux/.github/workflows/nightly.yml@{ref}",
            "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_RUN_ID": "54", "GITHUB_RUN_ATTEMPT": "2",
            "GITHUB_JOB": "build-nightly-app", "STABLE_COMPILE": "true", "BUILD_TRACK": "nightly-next",
            "CHANNEL_ICON_NAME": "NightlyIcon", "RUNNER_TEMP": str(self.root),
        })
        env.start()
        self.addCleanup(env.stop)
        self.slices = "arm64"
        def output(*args):
            if args[0] == "lipo":
                return self.slices
            return sha if args[-1] == "HEAD" else "test"
        commands = patch.object(product, "output", output)
        commands.start()
        self.addCleanup(commands.stop)
        overlay = patch.object(subprocess, "check_output", return_value=b"")
        self.overlay = overlay.start()
        self.addCleanup(overlay.stop)
        run = patch.object(subprocess, "run")
        self.run_command = run.start()
        self.addCleanup(run.stop)
        def build(args, **kwargs):
            if args[0] == "xcodebuild":
                self.populate_app()
        self.run_command.side_effect = build

    def test_archive_and_receipt(self):
        directory = product.record(self.app, "arm64")
        manifest = json.loads((directory / "manifest.json").read_text())
        self.assertEqual(manifest["architectures"], ["arm64"])
        self.assertEqual(manifest["producer"]["run_attempt"], "2")
        argv = manifest["compile"]["argv"]
        self.assertIn("ONLY_ACTIVE_ARCH=NO", argv)
        self.assertIn("CODE_SIGNING_ALLOWED=NO", argv)
        self.assertFalse(any("ICON" in arg or "SWIFT" in arg for arg in argv))
        self.assertNotIn("CHANNEL_ICON_NAME", self.run_command.call_args_list[2].kwargs["env"])
        archive = directory / "cmux.app.tar"
        self.assertEqual(manifest["archive"]["sha256"], hashlib.sha256(archive.read_bytes()).hexdigest())
        with tarfile.open(archive) as bundle:
            self.assertTrue(bundle.getmember("cmux.app/Contents/MacOS/link").issym())
            self.assertEqual(bundle.getmember("cmux.app/Contents/MacOS/cmux").mode & 0o777, 0o755)

    def test_unknown_overlay(self):
        self.overlay.return_value = b"changed"
        with patch.dict(os.environ, CI_INFRA_SHA="", CI_INFRA_RUN_REF=""):
            with self.assertRaisesRegex(ValueError, "overlay"):
                product.record(self.app, "arm64")

    def test_missing_slice(self):
        with self.assertRaisesRegex(ValueError, "slices"):
            product.record(self.app, "arm64 x86_64")

    def test_universal(self):
        self.slices = "x86_64 arm64"
        product.record(self.app, "arm64 x86_64")

    def test_signed_bundle(self):
        def sign(args, **kwargs):
            if args[0] == "xcodebuild":
                self.populate_app()
                (self.app / "Contents/_CodeSignature").mkdir()
        self.run_command.side_effect = sign
        with self.assertRaisesRegex(ValueError, "unsigned"):
            product.record(self.app, "arm64")

    def test_untrusted_or_modified_source(self):
        for key in ("GITHUB_SHA", "GITHUB_WORKFLOW_SHA", "GITHUB_REF", "GITHUB_REPOSITORY",
                    "GITHUB_WORKFLOW_REF", "GITHUB_EVENT_NAME"):
            with self.subTest(key=key), patch.dict(os.environ, {key: "other"}):
                with self.assertRaisesRegex(ValueError, "producer"):
                    product.record(self.app, "arm64")
        self.run_command.side_effect = subprocess.CalledProcessError(1, "git diff")
        with self.assertRaises(subprocess.CalledProcessError):
            product.record(self.app, "arm64")


if __name__ == "__main__":
    unittest.main()
