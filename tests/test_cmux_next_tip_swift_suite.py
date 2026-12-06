#!/usr/bin/env python3
"""A tip_swift_suite dispatch of cmux-next.yml runs the whole Swift suite on the feat-cmux-next tip.

A feat-cmux-next push skips swift-test (push CI is the app build only), so a Swift suite red on
the base stayed invisible: on 2026-10-21 the CmuxNextAppTests run had ended mid-way with status 0
for over a day before anyone looked. main's cmux-next-tip-swift-suite-dispatch.yml asks for this
mode every few hours; its run is the base verdict scripts/ci/base_red_excuse.py compares a pull
request's swift-test red with.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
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

    def test_swift_tip_dispatches_serialize_by_head_without_cancelling_the_active_run(self):
        concurrency = yaml.safe_load(WORKFLOW)["concurrency"]
        self.assertIn("inputs.tip_swift_suite == true && format('cmux-next-tip-swift-{0}', github.sha)",
                      concurrency["group"])
        self.assertIn("github.ref != 'refs/heads/feat-cmux-next'", concurrency["cancel-in-progress"])

    def test_only_first_attempts_read_prior_verdicts_before_placement(self):
        jobs = yaml.safe_load(WORKFLOW)["jobs"]
        admit, head = jobs["push-head-preflight"]["steps"]
        self.assertIn("github.run_attempt == 1", admit["if"])
        self.assertEqual(head["env"]["SWIFT_TIP_COVERED"], "${{ steps.tip-swift-admission.outputs.covered }}")
        self.assertIn('if [[ "$SWIFT_TIP_COVERED" == true ]]; then\n  current=false', head["run"])
        for name in ("macos-placement", "swift-test", "swift-test-fleet"):
            self.assertIn("needs.push-head-preflight.outputs.current == 'true'", jobs[name]["if"])

    @unittest.skipUnless(shutil.which("node"), "node is not installed")
    def test_admission_requires_an_exact_head_swift_verdict(self):
        steps = yaml.safe_load(WORKFLOW)["jobs"]["push-head-preflight"]["steps"]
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
        # The broad pass (swift-test-package-tests.sh) skips these, and the swift-test job runs them after it in
        # steps of their own (cmux-next.yml, swift-test-fleet-step.sh); in the priority pass they would share one
        # process with the other suites (swift-test-cloud-bring-back.sh gives each CloudBringBack case its own).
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
        # 40 short ones fit whole.
        short = [f"S{i}Tests" for i in range(40)]
        outputs, _, stdout = classify_tip_dispatch(TIP_PRIORITY_SUITES=",".join(short))
        self.assertEqual(outputs["swift_priority_filter"], "[./](" + "|".join(short) + ")[./]")
        self.assertNotIn("cut::", stdout)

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


BRING_BACK = ROOT / "scripts/ci/cmux-next-steps/swift-test-cloud-bring-back.sh"
BRING_BACK_SUITE = ROOT / "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/CloudBringBackTests.swift"

# The hang-sampler wrapper as the step sees it: it records its arguments and CMUX_NEXT_TUI_TREE_PATH, and prints
# what `swift test` prints for the listed tests its filter selects (the way Swift Testing matches it: the ID, or the
# ID and the source location). With an executable cmux-tui each passes, else the suite's trait skips it (TREE_SKIP's
# test skips either way); OTHER_SKIP ("all" for every test) skips for another reason; the test named EMPTY is never
# reported (a filter that matched nothing), and a filter selecting RED fails the run.
FAKE_SWIFT_TEST = r"""#!/usr/bin/env python3
import json, os, re, sys
filt = sys.argv[-1]
with open(os.environ["CALLS"], "a") as calls:
    calls.write(json.dumps({"args": sys.argv[1:], "tree": os.environ.get("CMUX_NEXT_TUI_TREE_PATH"),
                            "hang": os.environ.get("CMUX_NEXT_TEST_HANG_SECONDS"),
                            "startup_retry": os.environ.get("CMUX_NEXT_TEST_STARTUP_RETRY")}) + "\n")
listed = open(os.environ["LISTING"]).read().split()
chosen = [t for t in listed if re.search(filt, t) or re.search(filt, t + "/CloudBringBackTests.swift:12:6")]
chosen = [t for t in chosen if t != os.environ.get("EMPTY")]
live = os.access(os.environ.get("CMUX_NEXT_TUI_TREE_PATH") or "/nonexistent", os.X_OK)
for test in chosen:
    name = test.split("/", 1)[1]
    if os.environ.get("OTHER_SKIP") in (test, "all"):
        print(f'➜ Test {name} skipped: "needs a GUI login session"')
    elif live and test != os.environ.get("TREE_SKIP"):
        print(f"✔ Test {name} passed after 0.001 seconds.")
    else:
        print(f'➜ Test {name} skipped: "needs the same-tree cmux-tui"')
print(f"✔ Test run with {len(chosen)} test{'s' if len(chosen) != 1 else ''} in 1 suite passed after 0.001 seconds.")
sys.exit(3 if os.environ.get("RED") in chosen else 0)
"""


def bring_back_test_ids() -> list[str]:
    """CloudBringBackTests' tests as `swift test list` names them: CmuxNextAppTests.CloudBringBackTests/name(),
    or name(_:) for one that takes arguments, read from the suite's source."""
    ids = []
    for name, params in re.findall(r"@Test\b(?:\([^\n]*\))?\s+func (\w+)\(([^)]*)\)", BRING_BACK_SUITE.read_text()):
        labels = "".join(param.split()[0].rstrip(":") + ":" for param in params.split(",") if param.strip())
        ids.append(f"CmuxNextAppTests.CloudBringBackTests/{name}({labels})")
    return ids


class BringBackRun:
    """One run of the CloudBringBack step: exit status, stdout and stderr, the wrapper's calls, the pin-cmux-tui.sh
    commands it ran (from the checkout's root), the step summary, whether the cmux-tui is still there after it and
    what it wrote to GITHUB_ENV."""

    def __init__(self, status: int, out: str, calls: list[dict], pins: list[str], summary: str, cmux_tui: str,
                 cmux_tui_left: bool, github_env: str):
        self.status, self.out, self.calls, self.pins, self.summary, self.cmux_tui = (
            status, out, calls, pins, summary, cmux_tui)
        self.cmux_tui_left, self.github_env = cmux_tui_left, github_env


def run_bring_back_step(listed: list[str], list_status: int = 0, tree: str = "published", red: str = "",
                        empty: str = "", tree_skip: str = "", other_skip: str = "", preset: bool = False,
                        github_env: bool | str = True, job_end_in: int | None = None, list_fails: int = 0,
                        extra_env: dict[str, str] | None = None, settle: float = 0) -> BringBackRun:
    """The CloudBringBack step run as the workflow runs it (`bash -e` from Packages/macOS/CmuxNext), with a `swift`
    whose `swift test list` prints LISTED, FAKE_SWIFT_TEST as the hang-sampler wrapper, and a pin-cmux-tui.sh whose
    `path` names this tree's cmux-tui and whose `fetch` puts it there. TREE: "here" (fetched before), "published"
    (the fetch brings it), "late-failure" (the fetch puts it there, then fails on a companion binary),
    "unpublished" (the fetch fails), "no-path" (`path` itself fails), "slow" (the fetch puts it there 2 s later) or
    "hang" (the fetch would put it there 30 s later). PRESET: the caller's CMUX_NEXT_TUI_TREE_PATH names it.
    GITHUB_ENV: as in a workflow step, unset as when run by hand, or "unwritable". JOB_END_IN: the job's deadline
    (JOB_END_EPOCH) that many seconds from now; none by default. LIST_FAILS: how many `swift test list` calls fail first on SwiftPM's
    package state. EXTRA_ENV: more of the step's env. SETTLE: seconds to wait after the step ends before looking for
    the cmux-tui (a fetch the step left running would place it then)."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        step = root / "scripts/ci/cmux-next-steps" / BRING_BACK.name
        step.parent.mkdir(parents=True)
        step.write_text(BRING_BACK.read_text())
        for helper in ("run_with_timeout.py", "ci_process_tree.py", "require_swift_test_execution.py", "job_deadline.sh"):
            (root / "scripts/ci" / helper).write_text((ROOT / "scripts/ci" / helper).read_text())
        (root / "scripts/cmux-next").mkdir(parents=True)
        wrapper = root / "scripts/cmux-next/swift-test-with-hang-sampler.sh"
        wrapper.write_text(FAKE_SWIFT_TEST)
        cmux_tui = root / "cmux-tui/target/hosted/tree/k1/cmux-tui"
        cmux_tui.parent.mkdir(parents=True)
        if tree == "here" or preset:
            cmux_tui.write_text("#!/bin/sh\n")
            cmux_tui.chmod(0o755)
        pins = root / "pins"
        place = 'printf "#!/bin/sh\\n" > "$tui" && chmod +x "$tui"'
        fetch = {"published": place, "late-failure": place + " && exit 1", "slow": "sleep 2; " + place,
                 "hang": "sleep 30; " + place}.get(tree, "exit 1")
        pin = root / "scripts/cmux-next/pin-cmux-tui.sh"
        pin.write_text("#!/usr/bin/env bash\n"
                       f'echo "$1 wait=${{CMUX_TUI_TREE_WAIT_SECONDS:-unset}} cwd=$(pwd -P)" >> {pins}\n'
                       f"tui={cmux_tui}\n"
                       'case "$1" in path) ' + ('echo "no tree key: HEAD has no blob input x" >&2; exit 3'
                                                 if tree == "no-path" else 'echo "$tui"')
                       + ' ;; fetch) ' + fetch + ' ;; *) exit 64 ;; esac\n')
        for script in (wrapper, pin):
            script.chmod(0o755)
        listing = root / "listing"
        listing.write_text("".join(f"{test}\n" for test in listed))
        bin_dir = root / "bin"
        bin_dir.mkdir()
        list_count = root / "list-count"
        (bin_dir / "swift").write_text(
            "#!/usr/bin/env bash\n"
            '[[ "$1 $2 $3" == "test list --skip-build" ]] || { echo "unexpected swift $*" >&2; exit 64; }\n'
            f'n=$(cat {list_count} 2>/dev/null || echo 0); echo $((n + 1)) > {list_count}\n'
            f"if (( n < {list_fails} )); then echo \"error: binary target 'CCmuxAppFFI' could not be mapped to an"
            " artifact with expected name 'CCmuxAppFFI'\" >&2; exit 1; fi\n"
            f"cat {listing}; echo 'Build complete!' >&2; exit {list_status}\n")
        (bin_dir / "swift").chmod(0o755)
        package = root / "Packages/macOS/CmuxNext"
        package.mkdir(parents=True)
        calls, summary = root / "calls", root / "summary.md"
        env = {"PATH": f"{bin_dir}:{os.environ['PATH']}", "TMPDIR": tmp, "CALLS": str(calls), "LISTING": str(listing),
               "RED": red, "EMPTY": empty, "TREE_SKIP": tree_skip, "OTHER_SKIP": other_skip,
               "GITHUB_STEP_SUMMARY": str(summary), "CLOUD_BRING_BACK_LIST_RETRY_DELAYS": "0 0", **(extra_env or {})}
        github_env_file = root / "github-env"
        if github_env == "unwritable":
            env["GITHUB_ENV"] = str(root / "no-such-dir" / "github-env")
        elif github_env:
            env["GITHUB_ENV"] = str(github_env_file)
        if preset:
            env["CMUX_NEXT_TUI_TREE_PATH"] = str(cmux_tui)
        if job_end_in is not None:
            env["JOB_END_EPOCH"] = str(int(time.time()) + job_end_in)
        done = subprocess.run(["bash", "-e", f"../../../scripts/ci/cmux-next-steps/{BRING_BACK.name}"], cwd=package,
                              env=env, capture_output=True, text=True)
        if settle:
            time.sleep(settle)
        records = [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
        pin_runs = [line.replace(str(root.resolve()), "ROOT") for line in pins.read_text().splitlines()] if pins.exists() else []
        return BringBackRun(done.returncode, done.stdout + done.stderr, records, pin_runs,
                            summary.read_text() if summary.exists() else "", str(cmux_tui), cmux_tui.exists(),
                            github_env_file.read_text() if github_env_file.exists() else "")


sys.path.insert(0, str(ROOT / "scripts/ci"))
import cmux_next_push_attribution as PUSH_ATTRIBUTION  # noqa: E402
import test_reds as TEST_REDS  # noqa: E402

# main's scripts/ci/tip_swift_suite_plan.js VERDICT_STEP: a failed step whose name matches is a red on the code, and
# the plan never runs that tip again; a failed step with another name is no verdict, and the plan retries the tip.
TIP_PLAN_VERDICT_STEP = re.compile(r"^(Build package and tests|Run |Test |Script tests)")
BRING_BACK_STEP = "Run CloudBringBack cases in fresh processes"
NO_VERDICT_STEP = "CloudBringBack cases gave no verdict"


def no_verdict_reason(run: BringBackRun) -> str:
    """What the step handed the next one (CLOUD_BRING_BACK_NO_VERDICT in GITHUB_ENV)."""
    values = [line.split("=", 1)[1] for line in run.github_env.splitlines()
              if line.startswith("CLOUD_BRING_BACK_NO_VERDICT=")]
    assert len(values) == 1, run.github_env
    return values[0]


class CloudBringBackCases(unittest.TestCase):
    """The broad pass skips CloudBringBackTests, and its step runs each case in a fresh process (note-232). Until
    2026-12-02 the step ran a fixed list of the 12 cases of 2026-10-18 (#21612), and the 11 added after that ran in
    no lane, the tip suite included (eachTransferRefusalSaysWhy, aNewTransferFolderNeverReusesOneThatExists, ...).
    Nor did the 12 run: nothing in the swift-test job fetched the same-tree cmux-tui, so the suite's trait skipped
    them and the step passed (tip run 46896624271: 12 of 12 skipped)."""

    # Not CloudBringBackTests cases, and each would be selected by a filter that is not anchored at the start
    # (Legacy.), escapes no dot (TestsX), or is not anchored at the end (()Again).
    OTHERS = ["CmuxNextAppTests.CloudMoveTests/aMoveKeepsTheChat()",
              "CmuxNextAppTests.CloudBringBackTestsTwo/aRevokeThatFailsIsTriedAgainUntilItIsDone()",
              "Legacy.CmuxNextAppTests.CloudBringBackTests/eachTransferRefusalSaysWhy()",
              "CmuxNextAppTestsXCloudBringBackTests/eachTransferRefusalSaysWhy()",
              "CmuxNextAppTests.OldCloudBringBackTests/eachTransferRefusalSaysWhy()",
              "CmuxNextAppTests.CloudBringBackTests/eachTransferRefusalSaysWhy()Again",
              "CmuxNextControlTests.CLISurfaceParityTests/testEveryVerbHasAFlag"]

    def selected(self, call: dict, listed: list[str]) -> list[str]:
        self.assertEqual(call["args"][:-1], ["--skip-build", "--no-parallel", "--filter"])
        filt = call["args"][-1]
        return [t for t in listed if re.search(filt, t) or re.search(filt, t + "/CloudBringBackTests.swift:12:6")]

    def assert_one_process_per_test(self, tests: list[str], run: BringBackRun, listed: list[str]) -> None:
        self.assertEqual(len(run.calls), len(tests), "one swift test process per case")
        self.assertEqual(sorted(t for call in run.calls for t in self.selected(call, listed)), sorted(tests),
                         "each process runs exactly one of the suite's tests, and every one runs")
        for call in run.calls:
            self.assertEqual(len(self.selected(call, listed)), 1, call["args"][-1])
            self.assertEqual(call["tree"], run.cmux_tui, "every process is handed the cmux-tui and never looks again")

    def test_every_case_of_the_suite_runs_in_its_own_process(self):
        tests = bring_back_test_ids()
        self.assertGreater(len(tests), 12)
        for wanted in ("eachTransferRefusalSaysWhy()", "aNewTransferFolderNeverReusesOneThatExists()",
                       "aCLIBringBackKeepsTheChatOnScreenOnlyWhereItWasDrawn(_:)"):
            self.assertIn(f"CmuxNextAppTests.CloudBringBackTests/{wanted}", tests)
        listed = self.OTHERS[:2] + tests + self.OTHERS[2:]
        run = run_bring_back_step(listed, tree="here")
        self.assertEqual(run.status, 0, run.out)
        self.assert_one_process_per_test(tests, run, listed)
        self.assertIn(f"CloudBringBack cases: {len(tests)} from swift test list, each in its own process", run.out)
        self.assertEqual(run.pins, ["path wait=0 cwd=ROOT"], "a cmux-tui already here is not fetched again")
        self.assertTrue(run.cmux_tui_left, "a cmux-tui the step did not fetch stays")
        self.assertIn(f"{len(tests)} from swift test list: {len(tests)} ran, 0 skipped, 0 red.", run.summary)
        self.assertNotIn("no same-tree cmux-tui", run.summary)

    def test_the_step_fetches_this_tree_s_published_cmux_tui(self):
        # Nothing else in the swift-test job fetches it: the broad pass only asks where it would be.
        tests = bring_back_test_ids()
        run = run_bring_back_step(tests, tree="published")
        self.assertEqual(run.status, 0, run.out)
        self.assertEqual(run.pins, ["path wait=0 cwd=ROOT", "fetch wait=0 cwd=ROOT"], "looked once, never waiting")
        self.assert_one_process_per_test(tests, run, tests)
        self.assertIn(f"{len(tests)} ran, 0 skipped, 0 red.", run.summary)
        # The job's later steps resolve the tree themselves (the main-thread-heavy suites), and in this job the
        # live-daemon suites skip by design (the broad pass, #29490): they must not find the one fetched here.
        self.assertFalse(run.cmux_tui_left, "the step removes the cmux-tui it fetched when it ends")

    def test_a_caller_s_cmux_tui_is_used_with_no_lookup(self):
        tests = bring_back_test_ids()
        run = run_bring_back_step(tests, preset=True)
        self.assertEqual(run.status, 0, run.out)
        self.assertEqual(run.pins, [])
        self.assertTrue(run.cmux_tui_left, "a caller's cmux-tui stays")
        self.assert_one_process_per_test(tests, run, tests)

    def test_with_no_published_cmux_tui_one_process_runs_them_all_and_there_is_no_verdict(self):
        # The suite's trait skips every case and no daemon starts: one process, and a red that is never a pass.
        tests = bring_back_test_ids()
        listed = self.OTHERS[:2] + tests + self.OTHERS[2:]
        run = run_bring_back_step(listed, tree="unpublished")
        self.assertEqual(len(run.calls), 1)
        self.assertEqual(sorted(self.selected(run.calls[0], listed)), sorted(tests))
        self.assertFalse(os.access(run.calls[0]["tree"], os.X_OK))
        self.assertEqual(run.pins, ["path wait=0 cwd=ROOT", "fetch wait=0 cwd=ROOT"])
        self.assertIn(f"in one process: no same-tree cmux-tui", run.out)
        n = len(tests)
        self.assertIn(f"{n} of {n} skipped: no same-tree cmux-tui", run.summary)
        self.assertIn("No verdict: no case ran.", run.summary)
        # The red is the next step's, a step that is no verdict for the tip plan (CloudBringBackNoVerdictStep).
        self.assertEqual(run.status, 0, run.out)
        self.assertNotIn("::error", run.out)
        why = no_verdict_reason(run)
        self.assertIn(f"required tests did not run: {n} of {n} skipped: no same-tree cmux-tui", why)
        self.assertTrue(TEST_REDS.NO_RESULT.search(f"::error title=CloudBringBack no verdict::{why}"))
        # Run by hand, with no GITHUB_ENV, the red is the step's own.
        run = run_bring_back_step(listed, tree="unpublished", github_env=False)
        self.assertNotEqual(run.status, 0, "every case skipped: no verdict, never a pass")
        error = next(line for line in run.out.splitlines() if line.startswith("::error title=CloudBringBack no verdict::"))
        self.assertIn(f"required tests did not run: {n} of {n} skipped: no same-tree cmux-tui", error)
        # test_reds.py reads the line as a run that is not whole: never a pass, never excused as a base red.
        self.assertTrue(TEST_REDS.NO_RESULT.search(error))

    def test_every_case_skipped_for_another_reason_is_no_verdict_too(self):
        tests = bring_back_test_ids()
        run = run_bring_back_step(tests, tree="here", other_skip="all")
        self.assertEqual(len(run.calls), len(tests))
        n = len(tests)
        self.assertIn(f"{n} from swift test list: 0 ran, {n} skipped, 0 red.", run.summary)
        self.assertIn("No verdict: no case ran.", run.summary)
        self.assertNotIn("no same-tree cmux-tui", run.summary)
        self.assertIn(f"required tests did not run: {n} of {n} skipped and none ran", no_verdict_reason(run))
        # One case that ran is a verdict.
        one = run_bring_back_step(tests, tree="here", other_skip=tests[0])
        self.assertEqual((one.status, one.github_env), (0, ""), one.out)

    def test_a_fetch_that_fails_after_placing_the_cmux_tui_is_no_cmux_tui_and_is_removed(self):
        # pin-cmux-tui.sh moves the binary into place before it fetches the companion binaries: without them the
        # cases would test a half-fetched daemon, so they skip as with none, and the binary is this step's to remove.
        tests = bring_back_test_ids()
        run = run_bring_back_step(tests, tree="late-failure")
        self.assertEqual(len(run.calls), 1, run.out)
        self.assertFalse(os.access(run.calls[0]["tree"], os.X_OK), "the half-fetched binary is never handed on")
        self.assertIn("fetch exited 1 after placing", run.out)
        self.assertIn("required tests did not run", no_verdict_reason(run))
        self.assertFalse(run.cmux_tui_left, "a cmux-tui this step placed is this step's to remove")

    def test_a_step_that_ends_early_removes_the_cmux_tui_its_fetch_placed(self):
        # A list that fails, or names no case, ends the step before the cases: the fetch running beside the list
        # must not leave its binary for the job's later steps, nor place it after the step has ended.
        tests = bring_back_test_ids()
        for listed, list_status, tree in ((tests, 1, "published"), (self.OTHERS, 0, "published"), (tests, 1, "slow")):
            with self.subTest(list_status=list_status, tree=tree, cases=len(listed)):
                run = run_bring_back_step(listed, list_status=list_status, tree=tree, settle=3 if tree == "slow" else 0)
                self.assertNotEqual(run.status, 0, run.out)
                self.assertEqual(run.calls, [])
                self.assertEqual(run.pins, ["path wait=0 cwd=ROOT", "fetch wait=0 cwd=ROOT"])
                self.assertFalse(run.cmux_tui_left, "the binary this step's fetch placed is gone, even 3 s later")

    def test_a_fetch_that_runs_too_long_is_stopped_and_the_cases_skip(self):
        tests = bring_back_test_ids()
        run = run_bring_back_step(tests, tree="hang", extra_env={"CLOUD_BRING_BACK_FETCH_SECONDS": "1"})
        self.assertIn("took over 1s and was stopped; the cases skip", run.out)
        self.assertEqual(len(run.calls), 1, run.out)
        self.assertIn("required tests did not run", no_verdict_reason(run))
        self.assertFalse(run.cmux_tui_left)

    def test_a_list_that_fails_on_swiftpm_package_state_is_tried_again_then_no_verdict(self):
        # The signature swift-test-with-hang-sampler.sh retries: SwiftPM's package state, not a test result.
        tests = bring_back_test_ids()
        n = len(tests)
        run = run_bring_back_step(tests, tree="here", list_fails=2)
        self.assertEqual((run.status, len(run.calls), run.github_env), (0, n, ""), run.out)
        self.assertEqual(run.out.count("swift test list hit SwiftPM's package state; trying again"), 2)
        run = run_bring_back_step(tests, tree="here", list_fails=3)
        self.assertEqual((run.status, run.calls), (0, []), run.out)
        why = no_verdict_reason(run)
        self.assertIn("required tests did not run: swift test list --skip-build failed on SwiftPM's package state 3 times", why)
        self.assertTrue(TEST_REDS.NO_RESULT.search(f"::error title=CloudBringBack no verdict::{why}"))
        self.assertIn("No verdict: swift test list failed on SwiftPM's package state 3 times.", run.summary)
        run = run_bring_back_step(tests, tree="here", list_fails=3, github_env=False)
        self.assertEqual(run.status, 1, run.out)
        self.assertIn("::error title=CloudBringBack no verdict::required tests did not run: swift test list", run.out)

    def test_a_test_with_arguments_keeps_900_seconds_and_the_rest_take_300(self):
        # aCLIBringBackKeepsTheChatOnScreenOnlyWhereItWasDrawn(_:) runs its four argument cases in its one process,
        # each with the suite's 3-minute limit: 300 s would cut a passing run short.
        tests = bring_back_test_ids()
        with_arguments = [test for test in tests if test.endswith(":)")]
        self.assertIn("CmuxNextAppTests.CloudBringBackTests/aCLIBringBackKeepsTheChatOnScreenOnlyWhereItWasDrawn(_:)",
                      with_arguments)
        run = run_bring_back_step(tests, tree="here", extra_env={"CMUX_NEXT_TEST_HANG_SECONDS": "300"})
        self.assertEqual(run.status, 0, run.out)
        hang = {self.selected(call, tests)[0]: call["hang"] for call in run.calls}
        self.assertEqual(hang, {test: "900" if test in with_arguments else "300" for test in tests})
        self.assertEqual({call["startup_retry"] for call in run.calls}, {"1"}, "room for the retry: it stays on")

    def test_a_case_whose_startup_retry_would_not_fit_runs_without_it(self):
        # The sampler runs a startup hang once more with at least 300 s: a case can take its limit plus 300 s.
        tests = [test for test in bring_back_test_ids() if not test.endswith(":)")]
        # 300 + 90 fits in 600 s; 300 + 300 + 90 does not.
        run = run_bring_back_step(tests, tree="here", extra_env={"CMUX_NEXT_TEST_HANG_SECONDS": "300",
                                                                  "CLOUD_BRING_BACK_STEP_SECONDS": "600"})
        self.assertEqual((run.status, len(run.calls), run.github_env), (0, len(tests), ""), run.out)
        self.assertEqual({call["startup_retry"] for call in run.calls}, {"0"})
        self.assertIn("no startup-hang retry for this case: it and a retry do not both fit before the step's timeout",
                      run.out)
        # 300 + 300 + 90 fits in 700 s: the retry stays on.
        run = run_bring_back_step(tests, tree="here", extra_env={"CMUX_NEXT_TEST_HANG_SECONDS": "300",
                                                                  "CLOUD_BRING_BACK_STEP_SECONDS": "700"})
        self.assertEqual({call["startup_retry"] for call in run.calls}, {"1"}, run.out)
        self.assertNotIn("no startup-hang retry", run.out)

    def test_a_github_env_it_cannot_write_is_a_red_here(self):
        tests = bring_back_test_ids()
        run = run_bring_back_step(tests, tree="unpublished", github_env="unwritable")
        self.assertEqual(run.status, 1, run.out)
        self.assertIn("::error title=CloudBringBack no verdict::required tests did not run", run.out)
        self.assertNotIn("which the next step reports", run.out)

    def test_a_failed_path_lookup_says_why(self):
        tests = bring_back_test_ids()
        run = run_bring_back_step(tests, tree="no-path")
        self.assertEqual(run.pins, ["path wait=0 cwd=ROOT"])
        self.assertIn("pin-cmux-tui.sh path failed; the cases skip: no tree key: HEAD has no blob input x", run.out)
        self.assertEqual(len(run.calls), 1)
        self.assertIn("required tests did not run", no_verdict_reason(run))

    def test_cases_that_do_not_fit_before_the_job_s_deadline_are_no_verdict(self):
        # As the main-thread-heavy suites: a case starts only when its hang limit fits before JOB_END_EPOCH.
        tests = bring_back_test_ids()
        run = run_bring_back_step(tests, tree="here", job_end_in=300)
        self.assertEqual(run.calls, [], "no case starts that the runner would kill")
        self.assertEqual(run.status, 0, run.out)
        n = len(tests)
        self.assertIn(f"{n} of {n} did not run: past the job's deadline.", run.summary)
        why = no_verdict_reason(run)
        self.assertIn(f"required tests did not run: {n} of {n} did not fit before the job's deadline", why)
        self.assertTrue(TEST_REDS.NO_RESULT.search(f"::error title=CloudBringBack no verdict::{why}"))
        # A deadline that leaves room runs them all.
        run = run_bring_back_step(tests, tree="here", job_end_in=3600)
        self.assertEqual((run.status, len(run.calls), run.github_env), (0, n, ""), run.out)

    def test_cases_that_do_not_fit_before_the_step_s_own_timeout_are_no_verdict(self):
        # 23 real cases can take longer than the step's 40 minutes (each has the suite's 3-minute limit plus about
        # 28 s to start): the step's timeout would kill one mid-run with no summary, a red in a verdict step.
        tests = bring_back_test_ids()
        n = len(tests)
        run = run_bring_back_step(tests, tree="here", extra_env={"CLOUD_BRING_BACK_STEP_SECONDS": "600"})
        self.assertEqual((run.status, run.calls), (0, []), run.out)
        self.assertIn(f"{n} of {n} did not run: past the step's timeout.", run.summary)
        self.assertIn(f"required tests did not run: {n} of {n} did not fit before the step's timeout",
                      no_verdict_reason(run))
        # The script's default is the step's timeout-minutes, on both routes.
        self.assertIn("${CLOUD_BRING_BACK_STEP_SECONDS:-2400}", BRING_BACK.read_text())
        steps = yaml.safe_load((ROOT / ".github/workflows/cmux-next.yml").read_text())["jobs"]["swift-test"]["steps"]
        step = next(s for s in steps if s.get("name") == BRING_BACK_STEP)
        self.assertEqual(step["timeout-minutes"] * 60, 2400)
        fleet = (ROOT / "scripts/ci/cmux-next-steps/swift-test-fleet-step.sh").read_text()
        self.assertIn(f'step "{BRING_BACK_STEP}" "$pkg" 40 \\\n', fleet)
        # One case per process under the suite's 3-minute limit: a 300 s hang limit, so the step starts every case
        # it has room for (900 s stopped starting them 23.5 minutes into the 40).
        self.assertEqual(step["env"]["CMUX_NEXT_TEST_HANG_SECONDS"], "300")
        self.assertIn('CMUX_NEXT_TEST_HANG_SECONDS=300 SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=1 \\\n'
                      f'        step "{BRING_BACK_STEP}"', fleet)
        self.assertIn(".timeLimit(.minutes(3))", BRING_BACK_SUITE.read_text())

    def test_a_case_skipped_for_the_cmux_tui_shows_in_the_summary(self):
        tests = bring_back_test_ids()
        skipped = next(test for test in tests if "aSyncConflictKeepsTheMachineTab" in test)
        run = run_bring_back_step(tests, tree="here", tree_skip=skipped)
        self.assertEqual(run.status, 0, run.out)
        n = len(tests)
        self.assertIn(f"::warning title=CloudBringBack cases skipped::1 of {n} skipped: no same-tree cmux-tui", run.out)
        self.assertIn(f"{n} from swift test list: {n - 1} ran, 1 skipped, 0 red.", run.summary)
        self.assertIn(f"1 of {n} skipped: no same-tree cmux-tui", run.summary)

    def test_a_case_added_to_the_suite_runs_with_no_edit_to_the_step(self):
        added = "CmuxNextAppTests.CloudBringBackTests/aCaseAddedTomorrow()"
        prefix = "CmuxNextAppTests.CloudBringBackTests/aCaseAddedTomorrowToo()"  # another starting with its name
        tests = bring_back_test_ids() + [added, prefix]
        run = run_bring_back_step(tests, tree="here")
        self.assertEqual(run.status, 0, run.out)
        self.assert_one_process_per_test(tests, run, tests)
        run = run_bring_back_step(tests, tree="unpublished")
        self.assertEqual(sorted(self.selected(run.calls[0], tests)), sorted(tests))

    def test_a_red_case_fails_the_step_and_the_rest_still_run(self):
        tests = bring_back_test_ids()
        red = next(test for test in tests if "eachTransferRefusalSaysWhy" in test)
        run = run_bring_back_step(tests, tree="here", red=red)
        self.assertEqual(run.status, 3)
        self.assertEqual(len(run.calls), len(tests))
        self.assertIn(f"Cloud bring-back case failed: {red} (status 3)", run.out)
        self.assertIn(f"::error title=CloudBringBack cases red::1 of {len(tests)}: {red}", run.out)
        self.assertEqual(run.github_env, "", "a red is a verdict: nothing for the no-verdict step")

    def test_a_case_the_process_never_reported_is_a_red(self):
        # A filter that matched nothing makes `swift test` pass with 0 tests; that is no result, never a pass.
        tests = bring_back_test_ids()
        empty = next(test for test in tests if "onlyTheCreatorOwnsATeamMachine" in test)
        run = run_bring_back_step(tests, tree="here", empty=empty)
        self.assertEqual(run.status, 1, run.out)
        self.assertEqual(len(run.calls), len(tests))
        self.assertIn(f"::error title=CloudBringBack case ran no test::{empty}: the process reported 0 of 1 tests", run.out)
        self.assertIn(f"::error title=CloudBringBack cases red::1 of {len(tests)}: {empty}", run.out)
        # In the one process, too: it reported one test fewer than it was given.
        run = run_bring_back_step(tests, tree="unpublished", empty=empty)
        self.assertNotEqual(run.status, 0, run.out)
        self.assertIn(f"the process reported {len(tests) - 1} of {len(tests)} tests", run.out)
        # No case ran, yet the red stays this step's verdict: the no-verdict step never hides it.
        self.assertEqual(run.github_env, "")

    def test_no_list_is_a_red_and_runs_nothing(self):
        for listed, list_status, why in ((bring_back_test_ids(), 1, "swift test list --skip-build exited 1"),
                                         (self.OTHERS, 0, "swift test list names no CloudBringBackTests test"),
                                         ([], 0, "swift test list names no CloudBringBackTests test")):
            run = run_bring_back_step(listed, list_status=list_status)
            self.assertNotEqual(run.status, 0, why)
            self.assertEqual(run.calls, [], why)
            self.assertIn(f"::error title=CloudBringBack cases::{why}; no CloudBringBack case ran", run.out)
            self.assertEqual(run.github_env, "", "a list that fails for another reason stays this step's red")
            self.assertFalse(run.cmux_tui_left, why)


class CloudBringBackKeyedInputs(unittest.TestCase):
    """swift-test reuses a pass on the same inputs (job_input_fingerprint.py): the CloudBringBack step's helpers, and the
    scripts/ci modules they import, are keyed, so a change to them never reuses an old pass."""

    def test_the_step_s_helpers_and_what_they_import_are_keyed(self):
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import job_input_fingerprint
        keyed = set(job_input_fingerprint.JOBS["swift-test"].inputs)
        helpers = sorted(set(re.findall(r"scripts/ci/([a-z_]+\.py)", BRING_BACK.read_text())))
        self.assertEqual(helpers, ["require_swift_test_execution.py", "run_with_timeout.py"])
        for helper in helpers:
            self.assertIn(f"scripts/ci/{helper}", keyed)
            source = (ROOT / "scripts/ci" / helper).read_text()
            for module in re.findall(r"^(?:from|import) ([a-z_]+)", source, re.MULTILINE):
                if (ROOT / "scripts/ci" / f"{module}.py").exists():
                    self.assertIn(f"scripts/ci/{module}.py", keyed, f"{helper} imports {module}")


class CloudBringBackNoVerdictStep(unittest.TestCase):
    """A CloudBringBack run in which no case ran is no verdict, never a pass (2026-12-02-cloud-bring-back-no-verdict.md).
    Its red is a step of its own: in "Run CloudBringBack cases in fresh processes", main's tip plan read it as a red on
    the code and never retried the tip, and push attribution could blame the pull requests in the range."""

    @staticmethod
    def steps() -> list[dict]:
        return yaml.safe_load((ROOT / ".github/workflows/cmux-next.yml").read_text())["jobs"]["swift-test"]["steps"]

    def no_verdict_step(self) -> dict:
        steps = self.steps()
        names = [step.get("name") for step in steps]
        return steps[names.index(BRING_BACK_STEP) + 1]

    def test_it_follows_the_cases_and_runs_whatever_failed_before(self):
        step = self.no_verdict_step()
        self.assertEqual(step["name"], NO_VERDICT_STEP)
        self.assertIn("!cancelled()", step["if"])
        self.assertIn("env.CLOUD_BRING_BACK_NO_VERDICT != ''", step["if"])

    def test_its_red_is_no_verdict_for_the_tip_plan_and_for_attribution(self):
        self.assertRegex(BRING_BACK_STEP, TIP_PLAN_VERDICT_STEP)
        self.assertNotRegex(NO_VERDICT_STEP, TIP_PLAN_VERDICT_STEP)
        # Neither a check step nor an infrastructure step for push attribution: alone it proves nothing about the
        # code, and beside a real red (an infrastructure red would blank the whole job) it leaves that red traced.
        self.assertNotRegex(NO_VERDICT_STEP, PUSH_ATTRIBUTION.INFRA_STEP)
        self.assertNotRegex(NO_VERDICT_STEP, PUSH_ATTRIBUTION.CHECK_STEP)
        alone = [{"name": BRING_BACK_STEP, "status": "completed", "conclusion": "success"},
                 {"name": NO_VERDICT_STEP, "status": "completed", "conclusion": "failure"}]
        job = {"status": "completed", "conclusion": "failure", "steps": alone}
        self.assertEqual(PUSH_ATTRIBUTION.checked_conclusion(job), "", "a red that proves nothing about the code")
        beside = [{"name": "Run package tests (changed suites first, then selected targets)", "status": "completed",
                   "conclusion": "failure"}] + alone
        job = {"status": "completed", "conclusion": "failure", "steps": beside}
        self.assertEqual(PUSH_ATTRIBUTION.checked_conclusion(job), "failure", "the real red is still traced")

    def test_it_ends_red_with_the_line_test_reds_reads_as_no_result(self):
        why = "required tests did not run: 23 of 23 skipped: no same-tree cmux-tui (x); no verdict, never a pass"
        done = subprocess.run(["bash", "-e", "-c", self.no_verdict_step()["run"]], capture_output=True, text=True,
                              env={**os.environ, "CLOUD_BRING_BACK_NO_VERDICT": why})
        self.assertEqual(done.returncode, 1)
        self.assertEqual(done.stdout.strip(), f"::error title=CloudBringBack no verdict::{why}")
        self.assertTrue(TEST_REDS.NO_RESULT.search(done.stdout.strip()))

    def test_the_fleet_route_runs_the_same_step(self):
        fleet = (ROOT / "scripts/ci/cmux-next-steps/swift-test-fleet-step.sh").read_text()
        after = fleet[fleet.index("swift-test-cloud-bring-back.sh"):]
        self.assertRegex(after, re.compile(r'^\s+if \[\[ -n "\$\{CLOUD_BRING_BACK_NO_VERDICT:-\}" \]\]; then\n'
                                           r'(?:\s+#[^\n]*\n)?\s+step "' + re.escape(NO_VERDICT_STEP) + '"', re.M))
        self.assertIn("""bash -c 'echo "::error title=CloudBringBack no verdict::$CLOUD_BRING_BACK_NO_VERDICT"; exit 1'""", after)


def run_fleet_swift_tests(build_exit: int, broad_exit: int = 0, suite_exit: int = 0, extra_env: dict | None = None):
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
            '  *swift-test-with-hang-sampler.sh*--filter*)\n'
            '    echo "$*" >> "$RUNNER_TEMP/calls"\n'
            '    exit "${SUITE_EXIT:-0}" ;;\n'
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
                "BUILD_EXIT": str(build_exit), "BROAD_EXIT": str(broad_exit), "SUITE_EXIT": str(suite_exit),
                **(extra_env or {}),
            },
            capture_output=True, text=True, timeout=15,
        )
        rows = re.findall(r"^- (.*): exit (\d+) \(\d+s\)$", summary.read_text(), re.MULTILINE)
        if extra_env is None:
            return done.returncode, output.read_text().strip(), rows
        calls = (root / "calls").read_text() if (root / "calls").exists() else ""
        return done.returncode, output.read_text().strip(), rows, calls


class PullRequestSwiftSuites(unittest.TestCase):
    """A Swift change's own suites run on its pull request into feat-cmux-next (2026-12-06). cmux#75493 (a10c65b)
    changed CmuxNextBrowser and its tests; the path route named its suites (swift=true, swift_priority_filter below,
    run 47699854310) and every Swift test job skipped: swift-test-fleet never ran on a pull request and swift-test
    skips a feat-cmux-next base (2026-11-26-mac-jobs-after-merge.md). Now swift-test-fleet runs only those suites."""

    PRIORITY = r".*(BrowserSharedStoresTests|OneTimeCodeFieldScriptTests|VerificationFieldAnchorTests|VerificationPageScriptsTests)\."

    def context(self, **change):
        base = {"github.event_name": "pull_request", "github.event.action": "synchronize",
                "github.event.pull_request.base.ref": "feat-cmux-next", "github.event.pull_request.draft": False,
                "github.event.pull_request.labels.*.name": ["lane:polish"], "github.ref": "refs/pull/75493/merge",
                "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux",
                "github.repository": "manaflow-ai/cmux", "github.repository_owner": "manaflow-ai",
                "vars.CMUX_FLEET_CONTROLLER": "http://controller", "needs.web-bundles.result": "skipped",
                "needs.path_route.outputs.swift": "true", "needs.path_route.outputs.swift_priority_filter": self.PRIORITY,
                "needs.path_route.outputs.generated_host": "", "needs.push-head-preflight.outputs.current": ""}
        base.update(change)
        return base

    def test_a_swift_pull_request_schedules_its_swift_suites(self):
        sys.path.insert(0, str(ROOT / "tests"))
        from cmux_next_expr import evaluate  # noqa: E402
        job = yaml.safe_load(WORKFLOW)["jobs"]["swift-test-fleet"]
        self.assertTrue(evaluate(job["if"], self.context()))
        run = next(step for step in job["steps"] if step.get("id") == "run")
        self.assertEqual(run["env"]["SWIFT_PRIORITY_FILTER"], "${{ needs.path_route.outputs.swift_priority_filter }}")
        self.assertEqual(evaluate(run["env"]["SWIFT_SUITES_ONLY"], self.context()), "1")
        self.assertIn(evaluate(run["env"]["SWIFT_SUITES_ONLY"], self.context(**{"github.event_name": "workflow_dispatch"})),
                      ("", False))
        # Not on a draft, a fork, a head whose route names no suite, an unrelated label event, or with the switch off.
        for change in ({"github.event.pull_request.draft": True},
                       {"github.event.pull_request.head.repo.full_name": "someone/cmux"},
                       {"needs.path_route.outputs.swift_priority_filter": ""},
                       {"needs.path_route.outputs.swift": "false"},
                       {"github.event.action": "labeled", "github.event.label.name": "lane:polish"},
                       {"vars.CI_PR_SWIFT_SUITES": "0"}):
            with self.subTest(change=change):
                self.assertFalse(evaluate(job["if"], self.context(**change)))
        # The post-merge paths keep their switch: a dispatch still needs CI_CMUX_NEXT_SWIFT_TEST_STEP.
        dispatch = self.context(**{"github.event_name": "workflow_dispatch", "needs.push-head-preflight.outputs.current": "true"})
        self.assertFalse(evaluate(job["if"], dispatch))
        self.assertTrue(evaluate(job["if"], {**dispatch, "vars.CI_CMUX_NEXT_SWIFT_TEST_STEP": "1"}))

    def test_a_filter_past_the_fleet_env_limit_keeps_the_suites_that_fit(self):
        suites = [f"Suite{i:02d}WithALongEnoughNameTests" for i in range(40)]
        long_filter = ".*(" + "|".join(suites) + ")\\."
        self.assertGreater(len(long_filter), 1024)
        with tempfile.TemporaryDirectory() as tmp:
            client = Path(tmp) / "client"
            client.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$@" > "$ARGS_OUT"\nexit 0\n')
            client.chmod(0o755)
            done = subprocess.run(["bash", str(ROOT / "scripts/ci/cmux-next-steps/swift-test-fleet-wait.sh")],
                                  env={"PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "CMUX_CI_CLIENT": str(client),
                                       "REF": "f" * 40, "SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": long_filter,
                                       "ARGS_OUT": str(Path(tmp) / "args"), "GITHUB_OUTPUT": str(Path(tmp) / "out")},
                                  capture_output=True, text=True, timeout=15)
            args = (Path(tmp) / "args").read_text().splitlines()
        sent = next(a for a in args if a.startswith("SWIFT_PRIORITY_FILTER="))[len("SWIFT_PRIORITY_FILTER="):]
        self.assertLessEqual(len(sent.encode()), 1024)
        self.assertTrue(sent.startswith(".*(Suite00WithALongEnoughNameTests|") and sent.endswith(")\\."), sent)
        self.assertIn("left out to keep the filter within 1024 bytes", done.stdout)
        self.assertIn("SWIFT_SUITES_ONLY=1", args)

    def test_suites_only_runs_the_changed_suites_and_nothing_else(self):
        status, verdict, rows, calls = run_fleet_swift_tests(
            build_exit=0, extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": self.PRIORITY})
        self.assertEqual((status, verdict), (0, "verdict=pass"))
        self.assertEqual([name for name, _ in rows], ["Select Xcode", "Web bundles", "Build package and tests",
                                                      "Compile string catalogs into the resource bundles",
                                                      "Find the main-thread-heavy suites",
                                                      "Run the changed Swift suites"])
        # The suites the full pass runs in processes of their own stay out of the shared run.
        self.assertIn(f"--filter {self.PRIORITY} --skip CloudBringBackTests|CommitBoundaryAppKitTests|HeavyTests", calls)
        status, verdict, rows, _ = run_fleet_swift_tests(
            build_exit=0, suite_exit=3, extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": self.PRIORITY})
        self.assertEqual((status, verdict), (1, "verdict=fail"))
        self.assertEqual(rows[-1], ("Run the changed Swift suites", "3"))


class FleetSwiftTestReceipt(unittest.TestCase):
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

    def test_successful_build_runs_spilled_shards_even_if_the_broad_pass_fails(self):
        broad = "Run package tests (changed suites first, then selected targets)"
        for broad_exit, verdict in ((0, "pass"), (7, "fail")):
            with self.subTest(broad_exit=broad_exit):
                status, output, rows = run_fleet_swift_tests(build_exit=0, broad_exit=broad_exit)
                self.assertEqual((status, output), (int(broad_exit != 0), f"verdict={verdict}"))
                self.assertEqual(rows[4:], [
                    ("Build package and tests", "0"),
                    ("Compile string catalogs into the resource bundles", "0"),
                    ("Find the main-thread-heavy suites", "0"),
                    (broad, str(broad_exit)),
                    ("Run package test shards the broad pass spilled", "0"),
                    ("Run CloudBringBack cases in fresh processes", "0"),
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
