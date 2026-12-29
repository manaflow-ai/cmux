"""A gate that cannot read GitHub reports an unknown verdict, never a red, a pass, a page or a revert.

scripts/ci/gate_read.py retries a gate's read with backoff for about 2 min; a read that still fails is "unknown".
The gates on it: merged-before-compile (scripts/ci/merged_before_compile.py), the iOS proof record gate
(scripts/ci/proof_record.py gate) and cmux/ui-proof (scripts/ci/ui_proof_verdict.py gate).

merged-before-compile is driven through a fake `gh` on PATH that fails its first N calls (a rate limit), so the
real client's retry runs end to end.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import pathlib
import stat
import sys
import tempfile
import unittest
import urllib.error
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import gate_read  # noqa: E402
import proof_record  # noqa: E402
import ui_proof_verdict  # noqa: E402

sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import merged_before_compile as mbc  # noqa: E402

SHA = "404b2e2a80bf630a1fdda8736d966bd9f8d66322"
MERGED = "2026-12-08T12:56:54Z"
PR = {"number": 77360, "merged": True, "merged_at": MERGED, "merge_commit_sha": "091d491ada83" + "0" * 28,
      "head": {"sha": SHA, "ref": "lane/content-keyed-reuse"}, "user": {"login": "someone"},
      "merged_by": {"login": "someone"}}
RATE_LIMITED = "gh: API rate limit exceeded for installation."

# A fake gh: answers `gh api ROUTE` from a JSON map of route substrings, logs every call, and fails the first
# $FAKE_GH_FAILS calls (counted in a file) with a rate-limit error. FAKE_GH_FAILS=always fails every read.
FAKE_GH = r'''#!/usr/bin/env python3
import fcntl, json, os, sys
d = os.environ["FAKE_GH_DIR"]
args = sys.argv[1:]
with open(os.path.join(d, "lock"), "a") as lk:
    fcntl.flock(lk.fileno(), fcntl.LOCK_EX)
    with open(os.path.join(d, "calls.log"), "a") as fh:
        fh.write(" ".join(args) + "\n")
    count_file = os.path.join(d, "count")
    n = int(open(count_file).read()) if os.path.exists(count_file) else 0
    open(count_file, "w").write(str(n + 1))
fails = os.environ.get("FAKE_GH_FAILS", "0")
if "-X" not in args and (fails == "always" or n < int(fails)):
    sys.stderr.write("%s\n" % os.environ.get("FAKE_GH_ERROR", "gh: API rate limit exceeded"))
    sys.exit(1)
if "-X" in args:
    print(json.dumps({"created_at": "2026-12-08T13:11:00Z", "html_url": ""}))
    sys.exit(0)
routes = json.load(open(os.path.join(d, "routes.json")))
for key, value in routes.items():
    if key in args[1]:
        print(json.dumps(value))
        sys.exit(0)
print("[]")
'''


def status(context, state, at, description="", id_=1):
    return {"context": context, "state": state, "created_at": at, "description": description, "id": id_,
            "target_url": "https://example.invalid/compile"}


class FakeGh:
    """A temp dir with the fake gh first on PATH."""

    def __init__(self, routes, fails="0"):
        self.dir = tempfile.TemporaryDirectory()
        d = pathlib.Path(self.dir.name)
        (d / "gh").write_text(FAKE_GH)
        (d / "gh").chmod((d / "gh").stat().st_mode | stat.S_IEXEC)
        (d / "routes.json").write_text(json.dumps(routes))
        self.env = mock.patch.dict(os.environ, {"PATH": f"{d}{os.pathsep}{os.environ.get('PATH', '')}",
                                                "FAKE_GH_DIR": str(d), "FAKE_GH_FAILS": str(fails),
                                                "FAKE_GH_ERROR": RATE_LIMITED})

    def __enter__(self):
        self.env.start()
        return self

    def __exit__(self, *exc):
        log = pathlib.Path(self.dir.name) / "calls.log"
        self.logged = log.read_text().splitlines() if log.exists() else []
        self.env.stop()
        self.dir.cleanup()

    def calls(self):
        """Every gh call made (read after the block too)."""
        if hasattr(self, "logged"):
            return self.logged
        log = pathlib.Path(self.dir.name) / "calls.log"
        return log.read_text().splitlines() if log.exists() else []


class Clock:
    def __init__(self):
        self.t, self.slept = 0.0, []

    def now(self):
        return self.t

    def sleep(self, s):
        self.slept.append(s)
        self.t += s


class ReadTest(unittest.TestCase):
    def test_retry_then_succeed(self):
        clock, tries = Clock(), []

        def fn():
            tries.append(1)
            if len(tries) < 3:
                raise RuntimeError(RATE_LIMITED)
            return "read"

        got = gate_read.read(fn, what="x", budget=120, now=clock.now, sleep=clock.sleep, log=lambda _: None)
        self.assertEqual(got, "read")
        self.assertEqual(clock.slept, [5.0, 10.0])

    def test_unknown_after_the_budget(self):
        clock, logs = Clock(), []

        def fn():
            raise RuntimeError(RATE_LIMITED)

        with self.assertRaises(gate_read.Unread) as got:
            gate_read.read(fn, what="the compiles", budget=120, now=clock.now, sleep=clock.sleep, log=logs.append)
        self.assertLessEqual(clock.t, 120)  # bounded: no try starts past the budget
        self.assertEqual(clock.slept, [5.0, 10.0, 20.0, 40.0, 40.0, 5.0])
        self.assertIn("rate limit exceeded", str(got.exception))
        self.assertIn("could not read the compiles after 7 tries", str(got.exception))
        note = gate_read.unknown_annotation("Gate", got.exception)
        self.assertTrue(note.startswith("::warning title=Gate: unknown"), note)
        self.assertIn("rate limit exceeded", note)

    def test_kind_keeps_bodies_out(self):
        error = urllib.error.HTTPError("https://api.github.com/x?token=secret", 403, "secret reason", {}, None)
        self.assertEqual(gate_read.kind(error), "HTTPError 403")


class MergedBeforeCompileTest(unittest.TestCase):
    """cmux#77360: the read was rate limited, then a `[no-verdict]` compile paged the lane and pushed a revert."""

    ROUTES_RUNNING_AT_MERGE = {
        "/statuses": [status("cmux-next/compile", "pending", "2026-12-08T11:55:36Z", id_=1)],
        "/check-runs": {"check_runs": []},
        "/comments": [],
        "/pulls": [],
    }

    def client(self, clock):
        return mbc.GitHub("manaflow-ai/cmux", "cmux-bot[bot]", read_budget_s=120,
                          sleep=clock.sleep, now=clock.now)

    def act(self, client, clock):
        logs = []
        what = mbc.act(PR, client, wait_s=60, poll_s=60, ack_wait_s=60, now=clock.now, sleep=clock.sleep,
                       log=logs.append)
        return what, logs

    def test_retry_then_succeed(self):
        green = {**self.ROUTES_RUNNING_AT_MERGE,
                 "/statuses": [status("cmux-next/compile", "success", "2026-12-08T12:00:00Z")]}
        clock = Clock()
        with FakeGh(green, fails=2) as gh:
            what, logs = self.act(self.client(clock), clock)
        self.assertEqual(what, "green")
        self.assertEqual(clock.slept, [5.0, 10.0])
        self.assertTrue(gh.calls())
        self.assertFalse([c for c in gh.calls() if "POST" in c])

    def test_unknown_when_the_read_still_fails(self):
        clock = Clock()
        with FakeGh(self.ROUTES_RUNNING_AT_MERGE, fails="always") as gh:
            what, logs = self.act(self.client(clock), clock)
        self.assertEqual(what, gate_read.UNKNOWN)
        self.assertEqual(mbc.exit_code(what), 0)  # not red
        self.assertEqual(len(gh.calls()), 7)  # initial read plus six bounded retries
        self.assertEqual(clock.slept, [5.0, 10.0, 20.0, 40.0, 40.0, 5.0])
        self.assertEqual(clock.t, 120.0)
        self.assertFalse([c for c in gh.calls() if "POST" in c])  # no page, no warning, no revert
        note = "\n".join(logs)
        self.assertIn("::warning title=Merged before compile: unknown", note)
        self.assertIn("rate limit exceeded", note)
        self.assertIn("no page and no revert", note)
        self.assertNotIn("::error", note)

    def test_unknown_when_the_compile_ended_with_no_verdict(self):
        routes = {**self.ROUTES_RUNNING_AT_MERGE, "/statuses": [
            status("cmux-next/compile", "pending", "2026-12-08T11:55:36Z", id_=1),
            status("cmux-next/compile", "failure", "2026-12-08T12:57:52Z",
                   "[no-verdict] A newer head of this pull request or branch superseded this one", id_=2)]}
        clock = Clock()
        with FakeGh(routes) as gh:
            what, logs = self.act(self.client(clock), clock)
        self.assertEqual(what, gate_read.UNKNOWN)
        self.assertFalse([c for c in gh.calls() if "POST" in c])
        self.assertIn("no compile verdict", "\n".join(logs))

    def test_a_real_red_still_pages(self):
        routes = {**self.ROUTES_RUNNING_AT_MERGE, "/statuses": [
            status("cmux-next/compile", "pending", "2026-12-08T11:55:36Z", id_=1),
            status("cmux-next/compile", "failure", "2026-12-08T13:10:00Z", "The Release compile failed", id_=2)]}
        clock = Clock()
        with FakeGh(routes) as gh:
            client = self.client(clock)
            client.revert = lambda *a: ""
            what, _ = self.act(client, clock)
        self.assertEqual(what, "revert-failed")
        self.assertTrue([c for c in gh.calls() if "POST" in c and "/comments" in c])

    def test_main_is_not_red_on_unknown(self):
        with tempfile.TemporaryDirectory() as d:
            event = pathlib.Path(d) / "event.json"
            event.write_text(json.dumps({"pull_request": PR}))
            out = io.StringIO()
            with FakeGh(self.ROUTES_RUNNING_AT_MERGE, fails="always"), \
                    mock.patch.dict(os.environ, {"GATE_READ_BUDGET_S": "0"}), contextlib.redirect_stdout(out):
                rc = mbc.main(["--event", str(event), "--repo", "manaflow-ai/cmux"])
        self.assertEqual(rc, 0)
        self.assertIn("::warning title=Merged before compile: unknown", out.getvalue())

    def test_gate_step_unknown_leaves_need_unset(self):
        with tempfile.TemporaryDirectory() as d:
            output = pathlib.Path(d) / "out"
            out = io.StringIO()
            with FakeGh(self.ROUTES_RUNNING_AT_MERGE, fails="always"), contextlib.redirect_stdout(out):
                rc = mbc.gate(PR, mbc.GitHub("manaflow-ai/cmux", "b", read_budget_s=0), str(output))
            self.assertEqual(rc, 0)
            self.assertFalse(output.exists())  # need unset: the check job runs and reads again
        self.assertIn("unknown", out.getvalue())

    def test_workflow_checks_out_the_helper(self):
        wf = (ROOT / ".github/workflows/cmux-next-merged-before-compile.yml").read_text()
        self.assertIn("scripts/ci/gate_read.py", wf)


class ProofGatesTest(unittest.TestCase):
    ENV = {"REPO": "manaflow-ai/cmux", "PR": "7", "SHA": "a" * 40, "GH_TOKEN": "t"}

    def error(self):
        return urllib.error.HTTPError("https://api.github.com/repos/manaflow-ai/cmux/issues/7/comments", 503,
                                      "unavailable", {}, io.BytesIO(b""))

    def run_gate(self, module, argv, target, side_effect, budget="0"):
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.dict(os.environ, {**self.ENV, "GATE_READ_BUDGET_S": budget}), \
                mock.patch.object(module, target, side_effect=side_effect), \
                mock.patch.object(gate_read.time, "sleep", lambda s: None), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = module.main(argv)
        return rc, out.getvalue(), err.getvalue()

    def test_unknown_is_pending_never_a_pass_or_red(self):
        for module, argv, target, want_rc in (
                (ui_proof_verdict, ["gate"], "gate_now", 0),
                (proof_record, ["gate", "--suite", "ios-flows"], "pr_comments", proof_record.UNREAD)):
            with self.subTest(module=module.__name__):
                rc, out, err = self.run_gate(module, argv, target, self.error())
                self.assertEqual(rc, want_rc)
                self.assertTrue(out.startswith("pending\tunknown: "), out)
                self.assertIn("HTTPError 503", out)
                self.assertIn("::warning title=", err)

    def test_retry_then_succeed(self):
        good = ("success", "UI proof at this head")
        rc, out, _ = self.run_gate(ui_proof_verdict, ["gate"], "gate_now", [self.error(), self.error(), good],
                                   budget="120")
        self.assertEqual((rc, out.strip()), (0, "success\tUI proof at this head"))
        rc, out, _ = self.run_gate(proof_record, ["gate", "--suite", "ios-flows"], "pr_comments",
                                   [self.error(), []], budget="120")
        self.assertEqual(rc, 0)
        self.assertTrue(out.startswith("pending\tWaiting for the ios-flows proof"), out)

    def test_ios_fast_jobs_post_the_unknown_instead_of_failing(self):
        for wf in ("pr-router.yml", "ios-fast-verdict-dispatch.yml"):
            text = (ROOT / ".github/workflows" / wf).read_text()
            with self.subTest(wf=wf):
                self.assertNotIn("failing so this job can be rerun", text)
                self.assertIn('[ "$rc" = 3 ]', text)
                self.assertIn("scripts/ci/gate_read.py", text)


if __name__ == "__main__":
    unittest.main()
