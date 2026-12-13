"""step_owners places a container job's log: its runner steps "Initialize containers" and "Stop containers" print no
`Run` header (CONTAINER_STEPS). cmuxterm-hq's polling-guard (container python:3.12-bookworm), PR job 149018586212 and
main job 149019474415 (run 48508223128) on 2026-12-10, failed the same five steps, but both logs were refused with
"does not map one to one onto its steps" (two printing steps more than STEP_START lines), so the base red was never
excused and the PR stayed own_red. The rows below are that log's headers and stamps, each section cut to a line."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import failed_steps_log as fsl  # noqa: E402


def step(n, name, conclusion, start, end):
    return {"number": n, "name": name, "status": "completed", "conclusion": conclusion,
            "started_at": f"2026-12-10T08:{start}Z", "completed_at": f"2026-12-10T08:{end}Z"}


def job_149018586212():
    return {"steps": [
        step(1, "Set up job", "success", "47:28", "47:29"),
        step(2, "Set up runner", "success", "47:29", "47:29"),
        step(3, "Initialize containers", "success", "47:29", "47:32"),
        step(4, "Run actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd", "success", "47:32", "47:49"),
        step(10, "never-poll is one source, pinned to leo-workspace", "success", "47:59", "47:59"),
        step(11, "vendor_pull copies the vendored group from one commit, all or nothing", "success", "47:59", "47:59"),
        step(12, "No polling loops in scripts or workflows", "failure", "47:59", "47:59"),
        step(13, "Agent output contract tests", "success", "47:59", "48:00"),
        step(50, "Post Run actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd", "success", "48:18", "48:18"),
        step(51, "Stop containers", "success", "48:18", "48:18"),
        step(52, "Complete runner", "success", "48:18", "48:19"),
        step(53, "Complete job", "success", "48:19", "48:19"),
    ]}


def log_149018586212(containers=1, drop=None):
    rows = [
        ("47:28.99", "Current runner version: '2.338.2'"),
        ("47:29.24", "A job started hook has been configured by the self-hosted runner administrator"),
        ("47:29.25", "##[group]Run '/setup.sh'"), ("47:29.26", "##[endgroup]"),
        ("47:29.43", "##[group]Checking docker version"), ("47:29.44", "##[endgroup]"),
        ("47:30.41", "##[group]Starting job container"), ("47:32.06", "##[endgroup]"),
        ("47:32.08", "##[group]Run actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd"),
        ("47:32.09", "##[endgroup]"),
        ("47:59.00", "##[group]Run python3 tools/agent-guards/test_block_polling_vendored.py"),
        ("47:59.01", "##[endgroup]"), ("47:59.05", "OK"),
        ("47:59.06", "##[group]Run python3 tools/agent-guards/test_vendor_pull.py"),
        ("47:59.07", "##[endgroup]"), ("47:59.12", "OK"),
        ("47:59.13", '##[group]Run if [ -n "$PR" ] && git diff --name-only HEAD^1 HEAD'), ("47:59.14", "##[endgroup]"),
        ("47:59.15", "error: Could not access 'HEAD^1'"),
        ("47:59.18", "##[error]Process completed with exit code 1."),
        ("47:59.19", "##[group]Run python3 tools/agent-guards/test_agent_output_contract.py"),
        ("47:59.20", "##[endgroup]"), ("48:00.10", "OK"),
        ("48:18.29", "Post job cleanup."), ("48:18.38", "[command]/usr/bin/git version"),
        *[("48:18.43", f"Stop and remove container: c{k}_python312bookworm") for k in range(containers)],
        ("48:18.57", "Remove container network: github_network_31ab"),
        ("48:18.86", "A job completed hook has been configured by the self-hosted runner administrator"),
        ("48:18.87", "##[group]Run '/job_completed.sh'"), ("48:18.88", "##[endgroup]"),
    ]
    return "\n".join(f"2026-12-10T08:{at}00000Z {text}" for at, text in rows if drop is None or drop not in text)


def statuses(owned):
    return {status for _, _, status in owned}


class ContainerSteps(unittest.TestCase):
    def test_the_failed_steps_lines_are_its_own(self):
        owned = fsl.step_owners(job_149018586212(), log_149018586212(), step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertNotIn(fsl.AMBIGUOUS, statuses(owned))
        failed = [line for line, _, status in owned if status == fsl.FAILED]
        self.assertIn("git diff", failed[0])
        self.assertTrue(any("Could not access 'HEAD^1'" in line for line in failed))
        self.assertTrue(failed[-1].endswith("Process completed with exit code 1."))
        self.assertFalse(any("docker" in line or "test_vendor_pull" in line or "Stop and remove" in line
                             for line in failed))

    def test_a_job_with_services_stops_each_container_in_one_section(self):
        owned = fsl.step_owners(job_149018586212(), log_149018586212(containers=3), step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertNotIn(fsl.AMBIGUOUS, statuses(owned))
        stop = {k for line, k, _ in owned if "Stop and remove container" in line}
        self.assertEqual(1, len(stop))

    def test_a_missing_container_header_places_nothing(self):
        owned = fsl.step_owners(job_149018586212(), log_149018586212(drop="Checking docker version"),
                                step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertEqual({fsl.AMBIGUOUS}, statuses(owned))

    def test_a_container_header_under_another_step_places_nothing(self):
        """Only "Initialize containers" opens with `Checking docker version`: a step of another name never takes it."""
        job = job_149018586212()
        job["steps"][2]["name"] = "Initialize the cache"
        owned = fsl.step_owners(job, log_149018586212(), step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertEqual({fsl.AMBIGUOUS}, statuses(owned))

    def test_the_failure_given_to_the_wrong_step_places_nothing(self):
        job = job_149018586212()
        job["steps"][6]["conclusion"], job["steps"][7]["conclusion"] = "success", "failure"
        owned = fsl.step_owners(job, log_149018586212(), step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertEqual({fsl.AMBIGUOUS}, statuses(owned))

    def test_step_starts_reads_container_headers(self):
        texts = fsl.lines_of(log_149018586212(containers=2))
        heads = [texts[n] for n in fsl.step_starts(texts)]
        self.assertIn("##[group]Checking docker version", heads)
        self.assertEqual(1, sum(head.startswith("Stop and remove container:") for head in heads))
        self.assertNotIn("##[group]Starting job container", heads)


if __name__ == "__main__":
    unittest.main()
