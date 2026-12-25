#!/usr/bin/env python3
"""Exercise the Linux route CLI and the real required-status gate."""

import ast
import contextlib
import io
import json
import multiprocessing
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


# `python3 -I` does not put the tests directory on sys.path.
ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tests") not in sys.path:
    sys.path.insert(0, str(ROOT / "tests"))
from test_ci_change_areas import (
    linux_preflight_needs,
    module,
    run_guard_status,
    run_linux_preflight,
    run_platform_gate,
    platform_gate_needs,
    workflow_job_block,
    workflow_job_step_script,
)


HELPER = ROOT / "scripts/ci/detect_linux_guard_changes.py"
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import detect_linux_guard_changes
import workflow_guard_groups
from workflow_guard_groups import (
    GROUPS, GUARD_WORKFLOW, direct_path_owners, groups_for_path, guard_steps, step_owners,
)
JOBS = {
    "submodule_forward_only": "workflow-guard-submodule-forward-only",
    "linux_guard_tests": "workflow-guard-tests",
    "linux_guard_history": "workflow-guard-history",
    "linux_guard_cli": "workflow-guard-cli-scripts",
    "linux_guard_source": "workflow-guard-source-lints",
    "ghosttykit_release": "ghosttykit-release-check",
}
REUSABLE_GUARDS = {
    route: job for route, job in JOBS.items()
    if route not in {"ghosttykit_release", "submodule_forward_only"}
}




def all_guards_no_release():
    """Every route a pull request falls open to when it changes none of the GhosttyKit release check's inputs."""
    return {name: "false" if name == "ghosttykit_release" else "true" for name in JOBS}


# ci.yml skips label events for labels it does not read (tests/test_ci_label_events_skip_full_ci.py).
LABEL_EVENT_GUARD = (
    # Removing a coverage label (full-ci, dev-build, ready-to-land) re-runs nothing (#58222).
    "!(github.event_name == 'pull_request' && github.event.pull_request.base.ref == 'feat-cmux-next' && (github.event.action == 'labeled' && !contains(fromJSON('[\"full-ci\",\"dev-build\",\"ready-to-land\"]'), github.event.label.name) || github.event.action == 'unlabeled'))"
)


def route_decision(paths, event="pull_request", macos="false"):
    with tempfile.TemporaryDirectory(prefix="cmux-linux-routes-") as temp:
        path = Path(temp) / "changed.txt"
        if paths is not None:
            path.write_text("\n".join(paths), encoding="utf-8")
        result = subprocess.run(
            [sys.executable, str(HELPER), "--event-name", event,
             "--macos", macos, "--files-from", str(path)],
            capture_output=True, text=True, check=True,
        )
    outputs = dict(line.split("=", 1) for line in result.stdout.splitlines())
    groups = tuple(json.loads(outputs.pop("linux_guard_test_groups")))
    # The submodule guard is an unconditional reusable-workflow job rather
    # than a routed input. Include its synthetic result in this gate payload.
    # The release check routes on its own inputs, not on the guard fail-open.
    guards = {name: value for name, value in outputs.items() if name != "ghosttykit_release"}
    outputs["submodule_forward_only"] = "true" if guards and all(value == "true" for value in guards.values()) else "false"
    return outputs, groups


def route(paths, event="pull_request", macos="false"):
    return route_decision(paths, event=event, macos=macos)[0]


class LinuxGuardRoutingTests(unittest.TestCase):
    def test_suite_helpers_reach_the_preflight_guard(self):
        for helper in ('scripts/ci/package-test-lane/swift_suite_outcomes.py', 'scripts/ci/require_swift_test_execution.py'):
            self.assertIn('ci', groups_for_path(helper))

    def test_guard_ownership_manifest_has_no_duplicate_literal_keys(self):
        source = (ROOT / "scripts/ci/workflow_guard_groups.py").read_text(encoding="utf-8")
        tree = ast.parse(source)
        assignments = {
            node.targets[0].id: node.value
            for node in tree.body
            if isinstance(node, ast.Assign)
            and len(node.targets) == 1
            and isinstance(node.targets[0], ast.Name)
            and node.targets[0].id == "PATH_OWNERS"
        }
        self.assertEqual(set(assignments), {"PATH_OWNERS"})

        for name, value in assignments.items():
            self.assertIsInstance(value, ast.Dict, name)
            keys = []
            for key in value.keys:
                self.assertIsInstance(key, ast.Constant, (name, ast.dump(key)))
                self.assertIsInstance(key.value, str, (name, ast.dump(key)))
                keys.append(key.value)
            duplicates = sorted({key for key in keys if keys.count(key) > 1})
            self.assertEqual(duplicates, [], (name, duplicates))

    def test_ios_shell_ui_test_only_change_skips_macos(self):
        actual = module.classify_files([
            "Packages/iOS/CmuxMobileShellUI/Tests/CmuxMobileShellUITests/WorkspaceListScrollUpdateTests.swift"
        ])
        self.assertFalse(actual.macos)
        self.assertFalse(actual.web)
        self.assertFalse(actual.release_build)

    def test_ios_shell_test_only_change_skips_macos(self):
        actual = module.classify_files([
            "Packages/iOS/CmuxMobileShell/Tests/CmuxMobileShellTests/TerminalOutputDeliveryQueueTests.swift"
        ])
        self.assertFalse(actual.macos)
        self.assertFalse(actual.web)
        self.assertFalse(actual.release_build)

    def test_candidate_router_cannot_disable_its_own_guards(self):
        script = workflow_job_step_script("changes", "Route Linux guard suites")
        cases = {
            "scripts/ci/detect_linux_guard_changes.py": ("ci",),
            "scripts/ci/workflow_guard_groups.py": ("ci",),
            ".github/workflows/ci.yml": ("ci",),
            ".github/workflows/ci-guards.yml": GROUPS,
        }
        for changed, expected_groups in cases.items():
            with self.subTest(changed=changed), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                changed_file = root / "changed.txt"
                changed_file.write_text(changed + "\n")
                output = root / "output"
                helper = root / "scripts/ci/detect_linux_guard_changes.py"
                helper.parent.mkdir(parents=True)
                helper.write_text('raise SystemExit("candidate helper must not run")\n')
                # The step reads the changed-file list from $RUNNER_TEMP (#52813).
                (root / "cmux-ci-changed-files.txt").write_text(changed + "\n")
                actual_script = script.replace("/tmp/cmux-ci-changed-files.txt", str(changed_file))
                result = subprocess.run(
                    ["bash", "-c", actual_script], cwd=root, capture_output=True, text=True,
                    env={**os.environ, "GITHUB_OUTPUT": str(output), "RUNNER_TEMP": str(root),
                         "EVENT_NAME": "pull_request", "MACOS": "false"},
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                routed = dict(line.split("=", 1) for line in output.read_text().splitlines())
                groups = tuple(json.loads(routed.pop("linux_guard_test_groups")))
                self.assertEqual(routed, {
                    "linux_guard_tests": "true",
                    "linux_guard_history": "false",
                    "linux_guard_cli": "false",
                    "linux_guard_source": "false",
                    "ghosttykit_release": "false",
                })
                self.assertEqual(groups, expected_groups)

    def test_testflight_change_routes_only_observing_test_groups(self):
        outputs, groups = route_decision([
            ".github/workflows/ios-testflight.yml",
            "ios/scripts/upload-testflight.sh",
            "tests/test_ios_appstore_lane_identity.py",
        ])
        # ci-guards.yml shows workflow-guard-tests running the TestFlight lane
        # identity test, and PATH_OWNERS declares the other two as its indirect
        # inputs. No history, CLI, or source-lint step reads any of them.
        self.assertEqual(outputs, {
            "linux_guard_tests": "true", "linux_guard_history": "false",
            "linux_guard_cli": "false", "linux_guard_source": "false",
            "ghosttykit_release": "false",
            "submodule_forward_only": "false",
        })
        self.assertEqual(
            groups,
            ("preflight", "ci", "release-ios", "quality-determinism"),
        )

    def test_unknown_and_policy_inputs_fail_open_to_every_test_group(self):
        for changed in (
            "new-area/input",
            ".github/workflows/ci-guards.yml",
            "scripts/ci/workflow_guard_groups.py",
            "tests/test_ci_guard_workflow_structure.py",
        ):
            with self.subTest(changed=changed):
                _, groups = route_decision([changed])
                self.assertEqual(groups, GROUPS)

    @unittest.skipUnless(hasattr(workflow_guard_groups, "product_tree_groups"), "router predates product-tree scoping")
    def test_a_product_tree_path_runs_ci_and_the_groups_that_scan_that_tree(self):
        """A product file no guard step runs (Sources/, webviews/, cmux-tui/) is not an unknown input to a pull request
        into main: it runs `ci` and the groups whose steps, or the tests and scripts they run, name its tree."""
        readers = workflow_guard_groups._tree_readers()
        for changed, tree in (("Sources/AppDelegate.swift", "Sources/"), ("webviews/src/a.ts", "webviews/"),
                              ("cmux-tui/crates/x/src/lib.rs", "cmux-tui/")):
            with self.subTest(changed=changed):
                _, groups = route_decision([changed])
                self.assertIn("ci", groups)
                self.assertNotEqual(groups, GROUPS)
                self.assertLessEqual(set(readers[tree]), set(groups))

    @unittest.skipUnless(hasattr(workflow_guard_groups, "_names_tree"), "router predates product-tree scoping")
    def test_a_tree_is_named_as_a_path_not_inside_a_longer_name(self):
        names = workflow_guard_groups._names_tree
        self.assertTrue(names('ROOT / "Sources" / "App.swift"', "Sources/"))
        self.assertTrue(names("python3 ios/tests/check.py", "ios/"))
        self.assertFalse(names("Resources/Info.plist", "Sources/"))
        self.assertFalse(names("webviews/src/a.ts", "web/"))

    @unittest.skipUnless(hasattr(workflow_guard_groups, "_tree_readers"), "router predates product-tree scoping")
    def test_an_unreadable_guard_workflow_runs_every_group_for_a_product_path(self):
        original = workflow_guard_groups.GUARD_WORKFLOW
        with tempfile.TemporaryDirectory() as temp:
            broken = Path(temp) / "ci-guards.yml"
            broken.write_text("jobs:\n  something-else:\n    steps: []\n", encoding="utf-8")
            workflow_guard_groups.GUARD_WORKFLOW = broken
            workflow_guard_groups._workflow_path_owners.cache_clear()
            workflow_guard_groups._tree_readers.cache_clear()
            try:
                self.assertEqual(detect_linux_guard_changes.classify_test_groups(
                    ["Sources/AppDelegate.swift"], event="pull_request", macos="false"), GROUPS)
            finally:
                workflow_guard_groups.GUARD_WORKFLOW = original
                workflow_guard_groups._workflow_path_owners.cache_clear()
                workflow_guard_groups._tree_readers.cache_clear()

    def test_guard_step_scanner_matches_yaml(self):
        # The router reads ci-guards.yml without PyYAML. Hold its scanner to the
        # real parser on the real workflow, field by field.
        text = GUARD_WORKFLOW.read_text(encoding="utf-8")
        job = _safe_load_yaml(text)["jobs"]["workflow-guard-tests"]
        self.assertEqual(
            job["strategy"]["matrix"]["group"],
            "${{ fromJSON(inputs.linux_guard_test_groups) }}",
        )
        scanned = guard_steps(text)
        self.assertEqual(len(scanned), len(job["steps"]))
        for scanned_step, parsed_step in zip(scanned, job["steps"]):
            for key in ("name", "if", "run", "working-directory"):
                expected = parsed_step.get(key)
                if expected is not None:
                    expected = str(expected).rstrip("\n")
                self.assertEqual(scanned_step.get(key), expected, (parsed_step.get("name"), key))

    def test_every_guard_step_names_a_known_group(self):
        owners = step_owners(GUARD_WORKFLOW.read_text(encoding="utf-8"))
        self.assertGreater(len(owners), 50)
        unknown = {name: group for name, group in owners.items() if group not in GROUPS}
        self.assertEqual(
            unknown, {},
            "these ci-guards.yml steps use a matrix.group that is not in GROUPS in "
            "scripts/ci/workflow_guard_groups.py; add the group there or fix the step's `if:`",
        )

    def test_step_ownership_is_derived_from_the_workflow(self):
        # #13535 added a guard step while #13585 added a hand-kept copy of the
        # step list; each passed alone and main went red once both landed.
        # Ownership now comes from the workflow, so a new step needs no
        # second edit to route correctly.
        text = GUARD_WORKFLOW.read_text(encoding="utf-8")
        self.assertEqual(
            direct_path_owners(text)["tests/test_build_graph_health.py"],
            frozenset({"preflight"}),
        )
        new_step = (
            "      - name: Validate a brand-new guard\n"
            "        if: ${{ matrix.group == 'release-ios' }}\n"
            "        run: |\n"
            "          set -euo pipefail\n"
            "          python3 tests/test_brand_new_guard.py --strict\n"
            "\n"
        )
        marker = "      - name: Validate macOS runner guards\n"
        self.assertIn(marker, text)
        extended = text.replace(marker, new_step + marker, 1)
        self.assertEqual(
            direct_path_owners(extended)["tests/test_brand_new_guard.py"],
            frozenset({"release-ios"}),
        )
        self.assertEqual(step_owners(extended)["Validate a brand-new guard"], "release-ios")

    def test_route_inputs_come_from_the_guard_workflow(self):
        # WORKFLOW_TEST_INPUTS, CLI_INPUTS, and HISTORY_INPUTS used to be three
        # hand-kept copies of what the guard jobs run. A step rename left the
        # copy narrowing for a guard that no longer read the path, which no
        # single pull request could notice. Each route's inputs now come from
        # its own job in ci-guards.yml.
        inputs = detect_linux_guard_changes.route_inputs()
        self.assertEqual(set(inputs), set(detect_linux_guard_changes.GUARD_ROUTES))
        self.assertEqual(inputs["linux_guard_history"], frozenset({
            "scripts/check-package-resolved-policy.py",
            "tests/test_check_package_resolved_policy.py",
            "tests/test_package_resolved_policy_remote_inputs.py",
        }))
        self.assertIn("tests/test_start_cmux_profiling.sh", inputs["linux_guard_cli"])
        self.assertIn("tests/test_ci_source_lint_guard_structure.py", inputs["linux_guard_source"])
        # A routing-policy path keeps the conservative fallback even though a
        # guard step runs it, so a candidate router cannot narrow its own guards.
        for path in sorted(workflow_guard_groups.ROUTING_POLICY_PATHS):
            for route in detect_linux_guard_changes.GUARD_ROUTES:
                self.assertNotIn(path, inputs[route])

    def test_a_new_guard_step_needs_no_second_list_edit(self):
        text = GUARD_WORKFLOW.read_text(encoding="utf-8")
        new_step = (
            "      - name: Validate a brand-new lockfile contract\n"
            "        run: python3 tests/test_brand_new_lockfile_contract.py\n"
            "\n"
        )
        marker = "      - name: Validate SwiftPM lockfile policy\n"
        self.assertIn(marker, text)
        extended = text.replace(marker, new_step + marker, 1)
        derived = workflow_guard_groups.route_direct_paths(extended)
        self.assertIn(
            "tests/test_brand_new_lockfile_contract.py", derived["linux_guard_history"]
        )
        for route in ("linux_guard_tests", "linux_guard_cli", "linux_guard_source"):
            self.assertNotIn(
                "tests/test_brand_new_lockfile_contract.py", derived[route]
            )

    def test_unreadable_guard_workflow_routes_every_guard(self):
        # A workflow this module cannot read must not produce a narrow route.
        original = detect_linux_guard_changes.GUARD_WORKFLOW
        with tempfile.TemporaryDirectory() as temp:
            broken = Path(temp) / "ci-guards.yml"
            broken.write_text("jobs:\n  something-else:\n    steps: []\n", encoding="utf-8")
            detect_linux_guard_changes.GUARD_WORKFLOW = broken
            try:
                self.assertIsNone(detect_linux_guard_changes.route_inputs())
                self.assertEqual(
                    detect_linux_guard_changes.classify(
                        ["tests/test_build_graph_health.py"],
                        event="pull_request", macos="false",
                    ),
                    # The release check reads its own inputs, not ci-guards.yml.
                    {route: route != "ghosttykit_release" for route in detect_linux_guard_changes.ROUTES},
                )
            finally:
                detect_linux_guard_changes.GUARD_WORKFLOW = original

    def test_unreadable_guard_workflow_fails_open(self):
        original = workflow_guard_groups.GUARD_WORKFLOW
        with tempfile.TemporaryDirectory() as temp:
            broken = Path(temp) / "ci-guards.yml"
            broken.write_text("jobs:\n  something-else:\n    steps: []\n", encoding="utf-8")
            workflow_guard_groups.GUARD_WORKFLOW = broken
            workflow_guard_groups._workflow_path_owners.cache_clear()
            try:
                self.assertEqual(groups_for_path("tests/test_build_graph_health.py"), GROUPS)
            finally:
                workflow_guard_groups.GUARD_WORKFLOW = original
                workflow_guard_groups._workflow_path_owners.cache_clear()

    def test_linux_preflight_skips_when_macos_route_is_false(self):
        block = workflow_job_block("linux-preflight")
        self.assertIn(
            "if: ${{ ((!cancelled() && (github.event_name != 'pull_request' || !(startsWith(github.event.pull_request.base.ref, 'feat-cmux-next') || startsWith(github.event.pull_request.base.ref, 'lane/'))) && needs.changes.outputs.next_line != 'true' && needs.changes.outputs.macos != 'false') && "
            + LABEL_EVENT_GUARD
            # A failed router skips its jobs on a PR (#58306).
            + ") && (github.event_name != 'pull_request' || needs.changes.result == 'success' || needs.changes.result == 'skipped')"
            + " && !(github.event_name == 'workflow_dispatch' && inputs.ghosttykit_only == true) }}",
            block,
        )

        no_macos = platform_gate_needs(macos="false", macos_result="skipped")
        no_macos["linux-preflight"]["result"] = "skipped"
        result = run_platform_gate(no_macos)
        self.assertEqual(result.returncode, 0, result.stderr)

        macos = platform_gate_needs()
        macos["linux-preflight"]["result"] = "skipped"
        result = run_platform_gate(macos)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("linux preflight did not pass: skipped", result.stderr)

    def test_docs_skip_all_five_guards_and_gate_succeeds(self):
        for path in ("CLAUDE.md", "AGENTS.md", "Packages/macOS/AGENTS.md",
                     "README.md", "README.ja.md", "docs/build.md", "plans/cache.md"):
            with self.subTest(path=path):
                outputs = route([path])
                self.assertEqual(outputs, dict.fromkeys(JOBS, "false"))
                guard_result = run_guard_status(
                    inputs={route_name: outputs[route_name] for route_name in REUSABLE_GUARDS},
                    results=dict.fromkeys(REUSABLE_GUARDS.values(), "skipped"),
                )
                self.assertEqual(guard_result.returncode, 0, guard_result.stderr)
                result = run_linux_preflight(linux_preflight_needs(
                    outputs=outputs,
                    results={"guards": "skipped", "ghosttykit-release-check": "skipped"},
                ))
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_reusable_workflow_policy_edits_skip_unrelated_guard_jobs(self):
        outputs, groups = route_decision([".github/workflows/ci-macos.yml"], macos="true")
        self.assertEqual(outputs, {
            "linux_guard_tests": "true",
            "linux_guard_history": "false",
            "linux_guard_cli": "false",
            "linux_guard_source": "false",
            "ghosttykit_release": "false",
            "submodule_forward_only": "false",
        })
        self.assertEqual(groups, GROUPS)

        outputs, groups = route_decision(
            [
                ".github/workflows/web-complexity.yml",
                "tests/test_web_complexity_trusted_workflow.py",
            ],
            macos="false",
        )
        self.assertEqual(outputs, {
            "linux_guard_tests": "true",
            "linux_guard_history": "false",
            "linux_guard_cli": "false",
            "linux_guard_source": "false",
            "ghosttykit_release": "false",
            "submodule_forward_only": "false",
        })
        self.assertEqual(groups, ("ci", "quality-determinism"))

    def test_native_edit_keeps_source_contracts_without_history_or_cli_guards(self):
        outputs = route(["Packages/macOS/CmuxNext/Sources/CmuxNextPalette/PaletteContentView.swift", "CLAUDE.md"], macos="true")
        self.assertEqual(outputs, {
            "linux_guard_tests": "true", "linux_guard_history": "false",
            "linux_guard_cli": "false", "linux_guard_source": "true",
            "ghosttykit_release": "false",
            "submodule_forward_only": "false",
        })

    def test_cloud_skill_and_its_known_test_keep_only_the_owning_guard(self):
        paths = [
            "skills/cmux-cloud-vm/SKILL.md",
            "skills/cmux-cloud-vm/references/agent-workflows.md",
            "skills/cmux-cloud-vm/references/commands.md",
            "skills/cmux-cloud-vm/references/guest.md",
        ]
        expected = {name: "true" if name == "linux_guard_tests" else "false"
                    for name in JOBS}
        for changed in [[path] for path in paths] + [paths]:
            with self.subTest(changed=changed):
                outputs = route(changed)
                self.assertEqual(outputs, expected)
                guard_results = {
                    job: "success" if outputs[route_name] == "true" else "skipped"
                    for route_name, job in REUSABLE_GUARDS.items()
                }
                guard_result = run_guard_status(
                    inputs={route_name: outputs[route_name] for route_name in REUSABLE_GUARDS},
                    results=guard_results,
                )
                self.assertEqual(guard_result.returncode, 0, guard_result.stderr)
                result = run_linux_preflight(linux_preflight_needs(
                    outputs=outputs,
                    results={"guards": "success", "ghosttykit-release-check": "skipped"},
                ))
                self.assertEqual(result.returncode, 0, result.stderr)
        for unknown in ("tests/test_new_cloud_contract.py",
                        "skills/cmux-cloud-vm/references/new-contract.md",
                        "skills/cmux-cloud-vm/scripts/check.py"):
            with self.subTest(unknown=unknown):
                self.assertEqual(route(paths + [unknown]), all_guards_no_release())
        self.assertEqual(route(paths + ["Packages/macOS/CmuxNext/Sources/CmuxNextPalette/PaletteContentView.swift"], macos="true"), {
            "linux_guard_tests": "true", "linux_guard_history": "false",
            "linux_guard_cli": "false", "linux_guard_source": "true",
            "ghosttykit_release": "false",
            "submodule_forward_only": "false",
        })

    def test_owned_mac_control_plane_runs_only_its_own_guard_lane(self):
        expected = {
            name: "true" if name == "linux_guard_tests" else "false" for name in JOBS
        }
        expected_groups = {
            "scripts/ci/build_graph_health.py": ("preflight", "quality-determinism"),
            "tests/test_build_graph_health.py": ("preflight", "quality-determinism"),
            "scripts/ci/swift_incremental_diagnostics.py": ("preflight", "quality-determinism"),
            "tests/test_swift_incremental_diagnostics.py": ("preflight", "quality-determinism"),
            # cmux.ci.guard runs it too, so the ci leg observes it.
            "tests/test_ci_self_hosted_guard.sh": ("preflight", "ci", "quality-determinism"),
        }
        for path, groups in expected_groups.items():
            with self.subTest(path=path):
                outputs, actual_groups = route_decision([path])
                self.assertEqual(outputs, expected)
                self.assertEqual(actual_groups, groups)

    def test_syntax_only_python_uses_the_quality_lane(self):
        # A syntax-only Python file should not pull in the serial preflight
        # bucket just to run the repository-wide py_compile check.
        _, groups = route_decision(["scripts/ci/new_syntax_only.py"])
        self.assertEqual(groups, ("quality-determinism",))

    def test_the_pr_media_privacy_check_runs_its_own_and_the_uploaders_tests(self):
        # tests/test_ci_pr_media_privacy.py runs in ci; tests/test_pr_media.py,
        # whose uploads go through the check, in preflight.
        _, groups = route_decision(["scripts/ci/pr_media_privacy.py"])
        self.assertIn("ci", groups)
        self.assertIn("preflight", groups)
        _, groups = route_decision(["tests/test_ci_pr_media_privacy.py"])
        self.assertIn("ci", groups)

    def test_macos_admission_helpers_run_only_workflow_guard_contracts(self):
        expected = {
            name: "true" if name == "linux_guard_tests" else "false" for name in JOBS
        }
        for path in (
            "scripts/ci/build_input_fingerprint.py",
            "scripts/ci/find_admitted_build.py",
            "scripts/ci/app_host_test_products.py",
            "scripts/ci/compile-app-host-test-product.sh",
            "scripts/ci/product_input_identity.py",
            "scripts/ci/peer_product_source.py",
            "scripts/ci/relocate_package_framework_rpaths.py",
            "scripts/ci/restore-app-host-test-product.sh",
            "scripts/ci/reuse_app_host_products.py",
            "scripts/ci/sanitize-xcode-source-packages-cache.py",
        ):
            with self.subTest(path=path):
                self.assertEqual(route([path]), expected)

    def test_a_shared_test_helper_edit_runs_every_suite_that_imports_it(self):
        """tests/workflow_jobs.py is imported by the job-list guards, never run by a step. An edit
        to it alone must still run each of their groups, not only the syntax scan's."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tests").mkdir()
            (root / "tests/shared_helper.py").write_text("X = 1\n")
            (root / "tests/test_direct.py").write_text("import shared_helper\n")
            (root / "tests/middle.py").write_text("from shared_helper import X\n")
            (root / "tests/test_through.py").write_text("import os, middle\n")
            (root / "tests/test_other.py").write_text("import json\n")
            derived = {
                "tests/test_direct.py": frozenset({"ci"}),
                "tests/test_through.py": frozenset({"release-tooling"}),
                "tests/test_other.py": frozenset({"preflight"}),
            }
            self.assertEqual(
                workflow_guard_groups.import_owners("tests/shared_helper.py", derived, root),
                {"ci", "release-tooling"},
            )
        derived = direct_path_owners(GUARD_WORKFLOW.read_text(encoding="utf-8"))
        importer = re.compile(r"^\s*(?:from\s+(?:workflow_jobs|job_lists_routing)\s+import\b|import\s+workflow_jobs\b)", re.M)
        expected = {"quality-determinism"}
        for path, groups in derived.items():
            if path.startswith("tests/") and path.endswith(".py") and (ROOT / path).is_file():
                if importer.search((ROOT / path).read_text(encoding="utf-8")):
                    expected |= groups
        self.assertLessEqual(expected, set(groups_for_path("tests/workflow_jobs.py") or GROUPS))

    def test_release_check_runs_only_when_its_inputs_change(self):
        """A pull request whose pin and release scripts match its base's skips the check: the base push verified that
        pin, and every Mac job downloads and checks the archive itself (cmuxterm-hq goals/ci-min-per-pr-140.md)."""
        for macos in ("true", "false"):
            for paths in (["Packages/macOS/CmuxNext/Sources/CmuxNextApp/X.swift"], ["web/app/page.tsx"],
                          ["scripts/ci/future_unknown_helper.py"], ["new-area/input", "README.md"]):
                with self.subTest(macos=macos, paths=paths):
                    self.assertEqual(route(paths, macos=macos)["ghosttykit_release"], "false")
            for path in sorted(detect_linux_guard_changes.GHOSTTYKIT_RELEASE_INPUTS):
                with self.subTest(macos=macos, path=path):
                    self.assertEqual(route(["web/app/page.tsx", path], macos=macos)["ghosttykit_release"], "true")
        # A push, an unread diff or an unknown macOS route still runs it.
        self.assertEqual(route(["web/app/page.tsx"], event="push")["ghosttykit_release"], "true")
        self.assertEqual(route(None)["ghosttykit_release"], "true")
        self.assertEqual(route(["web/app/page.tsx"], macos="")["ghosttykit_release"], "true")

    def test_release_inputs_match_the_provenance_only_route(self):
        """ci.yml's provenance-only case lists the check's inputs too; the two lists cannot drift apart."""
        text = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        listed = re.search(r"^\s*(ghostty\|scripts/download-prebuilt-ghosttykit\.sh\|[^)]*)\)", text, re.M)
        self.assertIsNotNone(listed)
        self.assertLessEqual(set(listed.group(1).split("|")), detect_linux_guard_changes.GHOSTTYKIT_RELEASE_INPUTS)

    def test_unknown_ci_helper_still_runs_every_guard(self):
        self.assertEqual(
            route(["scripts/ci/future_unknown_helper.py"]),
            all_guards_no_release(),
        )

    def test_web_edit_skips_native_history_cli_and_binary_download(self):
        outputs = route(["web/app/page.tsx"])
        self.assertEqual(outputs, {
            name: "true" if name == "linux_guard_tests" else "false" for name in JOBS
        })

    def test_manifest_and_guard_inputs_keep_their_coverage(self):
        for path, selected in (
            ("Packages/macOS/CmuxUpdater/Package.swift", "linux_guard_history"),
            ("cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved", "linux_guard_history"),
            ("cmux.xcodeproj/project.pbxproj", "linux_guard_history"),
            ("ios/cmux.xcworkspace/contents.xcworkspacedata", "linux_guard_history"),
            ("Packages/macOS/CmuxUpdater/.gitignore", "linux_guard_history"),
            ("tests/test_check_package_resolved_policy.py", "linux_guard_history"),
            ("scripts/check-package-resolved-policy.py", "linux_guard_history"),
            ("Resources/bin/start-cmux-profiling", "linux_guard_cli"),
            ("scripts/ci/resolve-cmux-tui-client-commit.sh", "linux_guard_cli"),
            ("tests/test_start_cmux_profiling.sh", "linux_guard_cli"),
            ("tests/test_ci_resolve_cmux_tui_client_commit.sh", "linux_guard_cli"),
        ):
            with self.subTest(path=path):
                self.assertEqual(route([path])[selected], "true")

    def test_executable_docs_and_unknown_inputs_never_take_docs_shortcut(self):
        for path in (
            "skills/cmux-computer-use/AGENTS.md", "docs/cli-contract.md",
            "skills/unknown/SKILL.md", "ghostty", ".gitmodules",
            "scripts/download-prebuilt-ghosttykit.sh", "scripts/ghosttykit-checksums.txt",
            ".github/workflows/ci.yml", "scripts/ci/detect_linux_guard_changes.py",
            "tests/test_ci_linux_guard_routing.py", "new-area/input",
            "scripts/build-ghostty-cli-helper.sh", "scripts/ghostty-zig-version.sh",
            "tests/test_ghostty_cli_helper_cache_failures.py",
            "../README.md",
        ):
            with self.subTest(path=path):
                # A path outside the checkout is unreadable, so even the release check runs.
                expected = (dict.fromkeys(JOBS, "true")
                            if path in detect_linux_guard_changes.GHOSTTYKIT_RELEASE_INPUTS or path.startswith("../")
                            else all_guards_no_release())
                self.assertEqual(route(["CLAUDE.md", path]), expected)

    def test_missing_empty_or_uncertain_diff_and_non_pr_events_run_all(self):
        for paths in (None, []):
            self.assertEqual(route(paths), dict.fromkeys(JOBS, "true"))
        for event in ("merge_group", "workflow_dispatch", "push", ""):
            self.assertEqual(route(["README.md"], event=event), dict.fromkeys(JOBS, "true"))
        self.assertEqual(route(["README.md"], macos=""), dict.fromkeys(JOBS, "true"))

    def test_gate_rejects_selected_guard_skip_failure_or_cancellation(self):
        for outcome in ("skipped", "failure", "cancelled"):
            with self.subTest(job=JOBS["submodule_forward_only"], outcome=outcome):
                result = run_guard_status(results={JOBS["submodule_forward_only"]: outcome})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"{JOBS['submodule_forward_only']}: {outcome}", result.stderr)
        # A feat-cmux-next pull request runs it as the ci/steps.toml step: only there is its skip fine.
        job = JOBS["submodule_forward_only"]
        self.assertEqual(run_guard_status(results={job: "skipped"}, event="pull_request",
                                          base_ref="feat-cmux-next").returncode, 0)
        for event, base_ref in (("pull_request", "main"), ("push", ""), ("workflow_dispatch", "")):
            with self.subTest(event=event, base_ref=base_ref):
                self.assertNotEqual(run_guard_status(results={job: "skipped"}, event=event,
                                                     base_ref=base_ref).returncode, 0)
        self.assertNotEqual(run_guard_status(results={job: "failure"}, event="pull_request",
                                             base_ref="feat-cmux-next").returncode, 0)

        for route_name, job in REUSABLE_GUARDS.items():
            for outcome in ("skipped", "failure", "cancelled"):
                with self.subTest(job=job, outcome=outcome):
                    result = run_guard_status(results={job: outcome})
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f"{job}: {outcome} (route {route_name}=true)", result.stderr)

        # The direct CI fast-guards job owns the only `ci` matrix group on a
        # pull request. The reusable call therefore has no surviving matrix
        # leg for that route, and its skipped aggregate is valid only when
        # the input proves that `ci` was the sole requested group.
        ci_only = dict.fromkeys(REUSABLE_GUARDS, "true")
        ci_only["linux_guard_test_groups"] = json.dumps(["ci"])
        self.assertEqual(
            run_guard_status(
                inputs=ci_only,
                results={"workflow-guard-tests": "skipped"},
            ).returncode,
            0,
        )
        mixed = dict(ci_only)
        mixed["linux_guard_test_groups"] = json.dumps(["ci", "quality-determinism"])
        mixed_result = run_guard_status(
            inputs=mixed,
            results={"workflow-guard-tests": "skipped"},
        )
        self.assertNotEqual(mixed_result.returncode, 0)
        self.assertIn("workflow-guard-tests: skipped (route linux_guard_tests=true)", mixed_result.stderr)
        malformed = dict(ci_only)
        malformed["linux_guard_test_groups"] = "not-json"
        malformed_result = run_guard_status(inputs=malformed)
        self.assertNotEqual(malformed_result.returncode, 0)
        self.assertIn("invalid linux_guard_test_groups", malformed_result.stderr)

        for outcome in ("skipped", "failure", "cancelled"):
            with self.subTest(job="ghosttykit-release-check", outcome=outcome):
                result = run_linux_preflight(linux_preflight_needs(
                    results={"ghosttykit-release-check": outcome},
                ))
                self.assertNotEqual(result.returncode, 0)

    def test_gate_rejects_bad_or_missing_route_even_if_job_succeeded(self):
        valid_guard_inputs = dict.fromkeys(REUSABLE_GUARDS, "true")
        for route_name in REUSABLE_GUARDS:
            missing = dict(valid_guard_inputs)
            del missing[route_name]
            self.assertNotEqual(run_guard_status(inputs=missing).returncode, 0)
            for value in ("", "False", "invalid"):
                invalid = dict(valid_guard_inputs)
                invalid[route_name] = value
                self.assertNotEqual(run_guard_status(inputs=invalid).returncode, 0)

        needs = linux_preflight_needs()
        del needs["changes"]["outputs"]["ghosttykit_release"]
        self.assertNotEqual(run_linux_preflight(needs).returncode, 0)
        for value in ("", "False", "invalid"):
            needs["changes"]["outputs"]["ghosttykit_release"] = value
            self.assertNotEqual(run_linux_preflight(needs).returncode, 0)


class InlineGuardGroupLiteralTests(unittest.TestCase):
    """.github/workflows/ci.yml retypes GROUPS as JSON instead of deriving it.

    The inline shell fallback in ci.yml emits linux_guard_test_groups directly,
    bypassing detect_linux_guard_changes.py. Nothing else compares those
    literals to GROUPS, so a group added to the tuple but not to the literal
    never reaches `fromJSON(inputs.linux_guard_test_groups)` -- the lane
    reports green having never run.
    """

    LITERAL_RE = re.compile(r"linux_guard_test_groups=(\[[^\]]*\])")

    def literals(self):
        text = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        found = [json.loads(m) for m in self.LITERAL_RE.findall(text)]
        self.assertTrue(found, "ci.yml no longer emits linux_guard_test_groups inline")
        return found

    def test_the_full_matrix_literal_matches_GROUPS_exactly(self):
        full = max(self.literals(), key=len)
        self.assertEqual(
            tuple(full),
            GROUPS,
            "ci.yml's full guard matrix has drifted from GROUPS in "
            "scripts/ci/workflow_guard_groups.py; a group missing here silently "
            "never runs",
        )

    def test_every_literal_only_names_known_groups(self):
        for literal in self.literals():
            with self.subTest(literal=literal):
                unknown = sorted(set(literal) - set(GROUPS))
                self.assertEqual(
                    unknown, [], "ci.yml names guard groups that do not exist in GROUPS"
                )
                self.assertEqual(
                    len(literal), len(set(literal)), "duplicate group in ci.yml literal"
                )


class GuardLegBalanceTests(unittest.TestCase):
    """The macOS admission gate waits for the slowest guard leg."""

    def steps_by_name(self):
        return {step.get("name"): step for step in guard_steps(GUARD_WORKFLOW.read_text(encoding="utf-8"))}

    def profile_paths(self):
        entrypoint = ROOT / "scripts/ci/workloads/ci-guard.sh"
        return set(workflow_guard_groups.DIRECT_PATH.findall(entrypoint.read_text(encoding="utf-8")))

    def test_paths_a_workload_profile_runs_belong_to_the_calling_group(self):
        for path in ("scripts/ci/workloads/ci-guard.sh", *sorted(self.profile_paths())):
            with self.subTest(path=path):
                self.assertIn("ci", groups_for_path(path) or ())

    def test_the_ci_leg_does_not_rerun_what_its_profile_runs(self):
        profile = self.profile_paths()
        for name, step in self.steps_by_name().items():
            if "matrix.group == 'ci'" not in step.get("if", ""):
                continue
            if "cmux_workload_profile.py run cmux.ci.guard" in step.get("run", ""):
                continue
            with self.subTest(step=name):
                rerun = profile & set(workflow_guard_groups.DIRECT_PATH.findall(step.get("run", "")))
                self.assertEqual(rerun, set())

    def test_the_watchdog_guards_have_their_own_leg(self):
        steps = self.steps_by_name()
        for name in ("Validate hung test watchdog", "Validate xcodebuild noninteractive crash prompt guard"):
            with self.subTest(step=name):
                self.assertEqual(steps[name].get("if"), "${{ !cancelled() && matrix.group == 'app-host-watchdog' }}")
        # The crash prompt test reads this helper; no step names it in a run.
        for path in ("scripts/ci/xcodebuild_noninteractive.py", "scripts/ci/hung_test_watchdog.py",
                     "scripts/ci/run_with_timeout.py", "scripts/ci/ci_process_tree.py"):
            with self.subTest(path=path):
                self.assertIn("app-host-watchdog", groups_for_path(path) or ())

    def test_shared_ios_lint_guards_run_in_the_preflight_leg(self):
        """The iOS package conventions lint and test-ios.yml run on feat-cmux-next too (cmux-next.yml runs the
        lint, test-ios.yml runs on its pull requests), so their guards are not in the main-only release-ios leg,
        which feat-cmux-next pull requests never run."""
        steps = self.steps_by_name()
        for name in ("Validate iOS package conventions for this change", "Validate manual iOS workflow ref resolution"):
            with self.subTest(step=name):
                self.assertEqual(steps[name].get("if"), "${{ !cancelled() && matrix.group == 'preflight' }}")
        for path in ("scripts/lint_swift_namespaces.py", "scripts/swift_source_mask.py",
                     "scripts/ci/lint-ios-conventions-diff.sh", "tests/test_ios_workflow_dispatch_ref.py"):
            with self.subTest(path=path):
                owners = groups_for_path(path) or ()
                self.assertIn("preflight", owners)
                self.assertNotIn("release-ios", owners)


class FeatGuardRoutingTests(unittest.TestCase):
    """cmux-next-guards.yml's guard group job routes ci-guards.yml's groups for feat-cmux-next.

    ci.yml routes the groups by path only for pull requests into main, so a feat-cmux-next pull
    request ran only the `ci` and `release-notary` groups and about 70 guard tests never ran there
    (tests/pr-lane-exemptions.json). classify_feat reads the same ownership (groups_for_path, and
    classify's routes for the lockfile and source-lint jobs), leaves out the main-only release-ios
    group, and bounds the fail-open rule: an unknown path in a product source area runs no extra group,
    any other unknown path runs every routed group.
    """

    feat = staticmethod(lambda paths: detect_linux_guard_changes.classify_feat(paths))

    def test_routed_groups_are_every_group_but_the_always_run_and_main_only_ones(self):
        routed = detect_linux_guard_changes.FEAT_ROUTED
        self.assertEqual(
            set(routed),
            (set(GROUPS) - {"ci", "release-ios"})
            | {"workflow-guard-history", "workflow-guard-source-lints"},
        )

    def test_release_notary_runs_only_on_its_inputs(self):
        """release-notary ran on every pull request: about 200,000 runner-minutes in 14 days, and none of its 18
        PR failures was the change's own (cmuxterm-hq plans/ci/baggage-2026-11-05.md)."""
        for path in (
            ".github/workflows/nightly.yml", ".github/warm-sources.json", ".github/nightly-step-coverage.json",
            ".github/nightly-step-coverage.d/nightly--build--x.json",
            "scripts/ci/nightly-sparkle-key.sh", "scripts/ci/resume-stapled-app-notarization.sh",
            "scripts/ci/poll-notary-submission.py", "scripts/ci/nightly-steps/release-notes-sign.sh",
            "tests/test_nightly_next_identity.py", "tests/test_ci_signing_keychain_is_deleted_before_bundle_code.py",
            "scripts/whats-new/validate.py", "scripts/cmux-next/release-notes.py",
            "release-notes/next/highlights/x.md", "release-notes/next/retired-feed-announcements.json",
            "cmux.nightly.entitlements", "cmux-helper.entitlements", "Resources/cmux.entitlements",
            "cmux-next-ios/App/CmuxMobileApp-Production.entitlements",
            "Packages/macOS/CmuxUpdater/Sources/CmuxUpdaterCore/UpdateRing.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/AppcastParser.swift",
            "Native/OptChat/optchat-chief/inspector/index.html", "ghostty", "ghostty-next",
            "cmux-tui/Cargo.toml",
            "Resources/Info.plist", "Config/Release.xcconfig", "new-area/input",
        ):
            with self.subTest(path=path):
                self.assertIn("release-notary", self.feat([path]))
        for paths in (
            ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/X.swift"], ["webviews/src/x.ts"],
            ["cmux-tui/crates/a/src/lib.rs"], ["cmux-tui/crates/a/Cargo.toml"], ["backend/x.ts"],
            ["docs/guide.md", "AGENTS.md"],
            ["Packages/macOS/CmuxNext/Package.resolved"], ["Native/OptChat/x.swift"],
        ):
            with self.subTest(paths=paths):
                self.assertNotIn("release-notary", self.feat(paths))

    def test_a_change_to_a_groups_paths_runs_that_group(self):
        for path, group in (
            ("scripts/ci/build_graph_health.py", "preflight"),
            ("scripts/ci/hung_test_watchdog.py", "app-host-watchdog"),
            ("scripts/ci/require_swift_test_execution.py", "app-host-execution"),
            ("scripts/ci/sanitize-xcode-source-packages-cache.py", "preflight"),
            ("tests/test_reuse_release_product.py", "release-tooling"),
            ("tests/test_bash_integration_no_done_notifications.py", "quality-determinism"),
            ("scripts/lint_swift_namespaces.py", "preflight"),
            ("tests/test_ios_workflow_dispatch_ref.py", "preflight"),
            ("Packages/macOS/CmuxNext/Package.resolved", "workflow-guard-history"),
            ("Packages/macOS/CmuxNext/Sources/CmuxNextApp/X.swift", "workflow-guard-source-lints"),
        ):
            with self.subTest(path=path):
                self.assertIn(group, self.feat([path]))

    def test_the_main_only_release_ios_group_never_runs(self):
        for paths in ([], [".github/workflows/ci-guards.yml"], ["new-area/input"],
                      ["ios/scripts/upload-testflight.sh"], ["tests/test_ios_testflight_notes.py"]):
            with self.subTest(paths=paths):
                self.assertNotIn("release-ios", self.feat(paths))
        self.assertEqual(self.feat(["ios/scripts/upload-testflight.sh"]), ())

    def test_no_diff_and_unknown_tooling_paths_run_every_routed_group(self):
        for paths in ([], ["scripts/cmux-next/new-tool.sh"], [".github/workflows/new.yml"], ["new-area/input"],
                      ["agent-chat/src/x.ts"], ["Resources/Info.plist"], ["../escape"]):
            with self.subTest(paths=paths):
                self.assertEqual(self.feat(paths), detect_linux_guard_changes.FEAT_ROUTED)

    def test_a_cmux_tui_manifest_only_change_runs_release_notary(self):
        """tests/test_nightly_version.py reads cmux-tui/Cargo.toml's [workspace.package] version (#36734 review F1)."""
        self.assertEqual(self.feat(["cmux-tui/Cargo.toml"]), ("release-notary",))

    def test_unknown_product_source_runs_no_extra_group(self):
        """254 of feat-cmux-next's last 300 commits touched a path ci.yml routes to every group; running all ten
        groups on the head and the base for each would be the norm, not the exception."""
        self.assertEqual(self.feat(["Packages/macOS/CmuxNext/Sources/CmuxNextApp/X.swift"]),
                         ("workflow-guard-source-lints",))
        self.assertEqual(self.feat(["webviews/src/x.ts", "cmux-tui/crates/a/src/lib.rs", "Native/OptChat/x.swift",
                                    "backend/x.ts", "schemas/settings/x.json"]), ())
        # The What's New highlights validator in release-notary reads release-notes/.
        self.assertEqual(self.feat(["release-notes/next/x.md"]), ("release-notary",))

    def test_docs_only_runs_no_extra_group(self):
        self.assertEqual(self.feat(["docs/guide.md", "plans/x.md", "AGENTS.md"]), ())

    def test_a_routing_policy_change_runs_every_routed_group(self):
        self.assertEqual(self.feat(["scripts/ci/workflow_guard_groups.py"]), detect_linux_guard_changes.FEAT_ROUTED)

    def test_main_routing_is_unchanged_by_the_feat_rule(self):
        # ci.yml's rule for pull requests into main. A product path no guard step runs takes `ci` and the groups that
        # scan its tree (cmux-infra#8837: 64 of 137 main-bound heads on 2026-12-14/15 ran every group); an unknown
        # path outside the product trees still runs every group. The feat rule above does not change either.
        def main(path):
            return detect_linux_guard_changes.classify_test_groups([path], event="pull_request", macos="false")

        self.assertEqual(main("new-area/input"), GROUPS)
        product = main("Packages/macOS/CmuxNext/Sources/CmuxNextApp/X.swift")
        if not hasattr(workflow_guard_groups, "product_tree_groups"):
            # ci-stable's scripts/ci before cmux-infra#8837 lands: the old rule, every group.
            self.assertEqual(product, GROUPS)
            return
        self.assertIn("ci", product)
        self.assertNotEqual(product, GROUPS)
        self.assertLessEqual(set(main("webviews/src/a.ts")), set(product) | {"ci", "release-ios", "quality-determinism"})
        names = workflow_guard_groups._names_tree
        self.assertTrue(names('ROOT / "Sources" / "App.swift"', "Sources/"))
        self.assertFalse(names("Resources/Info.plist", "Sources/"))
        self.assertFalse(names("webviews/src/a.ts", "web/"))



def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = pathlib.Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, quota // period))
    except (OSError, ValueError):
        try:
            q = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            p = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if q > 0 and p > 0:
                cpus = min(cpus, max(1, q // p))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: reaps terminated fork workers
        raise
    else:
        pool.close()
        pool.join()  # bounded: reaps finished fork workers


def _run_case_worker(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    stream = io.StringIO()
    runner = unittest.TextTestRunner(stream=stream, verbosity=1)
    result = runner.run(suite)
    failures = [(str(t), tb) for t, tb in result.failures]
    errors = [(str(t), tb) for t, tb in result.errors]
    return (result.testsRun, len(result.skipped), failures, errors)


def _run_parallel_or_main() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get('TEST_CI_LINUX_GUARD_ROUTING_SERIAL') == "1"
        or _available_cpus() <= 1
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        unittest.main()
        return

    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method_name in loader.getTestCaseNames(obj):
                work.append((name, method_name))

    if len(work) <= 1:
        unittest.main()
        return

    workers = min(len(work), min(_available_cpus(), 8))
    t0 = time.monotonic()
    total_run = 0
    total_skipped = 0
    all_failures = []
    all_errors = []
    with _managed_fork_pool(workers) as pool:
        for tests_run, skipped, failures, errors in pool.imap_unordered(_run_case_worker, work, chunksize=1):
            total_run += tests_run
            total_skipped += skipped
            all_failures.extend(failures)
            all_errors.extend(errors)

    elapsed = time.monotonic() - t0
    for kind, items in (("ERROR", all_errors), ("FAIL", all_failures)):
        for test_id, tb in items:
            sys.stderr.write("=" * 70 + "\n")
            sys.stderr.write(f"{kind}: {test_id}\n")
            sys.stderr.write("-" * 70 + "\n")
            sys.stderr.write(tb + "\n")
    sys.stderr.write("-" * 70 + "\n")
    sys.stderr.write(f"Ran {total_run} tests in {elapsed:.3f}s\n\n")
    if all_failures or all_errors:
        parts = []
        if all_failures:
            parts.append(f"failures={len(all_failures)}")
        if all_errors:
            parts.append(f"errors={len(all_errors)}")
        if total_skipped:
            parts.append(f"skipped={total_skipped}")
        sys.stderr.write(f"FAILED ({', '.join(parts)})\n")
        sys.exit(1)
    if total_skipped:
        sys.stderr.write(f"OK (skipped={total_skipped})\n")
    else:
        sys.stderr.write("OK\n")
    sys.exit(0)


if __name__ == "__main__":
    _run_parallel_or_main()
