"""cmux ios verify (auto)'s request step, run against a fake `gh`: a spent pool on one token tries the next
token's at once; every pool spent waits for a reset within 120 s and dispatches once more, and parks the head for
cmux-next-ios-verify-auto.yml#requeue past that, so the runner goes back instead of sleeping up to an hour; a dispatch
refused for any other reason fails the job, so
cmux/ios-fast never waits on a proof no run will post behind a green request (#65473 at f875e016)."""

import os
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

import yaml
import multiprocessing
import sys
import threading

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-ios-verify-auto.yml"
JOB = yaml.safe_load(WORKFLOW.read_text())["jobs"]["request"]
STEP = next(step for step in JOB["steps"] if step.get("name") == "Dispatch the verify run on feat-cmux-next")

FAKE_GH = """#!/usr/bin/env bash
# `workflow run` reads its outcomes from $FAKE_DIR/dispatches (one per line: ok, ratelimit, other).
if [ "$1" = "workflow" ]; then
  echo "$*" >> "$FAKE_DIR/dispatched"
  n=$(cat "$FAKE_DIR/count" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$FAKE_DIR/count"
  case "$(sed -n "${n}p" "$FAKE_DIR/dispatches")" in
    ok) exit 0 ;;
    ratelimit) echo "HTTP 403: API rate limit exceeded for installation." >&2; exit 1 ;;
    *) echo "HTTP 422: Workflow does not have 'workflow_dispatch' trigger" >&2; exit 1 ;;
  esac
fi
if [ "$1" = "api" ] && [[ "$*" == *"/runs"* ]]; then
  # The live-run lookup: $FAKE_DIR/live holds the queued-or-running count at this head, `fail` for an unreadable list.
  echo "$*" >> "$FAKE_DIR/lookups"
  live="$(cat "$FAKE_DIR/live" 2>/dev/null || echo 0)"
  [ "$live" = fail ] && exit 1
  [[ "$*" == *"status=in_progress"* ]] && echo "$live" || echo 0
  exit 0
fi
if [ "$1" = "api" ] && [[ "$2" == repos/*/pulls/* ]]; then
  # The live-head read: $FAKE_DIR/head holds the pull request's head, `fail` (or no file) an unreadable read.
  head="$(cat "$FAKE_DIR/head" 2>/dev/null || echo fail)"
  [ "$head" = fail ] && exit 1
  echo "$head"; exit 0
fi
if [ "$1" = "api" ]; then cat "$FAKE_DIR/reset"; exit 0; fi
exit 2
"""

FAKE_SLEEP = """#!/usr/bin/env bash
echo "$1" >> "$FAKE_DIR/slept"
"""


class IosVerifyAutoRequestTest(unittest.TestCase):
    def run_step(self, dispatches, reset_in=60, tokens="ghs_github_token", live=None, head=None):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            for name, body in (("gh", FAKE_GH), ("sleep", FAKE_SLEEP)):
                path = bin_dir / name
                path.write_text(body)
                path.chmod(path.stat().st_mode | stat.S_IXUSR)
            (tmp / "dispatches").write_text("\n".join(dispatches) + "\n")
            if live is not None:
                (tmp / "live").write_text(str(live))
            if head is not None:
                (tmp / "head").write_text(head)
            (tmp / "reset").write_text(str(int(time.time()) + reset_in) if reset_in is not None else "")
            summary = tmp / "summary.md"
            summary.write_text("")
            output = tmp / "output"
            output.write_text("")
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_DIR=str(tmp),
                       GITHUB_STEP_SUMMARY=str(summary), GITHUB_OUTPUT=str(output), RUNNER_TEMP=str(tmp), REPO="manaflow-ai/cmux", PR="65473",
                       SHA="f875e01622cc290358bd7fd772af709e183f2ab2", TOKENS=tokens,
                       IOS_VERIFY_RESET_WAIT_S=STEP["env"]["IOS_VERIFY_RESET_WAIT_S"])  # short knob: the workflow step's own value, passed through; it bounds a fake gh's quota-reset wait, no real call
            proc = subprocess.run(["bash", "-e", "-c", STEP["run"]], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            slept = (tmp / "slept").read_text().split() if (tmp / "slept").exists() else []
            count = int((tmp / "count").read_text()) if (tmp / "count").exists() else 0
            self.lookups = (tmp / "lookups").read_text() if (tmp / "lookups").exists() else ""
            self.output = output.read_text()
            self.dispatched = (tmp / "dispatched").read_text() if (tmp / "dispatched").exists() else ""
            return proc, summary.read_text(), slept, count

    def test_requested_first_try(self):
        proc, summary, slept, count = self.run_step(["ok"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("requested for #65473 at f875e01622cc", summary)
        self.assertEqual((slept, count), ([], 1))

    def test_a_stale_event_head_verifies_the_live_head(self):
        # #66206: ready-to-land's payload named 804b7f03, 72 s after 772d2fcc was pushed; 772d2fcc merged unverified.
        live = "772d2fccefe9501f737ac868802c22a7e0f60acd"
        proc, summary, slept, count = self.run_step(["ok"], head=live)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn(f"sha={live}", self.dispatched)
        self.assertIn("requested for #65473 at 772d2fccefe9", summary)
        self.assertIn("is stale; verifying the live head 772d2fccefe9", proc.stdout)
        self.assertIn(live, self.lookups)

    def test_an_unreadable_live_head_verifies_the_event_head(self):
        proc, summary, slept, count = self.run_step(["ok"], head="fail")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("sha=f875e01622cc290358bd7fd772af709e183f2ab2", self.dispatched)

    def test_a_garbled_live_head_verifies_the_event_head(self):
        proc, summary, slept, count = self.run_step(["ok"], head="not-a-sha")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("sha=f875e01622cc290358bd7fd772af709e183f2ab2", self.dispatched)

    def test_a_head_already_verifying_is_not_dispatched_again(self):
        # land-judge's ready-to-land pulse at the head it lands cancelled the verify running there (run 46313011606).
        proc, summary, slept, count = self.run_step(["ok"], live=1)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("#65473 at f875e01622cc: already queued or running", summary)
        self.assertEqual(count, 0)
        self.assertIn('display_title == "cmux ios verify #65473 at f875e01622cc290358bd7fd772af709e183f2ab2"', self.lookups)

    def test_an_unreadable_run_list_dispatches_as_before(self):
        proc, summary, slept, count = self.run_step(["ok"], live="fail")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("requested for #65473 at f875e01622cc", summary)
        self.assertEqual(count, 1)

    def test_the_lookup_reads_queued_and_running_dispatches_of_this_head(self):
        self.run_step(["ok"])
        self.assertIn("status=in_progress", self.lookups)
        self.assertIn("status=queued", self.lookups)
        self.assertIn("event=workflow_dispatch", self.lookups)
        self.assertIn("cmux ios verify #65473 at f875e01622cc290358bd7fd772af709e183f2ab2", self.lookups)

    def test_rate_limit_waits_for_reset_then_requests(self):
        proc, summary, slept, count = self.run_step(["ratelimit", "ok"], reset_in=60)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("requested for #65473", summary)
        self.assertEqual(count, 2)
        self.assertTrue(55 <= int(slept[0]) <= 66, slept)

    def assertParked(self, proc, summary):
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(self.output, "parked=ios-verify-parked-65473-f875e01622cc290358bd7fd772af709e183f2ab2-none\n")
        self.assertIn("parked", summary)

    def test_rate_limit_past_the_wait_parks_the_head(self):
        proc, summary, slept, count = self.run_step(["ratelimit"], reset_in=4000)
        self.assertParked(proc, summary)
        self.assertEqual((slept, count), ([], 1))

    def test_a_reset_most_of_an_hour_away_parks_instead_of_sleeping(self):
        # #65985 at 9285c3b1 (run 46206389886): the GITHUB_TOKEN pool reset 3560 s away. The wait that replaced the
        # red held a cmux-linux runner asleep that long (05:05-06:23Z 11-29: 154 of the request's 162 runner-min).
        proc, summary, slept, count = self.run_step(["ratelimit"], reset_in=3560)
        self.assertParked(proc, summary)
        self.assertEqual((slept, count), ([], 1))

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

    def test_rate_limit_still_refused_after_reset_parks(self):
        proc, summary, slept, count = self.run_step(["ratelimit", "ratelimit"], reset_in=60)
        self.assertParked(proc, summary)
        self.assertIn("still refused after waiting", proc.stdout)
        self.assertEqual((len(slept), count), (1, 2))

    def test_unreadable_reset_parks(self):
        proc, summary, _, count = self.run_step(["ratelimit"], reset_in=None)
        self.assertParked(proc, summary)
        self.assertIn("reset time unreadable", proc.stdout)
        self.assertEqual(count, 1)

    def test_a_dispatched_head_is_not_parked(self):
        self.run_step(["ok"])
        self.assertEqual(self.output, "")

    def test_other_refusal_retries_three_times_then_fails(self):
        proc, summary, slept, count = self.run_step(["other", "other", "other"])
        self.assertEqual(proc.returncode, 1)
        self.assertIn("dispatch refused 3 times", proc.stdout)
        self.assertEqual((slept, count, summary), (["10", "20", "30"], 3, ""))

    def test_job_timeout_covers_the_short_wait(self):
        self.assertGreaterEqual(JOB["timeout-minutes"] * 60, int(STEP["env"]["IOS_VERIFY_RESET_WAIT_S"]) + 120)

    def test_the_parked_key_is_saved_under_the_name_requeue_lists(self):
        save = next(step for step in JOB["steps"] if step.get("name") == "Park the head for cmux-next-ios-verify-auto.yml#requeue")
        self.assertEqual(save["with"]["key"], "${{ steps.dispatch.outputs.parked }}")
        self.assertEqual(STEP["id"], "dispatch")


CATCH_UP = yaml.safe_load(WORKFLOW.read_text())["jobs"]["catch-up"]
CATCH_UP_STEP = next(step for step in CATCH_UP["steps"] if step.get("name") == "Rerun the requests a spent rate limit refused")

# `api rate_limit` prints $FAKE_DIR/left; `api .../runs/ID/jobs` prints $FAKE_DIR/jobs, or fails when
# $FAKE_DIR/jobs_fail exists; the dispatch-run list prints $FAKE_DIR/vruns; any other `api` call prints
# $FAKE_DIR/runs (the --jq output); `run rerun ID` appends ID to $FAKE_DIR/reran.
FAKE_GH_CATCH_UP = """#!/usr/bin/env bash
if [ "$1" = "api" ] && [ "$2" = "rate_limit" ]; then cat "$FAKE_DIR/left"; exit 0; fi
if [ "$1" = "api" ] && [[ "$2" == */jobs ]]; then
  [ -e "$FAKE_DIR/jobs_fail" ] && { echo "HTTP 502" >&2; exit 1; }
  cat "$FAKE_DIR/jobs" 2>/dev/null; exit 0
fi
if [ "$1" = "api" ] && [[ "$*" == *event=workflow_dispatch* ]]; then cat "$FAKE_DIR/vruns" 2>/dev/null; exit 0; fi
if [ "$1" = "api" ]; then echo "$*" > "$FAKE_DIR/list_args"; cat "$FAKE_DIR/runs"; exit 0; fi
if [ "$1" = "run" ] && [ "$2" = "rerun" ]; then echo "$3" >> "$FAKE_DIR/reran"; exit 0; fi
exit 2
"""


class IosVerifyAutoCatchUpTest(unittest.TestCase):
    """2026-11-29 01:5xZ: the installation pool reset 3576 s out, every iOS PR's request failed, and nothing reran
    them, so they stayed red (NOW: "request cmux ios verify, red on 4 PRs")."""

    def run_step(self, runs, left=900, vruns=(), jobs=None):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            gh = bin_dir / "gh"
            gh.write_text(FAKE_GH_CATCH_UP)
            gh.chmod(gh.stat().st_mode | stat.S_IXUSR)
            (tmp / "left").write_text(f"{left}\n")
            (tmp / "runs").write_text("".join("\t".join(map(str, r)) + "\n" for r in runs))
            (tmp / "vruns").write_text("".join("\t".join(map(str, r)) + "\n" for r in vruns))
            if jobs is None:
                (tmp / "jobs_fail").write_text("")
            else:
                (tmp / "jobs").write_text("".join(f"{j}\n" for j in jobs))
            summary = tmp / "summary.md"
            summary.write_text("")
            output = tmp / "output"
            output.write_text("")
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_DIR=str(tmp),
                       GITHUB_STEP_SUMMARY=str(summary), GITHUB_OUTPUT=str(output), RUNNER_TEMP=str(tmp), REPO="manaflow-ai/cmux", GH_TOKEN="app", JOB_TOKEN="job", GITHUB_RUN_ID="1",
                       **{k: v for k, v in CATCH_UP_STEP["env"].items() if k.startswith("CATCH_UP_")})
            # The runner's shell for a `run:` step is `bash -e {0}`.
            proc = subprocess.run(["bash", "-e", "-c", CATCH_UP_STEP["run"]], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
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

    def test_reruns_the_failed_verify_job_of_a_red_dispatch(self):
        vruns = [(46298000001, "cmux ios verify #68001 at abc", "failure", 1)]
        proc, summary, reran = self.run_step([], vruns=vruns, jobs=[141456450399])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(reran, ["46298000001"])
        self.assertIn("reran 1 red verify run(s)", summary)

    def test_a_verify_red_minutes_ago_waits_out_its_backoff(self):
        # Run 46587900962 (#71160, 12-01 06:06-06:18Z): catch-up reran each controller-probe red within a minute,
        # all three attempts fell inside one 12 min controller outage, and the run stayed red on feat-cmux-next.
        now = int(time.time())
        recent = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 120))
        old = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 1500))
        vruns = [(46587900962, "cmux ios verify #71160 at 449ba1c9", "failure", 2)]
        proc, summary, reran = self.run_step([], vruns=vruns, jobs=[f"142441886575\t{recent}"])
        self.assertEqual((proc.returncode, reran), (0, []), proc.stdout + proc.stderr)
        self.assertIn("waits", summary)
        # Attempt 2 waits 20 min: 25 min after it ended, it is rerun.
        proc, summary, reran = self.run_step([], vruns=vruns, jobs=[f"142441886575\t{old}"])
        self.assertEqual((proc.returncode, reran), (0, ["46587900962"]), proc.stdout + proc.stderr)
        self.assertIn("reran 1 red verify run(s)", summary)

    def test_an_unreadable_jobs_list_skips_the_run_instead_of_failing_the_step(self):
        # Run 46298059257 (job 141456450312, 11-29 18:56Z): a failed jobs read ended the step with exit 1 and no
        # output under `bash -e` with pipefail, and the base went red.
        vruns = [(46298000001, "cmux ios verify #68001 at abc", "failure", 1)]
        proc, summary, reran = self.run_step([], vruns=vruns, jobs=None)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(reran, [])
        self.assertIn("could not read the jobs of run 46298000001", proc.stdout)
        self.assertIn("reran 0 red verify run(s)", summary)

    def test_the_catch_up_reruns_on_the_bot_app_token(self):
        # The rerun spends the cmux bot App's own hour, not the job token's spent pool.
        self.assertIn("secrets.CMUX_BOT_APP_KEY", yaml.safe_dump(CATCH_UP))



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_CI_IOS_VERIFY_AUTO_REQUEST_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
