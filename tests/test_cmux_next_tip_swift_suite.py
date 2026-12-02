#!/usr/bin/env python3
"""A tip_swift_suite dispatch of cmux-next.yml runs the whole Swift suite on the feat-cmux-next tip.

A feat-cmux-next push skips swift-test (push CI is the app build only), so a Swift suite red on
the base stayed invisible: on 2026-10-21 the CmuxNextAppTests run had ended mid-way with status 0
for over a day before anyone looked. main's cmux-next-tip-swift-suite-dispatch.yml asks for this
mode every few hours; its run is the base verdict scripts/ci/base_red_excuse.py compares a pull
request's swift-test red with.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from cmux_next_step_text import inline_steps  # noqa: E402

# Moved steps (scripts/ci/cmux-next-steps/) read as the inline blocks they were.
WORKFLOW = inline_steps((ROOT / ".github/workflows/cmux-next.yml").read_text())


def job(name: str) -> str:
    match = re.search(rf"^  {re.escape(name)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", WORKFLOW, re.MULTILINE | re.DOTALL)
    assert match, f"no {name} job"
    return match.group(1)


def tip_branch() -> str:
    route = job("path_route")
    # Up to the next branch: the tip daemon suite's elif, or the router's else.
    match = re.search(r'elif \[\[ "\$EVENT_NAME" == workflow_dispatch && "\$TIP_SWIFT_SUITE" == true \]\]; then\n(.*?)\n          el(?:se|if)\b',
                      route, re.DOTALL)
    assert match, "path_route has no tip_swift_suite branch"
    return match.group(1)


class TipSwiftSuite(unittest.TestCase):
    def test_the_dispatch_input_exists_and_names_the_run(self):
        self.assertRegex(WORKFLOW, r"\n      tip_swift_suite:\n(?:        .*\n)*?        type: boolean\n")
        self.assertIn("format('cmux-next tip Swift suite · {0}', github.sha)", WORKFLOW)

    def test_it_routes_only_the_whole_swift_suite(self):
        outputs = dict(re.findall(r"echo '(\w+)=([^']*)'", tip_branch()))
        self.assertEqual(outputs.get("swift"), "true")
        self.assertEqual(outputs.get("swift_targets"), "all")
        self.assertEqual(outputs.get("swift_filter"), "")
        # macos lets the Mac placement run; every other tier stays off.
        self.assertEqual(outputs.get("macos"), "true")
        for tier in ("native", "scheme", "generated", "daemon", "full", "swift_canary", "cmuxnext_swift"):
            self.assertEqual(outputs.get(tier), "false", tier)

    def test_it_runs_only_on_feat_cmux_next(self):
        self.assertIn('[[ "$GITHUB_REF" == refs/heads/feat-cmux-next ]]', tip_branch())

    def test_swift_test_is_not_skipped_for_it(self):
        condition = re.search(r"^    if: (.*)$", job("swift-test"), re.MULTILINE).group(1)
        self.assertNotIn("tip_swift_suite", condition)
        self.assertIn("github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next'", condition)

    def test_a_tip_run_is_never_cancelled_by_another_dispatch(self):
        group = re.search(r"^concurrency:\n(?:  #.*\n)*  group: (.*)$", WORKFLOW, re.MULTILINE).group(1)
        # Dispatches on feat-cmux-next get a group of their own run id.
        self.assertIn("github.ref != 'refs/heads/feat-cmux-next'", group)


CLASSIFY = ROOT / "scripts/ci/cmux-next-steps/classify-pull-request-paths.sh"


def classify_tip_dispatch(**env: str) -> tuple[dict, str, str]:
    """The path_route outputs, summary and stdout of a tip_swift_suite dispatch: the classifier run as the
    workflow's route step runs it (`bash -e`, from the checkout), with the step's env."""
    with tempfile.TemporaryDirectory() as tmp:
        out, summary = Path(tmp, "out"), Path(tmp, "summary")
        out.touch()
        summary.touch()
        base = {"PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "GITHUB_OUTPUT": str(out),
                "GITHUB_STEP_SUMMARY": str(summary), "GITHUB_REF": "refs/heads/feat-cmux-next", "GITHUB_SHA": "f" * 40,
                "EVENT_NAME": "workflow_dispatch", "DEV_DAILY": "false", "DEV_DAILY_SHA": "", "TIP_SWIFT_SUITE": "true",
                "TIP_DAEMON_SUITE": "false", "BASE_TIER": "false", "SAME_TREE_SHA": "", "FULL_DISPATCH": "false"}
        done = subprocess.run(["bash", "-e", str(CLASSIFY)], cwd=ROOT, env={**base, **env}, capture_output=True,
                              text=True, check=True)
        outputs: dict[str, str] = {}
        for line in out.read_text().splitlines():
            key, _, value = line.partition("=")
            outputs[key] = value  # a later line of an output wins, as in GITHUB_OUTPUT
        return outputs, summary.read_text(), done.stdout


class TipSwiftSuitePriority(unittest.TestCase):
    """main's dispatcher names the suites whose test files changed since the last tip verdict
    (tip_priority_suites), and they run first: on 2026-12-02 NewTabSparePressureTests (#72970),
    RelaunchBeforeHomeEnsuredTests (#72958) and InTreePageWindowPlacementTests (#72948) merged in the
    morning and ran in no tip suite by evening, its broad pass spilling the later shards each time."""

    SUITES = "InTreePageWindowPlacementTests,NewTabSparePressureTests,RelaunchBeforeHomeEnsuredTests"

    def test_the_input_reaches_the_route_step(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/cmux-next.yml").read_text())
        inputs = workflow[True]["workflow_dispatch"]["inputs"]  # PyYAML reads the `on:` key as True
        self.assertEqual(inputs["tip_priority_suites"].get("default"), "")
        self.assertNotIn("type", inputs["tip_priority_suites"])  # a string
        step = next(s for s in workflow["jobs"]["path_route"]["steps"] if s.get("id") == "route")
        self.assertEqual(step["env"]["TIP_PRIORITY_SUITES"], "${{ inputs.tip_priority_suites }}")
        # swift-test and its fleet step read the route's filter.
        self.assertEqual(workflow["jobs"]["path_route"]["outputs"]["swift_priority_filter"],
                         "${{ steps.route.outputs.swift_priority_filter }}")

    def test_the_named_suites_run_first(self):
        outputs, summary, _ = classify_tip_dispatch(TIP_PRIORITY_SUITES=self.SUITES)
        self.assertEqual(outputs["swift_priority_filter"],
                         r"[./](InTreePageWindowPlacementTests|NewTabSparePressureTests|RelaunchBeforeHomeEnsuredTests)[./]")
        self.assertEqual(outputs["swift_targets"], "all")
        self.assertEqual(outputs["swift_filter"], "")
        self.assertIn("NewTabSparePressureTests", summary)

    def test_the_filter_selects_only_those_suites(self):
        outputs, _, _ = classify_tip_dispatch(TIP_PRIORITY_SUITES=self.SUITES + ",PaneCommitMotionTests")
        pattern = re.compile(outputs["swift_priority_filter"])
        # A test's ID as `swift test list` prints it (TARGET.SUITE/test(), XCTest's TARGET.CLASS/testX), with the
        # source location Swift Testing may add when it matches a filter, and in an extension file of the suite.
        for test in ("CmuxNextAppTests.NewTabSparePressureTests/aMissedNormalEventRefills()",
                     "CmuxNextAppTests.NewTabSparePressureTests/aMissedNormalEventRefills()/NewTabSparePressureTests.swift:57:6",
                     "CmuxNextAppTests.InTreePageWindowPlacementTests/testAFellBackPageKeepsItsPanel",
                     "CmuxNextAppTests.PaneCommitMotionTests/aRideEnds()/PaneCommitMotionTests+RideEnds.swift:12:6"):
            self.assertTrue(pattern.search(test), test)
        for test in ("CmuxNextAppTests.NewTabSparePoolTests/aSpareIsParked()/NewTabSparePoolTests.swift:9:6",
                     "CmuxNextAppTests.SidebarRowTests/aRowDraws()",
                     "CmuxNextAppTests.OldNewTabSparePressureTests/x()",
                     "CmuxNextAppTests.NewTabSparePressureTestsTwo/x()"):
            self.assertIsNone(pattern.search(test), test)

    def test_own_step_suites_never_go_first(self):
        # swift-test-package-tests.sh runs these after the broad pass in steps of their own; in the priority pass
        # they would share one process with the other suites (CloudBringBackTests needs a fresh one per case).
        own = "BranchStateResourcesTests,CLISurfaceParityTests,CloudBringBackTests,CommitBoundaryAppKitTests"
        outputs, summary, _ = classify_tip_dispatch(TIP_PRIORITY_SUITES=own + ",NewTabSparePressureTests")
        self.assertEqual(outputs["swift_priority_filter"], "[./](NewTabSparePressureTests)[./]")
        self.assertIn("verdict: NewTabSparePressureTests\n", summary)
        outputs, summary, _ = classify_tip_dispatch(TIP_PRIORITY_SUITES=own)
        self.assertEqual(outputs["swift_priority_filter"], "", "only own-step suites: no priority pass")
        self.assertNotIn("first, the suites changed", summary)

    def test_the_filter_fits_the_fleet_steps_env_limit(self):
        # cmux-ci refuses a step env value over 1024 bytes (ciStepMaxEnvValue), and the tip suite can take the
        # fleet route: 40 long names are cut to fit, and the ones left out run in the broad pass.
        names = [f"CmuxNextLongSuiteName{i:02d}BehaviourTests" for i in range(40)]
        outputs, summary, stdout = classify_tip_dispatch(TIP_PRIORITY_SUITES=",".join(names))
        priority = outputs["swift_priority_filter"]
        self.assertLessEqual(len(priority.encode()), 1024)
        kept = priority[len("[./]("):-len(")[./]")].split("|")
        self.assertEqual(kept, names[:len(kept)], "the first names are kept, in order")
        self.assertGreater(len(kept), 20)
        self.assertIn(f"::warning title=tip_priority_suites cut::{40 - len(kept)} suite(s) left out", stdout)
        self.assertNotIn(names[-1], summary)
        # One that fits exactly is kept whole.
        short = [f"S{i}Tests" for i in range(40)]
        outputs, _, stdout = classify_tip_dispatch(TIP_PRIORITY_SUITES=",".join(short))
        self.assertEqual(outputs["swift_priority_filter"], "[./](" + "|".join(short) + ")[./]")
        self.assertNotIn("cut::", stdout)

    def test_the_ignored_warning_carries_no_workflow_command(self):
        _, _, stdout = classify_tip_dispatch(TIP_PRIORITY_SUITES="FooTests\n::error::injected")
        warning = [line for line in stdout.splitlines() if "tip_priority_suites ignored" in line]
        self.assertEqual(len(warning), 1)
        self.assertNotIn("::error", "\n".join(line for line in stdout.splitlines() if line not in warning))
        self.assertIn("FooTests???error??injected", warning[0])

    def test_no_names_or_bad_names_leave_the_plain_tip_suite(self):
        for value in ("", "Foo Tests", "Foo;rm -rf /", "A,", ",".join(f"S{i}Tests" for i in range(41))):
            outputs, summary, stdout = classify_tip_dispatch(TIP_PRIORITY_SUITES=value)
            self.assertEqual(outputs["swift_priority_filter"], "", value)
            self.assertEqual(outputs["swift"], "true", value)
            self.assertEqual(outputs["swift_targets"], "all", value)
            self.assertNotIn("first, the suites changed", summary, value)
            if value:
                self.assertIn("tip_priority_suites ignored", stdout, value)
        outputs, _, _ = classify_tip_dispatch(TIP_PRIORITY_SUITES=",".join(f"S{i}Tests" for i in range(40)))
        self.assertTrue(outputs["swift_priority_filter"].startswith("[./](S0Tests|"), "40 names still go first")
        # An old dispatcher sends no input at all: the env value is empty.
        outputs, _, _ = classify_tip_dispatch()
        self.assertEqual(outputs["swift_priority_filter"], "")


def tip_daemon_branch() -> str:
    route = job("path_route")
    match = re.search(r'elif \[\[ "\$EVENT_NAME" == workflow_dispatch && "\$TIP_DAEMON_SUITE" == true \]\]; then\n(.*?)\n          else\n',
                      route, re.DOTALL)
    assert match, "path_route has no tip_daemon_suite branch"
    return match.group(1)


class TipDaemonSuite(unittest.TestCase):
    """A feat-cmux-next push never runs daemon-test, so main's tip suite dispatcher asks for a
    tip_daemon_suite run: the base daemon-test verdict base_red_excuse.py compares with (#27692)."""

    def test_the_dispatch_input_exists_and_names_the_tested_commit(self):
        self.assertRegex(WORKFLOW, r"\n      tip_daemon_suite:\n(?:        .*\n)*?        type: boolean\n")
        # A same-tree run tests inputs.same_tree_sha while github.sha is the tip by then.
        self.assertIn("format('cmux-next tip daemon suite · {0}', inputs.same_tree_sha || github.sha)", WORKFLOW)

    def test_it_routes_only_the_daemon_tier(self):
        outputs = dict(re.findall(r"echo '(\w+)=([^']*)'", tip_daemon_branch()))
        self.assertEqual(outputs.get("daemon"), "true")
        self.assertEqual(outputs.get("macos"), "true")
        for tier in ("native", "scheme", "generated", "swift", "full", "swift_canary", "cmuxnext_swift"):
            self.assertEqual(outputs.get(tier), "false", tier)
        self.assertIn('[[ "$GITHUB_REF" == refs/heads/feat-cmux-next ]]', tip_daemon_branch())

    def test_its_tree_wait_marker_is_a_tip_suite(self):
        route = job("path_route")
        self.assertIn("TIP_DAEMON_SUITE: ${{ inputs.tip_daemon_suite || false }}", route)
        self.assertIn('marker.update(tip_suite="daemon")', route)

    def test_daemon_test_runs_for_a_dispatch_and_its_same_tree_run(self):
        condition = re.search(r"^    if: (.*)$", job("daemon-test"), re.MULTILINE).group(1)
        # Only a push's same-tree run is skipped; the tip suite's is origin dispatch.
        self.assertIn("inputs.same_tree_origin != 'push'", condition)
        self.assertNotIn("tip_daemon_suite", condition)


if __name__ == "__main__":
    unittest.main()
