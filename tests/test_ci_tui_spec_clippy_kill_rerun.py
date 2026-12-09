"""cmux-tui-spec's clippy step reruns at -j1 after a memory kill instead of going red with no lint.

Post-merge run 46553659118 (job 142323784634, 01Z 2026-12-01): at -j2 under the 10 GiB-a-job cap the kernel SIGKILLed
clippy-driver on `acpmux (lib test)`; the step went red with only warnings. cmux-next-fast-gates.yml already reran at -j1.
This runs the step's own shell body against a stub checker.
"""
from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import textwrap
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-spec.yml"

STUB = textwrap.dedent("""\
    import os, sys
    with open(os.environ["CALLS"], "a") as f:
        f.write(os.environ.get("CARGO_BUILD_JOBS", "") + " keep=" + os.environ.get("CMUX_CLIPPY_SEED_MARKER_KEEP", "") + "\\n")
    mode = os.environ["STUB_MODE"]
    jobs = os.environ.get("CARGO_BUILD_JOBS", "")
    if mode == "kill_every_pass" or (mode == "kill" and jobs != "1"):
        print("error: the compiler was killed (SIGKILL) while building acpmux (lib test). Rerun the job")
        sys.exit(1)
    if mode == "lint":
        print("error: a real clippy error")
        sys.exit(1)
    sys.exit(0)
""")


def clippy_step() -> dict:
    jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]
    for job in jobs.values():
        for step in job.get("steps", []):
            if step.get("id") == "clippy" and "cmux-tui-clippy-changed.py" in step.get("run", ""):
                return step
    raise AssertionError("no clippy step in cmux-tui-spec.yml")


class ClippyKillRerun(unittest.TestCase):
    def run_step(self, mode: str, jobs: str | None):
        tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-r", "--", str(tmp)]))
        (tmp / "cmux-tui-clippy-changed.py").write_text(STUB)
        seed = tmp / "seed"
        seed.mkdir()
        (seed / ".cmux-clippy-workspace-seed").write_text("seed\n")
        calls = tmp / "calls"
        env = {
            "PATH": os.environ["PATH"], "RUNNER_TEMP": str(tmp), "GITHUB_WORKSPACE": str(tmp),
            "GITHUB_STEP_SUMMARY": str(tmp / "summary"), "BASE_SHA": "0" * 40, "AUTOFIXED_OK": "",
            "CMUX_CLIPPY_BASE_RED_FILE": str(tmp / "base-red"), "CLIPPY_SEED_DIR": str(seed),
            "CALLS": str(calls), "STUB_MODE": mode,
        }
        if jobs is not None:
            env["CARGO_BUILD_JOBS"] = jobs
        proc = subprocess.run(["bash", "-e", "-c", clippy_step()["run"]], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        lines = calls.read_text().splitlines() if calls.exists() else []
        return proc.returncode, lines, (seed / ".cmux-clippy-workspace-seed").exists()

    def test_a_kill_reruns_at_j1_and_passes(self):
        rc, calls, marker = self.run_step("kill", "2")
        self.assertEqual(rc, 0)
        self.assertEqual(calls, ["2 keep=1", "1 keep=1"])
        self.assertFalse(marker, "the step drops the seed marker after both passes")

    def test_a_kill_with_no_cap_reruns_too(self):
        rc, calls, _ = self.run_step("kill", None)
        self.assertEqual((rc, calls), (0, [" keep=1", "1 keep=1"]))

    def test_a_real_error_is_red_with_no_rerun(self):
        rc, calls, _ = self.run_step("lint", "2")
        self.assertEqual((rc, calls), (1, ["2 keep=1"]))

    def test_a_kill_already_at_j1_stays_red(self):
        rc, calls, _ = self.run_step("kill_every_pass", "1")
        self.assertEqual((rc, calls), (1, ["1 keep=1"]))

    def test_a_kill_in_the_j1_pass_too_stays_red(self):
        rc, calls, _ = self.run_step("kill_every_pass", "2")
        self.assertEqual((rc, calls), (1, ["2 keep=1", "1 keep=1"]))

    def test_green_runs_once(self):
        rc, calls, marker = self.run_step("ok", "2")
        self.assertEqual((rc, calls, marker), (0, ["2 keep=1"], False))


if __name__ == "__main__":
    unittest.main()
