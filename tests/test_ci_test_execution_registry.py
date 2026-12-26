#!/usr/bin/env python3
"""The execution registry validator only fails the pull request at fault.

An unregistered test that a pull request adds is that pull request's problem.
An unregistered test that was already on the base branch is not, and failing
on it turns every open pull request red for a reason its author cannot fix.
"""

from __future__ import annotations

import importlib.util
import io
import os
import selectors
import shutil
import time
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
sys.path.insert(0, str(Path(__file__).resolve().parent))  # tests/ itself: `python3 -I` puts no script folder on sys.path
from test_ci_change_areas import (
    GUARD_WORKFLOW as GUARD_WORKFLOW_PATH,
    workflow_job_block,
    workflow_job_step_script,
)


ROOT = Path(__file__).resolve().parents[1]
VALIDATOR = ROOT / "scripts" / "ci" / "validate_test_execution_registry.py"

# Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import validate_test_execution_registry as validator  # noqa: E402

sys.path.insert(0, str(ROOT / "scripts" / "ci"))
RUNNER = ROOT / "scripts" / "ci" / "run_python_test_lane.py"
sys.path.insert(0, os.path.dirname(str(RUNNER)))
import run_python_test_lane as runner  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)


GUARD_WORKFLOW = """\
name: CI guards
jobs:
  workflow-guard-tests:
    steps:
      - name: Validate the kept test
        run: python3 tests/test_kept.py
      - name: Run the no-socket lane
        run: scripts/ci/run_python_test_lane.py --lane macos-cli-no-socket
"""


class RegistryBlastRadiusTests(unittest.TestCase):
    def make_root(self, *, tests: list[str], registry: str) -> Path:
        root = Path(tempfile.mkdtemp(prefix="cmux-test-execution-registry-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        (root / "tests").mkdir()
        (root / ".github" / "workflows").mkdir(parents=True)
        (root / ".github" / "workflows" / "ci-guards.yml").write_text(
            GUARD_WORKFLOW, encoding="utf-8"
        )
        for name in tests:
            (root / "tests" / name).write_text("#!/usr/bin/env python3\n", encoding="utf-8")
        (root / "tests" / "test-execution.toml").write_text(registry, encoding="utf-8")
        return root

    def kept_registry(self) -> str:
        return 'version = 1\n\n[[test]]\npath = "tests/test_kept.py"\nlane = "linux-guard"\n'

    def test_pre_existing_unregistered_test_warns_instead_of_failing(self) -> None:
        root = self.make_root(
            tests=["test_kept.py", "test_orphan.py"],
            registry=self.kept_registry(),
        )
        errors, warnings, _ = validator.validate(root, added=set())

        self.assertEqual(errors, [])
        self.assertTrue(
            any("tests/test_orphan.py" in warning for warning in warnings),
            warnings,
        )

    def test_unregistered_test_added_by_this_branch_only_warns(self) -> None:
        """A forgotten registry entry never blocks CI, even on the adding branch."""
        root = self.make_root(
            tests=["test_kept.py", "test_orphan.py"],
            registry=self.kept_registry(),
        )
        errors, warnings, _ = validator.validate(root, added={"tests/test_orphan.py"})

        self.assertEqual(errors, [])
        message = next(warning for warning in warnings if warning.startswith("tests/test_orphan.py:"))
        self.assertIn("added by this pull request", message)
        self.assertIn("does not fail the build", message)

    def test_unknown_added_set_never_fails_on_unregistered_tests(self) -> None:
        """No base sha means no comparison, so nothing unrelated can go red."""
        root = self.make_root(
            tests=["test_kept.py", "test_orphan.py"],
            registry=self.kept_registry(),
        )
        errors, warnings, _ = validator.validate(root)

        self.assertEqual(errors, [])
        self.assertTrue(warnings)

    def test_stale_entry_fails_even_for_an_unrelated_branch(self) -> None:
        root = self.make_root(
            tests=["test_kept.py"],
            registry=self.kept_registry()
            + '\n[[test]]\npath = "tests/test_deleted.py"\nlane = "linux-guard"\n',
        )
        errors, _, _ = validator.validate(root, added=set())

        self.assertTrue(
            any("tests/test_deleted.py: registry entry points to a missing test" in error for error in errors),
            errors,
        )

    def test_malformed_entry_fails_even_for_an_unrelated_branch(self) -> None:
        root = self.make_root(
            tests=["test_kept.py"],
            registry=self.kept_registry()
            + '\n[[test]]\npath = "tests/test_kept.py"\nlane = "manual"\n',
        )
        errors, _, _ = validator.validate(root, added=set())

        self.assertTrue(any("manual tests require a reason" in error for error in errors), errors)

    def test_duplicate_this_branch_introduces_fails(self) -> None:
        root = self.make_root(
            tests=["test_kept.py"],
            registry=self.kept_registry() + "\n" + self.kept_registry().partition("\n\n")[2],
        )
        errors, _, _ = validator.validate(root, added=set(), base_duplicates=set())

        self.assertTrue(
            any("tests/test_kept.py: registered more than once" in error for error in errors),
            errors,
        )

    def test_duplicate_already_on_the_base_branch_only_warns(self) -> None:
        """#13738 and #13739 each registered tests/test_sync_test_wiring.py."""
        root = self.make_root(
            tests=["test_kept.py"],
            registry=self.kept_registry() + "\n" + self.kept_registry().partition("\n\n")[2],
        )
        errors, warnings, _ = validator.validate(
            root, added=set(), base_duplicates={"tests/test_kept.py"}
        )

        self.assertEqual(errors, [])
        self.assertTrue(
            any("tests/test_kept.py: registered more than once" in warning for warning in warnings),
            warnings,
        )

    def test_dead_lane_only_warns(self) -> None:
        """A lane no workflow runs leaves a test unrun; that never blocks CI."""
        root = self.make_root(
            tests=["test_kept.py", "test_lane.py"],
            registry=self.kept_registry()
            + '\n[[test]]\npath = "tests/test_lane.py"\nlane = "no-such-lane"\n',
        )
        errors, warnings, _ = validator.validate(root, added={"tests/test_lane.py"})

        self.assertEqual(errors, [])
        self.assertIn("tests/test_lane.py: lane 'no-such-lane' has no workflow invocation", warnings)

    def test_warning_names_the_lane_a_workflow_already_runs(self) -> None:
        root = self.make_root(tests=["test_kept.py"], registry='version = 1\n\n[[test]]\npath = "tests/test_lane.py"\nlane = "manual"\nreason = "placeholder"\n')
        (root / "tests" / "test_lane.py").write_text("#!/usr/bin/env python3\n", encoding="utf-8")
        _, warnings, _ = validator.validate(root, added={"tests/test_kept.py"})

        message = next(warning for warning in warnings if warning.startswith("tests/test_kept.py:"))
        self.assertIn("[[test]]", message)
        self.assertIn('path = "tests/test_kept.py"', message)
        self.assertIn('lane = "linux-guard"', message)
        self.assertIn("ci-guards.yml", message)

    def test_hint_offers_the_live_lanes_when_no_workflow_runs_the_file(self) -> None:
        root = self.make_root(tests=["test_kept.py", "test_orphan.py"], registry=self.kept_registry())
        _, warnings, _ = validator.validate(root, added={"tests/test_orphan.py"})

        message = next(warning for warning in warnings if warning.startswith("tests/test_orphan.py:"))
        self.assertIn('path = "tests/test_orphan.py"', message)
        self.assertIn('lane = "<lane>"', message)
        self.assertIn("macos-cli-no-socket", message)

    def recipe_root(self, workflow_line: str) -> Path:
        root = self.make_root(
            tests=["test_kept.py", "test_recipe.py"],
            registry=self.kept_registry() + '\n[[test]]\npath = "tests/test_recipe.py"\nlane = "linux-guard"\n',
        )
        (root / "scripts").mkdir()
        (root / "scripts" / "verify-local.py").write_text(
            'CHECKS = (("recipe", "tests", "Recipe test", ["python3", "tests/test_recipe.py"]),)\n',
            encoding="utf-8",
        )
        (root / ".github" / "workflows" / "ci.yml").write_text(
            f"jobs:\n  static-preflight:\n    steps:\n      {workflow_line}\n", encoding="utf-8"
        )
        return root

    def test_a_test_the_shared_preflight_recipe_runs_is_live(self) -> None:
        root = self.recipe_root("- run: python3 scripts/verify-local.py")
        errors, warnings, _ = validator.validate(root, added=set())
        self.assertEqual(errors, [])
        self.assertNotIn(validator.unrun_linux_guard("tests/test_recipe.py"), errors)

    def test_a_commented_out_recipe_run_does_not_make_its_tests_live(self) -> None:
        root = self.recipe_root("# - run: python3 scripts/verify-local.py")
        errors, warnings, _ = validator.validate(root, added=set())
        self.assertIn(validator.unrun_linux_guard("tests/test_recipe.py"), errors)

    def test_a_step_that_only_names_the_recipe_does_not_make_its_tests_live(self) -> None:
        root = self.recipe_root("- name: Document scripts/verify-local.py")
        errors, warnings, _ = validator.validate(root, added=set())
        self.assertIn(validator.unrun_linux_guard("tests/test_recipe.py"), errors)

    def test_an_only_selection_credits_just_the_selected_checks(self) -> None:
        root = self.recipe_root("- run: python3 scripts/verify-local.py --only other")
        errors, warnings, _ = validator.validate(root, added=set())
        self.assertIn(validator.unrun_linux_guard("tests/test_recipe.py"), errors)
        root = self.recipe_root("- run: python3 scripts/verify-local.py --only recipe")
        errors, warnings, _ = validator.validate(root, added=set())
        self.assertEqual(errors, [])
        self.assertNotIn(validator.unrun_linux_guard("tests/test_recipe.py"), errors)

    def test_an_invocation_that_may_skip_checks_does_not_make_its_tests_live(self) -> None:
        for args in ("--affected", "--affected=origin/main", "--list", "--only recipe --list",
                     "--swift-changed", "--aff"):
            with self.subTest(args=args):
                root = self.recipe_root(f"- run: python3 scripts/verify-local.py {args}")
                errors, warnings, _ = validator.validate(root, added=set())
                self.assertIn(validator.unrun_linux_guard("tests/test_recipe.py"), errors)

    def test_full_recipe_options_keep_its_tests_live(self) -> None:
        for args in ("--all", "--timeout 120", "--receipt out.json", "--only=recipe", "&& echo done"):
            with self.subTest(args=args):
                root = self.recipe_root(f"- run: python3 scripts/verify-local.py {args}")
                errors, warnings, _ = validator.validate(root, added=set())
                self.assertEqual(errors, [])
                self.assertNotIn(validator.unrun_linux_guard("tests/test_recipe.py"), errors)

    def test_a_commented_out_recipe_check_is_not_live(self) -> None:
        root = self.recipe_root("- run: python3 scripts/verify-local.py")
        (root / "scripts" / "verify-local.py").write_text(
            'CHECKS = (\n    # ("recipe", "tests", "Recipe test", ["python3", "tests/test_recipe.py"]),\n)\n',
            encoding="utf-8",
        )
        errors, warnings, _ = validator.validate(root, added=set())
        self.assertIn(validator.unrun_linux_guard("tests/test_recipe.py"), errors)

    def test_write_registers_a_test_a_workflow_already_runs(self) -> None:
        root = self.make_root(tests=["test_kept.py", "test_new.py"], registry=self.kept_registry())
        workflow = root / ".github" / "workflows" / "ci-guards.yml"
        workflow.write_text(GUARD_WORKFLOW + "      - run: python3 tests/test_new.py\n", encoding="utf-8")

        self.assertEqual(validator.register_derivable(root), ["tests/test_new.py"])
        errors, _, _ = validator.validate(root, added={"tests/test_new.py"})
        self.assertEqual(errors, [])
        self.assertEqual(validator.register_derivable(root), [])  # idempotent

    def test_a_test_a_workflow_runs_through_a_workload_profile_is_live(self) -> None:
        root = self.make_root(
            tests=["test_kept.py", "test_profiled.py"],
            registry=self.kept_registry()
            + '\n[[test]]\npath = "tests/test_profiled.py"\nlane = "linux-guard"\n',
        )
        workflow = root / ".github" / "workflows" / "ci-guards.yml"
        workflow.write_text(
            GUARD_WORKFLOW + "      - run: python3 scripts/ci/cmux_workload_profile.py run test.guard\n",
            encoding="utf-8",
        )
        (root / "scripts" / "ci" / "workloads").mkdir(parents=True)
        (root / "scripts" / "ci" / "cmux-workload-profiles.json").write_text(
            '{"profiles": [{"id": "test.guard", "entrypoint": "scripts/ci/workloads/guard.sh"}]}',
            encoding="utf-8",
        )
        (root / "scripts" / "ci" / "workloads" / "guard.sh").write_text(
            "python3 tests/test_profiled.py\n", encoding="utf-8"
        )

        errors, _, _ = validator.validate(root, added=set())
        self.assertEqual(errors, [])

    def test_write_only_registers_the_named_tests(self) -> None:
        """The pre-commit hook passes only the commit's own tests (#21946): registering every
        unregistered test the base carries wrote the same entries into every pull request."""
        root = self.make_root(tests=["test_kept.py", "test_base.py", "test_mine.py"], registry=self.kept_registry())
        workflow = root / ".github" / "workflows" / "ci-guards.yml"
        workflow.write_text(
            GUARD_WORKFLOW + "      - run: python3 tests/test_base.py\n      - run: python3 tests/test_mine.py\n",
            encoding="utf-8",
        )

        self.assertEqual(validator.register_derivable(root, only={"tests/test_mine.py"}), ["tests/test_mine.py"])
        self.assertEqual(validator.register_derivable(root, only=set()), [])
        self.assertEqual(validator.register_derivable(root), ["tests/test_base.py"])  # unrestricted, as before

    def test_write_leaves_a_test_no_workflow_runs_for_a_person_to_place(self) -> None:
        root = self.make_root(tests=["test_kept.py", "test_orphan.py"], registry=self.kept_registry())
        before = (root / "tests" / "test-execution.toml").read_text(encoding="utf-8")

        self.assertEqual(validator.register_derivable(root), [])
        self.assertEqual((root / "tests" / "test-execution.toml").read_text(encoding="utf-8"), before)

    def test_added_tests_are_measured_from_the_merge_base(self) -> None:
        root = Path(tempfile.mkdtemp(prefix="cmux-test-execution-registry-git-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)

        def git(*args: str) -> None:
            subprocess.run(
                ["git", "-c", "user.email=ci@example.com", "-c", "user.name=ci", *args],
                cwd=root,
                check=True,
                capture_output=True,
            )

        (root / "tests").mkdir()
        git("init", "-b", "main")
        (root / "tests" / "test_base.py").write_text("", encoding="utf-8")
        git("add", "-A")
        git("commit", "-m", "base")
        branch_point = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=root, text=True
        ).strip()

        git("checkout", "-b", "feature")
        (root / "tests" / "test_mine.py").write_text("", encoding="utf-8")
        git("add", "-A")
        git("commit", "-m", "mine")

        git("checkout", "main")
        (root / "tests" / "test_theirs.py").write_text("", encoding="utf-8")
        git("add", "-A")
        git("commit", "-m", "theirs")
        base_tip = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=root, text=True
        ).strip()
        git("checkout", "feature")

        self.assertNotEqual(base_tip, branch_point)
        # Somebody else's unregistered test landed on main after this branch
        # started. It must not be attributed to this branch.
        self.assertEqual(
            validator.newly_added_tests(base_tip, root),
            {"tests/test_mine.py"},
        )

    def test_validator_exit_code_tracks_added_tests_in_a_git_fixture(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-test-execution-registry-exit-") as temp:
            root = Path(temp)
            origin = root / "origin.git"
            repo = root / "checkout"

            def git(*args: str, cwd: Path = repo) -> None:
                subprocess.run(
                    [
                        "git",
                        "-c",
                        "user.email=ci@example.com",
                        "-c",
                        "user.name=ci",
                        *args,
                    ],
                    cwd=cwd,
                    check=True,
                    capture_output=True,
                    text=True,
                )

            git_fixture_env.init_repo(origin, "--bare")
            repo.mkdir()
            git("init", "-b", "main")
            git("remote", "add", "origin", str(origin))
            (repo / "tests").mkdir()
            (repo / ".github" / "workflows").mkdir(parents=True)
            (repo / ".github" / "workflows" / "ci-guards.yml").write_text(
                "name: guards\njobs:\n  guard:\n    steps:\n      - run: python3 tests/test_base.py\n      - run: python3 tests/test_feature.py\n",
                encoding="utf-8",
            )
            (repo / "tests" / "test_base.py").write_text("", encoding="utf-8")
            (repo / "tests" / "test-execution.toml").write_text(
                'version = 1\n\n[[test]]\npath = "tests/test_base.py"\nlane = "linux-guard"\n',
                encoding="utf-8",
            )
            git("add", "-A")
            git("commit", "-m", "base")
            git("push", "-u", "origin", "main")

            git("checkout", "-b", "feature")
            (repo / "tests" / "test_feature.py").write_text("", encoding="utf-8")
            git("add", "-A")
            git("commit", "-m", "feature test")

            git("checkout", "main")
            (repo / "tests" / "test_main.py").write_text("", encoding="utf-8")
            git("add", "-A")
            git("commit", "-m", "main test")
            git("push", "origin", "main")
            main_tip = subprocess.check_output(
                ["git", "rev-parse", "main"], cwd=repo, text=True
            ).strip()
            git("checkout", "feature")

            def validate() -> subprocess.CompletedProcess[str]:
                return subprocess.run(
                    [
                        sys.executable,
                        str(VALIDATOR),
                        "--repo-root",
                        str(repo),
                        "--base-sha",
                        main_tip,
                    ],
                    cwd=repo,
                    capture_output=True,
                    text=True, stdin=subprocess.DEVNULL
                )

            # The feature branch's own unregistered test warns; it never fails.
            unregistered = validate()
            self.assertEqual(unregistered.returncode, 0, unregistered.stderr)
            self.assertIn("tests/test_feature.py: added by this pull request", unregistered.stdout)

            with (repo / "tests" / "test-execution.toml").open("a", encoding="utf-8") as registry:
                registry.write('\n[[test]]\npath = "tests/test_feature.py"\nlane = "linux-guard"\n')
            git("add", "tests/test-execution.toml")
            git("commit", "-m", "register feature test")
            self.assertEqual(validate().returncode, 0)

            git("merge", "main")
            # This test arrived through the catch-up merge, so the current main
            # tip must keep it at warning severity.
            self.assertEqual(validate().returncode, 0)

    def test_registry_workflow_resolves_the_current_base_ref(self) -> None:
        block = workflow_job_block("workflow-guard-tests", GUARD_WORKFLOW_PATH)
        start = block.index("      - name: Validate Python test execution registry")
        end = block.index("      - name:", start + 1)
        step = block[start:end]

        # cmux#76071 cuts the dead merge_group trigger (RFD 0217 R27), so the step may or may not still read
        # github.event.merge_group.base_ref; either way the pull request's base ref comes first.
        self.assertTrue(any(line in step for line in (
            "CMUX_TEST_REGISTRY_BASE_REF: ${{ github.event.pull_request.base.ref || github.event.merge_group.base_ref || '' }}",
            "CMUX_TEST_REGISTRY_BASE_REF: ${{ github.event.pull_request.base.ref || '' }}",
        )), step)
        self.assertNotIn("github.event.pull_request.base.sha", step)
        self.assertIn(
            'git fetch --no-recurse-submodules --no-tags --depth=1 origin "$CMUX_TEST_REGISTRY_BASE_REF"',
            step,
        )
        self.assertIn('CMUX_TEST_REGISTRY_BASE_SHA="$(git rev-parse FETCH_HEAD)"', step)
        self.assertIn('validate_test_execution_registry.py "${args[@]+"${args[@]}"}"', step)
        self.assertIn('args=(--base-sha "$CMUX_TEST_REGISTRY_BASE_SHA")', step)

    def test_newly_added_tests_show_why_the_workflow_needs_the_current_base_tip(self) -> None:
        root = Path(tempfile.mkdtemp(prefix="cmux-test-execution-registry-git-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)

        def git(*args: str) -> None:
            subprocess.run(
                ["git", "-c", "user.email=ci@example.com", "-c", "user.name=ci", *args],
                cwd=root,
                check=True,
                capture_output=True,
            )

        (root / "tests").mkdir()
        git("init", "-b", "main")
        (root / "tests" / "test_base.py").write_text("", encoding="utf-8")
        git("add", "-A")
        git("commit", "-m", "base")
        stale_base_sha = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=root, text=True
        ).strip()

        git("checkout", "-b", "feature")
        (root / "tests" / "test_mine.py").write_text("", encoding="utf-8")
        git("add", "-A")
        git("commit", "-m", "mine")

        git("checkout", "main")
        (root / "tests" / "test_theirs.py").write_text("", encoding="utf-8")
        git("add", "-A")
        git("commit", "-m", "theirs")
        main_tip = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=root, text=True
        ).strip()

        git("checkout", "feature")
        git("merge", "main")

        # This is correct for a stale base input. It documents why the workflow
        # must resolve and pass main's current tip instead.
        self.assertEqual(
            validator.newly_added_tests(stale_base_sha, root),
            {"tests/test_mine.py", "tests/test_theirs.py"},
        )
        self.assertEqual(
            validator.newly_added_tests(main_tip, root),
            {"tests/test_mine.py"},
        )

        # Execute the workflow fetch against the fixture's origin and observe
        # the validator arguments, including the no-base push-event path.
        git("remote", "add", "origin", str(root))
        script = workflow_job_step_script(
            "workflow-guard-tests",
            "Validate Python test execution registry",
            GUARD_WORKFLOW_PATH,
        )
        script = script.replace(
            'python3 scripts/ci/validate_test_execution_registry.py "${args[@]+"${args[@]}"}"',
            'printf "%s\\n" "${args[@]+"${args[@]}"}"',
        )
        # The event is set, never inherited: on a push run the runner's own GITHUB_EVENT_NAME=push adds --warn-only.
        for base_ref, event, expected in (("main", "pull_request", ["--base-sha", main_tip]), ("", "pull_request", [""]),
                                          ("", "push", ["--warn-only"])):
            with self.subTest(base_ref=base_ref, event=event):
                result = subprocess.run(
                    ["bash", "-c", script],
                    cwd=root,
                    env={**os.environ, "CMUX_TEST_REGISTRY_BASE_REF": base_ref, "GITHUB_EVENT_NAME": event},
                    check=True,
                    text=True,
                    capture_output=True, stdin=subprocess.DEVNULL
                )
                self.assertEqual(result.stdout.splitlines(), expected)


# Each fake test records its start, then waits until `peers` tests have
# started (or 5 s pass) so the runner's concurrency is observable.
NEXT_GUARDS_PATH = ROOT / ".github" / "workflows" / "cmux-next-guards.yml"



class ReadyClock:
    """time for the validator: monotonic stands still until the fake Git writes `ready`, then runs.

    The attribution deadline is measured from the moment the fake producer reaches the state a test is
    about (its output written, its helper started), not from Popen: a fresh interpreter on a loaded
    runner can take longer than the 0.1 s test deadline just to start, and the reader then gave up
    before the first byte ({} != {'tests/test_one.py': ...} on base and pull requests alike, 2026-12-09).
    """

    def __init__(self, ready: Path):
        self.ready = ready
        self.base = time.monotonic()
        self.since: float | None = None

    def monotonic(self) -> float:
        now = time.monotonic()
        if self.since is None:
            if not self.ready.exists():
                return self.base
            self.since = now
        return self.base + (now - self.since)

    def __getattr__(self, name):
        return getattr(time, name)


class ReadySelectors:
    """selectors for the validator: before the fake Git's `ready`, a select with no event waits on.

    The reader stops when a select returns nothing within the deadline's remaining time; that wait is
    real time, so a frozen clock alone still let a slow-starting producer lose. Until `ready` exists a
    select returns only on an event (output or EOF); after it, the deadline applies as written.
    """

    def __init__(self, ready: Path):
        self.ready = ready

    def DefaultSelector(self):
        ready, inner = self.ready, selectors.DefaultSelector()

        class Selector:
            def __getattr__(self, name):
                return getattr(inner, name)

            def __enter__(self):
                inner.__enter__()
                return self

            def __exit__(self, *exc):
                return inner.__exit__(*exc)

            def select(self, timeout=None):
                while not ready.exists():
                    events = inner.select(0.05)
                    if events:
                        return events
                return inner.select(timeout)

        return Selector()

    def __getattr__(self, name):
        return getattr(selectors, name)


# The fake Git marks `ready` where the state under test begins, then stalls. A producer that would
# finish writes `finished` first, so "returned without waiting for the producer" is read off that file.
READY = "open('ready', 'w').close()\n"
STALL = "time.sleep(30)\nopen('finished', 'w').close()\n"


class RegistryAttributionBoundTests(unittest.TestCase):
    """Optional history must not hold validation after its findings are ready."""

    def fake_git(self, body: str):
        root = Path(tempfile.mkdtemp(prefix="cmux-registry-history-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        git = root / "git"
        git.write_text(f"#!{sys.executable}\nimport os, sys, time\n" + body, encoding="utf-8")
        git.chmod(0o755)
        environment = mock.patch.dict(os.environ, {"PATH": str(root) + os.pathsep + os.environ["PATH"]})
        return root, environment

    def bounded(self, root: Path):
        """The 0.1 s deadline, counted from the fake Git's `ready`."""
        ready = root / "ready"
        clock = mock.patch.multiple(validator, time=ReadyClock(ready), selectors=ReadySelectors(ready))
        timeout = mock.patch.object(validator, "ATTRIBUTION_TIMEOUT_SECONDS", 0.1, create=True)
        return clock, timeout

    def assert_not_waited(self, root: Path):
        self.assertFalse((root / "finished").exists(), "optional history waited for the producer to finish")

    def wait_gone(self, pid_file: Path):
        """Wait (bounded) until the process in pid_file has exited; a killed one exits at once."""
        deadline = time.monotonic() + 20
        pid = int(pid_file.read_text())
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            try:  # Killed but not yet reaped (a container's init may never reap it): gone all the same.
                if Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] == "Z":
                    return
            except (OSError, IndexError):
                pass
            time.sleep(0.05)

    def timed_history(self, body: str, paths: set[str], boundary: set[str] = frozenset()):
        root, environment = self.fake_git(body)
        clock, timeout = self.bounded(root)
        with environment, clock, timeout:
            result = validator.added_by_each(paths, root, boundary)
        self.assert_not_waited(root)
        if (root / "pid").exists():
            with self.assertRaises(ProcessLookupError, msg="history child was not reaped"):
                os.kill(int((root / "pid").read_text()), 0)
        return result

    def test_resolved_paths_return_without_reading_the_rest_of_history(self):
        found = self.timed_history(
            "open('pid', 'w').write(str(os.getpid()))\n"
            "os.write(1, b'\\x01' + b'a' * 40 + b'\\tnewest addition\\0\\ntests/test_one.py\\0')\n"
            + READY + STALL, {"tests/test_one.py"})
        self.assertEqual(found, {"tests/test_one.py": "aaaaaaaaaaaa (newest addition)"})

    def test_no_output_stops_at_the_optional_history_deadline(self):
        self.assertEqual(self.timed_history(
            "open('pid', 'w').write(str(os.getpid()))\n" + READY + STALL,
            {"tests/test_missing.py"}), {})

    def test_deadline_preserves_complete_partial_attribution(self):
        found = self.timed_history(
            "os.write(1, b'\\x01' + b'a' * 40 + b'\\taddition\\0\\ntests/test_one.py\\0')\n"
            + READY + STALL, {"tests/test_one.py", "tests/test_missing.py"})
        self.assertEqual(found, {"tests/test_one.py": "aaaaaaaaaaaa (addition)"})

    def test_shallow_boundary_is_not_attributed_and_still_resolves_the_path(self):
        self.assertEqual(self.timed_history(
            "os.write(1, b'\\x01' + b'a' * 40 + b'\\tcut history\\0\\ntests/test_one.py\\0')\n"
            + READY + STALL, {"tests/test_one.py"}, {"a" * 40}), {})

    def test_noisy_history_and_oversized_header_do_not_attribute_the_wrong_commit(self):
        found = self.timed_history(
            "os.write(1, b'\\x01' + b'a' * 40 + b'\\tgood\\0')\n"
            "os.write(1, b'\\x01' + b'b' * 40 + b'\\t' + b'x' * 200000 + b'\\0\\ntests/test_one.py\\0')\n"
            "os.write(1, b'\\x01' + b'c' * 40 + b'\\tavailable\\0\\ntests/test_two.py\\0')\n" + READY,
            {"tests/test_one.py", "tests/test_two.py"})
        self.assertEqual(found, {"tests/test_two.py": "cccccccccccc (available)"})

    def test_unavailable_history_leaves_warning_text_and_details_intact(self):
        root, environment = self.fake_git(READY + STALL)
        warnings = ["tests/test_one.py: missing execution path\n  registration details", "other warning"]
        clock, timeout = self.bounded(root)
        with environment, clock, timeout:
            self.assertEqual(validator.attribute(warnings, root), warnings)
        self.assert_not_waited(root)

    # The helper holds Git's stdout and would write `survived` 2 s later; the reader's deadline ends
    # 0.1 s after `ready`. Waiting for the helper's exit (a killed one exits at once, a live one only
    # after it wrote) decides it without a sleep.
    HELPER = ("import os, time; from pathlib import Path; Path('helper.tmp').write_text(str(os.getpid())); "
              "os.replace('helper.tmp', 'helper'); time.sleep(2); Path('survived').write_text('alive')")

    def spawn_helper(self) -> str:
        return (f"import subprocess\nsubprocess.Popen([sys.executable, '-c', {self.HELPER!r}])\n"
                "while not os.path.exists('helper'):\n    time.sleep(0.01)\n")

    def test_git_helper_retaining_stdout_cannot_extend_the_shared_deadline(self):
        root, environment = self.fake_git(self.spawn_helper() + READY)
        warnings = ["tests/test_one.py: missing execution path\n  registration details"]
        clock, timeout = self.bounded(root)
        with environment, clock, timeout:
            self.assertEqual(validator.attribute(warnings, root), warnings)
        self.wait_gone(root / "helper")
        self.assertFalse((root / "survived").exists(), "optional Git left a running helper")

    def test_early_completion_stops_the_history_helper_group(self):
        root, environment = self.fake_git(
            self.spawn_helper()
            + "os.write(1, b'\\x01' + b'a' * 40 + b'\\taddition\\0\\ntests/test_one.py\\0')\n" + READY + STALL)
        clock, timeout = self.bounded(root)
        with environment, clock, timeout:
            self.assertEqual(validator.added_by_each({"tests/test_one.py"}, root, set()),
                             {"tests/test_one.py": "aaaaaaaaaaaa (addition)"})
        self.wait_gone(root / "helper")
        self.assertFalse((root / "survived").exists(), "early completion left a running helper")

    def test_optional_history_failure_preserves_findings_and_validation_exit_code(self):
        warnings = ["tests/test_one.py: missing execution path\n  registration details"]
        for producer in (READY + STALL, "sys.exit(128)\n"):
            root, environment = self.fake_git(producer)
            for expected_code in (0, 1):
                (root / "ready").unlink(missing_ok=True)
                errors = ["invalid registration"] if expected_code else []
                clock, timeout = self.bounded(root)
                with self.subTest(producer=producer, expected_code=expected_code), environment, clock, timeout, \
                        mock.patch.object(validator, "registry_findings", return_value=(errors, warnings, {})), \
                        mock.patch.object(validator, "report_warnings") as report, \
                        mock.patch("sys.stdout", new_callable=io.StringIO), \
                        mock.patch("sys.stderr", new_callable=io.StringIO) as stderr:
                    self.assertEqual(validator.main(["--repo-root", str(root)]), expected_code)
                    report.assert_called_once_with(warnings)
                    if errors:
                        self.assertIn("invalid registration", stderr.getvalue())


class RegistryFindingsJudgedAgainstTheBase(unittest.TestCase):
    """Leo, 2026-11-05, after one direct push's unregistered test reddened every pull request:
    "There is no way that, like, the notion of not adding tests should block CI."

    A test that does not run warns, whoever added it. Any other registry finding the base already
    has warns, naming the file and the commit that added it; only one this change adds fails.
    A linux-guard lane the workflows contradict is such a finding: the lane is derived from the
    workflows, and --write fixes it without making any test run. With --warn-only (a push)
    nothing fails.
    """

    def setUp(self) -> None:
        temp = Path(tempfile.mkdtemp(prefix="cmux-registry-base-findings-"))
        self.addCleanup(shutil.rmtree, temp, ignore_errors=True)
        self.repo = temp
        self.git("init", "-b", "main")
        (temp / "tests").mkdir()
        (temp / ".github" / "workflows").mkdir(parents=True)
        self.write(".github/workflows/ci-guards.yml",
                   "name: guards\njobs:\n  guard:\n    steps:\n      - run: python3 tests/test_base.py\n")
        self.write("tests/test_base.py", "")
        self.write("tests/test-execution.toml",
                   'version = 1\n\n[[test]]\npath = "tests/test_base.py"\nlane = "linux-guard"\n')
        self.commit("base")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-c", "user.email=ci@example.com", "-c", "user.name=ci", *args],
                              cwd=self.repo, check=True, capture_output=True, text=True).stdout.strip()

    def write(self, path: str, text: str) -> None:
        (self.repo / path).write_text(text, encoding="utf-8")

    def register(self, path: str) -> None:
        with (self.repo / "tests" / "test-execution.toml").open("a", encoding="utf-8") as registry:
            registry.write(f'\n[[test]]\npath = "{path}"\nlane = "linux-guard"\n')

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-m", message)
        return self.git("rev-parse", "HEAD")

    def run_validator(self, base: str, *extra: str) -> subprocess.CompletedProcess[str]:
        env = {**os.environ, "GITHUB_ACTIONS": "true"}
        env.pop("GITHUB_STEP_SUMMARY", None)
        return subprocess.run([sys.executable, str(VALIDATOR), "--repo-root", str(self.repo),
                               "--base-sha", base, *extra],
                              cwd=self.repo, capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)

    def direct_push_of_a_dead_registration(self) -> str:
        """test_nightly_one_mini.py's shape: registered linux-guard, no workflow step runs it."""
        self.write("tests/test_direct.py", "")
        self.register("tests/test_direct.py")
        return self.commit("direct push: a test no step runs")

    def test_a_dead_registration_already_on_the_base_warns_with_its_commit(self) -> None:
        added_by = self.direct_push_of_a_dead_registration()
        base = self.git("rev-parse", "HEAD")
        self.git("checkout", "-b", "feature")
        self.write("tests/test_base.py", "# an unrelated change\n")
        self.commit("feature")

        result = self.run_validator(base)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        warning = next((line for line in result.stdout.splitlines()
                        if line.startswith("::warning file=tests/test_direct.py")), "")
        self.assertIn("linux-guard lane is not run by any workflow", warning, result.stdout)
        self.assertIn(added_by[:12], warning)

    def test_a_dead_registration_this_branch_adds_fails_and_write_fixes_it(self) -> None:
        """#30360: registered linux-guard, no step runs it. The lane is derived from the workflows
        (Leo, 2026-11-16: "fewer sources of truth for individual things"), so the change that makes
        the two disagree fails, and --write fixes it without making any test run."""
        base = self.git("rev-parse", "HEAD")
        self.git("checkout", "-b", "feature")
        self.direct_push_of_a_dead_registration()

        result = self.run_validator(base)

        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(validator.unrun_linux_guard("tests/test_direct.py"), result.stderr)

        fixed = self.run_validator(base, "--write")
        self.assertEqual(fixed.returncode, 0, fixed.stdout + fixed.stderr)
        self.assertIn("moved tests/test_direct.py to lane manual", fixed.stdout)
        entry = next(e for e in validator.load_tree(self.repo) if e["path"] == "tests/test_direct.py")
        self.assertEqual(entry, {"path": "tests/test_direct.py", "lane": "manual",
                                 "reason": validator.derived_reason("tests/test_direct.py")})

    def test_removing_a_step_fails_until_write_follows_and_restoring_it_moves_back(self) -> None:
        """The step is the only edit: --write (the pre-commit hook runs it) keeps the entry in step."""
        base = self.git("rev-parse", "HEAD")
        self.git("checkout", "-b", "feature")
        self.write(".github/workflows/ci-guards.yml", "name: guards\njobs:\n  guard:\n    steps: []\n")
        self.commit("remove the step")

        result = self.run_validator(base)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(validator.unrun_linux_guard("tests/test_base.py"), result.stderr)

        self.assertEqual(validator.rederive_lanes(self.repo, only=set()), [])  # the hook's scope holds
        self.assertEqual(validator.rederive_lanes(self.repo), [("tests/test_base.py", "manual")])
        self.commit("derive the lane")
        self.assertEqual(self.run_validator(base).returncode, 0)

        self.write(".github/workflows/ci-guards.yml",
                   "name: guards\njobs:\n  guard:\n    steps:\n      - run: python3 tests/test_base.py\n")
        result = self.run_validator(base)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(validator.stale_derived_manual("tests/test_base.py"), result.stderr)
        self.assertEqual(validator.rederive_lanes(self.repo), [("tests/test_base.py", "linux-guard")])
        entry = next(e for e in validator.load_tree(self.repo) if e["path"] == "tests/test_base.py")
        self.assertEqual(entry, {"path": "tests/test_base.py", "lane": "linux-guard"})
        self.assertEqual(self.run_validator(base).returncode, 0)

    def test_a_persons_manual_reason_is_never_rederived(self) -> None:
        self.write("tests/test-execution.toml",
                   'version = 1\n\n[[test]]\npath = "tests/test_base.py"\nlane = "manual"\n'
                   'reason = "needs a signed-in Mac"\n')
        self.assertEqual(validator.rederive_lanes(self.repo), [])
        errors, _, _ = validator.validate(self.repo, added=set())
        self.assertEqual(errors, [])

    def test_a_stale_entry_this_branch_adds_still_fails(self) -> None:
        base = self.git("rev-parse", "HEAD")
        self.git("checkout", "-b", "feature")
        self.register("tests/test_gone.py")
        self.commit("an entry for a test that does not exist")

        result = self.run_validator(base)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("tests/test_gone.py: registry entry points to a missing test", result.stderr)

    def test_an_unregistered_test_already_on_the_base_names_the_commit_that_added_it(self) -> None:
        self.write("tests/test_orphan.py", "")
        added_by = self.commit("direct push: an unregistered test")
        base = added_by
        self.git("checkout", "-b", "feature")
        self.write("tests/test_base.py", "# an unrelated change\n")
        self.commit("feature")

        result = self.run_validator(base)

        self.assertEqual(result.returncode, 0, result.stderr)
        warning = next((line for line in result.stdout.splitlines()
                        if line.startswith("::warning file=tests/test_orphan.py")), "")
        self.assertIn(added_by[:12], warning, result.stdout)

    def test_a_test_this_branch_renames_without_registering_warns_as_added(self) -> None:
        self.write("tests/test_old.py", "print('a test long enough to be detected as a rename')\n" * 5)
        self.commit("old test, unregistered on the base")
        base = self.git("rev-parse", "HEAD")
        self.git("checkout", "-b", "feature")
        self.git("mv", "tests/test_old.py", "tests/test_new.py")
        self.commit("rename")

        result = self.run_validator(base)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("tests/test_new.py: added by this pull request with no execution registry entry",
                      result.stdout)

    def test_warn_only_turns_every_finding_into_a_warning(self) -> None:
        """A push to feat-cmux-next: the pushed commit's own finding warns too; base-red-watch reads it."""
        base = self.git("rev-parse", "HEAD")
        added_by = self.direct_push_of_a_dead_registration()

        result = self.run_validator(base, "--warn-only")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        warning = next((line for line in result.stdout.splitlines()
                        if line.startswith("::warning file=tests/test_direct.py")), "")
        self.assertIn("linux-guard lane is not run by any workflow", warning, result.stdout)
        self.assertIn(added_by[:12], warning)

    def test_the_feat_cmux_next_step_warns_only_on_a_push(self) -> None:
        import yaml
        steps = yaml.safe_load(NEXT_GUARDS_PATH.read_text(encoding="utf-8"))["jobs"]["tooling-tests"]["steps"]
        step = next(s for s in steps if "validate_test_execution_registry.py --pr-lanes feat-cmux-next" in s.get("run", ""))
        self.assertIn("$WARN_ONLY", step["run"])
        self.assertEqual(step["env"]["WARN_ONLY"], "${{ github.event_name == 'push' && '--warn-only' || '' }}")


LANE_TEST = """\
import os, pathlib, sys, time
log = pathlib.Path(os.environ["LANE_LOG"])
name = pathlib.Path(__file__).stem
with log.open("a") as stream:
    stream.write(f"start {name}\\n")
peers = int(os.environ.get("LANE_PEERS", "0"))
deadline = time.monotonic() + 5
while name.startswith("test_par") and time.monotonic() < deadline:
    if sum(line.startswith("start test_par") for line in log.read_text().splitlines()) >= peers:
        break
    time.sleep(0.02)
with log.open("a") as stream:
    stream.write(f"end {name}\\n")
print(f"output from {name}")
if name.endswith("hang"):
    time.sleep(60)
sys.exit(3 if name.endswith("fail") else 0)
"""


import test_execution_registry as registry  # noqa: E402  (scripts/ci is on sys.path above)

# The last feat-cmux-next commit with the single tests/test-execution.toml (639 entries).
PRE_SPLIT = "2337f96e4399ce0eba7fafb38fea5861634082ae"

LEGACY_REGISTRY = """\
# The header.
version = 1

[[test]]
path = "tests/test_ci_zeta.py"
lane = "linux-guard"

[[test]]
path = "tests/test_web_one.py"
lane = "macos-shell"
# A comment that stays with its entry.
serial = true

[[test]]
path = "tests/test_ci_alpha.py"
lane = "manual"
reason = "Run by hand."

# A section comment between entries.

[[test]]
path = "tests/test_lonely.py"
lane = "linux-guard"
requirements = ["fish"]

[[test]]
path = "tests/test_ci_mid.py"
lane = "legacy"
"""


def by_path(entries: list[dict[str, object]]) -> list[dict[str, object]]:
    return sorted(entries, key=lambda entry: str(entry["path"]))


class RegistrySplitTests(unittest.TestCase):
    """Leo, 2026-11-05, on hot files every pull request conflicts on: "i meant can you do all of htem".

    tests/test-execution.toml became tests/test-execution.d/<area>.toml. Every reader sees the
    same entries the single file gave, and a new entry touches only its area's file.
    """

    def make_legacy_root(self, text: str = LEGACY_REGISTRY) -> Path:
        root = Path(tempfile.mkdtemp(prefix="cmux-registry-split-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        (root / "tests").mkdir()
        (root / registry.LEGACY).write_text(text, encoding="utf-8")
        return root

    def test_the_split_reads_back_exactly_the_single_file(self) -> None:
        root = self.make_legacy_root()
        before = registry.load_tree(root)
        registry.split_legacy(root, minimum=2)

        self.assertFalse((root / registry.LEGACY).exists())
        self.assertEqual(sorted(path.name for path in (root / registry.FRAGMENTS).iterdir()),
                         ["ci.toml", "other.toml"])
        self.assertEqual(by_path(registry.load_tree(root)), by_path(before))
        self.assertEqual(registry.layout_findings(root), [])
        ci = (root / registry.FRAGMENTS / "ci.toml").read_text(encoding="utf-8")
        self.assertLess(ci.index("test_ci_alpha"), ci.index("test_ci_mid"))
        self.assertLess(ci.index("test_ci_mid"), ci.index("test_ci_zeta"))
        self.assertIn("# A comment that stays with its entry.\nserial = true",
                      (root / registry.FRAGMENTS / "other.toml").read_text(encoding="utf-8"))

    def test_the_merged_text_is_one_registry_tomllib_reads(self) -> None:
        import tomllib

        root = self.make_legacy_root()
        before = registry.load_tree(root)
        registry.split_legacy(root, minimum=2)
        merged = tomllib.loads(registry.merged_text(registry.registry_sources(root)))
        self.assertEqual(merged["version"], 1)
        self.assertEqual(by_path(merged["test"]), by_path(before))

    def test_the_real_pre_split_registry_splits_into_the_same_entries(self) -> None:
        """The byte-identical check on the real file: the single file at the last commit that had it,
        split here, reads back the same 639 entries."""
        try:
            text = subprocess.check_output(["git", "show", f"{PRE_SPLIT}:{registry.LEGACY}"], cwd=ROOT,
                                           text=True, stderr=subprocess.DEVNULL)
        except (OSError, subprocess.CalledProcessError):
            self.skipTest(f"{PRE_SPLIT[:12]} is not in this clone's history")
        root = self.make_legacy_root(text)
        before = registry.load_tree(root)
        registry.split_legacy(root)
        after = registry.load_tree(root)
        self.assertEqual(len(after), 639)
        self.assertEqual(by_path(after), by_path(before))
        self.assertEqual(registry.layout_findings(root), [])

    def test_the_checked_in_fragments_are_placed_and_sorted(self) -> None:
        self.assertFalse((ROOT / registry.LEGACY).exists(), "the single registry file came back")
        self.assertEqual(registry.layout_findings(ROOT), [])

    def test_an_old_single_file_beside_the_fragments_is_read_and_flagged(self) -> None:
        root = self.make_legacy_root()
        registry.split_legacy(root, minimum=2)
        (root / registry.LEGACY).write_text(
            'version = 1\n\n[[test]]\npath = "tests/test_stale.py"\nlane = "linux-guard"\n', encoding="utf-8")
        self.assertIn("tests/test_stale.py", [entry["path"] for entry in registry.load_tree(root)])
        self.assertTrue(any("absorb" in finding for finding in registry.layout_findings(root)))

    def test_a_misplaced_or_unsorted_entry_warns_and_fix_repairs_it(self) -> None:
        root = self.make_legacy_root()
        registry.split_legacy(root, minimum=2)
        with (root / registry.FRAGMENTS / "other.toml").open("a", encoding="utf-8") as other:
            other.write('\n[[test]]\npath = "tests/test_ci_beta.py"\nlane = "linux-guard"\n')
        findings = registry.layout_findings(root)
        self.assertTrue(any(finding.startswith("tests/test_ci_beta.py: registered in") for finding in findings))
        self.assertTrue(any("not sorted" in finding for finding in findings))

        before = registry.load_tree(root)
        self.assertEqual(registry.main(["--repo-root", str(root), "fix"]), 0)
        self.assertEqual(registry.layout_findings(root), [])
        self.assertEqual(by_path(registry.load_tree(root)), by_path(before))

    def test_fix_refuses_a_duplicate_instead_of_dropping_one(self) -> None:
        root = self.make_legacy_root()
        registry.split_legacy(root, minimum=2)
        with (root / registry.FRAGMENTS / "other.toml").open("a", encoding="utf-8") as other:
            other.write('\n[[test]]\npath = "tests/test_ci_alpha.py"\nlane = "linux-guard"\n')
        before = {path.name: path.read_text(encoding="utf-8") for path in (root / registry.FRAGMENTS).iterdir()}
        self.assertEqual(registry.main(["--repo-root", str(root), "fix"]), 1)
        self.assertEqual({path.name: path.read_text(encoding="utf-8")
                          for path in (root / registry.FRAGMENTS).iterdir()}, before)

    def test_a_fragment_may_not_carry_a_version_or_be_empty(self) -> None:
        with self.assertRaisesRegex(ValueError, "only \\[\\[test\\]\\] entries"):
            registry.parse_registry("version = 1\n", "x.toml", fragment=True)
        with self.assertRaisesRegex(ValueError, "expected \\[\\[test\\]\\] entries"):
            registry.parse_registry("# nothing\n", "x.toml", fragment=True)

    def test_write_registers_a_new_test_in_its_area_at_its_sorted_place(self) -> None:
        root = self.make_legacy_root()
        registry.split_legacy(root, minimum=2)
        (root / ".github" / "workflows").mkdir(parents=True)
        (root / ".github" / "workflows" / "ci-guards.yml").write_text(
            "jobs:\n  g:\n    steps:\n      - run: python3 tests/test_ci_beta.py\n"
            "      - run: python3 tests/test_new_area.py\n", encoding="utf-8")
        for name in ("test_ci_zeta", "test_web_one", "test_ci_alpha", "test_lonely", "test_ci_mid",
                     "test_ci_beta", "test_new_area"):
            (root / "tests" / f"{name}.py").write_text("", encoding="utf-8")
        other_before = (root / registry.FRAGMENTS / "other.toml").read_text(encoding="utf-8")

        ci_before = (root / registry.FRAGMENTS / "ci.toml").read_text(encoding="utf-8")
        self.assertEqual(validator.register_derivable(root, only={"tests/test_ci_beta.py"}), ["tests/test_ci_beta.py"])

        # RFD 0212: a new entry gets a file of its own; the area fragments never grow.
        self.assertEqual((root / registry.FRAGMENTS / "ci.toml").read_text(encoding="utf-8"), ci_before)
        self.assertEqual((root / registry.FRAGMENTS / "test_ci_beta.toml").read_text(encoding="utf-8"),
                         '[[test]]\npath = "tests/test_ci_beta.py"\nlane = "linux-guard"\n')
        self.assertEqual((root / registry.FRAGMENTS / "other.toml").read_text(encoding="utf-8"), other_before)
        self.assertEqual(validator.register_derivable(root), ["tests/test_new_area.py"])
        self.assertTrue((root / registry.FRAGMENTS / "test_new_area.toml").is_file())
        self.assertEqual((root / registry.FRAGMENTS / "other.toml").read_text(encoding="utf-8"), other_before)
        self.assertEqual(registry.layout_findings(root), [])
        self.assertIn("tests/test_ci_beta.py", [entry["path"] for entry in registry.load_tree(root)])

    def test_an_entry_file_is_named_for_its_test_and_never_for_an_area(self) -> None:
        self.assertEqual(registry.entry_name("tests/test_ci_foo.py"), "test_ci_foo.toml")
        self.assertEqual(registry.entry_name("tests/ui-structure/test_x.py"), "ui-structure__test_x.toml")
        self.assertEqual(registry.entry_name("tests/smoke.py"), "entry__smoke.toml")
        self.assertFalse(registry.is_area_name(registry.entry_name("tests/smoke.py")))

    def test_a_one_entry_file_in_the_wrong_name_warns_and_fix_renames_it(self) -> None:
        root = self.make_legacy_root()
        registry.split_legacy(root, minimum=2)
        (root / registry.FRAGMENTS / "test_wrong.toml").write_text(
            '[[test]]\npath = "tests/test_ci_beta.py"\nlane = "linux-guard"\n', encoding="utf-8")
        self.assertTrue(any("test_ci_beta.py: registered in" in finding for finding in registry.layout_findings(root)))
        self.assertEqual(registry.main(["--repo-root", str(root), "fix"]), 0)
        self.assertFalse((root / registry.FRAGMENTS / "test_wrong.toml").exists())
        self.assertTrue((root / registry.FRAGMENTS / "test_ci_beta.toml").is_file())
        self.assertEqual(registry.layout_findings(root), [])


class GrownFragmentGateTests(unittest.TestCase):
    """RFD 0212's gate: a pull request may not add an entry to an area fragment (#80582 conflicted on ci.toml)."""

    def setUp(self) -> None:
        self.repo = Path(tempfile.mkdtemp(prefix="cmux-registry-gate-"))
        self.addCleanup(shutil.rmtree, self.repo, ignore_errors=True)
        self.git("init", "-q", "-b", "main")
        (self.repo / "tests").mkdir()
        (self.repo / registry.LEGACY).write_text(LEGACY_REGISTRY, encoding="utf-8")
        registry.split_legacy(self.repo, minimum=2)
        self.base = self.commit("fragments")

    def git(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(["git", "-c", "user.email=ci@example.com", "-c", "user.name=ci", *args],
                              cwd=self.repo, check=True, capture_output=True, text=True)

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD").stdout.strip()

    def test_an_appended_area_entry_is_refused_and_fix_base_moves_it_to_its_own_file(self) -> None:
        ci = self.repo / registry.FRAGMENTS / "ci.toml"
        ci.write_text(ci.read_text(encoding="utf-8") + '\n[[test]]\npath = "tests/test_ci_beta.py"\nlane = "linux-guard"\n',
                      encoding="utf-8")
        self.assertEqual(registry.grown_fragment_entries(self.repo, self.base), {"tests/test_ci_beta.py"})

        self.assertEqual(registry.main(["--repo-root", str(self.repo), "fix", "--base", self.base]), 0)

        self.assertEqual(registry.grown_fragment_entries(self.repo, self.base), set())
        self.assertNotIn("test_ci_beta", ci.read_text(encoding="utf-8"))
        self.assertTrue((self.repo / registry.FRAGMENTS / "test_ci_beta.toml").is_file())
        self.assertEqual(registry.layout_findings(self.repo), [])

    def test_a_moved_or_edited_area_entry_and_a_new_entry_file_pass(self) -> None:
        ci = self.repo / registry.FRAGMENTS / "ci.toml"
        ci.write_text(ci.read_text(encoding="utf-8").replace('lane = "legacy"', 'lane = "linux-guard"'),
                      encoding="utf-8")
        (self.repo / registry.FRAGMENTS / "test_ci_beta.toml").write_text(
            '[[test]]\npath = "tests/test_ci_beta.py"\nlane = "linux-guard"\n', encoding="utf-8")
        self.assertEqual(registry.grown_fragment_entries(self.repo, self.base), set())

    def test_two_branches_adding_tests_to_one_area_merge_without_a_conflict(self) -> None:
        for branch, name in (("one", "test_ci_beta"), ("two", "test_ci_gamma")):
            self.git("checkout", "-q", "-b", branch, self.base)
            (self.repo / "tests" / f"{name}.py").write_text("", encoding="utf-8")
            fragments = registry.Fragments(self.repo)
            fragments.put(f"tests/{name}.py", f'[[test]]\npath = "tests/{name}.py"\nlane = "linux-guard"')
            fragments.write()
            self.commit(name)
        self.git("checkout", "-q", "one")
        # merge-tree runs no merge driver, like GitHub's conflict check.
        tree = subprocess.run(["git", "merge-tree", "--write-tree", "one", "two"], cwd=self.repo,
                              capture_output=True, text=True)
        self.assertEqual(tree.returncode, 0, tree.stdout)


class LayoutFindingGateTests(unittest.TestCase):
    """A misplaced or unsorted registry entry fails the change that makes it, and only that change.

    cmux#78525 put tests/test_cmux_next_safe_storage_keys.py back in ci.toml beside its cmux.toml entry and
    left ci.toml unsorted. The validator only warned, so the misfile landed, and the registry's own test
    (test_the_checked_in_fragments_are_placed_and_sorted) went red only on later pull requests that edited
    that test (cmux#76071, fixed by cmux#82374).
    """

    def make_root(self) -> Path:
        root = Path(tempfile.mkdtemp(prefix="cmux-registry-layout-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        (root / "tests").mkdir()
        (root / ".github" / "workflows").mkdir(parents=True)
        (root / ".github" / "workflows" / "ci-guards.yml").write_text(GUARD_WORKFLOW, encoding="utf-8")
        for name in ("test_ci_zeta", "test_web_one", "test_ci_alpha", "test_lonely", "test_ci_mid", "test_ci_beta"):
            (root / "tests" / f"{name}.py").write_text("#!/usr/bin/env python3\n", encoding="utf-8")
        (root / registry.LEGACY).write_text(LEGACY_REGISTRY, encoding="utf-8")
        registry.split_legacy(root, minimum=2)
        return root

    @staticmethod
    def misfile(root: Path) -> None:
        """A ci entry appended to other.toml: in the wrong fragment, and other.toml no longer sorted."""
        with (root / registry.FRAGMENTS / "other.toml").open("a", encoding="utf-8") as other:
            other.write('\n[[test]]\npath = "tests/test_ci_beta.py"\nlane = "linux-guard"\n')

    @staticmethod
    def layout(findings: list[str]) -> list[str]:
        return [finding for finding in findings if "registered in" in finding or "not sorted" in finding]

    def test_a_clean_registry_has_no_layout_error(self) -> None:
        errors, warnings, _ = validator.validate(self.make_root(), added=set(), base_duplicates=set())
        self.assertEqual(self.layout(errors + warnings), [])

    def test_a_misplaced_or_unsorted_entry_this_change_makes_fails(self) -> None:
        root = self.make_root()
        self.misfile(root)
        errors, _, _ = validator.validate(root, added=set(), base_duplicates=set())
        self.assertTrue(any(error.startswith("tests/test_ci_beta.py: registered in") for error in errors), errors)
        self.assertTrue(any("other.toml: entries are not sorted" in error for error in errors), errors)

    def test_a_layout_finding_the_base_already_has_only_warns(self) -> None:
        root = self.make_root()
        self.misfile(root)
        # The base's tree is this tree: every finding is already so on the base.
        with mock.patch.object(validator, "base_tree_findings", side_effect=lambda tree, base, judge: set(judge(tree))):
            errors, warnings, _ = validator.registry_findings(root, "0" * 40)
        self.assertEqual(self.layout(errors), [])
        self.assertTrue(any(warning.startswith("tests/test_ci_beta.py: registered in")
                            and warning.endswith("(already so on the base, so this warns)") for warning in warnings),
                        warnings)


class RegistrySplitGitTests(unittest.TestCase):
    """Reading a commit's registry, and moving an open branch's edits to the old file into the fragments."""

    def setUp(self) -> None:
        self.repo = Path(tempfile.mkdtemp(prefix="cmux-registry-split-git-"))
        self.addCleanup(shutil.rmtree, self.repo, ignore_errors=True)
        self.git("init", "-q", "-b", "main")
        (self.repo / "tests").mkdir()
        (self.repo / registry.LEGACY).write_text(LEGACY_REGISTRY, encoding="utf-8")
        self.commit("the single file")

    def git(self, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
        return subprocess.run(["git", "-c", "user.email=ci@example.com", "-c", "user.name=ci", *args],
                              cwd=self.repo, check=check, capture_output=True, text=True)

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD").stdout.strip()

    def edit_legacy_on_a_branch(self) -> None:
        self.git("checkout", "-q", "-b", "feature")
        text = LEGACY_REGISTRY.replace('lane = "legacy"', 'lane = "linux-guard"')  # changed
        text = text.replace('[[test]]\npath = "tests/test_ci_zeta.py"\nlane = "linux-guard"\n\n', "")  # removed
        text = text.replace('version = 1\n', 'version = 1\n\n[[test]]\npath = "tests/test_web_two.py"\n'
                            'lane = "linux-guard"\n')  # added at the top, the old habit
        (self.repo / registry.LEGACY).write_text(text, encoding="utf-8")
        self.commit("feature edits the single file")
        self.git("checkout", "-q", "main")
        registry.split_legacy(self.repo, minimum=2)
        self.split = self.commit("split")

    def expected(self) -> list[dict[str, object]]:
        entries = [dict(entry) for entry in registry.parse_registry(LEGACY_REGISTRY, "x")
                   if entry["path"] != "tests/test_ci_zeta.py"]
        for entry in entries:
            if entry["path"] == "tests/test_ci_mid.py":
                entry["lane"] = "linux-guard"
        return by_path([*entries, {"path": "tests/test_web_two.py", "lane": "linux-guard"}])

    def test_a_commits_registry_reads_from_git_in_either_layout(self) -> None:
        old = self.git("rev-parse", "HEAD").stdout.strip()
        registry.split_legacy(self.repo, minimum=2)
        new = self.commit("split")
        self.assertEqual(by_path(registry.load_tree_at(self.repo, new)),
                         by_path(registry.load_tree_at(self.repo, old)))
        self.assertEqual(len(registry.registry_sources_at(self.repo, new)), 2)

    def test_absorb_resolves_a_merge_of_the_split_into_a_branch(self) -> None:
        self.edit_legacy_on_a_branch()
        self.git("checkout", "-q", "feature")
        self.assertNotEqual(self.git("merge", "-q", "main", check=False).returncode, 0)  # modify/delete

        self.assertEqual(registry.main(["--repo-root", str(self.repo), "absorb"]), 0)

        self.assertFalse((self.repo / registry.LEGACY).exists())
        self.assertEqual(by_path(registry.load_tree(self.repo)), self.expected())
        self.assertEqual(registry.layout_findings(self.repo), [])
        self.assertEqual(self.git("diff", "--name-only", "--diff-filter=U").stdout.strip(), "")

    def test_absorb_resolves_a_rebase_onto_the_split(self) -> None:
        self.edit_legacy_on_a_branch()
        self.git("checkout", "-q", "feature")
        self.assertNotEqual(self.git("rebase", "main", check=False).returncode, 0)

        self.assertEqual(registry.main(["--repo-root", str(self.repo), "absorb"]), 0)

        self.assertEqual(by_path(registry.load_tree(self.repo)), self.expected())
        self.assertEqual(self.git("diff", "--name-only", "--diff-filter=U").stdout.strip(), "")


class LaneRunnerTests(unittest.TestCase):
    def test_shard_detection_skips_parsing_only_proven_negative_sources(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "test_sample.py"
            path.write_text('if __name__ == "__main__":\n    unittest.main()\n', encoding="utf-8")
            with mock.patch.object(runner.ast, "parse", wraps=runner.ast.parse) as parse:
                self.assertFalse(runner.supports_unittest_shard(path))
                parse.assert_not_called()
                path.write_text('if __name__ == "__main__":\n    unittest_shard.main()\n', encoding="utf-8")
                self.assertTrue(runner.supports_unittest_shard(path))
                parse.assert_called_once()

    def test_shard_detection_keeps_existing_ast_decisions(self) -> None:
        cases = (
            ('if "__main__" == __name__:\n    unittest_shard.main()\n', True),
            ('# unittest_shard.main()\nif __name__ == "__main__":\n    pass\n', False),
            ('if __name__ == "other":\n    unittest_shard.main()\n', False),
            ('if __name__ == "__main__":\n    ｕｎｉｔｔｅｓｔ_ｓｈａｒｄ.ｍａｉｎ()\n', True),
            ('if __name__ == "__ma\\x69n__":\n    unittest_shard.main()\n', True),
            ('unittest_shard.main(\n', False),
            ('# café\nprint("ok")\n', False),
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "test_sample.py"
            self.assertFalse(runner.supports_unittest_shard(path))
            for source, expected in cases:
                with self.subTest(source=source):
                    path.write_text(source, encoding="utf-8")
                    self.assertEqual(runner.supports_unittest_shard(path), expected)
            path.write_bytes(b"\xff")
            self.assertFalse(runner.supports_unittest_shard(path))

    def test_invalid_timeouts_are_rejected_before_listing_tests(self) -> None:
        for timeout in ("0", "-1", "nan", "inf", "-inf"):
            with self.subTest(timeout=timeout):
                result = subprocess.run(
                    [sys.executable, str(RUNNER), "--lane", "linux-guard",
                     "--list", f"--timeout={timeout}"],
                    cwd=ROOT, capture_output=True, text=True, stdin=subprocess.DEVNULL
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("--timeout must be a positive finite number", result.stderr)
                self.assertEqual(result.stdout, "")

    def run_lane(self, registry: str, names: list[str], *args: str, peers: int) -> tuple[int, list[str], str]:
        root = Path(tempfile.mkdtemp(prefix="cmux-lane-runner-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        (root / "tests").mkdir()
        for name in names:
            (root / "tests" / f"{name}.py").write_text(LANE_TEST, encoding="utf-8")
        manifest = root / "tests" / "test-execution.toml"
        manifest.write_text(registry, encoding="utf-8")
        log = root / "lane.log"
        log.touch()
        output = io.StringIO()
        with mock.patch.object(runner, "ROOT", root), \
                mock.patch.dict(runner.os.environ, {"LANE_LOG": str(log), "LANE_PEERS": str(peers)}), \
                mock.patch.object(runner.sys, "stdout", output):
            code = runner.main(list(args))
        return code, log.read_text().splitlines(), output.getvalue()

    @staticmethod
    def entry(name: str, lane: str, extra: str = "") -> str:
        return f'\n[[test]]\npath = "tests/{name}.py"\nlane = "{lane}"\n{extra}'

    def test_jobs_run_tests_concurrently(self) -> None:
        names = ["test_par_a", "test_par_b", "test_par_c"]
        registry = "version = 1\n" + "".join(self.entry(name, "lane-a") for name in names)
        code, log, output = self.run_lane(registry, names, "--lane", "lane-a", "--jobs", "3", peers=3)
        self.assertEqual(code, 0, output)
        events = [line.split()[0] for line in log]
        self.assertEqual(events[:3], ["start"] * 3, log)
        # Output stays grouped per test, in registry order.
        self.assertLess(output.index("output from test_par_a"), output.index("==> tests/test_par_b.py"))

    def test_serial_entries_run_alone_before_the_pool(self) -> None:
        names = ["test_par_a", "test_par_b", "test_serial"]
        registry = (
            "version = 1\n"
            + self.entry("test_par_a", "lane-a")
            + self.entry("test_serial", "lane-b", "serial = true\n")
            + self.entry("test_par_b", "lane-b")
        )
        code, log, output = self.run_lane(
            registry, names, "--lane", "lane-a", "--lane", "lane-b", "--jobs", "4", peers=2
        )
        self.assertEqual(code, 0, output)
        self.assertEqual(log[:2], [log[0], "end test_serial"], log)
        self.assertTrue(log[0].startswith("start test_serial"), log)

    def test_a_failure_reports_every_failing_test_after_running_all(self) -> None:
        names = ["test_par_fail", "test_par_ok", "test_par_other_fail"]
        registry = "version = 1\n" + "".join(self.entry(name, "lane-a") for name in names)
        code, log, output = self.run_lane(registry, names, "--lane", "lane-a", "--jobs", "2", peers=2)
        self.assertEqual(code, 1)
        self.assertEqual(sum(line.startswith("end") for line in log), 3, log)
        self.assertIn("FAILED: tests/test_par_fail.py (exit 3)", output)
        self.assertIn("FAILED: tests/test_par_other_fail.py (exit 3)", output)

    def test_the_manual_sweep_runs_the_manual_lane_and_nothing_else(self) -> None:
        # tests/test_ci_fork_runner_routing.py sat in the manual lane while red: no step ran it. The post-merge
        # batch's manual-lane job runs --manual-sweep; --lane manual still refuses the inventory lane.
        names = ["test_parked", "test_guarded"]
        registry = ("version = 1\n" + self.entry("test_parked", "manual", 'reason = "parked"\n')
                    + self.entry("test_guarded", "linux-guard"))
        code, log, output = self.run_lane(registry, names, "--manual-sweep", "--jobs", "2", peers=1)
        self.assertEqual(code, 0, output)
        self.assertEqual([line.split()[:2] for line in log if line.startswith("start")], [["start", "test_parked"]], log)
        with self.assertRaises(SystemExit) as refused:
            self.run_lane(registry, names, "--lane", "manual", peers=1)
        self.assertIn("inventory", str(refused.exception))

    def test_a_process_start_failure_reports_the_test_and_continues(self) -> None:
        original_popen = runner.subprocess.Popen

        def start_process(command, **kwargs):
            if Path(command[1]).stem == "test_start_fail":
                raise OSError("simulated process creation failure")
            return original_popen(command, **kwargs)

        for serial in (False, True):
            with self.subTest(serial=serial):
                names = ["test_start_fail", "test_ok"]
                registry = (
                    "version = 1\n"
                    + self.entry("test_start_fail", "lane-a", "serial = true\n" if serial else "")
                    + self.entry("test_ok", "lane-a")
                )
                with mock.patch.object(runner.subprocess, "Popen", side_effect=start_process):
                    code, log, output = self.run_lane(
                        registry, names, "--lane", "lane-a", "--jobs", "2", peers=0
                    )
                self.assertEqual(code, 1)
                self.assertIn("end test_ok", log)
                self.assertIn("output from test_ok", output)
                self.assertIn("simulated process creation failure", output)
                self.assertIn("FAILED: tests/test_start_fail.py (exit 1)", output)
                self.assertIn("2 tests in", output)
                self.assertIn("1 failed", output)

    def test_a_hung_test_is_killed_and_reported(self) -> None:
        # Neither process waits for a peer; only the deliberate hang reaches
        # the timeout, regardless of which process the scheduler starts first.
        names = ["test_hang", "test_ok"]
        registry = "version = 1\n" + "".join(self.entry(name, "lane-a") for name in names)
        code, log, output = self.run_lane(
            registry, names, "--lane", "lane-a", "--jobs", "2", "--timeout", "1", peers=0
        )
        self.assertEqual(code, 1)
        self.assertIn("killed after 1s timeout", output)
        self.assertIn("FAILED: tests/test_hang.py (exit 124)", output)
        self.assertIn("output from test_ok", output)

    def test_serial_parses_as_a_toml_boolean(self) -> None:
        entries = runner.load_tree.__globals__["parse_registry"](
            'version = 1\n[[test]]\npath = "tests/test_x.py"\nlane = "a"\nserial = true\n', "inline"
        )
        self.assertIs(entries[0]["serial"], True)

    def test_workflow_discovery_reads_every_lane_of_one_invocation(self) -> None:
        workflow = "run: python3 scripts/ci/run_python_test_lane.py --jobs 8 --lane one --lane=two --lane three\n"
        self.assertEqual(validator.runner_lanes_from_workflow_text(workflow), {"one", "two", "three"})

    def test_verify_local_jobs_option_keeps_recipe_tests_live(self) -> None:
        workflow = ["run: python3 scripts/verify-local.py --jobs 4\n"]
        discovered = validator.recipe_tests(workflow)
        self.assertIn("tests/test_normalize_pbxproj.py", discovered)



class RegistryValidationCostTests(unittest.TestCase):
    """Agent preflight gives the validator 30 s, and it took 28-45 s on real pull requests
    (2026-12-15, runs 49674393630 and 49674408464: "timed out after 30s"): it re-read every
    workflow file once per unregistered test, and read the base registry one `git show` per
    fragment, which a blobless clone turns into one fetch per file. The cost is bounded by how
    the work is shaped, so a slow runner cannot make it flaky, and the verdict is the old one."""

    WORKFLOWS = {
        "a.yml": "jobs:\n  a:\n    steps:\n      - run: python3 tests/test_one.py && python3 tests/test_one_more.py\n",
        "b.yml": "jobs:\n  b:\n    steps:\n      - run: python3 tests/test_two.py  # and tests/test_on.py\n",
        "c.yml": "jobs:\n  c:\n    steps:\n      - run: python3 xtests/test_three.pyc\n",
        "d.yaml": "jobs:\n  d:\n    steps:\n      - run: echo tests/\n",
    }
    STEPS = "[[step]]\nrun = 'python3 tests/test_step.py'\n"
    STEP_ENTRY = "run = 'python3 tests/nested/tests/test_deep.py'\n"
    FRAGMENTS = 8

    def setUp(self) -> None:
        self.repo = Path(tempfile.mkdtemp(prefix="cmux-registry-cost-"))
        self.addCleanup(shutil.rmtree, self.repo, ignore_errors=True)
        self.git("init", "-q", "-b", "main")
        for name, text in self.WORKFLOWS.items():
            self.write(f".github/workflows/{name}", text)
        self.write("ci/steps.toml", self.STEPS)
        self.write("ci/steps.d/deep.toml", self.STEP_ENTRY)
        self.registered = [f"tests/test_reg_{index}.py" for index in range(self.FRAGMENTS)]
        self.unrun = [f"tests/test_unrun_{index}.py" for index in range(12)]
        for name in ("one", "one_more", "on", "two", "three", "step", "deep"):
            self.write(f"tests/test_{name}.py", "")
        for path in [*self.registered, *self.unrun]:
            self.write(path, "")
        for index, path in enumerate(self.registered):
            # A fragment with CRLF line ends: read from git as `git show` through text=True read it.
            end = "\r\n" if index == 3 else "\n"
            self.write(f"tests/test-execution.d/{registry.entry_name(path)}",
                       end.join(["[[test]]", f'path = "{path}"', 'lane = "manual"', 'reason = "by hand"', ""]))
        self.base = self.commit("base")
        self.git("checkout", "-q", "-b", "feature")
        self.write("tests/test_new.py", "")
        self.write("tests/test_dead.py", "")
        self.write(f"tests/test-execution.d/{registry.entry_name('tests/test_dead.py')}",
                   '[[test]]\npath = "tests/test_dead.py"\nlane = "linux-guard"\n')
        self.commit("feature: a test no step runs, registered linux-guard")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-c", "user.email=ci@example.com", "-c", "user.name=ci",
                               "-c", "core.autocrlf=false", *args],
                              cwd=self.repo, check=True, capture_output=True, text=True).stdout.strip()

    def write(self, path: str, text: str) -> None:
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(text.encode("utf-8"))

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def test_each_workflow_file_is_read_at_most_once_per_validation(self) -> None:
        reads: dict[str, int] = {}
        real = Path.read_text

        def counting(path: Path, *args, **kwargs):
            reads[str(path)] = reads.get(str(path), 0) + 1
            return real(path, *args, **kwargs)

        with mock.patch.object(Path, "read_text", counting):
            errors, _, _ = validator.registry_findings(self.repo, self.base)
        self.assertTrue(errors, "the fixture must reach the base-tree judgement")
        workflow_reads = {path: count for path, count in reads.items()
                          if "/.github/workflows/" in path or "/ci/steps" in path}
        self.assertTrue(workflow_reads)
        self.assertEqual({path: count for path, count in workflow_reads.items() if count > 1}, {},
                         "a workflow or step file was read more than once in one validation")

    def test_the_base_registry_is_read_in_a_bounded_number_of_git_calls(self) -> None:
        calls: list[list[str]] = []
        real = subprocess.Popen

        def counting(args, *rest, **kwargs):
            if list(args)[:1] == ["git"]:
                calls.append(list(args))
            return real(args, *rest, **kwargs)

        with mock.patch.object(subprocess, "Popen", side_effect=counting):
            entries = registry.load_tree_at(self.repo, self.base)
        self.assertEqual(len(entries), self.FRAGMENTS)
        self.assertLessEqual(len(calls), 4, f"{self.FRAGMENTS} fragments took {len(calls)} git calls: {calls}")

    def test_the_base_registry_reads_as_git_show_read_it(self) -> None:
        names = self.git("ls-tree", "--name-only", self.base, "--", "tests/test-execution.d/").splitlines()
        shown = [(name, subprocess.run(["git", "show", f"{self.base}:{name}"], cwd=self.repo, check=True,
                                       capture_output=True, text=True).stdout) for name in sorted(names)]
        self.assertEqual(registry.registry_sources_at(self.repo, self.base), shown)

    def test_a_path_is_found_exactly_where_a_substring_scan_finds_it(self) -> None:
        text = "\n".join([*self.WORKFLOWS.values(), self.STEPS, self.STEP_ENTRY,
                          "tests/tests/test_x.py", "atests/test_y.py.bak", "tests/test_z", "tests/ test_w.py"])
        index = validator.PathIndex(text)
        candidates = ["tests/test_one.py", "tests/test_on.py", "tests/test_o", "tests/test_one_more.py",
                      "tests/test_three.py", "tests/test_three.pyc", "tests/test_deep.py", "tests/test_x.py",
                      "tests/tests/test_x.py", "tests/test_y.py", "tests/test_y.py.bak", "tests/test_z.py",
                      "tests/test_z", "tests/test_w.py", "tests/ test_w.py", "tests/", "test_one.py",
                      "tests/test_missing.py", "tests/test_step.py", "tests/test_on.py  ", ""]
        for path in candidates:
            self.assertEqual(path in index, path in text, path)

    def test_the_workflow_named_for_each_test_is_the_first_whose_text_runs_it(self) -> None:
        workflows = self.repo / ".github" / "workflows"
        steps = [self.repo / "ci" / "steps.toml", *sorted((self.repo / "ci" / "steps.d").glob("*.toml"))]

        def scan(path: str) -> str | None:
            for workflow in sorted(workflows.glob("*.y*ml")):
                if path in workflow.read_text(encoding="utf-8"):
                    return workflow.name
            return "pr-pipeline.yml" if any(path in step.read_text(encoding="utf-8") for step in steps) else None

        texts = validator.WorkflowTexts(workflows)
        for test in sorted((self.repo / "tests").glob("test_*.py")):
            path = test.relative_to(self.repo).as_posix()
            self.assertEqual(validator.workflow_running(path, workflows, texts), scan(path), path)
            self.assertEqual(validator.workflow_running(path, workflows), scan(path), path)

    def test_the_verdict_is_unchanged(self) -> None:
        env = {**os.environ, "GITHUB_ACTIONS": "true"}
        env.pop("GITHUB_STEP_SUMMARY", None)
        result = subprocess.run([sys.executable, "-I", str(VALIDATOR), "--repo-root", str(self.repo),
                                 "--base-sha", self.base], cwd=self.repo, capture_output=True, text=True,
                                env=env, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        errors = [line for line in result.stderr.splitlines() if line.startswith("  - ")]
        self.assertEqual(len(errors), 1, result.stdout + result.stderr)
        self.assertIn("tests/test_dead.py: linux-guard lane is not run by any workflow", errors[0])
        out = result.stdout
        for path, workflow in (("tests/test_one.py", "a.yml"), ("tests/test_on.py", "b.yml"),
                               ("tests/test_three.py", "c.yml"), ("tests/test_step.py", "pr-pipeline.yml"),
                               ("tests/test_deep.py", "pr-pipeline.yml")):
            self.assertIn(f"Lane derived from .github/workflows/{workflow}, which already runs {path}.", out)
        for path in [*self.unrun, "tests/test_new.py"]:
            self.assertIn(f"No workflow runs {path} directly", out)
        self.assertIn("tests/test_new.py: added by this pull request with no execution registry entry", out)
        self.assertIn("tests/test_unrun_0.py: test exists but has no execution registry entry", out)


if __name__ == "__main__":
    unittest.main()
