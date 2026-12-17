#!/usr/bin/env python3
"""Tests for the issue-driven fix-forward after a nightly-next feed pull."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import re
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402
SCRIPT = ROOT / "scripts/ci/nightly_next_fix_forward.py"
ff = sys.modules.get("nightly_next_fix_forward")
if ff is None:
    spec = importlib.util.spec_from_file_location("nightly_next_fix_forward", SCRIPT)
    ff = importlib.util.module_from_spec(spec)
    sys.modules["nightly_next_fix_forward"] = ff
    spec.loader.exec_module(ff)

REPO = "manaflow-ai/cmux"
GOOD, BAD, NEWER = "3947349329001", "3947430561301", "3947500000001"
GOOD_SHA, BAD_SHA, CAR_SHA, PUBLISHER_HEAD = "a" * 40, "b" * 40, "c" * 40, "d" * 40


class FakeApi:
    def __init__(self, publisher_commit: bool = False, open_issue: int | None = None):
        self.publisher_commit, self.open_issue = publisher_commit, open_issue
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
            parents = [{"sha": PUBLISHER_HEAD}, {"sha": CAR_SHA}] if self.publisher_commit else [{"sha": GOOD_SHA}]
            return {"parents": parents, "author": {"login": "pusher"}, "commit": {"message": "direct push\n\nbody"}}
        if path.endswith(f"commits/{CAR_SHA}"):
            return {"parents": [{"sha": GOOD_SHA}], "author": {"login": "carauthor"}, "commit": {"message": "feat: car (#22590)"}}
        if path.endswith("/pulls"):
            if CAR_SHA in path:
                return [{"number": 22590, "merged_at": "2026-10-20T00:00:00Z", "user": {"login": "teamleaderleo"}}]
            return []
        if path == "search/issues":
            items = [{"number": self.open_issue, "title": ff.ISSUE_TITLE}] if self.open_issue else []
            return {"items": items}
        raise AssertionError(f"unexpected GET {path}")


def go(api, pulled=(BAD, NEWER), dry=False):
    return ff.run(api, REPO, list(pulled), GOOD, "build failed the canary", "https://run", dry)


class Tests(unittest.TestCase):
    def test_build_number_maps_to_its_run(self):
        self.assertEqual(ff.build_run(BAD), "39474305613")
        with self.assertRaises(ValueError):
            ff.build_run("12x")

    def test_a_fork_or_pull_request_run_is_no_nightly_next_build(self):
        api = FakeApi()
        self.assertEqual(ff.build_commit(api, REPO, BAD), BAD_SHA)
        api.run_repo = "someone/cmux"
        self.assertIsNone(ff.build_commit(api, REPO, BAD))
        api.run_repo, api.run_extra = REPO, {"event": "pull_request"}
        self.assertIsNone(ff.build_commit(api, REPO, BAD))

    def test_only_a_404_means_no_run_other_failures_name_themselves(self):
        def missing(path, **_):
            raise subprocess.CalledProcessError(1, ["gh"], stderr="gh: Not Found (HTTP 404)")
        self.assertIsNone(ff.build_commit(missing, REPO, BAD))

        def refused(path, **_):
            raise subprocess.CalledProcessError(1, ["gh"], stderr="gh: API rate limit exceeded (HTTP 403)")
        with self.assertRaisesRegex(ValueError, r"rate limit exceeded"):
            ff.build_commit(refused, REPO, BAD)

    def test_publisher_commit_is_named_as_the_suspect(self):
        api = FakeApi(publisher_commit=True)
        plan = go(api, dry=True)
        self.assertEqual(plan["pulled_build"], BAD)
        self.assertEqual((plan["good_commit"], plan["bad_commit"]), (GOOD_SHA, BAD_SHA))
        self.assertEqual(plan["suspect"], {"sha": CAR_SHA, "subject": "feat: car (#22590)", "pr": 22590, "owner": "teamleaderleo"})
        self.assertEqual(api.writes, [])

    def test_direct_push_is_its_own_car(self):
        plan = go(FakeApi(), dry=True)
        self.assertEqual(plan["suspect"], {"sha": BAD_SHA, "subject": "direct push", "pr": None, "owner": "pusher"})

    def test_opens_one_issue(self):
        api = FakeApi()
        plan = go(api)
        self.assertIn("train workflow was deleted", plan["action"]["why"])
        [(method, path, fields)] = api.writes
        self.assertEqual((method, path, fields["title"]), ("POST", f"repos/{REPO}/issues", ff.ISSUE_TITLE))
        self.assertIn(f"compare/{GOOD_SHA}...{BAD_SHA}", fields["body"])

    def test_an_open_issue_gets_a_comment(self):
        api = FakeApi(open_issue=12)
        plan = go(api)
        self.assertEqual(api.writes[0][:2], ("POST", f"repos/{REPO}/issues/12/comments"))
        self.assertEqual(plan["action"]["number"], 12)

    def test_a_build_without_a_run_here_falls_back(self):
        plan = ff.run(FakeApi(), REPO, ["3999999999901"], GOOD, "r", "u", False)
        self.assertIsNone(plan["bad_commit"])
        self.assertIn("no suspect car", plan["action"]["why"])

    def test_dry_run_writes_nothing(self):
        api = FakeApi()
        go(api, dry=True)
        self.assertEqual(api.writes, [])

    def test_bad_inputs_are_refused(self):
        with self.assertRaises(ValueError):
            ff.run(FakeApi(), REPO, [], GOOD, "r", "u", True)


class WiringTests(unittest.TestCase):
    text = (ROOT / ".github/workflows/nightly-next-rollback.yml").read_text()

    def test_every_real_pull_starts_issue_fix_forward(self):
        job = self.text[self.text.index("\n  fix-forward:\n"):]
        self.assertIn("needs: rollback", job)
        self.assertIn("needs.rollback.outputs.changed == 'true' && !inputs.dry_run", job)
        self.assertIn("scripts/ci/nightly_next_fix_forward.py run", job)
        self.assertIn("issues: write", job)
        self.assertNotIn("--train-ref", job)
        self.assertNotIn("nightly-next-train.yml", job)
        self.assertEqual(workflow_jobs.secret_names(job), set())


if __name__ == "__main__":
    unittest.main()
