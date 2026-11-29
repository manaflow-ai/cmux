"""The degenerate lab runs its nightly matrix once a UTC day: a refused runs read is not a "no".

Run 46240936015 (08:05Z 2026-11-29) got "API rate limit exceeded" on its own runs list, planned the
lab anyway and ran the whole matrix a third time that day. The step now reads once
(no retry loop on the shared GITHUB_TOKEN budget) and, before FAIL_OPEN_FROM_HOUR, skips the lab
when a read is refused.
"""

from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-degenerate-lab.yml"


def step() -> dict:
    doc = yaml.safe_load(WORKFLOW.read_text())
    for s in doc["jobs"]["plan"]["steps"]:
        if s.get("id") == "done-api":
            return s
    raise AssertionError("no done-api step in the plan job")


def run(gh: str, hour: int) -> tuple[str, str]:
    """Runs the step's script with a fake gh, sleep and date; its output and GITHUB_OUTPUT."""
    s = step()
    with tempfile.TemporaryDirectory() as d:
        bin_dir = Path(d) / "bin"
        bin_dir.mkdir()
        for name, body in {
            "gh": gh,
            "sleep": "exit 0",
            "date": f'case "$*" in *%-H*) echo {hour};; *) echo 2026-11-29;; esac',
        }.items():
            f = bin_dir / name
            f.write_text("#!/bin/bash\n" + body + "\n")
            f.chmod(f.stat().st_mode | stat.S_IEXEC)
        out = Path(d) / "out"
        out.write_text("")
        env = {
            **os.environ,
            **{k: str(v) for k, v in s.get("env", {}).items() if not str(v).startswith("${{")},
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "GITHUB_OUTPUT": str(out),
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "GITHUB_REF_NAME": "nightly-next",
            "GITHUB_RUN_ID": "9",
        }
        p = subprocess.run(["bash", "-c", s["run"]], env=env, capture_output=True, text=True, timeout=30)
        assert p.returncode == 0, p.stderr
        return p.stdout, out.read_text()


REFUSE = 'echo "gh: API rate limit exceeded for installation" >&2; exit 1'


class DegenerateLabOnceADay(unittest.TestCase):
    def test_a_refused_runs_list_skips_the_lab_before_the_evening(self) -> None:
        stdout, out = run(REFUSE, hour=8)
        self.assertIn("hit=true", out)
        self.assertIn("next push", stdout)

    def test_a_refused_runs_list_plans_the_lab_in_the_evening(self) -> None:
        stdout, out = run(REFUSE, hour=19)
        self.assertNotIn("hit=true", out)
        self.assertIn("planning the lab", stdout)

    def test_a_refused_read_is_tried_once(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            calls = Path(d) / "calls"
            run(f'echo x >> {calls}; exit 1', hour=8)
            self.assertEqual(len(calls.read_text().split()), 1)

    def test_a_marked_run_skips_the_lab(self) -> None:
        gh = 'case "$*" in *workflows/*) echo 41;; *runs/41/jobs*) echo success;; esac'
        stdout, out = run(gh, hour=8)
        self.assertIn("hit=true", out)
        self.assertIn("already marked", stdout)

    def test_no_marked_run_plans_the_lab(self) -> None:
        gh = 'case "$*" in *workflows/*) echo 41;; *runs/41/jobs*) echo skipped;; esac'
        stdout, out = run(gh, hour=8)
        self.assertNotIn("hit=true", out)
        self.assertIn("planning the lab", stdout)

    def test_an_unread_runs_jobs_list_skips_the_lab_before_the_evening(self) -> None:
        gh = 'case "$*" in *workflows/*) echo 41;; *) exit 1;; esac'
        _, out = run(gh, hour=8)
        self.assertIn("hit=true", out)


if __name__ == "__main__":
    unittest.main()
