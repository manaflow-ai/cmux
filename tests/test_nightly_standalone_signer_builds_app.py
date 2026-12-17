#!/usr/bin/env python3
"""The one-Mac slot publisher must still produce an app when it runs nightly-next-one on its own.

The standalone publisher runs only nightly-next-one (nightly-next-build reads as skipped, no prebuilt app arrives), so
the job's own Release build is its only source of an app. On 2026-12-13 one pull request dropped that compile from
nightly-next-one and added an unconditional stop: every slot run stopped at "Stop when no prebuilt app arrived" for
about 3 hours and every publish fell back to the slower GitHub builder-plus-signer path. A test that only pinned the
step's `if:` text was edited along with it. This test evaluates every step's `if:` against the contexts the two
paths really run with, so a change that leaves the slot path without an app goes red here instead of shipping.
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
from nightly_workflow_text import nightly_source  # noqa: E402  (nightly.yml with build-nightly-app put back)

WORKFLOW = ROOT / ".github/workflows/nightly.yml"
JOB = "nightly-next-one"
RELEASE_ID = "app-release-build"

# What nightly-one-mac.sh hands hq's nom_runner.py for a slot run: the actor and runner name it sets, the builder
# job it never runs, and no prebuilt app.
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
    "needs.nightly-next-build.result": "skipped",
}
# The GitHub signer: nightly-next-build ran (its app failed to arrive here), so the signer must stop, not compile.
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
        jobs = workflow_jobs.jobs(nightly_source())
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

    def test_the_slot_publisher_compiles_its_app(self):
        steps = _steps()
        ids = [step.get("id") for step in steps]
        self.assertIn(RELEASE_ID, ids, f"{JOB} lost its Release build: the one-Mac slot publisher has no other app")
        index = ids.index(RELEASE_ID)
        self.assertTrue(_runs(steps[index], STANDALONE),
                        f"{JOB}'s Release build is skipped on the one-Mac slot publisher: it would publish no app")
        stop = _first_stop_before(steps, index, STANDALONE)
        self.assertIsNone(stop, f"{stop!r} ends the slot publisher's run before its Release build")

    def test_the_actions_signer_stops_instead_of_compiling(self):
        steps = _steps()
        ids = [step.get("id") for step in steps]
        index = ids.index(RELEASE_ID) if RELEASE_ID in ids else len(steps)
        self.assertIsNotNone(_first_stop_before(steps, index, ACTIONS_SIGNER),
                             "with no prebuilt app the Actions signer must stop before compiling")


if __name__ == "__main__":
    unittest.main()
