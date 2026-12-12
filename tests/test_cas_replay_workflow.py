#!/usr/bin/env python3
"""The CAS replay rows share one default-source release executable.

W1 still compiles and tests the Rust crate in debug mode. B1 and U2 only need the
release executable, so they consume the producer artifact during normal operation.
An exhausted R2 transport outage permits a locked local rebuild.
A1 deliberately checks out feat-cmux-next and keeps its own build because it replays
published acpmux trees rather than the workflow checkout.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cas-replay.yml"
RELEASE_BUILD = "cargo build --release --locked -p cmux-cas --bin cas-replay"
DOWNLOAD = "actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131"
R2_UPLOAD = "./.github/actions/r2-artifact/upload"
R2_DOWNLOAD = "./.github/actions/r2-artifact/download"
CAS_PATHS = [
    "cmux-tui/crates/cmux-cas/**",
    "cmux-tui/crates/cmux-signed-envelope/**",  # cmux-cas depends on it (a85833e329d / #60110)
    "scripts/cas/**",
    "scripts/cmux-next/web-bundle-archive.py",
    "scripts/ci/cmux_tui_tree_key.py",  # the cmux-tui tree key the replay build reuses
    "scripts/cmux-next/cmux-tui-tree-inputs.txt",
    ".github/workflows/cas-replay.yml",
    "scripts/ci/verify_cas_replay_artifact.py",
    "tests/test_cas_web_ota_replay.py",
    "tests/test_cas_derived_data_replay.py",
    "tests/test_cas_mac_update_replay.py",
    "tests/test_cas_acpmux_update_replay.py",
    "tests/test_cas_replay_workflow.py",
    "tests/test_verify_cas_replay_artifact.py",
    ".github/actions/r2-artifact/artifact.py",
    ".github/actions/r2-artifact/download/action.yml",
    ".github/actions/r2-artifact/upload/action.yml",
    ".github/actions/setup-cmux-tui-rust/action.yml",
]


def load_workflow() -> dict:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))


def run_steps(job: dict) -> list[str]:
    return [str(step.get("run", "")) for step in job.get("steps", [])]


def named_step(job: dict, name: str) -> dict:
    return next(step for step in job["steps"] if step.get("name") == name)


class CasReplayWorkflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.workflow = load_workflow()
        cls.jobs = cls.workflow["jobs"]

    def test_triggers_and_path_routing_are_unchanged(self) -> None:
        trigger = self.workflow.get("on", self.workflow.get(True))
        self.assertEqual(trigger["push"]["branches"], ["feat-cmux-next"])
        self.assertEqual(trigger["push"]["paths"], [
            "cmux-tui/crates/cmux-cas/**",
            "cmux-tui/crates/cmux-signed-envelope/**",
            "scripts/cas/**",
            "scripts/cmux-next/web-bundle-archive.py",
            "scripts/ci/cmux_tui_tree_key.py",
            "scripts/cmux-next/cmux-tui-tree-inputs.txt",
            "webviews/**",
            ".github/workflows/cas-replay.yml",
            "scripts/ci/verify_cas_replay_artifact.py",
            "tests/test_cas_web_ota_replay.py",
            "tests/test_cas_derived_data_replay.py",
            "tests/test_cas_mac_update_replay.py",
            "tests/test_cas_acpmux_update_replay.py",
            "tests/test_cas_replay_workflow.py",
            "tests/test_verify_cas_replay_artifact.py",
            ".github/actions/r2-artifact/artifact.py",
            ".github/actions/r2-artifact/download/action.yml",
            ".github/actions/r2-artifact/upload/action.yml",
            ".github/actions/setup-cmux-tui-rust/action.yml",
        ])
        self.assertEqual(trigger["pull_request"]["paths"], CAS_PATHS)
        self.assertIn("workflow_dispatch", trigger)

    def test_default_source_release_build_has_one_producer(self) -> None:
        builders = [
            name for name, job in self.jobs.items()
            if any(RELEASE_BUILD in str(step.get("run", "")) and step.get("name") != "Rebuild cas-replay after an R2 outage"
                   for step in job.get("steps", []))
        ]
        self.assertEqual(builders, ["cas_replay_build", "a1"])
        producer = self.jobs["cas_replay_build"]
        self.assertEqual(producer["outputs"]["artifact_name"], "${{ steps.artifact_name.outputs.name }}")
        self.assertEqual(
            producer["outputs"]["artifact_transport"],
            "${{ steps.r2-upload.outputs.failure_kind == 'infrastructure' && 'github' || steps.artifact-transport.outputs.transport }}",
        )
        self.assertEqual(producer["permissions"], {"contents": "read", "id-token": "write"})
        name_step = named_step(producer, "Name run-scoped cas-replay artifact")
        self.assertIn("GITHUB_RUN_ID", name_step["run"])
        self.assertIn("GITHUB_RUN_ATTEMPT", name_step["run"])

        transport = named_step(producer, "Select the run artifact transport")
        self.assertIn("ACTIONS_ID_TOKEN_REQUEST_URL", transport["run"])
        self.assertIn("HEAD_REPOSITORY", transport["run"])
        self.assertIn("only fork pull requests may use GitHub artifacts", transport["run"])
        r2_upload = named_step(producer, "Upload cas-replay executable to R2")
        self.assertEqual(r2_upload["uses"], R2_UPLOAD)
        self.assertEqual(r2_upload["if"], "steps.artifact-transport.outputs.transport == 'r2'")
        upload = named_step(producer, "Upload cas-replay executable without OIDC")
        self.assertEqual(upload["uses"], "actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02")
        self.assertEqual(
            upload["if"],
            "steps.artifact-transport.outputs.transport == 'github' || steps.r2-upload.outputs.failure_kind == 'infrastructure'",
        )
        # A store outage falls back to GitHub artifacts; any other R2 upload failure still fails the job.
        self.assertEqual((r2_upload["id"], r2_upload["continue-on-error"]), ("r2-upload", True))
        strict = named_step(producer, "Fail on a non-infrastructure R2 upload error")
        self.assertIn("failure_kind != 'infrastructure'", strict["if"])
        self.assertEqual(upload["with"]["name"], "${{ steps.artifact_name.outputs.name }}")
        self.assertEqual(upload["with"]["path"], "${{ runner.temp }}/cas-replay-artifact")
        self.assertEqual(upload["with"]["if-no-files-found"], "error")
        stage = named_step(producer, "Stage cas-replay and provenance manifest")
        self.assertIn("source_sha", stage["run"])
        self.assertIn("rust_toolchain_sha256", stage["run"])
        self.assertIn("binary_sha256", stage["run"])
        self.assertIn("RUNNER_ARCH", stage["run"])

    def test_rows_consume_the_producer_artifact(self) -> None:
        for name in ("w1", "b1", "u2"):
            with self.subTest(job=name):
                job = self.jobs[name]
                needs = job["needs"] if isinstance(job["needs"], list) else [job["needs"]]
                self.assertIn("cas_replay_build", needs)
                self.assertEqual(job["permissions"]["id-token"], "write")
                r2_download = named_step(job, "Download cas-replay executable from R2")
                self.assertEqual(r2_download["uses"], R2_DOWNLOAD)
                self.assertIn("artifact_transport == 'r2'", r2_download["if"])
                github_download = named_step(job, "Download cas-replay executable without OIDC")
                self.assertEqual(github_download["uses"], DOWNLOAD)
                self.assertIn("artifact_transport == 'github'", github_download["if"])
                for download in (r2_download, github_download):
                    self.assertEqual(download["with"]["name"], "${{ needs.cas_replay_build.outputs.artifact_name }}")
                    self.assertEqual(download["with"]["path"], "${{ runner.temp }}/cas-replay-artifact")
                verify = named_step(job, "Verify cas-replay provenance and install it")
                self.assertIn("verify_cas_replay_artifact.py", verify["run"])
                self.assertIn("--source-sha", verify["run"])
                self.assertIn("--toolchain", verify["run"])
                self.assertIn("--install-to", verify["run"])
                self.assertEqual((r2_download["id"], r2_download["continue-on-error"]), ("r2-download", True))
                prefix = {"w1": "", "b1": "steps.scope.outputs.replay == 'true' && ",
                          "u2": "steps.seen.outputs.cache-hit != 'true' && "}[name]
                failure = "steps.r2-download.outcome == 'failure'"
                strict = named_step(job, "Fail on a non-infrastructure R2 download error")
                rebuild = named_step(job, "Rebuild cas-replay after an R2 outage")
                self.assertEqual(strict["if"], prefix + failure + " && steps.r2-download.outputs.failure_kind != 'infrastructure'")
                self.assertEqual(rebuild["if"], prefix + failure + " && steps.r2-download.outputs.failure_kind == 'infrastructure'")
                self.assertEqual(verify["if"], prefix + "steps.r2-download.outcome != 'failure'")
                self.assertIn('test "$(git rev-parse HEAD)" = "$GITHUB_SHA"', rebuild["run"])
                self.assertIn(RELEASE_BUILD, rebuild["run"])
                self.assertEqual(sum(RELEASE_BUILD in run for run in run_steps(job)), 1)
                if name != "w1":
                    self.assertEqual(named_step(job, "Set up pinned Rust for local recovery")["if"], rebuild["if"])
                steps = job["steps"]
                self.assertLess(steps.index(r2_download), steps.index(strict))
                self.assertLess(steps.index(strict), steps.index(rebuild))
                self.assertLess(steps.index(rebuild), steps.index(verify))

        # A push with an already-seen NIGHTLY still skips every U2 consumer step.
        for step in self.jobs["u2"]["steps"]:
            if step.get("name") in {
                "Test the replay driver",
                "Install 7-Zip",
                "Download cas-replay executable from R2",
                "Download cas-replay executable without OIDC",
                "Fail on a non-infrastructure R2 download error",
                "Set up pinned Rust for local recovery",
                "Rebuild cas-replay after an R2 outage",
                "Verify cas-replay provenance and install it",
                "Replay N-20, N-1 and N (U2)",
            }:
                self.assertTrue(step.get("if", "").startswith("steps.seen.outputs.cache-hit != 'true'"))

    def test_w1_keeps_debug_test_and_a1_keeps_distinct_checkout(self) -> None:
        self.assertIn("cargo test -p cmux-cas --locked", "\n".join(run_steps(self.jobs["w1"])))
        a1_checkout = next(step for step in self.jobs["a1"]["steps"] if step.get("uses", "").startswith("actions/checkout@"))
        self.assertEqual(a1_checkout["with"]["ref"], "feat-cmux-next")
        self.assertIn(RELEASE_BUILD, "\n".join(run_steps(self.jobs["a1"])))
        self.assertNotIn("cas_replay_build", self.jobs["a1"].get("needs", []))

    def test_verifier_is_called_only_after_transport_download(self) -> None:
        for name in ("w1", "b1", "u2"):
            steps = self.jobs[name]["steps"]
            download_indexes = [i for i, step in enumerate(steps) if "Download cas-replay executable" in step.get("name", "")]
            verify_index = next(i for i, step in enumerate(steps) if step.get("name") == "Verify cas-replay provenance and install it")
            self.assertTrue(all(index < verify_index for index in download_indexes))

    def test_b1_pull_request_replays_only_when_its_inputs_change(self) -> None:
        b1 = self.jobs["b1"]
        checkout = next(step for step in b1["steps"] if step.get("uses", "").startswith("actions/checkout@"))
        self.assertEqual(checkout["with"]["fetch-depth"], 2)
        scope = named_step(b1, "Decide whether this run needs the seed replay")
        self.assertEqual(scope["id"], "scope")
        gated = {
            "Download cas-replay executable from R2",
            "Download cas-replay executable without OIDC",
            "Fail on a non-infrastructure R2 download error",
            "Set up pinned Rust for local recovery",
            "Rebuild cas-replay after an R2 outage",
            "Verify cas-replay provenance and install it",
            "Replay main's newest DerivedData seeds (B1)",
            "Keep the rows",
        }
        for step in b1["steps"]:
            if step.get("name") in gated:
                self.assertIn("steps.scope.outputs.replay == 'true'", step.get("if", ""), step["name"])
        # The driver's own unit test still runs on every pull request.
        self.assertNotIn("if", named_step(b1, "Test the replay driver"))

        cases = [
            ("pull_request", ["tests/test_cas_mac_update_replay.py"], "false"),
            ("pull_request", ["scripts/cas/web_ota_replay.py", "README.md"], "false"),
            ("pull_request", ["scripts/cas/derived_data_replay.py"], "true"),
            ("pull_request", ["cmux-tui/crates/cmux-cas/src/lib.rs"], "true"),
            ("pull_request", [".github/workflows/cas-replay.yml"], "true"),
            ("push", ["tests/test_cas_mac_update_replay.py"], "true"),
            ("workflow_dispatch", [], "true"),
        ]
        for event, files, want in cases:
            with self.subTest(event=event, files=files):
                self.assertEqual(self._run_scope(scope["run"], event, files), want)
        # A push replays only a main seed run it has not replayed (ask-2289d6af54).
        self.assertEqual(self._run_scope(scope["run"], "push", ["webviews/x.ts"], seen="true"), "false")
        self.assertEqual(self._run_scope(scope["run"], "push", ["webviews/x.ts"], seen="false"), "true")
        self.assertEqual(self._run_scope(scope["run"], "pull_request", ["scripts/cas/derived_data_replay.py"], seen="true"), "true")
        seen = named_step(b1, "Has this seed run been replayed?")
        self.assertEqual(seen["with"]["key"], named_step(b1, "Save the B1 marker")["with"]["key"])
        self.assertIn("steps.scope.outputs.replay == 'true'", named_step(b1, "Save the B1 marker")["if"])
        # No parent to diff against: replay rather than skip.
        self.assertEqual(self._run_scope(scope["run"], "pull_request", None), "true")

    def test_a1_pull_request_replays_only_when_its_inputs_change(self) -> None:
        a1 = self.jobs["a1"]
        scope = named_step(a1, "Decide whether this pull request needs the A1 replay")
        self.assertEqual((scope["id"], scope["if"]), ("prscope", "github.event_name == 'pull_request'"))
        for step in a1["steps"]:
            if "steps.seen.outputs.cache-hit != 'true'" in step.get("if", ""):
                self.assertIn("steps.prscope.outputs.replay != 'false'", step["if"], step["name"])
        for path in ("scripts/cas/acpmux_update_replay.py", "cmux-tui/crates/cmux-cas", ".github/workflows/cas-replay.yml"):
            self.assertIn(path, scope["run"])

    @staticmethod
    def _run_scope(script: str, event: str, files: list[str] | None, seen: str = "") -> str:
        import os
        import subprocess
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            git = lambda *a: subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True)
            git("init", "-q")
            git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base")
            if files is not None:
                for name in files or ["unrelated.txt"]:
                    path = repo / name
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text("x\n", encoding="utf-8")
                git("add", "-A")
                git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "change")
            out = Path(tmp) / "out"
            env = {**os.environ, "EVENT": event, "SEEN": seen, "GITHUB_OUTPUT": str(out)}
            subprocess.run(["bash", "-c", script], cwd=repo, env=env, check=True, capture_output=True)
            lines = out.read_text(encoding="utf-8").splitlines()
            return dict(line.split("=", 1) for line in lines)["replay"]


class NamedArtifactRecovery(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        spec = _git_fixture_importlib.spec_from_file_location(
            "r2_artifact", ROOT / ".github/actions/r2-artifact/artifact.py")
        cls.artifact = _git_fixture_importlib.module_from_spec(spec)
        spec.loader.exec_module(cls.artifact)

    def test_controller_outage_classification(self):
        import os
        import tempfile
        from unittest.mock import patch

        for code in (0, 401, 403, 404, 409, 500, 502, 503):
            with self.subTest(code=code), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "output"
                env = {"INPUT_NAME": "test", "GITHUB_RUN_ID": "123",
                       "GITHUB_OUTPUT": str(output), "INPUT_PATH": tmp}
                with patch.dict(os.environ, env, clear=True), patch.object(self.artifact, "oidc_token", return_value="token"), patch.object(self.artifact, "endpoint", side_effect=LookupError(code, "error")), self.assertRaises(SystemExit):
                    self.artifact.download()
                self.assertEqual(output.exists(), code == 0 or code >= 500)

    def test_read_handoff_budget_is_separate_from_write_budget(self):
        import io
        import urllib.error
        from unittest.mock import patch

        for op, budget in (("get", 120.0), ("list", 120.0), ("put", 300.0)):
            with self.subTest(op=op):
                now = [0.0]
                def sleep(delay):
                    now[0] += delay
                def fail_request(*args, **kwargs):
                    raise urllib.error.HTTPError("https://example.invalid", 503, "outage", {}, io.BytesIO(b"outage"))
                with patch.object(self.artifact.time, "monotonic", side_effect=lambda: now[0]), patch.object(self.artifact.time, "sleep", side_effect=sleep), patch.object(self.artifact.urllib.request, "urlopen", side_effect=fail_request):
                    with self.assertRaises(LookupError):
                        self.artifact.endpoint("token", {"op": op, "name": "test"})
                self.assertEqual(now[0], budget)


if __name__ == "__main__":
    sys.exit(unittest.main())
