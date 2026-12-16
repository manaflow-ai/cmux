#!/usr/bin/env python3
"""Deterministic replay tests for suppressing full workflow_dispatch rebuilds when a sealed DMG checkpoint exists."""
from __future__ import annotations

import base64
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/ci/nightly_sealed_checkpoint_suppress.py"
RETRY_SCRIPT = ROOT / "scripts/ci/nightly-steps/retry-ask-push-group.sh"

REPO = "manaflow-ai/cmux"
RUN_ID = "49699117993"
SHA = "1f9ce5f05e78821a42f6036ee0159c8f9e996cde"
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
if args[:2] == ["workflow", "run"]:
    sys.exit(0)
if args[:1] == ["api"]:
    endpoint = args[-1]
    key = f"GET {{endpoint}}"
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


def base_state(*, has_artifact: bool = True, expired: bool = False, main_has_job: bool = True) -> dict:
    artifacts = [{"name": ARTIFACT, "expired": expired}] if has_artifact else []
    wf_content = "jobs:\n  rerun-sealed-nightly-next:\n" if main_has_job else "jobs:\n  preflight:\n"
    return {
        "responses": {
            f"GET repos/{REPO}/actions/runs/{RUN_ID}/artifacts?per_page=100": {"artifacts": artifacts},
            f"GET repos/{REPO}/contents/.github/workflows/auto-resume-nightly-notarization.yml?ref=main": {
                "content": base64.b64encode(wf_content.encode("utf-8")).decode("ascii")
            },
        },
        "errors": {},
    }


class SealedCheckpointSuppressTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir()
        self.state_file = self.tmp / "state.json"
        self.log_file = self.tmp / "gh.log"
        make_fake_gh(self.bin_dir, self.state_file, self.log_file)
        write_executable(
            self.bin_dir / "git",
            f"#!/bin/sh\nprintf '%s\\trefs/heads/nightly-next\\n' {SHA}\n",
        )
        ci_dir = self.tmp / "scripts/ci"
        self.steps_dir = ci_dir / "nightly-steps"
        self.steps_dir.mkdir(parents=True)
        (self.steps_dir / "retry-ask-push-group.sh").write_text(RETRY_SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")
        (ci_dir / "nightly_sealed_checkpoint_suppress.py").write_text(HELPER.read_text(encoding="utf-8"), encoding="utf-8")
        write_executable(ci_dir / "timeout.sh", "#!/bin/sh\nshift\nexec \"$@\"\n")
        write_executable(ci_dir / "nightly_next_same_sha_run.py", "#!/usr/bin/env python3\nraise SystemExit(1)\n")
        write_executable(ci_dir / "nightly_next_retry_guard.py", "#!/usr/bin/env python3\nraise SystemExit(1)\n")

    def run_retry_script(self, state: dict, *, event: str = "push", attempt: str = "1") -> tuple[subprocess.CompletedProcess[str], list[list[str]]]:
        self.state_file.write_text(json.dumps(state), encoding="utf-8")
        if self.log_file.exists():
            self.log_file.unlink()
        env = dict(
            os.environ,
            PATH=f"{self.bin_dir}:{os.environ['PATH']}",
            GITHUB_REPOSITORY=REPO,
            GITHUB_EVENT_NAME=event,
            SHA=SHA,
            RUN_ID=RUN_ID,
            RUN_ATTEMPT=attempt,
            RETRY="0",
            RETRY_BACKOFF_SECONDS="0",
        )
        proc = subprocess.run(
            ["bash", str(self.steps_dir / "retry-ask-push-group.sh")],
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

    def test_suppresses_workflow_dispatch_when_checkpoint_and_main_rerun_exist(self):
        proc, calls = self.run_retry_script(base_state(), event="push", attempt="1")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("suppressing full workflow_dispatch rebuild", proc.stdout)
        self.assertFalse(any(call[:2] == ["workflow", "run"] for call in calls))

    def test_falls_back_to_workflow_dispatch_when_not_suppressible(self):
        cases = [
            ("missing_artifact", base_state(has_artifact=False), "push", "1"),
            ("expired_artifact", base_state(expired=True), "push", "1"),
            ("main_lacks_rerun_job", base_state(main_has_job=False), "push", "1"),
            ("non_push_event", base_state(), "workflow_dispatch", "1"),
            ("second_attempt", base_state(), "push", "2"),
        ]
        for label, state, event, attempt in cases:
            with self.subTest(label=label):
                proc, calls = self.run_retry_script(state, event=event, attempt=attempt)
                self.assertEqual(proc.returncode, 0, f"{label}: {proc.stderr}")
                self.assertTrue(
                    any(call[:3] == ["workflow", "run", "nightly.yml"] for call in calls),
                    f"{label}: expected fallback workflow_dispatch, got {calls}",
                )

    def test_fails_open_on_api_error(self):
        state = base_state()
        state["errors"][f"GET repos/{REPO}/actions/runs/{RUN_ID}/artifacts?per_page=100"] = "HTTP 502"
        proc, calls = self.run_retry_script(state, event="push", attempt="1")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(any(call[:3] == ["workflow", "run", "nightly.yml"] for call in calls))


if __name__ == "__main__":
    unittest.main()
