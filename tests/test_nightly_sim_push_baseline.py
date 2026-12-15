#!/usr/bin/env python3
"""nightly-sim's base-diff gates judge a feat-cmux-next push against the commit before it, as they judge a pull request.

#75719 gave nightly-sim.yml a push trigger on feat-cmux-next. Its step-graph and RC dry run steps passed
--baseline-rev HEAD^1 only on pull_request, so every push run judged nightly.yml's whole history: four resume-unsafe
joins that predate it failed each push from 2026-12-13T17:40Z (run 49161298648). A push to the base is the merged
pull request; it fails on what that push adds, as the pull request did. A manual dispatch stays a full audit.

Runs each step's own bash with a python3 stub that records its argv, in a two-commit git repo.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly-sim.yml"
GATES = ("scripts/nightly-sim/stepgraph.py", "scripts/nightly-sim/rc_dry.py")


def step_running(script: str) -> dict:
    steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["simulate"]["steps"]
    hits = [s for s in steps if script in str(s.get("run") or "")]
    if len(hits) != 1:
        raise AssertionError(f"expected one nightly-sim step running {script}, found {len(hits)}")
    return hits[0]


def argv_of(script: str, event: str) -> str:
    step = step_running(script)
    with tempfile.TemporaryDirectory() as tmp:
        work, stub, temp = Path(tmp) / "repo", Path(tmp) / "bin", Path(tmp) / "runner-temp"
        for d in (work, stub, temp):
            d.mkdir()
        git = ["git", "-C", str(work), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run(git[:3] + ["init", "-q"], check=True)
        for n in (1, 2):
            subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", str(n)], check=True)
        record = Path(tmp) / "argv"
        (stub / "python3").write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{record}"\n')
        (stub / "curl").write_text('#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -o ] && : > "$2"; shift; done\n')
        for f in stub.iterdir():
            f.chmod(0o755)
        env = {**os.environ, "PATH": f"{stub}:{os.environ['PATH']}", "RUNNER_TEMP": str(temp),
               **{k: str(v).replace("${{ github.event_name }}", event) for k, v in (step.get("env") or {}).items()}}
        subprocess.run(["bash", "-e", "-c", step["run"]], cwd=work, env=env, check=True)
        return record.read_text()


class PushRunJudgesOnlyWhatThePushAdds(unittest.TestCase):
    def test_push_and_pull_request_compare_with_the_commit_before(self) -> None:
        for script in GATES:
            for event in ("pull_request", "push"):
                with self.subTest(script=script, event=event):
                    self.assertIn("--baseline-rev HEAD^1", argv_of(script, event))

    def test_a_manual_dispatch_is_a_full_audit(self) -> None:
        for script in GATES:
            with self.subTest(script=script):
                self.assertNotIn("--baseline-rev", argv_of(script, "workflow_dispatch"))


if __name__ == "__main__":
    unittest.main()
