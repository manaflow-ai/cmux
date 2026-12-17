#!/usr/bin/env python3
"""Every nightly-next-one run signs an app nightly-next-build compiled; the signer job never compiles.

RFD 0217, Leo: "signer only signs, compile anywhere". The one-Mac slot publisher (hq nightly-one-mac.sh) runs
nightly-next-build and then nightly-next-one, and its take hands the second job the first job's checked archive, as
the Actions path does. On 2026-12-13 a pull request stopped every slot run at "Stop when no prebuilt app arrived"
while the slot publisher still ran nightly-next-one alone; a test that only pinned the step's `if:` text was edited
along with it. These evaluate every step's `if:` against the contexts both paths run with: with the prebuilt app
both install it and reach no stop, without it both stop, and no step in the job compiles the app.
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))

import cmux_next_expr  # noqa: E402
import workflow_jobs  # noqa: E402

WORKFLOW = ROOT / ".github/workflows/nightly.yml"
JOB = "nightly-next-one"
RELEASE_ID = "app-release-build"
RELEASE_NAME = "Build nightly app (Release)"
INSTALL = "Install the prebuilt app"

# What nightly-one-mac.sh hands hq's nom_runner.py for a slot run: the actor and runner name it sets and the builder
# job it ran just before.
SHARED = {
    "inputs.nightly_next_unsigned_run": "",
    "needs.decide.outputs.track": "nightly-next",
    "needs.decide.outputs.push_like": "true",
    "needs.decide.outputs.should_publish": "true",
    "needs.decide.outputs.fast_build": "",
    "needs.decide.outputs.build_only": "",
    "needs.resolve-nightly-cmux-tui-client.outputs.tree_pending": "",
    "needs.nightly-next-build.outputs.app_sha256": "",
    "steps.nightly-product.outputs.hit": "",
    "github.ref": "refs/heads/nightly-next",
    "github.event_name": "push",
}
STANDALONE = {
    **SHARED,
    "github.actor": "nightly-one-mac",
    "runner.name": "nightly-one-mac-ultra1",
    "runner.environment": "self-hosted",
    "needs.nightly-next-build.result": "success",
}
# The GitHub signer: nightly-next-build ran on a builder Mac.
ACTIONS_SIGNER = {
    **SHARED,
    "github.actor": "cmux-release",
    "runner.name": "signer-mac-1",
    "runner.environment": "self-hosted",
    "needs.nightly-next-build.result": "success",
}


def _steps():
    return [step for step in workflow_jobs.jobs(WORKFLOW)[JOB]["steps"] if isinstance(step, dict)]


def _runs(step: dict, context: dict) -> bool:
    condition = step.get("if")
    if condition is None:
        return True
    if isinstance(condition, bool):
        return condition
    return bool(cmux_next_expr.evaluate(str(condition), context))


def _always_fails(step: dict) -> bool:
    """A step whose script ends the job unconditionally: a top-level `exit <nonzero>` line."""
    run = step.get("run")
    if not isinstance(run, str):
        return False
    return any(line.strip().startswith("exit ") and line.strip() != "exit 0"
               for line in run.splitlines() if line and not line[0].isspace())


def _first_stop_before(steps: list, index: int, context: dict):
    for step in steps[:index]:
        if _always_fails(step) and _runs(step, context):
            return step.get("name")
    return None


class NightlyStandaloneSignerBuildsAppTest(unittest.TestCase):
    def test_signer_uses_the_verified_builder_helper_or_runs_the_old_path(self):
        jobs = workflow_jobs.jobs(WORKFLOW)
        steps = _steps()
        names = [s.get("name") for s in steps]
        take, install = (names.index(name) for name in ("Take the prebuilt app", "Install the prebuilt app"))
        self.assertLess(take, install)
        self.assertIn("steps.nightly-product.outputs.hit == 'true'", steps[install]["if"])
        env = steps[install]["env"]
        for job in ("nightly-next-build", "nightly-next-prebuild"):
            self.assertIn(f"needs.{job}.outputs.helper_sha256", env["PREBUILT_HELPER_SHA256"])
            self.assertIn("steps.prebuild-pack.outputs.helper_sha256", jobs[job]["outputs"]["helper_sha256"])
            pack = next(s for s in jobs[job]["steps"] if s.get("id") == "prebuild-pack")
            self.assertIn("steps.one-helper-build.outcome == 'success'", pack["env"]["NIGHTLY_HELPER_SOURCE"])
        for name in ("Reuse the validated on-host Ghostty CLI helper", "Find an earlier helper with the same inputs",
                     "Key the Ghostty CLI helper cache", "Cache the Ghostty CLI helper", "Build Ghostty CLI helper"):
            step = steps[names.index(name)]
            self.assertLess(install, names.index(name))
            hit = {**ACTIONS_SIGNER, "steps.nightly-product.outputs.hit": "true"}
            self.assertFalse(_runs(step, {**hit, "env.NIGHTLY_LOCAL_HELPER_HIT": "true"}), name)
            self.assertTrue(_runs(step, hit), name)
            self.assertTrue(_runs(step, STANDALONE), name)
        inject = steps[names.index("Inject universal Ghostty CLI helper")]
        self.assertTrue(_runs(inject, {**hit, "env.NIGHTLY_LOCAL_HELPER_HIT": "true"}))

    def test_signer_skips_zig_and_license_archive_when_builder_licenses_verified(self):
        jobs = workflow_jobs.jobs(WORKFLOW)
        steps = _steps()
        names = [s.get("name") for s in steps]
        install = names.index("Install the prebuilt app")
        env = steps[install]["env"]
        for job in ("nightly-next-build", "nightly-next-prebuild"):
            self.assertIn(f"needs.{job}.outputs.licenses_sha256", env["PREBUILT_LICENSES_SHA256"])
            self.assertIn("steps.prebuild-pack.outputs.licenses_sha256", jobs[job]["outputs"]["licenses_sha256"])
            pack = next(s for s in jobs[job]["steps"] if s.get("id") == "prebuild-pack")
            self.assertIn("needs.resolve-nightly-cmux-tui-client.outputs.build_sha", pack["env"]["NIGHTLY_LICENSES_SOURCE"])
        hit = {
            **ACTIONS_SIGNER,
            "steps.nightly-product.outputs.hit": "true",
            "needs.decide.outputs.track": "nightly-next",
            "needs.decide.outputs.fast_build": "false",
            "env.NIGHTLY_LOCAL_HELPER_HIT": "true",
            "env.NIGHTLY_LOCAL_LICENSES_HIT": "true",
            "vars.CMUX_NEXT_PUBLISH_SOURCE_ARCHIVE": "0",
        }
        for name in (
            "Install Zig",
            "Read whether the kept Zig package cache is complete",
            "Cache Zig packages",
            "Build the cmux-next source archive",
            "Mark the kept Zig package cache complete",
            "libghostty-vt Zig packages are covered by the notices",
        ):
            step = steps[names.index(name)]
            self.assertFalse(_runs(step, hit), name)
            # Publishing the source archive tarball still runs the archive/Zig path.
            self.assertTrue(_runs(step, {**hit, "vars.CMUX_NEXT_PUBLISH_SOURCE_ARCHIVE": "1"}), name)
            # Without verified builder licenses, the signer keeps the fallback path.
            self.assertTrue(_runs(step, {**hit, "env.NIGHTLY_LOCAL_LICENSES_HIT": ""}), name)
            # Standalone one-Mac publisher keeps building normally.
            self.assertTrue(_runs(step, {**STANDALONE, "needs.decide.outputs.track": "nightly-next", "needs.decide.outputs.fast_build": "false"}), name)
        # License verification + injection into cmux.app still runs on the prebuilt signer.
        inject_lic = steps[names.index("Inject the Ghostty dependency licenses (cmux-next)")]
        self.assertTrue(_runs(inject_lic, hit))

    def test_only_the_prebuilt_signer_skips_the_tree_dispatch_mint(self):
        jobs = workflow_jobs.jobs(WORKFLOW)
        for name in (JOB, "nightly-next-build", "nightly-next-prebuild", "build-nightly-app"):
            steps = {s.get("id"): s for s in jobs[name]["steps"] if isinstance(s, dict)}
            for prebuilt in ("", "0", "1"):
                with self.subTest(job=name, prebuilt=prebuilt):
                    ctx = {**(ACTIONS_SIGNER if prebuilt == "1" else STANDALONE), "github.job": name,
                           "vars.CMUX_BOT_APP_ID": "1", "env.CMUX_PREBUILT_APP": prebuilt,
                           "steps.nightly-product.outputs.hit": "true" if prebuilt == "1" else ""}
                    self.assertEqual(_runs(steps["tree-dispatch-token"], ctx), not (name == JOB and prebuilt == "1"))
                    self.assertTrue(_runs(steps["install_client"], ctx))

    def test_prebuilt_client_keeps_its_pin_without_dispatch_credentials(self):
        bundle = next(s for s in _steps() if s.get("id") == "install_client")
        script = "scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh"
        self.assertEqual(bundle["run"], f"bash {script}")
        command = ["bash", str(ROOT / script)]
        with tempfile.TemporaryDirectory() as tmp:
            version = Path(tmp) / "build-universal/Build/Products/Release/cmux.app/Contents/Resources/bin/cmux-tui.version"
            version.parent.mkdir(parents=True)
            output = Path(tmp) / "output"
            env = {"PATH": os.defpath, "CMUX_PREBUILT_APP": "1", "GITHUB_OUTPUT": str(output)}
            missing = subprocess.run(command, cwd=tmp, env=env, capture_output=True, text=True)
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("the prebuilt app has no", missing.stderr)
            version.write_text("commit=" + "a" * 40 + "\nkey=fixture\n")
            subprocess.run(command, cwd=tmp, env=env, check=True, capture_output=True)
            self.assertEqual(output.read_text(), "commit=" + "a" * 40 + "\nkey=fixture\ntree=exact\n")

    def test_the_signer_job_has_no_release_build(self):
        compiles = [s.get("name") for s in _steps() if s.get("id") == RELEASE_ID or s.get("name") == RELEASE_NAME]
        self.assertEqual(compiles, [], f"{JOB} compiles the app: the signer only signs (RFD 0217)")

    def test_both_paths_install_the_prebuilt_app_and_reach_no_stop(self):
        steps = _steps()
        index = [s.get("name") for s in steps].index(INSTALL)
        for name, context in (("slot", STANDALONE), ("actions", ACTIONS_SIGNER)):
            with self.subTest(path=name):
                took = {**context, "steps.nightly-product.outputs.hit": "true", "env.CMUX_PREBUILT_APP": "1"}
                self.assertTrue(_runs(steps[index], took), f"the {name} path skips {INSTALL!r}")
                stop = _first_stop_before(steps, len(steps), took)
                self.assertIsNone(stop, f"{stop!r} ends the {name} path's run with the prebuilt app in hand")

    def test_both_paths_stop_without_a_prebuilt_app(self):
        steps = _steps()
        index = [s.get("name") for s in steps].index(INSTALL)
        for name, context in (("slot", STANDALONE), ("actions", ACTIONS_SIGNER)):
            with self.subTest(path=name):
                self.assertIsNotNone(_first_stop_before(steps, index, context),
                                     f"with no prebuilt app the {name} path must stop before {INSTALL!r}")


if __name__ == "__main__":
    unittest.main()
