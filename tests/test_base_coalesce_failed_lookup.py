#!/usr/bin/env python3
"""base-coalesce's failed-run lookup reads the window's runs once, and stops reading jobs once the window holds.

Every feat-cmux-next push runs a coalesce job in each of about 17 base-coalesce callers, and a push inside a taken
window with no failed marker falls back to the REST lookup in "Did this window's run fail?". That lookup read the
window's runs once per state (in_progress, failure, timed_out, cancelled): four GITHUB_TOKEN calls a push a caller,
the largest spender of the repository's 5,000-call hour on 2026-12-11, which ran dry about 33 minutes in and failed
other checks with 403 until it reset. One unfiltered read of the window, filtered with jq, gives the same runs.
This test runs the step under bash with a `gh` stand-in that answers from fixtures through the real jq.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
COALESCE = ROOT / ".github" / "workflows" / "base-coalesce.yml"
STEP = "Did this window's run fail?"
OWN = 48722488393


def run(id_: int, started: str, status: str, conclusion: str | None) -> dict:
    return {"id": id_, "run_started_at": started, "status": status, "conclusion": conclusion}


def job(runner: str, conclusion: str | None) -> dict:
    return {"runner_name": runner, "conclusion": conclusion}


# The window's push runs, newest first as the API lists them, and each run's jobs.
RUNS = [
    run(OWN, "2026-12-11T05:52:00Z", "in_progress", None),  # this run: never its own retry
    run(106, "2026-12-11T05:51:00Z", "queued", None),  # not started: not a failed run
    run(105, "2026-12-11T05:50:00Z", "completed", "success"),
    run(104, "2026-12-11T05:47:00Z", "completed", "cancelled"),  # superseded before a runner took a job
    run(103, "2026-12-11T05:45:00Z", "in_progress", None),  # a job already failed, others still running
    run(102, "2026-12-11T05:40:00Z", "completed", "failure"),
    run(101, "2026-12-11T05:35:00Z", "completed", "timed_out"),
    run(100, "2026-12-11T05:31:00Z", "completed", "failure"),
]
JOBS = {
    104: [job("", "cancelled")],
    103: [job("w2a-0015", "failure"), job("", None)],
    102: [job("w2a-0003", "success"), job("w2a-0007", "failure")],
    101: [job("w2a-0011", "timed_out")],
    100: [job("w2a-0002", "failure")],
}

# Answers `gh api ROUTE --jq FILTER` from the fixtures with the real jq, and logs each route it was asked.
FAKE_GH = textwrap.dedent("""\
    #!/usr/bin/env python3
    import json, os, re, subprocess, sys
    args = sys.argv[1:]
    assert args[0] == "api", args
    route, jq = args[1], args[args.index("--jq") + 1]
    with open(os.environ["GH_LOG"], "a") as log:
        log.write(route + "\\n")
    fixtures = json.load(open(os.environ["GH_FIXTURES"]))
    if "/actions/workflows/" in route:
        # The API's status= matches a run's status or its conclusion.
        want = re.search(r"[?&]status=([a-z_]+)", route)
        runs = [r for r in fixtures["runs"] if not want or want.group(1) in (r["status"], r["conclusion"])]
        doc = {"workflow_runs": runs}
    else:
        doc = {"jobs": fixtures["jobs"].get(re.search(r"/actions/runs/([0-9]+)/jobs", route).group(1), [])}
    sys.stdout.write(subprocess.run(["jq", "-r", jq], input=json.dumps(doc), text=True, check=True,
                                    capture_output=True).stdout)
""")


def step_script() -> str:
    for s in yaml.safe_load(COALESCE.read_text())["jobs"]["coalesce"]["steps"]:
        if s.get("name") == STEP:
            return s["run"]
    raise AssertionError(f"base-coalesce.yml's coalesce job has no step {STEP!r}")


def lookup(retries: str) -> tuple[dict[str, str], list[str], str]:
    with tempfile.TemporaryDirectory() as tmp:
        bin_dir = Path(tmp, "bin")
        bin_dir.mkdir()
        gh = bin_dir / "gh"
        gh.write_text(FAKE_GH.replace("/usr/bin/env python3", sys.executable, 1))
        gh.chmod(0o755)
        # coreutils `timeout` is not on every developer Mac; the step's bound does not matter here.
        stand_in = bin_dir / "timeout"
        stand_in.write_text('#!/bin/sh\nshift\nexec "$@"\n')
        stand_in.chmod(0o755)
        fixtures = Path(tmp, "fixtures.json")
        fixtures.write_text(json.dumps({"runs": RUNS, "jobs": {str(k): v for k, v in JOBS.items()}}))
        out, log = Path(tmp, "out"), Path(tmp, "gh.log")
        out.touch()
        log.touch()
        env = {
            "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}", "GITHUB_OUTPUT": str(out),
            "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": str(OWN), "RETRIES": retries,
            "START": "2026-12-11T05:30:00Z", "WINDOW": "29949330", "MARKER": "", "GH_TOKEN": "",
            "WORKFLOW_REF": "manaflow-ai/cmux/.github/workflows/cmux-next-tip-compile.yml@refs/heads/feat-cmux-next",
            "GH_LOG": str(log), "GH_FIXTURES": str(fixtures),
        }
        done = subprocess.run(["bash", "-c", step_script()], cwd=tmp, env=env, capture_output=True, text=True)
        if done.returncode != 0:
            raise AssertionError(f"the step failed ({done.returncode}): {done.stderr}")
        got = dict(line.split("=", 1) for line in out.read_text().splitlines() if "=" in line)
        return got, log.read_text().splitlines(), done.stdout


@unittest.skipIf(shutil.which("jq") is None, "jq is not on PATH")
class FailedLookup(unittest.TestCase):
    def test_reads_the_window_once(self) -> None:
        _, asked, _ = lookup("3")
        window_reads = [route for route in asked if "/actions/workflows/" in route]
        self.assertEqual(len(window_reads), 1, f"one read of the window's runs, not one per state: {window_reads}")
        self.assertIn("/actions/workflows/cmux-next-tip-compile.yml/runs?", window_reads[0])
        self.assertNotIn("status=", window_reads[0], "the states are filtered from one read, not asked for one by one")
        self.assertIn("created=%3E%3D2026-12-11T05:30:00Z", window_reads[0])
        self.assertIn("per_page=100", window_reads[0])

    def test_same_failed_runs_as_the_per_state_reads(self) -> None:
        got, asked, said = lookup("4")
        # The newest run with a job a runner took that failed is 103 (still in progress); 104 never started a job,
        # 105 passed, 106 is queued, and this run is never its own retry. 103, 102, 101 and 100 are four failed
        # runs, within a budget of four.
        self.assertEqual(got.get("retry"), "103")
        self.assertEqual(got.get("round"), "4")
        self.assertIn("run 103 of this window failed", said)
        job_reads = [route.split("/actions/runs/")[1].split("/")[0] for route in asked if "/jobs" in route]
        self.assertEqual(job_reads, ["104", "103", "102", "101", "100"], "newest first, only failing or running runs")

    def test_stops_reading_jobs_once_the_window_holds(self) -> None:
        got, asked, said = lookup("1")
        self.assertNotIn("retry", got, "two failed runs past a budget of one: the window holds")
        self.assertIn("the window holds", said)
        job_reads = [route for route in asked if "/jobs" in route]
        # 104 (never started), 103 (failed: 1), 102 (failed: 2 > 1, stop); 101 and 100 are never read.
        self.assertEqual(len(job_reads), 3, f"no jobs read past the run that settles it: {job_reads}")


if __name__ == "__main__":
    unittest.main()
