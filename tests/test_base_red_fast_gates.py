"""A `fast gates` refusal names the gate that failed, and the errors the base prints too as the base's.

cmux#70797 at 554fd098 (2026-12-08, job 147565262164): its `webviews checks` section printed a `base: error: ...`
twin under each of its error lines (that gate compares with the base itself, and passed), and its one failed gate was
`test struct literals` on cmux-tui/crates/cmux-tui/src/cli/phone_doctor_tests.rs:10, a file the PR adds. The refusal
said only "fast gates is the pull request's own", and the base-shared webviews lines were read as its reason. The log
below is that job's, cut to the gates' own lines. Run: python3 cmux/tests/test_base_red_fast_gates.py -v
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import base_red_excuse as excuse  # noqa: E402

ROLE = ("hand-set role=\"tab\" outside src/ui/; use the ui/ component (Menu, Select, Listbox, Combobox, Dialog, Tabs) "
        "that owns its keyboard and focus contract")
LITERAL = ("cmux-tui/crates/cmux-tui/src/cli/phone_doctor_tests.rs:10: this test builds `PairedPhone` (defined in "
           "another file) naming every field, so a field another pull request adds breaks the build")
LOG_70797 = "\n".join([
    "2026-12-08T15:22:03.3842168Z ##[group]crash ratchet",
    "2026-12-08T15:22:03.3866249Z ##[endgroup]",
    "2026-12-08T15:22:03.3866763Z crash ratchet: passed in 30.0s",
    "2026-12-08T15:22:03.3870809Z crash-class rules: skipped (no change under Packages, scripts/cmux-next, its own "
    "scripts or its workflow)",
    "2026-12-08T15:22:03.3871324Z ##[group]webviews checks",
    "2026-12-08T15:22:03.3913060Z error: script \"check:fixed-waits\" exited with code 1",
    "2026-12-08T15:22:03.3917625Z   base: error: script \"check:fixed-waits\" exited with code 1",
    "2026-12-08T15:22:03.3923233Z error: script \"check:unbounded-list-maps\" exited with code 1",
    "2026-12-08T15:22:03.3929076Z   base: error: script \"check:unbounded-list-maps\" exited with code 1",
    f"2026-12-08T15:22:03.4762090Z ##[error]{ROLE}",
    "2026-12-08T15:22:03.4845701Z error: script \"check:ui-review\" exited with code 1",
    "2026-12-08T15:22:03.4874437Z   base: error: script \"check:ui-review\" exited with code 1",
    "2026-12-08T15:22:03.4904841Z error: script \"typecheck\" exited with code 1",
    "2026-12-08T15:22:03.4916217Z   base: error: script \"typecheck\" exited with code 1",
    "2026-12-08T15:22:03.5169224Z ##[endgroup]",
    "2026-12-08T15:22:03.5169322Z webviews checks: passed in 210.8s",
    "2026-12-08T15:22:03.5316132Z ##[group]test struct literals",
    "2026-12-08T15:22:03.5318000Z test struct literals: 1 new literal(s) name every field of a Default struct",
    f"2026-12-08T15:22:03.5318932Z ##[error]{LITERAL}",
    "2026-12-08T15:22:03.5319739Z ##[endgroup]",
    "2026-12-08T15:22:03.5319846Z test struct literals: failed (exit 1) in 0.9s",
    "2026-12-08T15:22:03.5320619Z ##[error]test struct literals failed on the merge with base "
    "814f30e947d06e6e1b33d417d48392b8d057f334",
    "2026-12-08T15:22:03.5326402Z ##[group]static capabilities",
    "2026-12-08T15:22:03.5327188Z ##[endgroup]",
    "2026-12-08T15:22:03.5327292Z static capabilities: passed in 14.3s",
    "2026-12-08T15:22:06.8553705Z fast gates: test struct literals failed",
    "2026-12-08T15:22:06.8738740Z ##[error]Process completed with exit code 1.",
]) + "\n"
JOB = {"conclusion": "failure", "run_id": 48090930662, "id": 147565262164}


class FastGatesRefusalNamesTheFailedGate(unittest.TestCase):
    def test_70797_the_failed_gate_and_its_own_line_are_named(self):
        failed, own, shared = excuse.fast_gates_reading(LOG_70797)
        self.assertEqual(failed, ["test struct literals"])
        self.assertEqual(own["test struct literals"], [LITERAL])
        self.assertEqual(shared["webviews checks"], 4, "each `error:` line with its `base:` twin is the base's")
        self.assertEqual(own["webviews checks"], [ROLE], "a line no `base:` line repeats stays unmatched")

    def test_70797_the_refusal_says_webviews_errors_are_the_bases(self):
        said = excuse.fast_gates_job_red("fast gates", JOB, LOG_70797)
        self.assertIn("is the pull request's own", said)
        self.assertIn("'test struct literals' failed: " + LITERAL[:60], said)
        self.assertIn("'webviews checks' (4)", said)
        self.assertIn("the base's own and not this red", said)
        self.assertNotIn("'webviews checks' failed", said)

    def test_a_failed_gate_whose_errors_all_have_base_twins_is_still_refused(self):
        """cmux#46930 (2026-11-26): own TS2307 among errors the base had too. A failed gate is never excused here,
        whatever twins it prints: the job's verdict is already relative to the base."""
        log = LOG_70797.replace("webviews checks: passed in 210.8s", "webviews checks: failed (exit 1) in 210.8s")
        log = log.replace("fast gates: test struct literals failed", "fast gates: webviews checks, test struct literals failed")
        said = excuse.fast_gates_job_red("fast gates", JOB, log)
        self.assertIsNotNone(said)
        self.assertIn("'webviews checks' failed: " + ROLE[:40], said)
        self.assertIn("'test struct literals' failed", said)

    def test_no_log_or_no_gate_named_keeps_the_old_refusal(self):
        bare = excuse.fast_gates_job_red("fast gates", JOB)
        self.assertEqual(excuse.fast_gates_job_red("fast gates", JOB, "no gate lines here\n"), bare)
        self.assertTrue(bare.endswith("if that base is stale."))
        self.assertIsNone(excuse.fast_gates_job_red("build", JOB, LOG_70797))
        self.assertIn("re-run the failed job", excuse.fast_gates_job_red("post cmux-next/fast-gates", JOB, LOG_70797))


# A PR's 'tests' job (2026-12-08): its steps, and the lines of its red lint sweep's log that judge each lint against
# the merge base, cut to a few of the base's (lint and file names shortened).
SWEEP = "ws-check lint and ratchet sweeps on what this change brings (tools/ws_check_lints.py)"
STEPS = [{"name": n, "conclusion": c} for n, c in [
    ("Set up job", "success"), ("Run actions/checkout@v4", "success"),
    ("fleet config from the newest release (tests read machines/; slice 3 moves it to the state store)", "success"),
    (SWEEP, "failure"),
    ("ws-check lint and ratchet sweeps over the whole tree on main (tools/ws_check_lints.py --whole-tree)", "success"),
    ("moved tools' tests", "skipped"), ("release scripts parse", "skipped"),
    ("changed-test routing (release/changed_test_files.py)", "skipped"),
    ("Every changed test file runs on this pull request (release/changed_test_files.py)", "success"),
    ("Run each changed test file", "success"), ("Complete job", "success")]]
LOG_OFFENDER = "\n".join([
    "2026-12-08T17:03:31.3903741Z   tech debt, report-only (tools/lint-classes.json; the weekly debt list): "
    "test_git_missing.py test_bounded_mirror_reads.py",
    "2026-12-08T17:03:49.5667041Z   test_leader_literal.py: this change adds 1 offender(s) the merge "
    "base does not have: offence: tools/reach_source.py: 38",
    "2026-12-08T17:03:49.5667743Z   base red, not yours: test_deletion_gate.py: the same 1 test(s) fail at "
    "aaaaaaaaaaaa (ran at base)",
    "2026-12-08T17:03:49.5678161Z FAILED test_git_missing.py after 22.7 s (ws-check fails this PR on it):",
    "2026-12-08T17:03:50.1630245Z ws-check lints: 1 failed in 237 s: test_leader_literal.py",
    "2026-12-08T17:03:50.2000000Z ##[error]Process completed with exit code 1.",
]) + "\n"
# Another PR's run of the same step: a failing test the merge base passes.
LOG_TEST = ("2026-12-08T16:34:13.7978686Z   test_sender.py: this change adds 1 failing test(s) the merge base "
            "passes: test_sender.Detector.test_every_send_names_a_sender\n"
            "2026-12-08T16:34:13.7978727Z   base red, not yours: test_leader_literal.py: the same 1 "
            "test(s) fail at bbbbbbbbbbbb (ran at base)\n")


class LintStepNamesItsOwnRed(unittest.TestCase):
    JOB = {"conclusion": "failure", "run_id": 1, "id": 2, "steps": STEPS}

    def test_the_refusal_names_the_red_step_and_the_lint_it_adds(self):
        said = excuse.format_red_hid_steps("tests", self.JOB, LOG_OFFENDER)
        self.assertIn(f"its red step '{SWEEP}' skipped 2 later step(s)", said)
        self.assertIn("run. Its red step already compared with the merge base and names this change's own: "
                      "test_leader_literal.py: 1 offender(s) the merge base does not have (offence: tools/reach_source.py: 38)", said)
        self.assertNotIn("test_deletion_gate", said, "a lint the step judged the base's is not named as the PR's")
        self.assertNotIn("test_git_missing", said, "report-only debt is not the step's verdict")

    def test_a_failing_test_the_merge_base_passes_is_named(self):
        said = excuse.format_red_hid_steps("tests", self.JOB, LOG_TEST)
        self.assertIn("test_sender.py: 1 failing test(s) the merge base passes (test_sender.Detector."
                      "test_every_send_names_a_sender)", said)
        self.assertNotIn("test_leader_literal", said)

    def test_unread_log_keeps_the_refusal(self):
        bare = excuse.format_red_hid_steps("tests", self.JOB)
        self.assertTrue(bare.endswith("continue on error so the rest run"))
        self.assertEqual(excuse.format_red_hid_steps("tests", self.JOB, "nothing judged here\n"), bare)



class StepsThatRunAfterARed(unittest.TestCase):
    """cmux-infra#2998 at db6b2351 (run 48243548298): the sweep step failed and the job went on; the two Rust crate
    steps were skipped by their own `if:` (no crate changed), not by the red."""

    RUST = ("Run the changed Rust crate's tests (flyweight-run)", "Run the changed Rust crate's tests (cmux-ci-hook)")
    STEPS = [{"number": i, "name": n, "conclusion": c} for i, (n, c) in enumerate([
        ("Run actions/checkout@v4", "success"), (SWEEP, "failure"),
        ("moved tools' tests", "success"), ("Run each changed test file", "success"),
        (RUST[0], "skipped"), (RUST[1], "skipped")], start=3)]
    JOB = {"conclusion": "failure", "run_id": 48243548298, "id": 2, "steps": STEPS}
    IFS = {3: None, 4: None, 5: "${{ !cancelled() }}", 6: "${{ !cancelled() && steps.changed_tests.outputs.changed_tests != '' }}",
           7: "${{ !cancelled() && contains(steps.changed_tests.outputs.suites, 'flyweight-run') }}",
           8: "${{ !cancelled() && contains(steps.changed_tests.outputs.suites, 'cmux-ci-hook') }}"}

    def specs(self, ifs):
        return {n: ({"name": "x", "if": cond} if cond else {"name": "x"}) for n, cond in ifs.items()}

    def test_steps_whose_if_runs_after_a_red_were_not_hidden(self):
        self.assertIsNone(excuse.format_red_hid_steps("tests", self.JOB, specs=self.specs(self.IFS)))

    def test_without_the_workflow_read_the_refusal_stands(self):
        said = excuse.format_red_hid_steps("tests", self.JOB)
        self.assertIn("skipped 2 later step(s)", said)

    def test_a_skipped_step_with_a_plain_if_is_still_hidden(self):
        ifs = {**self.IFS, 8: "contains(steps.changed_tests.outputs.suites, 'cmux-ci-hook')"}
        said = excuse.format_red_hid_steps("tests", self.JOB, specs=self.specs(ifs))
        self.assertIn("skipped 1 later step(s) (Run the changed Rust crate's tests (cmux-ci-hook))", said)

    def test_always_and_failure_run_after_a_red(self):
        for cond in ("always()", "${{ failure() }}", "!cancelled()", "${{ ! cancelled() }}"):
            self.assertTrue(excuse.runs_after_a_red({"if": cond}), cond)
        for cond in (None, "", "success()", "github.event_name == 'push'"):
            self.assertFalse(excuse.runs_after_a_red({"if": cond} if cond is not None else {}), cond)
        self.assertFalse(excuse.runs_after_a_red(None))


if __name__ == "__main__":
    unittest.main()
