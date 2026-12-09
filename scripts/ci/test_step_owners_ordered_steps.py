"""step_owners places a log with one header per printing step whose steps share seconds when its workflow's headers
are not read, by step number (_ordered_starts). cmux#76119's 'pr pipeline / linux' (run 48215893003, job
148005309368): six steps in 02:51:59, seven in 02:52:05-06, and step 8 named "Run the routed linux steps
(ci/steps.toml)" opening with `Run scope=()`; it was refused with "does not map one to one onto its steps"."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import failed_steps_log as fsl  # noqa: E402

UPLOAD = "##[group]Run actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a"


def step(n, name, conclusion, start, end):
    return {"number": n, "name": name, "status": "completed", "conclusion": conclusion,
            "started_at": f"2026-12-09T02:{start}Z", "completed_at": f"2026-12-09T02:{end}Z"}


def job_148005309368():
    """The job's steps as the jobs API gave them (step 4 skipped; 14-24 absent)."""
    return {"steps": [
        step(1, "Set up job", "success", "51:47", "51:48"),
        step(2, "Set up runner", "success", "51:48", "51:48"),
        step(3, "Checkout the merge commit and the base tip", "success", "51:48", "51:59"),
        step(4, "Pool mirror: checkout the merge commit and the base tip", "skipped", "51:59", "51:59"),
        step(5, "List the changed paths", "success", "51:59", "51:59"),
        step(6, "Restore the base's saved tooling-tests verdict (no API call)", "success", "51:59", "51:59"),
        step(7, "Tooling tests red on the base right now?", "success", "51:59", "51:59"),
        step(8, "Run the routed linux steps (ci/steps.toml)", "failure", "51:59", "52:05"),
        step(9, "Upload the fixit-compile patch", "success", "52:05", "52:05"),
        *[step(9 + k, f"Upload the web test JUnit report (shard {k})", "success", "52:05" if k == 1 else "52:06",
               "52:06") for k in range(1, 5)],
        step(25, "Post Checkout the merge commit and the base tip", "success", "52:06", "52:06"),
        step(26, "Complete runner", "success", "52:06", "52:06"),
        step(27, "Complete job", "success", "52:06", "52:06"),
    ]}


def log_148005309368(failing_section=None):
    """The job's log, its headers and stamps as printed, each section cut to a line or two."""
    rows = [
        ("51:47.99", "Current runner version: '2.338.2'"),
        ("51:48.70", "A job started hook has been configured by the self-hosted runner administrator"),
        ("51:48.71", "##[group]Run '/setup.sh'"), ("51:48.71", "##[endgroup]"),
        ("51:48.79", "##[group]Run actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803"),
        ("51:48.80", "##[endgroup]"), ("51:55.24", "##[group]Fetching the repository"), ("51:55.25", "##[endgroup]"),
        ("51:59.59", "##[group]Run if git rev-parse -q --verify 'HEAD^2' >/dev/null; then"),
        ("51:59.60", "##[endgroup]"),
        ("51:59.62", "##[group]Run actions/cache/restore@27d5ce7f107fe9357f9df03efb73ab90386fccae"),
        ("51:59.63", "##[endgroup]"),
        ("51:59.90", "##[group]Run trap 'rm -rf .base-red-verdict' EXIT"), ("51:59.91", "##[endgroup]"),
        ("51:59.98", "##[group]Run scope=()"), ("51:59.99", "##[endgroup]"),
        ("52:05.80", "FAIL: test_listed_files_match_their_digest (__main__.CopyOfCmuxInfra)"),
        ("52:05.81", "##[error]step ci-copy-of-cmux-infra exited 1; see its log group"),
        ("52:05.83", "##[error]Process completed with exit code 1."),
        ("52:05.84", UPLOAD), ("52:05.85", "##[endgroup]"),
        ("52:05.92", UPLOAD), ("52:05.93", "##[endgroup]"),
        ("52:06.01", UPLOAD), ("52:06.02", "##[endgroup]"),
        ("52:06.11", UPLOAD), ("52:06.12", "##[endgroup]"),
        ("52:06.20", UPLOAD), ("52:06.21", "##[endgroup]"),
        ("52:06.30", "Post job cleanup."), ("52:06.31", "Cleaning up orphan processes"),
        ("52:06.42", "A job completed hook has been configured by the self-hosted runner administrator"),
        ("52:06.43", "##[group]Run '/job_completed.sh'"), ("52:06.44", "##[endgroup]"),
        ("52:06.45", "Cleaning up orphan processes"),
    ]
    return "\n".join(f"2026-12-09T02:{at}00000Z {text}" for at, text in rows)


class OrderedSteps(unittest.TestCase):
    def test_the_failed_steps_lines_are_its_own_without_the_workflow(self):
        owned = fsl.step_owners(job_148005309368(), log_148005309368(), step_names=fsl.STEP_NAMES_UNKNOWN)
        failed = [line for line, _, status in owned if status == fsl.FAILED]
        self.assertNotIn(fsl.AMBIGUOUS, {status for _, _, status in owned})
        self.assertTrue(failed[0].endswith("##[group]Run scope=()"))
        self.assertTrue(any("CopyOfCmuxInfra" in line for line in failed))
        self.assertTrue(failed[-1].endswith("Process completed with exit code 1."))
        self.assertFalse(any("upload-artifact" in line or "checkout@" in line for line in failed))

    def test_the_first_two_readings_place_nothing_here(self):
        """The class this reading covers: a unique window per stamp fails (shared seconds), and with no headers
        read the aligned reading has nothing to fit."""
        job, log = job_148005309368(), log_148005309368()
        steps = [s for s in job["steps"] if s["conclusion"] != "skipped"]
        lines, texts = log.splitlines(), fsl.lines_of(log)
        windows = [(fsl._stamp_time(s["started_at"]), fsl._stamp_time(s["completed_at"]) + fsl.timedelta(seconds=1))
                   for s in steps]
        self.assertIsNone(fsl._one_to_one_starts(steps, lines, texts, windows, fsl.STEP_NAMES_UNKNOWN))
        self.assertIsNone(fsl._aligned_starts(steps, lines, texts, windows, fsl.STEP_NAMES_UNKNOWN))

    def test_a_failure_the_order_gives_the_wrong_step_places_nothing(self):
        """The jobs API says step 7 failed and step 8 passed: the in-order choice puts the runner's exit line in a
        passing section and none in the failed one, so it is not the steps' own and nothing is placed."""
        job = job_148005309368()
        job["steps"][6]["conclusion"], job["steps"][7]["conclusion"] = "failure", "success"
        owned = fsl.step_owners(job, log_148005309368(), step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertEqual({fsl.AMBIGUOUS}, {status for _, _, status in owned})

    def test_one_header_short_places_nothing(self):
        """A silent step (one header fewer than printing steps) is never filled in by order."""
        log = "\n".join(line for line in log_148005309368().splitlines() if "Run trap" not in line)
        owned = fsl.step_owners(job_148005309368(), log, step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertEqual({fsl.AMBIGUOUS}, {status for _, _, status in owned})

    def test_a_header_out_of_its_steps_times_places_nothing(self):
        """Step 8 starting a second after its header was stamped: the header is not that step's."""
        job = job_148005309368()
        job["steps"][7]["started_at"] = "2026-12-09T02:52:00Z"
        owned = fsl.step_owners(job, log_148005309368(), step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertEqual({fsl.AMBIGUOUS}, {status for _, _, status in owned})

    def test_a_step_the_workflow_proves_unnamed_still_needs_its_name_for_header(self):
        names = {n: True for n in (3, 5, 6, 7, 9, 10, 11, 12, 13)}
        names[8] = False
        owned = fsl.step_owners(job_148005309368(), log_148005309368(), step_names=names)
        self.assertEqual({fsl.AMBIGUOUS}, {status for _, _, status in owned})


if __name__ == "__main__":
    unittest.main()
