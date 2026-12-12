#!/usr/bin/env python3
"""A unit that fails identically on the base is the base's red, whatever byte count its message prints.

cmux#78767 at 30fa939a8169 (run 48433033000, 2026-12-09): `pr pipeline / linux` failed
test_every_workflow_is_under_the_limit_with_room with ".github/workflows/nightly.yml: 480,169 bytes, ...", and
feat-cmux-next failed the same test on the same file, at 480,086 bytes. The offender units (offender_units) kept the
byte counts, so the same file over the same limit read as a new offender. A number outside a path (a count, a size)
is masked like a line number; the file and the rule still decide, so another workflow over the limit is the head's own.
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

JOB = "pr pipeline / linux"
NAME = ("test_every_workflow_is_under_the_limit_with_room "
        "(__main__.WorkflowFileSize.test_every_workflow_is_under_the_limit_with_room)")
STEP = ["##[group]tests/test_ci_workflow_file_size.py", "python3 tests/test_ci_workflow_file_size.py -v"]
# run 48433033000's job 148765831436, the failure as printed
BLOCK = [
    '======================================================================',
    'FAIL: test_every_workflow_is_under_the_limit_with_room (__main__.WorkflowFileSize.test_every_workflow_is_under_the_limit_with_room)',
    '----------------------------------------------------------------------',
    'Traceback (most recent call last):',
    '  File "/home/runner/_work/cmux/cmux/tests/test_ci_workflow_file_size.py", line 89, in test_every_workflow_is_under_the_limit_with_room',
    '    self.assertEqual(findings, [], "\\n" + "\\n".join(findings))',
    'AssertionError: Lists differ: [".github/workflows/nightly.yml: 480,169 b[530 chars]tes"] != []',
    '',
    'First list contains 1 additional elements.',
    'First extra element 0:',
    '".github/workflows/nightly.yml: 480,169 bytes, within 32,000 bytes of the limit (512,000 bytes, GitHub\'s 500 KB workflow file limit). Bring it under 480,000 bytes: move each long comment to its own file under docs/ci/nightly-workflow-notes/ and leave a `# Why: docs/ci/nightly-workflow-notes/<file>` line, or move a long script to scripts/ci/ or a job to its own workflow. Largest: .github/workflows/nightly.yml:394 run block, 4,387 bytes; Largest: .github/workflows/nightly.yml:6587 run block, 1,683 bytes; Largest: .github/workflows/nightly.yml:3836 run block, 1,393 bytes"',
    '',
    '+ []',
    "- ['.github/workflows/nightly.yml: 480,169 bytes, within 32,000 bytes of the '",
    '-  "limit (512,000 bytes, GitHub\'s 500 KB workflow file limit). Bring it under "',
    "-  '480,000 bytes: move each long comment to its own file under '",
    "-  'docs/ci/nightly-workflow-notes/ and leave a `# Why: '",
    "-  'docs/ci/nightly-workflow-notes/<file>` line, or move a long script to '",
    "-  'scripts/ci/ or a job to its own workflow. Largest: '",
    "-  '.github/workflows/nightly.yml:394 run block, 4,387 bytes; Largest: '",
    "-  '.github/workflows/nightly.yml:6587 run block, 1,683 bytes; Largest: '",
    "-  '.github/workflows/nightly.yml:3836 run block, 1,393 bytes'] : ",
    ".github/workflows/nightly.yml: 480,169 bytes, within 32,000 bytes of the limit (512,000 bytes, GitHub's 500 KB workflow file limit). Bring it under 480,000 bytes: move each long comment to its own file under docs/ci/nightly-workflow-notes/ and leave a `# Why: docs/ci/nightly-workflow-notes/<file>` line, or move a long script to scripts/ci/ or a job to its own workflow. Largest: .github/workflows/nightly.yml:394 run block, 4,387 bytes; Largest: .github/workflows/nightly.yml:6587 run block, 1,683 bytes; Largest: .github/workflows/nightly.yml:3836 run block, 1,393 bytes",
]


def sized(size="480,169", workflow="nightly.yml"):
    """The job log of the size test failing on WORKFLOW at SIZE bytes."""
    lines = [line.replace("480,169", size).replace("workflows/nightly.yml", f"workflows/{workflow}") for line in BLOCK]
    return "\n".join(f"2026-12-09T23:46:56.4371887Z {line}" for line in
                      [*STEP, "F", *lines, "", "-" * 70, "Ran 2 tests in 0.017s", "", "FAILED (failures=1)",
                       "##[endgroup]", "##[error]Process completed with exit code 1."])


def judged(head, base):
    said = io.StringIO()
    with contextlib.redirect_stderr(said):
        return reds.classify(head, base, JOB, "feat-cmux-next run 48432783735"), said.getvalue()


class CountsInUnits(unittest.TestCase):
    def test_the_same_file_over_the_same_limit_at_another_size_is_the_bases(self):
        verdict, said = judged(sized("480,169"), sized("480,086"))
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertIn(NAME, verdict.shared)
        self.assertNotIn("unit-level compare unavailable", said)

    def test_another_workflow_over_the_limit_is_the_heads_own_and_named(self):
        verdict, _ = judged(sized("480,169", "release.yml"), sized("480,086"))
        self.assertTrue(verdict.own)
        self.assertIn("release.yml", "; ".join(verdict.reasons))

    def test_digits_inside_a_path_or_a_rule_id_stay(self):
        self.assertNotEqual(reds._unit("tests/test_v2.py: E501"), reds._unit("tests/test_v3.py: E501"))
        self.assertNotEqual(reds._unit("a.py: E501"), reds._unit("a.py: E502"))
        self.assertEqual(reds._unit("a.yml: 480,169 bytes"), reds._unit("a.yml: 1,024 bytes"))


if __name__ == "__main__":
    unittest.main()
