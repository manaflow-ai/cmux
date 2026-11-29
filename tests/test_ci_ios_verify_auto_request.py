"""cmux ios verify (auto)'s request step, run against a fake `gh`: a spent rate limit parks the head for
cmux-next-ios-verify-requeue.yml (an `ios-verify-parked-PR-SHA-none` key, no sleep on the runner); any other
dispatch it cannot start fails the job, so cmux/ios-fast never waits on a proof no run will post behind a green
request (#65473 at f875e016)."""

import os
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

import yaml

import importlib.util

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-ios-verify-auto.yml"
JOB = yaml.safe_load(WORKFLOW.read_text())["jobs"]["request"]
STEP = next(step for step in JOB["steps"] if step.get("name") == "Dispatch the verify run on feat-cmux-next")
PARK = next(step for step in JOB["steps"] if step.get("name") == "Park the head for cmux-next-ios-verify-requeue.yml")
_spec = importlib.util.spec_from_file_location(
    "ios_verify_requeue", Path(__file__).resolve().parents[1] / "scripts/ci/ios_verify_requeue.py")
REQUEUE = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(REQUEUE)

FAKE_GH = """#!/usr/bin/env bash
# `workflow run` reads its outcomes from $FAKE_DIR/dispatches (one per line: ok, ratelimit, other).
if [ "$1" = "workflow" ]; then
  n=$(cat "$FAKE_DIR/count" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$FAKE_DIR/count"
  case "$(sed -n "${n}p" "$FAKE_DIR/dispatches")" in
    ok) exit 0 ;;
    ratelimit) echo "HTTP 403: API rate limit exceeded for installation." >&2; exit 1 ;;
    *) echo "HTTP 422: Workflow does not have 'workflow_dispatch' trigger" >&2; exit 1 ;;
  esac
fi
if [ "$1" = "api" ]; then cat "$FAKE_DIR/reset"; exit 0; fi
exit 2
"""

FAKE_SLEEP = """#!/usr/bin/env bash
echo "$1" >> "$FAKE_DIR/slept"
"""


class IosVerifyAutoRequestTest(unittest.TestCase):
    def run_step(self, dispatches, reset_in=60):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            for name, body in (("gh", FAKE_GH), ("sleep", FAKE_SLEEP)):
                path = bin_dir / name
                path.write_text(body)
                path.chmod(path.stat().st_mode | stat.S_IXUSR)
            (tmp / "dispatches").write_text("\n".join(dispatches) + "\n")
            (tmp / "reset").write_text(str(int(time.time()) + reset_in) if reset_in is not None else "")
            summary = tmp / "summary.md"
            summary.write_text("")
            output = tmp / "output"
            output.write_text("")
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_DIR=str(tmp),
                       GITHUB_STEP_SUMMARY=str(summary), GITHUB_OUTPUT=str(output), RUNNER_TEMP=str(tmp),
                       REPO="manaflow-ai/cmux", PR="65473", SHA="f875e01622cc290358bd7fd772af709e183f2ab2")
            proc = subprocess.run(["bash", "-e", "-c", STEP["run"]], env=env, capture_output=True, text=True)
            slept = (tmp / "slept").read_text().split() if (tmp / "slept").exists() else []
            count = int((tmp / "count").read_text())
            self.output = output.read_text()
            return proc, summary.read_text(), slept, count

    def test_requested_first_try(self):
        proc, summary, slept, count = self.run_step(["ok"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("requested for #65473 at f875e01622cc", summary)
        self.assertEqual((slept, count), ([], 1))

    def test_rate_limit_parks_the_head_without_sleeping(self):
        proc, summary, slept, count = self.run_step(["ratelimit"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        key = "ios-verify-parked-65473-f875e01622cc290358bd7fd772af709e183f2ab2-none"
        self.assertIn(f"parked={key}", self.output)
        self.assertIn("parked", summary)
        self.assertEqual((slept, count), ([], 1))
        # The requeue reads that key as a head with no step yet, and dispatches it.
        self.assertEqual(REQUEUE.parse(key), (65473, "f875e01622cc290358bd7fd772af709e183f2ab2", []))

    def test_park_step_saves_the_key_the_requeue_lists(self):
        self.assertEqual(PARK["if"], "${{ steps.request.outputs.parked != '' }}")
        self.assertTrue(PARK["uses"].startswith("actions/cache/save@"))
        self.assertEqual(PARK["with"]["key"], "${{ steps.request.outputs.parked }}")
        self.assertTrue(PARK["with"]["key"].count("parked") and REQUEUE.PARKED_PREFIX == "ios-verify-parked-")

    def test_other_refusal_retries_three_times_then_fails(self):
        proc, summary, slept, count = self.run_step(["other", "other", "other"])
        self.assertEqual(proc.returncode, 1)
        self.assertIn("dispatch refused 3 times", proc.stdout)
        self.assertEqual((slept, count, summary), (["10", "20", "30"], 3, ""))

    def test_job_no_longer_waits_on_the_runner(self):
        self.assertNotIn("IOS_VERIFY_RESET_WAIT_S", STEP.get("env", {}))
        self.assertNotIn("rate_limit", STEP["run"])
        self.assertLessEqual(JOB["timeout-minutes"], 5)

if __name__ == "__main__":
    unittest.main()
