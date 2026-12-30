#!/usr/bin/env python3
"""The fix-forward after a feed pull (scripts/ci/nightly_next_fix_forward.py,
nightly-next-rollback.yml job fix-forward)."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import re
import subprocess
import sys
import threading
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402
SCRIPT = ROOT / "scripts/ci/nightly_next_fix_forward.py"
# One module object per file (tests/test_script_module_loads.py): the name scripts import it by, reused when
# another test loaded it first.
ff = sys.modules.get("nightly_next_fix_forward")
if ff is None:
    spec = importlib.util.spec_from_file_location("nightly_next_fix_forward", SCRIPT)
    ff = importlib.util.module_from_spec(spec)
    sys.modules["nightly_next_fix_forward"] = ff
    spec.loader.exec_module(ff)

REPO = "manaflow-ai/cmux"
GOOD, BAD, NEWER = "3947349329001", "3947430561301", "3947500000001"
GOOD_SHA, BAD_SHA, CAR_SHA, NIGHTLY_HEAD = "a" * 40, "b" * 40, "c" * 40, "d" * 40

TRAIN = """name: nightly-next train
on:
  workflow_dispatch:
    inputs:
      pulled_build:
        description: x
        type: string
      good_build:
        type: string
      quarantine:
        type: string
        # nested keys are not inputs
      reason:
        type: string
      train:
        type: string
  push:
    branches: [x]
jobs: {}
"""


class FakeApi:
    def __init__(self, train: str | None = TRAIN, train_commit: bool = False, open_issue: int | None = None):
        self.train, self.train_commit, self.open_issue = train, train_commit, open_issue
        self.run_repo, self.run_extra = REPO, {}
        self.writes: list[tuple[str, str, dict]] = []

    def __call__(self, path, method="GET", fields=None, raw=False):
        if method != "GET":
            self.writes.append((method, path, dict(fields or {})))
            return {"number": 77} if path.endswith("/issues") else None
        if m := re.fullmatch(r"repos/[^/]+/[^/]+/actions/runs/(\d+)", path):
            run = {"39473493290": GOOD_SHA, "39474305613": BAD_SHA}.get(m.group(1))
            if run is None:
                raise RuntimeError("HTTP 404")
            return {"head_branch": "nightly-next", "head_sha": run, "event": "push",
                    "head_repository": {"full_name": self.run_repo}, **self.run_extra}
        if path.endswith(f"commits/{BAD_SHA}"):
            parents = [{"sha": NIGHTLY_HEAD}, {"sha": CAR_SHA}] if self.train_commit else [{"sha": GOOD_SHA}]
            return {"parents": parents, "author": {"login": "pusher"}, "commit": {"message": "direct push\n\nbody"}}
        if path.endswith(f"commits/{CAR_SHA}"):
            return {"parents": [{"sha": GOOD_SHA}], "author": {"login": "carauthor"}, "commit": {"message": "feat: car (#22590)"}}
        if path.endswith("/pulls"):
            if CAR_SHA in path:
                return [{"number": 22590, "merged_at": "2026-10-20T00:00:00Z", "user": {"login": "teamleaderleo"}}]
            return []
        if "contents/.github/workflows/nightly-next-train.yml" in path:
            assert raw
            if self.train is None:
                raise RuntimeError("HTTP 404")
            return self.train
        if path == "search/issues":
            items = [{"number": self.open_issue, "title": ff.ISSUE_TITLE}] if self.open_issue else []
            return {"items": items}
        raise AssertionError(f"unexpected GET {path}")


def go(api, pulled=(BAD, NEWER), dry=False):
    return ff.run(api, REPO, list(pulled), GOOD, "build failed the canary", "feat-cmux-next", "https://run", dry)


class Tests(unittest.TestCase):
    def test_declared_inputs_reads_only_dispatch_inputs(self):
        self.assertEqual(ff.declared_inputs(TRAIN), {"pulled_build", "good_build", "quarantine", "reason", "train"})
        self.assertEqual(ff.declared_inputs("on:\n  workflow_dispatch:\n"), set())

    def test_build_number_maps_to_its_run(self):
        self.assertEqual(ff.build_run(BAD), "39474305613")
        with self.assertRaises(ValueError):
            ff.build_run("12x")

    def test_a_fork_or_pull_request_run_is_no_nightly_next_build(self):
        # A fork's pull_request run on a branch named nightly-next reports the
        # same head_branch; its commit must never become the train's base.
        api = FakeApi()
        self.assertEqual(ff.build_commit(api, REPO, BAD), BAD_SHA)
        api.run_repo = "someone/cmux"
        self.assertIsNone(ff.build_commit(api, REPO, BAD))
        api.run_repo, api.run_extra = REPO, {"event": "pull_request"}
        self.assertIsNone(ff.build_commit(api, REPO, BAD))

    def test_only_a_404_means_no_run_other_failures_name_themselves(self):
        # 11-24 train run 45339117563: a failed read was reported as "good build
        # has no nightly-next run, so no base" for a build whose run exists.
        def missing(path, **_):
            raise subprocess.CalledProcessError(1, ["gh"], stderr="gh: Not Found (HTTP 404)")
        self.assertIsNone(ff.build_commit(missing, REPO, BAD))

        def refused(path, **_):
            raise subprocess.CalledProcessError(1, ["gh"], stderr="gh: API rate limit exceeded (HTTP 403)")
        with self.assertRaisesRegex(ValueError, r"rate limit exceeded"):
            ff.build_commit(refused, REPO, BAD)

    def test_dispatches_the_train_with_the_newest_car_quarantined(self):
        api = FakeApi(train_commit=True)
        plan = go(api)
        self.assertEqual(plan["pulled_build"], BAD, "the oldest pulled build is the first bad one")
        self.assertEqual((plan["good_commit"], plan["bad_commit"]), (GOOD_SHA, BAD_SHA))
        self.assertEqual(plan["suspect"], {"sha": CAR_SHA, "subject": "feat: car (#22590)", "pr": 22590, "owner": "teamleaderleo"})
        [(method, path, fields)] = api.writes
        self.assertEqual((method, path), ("POST", f"repos/{REPO}/actions/workflows/nightly-next-train.yml/dispatches"))
        self.assertEqual(fields, {"ref": "feat-cmux-next", "inputs[pulled_build]": BAD, "inputs[good_build]": GOOD,
                                  "inputs[quarantine]": CAR_SHA, "inputs[reason]": "build failed the canary"})

    def test_passes_only_inputs_the_train_declares(self):
        api = FakeApi(train=TRAIN.replace("      quarantine:\n        type: string\n        # nested keys are not inputs\n", ""))
        go(api)
        self.assertNotIn("inputs[quarantine]", api.writes[0][2])

    def test_a_direct_push_is_its_own_car(self):
        plan = go(FakeApi(), dry=True)
        self.assertEqual(plan["suspect"], {"sha": BAD_SHA, "subject": "direct push", "pr": None, "owner": "pusher"})

    def test_no_train_yet_opens_one_issue(self):
        api = FakeApi(train=None)
        plan = go(api)
        self.assertIn("not on feat-cmux-next yet", plan["action"]["why"])
        [(method, path, fields)] = api.writes
        self.assertEqual((method, path, fields["title"]), ("POST", f"repos/{REPO}/issues", ff.ISSUE_TITLE))
        self.assertIn(f"compare/{GOOD_SHA}...{BAD_SHA}", fields["body"])
        self.assertIn(f"cmux NEXT build {BAD} was pulled", fields["body"])

    def test_an_open_issue_gets_a_comment(self):
        api = FakeApi(train=None, open_issue=12)
        plan = go(api)
        self.assertEqual(api.writes[0][:2], ("POST", f"repos/{REPO}/issues/12/comments"))
        self.assertEqual(plan["action"]["number"], 12)

    def test_a_train_that_cannot_fix_forward_falls_back_to_the_issue(self):
        api = FakeApi(train="on:\n  workflow_dispatch:\n    inputs:\n      train:\n        type: string\n")
        plan = go(api)
        self.assertIn("no pulled_build input", plan["action"]["why"])
        self.assertTrue(api.writes[0][1].endswith("/issues"))

    def test_a_build_without_a_run_here_falls_back(self):
        api = FakeApi()
        plan = ff.run(api, REPO, ["3999999999901"], GOOD, "r", "feat-cmux-next", "u", False)
        self.assertIsNone(plan["bad_commit"])
        self.assertIn("no suspect car", plan["action"]["why"])
        self.assertIn("unknown", api.writes[0][2]["body"])

    def test_dry_run_writes_nothing(self):
        for api in (FakeApi(), FakeApi(train=None)):
            go(api, dry=True)
            self.assertEqual(api.writes, [])

    def test_bad_inputs_are_refused(self):
        with self.assertRaises(ValueError):
            ff.run(FakeApi(), REPO, [], GOOD, "r", "feat-cmux-next", "u", True)


class WiringTests(unittest.TestCase):
    text = (ROOT / ".github/workflows/nightly-next-rollback.yml").read_text()

    def test_every_real_pull_starts_the_fix_forward(self):
        job = self.text[self.text.index("\n  fix-forward:\n"):]
        self.assertIn("needs: rollback", job)
        self.assertIn("needs.rollback.outputs.changed == 'true' && !inputs.dry_run", job)
        self.assertIn("scripts/ci/nightly_next_fix_forward.py run", job)
        self.assertIn("actions: write", job)
        self.assertNotIn("environment:", job, "the fix-forward holds no feed secrets")
        self.assertEqual(workflow_jobs.secret_names(job), set())
        for out in ("changed", "serving", "pulled"):
            self.assertIn(f"{out}: ${{{{ steps.plan.outputs.{out} }}}}", self.text)


class Wave159PerfTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        ci_dir = str(ROOT / "scripts/ci")
        if ci_dir not in sys.path:
            sys.path.insert(0, ci_dir)

    def test_run_overlaps_good_bad_and_train_inputs_and_suspect_overlaps_car_and_pulls(self):
        init_barrier = threading.Barrier(3, timeout=5)
        car_barrier = threading.Barrier(2, timeout=5)
        base = FakeApi(train_commit=True)

        def synced_api(path, method="GET", fields=None, raw=False):
            if method == "GET":
                if "/actions/runs/" in path or "contents/.github/workflows/nightly-next-train.yml" in path:
                    init_barrier.wait()
                elif path.endswith(f"commits/{CAR_SHA}") or path.endswith(f"commits/{CAR_SHA}/pulls"):
                    car_barrier.wait()
            return base(path, method=method, fields=fields, raw=raw)

        plan = ff.run(synced_api, REPO, [BAD, NEWER], GOOD, "canary red", "feat-cmux-next", "https://run", False)
        self.assertEqual(plan["good_commit"], GOOD_SHA)
        self.assertEqual(plan["bad_commit"], BAD_SHA)
        self.assertEqual(plan["suspect"]["sha"], CAR_SHA)
        self.assertEqual(plan["suspect"]["pr"], 22590)

    def test_nightly_next_previous_dmgs_uses_keepalive_pool_and_respects_monkeypatch(self):
        import nightly_next_previous_dmgs as prev

        with mock.patch.object(prev._HTTP_POOL, "request", return_value=(200, b"<rss/>", {"Content-Length": "42"})) as pooled:
            self.assertEqual(prev.fetch("https://files-next.cmux.com/feed.xml", attempts=1), b"<rss/>")
            self.assertEqual(prev.head_length("https://files-next.cmux.com/a.dmg", attempts=1), 42)
        self.assertEqual(pooled.call_count, 2)

        with mock.patch.object(prev.deadline_http, "request", return_value=(200, b"<ok/>", {"Content-Length": "99"})) as patched, \
                mock.patch.object(prev._HTTP_POOL, "request", side_effect=AssertionError("should honor monkeypatch")):
            self.assertEqual(prev.fetch("https://files-next.cmux.com/feed.xml", attempts=1), b"<ok/>")
            self.assertEqual(prev.head_length("https://files-next.cmux.com/a.dmg", attempts=1), 99)
        self.assertEqual(patched.call_count, 2)

    def test_nightly_next_delta_check_uses_keepalive_pool_and_respects_monkeypatch(self):
        import nightly_next_delta_check as dc

        with mock.patch.object(dc._HTTP_POOL, "request", return_value=(200, b"<rss/>", {"Content-Length": "77"})) as pooled:
            self.assertEqual(dc.fetch("https://files-next.cmux.com/feed.xml", attempts=1), b"<rss/>")
            self.assertEqual(dc.http_length("https://files-next.cmux.com/a.delta", attempts=1), 77)
        self.assertEqual(pooled.call_count, 2)

        with mock.patch.object(dc.deadline_http, "request", return_value=(200, b"<ok/>", {"Content-Length": "88"})) as patched, \
                mock.patch.object(dc._HTTP_POOL, "request", side_effect=AssertionError("should honor monkeypatch")):
            self.assertEqual(dc.fetch("https://files-next.cmux.com/feed.xml", attempts=1), b"<ok/>")
            self.assertEqual(dc.http_length("https://files-next.cmux.com/a.delta", attempts=1), 88)
        self.assertEqual(patched.call_count, 2)

    def test_nightly_next_same_sha_fetches_feeds_concurrently_and_dedups_ancestor_checks(self):
        import nightly_next_same_sha as same_sha

        sha_old = "a" * 40
        sha_new1 = "b" * 40
        sha_new2 = "c" * 40

        # 1) Same published SHA across 2 feeds: feeds fetched concurrently, ancestor() called ONCE.
        feed_barrier = threading.Barrier(2, timeout=5)
        ancestor_calls: list[str] = []

        def fake_pub_same(_url):
            feed_barrier.wait()
            return sha_new1

        def fake_anc_same(sha, pub):
            ancestor_calls.append(pub)
            return sha == sha_old and pub == sha_new1

        with mock.patch.object(same_sha, "published_source", side_effect=fake_pub_same):
            res = same_sha.covered(sha_old, "https://feed", ["arm64.xml", "x86_64.xml"],
                                   or_ancestor=True, ancestor=fake_anc_same)
        self.assertEqual(res, "ancestor")
        self.assertEqual(ancestor_calls, [sha_new1])

        # 2) Two distinct published SHAs across 2 feeds: both feeds and both ancestor checks overlap concurrently.
        feed_barrier2 = threading.Barrier(2, timeout=5)
        anc_barrier = threading.Barrier(2, timeout=5)

        def fake_pub_diff(url):
            feed_barrier2.wait()
            return sha_new1 if "arm64" in url else sha_new2

        def fake_anc_diff(_sha, _pub):
            anc_barrier.wait()
            return True

        with mock.patch.object(same_sha, "published_source", side_effect=fake_pub_diff):
            res = same_sha.covered(sha_old, "https://feed", ["arm64.xml", "x86_64.xml"],
                                   or_ancestor=True, ancestor=fake_anc_diff)
        self.assertEqual(res, "ancestor")


if __name__ == "__main__":
    unittest.main()
