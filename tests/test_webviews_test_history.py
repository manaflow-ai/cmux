#!/usr/bin/env python3
"""scripts/ci/webviews_test_history.py keeps the base's recent webview verdicts and names the tests that flip.

A pull request fails only on webview tests its base replay passes, and that replay runs each red file
once. agent-pane-suggested-tasks failed now and then on feat-cmux-next and passed the replay by chance:
it was a new red on 9 of 40 sampled red pull request runs (2026-10-30). The history names such a test
so guards_new_reds.py --flaky keeps it a warning, while a test a push really broke stays the change's.
"""
import io
import os
import itertools
import json
import multiprocessing
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import contextlib
import functools
import traceback
import unittest
import zipfile


def _safe_load_yaml(stream):
    import yaml  # noqa: PLC0415

    return yaml.load(stream, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/webviews_test_history.py"
WORKFLOW = ROOT / ".github/workflows/ci-web.yml"
sys.path.insert(0, str(ROOT / "scripts/ci"))
import webviews_test_history as history  # noqa: E402
import one_linux_label  # noqa: E402


@functools.lru_cache(maxsize=1)
def _workflow_doc() -> dict:
    return _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))


def _run_history_cli(*args: str, check: bool = False) -> subprocess.CompletedProcess[str]:
    out = io.StringIO()
    err = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        try:
            rc = history.main(list(args))
            if rc is None:
                rc = 0
        except SystemExit as exc:
            rc = exc.code if isinstance(exc.code, int) else (1 if exc.code else 0)
        except Exception:
            err.write(traceback.format_exc())
            rc = 1
    res = subprocess.CompletedProcess([sys.executable, str(SCRIPT), *args], rc, out.getvalue(), err.getvalue())
    if check and rc != 0:
        raise subprocess.CalledProcessError(rc, res.args, output=res.stdout, stderr=res.stderr)
    return res
# Leo, 2026-12-06: Linux CI is owned first and overflows through vars.CI_OVERFLOW_LINUX (#75392, #76204). cmux-infra#3491
# put the switch in CANONICAL; this repository's pinned copy follows at the next ci-infra pin bump, so the routed
# form is built from the copy's own parts and holds before and after it.
# ci-web.yml routes a fork's pull request to GitHub-hosted Ubuntu, not RFD 0272's pool pick (FORK_PR): its jobs
# carry no secret and the fork asserts below read ubuntu-24.04.
ROUTED_LINUX = (f"${{{{ {one_linux_label.OWNER_GUARD} || {one_linux_label.FORK_PR_TEST} && 'ubuntu-24.04' || "
                f"{getattr(one_linux_label, 'OVERFLOW', 'vars.CI_OVERFLOW_LINUX')} || '{one_linux_label.LABEL}' }}}}")
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

FILE = "test/agent-pane-suggested-tasks.test.ts"
TEST = f"{FILE} > sends the image"

SAME_REPO, FORK = "manaflow-ai/cmux", "someone/cmux"
WEBVIEW_JOBS = ("react-apps-check-shard", "react-apps-base-early", "react-apps-base-check")


POOLS = {"linux_4": "blacksmith-4vcpu-ubuntu-2404"}


def evaluate(expression, context: dict[str, str], pools: dict[str, str] = POOLS):
    """A GitHub expression of ==, !=, &&, ||, contains() and quoted strings over `github.*`, `vars.*` and
    `fromJSON(vars.RUNNER_POOLS).<pool>`, in Python. A name the context lacks is '' (an unset variable); a pool the
    map lacks raises KeyError, so a read of any other pool (linux_16) fails the test that evaluates it."""
    body = str(expression).strip()
    if not body.startswith("${{"):
        return body
    body = body.removeprefix("${{").removesuffix("}}")
    body = re.sub(r"fromJSON\(vars\.RUNNER_POOLS\)\.(\w+)", lambda m: repr(pools[m.group(1)]), body)
    body = re.sub(r"\b(?:github|vars)(?:\.[A-Za-z_][\w-]*)+", lambda m: repr(context.get(m.group(0), "")), body)
    return eval(body.replace("&&", " and ").replace("||", " or "), {"__builtins__": {}},  # noqa: S307
                {"contains": lambda haystack, needle: needle in haystack})


def event(kind: str, owner="manaflow-ai", head=SAME_REPO, **extra) -> dict[str, str]:
    context = {"github.repository_owner": owner, "github.repository": f"{owner}/cmux", "github.event_name": kind}
    if kind == "pull_request":
        context["github.event.pull_request.head.repo.full_name"] = head
    return {**context, **extra}


EVENTS = {
    "push": event("push"),
    "same-repository pull request": event("pull_request"),
    "fork pull request": event("pull_request", head=FORK),
    "fork repository": event("push", owner="someone"),
}
# cmux-linux, the one Linux label (scripts/ci/one_linux_label.py), sizes itself by load; its smallest member is
# taken as 4 vCPU, so the minutes below hold even when a shard lands on one.
VCPU = {"cmux-linux": 4, "blacksmith-2vcpu-ubuntu-2404": 2, "blacksmith-4vcpu-ubuntu-2404": 4, "blacksmith-16vcpu-ubuntu-2404": 16,
        "ubuntu-24.04": 4}


class ShardSize(unittest.TestCase):
    """The head shards' widths are declared for 16 vCPU (8 jobs, 4 dev-server files). On 2026-11-18 the pool writer
    marked 8, 16 and 32 vCPU dead and RUNNER_POOLS.linux_16 held 4, then 2 vCPU: every shard of run 44249075431
    (attempt 2) and shards 1, 4, 6 and 8 of run 44258208231 ran 8 files at once on 2 cores into the 40 min limit, and
    run 44304196887's attempt 2 shards queued over an hour on 2 vCPU. The jobs now read the 4 vCPU pool (linux_4, which
    the pool writer keeps on a member that starts jobs), run at the share of the widths the runner has, and get the
    minutes that takes."""

    # About 690 s of tests a shard at 16 vCPU (run 43342256133's manifest split 12 ways) and 8 min for setup,
    # uploads and the slack the retries leave.
    TESTS_AT_16 = 690
    SETUP = 8 * 60

    def setUp(self):
        self.jobs = _workflow_doc()["jobs"]
        self.shard = self.jobs["react-apps-check-shard"]
        self.test_step = next(s for s in self.shard["steps"] if s["name"] == "Test webviews")

    def test_the_webview_jobs_take_the_one_linux_label(self):
        # Leo, 2026-11-20: no workflow sizes its CI; every own-branch run takes cmux-linux, a fork GitHub-hosted Ubuntu.
        for name in WEBVIEW_JOBS:
            runs_on = self.jobs[name]["runs-on"]
            self.assertNotIn("linux_16", runs_on, name)
            # The React shards take the one label, behind the overflow switch (#75392); a Freestyle react runner is the
            # scheduler relabeling, not a variable.
            self.assertEqual(runs_on, ROUTED_LINUX, name)
            overflow = dict(EVENTS["push"], **{"vars.CI_OVERFLOW_LINUX": "overflow-linux"})
            self.assertEqual(evaluate(runs_on, overflow), "overflow-linux", name)
            self.assertEqual(evaluate(runs_on, EVENTS["push"]), "cmux-linux", name)
            self.assertEqual(evaluate(runs_on, EVENTS["same-repository pull request"]), "cmux-linux", name)
            self.assertEqual(evaluate(runs_on, EVENTS["fork pull request"]), "ubuntu-24.04", name)
            self.assertEqual(evaluate(runs_on, EVENTS["fork repository"]), "ubuntu-24.04", name)

    def test_a_post_merge_batch_shard_reads_the_owned_runner(self):
        """Run 44990794651's batch shards read linux_4 (a workflow_dispatch is neither a push nor a pull request) and
        ran 39-71 min of tests each on 4 vCPU, about 722 runner-minutes a run; they read the owned gate runner, and
        since scripts/ci/one_linux_label.py every same-repository run takes the one owned Linux label, cmux-linux."""
        runs_on = self.shard["runs-on"]
        for mode in ("batch", "probe", ""):
            dispatch = event("workflow_dispatch", **{"github.event.inputs.mode": mode,
                                                    "vars.CI_LINUX_GATE_OWNED_RUNNER": "glaeda-linux-gate"})
            self.assertEqual(evaluate(runs_on, dispatch), "cmux-linux", mode)

    def test_each_runner_gets_minutes_for_its_share_of_the_work(self):
        for label, context in EVENTS.items():
            runner = evaluate(self.shard["runs-on"], context)
            minutes = evaluate(self.shard["timeout-minutes"], context)
            vcpu = VCPU[runner]
            need = self.TESTS_AT_16 * max(1, 16 / vcpu) + self.SETUP
            self.assertGreaterEqual(minutes * 60, need * 1.25, f"{label} on {runner}: {minutes} min")
        self.assertEqual(evaluate(self.shard["timeout-minutes"], EVENTS["fork pull request"]), 90)
        # While the pool holds 2 vCPU, a shard runs 1 file at a time and gets the minutes for that.
        small = {"linux_4": "blacksmith-2vcpu-ubuntu-2404"}
        for label in ("push", "same-repository pull request"):
            runner = evaluate(self.shard["runs-on"], EVENTS[label], small)
            minutes = evaluate(self.shard["timeout-minutes"], EVENTS[label], small)
            need = self.TESTS_AT_16 * 16 / VCPU[runner] + self.SETUP
            self.assertGreaterEqual(minutes * 60, need * 1.25, f"{label} on {runner}: {minutes} min")

    def test_the_test_step_reads_the_jobs_minutes_and_its_declared_size(self):
        env = self.test_step["env"]
        self.assertEqual(env["CMUX_WEB_TEST_JOB_MINUTES"], self.shard["timeout-minutes"])
        self.assertNotIn("CMUX_WEB_TEST_RETRY_DEADLINE", env)
        self.assertIn("left=$(( job_started + CMUX_WEB_TEST_JOB_MINUTES * 60 - 480 - now ))", self.test_step["run"])
        self.assertEqual(env["CMUX_WEB_TEST_JOBS"], "8")
        self.assertEqual(env["CMUX_WEB_TEST_SIZED_FOR_VCPU"], "16")
        early = next(s for s in self.jobs["react-apps-base-early"]["steps"] if s["name"] == "Run the base reds")
        self.assertEqual(early["env"]["CMUX_WEB_TEST_SIZED_FOR_VCPU"], env["CMUX_WEB_TEST_SIZED_FOR_VCPU"])


def runs(*verdicts, keys=None):
    """One run per verdict: True green, False the test red, None the file timed out, "-" not run. `keys` gives each
    run's inputs key (default: all the same inputs)."""
    out = []
    for i, verdict in enumerate(verdicts):
        found = {} if verdict == "-" else {FILE: False} if verdict is None else {TEST: False} if verdict is False else {FILE: True}
        out = history.record(out, f"sha{i}", 1000 + i, found, keys[i] if keys else "same") if found else out
    return out


class Flaky(unittest.TestCase):
    def test_a_test_that_passes_and_fails_on_the_same_inputs_is_flaky(self):
        # agent-pane-suggested-tasks: base runs 41075124126 red and 41075808917 green on the same webview tree.
        self.assertEqual(history.flaky(runs(True, True, False, True, True)), [TEST])
        self.assertEqual(history.flaky(runs(False, False, True, False), [TEST]), [TEST])
        self.assertEqual(history.flaky(runs(True, False, keys=["a", "a"])), [TEST])

    def test_a_break_and_its_revert_are_not_flaky(self):
        # A working commit, a broken one and its revert: green, red, green, each on its own inputs (review, 10-30).
        self.assertEqual(history.flaky(runs(True, False, True, keys=["w", "x", "w"])), [])
        self.assertEqual(history.flaky(runs(True, False, True, keys=["w", "x", "r"])), [])
        # Pushes that change no webview input in between still follow the code.
        self.assertEqual(history.flaky(runs(True, True, False, False, True, True, keys="wwxxrr")), [])

    def test_a_red_that_comes_back_after_a_green_is_flaky_on_any_inputs(self):
        # send-stream-motion, 2026-11-08: nearly every feat-cmux-next push changed a webview input, so its reds and
        # greens never shared an inputs key, and its replay charged it to unrelated pull requests (#37286, #36911).
        self.assertEqual(history.flaky(runs(True, False, True, False, True, keys="abcde")), [TEST])
        self.assertEqual(history.flaky(runs(False, True, False, keys="abc"), [TEST]), [TEST])
        # A run the file missed, or a timeout that names no test, does not split one red stretch in two.
        self.assertEqual(history.flaky(runs(True, False, "-", None, False, True, keys="abcdef")), [])

    def test_a_test_whose_file_flakes_through_its_siblings_is_flaky_once_it_failed_on_the_base(self):
        # send-stream-motion, 2026-11-08: send, steer and tools share one assertion and fail now and then, one on one
        # run and another on the next. send failed on one base push only; #37286's replay passed it and failed steer.
        stream = "test/send-stream-motion.test.ts"
        send, steer, tools = (f"{stream} > {s}: the default follow motion" for s in ("send", "steer", "tools"))
        found = []
        for i, red in enumerate([[], [steer], [], [send], [], [tools], []]):
            found = history.record(found, f"sha{i}", 1000 + i, {stream: True, **{n: False for n in red}}, f"k{i}")
        self.assertEqual(history.flaky(found, [send, steer, tools]), [send, steer, tools])
        # A test of that file that never failed on the base stays the change's.
        self.assertEqual(history.flaky(found, [f"{stream} > with motion off"]), [])
        # One sibling broken once and fixed is one red stretch: not a flaky file.
        once = history.record(history.record(history.record([], "a", 1, {stream: True}, "a"), "b", 2,
                                             {stream: True, send: False}, "b"), "c", 3, {stream: True}, "c")
        self.assertEqual(history.flaky(once, [send]), [])

    def test_a_break_that_holds_is_not_flaky(self):
        self.assertEqual(history.flaky(runs(True, True, False, False, keys="wwxx")), [])

    def test_a_timed_out_file_says_nothing_about_its_tests(self):
        # The timed-out run shares the red run's inputs but names no test: no green to set against the red.
        self.assertEqual(history.flaky(runs(True, None, False, keys="abb"), [TEST]), [])
        self.assertEqual(history.verdicts(runs(True, None, True), TEST), [("same", True), ("same", True)])

    def test_a_file_that_times_out_now_and_then_is_flaky_as_a_file(self):
        self.assertEqual(history.flaky(runs(True, None, True), [FILE]), [FILE])
        # A run that failed with named tests did not time out: the file-level verdict is green there.
        self.assertEqual([ok for _, ok in history.verdicts(runs(False, None, False), FILE)], [True, False, True])

    def test_runs_without_the_file_are_skipped(self):
        self.assertEqual(history.flaky(runs(True, "-", False)), [TEST])

    def test_only_the_names_asked_about(self):
        self.assertEqual(history.flaky(runs(True, False, True), ["test/other.test.ts > x"]), [])


class Known(unittest.TestCase):
    """react-apps-base-check reads a head red's base verdict from a push with the merge parent's inputs."""

    def test_a_red_green_on_every_push_with_the_same_inputs_is_the_changes(self):
        base, replay = history.known(runs(True, True), "same", {TEST: False, f"{FILE} > other": True})
        self.assertEqual((base, replay), ({TEST: True}, []))

    def test_the_newest_such_push_decides(self):
        self.assertEqual(history.known(runs(True, False), "same", {TEST: False}), ({TEST: False}, []))
        # One old red at the key (a flake) does not excuse a change once a newer push ran it green.
        self.assertEqual(history.known(runs(False, True), "same", {TEST: False}), ({TEST: True}, []))

    def test_other_inputs_or_a_timed_out_file_say_nothing_and_the_file_replays(self):
        self.assertEqual(history.known(runs(True, keys=["older"]), "same", {TEST: False}), ({}, [FILE]))
        self.assertEqual(history.known(runs(None), "same", {TEST: False}), ({}, [FILE]))
        self.assertEqual(history.known([], "same", {TEST: False}), ({}, [FILE]))

    def test_a_file_red_without_names_reads_the_files_own_verdict(self):
        self.assertEqual(history.known(runs(True, True), "same", {FILE: False}), ({FILE: True}, []))
        self.assertEqual(history.known(runs(None), "same", {FILE: False}), ({FILE: False}, []))

    def test_one_green_push_is_one_sample_and_the_file_replays(self):
        # cmux#41254 (run 43006460063): one green base sample of a test that flaps called its red the change's. A green
        # takes two pushes at the key; a red is answered by one (it only excuses, and flaky() still names a flip).
        self.assertEqual(history.known(runs(True), "same", {TEST: False}), ({}, [FILE]))
        self.assertEqual(history.known(runs(True), "same", {FILE: False}), ({}, [FILE]))
        self.assertEqual(history.known(runs(True, keys=["older"]) + runs(True), "same", {TEST: False}), ({}, [FILE]))
        self.assertEqual(history.known(runs(False), "same", {TEST: False}), ({TEST: False}, []))

    def test_a_file_no_such_push_ran_replays_and_a_file_one_ran_answers_every_name(self):
        other = "test/other.test.ts"
        pushes = history.record([], "sha0", 1000, {FILE: True, other: True}, "same")
        pushes = history.record(pushes, "sha1", 1001, {FILE: True, other: True}, "same")
        head = {TEST: False, f"{other} > x": False, f"{FILE} > new test": False}
        base, replay = history.known(pushes, "same", head)
        # FILE's "new test" is answered too (its file ran green); a red name the push never ran keeps the file
        # whole only when its file did not run.
        self.assertEqual(replay, [])
        self.assertEqual(base, {TEST: True, f"{other} > x": True, f"{FILE} > new test": True})
        pushes = history.record([], "sha0", 1000, {FILE: True}, "same")
        pushes = history.record(pushes, "sha1", 1001, {FILE: True}, "same")
        base, replay = history.known(pushes, "same", head)
        self.assertEqual((base, replay), ({TEST: True, f"{FILE} > new test": True}, [other]))


class HeldRedFiles(unittest.TestCase):
    """A pull request's shards leave files red on the base for a day to the batch runs (ci-web.yml, held-red-files)."""

    def pushes(self, *verdicts, start=0, step=3600 * 6):
        out = []
        for i, verdict in enumerate(verdicts):
            out = history.record(out, f"sha{i}", start + i * step, {TEST: False} if verdict is False else {FILE: True}, f"k{i}")
        return out

    def test_a_file_red_on_every_push_for_a_day_is_held(self):
        pushes = self.pushes(True, False, False, False, False, False)  # red from 6 h to 30 h
        self.assertEqual(history.held_red_files(pushes, 30 * 3600, 24),
                         [{"file": FILE, "first": "sha1", "hours": 24.0}])
        # Under a day red, a green on the newest push, off (0 h), or the change edits the file: it runs.
        self.assertEqual(history.held_red_files(pushes, 30 * 3600, 25), [])
        self.assertEqual(history.held_red_files(self.pushes(False, False, False, False, False, True), 30 * 3600, 24), [])
        self.assertEqual(history.held_red_files(pushes, 30 * 3600, 0), [])
        self.assertEqual(history.held_red_files(pushes, 30 * 3600, 24, {FILE}), [])

    def test_a_history_older_than_the_hours_holds_nothing(self):
        pushes = self.pushes(False, False, False, False, False, False)
        self.assertEqual(history.held_red_files(pushes, 30 * 3600 + 25 * 3600, 24), [])
        # Pushes newer than the merge parent are not read.
        self.assertEqual(history.held_red_files(pushes, 3 * 3600, 24), [])

    def test_the_command_writes_the_list(self):
        with tempfile.TemporaryDirectory() as tmp:
            path, out, changed = Path(tmp) / "h.json", Path(tmp) / "held", Path(tmp) / "changed"
            path.write_text(json.dumps({"runs": self.pushes(True, False, False, False, False, False)}), encoding="utf-8")
            changed.write_text("src/other.ts\n", encoding="utf-8")
            done = _run_history_cli("held-red-files", str(path), "--before", str(30 * 3600),
                                    "--hours", "24", "--changed", str(changed), "--out", str(out))
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(out.read_text(encoding="utf-8"), FILE + "\n")
            self.assertIn(f"HELD RED {FILE} since sha1", done.stdout)


class KnownHeldRed(unittest.TestCase):
    """A red no push at the merge parent's key answers, held red on the base's last pushes at any inputs, is a base red
    without a replay (job 137269052440: 0 answered at its key, 168 files replayed for 55 min)."""

    NOW = 1001 + 3600

    def test_red_on_the_last_two_pushes_at_other_inputs_is_a_base_red(self):
        pushes = runs(False, False, keys=["a", "b"])
        self.assertEqual(history.known(pushes, "same", {TEST: False}, now=self.NOW), ({TEST: False}, []))
        # A file that crashed on the base (a file-level red) holds red for the head's file-level red too.
        self.assertEqual(history.known(runs(None, None, keys=["a", "b"]), "same", {FILE: False}, now=self.NOW),
                         ({FILE: False}, []))

    def test_one_red_a_green_after_it_or_an_old_red_still_replays(self):
        for pushes in (runs(False, keys=["a"]), runs(False, True, keys=["a", "b"]), runs(True, False, keys=["a", "b"])):
            self.assertEqual(history.known(pushes, "same", {TEST: False}, now=self.NOW), ({}, [FILE]), pushes)
        # The newest red over a day before now: the base may have fixed it since.
        old = self.NOW + history.HELD_RED_AGE_S
        self.assertEqual(history.known(runs(False, False, keys=["a", "b"]), "same", {TEST: False}, now=old), ({}, [FILE]))

    def test_a_file_crash_says_nothing_for_a_named_test_and_a_new_red_keeps_the_file_whole(self):
        # The crash run is skipped: the two named reds around it hold.
        pushes = runs(False, None, False, keys=["a", "b", "c"])
        self.assertEqual(history.known(pushes, "same", {TEST: False}, now=self.NOW + 2), ({TEST: False}, []))
        head = {TEST: False, f"{FILE} > new test": False}
        self.assertEqual(history.known(runs(False, False, keys=["a", "b"]), "same", head, now=self.NOW), ({}, [FILE]))

    def test_the_exact_key_still_decides_first(self):
        # Green twice at the merge parent's key: the change's red, whatever older pushes held.
        pushes = runs(False, False, keys=["a", "b"]) + [dict(r, sha=f"x{i}", time=2000 + i)
                                                        for i, r in enumerate(runs(True, True))]
        self.assertEqual(history.known(pushes, "same", {TEST: False}, now=2001), ({TEST: True}, []))


class KnownReds(unittest.TestCase):
    """A head shard skips the alone retry of a file whose every first-run red its base's newest recorded push has red
    (run-webviews-tests.sh, CMUX_WEB_TEST_BASE_REDS)."""

    def test_a_name_red_on_the_newest_push_at_its_inputs_is_a_known_red(self):
        self.assertEqual(history.known_reds(runs(True, False), "same"), [TEST])
        # A newer green at the same inputs answers green, as known() would.
        self.assertEqual(history.known_reds(runs(False, True), "same"), [])
        # A timed-out file names itself, and says nothing about its tests.
        self.assertEqual(history.known_reds(runs(False, None), "same"), [FILE, TEST])
        self.assertEqual(history.known_reds(runs(False, True, keys=["same", "other"]), "same"), [TEST])

    def test_only_pushes_no_newer_than_the_base_count(self):
        pushes = runs(False, True, keys=["k", "k"])  # times 1000 and 1001
        self.assertEqual(history.known_reds(pushes, "k", before=1000), [TEST])
        self.assertEqual(history.known_reds(pushes, "k", before=1001), [])
        self.assertEqual(history.base_run(pushes, 1000.5)["sha"], "sha0")
        self.assertEqual(history.base_run(pushes, 5000)["sha"], "sha1")
        self.assertIsNone(history.base_run(pushes, 999))

    def test_a_file_skips_only_when_every_red_it_names_is_red_on_the_base(self):
        other = "test/other.test.ts"
        head = {TEST: False, f"{FILE} > green": True, f"{other} > a": False, f"{other} > b": False, "test/gone.test.ts": False}
        self.assertEqual(history.base_red_files({TEST, f"{other} > a", "test/gone.test.ts"}, head),
                         [FILE, "test/gone.test.ts"])
        self.assertEqual(history.base_red_files(set(), head), [])
        self.assertEqual(history.base_red_files({TEST}, {FILE: True}), [])

    def test_a_file_red_on_the_base_by_its_bare_name_covers_every_red_the_head_names_in_it(self):
        """Shard 1 of run 44987019885: 29 of the 46 red files it retried alone were red on the base push by file name
        only (a timeout there), while the head named a test; all 29 failed again alone."""
        other = "test/other.test.ts"
        head = {TEST: False, f"{FILE} > green": True, f"{other} > a": False}
        self.assertEqual(history.base_red_files({FILE}, head), [FILE])
        # A bare name says nothing about another file, and a passing head file is never listed.
        self.assertEqual(history.base_red_files({FILE}, {f"{other} > a": False, FILE: True}), [])

    def test_the_commands_write_and_read_the_base_reds_and_fail_safe(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            saved = tmp / "history.json"
            saved.write_text(json.dumps({"runs": runs(True, False, keys=["k", "k"])}))
            out = tmp / "base-reds.json"
            done = _run_history_cli("known-reds", str(saved), "--before", "1001", "--out", str(out), check=True)
            self.assertIn("1 names red on the base's push sha1", done.stdout)
            self.assertEqual(json.loads(out.read_text()), {"sha": "sha1", "inputs": "k", "red": [TEST]})
            head = tmp / "head.json"
            head.write_text(json.dumps({TEST: False, "test/new.test.ts > x": False}))
            done = _run_history_cli("base-red-files", str(out), "--names", str(head), check=True)
            self.assertEqual(done.stdout, f"{FILE}\n")
            # No push at or before the base: no file at all.
            none = tmp / "none.json"
            _run_history_cli("known-reds", str(saved), "--before", "1", "--out", str(none), check=True)
            self.assertFalse(none.exists())
            for bad in ["{not json", json.dumps({"red": [TEST]}), json.dumps({"inputs": "k", "red": "x"}), ""]:
                (tmp / "bad.json").write_text(bad)
                done = _run_history_cli("base-red-files", str(tmp / "bad.json"), "--names", str(head), check=True)
                self.assertEqual(done.stdout, "", bad)


class EarlyBase(unittest.TestCase):
    """react-apps-base-early runs the base's recorded red files on the merge parent while the head shards run, so
    react-apps-base-check need not replay them after: run 43384458711's base check replayed up to 10 such files a
    shard (12.8 min, one a 600 s timeout) after the head shards' 17.9 min, for a 30.8 min verdict."""

    SHA = "b" * 40

    def test_the_base_reds_split_longest_first_and_keep_to_the_affected_files_the_base_has(self):
        reds = ["test/hang.test.ts", "test/a.test.ts > x", "test/a.test.ts > y", "test/b.test.ts > x",
                "test/c.test.ts > x", "test/gone.test.ts > x"]
        durations = {"test/hang.test.ts": 600, "test/a.test.ts": 90, "test/b.test.ts": 80}
        split = [history.early_files(reds, i, 2, durations) for i in (1, 2)]
        # The 600 s file alone; the rest (c unknown: 60 s) on the other shard; every file once.
        self.assertEqual(split, [["test/hang.test.ts"], ["test/a.test.ts", "test/b.test.ts", "test/c.test.ts",
                                                          "test/gone.test.ts"]])
        self.assertEqual(sorted(sum((history.early_files(reds, i, 5, durations) for i in range(1, 6)), [])),
                         ["test/a.test.ts", "test/b.test.ts", "test/c.test.ts", "test/gone.test.ts", "test/hang.test.ts"])
        only = {"test/a.test.ts", "test/gone.test.ts", "test/hang.test.ts"}
        with tempfile.TemporaryDirectory() as tmp:
            for name in ("test/a.test.ts", "test/hang.test.ts", "test/b.test.ts"):
                Path(tmp, name).parent.mkdir(parents=True, exist_ok=True)
                Path(tmp, name).write_text("", encoding="utf-8")
            self.assertEqual(history.early_files(reds, 1, 1, durations, only, Path(tmp)), ["test/a.test.ts", "test/hang.test.ts"])

    def early(self, files, results, sha=SHA):
        return {"sha": sha, "files": files, "results": results}

    def test_a_file_the_early_run_ran_on_this_base_takes_its_verdicts_red_or_green(self):
        other, hang = "test/other.test.ts", "test/hang.test.ts"
        early = [self.early([FILE, other], {TEST: False, f"{FILE} > green": True, f"{other} > x": True}),
                 self.early([hang], {hang: False})]
        known, left = history.early_known(early, self.SHA, [FILE, other, hang, "test/not-early.test.ts"], {"k": True})
        self.assertEqual(left, ["test/not-early.test.ts"])
        # The base's red stays red (it excuses only that name), and a base green charges the head's red to the change.
        self.assertEqual(known, {"k": True, TEST: False, f"{FILE} > green": True, f"{other} > x": True, hang: False})

    def test_anything_the_early_run_cannot_vouch_for_replays(self):
        replay = [FILE]
        for early in ([], [self.early([FILE], {TEST: False}, sha="c" * 40)],  # another merge parent
                      [self.early([FILE], {TEST: False}, sha="")],
                      [self.early([], {TEST: False})],  # a result for a file it was not given
                      [self.early([FILE], {})],  # given, never reached
                      [self.early([FILE], {"test/x.test.ts > y": False})],
                      [{"sha": self.SHA, "files": "x", "results": {TEST: False}}], ["junk"]):
            self.assertEqual(history.early_known(early, self.SHA, replay, {}), ({}, [FILE]), early)
        self.assertEqual(history.early_known([self.early([FILE], {TEST: False})], "short", replay, {}), ({}, [FILE]))

    def test_the_commands_pick_a_shard_and_fold_its_results_in_and_fail_safe(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            reds = tmp / "base-reds.json"
            reds.write_text(json.dumps({"sha": "s", "inputs": "k", "red": [TEST, "test/hang.test.ts"]}))
            manifest = tmp / "manifest.json"
            manifest.write_text(json.dumps({"test/hang.test.ts": 600, FILE: 30, "bad": "x"}))

            def pick(shard, *extra, path=reds):
                return _run_history_cli("early-files", str(path), "--shard", str(shard),
                                        "--shard-count", "2", "--durations", str(manifest), *extra, check=True).stdout

            self.assertEqual((pick(1), pick(2)), ("test/hang.test.ts\n", f"{FILE}\n"))
            (tmp / "affected").write_text(f"{FILE}\n")
            self.assertEqual(pick(1, "--only", str(tmp / "affected")), f"{FILE}\n")
            for bad in ["{not json", json.dumps({"red": [TEST]}), ""]:
                (tmp / "bad.json").write_text(bad)
                self.assertEqual(pick(1, path=tmp / "bad.json"), "", bad)
            self.assertEqual(pick(1, path=tmp / "missing.json"), "")
            early = tmp / "early"
            early.mkdir()
            (early / "early-1.json").write_text(json.dumps(self.early([FILE], {TEST: False})))
            (early / "early-2.json").write_text("{not json")
            replay, known = tmp / "replay", tmp / "known.json"
            replay.write_text(f"{FILE}\ntest/other.test.ts\n")
            known.write_text("{}")

            def fold(directory, sha=self.SHA):
                return _run_history_cli("early-known", str(directory), "--sha", sha,
                                        "--replay", str(replay), "--known", str(known))

            done = fold(tmp / "missing")
            self.assertEqual((done.returncode, replay.read_text(), known.read_text()), (0, f"{FILE}\ntest/other.test.ts\n", "{}\n"))
            done = fold(early)
            self.assertIn("answers for 1 of 2 files", done.stdout)
            self.assertEqual((replay.read_text(), json.loads(known.read_text())), ("test/other.test.ts\n", {TEST: False}))


class FlakyOnly(unittest.TestCase):
    """A file whose head reds are all flaky on the base only warns, whatever its base replay says, so
    react-apps-base-check does not replay it: run 43442029204 replayed 4 such files for 5.1 min after its head shards."""

    def test_a_file_replays_unless_every_red_it_names_is_flaky(self):
        other, hang = "test/other.test.ts", "test/hang.test.ts"
        head = {TEST: False, f"{FILE} > green": True, f"{other} > x": False, f"{other} > y": False, hang: False,
                "test/green.test.ts > z": True}
        flaky = {TEST, f"{other} > x", hang}
        # other's y is not flaky and hang's whole-file red is; green has no red the head names, so it replays.
        self.assertEqual(history.flaky_only([FILE, other, hang, "test/green.test.ts"], flaky, head),
                         ([other, "test/green.test.ts"], [FILE, hang]))
        self.assertEqual(history.flaky_only([FILE], set(), head), ([FILE], []))
        self.assertEqual(history.flaky_only([FILE], {TEST}, {}), ([FILE], []))  # unread head results: it replays

    def test_the_command_drops_only_flaky_files_and_leaves_the_list_on_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            head, flaky, replay = tmp / "head.json", tmp / "flaky", tmp / "replay"
            head.write_text(json.dumps({TEST: False, "test/other.test.ts > x": False}))
            replay.write_text(f"{FILE}\ntest/other.test.ts\n")

            def run(path=flaky):
                return _run_history_cli("flaky-only", str(path), "--replay", str(replay),
                                        "--names", str(head))

            done = run(tmp / "missing")
            self.assertNotEqual(done.returncode, 0)
            self.assertEqual(replay.read_text(), f"{FILE}\ntest/other.test.ts\n")
            flaky.write_text(f"{TEST}\n\n")
            done = run()
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertIn("1 of 2 files to replay", done.stdout)
            self.assertEqual(replay.read_text(), "test/other.test.ts\n")


class OneBaseCheck(unittest.TestCase):
    """react-apps-base-check is one job for all head shards (it was one a head shard: in run 43409592440 11 of those 12
    took 0.3-0.9 min with the early base results). It joins the shards' artifacts and keeps each shard's re-run cap."""

    def shard(self, root, i, results, logs=None, runner=True):
        here = root / history.HEAD_ARTIFACT.format(i)
        here.mkdir(parents=True)
        (here / history.HEAD_RESULTS).write_text(results if isinstance(results, str) else json.dumps(results))
        if runner:
            (here / "runner").mkdir()
            (here / "runner/run-webviews-tests.sh").write_text(f"# shard {i}\n")
        if logs:
            (here / "raw-logs").mkdir()
            for name, text in logs.items():
                (here / "raw-logs" / name).write_text(text)

    def test_the_shards_join_into_one_results_map_runner_and_raw_logs(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            self.shard(tmp / "in", 1, {TEST: False, "test/a.test.ts": True},
                       {"summary": "FAIL x /r/test_agent.log\n", "test_agent.log": "one"})
            self.shard(tmp / "in", 2, {"test/b.test.ts > y": False}, {"summary": "FAIL y /r/test_b.log\n", "test_b.log": "two"})
            self.assertIsNone(history.join_heads(tmp / "in", 2, tmp / "out"))
            self.assertEqual(json.loads((tmp / "out" / history.HEAD_RESULTS).read_text()),
                             {TEST: False, "test/a.test.ts": True, "test/b.test.ts > y": False})
            self.assertEqual(json.loads((tmp / "out/shards.json").read_text()),
                             {FILE: 1, "test/a.test.ts": 1, "test/b.test.ts": 2})
            self.assertEqual((tmp / "out/raw-logs/summary").read_text(), "FAIL x /r/test_agent.log\nFAIL y /r/test_b.log\n")
            self.assertEqual(((tmp / "out/raw-logs/test_agent.log").read_text(), (tmp / "out/raw-logs/test_b.log").read_text()),
                             ("one", "two"))
            self.assertEqual((tmp / "out/runner/run-webviews-tests.sh").read_text(), "# shard 1\n")

    def test_a_missing_shard_fails_and_an_unreadable_one_leaves_the_results_unreadable(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            self.shard(tmp / "in", 1, {TEST: False})
            self.assertIn("shard2", history.join_heads(tmp / "in", 2, tmp / "out"))
            done = _run_history_cli("heads", str(tmp / "in"), "--count", "2", "--out",
                                    str(tmp / "out2"))
            self.assertEqual(done.returncode, 1)
            self.assertIn("::error", done.stdout)
            self.shard(tmp / "in", 2, "{not json")
            self.assertIsNone(history.join_heads(tmp / "in", 2, tmp / "out"))
            done = subprocess.run([sys.executable, str(ROOT / "scripts/ci/webviews_test_results.py"), "--failed-files",
                                   str(tmp / "out" / history.HEAD_RESULTS)], capture_output=True, text=True)
            self.assertNotEqual(done.returncode, 0)  # read as one shard's unreadable results were: every red replays

    def test_the_lone_picked_shard_lands_in_the_download_root_itself(self):
        """What refused #48267 and #50979 on 2026-11-22: both change only Swift, so web-subarea-scope picked one
        shard, and react-apps-base-check failed with "react-apps-head-results-shard1 has no
        webviews-head-results.json" while shard 1 had uploaded its 165 files and the download verified the same
        digest. actions/download-artifact (pinned 37930b1c) extracts into the download root, with no folder of the
        artifact's name, whenever `artifacts.length === 1`, so the folder this join read never exists for a pull
        request that ran one shard. A shard's own folder still wins wherever there is one."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            flat = tmp / "in"
            flat.mkdir()
            (flat / history.HEAD_RESULTS).write_text(json.dumps({TEST: False}))
            (flat / "runner").mkdir()
            (flat / "runner/run-webviews-tests.sh").write_text("# shard 1\n")
            (flat / "raw-logs").mkdir()
            (flat / "raw-logs/summary").write_text("FAIL x /r/test_agent.log\n")
            matrix = json.dumps([{"shard": 1, "shard_count": 8}])
            done = _run_history_cli("heads", str(flat), "--matrix", matrix, "--out",
                                    str(tmp / "out"))
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertEqual(json.loads((tmp / "out" / history.HEAD_RESULTS).read_text()), {TEST: False})
            self.assertEqual(json.loads((tmp / "out/shards.json").read_text()), {FILE: 1})
            self.assertEqual((tmp / "out/runner/run-webviews-tests.sh").read_text(), "# shard 1\n")
            self.assertEqual((tmp / "out/raw-logs/summary").read_text(), "FAIL x /r/test_agent.log\n")
            # One shard with a folder of its own (the artifact was not alone in the download): that folder is read,
            # never a stale map lying beside it in the root.
            self.shard(tmp / "two", 1, {TEST: True})
            (tmp / "two" / history.HEAD_RESULTS).write_text(json.dumps({"test/stale.test.ts": False}))
            self.assertIsNone(history.join_heads(tmp / "two", [1], tmp / "out3"))
            self.assertEqual(json.loads((tmp / "out3" / history.HEAD_RESULTS).read_text()), {TEST: True})

    def test_a_pull_request_joins_only_the_shards_it_ran(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            self.shard(tmp / "in", 1, {TEST: False})
            self.shard(tmp / "in", 4, {"test/b.test.ts > y": False})
            matrix = json.dumps([{"shard": 1, "shard_count": 12}, {"shard": 4, "shard_count": 12}])
            done = _run_history_cli("heads", str(tmp / "in"), "--matrix", matrix, "--out",
                                    str(tmp / "out"))
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertEqual(json.loads((tmp / "out/shards.json").read_text()), {FILE: 1, "test/b.test.ts": 4})
            for bad in ("[]", "{not json", '[{"no": 1}]'):
                done = _run_history_cli("heads", str(tmp / "in"), "--matrix", bad, "--out",
                                        str(tmp / "out2"))
                self.assertEqual(done.returncode, 1, bad)

    def test_the_rerun_cap_holds_per_head_shard(self):
        where = {f"test/s1-{i}.test.ts": 1 for i in range(25)} | {f"test/s2-{i}.test.ts": 2 for i in range(26)}
        one = [f"test/s1-{i}.test.ts" for i in range(25)]
        self.assertTrue(history.rerun_fits(one, where, 25))
        self.assertTrue(history.rerun_fits(one + [f"test/s2-{i}.test.ts" for i in range(25)], where, 25))
        self.assertFalse(history.rerun_fits([f"test/s2-{i}.test.ts" for i in range(26)], where, 25))
        self.assertFalse(history.rerun_fits([], where, 25))
        # No map: every file counts as one shard's.
        self.assertFalse(history.rerun_fits(one + ["test/x.test.ts"], {}, 25))
        with tempfile.TemporaryDirectory() as tmp:
            files = Path(tmp, "files")
            files.write_text("".join(f"{f}\n" for f in one))
            def fits(*shards):
                return _run_history_cli("rerun-fits", str(files), "--shards",
                                        *shards, "--cap", "25").returncode
            Path(tmp, "shards.json").write_text(json.dumps(where))
            self.assertEqual(fits(str(Path(tmp, "shards.json"))), 0)
            self.assertEqual(fits(str(Path(tmp, "missing.json"))), 0)
            files.write_text("")
            self.assertEqual(fits(str(Path(tmp, "shards.json"))), 1)

    def test_the_one_job_joins_every_head_shard_before_it_reads_them(self):
        jobs = _workflow_doc()["jobs"]
        check = jobs["react-apps-base-check"]
        self.assertNotIn("strategy", check)
        self.assertEqual(check["name"], "react-apps-base-check")
        steps = {s["name"]: s for s in check["steps"]}
        names = [s["name"] for s in check["steps"]]
        download = steps["Download head webview results"]["with"]
        self.assertEqual(download["pattern"], "react-apps-head-results-shard*")
        self.assertNotIn("merge-multiple", download)
        join = steps["Join the head shards' results"]
        # The join reads the very matrix the head shards ran (a pull request's picked shards, webviews_pr_shards.py).
        self.assertEqual(join["env"]["HEAD_SHARDS"], "${{ needs.web-subarea-scope.outputs.react_shards }}")
        self.assertEqual(jobs["react-apps-check-shard"]["strategy"]["matrix"]["include"],
                         "${{ fromJSON(needs.web-subarea-scope.outputs.react_shards) }}")
        self.assertIn('--matrix "$HEAD_SHARDS"', join["run"])
        self.assertIn('--out "$RUNNER_TEMP/head-results"', join["run"])
        self.assertNotIn("continue-on-error", join)
        self.assertLess(names.index("Join the head shards' results"), names.index("Use the merge parent as the base"))
        compare = steps["Run base reds and compare"]["run"]
        self.assertIn("rerun-fits", compare)
        self.assertIn("--cap 25", compare)


class Inputs(unittest.TestCase):
    def git(self, repo, *args):
        return subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                              check=True, capture_output=True, text=True).stdout

    def test_the_key_follows_the_routers_webview_inputs_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            self.git(repo, "init", "-q")
            (repo / "webviews/test").mkdir(parents=True)
            (repo / "webviews/test/a.test.ts").write_text("1\n")
            (repo / "Sources").mkdir()
            (repo / "Sources/App.swift").write_text("1\n")
            self.git(repo, "add", "-A")
            self.git(repo, "commit", "-qm", "one")
            first = history.inputs(repo)
            (repo / "Sources/App.swift").write_text("2\n")  # a Swift-only push
            self.git(repo, "commit", "-qam", "swift")
            self.assertEqual(history.inputs(repo), first)
            (repo / "webviews/test/a.test.ts").write_text("2\n")
            self.git(repo, "commit", "-qam", "webviews")
            changed = history.inputs(repo)
            self.assertNotEqual(changed, first)
            (repo / "webviews/test/a.test.ts").write_text("1\n")  # the revert: its inputs are the first's again
            self.git(repo, "commit", "-qam", "revert")
            self.assertEqual(history.inputs(repo), first)
            (repo / "scripts/ci").mkdir(parents=True)
            (repo / "scripts/ci/run-webviews-tests.sh").write_text("runner\n")  # REACT_EXACT
            self.git(repo, "add", "-A")
            self.git(repo, "commit", "-qm", "runner")
            self.assertNotEqual(history.inputs(repo), first)

    def test_the_key_follows_the_web_bundles_routed_inputs_and_the_font_pin(self):
        # Webview tests import the settings schema; a base break through it must not read as green at an older
        # push's key (react-apps-base-check's known verdicts, #40223 review).
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            self.git(repo, "init", "-q")
            for path, text in (("webviews/test/a.test.ts", "1\n"), ("schemas/settings/settings-schema.json", "{}\n"),
                               ("scripts/ci/pin-browser-test-font.sh", "pin\n")):
                (repo / path).parent.mkdir(parents=True, exist_ok=True)
                (repo / path).write_text(text)
            self.git(repo, "add", "-A")
            self.git(repo, "commit", "-qm", "one")
            first = history.inputs(repo)
            (repo / "schemas/settings/settings-schema.json").write_text('{"a": 1}\n')
            self.git(repo, "commit", "-qam", "schema")
            second = history.inputs(repo)
            self.assertNotEqual(second, first)
            (repo / "scripts/ci/pin-browser-test-font.sh").write_text("pin 2\n")
            self.git(repo, "commit", "-qam", "font")
            self.assertNotEqual(history.inputs(repo), second)
            # From a subfolder (the push shards run from webviews/), the key is the top's.
            self.assertEqual(history.inputs(repo / "webviews"), history.inputs(repo))

    def test_the_key_follows_paths_a_webview_test_reads_at_runtime(self):
        # one-spinner.test.ts reads the Swift sources and theme-ink-vectors.test.ts a schema by path, not by import: a
        # base break there must not read as green at an older push's key. A path no test names stays out.
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            self.git(repo, "init", "-q")
            for path, text in (("webviews/test/spin.test.ts", 'readdir(resolve(repo, "Packages/macOS/Sources"));\n'),
                               ("webviews/test/support/ink.ts", "read(`${root}/schemas/theme/ink.json`);\n"),
                               ("Packages/macOS/Sources/A.swift", "1\n"), ("schemas/theme/ink.json", "{}\n"),
                               ("Packages/macOS/Other/B.swift", "1\n")):
                (repo / path).parent.mkdir(parents=True, exist_ok=True)
                (repo / path).write_text(text)
            self.git(repo, "add", "-A")
            self.git(repo, "commit", "-qm", "one")
            first = history.inputs(repo)
            (repo / "Packages/macOS/Other/B.swift").write_text("2\n")
            self.git(repo, "commit", "-qam", "unnamed")
            self.assertEqual(history.inputs(repo), first)
            (repo / "Packages/macOS/Sources/A.swift").write_text("2\n")
            self.git(repo, "commit", "-qam", "named folder")
            second = history.inputs(repo)
            self.assertNotEqual(second, first)
            (repo / "schemas/theme/ink.json").write_text('{"a": 1}\n')
            self.git(repo, "commit", "-qam", "named file")
            self.assertNotEqual(history.inputs(repo), second)

    def test_a_tree_with_no_webview_inputs_has_no_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            self.git(repo, "init", "-q")
            (repo / "README").write_text("x\n")
            self.git(repo, "add", "-A")
            self.git(repo, "commit", "-qm", "one")
            with self.assertRaises(SystemExit):
                history.inputs(repo)


class Record(unittest.TestCase):
    def test_keeps_the_newest_runs_in_commit_order(self):
        found = []
        for i in (3, 1, 2):
            found = history.record(found, f"sha{i}", i, {FILE: True}, "k", keep=2)
        self.assertEqual([run["sha"] for run in found], ["sha2", "sha3"])

    def test_a_rerun_of_a_push_is_more_evidence_and_the_same_attempt_replaces_itself(self):
        found = history.record([], "sha", 1, {TEST: False}, "k")
        found = history.record(found, "sha", 1, {FILE: True}, "k", attempt=2)
        self.assertEqual(history.flaky(found), [TEST])
        found = history.record(found, "sha", 1, {FILE: True}, "k", attempt=2)
        self.assertEqual(len(found), 2)
        found = history.record([], "sha", 1, {TEST: False}, "k")
        found = history.record(found, "sha", 1, {FILE: True}, "k")
        self.assertEqual(found, [{"sha": "sha", "attempt": 1, "time": 1, "inputs": "k", "files": [FILE], "red": []}])

    def test_no_results_add_no_run(self):
        self.assertEqual(history.record([], "sha", 1, {}, "k"), [])

    def test_shards_merge_and_a_red_wins(self):
        with tempfile.TemporaryDirectory() as tmp:
            one, two = Path(tmp) / "1.json", Path(tmp) / "2.json"
            one.write_text(json.dumps({FILE: True, "test/b.test.ts": True}))
            two.write_text(json.dumps({"test/b.test.ts": False}))
            self.assertEqual(history.results([str(one), str(two), str(Path(tmp) / "missing.json")]),
                             {FILE: True, "test/b.test.ts": False})

    def test_an_unreadable_history_is_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / "history.json"
            bad.write_text("not json")
            self.assertEqual(history.load(bad), [])
            bad.write_text(json.dumps({"runs": [{"sha": 1}]}))
            self.assertEqual(history.load(bad), [])
            # A run with no inputs key proves nothing.
            bad.write_text(json.dumps({"runs": [{"sha": "s", "time": 1, "files": [], "red": []}]}))
            self.assertEqual(history.load(bad), [])
            self.assertEqual(history.load(Path(tmp) / "missing.json"), [])


class Command(unittest.TestCase):
    def test_record_then_flaky_over_a_head_results_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            saved = tmp / "history.json"
            for i, found in enumerate(({FILE: True}, {TEST: False}, {FILE: True})):
                shard = tmp / f"shard{i}.json"
                shard.write_text(json.dumps(found))
                done = _run_history_cli("record", str(saved), str(tmp / "new.json"),
                                        "--sha", f"sha{i}", "--time", str(100 + i), "--inputs", "k", str(shard), check=True)
                (tmp / "new.json").replace(saved)
            self.assertIn("3 push runs", done.stdout)
            head = tmp / "head.json"
            head.write_text(json.dumps({TEST: False, "test/b.test.ts > broke": False, "test/c.test.ts": True}))
            done = _run_history_cli("flaky", str(saved), "--names", str(head), check=True)
            self.assertEqual(done.stdout, f"{TEST}\n")
            done = _run_history_cli("flaky", str(tmp / "missing.json"), "--names", str(head), check=True)
            self.assertEqual(done.stdout, "")


def file_runs(*verdicts, file=FILE):
    """One push a verdict, oldest first, at an hour apart: True green, False a test red, None the file failed whole,
    "-" the file did not run (another file did)."""
    out = []
    for i, verdict in enumerate(verdicts):
        found = ({"test/other.test.ts": True} if verdict == "-" else {file: False} if verdict is None
                 else {f"{file} > sends the image": False, f"{file} > ok": True} if verdict is False else {file: True})
        out = history.record(out, f"{i:040x}", 1_800_000_000 + 3600 * i, found, "k")
    return out


class Stuck(unittest.TestCase):
    """cmuxterm-hq#10383: react-apps-check was red on every completed feat-cmux-next push run for about 40 hours
    (78 runs from 2026-11-11 16:59 UTC) and model-picker-scaling on 62 recorded pushes in a row, each excused on
    every pull request as a base red, until someone read a whole run's failures."""

    def test_a_file_red_on_the_last_n_pushes_is_named_with_its_first_red_and_last_green(self):
        found = history.stuck(file_runs(True, True, False, False, None, "-", False), streak=4)
        self.assertEqual([(f["file"], f["reds"]) for f in found], [(FILE, 4)])
        self.assertEqual(found[0]["first"]["sha"], f"{2:040x}")
        self.assertEqual(found[0]["green"]["sha"], f"{1:040x}")
        self.assertEqual(found[0]["tests"], [f"{FILE} > sends the image"])

    def test_a_red_shorter_than_n_or_one_that_went_green_is_not_stuck(self):
        self.assertEqual(history.stuck(file_runs(True, False, False, False), streak=4), [])
        self.assertEqual(history.stuck(file_runs(False, False, False, False, True), streak=4), [])
        # A flake: one green in the stretch ends it.
        self.assertEqual(history.stuck(file_runs(False, False, True, False, False), streak=4), [])
        self.assertEqual(history.stuck([], streak=1), [])

    def test_a_red_older_than_the_history_has_no_last_green(self):
        runs = file_runs(False, False, False)
        found = history.stuck(runs, streak=3)
        self.assertIsNone(found[0]["green"])
        notes, summary = history.stuck_report(found, runs, 3, "o/r")
        self.assertIn("no green in the 3 pushes recorded", notes[0])
        self.assertIn("none recorded", summary)

    def test_report_gives_one_error_a_range_with_its_commits_and_a_summary_row_a_file(self):
        a = file_runs(True, False, False, False)
        other = "test/b.test.ts"
        runs = []
        for i, run in enumerate(a):
            found = {name: name not in run["red"] for name in (f"{FILE} > sends the image", f"{FILE} > ok")}
            found[f"{other} > lays out"] = i == 0
            runs = history.record(runs, run["sha"], run["time"], found, "k")
        found = history.stuck(runs, streak=3)
        self.assertEqual([f["file"] for f in found], [FILE, other])
        notes, summary = history.stuck_report(found, runs, 3, "o/r")
        self.assertEqual(len(notes), 1)
        self.assertTrue(notes[0].startswith("::error title=Webview base red for 3 pushes::2 webview test file(s)"))
        self.assertIn(f"https://github.com/o/r/compare/{0:040x}...{1:040x}", notes[0])
        self.assertIn(f"Files: {FILE}, {other}", notes[0])
        self.assertEqual(summary.count("\n| `"), 2)
        self.assertIn("lays out", summary)

    def test_annotations_stop_at_the_step_limit(self):
        runs = []
        names = [f"test/f{i}.test.ts" for i in range(12)]
        for push in range(14):
            # File i goes red on push i and stays red: twelve first-red ranges.
            runs = history.record(runs, f"{push:040x}", 1_800_000_000 + push,
                                  {f"{n} > t": push < i for i, n in enumerate(names)}, "k")
        found = history.stuck(runs, streak=2)
        self.assertEqual(len(found), 12)
        notes, summary = history.stuck_report(found, runs, 2, "o/r")
        self.assertEqual(len(notes), history.STUCK_NOTES + 1)
        self.assertIn("3 more range(s)", notes[-1])
        self.assertEqual(summary.count("\n| `"), 12)

    def test_the_command_fails_writes_the_summary_and_passes_when_nothing_is_stuck(self):
        with tempfile.TemporaryDirectory() as tmp:
            saved, summary = Path(tmp, "history.json"), Path(tmp, "summary.md")
            saved.write_text(json.dumps({"runs": file_runs(True, False, False)}))
            run = lambda *extra: _run_history_cli("stuck", str(saved), "--runs", "2",
                                                  "--repo", "o/r", "--summary", str(summary), *extra)
            done = run("--fail")
            self.assertEqual(done.returncode, 1, done.stderr)
            self.assertIn("::error title=Webview base red for 2 pushes::", done.stdout)
            self.assertIn(f"`{FILE}`", summary.read_text())
            self.assertEqual(run().returncode, 0)
            saved.write_text(json.dumps({"runs": file_runs(False, False, True)}))
            done = run("--fail")
            self.assertEqual(done.returncode, 0, done.stdout)
            self.assertNotIn("::error", done.stdout)
            missing = _run_history_cli("stuck", str(Path(tmp, "none.json")), "--fail")
            self.assertEqual(missing.returncode, 0)


def artifact_zip(runs) -> bytes:
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as archive:
        archive.writestr(history.ARTIFACT_FILE, json.dumps({"runs": runs}))
    return out.getvalue()


def listed(*items):
    return json.dumps({"artifacts": list(items)}).encode()


def item(id, created, branch="feat-cmux-next", repo=1, head_repo=1, expired=False, name=history.ARTIFACT):
    return {"id": id, "name": name, "expired": expired, "created_at": created,
            "archive_download_url": f"https://api.example/artifacts/{id}/zip",
            "workflow_run": {"id": 100 + id, "head_branch": branch, "repository_id": repo,
                             "head_repository_id": head_repo, "head_sha": "abc" * 13}}


class Fetch(unittest.TestCase):
    def serve(self, listing, zips, redirect=True):
        calls = []

        def get(url, token):
            calls.append((url, token))
            if "/actions/artifacts?" in url:
                return 200, {}, listing
            for id, body in zips.items():
                if url == f"https://api.example/artifacts/{id}/zip":
                    return (302, {"Location": f"https://blob.example/{id}"}, b"") if redirect else (200, {}, body)
                if url == f"https://blob.example/{id}":
                    return 200, {}, body
            return 404, {}, b""
        return get, calls

    def test_the_newest_push_history_is_read_and_names_the_flakes(self):
        # 2026-11-08: the cache never held more than one run; the artifact carries the whole history to the replay.
        flaky_runs = runs(True, False, True, False)
        get, calls = self.serve(listed(item(1, "2026-11-08T10:00:00Z", ), item(2, "2026-11-08T11:00:00Z")),
                                {1: artifact_zip([]), 2: artifact_zip(flaky_runs)})
        found, said, read = history.fetch("manaflow-ai/cmux", "feat-cmux-next", "tok", get=get)
        self.assertEqual(found, flaky_runs)
        self.assertTrue(read)
        self.assertIn("from run 102", said)
        self.assertEqual(history.flaky(found, [TEST]), [TEST])
        # Two requests and the storage redirect, the token never sent to the storage host.
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[0][1], "tok")
        self.assertEqual(calls[2], ("https://blob.example/2", None))

    def test_other_branches_forks_and_expired_uploads_are_never_read(self):
        bad = [item(1, "2026-11-08T12:00:00Z", branch="other"), item(2, "2026-11-08T12:00:00Z", head_repo=9),
               item(3, "2026-11-08T12:00:00Z", expired=True), item(4, "2026-11-08T12:00:00Z", name="x")]
        get, calls = self.serve(listed(*bad), {})
        self.assertEqual(history.fetch("o/r", "feat-cmux-next", None, get=get)[::2], ([], True))  # none yet: read
        self.assertEqual(len(calls), 1)
        self.assertEqual(history.newest(json.loads(listed(*bad, item(5, "2026-11-01T00:00:00Z"))), "feat-cmux-next")["id"], 5)

    def test_any_failure_is_an_empty_history_that_says_why(self):
        def refused(url, token):
            return 403, {}, b""
        self.assertEqual(history.fetch("o/r", "feat-cmux-next", None, get=refused),
                         ([], "listing the webviews-test-history artifacts answered 403", False))
        get, _ = self.serve(listed(item(1, "2026-11-08T10:00:00Z")), {1: b"not a zip"})
        self.assertEqual(history.fetch("o/r", "feat-cmux-next", None, get=get)[::2], ([], False))
        get, _ = self.serve(listed(item(1, "2026-11-08T10:00:00Z")), {1: artifact_zip("nope")})
        self.assertEqual(history.fetch("o/r", "feat-cmux-next", None, get=get)[::2], ([], False))

    def test_a_rate_limited_list_is_listed_again_after_its_reset_within_the_wait(self):
        # Ticks 45026611875 and 45037396919 (2026-11-22): a 403 with no quota left saved no history for a day.
        flaky_runs = runs(True, False)
        get, calls = self.serve(listed(item(1, "2026-11-08T10:00:00Z")), {1: artifact_zip(flaky_runs)})
        limited = {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "1600"}
        answers = [(403, limited, b"")]

        def first_limited(url, token):
            if answers:
                calls.append((url, token))
                return answers.pop()
            return get(url, token)
        slept = []
        found, _, read = history.fetch("o/r", "feat-cmux-next", None, get=first_limited, wait=900,
                                       sleep=slept.append, clock=lambda: 1000)
        self.assertEqual((found, read, slept), (flaky_runs, True, [600 + history.RATE_WAIT_SLACK_S]))
        # A reset past the wait, no wait, or a 403 that is not a rate limit: no sleep, unread.
        for wait, headers in ((300, limited), (0, limited), (900, {})):
            answers[:] = [(403, headers, b"")]
            slept.clear()
            self.assertEqual(history.fetch("o/r", "feat-cmux-next", None, get=first_limited, wait=wait,
                                           sleep=slept.append, clock=lambda: 1000)[::2], ([], False))
            self.assertEqual(slept, [])
        self.assertEqual(history.rate_wait(429, {"Retry-After": "30"}, 0), 30.0)
        self.assertIsNone(history.rate_wait(404, limited, 0))

    def test_the_command_always_writes_a_history_and_exits_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "h" / "history.json"
            done = subprocess.run([sys.executable, str(SCRIPT), "fetch", str(out), "--repo", "o/r", "--branch", "b"],
                                  capture_output=True, text=True, env=git_fixture_env.fixture_env({"PATH": f"{Path(sys.executable).parent}:/usr/bin:/bin",
                                                                      "GITHUB_API_URL": "http://127.0.0.1:9"}))
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(json.loads(out.read_text()), {"runs": []})
            self.assertIn("0 push runs", done.stdout)

    def test_a_push_that_cannot_read_the_history_never_saves_one_over_it(self):
        # A push saves what it read plus its own run: one failed read would replace the whole history with one run.
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "history.json"
            done = subprocess.run([sys.executable, str(SCRIPT), "fetch", str(out), "--repo", "o/r", "--branch", "b",
                                   "--need-read"], capture_output=True, text=True,
                                  env=git_fixture_env.fixture_env({"PATH": "/usr/bin:/bin", "GITHUB_API_URL": "http://127.0.0.1:9"}))
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        upkeep = Workflow().job("webviews-test-history")
        restore = upkeep[upkeep.index("      - name: Restore the history"):]
        restore = restore[:restore.index("\n      - name:", 10)]
        self.assertIn("id: history-restore", restore)
        self.assertIn("--need-read", restore)
        record = upkeep[upkeep.index("      - name: Add this push to the history"):]
        self.assertIn("steps.history-restore.outcome == 'success'", record[:record.index("run: |")])


SHA = "a1" * 20


def verdict_zip(*shards, sha=SHA) -> bytes:
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as archive:
        for shard, files in shards:
            archive.writestr(f"early-verdict-{shard}.json", json.dumps({"sha": sha, "files": files, "results": {}}))
        archive.writestr("notes.txt", "ignored")
    return out.getvalue()


class FetchVerdict(unittest.TestCase):
    """react-apps-base-check reads the base's verdict (webviews-base-verdict.yml) instead of replaying a red base."""

    def serve(self, listings, zips, runs=()):
        calls = []
        listings = list(listings)
        runs = list(runs)

        def get(url, token):
            calls.append(url)
            if "/actions/artifacts?" in url:
                return 200, {}, listings.pop(0) if len(listings) > 1 else listings[0]
            if "/actions/workflows/webviews-base-verdict.yml/runs?" in url:
                status = runs.pop(0) if runs else "completed"
                return 200, {}, json.dumps({"workflow_runs": [{"status": status}]}).encode()
            for id, body in zips.items():
                if url == f"https://api.example/artifacts/{id}/zip":
                    return 302, {"Location": f"https://blob.example/{id}"}, b""
                if url == f"https://blob.example/{id}":
                    return 200, {}, body
            return 404, {}, b""
        return get, calls

    def verdict(self, id, created="2026-12-09T10:00:00Z", **kw):
        return item(id, created, name=history.verdict_name(SHA), **kw)

    def test_the_shards_land_where_early_known_reads(self):
        get, calls = self.serve([listed(self.verdict(1))], {1: verdict_zip((1, ["a.test.ts"]), (2, ["b.test.ts"]))})
        with tempfile.TemporaryDirectory() as tmp:
            written, said = history.fetch_verdict("o/r", SHA, Path(tmp), "tok", get=get)
            self.assertEqual(written, 2, said)
            self.assertEqual(sorted(p.name for p in Path(tmp).iterdir()), ["early-verdict-1.json", "early-verdict-2.json"])
            early = [json.loads(p.read_text()) for p in sorted(Path(tmp).glob("early-*.json"))]
        self.assertEqual([e["files"] for e in early], [["a.test.ts"], ["b.test.ts"]])
        self.assertIn(f"name={history.verdict_name(SHA)}", calls[0])

    def test_another_commits_shards_and_forks_are_not_read(self):
        get, _ = self.serve([listed(self.verdict(1, head_repo=9))], {})
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(history.fetch_verdict("o/r", SHA, Path(tmp), None, get=get)[0], 0)
        get, _ = self.serve([listed(self.verdict(2))], {2: verdict_zip((1, ["a.test.ts"]), sha="b2" * 20)})
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(history.fetch_verdict("o/r", SHA, Path(tmp), None, get=get)[0], 0)
            self.assertEqual(list(Path(tmp).iterdir()), [])
        self.assertEqual(history.fetch_verdict("o/r", "HEAD", Path("/nonexistent"), None, get=get)[0], 0)

    def test_an_unfinished_verdict_run_is_waited_on(self):
        get, calls = self.serve([listed(), listed(self.verdict(3))], {3: verdict_zip((1, ["a.test.ts"]))},
                                runs=["in_progress"])
        slept = []
        with tempfile.TemporaryDirectory() as tmp:
            written, said = history.fetch_verdict("o/r", SHA, Path(tmp), None, wait=600, get=get,
                                                  sleep=slept.append, clock=lambda: 0.0)
        self.assertEqual(written, 1, said)
        self.assertEqual(slept, [history.VERDICT_POLL_S])

    def test_no_run_or_no_wait_answers_at_once(self):
        get, calls = self.serve([listed()], {}, runs=["completed"])
        slept = []
        with tempfile.TemporaryDirectory() as tmp:
            written, said = history.fetch_verdict("o/r", SHA, Path(tmp), None, wait=600, get=get, sleep=slept.append)
        self.assertEqual((written, slept), (0, []))
        self.assertIn("no webviews-base-verdict-", said)
        clock = iter([0.0, 601.0, 601.0])
        get, _ = self.serve([listed()], {}, runs=["in_progress"] * 5)
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(history.fetch_verdict("o/r", SHA, Path(tmp), None, wait=600, get=get, sleep=slept.append,
                                                   clock=lambda: next(clock))[0], 0)
        self.assertEqual(slept, [])


class PassedBefore(unittest.TestCase):
    """A newer head's shard reads the files its previous head passed (ci-web.yml reuses those its change cannot reach)."""

    def test_the_newest_earlier_run_on_the_branch_is_read_and_forks_and_this_run_are_not(self):
        def art(id, at, run, branch="lane/x", head_repo=7):
            return {"id": id, "name": "react-apps-passed-shard3", "created_at": at, "expired": False,
                    "archive_download_url": f"https://api.example/artifacts/{id}/zip",
                    "workflow_run": {"id": run, "head_branch": branch, "repository_id": 7, "head_repository_id": head_repo}}

        def zipped(commit, files):
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w") as archive:
                archive.writestr("commit", commit + "\n")
                archive.writestr("files", files)
            return buf.getvalue()

        listing = json.dumps({"artifacts": [art(1, "2026-11-22T01:00:00Z", 11), art(2, "2026-11-22T02:00:00Z", 12),
                                            art(3, "2026-11-22T03:00:00Z", 13, head_repo=9),
                                            art(4, "2026-11-22T04:00:00Z", 14, branch="other"),
                                            art(5, "2026-11-22T05:00:00Z", 99)]}).encode()
        calls = []

        def get(url, token):
            calls.append((url, token))
            if "/actions/artifacts?" in url:
                return 200, {}, listing
            if url == "https://api.example/artifacts/2/zip":
                return 302, {"Location": "https://blob.example/2"}, b""
            if url == "https://blob.example/2":
                return 200, {}, zipped("a" * 40, "test/a.test.ts\n")
            return 404, {}, b""

        out = Path(self.enterContext(tempfile.TemporaryDirectory())) / "before"
        said = history.passed_before("o/r", "lane/x", 3, 99, out, get=get)
        self.assertIn("from run 12", said)
        self.assertEqual((out / "commit").read_text().strip(), "a" * 40)
        self.assertEqual((out / "files").read_text(), "test/a.test.ts\n")
        self.assertEqual(len(calls), 3)
        self.assertIsNone(calls[2][1])  # the storage host never gets the token

    def test_a_failed_read_writes_nothing(self):
        out = Path(self.enterContext(tempfile.TemporaryDirectory())) / "before"
        said = history.passed_before("o/r", "lane/x", 1, 99, out, get=lambda url, token: (403, {}, b""))
        self.assertIn("403", said)
        self.assertFalse(out.exists())

    def test_the_batch_list_drops_files_whose_last_real_run_is_too_old(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as archive:
            archive.writestr("commit", "b" * 40 + "\n")
            archive.writestr("files", "test/new.test.ts\ntest/old.test.ts\ntest/undated.test.ts\n")
            archive.writestr("ran", "1000 test/new.test.ts\n10 test/old.test.ts\n")
        listing = json.dumps({"artifacts": [
            {"id": 5, "name": "react-apps-batch-passed-shard2", "created_at": "2026-11-22T01:00:00Z", "expired": False,
             "archive_download_url": "https://api.example/artifacts/5/zip",
             "workflow_run": {"id": 50, "head_branch": "feat-cmux-next", "repository_id": 7, "head_repository_id": 7}},
            {"id": 6, "name": "react-apps-passed-shard2", "created_at": "2026-11-22T02:00:00Z", "expired": False,
             "archive_download_url": "https://api.example/artifacts/6/zip",
             "workflow_run": {"id": 60, "head_branch": "feat-cmux-next", "repository_id": 7, "head_repository_id": 7}},
        ]}).encode()
        urls = []

        def get(url, token):
            urls.append(url)
            if "/actions/artifacts?" in url:
                return 200, {}, listing
            if url == "https://api.example/artifacts/5/zip":
                return 200, {}, buf.getvalue()
            return 404, {}, b""

        out = Path(self.enterContext(tempfile.TemporaryDirectory())) / "before"
        said = history.passed_before("o/r", "feat-cmux-next", 2, 99, out, get=get,
                                     artifact=history.BATCH_PASSED_ARTIFACT, max_age_hours=1, now=1000 + 3000)
        self.assertIn("name=react-apps-batch-passed-shard2", urls[0])
        self.assertIn("2 last ran over 1 h ago", said)
        self.assertEqual((out / "files").read_text(), "test/new.test.ts\n")
        self.assertEqual((out / "ran").read_text(), "1000 test/new.test.ts\n")

    def test_passed_ran_carries_a_reused_files_time_and_dates_a_run_file_now(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        passed, before = root / "passed", root / "before"
        passed.mkdir()
        before.mkdir()
        (passed / "files").write_text("test/ran.test.ts\ntest/kept.test.ts\ntest/kept.test.ts\n")
        (before / "ran").write_text("500 test/kept.test.ts\n400 test/ran.test.ts\n")
        (root / "reused").write_text("test/kept.test.ts\n")
        self.assertEqual(history.passed_ran(passed, before, root / "reused", now=900), 2)
        self.assertEqual((passed / "ran").read_text(), "900 test/ran.test.ts\n500 test/kept.test.ts\n")
        # No earlier times (a first list): a reused file with no time is dated now, so it runs within the bound.
        (before / "ran").unlink()
        history.passed_ran(passed, before, root / "reused", now=950)
        self.assertEqual((passed / "ran").read_text(), "950 test/ran.test.ts\n950 test/kept.test.ts\n")


class SharedBaseReplay(unittest.TestCase):
    """A base check reads the base replays other pull requests' base checks shared at its merge parent's inputs key."""

    @staticmethod
    def art(id, at, run, name="webviews-base-replay-k-t", head_repo=7, expired=False):
        return {"id": id, "name": name, "created_at": at, "expired": expired,
                "archive_download_url": f"https://api.example/artifacts/{id}/zip",
                "workflow_run": {"id": run, "head_branch": f"lane/{run}", "repository_id": 7,
                                 "head_repository_id": head_repo}}

    @staticmethod
    def zipped(runs):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as archive:
            archive.writestr("history.json", json.dumps({"runs": runs}))
        return buf.getvalue()

    def test_another_pull_requests_replay_answers_known_and_forks_this_run_and_other_keys_do_not(self):
        name = "webviews-base-replay-k-t"
        listing = json.dumps({"artifacts": [
            self.art(1, "2026-11-22T01:00:00Z", 11), self.art(2, "2026-11-22T02:00:00Z", 12, head_repo=9),
            self.art(3, "2026-11-22T03:00:00Z", 99), self.art(4, "2026-11-22T04:00:00Z", 14, name="webviews-base-replay-x-t"),
            self.art(5, "2026-11-22T05:00:00Z", 15, expired=True)]}).encode()
        shared = history.record([], "b" * 40, 1000.0, {"test/a.test.ts > a": False, "test/b.test.ts > b": True}, "k")
        wrong_key = history.record([], "c" * 40, 1001.0, {"test/c.test.ts > c": False}, "other")
        calls = []

        def get(url, token):
            calls.append(url)
            if "/actions/artifacts?" in url:
                return 200, {}, listing
            if url == "https://api.example/artifacts/1/zip":
                return 302, {"Location": "https://blob.example/1"}, b""
            if url == "https://blob.example/1":
                return 200, {}, self.zipped(shared + wrong_key)
            return 404, {}, b""

        runs, said = history.fetch_shared("o/r", name, "k", 99, "tok", get=get)
        self.assertEqual([r["sha"] for r in runs], ["b" * 40])  # only run 11's, and only its runs at key k
        self.assertIn("1 shared base replays from 1", said)
        self.assertNotIn("https://api.example/artifacts/2/zip", calls)
        head = {"test/a.test.ts > a": False, "test/b.test.ts > b": False}
        base, replay = history.known(history.with_shared([], runs), "k", head)
        # A red answers from one replay; a green needs GREEN_SAMPLES runs, so b's file still replays.
        self.assertEqual(base, {"test/a.test.ts > a": False})
        self.assertEqual(replay, ["test/b.test.ts"])

    def test_a_failed_listing_reads_nothing_and_says_why(self):
        runs, said = history.fetch_shared("o/r", "webviews-base-replay-k-t", "k", 1, None,
                                          get=lambda url, token: (403, {}, b""))
        self.assertEqual(runs, [])
        self.assertIn("403", said)

    def test_the_tools_key_moves_with_the_runner_and_the_workflow(self):
        folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        runner = folder / "runner"
        runner.mkdir()
        (runner / "run-webviews-tests.sh").write_text("a\n")
        workflow = folder / "ci-web.yml"
        workflow.write_text("w\n")
        first = history.tools_key(runner, workflow)
        self.assertEqual(first, history.tools_key(runner, workflow))
        (runner / "run-webviews-tests.sh").write_text("b\n")
        second = history.tools_key(runner, workflow)
        self.assertNotEqual(first, second)
        workflow.write_text("w2\n")
        self.assertNotEqual(second, history.tools_key(runner, workflow))

    def test_the_base_check_reads_known_from_the_shared_history_and_uploads_its_own_replay(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn('known "$history.shared"', text)
        self.assertIn("fetch-shared", text)
        self.assertIn("name: ${{ steps.history.outputs.shared }}", text)
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", text.split("- name: Share this base replay", 1)[1].split("run:", 1)[0])


class Workflow(unittest.TestCase):
    def test_base_materializes_only_for_replay_or_unreadable_results(self):
        steps = _workflow_doc()["jobs"]["react-apps-base-check"]["steps"]
        by_name = {s["name"]: s for s in steps}
        sparse = by_name["Checkout the sparse merge commit"]
        full = by_name["Checkout the full merge commit"]
        self.assertEqual(sparse["if"], "${{ steps.plan.outputs.paths != '' }}")
        self.assertEqual(full["if"], "${{ !(steps.plan.outputs.paths != '') }}")
        self.assertEqual(sparse["with"]["sparse-checkout"], (
            "/.github/actions/\n"
            "/.node-version\n"
            "/scripts/ci/\n"
            "/scripts/cmux-next/private-bun.sh\n"
            "/scripts/cmux-next/web-bundle-key.py\n"
            "/scripts/cmux-next/build-web-bundles.sh\n"
            "/webviews/package.json\n"
        ))
        self.assertIs(sparse["with"]["sparse-checkout-cone-mode"], False)
        self.assertNotIn("sparse-checkout", full["with"])
        self.assertEqual(by_name["Download the early base results"]["if"], "${{ steps.head.outputs.reds != '0' }}")
        # Preserve the planner's fail-safe full checkout when a shard map cannot be decoded.
        for data, count in [("{}", "0"), ('{"a.ts": true}', "0"), ('{"a.ts": false}', "1"), ("{", "unknown")]:
            with self.subTest(count=count), tempfile.TemporaryDirectory() as tmp:
                root = git_fixture_env.init_repo(Path(tmp) / "repo")
                env = git_fixture_env.fixture_env(dict(os.environ, RUNNER_TEMP=tmp, GITHUB_OUTPUT=tmp + "/outputs"))

                def git(*args):
                    return subprocess.check_output(["git", "-c", "user.name=test", "-c", "user.email=test@example.org",
                                                    *args], cwd=root, env=env, text=True).strip()

                for path in (".node-version", ".github/actions/ci-infra-lay/action.yml", "webviews/package.json",
                             "webviews/a.ts", "scripts/ci/pin-browser-test-font.sh", "scripts/ci/apt-no-service-restarts.sh",
                             "scripts/ci/playwright-install.sh", "scripts/ci/compile_preflight.py", "scripts/ci/ci_process_tree.py"):
                    (root / path).parent.mkdir(parents=True, exist_ok=True)
                    (root / path).write_text("base")
                (root / "scripts/ci/webviews_test_results.py").write_bytes(SCRIPT.with_name("webviews_test_results.py").read_bytes())
                (root / "scripts/ci/pin-browser-test-font.sh").chmod(0o755)
                (root / "scripts/ci/result-link.py").symlink_to("webviews_test_results.py")
                git("add", ".")
                git("commit", "-qm", "base")
                base = git("rev-parse", "HEAD")
                (root / "webviews/a.ts").write_text("head")
                git("commit", "-qam", "head")
                env["GITHUB_SHA"] = git("rev-parse", "HEAD")
                raw = Path(tmp) / "head-shards"
                raw.mkdir()
                (raw / "webviews-head-results.json").write_text(data)
                subprocess.run(["bash", "-e", "-c", by_name["Plan the replay checkout"]["run"]], cwd=root, env=env,
                               capture_output=True, check=True)
                lines = Path(env["GITHUB_OUTPUT"]).read_text().splitlines()
                self.assertEqual(bool(lines), count == "0")
                if lines:
                    git("sparse-checkout", "set", "--no-cone", *lines[1:-1])
                self.assertTrue((root / ".github/actions/ci-infra-lay/action.yml").exists())
                results = Path(tmp) / "head-results"
                results.mkdir()
                (results / "webviews-head-results.json").write_text(data)

                def run(name):
                    subprocess.run(["bash", "-e", "-c", by_name[name]["run"]], cwd=root, env=env,
                                   capture_output=True, check=True)

                run("Use the merge parent as the base")
                self.assertIn("reds=" + count, Path(env["GITHUB_OUTPUT"]).read_text().splitlines())
                self.assertEqual(git("rev-parse", "HEAD"), base)
                self.assertEqual(git("write-tree"), git("rev-parse", "HEAD^{tree}"))
                self.assertTrue((root / "webviews/package.json").exists())
                self.assertEqual((root / "webviews/a.ts").exists(), count != "0")
                self.assertTrue(os.access(root / "scripts/ci/pin-browser-test-font.sh", os.X_OK))
                self.assertEqual(os.readlink(root / "scripts/ci/result-link.py"), "webviews_test_results.py")
                run("Check out the head again")
                self.assertEqual((root / "webviews/a.ts").read_text(), "head")
                self.assertTrue(os.access(root / "scripts/ci/pin-browser-test-font.sh", os.X_OK))
                self.assertEqual(os.readlink(root / "scripts/ci/result-link.py"), "webviews_test_results.py")

    def job(self, name):
        text = WORKFLOW.read_text(encoding="utf-8")
        start = text.index(f"\n  {name}:\n") + 1
        end = re.search(r"\n  [a-z][a-z0-9-]*:\n", text[start + 1:])
        return text[start:start + 1 + end.start()] if end else text[start:]

    def test_bundle_consumers_install_once_built_outputs_and_reject_bad_manifests(self):
        """Execute each consumer with instrumented builders: shards/replays never silently recompile artifacts."""
        jobs = _workflow_doc()["jobs"]
        cases = [("react-apps-check-shard", "Build the web bundles", "head", "head", "", False),
                 ("react-apps-base-early", "Build base web bundles", "base", "head", "base", False),
                 ("react-apps-base-check", "Build head web bundles", "head", "head", "", False),
                 ("react-apps-base-check", "Build base web bundles", "base", "head", "base", False),
                 ("react-apps-base-check", "Build base web bundles", "head", "head", "", False),
                 ("react-apps-base-check", "Build base web bundles", "base", "head", "", True)]
        for job, name, key, head, base, compiles in cases:
            script = next(s["run"] for s in jobs[job]["steps"] if s.get("name") == name)
            for valid in (True, False):
                with self.subTest(job=job, name=name, key=key, base=base, valid=valid), tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    (root / "scripts/cmux-next").mkdir(parents=True)
                    (root / "scripts/ci").mkdir(parents=True)
                    (root / "webviews").mkdir()
                    (root / "scripts/cmux-next/web-bundle-key.py").write_text("import os; print(os.environ['KEY'])")
                    verifier = "import os,sys; sys.exit(0 if os.environ['VALID'] == '1' else 1)"
                    (root / "scripts/ci/compile_preflight.py").write_text(verifier)
                    (root / "compile_preflight.py").write_text(verifier)
                    builder = root / "scripts/cmux-next/build-web-bundles.sh"
                    builder.write_text('#!/bin/bash\nprintf "%s\\n" "$*" >> "$RUNNER_TEMP/builds"\n')
                    builder.chmod(0o755)
                    bun = root / "bun"
                    bun.write_text("#!/bin/bash\nexit 0\n")
                    bun.chmod(0o755)
                    env = dict(os.environ, RUNNER_TEMP=tmp, PATH=tmp + os.pathsep + os.environ["PATH"],
                               GITHUB_EVENT_NAME="pull_request", BASE_ARTIFACT=base, HEAD_ARTIFACT=head, KEY=key, VALID="1" if valid else "0")
                    result = subprocess.run(["bash", "-e", "-c", script], cwd=root, env=env, capture_output=True, text=True)
                    if valid or compiles:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        calls = (root / "builds").read_text().splitlines()
                        self.assertEqual(len(calls), 1)
                        self.assertEqual(calls[0].startswith("--force"), compiles)
                        if not compiles:
                            self.assertIn("--from", calls[0])
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertFalse((root / "builds").exists(), "invalid output must not trigger a duplicate fallback build")
        source = next(s["run"] for s in jobs["react-apps-check-shard"]["steps"] if s.get("id") == "source-build")
        self.assertIn("check-webviews-bun-version.sh", source)
        self.assertIn("verify:tanstack-router", source)
        self.assertIn('if [ "$GITHUB_EVENT_NAME" != pull_request ]; then', source)
        self.assertEqual(source.count("build-webviews-app.sh"), 1)

    def test_non_pr_historical_sources_keep_their_old_build_path_when_producer_skips(self):
        jobs = _workflow_doc()["jobs"]
        shard = jobs["react-apps-check-shard"]
        steps = {s.get("id"): s for s in shard["steps"]}
        def enabled(expression, event_name):
            context = {"github.event_name": event_name, "needs.web-subarea-scope.result": "success",
                       "needs.react-apps-head-bundles.result": "skipped", "inputs.web": "true",
                       "inputs.only": "", "needs.web-subarea-scope.outputs.react_apps": "true"}
            body = expression.removeprefix("${{").removesuffix("}}")
            body = re.sub(r"\b(?:github|vars|needs|inputs)(?:\.[A-Za-z_*][\w*-]*)+",
                          lambda m: repr(context.get(m.group(0), "")), body)
            return eval(body.replace("!cancelled()", "True").replace("&&", " and ").replace("||", " or "),
                        {"__builtins__": {}}, {"true": True, "false": False, "contains": lambda a, b: b in a})
        for event_name in ("workflow_dispatch", "push"):
            with self.subTest(event=event_name), tempfile.TemporaryDirectory() as tmp:
                self.assertFalse(enabled(jobs["react-apps-head-bundles"]["if"], event_name))
                self.assertTrue(enabled(shard["if"], event_name), "skipped producer cannot skip non-PR tests")
                root = Path(tmp)
                (root / "scripts/cmux-next").mkdir(parents=True)
                for name in ("scripts/build-webviews-app.sh", "scripts/cmux-next/build-web-bundles.sh"):
                    path = root / name
                    path.write_text('#!/bin/bash\nprintf "%s\\n" "$*" >> "$RUNNER_TEMP/builds"\n')
                    path.chmod(0o755)
                # Deliberately no manifest helper, R2 action or source-key script: a historical probe predates them.
                env = dict(os.environ, RUNNER_TEMP=tmp, GITHUB_EVENT_NAME=event_name, RESTORED="")
                for step in ("source-build", "bundles"):
                    result = subprocess.run(["bash", "-e", "-c", steps[step]["run"]], cwd=root, env=env,
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual((root / "builds").read_text().splitlines(), ["--check --skip-typecheck", "--force"])

    def test_early_bundle_plan_builds_only_for_known_red_files_and_distinct_sources(self):
        jobs = _workflow_doc()["jobs"]
        plan = next(s["run"] for s in jobs["web-subarea-scope"]["steps"] if s.get("id") == "base-bundle-plan")
        producer = jobs["react-apps-base-bundles"]
        self.assertIn("base_bundle_ref != ''", producer["if"])
        self.assertIn("base_bundle_same != 'true'", producer["if"])
        for red, same in ((False, False), (True, False), (True, True)):
            with self.subTest(red=red, same=same), tempfile.TemporaryDirectory() as tmp:
                # RUNNER_TEMP sits beside the checkout, as on a runner, not in it: a runner whose git keeps a state
                # file in RUNNER_TEMP (.git-invocation-counts.json) had it committed by `git add .` and rewritten by
                # the next git call, and the plan's `git checkout` of the base refused to overwrite it.
                root = Path(tmp) / "checkout"
                runner_temp = Path(tmp) / "runner-temp"
                runner_temp.mkdir()
                (root / "scripts/cmux-next").mkdir(parents=True)
                (root / "scripts/ci").mkdir(parents=True)
                (root / "scripts/ci/webviews_test_history.py").write_text(SCRIPT.read_text())
                (root / "scripts/cmux-next/web-bundle-key.py").write_text("from pathlib import Path; print(Path('input').read_text())")
                (root / "webviews/test").mkdir(parents=True)
                (root / "webviews/test/one.test.ts").write_text("test")
                (root / "input").write_text("base")
                env = git_fixture_env.fixture_env(dict(os.environ, RUNNER_TEMP=str(runner_temp),
                                                       GITHUB_OUTPUT=str(runner_temp / "output"), REACT_APPS_CLASS="full"))
                def git(*args):
                    return subprocess.check_output(["git", *args], cwd=root, env=env, text=True).strip()
                git("init", "-q")
                git("add", ".")
                git("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "base")
                base = git("rev-parse", "HEAD")
                if not same:
                    (root / "input").write_text("head")
                git("add", ".")
                git("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "--allow-empty", "-qm", "head")
                head = git("rev-parse", "HEAD")
                duration = runner_temp / "webviews-durations"
                duration.mkdir()
                (duration / "base-reds.json").write_text(json.dumps({"inputs": "fixture", "red": ["test/one.test.ts > test"] if red else []}))
                (duration / "manifest.json").write_text("{}")
                result = subprocess.run(["bash", "-e", "-c", plan], cwd=root, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(git("rev-parse", "HEAD"), head, "planning restores the source checkout")
                output = (runner_temp / "output").read_text() if (runner_temp / "output").exists() else ""
                self.assertEqual("ref=" in output, red)
                self.assertEqual("same=true" in output, red and same)
                if red:
                    self.assertIn(base, output)

    def test_a_pull_request_shard_stopped_before_its_results_is_red(self):
        """A SIGTERM'd test step under continue-on-error left the shard green, so a failed-job rerun never retried it
        and the base check failed on every attempt (cmux#49337, run 44955291325). The gate step fails it."""
        shard = self.job("react-apps-check-shard")
        gate = shard[shard.index("      - name: Fail on the gate checks"):]
        self.assertIn("WEBVIEW_TESTS: ${{ steps.webview-tests.outcome }}", gate)
        script = gate[gate.index("run: |") + len("run: |"):]
        script = textwrap.dedent(script.split("\n      - name: ")[0])
        script = script[:script.index("for gate in")] + 'exit "$failed"\n'
        with tempfile.TemporaryDirectory() as tmp:
            results = Path(tmp) / "webviews-head-results.json"
            def run(event, outcome):
                env = dict(os.environ, GITHUB_EVENT_NAME=event, WEBVIEW_TESTS=outcome, HEAD_RESULTS=str(results))
                return subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True).returncode
            self.assertEqual(run("pull_request", "failure"), 1)
            self.assertEqual(run("push", "failure"), 0)
            self.assertEqual(run("pull_request", "success"), 0)
            results.write_text("{}")
            self.assertEqual(run("pull_request", "failure"), 0)

    def test_cache_only_history_stays_out_of_the_artifact_across_pushes(self):
        steps = {s["name"]: s for s in _workflow_doc()["jobs"]["webviews-test-history"]["steps"]}
        restore = steps["Restore the history"]["run"]
        stage = steps["Stage the history for the cache"]
        self.assertIn("steps.history-restore.outputs.fresh", stage["env"]["CACHE_ONLY"])
        self.assertIn("steps.history-restore.outputs.fresh != 'true'", steps["Save the history"]["if"])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            output = root / "output"
            history_file = root / "webviews-test-history/history.json"
            cached = root / ".webviews-test-history-cache/history.json"
            env = git_fixture_env.fixture_env({"RUNNER_TEMP": tmp, "GITHUB_OUTPUT": str(output),
                                               "BRANCH": "base", "GITHUB_REPOSITORY": "o/r"})
            # The fourth push restores the complete, unmarked cache saved after the artifact recovered.
            pushes = [
                ("cold cache", [], True),
                ("cache after bootstrap", [0], True),
                ("artifact recovered", ["canonical"], False),
                ("complete cache", ["canonical", 2], False),
            ]
            for push, (source, expected_runs, cache_only) in enumerate(pushes):
                with self.subTest(source=source):
                    output.write_text("")
                    fetch = "return 1"
                    if source == "artifact recovered":
                        fetch = """printf '%s' '{"runs":["canonical"]}' > "$3" """
                    subprocess.run(["bash", "-eu", "-c", "python3() { " + fetch + "; }\n" + restore],
                                   cwd=root, env=env, check=True)
                    fresh = output.read_text().strip() == "fresh=true"
                    self.assertEqual(fresh, cache_only)
                    runs = json.loads(history_file.read_text())["runs"]
                    self.assertEqual(runs, expected_runs)
                    # The record command serializes the runs, dropping any cache metadata.
                    history_file.write_text(json.dumps({"runs": runs + [push]}))
                    subprocess.run(["bash", "-eu", "-c", stage["run"]], cwd=root,
                                   env={**env, "CACHE_ONLY": str(fresh).lower()}, check=True)
                    self.assertEqual(json.loads(cached.read_text()).get("cache_only", False), fresh)

    def test_pushes_save_the_history_and_pull_requests_only_read_it(self):
        upkeep = self.job("webviews-test-history")
        self.assertIn("github.event_name == 'push'", upkeep)
        self.assertIn("webviews_test_history.py record", upkeep)
        self.assertIn('history="$RUNNER_TEMP/webviews-test-history/history.json"', upkeep)
        self.assertIn('webviews_test_history.py fetch "$history"', upkeep)
        self.assertIn('--branch "$BRANCH"', upkeep)
        self.assertIn("name: webviews-test-history\n", upkeep)
        # The job outlasts its restore step's rate-limit wait, or a spent quota cancels it before the save (run 46081509797).
        job_minutes = int(re.search(r"\n    timeout-minutes: (\d+)\n", upkeep).group(1))
        step_minutes = int(re.search(r"id: history-restore\n(?:.*\n)*?\s+timeout-minutes: (\d+)\n", upkeep).group(1))
        self.assertGreater(job_minutes, step_minutes)
        # The local cache actions run scripts/ci helpers; the sparse checkout must carry them (exit 127 there, same run).
        for helper in ("scripts/ci/r2-cache.sh", "scripts/ci/cache_restore_receipt.py"):
            self.assertIn(f"            {helper}\n", upkeep)
        # One fixed cache key was never replaced, so the next push restored a stale history (2026-11-08): every save
        # takes a key of its own and every restore takes the newest by prefix. The path is relative to the workspace
        # in both, since the cache version hashes the path as written and runner.temp differs between runners.
        scope = self.job("web-subarea-scope")
        # The base check read the history over the API alone, and a 403 there replayed every red file (2026-11-21).
        base_check = self.job("react-apps-base-check")
        for text, key in ((upkeep, "webviews-test-history-${{ github.ref_name }}-${{ github.run_id }}-${{ github.run_attempt }}"),
                          (scope, "webviews-test-history-${{ github.base_ref }}-${{ github.run_id }}"),
                          (base_check, "webviews-test-history-${{ github.base_ref }}-${{ github.run_id }}")):
            self.assertIn(f"key: {key}\n", text)
            paths = re.findall(r"path: ([^\n]+)\n\s+key: webviews-test-history-", text)
            self.assertTrue(paths)
            # r2-cache.sh saves directories. Passing history.json itself quietly skips the upload.
            self.assertEqual(set(paths), {".webviews-test-history-cache"})
            self.assertIn("cached=.webviews-test-history-cache/history.json", text)
        self.assertIn("restore-keys: webviews-test-history-${{ github.ref_name }}-\n", upkeep)
        self.assertIn("restore-keys: webviews-test-history-${{ github.base_ref }}-\n", scope)
        self.assertIn("uses: ./.github/actions/cache-save\n", upkeep)
        self.assertNotIn("cache-save", scope)
        self.assertIn("restore-keys: webviews-test-history-${{ github.base_ref }}-\n", base_check)
        self.assertNotIn("cache-save", base_check)
        self.assertIn("webview test history: the Actions cache's copy", base_check)
        # R2, not the GitHub cache: that store is over its 10 GB cap and evicted the base's history before pull
        # requests read it (2026-11-25), so base comparisons missed. Every save and restore of it names the backend.
        for text in (upkeep, scope, base_check):
            self.assertNotIn("actions/cache/", text.split("webviews-test-history-")[0][-400:])
            self.assertEqual(len(re.findall(r"backend: r2\n\s+path: \.webviews-test-history-cache\n", text)),
                             len(re.findall(r"path: \.webviews-test-history-cache\n\s+key:", text)))
        # Optional upkeep: every step keeps going, so a stalled download or save never reddens a push. Only the last
        # two, after the history is saved, may turn the job red: a run that recorded nothing (no verdict is no green,
        # NoDataIsNoGreen) and the last, which names reds stuck on the base.
        steps = upkeep.split("\n      - name: ")[1:]
        self.assertTrue(steps)
        self.assertTrue(steps[-1].startswith("Name webview reds stuck on the base"), steps[-1])
        self.assertTrue(steps[-2].startswith("A run that recorded nothing is red"), steps[-2])
        self.assertNotIn("continue-on-error", steps[-2])
        self.assertIn("if: ${{ steps.history-record.outcome != 'success' }}", steps[-2])
        for step in steps[:-2]:
            self.assertIn("continue-on-error: true", step, step)
        self.assertNotIn("continue-on-error", steps[-1])
        self.assertIn("if: ${{ steps.history-record.outcome == 'success' }}", steps[-1])
        self.assertIn('webviews_test_history.py stuck "$RUNNER_TEMP/webviews-test-history/history.json"', steps[-1])
        self.assertIn('--summary "$GITHUB_STEP_SUMMARY" --fail', steps[-1])
        shard = self.job("react-apps-check-shard")
        upload = shard[shard.index("      - name: Upload this push's webview results"):]
        upload = upload[:upload.index("\n      - name:", 10)]
        self.assertIn("github.event_name == 'push'", upload)
        self.assertIn("continue-on-error: true", upload)
        self.assertIn("name: webviews-test-history-shard${{ matrix.shard }}", upload)
        gate = shard[shard.index("      - name: Fail on the gate checks"):]
        self.assertIn("HISTORY_UPLOAD: ${{ steps.history-upload.outcome }}", gate)
        self.assertNotIn('"HISTORY_UPLOAD|', gate)  # read as a warning, never one of the failing gates
        base = self.job("react-apps-base-check")
        restore = base[base.index("      - name: Restore the base's webview test history"):]
        restore = restore[:restore.index("\n      - name:", 10)]
        self.assertIn('webviews_test_history.py" fetch', restore)
        self.assertIn('--branch "$BASE_REF"', restore)
        self.assertIn("continue-on-error: true", restore)
        # A pull request never writes the base's push history: its only upload is its own replay, under the shared name.
        span = base.split("Restore the base's webview test history")[1].split("Fail on the change")[0]
        self.assertEqual(span.count("upload-artifact"), 1)
        self.assertNotIn("name: webviews-test-history", span)
        self.assertIn("name: ${{ steps.history.outputs.shared }}", span)
        self.assertNotIn("actions/cache/save", base)  # a pull request never writes the base's history
        self.assertIn('webviews_test_history.py" flaky', base)

    def test_the_web_bisect_reads_the_history_artifact(self):
        # The cache it restored is no longer saved (#38716): it read nothing, and known flakes stayed bisectable.
        text = (ROOT / ".github/workflows/cmux-next-web.yml").read_text(encoding="utf-8")
        start = text.index("\n  web-bisect:\n") + 1
        end = re.search(r"\n  [a-z][a-z0-9-]*:\n", text[start + 1:])
        job = text[start:start + 1 + end.start()] if end else text[start:]
        restore = job[job.index("      - name: Restore the base's webview test history"):]
        restore = restore[:restore.index("\n      - name:", 10)]
        self.assertIn('webviews_test_history.py fetch "$RUNNER_TEMP/webviews-test-history/history.json"', restore)
        self.assertIn('--branch "$BRANCH"', restore)
        self.assertIn("continue-on-error: true", restore)
        self.assertNotIn("webviews-test-history-${{", job)
        block = job[job.index("    permissions:\n"):].split("\n    ", 3)
        self.assertEqual(block[1:3], ["  contents: read", "  actions: read"])

    def test_only_the_artifact_reading_jobs_ask_for_actions_read(self):
        # The history and a shard's passes at the previous head (passed-before) are artifacts: listing and downloading
        # them takes actions: read, nothing more.
        for name in ("webviews-test-history", "react-apps-base-check", "react-apps-check-shard"):
            job = self.job(name)
            block = job[job.index("    permissions:\n"):].split("\n    ", 3)
            self.assertEqual(block[1:3], ["  contents: read", "  actions: read"], name)

    def test_the_replay_fetches_the_history_unless_the_head_results_say_no_reds(self):
        # Head results it cannot read are unknown, not "no reds": skipping the fetch then left the flaky list empty.
        base = self.job("react-apps-base-check")
        step = base[base.index("      - name: Restore the base's webview test history"):]
        step = step[:step.index("\n      - name:", 10)]
        body = step[step.index("        run: |\n") + len("        run: |\n"):].splitlines()
        script = "\n".join(line[10:] for line in itertools.takewhile(lambda line: line.startswith(" " * 10), body))

        def fetched(results):
            with tempfile.TemporaryDirectory() as temp:
                runner = Path(temp, "head-results/runner")
                runner.mkdir(parents=True)
                (runner / "webviews_test_results.py").write_text(
                    (ROOT / "scripts/ci/webviews_test_results.py").read_text(encoding="utf-8"), encoding="utf-8")
                (runner / "webviews_test_history.py").write_text(
                    "import pathlib, sys\npathlib.Path(sys.argv[0]).with_name('fetched').touch()\n", encoding="utf-8")
                head = Path(temp, "head-results/webviews-head-results.json")
                if results is not None:
                    head.write_text(results, encoding="utf-8")
                subprocess.run(["bash", "-c", script], check=True, capture_output=True, env=git_fixture_env.fixture_env({
                    "PATH": f"{Path(sys.executable).parent}:/usr/bin:/bin", "RUNNER_TEMP": temp, "HEAD_RESULTS": str(head),
                    "GITHUB_REPOSITORY": "manaflow-ai/cmux", "BASE_REF": "feat-cmux-next"}))
                return (runner / "fetched").exists()

        self.assertFalse(fetched(json.dumps({f"{FILE} > a": True})))
        self.assertTrue(fetched(json.dumps({f"{FILE} > a": False})))
        self.assertTrue(fetched(None))  # missing
        self.assertTrue(fetched("{not json"))  # unreadable

    def test_the_replay_takes_the_bases_verdicts_from_a_push_with_its_inputs(self):
        base = self.job("react-apps-base-check")
        step = base[base.index("      - name: Restore the base's webview test history"):]
        step = step[:step.index("\n      - name:", 10)]
        body = step[step.index("        run: |\n") + len("        run: |\n"):].splitlines()
        script = "\n".join(line[10:] for line in itertools.takewhile(lambda line: line.startswith(" " * 10), body))
        other = "test/other.test.ts"
        with tempfile.TemporaryDirectory() as temp:
            runner = Path(temp, "head-results/runner")
            runner.mkdir(parents=True)
            (runner / "webviews_test_results.py").write_text(
                (ROOT / "scripts/ci/webviews_test_results.py").read_text(encoding="utf-8"), encoding="utf-8")
            (runner / "real_history.py").write_text(SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")
            pushes = history.record([], "sha0", 1000, {FILE: True}, "same")
            pushes = history.record(pushes, "sha1", 1001, {FILE: True}, "same")  # a green takes two samples
            # fetch writes this history; every other command is the real script's.
            (runner / "webviews_test_history.py").write_text(
                "import json, pathlib, runpy, sys\n"
                "if sys.argv[1] == 'fetch':\n"
                f"    pathlib.Path(sys.argv[2]).parent.mkdir(parents=True, exist_ok=True)\n"
                f"    pathlib.Path(sys.argv[2]).write_text(json.dumps({{'runs': {json.dumps(pushes)}}}))\n"
                "    sys.exit(0)\n"
                "sys.argv[0] = str(pathlib.Path(__file__).with_name('real_history.py'))\n"
                "runpy.run_path(sys.argv[0], run_name='__main__')\n", encoding="utf-8")
            # The merge parent's own copy prints its inputs key.
            Path(temp, "scripts/ci").mkdir(parents=True)
            Path(temp, "scripts/ci/webviews_test_history.py").write_text("print('same')\n", encoding="utf-8")
            head = Path(temp, "head-results/webviews-head-results.json")
            head.write_text(json.dumps({TEST: False, f"{other} > x": False}), encoding="utf-8")
            output = Path(temp, "output")
            subprocess.run(["bash", "-e", "-c", script], check=True, capture_output=True, cwd=temp, env=git_fixture_env.fixture_env({
                "PATH": f"{Path(sys.executable).parent}:/usr/bin:/bin", "RUNNER_TEMP": temp, "HEAD_RESULTS": str(head),
                "GITHUB_REPOSITORY": "manaflow-ai/cmux", "BASE_REF": "feat-cmux-next", "GITHUB_OUTPUT": str(output)}))
            self.assertEqual(output.read_text(encoding="utf-8"), "replay=1\n")
            self.assertEqual(Path(temp, "base-replay-files").read_text(encoding="utf-8"), f"{other}\n")
            self.assertEqual(json.loads(Path(temp, "base-known.json").read_text(encoding="utf-8")), {TEST: True})

    def test_the_replay_takes_the_early_base_runs_verdicts_and_replays_only_the_rest(self):
        """Run 43384458711: the base check replayed after the head shards what the base's push already had red, at
        its 17.9 min, to 30.8. With react-apps-base-early's results for this merge parent, those files need no
        replay; a red the early run did not reach still replays."""
        base = self.job("react-apps-base-check")
        step = base[base.index("      - name: Restore the base's webview test history"):]
        step = step[:step.index("\n      - name:", 10)]
        body = step[step.index("        run: |\n") + len("        run: |\n"):].splitlines()
        script = "\n".join(line[10:] for line in itertools.takewhile(lambda line: line.startswith(" " * 10), body))
        other, late = "test/other.test.ts", "test/late.test.ts"
        with tempfile.TemporaryDirectory() as temp:
            runner = Path(temp, "head-results/runner")
            runner.mkdir(parents=True)
            (runner / "webviews_test_results.py").write_text(
                (ROOT / "scripts/ci/webviews_test_results.py").read_text(encoding="utf-8"), encoding="utf-8")
            (runner / "real_history.py").write_text(SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")
            # The history holds no push at the merge parent's inputs: alone, it answers for nothing.
            (runner / "webviews_test_history.py").write_text(
                "import json, pathlib, runpy, sys\n"
                "if sys.argv[1] == 'fetch':\n"
                "    pathlib.Path(sys.argv[2]).parent.mkdir(parents=True, exist_ok=True)\n"
                "    pathlib.Path(sys.argv[2]).write_text(json.dumps({'runs': []}))\n"
                "    sys.exit(0)\n"
                "sys.argv[0] = str(pathlib.Path(__file__).with_name('real_history.py'))\n"
                "runpy.run_path(sys.argv[0], run_name='__main__')\n", encoding="utf-8")
            Path(temp, "scripts/ci").mkdir(parents=True)
            Path(temp, "scripts/ci/webviews_test_history.py").write_text("print('new-key')\n", encoding="utf-8")
            env = git_fixture_env.fixture_env({"PATH": f"{Path(sys.executable).parent}:/usr/bin:/bin"})
            subprocess.run(["git", "init", "-q"], cwd=temp, check=True, env=env)
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base"],
                           cwd=temp, check=True, env=env)
            sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=temp, check=True, capture_output=True, text=True,
                                 env=env).stdout.strip()
            Path(temp, "base-early").mkdir()
            Path(temp, "base-early/early-3.json").write_text(json.dumps({
                "sha": sha, "files": [FILE, other], "results": {TEST: False, f"{other} > x": True}}), encoding="utf-8")
            head = Path(temp, "head-results/webviews-head-results.json")
            head.write_text(json.dumps({TEST: False, f"{other} > x": False, f"{late} > y": False}), encoding="utf-8")
            output = Path(temp, "output")
            subprocess.run(["bash", "-e", "-c", script], check=True, capture_output=True, cwd=temp, env={**env,
                "RUNNER_TEMP": temp, "HEAD_RESULTS": str(head), "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "BASE_REF": "feat-cmux-next", "GITHUB_OUTPUT": str(output)})
            self.assertEqual(output.read_text(encoding="utf-8"), "replay=1\n")
            self.assertEqual(Path(temp, "base-replay-files").read_text(encoding="utf-8"), f"{late}\n")
            # The base's red excuses its name; the base's green leaves other's red the change's.
            self.assertEqual(json.loads(Path(temp, "base-known.json").read_text(encoding="utf-8")),
                             {TEST: False, f"{other} > x": True})
            # Early results from another merge parent answer for nothing.
            Path(temp, "base-early/early-3.json").write_text(json.dumps({
                "sha": "c" * 40, "files": [FILE, other], "results": {TEST: False, f"{other} > x": True}}), encoding="utf-8")
            subprocess.run(["bash", "-e", "-c", script], check=True, capture_output=True, cwd=temp, env={**env,
                "RUNNER_TEMP": temp, "HEAD_RESULTS": str(head), "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "BASE_REF": "feat-cmux-next", "GITHUB_OUTPUT": str(output)})
            self.assertEqual(output.read_text(encoding="utf-8"), "replay=1\nreplay=3\n")
            self.assertEqual(json.loads(Path(temp, "base-known.json").read_text(encoding="utf-8")), {})

    def test_only_full_ci_enumerates_the_early_replay_files(self):
        steps = _workflow_doc()["jobs"]["web-subarea-scope"]["steps"]
        pick = next(step for step in steps if step.get("id") == "react-shards")
        plan = next(step for step in steps if step.get("id") == "base-bundle-plan")
        self.assertEqual(plan["if"], "${{ steps.react-shards.outputs.early_base == 'true' }}")
        for full in ("false", "true"):
            with self.subTest(full=full), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                durations = root / "webviews-durations"
                durations.mkdir()
                files = durations / "pr-shard-files"
                files.write_text("stale\n")
                scripts = root / "scripts/ci"
                scripts.mkdir(parents=True)
                (scripts / "webviews_pr_shards.py").write_text(
                    'import sys\nif "--files-of" in sys.argv: print("picked.ts")\n'
                    'else: print(\'[ {"shard": 1} ]\')\n')
                (scripts / "react_apps_fleet.py").write_text('print("actions")\n')
                output = root / "output"
                subprocess.run(["bash", "-eo", "pipefail", "-c", 'timeout() { shift; "$@"; }\n' + pick["run"]],
                               check=True, cwd=root, capture_output=True, env={**os.environ, "RUNNER_TEMP": temp,
                               "GITHUB_OUTPUT": str(output), "GITHUB_EVENT_NAME": "pull_request", "FULL_CI": full,
                               "CI_WEBVIEWS_PR_BASE": "feat-cmux-next", "CI_WEBVIEWS_FULL_TO_BATCH": "1",
                               "REACT_APPS_SHARDS": "24"})
                outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual(json.loads(outputs["matrix"]), [{"shard": 1}])
                self.assertEqual(outputs["fleet"], "false")
                self.assertEqual(outputs.get("early_base", "false"), full)
                self.assertEqual(files.read_text() if files.exists() else None, "picked.ts\n" if full == "true" else None)

    def test_direct_shard_uses_the_graph_only_without_a_plan(self):
        steps = _workflow_doc()["jobs"]["react-apps-check-shard"]["steps"]
        run = next(step["run"] for step in steps if step["name"] == "Test webviews")
        start = run.index('affected_files="$RUNNER_TEMP/webviews-affected-files"')
        select = run[start:run.index('\nfi\n', start)].replace("${{ matrix.shard }}", "1")
        for direct, expected in ((["own file.ts"], "own file.ts\n"), ([], "{}\n"), (None, "closure.ts\n")):
            with self.subTest(direct=direct), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                (root / "webviews").mkdir()
                (root / "scripts/ci").mkdir(parents=True)
                (root / "scripts/ci/webviews_affected.py").write_text(
                    'from pathlib import Path\nPath("graph").touch()\nprint("closure.ts")\n')
                if direct is not None:
                    (root / "webviews-durations").mkdir()
                    (root / "webviews-durations/pr-shard-direct.json").write_text(json.dumps({"1": direct}))
                result = root / "results"
                subprocess.run(["bash", "-eo", "pipefail", "-c", select + '\ncat "$CMUX_WEB_TEST_FILES_FROM" > "$CMUX_WEB_TEST_RESULTS"'],
                               check=True, cwd=root / "webviews", capture_output=True, env={**os.environ,
                               "RUNNER_TEMP": temp, "CMUX_WEB_TEST_RESULTS": str(result), "CMUX_WEB_TEST_SHARD": "1",
                               "REACT_APPS_CLASS": "sampled", "BASE_REF": "HEAD^1"})
                self.assertEqual(result.read_text(), expected)
                self.assertEqual((root / "webviews/graph").exists(), direct is None)


    def test_fetch_verdict_is_skipped_when_known_or_flaky_already_empties_replay(self):
        base = self.job("react-apps-base-check")
        step = base[base.index("      - name: Restore the base's webview test history"):]
        step = step[:step.index("\n      - name:", 10)]
        body = step[step.index("        run: |\n") + len("        run: |\n"):].splitlines()
        script = "\n".join(line[10:] for line in itertools.takewhile(lambda line: line.startswith(" " * 10), body))

        def run_case(history_runs, head_map):
            with tempfile.TemporaryDirectory() as temp:
                runner = Path(temp, "head-results/runner")
                runner.mkdir(parents=True)
                (runner / "webviews_test_results.py").write_text(
                    (ROOT / "scripts/ci/webviews_test_results.py").read_text(encoding="utf-8"), encoding="utf-8")
                (runner / "real_history.py").write_text(SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")
                (runner / "test_reds.py").write_text("import sys; sys.exit(0)\n", encoding="utf-8")
                called = Path(temp, "fetch-verdict-called")
                (runner / "webviews_test_history.py").write_text(
                    "import json, pathlib, runpy, sys\n"
                    f"CALLED = pathlib.Path({str(called)!r})\n"
                    "if sys.argv[1] == 'fetch':\n"
                    "    pathlib.Path(sys.argv[2]).parent.mkdir(parents=True, exist_ok=True)\n"
                    f"    pathlib.Path(sys.argv[2]).write_text(json.dumps({{'runs': {history_runs!r}}}))\n"
                    "    sys.exit(0)\n"
                    "if sys.argv[1] == 'fetch-verdict':\n"
                    "    CALLED.write_text('1')\n"
                    "    sys.exit(0)\n"
                    "if sys.argv[1] == 'fetch-shared':\n"
                    "    pathlib.Path(sys.argv[3]).write_text(pathlib.Path(sys.argv[2]).read_text())\n"
                    "    sys.exit(0)\n"
                    "sys.argv[0] = str(pathlib.Path(__file__).with_name('real_history.py'))\n"
                    "runpy.run_path(sys.argv[0], run_name='__main__')\n", encoding="utf-8")
                Path(temp, "scripts/ci").mkdir(parents=True)
                Path(temp, "scripts/ci/webviews_test_history.py").write_text("print('same')\n", encoding="utf-8")
                env = git_fixture_env.fixture_env({"PATH": f"{Path(sys.executable).parent}:/usr/bin:/bin"})
                subprocess.run(["git", "init", "-q"], cwd=temp, check=True, env=env)
                subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base"],
                               cwd=temp, check=True, env=env)
                head = Path(temp, "head-results/webviews-head-results.json")
                head.write_text(json.dumps(head_map), encoding="utf-8")
                output = Path(temp, "output")
                subprocess.run(["bash", "-e", "-c", script], check=True, capture_output=True, cwd=temp, env={**env,
                    "RUNNER_TEMP": temp, "HEAD_RESULTS": str(head), "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                    "BASE_REF": "feat-cmux-next", "GITHUB_OUTPUT": str(output)})
                return called.exists(), output.read_text(encoding="utf-8")

        # 1) known already answers the only head red -> skip fetch-verdict!
        called, out = run_case(runs(False, keys=["same"]), {TEST: False})
        self.assertFalse(called, "fetch-verdict must not wait when known already emptied base-replay-files")
        self.assertIn("replay=0\n", out)

        # 2) flaky-only answers the only head red (flipped on recent base pushes) -> skip fetch-verdict!
        called, out = run_case(runs(False, True, False, keys=["old1", "old2", "old3"]), {TEST: False})
        self.assertFalse(called, "fetch-verdict must not wait when flaky-only already emptied base-replay-files")
        self.assertIn("replay=0\n", out)

        # 3) genuinely unanswered non-flaky red -> must still call fetch-verdict!
        called, out = run_case([], {TEST: False})
        self.assertTrue(called, "fetch-verdict must run when unanswered non-flaky files remain")
        self.assertIn("replay=1\n", out)


    def test_the_early_base_job_runs_the_replay_its_way_and_never_blocks_the_check(self):
        jobs = _workflow_doc()["jobs"]
        early, check = jobs["react-apps-base-early"], jobs["react-apps-base-check"]
        self.assertIn("web-subarea-scope", early["needs"])
        self.assertIn("react-apps-base-bundles", early["needs"])
        self.assertNotIn("react-apps-check-shard", early["needs"])  # alongside tests, not after them
        # Off pull requests unless labelled full-ci (1.10% of PR runner-minutes, no red caught, 11-13..19), and never
        # a need of the base check: a skipped need would skip the required replay.
        self.assertNotIn("react-apps-base-early", check["needs"])
        self.assertIn("react-apps-check-shard", check["needs"])
        self.assertIs(early["continue-on-error"], True)
        self.assertIn("contains(github.event.pull_request.labels.*.name, 'full-ci')", early["if"])
        self.assertIn("!cancelled()", early["if"])
        self.assertIn("!cancelled()", check["if"])  # skipped early producer must not skip the late replay
        self.assertIn("needs.react-apps-check-shard.result == 'success'", check["if"])
        sys.path.insert(0, str(ROOT / "tests"))
        import workflow_jobs  # noqa: PLC0415
        self.assertEqual(workflow_jobs.runs_on(early), workflow_jobs.runs_on(check))
        self.assertLess(early["timeout-minutes"], min(evaluate(jobs["react-apps-check-shard"]["timeout-minutes"], context) for context in EVENTS.values()))
        # 2 shards (run 43409592440's 12 ran 54 files one at a time; shard 1's 600 s timeout alone ended at 15.0 min),
        # each running its files at the head shards' widths, so the slowest file still ends before the head shards.
        include = early["strategy"]["matrix"]["include"]
        self.assertEqual(include, [{"shard": 1, "shard_count": 2}, {"shard": 2, "shard_count": 2}])
        steps = {s["name"]: s for s in early["steps"]}
        replay = next(s for s in check["steps"] if s["name"] == "Run base reds and compare")
        head = next(s for s in jobs["react-apps-check-shard"]["steps"] if s["name"] == "Test webviews")
        run = steps["Run the base reds"]
        for key in ("CMUX_NEXT_STYLE_GUARDS", "CMUX_WEB_TEST_RETRIES"):
            self.assertEqual(run["env"][key], replay["env"][key], key)
        for key in ("CMUX_WEB_TEST_JOBS", "CMUX_WEB_TEST_DEV_JOBS"):
            self.assertEqual(run["env"][key], head["env"][key], key)
        self.assertEqual(steps["Pick this shard's base reds"]["env"]["SHARD_COUNT"], "${{ matrix.shard_count }}")
        self.assertIn('--shard-count "$SHARD_COUNT"', steps["Pick this shard's base reds"]["run"])
        self.assertIn('env -u CMUX_WEB_TEST_FILES -u CMUX_WEB_TEST_SHARD -u CMUX_WEB_TEST_SHARD_COUNT -u CMUX_PR_CHANGED_FILES', run["run"])
        self.assertIn('bash "$early/runner/run-webviews-tests.sh"', run["run"])
        pick = steps["Pick this shard's base reds"]["run"]
        # The head's runner, then the merge parent, as the base check does.
        self.assertLess(pick.index("cp scripts/ci/run-webviews-tests.sh"), pick.index("git checkout -q --detach HEAD^1"))
        self.assertLess(pick.index("webviews_affected.py --base HEAD^1 --head HEAD"), pick.index("git checkout -q --detach HEAD^1"))
        self.assertIn("early-files", pick)
        scope = {s["name"]: s for s in jobs["web-subarea-scope"]["steps"]}
        for script in (pick, scope["Plan the early base bundle"]["run"]):
            self.assertLess(script.index("webviews-durations/pr-shard-files"), script.index("webviews_affected.py --base"))
            self.assertLess(script.index("webviews_affected.py --base"), script.index('only=(--only'))
        self.assertIn("--files-of", scope["Pick the react-apps-check shards"]["run"])
        self.assertIn("webviews-durations/pr-shard-files", scope["Upload the duration manifest"]["with"]["path"])
        self.assertEqual(steps["Upload the early base results"]["with"]["name"], "react-apps-base-early-shard${{ matrix.shard }}")
        download = next(s for s in check["steps"] if s["name"] == "Download the early base results")
        self.assertEqual(download["with"]["pattern"], "react-apps-base-early-shard*")
        self.assertIs(download["continue-on-error"], True)
        names = [s["name"] for s in check["steps"]]
        self.assertLess(names.index("Download the early base results"), names.index("Restore the base's webview test history"))
        # Every early shard waits on the install only when it has files to run.
        for name in ("Setup Bun", "Install webview dependencies", "Build base web bundles", "Install headless engines",
                     "Run the base reds", "Upload the early base results"):
            self.assertEqual(steps[name]["if"], "${{ steps.pick.outputs.files != '0' }}", name)

    def step_script(self, name):
        base = self.job("react-apps-base-check")
        step = base[base.index(f"      - name: {name}\n"):]
        step = step[:step.index("\n      - name:", 10)] if "\n      - name:" in step[10:] else step
        body = step[step.index("        run: |\n") + len("        run: |\n"):].splitlines()
        return "\n".join(line[10:] for line in itertools.takewhile(
            lambda line: line.startswith(" " * 10) or not line.strip(), body))

    def compare_env(self):
        steps = _workflow_doc()["jobs"]["react-apps-base-check"]["steps"]
        return {k: str(v) for k, v in next(s for s in steps if s["name"] == "Run base reds and compare")["env"].items()}

    def replay(self, head, results, rerun=None, elapsed=0, source="test\n"):
        """Run the compare step (and the head re-run step when it asks for one) with a stub test runner whose Nth call
        writes RESULTS[N-1] ({} past the end), ELAPSED seconds into the job. Returns (compare exit, compare output,
        rerun output, calls' files)."""
        red = "test/agent-pane-stream-row-overlap.test.ts"
        budget = {k: v for k, v in self.compare_env().items() if k in ("JOB_TIMEOUT_MINUTES", "REPLAY_RESERVE")}
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp, "repo")
            git_fixture_env.init_repo(repo)
            Path(repo, "webviews/test").mkdir(parents=True)
            Path(repo, f"webviews/{red}").write_text(source, encoding="utf-8")
            env = git_fixture_env.fixture_env({
                "PATH": f"{Path(sys.executable).parent}:/usr/bin:/bin", "RUNNER_TEMP": temp,
                "HEAD_RESULTS": str(Path(temp, "head.json")), "BASE_RESULTS": str(Path(temp, "base-results.json")),
                "HEAD_RERUN": str(Path(temp, "head-rerun.json")), "KNOWN_REPLAY": "1",
                "GITHUB_OUTPUT": str(Path(temp, "output")), **budget})
            Path(temp, "job-started").write_text(f"{int(time.time()) - elapsed}\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, env=env)
            subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x"],
                           check=True, env=env)
            Path(temp, "head.json").write_text(json.dumps(head), encoding="utf-8")
            Path(temp, "base-replay-files").write_text(f"{red}\n", encoding="utf-8")
            Path(temp, "base-known.json").write_text("{}\n", encoding="utf-8")
            runner = Path(temp, "head-results/runner")
            runner.mkdir(parents=True)
            (runner / "guards_new_reds.py").write_text(
                (ROOT / "scripts/ci/guards_new_reds.py").read_text(encoding="utf-8"), encoding="utf-8")
            (runner / "webviews_test_history.py").write_text("", encoding="utf-8")  # no flakes on record
            (runner / "test_reds.py").write_text("", encoding="utf-8")
            for i, found in enumerate(results, 1):
                (runner / f"result-{i}.json").write_text(json.dumps(found), encoding="utf-8")
            (runner / "run-webviews-tests.sh").write_text(
                'here="$(dirname "$0")"; n=$(( $(cat "$here/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$here/calls"\n'
                'if [ -n "${CMUX_WEB_TEST_FILES_FROM:-}" ]; then cat "$CMUX_WEB_TEST_FILES_FROM"; else printf "%s\\n" "${CMUX_WEB_TEST_FILES:-}"; fi > "$here/files-$n"\n'
                'cp "$here/result-$n.json" "$CMUX_WEB_TEST_RESULTS" 2>/dev/null || echo "{}" > "$CMUX_WEB_TEST_RESULTS"\n',
                encoding="utf-8")
            compare = subprocess.run(["bash", "-e", "-o", "pipefail", "-c", self.step_script("Run base reds and compare")],
                                     cwd=repo / "webviews", capture_output=True, text=True, env=env)
            again = ""
            if Path(temp, "output").exists() and "rerun=true" in Path(temp, "output").read_text(encoding="utf-8"):
                again = subprocess.run(
                    ["bash", "-e", "-o", "pipefail", "-c", self.step_script("Re-run the change's reds alone on the head")],
                    cwd=repo / "webviews", capture_output=True, text=True, env=env).stdout
            calls = int((runner / "calls").read_text()) if (runner / "calls").exists() else 0
            files = [(runner / f"files-{n}").read_text(encoding="utf-8").split() for n in range(1, calls + 1)]
            return compare.returncode, compare.stdout + compare.stderr, again, files

    def test_a_red_the_base_passes_once_replays_there_again_before_it_is_the_changes(self):
        # cmux#41254 (run 43006460063): attempt 2's one base replay passed the webkit overlap test the head failed
        # twice, and the verdict called it the change's; attempt 3's base replay failed it. A second replay on the
        # base settles it as flaky there.
        red = "test/agent-pane-stream-row-overlap.test.ts > webkit: followed, no lag"
        file = red.split(" > ")[0]
        status, out, _, files = self.replay({red: False}, [{red: True}, {red: False}])
        self.assertEqual(status, 0, out)
        self.assertIn(f"webview test red step (flaky): {red}", out)
        self.assertEqual(files, [[file], [file]])  # stops once the base failed it
        # A real break: the base passes every bounded replay (three in all) and the head fails it again alone.
        status, out, again, files = self.replay({red: False}, [{red: True}, {red: True}, {red: True}, {red: False}])
        self.assertEqual(status, 1, out)
        self.assertIn(f"::error title=Webview test red on this change::{red}", out)
        self.assertEqual(files, [[file], [file], [file], [file]])  # three base replays, then the head re-run
        self.assertIn(f"::error title=Webview test red on this change::{red}", again)
        # A red the first replay already fails on the base replays no more.
        status, out, _, files = self.replay({red: False}, [{red: False}])
        self.assertEqual((status, files), (0, [[file]]), out)

    def test_a_new_test_file_red_on_the_head_reaches_the_verdict_and_never_replays_on_the_base(self):
        # #41414 review BLOCK: a red in a file the base does not have (a new test file) has no base result, so it is a
        # new red and the replay loop listed its file; reading that missing file's declared limit failed under
        # -e -o pipefail and ended the step with no verdict and no head re-run. It stays the change's, unreplayed,
        # and the other file's reds still replay.
        red = "test/agent-pane-stream-row-overlap.test.ts > webkit: followed, no lag"
        file = red.split(" > ")[0]
        new = "test/only-on-the-head.test.ts > draws"
        status, out, _, files = self.replay({red: False, new: False}, [{red: True}, {red: False}])
        self.assertEqual(status, 1, out)
        self.assertIn(f"not on the base, the change's own, not replayed: {new.split(' > ')[0]}", out)
        self.assertIn(f"::error title=Webview test red on this change::{new}", out)
        self.assertIn(f"webview test red step (flaky): {red}", out)
        self.assertEqual(files[:2], [[file], [file]])  # the first replay and one more, neither with the new file

    def test_the_base_replays_fit_the_job_timeout(self):
        # #41414 review F1: three base replays of a 900 s file plus the head re-run is 60 minutes, past the job's 55,
        # and a job cut at its timeout gives the required check no verdict. The replays after the first share one
        # budget, what is left of timeout-minutes less REPLAY_RESERVE for the head re-run and the verdict; this sums
        # that worst case against timeout-minutes, as cmuxterm-hq#9496's test_skills_workflow_budget does.
        job = _workflow_doc()["jobs"]["react-apps-base-check"]
        env = self.compare_env()
        timeout = int(job["timeout-minutes"]) * 60
        self.assertEqual(int(env["JOB_TIMEOUT_MINUTES"]) * 60, timeout, "the budget must read this job's timeout-minutes")
        runner = (ROOT / "scripts/ci/run-webviews-tests.sh").read_text(encoding="utf-8")
        ceiling = int(re.search(r'maximum="\$\{CMUX_WEB_TEST_MAX_FILE_TIMEOUT:-(\d+)\}"', runner).group(1))
        # The head re-run: its checkout, bun, install, bundles and browsers (3 to 11 min a shard), one file at the
        # runner's ceiling, the verdict, and the checkout before the job's clock starts.
        head_rerun = 11 * 60 + ceiling + 60 + 60
        self.assertGreaterEqual(int(env["REPLAY_RESERVE"]), head_rerun)
        # Before the replays: the base's setup (11 min) and the first replay of one file at the ceiling. The replays
        # after it get only what is left, so the sum stays inside timeout-minutes; the first replay itself must fit.
        before = 11 * 60 + ceiling
        self.assertLess(before + int(env["REPLAY_RESERVE"]), timeout)
        compare = self.step_script("Run base reds and compare")
        self.assertIn('"$RUNNER_TEMP/job-started"', compare)
        self.assertIn("JOB_TIMEOUT_MINUTES * 60", compare)
        self.assertIn("REPLAY_RESERVE", compare)
        self.assertIn('date +%s > "$RUNNER_TEMP/job-started"', self.step_script("Use the merge parent as the base"))

    def test_a_replay_the_budget_cannot_fit_is_not_run_and_its_reds_stay_the_changes(self):
        red = "test/agent-pane-stream-row-overlap.test.ts > webkit: followed, no lag"
        file = red.split(" > ")[0]
        timeout = int(self.compare_env()["JOB_TIMEOUT_MINUTES"]) * 60
        reserve = int(self.compare_env()["REPLAY_RESERVE"])
        # No time left after the first replay: no second one, and the red is the change's, not replayed (never excused).
        status, out, _, files = self.replay({red: False}, [{red: True}, {red: False}], elapsed=timeout - reserve)
        self.assertEqual(status, 1, out)
        self.assertEqual(files[0], [file])
        self.assertNotIn("replaying on the base again", out)
        self.assertIn("not replayed", out)
        self.assertIn(f"::error title=Webview test red on this change::{red}", out)
        # 600 s left fits a file at the default 120 s limit, not one that declares 900 s.
        status, out, _, files = self.replay({red: False}, [{red: True}, {red: False}], elapsed=timeout - reserve - 600)
        self.assertEqual((status, files), (0, [[file], [file]]), out)
        status, out, _, files = self.replay({red: False}, [{red: True}, {red: False}], elapsed=timeout - reserve - 600,
                                            source="// cmux-web-test-timeout: 900\ntest\n")
        self.assertEqual(status, 1, out)
        self.assertIn("not replayed", out)
        # A job long past its budget replays nothing more.
        status, out, _, files = self.replay({red: False}, [{red: True}, {red: False}], elapsed=10**6)
        self.assertEqual(status, 1, out)
        self.assertNotIn("replaying on the base again", out)

    def test_the_head_rerun_keeps_a_base_replay_flake_flaky(self):
        # The re-run's verdict line is the replay's final one (base_red_excuse reads it): a name another base replay
        # failed stays flaky there while a different red is the change's.
        flake = "test/agent-pane-stream-row-overlap.test.ts > webkit: followed, no lag"
        broken = "test/agent-pane-stream-row-overlap.test.ts > chromium: followed"
        status, out, again, _ = self.replay({flake: False, broken: False},
                                            [{flake: True, broken: True}, {flake: False, broken: True},
                                             {flake: True, broken: True}, {flake: False, broken: False}])
        self.assertEqual(status, 1, out)
        self.assertIn(f"webview test red step (flaky): {flake}", again)
        self.assertIn(f"webview test red step (new): {broken}", again)

    def test_only_the_install_build_and_browsers_wait_on_the_replay(self):
        steps = _workflow_doc()["jobs"]["react-apps-base-check"]["steps"]
        gated = {s["name"] for s in steps if "steps.history.outputs.replay != '0'" in str(s.get("if", ""))}
        # The caches restore either way: a head re-run after an all-answered replay installs from them.
        self.assertEqual(gated, {"Use the base's bun", "Install webview dependencies", "Build base web bundles",
                                 "Install headless engines"})
        names = [s["name"] for s in steps]
        self.assertLess(names.index("Restore the base's webview test history"), names.index("Use the base's bun"))
        compare = next(s for s in steps if s["name"] == "Run base reds and compare")
        self.assertEqual(compare["env"]["KNOWN_REPLAY"], "${{ steps.history.outputs.replay }}")
        self.assertIn('base-replay-files', compare["run"])
        self.assertIn('base-known.json', compare["run"])

    def test_every_run_the_history_job_records_writes_the_inputs_key(self):
        # Keyed on push alone, batch ticks wrote no key and their history job failed "no single inputs key"
        # (run 44980099868), so the base reds froze and pull request shards alone-retried base reds to the deadline.
        jobs = _workflow_doc()["jobs"]
        steps = jobs["react-apps-check-shard"]["steps"]
        test = next(s for s in steps if s.get("id") == "webview-tests")
        upload = next(s for s in steps if s.get("id") == "history-upload")
        recorded = upload["if"].removeprefix("${{ !cancelled() && ").removesuffix(" }}")
        self.assertEqual(test["env"]["CMUX_WEB_TEST_RECORD_HISTORY"], "${{ " + recorded + " && '1' || '0' }}")
        self.assertIn(recorded, jobs["webviews-test-history"]["if"])
        self.assertIn('if [ "${CMUX_WEB_TEST_RECORD_HISTORY:-0}" = 1 ]; then\n'
                      '  python3 ../scripts/ci/webviews_test_history.py inputs >', test["run"])

    def test_the_history_job_records_the_key_the_shards_computed_and_never_an_empty_one(self):
        # The history job's checkout is sparse; inputs() reads routed files it does not have (#40223 review).
        shard = self.job("react-apps-check-shard")
        self.assertIn('webviews_test_history.py inputs > "$RUNNER_TEMP/webviews-head-results/webviews-inputs-key"', shard)
        upload = shard[shard.index("      - name: Upload this push's webview results"):]
        upload = upload[:upload.index("\n      - name:", 10)]
        self.assertIn("webviews-head-results/webviews-inputs-key", upload)
        upkeep = self.job("webviews-test-history")
        self.assertNotIn("webviews_test_history.py inputs", upkeep)
        record = upkeep[upkeep.index("      - name: Add this push to the history"):]
        record = record[:record.index("\n      - name:", 10)]
        body = record[record.index("        run: |\n") + len("        run: |\n"):].splitlines()
        script = "\n".join(line[10:] for line in itertools.takewhile(lambda line: line.startswith(" " * 10), body))
        with tempfile.TemporaryDirectory() as temp:
            Path(temp, "scripts/ci").mkdir(parents=True)
            Path(temp, "scripts/ci/webviews_test_history.py").write_text(SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")
            Path(temp, "scripts/ci/web_subareas.py").write_text(
                (ROOT / "scripts/ci/web_subareas.py").read_text(encoding="utf-8"), encoding="utf-8")
            subprocess.run(["git", "init", "-q"], cwd=temp, check=True)
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x"],
                           cwd=temp, check=True)
            Path(temp, "webviews-test-history").mkdir()

            def record(*keys):
                for i, key in enumerate(keys, 1):
                    shard = Path(temp, f"history-results/webviews-test-history-shard{i}")
                    shard.mkdir(parents=True, exist_ok=True)
                    (shard / "webviews-head-results.json").write_text(json.dumps({FILE: True}), encoding="utf-8")
                    if key is not None:
                        (shard / "webviews-inputs-key").write_text(key + "\n", encoding="utf-8")
                done = subprocess.run(["bash", "-e", "-c", script], cwd=temp, capture_output=True, text=True, env=git_fixture_env.fixture_env({
                    "PATH": f"{Path(sys.executable).parent}:/usr/bin:/bin", "RUNNER_TEMP": temp,
                    "GITHUB_SHA": "a" * 40, "GITHUB_RUN_ATTEMPT": "1"}))
                saved = Path(temp, "webviews-test-history/history.json")
                runs_ = json.loads(saved.read_text())["runs"] if saved.exists() else []
                subprocess.run(["rm", "-rf", str(Path(temp, "history-results")), str(saved)], check=True)
                return done.returncode, [r["inputs"] for r in runs_]

            self.assertEqual(record("k1", "k1"), (0, ["k1"]))
            self.assertNotEqual(record(None, None)[0], 0)
            self.assertNotEqual(record("k1", "k2")[0], 0)
        self.assertNotEqual(_run_history_cli("record", "/nonexistent", "/tmp/x", "--sha", "a",
                                             "--time", "1", "--inputs", "", "/nonexistent").returncode, 0)


class NoDataIsNoGreen(unittest.TestCase):
    """Batch run 49089071564's webviews-test-history job went green with no data: its record step printed "no shard
    recorded results" and exited 1, but every step before the stuck-reds one is continue-on-error, and the stuck-reds
    step runs only after a record. A job that recorded nothing must be red, never a green that reads as no stuck reds."""

    def outcome_of_job(self, record_outcome: str) -> tuple[bool, list[str]]:
        """Whether the job ends red when the record step's outcome is `record_outcome` (the steps before it read
        success), and the names of the steps that ran and failed it. A step with continue-on-error never fails it."""
        steps = _workflow_doc()["jobs"]["webviews-test-history"]["steps"]
        ids = [s.get("id") for s in steps]
        record = ids.index("history-record")
        outcomes = {i: "success" for i in ids[:record] if i}
        outcomes["history-record"] = record_outcome

        def holds(condition) -> bool:
            body = str(condition or "success()").strip().removeprefix("${{").removesuffix("}}")
            body = re.sub(r"\bsteps\.([\w-]+)\.outcome\b", lambda m: repr(outcomes.get(m.group(1), "skipped")), body)
            body = re.sub(r"\bsteps\.[\w-]+\.outputs\.\w+", "''", body)
            body = re.sub(r"\bgithub\.ref\b", repr("refs/heads/feat-cmux-next"), body)
            body = body.replace("success()", "True").replace("failure()", "False").replace("always()", "True")
            return bool(eval(body.replace("&&", " and ").replace("||", " or ").replace("!", " not ").replace(" not =", "!="),  # noqa: S307
                             {"__builtins__": {}}, {"True": True, "False": False}))

        failed = []
        for step in steps[record + 1:]:
            if not holds(step.get("if")):
                continue
            if step.get("continue-on-error") or "run" not in step:
                continue
            with tempfile.TemporaryDirectory() as tmp:
                done = subprocess.run(["bash", "-e", "-o", "pipefail", "-c", step["run"]], cwd=tmp, capture_output=True,
                                      text=True, env=git_fixture_env.fixture_env({"RUNNER_TEMP": tmp,
                                                                                  "PATH": "/usr/bin:/bin"}))
            if done.returncode != 0:
                failed.append(step["name"])
        return bool(failed), failed

    def test_the_record_step_says_no_results_and_fails_when_no_shard_recorded(self):
        steps = _workflow_doc()["jobs"]["webviews-test-history"]["steps"]
        record = next(s for s in steps if s.get("id") == "history-record")
        with tempfile.TemporaryDirectory() as tmp:
            done = subprocess.run(["bash", "-e", "-c", record["run"]], cwd=tmp, capture_output=True, text=True,
                                  env=git_fixture_env.fixture_env({"RUNNER_TEMP": tmp, "PATH": "/usr/bin:/bin"}))
        self.assertEqual(done.returncode, 1)
        self.assertIn("no shard recorded results", done.stdout)

    def test_a_job_that_recorded_nothing_is_red(self):
        for outcome in ("failure", "skipped"):
            with self.subTest(record=outcome):
                red, _ = self.outcome_of_job(outcome)
                self.assertTrue(red, f"record {outcome}: the job ends green with no data")



def _available_cpus_webviews_history():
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
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool_webviews_history(workers):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated above
        raise
    else:
        pool.close()
        pool.join()  # bounded: pool closed after all tests finished


def _run_one_webviews_history_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_webviews_history():
    t0 = time.perf_counter()
    loader = unittest.defaultTestLoader
    work = []
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    if not work:
        return 0
    _workflow_doc()

    workers = min(len(work), min(_available_cpus_webviews_history(), 8))
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    with _managed_fork_pool_webviews_history(workers) as pool:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_webviews_history_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp

    elapsed = time.perf_counter() - t0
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
    if not ok:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    else:
        out.write("OK")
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
        len(sys.argv) == 1
        and os.environ.get("TEST_WEBVIEWS_TEST_HISTORY_SERIAL") != "1"
        and _available_cpus_webviews_history() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_webviews_history())
    unittest.main()
