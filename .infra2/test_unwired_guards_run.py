#!/usr/bin/env python3
"""Every guard test cmux's workflows leave unrun (UNWIRED) is run here, by cmux-guards (guards.txt).

cmux/tests/test_ci_workflow_guards_are_wired.py's UNWIRED lists the guard tests no cmux workflow runs, on the
promise that "run them by hand" holds. One of them, tests/test_ci_needs_skip_propagation.py, was never copied here
nor listed in guards.txt, so nothing ran it: cmux #78325 put a push-only coalesce job ahead of ios-review-gate's
plan, the guard would have named the three jobs it skipped on every dispatch, and the App Review gate went red on
feat-cmux-next (fixed in cmux #79115). An UNWIRED guard missing from guards.txt runs nowhere.
"""
from __future__ import annotations

import ast
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent  # cmux-infra/cmux
WIRED = HERE / "tests" / "test_ci_workflow_guards_are_wired.py"
GUARDS = HERE / "guards.txt"
INFRA_ONLY = HERE / "infra-only.txt"
PUBLISHED_GUARDS = HERE / "tests" / "fixtures" / "ci_infra_guards.txt"

# Existing published-only entries with no owner-side test copy (2026-12-14).
# Shrink-only: resolve ownership or retire the inventory entry, not this check.
KNOWN_PUBLISHED_ONLY = frozenset({
    "tests/test_cmux_tui_tree_loop_completion_gate.py",
})

# This existing detector explicitly declares itself manual in its docstring.
# Keep the exception visible; remove it when the detector becomes a guard.
MANUAL_INFRA_TESTS = frozenset({"tests/test_ci_clippy_keep_going.py"})


def missing_infra_guards(inventory: set[str], listed: set[str]) -> set[str]:
    tests = {p for p in inventory if p.startswith("tests/test_") and p.endswith((".py", ".sh"))}
    return tests - listed - MANUAL_INFRA_TESTS


# UNWIRED guard tests that already ran nowhere when this check landed (2026-12-09). Each still needs triage:
# copy it under cmux/tests and list it in guards.txt, or retire it from cmux's UNWIRED. Shrink-only: a new
# UNWIRED entry must be in guards.txt, and an entry that becomes guarded must leave this list.
KNOWN_UNRUN = frozenset({
    "tests/test_cargo_locks.py",
    "tests/test_cargo_locks_explain.py",
    "tests/test_ci_cmux_tui_mac_legs_cargo_groups.py",
    "tests/test_ci_fast_check_route.py",
    "tests/test_ci_fast_checks_kernel_free.py",
    "tests/test_ci_job_inputs.py",
    "tests/test_ci_linux_runs_on_no_variable.py",
    "tests/test_ci_receipt.py",
    "tests/test_ci_swift_test_main_thread_isolation.py",
    "tests/test_ci_swift_test_shards.py",
    "tests/test_ci_swiftpm_prefetch_shared_cache.py",
    "tests/test_ci_webviews_affected.py",
    "tests/test_cmux_tui_election_budget.py",
    "tests/test_cmux_tui_feat_run_to_completion.py",
    "tests/test_cmux_tui_superseded_gate.py",
    "tests/test_files_host_dev_only.py",
    "tests/test_guard_step_inputs.py",
    "tests/test_head_tier.py",
    "tests/test_install_axe_ci.py",
    "tests/test_nightly_artifact_uploads_retry.py",
    "tests/test_nightly_deltas_keyless_prebuild.py",
    "tests/test_nightly_next_delta_check.py",
    "tests/test_nightly_warm_checkout_borrows_mirror.py",
    "tests/test_nightly_warm_checkout_sparse.py",
    "tests/test_settings_stamp_not_committed.py",
})


def unwired() -> set[str]:
    for node in ast.walk(ast.parse(WIRED.read_text())):
        target = getattr(node, "target", None) or (node.targets[0] if isinstance(node, ast.Assign) else None)
        if isinstance(target, ast.Name) and target.id == "UNWIRED":
            return {e.value for e in node.value.elts if isinstance(e, ast.Constant)}
    raise AssertionError(f"{WIRED} has no UNWIRED")


def guards() -> set[str]:
    return {line.strip() for line in GUARDS.read_text().splitlines() if line.strip() and not line.startswith("#")}


class UnwiredGuardsRunHere(unittest.TestCase):
    def test_published_guard_inventory_has_an_owner_execution_lane(self):
        published = {line.strip() for line in PUBLISHED_GUARDS.read_text().splitlines()
                     if line.strip() and not line.lstrip().startswith("#")}
        missing = published - guards()
        self.assertEqual(missing - KNOWN_PUBLISHED_ONLY, set(),
                         "published guards absent from the owner runner's guards.txt")
        self.assertEqual(KNOWN_PUBLISHED_ONLY - missing, set(),
                         "remove reconciled published-only guard exceptions")
        self.assertEqual({p for p in missing if (HERE / p).is_file()}, set(),
                         "owner-side test copies must have an execution lane")

    def test_infra_only_tests_have_an_execution_lane(self):
        inventory = {line.strip() for line in INFRA_ONLY.read_text().splitlines()
                     if line.strip() and not line.lstrip().startswith("#")}
        listed = guards()
        self.assertEqual(missing_infra_guards(inventory, listed), set(),
                         "infra-only test files absent from guards.txt")
        self.assertEqual(MANUAL_INFRA_TESTS - inventory, set(),
                         "remove retired manual test exceptions")
        self.assertEqual(MANUAL_INFRA_TESTS & listed, set(),
                         "remove exceptions for now-scheduled tests")

    def test_infra_only_inventory_check_distinguishes_tests_and_data(self):
        listed = {"tests/test_scheduled.py"}
        inventory = listed | {"tests/test_new.py", "tests/test_new.sh",
                              "scripts/ci/tailnet-names-baseline.json"} | MANUAL_INFRA_TESTS
        self.assertEqual(missing_infra_guards(inventory, listed),
                         {"tests/test_new.py", "tests/test_new.sh"})

    def test_every_unwired_guard_test_is_in_guards_txt_and_present(self):
        listed = guards()
        tests = sorted(p for p in unwired() if p.startswith("tests/test_") and p.endswith(".py"))
        self.assertTrue(tests)
        missing = [p for p in tests if p not in listed and p not in KNOWN_UNRUN]
        self.assertEqual(missing, [], "UNWIRED guard tests no workflow runs, and not in cmux/guards.txt either")
        absent = [p for p in tests if p in listed and not (HERE / p).is_file()]
        self.assertEqual(absent, [], "listed in guards.txt but no copy under cmux/tests")
        stale = sorted(KNOWN_UNRUN & (listed | (set(KNOWN_UNRUN) - set(tests))))
        self.assertEqual(stale, [], "now guarded or no longer UNWIRED: drop from KNOWN_UNRUN")

if __name__ == "__main__":
    unittest.main()
