#!/usr/bin/env python3
"""Exercise the focused-run launcher against a fake GitHub CLI."""
import importlib.util
import io
import json
import re
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_RUNNER = re.search(
    r"vars\.MACOS_RUNNER_TESTS \|\| '([^']+)'",
    (ROOT / ".github/workflows/test-e2e.yml").read_text(),
).group(1)
HEAD = "a" * 40
REMOTE_HEAD = "b" * 40
BASE = "f" * 40
MERGE = "9" * 40
SMALL = "blacksmith-6vcpu-macos-26"
LARGE = "blacksmith-12vcpu-macos-26"
# The runner input names a need (.github/runners.json); e2e_runner_pool.resolve maps it to its carrier label.
NEED_SMALL = "cmux-need-mac26-6c"
NEED_LARGE = "cmux-need-mac26-12c"
NEED_OLD = "cmux-need-mac15-6c"


OLD = "blacksmith-6vcpu-macos-15"
# The owned Mac choice test-e2e.yml offers and its Xcode, read from the workflow (one source of truth): fixtures that
# spelled glaeda-std-xcode-26.6 went stale when the owned Macs moved to Xcode 27.2 (cmux main 9a19fc6, 2026-12-07).
def _workflow_runner_choices():
    workflow = yaml.safe_load((ROOT / ".github/workflows/test-e2e.yml").read_text())
    return workflow["on" if "on" in workflow else True]["workflow_dispatch"]["inputs"]["runner"]["options"]


MINI = next((label for label in _workflow_runner_choices() if label.startswith("glaeda-std-xcode-")), None)
if MINI is None:
    raise RuntimeError("test-e2e.yml offers no glaeda-std-xcode-* runner choice; these tests read the owned Mac from it")
XCODE = MINI.removeprefix("glaeda-std-xcode-")
XCODE_APP = f"/Applications/Xcode_{XCODE}.app"
GUI_MINI = f"glaeda-gui-std-xcode-{XCODE}"
ROOT_MINI = f"glaeda-root-std-xcode-{XCODE}"


def e2e_run(runner, run_id, *, status="in_progress"):
    """A test-e2e.yml run as the Actions runs listing returns it."""
    return {
        "id": run_id, "status": status, "name": "E2E test with video recording",
        "path": ".github/workflows/test-e2e.yml", "event": "workflow_dispatch",
        "display_title": f"cmuxTests/Other{run_id} on {runner} @ {'c' * 40} [x{run_id}]",
    }


def pr_run(run_id, *, status="in_progress"):
    """A pull request ci.yml run as the Actions runs listing returns it."""
    return {"id": run_id, "status": status, "name": "CI", "event": "pull_request",
            "path": ".github/workflows/ci.yml", "display_title": "fix something"}


def queue(*, small=0, large=0, old=0, small_running=10, large_running=0, old_running=10,
          large_reserved=0, small_reserved=0, e2e_since=(), pr_since=0, age=5):
    """What the pool reads cost: the janitor's per-pool snapshot and the runs since it.

    The 6vcpu macOS 26 and macOS 15 pools run full by default, like on
    2026-09-24; the 12vcpu pool is idle unless told otherwise.
    """
    return {
        "age": age,
        "pools": {
            SMALL: {"queued": small, "running": small_running, "reserved_queued": small_reserved},
            LARGE: {"queued": large, "running": large_running, "reserved_queued": large_reserved},
            OLD: {"queued": old, "running": old_running},
        },
        "e2e_runs": [e2e_run(runner, 500 + n) for n, runner in enumerate(e2e_since)],
        "pr_runs": [pr_run(600 + n) for n in range(pr_since)],
    }


IDLE = json.dumps(queue())
BUSY_LARGE = json.dumps(queue(large=3))
FAKE_GH =r'''#!/usr/bin/env python3
import json, os, pathlib, re, sys
args = sys.argv[1:]
root = pathlib.Path(os.environ["LAUNCHER_TEST_DIR"])
with (root / "calls.jsonl").open("a") as f:
    f.write(json.dumps(args) + "\n")
if args[0] == "api" and "/actions/" in args[-1]:
    # The runner-pool decision's queue reads: the janitor snapshot and the
    # runs since it. No LAUNCHER_QUEUE means the janitor published nothing.
    if os.environ.get("LAUNCHER_QUEUE_FAIL"):
        sys.exit(1)
    import datetime, io, zipfile
    queue = json.loads(os.environ.get("LAUNCHER_QUEUE", "null"))
    now = datetime.datetime.now(datetime.timezone.utc)
    stamp = lambda minutes: (now - datetime.timedelta(minutes=minutes)).strftime("%Y-%m-%dT%H:%M:%SZ")
    endpoint = args[-1]
    if "/actions/runs?head_sha=" in endpoint:
        # CI runs of the tested commit, for reusing their app-host products.
        print(json.dumps({"workflow_runs": json.loads(os.environ.get("LAUNCHER_CI_RUNS", "[]"))}))
    elif re.search(r"/actions/runs/[0-9]+/artifacts", endpoint):
        # LAUNCHER_CI_ARTIFACTS_AFTER: what later listings return, as products appear.
        seen = root / "artifact-reads"
        later = seen.exists() and "LAUNCHER_CI_ARTIFACTS_AFTER" in os.environ
        seen.touch()
        name = "LAUNCHER_CI_ARTIFACTS_AFTER" if later else "LAUNCHER_CI_ARTIFACTS"
        print(json.dumps({"artifacts": json.loads(os.environ.get(name, "[]"))}))
    elif re.search(r"/actions/runs/[0-9]+/jobs", endpoint):
        print(json.dumps({"jobs": json.loads(os.environ.get("LAUNCHER_CI_JOBS", "[]"))}))
    elif re.search(r"/actions/runs/[0-9]+$", endpoint):
        print(json.dumps({"status": os.environ.get("LAUNCHER_CI_STATUS", "completed")}))
    elif "/actions/artifacts?" in endpoint:
        artifacts = [] if queue is None else [{
            "id": 77, "expired": False, "created_at": stamp(queue["age"] - 1),
            "archive_download_url": "https://api.github.com/unused",
            "workflow_run": {"head_branch": "main", "repository_id": 1, "head_repository_id": 1},
        }]
        print(json.dumps({"artifacts": artifacts}))
    elif "/actions/artifacts/77/zip" in endpoint:
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, "w") as bundle:
            bundle.writestr("macos-pool-load.json", json.dumps(
                {"version": 1, "generated_at": stamp(queue["age"]), "pools": queue["pools"]}))
        sys.stdout.buffer.write(archive.getvalue())
    elif "/workflows/test-e2e.yml/runs?" in endpoint:
        print(json.dumps({"workflow_runs": queue["e2e_runs"]}))
    elif "/workflows/ci.yml/runs?" in endpoint:
        print(json.dumps({"workflow_runs": queue["pr_runs"]}))
    else:
        sys.exit(2)
elif args[0] == "api":
    if os.environ.get("LAUNCHER_MISSING_COMMIT"):
        sys.exit(1)
    print(json.dumps({"sha": "b" * 40 if "topic%2Ffix" in args[1] else "a" * 40}))
elif args[:2] == ["workflow", "run"]:
    fields = dict(arg.split("=", 1) for arg in args if "=" in arg)
    (root / "dispatch.json").write_text(json.dumps(fields))
elif args[:2] == ["variable", "list"]:
    print(os.environ.get("LAUNCHER_VARIABLES", "[]"))
elif args[:2] == ["run", "list"]:
    if "conclusion" in " ".join(args):
        # The pre-dispatch repeat guard asks for conclusions; the post-dispatch
        # correlation does not. Key on that rather than on call ordering.
        print(os.environ.get("LAUNCHER_PRIOR_RUNS", "[]"))
        sys.exit(0)
    fields = json.loads((root / "dispatch.json").read_text())
    print(json.dumps([
        {"databaseId": 999, "displayTitle": "someone else's newer run", "url": "https://github.com/manaflow-ai/cmux/actions/runs/999"},
        {"databaseId": 123, "displayTitle": fields["test_filter"] + " on mac @ " + fields.get("ref", "main") + " [" + fields.get("dispatch_id", "") + "]", "url": "https://github.com/manaflow-ai/cmux/actions/runs/123"}
    ]))
elif args[:2] == ["run", "watch"]:
    sys.exit(int(os.environ.get("LAUNCHER_WATCH_STATUS", "0")))
elif args[:2] == ["run", "view"]:
    if "--log-failed" in args:
        if os.environ.get("LAUNCHER_FAILED_LOG_FAIL"):
            sys.exit(1)
        print(os.environ.get("LAUNCHER_FAILED_LOG", ""))
    else:
        print("failure")
else:
    sys.exit(2)
'''


def real_swift_testing_method():
    """One argument-free @Test method this checkout declares, found fresh."""
    spec = importlib.util.spec_from_file_location(
        "focused_test_selectors", ROOT / "scripts/ci/focused_test_selectors.py"
    )
    selectors = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(selectors)
    suite_re = re.compile(r"^(?:@\w+\s+)*(?:final\s+)?struct\s+(\w+Tests)\b", re.M)
    test_re = re.compile(r"^\s*@Test\s+func\s+(\w+)\(\)", re.M)
    for path in sorted((ROOT / "cmuxTests").glob("*.swift")):
        source = path.read_text(encoding="utf-8", errors="replace")
        suites, tests = suite_re.findall(source), test_re.findall(source)
        if len(suites) == 1 and tests:
            if f"{suites[0]}/{tests[0]}()" in selectors.source_inventory(ROOT, suites[0]):
                return suites[0], tests[0]
    raise AssertionError("no argument-free @Test method found under cmuxTests")


class FocusedLauncherTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        for name, source in {
            "gh": FAKE_GH,
            # `cat-file commit` answers for a pull request merge: base, then HEAD.
            "git": '#!/bin/sh\ncase "$*" in\n*status*) printf "%s" "${LAUNCHER_DIRTY:-}";;\n'
                   '*"cat-file commit"*) printf "tree t\\nparent %s\\nparent %s\\n\\nmerge\\n" "' + BASE + '" "' + HEAD + '";;\n'
                   # Product identities: equal for every revision with LAUNCHER_SAME_INPUTS, else unknown.
                   '*ls-tree*) [ -n "${LAUNCHER_SAME_INPUTS:-}" ] || exit 1; printf "100644 blob %s\\tSources/A.swift\\n" "' + "1" * 40 + '";;\n'
                   'show\\ *:*) cat "' + str(ROOT) + '/${2#*:}";;\n'
                   '*) printf "%s\\n" "' + HEAD + '";;\nesac\n',
            "sleep": "#!/bin/sh\nexit 0\n",
            # No shared waiter daemon unless a test says so: --wait falls back to gh.
            "glaeda-gh": '#!/bin/sh\nprintf "%s\\n" "$*" >> "$LAUNCHER_TEST_DIR/glaeda.calls"\nexit "${LAUNCHER_GLAEDA_STATUS:-3}"\n',
        }.items():
            path = self.bin / name
            path.write_text(source)
            path.chmod(0o755)
        self.env = {
            **os.environ,
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "LAUNCHER_TEST_DIR": str(self.root),
        }

    def launch(self, *args, **env):
        return subprocess.run(
            ["bash", str(ROOT / "scripts/run-e2e.sh"), *args],
            env={**self.env, **env}, text=True, capture_output=True,
        )

    def calls(self):
        path = self.root / "calls.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def dispatch(self):
        return json.loads((self.root / "dispatch.json").read_text())

    def test_default_dispatches_exact_local_commit_and_finds_its_own_run(self):
        result = self.launch("cmuxTests/ExampleTests")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], HEAD)
        self.assertTrue(self.dispatch()["dispatch_id"])
        self.assertEqual(self.dispatch()["record_video"], "false")
        self.assertIn("/actions/runs/123", result.stdout)
        self.assertNotIn("/actions/runs/999", result.stdout)

    def test_a_scenario_dispatches_the_dogfood_test_with_the_encoded_tour(self):
        import base64
        tour = {"steps": [{"shot": "start"}, {"key": "t", "modifiers": ["command"]}]}
        path = self.root / "tour.json"
        path.write_text(json.dumps(tour))
        result = self.launch("--scenario", str(path))
        self.assertEqual(result.returncode, 0, result.stderr)
        dispatch = self.dispatch()
        self.assertEqual(dispatch["test_filter"], "cmuxUITests/DogfoodScenarioUITests")
        self.assertEqual(json.loads(base64.b64decode(dispatch["dogfood_scenario"])), tour)

    def test_a_scenario_without_steps_is_refused_before_dispatch(self):
        path = self.root / "tour.json"
        path.write_text(json.dumps({"launch": {}}))
        result = self.launch("--scenario", str(path))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("steps", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists())

    def test_a_run_needs_a_selector_or_a_scenario(self):
        result = self.launch()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--scenario", result.stderr)

    def test_only_unpinned_runs_without_full_build_look_for_ci_products(self):
        for args in (["cmuxTests/ExampleTests"], ["cmuxTests/ExampleTests", "--full-build"],
                     ["cmuxTests/ExampleTests", "--runner", NEED_SMALL], ["ExampleUITests"],
                     ["ExampleUITests", "--full-build"], ["ExampleUITests", "--runner", NEED_SMALL]):
            with self.subTest(args=args):
                (self.root / "calls.jsonl").unlink(missing_ok=True)
                result = self.launch(*args)
                self.assertEqual(result.returncode, 0, result.stderr)
                looked = any("head_sha=" in call[-1] for call in self.calls() if call[:1] == ["api"])
                self.assertEqual(looked, args in (["cmuxTests/ExampleTests"], ["ExampleUITests"]))
                self.assertEqual(self.dispatch()["ref"], HEAD)

    PR_CI = {"id": 500, "path": ".github/workflows/ci.yml", "event": "pull_request", "status": "completed",
             "head_sha": HEAD, "created_at": "2026-09-25T00:00:00Z", "html_url": "https://x/runs/500",
             "head_repository": {"full_name": "manaflow-ai/cmux"},
             "referenced_workflows": [{"ref": "refs/pull/7/merge", "sha": MERGE}]}
    PRODUCTS = [{"id": 7, "name": "app-host-products-v1-k-1", "expired": False}]
    ADMISSION_26 = [{"name": "macos / macOS compile admission", "labels": [ROOT_MINI]}]

    def ci_env(self, run=None, *, artifacts=PRODUCTS, jobs=ADMISSION_26, status="completed"):
        return {
            "CMUX_CI_E2E_OWNED_UI": "1",
            "LAUNCHER_CI_RUNS": json.dumps([run or self.PR_CI]),
            "LAUNCHER_CI_ARTIFACTS": json.dumps(artifacts),
            "LAUNCHER_CI_JOBS": json.dumps(jobs),
            "LAUNCHER_CI_STATUS": status,
        }

    def adopt_only(self, **env):
        tour = self.root / "tour.json"
        tour.write_text(json.dumps({"steps": [{"shot": "start"}]}))
        return self.launch("--scenario", str(tour), "--adopt-only", **env)

    def test_adopt_only_dispatches_a_tour_onto_the_product_ci_compiled(self):
        result = self.adopt_only(**self.ci_env())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], MERGE)
        self.assertEqual(self.dispatch()["runner"], MINI)
        # test-e2e.yml fails before compiling if its own reuse still misses.
        self.assertEqual(self.dispatch()["require_adopted_product"], "true")

    def test_adopt_only_without_a_ci_run_exits_without_dispatching(self):
        result = self.adopt_only(**{**self.ci_env(), "LAUNCHER_CI_RUNS": "[]"})
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertIn("not compiling", result.stdout)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_adopt_main_dispatches_the_head_for_test_e2e_to_adopt_mains_product(self):
        tour = self.root / "tour.json"
        tour.write_text(json.dumps({"steps": [{"shot": "start"}]}))
        result = self.launch("--scenario", str(tour), "--adopt-only", "--adopt-main",
                             **{**self.ci_env(), "LAUNCHER_CI_RUNS": "[]"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["require_adopted_product"], "true")

    def test_adopt_main_needs_adopt_only(self):
        tour = self.root / "tour.json"
        tour.write_text(json.dumps({"steps": [{"shot": "start"}]}))
        result = self.launch("--scenario", str(tour), "--adopt-main", **self.ci_env())
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--adopt-main goes with --adopt-only", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_adopt_only_exits_when_ci_ends_without_products(self):
        building = {**self.PR_CI, "status": "in_progress"}
        result = self.adopt_only(**self.ci_env(building, artifacts=[], status="completed"))
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_adopt_only_reports_a_compile_landing_where_no_ui_run_can_load_it(self):
        building = {**self.PR_CI, "status": "in_progress"}
        unusable = [{"name": "macos / macOS compile admission", "labels": ["macos-15"]}]
        result = self.adopt_only(**self.ci_env(building, artifacts=[], jobs=unusable, status="in_progress"))
        self.assertEqual(result.returncode, 4, result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_adopt_only_exits_when_the_product_is_on_a_pool_ui_runs_cannot_use(self):
        result = self.adopt_only(**{**self.ci_env(), "CMUX_CI_E2E_OWNED_UI": ""})
        self.assertEqual(result.returncode, 4, result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_adopt_only_takes_ui_runs_on_the_default_runner(self):
        for args in (["cmuxTests/ExampleTests", "--adopt-only"], ["ExampleUITests", "--adopt-only", "--full-build"],
                     ["ExampleUITests", "--adopt-only", "--runner", SMALL]):
            with self.subTest(args=args):
                result = self.launch(*args)
                self.assertEqual(result.returncode, 2)
                self.assertIn("--adopt-only", result.stderr)

    def test_a_ui_run_of_a_pull_request_head_tests_the_merge_ci_compiled(self):
        result = self.launch("ExampleUITests", **self.ci_env())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], MERGE)
        self.assertIn(f"Testing {MERGE}, the merge of {HEAD}", result.stdout)
        self.assertEqual(self.dispatch()["record_video"], "true")
        # An owned std Mac compiled it; only an owned Mac of its class shares its toolchain.
        self.assertEqual(self.dispatch()["runner"], MINI)

    def test_a_merge_with_the_heads_product_inputs_keeps_the_head(self):
        result = self.launch("ExampleUITests", LAUNCHER_SAME_INPUTS="1", **self.ci_env())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], HEAD)
        self.assertNotIn("the merge of", result.stdout)
        self.assertEqual(self.dispatch()["runner"], MINI)

    def test_an_owned_product_is_not_adopted_while_ui_runs_stay_off_owned_macs(self):
        result = self.launch("ExampleUITests", **{**self.ci_env(), "CMUX_CI_E2E_OWNED_UI": ""})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], HEAD)
        self.assertNotEqual(self.dispatch().get("runner"), MINI)

    def test_a_failed_wait_for_the_heads_own_product_pins_no_pool(self):
        building = {**self.PR_CI, "status": "in_progress"}
        result = self.launch("ExampleUITests", LAUNCHER_SAME_INPUTS="1",
                             **self.ci_env(building, artifacts=[], status="completed"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], HEAD)
        self.assertNotEqual(self.dispatch().get("runner"), MINI)
        self.assertNotIn("the pool family", result.stdout)

    def test_a_blacksmith_product_keeps_the_ui_run_on_blacksmith_macos_26(self):
        for label in (SMALL, LARGE):
            with self.subTest(label):
                jobs = [{"name": "macos / macOS compile admission", "labels": [label]}]
                result = self.launch("ExampleUITests", **self.ci_env(jobs=jobs))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.dispatch()["ref"], MERGE)
                self.assertIn(self.dispatch()["runner"], (SMALL, LARGE))

    def test_a_ui_run_ignores_main_ci_dispatches_test_e2e_cannot_adopt(self):
        main_ci = {**self.PR_CI, "event": "workflow_dispatch", "status": "in_progress", "referenced_workflows": []}
        result = self.launch("ExampleUITests", **self.ci_env(main_ci, artifacts=[]))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], HEAD)
        self.assertNotIn("waiting", result.stdout)

    def test_a_ui_run_waits_for_products_ci_is_still_compiling(self):
        building = {**self.PR_CI, "status": "in_progress"}
        result = self.launch("ExampleUITests", **self.ci_env(building, artifacts=[], status="in_progress"),
                             LAUNCHER_CI_ARTIFACTS_AFTER=json.dumps(self.PRODUCTS))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("waiting for its app-host products", result.stdout)
        self.assertEqual(self.dispatch()["ref"], MERGE)

    def test_a_ui_run_stops_waiting_once_admission_lands_on_macos_15(self):
        building = {**self.PR_CI, "status": "in_progress"}
        jobs = [{"name": "macos / macOS compile admission", "labels": [OLD]}]
        result = self.launch("ExampleUITests", **self.ci_env(building, artifacts=[], jobs=jobs, status="in_progress"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("cannot use", result.stderr)
        self.assertEqual(self.dispatch()["ref"], HEAD)

    def test_a_ui_run_stops_waiting_once_admission_ends_without_products(self):
        # Run 36435812903: the fleet refused compile admission, and the run stayed
        # in progress only because its ui-tests job waited on this dispatch.
        building = {**self.PR_CI, "status": "in_progress"}
        jobs = [{"name": "macos / macOS compile admission", "labels": [MINI], "status": "completed",
                 "conclusion": "failure"}]
        result = self.launch("ExampleUITests", **self.ci_env(building, artifacts=[], jobs=jobs, status="in_progress"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("finished compile admission without app-host products", result.stderr)
        self.assertEqual(self.dispatch()["ref"], HEAD)

    def test_a_fallback_to_the_head_still_refuses_a_known_head_failure(self):
        building = {**self.PR_CI, "status": "in_progress"}
        result = self.launch("ExampleUITests", **self.ci_env(building, artifacts=[], status="completed"),
                             LAUNCHER_PRIOR_RUNS=self._prior("failure", selector="ExampleUITests"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already failed", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_a_ui_run_ignores_products_it_could_not_adopt(self):
        cases = {
            "fork": {"run": {**self.PR_CI, "head_repository": {"full_name": "someone/cmux"}}},
            "macos 15": {"jobs": [{"name": "macos / macOS compile admission", "labels": [OLD]}]},
            "owned xcode without a choice": {"jobs": [{"name": "macos / macOS compile admission",
                                                        "labels": ["glaeda-root-std-xcode-27.0"]}]},
            "no products": {"artifacts": []},
            "no recorded merge": {"run": {**self.PR_CI, "referenced_workflows": []}},
        }
        for name, overrides in cases.items():
            with self.subTest(name):
                result = self.launch("ExampleUITests", **self.ci_env(**overrides))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.dispatch()["ref"], HEAD)

    def test_a_ui_run_falls_back_to_the_head_when_ci_ends_without_products(self):
        building = {**self.PR_CI, "status": "in_progress"}
        result = self.launch("ExampleUITests", **self.ci_env(building, artifacts=[], status="completed"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], HEAD)
        self.assertIn(f"compiling {HEAD} instead", result.stderr)

    def test_full_build_tests_the_head_of_a_pull_request(self):
        result = self.launch("ExampleUITests", "--full-build", **self.ci_env())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], HEAD)

    def test_explicit_remote_ref_is_resolved_before_dispatch(self):
        result = self.launch("cmuxTests/ExampleTests/testOne", "--ref", "topic/fix")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], REMOTE_HEAD)

    def test_explicit_runner_reaches_the_workflow_dispatch(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/test-e2e.yml").read_text())
        choices = workflow["on" if "on" in workflow else True]["workflow_dispatch"]["inputs"]["runner"]["options"]
        for runner in choices:
            with self.subTest(runner=runner):
                result = self.launch("cmuxTests/ExampleTests", "--runner", runner)
                self.assertEqual(result.returncode, 0, result.stderr)
                # `auto` is decided here and named, so the title is exact.
                expected = SMALL if runner == "auto" else runner
                self.assertEqual(self.dispatch()["runner"], expected)

    def queue_reads(self):
        return [call for call in self.calls()
                if call[:1] == ["api"] and "/actions/" in call[-1] and "head_sha=" not in call[-1]]

    def routed(self, state, *args, **env):
        result = self.launch("cmuxTests/ExampleTests", *args, LAUNCHER_QUEUE=json.dumps(state), **env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertLessEqual(len(self.queue_reads()), 4)
        return self.dispatch()["runner"], result.stderr

    def test_an_idle_12vcpu_pool_never_takes_e2e_whatever_the_commit(self):
        # 12vcpu started nothing for 50 min (run 46162674498, 2026-11-28), so
        # it left E2E's auto pick: an idle 12vcpu pool still leaves the run on
        # 6vcpu, and the commit plays no part.
        for ref in ("topic/fix", "main"):
            with self.subTest(ref=ref):
                self.setUp()
                self.assertEqual(self.routed(queue(), "--ref", ref)[0], SMALL)

    def test_e2e_follows_the_pull_request_headroom_rule(self):
        # 6vcpu is E2E's only Blacksmith pool: 12vcpu's headroom or queue never moves the run.
        cases = [
            (queue(large_running=4), SMALL),               # a machine free on 12vcpu (5)
            (queue(large_running=5), SMALL),               # 12vcpu is full
            (queue(large=1, large_running=0), SMALL),      # a queued job fills that label
            (queue(large=5, small=4, large_running=5), SMALL),  # both labels are full
            (queue(large=1, small=9, large_running=5), SMALL),  # 12vcpu has the shorter queue
        ]
        for state, expected in cases:
            with self.subTest(pools=state["pools"]):
                self.setUp()
                self.assertEqual(self.routed(state)[0], expected)

    def test_a_release_or_nightly_job_never_sends_e2e_to_12vcpu(self):
        self.assertEqual(self.routed(queue(large=1, large_reserved=1))[0], SMALL)
        # A release or nightly job merely running on 12vcpu does not open it to E2E either.
        self.setUp()
        self.assertEqual(self.routed(queue(large_running=3))[0], SMALL)
        # Both macOS 26 pools reserved: stay on the default rather than guess.
        self.setUp()
        runner, stderr = self.routed(queue(large=1, large_reserved=1, small=1, small_reserved=1))
        self.assertEqual(runner, SMALL)
        self.assertIn("staying on", stderr)

    def test_e2e_never_takes_the_macos_15_pool(self):
        # Both macOS 26 pools backed up and macOS 15 idle: a pull request
        # would spill there; E2E takes the macOS 26 pool with fewer queued.
        state = queue(large=30, small=20, old=0, old_running=0)
        self.assertEqual(self.routed(state)[0], SMALL)

    def test_runs_since_the_snapshot_never_open_the_12vcpu_pool(self):
        # 2 running leaves 3 of 12vcpu's 5 machines free, yet no replay of
        # E2E or pull request runs sends an E2E run there.
        base = dict(large_running=2)
        for extra in (dict(e2e_since=[LARGE] * 2), dict(e2e_since=[LARGE] * 3),
                      dict(e2e_since=[SMALL] * 9), dict(pr_since=3), dict(pr_since=2)):
            with self.subTest(**extra):
                self.setUp()
                self.assertEqual(self.routed(queue(**base, **extra))[0], SMALL)

    def test_an_unreadable_or_stale_queue_keeps_e2e_on_6vcpu(self):
        result = self.launch("cmuxTests/ExampleTests", LAUNCHER_QUEUE=IDLE, LAUNCHER_QUEUE_FAIL="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["runner"], SMALL)
        self.assertIn("staying on", result.stderr)
        for state in (queue(age=60), None):
            with self.subTest(state=state):
                self.setUp()
                result = self.launch("cmuxTests/ExampleTests",
                                     **({"LAUNCHER_QUEUE": json.dumps(state)} if state else {}))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.dispatch()["runner"], SMALL)
                self.assertIn("no readable pool snapshot", result.stderr)

    def test_the_pull_request_order_and_threshold_are_repository_variables(self):
        variables = lambda **values: json.dumps([{"name": k, "value": v} for k, v in values.items()])
        self.assertEqual(self.routed(queue(small_running=0), LAUNCHER_VARIABLES=variables(
            CI_PR_POOL_ORDER=f"{SMALL},{LARGE}"))[0], SMALL)
        self.setUp()
        # 12vcpu first in the order and within the queue threshold still is not E2E's.
        self.assertEqual(self.routed(queue(large=4), LAUNCHER_VARIABLES=variables(
            CI_PR_POOL_MAX_QUEUED="5"))[0], SMALL)
        # An order without a macOS 26 pool, or an invalid one, never reads the queue.
        for order in (OLD, "not-a-pool"):
            with self.subTest(order=order):
                self.setUp()
                result = self.launch("cmuxTests/ExampleTests", LAUNCHER_QUEUE=IDLE,
                                     LAUNCHER_VARIABLES=variables(CI_PR_POOL_ORDER=order))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.dispatch()["runner"], SMALL)
                self.assertEqual(self.queue_reads(), [])

    def test_an_explicit_runner_is_never_rerouted(self):
        result = self.launch(
            "cmuxTests/ExampleTests", "--ref", "topic/fix",
            "--runner", NEED_SMALL, LAUNCHER_QUEUE=IDLE,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["runner"], NEED_SMALL)
        self.assertEqual(self.queue_reads(), [])

    def test_an_admin_runner_variable_is_never_overflowed(self):
        result = self.launch(
            "cmuxTests/ExampleTests", "--ref", "topic/fix", LAUNCHER_QUEUE=IDLE,
            LAUNCHER_VARIABLES=json.dumps([
                {"name": "MACOS_RUNNER_TESTS", "value": "blacksmith-6vcpu-macos-15"},
            ]),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("runner", self.dispatch())
        self.assertEqual(self.queue_reads(), [])

    def test_an_unpinned_dispatch_reuses_an_in_flight_run_on_6vcpu_not_12vcpu(self):
        # Auto lands on 6vcpu (or an owned Mac), so an in-flight 6vcpu run of
        # the same commit and filter answers it with no compile and no queue
        # read. A run on 12vcpu, which auto no longer picks and which started
        # nothing for 50 min (2026-11-28), is not waited on.
        for queue_state in (BUSY_LARGE, IDLE):
            with self.subTest(runner=LARGE, queue=queue_state):
                self.setUp()
                result = self.launch(
                    "cmuxTests/ExampleTests",
                    LAUNCHER_PRIOR_RUNS=self._live(runner=LARGE),
                    LAUNCHER_QUEUE=queue_state,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("reusing that run", result.stdout)
                self.assertEqual(self.dispatch()["runner"], SMALL)
        for runner in (SMALL,):
            for queue_state in (BUSY_LARGE, IDLE):
                with self.subTest(runner=runner, queue=queue_state):
                    self.setUp()
                    result = self.launch(
                        "cmuxTests/ExampleTests",
                        LAUNCHER_PRIOR_RUNS=self._live(runner=runner),
                        LAUNCHER_QUEUE=queue_state,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("reusing that run", result.stdout)
                    self.assertIn(f"on {runner}", result.stdout)
                    self.assertFalse((self.root / "dispatch.json").exists())
                    self.assertEqual(self.queue_reads(), [])

    def test_an_overlapping_run_on_12vcpu_does_not_block_an_unpinned_dispatch(self):
        # Auto never lands on 12vcpu now, so a run there cannot collide with this one.
        live = self._live(selector="cmuxTests/ExampleTests,cmuxTests/OtherTests", runner=LARGE)
        result = self.launch("cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=live)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["runner"], SMALL)

    def test_a_failure_on_the_12vcpu_pool_refuses_an_unpinned_repeat(self):
        result = self.launch(
            "cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=self._prior("failure", runner=LARGE),
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already failed", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_a_pinned_pool_ignores_a_run_on_the_other_macos_26_pool(self):
        result = self.launch(
            "cmuxTests/ExampleTests", "--runner", NEED_SMALL,
            LAUNCHER_PRIOR_RUNS=self._live(runner=NEED_LARGE),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["runner"], NEED_SMALL)

    def test_invalid_runner_is_rejected_before_github_access(self):
        result = self.launch("cmuxTests/ExampleTests", "--runner", "macos-15")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_dirty_default_checkout_does_not_dispatch(self):
        result = self.launch("cmuxTests/ExampleTests", LAUNCHER_DIRTY=" M Sources/App.swift")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "dispatch.json").exists())

    def test_explicit_remote_ref_does_not_claim_to_test_dirty_local_files(self):
        result = self.launch("ExampleUITests", "--ref", "topic/fix", LAUNCHER_DIRTY=" M local.txt")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], REMOTE_HEAD)
        self.assertEqual(self.dispatch()["record_video"], "true")

    def test_unpushed_commit_does_not_dispatch(self):
        result = self.launch("cmuxTests/ExampleTests", LAUNCHER_MISSING_COMMIT="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "dispatch.json").exists())

    def test_wait_preserves_failure_and_watches_matching_run(self):
        result = self.launch("cmuxTests/ExampleTests", "--wait", LAUNCHER_WATCH_STATUS="1")
        self.assertEqual(result.returncode, 1, result.stderr)
        watch = next(call for call in self.calls() if call[:2] == ["run", "watch"])
        self.assertIn("123", watch)
        self.assertNotIn("999", watch)

    def test_wait_uses_the_shared_waiter_when_it_answers(self):
        result = self.launch("cmuxTests/ExampleTests", "--wait", LAUNCHER_GLAEDA_STATUS="1")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("wait run manaflow-ai/cmux/123", (self.root / "glaeda.calls").read_text())
        self.assertFalse([call for call in self.calls() if call[:2] == ["run", "watch"]], "gh must not poll")

    def test_wait_falls_back_to_a_slow_poll_when_the_waiter_is_down(self):
        result = self.launch("cmuxTests/ExampleTests", "--wait", LAUNCHER_WATCH_STATUS="0")
        self.assertEqual(result.returncode, 0, result.stderr)
        polled = next(call for call in self.calls() if call[:2] == ["run", "watch"])
        self.assertEqual(polled[-2:], ["--interval", "300"])

    def test_rejects_invalid_selectors_before_dispatch(self):
        for selector in ("", "cmuxTests/", "cmuxTests/Example/extra/method", "cmuxTests/A\ndispatch_id=bad", "cmuxTests/A;echo bad"):
            with self.subTest(selector=selector):
                self.assertNotEqual(self.launch(selector).returncode, 0)
        self.assertFalse((self.root / "dispatch.json").exists())

    def test_swift_testing_call_suffixes_are_accepted_as_written(self):
        for selector in (
            "cmuxTests/ExampleTests/plain()",
            "cmuxTests/ExampleTests/parameterized(value:)",
            "cmuxTests/ExampleTests/unlabeled(_:_:)",
        ):
            with self.subTest(selector=selector):
                result = self.launch(selector)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.dispatch()["test_filter"], selector)

    def test_malformed_call_suffixes_are_rejected_before_dispatch(self):
        for selector in ("cmuxTests/ExampleTests/plain(value)", "cmuxTests/ExampleTests/plain(value:",
                         "cmuxTests/ExampleTests/plain(:)"):
            with self.subTest(selector=selector):
                result = self.launch(selector)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Suite/method()", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists())

    def test_a_declared_swift_testing_method_is_dispatched_with_its_suffix(self):
        # `Suite/method` matches no Swift Testing test, and xcodebuild reports
        # that as a successful run of zero tests. Use a real declaration so the
        # launcher is proven against the tree it actually reads.
        suite, method = real_swift_testing_method()
        result = self.launch(f"cmuxTests/{suite}/{method}")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["test_filter"], f"cmuxTests/{suite}/{method}()")
        self.assertIn(f"cmuxTests/{suite}/{method}()", result.stderr)

    def test_batched_filters_dispatch_one_run_against_one_compile(self):
        result = self.launch("cmuxTests/AlphaTests", "cmuxTests/BetaTests")
        self.assertEqual(result.returncode, 0, result.stderr)
        # One dispatch, one comma-joined filter: the workflow expands it into
        # several -only-testing: flags and compiles once.
        self.assertEqual(self.dispatch()["test_filter"], "cmuxTests/AlphaTests,cmuxTests/BetaTests")
        self.assertEqual(self.dispatch()["ref"], HEAD)
        self.assertEqual(self.dispatch()["record_video"], "false")

    def test_a_batch_too_long_for_the_concurrency_group_is_refused_before_dispatch(self):
        # test-e2e.yml keys its concurrency group on runner, ref and the whole
        # filter. GitHub rejects a group over 400 characters as a workflow file
        # issue: the run starts with no jobs and nothing says why.
        workflow = (ROOT / ".github/workflows/test-e2e.yml").read_text()
        self.assertIn(
            "group: e2e-${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || "
            "((!inputs.runner || inputs.runner == 'auto') && (vars.MACOS_RUNNER_TESTS || '"
            "blacksmith-6vcpu-macos-26') || inputs.runner) }}-${{ inputs.ref || github.ref_name }}-${{ inputs.test_filter }}",
            workflow,
            "the dispatcher's length check copies this group; update both together",
        )
        suite = "cmuxTests/AppDelegateEqualizeSplitsShortcutTests/"
        selectors = [suite + f"testConfigurationReloadCase{n}RemainsActiveUntilAsyncReconciliationCompletes()" for n in range(3)]
        # Three selectors: the filter alone is 377 characters, under 400, but
        # the whole group is 448. A check on the filter alone would let it through.
        result = self.launch(*selectors)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("split", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists())

        result = self.launch(*selectors[:2])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["test_filter"], ",".join(selectors[:2]))

    def test_batched_ui_filters_keep_video_recording(self):
        result = self.launch("cmuxUITests/AlphaUITests", "BetaUITests")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["test_filter"], "cmuxUITests/AlphaUITests,BetaUITests")
        self.assertEqual(self.dispatch()["record_video"], "true")

    def test_rejects_batches_that_mix_targets_or_repeat_entries(self):
        for entries in (
            ("cmuxTests/AlphaTests", "cmuxUITests/BetaUITests"),
            ("cmuxTests/AlphaTests", "BetaUITests"),
            ("cmuxTests/AlphaTests", "cmuxTests/AlphaTests"),
            ("cmuxTests/AlphaTests", "cmuxTests/"),
        ):
            with self.subTest(entries=entries):
                self.assertNotEqual(self.launch(*entries).returncode, 0)
        self.assertFalse((self.root / "dispatch.json").exists())

    def test_rejects_invalid_or_missing_options(self):
        for args in (("--timeout", "0"), ("--timeout", "bad"), ("--ref",), ("--unknown",)):
            with self.subTest(args=args):
                self.assertNotEqual(self.launch("ExampleTests", *args).returncode, 0)
        self.assertFalse((self.root / "dispatch.json").exists())
    def _prior(self, conclusion, *, selector="cmuxTests/ExampleTests", commit=HEAD, runner="mac",
               workflow_ref="main", count=1):
        return json.dumps([{
            "databaseId": 555,
            "displayTitle": f"{selector} on {runner} @ {commit} [deadbeef]",
            "headBranch": workflow_ref,
            "conclusion": conclusion,
            "status": "completed",
            "url": "https://github.com/manaflow-ai/cmux/actions/runs/555",
        }] * count)

    def _live(self, *, selector="cmuxTests/ExampleTests", commit=HEAD,
              runner=DEFAULT_RUNNER, status="in_progress", workflow_ref="main"):
        return json.dumps([{
            "databaseId": 777,
            "displayTitle": f"{selector} on {runner} @ {commit} [deadbeef]",
            "headBranch": workflow_ref,
            "conclusion": None,
            "status": status,
            "url": "https://github.com/manaflow-ai/cmux/actions/runs/777",
        }])

    def test_failure_on_another_runner_allows_explicit_runner_proof(self):
        result = self.launch(
            "cmuxTests/ExampleTests", "--runner", NEED_SMALL,
            LAUNCHER_PRIOR_RUNS=self._prior("failure", runner=NEED_OLD),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["runner"], NEED_SMALL)

    def test_same_runner_failure_is_not_overridden_by_other_runner_success(self):
        prior = json.loads(self._prior("failure", runner=NEED_SMALL))
        prior += json.loads(self._prior("success", runner=NEED_OLD))
        result = self.launch(
            "cmuxTests/ExampleTests", "--runner", NEED_SMALL,
            LAUNCHER_PRIOR_RUNS=json.dumps(prior),
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already failed", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists())

    def test_explicit_auto_preserves_existing_repeat_guard(self):
        result = self.launch(
            "cmuxTests/ExampleTests", "--runner", "auto",
            LAUNCHER_PRIOR_RUNS=self._prior("failure", runner="blacksmith-6vcpu-macos-15"),
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already failed", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists())

    def test_repeat_of_a_failed_selector_at_the_same_commit_is_refused(self):
        result = self.launch(
            "cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=self._prior("failure")
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already failed", result.stderr)
        self.assertIn("actions/runs/555", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_batch_is_refused_when_any_entry_already_failed(self):
        # The batch shares one compile, so a single known-red selector makes
        # the whole dispatch a reprint of an answer we already have.
        result = self.launch(
            "cmuxTests/AlphaTests", "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._prior("failure"),
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cmuxTests/ExampleTests already failed", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_an_earlier_batch_counts_as_a_prior_attempt_for_each_entry(self):
        # A prior run named several selectors before " on ". Matching only a
        # title prefix would let batching bypass the guard entirely.
        prior = self._prior("failure", selector="cmuxTests/AlphaTests,cmuxTests/ExampleTests")
        result = self.launch("cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=prior)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already failed", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    MACHINE_LOG = (
        "build\tRun selected tests\t2026-09-27T10:45:36Z cmuxUITests-Runner[39090] Failed to initialize "
        "for UI testing: \"Timed out while enabling automation mode.\"\n"
        "build\tRun selected tests\t2026-09-27T10:45:40Z ** TEST EXECUTE FAILED **\n"
    )

    def test_a_machine_failure_is_dispatched_again_without_force(self):
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._prior("failure"), LAUNCHER_FAILED_LOG=self.MACHINE_LOG,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("before any test started", result.stdout)
        self.assertIn("Automation Mode", result.stdout)
        self.assertEqual(self.dispatch()["test_filter"], "cmuxTests/ExampleTests")

    def test_a_failure_where_a_test_started_is_still_refused(self):
        log = self.MACHINE_LOG + "Test Case '-[cmuxTests.ExampleTests testA]' started.\n"
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._prior("failure"), LAUNCHER_FAILED_LOG=log,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already failed", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_two_machine_failures_are_still_redispatched(self):
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._prior("failure", count=2), LAUNCHER_FAILED_LOG=self.MACHINE_LOG,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("before any test started", result.stdout)

    def test_an_unreadable_log_is_refused(self):
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._prior("failure"), LAUNCHER_FAILED_LOG_FAIL="1",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already failed", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_repeated_machine_failures_stop_redispatching(self):
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._prior("failure", count=3), LAUNCHER_FAILED_LOG=self.MACHINE_LOG,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already failed", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_force_dispatches_despite_an_earlier_failure(self):
        result = self.launch(
            "cmuxTests/ExampleTests", "--force",
            LAUNCHER_PRIOR_RUNS=self._prior("failure"),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["test_filter"], "cmuxTests/ExampleTests")

    def test_earlier_success_does_not_block_a_repeat(self):
        result = self.launch(
            "cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=self._prior("success")
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_failure_of_a_different_selector_does_not_block(self):
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._prior("failure", selector="cmuxTests/OtherTests"),
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_failure_at_a_different_commit_does_not_block(self):
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._prior("failure", commit="c" * 40),
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_identical_run_in_flight_is_reused_instead_of_dispatched(self):
        # Dispatching here would match the workflow's concurrency group and
        # cancel the run already compiling, restarting that compile from cold.
        result = self.launch(
            "cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=self._live()
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("actions/runs/777", result.stdout)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_queued_identical_run_is_reused(self):
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._live(status="queued"),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_reused_run_is_watched_and_reports_its_result(self):
        result = self.launch(
            "cmuxTests/ExampleTests", "--wait",
            LAUNCHER_PRIOR_RUNS=self._live(), LAUNCHER_WATCH_STATUS="1",
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn(["run", "watch", "--repo", "manaflow-ai/cmux", "777", "--exit-status", "--interval", "300"],
                      self.calls())
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_identical_batch_in_flight_is_reused_regardless_of_order(self):
        live = self._live(selector="cmuxTests/ExampleTests,cmuxTests/AlphaTests")
        result = self.launch(
            "cmuxTests/AlphaTests", "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=live,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_overlapping_in_flight_batch_is_refused_rather_than_duplicated(self):
        # A different batch does not share the concurrency group, so this would
        # pay a second full compile of identical source for an answer already
        # in flight. There is no single run to attach to, so refuse instead.
        live = self._live(selector="cmuxTests/ExampleTests,cmuxTests/OtherTests")
        result = self.launch("cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=live)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already in_progress", result.stderr)
        self.assertIn("actions/runs/777", result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_force_dispatches_over_an_in_flight_run(self):
        result = self.launch(
            "cmuxTests/ExampleTests", "--force", LAUNCHER_PRIOR_RUNS=self._live()
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["test_filter"], "cmuxTests/ExampleTests")

    def test_in_flight_run_at_a_different_commit_does_not_block(self):
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._live(commit="c" * 40),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["ref"], HEAD)

    def test_in_flight_run_on_another_runner_does_not_block_explicit_runner(self):
        result = self.launch(
            "cmuxTests/ExampleTests", "--runner", NEED_SMALL,
            LAUNCHER_PRIOR_RUNS=self._live(runner=NEED_OLD),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["runner"], NEED_SMALL)

    def test_a_run_on_another_runner_is_never_reused_as_the_answer(self):
        # The concurrency groups differ, so nothing would have been cancelled,
        # and under --wait attaching would report macOS 15's result to someone
        # who asked the default pool. Dispatch instead.
        result = self.launch(
            "cmuxTests/ExampleTests", "--wait",
            LAUNCHER_PRIOR_RUNS=self._live(runner="blacksmith-6vcpu-macos-latest"),
            LAUNCHER_WATCH_STATUS="0",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["test_filter"], "cmuxTests/ExampleTests")
        self.assertNotIn("actions/runs/777", result.stdout)

    def test_the_repository_variable_decides_which_runner_auto_means(self):
        variables = json.dumps([{"name": "MACOS_RUNNER_TESTS", "value": "warp-macos-15-arm64-6x"}])
        # The workflow literal is now the wrong answer, so a run named for it
        # must not be attached to...
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._live(), LAUNCHER_VARIABLES=variables,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.root / "dispatch.json").exists())
        # ...while a run named for the variable's value is.
        self.setUp()
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._live(runner="warp-macos-15-arm64-6x"),
            LAUNCHER_VARIABLES=variables,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_runs_of_another_workflow_definition_are_neither_reused_nor_refusing(self):
        # --workflow-ref tests a workflow change. A run of the same selector at
        # the same commit under another definition answers a different
        # question: attaching to it, or refusing because it failed, means the
        # definition under test never runs.
        for history in (
            self._live(workflow_ref="ci/other-definition"),
            self._live(selector="cmuxTests/ExampleTests,cmuxTests/OtherTests",
                       workflow_ref="ci/other-definition"),
            self._prior("failure", workflow_ref="ci/other-definition"),
        ):
            with self.subTest(history=history):
                (self.root / "dispatch.json").unlink(missing_ok=True)
                result = self.launch("cmuxTests/ExampleTests", "--workflow-ref", "ci/under-test",
                                     LAUNCHER_PRIOR_RUNS=history)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("reusing", result.stdout)
                self.assertEqual(self.dispatch()["test_filter"], "cmuxTests/ExampleTests")
        # The same definition still gets the guards, including the default one.
        result = self.launch("cmuxTests/ExampleTests", "--workflow-ref", "ci/under-test",
                             LAUNCHER_PRIOR_RUNS=self._live(workflow_ref="ci/under-test"))
        self.assertIn("reusing", result.stdout)
        result = self.launch("cmuxTests/ExampleTests",
                             LAUNCHER_PRIOR_RUNS=self._live(workflow_ref="ci/other-definition"))
        self.assertNotIn("reusing", result.stdout)

    def test_history_is_filtered_by_workflow_definition_on_the_server(self):
        # Dispatches from other refs must not push this definition's runs off
        # the one page the guards read.
        for extra, expected in (((), "main"), (("--workflow-ref", "ci/under-test"), "ci/under-test")):
            with self.subTest(workflow_ref=expected):
                (self.root / "calls.jsonl").unlink(missing_ok=True)
                result = self.launch("cmuxTests/ExampleTests", *extra, LAUNCHER_PRIOR_RUNS="[]")
                self.assertEqual(result.returncode, 0, result.stderr)
                guard_reads = [
                    call for call in self.calls()
                    if call[:2] == ["run", "list"] and any("conclusion" in arg for arg in call)
                ]
                self.assertEqual(len(guard_reads), 1, guard_reads)
                branch = guard_reads[0].index("--branch")
                self.assertEqual(guard_reads[0][branch + 1], expected)

    def test_a_workflow_job_passes_the_variable_it_cannot_list(self):
        # A job token cannot list variables. Passed in, the variable still
        # decides the runner, and the in-flight guard still attaches.
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._live(runner="warp-macos-15-arm64-6x"),
            LAUNCHER_VARIABLES="not json",
            CMUX_MACOS_RUNNER_TESTS="warp-macos-15-arm64-6x",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")
        self.assertNotIn(["variable", "list"], [call[:2] for call in self.calls()])
        # An unset variable arrives empty, and the workflow literal decides.
        self.setUp()
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._live(), LAUNCHER_VARIABLES="not json",
            CMUX_MACOS_RUNNER_TESTS="",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_the_focused_suite_job_passes_the_runner_variable(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/test-macos-suite.yml").read_text())
        steps = workflow["jobs"]["focused"]["steps"]
        wrapper = next(step for step in steps if "run-e2e.sh" in step.get("run", ""))
        self.assertEqual(
            wrapper["env"].get("CMUX_MACOS_RUNNER_TESTS"), "${{ vars.MACOS_RUNNER_TESTS }}"
        )
        # The kill switch, order and threshold too: without them the wrapper
        # would route on defaults after an admin changed them.
        for name in ("CI_E2E_LARGE_POOL_OVERFLOW", "CI_PR_POOL_ORDER", "CI_PR_POOL_MAX_QUEUED"):
            self.assertEqual(wrapper["env"].get("CMUX_" + name), "${{ vars.%s }}" % name)
        self.assertNotIn("SPLIT", json.dumps(wrapper["env"]))

    def test_the_kill_switch_keeps_e2e_on_6vcpu_without_reading_the_queue(self):
        result = self.launch(
            "cmuxTests/ExampleTests", LAUNCHER_QUEUE=IDLE,
            LAUNCHER_VARIABLES=json.dumps([
                {"name": "CI_E2E_LARGE_POOL_OVERFLOW", "value": "0"},
            ]),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["runner"], SMALL)
        self.assertEqual(self.queue_reads(), [])

    def test_a_workflow_job_passes_the_overflow_variables_it_cannot_list(self):
        result = self.launch(
            "cmuxTests/ExampleTests", LAUNCHER_QUEUE=IDLE,
            LAUNCHER_VARIABLES="not json",
            CMUX_MACOS_RUNNER_TESTS="", CMUX_CI_E2E_LARGE_POOL_OVERFLOW="0",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["runner"], SMALL)
        self.assertNotIn(["variable", "list"], [call[:2] for call in self.calls()])
        self.setUp()
        result = self.launch(
            "cmuxTests/ExampleTests", LAUNCHER_QUEUE=json.dumps(queue(small_running=0)),
            LAUNCHER_VARIABLES="not json",
            CMUX_MACOS_RUNNER_TESTS="", CMUX_CI_PR_POOL_ORDER=f"{SMALL},{LARGE}",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["runner"], SMALL)
        self.assertNotIn(["variable", "list"], [call[:2] for call in self.calls()])

    def test_a_run_without_a_dispatch_id_is_still_seen(self):
        # A run started from the GitHub UI shares the concurrency group and its
        # compile is just as real. Requiring the trailing "[" hid exactly the
        # runs these guards exist to protect.
        live = json.dumps([{
            "databaseId": 777,
            "displayTitle": f"cmuxTests/ExampleTests on {DEFAULT_RUNNER} @ {HEAD}",
            "headBranch": "main",
            "conclusion": None, "status": "in_progress",
            "url": "https://github.com/manaflow-ai/cmux/actions/runs/777",
        }])
        result = self.launch("cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=live)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("actions/runs/777", result.stdout)
        self.assertFalse((self.root / "dispatch.json").exists(), "must not dispatch")

    def test_an_unattachable_entry_dispatches_rather_than_blocking(self):
        # These guards are an economy measure, never a gate. An entry with no
        # id cannot be watched, so the caller gets the run they asked for.
        live = json.dumps([{
            "displayTitle": f"cmuxTests/ExampleTests on {DEFAULT_RUNNER} @ {HEAD} [deadbeef]",
            "headBranch": "main",
            "conclusion": None, "status": "in_progress", "url": "",
        }])
        result = self.launch("cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=live)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatch()["test_filter"], "cmuxTests/ExampleTests")

    def test_an_unknown_status_is_not_treated_as_occupying_a_runner(self):
        result = self.launch(
            "cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=self._live(status="")
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.root / "dispatch.json").exists())

    def test_unreadable_variables_dispatch_rather_than_guess_a_runner(self):
        result = self.launch(
            "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS=self._live(), LAUNCHER_VARIABLES="not json",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.root / "dispatch.json").exists())

    def test_a_malformed_history_payload_never_blocks_a_dispatch(self):
        for payload in ("null", '{"runs": []}', '[null, 3]'):
            with self.subTest(payload=payload):
                self.setUp()
                result = self.launch("cmuxTests/ExampleTests", LAUNCHER_PRIOR_RUNS=payload)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue((self.root / "dispatch.json").exists())

    def test_one_history_read_serves_every_selector_in_a_batch(self):
        # The guards used to re-list runs once per entry, spending shared
        # GitHub API budget to receive the same page back.
        result = self.launch(
            "cmuxTests/AlphaTests", "cmuxTests/ExampleTests",
            LAUNCHER_PRIOR_RUNS="[]",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        guard_reads = [
            call for call in self.calls()
            if call[:2] == ["run", "list"] and any("conclusion" in arg for arg in call)
        ]
        self.assertEqual(len(guard_reads), 1, guard_reads)




class RunDiscoveryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        spec = importlib.util.spec_from_file_location(
            "focused_dispatch", ROOT / "scripts/ci/dispatch-focused-test.py"
        )
        cls.dispatch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.dispatch)

    def test_normalize_entry_repairs_only_what_the_checkout_declares(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "cmuxTests").mkdir()
            (root / "cmuxTests/ModernTests.swift").write_text(
                "struct ModernTests {\n"
                "    @Test func plain() {}\n"
                "    @Test(arguments: [1]) func parameterized(value: Int) {}\n"
                "    @Test func run(a: Int) {}\n"
                "    @Test func run(b: Int) {}\n"
                "}\n"
            )
            normalize = self.dispatch.normalize_entry
            self.assertEqual(normalize("cmuxTests/ModernTests/plain", root)[0],
                             "cmuxTests/ModernTests/plain()")
            self.assertEqual(normalize("cmuxTests/ModernTests/parameterized", root)[0],
                             "cmuxTests/ModernTests/parameterized(value:)")
            self.assertEqual(normalize("cmuxTests/ModernTests/plain()", root),
                             ("cmuxTests/ModernTests/plain()", None))
            self.assertEqual(normalize("cmuxTests/ModernTests", root),
                             ("cmuxTests/ModernTests", None))
            # A name this checkout does not declare may exist at --ref; the
            # workflow's built inventory decides, so it passes through.
            for entry in ("cmuxTests/ModernTests/elsewhere", "cmuxTests/OtherTests/method",
                          "cmuxUITests/ModernTests/plain", "ModernTests/plain"):
                with self.subTest(entry=entry):
                    self.assertEqual(normalize(entry, root)[0], entry)
            with self.assertRaises(self.dispatch.selectors.AmbiguousSelector):
                normalize("cmuxTests/ModernTests/run", root)

    def test_runner_choices_match_the_workflow(self):
        # RUNNERS is read from the workflow (workflow_runner_choices), so the two cannot differ; this checks the
        # plain reader against PyYAML's reading of the same file.
        self.assertEqual(list(self.dispatch.RUNNERS), _workflow_runner_choices())
        self.assertIn(MINI, self.dispatch.OVERFLOW_POOLS)

    def test_the_runner_reader_takes_only_the_dispatch_runner_options(self):
        text = """on:
  push:
    branches: [main]
  workflow_dispatch:
    inputs:
      other:
        type: choice
        options:
          - not-a-runner
      runner:
        # a comment
        type: choice
        options:
          - auto
          - "blacksmith-6vcpu-macos-26"  # quoted, with a comment
          - glaeda-std-xcode-99.1
      after:
        default: x
jobs:
  runner:
    options:
      - never
"""
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "w.yml"
            path.write_text(text)
            self.assertEqual(self.dispatch.workflow_runner_choices(path),
                             ("auto", "blacksmith-6vcpu-macos-26", "glaeda-std-xcode-99.1"))
            self.assertEqual(list(self.dispatch.workflow_runner_choices(path)),
                             yaml.safe_load(text)[True]["workflow_dispatch"]["inputs"]["runner"]["options"])
            # The list at the key's own indent, a trailing comment on a key, and a flow list.
            same_indent = text.replace("        options:\n          - auto\n          - \"blacksmith",
                                       "        options:\n        - auto\n        - \"blacksmith").replace(
                "          - glaeda-std-xcode-99.1", "        - glaeda-std-xcode-99.1").replace(
                "      runner:\n", "      runner:  # the pool\n")
            for variant in (same_indent, text.replace(
                    "        options:\n          - auto\n          - \"blacksmith-6vcpu-macos-26\"  # quoted, with a comment\n"
                    "          - glaeda-std-xcode-99.1\n",
                    "        options: [auto, \"blacksmith-6vcpu-macos-26\", glaeda-std-xcode-99.1]\n")):
                with self.subTest(variant=variant[150:260]):
                    self.assertNotEqual(variant, text)
                    path.write_text(variant)
                    self.assertEqual(self.dispatch.workflow_runner_choices(path),
                                     ("auto", "blacksmith-6vcpu-macos-26", "glaeda-std-xcode-99.1"))
                    self.assertEqual(list(self.dispatch.workflow_runner_choices(path)),
                                     yaml.safe_load(variant)[True]["workflow_dispatch"]["inputs"]["runner"]["options"])
            path.write_text("on:\n  workflow_dispatch:\n    inputs: {}\n")
            with self.assertRaises(SystemExit):
                self.dispatch.workflow_runner_choices(path)
            with self.assertRaisesRegex(SystemExit, "cannot read"):
                self.dispatch.workflow_runner_choices(Path(tmp) / "missing.yml")

    def test_waits_for_matching_dispatch_without_choosing_another_run(self):
        other = {"databaseId": 999, "displayTitle": "Other on mac @ " + HEAD + " [other]"}
        own = {"databaseId": 123, "displayTitle": "cmuxTests/Example on mac @ " + HEAD + " [mine]"}
        with mock.patch.object(self.dispatch, "output", side_effect=[json.dumps([other]), json.dumps([other, own])]), mock.patch.object(self.dispatch, "wait_for_retry", return_value=False) as wait:
            result = self.dispatch.find_run(HEAD, "cmuxTests/Example", "mine")
        self.assertEqual(result["databaseId"], 123)
        wait.assert_called_once_with(mock.ANY, 1)

    def test_missing_dispatch_fails_without_redispatching(self):
        with mock.patch.object(self.dispatch, "output", return_value="[]") as output, mock.patch.object(self.dispatch, "wait_for_retry", return_value=False) as wait:
            with self.assertRaisesRegex(ValueError, "before dispatching again"):
                self.dispatch.find_run(HEAD, "cmuxTests/Example", "mine")
        self.assertEqual(output.call_count, 12)
        self.assertEqual(wait.call_count, 11)
        self.assertTrue(all(call.args[1:3] == ("run", "list") for call in output.call_args_list))

    def test_cancellation_interrupts_discovery(self):
        cancelled = threading.Event()
        cancelled.set()
        with mock.patch.object(self.dispatch, "output", return_value="[]"):
            with self.assertRaisesRegex(ValueError, "cancelled"):
                self.dispatch.find_run(
                    HEAD, "cmuxTests/Example", "mine", cancel_event=cancelled
                )

    def test_cancellation_terminates_inflight_command(self):
        cancelled = threading.Event()
        timer = threading.Timer(0.1, cancelled.set)
        timer.start()
        try:
            with self.assertRaisesRegex(ValueError, "cancelled"):
                self.dispatch.output(
                    self.dispatch.sys.executable,
                    "-c",
                    "import time; time.sleep(30)",
                    timeout=60,
                    cancel_event=cancelled,
                )
        finally:
            timer.cancel()

    def test_cancellation_scope_handles_sigint_and_restores_handlers(self):
        original = self.dispatch.signal.getsignal(self.dispatch.signal.SIGINT)
        with self.dispatch.cancellation_scope() as cancelled:
            self.dispatch.signal.raise_signal(self.dispatch.signal.SIGINT)
            self.assertTrue(cancelled.is_set())
        self.assertIs(self.dispatch.signal.getsignal(self.dispatch.signal.SIGINT), original)

    def test_ambiguous_dispatch_fails(self):
        run = {"databaseId": 123, "displayTitle": "cmuxTests/Example on mac @ " + HEAD + " [mine]"}
        with mock.patch.object(self.dispatch, "output", return_value=json.dumps([run, run])):
            with self.assertRaisesRegex(ValueError, "refusing to guess"):
                self.dispatch.find_run(HEAD, "cmuxTests/Example", "mine")


NOW = __import__("datetime").datetime(2026, 9, 24, 12, 0, tzinfo=__import__("datetime").timezone.utc)


def snapshot_of(state, now=NOW):
    generated = now - __import__("datetime").timedelta(minutes=state["age"])
    return {"version": 1, "generated_at": generated.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "pools": state["pools"]}


class FakeActions:
    """Serves the janitor snapshot and the runs since it, and counts every request."""

    def __init__(self, state=None, *, fail=False):
        self.state = state
        self.fail = fail
        self.paths = []

    def _call(self, path):
        self.paths.append(path)
        if self.fail:
            raise RuntimeError(f"GET {path} failed (503)")

    def snapshot(self, *, now):
        self._call("artifacts")
        if self.state is None:
            return None
        self._call("artifact zip")
        return snapshot_of(self.state, now)

    def runs_since(self, workflow, since, **filters):
        self._call(f"{workflow} runs")
        return self.state["e2e_runs"]

    def pull_request_runs_since(self, since, *, exclude_run_id):
        self._call("ci.yml runs")
        # Runs with a created_at are filtered like the API's created>= query.
        runs = [run for run in self.state["pr_runs"] if str(run.get("created_at") or since) >= since]
        return self.pool.pr_runner_pool.count_in_flight(runs, exclude_run_id=exclude_run_id)


class WorkflowRunnerPoolTests(unittest.TestCase):
    """E2E takes a macOS 26 pool by pull request CI's rule.

    #14132 kept `auto` on 6vcpu unless four other E2E runs waited there and
    12vcpu was idle. Every Blacksmith pool is sponsored, so E2E now prefers
    12vcpu like pull requests do, yields only to a queued release or nightly
    job, and still fails safe to 6vcpu.
    """

    COMMITS = ["0123456789abcdef0123456789abcdef0123456" + digit for digit in "0123456789abcdef"]

    @classmethod
    def setUpClass(cls):
        cls.workflow = yaml.safe_load((ROOT / ".github/workflows/test-e2e.yml").read_text())
        cls.jobs = cls.workflow["jobs"]
        spec = importlib.util.spec_from_file_location(
            "e2e_runner_pool", ROOT / "scripts/ci/e2e_runner_pool.py"
        )
        cls.pool = importlib.util.module_from_spec(spec)
        # dataclasses resolves a field's module through sys.modules.
        __import__("sys").modules.setdefault("e2e_runner_pool", cls.pool)
        spec.loader.exec_module(cls.pool)
        FakeActions.pool = cls.pool
        spec = importlib.util.spec_from_file_location(
            "focused_dispatch_pool", ROOT / "scripts/ci/dispatch-focused-test.py"
        )
        cls.dispatch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.dispatch)

    def decide(self, state, *, variable="", overflow="", order="", max_queued="",
               requested="auto", fail=False, exclude_run_id=None):
        client = FakeActions(state, fail=fail)
        calls = []

        def measure():
            calls.append(1)
            return self.pool.measure_load(client, now=NOW, exclude_run_id=exclude_run_id)

        label = self.pool.resolve(
            requested, variable, overflow=overflow, order=order, max_queued=max_queued,
            measure=measure, now=NOW,
        )
        return label, calls, client

    def test_the_rule_matches_pull_requests(self):
        pr = self.pool.pr_runner_pool
        self.assertEqual(self.pool.settings("", ""), pr.Settings())
        self.assertEqual(pr.Settings().order[:2], (LARGE, SMALL))
        # Pull request CI keeps 12vcpu; E2E takes only 6vcpu of the Blacksmith pools.
        self.assertEqual(set(self.pool.E2E_POOLS), {SMALL})
        self.assertIn(LARGE, self.pool.BLACKSMITH_NO_UI)
        cases = [
            (queue(), SMALL),
            (queue(large_running=4), SMALL),            # one of 12vcpu's 5 machines free
            (queue(large_running=5), SMALL),            # full
            (queue(large=4, small=9, large_running=5), SMALL),  # both full; 12vcpu's queue is shorter
            (queue(large=6, small=4, large_running=5), SMALL),
            (queue(large=1, large_reserved=1), SMALL),
            (None, SMALL),                               # no snapshot
        ]
        for state, expected in cases:
            with self.subTest(state=state and state["pools"]):
                self.assertEqual(self.decide(state)[0], expected)

    def test_it_is_the_pull_request_decision_limited_to_macos_26(self):
        # Same answer as pr_runner_pool for the same queue, except that a
        # pull request may take 12vcpu or spill to macOS 15 and E2E may not.
        pr = self.pool.pr_runner_pool
        for state in (queue(), queue(large=3), queue(large=9, small=9, old=0, old_running=0)):
            with self.subTest(pools=state["pools"]):
                ours = self.decide(state)[0]
                theirs = pr.decide(snapshot_of(state), pr.Settings(), now=NOW, xcode_pins={},
                                   auto_xcode=True).runner
                if theirs in self.pool.E2E_POOLS:
                    self.assertEqual(ours, theirs)
                else:
                    self.assertIn(theirs, (LARGE, OLD))
                    self.assertIn(ours, self.pool.E2E_POOLS)
        self.assertEqual(pr.decide(snapshot_of(queue()), pr.Settings(), now=NOW, xcode_pins={},
                                   auto_xcode=True).runner, LARGE)

    def test_settings_are_the_pull_request_variables_and_invalid_values_fail_safe(self):
        self.assertEqual(self.decide(queue(small_running=0), order=f"{SMALL},{LARGE}")[0], SMALL)
        self.assertEqual(self.decide(queue(large=4), max_queued="5")[0], SMALL)
        self.assertEqual(self.decide(queue(large=1), max_queued="1")[0], SMALL)
        for order, max_queued in (("nope", ""), (f"{LARGE},{LARGE}", ""), ("", "-1"), ("", "x"), (OLD, "")):
            with self.subTest(order=order, max_queued=max_queued):
                label, calls, _ = self.decide(queue(), order=order, max_queued=max_queued)
                self.assertEqual(label, SMALL)
                self.assertEqual(calls, [], "an unusable setting must not read the queue")

    def test_the_kill_switch_never_reads_the_queue(self):
        label, calls, _ = self.decide(queue(), overflow="0")
        self.assertEqual((label, calls), (SMALL, []))
        for value in ("", "1", "yes"):
            with self.subTest(value=value):
                # Routing on reads the queue, yet never picks 12vcpu.
                label, calls, _ = self.decide(queue(), overflow=value)
                self.assertEqual((label, len(calls)), (SMALL, 1))

    def test_any_measurement_error_fails_safe(self):
        label, calls, client = self.decide(queue(), fail=True)
        self.assertEqual((label, len(calls), len(client.paths)), (SMALL, 1, 1))
        for error in (RuntimeError("503"), ValueError("bad json"), KeyError("workflow_runs")):
            with self.subTest(error=error):
                def measure(error=error):
                    raise error
                self.assertEqual(self.pool.resolve("auto", "", overflow="", order="", max_queued="",
                                                   measure=measure, now=NOW), SMALL)

    def test_an_explicit_choice_or_admin_variable_is_never_rerouted(self):
        for requested in (SMALL, LARGE, OLD, MINI):
            with self.subTest(requested=requested):
                label, calls, _ = self.decide(queue(), requested=requested)
                self.assertEqual((label, calls), (requested, []))
        label, calls, _ = self.decide(queue(), variable=OLD)
        self.assertEqual((label, calls), (OLD, []))

    def test_an_explicit_owned_pool_takes_its_root_runners(self):
        # glaeda gives an E2E build a canonical root: on the pool label a non-root runner took it, and two such
        # builds held both of a mini's roots while its root runner's compile admission waited (2026-09-28)
        root = ROOT_MINI
        for slots, want in (({MINI: 8, root: 4}, root), ({MINI: 8}, MINI), ({MINI: 8, root: 0}, MINI)):
            with self.subTest(slots=slots):
                label = self.pool.resolve(MINI, "", overflow="", order="", max_queued="", measure=lambda: None,
                                          now=NOW, owned_slots=json.dumps(slots),
                                          pr_xcode_app=XCODE_APP)
                self.assertEqual(label, want)
        self.assertEqual(self.pool.resolve(root, "", overflow="", order="", max_queued="", measure=lambda: None,
                                           now=NOW, owned_slots=json.dumps({root: 4})), root)

    def test_the_commit_does_not_decide(self):
        for commit in self.COMMITS:
            with self.subTest(commit=commit):
                self.assertEqual(self.decide(queue())[0], SMALL)
                self.assertEqual(self.decide(queue(large=3))[0], SMALL)

    def test_measurement_costs_at_most_four_api_calls(self):
        self.assertEqual(self.pool.MAX_API_CALLS, 4)
        for state in (queue(), queue(e2e_since=[LARGE] * 9, pr_since=9), None):
            with self.subTest(state=state and state["pools"]):
                _, _, client = self.decide(state)
                self.assertLessEqual(len(client.paths), self.pool.MAX_API_CALLS)

    def test_runs_since_the_snapshot_are_replayed(self):
        load = self.pool.measure_load(FakeActions(queue(
            e2e_since=[LARGE, LARGE, SMALL, OLD], pr_since=3)), now=NOW)
        self.assertEqual(dict(load.e2e_since), {LARGE: 2, SMALL: 1, OLD: 1})
        self.assertEqual(load.pull_requests_since, 3)
        # Finished runs hold no pool, and the deciding run is not its own demand.
        state = queue(e2e_since=[LARGE, LARGE])
        state["e2e_runs"][0]["status"] = "completed"
        load = self.pool.measure_load(FakeActions(state), now=NOW, exclude_run_id=501)
        self.assertEqual(dict(load.e2e_since), {})
        # Replayed pull request runs are charged to the label they take;
        # however few fill 12vcpu, E2E stays on 6vcpu.
        crowded = queue(large_running=3, pr_since=2)
        self.assertEqual(self.decide(crowded)[0], SMALL)
        self.assertEqual(self.decide(queue(large_running=3, pr_since=1))[0], SMALL)

    def test_pull_request_runs_stay_on_their_lane_when_routing_is_off(self):
        pr = self.pool.pr_runner_pool
        snap = snapshot_of(queue(large_running=2))
        load = self.pool.PoolLoad(snap, {}, 5)
        self.assertEqual(self.pool.decide(load, pr.Settings(), now=NOW).runner, SMALL)
        for settings in ({"lane": SMALL, "overflow": "0"}, {"lane": OLD, "overflow": ""}):
            with self.subTest(settings=settings):
                load = self.pool.PoolLoad({**snap, "settings": settings}, {}, 5)
                self.assertEqual(self.pool.decide(load, pr.Settings(), now=NOW).runner, SMALL)

    def test_a_malformed_snapshot_keeps_the_default_instead_of_failing(self):
        state = queue()
        bad = dict(snapshot_of(state), generated_at="2026-09-24T11:55:00")  # no zone

        class Client(FakeActions):
            def snapshot(self, *, now):
                return bad

        label = self.pool.resolve("auto", "", overflow="", order="", max_queued="",
                                  measure=lambda: self.pool.measure_load(Client(state), now=NOW), now=NOW)
        self.assertEqual(label, SMALL)

    def test_the_dispatcher_reads_the_queue_through_the_pull_request_client(self):
        # One rule, one client shape: run-e2e.sh subclasses pull request CI's
        # pool client and only swaps its transport for `gh api`.
        self.assertTrue(issubclass(self.dispatch.GhApi, self.pool.pr_runner_pool.GitHub))
        state = queue()
        now = __import__("datetime").datetime.now(__import__("datetime").timezone.utc)
        artifact = {"id": 77, "expired": False, "created_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
                    "archive_download_url": "https://api.github.com/unused",
                    "workflow_run": {"head_branch": "main", "repository_id": 1, "head_repository_id": 1}}
        archive = __import__("io").BytesIO()
        with __import__("zipfile").ZipFile(archive, "w") as bundle:
            bundle.writestr("macos-pool-load.json", json.dumps(snapshot_of(state, now)))

        def gh(*command, **kwargs):
            endpoint = command[-1]
            if "/actions/artifacts?" in endpoint:
                return json.dumps({"artifacts": [artifact]})
            return json.dumps({"workflow_runs": []})

        variables = {"CMUX_MACOS_RUNNER_TESTS": "", "CMUX_CI_E2E_LARGE_POOL_OVERFLOW": ""}
        with mock.patch.dict(os.environ, variables), \
                mock.patch.object(self.dispatch, "output", side_effect=gh) as output, \
                mock.patch.object(self.dispatch.subprocess, "check_output",
                                  return_value=archive.getvalue()) as download:
            label = self.dispatch.routed_runner(SMALL)
        self.assertEqual(label, SMALL)
        self.assertEqual(output.call_count + download.call_count, 4)
        for call in output.call_args_list + download.call_args_list:
            command = call.args if call.args and isinstance(call.args[0], str) else call.args[0]
            self.assertEqual(tuple(command[:4]), ("gh", "api", "--method", "GET"))
            self.assertTrue(command[4].startswith("repos/manaflow-ai/cmux/actions/"), command)
        with mock.patch.dict(os.environ, variables), mock.patch.object(
                self.dispatch, "output", side_effect=subprocess.CalledProcessError(1, "gh")):
            self.assertEqual(self.dispatch.routed_runner(SMALL), SMALL)

    # Workflow wiring ------------------------------------------------------

    def pool_step(self):
        steps = self.jobs["runner"]["steps"]
        return next(step for step in steps if "e2e_runner_pool.py" in step.get("run", ""))

    def run_pool_step(self, *, requested="auto", variable="", overflow="", order="",
                      max_queued="", attempt="1"):
        """Run the workflow's own step script with the values GitHub would pass.

        No token reaches it, so a decision that reads the queue fails safe.
        """
        step = self.pool_step()
        env = {k: v for k, v in os.environ.items() if k not in ("GH_TOKEN", "GITHUB_TOKEN")}
        values = {
            "${{ github.token }}": "",
            # The routing App's token; empty, as when the mint step is skipped.
            "${{ steps.route-token.outputs.token || steps.route-token-repo.outputs.token }}": "",
            "${{ github.repository }}": "manaflow-ai/cmux",
            "${{ github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name || github.repository }}": "other/cmux",
            "${{ inputs.runner }}": requested,
            "${{ vars.MACOS_RUNNER_TESTS }}": variable,
            "${{ vars.CI_E2E_LARGE_POOL_OVERFLOW }}": overflow,
            "${{ vars.CI_PR_POOL_ORDER }}": order,
            "${{ vars.CI_PR_POOL_MAX_QUEUED }}": max_queued,
            "${{ vars.CI_PR_POOL_QUEUE_ROUNDS }}": "",
            "${{ vars.CI_PR_POOL_OWNED }}": "1",
            "${{ vars.CI_OWNED_POOL_SLOTS }}": json.dumps({MINI: 8}),
            "${{ vars.CMUX_CI_XCODE_APP_PR }}": XCODE_APP,
            "${{ inputs.test_filter }}": "cmuxTests/ExampleTests",
            "${{ vars.CI_E2E_OWNED_UI }}": "",
        }
        for name, expression in step["env"].items():
            self.assertIn(expression, values, f"unexpected input {name}: {expression}")
            env[name] = values[expression]
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "output"
            output.write_text("")
            env["GITHUB_OUTPUT"] = str(output)
            env["GITHUB_RUN_ATTEMPT"] = attempt
            result = subprocess.run(["bash", "-e", "-c", step["run"]], cwd=ROOT, env=env, check=True,
                                    capture_output=True, text=True)
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)
        self.assertEqual(lines["retry_label"], self.pool.retry_runner(lines["label"]))
        return lines["label"], result.stderr

    def test_only_attempts_one_and_two_pick_an_owned_mac(self):
        # A rescue's full re-run picks again; attempt 2 may take the fleet,
        # attempt 3 and later never do (owned_pool_rescue.LAST_OWNED_ATTEMPT).
        self.assertEqual(self.run_pool_step(requested=MINI, attempt="2")[0], MINI)
        self.assertEqual(self.run_pool_step(requested=MINI, attempt="3")[0], SMALL)
        self.assertEqual(self.run_pool_step(requested=LARGE, attempt="3")[0], LARGE)

    def test_the_workflow_step_resolves_through_the_rule(self):
        self.assertEqual(self.run_pool_step()[0], LARGE)
        label, stderr = self.run_pool_step()
        # The picker logs its decision (#26008) and nothing else: with no token it
        # reads no queue, so any other stderr line is an error.
        self.assertIn(f"pool pick: {label} (", stderr)
        rest = "".join(line for line in stderr.splitlines(keepends=True) if not line.startswith("pool pick: "))
        self.assertEqual(rest.strip(), "")
        self.assertEqual(self.run_pool_step(overflow="0")[0], SMALL)
        self.assertEqual(self.run_pool_step(order=OLD)[0], LARGE)
        self.assertEqual(self.run_pool_step(requested=OLD)[0], OLD)
        self.assertEqual(self.run_pool_step(requested=LARGE)[0], LARGE)
        self.assertEqual(self.run_pool_step(requested=MINI)[0], MINI)
        self.assertEqual(self.run_pool_step(variable="blacksmith-6vcpu-macos-15")[0], LARGE)

    def test_the_pool_job_reads_actions_and_nothing_else(self):
        self.assertEqual(self.workflow["permissions"], {"contents": "read"})
        job = self.jobs["runner"]
        self.assertEqual(job["permissions"], {"contents": "read", "actions": "read"})
        self.assertIn("ubuntu", job["runs-on"])
        self.assertEqual(
            job["outputs"]["label"],
            "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || steps.pool.outputs.label }}",
        )
        step = self.pool_step()
        self.assertEqual(step["id"], "pool")
        self.assertEqual(step["env"]["GH_TOKEN"], "${{ github.token }}")
        self.assertNotIn("SPLIT", yaml.safe_dump(job))
        checkout = next(step for step in job["steps"] if "actions/checkout" in step.get("uses", ""))
        paths = checkout["with"]["sparse-checkout"].split()
        # The App-token step's local action is the one other path it reads (#50533).
        # mac_grants and warm_distance: siblings the pool scripts import (scripts/ci/sparse_sibling_import_lint.py).
        # need_pools and runners.json: a cmux-need-* runner input resolves to its carrier label through them.
        self.assertEqual(sorted(paths), [".github/actions/app-token-spread/", ".github/runners.json",
                                         "scripts/ci/e2e_runner_pool.py",
                                         "scripts/ci/mac_grants.py", "scripts/ci/need_pools.py",
                                         "scripts/ci/pr_runner_pool.py", "scripts/ci/simple_pool_picker.py",
                                         "scripts/ci/warm_distance.py"])
        self.assertIs(checkout["with"]["persist-credentials"], False)
        # No job gained write access for this: the rescue sweeper finds the run by its marker.
        for name, other in self.jobs.items():
            for scope, level in (other.get("permissions") or {}).items():
                with self.subTest(job=name, scope=scope):
                    self.assertEqual(level, "read")

    def test_the_pool_helper_explains_the_release_priority(self):
        source = (ROOT / "scripts/ci/e2e_runner_pool.py").read_text()
        for phrase in ("12vcpu left the\nauto pick", "release or nightly job queued on 6vcpu",
                       "at most four requests", "never goes to macOS 15"):
            self.assertIn(phrase, source)
        comment = (ROOT / ".github/workflows/test-e2e.yml").read_text()
        self.assertIn("12vcpu left E2E's auto pick", comment)
        self.assertIn("auto never picks 12vcpu", comment)
        self.assertNotIn("reserved first for release", comment)

    def test_macos_jobs_run_on_the_resolved_pool(self):
        # An attempt takes the runner job's pick only when that job ran in the
        # same attempt (a full re-run picks again); a re-run of failed jobs
        # keeps attempt 1's outputs and takes retry_label, which moves an
        # owned Mac to Blacksmith.
        runs_on = ("${{ needs.runner.outputs.picked_attempt == github.run_attempt"
                   " && needs.runner.outputs.label || needs.runner.outputs.retry_label }}")
        self.assertEqual(self.jobs["runner"]["outputs"]["picked_attempt"], "${{ github.run_attempt }}")
        for name in ("build", "test"):
            with self.subTest(job=name):
                job = self.jobs[name]
                self.assertIn("runner", job["needs"])
                self.assertEqual(job["runs-on"], runs_on)
                # Nothing in a macOS job may resolve the pool a second way.
                text = yaml.safe_dump(job)
                self.assertNotIn("inputs.runner", text)
                self.assertNotIn("vars.MACOS_RUNNER_TESTS", text)
        self.assertEqual(self.jobs["build"]["env"]["CMUX_PRODUCT_RUNNER"], runs_on)

    # Owned Macs -----------------------------------------------------------

    def owned(self, *, running=0, queued=0, committed=0, age=5, owned="1", slots=None,
              pin=XCODE_APP, requested="auto",
              test_filter="cmuxTests/ExampleTests", owned_ui=""):
        state = queue(age=age)
        state["pools"][MINI] = {"queued": queued, "running": running, "committed": committed}
        client = FakeActions(state)
        return self.pool.resolve(
            requested, "", overflow="", order="", max_queued="",
            owned=owned, owned_slots=json.dumps({MINI: 8} if slots is None else slots), pr_xcode_app=pin,
            test_filter=test_filter, owned_ui=owned_ui,
            measure=lambda: self.pool.measure_load(client, now=NOW), now=NOW,
        )

    def live(self, idle, *, running=8, e2e_runs=(), pr_runs=(), online=None):
        """An `auto` cmuxTests pick with `idle` owned runners read live, over a snapshot showing the pool full."""
        state = queue(age=20)
        state["pools"][MINI] = {"queued": 3, "running": running, "committed": running}
        state["e2e_runs"], state["pr_runs"] = list(e2e_runs), list(pr_runs)
        client = FakeActions(state)
        logs = []
        label = self.pool.resolve(
            "auto", "", overflow="", order="", max_queued="",
            owned="1", owned_slots=json.dumps({MINI: 8}), pr_xcode_app=XCODE_APP,
            test_filter="cmuxTests/ExampleTests",
            measure=lambda: self.pool.measure_load(client, now=NOW, live_owned={MINI: idle},
                                                   live_online=None if online is None else {MINI: online}),
            now=NOW,
            log=logs.append,
        )
        return label, logs, client

    def test_live_idle_runners_replace_a_stale_snapshot(self):
        # The snapshot says 8 of 8 running and 3 queued; the runners API shows 2 idle.
        label, logs, _ = self.live(2)
        self.assertEqual(label, MINI)
        self.assertIn("read live from the runners API", logs[-1])
        # None idle live: Blacksmith, whatever the slot count says.
        self.assertIn(self.live(0)[0], self.pool.E2E_POOLS)

    def test_live_capacity_is_the_online_runners_not_the_slot_count(self):
        # CI_OWNED_POOL_SLOTS says 8; two runners are online, one of them idle.
        label, logs, _ = self.live(1, online=2)
        self.assertEqual(label, MINI)
        self.assertIn("1 of 2 owned machines free", logs[-1])
        # Without the online counts the slot count stays the capacity.
        self.assertIn("1 of 8 owned machines free", self.live(1)[1][-1])

    def test_live_counts_only_the_windows_runs_against_owned_machines(self):
        window = NOW - __import__("datetime").timedelta(minutes=self.pool.pr_runner_pool.LIVE_WINDOW_MINUTES)
        stamp = lambda moment: moment.strftime("%Y-%m-%dT%H:%M:%SZ")  # noqa: E731
        old, new = stamp(window - __import__("datetime").timedelta(minutes=5)), stamp(NOW)
        title = f"cmuxTests/A on {MINI} @ main"
        # Five older PR runs are Blacksmith-only by now: one idle machine is still free.
        prs = [{"id": 100 + n, "status": "in_progress", "created_at": old} for n in range(5)]
        self.assertEqual(self.live(1, pr_runs=prs)[0], MINI)
        # An older E2E run naming the pool may still be waiting in `sibling` with no Mac:
        # it keeps its machine, so the one idle runner is taken.
        waiting = [{"id": 9, "status": "in_progress", "display_title": title, "created_at": old}]
        self.assertIn(self.live(1, e2e_runs=waiting)[0], self.pool.E2E_POOLS)
        self.assertEqual(self.live(2, e2e_runs=waiting)[0], MINI)
        # The window costs one more runs listing, and nothing else.
        self.assertEqual(self.live(1)[2].paths, ["artifacts", "artifact zip", "test-e2e.yml runs", "ci.yml runs",
                                                  "ci.yml runs"])

    def test_live_owned_needs_the_token_and_owned_pools(self):
        read = self.pool.read_live_owned
        self.assertIsNone(read("manaflow-ai/cmux", {}, "1", XCODE_APP))
        self.assertIsNone(read("manaflow-ai/cmux", {"ROUTE_TOKEN": "t"}, "", XCODE_APP))
        runners = [{"status": "online", "busy": False, "labels": [{"name": MINI}]},
                   {"status": "online", "busy": True, "labels": [{"name": MINI}]}]
        with mock.patch.object(self.pool.pr_runner_pool.GitHub, "runners", return_value=runners):
            idle, online = read("manaflow-ai/cmux", {"ROUTE_TOKEN": "t"}, "1", XCODE_APP)
            self.assertEqual((idle[MINI], online[MINI]), (1, 2))
        with mock.patch.object(self.pool.pr_runner_pool.GitHub, "runners", side_effect=RuntimeError("403")), \
                mock.patch("sys.stderr"):
            self.assertIsNone(read("manaflow-ai/cmux", {"ROUTE_TOKEN": "t"}, "1", XCODE_APP))

    def test_main_routes_by_the_online_runners_not_the_slot_variable(self):
        root = self.pool.pr_runner_pool.root_label(MINI)
        runners = [{"status": "online", "busy": False, "labels": [{"name": MINI}, {"name": root}]}]
        argv = ["--requested", MINI, "--owned", "1", "--owned-slots", '{"std": 40}',
                "--pr-xcode-app", XCODE_APP]
        env = {"ROUTE_TOKEN": "t", "GITHUB_REPOSITORY": "manaflow-ai/cmux"}

        def run(listing):
            with mock.patch.object(self.pool.pr_runner_pool.GitHub, "runners", **listing), \
                    mock.patch("sys.stderr"), mock.patch("sys.stdout", new_callable=io.StringIO) as out:
                self.assertEqual(self.pool.main(argv, env), 0)
            return out.getvalue().strip()
        # An online root runner turns root routing on without a root count in CI_OWNED_POOL_SLOTS.
        self.assertEqual(run({"return_value": runners}), root)
        # No listing: the variable decides, and it has no root count.
        self.assertEqual(run({"side_effect": RuntimeError("403")}), MINI)

    def test_the_workflow_mints_the_routing_token_for_auto_only(self):
        steps = self.jobs[next(name for name, job in self.jobs.items()
                               if any(step.get("id") == "pool" for step in job.get("steps", [])))]["steps"]
        ids = [step.get("id") for step in steps]
        mint = steps[ids.index("route-token")]
        self.assertLess(ids.index("route-token"), ids.index("pool"))
        self.assertIs(mint["continue-on-error"], True)
        self.assertIn("github.repository_owner == 'manaflow-ai'", mint["if"])
        self.assertIn("inputs.runner == 'auto'", mint["if"])
        self.assertEqual(mint["with"]["permission-administration"], "read")
        self.assertEqual(mint["with"]["permission-organization-self-hosted-runners"], "read")
        # The mint is all or nothing: without the org permission the second asks for the repository's alone.
        fallback = steps[ids.index("route-token-repo")]
        self.assertEqual(ids.index("route-token-repo"), ids.index("route-token") + 1)
        self.assertEqual(fallback["if"], "steps.route-token.outcome == 'failure'")
        self.assertIs(fallback["continue-on-error"], True)
        self.assertNotIn("permission-organization-self-hosted-runners", fallback["with"])
        self.assertEqual(steps[ids.index("pool")]["env"]["ROUTE_TOKEN"],
                         "${{ steps.route-token.outputs.token || steps.route-token-repo.outputs.token }}")

    def test_an_owned_mac_with_a_free_slot_comes_first(self):
        self.assertEqual(self.owned(), MINI)
        self.assertEqual(self.owned(running=7), MINI)
        self.assertEqual(self.owned(running=5, committed=7), MINI)

    def test_anything_uncertain_about_the_owned_pool_takes_blacksmith(self):
        cases = {
            "all slots taken": dict(running=8),
            "committed to runs": dict(committed=8),
            "a job queued": dict(running=7, queued=1),
            "owned pools off": dict(owned="0"),
            "owned variable unset": dict(owned=""),
            "no slot count": dict(slots={}),
            "malformed slots": dict(slots={MINI: "8"}),
            "another Xcode pin": dict(pin="/Applications/Xcode_26.5.app"),
            "no Xcode pin": dict(pin=""),
            "snapshot too old for an owned pool": dict(age=self.pool.pr_runner_pool.MAX_SNAPSHOT_MINUTES + 1),
            "a UI run": dict(test_filter="ExampleUITests"),
            "a mixed filter": dict(test_filter="cmuxTests/A, cmuxUITests/B"),
        }
        for why, kwargs in cases.items():
            with self.subTest(why=why):
                self.assertIn(self.owned(**kwargs), self.pool.E2E_POOLS)

    def test_ui_runs_take_an_owned_mac_only_once_enabled(self):
        self.assertEqual(self.owned(test_filter="ExampleUITests", owned_ui="1"), MINI)
        self.assertEqual(self.owned(test_filter="cmuxTests/A, cmuxTests/B"), MINI)
        self.assertEqual(self.owned(requested=MINI, test_filter="ExampleUITests"), MINI)

    def test_a_re_run_never_takes_an_owned_mac(self):
        self.assertEqual(self.pool.retry_runner(MINI), SMALL)
        for label in (SMALL, LARGE, OLD):
            self.assertEqual(self.pool.retry_runner(label), label)
        self.assertEqual(self.owned(requested=MINI, owned="0"), MINI)  # explicit is explicit

    def test_a_ui_run_waits_for_an_owned_mac_instead_of_blacksmith(self):
        # Blacksmith sessions sit at a locked screen, so UI tests cannot run there.
        full = dict(running=8, queued=40, committed=48, test_filter="cmuxUITests/ExampleUITests", owned_ui="1")
        self.assertIn(self.owned(**{**full, "test_filter": "cmuxTests/ExampleTests"}), self.pool.E2E_POOLS)
        self.assertEqual(self.owned(**full), GUI_MINI)
        self.assertEqual(self.pool.retry_runner(MINI, ui=True), MINI)
        self.assertEqual(self.pool.retry_runner(SMALL, ui=True), SMALL)
        self.assertTrue(self.pool.ui_run("cmuxTests/A, cmuxUITests/B"))
        self.assertFalse(self.pool.ui_run("cmuxTests/A, cmuxTests/B"))

    def test_the_ui_rule_holds_over_every_fallback_but_a_drained_fleet(self):
        move = dict(test_filter="cmuxUITests/A", owned="1", owned_ui="1", order="",
                    owned_slots=json.dumps({MINI: 8}), pr_xcode_app=XCODE_APP)
        for label in (SMALL, LARGE):
            self.assertEqual(self.pool.ui_owned_runner(label, **move), GUI_MINI)
        root = "glaeda-root-" + MINI.removeprefix("glaeda-")
        self.assertEqual(self.pool.ui_owned_runner(SMALL, **{**move, "owned_slots": json.dumps({MINI: 8, root: 4})}),
                         GUI_MINI)
        kept = {
            "a cmuxTests run": dict(test_filter="cmuxTests/A"),
            "owned pools off": dict(owned="0"),
            "UI runs not allowed on owned Macs": dict(owned_ui=""),
            "a drained fleet": dict(owned_slots="{}"),
            "another Xcode pin": dict(pr_xcode_app="/Applications/Xcode_26.5.app"),
        }
        for why, change in kept.items():
            with self.subTest(why=why):
                expected = (
                    GUI_MINI if why == "a drained fleet"
                    else "glaeda-gui-std-xcode-26.5" if why == "another Xcode pin"
                    else SMALL
                )
                self.assertEqual(self.pool.ui_owned_runner(SMALL, **{**move, **change}), expected)
        self.assertEqual(self.pool.ui_owned_runner(MINI, **move), MINI)
        # A snapshot too old to route on still keeps a UI run off Blacksmith.
        stale = self.pool.pr_runner_pool.MAX_SNAPSHOT_MINUTES + 1
        self.assertEqual(self.owned(age=stale, test_filter="cmuxUITests/A", owned_ui="1"), GUI_MINI)

    def test_a_ui_run_pinned_to_blacksmith_macos_26_moves_to_an_owned_mac(self):
        # Blacksmith macOS 26 sessions cannot capture the screen, so a pinned UI
        # run failed its capture preflight (run 36426283823, 2026-09-28).
        ui = dict(test_filter="cmuxUITests/ExampleUITests", owned_ui="1")
        for requested in (SMALL, LARGE, "blacksmith-6vcpu-macos-latest"):
            with self.subTest(requested=requested):
                self.assertEqual(self.owned(requested=requested, **ui), GUI_MINI)
                self.assertEqual(self.owned(requested=requested, running=8, queued=40, **ui), GUI_MINI)
        kept = {
            "a cmuxTests run": dict(test_filter="cmuxTests/ExampleTests", owned_ui="1"),
            "UI runs not allowed on owned Macs": dict(test_filter="cmuxUITests/ExampleUITests", owned_ui=""),
            "owned pools off": dict(owned="0", **ui),
            "a drained fleet": dict(slots={}, **ui),
        }
        for why, kwargs in kept.items():
            with self.subTest(why=why):
                expected = GUI_MINI if why == "a drained fleet" else SMALL
                self.assertEqual(self.owned(requested=SMALL, **kwargs), expected)
        # macOS 15 captures, so a pin there is honored.
        self.assertEqual(self.owned(requested=OLD, **ui), OLD)

    def test_owned_macs_record_no_video(self):
        step = next(step for step in self.jobs["filter"]["steps"] if step.get("id") == "filter")
        self.assertIn("runner", self.jobs["filter"]["needs"])
        self.assertEqual(step["env"]["RUNNER_LABEL"], "${{ needs.runner.outputs.label }}")
        # Both spellings of an owned Mac: glaeda-<class>-xcode-<v> and glaeda's version-free mac-* labels.
        self.assertIn('glaeda-*|mac-*)', step["run"])
        self.assertIn('record_video_effective="false"', step["run"].split("glaeda-*|mac-*)", 1)[1])

    def test_the_runner_job_marks_an_owned_run_for_the_rescue(self):
        steps = {step.get("name"): step for step in self.jobs["runner"]["steps"]}
        mark = steps["Mark a run on a persistent macOS pool"]
        # Attempt 2 of a full re-run is marked too, so the rescue can follow it.
        self.assertEqual(mark["if"], "${{ (startsWith(steps.pool.outputs.label, 'glaeda-') || startsWith(steps.pool.outputs.label, 'mac-')) && github.run_attempt <= 2 }}")
        # The sweeper's listing marker has one fixed name: attempt 1 only.
        self.assertEqual(steps["Upload the owned-pool watch marker"]["if"],
                         "${{ steps.marker.outputs.path != '' && github.run_attempt == 1 }}")
        upload = steps["Upload the persistent pool marker"]
        self.assertEqual(upload["with"]["name"], "macos-pool-persistent-${{ github.run_id }}-${{ github.run_attempt }}"
                                                 "-1-${{ steps.pool.outputs.label }}")
        for step in (mark, upload):
            self.assertIs(step["continue-on-error"], True)


class SuiteWorkflowForwardsFocusedRuns(unittest.TestCase):
    def test_focused_selectors_never_compile_in_the_suite_workflow(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/test-macos-suite.yml").read_text())["jobs"]
        focused, tests = jobs["focused"]["if"], jobs["tests"]["if"]
        condition = focused.removeprefix("${{ ").removesuffix(" }}")
        self.assertEqual(tests, "${{ !(" + condition + ") }}")
        for clause in ("github.repository == 'manaflow-ai/cmux'", "inputs.unit_test_suites != ''",
                       "inputs.skip_ui_tests", "!inputs.skip_unit_tests"):
            self.assertIn(clause, condition)
        run = jobs["focused"]["steps"][-1]["run"]
        self.assertIn("./scripts/run-e2e.sh", run)
        # It hands off and exits; waiting would hold a runner for the whole test.
        self.assertNotIn("--wait", run)
        self.assertTrue(run.rstrip().endswith("exit 1"))
        self.assertIn('"cmuxTests/$suite"', run)
        self.assertEqual(jobs["focused"]["permissions"], {"actions": "write", "contents": "read"})


class CIProductReuseTests(unittest.TestCase):
    """cmuxTests selectors run against products CI compiled instead of a second full build."""

    PLAN = {"source_run_id": "500", "source_sha": "d" * 40, "sha": HEAD}
    PRODUCTS = {"id": 7, "name": "app-host-products-v1-x-1", "expired": False}

    @classmethod
    def setUpClass(cls):
        spec = importlib.util.spec_from_file_location(
            "focused_dispatch_reuse", ROOT / "scripts/ci/dispatch-focused-test.py"
        )
        cls.dispatch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.dispatch)

    def setUp(self):
        rerun = self.dispatch.rerun
        for name, value in {
            "fetch_commit": mock.Mock(),
            "gh_api": mock.Mock(side_effect=AssertionError("unexpected API read")),
        }.items():
            patcher = mock.patch.object(rerun, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.run_command = mock.patch.object(self.dispatch.subprocess, "run").start()
        self.addCleanup(mock.patch.stopall)
        self.find_run = mock.patch.object(
            self.dispatch, "find_run", return_value={"databaseId": 9, "url": "https://x/runs/9"}
        ).start()
        mock.patch.object(self.dispatch, "wait_for_retry", return_value=False).start()

    def reuse(self, entries=("cmuxTests/ExampleTests",)):
        return self.dispatch.reuse_ci_products(HEAD, list(entries), None, False)

    def dispatched_fields(self):
        command = self.run_command.call_args.args[0]
        self.assertEqual(command[:4], ["gh", "workflow", "run", "app-host-test-rerun.yml"])
        return dict(arg.split("=", 1) for arg in command if "=" in arg)

    def test_existing_products_dispatch_the_rerun_instead_of_a_build(self):
        with mock.patch.object(self.dispatch, "planned_products", return_value=self.PLAN) as plan:
            self.assertEqual(self.reuse(), 0)
        plan.assert_called_once_with(HEAD, "cmuxTests/ExampleTests")
        fields = self.dispatched_fields()
        self.assertEqual(
            {key: fields[key] for key in ("ref", "only_testing", "source_run_id")},
            {"ref": HEAD, "only_testing": "cmuxTests/ExampleTests", "source_run_id": "500"},
        )
        self.assertTrue(fields["dispatch_id"])
        self.assertEqual(self.find_run.call_args.kwargs["workflow"], "app-host-test-rerun.yml")

    def test_ci_still_compiling_the_commit_is_awaited_not_duplicated(self):
        ci = {"id": 500, "path": ".github/workflows/ci.yml", "status": "in_progress",
              "event": "pull_request", "html_url": "https://x/runs/500", "head_sha": HEAD}
        artifacts = iter([None, self.PRODUCTS])
        rerun = self.dispatch.rerun
        rerun.gh_api.side_effect = lambda path: (
            {"workflow_runs": [ci]} if "head_sha=" in path
            else {"jobs": [{"name": "macOS / macOS compile admission", "conclusion": None}]} if "/jobs" in path
            else {"status": "in_progress"}
        )
        with mock.patch.object(self.dispatch, "planned_products", side_effect=[None, self.PLAN]) as plan, \
                mock.patch.object(rerun, "built_revision", return_value="e" * 40), \
                mock.patch.object(rerun, "non_test_changes", return_value=[]), \
                mock.patch.object(rerun, "products_artifact", side_effect=lambda *a: next(artifacts)):
            self.assertEqual(self.reuse(), 0)
        self.assertEqual(plan.call_args_list[-1].args, (HEAD, "cmuxTests/ExampleTests", "500"))
        self.assertEqual(self.dispatched_fields()["source_run_id"], "500")

    def test_a_merge_that_moved_app_code_is_not_awaited(self):
        ci = {"id": 500, "path": ".github/workflows/ci.yml", "status": "in_progress",
              "event": "pull_request", "html_url": "https://x/runs/500", "head_sha": HEAD}
        rerun = self.dispatch.rerun
        rerun.gh_api.side_effect = lambda path: {"workflow_runs": [ci]}
        with mock.patch.object(self.dispatch, "planned_products", return_value=None), \
                mock.patch.object(rerun, "built_revision", return_value="e" * 40), \
                mock.patch.object(rerun, "non_test_changes", return_value=["Sources/App.swift"]), \
                mock.patch.object(rerun, "products_artifact") as artifact:
            self.assertIsNone(self.reuse())
        artifact.assert_not_called()
        self.run_command.assert_not_called()

    def test_ci_that_finishes_without_products_falls_back_to_a_full_build(self):
        ci = {"id": 500, "path": ".github/workflows/ci.yml", "status": "queued",
              "event": "push", "html_url": "https://x/runs/500", "head_sha": HEAD}
        rerun = self.dispatch.rerun
        rerun.gh_api.side_effect = lambda path: (
            {"workflow_runs": [ci]} if "head_sha=" in path else {"status": "completed"}
        )
        with mock.patch.object(self.dispatch, "planned_products", return_value=None), \
                mock.patch.object(rerun, "built_revision", return_value=HEAD), \
                mock.patch.object(rerun, "non_test_changes", return_value=[]), \
                mock.patch.object(rerun, "products_artifact", return_value=None):
            self.assertIsNone(self.reuse())
        self.run_command.assert_not_called()

    def test_ci_that_skips_its_macos_compile_is_not_awaited(self):
        ci = {"id": 500, "path": ".github/workflows/ci.yml", "status": "in_progress",
              "event": "workflow_dispatch", "html_url": "https://x/runs/500", "head_sha": HEAD}
        rerun = self.dispatch.rerun
        rerun.gh_api.side_effect = lambda path: (
            {"workflow_runs": [ci]} if "head_sha=" in path
            else {"jobs": [{"name": "macOS / macOS compile admission", "conclusion": "skipped"}]} if "/jobs" in path
            else {"status": "in_progress"}
        )
        with mock.patch.object(self.dispatch, "planned_products", return_value=None), \
                mock.patch.object(rerun, "built_revision", return_value=HEAD), \
                mock.patch.object(rerun, "non_test_changes", return_value=[]), \
                mock.patch.object(rerun, "products_artifact", return_value=None), \
                mock.patch.object(self.dispatch, "wait_for_retry", side_effect=AssertionError("waited")):
            self.assertIsNone(self.reuse())
        self.run_command.assert_not_called()

    def test_ci_whose_compile_admission_ended_without_products_is_not_awaited(self):
        # PR 15160's run 36435812903: the fleet refused compile admission at 14:30,
        # and the UI dispatch kept waiting for products that run could never make.
        # The run stayed in progress on its own ui-tests job, which waited for this
        # dispatch, so the owned-pool rescue could not re-run the refused job.
        for conclusion in ("failure", "cancelled", "success"):
            with self.subTest(conclusion):
                ci = {"id": 500, "path": ".github/workflows/ci.yml", "status": "in_progress",
                      "event": "workflow_dispatch", "html_url": "https://x/runs/500", "head_sha": HEAD}
                rerun = self.dispatch.rerun
                rerun.gh_api.side_effect = lambda path, ci=ci, conclusion=conclusion: (
                    {"workflow_runs": [ci]} if "head_sha=" in path
                    else {"jobs": [{"name": "macos / macOS compile admission", "status": "completed",
                                    "conclusion": conclusion}]} if "/jobs" in path
                    else {"status": "in_progress"}
                )
                with mock.patch.object(self.dispatch, "planned_products", return_value=None), \
                        mock.patch.object(rerun, "built_revision", return_value=HEAD), \
                        mock.patch.object(rerun, "non_test_changes", return_value=[]), \
                        mock.patch.object(rerun, "products_artifact", return_value=None), \
                        mock.patch.object(self.dispatch, "wait_for_retry", side_effect=AssertionError("waited")):
                    self.assertIsNone(self.reuse())
                self.run_command.assert_not_called()

    def test_ci_whose_compile_admission_is_still_running_is_awaited(self):
        ci = {"id": 500, "path": ".github/workflows/ci.yml", "status": "in_progress",
              "event": "workflow_dispatch", "html_url": "https://x/runs/500", "head_sha": HEAD}
        rerun = self.dispatch.rerun
        rerun.gh_api.side_effect = lambda path: (
            {"workflow_runs": [ci]} if "head_sha=" in path
            else {"jobs": [{"name": "macos / macOS compile admission", "status": "in_progress",
                            "conclusion": None}]} if "/jobs" in path
            else {"status": "in_progress"}
        )
        with mock.patch.object(self.dispatch, "planned_products", return_value=None), \
                mock.patch.object(rerun, "built_revision", return_value=HEAD), \
                mock.patch.object(rerun, "non_test_changes", return_value=[]), \
                mock.patch.object(rerun, "products_artifact", return_value=None), \
                mock.patch.object(self.dispatch, "wait_for_retry", side_effect=AssertionError("waited")):
            with self.assertRaisesRegex(AssertionError, "waited"):
                self.reuse()

    def test_a_refused_rerun_dispatch_falls_back_to_a_full_build(self):
        self.run_command.side_effect = subprocess.CalledProcessError(1, ["gh"])
        with mock.patch.object(self.dispatch, "planned_products", return_value=self.PLAN):
            self.assertIsNone(self.reuse())
        self.find_run.assert_not_called()

    def test_any_owned_class_maps_to_the_owned_choice_test_e2e_offers(self):
        for label in (ROOT_MINI, f"glaeda-root-light-xcode-{XCODE}", f"glaeda-xl-xcode-{XCODE}"):
            with self.subTest(label):
                self.dispatch.rerun.gh_api.side_effect = lambda path, label=label: {
                    "jobs": [{"name": "macos / macOS compile admission", "labels": [label]}]}
                with mock.patch.dict(os.environ, {"CMUX_CI_E2E_OWNED_UI": "1"}):
                    self.assertEqual(self.dispatch.product_family({"id": 5}), MINI)
                with mock.patch.dict(os.environ, {"CMUX_CI_E2E_OWNED_UI": "0"}):
                    self.assertIsNone(self.dispatch.product_family({"id": 5}))
        self.assertIsNone(self.dispatch.owned_class(SMALL))

    def test_selectors_the_rerun_cannot_express_fall_back_to_a_full_build(self):
        with mock.patch.object(self.dispatch, "planned_products") as plan:
            self.assertIsNone(self.reuse(["cmuxTests/ExampleTests/method(label:)"]))
        plan.assert_not_called()


if __name__ == "__main__":
    unittest.main()
