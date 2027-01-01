import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / ".github/scripts"))
import compiled_product as product
import compare_compiled_product as consumer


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


    def test_readback(self):
        (self.app.parent / "unrelated").write_text("outside")
        directory = product.record(self.app, "arm64")
        manifest = json.loads((directory / "manifest.json").read_text())
        package = self.root / "artifact.zip"

        def pack():
            with zipfile.ZipFile(package, "w") as z:
                z.write(directory / "cmux.app.tar", "cmux.app.tar")
                z.writestr("manifest.json", json.dumps(manifest))
            return "sha256:" + product.digest(package)

        producer = manifest["producer"].copy()
        digest = pack()

        def check():
            return consumer.compare(package, producer, digest, self.app, "arm64")

        self.assertEqual(check(), 5)
        with self.assertRaisesRegex(ValueError, "Actions digest"):
            consumer.compare(package, producer, "sha256:" + "0" * 64, self.app, "arm64")
        with self.assertRaisesRegex(ValueError, "inputs"):
            consumer.compare(package, producer, digest, self.app, "arm64 x86_64")
        for key in ("toolchain", "compile", "producer", "source_tree", "compile_sha256", "archive"):
            with self.subTest(key=key), patch.dict(manifest, {key: {}}):
                digest = pack()
                with self.assertRaises(ValueError):
                    check()

    def test_bundle_differences(self):
        self.populate_app()
        resource = self.exe.with_name("resource")
        resource.write_bytes(b"abc")
        archive = self.root / "app.tar"
        with tarfile.open(archive, "w") as bundle:
            bundle.add(self.app, arcname="cmux.app")
        key = product.digest(self.exe)

        def check():
            return consumer.compare_bundle(archive, self.app, key)

        self.assertEqual(check(), 6)
        self.exe.chmod(0o644)
        with self.assertRaisesRegex(ValueError, "mode"):
            check()
        self.exe.chmod(0o755)
        resource.write_bytes(b"abd")
        with self.assertRaisesRegex(ValueError, "bytes"):
            check()
        resource.unlink()
        with self.assertRaisesRegex(ValueError, "unexpected"):
            check()
        resource.write_bytes(b"abc")
        link = self.exe.with_name("link")
        link.unlink()
        # Path.readlink normalizes the trailing slash, even though cmux is a regular file.
        os.symlink("cmux/", link)
        with self.assertRaisesRegex(ValueError, "link"):
            check()
        link.unlink()
        link.symlink_to("resource")
        with self.assertRaisesRegex(ValueError, "link"):
            check()
        self.exe.write_bytes(b"executablX")
        with self.assertRaisesRegex(ValueError, "main executable"):
            check()

    def test_actions_attempt(self):
        sha = "1" * 40
        repo = dict(full_name=consumer.REPO, id=123)
        run = dict(repository=repo, head_repository=repo, id=54, run_attempt=2,
                   head_sha=sha, head_branch="rc/v2.0.1", path=consumer.WORKFLOW,
                   event="workflow_dispatch", conclusion="success")
        job = dict(id=66, run_id=54, run_attempt=2, head_sha=sha, name="build-nightly-app",
                   conclusion="success", steps=[dict(name="Retain unsigned compiled product for Stable",
                                                     conclusion="success")])
        artifact = dict(id=77, expired=False, name="cmux-compiled-v1-54-2", digest="sha256:" + "0" * 64,
                        workflow_run=dict(id=54, head_sha=sha, repository_id=123, head_repository_id=123))
        responses = {"runs/54/attempts/2": run, "jobs/66": job, "artifacts/77": artifact}
        with patch.object(consumer, "api", responses.__getitem__):
            def verify():
                return consumer.evidence(sha, 54, 2, 66, 77)
            self.assertEqual(verify()[0]["ref"], "refs/heads/rc/v2.0.1")
            for obj, change in ((job, dict(run_attempt=1)), (job, dict(steps=[])),
                                (run, dict(conclusion="failure")), (run, dict(head_branch="main")),
                                (run, dict(head_repository={"id": 99})), (artifact, dict(expired=True)),
                                (artifact, dict(name="cmux-compiled-v1-54-1"))):
                with self.subTest(change=change), patch.dict(obj, change), self.assertRaises(ValueError):
                    verify()


if __name__ == "__main__":
    unittest.main()
