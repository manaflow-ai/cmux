#!/usr/bin/env python3
"""A base red excuses a failing lint test only when its offenders are among the base's (offender units).

While cmuxterm-hq main's "Skill policy tests" job was red (2026-12-09), lanes landed new offenders inside tests that
were already failing on main: three tests no workflow ran, a timing assert, tailscale callers, hold_fences writers. Each
was the same unittest name failing on both sides, so the per-test comparison read it as the base's red. A test that
lists its offenders in one failure message is compared offender by offender: a head offender the base does not list is
the head's own red, named. When neither side's message names an offender (a plain `3 != 4`), it compares by name as
before and says "unit-level compare unavailable for <check>".
"""
import contextlib
import importlib.util
import io
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
reds = _script_module.load(ROOT / "scripts/ci/test_reds.py", "test_reds")

JOB = "Skill policy tests"
STEP = ["##[group]Run python3 tests/test_every_test_runs.py -v", "python3 tests/test_every_test_runs.py -v",
        "shell: /usr/bin/bash -e {0}", "##[endgroup]"]
NAME = "test_every_test_runs_in_a_workflow (__main__.EveryTestRuns.test_every_test_runs_in_a_workflow)"


def log(*lines):
    return "\n".join(f"2026-12-09T21:14:14.2687883Z {line}" for line in lines)


def unrun(*paths):
    """The job log of a lint test listing PATHS as tests no workflow runs, as unittest prints an assertEqual on lists."""
    listed = ", ".join(repr(path) for path in paths)
    return log(*STEP, "F", "=" * 70, f"FAIL: {NAME}", "-" * 70, "Traceback (most recent call last):",
               '  File "/home/runner/_work/cmuxterm-hq/cmuxterm-hq/tests/test_every_test_runs.py", line 40, in '
               "test_every_test_runs_in_a_workflow",
               '    self.assertEqual(missing, [], "tests no workflow runs:\\n" + "\\n".join(missing))',
               f"AssertionError: Lists differ: [{listed}] != []", "", f"First list contains {len(paths)} additional elements.",
               "First extra element 0:", repr(paths[0]), "", f"- [{listed}]", "+ [] : tests no workflow runs:", *paths,
               "", "-" * 70, "Ran 1 test in 0.012s", "", "FAILED (failures=1)",
               "##[error]Process completed with exit code 1.")


def plain(said):
    """The same test failing with no offender in its message."""
    return log(*STEP, "F", "=" * 70, f"FAIL: {NAME}", "-" * 70, "Traceback (most recent call last):",
               '  File "/home/runner/_work/cmuxterm-hq/cmuxterm-hq/tests/test_every_test_runs.py", line 40, in x',
               "    self.assertEqual(len(missing), 4)", f"AssertionError: {said} != 4", "", "-" * 70,
               "Ran 1 test in 0.012s", "", "FAILED (failures=1)", "##[error]Process completed with exit code 1.")


def judged(head, base):
    said = io.StringIO()
    with contextlib.redirect_stderr(said):
        verdict = reds.classify(head, base, JOB, "main run 48405878297")
    return verdict, said.getvalue()


class OffenderUnits(unittest.TestCase):
    def test_a_head_offenders_among_the_bases_are_excused(self):
        verdict, said = judged(unrun("tests/test_a.py"), unrun("tests/test_a.py", "tests/test_b.py"))
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertIn(NAME, verdict.shared)
        self.assertNotIn("unit-level compare unavailable", said)

    def test_b_a_new_offender_in_a_test_the_base_fails_is_the_heads_own_and_named(self):
        verdict, _ = judged(unrun("tests/test_a.py", "tests/test_c.py"), unrun("tests/test_a.py"))
        self.assertTrue(verdict.own)
        self.assertNotIn(NAME, verdict.shared)
        reason = "; ".join(verdict.reasons)
        self.assertIn("tests/test_c.py", reason)
        self.assertNotIn("tests/test_a.py", reason)
        self.assertIn(NAME.split(" ")[0], reason)

    def test_b_the_window_names_the_new_offender_too(self):
        head = unrun("tests/test_a.py", "tests/test_c.py")
        verdict = reds.classify_any(head, [("main run 2", unrun("tests/test_a.py")),
                                           ("main run 1", unrun("tests/test_a.py", "tests/test_b.py"))], JOB)
        self.assertTrue(verdict.own)
        self.assertIn("tests/test_c.py", "; ".join(verdict.reasons))
        # the new offender on an older base verdict of the window is the base's
        self.assertFalse(reds.classify_any(head, [("main run 2", unrun("tests/test_a.py")),
                                                  ("main run 1", unrun("tests/test_c.py", "tests/test_a.py"))],
                                           JOB).own)

    def test_c_no_offender_on_either_side_compares_by_name_and_says_so(self):
        verdict, said = judged(plain(3), plain(2))
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertIn(f"unit-level compare unavailable for {JOB}", said)

    def test_a_fix_forward_that_drops_an_offender_stays_excused(self):
        verdict, _ = judged(unrun("tests/test_b.py"), unrun("tests/test_a.py", "tests/test_b.py", "tests/test_d.py"))
        self.assertFalse(verdict.own, verdict.reasons)

    def test_line_numbers_are_no_new_offender(self):
        base = unrun("tools/signer.py:198: tailscale status")
        verdict, _ = judged(unrun("tools/signer.py:212: tailscale status"), base)
        self.assertFalse(verdict.own, verdict.reasons)
        verdict, _ = judged(unrun("tools/router.py:7: tailscale status"), base)
        self.assertTrue(verdict.own)
        self.assertIn("tools/router.py", "; ".join(verdict.reasons))


if __name__ == "__main__":
    unittest.main()
