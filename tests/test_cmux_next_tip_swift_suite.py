#!/usr/bin/env python3
"""A tip_swift_suite dispatch of cmux-next.yml runs the whole Swift suite on the feat-cmux-next tip.

A feat-cmux-next push skips swift-test (push CI is the app build only), so a Swift suite red on
the base stayed invisible: on 2026-10-21 the CmuxNextAppTests run had ended mid-way with status 0
for over a day before anyone looked. main's cmux-next-tip-swift-suite-dispatch.yml asks for this
mode every few hours; its run is the base verdict scripts/ci/base_red_excuse.py compares a pull
request's swift-test red with.
"""
from __future__ import annotations

import multiprocessing
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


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


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class TipSwiftSuite(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is TipSwiftSuite:
            _ensure_fork_pool()

    @_fork_case("TipSwiftSuite")
    def test_the_dispatch_input_exists_and_names_the_run(self):
        self.assertRegex(WORKFLOW, r"\n      tip_swift_suite:\n(?:        .*\n)*?        type: boolean\n")
        self.assertIn("format('cmux-next tip Swift suite · {0}', github.sha)", WORKFLOW)

    @_fork_case("TipSwiftSuite")
    def test_it_routes_only_the_whole_swift_suite(self):
        outputs = dict(re.findall(r"echo '(\w+)=([^']*)'", tip_branch()))
        self.assertEqual(outputs.get("swift"), "true")
        self.assertEqual(outputs.get("swift_targets"), "all")
        self.assertEqual(outputs.get("swift_filter"), "")
        # macos lets the Mac placement run; every other tier stays off.
        self.assertEqual(outputs.get("macos"), "true")
        for tier in ("native", "scheme", "generated", "daemon", "full", "swift_canary", "cmuxnext_swift"):
            self.assertEqual(outputs.get(tier), "false", tier)

    @_fork_case("TipSwiftSuite")
    def test_it_runs_only_on_feat_cmux_next(self):
        self.assertIn('[[ "$GITHUB_REF" == refs/heads/feat-cmux-next ]]', tip_branch())

    @_fork_case("TipSwiftSuite")
    def test_swift_test_is_not_skipped_for_it(self):
        condition = re.search(r"^    if: (.*)$", job("swift-test"), re.MULTILINE).group(1)
        self.assertNotIn("tip_swift_suite", condition)
        self.assertIn("github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next'", condition)

    @_fork_case("TipSwiftSuite")
    def test_dedicated_swift_steps_name_existing_suites(self):
        # Literal swift test filters and swift test list ID patterns point to
        # suites in the package. Deleting a suite must retire its CI step too.
        filters = re.findall(r"--filter ([A-Za-z_]\w*Tests)(?=\s|$)|\\\.([A-Za-z_]\w*Tests)/", job("swift-test"))
        sources = subprocess.check_output(
            ["git", "ls-files", "-z", "--", "Packages/macOS/CmuxNext/Tests"], cwd=ROOT, text=True,
        ).split("\0")
        suites = {Path(path).stem for path in sources if path.endswith(".swift")}
        scheduled = {direct or listed for direct, listed in filters}
        self.assertIn("CommitBoundaryAppKitTests", scheduled)
        self.assertEqual(sorted(scheduled - suites), [], "retire the CI steps for removed Swift suites")

    @_fork_case("TipSwiftSuite")
    def test_swift_tip_dispatches_serialize_by_head_without_cancelling_the_active_run(self):
        concurrency = _safe_load_yaml(WORKFLOW)["concurrency"]
        self.assertIn("inputs.tip_swift_suite == true && format('cmux-next-tip-swift-{0}', github.sha)",
                      concurrency["group"])
        self.assertIn("github.ref != 'refs/heads/feat-cmux-next'", concurrency["cancel-in-progress"])

    @_fork_case("TipSwiftSuite")
    def test_only_first_attempts_read_prior_verdicts_before_placement(self):
        jobs = _safe_load_yaml(WORKFLOW)["jobs"]
        admit, head = jobs["push-head-preflight"]["steps"]
        self.assertIn("github.run_attempt == 1", admit["if"])
        self.assertEqual(head["env"]["SWIFT_TIP_COVERED"], "${{ steps.tip-swift-admission.outputs.covered }}")
        self.assertIn('if [[ "$SWIFT_TIP_COVERED" == true ]]; then\n  current=false', head["run"])
        for name in ("macos-placement", "swift-test", "swift-test-fleet"):
            self.assertIn("needs.push-head-preflight.outputs.current == 'true'", jobs[name]["if"])

    @unittest.skipUnless(shutil.which("node"), "node is not installed")
    @_fork_case("TipSwiftSuite")
    def test_admission_requires_an_exact_head_swift_verdict(self):
        steps = _safe_load_yaml(WORKFLOW)["jobs"]["push-head-preflight"]["steps"]
        body = steps[0]["with"]["script"]
        harness = r"""
const [body, name, status, conclusion, step, matching] = process.argv.slice(1);
const context = {repo: {owner: 'manaflow-ai', repo: 'cmux'}, sha: 'a'.repeat(40), runId: 2};
const core = {setOutput: (key, value) => console.log(key, value), notice: () => {}, warning: () => {}};
const actions = {
  listWorkflowRuns: async ({head_sha}) => {
    if (head_sha !== context.sha) throw Error('wrong head');
    return {data: {workflow_runs: [{
      id: matching === 'self' ? 2 : 1,
      head_sha: matching === 'other' ? 'b'.repeat(40) : context.sha,
      display_title: 'cmux-next tip Swift suite · ' + context.sha,
    }]}};
  },
  listJobsForWorkflowRun: async () => ({
    data: {jobs: [{name, status, conclusion, steps: [{name: step, conclusion}]}]},
  }),
};
const fn = new (Object.getPrototypeOf(async function () {}).constructor)('github', 'context', 'core', body);
fn({rest: {actions}}, context, core).catch(error => { console.error(error); process.exitCode = 1; });
"""
        direct = "cmux-next swift test"
        fleet = "cmux-next swift test (build fleet)"
        for name, status, conclusion, step, matching, covered in (
            (direct, "completed", "success", "", "same", True),
            (direct, "completed", "failure", "Run package tests", "same", True),
            (direct, "completed", "failure", "Checkout", "same", False),
            (direct, "completed", "cancelled", "Run package tests", "same", False),
            (direct, "in_progress", "success", "", "same", False),
            (direct, "completed", "success", "", "other", False),
            (direct, "completed", "success", "", "self", False),
            (fleet, "completed", "success", "Record Swift fleet verdict", "same", True),
            (fleet, "completed", "success", "Checkout", "same", False),
        ):
            with self.subTest(name=name, conclusion=conclusion, step=step, matching=matching):
                got = subprocess.run(["node", "-e", harness, body, name, status, conclusion, step, matching],
                                     capture_output=True, text=True, check=True, timeout=10)
                self.assertEqual(got.stdout.strip(), "covered true" if covered else "")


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

    @classmethod
    def setUpClass(cls):
        if cls is TipSwiftSuitePriority:
            _ensure_fork_pool()


    SUITES = "InTreePageWindowPlacementTests,NewTabSparePressureTests,RelaunchBeforeHomeEnsuredTests"

    @_fork_case("TipSwiftSuitePriority")
    def test_the_input_reaches_the_route_step(self):
        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next.yml").read_text())
        inputs = workflow[True]["workflow_dispatch"]["inputs"]  # PyYAML reads the `on:` key as True
        self.assertEqual(inputs["tip_priority_suites"].get("default"), "")
        self.assertNotIn("type", inputs["tip_priority_suites"])  # a string
        step = next(s for s in workflow["jobs"]["path_route"]["steps"] if s.get("id") == "route")
        self.assertEqual(step["env"]["TIP_PRIORITY_SUITES"], "${{ inputs.tip_priority_suites }}")
        # swift-test and its fleet step read the route's filter.
        self.assertEqual(workflow["jobs"]["path_route"]["outputs"]["swift_priority_filter"],
                         "${{ steps.route.outputs.swift_priority_filter }}")

    @_fork_case("TipSwiftSuitePriority")
    def test_the_named_suites_run_first(self):
        outputs, summary, _ = classify_tip_dispatch(TIP_PRIORITY_SUITES=self.SUITES)
        self.assertEqual(outputs["swift_priority_filter"],
                         r"[./](InTreePageWindowPlacementTests|NewTabSparePressureTests|RelaunchBeforeHomeEnsuredTests)[./]")
        self.assertEqual(outputs["swift_targets"], "all")
        self.assertEqual(outputs["swift_filter"], "")
        self.assertIn("NewTabSparePressureTests", summary)

    @_fork_case("TipSwiftSuitePriority")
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

    @_fork_case("TipSwiftSuitePriority")
    def test_own_step_suites_never_go_first(self):
        # The broad pass (swift-test-package-tests.sh) skips these, and the swift-test job runs them after it in
        # steps of their own (cmux-next.yml, swift-test-fleet-step.sh); in the priority pass they would share one
        # process with the other suites.
        own = "BranchStateResourcesTests,CLISurfaceParityTests,CommitBoundaryAppKitTests"
        outputs, summary, _ = classify_tip_dispatch(TIP_PRIORITY_SUITES=own + ",NewTabSparePressureTests")
        self.assertEqual(outputs["swift_priority_filter"], "[./](NewTabSparePressureTests)[./]")
        self.assertIn("verdict: NewTabSparePressureTests\n", summary)
        outputs, summary, _ = classify_tip_dispatch(TIP_PRIORITY_SUITES=own)
        self.assertEqual(outputs["swift_priority_filter"], "", "only own-step suites: no priority pass")
        self.assertNotIn("first, the suites changed", summary)

    @_fork_case("TipSwiftSuitePriority")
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
        # 40 short ones fit whole.
        short = [f"S{i}Tests" for i in range(40)]
        outputs, _, stdout = classify_tip_dispatch(TIP_PRIORITY_SUITES=",".join(short))
        self.assertEqual(outputs["swift_priority_filter"], "[./](" + "|".join(short) + ")[./]")
        self.assertNotIn("cut::", stdout)

    @_fork_case("TipSwiftSuitePriority")
    def test_the_limit_is_exactly_1024_bytes(self):
        # 40 names whose filter is exactly 1024 bytes: 10 for the brackets, 39 bars and 975 of names.
        names = [f"S{i:02d}".ljust(24 if i < 25 else 25, "x") for i in range(40)]
        self.assertEqual(len("[./](" + "|".join(names) + ")[./]"), 1024)
        outputs, _, stdout = classify_tip_dispatch(TIP_PRIORITY_SUITES=",".join(names))
        self.assertEqual(outputs["swift_priority_filter"], "[./](" + "|".join(names) + ")[./]", "1024 bytes fit")
        self.assertNotIn("cut::", stdout)
        # One byte more and the last name is left out.
        longer = names[:-1] + [names[-1] + "x"]
        outputs, _, stdout = classify_tip_dispatch(TIP_PRIORITY_SUITES=",".join(longer))
        self.assertEqual(outputs["swift_priority_filter"], "[./](" + "|".join(names[:-1]) + ")[./]", "1025 bytes do not")
        self.assertIn("::warning title=tip_priority_suites cut::1 suite(s) left out", stdout)
        # A single name is held to the same 1024 bytes, with no bar to count.
        alone = "S" * 1014
        outputs, _, _ = classify_tip_dispatch(TIP_PRIORITY_SUITES=alone)
        self.assertEqual(len(outputs["swift_priority_filter"]), 1024)
        outputs, _, stdout = classify_tip_dispatch(TIP_PRIORITY_SUITES=alone + "S")
        self.assertEqual(outputs["swift_priority_filter"], "")
        self.assertIn("cut::1 suite(s)", stdout)

    @_fork_case("TipSwiftSuitePriority")
    def test_the_ignored_warning_carries_no_workflow_command(self):
        _, _, stdout = classify_tip_dispatch(TIP_PRIORITY_SUITES="FooTests\n::error::injected")
        warning = [line for line in stdout.splitlines() if "tip_priority_suites ignored" in line]
        self.assertEqual(len(warning), 1)
        self.assertNotIn("::error", "\n".join(line for line in stdout.splitlines() if line not in warning))
        self.assertIn("FooTests???error??injected", warning[0])

    @_fork_case("TipSwiftSuitePriority")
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


def run_fleet_swift_tests(build_exit: int, broad_exit: int = 0) -> tuple[int, str, list[tuple[str, str]]]:
    """Run the fleet step through its gateway, replacing the commands that require a Mac."""
    steps = ROOT / "scripts/ci/cmux-next-steps"
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "scripts/ci").mkdir(parents=True)
        (root / "Packages/macOS/CmuxNext").mkdir(parents=True)
        (root / "cmux-tui").mkdir()
        subprocess.run(["git", "init", "-q"], cwd=root, check=True)
        (root / "scripts/ci/timeout.sh").write_text(
            'shift 2\n'
            'case "$*" in\n'
            '  "swift build --build-tests") exit "$BUILD_EXIT" ;;\n'
            '  *swift-test-find-the-main-thread-heavy-suites.sh*)\n'
            '    echo "CMUX_NEXT_MAIN_THREAD_HEAVY=HeavyTests" >> "$GITHUB_ENV" ;;\n'
            '  *swift-test-package-tests.sh*)\n'
            '    touch "$RUNNER_TEMP/cmux-next-spilled-shards.json"\n'
            '    exit "$BROAD_EXIT" ;;\n'
            'esac\n'
        )
        client = root / "fleet-client"
        client.write_text('#!/usr/bin/env bash\nexec bash "$FLEET_STEP"\n')
        client.chmod(0o755)
        output, summary = root / "output", root / "summary"
        done = subprocess.run(
            ["bash", str(steps / "swift-test-fleet-wait.sh")],
            cwd=root,
            env={
                "PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "GITHUB_OUTPUT": str(output),
                "GITHUB_STEP_SUMMARY": str(summary), "CMUX_CI_CLIENT": str(client), "REF": "f" * 40,
                "FLEET_STEP": str(steps / "swift-test-fleet-step.sh"), "SWIFT_TARGETS": "all",
                "BUILD_EXIT": str(build_exit), "BROAD_EXIT": str(broad_exit),
            },
            capture_output=True, text=True, timeout=15,
        )
        rows = re.findall(r"^- (.*): exit (\d+) \(\d+s\)$", summary.read_text(), re.MULTILINE)
        return done.returncode, output.read_text().strip(), rows


class FleetSwiftTestReceipt(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is FleetSwiftTestReceipt:
            _ensure_fork_pool()

    @_fork_case("FleetSwiftTestReceipt")
    def test_failed_build_stops_before_package_test_setup(self):
        status, verdict, rows = run_fleet_swift_tests(build_exit=47)
        self.assertEqual((status, verdict), (1, "verdict=fail"))
        self.assertEqual(rows, [
            ("Select Xcode", "0"),
            ("Test sidebar layout reducer", "0"),
            ("Script tests (bundle-server-helper)", "0"),
            ("Web bundles", "0"),
            ("Build package and tests", "47"),
        ])

    @_fork_case("FleetSwiftTestReceipt")
    def test_successful_build_runs_spilled_shards_even_if_the_broad_pass_fails(self):
        broad = "Run package tests (changed suites first, then selected targets)"
        for broad_exit, verdict in ((0, "pass"), (7, "fail")):
            with self.subTest(broad_exit=broad_exit):
                status, output, rows = run_fleet_swift_tests(build_exit=0, broad_exit=broad_exit)
                self.assertEqual((status, output), (int(broad_exit != 0), f"verdict={verdict}"))
                self.assertEqual(rows[4:9], [
                    ("Build package and tests", "0"),
                    ("Compile string catalogs into the resource bundles", "0"),
                    ("Find the main-thread-heavy suites", "0"),
                    (broad, str(broad_exit)),
                    ("Run package test shards the broad pass spilled", "0"),
                ])
                self.assertEqual(rows[-5:], [
                    ("Run the commit-boundary audit in its own process", "0"),
                    ("Run main-thread-heavy suites in their own process", "0"),
                    ("Run control package tests and callback regressions", "0"),
                    ("Run CLI parity tests", "0"),
                    ("Run state-resource regressions", "0"),
                ])


def tip_daemon_branch() -> str:
    route = job("path_route")
    match = re.search(r'elif \[\[ "\$EVENT_NAME" == workflow_dispatch && "\$TIP_DAEMON_SUITE" == true \]\]; then\n(.*?)\n          else\n',
                      route, re.DOTALL)
    assert match, "path_route has no tip_daemon_suite branch"
    return match.group(1)


class TipDaemonSuite(unittest.TestCase):
    """A feat-cmux-next push never runs daemon-test, so main's tip suite dispatcher asks for a
    tip_daemon_suite run: the base daemon-test verdict base_red_excuse.py compares with (#27692)."""

    @classmethod
    def setUpClass(cls):
        if cls is TipDaemonSuite:
            _ensure_fork_pool()


    @_fork_case("TipDaemonSuite")
    def test_the_dispatch_input_exists_and_names_the_tested_commit(self):
        self.assertRegex(WORKFLOW, r"\n      tip_daemon_suite:\n(?:        .*\n)*?        type: boolean\n")
        # A same-tree run tests inputs.same_tree_sha while github.sha is the tip by then.
        self.assertIn("format('cmux-next tip daemon suite · {0}', inputs.same_tree_sha || github.sha)", WORKFLOW)

    @_fork_case("TipDaemonSuite")
    def test_it_routes_only_the_daemon_tier(self):
        outputs = dict(re.findall(r"echo '(\w+)=([^']*)'", tip_daemon_branch()))
        self.assertEqual(outputs.get("daemon"), "true")
        self.assertEqual(outputs.get("macos"), "true")
        for tier in ("native", "scheme", "generated", "swift", "full", "swift_canary", "cmuxnext_swift"):
            self.assertEqual(outputs.get(tier), "false", tier)
        self.assertIn('[[ "$GITHUB_REF" == refs/heads/feat-cmux-next ]]', tip_daemon_branch())

    @_fork_case("TipDaemonSuite")
    def test_its_tree_wait_marker_is_a_tip_suite(self):
        route = job("path_route")
        self.assertIn("TIP_DAEMON_SUITE: ${{ inputs.tip_daemon_suite || false }}", route)
        self.assertIn('marker.update(tip_suite="daemon")', route)

    @_fork_case("TipDaemonSuite")
    def test_daemon_test_runs_for_a_dispatch_and_its_same_tree_run(self):
        condition = re.search(r"^    if: (.*)$", job("daemon-test"), re.MULTILINE).group(1)
        # Only a push's same-tree run is skipped; the tip suite's is origin dispatch.
        self.assertIn("inputs.same_tree_origin != 'push'", condition)
        self.assertNotIn("tip_daemon_suite", condition)


_FORK_CLASSES.update({"TipSwiftSuite": TipSwiftSuite, "TipSwiftSuitePriority": TipSwiftSuitePriority, "FleetSwiftTestReceipt": FleetSwiftTestReceipt, "TipDaemonSuite": TipDaemonSuite})


if __name__ == "__main__":
    unittest.main()
