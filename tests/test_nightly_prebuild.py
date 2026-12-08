"""nightly_prebuild.py: the gate, the bounded take wait and its fallbacks (no network, no real clock)."""

import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
import nightly_prebuild as pb  # noqa: E402

REPO, RUN = "o/r", "7"


def fetcher(jobs=(), artifact=False, fail=False):
    def fetch(path):
        if fail:
            raise OSError("down")
        if "/artifacts" in path:
            return {"artifacts": [{"name": pb.artifact_name(RUN), "expired": False}] if artifact else []}
        return {"jobs": list(jobs)}
    return fetch


def job(name, status, conclusion=None, steps=()):
    return {"name": name, "status": status, "conclusion": conclusion, "steps": list(steps)}


class Gate(unittest.TestCase):
    def test_go_while_consumer_has_not_taken(self):
        running = job(pb.CONSUMER_JOB, "in_progress", steps=[{"name": pb.TAKE_STEP, "status": "in_progress"}])
        self.assertEqual(pb.gate(fetcher([running]), REPO, RUN), "go")

    def test_skip_after_take_step(self):
        done = job(pb.CONSUMER_JOB, "in_progress", steps=[{"name": pb.TAKE_STEP, "status": "completed"}])
        self.assertEqual(pb.gate(fetcher([done]), REPO, RUN), "skip")

    def test_skip_when_consumer_finished(self):
        self.assertEqual(pb.gate(fetcher([job(pb.CONSUMER_JOB, "completed", "success")]), REPO, RUN), "skip")

    def test_go_when_api_down(self):
        self.assertEqual(pb.gate(fetcher(fail=True), REPO, RUN), "go")


class Take(unittest.TestCase):
    def run_take(self, fetch):
        now = [0.0]

        def sleep(seconds):
            now[0] += seconds
        return pb.take_wait(fetch, REPO, RUN, sleep=sleep, clock=lambda: now[0])

    def test_ready_when_archive_exists(self):
        self.assertEqual(self.run_take(fetcher(artifact=True))[0], "ready")

    def test_compile_without_prebuild_job(self):
        self.assertEqual(self.run_take(fetcher())[0], "compile")

    def test_compile_when_guest_never_starts(self):
        verdict, why = self.run_take(fetcher([job(pb.PREBUILD_JOB, "queued")]))
        self.assertEqual(verdict, "compile")
        self.assertIn("had not started", why)

    def test_compile_when_prebuild_hangs(self):
        verdict, why = self.run_take(fetcher([job(pb.PREBUILD_JOB, "in_progress")]))
        self.assertEqual(verdict, "compile")
        self.assertIn("did not finish", why)

    def test_compile_when_prebuild_failed(self):
        verdict, why = self.run_take(fetcher([job(pb.PREBUILD_JOB, "completed", "failure")]))
        self.assertEqual(verdict, "compile")
        self.assertIn("failure", why)

    def test_compile_when_api_down(self):
        self.assertEqual(self.run_take(fetcher(fail=True))[0], "compile")

    def test_off_signer_build_failure_compiles_at_once(self):
        verdict, why = self.run_take(fetcher([job(pb.BUILD_JOB, "completed", "failure"), job(pb.PREBUILD_JOB, "completed", "skipped")]))
        self.assertEqual(verdict, "compile")
        self.assertIn("failure", why)

    def test_skipped_off_signer_build_falls_back_to_the_guest(self):
        verdict, _ = self.run_take(fetcher([job(pb.BUILD_JOB, "completed", "skipped"), job(pb.PREBUILD_JOB, "queued")]))
        self.assertEqual(verdict, "compile")


class OffSignerBuild(unittest.TestCase):
    def test_signer_needs_the_off_signer_build_and_reuses_the_prebuild_steps(self):
        import yaml
        root = Path(__file__).resolve().parents[1]
        jobs = yaml.safe_load((root / ".github/workflows/nightly.yml").read_text())["jobs"]
        build, one, guest = jobs[pb.BUILD_JOB], jobs[pb.CONSUMER_JOB], jobs[pb.PREBUILD_JOB]
        self.assertIn(pb.BUILD_JOB, one["needs"])
        self.assertNotIn(pb.BUILD_JOB, one["if"])  # a failed or skipped build never skips the signer
        self.assertEqual(build["steps"], guest["steps"])
        self.assertNotIn("trusted-next-signing", build["runs-on"])
        self.assertNotIn("secrets.APPLE", yaml.safe_dump(build))
        self.assertIn("vars.NIGHTLY_NEXT_PREBUILD != 'on'", build["if"])  # never both upload the same artifact

    def test_wait_is_bounded(self):
        self.assertLessEqual(pb.RUN_WAIT_SECONDS, 30 * 60)

    def test_download_timeout_compiles_and_discards_partial_archive(self):
        for waited, expected_timeout in [(0, pb.DOWNLOAD_WAIT_SECONDS), (pb.RUN_WAIT_SECONDS - 10, 10)]:
            with self.subTest(waited=waited), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                output, github_env = root / "output", root / "env"
                workdir = root / "downloads"
                stage = root / "staging"
                log = io.StringIO()

                def stall(command, *, check, timeout, env):
                    self.assertEqual(timeout, expected_timeout)
                    self.assertTrue(check)
                    (Path(env["TMPDIR"]) / "partial.zip").write_bytes(b"incomplete")
                    raise subprocess.TimeoutExpired(command, timeout)

                with (
                    patch.dict(os.environ, GITHUB_OUTPUT=str(output), GITHUB_ENV=str(github_env)),
                    patch.object(pb, "STAGING", stage),
                    patch.object(pb, "take_wait", return_value=("ready", "")),
                    patch.object(pb.time, "monotonic", side_effect=[0, waited]),
                    patch.object(pb.subprocess, "run", side_effect=stall) as run,
                    contextlib.redirect_stdout(log),
                ):
                    self.assertEqual(pb.main(["take", "--workdir", str(workdir)]), 0)

                run.assert_called_once()
                self.assertIn(f"compiling here: downloading the archive timed out after {expected_timeout}s", log.getvalue())
                self.assertEqual(output.read_text(), "hit=false\n")
                self.assertFalse(github_env.exists())
                self.assertFalse(stage.exists())
                self.assertEqual(list(workdir.iterdir()), [])


class Install(unittest.TestCase):
    def test_install_replaces_a_kept_build_tree_that_is_not_empty(self):
        """A kept DerivedData leaves dSYMs and package products in Release; install must not fail on them."""
        cwd = os.getcwd()
        with tempfile.TemporaryDirectory() as tmp:
            os.chdir(tmp)
            try:
                (Path(tmp) / pb.PRODUCTS).mkdir(parents=True)
                (Path(tmp) / pb.PRODUCTS / "old.dSYM").write_text("stale")
                (Path(tmp) / pb.STAGING).mkdir()
                (Path(tmp) / pb.STAGING / "cmux.app").write_text("new")
                self.assertEqual(pb.main(["install"]), 0)
                self.assertEqual([p.name for p in (Path(tmp) / pb.PRODUCTS).iterdir()], ["cmux.app"])
                self.assertFalse((Path(tmp) / pb.STAGING).exists())
            finally:
                os.chdir(cwd)


class StoreSigning(unittest.TestCase):
    def test_the_signer_signs_the_guests_store_packages(self):
        root = Path(__file__).resolve().parents[1]
        text = (root / ".github/workflows/nightly.yml").read_text()
        self.assertIn("run: bash scripts/ci/nightly-steps/prebuild-sign-store.sh", text)
        script = (root / "scripts/ci/nightly-steps/prebuild-sign-store.sh").read_text()
        self.assertIn("store-package-sign.py", script)
        self.assertIn("AppPlatform/store", script)

    def test_malformed_store_key_falls_back_to_keyless_publish(self):
        root = Path(__file__).resolve().parents[1]
        script = (root / "scripts/ci/store-signing-key.sh").read_text()
        self.assertIn("not an approved Ed25519 private key", script)
        self.assertIn("ship unsigned (Unverified)", script)
        self.assertIn("store-keys.json", script)
        self.assertIn("hashlib.sha256(raw).hexdigest()[:16]", script)
        self.assertIn("base64.b64decode", script)
        self.assertIn("rm -rf \"$dir\"", script)


if __name__ == "__main__":
    unittest.main()
