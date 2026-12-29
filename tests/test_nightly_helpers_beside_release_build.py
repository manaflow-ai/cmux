#!/usr/bin/env python3
"""build-nightly-app keeps its helper builds off its serial path, and ships the same app.

Before, the job ran the web bundles, the OptChat Chief, the iPhone host and the
third-party notices one after another before xcodebuild (about 5 min a night,
up to 9). Now:
  - build-nightly-inputs builds the web bundles and the notices beside the app build
    from the resolved build commit, beside build-nightly-app, which never needs it, downloads each
    hand-off by pattern (a missing one is no error) and builds it itself unless
    it matches its checkout (scripts/ci/nightly_inputs.py);
  - the Chief and the iPhone host build in the background (scripts/ci/
    background_build.py) while xcodebuild runs, and a step right after it joins
    them and runs the Xcode phases' own bundle scripts on the app;
  - the in-tree acpmux build starts before those helpers and joins immediately
    before xcodebuild, so Cargo overlaps the remaining setup work;
  - the notices replace the committed copy the Release build bundled, before
    the app is stripped, archived or uploaded.
This pins that structure and runs both scripts on fixtures.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
import re
import os
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
import multiprocessing
import threading
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import nightly_text  # noqa: E402  (moved step scripts put back inline)
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
BACKGROUND = ROOT / "scripts/ci/background_build.py"
INPUTS = ROOT / "scripts/ci/nightly_inputs.py"

spec = importlib.util.spec_from_file_location("nightly_inputs", INPUTS)
nightly_inputs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nightly_inputs)

CHIEF = "Build the OptChat Chief (cmux-next)"
MOBILE = "Build the cmux-next iPhone host (cmux-mobile-host)"
WEB_DOWNLOAD = "Download the web bundles built beside the app (cmux-next)"
WEB_BUILD = "Build the web bundles (cmux-next)"
RELEASE = "Build nightly app (Release)"
BUNDLE = "Bundle the OptChat Chief and the iPhone host"
# "Shadow: compare with the golden Release compile", the one step allowed between RELEASE and BUNDLE.
GOLDEN_SHADOW = "golden-shadow"
# "Mint the golden shadow's read token", the one step allowed between PUBLISH_CHECK and RELEASE.
GOLDEN_SHADOW_TOKEN_POOL = "golden-shadow-token-pool"
GOLDEN_SHADOW_TOKEN_MINT = "golden-shadow-token-mint"
GOLDEN_SHADOW_TOKEN = "golden-shadow-token"
NOTICES_DOWNLOAD = "Download the third-party notices generated beside the app (cmux-next)"
NOTICES = "Generate third-party notices (cmux-next)"
STOP = "Stop the helper builds still running"
CEF = "Fetch the Chromium engine"
CEF_JOIN = "Finish fetching the Chromium engine"
ACPMUX_START = "Start building in-tree acpmux for the compilation cache"
ACPMUX_JOIN = "Finish building in-tree acpmux for the compilation cache"
FAST_TUI_START = "Start building fast arm64 cmux-tui client"
FAST_TUI_JOIN = "Finish building fast arm64 cmux-tui client"
FAST_TUI_BUNDLE = "Bundle the fast cmux-tui client"
# The only step allowed between the engine join and the Release build: it ends the
# run before the compile once a job publish needs has failed.
PUBLISH_CHECK = "Stop when the run can no longer publish (before the compile)"
INPUTS_JOB = "build-nightly-inputs"


JOIN_RUN = re.compile(r"background_build\.py join\b|\.sh join\b")
OUTPUT_ONLY_LINE = re.compile(r'echo "[^"`$]*(?:\$\{?\w+(?::-\$?\w+)?\}?[^"`$]*)*" >> "\$GITHUB_OUTPUT"')


def is_join(step: dict) -> bool:
    """A step that only waits for a background build started earlier in the job."""
    return "uses" not in step and JOIN_RUN.search(str(step.get("run") or "")) is not None


def is_cheap(step: dict) -> bool:
    """A step that cannot hold the compile back: bounded to a minute and never failing the job, or a run that only
    writes step outputs from variables it already has (no command substitution)."""
    if step.get("continue-on-error") is True and 0 < int(step.get("timeout-minutes") or 0) <= 1:
        return True
    lines = [line.strip() for line in str(step.get("run") or "").splitlines() if line.strip()]
    return "uses" not in step and bool(lines) and all(OUTPUT_ONLY_LINE.fullmatch(line) for line in lines)


def publish_window_failures(steps: list) -> list[str]:
    """What breaks the run of steps from the web bundle build to the Release build, read from the steps themselves:
    only joins between the web bundle build and the publish check (which follows the last of them, so a doomed run
    stops once every helper is in and before the compile), and only cheap steps between the check and the compile."""
    names = [step.get("name", "") for step in steps]
    for name in (WEB_BUILD, CEF_JOIN, ACPMUX_JOIN, PUBLISH_CHECK, RELEASE):
        if name not in names:
            return [f"no step named {name!r}"]
    web, check, release = names.index(WEB_BUILD), names.index(PUBLISH_CHECK), names.index(RELEASE)
    if not web < check < release:
        return ["the publish check is not between the web bundle build and the Release build"]
    failures = [f"{step.get('name') or step.get('id')}: not a join, between the web bundle build and the publish check"
                for step in steps[web + 1:check] if not is_join(step)]
    failures += [f"{name} is not between the web bundle build and the publish check"
                 for name in (CEF_JOIN, ACPMUX_JOIN) if name not in names[web + 1:check]]
    failures += [f"{step.get('name') or step.get('id')}: can hold the compile back after the publish check"
                 for step in steps[check + 1:release] if not is_cheap(step)]
    return failures


class PublishWindowDerived(unittest.TestCase):
    """The window rule is read from the steps: a new cheap step needs no test edit, a slow one still fails."""

    @classmethod
    def setUpClass(cls):
        cls.steps = yaml.safe_load(nightly_text())["jobs"]["build-nightly-app"]["steps"]

    def insert_before_release(self, step: dict) -> list:
        import copy
        steps = copy.deepcopy(self.steps)
        names = [s.get("name", "") for s in steps]
        steps.insert(names.index(RELEASE), step)
        return steps

    def test_the_workflow_passes(self):
        self.assertEqual(publish_window_failures(self.steps), [])

    def test_a_new_bounded_mint_after_the_check_needs_no_test_edit(self):
        mint = next(s for s in self.steps if s.get("id") == GOLDEN_SHADOW_TOKEN_MINT)
        fixture = {**mint, "id": "fixture-token-mint", "name": "Mint a fixture token"}
        self.assertEqual(publish_window_failures(self.insert_before_release(fixture)), [])
        self.assertEqual(publish_window_failures(self.insert_before_release(
            {"name": "Hand on the fixture token", "id": "fixture-token",
             "run": 'echo "token=${MINT}" >> "$GITHUB_OUTPUT"'})), [])

    def test_a_step_that_can_hold_the_compile_back_fails(self):
        import copy
        mint = next(s for s in self.steps if s.get("id") == GOLDEN_SHADOW_TOKEN_MINT)
        for label, step in (("a script", {"name": "Fixture slow step", "run": "bash scripts/ci/slow.sh"}),
                            ("an unbounded mint", {**{k: v for k, v in mint.items() if k != "timeout-minutes"},
                                                   "id": "fixture-token-mint"}),
                            ("a mint that can fail the job", {**{k: v for k, v in mint.items() if k != "continue-on-error"},
                                                              "id": "fixture-token-mint"}),
                            ("an output computed by a command",
                             {"name": "Fixture", "run": 'echo "x=$(bash scripts/ci/slow.sh)" >> "$GITHUB_OUTPUT"'})):
            with self.subTest(case=label):
                self.assertNotEqual(publish_window_failures(self.insert_before_release(step)), [])
        # The token steps moved ahead of the publish check (#82642's red): the check no longer follows the joins.
        steps = copy.deepcopy(self.steps)
        names = [s.get("name", "") for s in steps]
        check = steps.pop(names.index(PUBLISH_CHECK))
        names = [s.get("name", "") for s in steps]
        steps.insert(names.index(RELEASE), check)
        self.assertNotEqual(publish_window_failures(steps), [])
        # A step that is not a join between the web bundle build and the check.
        steps = copy.deepcopy(self.steps)
        names = [s.get("name", "") for s in steps]
        steps.insert(names.index(PUBLISH_CHECK), {"name": "Fixture", "run": "bash scripts/ci/slow.sh"})
        self.assertNotEqual(publish_window_failures(steps), [])


class WorkflowStructureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.jobs = yaml.safe_load(nightly_text())["jobs"]
        cls.app = cls.jobs["build-nightly-app"]
        cls.names = [step.get("name", "") for step in cls.app["steps"]]

    def step(self, name):
        return self.app["steps"][self.names.index(name)]

    def index(self, name):
        self.assertIn(name, self.names)
        return self.names.index(name)

    def test_inputs_job_builds_the_app_commit_holds_no_secret_and_runs_off_the_mac(self):
        job = self.jobs[INPUTS_JOB]
        self.assertEqual(job["needs"], ["decide", "resolve-nightly-cmux-tui-client"])
        self.assertEqual(next(s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))["with"]["ref"], "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}")
        resolved = workflow_jobs.resolve(job)
        self.assertIsNone(resolved.environment)
        self.assertEqual(job["permissions"], {"contents": "read"})
        # Our nightly-only Macs, never Blacksmith (nightlies run only on our runners).
        self.assertIsNotNone(resolved.runs_on_cells, f"{INPUTS_JOB}: runs-on has a matrix value nothing resolves")
        runs_on = "\n".join(resolved.runs_on_cells)
        self.assertTrue(runs_on.endswith("|| 'mac-nightly' }}"), runs_on)  # the plain label (cmux#85861)
        self.assertNotIn("RUNNER_POOLS", runs_on)
        self.assertNotIn("macos-", runs_on)
        self.assertEqual(workflow_jobs.secret_names(job), set())
        # Each upload has a retry step for the same artifact (tests/test_nightly_artifact_uploads_retry.py).
        uploads = list(dict.fromkeys(step["with"]["name"] for step in job["steps"] if "upload-artifact" in step.get("uses", "")))
        self.assertEqual(uploads, ["cmux-nightly-web-bundles", "cmux-nightly-notices"])
        names = [step.get("name", "") for step in job["steps"]]
        # The bundles go up first: the Mac takes them minutes before the notices.
        self.assertLess(names.index("Upload the web bundles"), names.index("Generate the third-party notices"))

    def test_the_app_build_never_waits_for_the_inputs_job(self):
        self.assertNotIn(INPUTS_JOB, self.app["needs"])
        for name, artifact in ((WEB_DOWNLOAD, "cmux-nightly-web-bundles"),
                               (NOTICES_DOWNLOAD, "cmux-nightly-notices")):
            step = self.step(name)
            self.assertIn("download-artifact", step["uses"])
            self.assertEqual(step["with"]["pattern"], artifact)
            self.assertNotIn("name", step["with"])
            self.assertTrue(step["continue-on-error"])

    def test_web_bundles_are_installed_right_before_the_release_build_with_a_local_fallback(self):
        self.assertLess(self.index(CHIEF), self.index(WEB_DOWNLOAD))
        self.assertLess(self.index(MOBILE), self.index(WEB_DOWNLOAD))
        self.assertLess(self.index("Fetch the Chromium engine"), self.index(WEB_DOWNLOAD))
        self.assertEqual(self.index(WEB_DOWNLOAD) + 1, self.index(WEB_BUILD))
        # Read from the steps (publish_window_failures), not a list of ids: only joins up to the publish check, and
        # only cheap steps (a one-minute continue-on-error mint, an output hand-on) between it and the compile, so
        # the golden shadow's read token is minted before the Release build and nothing slow stands after the check.
        self.assertEqual(publish_window_failures(self.app["steps"]), [])
        run = self.step(WEB_BUILD)["run"]
        self.assertIn("nightly_inputs.py install-web", run)
        self.assertIn("scripts/cmux-next/build-web-bundles.sh --force", run)

    def test_the_engine_fetch_runs_in_the_background_and_is_joined_before_the_release_build(self):
        # It starts before the other pre-build steps, and only it holds the engine keys.
        self.assertLess(self.index(CEF), self.index("Start Release DerivedData empty"))
        self.assertLess(self.index("Wait through GitHub API rate limits in this job's gh calls"), self.index(CEF))
        fetch = self.step(CEF)
        self.assertIn("inputs.nightly_next_unsigned_run == ''", fetch["if"])
        run = (ROOT / "scripts/ci/nightly-steps/app-fetch-chromium-engine.sh").read_text()
        self.assertIn('background_build.py start --state "$RUNNER_TEMP/nightly-helper-builds" chromium-engine --', run)
        command = run[run.index("chromium-engine --"):]
        for script in ("scripts/cmux-next/ensure-cef.sh --optional", "scripts/cmux-next/ensure-cef.sh --optional \"$@\"",
                       "scripts/cmux-next/ensure-remote-browser-host.sh --optional"):
            self.assertIn(script, command)
        self.assertIn("set -e", command)
        join = self.step(CEF_JOIN)
        self.assertEqual(join["if"], fetch["if"])
        self.assertIn('background_build.py join --state "$RUNNER_TEMP/nightly-helper-builds" chromium-engine', join["run"])
        for i, step in enumerate(self.app["steps"]):
            if i != self.index(CEF):
                self.assertNotIn("CMUX_CEF_R2", yaml.safe_dump(step.get("env", {})), step.get("name"))
        # Every track starts it, so every track's cleanup stops it.
        self.assertNotIn("track", self.step(STOP)["if"])
        self.assertIn("always()", self.step(STOP)["if"])

    def run_engine_fetch(self, failing):
        """Run the fetch step's own command and its join on stub fetch scripts; return the join."""
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / "scripts/cmux-next").mkdir(parents=True)
            (work / "scripts/ci").mkdir(parents=True)
            (work / "scripts/ci/nightly-steps").mkdir(parents=True)
            (work / "scripts/ci/background_build.py").write_bytes(BACKGROUND.read_bytes())
            helper = work / "scripts/ci/nightly-steps/app-fetch-chromium-engine.sh"
            helper.write_bytes((ROOT / "scripts/ci/nightly-steps/app-fetch-chromium-engine.sh").read_bytes())
            helper.chmod(0o755)
            for script in ("ensure-cef.sh", "ensure-remote-browser-host.sh"):
                stub = work / "scripts/cmux-next" / script
                status = 1 if script == failing else 0
                stub.write_text(
                    f'#!/bin/bash\necho "{script} $*" >> "$RUNNER_TEMP/calls"\n'
                    f'[[ "{script}" == ensure-cef.sh ]] && echo fetched\nexit {status}\n')
                stub.chmod(0o755)
            # The step seeds its job's CEF cache from the host root cef-cache-root.sh prints, then hands the
            # job root on through GITHUB_ENV: the real script, an empty home and no fleet cache.
            root_script = work / "scripts/cmux-next/cef-cache-root.sh"
            root_script.write_bytes((ROOT / "scripts/cmux-next/cef-cache-root.sh").read_bytes())
            root_script.chmod(0o755)
            env = {**os.environ, "RUNNER_TEMP": str(work / "temp"), "GITHUB_ENV": str(work / "github_env"),
                   "HOME": str(work / "home"), "CMUX_CEF_FLEET_CACHE_PARENT": str(work / "no-fleet-cache"),
                   "CMUX_CEF_RETRY_UNIT": "0", "CMUX_CEF_R2_ACCESS_KEY_ID": "fixture"}
            (work / "temp").mkdir()
            started = subprocess.run(["bash", "-e", "-c", self.step(CEF)["run"]], cwd=work, env=env,
                                     capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(started.returncode, 0, started.stderr)
            join = subprocess.run(["bash", "-e", "-c", self.step(CEF_JOIN)["run"]], cwd=work, env=env,
                                  capture_output=True, text=True, timeout=60)
            calls = (work / "temp/calls").read_text().splitlines() if (work / "temp/calls").exists() else []
            return join, calls

    def test_the_engine_join_succeeds_after_every_fetch_ran(self):
        join, calls = self.run_engine_fetch(failing=None)
        self.assertEqual(join.returncode, 0, join.stdout + join.stderr)
        self.assertEqual(calls, ["ensure-cef.sh --optional", "ensure-cef.sh --optional --arch x86_64",
                                 "ensure-remote-browser-host.sh --optional"])

    def test_a_failed_fetch_fails_the_join(self):
        # ensure-cef.sh exits 1 only when the store is unusable; the host script on a digest mismatch.
        for failing in ("ensure-cef.sh", "ensure-remote-browser-host.sh"):
            with self.subTest(failing=failing):
                join, _ = self.run_engine_fetch(failing=failing)
                self.assertNotEqual(join.returncode, 0, join.stdout + join.stderr)

    def test_chief_and_iphone_host_build_in_the_background_and_xcodebuild_never_sees_them(self):
        for name, script, env in ((CHIEF, "build-optchat-chief.sh", "OPTCHAT_CHIEF"),
                                  (MOBILE, "build-mobile-host.sh", "MOBILE_HOST")):
            with self.subTest(name=name):
                step = self.step(name)
                self.assertIn("inputs.nightly_next_unsigned_run == ''", step["if"])
                # Documentation can name a helper without executing it.
                run = "\n".join(line for line in step["run"].splitlines()
                                if not line.lstrip().startswith("#"))
                self.assertIn("background_build.py start", run)
                before, command = run.split("background_build.py start", 1)
                start_line = command.split("\n", 2)[1]
                if '"${build[@]}"' in start_line:
                    self.assertTrue(any(line.lstrip().startswith("build=(") and script in line
                                        for line in before.splitlines()),
                                    "the build array carries the build script")
                else:
                    self.assertIn(script, start_line, "the build script runs only inside the start command")
                self.assertEqual(run.count(script), 1)
                # Set for xcodebuild, these would make its phase require a binary still building.
                self.assertNotIn(f"CMUX_NEXT_{env}_BIN=", run.replace(f"CMUX_NEXT_{env}_PENDING_BIN=", ""))
                self.assertNotIn(f"CMUX_NEXT_REQUIRE_{env}", run)
        self.assertNotIn("CMUX_NEXT_OPTCHAT_CHIEF_BIN", self.step(RELEASE)["run"])

    def test_acpmux_build_starts_before_setup_and_joins_before_release(self):
        self.assertLess(self.index(ACPMUX_START), self.index(CHIEF))
        self.assertLess(self.index(ACPMUX_START), self.index(WEB_BUILD))
        self.assertLess(self.index(ACPMUX_START), self.index(ACPMUX_JOIN))
        self.assertEqual(self.step(ACPMUX_START)["if"], self.step(ACPMUX_JOIN)["if"])
        self.assertIn("app-build-in-tree-acpmux.sh start", self.step(ACPMUX_START)["run"])
        self.assertIn("app-build-in-tree-acpmux.sh join", self.step(ACPMUX_JOIN)["run"])
        script = (ROOT / "scripts/ci/nightly-steps/app-build-in-tree-acpmux.sh").read_text()
        self.assertIn('background_build.py start --state "$state" acpmux', script)
        self.assertIn('background_build.py join --state "$state" acpmux', script)

    def test_fast_tui_build_starts_before_swift_setup_and_joins_before_bundling(self):
        self.assertLess(self.index(FAST_TUI_START), self.index("Cache Swift packages"))
        self.assertLess(self.index(FAST_TUI_START), self.index(WEB_BUILD))
        self.assertLess(self.index(FAST_TUI_START), self.index(RELEASE))
        self.assertLess(self.index(RELEASE), self.index(FAST_TUI_JOIN))
        self.assertLess(self.index(FAST_TUI_JOIN), self.index(FAST_TUI_BUNDLE))
        self.assertEqual(self.step(FAST_TUI_START)["if"], self.step(FAST_TUI_JOIN)["if"])
        self.assertIn("app-build-fast-cmux-tui.sh start", self.step(FAST_TUI_START)["run"])
        self.assertIn("app-build-fast-cmux-tui.sh join", self.step(FAST_TUI_JOIN)["run"])
        script = (ROOT / "scripts/ci/nightly-steps/app-build-fast-cmux-tui.sh").read_text()
        self.assertIn('background_build.py start --state "$state" fast-cmux-tui', script)
        self.assertIn('background_build.py join --state "$state" fast-cmux-tui', script)
        self.assertIn('target_dir="$state/fast-cmux-tui-target"', script)
        self.assertIn('export CARGO_TARGET_DIR="$target_dir" CMUX_TUI_FAST_TARGET_DIR="$target_dir"', script)
        self.assertIn('binary="$target_dir/aarch64-apple-darwin/release/cmux-tui"', script)
        self.assertIn("-p cmux-tui --bin cmux-tui --bin cmux-tui-host -p cmux-holder --bin cmux-holder", script)
        self.assertIn('screen_detect_target_dir="$target_dir-screen-detection"', script)
        self.assertIn('wait "$screen_detect_pid"', script)

    def test_fast_tui_bundle_records_the_local_build_commit(self):
        bundle = self.step(FAST_TUI_BUNDLE)
        self.assertEqual(bundle["env"]["CMUX_TUI_BUILD_COMMIT"],
                         "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}")
        run = (ROOT / "scripts/ci/nightly-steps/app-bundle-fast-cmux-tui-client.sh").read_text()
        self.assertIn('target_dir="${CMUX_TUI_FAST_TARGET_DIR:-$GITHUB_WORKSPACE/cmux-tui/target}"', run)
        self.assertIn('local_client="$target_dir/aarch64-apple-darwin/release/cmux-tui"', run)
        self.assertIn("write-cmux-tui-version.sh", run)

    def test_helpers_are_joined_and_bundled_right_after_the_release_build(self):
        # Only the golden shadow may sit between them: a measurement (continue-on-error) that compares the
        # unbundled app, so it runs before the bundle step.
        between = self.app["steps"][self.index(RELEASE) + 1:self.index(BUNDLE)]
        self.assertIn([s.get("id") for s in between], ([], [GOLDEN_SHADOW]))
        for shadow in between:
            self.assertIs(shadow.get("continue-on-error"), True)
        run = self.step(BUNDLE)["run"]
        for helper, script, require in (("optchat-chief", "bundle-optchat-chief.sh", "CMUX_NEXT_REQUIRE_OPTCHAT_CHIEF=1"),
                                        ("mobile-host", "bundle-mobile-host.sh", "CMUX_NEXT_REQUIRE_MOBILE_HOST=1"),
                                        ("screen-sharing-helper", "bundle-screen-sharing-helper.sh",
                                         "CMUX_NEXT_REQUIRE_SCREEN_HELPER=1")):
            self.assertIn(f"background_build.py join --state \"$state\" {helper}", run)
            self.assertLess(run.index(f"join --state \"$state\" {helper}"), run.index(script))
            self.assertIn(require, run)
        self.assertIn("UNLOCALIZED_RESOURCES_FOLDER_PATH=cmux.app/Contents/Resources", run)

    def test_notices_replace_the_bundled_copy_before_the_app_leaves_the_job(self):
        self.assertLess(self.index(RELEASE), self.index(NOTICES_DOWNLOAD))
        self.assertEqual(self.index(NOTICES_DOWNLOAD) + 1, self.index(NOTICES))
        for later in ("Strip unsigned nightly app before transfer", "Archive unsigned nightly app"):
            self.assertLess(self.index(NOTICES), self.index(later))
            self.assertLess(self.index(BUNDLE), self.index(later))
        run = self.step(NOTICES)["run"]
        self.assertIn("nightly_inputs.py install-notices", run)
        self.assertIn("generate-third-party-notices.sh --tui-source tree", run)
        self.assertIn("nightly_inputs.py bundle-notices build-universal/Build/Products/Release/cmux.app", run)

    def test_a_failed_or_cancelled_job_stops_the_background_builds(self):
        step = self.app["steps"][-1]
        self.assertEqual(step["name"], STOP)
        self.assertTrue(step["if"].startswith("always()"))
        self.assertIn("background_build.py stop", step["run"])


def background(*args, **kwargs):
    return subprocess.run([sys.executable, str(BACKGROUND), *args], capture_output=True, text=True, **kwargs)


class BackgroundBuildTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.state = Path(self.tmp.name) / "state"
        self.addCleanup(background, "stop", "--state", str(self.state))

    def start(self, name, script):
        result = background("start", "--state", str(self.state), name, "--", "sh", "-c", script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def test_join_waits_for_the_build_and_prints_its_log(self):
        began = time.monotonic()
        self.start("chief", "sleep 1; echo built the chief")
        self.assertLess(time.monotonic() - began, 1, "start must not wait for the build")
        result = background("join", "--state", str(self.state), "chief")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertGreaterEqual(time.monotonic() - began, 1)
        self.assertIn("built the chief", result.stdout)

    def test_a_failed_build_fails_the_join(self):
        self.start("mobile", "echo cargo failed >&2; exit 3")
        result = background("join", "--state", str(self.state), "mobile")
        self.assertEqual(result.returncode, 1)
        self.assertIn("cargo failed", result.stdout)
        self.assertIn("status 3", result.stdout)

    def test_a_build_that_never_started_fails_the_join(self):
        result = background("join", "--state", str(self.state), "chief")
        self.assertEqual(result.returncode, 1)
        self.assertIn("never started", result.stdout)
        self.assertNotIn("::error::", result.stdout)

    def test_if_started_skips_unstarted_build_and_still_fails_started_failure(self):
        for flag in ("--if-started", "--allow-missing"):
            with self.subTest(flag=flag):
                skipped = background("join", "--state", str(self.state), "size-budget", flag)
                self.assertEqual(skipped.returncode, 0, skipped.stdout + skipped.stderr)
                self.assertIn("never started", skipped.stdout)
                self.assertNotIn("::error::", skipped.stdout)

        self.start("ok-job", "echo budget ok")
        ok = background("join", "--state", str(self.state), "ok-job", "--if-started")
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        self.assertIn("budget ok", ok.stdout)

        self.start("bad-job", "echo budget failed >&2; exit 3")
        bad = background("join", "--state", str(self.state), "bad-job", "--if-started")
        self.assertEqual(bad.returncode, 1)
        self.assertIn("budget failed", bad.stdout)
        self.assertIn("status 3", bad.stdout)
        self.assertIn("::error::", bad.stdout)

    def test_a_join_times_out(self):
        self.start("chief", "sleep 30")
        result = background("join", "--state", str(self.state), "chief", "--timeout", "1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("did not finish within 1 s", result.stdout)

    def test_stop_kills_a_running_build_and_its_join_fails(self):
        self.start("chief", "sleep 30 & wait")
        began = time.monotonic()
        self.assertEqual(background("stop", "--state", str(self.state)).returncode, 0)
        result = background("join", "--state", str(self.state), "chief", "--timeout", "10")
        self.assertLess(time.monotonic() - began, 10)
        self.assertEqual(result.returncode, 1)
        self.assertIn("without a status", result.stdout)

    def test_stop_leaves_a_finished_build_alone(self):
        self.start("chief", "true")
        self.assertEqual(background("join", "--state", str(self.state), "chief").returncode, 0)
        self.assertNotIn("sent", background("stop", "--state", str(self.state)).stdout)

    def test_a_name_starts_once(self):
        self.start("chief", "true")
        again = background("start", "--state", str(self.state), "chief", "--", "true")
        self.assertEqual(again.returncode, 2)


def git(root, *args):
    subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True)


class NightlyInputsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "repo"
        (self.root / "scripts/cmux-next").mkdir(parents=True)
        (self.root / "THIRD_PARTY_LICENSES.md").write_text("committed notices\n")
        key = self.root / "scripts/cmux-next/web-bundle-key.py"
        key.write_text("import os\nprint(os.environ.get('FAKE_KEY', 'key-a'))\n")
        builder = self.root / "scripts/cmux-next/build-web-bundles.sh"
        builder.write_text('#!/bin/sh\nset -eu\n[ "$1" = --from ] && find "$2" -type f | sort > "$(dirname "$0")/installed.txt"\n')
        builder.chmod(0o755)
        for relative in nightly_inputs.WEB_OUTPUTS:
            path = self.root / relative
            if relative.endswith((".js", ".html")):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(f"{relative}\n")
            else:
                path.mkdir(parents=True)
                (path / "index.html").write_text(f"{relative}\n")
        git(self.root, "init", "-q")
        git(self.root, "add", "-A")
        git(self.root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "fixture")
        self.addCleanup(setattr, nightly_inputs, "ROOT", nightly_inputs.ROOT)
        nightly_inputs.ROOT = self.root
        self.handoff = Path(self.tmp.name) / "handoff"

    def test_web_bundles_round_trip_when_the_source_key_matches(self):
        nightly_inputs.pack_web(self.handoff, "key-a")
        nightly_inputs.install_web(self.handoff)
        installed = (self.root / "scripts/cmux-next/installed.txt").read_text()
        self.assertEqual(installed.count("\n"), len(nightly_inputs.WEB_OUTPUTS))

    def test_the_hand_off_carries_every_path_build_web_bundles_from_requires(self):
        script = (ROOT / "scripts/cmux-next/build-web-bundles.sh").read_text()
        names = dict(re.findall(r'^([A-Z]+)="([^"$]+)"$', script, re.M))
        loop = re.search(r'^  for path in (.+); do\n    \[ -e "\$FROM_ROOT/\$path" \]', script, re.M)
        self.assertIsNotNone(loop, "build-web-bundles.sh --from's required-path loop moved")
        required = set()
        for word in loop.group(1).split():
            match = re.fullmatch(r'"\$([A-Z]+)(/[^"]*)?"', word)
            self.assertIsNotNone(match, word)
            required.add(names[match.group(1)] + (match.group(2) or ""))
        self.assertEqual(required, set(nightly_inputs.WEB_OUTPUTS))

    def test_web_bundles_of_another_source_key_are_not_used(self):
        nightly_inputs.pack_web(self.handoff, "key-b")
        with self.assertRaises(nightly_inputs.NotUsable):
            nightly_inputs.install_web(self.handoff)

    def test_a_changed_archive_is_not_used(self):
        nightly_inputs.pack_web(self.handoff, "key-a")
        with (self.handoff / nightly_inputs.WEB_TAR).open("ab") as archive:
            archive.write(b"\0" * 512)
        with self.assertRaises(nightly_inputs.NotUsable):
            nightly_inputs.install_web(self.handoff)

    def test_an_archive_member_outside_the_outputs_is_refused(self):
        self.handoff.mkdir()
        evil = Path(self.tmp.name) / "evil"
        evil.write_text("x")
        with tarfile.open(self.handoff / nightly_inputs.WEB_TAR, "w") as archive:
            archive.add(evil, arcname="Resources/markdown-viewer/webviews-app/../../../escape")
        digest = hashlib.sha256((self.handoff / nightly_inputs.WEB_TAR).read_bytes()).hexdigest()
        (self.handoff / nightly_inputs.WEB_RECORD).write_text(json.dumps({"source_key": "key-a", "sha256": digest}))
        with self.assertRaises(nightly_inputs.NotUsable):
            nightly_inputs.install_web(self.handoff)
        self.assertFalse((self.root.parent / "escape").exists())

    def test_no_hand_off_exits_3_so_the_step_builds_here(self):
        result = subprocess.run([sys.executable, str(INPUTS), "install-web", str(self.handoff)],
                                capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        result = subprocess.run([sys.executable, str(INPUTS), "install-notices", str(self.handoff)],
                                capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)

    def test_notices_are_taken_only_from_this_commit(self):
        (self.root / "THIRD_PARTY_LICENSES.md").write_text("tree notices\n")
        nightly_inputs.pack_notices(self.handoff)
        git(self.root, "checkout", "-q", "--", "THIRD_PARTY_LICENSES.md")
        nightly_inputs.install_notices(self.handoff)
        self.assertEqual((self.root / "THIRD_PARTY_LICENSES.md").read_text(), "tree notices\n")
        git(self.root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam", "next")
        with self.assertRaises(nightly_inputs.NotUsable):
            nightly_inputs.install_notices(self.handoff)

    def test_bundle_notices_replaces_only_the_committed_copy(self):
        app = Path(self.tmp.name) / "cmux.app"
        bundled = app / nightly_inputs.APP_NOTICES
        bundled.parent.mkdir(parents=True)
        bundled.write_text("committed notices\n")
        os.chmod(bundled, 0o600)
        (self.root / "THIRD_PARTY_LICENSES.md").write_text("tree notices\n")
        nightly_inputs.bundle_notices(app)
        self.assertEqual(bundled.read_text(), "tree notices\n")
        self.assertEqual(bundled.stat().st_mode & 0o777, 0o644)
        with self.assertRaises(SystemExit):
            nightly_inputs.bundle_notices(app)

    def test_pack_web_streams_hash_and_install_web_overlaps_record_with_source_key(self):
        from unittest import mock

        nightly_inputs.pack_web(self.handoff, "key-stream")
        rec = json.loads((self.handoff / nightly_inputs.WEB_RECORD).read_text())
        self.assertEqual(rec["sha256"], nightly_inputs.sha256(self.handoff / nightly_inputs.WEB_TAR))

        barrier = threading.Barrier(2)
        real_read_record = nightly_inputs.read_record
        real_run = nightly_inputs.subprocess.run

        def synced_read_record(*args, **kwargs):
            barrier.wait(timeout=5.0)
            return real_read_record(*args, **kwargs)

        def synced_run(argv, *args, **kwargs):
            if any("web-bundle-key.py" in str(a) for a in argv):
                barrier.wait(timeout=5.0)
                return mock.Mock(stdout="key-stream\n", returncode=0)
            return real_run(argv, *args, **kwargs)

        with mock.patch.object(nightly_inputs, "read_record", side_effect=synced_read_record), \
                mock.patch.object(nightly_inputs.subprocess, "run", side_effect=synced_run):
            nightly_inputs.install_web(self.handoff)


FALLBACK = ROOT / "scripts/ci/nightly-steps/mobile-host-fallback.sh"


class MobileHostFallbackTests(unittest.TestCase):
    """An iOS change that breaks cmux-mobile-host must not stop the Mac NIGHTLY (Leo, 11-25: "build broke
    on an iOS change that left a field out of the phone link code are we able to decouple"; runs
    45551813915 and 45556730650)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.out = self.base / "out/cmux-mobile-host"

    def fallback(self, appcast):
        env = {**os.environ, "RUNNER_TEMP": str(self.base),
               "CMUX_MOBILE_HOST_FALLBACK_APPCAST": appcast}
        return subprocess.run(["bash", str(FALLBACK), "arm64", str(self.out)], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_no_published_dmg_fails(self):
        appcast = self.base / "appcast.xml"
        appcast.write_text("<rss><channel><item></item></channel></rss>")
        result = self.fallback(appcast.as_uri())
        self.assertEqual(result.returncode, 1)
        self.assertIn("no DMG", result.stderr)
        self.assertFalse(self.out.exists())

    def test_the_published_host_is_tried_only_after_this_macs_last_good_one(self):
        script = (ROOT / "scripts/ci/nightly-steps/app-bundle-chief-and-mobile-host.sh").read_text()
        self.assertLess(script.index("last-good-mobile-host.sh"), script.index("mobile-host-fallback.sh"))
        self.assertIn('[ "${NIGHTLY_COMPONENT_GATES:-}" != block ] || exit 1', script)

def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(priority_classes=(), serial_methods=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    all_work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                all_work.append((obj.__name__, method))
    serial_set = set(serial_methods)
    unknown = serial_set - set(all_work)
    if unknown:
        raise ValueError(f"unknown serial_methods: {sorted(unknown)}")
    work = [item for item in all_work if item not in serial_set]
    serial_work = sorted(item for item in all_work if item in serial_set)
    prio = set(priority_classes)
    work.sort(key=lambda item: (0 if item[0] in prio else 1, item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    for item in serial_work:
        ran, fails, errs, sk, xf, xp = _run_one_parallel_test(item)
        total_run += ran
        all_failures.extend(fails)
        all_errors.extend(errs)
        total_skipped += sk
        total_xfail += xf
        total_xpass += xp

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_NIGHTLY_HELPERS_BESIDE_RELEASE_BUILD_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('BackgroundBuildTests', 'NightlyInputsTests'), (('BackgroundBuildTests', 'test_join_waits_for_the_build_and_prints_its_log'),)))
    unittest.main()
