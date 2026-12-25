#!/usr/bin/env python3
"""Deterministic replay tests for automatic failed-job reruns from sealed Nightly checkpoints."""
from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/nightly/sealed-checkpoint-rerun.py"
AUTO_RESUME_WF = ROOT / ".github/workflows/auto-resume-nightly-notarization.yml"

REPO = "manaflow-ai/cmux"
RUN_ID = "49699117993"
SHA = "1f9ce5f05e78821a42f6036ee0159c8f9e996cde"
OTHER_SHA = "b" * 40
ARTIFACT = f"nightly-sealed-arm64-{RUN_ID}-1"


def write_executable(path: Path, text: str) -> None:
    path.write_text(text, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def make_fake_gh(bin_dir: Path, state_file: Path, log_file: Path) -> None:
    script = f"""#!{sys.executable}
import json, pathlib, sys
state = json.loads(pathlib.Path({str(state_file)!r}).read_text(encoding="utf-8"))
log = pathlib.Path({str(log_file)!r})
args = sys.argv[1:]
with log.open("a", encoding="utf-8") as handle:
    handle.write(json.dumps(args) + "\\n")
if args[:1] == ["api"]:
    method = "GET"
    endpoint = None
    i = 1
    while i < len(args):
        if args[i] == "-X":
            method = args[i + 1]
            i += 2
        elif args[i] in ("--jq", "-q"):
            i += 2
        else:
            endpoint = args[i]
            i += 1
    key = f"{{method}} {{endpoint}}"
    if key in state.get("errors", {{}}):
        sys.stderr.write(state["errors"][key] + "\\n")
        sys.exit(1)
    if key in state.get("responses", {{}}):
        print(json.dumps(state["responses"][key]))
        sys.exit(0)
    sys.stderr.write(f"unexpected gh api call: {{key}}\\n")
    sys.exit(2)
sys.stderr.write(f"unexpected gh call: {{args}}\\n")
sys.exit(2)
"""
    write_executable(bin_dir / "gh", script)


def base_state(*, expired: bool = False, has_artifact: bool = True,
               one_conclusion: str = "failure", ref_sha: str = SHA,
               other_runs: list[dict] | None = None, run_overrides: dict | None = None) -> dict:
    artifacts = []
    if has_artifact:
        artifacts.append({"name": ARTIFACT, "expired": expired})
    run_obj = {
        "id": int(RUN_ID),
        "path": ".github/workflows/nightly.yml",
        "repository": {"full_name": REPO},
        "event": "push",
        "head_branch": "nightly-next",
        "head_sha": SHA,
        "run_attempt": 1,
        "status": "completed",
        "conclusion": "failure",
    }
    if run_overrides:
        run_obj.update(run_overrides)
    runs_list = [{"id": int(RUN_ID), "status": "completed", "conclusion": "failure"}]
    if other_runs:
        runs_list.extend(other_runs)
    return {
        "responses": {
            f"GET repos/{REPO}/actions/runs/{RUN_ID}": run_obj,
            f"GET repos/{REPO}/actions/runs/{RUN_ID}/artifacts?per_page=100": {"artifacts": artifacts},
            f"GET repos/{REPO}/actions/runs/{RUN_ID}/attempts/1/jobs?per_page=100": {
                "jobs": [{"name": "nightly-next-one", "status": "completed", "conclusion": one_conclusion}]
            },
            f"GET repos/{REPO}/git/ref/heads/nightly-next": {"object": {"sha": ref_sha}},
            f"GET repos/{REPO}/actions/workflows/nightly.yml/runs?branch=nightly-next&head_sha={SHA}&per_page=20": {
                "workflow_runs": runs_list
            },
            f"POST repos/{REPO}/actions/runs/{RUN_ID}/rerun-failed-jobs": {},
        },
        "errors": {},
    }


class SealedCheckpointRerunTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir()
        self.state_file = self.tmp / "state.json"
        self.log_file = self.tmp / "gh.log"
        make_fake_gh(self.bin_dir, self.state_file, self.log_file)
        self.output_file = self.tmp / "github_output"
        self.summary_file = self.tmp / "github_summary"

    def run_helper(self, argv: list[str], state: dict) -> tuple[subprocess.CompletedProcess[str], list[list[str]]]:
        self.state_file.write_text(json.dumps(state), encoding="utf-8")
        if self.log_file.exists():
            self.log_file.unlink()
        env = dict(
            os.environ,
            PATH=f"{self.bin_dir}:{os.environ['PATH']}",
            GITHUB_OUTPUT=str(self.output_file),
            GITHUB_STEP_SUMMARY=str(self.summary_file),
        )
        proc = subprocess.run(
            [sys.executable, str(HELPER), *argv],
            env=env,
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
            timeout=15,
        )
        calls = (
            [json.loads(line) for line in self.log_file.read_text(encoding="utf-8").splitlines() if line]
            if self.log_file.exists()
            else []
        )
        return proc, calls

    def rerun_args(self, *, attempt: str = "1", branch: str = "nightly-next", source_repo: str = REPO) -> list[str]:
        return [
            "rerun",
            "--repo", REPO,
            "--run-id", RUN_ID,
            "--attempt", attempt,
            "--sha", SHA,
            "--branch", branch,
            "--source-repo", source_repo,
        ]

    def test_step_115_failure_triggers_post_run_failed_job_rerun(self):
        proc, calls = self.run_helper(self.rerun_args(), base_state())
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn(
            ["api", "-X", "POST", f"repos/{REPO}/actions/runs/{RUN_ID}/rerun-failed-jobs"],
            calls,
        )
        self.assertIn("reran=true", self.output_file.read_text(encoding="utf-8").splitlines())
        self.assertIn(ARTIFACT, self.summary_file.read_text(encoding="utf-8"))

    def test_rerun_skips_when_invariants_do_not_hold(self):
        cases = [
            ("missing_artifact", base_state(has_artifact=False), {}),
            ("expired_artifact", base_state(expired=True), {}),
            ("one_job_succeeded", base_state(one_conclusion="success"), {}),
            ("head_moved", base_state(ref_sha=OTHER_SHA), {}),
            ("other_run_building", base_state(other_runs=[{"id": 999, "status": "in_progress", "conclusion": None}]), {}),
            ("other_run_succeeded", base_state(other_runs=[{"id": 999, "status": "completed", "conclusion": "success"}]), {}),
            ("wrong_workflow", base_state(run_overrides={"path": ".github/workflows/other.yml"}), {}),
            ("wrong_event", base_state(run_overrides={"event": "workflow_dispatch"}), {}),
            ("wrong_attempt_in_run", base_state(run_overrides={"run_attempt": 2}), {}),
            ("run_not_failed", base_state(run_overrides={"conclusion": "success"}), {}),
            ("wrong_branch_arg", base_state(), {"branch": "main"}),
            ("wrong_source_repo_arg", base_state(), {"source_repo": "fork/cmux"}),
            ("attempt_2_arg", base_state(), {"attempt": "2"}),
        ]
        for label, state, kwargs in cases:
            with self.subTest(label=label):
                if self.output_file.exists():
                    self.output_file.unlink()
                proc, calls = self.run_helper(self.rerun_args(**kwargs), state)
                self.assertEqual(proc.returncode, 0, f"{label}: {proc.stderr}")
                self.assertFalse(
                    any("rerun-failed-jobs" in " ".join(call) for call in calls),
                    f"{label}: must not call rerun-failed-jobs, got {calls}",
                )
                self.assertIn("reran=false", self.output_file.read_text(encoding="utf-8").splitlines())

    def test_auto_resume_workflow_job_wiring_and_least_privilege(self):
        doc = yaml.safe_load(AUTO_RESUME_WF.read_text(encoding="utf-8"))
        job = doc["jobs"]["rerun-sealed-nightly-next"]
        cond = " ".join(str(job["if"]).split())
        for expected in (
            "github.event_name == 'workflow_run'",
            "github.event.workflow_run.conclusion == 'failure'",
            "github.event.workflow_run.event == 'push'",
            "github.event.workflow_run.head_branch == 'nightly-next'",
            "github.event.workflow_run.run_attempt == 1",
            "github.event.workflow_run.head_repository.full_name == github.repository",
        ):
            self.assertIn(expected, cond)
        self.assertEqual(job["permissions"], {"actions": "write", "contents": "read"})
        self.assertNotIn("environment", job)
        checkout = job["steps"][0]
        self.assertTrue(checkout["uses"].startswith("actions/checkout@"))
        self.assertEqual(checkout["with"]["persist-credentials"], False)
        self.assertEqual(checkout["with"]["sparse-checkout"], "scripts/nightly")
        rerun_step = job["steps"][1]
        self.assertIn("scripts/nightly/sealed-checkpoint-rerun.py rerun", rerun_step["run"])


if __name__ == "__main__":
    unittest.main()
