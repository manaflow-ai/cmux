#!/usr/bin/env python3
"""Unit tests for detached step supersede/close cancellation in cmux-next-split-table.yml
and draft PR filtering in cmux-next-scale-fixture.yml.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SPLIT_WF = ROOT / ".github/workflows/cmux-next-split-table.yml"
SCALE_WF = ROOT / ".github/workflows/cmux-next-scale-fixture.yml"


def extract_measure_script() -> str:
    import yaml  # noqa: PLC0415

    doc = yaml.safe_load(SPLIT_WF.read_text(encoding="utf-8"))
    for step in doc["jobs"]["measure-fleet"]["steps"]:
        if step.get("id") == "measure":
            return step["run"]
    raise AssertionError("measure step not found")


class SplitTableSupersedeTests(unittest.TestCase):
    DETACHING = (
        'if [ "$1" = run ] && [ "$2" = --help ]; then echo "--detach --build-first"; exit 0; fi\n'
        'if [ "$1" = run ]; then echo "$*" > "$ARGS_FILE"; echo "step 111111111111111111111111 (split) detached; check run"; exit 0; fi\n'
    )

    def _run_step(self, client_body: str, **extra: str) -> tuple[subprocess.CompletedProcess, str]:
        script = extract_measure_script()
        with tempfile.TemporaryDirectory() as d:
            client = Path(d, "cmux-ci")
            client.write_text("#!/usr/bin/env bash\n" + client_body, encoding="utf-8")
            client.chmod(0o755)
            summary = Path(d, "summary")
            output = Path(d, "output")
            env = dict(
                os.environ,
                CMUX_CI_CLIENT=str(client),
                RUNNER_TEMP=d,
                RUNNER_NAME="test-runner",
                GITHUB_REPOSITORY="manaflow-ai/cmux",
                GITHUB_RUN_ID="42",
                GITHUB_RUN_ATTEMPT="1",
                GITHUB_STEP_SUMMARY=str(summary),
                GITHUB_OUTPUT=str(output),
                SHA="a" * 40,
                DETACH="1",
                REPORT_CHECK="cmux-next split table (report-only)",
                CONTROLLER="",
                LOCAL_CLIENT_ONLY="1",
                MEASURE_CONFIG="bench",
                QUEUE_WAIT_S="1200",
                **extra,
            )
            proc = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, check=False)
            return proc, summary.read_text(encoding="utf-8") if summary.exists() else ""

    def _make_client(self, d: str) -> tuple[str, Path]:
        log = Path(d, "cancels")
        rows = [
            {"id": "a" * 24, "step_key": "split-table-pr7-" + "b" * 40 + "-1-1"},
            {"id": "1" * 24, "step_key": "gha-ci-52421918311-1-split-table-pr7-" + "b" * 40 + "-52421918311-1"},
            {"id": "c" * 24, "step_key": "split-table-" + "e" * 40 + "-5-1"},
            {"id": "d" * 24, "step_key": "split-table-pr8-" + "b" * 40 + "-1-1"},
            {"id": "2" * 24, "step_key": "gha-ci-52421918311-1-split-table-pr8-" + "b" * 40 + "-52421918311-1"},
            {"id": "f" * 24, "step_key": "split-table-pr7-" + "a" * 40 + "-2-1"},
            {"id": "3" * 24, "step_key": "gha-ci-52421918312-1-split-table-pr7-" + "a" * 40 + "-52421918312-1"},
        ]
        body = (
            f"if [ \"$1\" = history ]; then echo '{json.dumps(rows)}'; exit 0; fi\n"
            f'if [ "$1" = cancel ]; then echo "$2" >> "{log}"; exit 0; fi\n'
            + self.DETACHING
        )
        return body, log

    def test_push_cancels_older_heads_of_this_pr_only_and_keys_by_pr(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            body, log = self._make_client(d)
            args_file = Path(d, "args")
            proc, summary = self._run_step(
                body,
                PR_NUMBER="7",
                EVENT_BEFORE="e" * 40,
                PR_ACTION="synchronize",
                ARGS_FILE=str(args_file),
            )
            cancelled = log.read_text(encoding="utf-8").split() if log.exists() else []
            sent = args_file.read_text(encoding="utf-8")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(sorted(cancelled), ["1" * 24, "a" * 24, "c" * 24])
        self.assertIn("cancelled 3 queued step(s)", summary)
        self.assertIn("--key split-table-pr7-" + "a" * 40, sent)

    def test_close_cancels_all_queued_steps_for_pr_and_submits_nothing(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            body, log = self._make_client(d)
            args_file = Path(d, "args")
            proc, summary = self._run_step(
                body,
                PR_NUMBER="7",
                PR_ACTION="closed",
                ARGS_FILE=str(args_file),
            )
            cancelled = log.read_text(encoding="utf-8").split() if log.exists() else []
            submitted = args_file.exists()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(sorted(cancelled), ["1" * 24, "3" * 24, "a" * 24, "f" * 24])
        self.assertFalse(submitted)
        self.assertIn("PR #7 closed", summary)

    def test_dispatch_without_pr_cancels_nothing_and_uses_legacy_key_prefix(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            body, log = self._make_client(d)
            args_file = Path(d, "args")
            proc, _ = self._run_step(
                body,
                PR_NUMBER="",
                EVENT_BEFORE="",
                PR_ACTION="",
                ARGS_FILE=str(args_file),
            )
            sent = args_file.read_text(encoding="utf-8")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertFalse(log.exists())
        self.assertIn("--key split-table-" + "a" * 40, sent)

    def test_scale_fixture_skips_draft_prs_except_on_close(self) -> None:
        sf = SCALE_WF.read_text(encoding="utf-8")
        self.assertIn("types: [opened, synchronize, reopened, ready_for_review, closed]", sf)
        self.assertIn("(!github.event.pull_request.draft || github.event.action == 'closed')", sf)

    def test_split_table_queries_measure_label_and_scale_fixture_cancels_gha_prefixed_keys(self) -> None:
        st = SPLIT_WF.read_text(encoding="utf-8")
        self.assertIn("--state queued --label measure", st)
        import yaml  # noqa: PLC0415

        doc = yaml.safe_load(SCALE_WF.read_text(encoding="utf-8"))
        sf_script = next(
            step["run"] for step in doc["jobs"]["measure-fleet"]["steps"]
            if step.get("name") == "Scale fixture on a fleet GUI Mac"
        )
        with tempfile.TemporaryDirectory() as d:
            log = Path(d, "cancels")
            rows = [
                {"id": "1" * 24, "step_key": "gha-ci-52421918352-1-scale-fixture-pr7-" + "b" * 40 + "-52421918352-1"},
                {"id": "2" * 24, "step_key": "gha-ci-52421918353-1-scale-fixture-pr8-" + "b" * 40 + "-52421918353-1"},
                {"id": "3" * 24, "step_key": "gha-ci-52421918354-1-scale-fixture-pr7-" + "a" * 40 + "-52421918354-1"},
            ]
            client = Path(d, "cmux-ci")
            client.write_text(
                "#!/usr/bin/env bash\n"
                f"if [ \"$1\" = history ]; then echo '{json.dumps(rows)}'; exit 0; fi\n"
                f"if [ \"$1\" = cancel ]; then echo \"$2\" >> \"{log}\"; exit 0; fi\n"
                + self.DETACHING,
                encoding="utf-8",
            )
            client.chmod(0o755)
            summary = Path(d, "summary")
            env = dict(
                os.environ,
                CMUX_CI_CLIENT=str(client),
                RUNNER_TEMP=d,
                RUNNER_NAME="test-runner",
                GITHUB_REPOSITORY="manaflow-ai/cmux",
                GITHUB_RUN_ID="42",
                GITHUB_RUN_ATTEMPT="1",
                GITHUB_STEP_SUMMARY=str(summary),
                SHA="a" * 40,
                PR_NUMBER="7",
                PR_ACTION="closed",
                WORKSPACES="1100",
                SUPERSEDE="1",
            )
            proc = subprocess.run(["bash", "-c", sf_script], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            cancelled = log.read_text(encoding="utf-8").split() if log.exists() else []
            self.assertEqual(sorted(cancelled), ["1" * 24, "3" * 24])


    def test_baseline_lookup_strips_gha_ci_prefix_from_step_key(self) -> None:
        wf_text = SPLIT_WF.read_text(encoding="utf-8")
        self.assertIn(
            r're.sub(r"^gha-ci-\d+-\d+-", "", str(j.get("step_key") or "")).startswith(f"split-scale-nightly-{sha[:12]}")',
            wf_text,
        )
        sha = "a" * 40
        for step_key in (
            f"split-scale-nightly-{sha[:12]}-1",
            f"gha-ci-52421918311-1-split-scale-nightly-{sha[:12]}-1",
        ):
            normalized = re.sub(r"^gha-ci-\d+-\d+-", "", step_key)
            self.assertTrue(normalized.startswith(f"split-scale-nightly-{sha[:12]}"), step_key)


if __name__ == "__main__":
    unittest.main()
