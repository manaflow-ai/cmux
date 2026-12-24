#!/usr/bin/env python3
"""The nightly train's per-car fast guards (workstreams/cmux-next-nightly-train.md 1.2, PR 3).

scripts/ci/focused_tests.py maps a car's changed source paths to the tests that cover them,
derived from the tree (Swift imports and path dependencies, the CmuxNext target graph, the
webviews import graph, tests that name a path), so no hand list rots. scripts/ci/car_guards.py
runs a car's repo guards and focused tests and writes one verdict; the train calls
.github/workflows/cmux-next-car-guards.yml once per car. Each case here builds a small
repository, so no real test, build or network runs.
"""
from __future__ import annotations

import ast
from concurrent.futures import ProcessPoolExecutor
import io
import json
import multiprocessing
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
FOCUSED = ROOT / "scripts/ci/focused_tests.py"
GUARDS = ROOT / "scripts/ci/car_guards.py"
WORKFLOW = ROOT / ".github/workflows/cmux-next-car-guards.yml"
sys.path.insert(0, str(ROOT / "scripts/ci"))
import car_guards  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402


# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _process_gone_importlib  # noqa: E402
from os import path as _process_gone_path  # noqa: E402
_process_gone_spec = _process_gone_importlib.spec_from_file_location(
    "process_gone", _process_gone_path.join(_process_gone_path.dirname(_process_gone_path.abspath(__file__)), "process_gone.py"))
process_gone = _process_gone_importlib.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)


def write(root: Path, files: dict[str, str]) -> None:
    for name, text in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")


def git(root: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True).stdout.strip()


def ci_helpers(seeds: tuple[str, ...]) -> list[str]:
    """SEEDS and every scripts/ci module they import, at any depth (top-level or inside a function)."""
    found: list[str] = []
    todo = list(seeds)
    while todo:
        name = todo.pop()
        path = ROOT / "scripts/ci" / name
        if name in found or not path.is_file():
            continue
        found.append(name)
        for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
            if isinstance(node, ast.Import):
                todo += [f"{alias.name.split('.')[0]}.py" for alias in node.names]
            elif isinstance(node, ast.ImportFrom) and node.module and not node.level:
                todo.append(f"{node.module.split('.')[0]}.py")
    return sorted(found)


def repo(tmp: str, files: dict[str, str]) -> Path:
    root = Path(tmp) / "repo"
    root.mkdir()
    # The tools under test, the scripts/ci modules they import (followed, so a new import is never missing here:
    # cmux_next_route.py's cmux_next_rust_inputs was, and every car test went red), and their data.
    for helper in ci_helpers(("select_package_tests.py", "focused_tests.py", "car_guards.py", "cmux_next_route.py",
                              "cargo_affected.py", "ci_process_tree.py", "gh_expressions.py")) + [
            "nightly-next-car-guard.sh", "car-guard-python.sh",
            # The crate-graph map cmux_next_route.py routes the daemon tier from (#45464).
            "affected-jobs.json"]:
        write(root, {f"scripts/ci/{helper}": (ROOT / "scripts/ci" / helper).read_text(encoding="utf-8")})
    write(root, files)
    git(root, "init", "-q")
    git(root, "add", "-A")
    git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")
    return root


def plan(root: Path, *files: str, env: dict | None = None) -> dict:
    proc = subprocess.run([sys.executable, "-I", str(root / "scripts/ci/focused_tests.py"), "--root", str(root),
                           "--files", *files], capture_output=True, text=True, env={**os.environ, **(env or {})})
    # The map's own error, not a bare CalledProcessError (cmux-next checks, Companion workflows, 2026-12-14).
    assert proc.returncode == 0, f"focused_tests.py exited {proc.returncode}:\n{proc.stderr[-4000:]}"
    return json.loads(proc.stdout)


SWIFT_TREE = {
    "Packages/macOS/App/Package.swift": '// swift-tools-version:6.0\n.package(path: "../../Shared/Core")\n',
    "Packages/macOS/App/Sources/AppKitty/View.swift": "struct V {}\n",
    "Packages/macOS/App/Tests/AppKittyTests/ViewTests.swift": "import Testing\n@testable import AppKitty\n",
    "Packages/macOS/App/Tests/UsesCoreTests/CoreTests.swift": "import Testing\nimport CoreModel\n",
    "Packages/macOS/App/Tests/UnrelatedTests/OtherTests.swift": "import Testing\nimport Foundation\n",
    "Packages/Shared/Core/Package.swift": "// swift-tools-version:6.0\n",
    "Packages/Shared/Core/Sources/CoreModel/Model.swift": "struct M {}\n",
    "Packages/Shared/Core/Tests/CoreModelTests/ModelTests.swift": "@testable import CoreModel\n",
}


class FocusedTestMap(unittest.TestCase):
    def test_a_swift_source_selects_the_test_targets_that_import_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, SWIFT_TREE)
            got = plan(root, "Packages/macOS/App/Sources/AppKitty/View.swift")
            self.assertEqual([(s["package"], s["filter"]) for s in got["swift"]],
                             [("Packages/macOS/App", "AppKittyTests")])
            self.assertEqual(got["unmapped"], [])

    def test_a_shared_package_change_reaches_the_packages_that_depend_on_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, SWIFT_TREE)
            got = plan(root, "Packages/Shared/Core/Sources/CoreModel/Model.swift")
            self.assertEqual(sorted((s["package"], s["filter"]) for s in got["swift"]),
                             [("Packages/Shared/Core", "CoreModelTests"), ("Packages/macOS/App", "UsesCoreTests")])

    def test_a_test_file_selects_its_target_and_a_manifest_selects_every_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, SWIFT_TREE)
            got = plan(root, "Packages/macOS/App/Tests/UnrelatedTests/OtherTests.swift")
            self.assertEqual([s["filter"] for s in got["swift"]], ["UnrelatedTests"])
            got = plan(root, "Packages/macOS/App/Package.swift")
            self.assertEqual(sorted(s["filter"] for s in got["swift"]), ["AppKittyTests", "UnrelatedTests", "UsesCoreTests"])

    def test_python_tests_that_name_a_path_or_a_distinctive_script_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {
                "scripts/ci/bump-thing.py": "",
                "docs/README.md": "",
                "tests/test_by_path.py": 'SCRIPT = ROOT / "scripts/ci/bump-thing.py"\n',
                "tests/test_by_name.py": 'run("bump-thing.py")\n',
                "tests/test_readme.py": 'open("README.md")\n',
                "scripts/tests/test_scripts_dir.py": '"scripts/ci/bump-thing.py"\n',
            })
            got = plan(root, "scripts/ci/bump-thing.py")
            self.assertEqual([p["path"] for p in got["python"]],
                             ["scripts/tests/test_scripts_dir.py", "tests/test_by_name.py", "tests/test_by_path.py"])
            got = plan(root, "tests/test_readme.py", "docs/README.md")
            self.assertEqual([p["path"] for p in got["python"]], ["tests/test_readme.py"], "a changed test runs itself")
            self.assertEqual(got["docs"], ["docs/README.md"], "docs need no test and are not unmapped")
            self.assertEqual(got["unmapped"], [])

    def test_a_test_registry_fragment_selects_the_tests_that_read_the_registry(self):
        """tests/test-execution.toml became tests/test-execution.d/<area>.toml; no test names a fragment
        by its own path, so each one maps to the tests that read the registry, as the single file did."""
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {
                "tests/test-execution.d/app.toml": '[[test]]\npath = "tests/test_app_x.py"\nlane = "linux-guard"\n',
                "tests/test_app_x.py": "",
                "tests/test_reads_old.py": 'REGISTRY = "tests/test-execution.toml"\n',
                "tests/test_reads_new.py": 'FRAGMENTS = "tests/test-execution.d"\n',
            })
            got = plan(root, "tests/test-execution.d/app.toml")
            self.assertEqual(got["unmapped"], [])
            self.assertEqual([p["path"] for p in got["python"]], ["tests/test_reads_new.py", "tests/test_reads_old.py"])

    def test_webviews_tests_cover_what_they_import_transitively_nearest_first(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {
                "webviews/src/pages/x/ops.ts": "export const a = 1\n",
                "webviews/src/pages/x/View.tsx": 'import { a } from "./ops"\n',
                "webviews/src/pages/x/index.ts": 'export * from "./View"\n',
                "webviews/src/pages/x/ops.test.ts": 'import { a } from "./ops"\n',
                "webviews/test/view.test.tsx": 'import { V } from "../src/pages/x"\n',
                "webviews/test/other.test.ts": 'import { b } from "../src/other"\n',
                "webviews/src/other.ts": "export const b = 2\n",
            })
            got = plan(root, "webviews/src/pages/x/ops.ts")
            self.assertEqual([w["path"] for w in got["web"]], ["src/pages/x/ops.test.ts", "test/view.test.tsx"])
            self.assertIn("3 hops", got["web"][1]["why"], "ops <- View <- index <- view.test")
            got = plan(root, "webviews/src/pages/x/ops.ts", env={"FOCUSED_WEB_CAP": "1"})
            self.assertEqual([w["path"] for w in got["web"]], ["src/pages/x/ops.test.ts"], "the nearest test is kept")
            self.assertEqual(got["web_dropped"], 1)

    def test_rust_changes_go_to_cargo_affected_and_native_workspaces(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {
                "cmux-tui/crates/a/src/lib.rs": "",
                "Native/OptChat/chief/Cargo.toml": "[package]\nname = \"chief\"\n[workspace]\n",
                "Native/OptChat/chief/Cargo.lock": "",
                "Native/OptChat/chief/src/lib.rs": "",
                "elsewhere/mystery.bin": "",
            })
            got = plan(root, "cmux-tui/crates/a/src/lib.rs", "Native/OptChat/chief/src/lib.rs", "elsewhere/mystery.bin")
            self.assertEqual(got["cargo"], {"changed": True, "files": ["cmux-tui/crates/a/src/lib.rs"]})
            self.assertEqual([n["manifest"] for n in got["native"]], ["Native/OptChat/chief/Cargo.toml"])
            self.assertEqual(got["unmapped"], ["elsewhere/mystery.bin"], "a file no rule maps is reported")

    def test_a_file_outside_cmux_tui_that_a_crate_reads_goes_to_cargo_affected(self):
        # #50462 (BackdropShader.swift) and looks under examples/looks/ landed cmux-config reds:
        # its tests read them through CARGO_MANIFEST_DIR paths, and the car ran no cargo.
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {
                "cmux-tui/crates/cfg/Cargo.toml": "[package]\nname = \"cfg\"\n",
                "cmux-tui/crates/cfg/src/lib.rs": (
                    'const S: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../Sources/Shader.swift");\n'
                    'fn repo() -> PathBuf {\n    // affected-reads: examples\n'
                    '    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..")\n}\n'),
                "Sources/Shader.swift": "",
                "examples/looks/a/themes/a.json": "{}",
                "elsewhere/mystery.bin": "",
            })
            got = plan(root, "Sources/Shader.swift", "examples/looks/a/themes/a.json", "elsewhere/mystery.bin")
            self.assertEqual(got["cargo"], {"changed": True,
                                            "files": ["Sources/Shader.swift", "examples/looks/a/themes/a.json"]})
            self.assertEqual(got["unmapped"], ["elsewhere/mystery.bin"],
                             "a root reference with affected-reads selects only the paths it lists")

    def test_cmux_next_follows_the_committed_target_graph(self):
        """The car guards and the PR's swift test tier select the same CmuxNext targets."""
        import cmux_next_route
        import focused_tests

        sources = sorted((ROOT / "Packages/macOS/CmuxNext/Sources/CmuxNextFiles").glob("*.swift"))
        self.assertTrue(sources, "a CmuxNextFiles source to route")
        path = str(sources[0].relative_to(ROOT))
        routed = cmux_next_route.route(ROOT, "pull_request", [path], set())
        # The comparison is about which targets are selected, not the per-car cap: past SWIFT_CAP the
        # plan defers every Swift target to the candidate (#25696 took CmuxNextFiles' route to 10).
        self.assertFalse(routed.full, "a CmuxNextFiles source routes to a target set, not everything")
        self.assertTrue(routed.tests, "a CmuxNextFiles source routes to at least one test target")
        # Headroom over the routed count, so a target only the plan selects shows in the diff.
        with mock.patch.object(focused_tests, "SWIFT_CAP", len(routed.tests) + 50):
            got = focused_tests.plan(ROOT, [path])
        self.assertEqual(sorted(s["filter"] for s in got["swift"] if s["package"] == "Packages/macOS/CmuxNext"),
                         sorted(routed.tests))


PASS = 'import sys\n"scripts/ci/the-tool.py"\nsys.exit(0)\n'
FAIL = 'import sys\n"scripts/ci/the-tool.py"\nsys.exit(1)\n'


class CarGuards(unittest.TestCase):
    def test_a_kind_is_reused_only_when_every_covering_pr_check_passed(self):
        checks = "cmux-next checks (god files, concurrency, crash safety, l10n)"
        self.assertEqual(car_guards.reused_kinds({}), set())
        self.assertEqual(car_guards.reused_kinds({checks: "SUCCESS"}), {"guard"},
                         "the checks job runs a fixed test list, not the car's focused python tests")
        self.assertEqual(car_guards.reused_kinds({"web / Web tests (1)": "success"}), set(),
                         "ci-web's Web tests are web/, not webviews/: never reused")
        self.assertEqual(car_guards.reused_kinds({"cmux-next fast tier (cargo)": "success"}), {"cargo"},
                         "the cargo job never stands in for the Swift fast tier")
        self.assertEqual(car_guards.reused_kinds({"cmux-next fast tier": "success", "cmux-next swift test": "skipped"}), set(),
                         "a skipped tier proved nothing")

    def run_car(self, base_test: str = PASS, head_test: str = FAIL, quarantine=(), godfiles: str = "exit 0\n",
                extra: dict | None = None) -> tuple[int, dict]:
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {
                "scripts/cmux-next/prepush-gate.py": "import sys\nsys.exit(0)\n",
                "scripts/cmux-next/check-no-godfiles.sh": godfiles,
                "scripts/cmux-next/quarantine.json": json.dumps({"entries": [{"name": n} for n in quarantine]}),
                "tests/test-execution.toml": '[[test]]\npath = "tests/test_tool.py"\nlane = "linux-guard"\n',
                "tests/test_tool.py": base_test,
                "scripts/ci/the-tool.py": "",
            })
            base = git(root, "rev-parse", "HEAD")
            write(root, {"scripts/ci/the-tool.py": "x = 1\n", "tests/test_tool.py": head_test, **(extra or {})})
            git(root, "add", "-A")
            git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "car")
            receipt = Path(tmp) / "verdict.json"
            proc = subprocess.run([sys.executable, "-I", str(root / "scripts/ci/car_guards.py"), "run", "--root", str(root),
                                   "--where", "linux", "--base", base, "--head", "HEAD", "--car", "pr-1",
                                   "--receipt", str(receipt)], capture_output=True, text=True, timeout=120)
            self.assertEqual(git(root, "worktree", "list").count("\n"), 0, "the base worktree is removed")
            # car_guards.py's own error when it wrote no receipt, not a bare FileNotFoundError.
            self.assertTrue(receipt.exists(), f"no receipt; exit {proc.returncode}:\n{proc.stderr[-4000:]}")
            return proc.returncode, json.loads(receipt.read_text())

    @staticmethod
    def statuses(verdict: dict) -> dict[str, str]:
        return {r["name"]: r["status"] for r in verdict["results"]}

    def test_a_test_the_car_breaks_fails_the_car(self):
        code, verdict = self.run_car(base_test=PASS, head_test=FAIL)
        self.assertEqual((code, verdict["status"]), (1, "fail"))
        self.assertEqual(self.statuses(verdict), {"guard:prepush": "pass", "guard:godfiles": "pass",
                                                  "python:tests/test_tool.py": "fail"})
        self.assertEqual(verdict["car"], "pr-1")

    def test_a_test_red_at_the_base_too_is_the_bases_and_the_car_rides(self):
        """The PR's own first run: four selected tests were red on feat-cmux-next already."""
        code, verdict = self.run_car(base_test=FAIL, head_test=FAIL)
        self.assertEqual((code, verdict["status"]), (0, "pass"))
        self.assertEqual(self.statuses(verdict)["python:tests/test_tool.py"], "base-red")

    def test_a_quarantined_flake_still_runs_but_does_not_fail_the_car(self):
        code, verdict = self.run_car(quarantine=["python:tests/test_tool.py"])
        self.assertEqual(code, 0)
        self.assertEqual(self.statuses(verdict)["python:tests/test_tool.py"], "quarantined-fail")

    def test_a_missing_pinned_module_is_the_runners_error(self):
        code, verdict = self.run_car(head_test='import sys\n"scripts/ci/the-tool.py"\n'
                                               'print("ModuleNotFoundError: No module named \'yaml\'")\nsys.exit(1)\n')
        self.assertEqual((code, verdict["status"]), (2, "error"))
        self.assertEqual(self.statuses(verdict)["python:tests/test_tool.py"], "error")

    def test_a_module_the_car_removed_is_the_cars_red(self):
        """A car that deletes or renames a module a test imports must not ride as a warning."""
        code, verdict = self.run_car(head_test='import the_module_this_car_deleted\n"scripts/ci/the-tool.py"\n')
        self.assertEqual((code, verdict["status"]), (1, "fail"))

    def test_a_failing_test_the_car_adds_is_never_the_bases(self):
        """At the base the new file is missing: that failure must not excuse the car."""
        code, verdict = self.run_car(head_test=PASS, extra={"tests/test_new.py": FAIL,
                                     "tests/test-execution.toml": '[[test]]\npath = "tests/test_tool.py"\nlane = "linux-guard"\n'
                                                                  '[[test]]\npath = "tests/test_new.py"\nlane = "linux-guard"\n'})
        self.assertEqual((code, verdict["status"]), (1, "fail"))
        self.assertEqual(self.statuses(verdict)["python:tests/test_new.py"], "fail")

    def test_a_crash_is_an_error_never_a_quarantine(self):
        code, verdict = 0, None
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {"scripts/cmux-next/quarantine.json": "{not json", "tests/test_tool.py": PASS,
                              "scripts/ci/the-tool.py": "", "scripts/cmux-next/prepush-gate.py": "",
                              "scripts/cmux-next/check-no-godfiles.sh": ""})
            base = git(root, "rev-parse", "HEAD")
            write(root, {"scripts/ci/the-tool.py": "x = 1\n"})
            git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam", "car")
            proc = subprocess.run([sys.executable, "-I", str(root / "scripts/ci/car_guards.py"), "run", "--root", str(root),
                                   "--where", "linux", "--base", base, "--head", "HEAD"], capture_output=True, text=True)
            self.assertEqual(proc.returncode, 2, proc.stderr)
            self.assertIn("internal error", proc.stderr)

    def test_god_files_over_its_allowance_warns_as_on_the_checks_job(self):
        code, verdict = self.run_car(head_test=PASS, godfiles='[ "$GODFILES_WARN_SLACK" = 20 ] || exit 3\nexit 1\n')
        self.assertEqual((code, verdict["status"]), (0, "pass"))
        self.assertEqual(self.statuses(verdict)["guard:godfiles"], "warn")

    def test_a_serial_test_runs_alone_after_the_parallel_batch(self):
        the_plan = {"python": [{"path": "tests/a.py", "lane": "linux-guard", "serial": True},
                               {"path": "tests/b.py", "lane": "linux-guard", "serial": False}],
                    "web": [], "native": [], "cargo": {"changed": False}, "swift": [], "unmapped": []}
        todo = car_guards.entries(ROOT, "b", "h", "linux", the_plan, {"guard"})
        self.assertEqual([(e["name"], e.get("serial")) for e in todo], [("python:tests/a.py", True), ("python:tests/b.py", False)])
        order = []
        real = car_guards.run_one
        car_guards.run_one = lambda root, e: (order.append(e["name"]), {"name": e["name"], "kind": e["kind"], "status": "pass", "seconds": 0, "tail": ""})[1]
        try:
            car_guards.run_all(ROOT, todo)
        finally:
            car_guards.run_one = real
        self.assertEqual(order, ["python:tests/b.py", "python:tests/a.py"])

    def test_a_checkout_at_another_commit_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {"a.txt": ""})
            base = git(root, "rev-parse", "HEAD")
            write(root, {"a.txt": "x"})
            git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam", "car")
            proc = subprocess.run([sys.executable, "-I", str(root / "scripts/ci/car_guards.py"), "run", "--root", str(root),
                                   "--where", "linux", "--base", base, "--head", base], capture_output=True, text=True)
            self.assertEqual(proc.returncode, 2)
            self.assertIn("not the car's head", proc.stderr)

    def test_mac_builds_once_per_package_and_judges_each_filter_alone(self):
        the_plan = {"python": [], "web": [], "native": [], "cargo": {"changed": False}, "unmapped": [],
                    "swift": [{"package": "Packages/macOS/A", "filter": "ATests"}, {"package": "Packages/macOS/A", "filter": "BTests"}]}
        todo = car_guards.entries(ROOT, "b", "h", "mac", the_plan, set())
        self.assertEqual([e["name"] for e in todo], ["swift-build:Packages/macOS/A", "swift:ATests", "swift:BTests"])
        self.assertEqual(todo[1]["cmd"][-2:], ["--filter", "^ATests\\."])
        self.assertTrue(all(e.get("needs") == "swift-build:Packages/macOS/A" for e in todo[1:]))
        self.assertEqual(car_guards.entries(ROOT, "b", "h", "mac", the_plan, {"swift"}), [], "a reused kind does not run")
        real = car_guards.run_one
        car_guards.run_one = lambda root, e: {"name": e["name"], "kind": e["kind"], "status": "fail", "seconds": 0, "tail": ""}
        try:
            results = car_guards.run_all(ROOT, todo)
        finally:
            car_guards.run_one = real
        self.assertEqual([r["status"] for r in results], ["fail", "skipped", "skipped"], "no filter runs on a failed build")


FAKE_WEB_RUNNER = """#!/usr/bin/env bash
# Stand-in for run-webviews-tests.sh: a file whose text says fail fails, as the real summary prints.
failed=0
while read -r f; do
  [ -n "$f" ] || continue
  if grep -q fail "$f"; then echo "FAIL ./$f (limit 120s)"; failed=1; fi
done <<< "$CMUX_WEB_TEST_FILES"
exit $failed
"""


class WebBaseReds(unittest.TestCase):
    """Webviews files are compared with the base one by one: a file red at both ends is the
    base's, but it never hides a file the car broke."""

    def run_web(self, base_files: dict, head_files: dict) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {"scripts/ci/run-webviews-tests.sh": FAKE_WEB_RUNNER, "webviews/bun.lock": "{}",
                              "webviews/src/x.ts": "export const a = 1\n", **base_files})
            (root / "webviews/node_modules").mkdir()
            base = git(root, "rev-parse", "HEAD")
            write(root, {"webviews/src/x.ts": "export const a = 2\n", **head_files})
            git(root, "add", "-A")
            git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "car")
            got = json.loads(subprocess.run([sys.executable, "-I", str(root / "scripts/ci/focused_tests.py"), "--root", str(root),
                                             "--files", "webviews/src/x.ts"], check=True, capture_output=True, text=True).stdout)
            # The guard tools are the fixture's, so the fake web runner beside them runs.
            here, car_guards.HERE = car_guards.HERE, root / "scripts/ci"
            try:
                return car_guards.run(root, base, "HEAD", "linux", got, {}, {"web"})
            finally:
                car_guards.HERE = here

    def test_a_file_red_at_both_ends_is_the_bases(self):
        red = {"webviews/test/a.test.ts": 'import { a } from "../src/x"\n// fail\n'}
        verdict = self.run_web(red, red)
        self.assertEqual(verdict["status"], "pass")
        self.assertEqual(verdict["results"][0]["status"], "base-red")

    def test_a_base_red_file_never_hides_one_the_car_broke(self):
        base = {"webviews/test/a.test.ts": 'import { a } from "../src/x"\n// fail\n',
                "webviews/test/b.test.ts": 'import { a } from "../src/x"\n'}
        head = {"webviews/test/b.test.ts": 'import { a } from "../src/x"\n// fail\n'}
        verdict = self.run_web(base, head)
        self.assertEqual(verdict["status"], "fail")
        self.assertEqual(verdict["results"][0]["own_files"], ["test/b.test.ts"])

    def test_a_web_test_the_car_adds_is_never_the_bases(self):
        verdict = self.run_web({}, {"webviews/test/new.test.ts": 'import { a } from "../src/x"\n// fail\n'})
        self.assertEqual(verdict["status"], "fail")


class Deferred(unittest.TestCase):
    def test_a_browser_lane_webviews_file_is_deferred_not_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {
                "webviews/src/x.ts": "export const a = 1\n",
                "webviews/test/x.test.ts": 'import { a } from "../src/x"\n',
                "webviews/test/x-browser.test.ts": 'import { a } from "../src/x"\nimport { requireBrowserLane } from "./support/requireBrowserLane"\n',
            })
            got = plan(root, "webviews/src/x.ts")
            self.assertEqual([(w["path"], w["browser"]) for w in got["web"]], [("test/x-browser.test.ts", True), ("test/x.test.ts", False)])
            (web,) = [e for e in car_guards.entries(root, "b", "h", "linux", got, {"guard"}) if e["kind"] == "web"]
            self.assertEqual(web["env"]["CMUX_WEB_TEST_FILES"], "test/x.test.ts")

    def test_a_whole_package_swift_selection_is_deferred_to_the_candidate(self):
        tree = dict(SWIFT_TREE)
        for i in range(10):
            tree[f"Packages/macOS/App/Tests/Many{i}Tests/T.swift"] = "import Foundation\n"
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, tree)
            got = plan(root, "Packages/macOS/App/Package.swift")
            self.assertEqual(got["swift"], [])
            self.assertIn("every test target", got["swift_deferred"])
        import focused_tests
        got = focused_tests.plan(ROOT, ["Packages/macOS/CmuxNext/Package.swift"])
        self.assertEqual([s for s in got["swift"] if s["package"] == "Packages/macOS/CmuxNext"], [])
        self.assertTrue(got["swift_deferred"], "a CmuxNext manifest change is the candidate's swift test tier")

    def test_more_swift_targets_than_the_cap_are_deferred_not_cut(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, SWIFT_TREE)
            got = plan(root, "Packages/Shared/Core/Sources/CoreModel/Model.swift", env={"FOCUSED_SWIFT_CAP": "1"})
            self.assertEqual(got["swift"], [])
            self.assertIn("2 Swift test targets", got["swift_deferred"])

    def test_a_plans_data_file_that_tests_name_selects_them(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = repo(tmp, {"plans/x/action-surfaces.json": "{}", "plans/x/notes.txt": "",
                              "tests/test_surfaces.py": '"plans/x/action-surfaces.json"\n'})
            got = plan(root, "plans/x/action-surfaces.json", "plans/x/notes.txt")
            self.assertEqual([p["path"] for p in got["python"]], ["tests/test_surfaces.py"])
            self.assertEqual(got["docs"], ["plans/x/notes.txt"])


class TrainAdapter(unittest.TestCase):
    """nightly_next_train_drive.py runs `nightly-next-car-guard.sh --car-json FILE` per car, up to
    eight at once from one checkout: exit 0 keeps the car, 1 quarantines it, else a warning."""

    def setUp(self):
        self.tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.root = repo(self.tmp, {
            "scripts/cmux-next/prepush-gate.py": "import sys\nsys.exit(0)\n",
            "scripts/cmux-next/check-no-godfiles.sh": "exit 0\n",
            "tests/test-execution.toml": '[[test]]\npath = "tests/test_tool.py"\nlane = "linux-guard"\n',
            "tests/test_tool.py": 'import sys\n"scripts/ci/the-tool.py"\nsys.exit(0)\n',
            "scripts/ci/the-tool.py": "",
        })
        self.base = git(self.root, "rev-parse", "HEAD")

    def commit(self, files: dict[str, str]) -> str:
        write(self.root, files)
        git(self.root, "add", "-A")
        git(self.root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "car")
        return git(self.root, "rev-parse", "HEAD")

    def guard(self, car: dict) -> subprocess.CompletedProcess:
        path = Path(self.tmp) / "car.json"
        path.write_text(json.dumps(car))
        receipts = Path(self.tmp) / "receipts"
        return subprocess.run(["bash", str(self.root / "scripts/ci/nightly-next-car-guard.sh"), "--car-json", str(path)],
                              capture_output=True, text=True, timeout=120,
                              env={**os.environ, "CAR_GUARD_RECEIPTS": str(receipts), "CAR_GUARD_PYTHON": sys.executable})

    def test_a_good_car_rides_and_a_bad_one_is_quarantined_in_its_own_worktree(self):
        good = self.commit({"scripts/ci/the-tool.py": "x = 1\n"})
        bad = self.commit({"tests/test_tool.py": 'import sys\n"scripts/ci/the-tool.py"\nsys.exit(1)\n'})
        git(self.root, "checkout", "-q", self.base)  # the train's checkout is elsewhere
        proc = self.guard({"id": "pr-1", "commits": [good]})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        proc = self.guard({"id": "pr-2", "commits": [bad]})
        self.assertEqual(proc.returncode, 1, proc.stderr)
        verdict = json.loads((Path(self.tmp) / "receipts/pr-2.json").read_text())
        self.assertEqual(verdict["head"], bad)
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), self.base, "the train's checkout is not moved")
        self.assertEqual(git(self.root, "worktree", "list").count("\n"), 0, "the car's worktree is removed")

    def test_a_car_it_cannot_read_is_a_warning_not_a_quarantine(self):
        self.assertEqual(self.guard({"id": "pr-3", "commits": []}).returncode, 2)
        self.assertEqual(self.guard({"id": "pr-4", "commits": ["0" * 40]}).returncode, 2)


_CAR_WORKFLOW_CACHE: dict | None = None


def _load_car_workflow() -> dict:
    global _CAR_WORKFLOW_CACHE
    if _CAR_WORKFLOW_CACHE is None:
        loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
        _CAR_WORKFLOW_CACHE = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=loader)
    return _CAR_WORKFLOW_CACHE


class CarGuardsWorkflow(unittest.TestCase):
    def workflow(self) -> dict:
        return _load_car_workflow()

    def test_the_train_calls_it_per_car(self):
        on = self.workflow().get("on", self.workflow().get(True))
        inputs = on["workflow_call"]["inputs"]
        self.assertEqual(sorted(inputs), ["base", "car", "head", "prior"])
        self.assertTrue(all(inputs[n]["required"] for n in ("base", "head", "car")))
        self.assertEqual(sorted(on["workflow_call"]["outputs"]), ["linux", "linux_needed", "mac", "mac_needed"],
                         "a needed leg that never reported is told from one the plan did not need")
        self.assertIn("scripts/ci/focused_tests.py", on["pull_request"]["paths"], "a PR that changes the guards runs them")

    def test_it_runs_on_ci_runners_only_and_holds_no_secret(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        here = self.workflow()
        self.assertEqual(workflow_jobs.secret_names(here), set())
        for name, job in here["jobs"].items():
            with self.subTest(job=name):
                self.assertEqual(workflow_jobs.secret_names(job), set())
                cells = workflow_jobs.runs_on_cells(job)
                self.assertIsNotNone(cells, f"{name}: runs-on has a matrix value nothing resolves")
                self.assertTrue(cells, f"{name}: no runs-on")
                for runs_on in cells:
                    self.assertRegex(runs_on, r"blacksmith-|ubuntu-|macos-26|\bcmux-(?:linux|mac)\b")
                    self.assertNotRegex(runs_on.lower(), r"self-hosted|glaeda|cosmic|air-blue")
        mac_steps = self.workflow()["jobs"]["mac"]["steps"]
        restore = next(s for s in mac_steps if "cache-restore" in str(s.get("uses", "")))
        self.assertEqual(restore["env"]["CI_CACHE_R2_PUBLIC_URL"], "https://ci-cache-next.cmux.com",
                         "the Mac leg reads the fast-tier seed read-only")
        self.assertNotIn("save-if: true", text)

    def test_each_leg_reports_its_verdict(self):
        jobs = self.workflow()["jobs"]
        for leg in ("linux", "mac"):
            with self.subTest(leg=leg):
                self.assertEqual(jobs[leg]["outputs"]["status"], "${{ steps.guards.outputs.status }}")
                run = next(s for s in jobs[leg]["steps"] if s.get("id") == "guards")["run"]
                self.assertIn(f"--where {leg}", run)
                self.assertIn('echo "status=', run)
                upload = next(s for s in jobs[leg]["steps"] if "upload-artifact" in str(s.get("uses", "")))
                self.assertEqual(upload["if"], "always()")

    def test_the_guards_run_from_this_workflows_commit_not_the_cars(self):
        """Run 39528757300: a car whose head predates scripts/ci/car_guards.py (f3ecea5, before
        50fc223) checked out its own tree and failed with no such file, so the plan never ran."""
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertNotRegex(text, r"python3 (-I )?scripts/ci/car_guards\.py",
                            "the car's tree may predate the guards; run them from the tools checkout")
        jobs = self.workflow()["jobs"]
        for name in ("plan", "linux", "mac"):
            with self.subTest(job=name):
                steps = jobs[name]["steps"]
                tools = next((s for s in steps if s.get("id") == "tools"), None)
                self.assertIsNotNone(tools, "each job checks out the guard tools at this workflow's commit")
                self.assertEqual(tools["with"]["ref"], "${{ github.sha }}")
                self.assertEqual(tools["with"]["path"], ".car-guard-tools")
                self.assertGreater(steps.index(tools), 0, "after the car's checkout, which cleans the workspace")
                guards = [s for s in steps if "car_guards.py" in str(s.get("run", ""))]
                self.assertTrue(guards)
                for step in guards:
                    self.assertIn('"$CAR_GUARD_TOOLS/scripts/ci/car_guards.py"', step["run"])
                    self.assertIn("--root .", step["run"])


class ToolsOutsideTheCar(unittest.TestCase):
    """The guards may run from a newer commit than the car's tree: their own helpers come from
    beside car_guards.py, the car's own guards (prepush, godfiles) from the car."""

    def test_a_car_without_the_guards_still_gets_a_plan(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "car"
            write(root, {"README.md": "x\n", "webviews/src/a.ts": "export const a = 1\n",
                         "webviews/test/a.test.ts": 'import { a } from "../src/a"\n'})
            git(root, "init", "-q")
            git(root, "add", "-A")
            git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")
            base = git(root, "rev-parse", "HEAD")
            write(root, {"webviews/src/a.ts": "export const a = 2\n"})
            git(root, "add", "-A")
            git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "car")
            self.assertFalse((root / "scripts/ci").exists())
            proc = subprocess.run([sys.executable, "-I", str(GUARDS), "plan", "--root", str(root),
                                   "--base", base, "--head", "HEAD", "--car", "old"],
                                  capture_output=True, text=True, timeout=60)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("web", json.loads(proc.stdout)["linux"])

    def test_the_tools_own_helpers_come_from_beside_car_guards(self):
        the_plan = {"python": [], "web": [{"path": "test/a.test.ts"}], "native": [],
                    "cargo": {"changed": True, "files": ["cmux-tui/src/x.rs"]}, "swift": []}
        listed = {e["name"]: e["cmd"] for e in car_guards.entries(Path("."), "B", "H", "linux", the_plan, set())}
        self.assertEqual(listed["web"][-1], str(ROOT / "scripts/ci/run-webviews-tests.sh"))
        self.assertEqual(listed["cargo"][2], str(ROOT / "scripts/ci/cargo_affected.py"))
        self.assertEqual(listed["guard:prepush"][2], "scripts/cmux-next/prepush-gate.py", "the car's own guard")


class EntryTimeouts(unittest.TestCase):
    """A busy runner makes a car's guards slower, never red on their own (cmux#41742's class).

    Each case fakes a slow subprocess: a guard or test that sleeps past its limit, with the limits patched down to
    seconds. A timed-out entry is retried once, alone, with a longer limit. If it times out again it fails the car
    only when the car touches what it runs: a focused test always (the car's change selected it), a guard only
    when the car changes the guard's folder; otherwise it warns naming the guard.
    """

    SLOW = "import time\ntime.sleep(30)\n"
    PREPUSH = "scripts/cmux-next/prepush-gate.py"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.marker = Path(self.tmp.name) / "slow-once"
        for patcher in (mock.patch.dict(car_guards.TIMEOUT, {"guard": 1, "python": 1}),
                        mock.patch.object(car_guards, "RETRY_TIMEOUT", {"guard": 2, "python": 2}, create=True),
                        mock.patch.object(car_guards, "_deadline_at", None)):
            patcher.start()
            self.addCleanup(patcher.stop)

    def slow_once(self) -> str:
        return (f"from pathlib import Path\nimport time\nmarker = Path({str(self.marker)!r})\n"
                "if not marker.exists():\n    marker.write_text('x')\n    time.sleep(30)\n")

    def judge(self, base: dict[str, str], car: dict[str, str], kinds: set[str], python=(), deadline=None) -> dict:
        """The verdict for a car that writes CAR over a tree of BASE, running only KINDS."""
        root = repo(self.tmp.name, {"scripts/cmux-next/check-no-godfiles.sh": "exit 0\n", **base})
        base_sha = git(root, "rev-parse", "HEAD")
        write(root, car)
        git(root, "add", "-A")
        git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "car")
        head = git(root, "rev-parse", "HEAD")
        the_plan = {"files": sorted(car), "web": [], "native": [], "cargo": {"changed": False}, "swift": [],
                    "unmapped": [], "python": [{"path": path, "lane": "linux-guard", "why": "changed"} for path in python]}
        return car_guards.run(root, base_sha, head, "linux", the_plan, {}, kinds=kinds, deadline=deadline)

    @staticmethod
    def status(verdict: dict, name: str) -> str:
        return {r["name"]: r["status"] for r in verdict["results"]}[name]

    def test_a_guard_the_car_does_not_touch_warns_after_timing_out_twice(self):
        verdict = self.judge({self.PREPUSH: self.SLOW}, {"README.md": "car\n"}, {"guard"})
        self.assertEqual((verdict["status"], self.status(verdict, "guard:prepush")), ("pass", "warn"))
        tail = next(r["tail"] for r in verdict["results"] if r["name"] == "guard:prepush")
        self.assertIn("timed out", tail)
        self.assertIn("does not touch scripts/cmux-next/", tail)

    def test_a_timed_out_entry_is_retried_once_with_a_longer_limit(self):
        verdict = self.judge({self.PREPUSH: self.slow_once()}, {"README.md": "car\n"}, {"guard"})
        self.assertEqual((verdict["status"], self.status(verdict, "guard:prepush")), ("pass", "pass"))
        self.assertTrue(self.marker.exists(), "the first run timed out")

    def test_a_guard_the_car_changes_still_fails_after_timing_out_twice(self):
        verdict = self.judge({self.PREPUSH: "import sys\nsys.exit(0)\n"}, {self.PREPUSH: self.SLOW}, {"guard"})
        self.assertEqual((verdict["status"], self.status(verdict, "guard:prepush")), ("fail", "timeout"))

    def test_a_focused_test_the_car_selected_still_fails_after_timing_out_twice(self):
        verdict = self.judge({}, {"tests/test_slow.py": self.SLOW}, {"python"}, python=["tests/test_slow.py"])
        self.assertEqual((verdict["status"], self.status(verdict, "python:tests/test_slow.py")), ("fail", "timeout"))

    def test_a_timed_out_entry_leaves_no_process_behind(self):
        """A guard's own children stop with it (cmux#41752 review F1's class): the retry and the next entries never
        race what the timed-out run started."""
        pid_file = Path(self.tmp.name) / "child.pid"
        entry = {"name": "guard:sleeper", "kind": "guard",
                 "cmd": ["sh", "-c", f"sleep 30 & echo $! > {pid_file}; wait"]}
        result = car_guards.run_one(Path(self.tmp.name), entry)
        self.assertEqual(result["status"], "retry")
        pid = int(pid_file.read_text())
        alive = not process_gone.died(pid)
        if alive:
            os.kill(pid, 9)  # the sleeper this test started
        self.assertFalse(alive, "the timed-out guard's child is still running")

    def test_a_test_slow_at_the_base_gets_the_same_retry_there(self):
        """Run 45372757083: a test red at both ends timed out at the base, where the head's had its alone retry, and
        read as the car's. The base run gets the same retry."""
        failing = "import sys\nsys.exit(1)\n"
        verdict = self.judge({"tests/test_slow.py": self.slow_once() + failing},
                             {"tests/test_slow.py": "# the car's edit\n" + failing}, {"python"},
                             python=["tests/test_slow.py"])
        self.assertTrue(self.marker.exists(), "the base's first run timed out")
        self.assertEqual((verdict["status"], self.status(verdict, "python:tests/test_slow.py")), ("pass", "base-red"))

    def test_a_test_that_only_times_out_at_the_base_is_still_the_cars(self):
        verdict = self.judge({"tests/test_slow.py": self.SLOW},
                             {"tests/test_slow.py": "import sys\nsys.exit(1)\n"}, {"python"},
                             python=["tests/test_slow.py"])
        self.assertEqual((verdict["status"], self.status(verdict, "python:tests/test_slow.py")), ("fail", "fail"))

    def test_a_slow_car_ends_by_its_deadline_naming_what_it_did_not_run(self):
        """Run 46068974948: cars pr-62654 and pr-58290 hit the train's 1800 s bound and were killed with no verdict.
        Every entry takes at most the time the car has left; one that cannot start is `unrun`, the car's guard errs
        (a train warning naming it), and the run ends near its deadline, not at the entries' own limits."""
        tests = ["tests/test_slow_a.py", "tests/test_slow_b.py"]
        with mock.patch.dict(car_guards.TIMEOUT, {"python": 100}), \
                mock.patch.object(car_guards, "RETRY_TIMEOUT", {"guard": 100, "python": 100}, create=True), \
                mock.patch.object(car_guards, "MIN_SLICE", 0.5):
            start = time.monotonic()
            verdict = self.judge({}, {path: self.SLOW for path in tests}, {"python"}, python=tests, deadline=3)
            took = time.monotonic() - start
        self.assertLess(took, 15, "the run outlived its deadline")
        self.assertEqual(verdict["status"], "error")
        self.assertEqual({self.status(verdict, f"python:{path}") for path in tests}, {"unrun"})
        self.assertIn("deadline", next(r["tail"] for r in verdict["results"] if r["status"] == "unrun"))

    def test_no_deadline_leaves_the_entry_limits_alone(self):
        verdict = self.judge({self.PREPUSH: self.slow_once()}, {"README.md": "car\n"}, {"guard"}, deadline=0)
        self.assertEqual((verdict["status"], self.status(verdict, "guard:prepush")), ("pass", "pass"))

    def test_a_real_failure_of_an_untouched_guard_still_fails(self):
        verdict = self.judge({self.PREPUSH: "import sys\nsys.exit(1)\n"}, {"README.md": "car\n"}, {"guard"})
        self.assertEqual((verdict["status"], self.status(verdict, "guard:prepush")), ("fail", "fail"))


class LargeFileShards(unittest.TestCase):
    """A large planned python file runs as SHARDS commands, its TestCase classes split across them by test count
    (`python3 FILE ClassA ClassB`), and keeps one verdict: it passes only when every shard passes, and a shard that
    failed or timed out is named with its classes. Small files run whole, as before."""

    @staticmethod
    def suite(**classes: str) -> str:
        """A unittest file with one class per keyword: 'pass', 'fail' or 'slow' (two tests each)."""
        body = {"pass": "        pass\n", "fail": "        self.fail('red')\n", "slow": "        time.sleep(30)\n"}
        text = "import time\nimport unittest\n\n"
        for name, how in classes.items():
            text += f"class {name}(unittest.TestCase):\n"
            for n in range(2):
                text += f"    def test_{n}(self):\n" + body[how]
            text += "\n"
        return text + 'if __name__ == "__main__":\n    unittest.main()\n'

    judge = EntryTimeouts.judge

    def setUp(self):
        EntryTimeouts.setUp(self)  # its timeouts, patched down to seconds; not its cases
        for patcher in (mock.patch.object(car_guards, "SHARD_MIN_TESTS", 4), mock.patch.object(car_guards, "SHARDS", 2)):
            patcher.start()
            self.addCleanup(patcher.stop)

    def result(self, verdict: dict, name: str) -> dict:
        return next(r for r in verdict["results"] if r["name"] == name)

    def test_the_classes_and_their_tests_are_read_from_the_file(self):
        source = (
            "import unittest\nclass Mixin:\n    def test_m(self): pass\n"
            "class A(Mixin, unittest.TestCase):\n    def test_a(self): pass\n"
            "class B(A):\n    def test_b(self): pass\n"
            "class Helper:\n    pass\n"
            "class Empty(unittest.TestCase):\n    def setUp(self): pass\n"
            'if __name__ == "__main__":\n    unittest.main()\n')
        self.assertEqual(car_guards.test_classes(source), {"A": 2, "B": 3})
        self.assertIsNone(car_guards.test_classes(source.replace("unittest.main()", "run()")),
                          "a file with its own main may not take class names")
        self.assertIsNone(car_guards.test_classes(source.replace("class B(A):", "class B(Imported):")),
                          "a class with a base from elsewhere cannot be counted")
        self.assertIsNone(car_guards.test_classes(source + "def make():\n    class C(unittest.TestCase):\n        pass\n"))
        self.assertIsNone(car_guards.test_classes(source + "def load_tests(*a):\n    pass\n"))

    def test_a_large_file_splits_by_class_across_the_slots_and_a_small_one_stays_whole(self):
        root = Path(self.tmp.name)
        write(root, {"tests/test_big.py": self.suite(A="pass", B="pass", C="pass"),
                     "tests/test_small.py": self.suite(A="pass")})
        shards = car_guards.python_entries(root, "tests/test_big.py")
        self.assertEqual([(e["name"], e["classes"], e["cmd"][1:]) for e in shards],
                         [("python:tests/test_big.py#1/2", ["A", "C"], ["tests/test_big.py", "A", "C"]),
                          ("python:tests/test_big.py#2/2", ["B"], ["tests/test_big.py", "B"])])
        self.assertEqual({e["file"] for e in shards}, {"python:tests/test_big.py"})
        (small,) = car_guards.python_entries(root, "tests/test_small.py")
        self.assertEqual((small["name"], small["cmd"][1:]), ("python:tests/test_small.py", ["tests/test_small.py"]))
        (serial,) = car_guards.python_entries(root, "tests/test_big.py", serial=True)
        self.assertNotIn("file", serial, "a serial test runs alone and whole")

    def test_a_sharded_file_passes_as_one_result_when_every_shard_passes(self):
        verdict = self.judge({}, {"tests/test_big.py": self.suite(A="pass", B="pass")}, {"python"},
                             python=["tests/test_big.py"])
        self.assertEqual([r["name"] for r in verdict["results"]], ["python:tests/test_big.py"])
        result = self.result(verdict, "python:tests/test_big.py")
        self.assertEqual((verdict["status"], result["status"]), ("pass", "pass"))
        self.assertEqual(sorted(s["name"] for s in result["shards"]),
                         ["python:tests/test_big.py#1/2", "python:tests/test_big.py#2/2"])

    def test_one_failing_shard_fails_the_file_naming_its_classes(self):
        verdict = self.judge({}, {"tests/test_big.py": self.suite(A="pass", B="fail")}, {"python"},
                             python=["tests/test_big.py"])
        result = self.result(verdict, "python:tests/test_big.py")
        self.assertEqual((verdict["status"], result["status"]), ("fail", "fail"))
        self.assertIn("fail, classes: B", result["tail"])
        self.assertNotIn("classes: A", result["tail"])

    def test_a_timed_out_shard_names_the_classes_that_timed_out(self):
        verdict = self.judge({}, {"tests/test_big.py": self.suite(A="pass", B="slow")}, {"python"},
                             python=["tests/test_big.py"])
        result = self.result(verdict, "python:tests/test_big.py")
        self.assertEqual((verdict["status"], result["status"]), ("fail", "timeout"))
        self.assertIn("timed out, classes: B", result["tail"])

    def test_a_class_red_at_the_base_too_is_base_red(self):
        verdict = self.judge({"tests/test_big.py": self.suite(A="pass", B="fail")},
                             {"tests/test_big.py": "# the car's edit\n" + self.suite(A="pass", B="fail")}, {"python"},
                             python=["tests/test_big.py"])
        self.assertEqual((verdict["status"], self.result(verdict, "python:tests/test_big.py")["status"]), ("pass", "base-red"))

    def test_a_class_the_car_breaks_is_the_cars_even_when_the_base_splits_differently(self):
        verdict = self.judge({"tests/test_big.py": self.suite(A="pass", B="pass", C="pass")},
                             {"tests/test_big.py": self.suite(A="pass", B="fail")}, {"python"},
                             python=["tests/test_big.py"])
        self.assertEqual((verdict["status"], self.result(verdict, "python:tests/test_big.py")["status"]), ("fail", "fail"))


class Tails(unittest.TestCase):
    """A red entry's log names every failure its summary counts (run 45372757083: 6 of 27 `FAIL:` lines survived the
    4000-character tail, and base_red_excuse.py refused the job as naming fewer failures than it reported)."""

    def test_every_cut_failure_line_is_kept_once_with_the_tail(self):
        names = [f"FAIL: test_{n} (__main__.T.test_{n})" for n in range(30)]
        output = "".join(f"{name}\n{'x' * 400}\n" for name in names) + "FAILED (failures=30)\n"
        tail = car_guards.tail_of(output)
        self.assertTrue(tail.endswith(output[-car_guards.TAIL_CHARS:]))
        for name in names:
            self.assertEqual(tail.count(name + "\n"), 1, name)
        import test_reds
        self.assertEqual(test_reds.runner_unnamed(tail.splitlines()), [])

    def test_a_short_output_and_one_naming_nothing_are_unchanged(self):
        self.assertEqual(car_guards.tail_of("FAIL: a (b.c)\nok\n"), "FAIL: a (b.c)\nok\n")
        output = "y" * 9000
        self.assertEqual(car_guards.tail_of(output), output[-car_guards.TAIL_CHARS:])


def _available_cpus() -> int:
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


def _run_one_car_guard_test(item: tuple[str, str]) -> tuple[int, list[tuple[str, str]], list[tuple[str, str]], int, int, int]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


_CAR_CLASS_PRIORITY = {
    "EntryTimeouts": 0,
    "Deferred": 1,
    "FocusedTestMap": 2,
    "LargeFileShards": 3,
    "CarGuards": 4,
}


def _run_parallel_main() -> int:
    t0 = time.perf_counter()
    _load_car_workflow()

    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for obj in list(globals().values()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))

    # Schedule timer/subprocess-heavy classes first so waits overlap from t=0.
    work.sort(key=lambda item: (_CAR_CLASS_PRIORITY.get(item[0], 20), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))

    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    # ProcessPoolExecutor spawns non-daemonic workers, allowing focused_tests.py to create its own child pool.
    with ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_car_guard_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp

    elapsed = time.perf_counter() - t0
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
    if not ok:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    else:
        out.write("OK")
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
        len(sys.argv) == 1
        and os.environ.get("TEST_CAR_GUARDS_SERIAL") != "1"
        and _available_cpus() > 1
        and len(threading.enumerate()) == 1
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
