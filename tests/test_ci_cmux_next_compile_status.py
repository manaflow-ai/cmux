#!/usr/bin/env python3
"""cmux-next/compile: the controller's Release compile of the exact head, published fail-closed.

The status step runs here as written in cmux-next.yml, with a stand-in `curl` that serves the
compile-check reply and records each status post.
"""

from __future__ import annotations

import copy
import functools
import http.server
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

import yaml
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
from cmux_next_step_text import inline_steps  # noqa: E402
import busy_host  # noqa: E402
# CMUX_NEXT_WORKFLOW: run the checks against another copy (the detector against an older workflow).
WORKFLOW = Path(os.environ.get("CMUX_NEXT_WORKFLOW") or ROOT / ".github" / "workflows" / "cmux-next.yml")
SHA = "a" * 40
REPO = "manaflow-ai/cmux"

# A curl that answers the compile-check read from $REPLY (HTTP 404 when it is missing) and appends every status
# post's body to $POSTS. $CODES (space-separated) overrides the HTTP code of each result read in turn, the last one
# repeating; a probe (-o /dev/null) answers $PROBE_CODE (404 by default) and is logged to $READS.probe.
# A status post answers $POST_REFUSALS (space-separated HTTP codes) to its first tries, with GitHub's rate-limit
# body unless $REFUSAL_BODY says otherwise and $REFUSAL_HEADERS as its headers; every try is logged to $POSTS.tries.
FAKE_CURL = r'''#!/usr/bin/env bash
out="" body="" url="" fmt="" hdr=""
while (($#)); do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -D) hdr="$2"; shift 2 ;;
    -d) body="$2"; shift 2 ;;
    -w) fmt="$2"; shift 2 ;;
    --max-time) echo "max-time $2" >> "$READS.opts"; shift 2 ;;
    -X|-H|--connect-timeout|--retry|--retry-delay|--retry-max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [[ "$url" == */statuses/* ]]; then
  printf '%s\n' "$body" >> "$POSTS.tries"
  [[ -n "${POST_FAILS:-}" ]] && exit 22
  n=$(wc -l < "$POSTS.tries"); refusals=(${POST_REFUSALS:-})
  if (( n <= ${#refusals[@]} )); then
    [[ -z "$out" ]] || printf '%s' "${REFUSAL_BODY:-{\"message\":\"You have exceeded a secondary rate limit.\"}}" > "$out"
    [[ -z "$hdr" ]] || printf '%b' "${REFUSAL_HEADERS:-}" > "$hdr"
    [[ -n "$fmt" ]] && printf '%s' "${refusals[$((n - 1))]}"
    exit 0
  fi
  printf '%s\n' "$body" >> "$POSTS"; [[ -n "$fmt" ]] && printf 201; exit 0
fi
if [[ "$out" == /dev/null ]]; then
  printf '%s\n' "$url" >> "$READS.probe"; code="${PROBE_CODE:-404}"
else
  printf '%s\n' "$url" >> "$READS"
  n=$(wc -l < "$READS"); codes=(${CODES:-}); code=""
  (( ${#codes[@]} )) && code="${codes[$(( n <= ${#codes[@]} ? n - 1 : ${#codes[@]} - 1 ))]}"
  [[ -n "$code" ]] || { [[ -f "$REPLY" ]] && code=200 || code=404; }
  [[ "$code" == 200 ]] && cp "$REPLY" "$out"
fi
[[ -n "$fmt" ]] && printf '%s' "$code"
[[ "$code" == 000 ]] && exit 7
exit 0
'''
# A git that answers `ls-remote` with $HEAD_SHA as the branch head (exit 128 when it is unset), logging each call
# to $READS.git: the superseded check's one read of the branch head (note-554).
FAKE_GIT = r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$READS.git"
[[ -n "${HEAD_SHA:-}" ]] || exit 128
printf '%s\trefs/heads/feat-cmux-next\n' "$HEAD_SHA"
'''


def write_fakes(bin_dir: Path) -> None:
    for name, body in (("curl", FAKE_CURL), ("git", FAKE_GIT)):
        (bin_dir / name).write_text(body)
        (bin_dir / name).chmod(0o755)


# Fast gaps for the fake: the step's probe, re-read and bad-answer bounds are 30 s, 30 s and 300 s.
GAPS = {"PROBE_GAP": "0", "READ_GAP": "0", "POST_GAP": "0", "LIMIT_GAP": "0"}
# Fake results never block on HTTP. Opt in only for polling-deadline cases:
# keep SECONDS as an ordinary shell variable, advancing it by each requested
# sleep. Real HTTP and status-post retry tests retain their wall clock.
VIRTUAL_WAIT = r'''unset SECONDS
SECONDS=0
sleep() {
    [[ $# == 1 && "$1" =~ ^[0-9]+$ ]] || { echo "invalid simulated sleep" >&2; exit 97; }
    printf '%s\n' "$1" >> "$WAIT_LOG"
    SECONDS=$((SECONDS + $1))
}
'''
# autoland's and base_red_excuse.py's no-verdict line (NO_VERDICT): a red that names no compile failure.
NO_VERDICT_LINE = re.compile(r"cmux-next/compile is not a pass for \S+ \((?!fail\))")


@functools.lru_cache(maxsize=2)
def _parse_jobs(expanded: str) -> dict:
    return yaml.load(expanded, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))["jobs"]


def _workflow_jobs_snapshot(path: Path | None = None) -> dict:
    # The expanded text includes each referenced script's current contents.
    # Caching only the workflow file would miss an edit to a moved step.
    expanded = inline_steps((path if path is not None else WORKFLOW).read_text(encoding="utf-8"))
    return _parse_jobs(expanded)


def workflow_jobs(path: Path | None = None) -> dict:
    return copy.deepcopy(_workflow_jobs_snapshot(path))


def workflow_job(name: str, path: Path | None = None) -> dict:
    return copy.deepcopy(_workflow_jobs_snapshot(path)[name])


def job() -> dict:
    return workflow_job("compile-status")


def main_step(j: dict) -> dict:
    """The job's work step: its first run step past the setup ones, the JOB_END_EPOCH record #67214 puts first and
    the failed checkout's cleanup the checkout retry runs (#70160, only when the first checkout failed)."""
    return next(step for step in j["steps"] if "run" in step and not DEADLINE_STEP.match(step.get("name", ""))
                and step.get("if") != CHECKOUT_FAILED)


DEADLINE_STEP = re.compile(r"Record the job's deadline")
CHECKOUT_FAILED = "steps.checkout.outcome == 'failure'"


def step_script() -> str:
    return main_step(job())["run"]


@unittest.skipUnless(shutil.which("jq"), "jq is not installed")
def without_no_state(text):
    """The step always writes `state=` (note-519: `none` when no read answered); these tests judge the handoff
    lines, so drop the `state=none` line. Tests of a real state read it unfiltered through their own assertions."""
    return "".join(l for l in text.splitlines(True) if l.strip() != "state=none")


class StatusMapping(unittest.TestCase):
    def run_step(self, reply: dict | None, *, virtual_time: bool = False, **env: str) -> tuple[int, list[dict], list[str]]:
        if reply is None or reply.get("state") == "running":
            env = {"WAIT_SECONDS": "5", "READ_GAP": "1", **env}  # no terminal answer until the deadline: keep it short
        env = {**GAPS, "FALLBACK": "false", **env}
        if virtual_time and int(env["READ_GAP"]) <= 0:
            raise ValueError("virtual polling requires a positive read gap")
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp, "bin")
            bin_dir.mkdir()
            write_fakes(bin_dir)
            if reply is not None:
                Path(tmp, "reply.json").write_text(json.dumps(reply))
            done = busy_host.run(
                ["bash", "-e", "-c", (VIRTUAL_WAIT if virtual_time else "") + step_script()],
                capture_output=True, text=True, hang_guard=60,
                env={"PATH": f"{bin_dir}:{os.environ['PATH']}", "RUNNER_TEMP": tmp, "GH_TOKEN": "t", "SHA": SHA,
                     "REPO": REPO, "API": f"https://api.github.com/repos/{REPO}", "RUN_URL": "https://github.com/run/1",
                     "RESULTS": "https://results/v1", "REPLY": str(Path(tmp, "reply.json")),
                     "POSTS": str(Path(tmp, "posts")), "READS": str(Path(tmp, "reads")),
                     "GITHUB_OUTPUT": str(Path(tmp, "output")), "WAIT_LOG": str(Path(tmp, "waits")), **env})
            self.waits = Path(tmp, "waits").read_text().splitlines() if Path(tmp, "waits").exists() else []
            self.stdout, self.output = done.stdout, without_no_state(Path(tmp, "output").read_text()
                                                                     if Path(tmp, "output").exists() else "")
            self.tries = [json.loads(line)["state"] for line in Path(tmp, "posts.tries").read_text().splitlines()] \
                if Path(tmp, "posts.tries").exists() else []
            posts = [json.loads(line) for line in Path(tmp, "posts").read_text().splitlines()] \
                if Path(tmp, "posts").exists() else []
            reads = Path(tmp, "reads").read_text().splitlines() if Path(tmp, "reads").exists() else []
            self.git_reads = Path(tmp, "reads.git").read_text().splitlines() if Path(tmp, "reads.git").exists() else []
            return done.returncode, posts, reads

    def reply(self, state: str, **overrides) -> dict:
        return {"repo": REPO, "sha": SHA, "job_id": "j", "state": state, "configuration": "release-onone",
                "recipe_version": 2, "updated_at": "now", "log_url": "https://github.com/manaflow-ai/cmux/actions/runs/9",
                **overrides}

    def test_pass_is_success_and_everything_else_fails_closed(self):
        for reply, state, ok in (
            (self.reply("pass"), "success", True),
            (self.reply("fail"), "failure", False),
            (self.reply("unavailable"), "failure", False),
            (self.reply("pass", sha="b" * 40), "failure", False),
            (self.reply("pass", repo="someone/cmux"), "failure", False),
            (self.reply("pass", recipe_version=1), "failure", False),
            (self.reply("pass", configuration="debug"), "failure", False),
            (self.reply("running"), "failure", False),
            (None, "failure", False),
        ):
            with self.subTest(reply=reply):
                # Keep the missing-reply case on the real clock as a canary.
                code, posts, _ = self.run_step(reply, virtual_time=reply is not None and reply["state"] == "running")
                self.assertEqual(code == 0, ok)
                self.assertEqual([(post["state"], post["context"]) for post in posts],
                                 [("pending", "cmux-next/compile"), (state, "cmux-next/compile")])

    def test_a_head_the_controller_posts_ends_the_job_at_its_first_read(self):
        """cmuxterm-hq#17850: the controller posts cmux-next/compile itself on a pull request head whose receipt says
        "status_poster": "controller"; this job then ends without waiting for the compile or posting a verdict."""
        for state in ("queued", "running"):
            with self.subTest(state=state):
                code, posts, reads = self.run_step(self.reply(state, status_poster="controller"), PR="28059")
                self.assertEqual(code, 0)
                self.assertEqual([p["state"] for p in posts], ["pending"])
                self.assertEqual(reads, [f"https://results/v1/{SHA}?repo=manaflow-ai%2Fcmux&pr=28059&phase=tip",
                                         f"https://results/v1/{SHA}?repo=manaflow-ai%2Fcmux&pr=28059&wait=1"])
                self.assertIn("posts cmux-next/compile itself", self.stdout)
                self.assertEqual(self.output.strip(), f"state={state}")

    def test_an_awaiting_land_receipt_finishes_without_posting_pending(self):
        receipt = self.reply("awaiting_land", status_poster="controller")
        code, posts, reads = self.run_step(receipt, PR="28059")
        self.assertEqual(code, 0)
        self.assertEqual(posts, [])
        self.assertEqual(reads, [f"https://results/v1/{SHA}?repo=manaflow-ai%2Fcmux&pr=28059&phase=tip"])
        self.assertEqual(self.output.strip(), "state=awaiting_land")

    def test_a_mismatched_tip_receipt_falls_back_to_the_existing_wait(self):
        receipt = self.reply("awaiting_land", status_poster="controller", configuration="debug")
        code, posts, reads = self.run_step(receipt, PR="28059", WAIT_SECONDS="5")
        self.assertNotEqual(code, 0)
        self.assertEqual(posts[0]["state"], "pending")
        self.assertGreaterEqual(len(reads), 2)
        self.assertTrue(reads[0].endswith("&phase=tip"), reads)

    def test_a_superseded_push_whose_branch_moved_ends_at_its_first_read(self):
        """note-554: the controller will never check a superseded push tip; once the branch head has moved on, the job
        posts a no-verdict status at once and ends green instead of waiting 40 minutes and failing."""
        newer = "b" * 40
        code, posts, reads = self.run_step(self.reply("superseded", superseded_by=newer), HEAD_SHA=newer,
                                           GITHUB_REF="refs/heads/feat-cmux-next")
        self.assertEqual(code, 0)
        self.assertEqual(len(reads), 1)
        self.assertEqual(len(self.git_reads), 1)
        self.assertIn("ls-remote https://github.com/manaflow-ai/cmux.git refs/heads/feat-cmux-next", self.git_reads[0])
        self.assertEqual([p["state"] for p in posts], ["pending", "error"])
        self.assertTrue(posts[-1]["description"].startswith("[no-verdict] [superseded] The controller checks bbbbbbbbbbbb"))
        self.assertRegex(posts[-1]["description"], base_red_excuse().COMPILE_STATUS_NO_VERDICT)
        self.assertEqual(self.output.strip(), "state=superseded")

    def test_a_superseded_receipt_waits_as_before_unless_the_branch_moved(self):
        # The head not moved, unreadable, a pull request head, or the gate off: the 40-minute wait and its red, as before.
        for env, git_reads in (({"HEAD_SHA": SHA}, 1), ({}, 1), ({"HEAD_SHA": "b" * 40, "PR": "28059"}, 0),
                               ({"HEAD_SHA": "b" * 40, "SUPERSEDED_GATE": "0"}, 0)):
            with self.subTest(env=env):
                code, posts, reads = self.run_step(self.reply("superseded"), virtual_time=True,
                                                    WAIT_SECONDS="5", READ_GAP="1", **env)
                self.assertEqual((code, posts[-1]["state"]), (1, "failure"))
                self.assertTrue(posts[-1]["description"].startswith("[no-verdict] No compile result for this head"))
                self.assertGreaterEqual(len(reads), 2)
                self.assertEqual(len(self.git_reads), git_reads)

    def test_the_superseded_gate_is_a_repo_variable_defaulting_on(self):
        for name in ("compile-status", "release-compile-fast"):
            job = workflow_job(name)
            env = next(step["env"] for step in job["steps"] if "run" in step and "SUPERSEDED_GATE" in step.get("env", {}))
            self.assertEqual(env["SUPERSEDED_GATE"], "${{ vars.CMUX_NEXT_SUPERSEDED_COMPILE_GATE || '1' }}")
        admission = workflow_job("release-compile-fast-admission")
        self.assertIn("needs.release-compile-fast.outputs.verdict != 'superseded'", admission["if"])

    def test_a_stale_push_without_a_verdict_skips_the_mac_fallback_behind_a_repo_variable(self):
        job = workflow_job("release-compile-fast")
        env = next(step["env"] for step in job["steps"] if "run" in step and "STALE_PUSH_GATE" in step.get("env", {}))
        self.assertEqual(env["STALE_PUSH_GATE"], "${{ vars.CMUX_NEXT_STALE_PUSH_MAC_FALLBACK || '1' }}")
        script = (WORKFLOW.parents[2] / "scripts/ci/cmux-next-steps/fast-fleet-compile-check.sh").read_text(encoding="utf-8")
        self.assertIn('"$state" != pass && "$state" != fail && "${STALE_PUSH_GATE:-1}" != 0', script)

    def test_a_controller_mark_hands_nothing_off_that_this_job_would_not(self):
        # A verdict in the receipt is relayed as before, marked or not.
        code, posts, _ = self.run_step(self.reply("pass", status_poster="controller"), PR="28059")
        self.assertEqual((code, posts[-1]["state"]), (0, "success"))
        code, posts, _ = self.run_step(self.reply("fail", status_poster="controller"), PR="28059")
        self.assertEqual((code, posts[-1]["state"]), (1, "failure"))
        # A marked receipt of another recipe or head is still a mismatch, never a hand-off.
        for bad in ({"recipe_version": 1}, {"configuration": "debug"}, {"sha": "b" * 40}, {"repo": "someone/cmux"}):
            with self.subTest(bad=bad):
                code, posts, _ = self.run_step(self.reply("running", status_poster="controller", **bad), PR="28059")
                self.assertEqual((code, posts[-1]["state"]), (1, "failure"))
        # A push head has no pull request for the controller to post on: the mark is ignored and the job waits.
        code, posts, reads = self.run_step(self.reply("running", status_poster="controller"), virtual_time=True)
        self.assertEqual((code, posts[-1]["state"]), (1, "failure"))
        self.assertTrue(reads and not reads[0].endswith("&wait=1"), reads)
        # An unmarked pull request receipt drops back to the long blocking read after the first look.
        _, _, reads = self.run_step(self.reply("running"), virtual_time=True, PR="28059",
                                    WAIT_SECONDS="8", READ_GAP="1")
        self.assertTrue(len(reads) >= 3 and reads[0].endswith("&phase=tip") and reads[1].endswith("&wait=1")
                        and not reads[2].endswith("&wait=1"), reads)

    def test_a_failure_links_the_compile_log(self):
        _, posts, _ = self.run_step(self.reply("fail"))
        self.assertEqual(posts[-1]["target_url"], "https://github.com/manaflow-ai/cmux/actions/runs/9")
        # A link elsewhere is not trusted: the run itself.
        _, posts, _ = self.run_step(self.reply("fail", log_url="https://evil.example/x"))
        self.assertEqual(posts[-1]["target_url"], "https://github.com/run/1")

    def test_the_wait_is_one_blocking_read_per_attempt_and_bounded(self):
        # The shared deadline: a read waits at most what is left of the bound for a usable answer (300 s) less 30 s.
        _, _, reads = self.run_step(self.reply("pass"))
        self.assertEqual(reads, [f"https://results/v1/{SHA}?repo=manaflow-ai%2Fcmux&wait=270"])
        # A pull request's read names it, so the controller can queue a head it never saw (cmuxterm-hq#5571). Its
        # first read takes the receipt as it is (wait=1): the controller may post this head's status itself.
        _, _, reads = self.run_step(self.reply("pass"), PR="28059")
        self.assertEqual(reads, [f"https://results/v1/{SHA}?repo=manaflow-ai%2Fcmux&pr=28059&phase=tip",
                                 f"https://results/v1/{SHA}?repo=manaflow-ai%2Fcmux&pr=28059&wait=1"])
        _, _, reads = self.run_step(self.reply("pass"), PR="1;x")
        self.assertEqual(reads, [f"https://results/v1/{SHA}?repo=manaflow-ai%2Fcmux&wait=270"])
        _, _, reads = self.run_step(self.reply("pass"), BAD_BOUND="3000")
        self.assertEqual(reads, [f"https://results/v1/{SHA}?repo=manaflow-ai%2Fcmux&wait=1800"])
        # Every read asks for no more than what is left of the overall deadline, and gets --max-time of it.
        _, posts, reads = self.run_step(self.reply("running"), virtual_time=True, WAIT_SECONDS="12")
        self.assertEqual([int(read.rsplit("=", 1)[1]) for read in reads], [6, 5, 5, 4, 4, 3, 3, 2, 2, 1, 1])
        self.assertEqual(self.waits, ["1"] * 11)
        self.assertEqual(posts[-1]["state"], "failure")
        self.assertTrue(posts[-1]["description"].startswith("[no-verdict] No compile result for this head"))

    def test_the_whole_wait_fits_the_step_and_the_token_hour(self):
        step = main_step(job())
        run = step["run"]
        # Every bound goes through the portable wrapper (#68328), so read the numbers from the script, not a copy.
        self.assertIn('timeout.sh "$left" curl', run)
        wait = int(re.search(r"WAIT_SECONDS:-(\d+)", run).group(1))
        post_budget = int(re.search(r"\$\{POST_BUDGET:-(\d+)\}", run).group(1))
        per_try = int(re.search(r"timeout\.sh (\d+) curl -sS --connect-timeout", run).group(1))
        # The deadline starts before the pending post, and the terminal post (waits of at most POST_BUDGET, then
        # one try of at most per_try s) fits after it, inside the step's, the job's and the token's 60 minutes.
        self.assertLess(run.index("deadline=$((SECONDS"), run.index("post pending"))
        self.assertLessEqual(wait + post_budget + per_try, step["timeout-minutes"] * 60 - 300)
        self.assertLessEqual(step["timeout-minutes"], job()["timeout-minutes"])
        self.assertLess(job()["timeout-minutes"], 60)

    def test_a_failed_post_is_a_red_job(self):
        code, _, _ = self.run_step(self.reply("pass"), POST_FAILS="1")
        self.assertNotEqual(code, 0)

    def test_a_rate_limited_pending_post_is_a_warning_and_the_verdict_still_posts(self):
        """2026-11-11 02:38Z: cmux-bot's status posts got GitHub's 403 rate limit for about ten minutes, and the pending
        post's three tries 10 s apart failed the job on #40351, #40942, #41007 and the base push before any compile
        was read. The pending status only shows the wait: it gives up at once, and the verdict decides."""
        code, posts, _ = self.run_step(self.reply("pass"), POST_REFUSALS="403", LIMIT_GAP="60")
        self.assertEqual((code, [p["state"] for p in posts]), (0, ["success"]))
        self.assertEqual(self.tries, ["pending", "success"])  # a rate limit waits a minute: over the pending budget
        self.assertIn("GitHub refused the pending status for cmux-next/compile after 1 tries: HTTP 403: "
                      "You have exceeded a secondary rate limit", self.stdout.replace('{"message":"', ""))
        self.assertIn("(rate limited)", self.stdout)

    def test_a_rate_limited_verdict_waits_and_posts(self):
        # PENDING_BUDGET=-1: the pending post takes the first refusal and gives up; the verdict meets the rest.
        code, posts, _ = self.run_step(self.reply("fail"), POST_REFUSALS="403 429 403", PENDING_BUDGET="-1")
        self.assertEqual((code, [p["state"] for p in posts]), (1, ["failure"]))
        self.assertEqual(self.tries, ["pending", "failure", "failure", "failure"])
        self.assertIn("posting again in 0 s", self.stdout)
        code, posts, _ = self.run_step(self.reply("pass"), POST_REFUSALS="000 403 503 403", PENDING_BUDGET="-1")
        self.assertEqual((code, [p["state"] for p in posts]), (0, ["success"]))
        # A Retry-After or an exhausted primary limit is waited out in full; past POST_BUDGET it is a red, said why.
        code, posts, _ = self.run_step(self.reply("pass"), POST_REFUSALS="403 403", POST_BUDGET="5", POST_END_SECONDS="5", PENDING_BUDGET="-1",
                                       REFUSAL_HEADERS="retry-after: 30\r\n")
        self.assertEqual((code, posts), (1, []))
        self.assertIn("GitHub refused the success status for cmux-next/compile after 1 tries: HTTP 403", self.stdout)
        self.assertRegex(self.stdout, NO_VERDICT_LINE)  # "(pass)": no verdict, never a compile red

    SPENT_POOL = '{"message":"API rate limit exceeded for installation ID 175618676."}'

    def spent_until(self, seconds: int) -> str:
        return f"x-ratelimit-remaining: 0\r\nx-ratelimit-reset: {int(time.time()) + seconds}\r\n"

    def test_cmux_43659_a_spent_pool_is_waited_out_to_the_steps_end_and_the_verdict_posts(self):
        """hq#11485, cmux#43659 at 7ca5a87e (run 43724432899 job 132843528642): the compile read `pass`, the success
        post got the installation's 403 with its reset past POST_BUDGET's 600 s, and post() stopped after one try;
        the check sat pending 2.5 h. A spent pool's x-ratelimit-reset is waited for up to the step's end."""
        code, posts, _ = self.run_step(self.reply("pass"), POST_REFUSALS="403 403", PENDING_BUDGET="-1",
                                       POST_BUDGET="1", POST_END_SECONDS="30", REFUSAL_BODY=self.SPENT_POOL,
                                       REFUSAL_HEADERS=self.spent_until(2))
        self.assertEqual((code, [p["state"] for p in posts]), (0, ["success"]))
        self.assertEqual(self.tries, ["pending", "success", "success"])
        self.assertIn("posting again in", self.stdout)

    def test_a_spent_pool_past_the_steps_end_is_a_no_verdict_red_naming_the_rerun(self):
        code, posts, _ = self.run_step(self.reply("pass"), POST_REFUSALS="403 403", PENDING_BUDGET="-1",
                                       POST_BUDGET="1", POST_END_SECONDS="5", REFUSAL_BODY=self.SPENT_POOL,
                                       REFUSAL_HEADERS=self.spent_until(600))
        self.assertEqual((code, posts), (1, []))
        self.assertEqual(self.tries, ["pending", "success"])  # no wait it cannot finish
        self.assertIn("NO_VERDICT: GitHub refused the cmux-next/compile verdict (pass) for " + SHA, self.stdout)
        self.assertIn("re-run this job, https://github.com/run/1", self.stdout)
        self.assertRegex(self.stdout, NO_VERDICT_LINE)  # autoland and base_red_excuse still read no verdict
        # The handoff's post: the same wait, the same NO_VERDICT line.
        code, posts, out = self.run_handoff("skipped/", "success", POST_REFUSALS="403", POST_END_SECONDS="30",
                                            POST_BUDGET="1", REFUSAL_BODY=self.SPENT_POOL,
                                            REFUSAL_HEADERS=self.spent_until(2))
        self.assertEqual((code, [p["state"] for p in posts]), (0, ["success"]))
        code, posts, out = self.run_handoff("skipped/", "success", POST_REFUSALS="403", POST_END_SECONDS="5",
                                            POST_BUDGET="1", REFUSAL_BODY=self.SPENT_POOL,
                                            REFUSAL_HEADERS=self.spent_until(600))
        self.assertEqual((code, posts), (1, []))
        self.assertIn("NO_VERDICT: could not post the fallback's verdict (success)", out)
        self.assertIn("re-run this job, https://github.com/run/1", out)

    def test_the_rate_limit_wait_ends_inside_the_step_and_the_token_hour(self):
        for name, j in (("compile-status", job()), ("compile-status-handoff", handoff_job())):
            with self.subTest(job=name):
                step = main_step(j)
                self.assertIn("post_end=$((SECONDS + ${POST_END_SECONDS:-3240}))", step["run"])
                self.assertLessEqual(3240 + 40, step["timeout-minutes"] * 60)
                self.assertLessEqual(step["timeout-minutes"], j["timeout-minutes"])
                self.assertLess(j["timeout-minutes"], 60)  # the App token minted at the job's start lasts an hour

    def run_handoff(self, fast: str, mac: str, **env: str) -> tuple[int, list[dict], str]:
        """compile-status-handoff's publish step, as written, against the fake curl."""
        script = main_step(handoff_job())["run"]
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp, "bin")
            bin_dir.mkdir()
            curl = bin_dir / "curl"
            curl.write_text(FAKE_CURL)
            curl.chmod(0o755)
            done = busy_host.run(
                ["bash", "-e", "-c", script], capture_output=True, text=True, hang_guard=60,
                env={"PATH": f"{bin_dir}:{os.environ['PATH']}", "RUNNER_TEMP": tmp, "GH_TOKEN": "t", "SHA": SHA,
                     "API": f"https://api.github.com/repos/{REPO}", "RUN_URL": "https://github.com/run/1",
                     "DOWN": "HTTP 530", "FAST": fast, "MAC": mac, "POSTS": str(Path(tmp, "posts")),
                     "READS": str(Path(tmp, "reads")), **GAPS, **env})
            self.tries = [json.loads(line)["state"] for line in Path(tmp, "posts.tries").read_text().splitlines()] \
                if Path(tmp, "posts.tries").exists() else []
            posts = [json.loads(line) for line in Path(tmp, "posts").read_text().splitlines()] \
                if Path(tmp, "posts").exists() else []
            return done.returncode, posts, done.stdout

    def test_the_handoff_waits_out_a_rate_limit_and_posts_the_fallbacks_verdict(self):
        code, posts, _ = self.run_handoff("skipped/", "success", POST_REFUSALS="403 429")
        self.assertEqual((code, [p["state"] for p in posts], self.tries), (0, ["success"], ["success"] * 3))
        code, posts, _ = self.run_handoff("failure/fail", "skipped", POST_REFUSALS="403")
        self.assertEqual((code, [p["state"] for p in posts]), (1, ["failure"]))
        # Past its budget it is a red that names the refused post, never a pass.
        code, posts, out = self.run_handoff("skipped/", "success", POST_REFUSALS="403 403", POST_BUDGET="5", POST_END_SECONDS="5",
                                            REFUSAL_HEADERS="retry-after: 30\r\n")
        self.assertEqual((code, posts), (1, []))
        self.assertIn("could not post the fallback's verdict", out)

    def test_a_refused_terminal_post_still_prints_the_no_verdict_line(self):
        """A rate limit past POST_BUDGET on a failure post: the job's own ::error line still says why, so
        base_red_excuse.py reads it (NO_VERDICT for every state but fail)."""
        code, posts, _ = self.run_step(self.reply("unavailable"), POST_REFUSALS="403 403 403", POST_BUDGET="5", POST_END_SECONDS="5",
                                       PENDING_BUDGET="-1", REFUSAL_HEADERS="retry-after: 30\r\n")
        self.assertEqual((code, posts), (1, []))
        self.assertRegex(self.stdout, NO_VERDICT_LINE)
        code, _, _ = self.run_step(self.reply("fail"), POST_REFUSALS="403 403 403", POST_BUDGET="5", POST_END_SECONDS="5",
                                   PENDING_BUDGET="-1", REFUSAL_HEADERS="retry-after: 30\r\n")
        self.assertEqual(code, 1)
        self.assertIn("cmux-next/compile is not a pass for " + SHA + " (fail)", self.stdout)

    def test_a_refusal_that_is_no_rate_limit_is_final(self):
        for code_, body in (("403", '{"message":"Resource not accessible by integration"}'),
                            ("401", '{"message":"Bad credentials"}'), ("422", '{"message":"No commit found"}')):
            with self.subTest(code=code_):
                code, posts, _ = self.run_step(self.reply("pass"), POST_REFUSALS=f"{code_} {code_} {code_}",
                                               REFUSAL_BODY=body)
                self.assertEqual((code, posts), (1, []))
                self.assertEqual(self.tries, ["pending", "success"])  # one try each, no waiting on a bad token
                self.assertIn(f"HTTP {code_}: {body}", self.stdout)

    def test_every_cmux_next_compile_post_waits_out_a_rate_limit(self):
        """The detector of this class: every step that posts cmux-next/compile uses the one post(), which reads the
        answer, names it, and waits out a GitHub rate limit; no bare curl to the statuses API sits beside it."""
        workflow = workflow_jobs()
        posters = {name: step["run"] for name, j in workflow.items() for step in j.get("steps", [])
                   if '"cmux-next/compile"' in step.get("run", "")}
        self.assertEqual(sorted(posters), ["compile-status", "compile-status-handoff"])
        body = lambda run: run[run.index("post() {"):run.index("\n}\n", run.index("post() {"))]
        canon = body(posters["compile-status"])
        for name, run in posters.items():
            with self.subTest(job=name):
                self.assertEqual(body(run), canon)
                self.assertEqual(len(re.findall(r"statuses/", run)), 1)
                self.assertNotIn("--retry-all-errors", run)
        for needle in ("(403|429)", "rate limit", "retry-after", "x-ratelimit-reset", "LIMIT_GAP:-60} << (tries - 1)",
                       '-o "$out"', 'said="HTTP $code: '):
            self.assertIn(needle, canon)

    def test_it_sleeps_only_between_probes_and_re_reads(self):
        sleeps = re.findall(r"sleep[^;\n]*", step_script())
        self.assertEqual(sorted(sleeps), ['sleep "$gap"', 'sleep "$pause"', 'sleep "${PROBE_GAP:-30}"'])
        self.assertIn("${READ_GAP:-30}", step_script())
        self.assertIn("${BAD_BOUND:-300}", step_script())
        # The shared deadline: each read's --max-time and timeout are what is left, never a fixed wait plus 30 s.
        self.assertIn('timeout.sh "$left" curl', step_script())
        self.assertIn('--max-time "$left"', step_script())

    def test_a_530_hands_off_to_the_fallback_or_says_no_verdict(self):
        """The results service down (two 530 probes) is no verdict, never a compile failure or a pass."""
        code, posts, reads = self.run_step(self.reply("pass"), PROBE_CODE="530", FALLBACK="true")
        self.assertEqual((code, reads), (0, []))
        self.assertEqual([p["state"] for p in posts], ["pending", "pending"])
        self.assertIn("the Mac Release compile decides this head", posts[-1]["description"])
        self.assertEqual(self.output.strip(), "handoff=HTTP 530")
        code, posts, _ = self.run_step(self.reply("pass"), PROBE_CODE="530", FALLBACK="false")
        self.assertEqual(code, 1)
        self.assertEqual([p["state"] for p in posts], ["pending", "error"])
        self.assertIn("re-run this job", posts[-1]["description"])
        self.assertTrue(posts[-1]["description"].startswith("[no-verdict] "))
        self.assertRegex(self.stdout, NO_VERDICT_LINE)
        self.assertEqual(self.output, "")

    def test_a_superseded_push_with_the_service_down_ends_green(self):
        """2026-11-24-compile-status-down-superseded.md: at 14:50Z five feat-cmux-next pushes the preflight had
        found superseded (so FALLBACK false) failed this job in about a minute on "results service down, HTTP 000", each a base red. The branch
        moved on, so the newer tip's check covers the commit: a no-verdict status, and the job ends green."""
        newer = "b" * 40
        for probe in ("530", "000"):
            with self.subTest(probe=probe):
                code, posts, reads = self.run_step(self.reply("pass"), PROBE_CODE=probe, HEAD_SHA=newer)
                self.assertEqual((code, reads, len(self.git_reads)), (0, [], 1))
                self.assertEqual([p["state"] for p in posts], ["pending", "error"])
                said = posts[-1]["description"]
                self.assertTrue(said.startswith(f"[no-verdict] [superseded] Results service down (HTTP {probe}); "), said)
                self.assertLessEqual(len(said), 140)
                self.assertRegex(said, base_red_excuse().COMPILE_STATUS_NO_VERDICT)
                self.assertNotRegex(self.stdout, NO_VERDICT_LINE)
        # Down after the bad-answer bound, too.
        code, posts, _ = self.run_step(None, virtual_time=True, CODES="503", BAD_BOUND="2", READ_GAP="1",
                                       WAIT_SECONDS="2400", HEAD_SHA=newer)
        self.assertEqual(code, 0)
        self.assertTrue(posts[-1]["description"].startswith("[no-verdict] [superseded] Results service down (HTTP 503 for "))
        # The head not moved, unreadable, or the gate off: no verdict and a red, as before.
        for env in ({"HEAD_SHA": SHA}, {}, {"HEAD_SHA": newer, "SUPERSEDED_GATE": "0"}):
            with self.subTest(env=env):
                code, posts, _ = self.run_step(self.reply("pass"), PROBE_CODE="530", **env)
                self.assertEqual(code, 1)
                self.assertIn("no fallback compile runs here, re-run this job", posts[-1]["description"])
                self.assertRegex(self.stdout, NO_VERDICT_LINE)
        # A pull request head never reads the branch: the overflow compile takes it.
        code, posts, _ = self.run_step(self.reply("pass"), PROBE_CODE="530", HEAD_SHA=newer, PR="28059")
        self.assertEqual((code, self.git_reads), (0, []))
        self.assertTrue(posts[-1]["description"].startswith("[overflow] "))

    def test_a_service_that_answers_nothing_usable_is_down_after_the_bound(self):
        # Probes see a 404 (the service up), then every read is a 503 or a 530: handed off after BAD_BOUND.
        for bad in ("503", "530", "000", "403"):
            with self.subTest(code=bad):
                with busy_host.StallWatch() as watch:
                    code, posts, reads = self.run_step(None, virtual_time=True, CODES=bad, BAD_BOUND="3", READ_GAP="1",
                                                       FALLBACK="true", WAIT_SECONDS="2400")
                self.assertLess(watch.running(), 20)
                self.assertEqual(code, 0)
                self.assertEqual(self.output.strip(), f"handoff=HTTP {bad} for 2 s")
                self.assertEqual(self.waits, ["1", "1"])
                self.assertEqual(len(reads), 2)
        # A deadline shorter than the bound still hands a bad last answer off, never "no compile result".
        code, posts, _ = self.run_step(None, virtual_time=True, CODES="530", WAIT_SECONDS="3",
                                       READ_GAP="1", FALLBACK="true")
        self.assertEqual((code, [p["state"] for p in posts]), (0, ["pending", "pending"]))
        self.assertTrue(self.output.startswith("handoff=HTTP 530 for "), self.output)
        # A 404 (no result yet) is the service up: read again, and the pass that follows is the verdict.
        code, posts, reads = self.run_step(self.reply("pass"), CODES="404 404 200")
        self.assertEqual((code, len(reads), posts[-1]["state"]), (0, 3, "success"))
        # A bad answer between good ones restarts nothing: a 530 then the result is still the result.
        code, posts, _ = self.run_step(self.reply("fail"), CODES="530 200", BAD_BOUND="60")
        self.assertEqual((code, posts[-1]["state"]), (1, "failure"))


class Placement(unittest.TestCase):
    def test_the_fallback_is_named_where_one_runs(self):
        fallback = main_step(job())["env"]["FALLBACK"]
        for needle in ("(github.event_name == 'pull_request' || needs.push-head-preflight.outputs.current == 'true')", "github.event_name == 'push'",
                       "contains(needs.path_route.outputs.labels, ',full-ci,')",
                       "needs.path_route.outputs.mac_release == 'true'"):
            self.assertIn(needle, fallback)
        # A PR head's compile-status waits for the Linux cargo tier and skips on a red one (#58899, note-cheap-gate).
        self.assertEqual(job()["needs"], ["path_route", "push-head-preflight", "pure-checks-coalesce", "fast-tier-cargo"])
        self.assertIn("needs.fast-tier-cargo.result == 'success' || needs.fast-tier-cargo.result == 'skipped'", job()["if"])
        self.assertEqual(job()["outputs"]["handoff"], "${{ steps.wait.outputs.handoff }}")
        # The fallback's own conditions: release-compile runs for a push (when release-compile-fast has no verdict)
        # and for a full-ci or mac_release same-repository pull request.
        release = workflow_job("release-compile")["if"]
        for needle in ("github.event_name != 'pull_request'", "contains(needs.path_route.outputs.labels, ',full-ci,')",
                       "needs.path_route.outputs.mac_release == 'true'", "(github.event_name == 'pull_request' || needs.push-head-preflight.outputs.current == 'true')"):
            self.assertIn(needle, release)

    def test_same_repository_prs_and_base_pushes_only_with_step_scripts_checkout(self):
        j = job()
        for needle in ("github.event.pull_request.head.repo.full_name == github.repository",
                       "github.ref == 'refs/heads/feat-cmux-next'", "needs.path_route.outputs.native == 'true'"):
            self.assertIn(needle, j["if"])
        assert_only_step_scripts_checked_out(self, j)
        mint = next(step for step in j["steps"] if "create-github-app-token" in str(step.get("uses", "")))
        self.assertEqual(mint["with"]["permission-statuses"], "write")
        self.assertIn("secrets.CMUX_BOT_APP_KEY", mint["with"]["private-key"])
        self.assertIn("'pull_request' && 'ci-routing-agent' || ''", j["environment"])



@unittest.skipUnless(shutil.which("jq"), "jq is not installed")
class FastCheckLinuxRoute(unittest.TestCase):
    """release-compile-fast with no idle gateway runner reads the same fleet result on Linux instead of
    skipping into the Mac queue (2026-11-02: pushes 622a6b75 and 0fa148c5 queued their Mac Release compile over
    two hours while this result had passed both). Pass and fail are verdicts; anything else is unavailable, and
    the Mac fallback runs. A fail keeps the step red, as the gateway path's does."""

    def run_step(self, reply: dict | None, gateway: str = "", *, virtual_time: bool = False,
                 **env: str) -> tuple[int, str, list[str]]:
        if reply is None or reply.get("state") == "running":
            env = {**env, "WAIT_SECONDS": "5", "READ_GAP": "1"}  # no terminal answer until the deadline: keep it short
        env = {**GAPS, **env}
        if virtual_time and int(env["READ_GAP"]) <= 0:
            raise ValueError("virtual polling requires a positive read gap")
        step = next(step for step in workflow_job("release-compile-fast")["steps"] if step.get("id") == "compile")
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp, "bin")
            bin_dir.mkdir()
            write_fakes(bin_dir)
            if reply is not None:
                Path(tmp, "reply.json").write_text(json.dumps(reply))
            output = Path(tmp, "output")
            done = busy_host.run(
                ["bash", "-e", "-c", (VIRTUAL_WAIT if virtual_time else "") + step["run"]],
                capture_output=True, text=True, hang_guard=60,
                env={"PATH": f"{bin_dir}:{os.environ['PATH']}", "RUNNER_TEMP": tmp, "REF": SHA, "REPO": REPO,
                     "GATEWAY": gateway, "RESULTS": "https://results/v1", "GITHUB_OUTPUT": str(output),
                     "HOME": tmp, "RUNNER_NAME": "r", "REPLY": str(Path(tmp, "reply.json")),
                     "POSTS": str(Path(tmp, "posts")), "READS": str(Path(tmp, "reads")),
                     "WAIT_LOG": str(Path(tmp, "waits")), **env})
            self.waits = Path(tmp, "waits").read_text().splitlines() if Path(tmp, "waits").exists() else []
            self.stdout = done.stdout
            verdict = dict(line.split("=", 1) for line in output.read_text().splitlines()).get("verdict", "") \
                if output.exists() else ""
            reads = Path(tmp, "reads").read_text().splitlines() if Path(tmp, "reads").exists() else []
            self.git_reads = Path(tmp, "reads.git").read_text().splitlines() if Path(tmp, "reads.git").exists() else []
            return done.returncode, verdict, reads

    def reply(self, state: str, **overrides) -> dict:
        return {"repo": REPO, "sha": SHA, "state": state, "configuration": "release-onone", "recipe_version": 2,
                **overrides}

    def test_the_fleet_result_is_the_verdict_fail_closed(self):
        for reply, verdict, ok in (
            (self.reply("pass"), "pass", True),
            (self.reply("fail"), "fail", False),
            (self.reply("unavailable"), "unavailable", True),
            (self.reply("pass", sha="b" * 40), "unavailable", True),
            (self.reply("pass", repo="someone/cmux"), "unavailable", True),
            (self.reply("pass", recipe_version=1), "unavailable", True),
            (self.reply("pass", configuration="debug"), "unavailable", True),
            (self.reply("running"), "unavailable", True),
            (None, "unavailable", True),
        ):
            with self.subTest(reply=reply):
                # Keep the missing-reply case as a wall-clock canary; a
                # synthetic running result can advance the same logical clock.
                running = reply is not None and reply["state"] == "running"
                code, got, reads = self.run_step(reply, virtual_time=running, WAIT_SECONDS="400")
                self.assertEqual((got, code == 0), (verdict, ok))
                self.assertTrue(reads and all(read.startswith(f"https://results/v1/{SHA}?repo=manaflow-ai%2Fcmux&wait=")
                                              for read in reads), reads)
                if running:
                    self.assertEqual([int(read.rsplit("=", 1)[1]) for read in reads], [2, 2, 1, 1])
                    self.assertEqual(self.waits, ["1"] * 4)

    def test_a_superseded_push_whose_branch_moved_skips_the_mac_fallback(self):
        """note-554: superseded and the branch moved on is its own verdict, so neither admission nor the Mac Release
        compile runs; anything else about a superseded receipt is unavailable, as before."""
        newer = "b" * 40
        code, verdict, reads = self.run_step(self.reply("superseded"), HEAD_SHA=newer, WAIT_SECONDS="400")
        self.assertEqual((code, verdict, len(reads), len(self.git_reads)), (0, "superseded", 1, 1))
        for env in ({"HEAD_SHA": SHA}, {}, {"HEAD_SHA": newer, "SUPERSEDED_GATE": "0"}):
            with self.subTest(env=env):
                code, verdict, reads = self.run_step(self.reply("superseded"), WAIT_SECONDS="400", **env)
                self.assertEqual((code, verdict, len(reads)), (0, "unavailable", 1))
        release = workflow_job("release-compile")["if"]
        self.assertIn("needs.release-compile-fast.outputs.verdict == 'unavailable'", release)

    def test_a_gateway_runner_submits_its_own_check_and_never_reads_the_result(self):
        # No client on this stand-in gateway: the existing path's unavailable, with no result read.
        code, verdict, reads = self.run_step(self.reply("pass"), gateway="glaeda-gateway-xcode-26.6")
        self.assertEqual((code, verdict, reads), (0, "unavailable", []))

    def test_a_service_down_after_the_probes_hands_off_after_the_bound(self):
        code, verdict, reads = self.run_step(self.reply("pass"), virtual_time=True,
                                             CODES="530", BAD_BOUND="3", READ_GAP="1")
        self.assertEqual((code, verdict), (0, "unavailable"))
        self.assertEqual([int(read.rsplit("=", 1)[1]) for read in reads], [1, 1])
        self.assertEqual(self.waits, ["1", "1"])
        self.assertIn("HTTP 530 for 2 s", self.stdout)
        code, verdict, reads = self.run_step(self.reply("pass"), PROBE_CODE="530")
        self.assertEqual((code, verdict, reads), (0, "unavailable", []))

    def test_the_wait_fits_the_job(self):
        job = workflow_job("release-compile-fast")
        run = next(step["run"] for step in job["steps"] if step.get("id") == "compile")
        self.assertIn("WAIT_SECONDS:-1200", run)
        self.assertLessEqual(1200 + 120, job["timeout-minutes"] * 60 - 300)


def base_red_excuse():
    """scripts/ci/base_red_excuse.py, the consumer of the no-verdict descriptions."""
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    import base_red_excuse as module  # noqa: PLC0415
    return module


def handoff_job() -> dict:
    return workflow_job("compile-status-handoff")


class ResultsServer(http.server.ThreadingHTTPServer):
    """The results service and the statuses API on 127.0.0.1: every results read answers `code` (a 530 is the proxy
    saying the origin is down), every status post is kept."""

    def __init__(self, code: int):
        # probe_code: what the first two reads (the probes) answer, else `code`; stall: a later read never answers.
        self.code, self.probe_code, self.stall, self.posts, self.reads, self.tip_reads = code, None, False, [], [], []
        self.release = threading.Event()
        server = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                if self.path.endswith("&phase=tip"):  # a PR head's tip read comes before the probes: kept apart
                    server.tip_reads.append(self.path)
                    self.send_response(server.code)
                    self.end_headers()
                    return
                server.reads.append(self.path)
                probe = len(server.reads) <= 2  # the step's two probes come first
                if server.stall and not probe:
                    server.release.wait(60)  # a stalled response: the connection open, no answer
                    return
                self.send_response(server.probe_code if probe and server.probe_code else server.code)
                self.send_header("Content-Type", "text/html")
                self.end_headers()
                self.wfile.write(b"<html>error code: 1033</html>")

            def do_POST(self):
                server.posts.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
                self.send_response(201)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b"{}")

        super().__init__(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.server_address[1]}"


@unittest.skipUnless(shutil.which("jq") and shutil.which("curl"), "jq or curl is not installed")
class ResultsServiceDown(unittest.TestCase):
    """The stop condition of the change, end to end with the real curl: a head whose results service answers 530
    gets a verdict from the fallback Release compile, not "No compile result for this head in 40 minutes"."""

    def setUp(self):
        self.server = ResultsServer(530)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.addCleanup(self.server.release.set)

    def bash(self, script: str, **env: str) -> tuple[int, str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp, "output")
            done = busy_host.run(
                ["bash", "-e", "-c", script], capture_output=True, text=True, hang_guard=120,
                env={"PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "GITHUB_OUTPUT": str(output), "GH_TOKEN": "t",
                     "SHA": SHA, "REPO": REPO, "API": f"{self.server.url}/repos/{REPO}",
                     "RUN_URL": "https://github.com/run/1", "RESULTS": f"{self.server.url}/v1", **env})
            return done.returncode, done.stdout, without_no_state(output.read_text() if output.exists() else "")

    def compile_status(self, **env: str) -> tuple[int, str, str]:
        return self.bash(step_script(), PROBE_GAP="1", READ_GAP="1", **env)

    def handoff(self, down: str, fast: str, mac: str) -> tuple[int, str, str]:
        script = main_step(handoff_job())["run"]
        return self.bash(script, DOWN=down, FAST=fast, MAC=mac)

    def test_a_pull_request_with_a_fallback_gets_the_fallbacks_verdict(self):
        with busy_host.StallWatch() as watch:
            code, _, output = self.compile_status(FALLBACK="true", PR="40600")
        self.assertLess(watch.running(), 15)  # two probes 1 s apart, not 40 minutes
        self.assertEqual(code, 0)
        self.assertEqual(output.strip(), "handoff=HTTP 530")
        self.assertEqual(len(self.server.reads), 2)
        self.assertTrue(all(read.endswith("&pr=40600&wait=1") for read in self.server.reads), self.server.reads)
        self.assertEqual(self.server.tip_reads, [f"/v1/{SHA}?repo=manaflow-ai%2Fcmux&pr=40600&phase=tip"])
        self.assertEqual([p["state"] for p in self.server.posts], ["pending", "pending"])
        down = output.strip().split("=", 1)[1]
        # A fallback's red is a red (exit 1); with no fallback run it is the needs_verdict rule's no verdict (exit 3),
        # never the PR's own red.
        for fast, mac, state, exit_code in (("skipped/", "success", "success", 0),
                                            ("skipped/", "failure", "failure", 1),
                                            ("success/unavailable", "success", "success", 0),
                                            ("success/pass", "skipped", "success", 0),
                                            ("failure/fail", "skipped", "failure", 1),
                                            ("skipped/", "skipped", "error", 3),
                                            ("skipped/", "cancelled", "error", 3)):
            with self.subTest(fast=fast, mac=mac):
                code, stdout, _ = self.handoff(down, fast, mac)
                post = self.server.posts[-1]
                self.assertEqual((post["state"], post["context"], code), (state, "cmux-next/compile", exit_code))
                self.assertEqual("::error::no verdict: " in stdout, state == "error")
                self.assertNotIn("did not compile", post["description"])
                self.assertLessEqual(len(post["description"]), 140)
                if state == "error":
                    self.assertIn("re-run all jobs", post["description"])
                    self.assertTrue(base_red_excuse().COMPILE_STATUS_NO_VERDICT.match(post["description"]))

    def test_a_pull_request_with_no_fallback_hands_off_to_the_overflow_compile(self):
        """2026-11-10 19:51Z: this failed the job on every pull request while the controller was down. The overflow
        compile posts the head's verdict; until then cmux-next/compile is pending (never a pass) and the job is green."""
        code, stdout, output = self.compile_status(FALLBACK="false", PR="40742")
        self.assertEqual((code, output), (0, ""))
        self.assertEqual([p["state"] for p in self.server.posts], ["pending", "pending"])
        said = self.server.posts[-1]["description"]
        self.assertTrue(said.startswith("[overflow] Results service down (HTTP 530); "), said)
        self.assertLessEqual(len(said), 140)
        self.assertFalse(base_red_excuse().COMPILE_STATUS_NO_VERDICT.match(said))
        self.assertIn("the overflow compile posts cmux-next/compile", stdout)

    def test_a_push_with_no_fallback_says_no_verdict(self):
        """The overflow compile takes only pull request heads: a push with no fallback whose branch head is not read
        as moved on (here the gate off, so no real `git ls-remote`) still says no verdict and fails."""
        code, stdout, output = self.compile_status(FALLBACK="false", SUPERSEDED_GATE="0")
        self.assertEqual((code, output), (1, ""))
        self.assertEqual([p["state"] for p in self.server.posts], ["pending", "error"])
        self.assertIn("no fallback compile runs here, re-run this job", self.server.posts[-1]["description"])
        self.assertRegex(stdout, NO_VERDICT_LINE)
        # base_red_excuse.py judges it no verdict (another compile's pass at the head may stand in), not a compile red.
        self.assertTrue(base_red_excuse().COMPILE_STATUS_NO_VERDICT.match(self.server.posts[-1]["description"]))

    def test_a_stalled_response_hands_off_at_the_bound(self):
        """A service that takes the connection and never answers: the read gets --max-time of what is left of the
        bound, not a 30-minute long poll, and the step hands off when it expires."""
        self.server.stall, self.server.probe_code = True, 404
        with busy_host.StallWatch() as watch:
            code, _, output = self.compile_status(FALLBACK="true", BAD_BOUND="4")
        self.assertLess(watch.running(), 15)
        self.assertEqual(code, 0)
        self.assertRegex(output.strip(), r"^handoff=HTTP 000 for [3-9] s$")
        self.assertEqual([p["state"] for p in self.server.posts], ["pending", "pending"])
        step = next(step for step in workflow_job("release-compile-fast")["steps"] if step.get("id") == "compile")
        self.server.reads.clear()
        with busy_host.StallWatch() as watch:
            code, _, output = self.bash(step["run"], REF=SHA, GATEWAY="", PROBE_GAP="1", BAD_BOUND="4", SUPERSEDED_GATE="0")
        self.assertLess(watch.running(), 15)
        self.assertEqual((code, output.strip()), (0, "verdict=unavailable"))

    def test_the_fast_checks_route_hands_the_push_to_the_mac(self):
        step = next(step for step in workflow_job("release-compile-fast")["steps"] if step.get("id") == "compile")
        code, _, output = self.bash(step["run"], REF=SHA, GATEWAY="", PROBE_GAP="1", SUPERSEDED_GATE="0")
        self.assertEqual((code, output.strip()), (0, "verdict=unavailable"))

    def test_the_handoff_job_waits_on_the_fallback_and_checks_out_only_step_scripts(self):
        j = handoff_job()
        self.assertEqual(j["needs"], ["compile-status", "release-compile-fast", "release-compile", "release-compile-fleet"])
        # The PR fleet step's verdict stands in for the Mac result when that step gave one.
        mac = next(step["env"]["MAC"] for step in j["steps"] if "MAC" in step.get("env", {}))
        self.assertIn("needs.release-compile-fleet.outputs.verdict == 'pass' && 'success'", mac)
        self.assertIn("needs.release-compile-fleet.outputs.verdict == 'fail' && 'failure'", mac)
        self.assertTrue(mac.endswith("|| needs.release-compile.result }}"))
        self.assertIn("needs.compile-status.outputs.handoff != ''", j["if"])
        self.assertIn("always()", j["if"])
        assert_only_step_scripts_checked_out(self, j)
        self.assertNotEqual(j["name"], job()["name"])  # one check run per name: the gate's red stays compile-status's


def assert_only_step_scripts_checked_out(case: unittest.TestCase, j: dict) -> None:
    """#69420: the job reads its step scripts from a sparse scripts/ci checkout, no credentials kept; nothing else."""
    case.assertEqual(j["permissions"], {"contents": "read"})
    checkouts = [step for step in j["steps"] if "actions/checkout" in str(step.get("uses", ""))]
    # One checkout, plus at most its retry (#70160: runs only when the first one failed).
    case.assertIn(len(checkouts), (1, 2))
    case.assertNotIn("if", checkouts[0])
    for retry in checkouts[1:]:
        case.assertEqual(retry.get("if"), CHECKOUT_FAILED)
    for checkout in checkouts:
        case.assertEqual(checkout["with"]["sparse-checkout"].split(), ["scripts/ci"])
        case.assertIs(checkout["with"]["persist-credentials"], False)


# Our own endpoints: a cmux.com host, named in the curl or through a variable this workflow sets to one.
FIRST_PARTY_URL = re.compile(r"https?://[\w.-]*cmux\.com\b")
OWN_BOUND = 300  # seconds: a read of our own service hands off after this, as compile-status does


SHELL_SEPARATORS = {";", "&&", "||", "|", "&", ";;", "|&"}


def shell_tokens(text: str) -> list[str]:
    """One shell line's words, as a shell splits them: any run of spaces or tabs, quotes removed, `;`, `&&`, `|` apart.
    Comments and command substitutions are taken out first (split_substitutions)."""
    try:
        lex = shlex.shlex(text, posix=True, punctuation_chars=";&|")
        lex.whitespace_split = True
        lex.commenters = ""  # split_substitutions drops comments as a shell does; shlex would cut `${#x}` at its `#`
        return list(lex)
    except ValueError:  # an unbalanced quote (a `"$(` that the next line closes): words without quotes still serve
        return shell_tokens(re.sub(r"""["']""", " ", text))


SUBSTITUTION = "__substitution__"


def split_substitutions(text: str) -> tuple[str, list[str]]:
    """The line with each outermost command substitution (`$(...)`, a backquoted command) replaced by one plain word,
    and the commands they hold. A substitution is its own command: its curl keeps its own arguments, and the command
    around it keeps its words (`curl -H "$(printf x)" --retry 3` is one curl with --retry; Codex on #40717). One that
    the line does not close runs to the end of the line. A `#` that starts a word outside quotes ends the line first, so
    a substitution in a comment runs nothing (Codex on #40725)."""
    outer, bodies, i, quote = [], [], 0, ""
    while i < len(text):
        c = text[i]
        if quote == "'":
            quote = "" if c == "'" else quote
        elif c == "\\" and i + 1 < len(text):
            outer.append(text[i:i + 2])
            i += 2
            continue
        elif c == "'" and not quote:
            quote = "'"
        elif c == '"':
            quote = "" if quote == '"' else '"'
        elif c == "#" and not quote and (i == 0 or text[i - 1] in " \t;&|("):
            break  # a comment: the rest of the line, substitutions in it included, runs nothing
        elif text.startswith("$(", i) and not text.startswith("$((", i) or c == "`":
            end = matching_close(text, i)
            bodies.append(text[i + (1 if c == "`" else 2):end])
            outer.append(SUBSTITUTION)
            i = end + 1
            continue
        outer.append(c)
        i += 1
    return "".join(outer), bodies


def matching_close(text: str, start: int) -> int:
    """Where the substitution opening at `start` ends (its `)` or closing backquote), or the end of the line."""
    if text[start] == "`":
        close = text.find("`", start + 1)
        return close if close >= 0 else len(text)
    depth, i, quote = 1, start + 2, ""
    while i < len(text):
        c = text[i]
        if quote == "'":
            quote = "" if c == "'" else quote
        elif c == "\\":
            i += 1
        elif text.startswith("$(", i) and not text.startswith("$((", i):  # a nested one: its own quoting
            i = matching_close(text, i) + 1
            continue
        elif c == '"':
            quote = "" if quote else '"'
        elif c == "'" and not quote:
            quote = "'"
        elif c == "(" and not quote:
            depth += 1
        elif c == ")" and not quote:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return len(text)


def logical_lines(text: str) -> list[tuple[int, str]]:
    """(first line number, text) per shell line, each backslash continuation joined to its line. Lines are lexed one by
    one, so a `#` comment ends at its own line (shlex reads one to the end of its input: LW#4170)."""
    lines, out, i = text.splitlines(), [], 0
    while i < len(lines):
        start, line = i + 1, lines[i]
        while re.search(r"(?<!\\)\\$", line) and i + 1 < len(lines):
            i += 1
            line = line[:-1] + " " + lines[i]
        out.append((start, line))
        i += 1
    return out


def curl_calls(text: str) -> list[tuple[int, list[str], list[str]]]:
    """(line, the words before curl in its command, curl's own arguments) for each curl the shell text runs."""
    calls = []
    for line, logical in logical_lines(text):
        commands, pending = [], [logical]
        while pending:  # the line, then each substitution in it, nested ones included
            outer, bodies = split_substitutions(pending.pop())
            commands.append(outer)
            pending += bodies
        command: list[str] = []
        for word in [w for outer in commands for w in [*shell_tokens(outer), ";"]]:
            if word not in SHELL_SEPARATORS:
                command.append(word)
                continue
            for k, w in enumerate(command):
                if w == "curl" or w.endswith("/curl"):
                    calls.append((line, command[:k], command[k + 1:]))
                    break
            command = []
    return calls


# curl's options that take a value, short and long, so the words after them are values and not options (a subset: the
# ones these scripts use, and every one that bounds time or retries).
CURL_SHORT_VALUE = set("AbcCdDeEFhHKmoPQrTuUwxXyYz")
CURL_LONG = {"-m": "--max-time"}


def curl_options(args: list[str]) -> dict[str, list[str]]:
    """Each long option curl is given, with its values: `--retry 5`, `--retry=5`, `-m 30`, `-m30` and a combined
    `-fsSm 30` all read as the option and its value. A short option that takes a value ends a combined group."""
    options: dict[str, list[str]] = {}
    i = 0
    while i < len(args):
        word = args[i]
        if word.startswith("--") and len(word) > 2:
            name, eq, value = word.partition("=")
            if not eq and i + 1 < len(args) and not args[i + 1].startswith("-"):
                value, i = args[i + 1], i + 1
            options.setdefault(name, []).append(value)
        elif word.startswith("-") and len(word) > 1:
            for j, letter in enumerate(word[1:], 1):
                if letter in CURL_SHORT_VALUE:
                    rest = word[j + 1:]
                    if not rest and i + 1 < len(args):
                        rest, i = args[i + 1], i + 1
                    options.setdefault(CURL_LONG.get(f"-{letter}", f"-{letter}"), []).append(rest)
                    break
        i += 1
    return options


def literal(values: list[str] | None) -> int | None:
    """The option's last value when it is a literal whole number of seconds (curl reads the last one), else None."""
    return int(values[-1]) if values and re.fullmatch(r"\d+", values[-1]) else None


def outer_bound(prefix: list[str]) -> int | None:
    """N when the words before curl run it under a fixed total bound: `timeout [options] N curl` or perl's alarm,
    `perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' N curl` (macOS ships perl, not `timeout`)."""
    if len(prefix) >= 2 and re.fullmatch(r"\d+s?", prefix[-1]):
        seconds = int(prefix[-1].rstrip("s"))
        if prefix[-4:-1] in (["perl", "-e", "alarm shift; exec @ARGV"], ["perl", "-e", '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)']):
            return seconds
        if "timeout" in prefix:
            k = len(prefix) - 1 - prefix[::-1].index("timeout")
            between = prefix[k + 1:-1]
            j = 0
            while j < len(between) and between[j].startswith("-"):  # timeout's own options
                j += 2 if between[j] in ("-k", "-s") else 1
            if j == len(between):
                return seconds
    return None


def transfers(args: list[str]) -> list[list[str]]:
    """curl's arguments split at each --next (or -:): each transfer group takes its own --retry and time options."""
    groups = [[]]
    for word in args:
        if word in ("--next", "-:"):
            groups.append([])
        else:
            groups[-1].append(word)
    return groups


def group_retries(group: list[str]) -> bool:
    """Whether one transfer retries: its last --retry (the one curl uses) is anything but a literal 0 (a variable
    count may be anything)."""
    counts = curl_options(group).get("--retry", [])
    return bool(counts) and counts[-1] != "0"


def call_retries(args: list[str]) -> bool:
    return any(group_retries(group) for group in transfers(args))


def call_bound(prefix: list[str], args: list[str]) -> int | None:
    """The most seconds a retrying transfer of this curl can take, from literal values only; None when one of them has
    nothing that fixes its total.

    Only two shapes hold with Retry-After, which overrides --retry-delay (curl 8: a 503 with `Retry-After: 8` kept
    `--retry 2 --retry-delay 1 --max-time 1` busy 16 s, not the 3 s that count times delay gives): an outer bound on
    the whole command (`timeout N`, perl's alarm), or --retry-max-time N with --max-time M in the same transfer group,
    since curl sleeps for no retry that would pass N and each attempt stops at M, so it takes at most N + M.
    RetryAfterBound checks both against real curl."""
    outer = outer_bound(prefix)
    if outer is not None:
        return outer
    bounds = []
    for group in transfers(args):
        if not group_retries(group):
            continue
        options = curl_options(group)
        retry_max, max_time = literal(options.get("--retry-max-time")), literal(options.get("--max-time"))
        if retry_max is None or max_time is None:
            return None
        bounds.append(retry_max + max_time)
    return max(bounds, default=None)


def retrying(command: str) -> bool:
    return any(call_retries(args) for _, _, args in curl_calls(command))


def retry_bound(command: str) -> int | None:
    """call_bound of the first curl in a shell command."""
    _, prefix, args = curl_calls(command)[0]
    return call_bound(prefix, args)


def unbounded_retries(workflow: Path = WORKFLOW) -> list[str]:
    """Each retrying curl in cmux-next.yml, or in a scripts/cmux-next script it names, that nothing bounds in total, or
    that reads our own service and may outlast OWN_BOUND (cmux#40600: a 530 retried for the whole 40 minutes)."""
    text = workflow.read_text(encoding="utf-8")
    own_vars = {m.group(1) for m in re.finditer(r"^\s*([A-Za-z_]\w*):\s*\S*https?://[\w.-]*cmux\.com", text, re.M)}
    sources = [(workflow, text)] + [(ROOT / rel, (ROOT / rel).read_text(encoding="utf-8"))
                                    for rel in sorted(set(re.findall(r"scripts/cmux-next/[\w./-]+\.sh", text)))
                                    if (ROOT / rel).is_file()]
    found = []
    for path, body in sources:
        for line, prefix, args in curl_calls(body):
            if not call_retries(args):
                continue
            command = " ".join(args)
            own = bool(FIRST_PARTY_URL.search(command)) or any(re.search(rf"\$\{{?{name}\b", command) for name in own_vars)
            bound = call_bound(prefix, args)
            if bound is None or own and bound > OWN_BOUND:
                where = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
                found.append(f"{where}:{line}: a retrying curl "
                             + ("with no total bound (--retry-max-time N with --max-time M, or an outer `timeout N`; "
                                "Retry-After overrides --retry-delay, so a retry count bounds nothing)" if bound is None else
                                f"against our own service may retry for {bound} s, over {OWN_BOUND} s")
                             + (" against our own service: probe it and hand off on 000/52x/530 instead" if own else ""))
    return found


class UnboundedRetryDetector(unittest.TestCase):
    """The class of cmux#40600: a `curl --retry-all-errors` against our own endpoint retries a proxy's 530 until its
    caller's deadline. Any retrying curl has the same hole: a Retry-After header overrides --retry-delay, so only a total
    bound holds (RetryAfterBound). Run it against another copy with CMUX_NEXT_WORKFLOW=PATH."""

    def test_every_retrying_curl_is_bounded(self):
        self.assertEqual(unbounded_retries(), [])

    def test_the_detector_catches_the_shapes_it_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "w.yml")
            for text, bad in (
                ('RESULTS: https://gh-events.cmux.com/x\n  timeout "$left" curl -sS --retry 60 --retry-all-errors \\\n'
                 '    --retry-max-time "$left" "$RESULTS/a"\n', True),
                ('curl -fsSL --retry 5 --retry-all-errors https://ci-cache.cmux.com/a\n', True),
                ('timeout 900 curl --retry 3 --retry-all-errors https://gh-events.cmux.com/a\n', True),
                ('timeout 110 curl --max-time 30 --retry 2 --retry-delay 10 --retry-all-errors "$API/x"\n', False),
                # A retry count, a delay and a per-attempt --max-time bound nothing: Retry-After overrides the delay.
                ('curl --max-time 60 --retry 5 --retry-delay 3 --retry-all-errors "$@"\n', True),
                ('curl --max-time 20 --retry 3 --retry-delay 5 --retry-all-errors https://gh-events.cmux.com/a\n', True),
                ('curl -fL --retry 5 -o "$archive" "$url"\n', True),  # any --retry, not only --retry-all-errors
                ('curl --retry "${2:-0}" --max-time 3 "$u"\n', True),  # a count that is not a literal 0
                ('curl --max-time 60 --retry 5 --retry-max-time 300 --retry-all-errors "$@"\n', False),
                ('curl --max-time 20 --retry 3 --retry-max-time 200 https://gh-events.cmux.com/a\n', False),
                ('curl --max-time 20 --retry 3 --retry-max-time 600 https://gh-events.cmux.com/a\n', True),  # over 5 min
                ('curl --retry 3 --retry-max-time 300 "$u"\n', True),  # one attempt may hang: no --max-time
                ("perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 120 curl --retry 3 \"$u\"\n", False),
                ('curl --retry 0 "$u"\n', False),
                ('curl -sS --retry-all-errors "$url"\n', False),  # no --retry: curl retries nothing
                ('# curl --retry 5 in a comment\n', False),
                # Spacing and lines as a shell reads them (Codex on #40701): each was missed by a one-space regex.
                ('curl --max-time 20  --retry  5 "$u"\n', True),  # two spaces
                ('curl --max-time 20\t--retry\t5 "$u"\n', True),  # tabs
                ('curl --max-time 20 --retry \\\n    5 "$u"\n', True),  # a backslash continuation between flag and value
                ('curl --max-time 20 \\\n  --retry 5 \\\n  --retry-max-time 200 "$u"\n', False),
                # The forms curl accepts: --flag=value, -m for --max-time, a combined short group ending in -m.
                ('curl --retry=5 --max-time 20 "$u"\n', True),
                ('curl --retry=5 --max-time=20 --retry-max-time=200 "$u"\n', False),
                ('curl -fsS -m 20 --retry 5 --retry-max-time 200 "$u"\n', False),
                ('curl -fsSm20 --retry 5 --retry-max-time 200 "$u"\n', False),
                ('curl -fsSm 20 --retry 5 --retry-max-time 200 "$u"\n', False),
                ('curl --retry-delay 5 --retry-max-time 200 -m 20 "$u"\n', False),  # --retry-delay is no --retry
                ('curl -m "$t" --retry 5 --retry-max-time 200 "$u"\n', True),  # not a literal
                ('curl --retry 5 --max-time 20 "$u"  # --retry-max-time 200\n', True),  # a bound in a comment is none
                ('code="$(curl --retry 3 --max-time 5 "$u")"\n', True),  # inside a command substitution
                ('code="$(timeout 30 curl --retry 3 "$u")"\n', False),
                ('timeout -k 5 110 curl --retry 3 "$u"\n', False),
                ('timeout "$left" curl --retry 3 --max-time 5 "$u"\n', True),
                ('echo start; curl --retry 3 "$u" && echo done\n', True),  # one command among others
                # Command substitutions are commands of their own (Codex on #40717): neither the curl in one nor the
                # curl around one loses its arguments, at any depth, in $(...) or backquotes.
                ('code=$(curl --retry 3 --max-time 5 "$u")\n', True),
                ('code=$(timeout 30 curl --retry 3 "$u")\n', False),
                ('code=$(curl --retry 3 --max-time 5 --retry-max-time 60 "$u")\n', False),
                ('x=$(echo $(curl --retry 3 "$u"))\n', True),
                ('x="$(echo "$(curl --retry 3 "$u")")"\n', True),
                ('x=`curl --retry 3 "$u"`\n', True),
                ('curl -H "$(printf x)" --retry 3 "$u"\n', True),
                ("curl -H \"$(printf '%s' \"$(date)\")\" --retry 3 \"$u\"\n", True),
                ('curl -H "$(printf x)" --retry 3 --max-time 5 --retry-max-time 60 "$u"\n', False),
                ('curl -H `printf x` --retry 3 "$u"\n', True),
                ('curl -H "$(printf ")")" --retry 3 "$u"\n', True),  # a quoted paren inside closes nothing
                ('echo $((1 + 2)); curl --retry 3 "$u"\n', True),  # arithmetic is no substitution
                # curl uses the last --retry.
                ('curl --retry 5 --retry 0 "$u"\n', False),
                ('curl --retry 5 --retry=0 "$u"\n', False),
                ('curl --retry 0 --retry 5 "$u"\n', True),
                # A comment runs nothing, substitutions in it included (Codex on #40725).
                ('# code=$(curl --retry 3 "$u")\n', False),
                ('  # curl -H "$(printf x)" --retry 3 "$u"\n', False),
                ('echo ok # $(curl --retry 3 "$u")\n', False),
                ('echo ok; # `curl --retry 3 "$u"`\n', False),
                ('code=$(curl --retry 3 "$u") # bounded elsewhere\n', True),
                ('echo "#$(curl --retry 3 "$u")"\n', True),  # a # inside a word or quotes is no comment
                ('echo ${#x}; curl --retry 3 "$u"\n', True),
                # Each --next transfer group takes its own --retry and time options (Codex on #40725).
                ('curl --retry 3 --max-time 5 --retry-max-time 60 "$a" --next --retry 3 "$b"\n', True),
                ('curl --retry 3 "$a" --next --retry 0 "$b"\n', True),
                ('curl --retry 3 "$a" --next "$b"\n', True),
                ('curl "$a" --next --retry 3 --max-time 5 --retry-max-time 60 "$b"\n', False),
                ('curl --retry 3 --max-time 5 --retry-max-time 60 "$a" -: --retry 2 -m 5 --retry-max-time 30 "$b"\n',
                 False),
                ('curl --max-time 5 --retry-max-time 60 "$a" --next --retry 3 "$b"\n', True),  # bounds stay in their group
                ('timeout 60 curl --retry 3 "$a" --next --retry 3 "$b"\n', False),
            ):
                with self.subTest(text=text):
                    path.write_text(text)
                    self.assertEqual(bool(unbounded_retries(path)), bad, unbounded_retries(path))


class SubstitutionsAreCommands(unittest.TestCase):
    """Each curl keeps exactly its own arguments, whether it sits in a substitution or holds one (Codex on #40717)."""

    def test_each_curl_keeps_its_own_arguments(self):
        for text, args in (
            ('code=$(curl --retry 3 --max-time 5 "$u")', ["--retry", "3", "--max-time", "5", "$u"]),
            ('x="$(echo "$(curl --retry 3 "$u")")"', ["--retry", "3", "$u"]),
            ('x=`curl --retry 3 "$u"`', ["--retry", "3", "$u"]),
            ('curl -H "$(printf x)" --retry 3 "$u"', ["-H", SUBSTITUTION, "--retry", "3", "$u"]),
            ('curl -H "$(printf ")")" --retry 3 "$u"', ["-H", SUBSTITUTION, "--retry", "3", "$u"]),
            ("curl -H \"$(printf '%s' \"$(date)\")\" --retry 3 \"$u\"", ["-H", SUBSTITUTION, "--retry", "3", "$u"]),
        ):
            with self.subTest(text=text):
                self.assertEqual([found for _, _, found in curl_calls(text)], [args])


@unittest.skipUnless(shutil.which("curl") and shutil.which("timeout") and shutil.which("perl"), "curl, timeout or perl missing")
class RetryAfterBound(unittest.TestCase):
    """The detector's rule, checked against real curl and a local service that answers 503 with Retry-After: a retry
    count and delay bound nothing, while --retry-max-time with --max-time, `timeout N` and perl's alarm each hold."""

    def setUp(self):
        self.retry_after, self.stall = "4", False
        test = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_GET(self):
                if test.stall:
                    time.sleep(30)
                    return
                self.send_response(503)
                self.send_header("Retry-After", test.retry_after)
                self.send_header("Content-Length", "0")
                self.end_headers()

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_address[1]}/x"

    def took(self, *argv: str) -> float:
        with busy_host.StallWatch() as watch:
            busy_host.run([*argv, self.url], capture_output=True, hang_guard=60)
        return watch.running()

    def curl(self, *flags: str) -> list[str]:
        return ["curl", "-sS", "-o", "/dev/null", *flags]

    def test_a_retry_count_and_delay_bound_nothing(self):
        # 2 attempts of at most 1 s and one 1 s delay "bound" 3 s; Retry-After makes curl sleep 4 s instead.
        took = self.took(*self.curl("--max-time", "1", "--retry", "1", "--retry-delay", "1", "--retry-all-errors"))
        self.assertGreaterEqual(took, 4)
        self.assertEqual(retry_bound("curl --max-time 1 --retry 1 --retry-delay 1 --retry-all-errors"), None)

    def test_retry_max_time_with_max_time_holds_with_retry_after(self):
        for retry_after, stall in (("2", False), ("4", False), ("100", False), ("1", True)):
            with self.subTest(retry_after=retry_after, stall=stall):
                self.retry_after, self.stall = retry_after, stall
                flags = ("--max-time", "1", "--retry", "10", "--retry-delay", "1", "--retry-max-time", "3",
                         "--retry-all-errors")
                bound = retry_bound("curl " + " ".join(flags))
                self.assertEqual(bound, 4)
                self.assertLess(self.took(*self.curl(*flags)), bound + 1)

    def test_an_outer_bound_holds_with_retry_after(self):
        flags = ("--max-time", "1", "--retry", "5", "--retry-delay", "1", "--retry-all-errors")
        for outer in (["timeout", "3"], ["perl", "-e", '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)', "3"]):
            with self.subTest(outer=outer[0]):
                self.assertEqual(retry_bound(" ".join(outer[:2] + [f"'{outer[2]}'"] + outer[3:]
                                                      if outer[0] == "perl" else outer) + " curl " + " ".join(flags)), 3)
                self.assertLess(self.took(*outer, *self.curl(*flags)), 3.5)


class MovedStepScriptsFindTheirWrapper(unittest.TestCase):
    """A moved cmux-next step script runs two ways: as `bash -e scripts/ci/cmux-next-steps/X.sh` from the workspace
    root, and inlined by cmux_next_step_text as `bash -c` text, where ${BASH_SOURCE[0]} is empty. #68328 called
    timeout.sh as `$(dirname "${BASH_SOURCE[0]}")/../timeout.sh`, which the inlined copy resolved to ./../timeout.sh:
    every curl and ls-remote exited 127 and 40 of this file's tests went red on base. Name the wrapper from the
    workspace root (`bash scripts/ci/timeout.sh`), as compile-check-cmuxnext-fleet.sh does."""

    def test_no_moved_step_script_locates_files_through_bash_source(self):
        offenders = [f"{path.relative_to(ROOT)}:{number}: {line.strip()[:120]}"
                     for path in sorted((ROOT / "scripts/ci/cmux-next-steps").glob("*.sh"))
                     for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1)
                     if "BASH_SOURCE" in line and not line.lstrip().startswith("#")]
        self.assertEqual(offenders, [], "inlined as `bash -c`, ${BASH_SOURCE[0]} is empty: name the path from the "
                         "workspace root (scripts/ci/...)")


class CompileStatusWorkflowParseTests(unittest.TestCase):
    def test_moved_step_expansion_reuses_exact_text_and_tracks_dependencies(self):
        import cmux_next_step_text as steps
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            rel = "scripts/ci/cmux-next-steps/sample.sh"
            script = root / rel
            script.parent.mkdir(parents=True)
            manifest = root / steps.SLOW_CHECKS
            script.write_text("#!/bin/bash\n# header\necho one\n\ncat " + steps.SLOW_CHECKS + "\n")
            manifest.write_text("# header\nfirst-check\n\n")
            text = ("jobs:\n  first:\n    run: bash -e " + rel
                    + "\n  second:\n    steps:\n      - name: sample\n        run: bash -e ../" + rel + "\n")
            steps._inline_plan.cache_clear()
            steps._expanded_text.cache_clear()
            self.addCleanup(steps._inline_plan.cache_clear)
            self.addCleanup(steps._expanded_text.cache_clear)
            with mock.patch.object(steps, "ROOT", root):
                def reference(raw):
                    def old(match):
                        indent = match.group(1) + "  "
                        body = "".join(indent + line if line.strip() else line
                                       for line in steps.step_body(match.group(2)).splitlines(keepends=True))
                        return f"{match.group(1)}run: |\n{body.rstrip(chr(10))}"
                    return steps.STEP_CALL_LINE.sub(old, raw)

                expected = reference(text)
                with mock.patch.object(steps, "step_body", wraps=steps.step_body) as read:
                    first = steps.inline_steps(text)
                    self.assertEqual(first, expected)
                    self.assertIs(steps.inline_steps(text), first)
                    self.assertEqual(read.call_count, 2)  # one fresh body read per invocation, not per occurrence
                    self.assertEqual(steps._expanded_text.cache_info().misses, 1)
                manifest.write_text("second-check\n")
                updated = steps.inline_steps(text)
                self.assertEqual(updated, reference(text))
                self.assertNotEqual(updated, first)
                self.assertIn("second-check", updated)
                script.write_text("echo changed\n")
                self.assertEqual(steps.inline_steps(text), reference(text))
                edited = text.replace("first:", "renamed:")
                self.assertEqual(steps.inline_steps(edited), reference(edited))
                self.assertEqual(steps._expanded_text.cache_info().misses, 4)
                script.unlink()
                with self.assertRaises(FileNotFoundError):
                    steps.inline_steps(text)

    def test_selected_job_copy_is_isolated_without_copying_unrelated_jobs(self):
        class Unrelated:
            def __deepcopy__(self, memo):
                raise AssertionError("unrelated job was copied")

        with tempfile.TemporaryDirectory() as folder:
            workflow = Path(folder) / "workflow.yml"
            workflow.write_text("fixture", encoding="utf-8")
            shared = {"steps": [{"run": "echo original"}]}
            jobs = {"first": shared, "alias": shared, "unrelated": Unrelated()}
            with mock.patch.object(sys.modules[__name__], "inline_steps", side_effect=lambda raw: raw), \
                    mock.patch.object(sys.modules[__name__], "_parse_jobs", return_value=jobs):
                first = workflow_job("first", workflow)
                first["steps"][0]["run"] = "changed"
                self.assertEqual(workflow_job("first", workflow), shared)
                self.assertEqual(workflow_job("alias", workflow), shared)
                self.assertEqual(shared["steps"][0]["run"], "echo original")
                with self.assertRaises(KeyError):
                    workflow_job("missing", workflow)

    def test_expanded_content_cache_preserves_semantics_and_isolation(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            workflow = root / "workflow.yml"
            script = root / "step.sh"
            text = "jobs:\n  first: &job\n    if: true\n    run: SCRIPT\n  second: *job\n"
            workflow.write_text(text, encoding="utf-8")
            script.write_text("echo one", encoding="utf-8")

            def expand(raw):
                return raw.replace("SCRIPT", script.read_text(encoding="utf-8"))

            _parse_jobs.cache_clear()
            self.addCleanup(_parse_jobs.cache_clear)
            with mock.patch.object(sys.modules[__name__], "inline_steps", side_effect=expand):
                expected = yaml.safe_load(expand(text))["jobs"]
                first = workflow_jobs(workflow)
                self.assertEqual(first, expected)
                first["first"]["run"] = "changed by caller"
                self.assertEqual(workflow_jobs(workflow), expected)
                info = _parse_jobs.cache_info()
                self.assertEqual((info.hits, info.misses), (1, 1))
                script.write_text("echo two", encoding="utf-8")
                self.assertEqual(workflow_jobs(workflow)["second"]["run"], "echo two")
                self.assertEqual(_parse_jobs.cache_info().misses, 2)
                workflow.write_text(text.replace("if: true", "if: false"), encoding="utf-8")
                self.assertIs(workflow_jobs(workflow)["first"]["if"], False)
                self.assertEqual(_parse_jobs.cache_info().misses, 3)


if __name__ == "__main__":
    unittest.main()
