#!/usr/bin/env python3
"""cmux-tui-lib's unit tests run before the merge for the modules a change touches.

The cmux_tui library builds another crate's folder (cmux-tui/crates/cmux-tui/src), so the tests of a change
there ran in no pull request check: cmux#67177's new fresh_tests.rs test and two cloud_start_chat base reds
were seen only on a hand-run fleet test (2026-11-29). Leo: "when these things happen, we need to fix them at
teh cause, always". scripts/ci/cmux_tui_lib_changed_tests.py picks the tests; the clippy job runs it.
"""
from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path, PurePosixPath

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux_tui_lib_changed_tests.py"
WORKFLOW = ROOT / ".github/workflows/cmux-tui-spec.yml"
spec = importlib.util.spec_from_file_location("cmux_tui_lib_changed_tests", SCRIPT)
tests_of = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = tests_of
spec.loader.exec_module(tests_of)

SRC = "cmux-tui/crates/cmux-tui/src"
LIB_ROOT = PurePosixPath(f"{SRC}/main.rs")
LISTED = [
    "cli::cloud_start_chat::tests::fresh::a_stuck_machine_missing_from_a_degraded_list_is_waited_on_not_called_gone",
    "cli::cloud_start_chat::tests::fresh::a_create_that_never_lands_within_the_release_wait_stops_the_retry",
    "cli::cloud_start_chat::tests::direct::starts_on_a_ready_machine",
    "acp::tests::parses_a_prompt",
    "attention::tests::rings_once",
    "cli::tests::parses_flags",
]


class LibraryRoot(unittest.TestCase):
    def test_the_real_manifest_points_the_library_at_the_cmux_tui_folder(self) -> None:
        self.assertEqual(tests_of.library_root(ROOT), LIB_ROOT)


class Selection(unittest.TestCase):
    def selected(self, *changed: str) -> tuple[list[str] | None, list[str]]:
        return tests_of.filters(LIB_ROOT, list(changed), LISTED)

    def test_cmux_67177s_test_file_selects_only_the_fresh_tests(self) -> None:
        self.assertEqual(self.selected(f"{SRC}/cli/cloud_start_chat/fresh_tests.rs"),
                         (["cli::cloud_start_chat::tests::fresh::"], []))

    def test_the_code_file_selects_its_tests_module(self) -> None:
        self.assertEqual(self.selected(f"{SRC}/cli/cloud_start_chat/fresh.rs")[0],
                         ["cli::cloud_start_chat::tests::fresh::"])
        self.assertEqual(self.selected(f"{SRC}/acp.rs")[0], ["acp::tests::"])

    def test_a_folder_module_file_selects_every_test_under_it(self) -> None:
        self.assertEqual(self.selected(f"{SRC}/cli/cloud_start_chat/mod.rs")[0],
                         ["cli::cloud_start_chat::tests::direct::", "cli::cloud_start_chat::tests::fresh::"])

    def test_the_library_root_runs_every_test(self) -> None:
        self.assertEqual(self.selected(f"{SRC}/main.rs"), (None, []))

    def test_files_the_library_does_not_build_select_nothing(self) -> None:
        self.assertEqual(self.selected(f"{SRC}/bin/helper.rs", "cmux-tui/crates/acpmux/src/lib.rs",
                                       f"{SRC}/README.md"), ([], []))

    def test_a_changed_module_with_no_test_is_named(self) -> None:
        self.assertEqual(self.selected(f"{SRC}/no_such_module.rs"), ([], [f"{SRC}/no_such_module.rs"]))

    def test_list_output_is_read_by_its_test_lines(self) -> None:
        text = "acp::tests::parses_a_prompt: test\nbench_x: benchmark\n\n2 tests, 0 benchmarks\n"
        self.assertEqual(tests_of.listed(text), ["acp::tests::parses_a_prompt"])


class Workflow(unittest.TestCase):
    def test_release_candidates_share_the_cold_build_budget(self) -> None:
        job = yaml.safe_load(WORKFLOW.read_text())["jobs"]["clippy"]
        budget = job["timeout-minutes"]
        self.assertEqual(job["env"]["CLIPPY_JOB_MINUTES"], budget)
        self.assertIn("startsWith(github.base_ref, 'rc/')", budget)
        self.assertIn("startsWith(github.ref, 'refs/heads/rc/')", budget)
        self.assertIn("&& 70 || 40", budget)

    def test_the_clippy_job_runs_it_after_the_frame_work_contracts(self) -> None:
        text = WORKFLOW.read_text()
        clippy = text[text.index("    name: clippy (changed cmux-tui packages)"):]
        end = re.search(r"\n  [a-z][\w-]*:\n", clippy)
        clippy = clippy[: end.start()] if end else clippy
        frame = clippy.index("- name: visible-only frame work contracts")
        step = clippy.index("- name: cmux-tui-lib tests of the changed modules")
        self.assertLess(frame, step)
        body = clippy[step:clippy.index("- name:", step + 1)]
        self.assertIn("scripts/ci/cmux_tui_lib_changed_tests.py", body)
        self.assertIn('--base "$BASE_SHA"', body)
        self.assertNotIn("continue-on-error", body, "a red must stay red")
        self.assertNotIn("|| true", body)

    def test_frame_work_builds_both_libraries_together_and_requires_two_passes(self) -> None:
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["clippy"]["steps"]
        frame = next(step["run"] for step in steps if step.get("name") == "visible-only frame work contracts")
        fake_cargo = '''
timeout() { shift 3; "$@"; }
cargo() {
    echo "cargo $*"
    printf 'test result: ok. 2 passed; 0 failed\n'
    printf 'test result: ok. %s passed; 0 failed\n' "$SECOND_PASS"
    return "$CARGO_EXIT"
}
'''
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            manifest = root / "cmux-tui/crates/cmux-tui-lib/Cargo.toml"
            manifest.parent.mkdir(parents=True)
            manifest.touch()
            for second_pass, cargo_exit, expected in ((3, 0, 0), (0, 0, 1), (3, 101, 101)):
                with self.subTest(second_pass=second_pass, cargo_exit=cargo_exit):
                    ran = subprocess.run(
                        ["bash", "-e", "-c", fake_cargo + frame], cwd=root, text=True, capture_output=True,
                        env={**os.environ, "BASE_SHA": "", "EVENT_NAME": "pull_request", "RUNNER_TEMP": temp,
                             "GITHUB_STEP_SUMMARY": str(root / "summary"), "SECOND_PASS": str(second_pass),
                             "CARGO_EXIT": str(cargo_exit)},
                    )
                    self.assertEqual(ran.returncode, expected, ran.stdout + ran.stderr)
                    commands = [line for line in ran.stdout.splitlines() if line.startswith("cargo ")]
                    self.assertEqual(commands, ["cargo test --locked -p acpmux-tui -p cmux-tui-lib --lib "
                                                "--no-fail-fast frame_work"])

    def test_the_workflow_reruns_when_the_script_changes(self) -> None:
        self.assertIn('- "scripts/ci/cmux_tui_lib_changed_tests.py"', WORKFLOW.read_text())


if __name__ == "__main__":
    unittest.main()
