#!/usr/bin/env python3
"""A cmux ios verify step still in the fleet queue is parked, not held on a Mac gateway runner.

On 2026-11-28 4 of 17 verify jobs in one hour were cancelled at their 150 min bound waiting on the simulator queue,
about 740 of the workflow's 888 runner minutes, with no record posted. ios_verify.py --queue-timeout now exits 75
with the steps in place, the workflow saves a parked cache key, and ios_verify_requeue.py dispatches the head again
once its steps ended.
"""
from __future__ import annotations

import datetime as dt
import json
import re
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_verify  # noqa: E402
import ios_verify_requeue as rq  # noqa: E402

WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-ios-verify-auto.yml"
SHA = "a" * 40


def done(code: int = 0, out: str = "", err: str = "") -> subprocess.CompletedProcess:
    return subprocess.CompletedProcess([], code, out, err)


class DispatchStepTest(unittest.TestCase):
    def step(self, mode: str = "flows") -> dict:
        return {"name": "shard-1", "mode": mode, "worker": None, "args": ["--x"]}

    def dispatch(self, step: dict, code: int, queue_timeout: int, signed: str | None = None):
        seen = {}

        def stream(cmd, name, env=None):
            seen["cmd"] = cmd
            return code, "step 0123456789abcdef01234567 queued"

        with mock.patch.object(ios_verify, "stream", stream), \
                mock.patch.object(ios_verify, "xcode_label", lambda: None), \
                mock.patch.object(ios_verify, "sign_in", lambda s: signed):
            run = ios_verify.dispatch_step(step, SHA, 1, False, "1", queue_timeout)
        return run, seen["cmd"]

    def test_queue_timeout_passed_and_exit_75_is_queued(self) -> None:
        run, cmd = self.dispatch(self.step(), ios_verify.QUEUED_EXIT, 600)
        self.assertEqual(cmd[cmd.index("--queue-timeout") + 1], "600")
        self.assertEqual(run["result"], "queued")

    def test_no_queue_timeout_keeps_75_a_failure(self) -> None:
        run, cmd = self.dispatch(self.step(), ios_verify.QUEUED_EXIT, 0)
        self.assertNotIn("--queue-timeout", cmd)
        self.assertEqual(run["result"], "fail")

    def test_signed_in_step_waits_without_a_deadline(self) -> None:
        # No JOB_END_EPOCH (a coordinator's run): the signed step waits as before. Under a deadline it is bounded
        # (tests/test_ci_ios_verify_signed_bound.py).
        with mock.patch.dict(ios_verify.os.environ, {"JOB_END_EPOCH": ""}):
            _, cmd = self.dispatch(self.step("pair-e2e"), 0, 600, signed="agent")
        self.assertNotIn("--queue-timeout", cmd)


class StepQueueBoundTest(unittest.TestCase):
    """The others' queue bound: the flag, or the 60-min fallback beside a signed step, never unbounded."""
    steps = [{"name": "sim1", "mode": "test"}, {"name": "sim2", "mode": "pair-e2e"}]
    env = {"IOS_VERIFY_QUEUE_TIMEOUT_S": "3600"}

    def bound(self, flag, signed: bool, reused=None, env=None) -> int:
        with mock.patch.object(ios_verify, "sign_in", lambda s: "agent" if signed and s["mode"] == "pair-e2e" else None):
            return ios_verify.step_queue_bound(self.steps, reused or {}, flag, self.env if env is None else env)

    def test_flag_without_a_signed_step(self) -> None:
        self.assertEqual(self.bound(600, signed=False), 600)
        self.assertEqual(self.bound(None, signed=False), 3600)

    def test_signed_step_keeps_the_others_bounded(self) -> None:
        # Run 46229212428: a signed step beside it left an unsigned shard queued 130 min, to the job's timeout.
        self.assertEqual(self.bound(600, signed=True), 3600)

    def test_reused_signed_step_does_not_count(self) -> None:
        self.assertEqual(self.bound(600, signed=True, reused={"sim2": {}}), 600)

    def test_the_workflow_sets_the_fallback(self) -> None:
        # Unset, a signed run's other shards would wait unbounded again (to the job's 150 min timeout).
        text = (Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-ios-verify-auto.yml").read_text()
        m = re.search(r'IOS_VERIFY_QUEUE_TIMEOUT_S: "(\d+)"', text)
        self.assertIsNotNone(m)
        self.assertTrue(0 < int(m.group(1)) < 150 * 60 - 30 * 60, m.group(1))

    def test_no_fallback_set_is_the_old_wait(self) -> None:
        self.assertEqual(self.bound(600, signed=True, env={}), 0)


class RequeueDecideTest(unittest.TestCase):
    now = dt.datetime(2026, 11, 28, 23, 0, tzinfo=dt.timezone.utc)

    def entry(self, ids: str = "abc123def.0123abcd", hours: float = 1) -> dict:
        made = (self.now - dt.timedelta(hours=hours)).isoformat().replace("+00:00", "Z")
        return {"key": f"ios-verify-parked-65000-{SHA}-{ids}", "created_at": made}

    def gh(self, state: str = "open", head: str = SHA):
        return lambda *cmd, **kw: done(0, f"{state}\t{head}\n")

    def ci(self, state: str):
        return lambda *cmd, **kw: done(0, json.dumps({"state": state}))

    def test_parse(self) -> None:
        self.assertEqual(rq.parse(self.entry()["key"]), (65000, SHA, ["abc123def", "0123abcd"]))
        self.assertIsNone(rq.parse("ios-verify-parked-x"))
        # A request parked behind a spent rate limit holds no fleet step yet.
        self.assertEqual(rq.parse(f"ios-verify-parked-65000-{SHA}-none"), (65000, SHA, []))

    def test_live_step_waits(self) -> None:
        self.assertEqual(rq.decide(self.entry(), "o/r", self.now, self.gh(), self.ci("queued"))[0], "wait")

    def test_ended_steps_dispatch(self) -> None:
        for state in ("done", "failed", "unread"):
            self.assertEqual(rq.decide(self.entry(), "o/r", self.now, self.gh(), self.ci(state))[0], "dispatch")

    def test_unreadable_status_dispatches(self) -> None:
        bad = lambda *cmd, **kw: done(1, "", "no")  # noqa: E731
        self.assertEqual(rq.decide(self.entry(), "o/r", self.now, self.gh(), bad)[0], "dispatch")

    def test_drops(self) -> None:
        self.assertEqual(rq.decide(self.entry(hours=13), "o/r", self.now, self.gh(), self.ci("queued"))[0], "drop")
        self.assertEqual(rq.decide(self.entry(), "o/r", self.now, self.gh("closed"), self.ci("queued"))[0], "drop")
        self.assertEqual(rq.decide(self.entry(), "o/r", self.now, self.gh(head="b" * 40), self.ci("queued"))[0],
                         "drop")

    def marked(self, since_h: float, n: int, last_h: float) -> dict:
        e = self.entry(hours=last_h)
        e["key"] += f"-t{int((self.now - dt.timedelta(hours=since_h)).timestamp())}-n{n}"
        return e

    def test_marked_key_parses(self) -> None:
        e = self.marked(2, 3, 1)
        self.assertEqual(rq.parse(e["key"]), (65000, SHA, ["abc123def", "0123abcd"]))
        self.assertEqual(rq.park_marks(e["key"])[1], 3)
        self.assertEqual(rq.park_marks(self.entry()["key"]), (None, 1))
        # A request job's `none` park (no fleet step yet) takes the marks on its re-park too.
        self.assertEqual(rq.parse(f"ios-verify-parked-65000-{SHA}-none-t17-n2"), (65000, SHA, []))
        self.assertEqual(rq.park_marks(f"ios-verify-parked-65000-{SHA}-none-t17-n2"), (17, 2))

    def test_age_counts_from_first_park_not_the_repark(self) -> None:
        # Re-parked 30 min ago, first parked 13 h ago: the 12 h bound holds (it reset on every re-park before).
        self.assertEqual(rq.decide(self.marked(13, 20, 0.5), "o/r", self.now, self.gh(), self.ci("unread"))[0], "drop")

    def test_backoff_per_park(self) -> None:
        self.assertEqual([rq.backoff_s(n) // 60 for n in (1, 2, 3, 4, 5, 9)], [20, 40, 80, 160, 180, 180])
        self.assertEqual(rq.decide(self.marked(2, 3, 1), "o/r", self.now, self.gh(), self.ci("unread"))[0], "wait")
        self.assertEqual(rq.decide(self.marked(3, 3, 1.5), "o/r", self.now, self.gh(), self.ci("unread"))[0],
                         "dispatch")
        self.assertEqual(rq.decide(self.entry(hours=0.2), "o/r", self.now, self.gh(), self.ci("unread"))[0], "wait")

    def test_backoff_waits_before_any_read(self) -> None:
        boom = lambda *cmd, **kw: self.fail("read during backoff")  # noqa: E731
        self.assertEqual(rq.decide(self.marked(2, 3, 1), "o/r", self.now, boom, boom)[0], "wait")

    def test_dispatch_passes_marks_back(self) -> None:
        e = self.marked(3, 3, 1.5)
        calls = []

        def fake(*cmd, **kw):
            calls.append(cmd)
            if cmd[:2] == ("gh", "workflow"):
                return done(0)
            if "caches?key=" in " ".join(cmd) and "DELETE" not in cmd:
                return done(0, json.dumps({"actions_caches": [e]}))
            return done(0, f"open\t{SHA}\n")

        with mock.patch.object(rq, "run", fake), mock.patch.object(rq, "parked", lambda repo: [e]), \
                mock.patch.object(rq, "decide", lambda *a, **k: ("dispatch", "x")):
            rq.main(["--repo", "o/r"])
        sent = next(c for c in calls if c[:2] == ("gh", "workflow"))
        self.assertIn(f"parked_since={rq.park_marks(e['key'])[0]}", sent)
        self.assertIn("park_n=3", sent)

    def _main_calls(self, title_out: str, record: bool):
        e = self.marked(3, 3, 1.5)
        calls = []

        def fake(*cmd, **kw):
            calls.append(cmd)
            if cmd[:2] == ("gh", "workflow"):
                return done(0)
            if "/runs" in " ".join(cmd):
                return done(0, title_out)
            return done(0)

        with mock.patch.object(rq, "run", fake), mock.patch.object(rq, "parked", lambda repo: [e]), \
                mock.patch.object(rq, "decide", lambda *a, **k: ("dispatch", "x")):
            rq.main(["--repo", "o/r"])
        return calls

    def test_live_run_at_the_sha_is_not_dispatched_again(self) -> None:
        calls = self._main_calls(f"cmux ios verify #65000 at {SHA}\n", False)
        self.assertFalse([c for c in calls if c[:2] == ("gh", "workflow")])
        self.assertFalse([c for c in calls if "DELETE" in c])  # the key stays for the next pass

    def test_unread_runs_dispatch_as_before(self) -> None:
        calls = self._main_calls("", False)
        self.assertTrue([c for c in calls if c[:2] == ("gh", "workflow")])

    def test_accepted_dispatch_consumes_every_park_for_that_pr_head(self) -> None:
        ready = self.marked(3, 3, 1.5)
        waiting = self.marked(3, 4, 0.1)
        other = {**waiting, "key": waiting["key"].replace("65000", "65001", 1)}
        remaining = [waiting, ready, other]
        dispatched = []

        def gh(*cmd, **kw):
            if cmd[:2] == ("gh", "workflow"):
                dispatched.append(cmd)
            if "DELETE" in cmd:
                key = cmd[-1].split("?key=", 1)[1]
                remaining[:] = [entry for entry in remaining if entry["key"] != key]
            return done()

        with mock.patch.object(rq, "run", gh), \
                mock.patch.object(rq, "parked", lambda repo: list(remaining)), \
                mock.patch.object(rq, "decide", lambda entry, *_: ("dispatch" if entry == ready else "wait", "x")):
            rq.main(["--repo", "o/r"])
        self.assertEqual(len(dispatched), 1)
        self.assertEqual(remaining, [other])

    def test_refused_dispatch_preserves_every_park(self) -> None:
        first = self.marked(3, 3, 1.5)
        second = self.marked(4, 3, 1.5)
        calls = []

        def gh(*cmd, **kw):
            calls.append(cmd)
            return done(1) if cmd[:2] == ("gh", "workflow") else done()

        with mock.patch.object(rq, "run", gh), mock.patch.object(rq, "parked", lambda repo: [first, second]), \
                mock.patch.object(rq, "decide", return_value=("dispatch", "x")):
            rq.main(["--repo", "o/r"])
        self.assertTrue(any(cmd[:2] == ("gh", "workflow") for cmd in calls))
        self.assertFalse(any("DELETE" in cmd for cmd in calls))

    def test_pr_not_read_waits(self) -> None:
        bad = lambda *cmd, **kw: done(1)  # noqa: E731
        self.assertEqual(rq.decide(self.entry(), "o/r", self.now, bad, self.ci("done"))[0], "wait")


class WorkflowTest(unittest.TestCase):
    def setUp(self) -> None:
        self.wf = yaml.safe_load(WORKFLOW.read_text())
        self.on = self.wf.get(True) or self.wf.get("on")

    def test_requeue_is_the_scheduled_job(self) -> None:
        # cmux-next-ios-verify-requeue.yml folded in here (CI v2 row 3): a schedule fires main's copy of this file,
        # and only the requeue job runs on it; it checks out feat-cmux-next's script.
        self.assertTrue(self.on.get("schedule"))
        job = self.wf["jobs"]["requeue"]
        self.assertIn("github.event_name == 'schedule'", job["if"])
        self.assertNotIn("mac-gateway", job["runs-on"])
        self.assertEqual(job["steps"][0]["with"]["ref"], "feat-cmux-next")
        self.assertIn("ios_verify_requeue.py", job["steps"][-1]["run"])
        for name, other in self.wf["jobs"].items():
            with self.subTest(job=name):
                self.assertIn("github.event_name == '", other["if"])

    def test_verify_parks_on_75(self) -> None:
        steps = self.wf["jobs"]["verify-fleet"]["steps"]
        verify = next(s for s in steps if s.get("id") == "verify")
        self.assertIn("--queue-timeout", verify["run"])
        self.assertIn("--queued-out", verify["run"])
        self.assertIn('"$rc" == 75', verify["run"])
        park = next(s for s in steps if str(s.get("uses", "")).startswith("actions/cache/save@"))
        self.assertEqual(park["with"]["key"], "${{ steps.verify.outputs.parked }}")
        self.assertIn(rq.PARKED_PREFIX, verify["run"])
        # The re-park keeps the first park time and counts parks, in the form rq.KEY reads.
        self.assertIn("-t$since-n$n", verify["run"])
        self.assertEqual(verify["env"]["PARKED_SINCE"], "${{ inputs.parked_since }}")

    def test_dispatch_input_matches_requeue(self) -> None:
        for name in ("queue_timeout", "parked_since", "park_n"):
            self.assertIn(name, self.on["workflow_dispatch"]["inputs"])
        self.assertEqual(rq.WORKFLOW, WORKFLOW.name)


if __name__ == "__main__":
    unittest.main()
