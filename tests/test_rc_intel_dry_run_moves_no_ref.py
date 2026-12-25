#!/usr/bin/env python3
"""rc-intel-dry-run.yml moves no ref: it dispatches the RC dry run on feat-cmux-next with rc_dry=intel.

GitHub refuses to point a ref at the feat-cmux-next tip with any token that lacks the workflows scope (the tip changes
.github/workflows), and the App token must not get that scope. So the dispatch job pushes nothing and holds no
contents write. It dispatches cmux-tui artifacts on feat-cmux-next with rc_dry=intel, and nightly.yml follows the same
way. workflow_run carries no inputs, so build and verdict pick the dry run's runs by the title its rc_dry input
gives them. A run of any other feat-cmux-next build never dispatches anything and never fails this workflow, and it
waits in a concurrency group of its own.
"""
from __future__ import annotations

import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/rc-intel-dry-run.yml"


class RcIntelDryRunMovesNoRef(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.text = WORKFLOW.read_text(encoding="utf-8")
        cls.doc = yaml.safe_load(cls.text)
        cls.on = cls.doc.get("on", cls.doc.get(True))

    def run_text(self, job: str) -> str:
        """The job's run scripts, with a job-level literal BRANCH filled in for "$BRANCH"."""
        spec = self.doc["jobs"][job]
        body = "\n".join(str(s.get("run", "")) for s in spec.get("steps") or [])
        branch = str((spec.get("env") or {}).get("BRANCH", ""))
        return body if "${{" in branch or not branch else body.replace('"$BRANCH"', branch)

    def verdict(self, conclusion: str, jobs: str = "", *, unavailable: bool = False):
        step = next(s for s in self.doc["jobs"]["verdict"]["steps"] if "CONCLUSION" in s.get("env", {}))
        with tempfile.TemporaryDirectory() as directory:
            summary = Path(directory) / "summary"
            summary.touch()
            # Run only the verdict shell, with a fake jobs API and no inherited credentials.
            script = """gh() {
                echo "read jobs" >&2
                printf '%s' "$JOBS"
                return "$API_STATUS"
            }
            """ + step["run"]
            result = subprocess.run(
                ["bash", "-c", script],
                env={
                    "PATH": "/usr/bin:/bin",
                    "GITHUB_REPOSITORY": "example/repo",
                    "GITHUB_STEP_SUMMARY": str(summary),
                    "RUN_ID": "123",
                    "RUN_URL": "https://example.org/runs/123",
                    "HEAD_BRANCH": "feat-cmux-next",
                    "WORKFLOW_NAME": "RC Intel dry run",
                    "CONCLUSION": conclusion,
                    "JOBS": jobs,
                    "API_STATUS": "1" if unavailable else "0",
                },
                capture_output=True, text=True, check=False,
            )
            return result, summary.read_text(encoding="utf-8")

    def test_success_and_cancellation_need_no_jobs_api(self) -> None:
        for conclusion, status in (("success", 0), ("cancelled", 1)):
            with self.subTest(conclusion=conclusion):
                result, summary = self.verdict(conclusion, unavailable=True)
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertNotIn("read jobs", result.stderr)
                self.assertIn(conclusion, summary)
                if status:
                    self.assertIn("::error", result.stdout)

    def test_failed_jobs_read_keeps_the_source_failure_and_discards_partial_results(self) -> None:
        result, summary = self.verdict(
            "failure", "build / build mac\tfailure\nbuild-darwin-fallback / build mac\tsuccess\n",
            unavailable=True,
        )
        self.assertEqual(result.returncode, 1)
        for output in (result.stdout, summary):
            self.assertIn("https://example.org/runs/123", output)
            self.assertIn("failure", output)
        self.assertIn("::error", result.stdout)
        self.assertNotIn("recovered", result.stdout)

    def test_only_complete_fallback_recovery_can_clear_a_failure(self) -> None:
        jobs = "build / build mac\tfailure\nbuild-darwin-fallback / build mac\tsuccess\n"
        recovered, _ = self.verdict("failure", jobs)
        self.assertEqual(recovered.returncode, 0, recovered.stderr)
        failed, summary = self.verdict("failure", jobs + "daemon tests\tfailure\n")
        self.assertEqual(failed.returncode, 1)
        self.assertIn("daemon tests", summary)

    def test_dispatch_moves_no_ref(self) -> None:
        job = self.doc["jobs"]["dispatch"]
        self.assertNotEqual((job.get("permissions") or {}).get("contents"), "write")
        body = self.run_text("dispatch")
        self.assertNotRegex(body, r"git\b[^\n]*\bpush\b")
        self.assertNotRegex(body, r"git/refs")
        for step in job.get("steps") or []:
            self.assertNotEqual((step.get("with") or {}).get("permission-contents"), "write", step.get("name"))

    def test_dispatch_runs_cmux_tui_on_feat_cmux_next_with_the_input(self) -> None:
        body = self.run_text("dispatch")
        self.assertRegex(body, r"gh workflow run cmux-tui-artifacts\.yml[^\n]*--ref feat-cmux-next[^\n]*-f rc_dry=intel")

    def test_every_cmux_tui_dispatch_publishes_nothing(self) -> None:
        text = "\n".join(self.run_text(job) for job in self.doc["jobs"])
        dispatches = re.findall(r"^\s*gh workflow run cmux-tui-artifacts\.yml[^\n]*", text, re.M)
        self.assertTrue(dispatches)
        for line in dispatches:
            self.assertIn("-f no_publish=true", line)
        # A tip whose workflow does not know the input is refused before the dispatch.
        check = text.split("gh workflow run cmux-tui-artifacts.yml", 1)[0]
        self.assertIn('! knows "$sha" .github/workflows/cmux-tui-artifacts.yml "inputs.no_publish != true"', check)

    def test_build_dispatches_nightly_on_feat_cmux_next_with_the_input(self) -> None:
        body = self.run_text("build")
        self.assertRegex(body, r"gh workflow run nightly\.yml[^\n]*-f rc_dry=intel")

    def test_build_dispatches_nightly_even_when_the_branch_moved(self) -> None:
        # A busy feat-cmux-next always moves while cmux-tui builds; a "moved" skip never reached the Intel nightly.
        # nightly.yml builds the tip and takes or builds its cmux-tui tree itself (resolve-tree-pending.sh).
        body = self.run_text("build")
        before_dispatch = body.split("gh workflow run nightly.yml", 1)[0]
        self.assertNotRegex(before_dispatch, r"\bexit 0\b")
        self.assertNotIn("moved from", before_dispatch)

    def test_workflow_run_follows_feat_cmux_next_but_only_dry_run_titles(self) -> None:
        self.assertIn("feat-cmux-next", self.on["workflow_run"]["branches"])
        for job in ("build", "verdict"):
            cond = str(self.doc["jobs"][job]["if"])
            self.assertIn("display_title", cond, job)
        self.assertIn("display_title", str(self.doc["concurrency"]["group"]))

    def test_dry_completion_groups_preserve_source_run_and_attempt(self) -> None:
        concurrency = self.doc["concurrency"]
        group = str(concurrency["group"])
        self.assertIs(concurrency["cancel-in-progress"], False)
        self.assertIn(
            "(startsWith(github.event.workflow_run.head_branch, 'rc-dry/') || "
            "contains(github.event.workflow_run.display_title, 'RC Intel dry run')) && "
            "format('rc-intel-dry-run-{0}-dry-{1}-{2}', github.event.workflow_run.name, "
            "github.event.workflow_run.id, github.event.workflow_run.run_attempt) || "
            "format('rc-intel-dry-run-{0}-other', github.event.workflow_run.name)",
            group,
        )
        self.assertIn("inputs.sha != '' && format('rc-intel-dry-run-{0}', github.run_id)", group)
        self.assertTrue(group.endswith("|| 'rc-intel-dry-run' }}"))



if __name__ == "__main__":
    unittest.main()
