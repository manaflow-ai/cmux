"""cmux ios verify (auto)'s request step, run against a fake `gh`: a spent pool on one token tries the next
token's at once; every pool spent waits for the soonest reset (bounded by a whole hourly window) and dispatches
once more; a dispatch it cannot start fails the job, so
cmux/ios-fast never waits on a proof no run will post behind a green request (#65473 at f875e016)."""

import os
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

import yaml

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-ios-verify-auto.yml"
JOB = yaml.safe_load(WORKFLOW.read_text())["jobs"]["request"]
STEP = next(step for step in JOB["steps"] if step.get("name") == "Dispatch the verify run on feat-cmux-next")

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
    def run_step(self, dispatches, reset_in=60, tokens="ghs_github_token", park_after="999999"):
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
            out = tmp / "output"
            out.write_text("")
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_DIR=str(tmp),
                       GITHUB_STEP_SUMMARY=str(summary), REPO="manaflow-ai/cmux", PR="65473",
                       SHA="f875e01622cc290358bd7fd772af709e183f2ab2", TOKENS=tokens,
                       IOS_VERIFY_RESET_WAIT_S=STEP["env"]["IOS_VERIFY_RESET_WAIT_S"],
                       IOS_VERIFY_PARK_AFTER_S=park_after, GITHUB_OUTPUT=str(out), RUNNER_TEMP=str(tmp))
            proc = subprocess.run(["bash", "-e", "-c", STEP["run"]], env=env, capture_output=True, text=True)
            slept = (tmp / "slept").read_text().split() if (tmp / "slept").exists() else []
            count = int((tmp / "count").read_text())
            self.output = out.read_text()
            self.parked_file = (tmp / "ios-verify-parked").exists()
            return proc, summary.read_text(), slept, count

    def test_requested_first_try(self):
        proc, summary, slept, count = self.run_step(["ok"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("requested for #65473 at f875e01622cc", summary)
        self.assertEqual((slept, count), ([], 1))

    def test_rate_limit_waits_for_reset_then_requests(self):
        proc, summary, slept, count = self.run_step(["ratelimit", "ok"], reset_in=60)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("requested for #65473", summary)
        self.assertEqual(count, 2)
        self.assertTrue(55 <= int(slept[0]) <= 66, slept)

    def test_rate_limit_past_bound_fails_the_job(self):
        proc, summary, slept, count = self.run_step(["ratelimit"], reset_in=4000)
        self.assertEqual(proc.returncode, 1)
        self.assertIn("::error", proc.stdout)
        self.assertIn("past the 3660s bound", proc.stdout)
        self.assertEqual((slept, count, summary), ([], 1, ""))

    def test_a_reset_most_of_an_hour_away_waits_instead_of_failing(self):
        # #65985 at 9285c3b1 (run 46206389886): the GITHUB_TOKEN pool reset 3560 s away; the 1500 s bound went red.
        proc, summary, slept, count = self.run_step(["ratelimit", "ok"], reset_in=3560)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("requested for #65473", summary)
        self.assertTrue(3555 <= int(slept[0]) <= 3566, slept)

    def test_a_spent_github_token_pool_tries_the_app_at_once(self):
        proc, summary, slept, count = self.run_step(["ratelimit", "ok"], tokens="ghs_github_token ghs_app")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("requested for #65473", summary)
        self.assertEqual((slept, count), ([], 2))

    def test_both_pools_spent_wait_once_then_dispatch(self):
        proc, summary, slept, count = self.run_step(["ratelimit", "ratelimit", "ok"], tokens="ghs_github_token ghs_app")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual((len(slept), count), (1, 3))

    def test_github_token_and_app_spent_fall_through_to_the_ci_pool_at_once(self):
        proc, summary, slept, count = self.run_step(["ratelimit", "ratelimit", "ok"],
                                                    tokens="ghs_github_token ghs_app ghs_pool_1 ghs_pool_2")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("requested for #65473", summary)
        self.assertEqual((slept, count), ([], 3))

    def test_a_pool_token_that_cannot_dispatch_is_skipped(self):
        proc, summary, slept, count = self.run_step(["ratelimit", "ratelimit", "other", "ok"],
                                                    tokens="ghs_github_token ghs_app ghs_pool_1 ghs_pool_2")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual((slept, count), ([], 4))

    def test_the_step_holds_the_ci_pool(self):
        self.assertIn("secrets.CI_POOL_TOKEN_1", STEP["env"]["TOKENS"])
        self.assertTrue(STEP["env"]["TOKENS"].startswith("${{ github.token }}"))

    def test_a_missing_app_token_uses_the_github_token_alone(self):
        proc, summary, slept, count = self.run_step(["ok"], tokens="ghs_github_token ")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(count, 1)

    def test_rate_limit_still_refused_after_reset_fails_the_job(self):
        proc, _, slept, count = self.run_step(["ratelimit", "ratelimit"], reset_in=60)
        self.assertEqual(proc.returncode, 1)
        self.assertIn("still refused after waiting", proc.stdout)
        self.assertEqual((len(slept), count), (1, 2))

    def test_unreadable_reset_fails_the_job(self):
        proc, _, _, count = self.run_step(["ratelimit"], reset_in=None)
        self.assertEqual(proc.returncode, 1)
        self.assertIn("reset time unreadable", proc.stdout)
        self.assertEqual(count, 1)

    def test_other_refusal_retries_three_times_then_fails(self):
        proc, summary, slept, count = self.run_step(["other", "other", "other"])
        self.assertEqual(proc.returncode, 1)
        self.assertIn("dispatch refused 3 times", proc.stdout)
        self.assertEqual((slept, count, summary), (["10", "20", "30"], 3, ""))

    def test_a_spent_pool_past_the_park_bound_parks_green(self):
        proc, summary, slept, count = self.run_step(["ratelimit"], reset_in=1400, park_after="120")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual((slept, count), ([], 1))
        self.assertEqual(self.output, "parked=ios-verify-parked-65473-f875e01622cc290358bd7fd772af709e183f2ab2-0\n")
        self.assertTrue(self.parked_file)
        self.assertIn("parked until the rate-limit reset at", summary)
        self.assertNotIn("::error", proc.stdout)

    def test_a_reset_past_the_wait_bound_parks_instead_of_failing(self):
        proc, _, slept, _ = self.run_step(["ratelimit"], reset_in=4000, park_after="120")
        self.assertEqual((proc.returncode, slept), (0, []), proc.stdout)
        self.assertIn("parked=", self.output)

    def test_a_reset_within_the_park_bound_still_waits(self):
        proc, summary, slept, count = self.run_step(["ratelimit", "ok"], reset_in=60, park_after="120")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("requested for #65473", summary)
        self.assertEqual((len(slept), count, self.output), (1, 2, ""))

    def test_unreadable_reset_fails_rather_than_parks(self):
        proc, _, _, _ = self.run_step(["ratelimit"], reset_in=None, park_after="120")
        self.assertEqual((proc.returncode, self.output), (1, ""))

    def test_the_parked_key_matches_the_requeue(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("rq", WORKFLOW.parents[2] / "scripts/ci/ios_verify_requeue.py")
        rq = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(rq)
        self.assertEqual(rq.parse("ios-verify-parked-65473-f875e01622cc290358bd7fd772af709e183f2ab2-0"),
                         (65473, "f875e01622cc290358bd7fd772af709e183f2ab2", ["0"]))
        save = next(s for s in JOB["steps"] if s.get("name") == "Park the head for cmux-next-ios-verify-requeue.yml")
        self.assertIn("steps.dispatch.outputs.parked", save["if"])
        self.assertEqual(STEP["id"], "dispatch")
        self.assertIn("'120'", STEP["env"]["IOS_VERIFY_PARK_AFTER_S"])

    def test_job_timeout_covers_the_reset_wait(self):
        self.assertGreaterEqual(JOB["timeout-minutes"] * 60, int(STEP["env"]["IOS_VERIFY_RESET_WAIT_S"]) + 120)


CATCH_UP = yaml.safe_load(WORKFLOW.read_text())["jobs"]["catch-up"]
CATCH_UP_STEP = next(step for step in CATCH_UP["steps"] if step.get("name") == "Rerun the requests a spent rate limit refused")

# `api rate_limit` prints $FAKE_DIR/left; `api ... runs` prints $FAKE_DIR/runs (the --jq output); `run rerun ID`
# appends ID to $FAKE_DIR/reran.
FAKE_GH_CATCH_UP = """#!/usr/bin/env bash
if [ "$1" = "api" ] && [ "$2" = "rate_limit" ]; then cat "$FAKE_DIR/left"; exit 0; fi
if [ "$1" = "api" ]; then echo "$*" > "$FAKE_DIR/list_args"; cat "$FAKE_DIR/runs"; exit 0; fi
if [ "$1" = "run" ] && [ "$2" = "rerun" ]; then echo "$3" >> "$FAKE_DIR/reran"; exit 0; fi
exit 2
"""


class IosVerifyAutoCatchUpTest(unittest.TestCase):
    """2026-11-29 01:5xZ: the installation pool reset 3576 s out, every iOS PR's request failed, and nothing reran
    them, so they stayed red (NOW: "request cmux ios verify, red on 4 PRs")."""

    def run_step(self, runs, left=900):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            gh = bin_dir / "gh"
            gh.write_text(FAKE_GH_CATCH_UP)
            gh.chmod(gh.stat().st_mode | stat.S_IXUSR)
            (tmp / "left").write_text(f"{left}\n")
            (tmp / "runs").write_text("".join("\t".join(map(str, r)) + "\n" for r in runs))
            summary = tmp / "summary.md"
            summary.write_text("")
            out = tmp / "output"
            out.write_text("")
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_DIR=str(tmp),
                       GITHUB_STEP_SUMMARY=str(summary), REPO="manaflow-ai/cmux", GH_TOKEN="app", JOB_TOKEN="job",
                       **{k: v for k, v in CATCH_UP_STEP["env"].items() if k.startswith("CATCH_UP_")})
            proc = subprocess.run(["bash", "-c", CATCH_UP_STEP["run"]], env=env, capture_output=True, text=True)
            reran = (tmp / "reran").read_text().split() if (tmp / "reran").exists() else []
            return proc, summary.read_text(), reran

    def test_reruns_the_newest_failed_request_of_each_pull_request(self):
        runs = [(46213317121, "lane/action-catalog-stale-repin-markers", "failure", 1),
                (46213313373, "lane/acpmux-router-socket-test-fix", "success", 1),
                (46213301703, "lane/merge-train", "failure", 2),
                (46213290000, "lane/acpmux-router-socket-test-fix", "failure", 1),  # an older head: superseded
                (46213280000, "lane/three-tries", "failure", 3),  # its third attempt: no loop
                (46213270366, "lane/remove-overload-banner-2", "-", 1)]  # still running
        proc, summary, reran = self.run_step(runs)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(reran, ["46213317121", "46213301703"])
        self.assertIn("reran 2 refused request(s)", summary)

    def test_waits_while_the_job_token_pool_is_still_spent(self):
        proc, summary, reran = self.run_step([(1, "a", "failure", 1)], left=12)
        self.assertEqual((proc.returncode, reran), (0, []))
        self.assertIn("no reruns this time", summary)

    def test_the_rerun_cap_bounds_a_pass(self):
        runs = [(i, f"b{i}", "failure", 1) for i in range(30)]
        proc, _, reran = self.run_step(runs)
        self.assertEqual((proc.returncode, len(reran)), (0, int(CATCH_UP_STEP["env"]["CATCH_UP_MAX"])))

    def test_the_catch_up_reruns_on_the_bot_app_token(self):
        # The rerun spends the cmux bot App's own hour, not the job token's spent pool.
        self.assertIn("secrets.CMUX_BOT_APP_KEY", yaml.safe_dump(CATCH_UP))


if __name__ == "__main__":
    unittest.main()
