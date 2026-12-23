"""nightly_prebuild.py: the gate, the bounded take wait and its fallbacks (no network, no real clock)."""

import contextlib
import base64
import io
import json
import os
import subprocess
import sys
import tempfile
import types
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

    def test_wait_is_bounded(self):
        self.assertLessEqual(pb.RUN_WAIT_SECONDS, 30 * 60)

    def test_download_timeout_compiles_and_discards_partial_archive(self):
        for waited, expected_timeout in [(0, pb.DOWNLOAD_WAIT_SECONDS),
                                         (pb.RUN_WAIT_SECONDS - 10, pb.DOWNLOAD_WAIT_SECONDS)]:
            with self.subTest(waited=waited), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                output, github_env = root / "output", root / "env"
                workdir = root / "downloads"
                stage = root / "staging"
                log = io.StringIO()

                def stall(command, *, check, timeout, env):
                    self.assertEqual(timeout, expected_timeout)
                    self.assertTrue(check)
                    self.assertEqual(Path(command[1]).name, "download-run-artifact.py")
                    (Path(env["TMPDIR"]) / "partial.zip").write_bytes(b"incomplete")
                    raise subprocess.TimeoutExpired(command, timeout)

                monotonic_values = [0, waited]

                def monotonic():
                    return monotonic_values.pop(0) if monotonic_values else waited

                with (
                    patch.dict(os.environ, GITHUB_OUTPUT=str(output), GITHUB_ENV=str(github_env)),
                    patch.object(pb, "STAGING", stage),
                    patch.object(pb, "take_wait", return_value=("ready", "")),
                    patch.object(pb, "sign_only", return_value=False),
                    patch.object(pb.time, "monotonic", side_effect=monotonic),
                    patch.object(pb.OwnRun, "from_env", return_value=None),
                    patch.object(pb.R2Handoff, "from_env", return_value=None),
                    patch.object(pb, "archive_size", return_value=None),
                    patch.object(pb, "stage_direct_archive", return_value=None),
                    patch.object(pb, "service_download", return_value=False),
                    patch.object(pb, "run_bounded", side_effect=stall) as run,
                    contextlib.redirect_stdout(log),
                ):
                    self.assertEqual(pb.main(["take", "--workdir", str(workdir)]), 0)

                run.assert_called_once()
                self.assertIn(f"compiling here: downloading the archive timed out after {expected_timeout}s", log.getvalue())
                self.assertEqual(output.read_text(), "hit=false\n")
                self.assertFalse(github_env.exists())
                self.assertFalse(stage.exists())
                self.assertEqual(list(workdir.iterdir()), [])


class SignerOnly(unittest.TestCase):
    """Leo, 2026-12-08: signer Macs do nothing but sign; builds and compiles go elsewhere."""

    def test_the_sign_app_job_is_a_consumer(self):
        done = job("nightly-next-sign-app", "in_progress", steps=[{"name": pb.TAKE_STEP, "status": "completed"}])
        skipped = job(pb.CONSUMER_JOB, "completed", "skipped")
        self.assertEqual(pb.gate(fetcher([skipped, done]), REPO, RUN), "skip")

    def test_waits_on_the_off_signer_build(self):
        build = job(pb.BUILD_JOB, "in_progress")
        guest = job(pb.PREBUILD_JOB, "completed", "skipped")
        self.assertEqual(pb.decide(fetcher([guest, build]), REPO, RUN, 0, False), ("wait", True))

    def test_sign_only_while_the_build_job_runs(self):
        with patch.dict(os.environ, {"NIGHTLY_NEXT_BUILD_OFF_SIGNER": "off"}):
            self.assertTrue(pb.sign_only(fetcher([job(pb.BUILD_JOB, "completed", "failure")]), REPO, RUN))
            self.assertFalse(pb.sign_only(fetcher([job(pb.BUILD_JOB, "completed", "skipped")]), REPO, RUN))
            self.assertFalse(pb.sign_only(fetcher([job(pb.PREBUILD_JOB, "in_progress")]), REPO, RUN))

    def test_a_miss_fails_instead_of_compiling_on_the_signer(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            with (
                patch.dict(os.environ, GITHUB_OUTPUT=str(output), GITHUB_ENV=str(Path(tmp) / "env")),
                patch.object(pb, "STAGING", Path(tmp) / "staging"),
                patch.object(pb, "take_wait", return_value=("compile", "the prebuild job ended failure")),
                patch.object(pb, "sign_only", return_value=True),
                contextlib.redirect_stdout(io.StringIO()) as log,
            ):
                self.assertEqual(pb.main(["take"]), 1)
            self.assertIn("the signer does not compile", log.getvalue())
            self.assertEqual(output.read_text(), "hit=false\n")


class HandoffContract(unittest.TestCase):
    SOURCE = "a" * 40
    REF = "refs/heads/nightly-next"

    def setUp(self):
        ref = patch.dict(os.environ, {"GITHUB_REF": self.REF})
        ref.start()
        self.addCleanup(ref.stop)

    def packed(self, tmp: Path) -> tuple[Path, dict]:
        out = tmp / "handoff"
        out.mkdir()
        archive = out / pb.ARCHIVE_NAME
        archive.write_bytes(b"unsigned app bytes")
        env = {"GITHUB_RUN_ID": RUN, "GITHUB_RUN_ATTEMPT": "1", "GITHUB_JOB": pb.BUILD_JOB, "RUNNER_NAME": "m4pro-3",
               "NIGHTLY_BUILD_SHA": self.SOURCE, "GITHUB_REF": self.REF, "CMUX_BUILD_CLEAN_ENV": "trusted-only-runner",
               "CMUX_CI_FLEET_CACHE_OFF": "1"}
        with patch.dict(os.environ, env):
            manifest = pb.write_manifest(archive)
        return out, manifest

    def test_pack_writes_the_manifest_and_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            out, manifest = self.packed(Path(tmp))
            self.assertEqual(manifest["schema"], pb.HANDOFF_SCHEMA)
            self.assertEqual(manifest["sha256"], pb.sha256_file(out / pb.ARCHIVE_NAME))
            self.assertEqual(manifest["source_sha"], self.SOURCE)
            self.assertEqual(manifest["producer_job"], pb.BUILD_JOB)
            self.assertEqual((out / f"{pb.ARCHIVE_NAME}.sha256").read_text(), f"{manifest['sha256']}  {pb.ARCHIVE_NAME}\n")

    def test_a_matching_handoff_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            out, manifest = self.packed(Path(tmp))
            self.assertEqual(pb.check_handoff(out, RUN, self.SOURCE, manifest["sha256"])["sha256"], manifest["sha256"])

    def test_every_mismatch_is_refused(self):
        import nightly_release_product_reuse as reuse

        cases = {
            "tampered bytes": lambda out, m: (out / pb.ARCHIVE_NAME).write_bytes(b"other bytes, other app"),
            "other source": lambda out, m: None,
            "other run": lambda out, m: None,
            "producer output": lambda out, m: None,
        }
        for name, change in cases.items():
            with self.subTest(name), tempfile.TemporaryDirectory() as tmp:
                out, manifest = self.packed(Path(tmp))
                change(out, manifest)
                run = "8" if name == "other run" else RUN
                source = "b" * 40 if name == "other source" else self.SOURCE
                expected = "c" * 64 if name == "producer output" else ""
                with self.assertRaises(reuse.reuse.Miss):
                    pb.check_handoff(out, run, source, expected)

    def test_a_pre_contract_archive_is_checked_against_the_job_output(self):
        import nightly_release_product_reuse as reuse

        with tempfile.TemporaryDirectory() as tmp:
            out, manifest = self.packed(Path(tmp))
            (out / pb.MANIFEST_NAME).unlink()
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(pb.check_handoff(out, RUN, self.SOURCE, manifest["sha256"])["sha256"], manifest["sha256"])
            with self.assertRaises(reuse.reuse.Miss):
                pb.check_handoff(out, RUN, self.SOURCE, "c" * 64)

    def test_pack_records_the_provenance(self):
        with tempfile.TemporaryDirectory() as tmp:
            _, manifest = self.packed(Path(tmp))
            self.assertEqual((manifest["ref"], manifest["clean_env"], manifest["cache_trust"]),
                             (self.REF, "trusted-only-runner", "off"))

    def test_direct_lan_handoff_materializes_the_archive_and_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / pb.ARCHIVE_NAME
            archive.write_bytes(b"direct nightly app")
            env = {
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_RUN_ID": RUN,
                "GITHUB_RUN_ATTEMPT": "1",
                "GITHUB_REF": self.REF,
                "PREBUILT_APP_SHA256": pb.sha256_file(archive),
                "PREBUILT_APP_SOURCE_SHA": self.SOURCE,
                "PREBUILT_APP_MANIFEST": base64.urlsafe_b64encode(json.dumps({
                    "schema": pb.HANDOFF_SCHEMA,
                    "archive": pb.ARCHIVE_NAME,
                    "sha256": pb.sha256_file(archive),
                    "bytes": archive.stat().st_size,
                    "source_sha": self.SOURCE,
                    "run_id": RUN,
                    "run_attempt": "1",
                    "producer_job": pb.BUILD_JOB,
                    "producer_runner": "ultra2-glaeda-nightly-only-xl-2",
                    "ref": self.REF,
                    "clean_env": "trusted-only-runner",
                    "cache_trust": "off",
                }).encode()).decode(),
                "RUNNER_NAME": "ultra1-glaeda",
            }

            class Identity:
                def __init__(self, **values):
                    self.values = values
                    self.archive_digest = values["archive_digest"]

            fake_cache = types.SimpleNamespace(
                Identity=Identity,
                configured_existing_store=lambda: None,
                materialize_nightly=lambda *_args: False,
            )

            def fetch(_identity, destination, _helper):
                destination.mkdir(parents=True)
                (destination / "app-host-products.tar.gz").write_bytes(archive.read_bytes())
                return {"hit": True, "lan_peer": "ultra2", "bytes_transferred": archive.stat().st_size, "lan_seconds": 0.2}

            fake_peer = types.SimpleNamespace(lan_helper=lambda: Path("/root/glaeda-lan-fetch"), lan_fetch_exact=fetch)
            with patch.dict(os.environ, env), patch.dict(sys.modules, {"node_product_cache": fake_cache, "peer_product_source": fake_peer}), \
                    contextlib.redirect_stdout(io.StringIO()) as log:
                result = pb.stage_direct_archive(root / "downloads", RUN)
            self.assertIn("direct LAN handoff hit from ultra2", log.getvalue())
            self.assertIsNotNone(result)
            self.assertEqual((result / pb.ARCHIVE_NAME).read_bytes(), archive.read_bytes())
            self.assertEqual(json.loads((result / pb.MANIFEST_NAME).read_text())["source_sha"], self.SOURCE)

    def test_a_direct_hit_skips_the_github_api_wait(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            env_file = Path(tmp) / "env"
            direct = Path(tmp) / "direct"
            with (
                patch.dict(os.environ, GITHUB_OUTPUT=str(output), GITHUB_ENV=str(env_file)),
                patch.object(pb, "stage_direct_archive", return_value=direct),
                patch.object(pb, "stage_archive") as stage,
                patch.object(pb, "take_wait", side_effect=AssertionError("direct hit must not poll GitHub")),
                contextlib.redirect_stdout(io.StringIO()),
            ):
                self.assertEqual(pb.main(["take"]), 0)
            stage.assert_called_once()
            self.assertIs(stage.call_args.kwargs["direct"], direct)
            self.assertEqual(output.read_text(), "hit=true\n")

    def test_the_build_anywhere_rule_refuses_each_misfit(self):
        """The signer admits by digest plus provenance, never by host (signer-service.md, the build-anywhere rule)."""
        import nightly_release_product_reuse as reuse

        cases = {
            "pull request ref": ({"ref": "refs/pull/1/merge"}, None, "not a trusted ref"),
            "no ref": ({"ref": ""}, None, "not a trusted ref"),
            "another trusted ref": ({"ref": "refs/heads/main"}, None, "not this run's"),
            "unclean environment": ({"clean_env": "unknown"}, None, "environment is unknown"),
            "unrecorded environment": ({"clean_env": None}, None, "environment is unrecorded"),
            "pull-request-written cache": ({"cache_trust": "pr-writable"}, None, "caches that are pr-writable"),
            "unrecorded cache": ({"cache_trust": None}, None, "caches that are unrecorded"),
        }
        for name, (change, expected_ref, needle) in cases.items():
            with self.subTest(name), tempfile.TemporaryDirectory() as tmp:
                out, manifest = self.packed(Path(tmp))
                manifest = {**manifest, **change}
                manifest = {k: v for k, v in manifest.items() if v is not None}
                (out / pb.MANIFEST_NAME).write_text(json.dumps(manifest))
                with self.assertRaises(reuse.reuse.Miss) as raised:
                    pb.check_handoff(out, RUN, self.SOURCE, manifest["sha256"], expected_ref)
                self.assertIn(needle, str(raised.exception))
        for env in pb.CLEAN_ENVS:
            with self.subTest(env), tempfile.TemporaryDirectory() as tmp:
                out, manifest = self.packed(Path(tmp))
                (out / pb.MANIFEST_NAME).write_text(json.dumps({**manifest, "clean_env": env}))
                pb.check_handoff(out, RUN, self.SOURCE, manifest["sha256"])

    def test_provenance_defaults_refuse_an_unknown_builder(self):
        self.assertEqual(pb.provenance({})["clean_env"], "unknown")
        self.assertEqual(pb.provenance({})["cache_trust"], "unknown")
        self.assertEqual(pb.provenance({"RUNNER_ENVIRONMENT": "github-hosted"})["clean_env"], "ephemeral-vm")
        self.assertEqual(pb.provenance({"CMUX_CACHE_TRUST": "trusted-writes-only"})["cache_trust"], "trusted-writes-only")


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
    def test_nightly_signer_runs_after_a_failed_or_skipped_producer(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml").read_text()
        signer = workflow.split("  nightly-next-one:\n", 1)[1]
        self.assertIn('if: "always() && !cancelled()', signer)
        self.assertIn("needs.nightly-next-build.result != 'cancelled'", signer)
        self.assertIn("needs.nightly-next-prebuild.result != 'cancelled'", signer)

    def test_direct_handoff_uses_producer_identity_and_supported_commands(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml").read_text()
        self.assertIn(
            "PREBUILT_APP_ARTIFACT_ID: '1'",
            workflow,
        )
        self.assertIn(
            "PREBUILT_APP_PROVIDER_DIGEST: ${{ needs.nightly-next-build.outputs.app_sha256 || needs.nightly-next-prebuild.outputs.app_sha256 }}",
            workflow,
        )
        self.assertNotIn("nightly_prebuild.py publish", workflow)

    def test_direct_handoff_failure_stays_signer_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            output, github_env = root / "output", root / "env"
            with (
                patch.dict(
                    os.environ,
                    {
                        "GITHUB_REPOSITORY": REPO,
                        "GITHUB_RUN_ID": RUN,
                        "GITHUB_OUTPUT": str(output),
                        "GITHUB_ENV": str(github_env),
                    },
                ),
                patch.object(pb, "stage_direct_archive", return_value=root / "direct"),
                patch.object(pb, "stage_archive", side_effect=subprocess.TimeoutExpired("direct", 1)),
                patch.object(pb, "sign_only", return_value=True),
                # Printed, this `::error` line reads as a real cut-short download in the job's log (base_red_excuse.py).
                contextlib.redirect_stdout(io.StringIO()) as log,
            ):
                self.assertEqual(pb.main(["take", "--workdir", str(root / "work")]), 1)
            self.assertIn("the signer does not compile", log.getvalue())
            self.assertEqual(output.read_text(), "hit=false\n")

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
