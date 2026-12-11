"""A unittest run cut off inside a step that fail-fast stopped is no truncation of its own (test_reds.fail_fast_stopped).

cmux#79578 at cd02ac5d (job 149534467850, run 48623696609, 2026-12-10): 'pr pipeline / linux' failed ci-group-guards on
four named base reds; fail-fast then stopped shell-guards-reading-changes inside tests/test_ci_r2_upload_python.sh's
unittest run, which printed no `Ran N tests` line, and base_red_excuse refused the job as "a unittest run printed no
`Ran N tests` line". The blocking step is the job's red and is judged by itself; a run that does not end in a step
nothing stopped is still a cut-short run.
"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import test_reds  # noqa: E402

BLOCKER = [
    "##[group]ci-group-guards",
    "FAIL: test_x (__main__.T.test_x)",
    "Ran 3 tests in 0.1s",
    "FAILED (failures=1)",
    "##[endgroup]",
]
CUT = [
    "##[group]tests/test_ci_r2_upload_python.sh",
    "test_a (__main__.R2UploadRequestsTests.test_a) ... ok",
    "test_b (__main__.R2UploadRequestsTests.test_b) ...",
    "##[endgroup]",
]
CLOSE = ["##[error]step ci-group-guards exited 1; see its log group", "##[error]Process completed with exit code 1."]


def step(name: str, stopped: bool) -> list[str]:
    note = [f"##[notice]step {name} stopped: blocking step ci-group-guards failed (fail-fast)"] if stopped else []
    return note + [f"##[group]{name}", "##[endgroup]", *CUT]


def truncated(lines: list[str]) -> list[str]:
    return test_reds.read("\n".join(lines) + "\n").truncated


class FailFastStoppedUnittest(unittest.TestCase):
    def test_79578_a_run_cut_off_in_a_stopped_step_is_not_truncated(self) -> None:
        got = test_reds.read("\n".join(BLOCKER + step("shell-guards-reading-changes", True) + CLOSE) + "\n")
        self.assertEqual(got.truncated, [])
        self.assertIn("test_x (__main__.T.test_x)", got.failed)

    def test_the_same_run_in_a_step_nothing_stopped_is_still_truncated(self) -> None:
        self.assertIn("a unittest run printed no `Ran N tests` line",
                      truncated(BLOCKER + step("shell-guards-reading-changes", False) + CLOSE))

    def test_a_stop_note_for_another_step_covers_none_of_this_one(self) -> None:
        lines = BLOCKER + ["##[notice]step other-step stopped: blocking step ci-group-guards failed (fail-fast)",
                           *step("shell-guards-reading-changes", False), *CLOSE]
        self.assertIn("a unittest run printed no `Ran N tests` line", truncated(lines))

    def test_the_next_step_after_a_stopped_one_is_read_again(self) -> None:
        lines = BLOCKER + step("tooling-tests-2", True) + ["Ran 1 test in 0.0s"] + step("tooling-tests-3", False) + CLOSE
        self.assertIn("a unittest run printed no `Ran N tests` line", truncated(lines))

    def test_the_spans_end_at_the_runners_verdict_lines(self) -> None:
        lines = step("tooling-tests-2", True) + CLOSE
        inside = test_reds.fail_fast_stopped(lines)
        self.assertTrue({lines.index(CUT[2])} <= inside)
        self.assertFalse({len(lines) - 1, len(lines) - 2} & inside)


if __name__ == "__main__":
    unittest.main()
