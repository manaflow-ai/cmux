#!/usr/bin/env python3
"""A push to a pull request cancels its runs on older heads at once, and nothing else.

scripts/ci/cancel_superseded_pr_runs.py verdict() and .github/workflows/ci-pr-superseded-cancel.yml.
Run: python3 tests/test_cancel_superseded_pr_runs.py
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import cancel_superseded_pr_runs as c  # noqa: E402

REPO = "manaflow-ai/cmux"
BRANCH = "lane/x"
HEAD = "b" * 40
OLD = "a" * 40
WORKFLOW = ROOT / ".github/workflows/ci-pr-superseded-cancel.yml"


def run(**over):
    base = {"id": 1, "status": "in_progress", "head_sha": OLD, "run_attempt": 1, "event": "pull_request",
            "head_repository": {"full_name": REPO}, "head_branch": BRANCH,
            "path": ".github/workflows/pr-router.yml", "name": "pr router"}
    base.update(over)
    return base


def verdict(**over):
    return c.verdict(run(**over), REPO, BRANCH, HEAD, self_run_id=99)


class Verdict(unittest.TestCase):
    def test_running_and_queued_runs_on_an_older_head_are_cancelled(self):
        for status in c.ACTIVE:
            self.assertEqual(verdict(status=status), "cancel", status)
        for event in ("pull_request", "pull_request_target", "push", "workflow_run"):
            self.assertEqual(verdict(event=event), "cancel", event)

    def test_the_pushed_head_is_never_cancelled(self):
        self.assertEqual(verdict(head_sha=HEAD), "keep:head")
        self.assertEqual(verdict(head_sha=""), "keep:head")
        self.assertEqual(c.verdict(run(), REPO, BRANCH, ""), "keep:head")

    def test_what_is_kept(self):
        self.assertEqual(verdict(status="completed"), "keep:status-completed")
        self.assertEqual(verdict(run_attempt=2), "keep:attempt")
        self.assertEqual(verdict(event="workflow_dispatch"), "keep:event-workflow_dispatch")
        self.assertEqual(verdict(event="schedule"), "keep:event-schedule")
        self.assertEqual(verdict(head_repository={"full_name": "someone/cmux"}), "keep:fork")
        self.assertEqual(verdict(head_branch="lane/other"), "keep:branch")
        self.assertEqual(c.verdict(run(head_branch="main"), REPO, "main", HEAD), "keep:branch")
        self.assertEqual(verdict(id=99), "keep:self")
        self.assertEqual(verdict(path=c.SELF_PATH), "keep:workflow")
        for path in c.KEEP_PATHS:
            self.assertEqual(verdict(path=path), "keep:workflow", path)
        self.assertEqual(verdict(name="cmux nightly build", path=".github/workflows/x.yml"), "keep:protected-workflow")
        self.assertEqual(verdict(path=".github/workflows/backend-deploy.yml", name="b"), "keep:protected-workflow")

    def test_keep_paths_match_the_superseded_allowlist(self):
        sys.path.insert(0, str(ROOT / "tests"))
        import test_ci_pr_runs_cancel_superseded as allowed  # noqa: PLC0415
        # A workflow allowed to keep its superseded pull request runs keeps them here too.
        self.assertLessEqual(set(allowed.ALLOWED), {p.rsplit("/", 1)[1] for p in c.KEEP_PATHS})


class Workflow(unittest.TestCase):
    def test_closed_allocates_no_runner_but_synchronize_still_runs(self):
        sys.path.insert(0, str(ROOT / "tests"))
        import test_ci_pr_runs_cancel_superseded as groups
        doc = yaml.load(WORKFLOW.read_text(), Loader=yaml.BaseLoader)
        context = groups.closed_context(doc, 101, [])
        context["github"]["repository"] = REPO
        context["github"]["event"]["pull_request"]["head"] = {"repo": {"full_name": REPO}}
        self.assertEqual(groups.started_jobs(doc, context), [])
        context["github"]["event"]["action"] = "synchronize"
        self.assertEqual(groups.started_jobs(doc, context), ["cancel"])

    def test_runs_on_every_push_of_a_same_repo_pr_and_can_cancel(self):
        doc = yaml.load(WORKFLOW.read_text(), Loader=yaml.BaseLoader)
        self.assertEqual(doc["on"], {"pull_request": {"types": ["closed", "synchronize"]}})
        job = doc["jobs"]["cancel"]
        self.assertIn("github.event.action == 'synchronize'", job["if"])
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", job["if"])
        self.assertIn("no-janitor", job["if"])
        self.assertEqual(job["permissions"], {"actions": "write", "contents": "read"})
        self.assertLessEqual(int(job["timeout-minutes"]), 5)
        step = job["steps"][-1]
        self.assertEqual(step["run"], "python3 scripts/ci/cancel_superseded_pr_runs.py")
        self.assertEqual(step["env"]["PR_HEAD_SHA"], "${{ github.event.pull_request.head.sha }}")
        fetch = job["steps"][0]["run"]
        for name in ("cancel_superseded_pr_runs.py", "shed_superseded_runs.py", "deadline_http.py"):
            self.assertIn(name, fetch)

    def test_fetches_its_three_scripts_and_never_checks_out_the_repository(self):
        # A checkout of the monorepo, sparse or not, ran past the job's 3 minutes on fsr and hetzner runners:
        # 10 of 30 cancelled runs from 11-27 to 11-28 stopped in "Check out the cancel script" (runs 46104592832,
        # 46109874519, 46129780764), and that cancelled check then held the pull request's land (cmux#63869,
        # rerun_failed_cap). Three files over HTTP fit the budget; the checkout never did.
        doc = yaml.load(WORKFLOW.read_text(), Loader=yaml.BaseLoader)
        steps = doc["jobs"]["cancel"]["steps"]
        self.assertEqual([step.get("uses", "") for step in steps if "actions/checkout" in step.get("uses", "")], [])
        fetch = steps[0]["run"]
        self.assertIn("$GITHUB_SHA", fetch)
        self.assertIn("--max-time", fetch)

    def test_a_failed_fetch_leaves_the_job_green_and_skips_the_cancel(self):
        # cmux#81134 at 9e4c8b02 (2026-12-13, run 49092692798): a 429 from raw.githubusercontent.com past curl's
        # retries turned this housekeeping job red, and land-judge refused the PR on it.
        doc = yaml.load(WORKFLOW.read_text(), Loader=yaml.BaseLoader)
        steps = doc["jobs"]["cancel"]["steps"]
        fetch, cancel = steps[0], steps[-1]
        self.assertEqual(fetch["id"], "fetch")
        self.assertIn("if ! curl", fetch["run"])
        self.assertIn("exit 0", fetch["run"])
        self.assertIn('echo "ok=1" >> "$GITHUB_OUTPUT"', fetch["run"])
        self.assertEqual(cancel["if"], "steps.fetch.outputs.ok == '1'")


class TokenPools(unittest.TestCase):
    """The pass spends the CI pool Apps' hours first and stops at each token's floor, so the repository's
    github.token pool (1,000 an hour, spent at #65985's ios verify dispatch, run 46206389886) keeps its reserve."""

    def fake(self, answers):
        """answers: token -> list of (code, remaining); each call by that token takes the next."""
        sent = []

        def call(method, url, token):
            sent.append((token, method, url.split("/repos/")[-1] if "/repos/" in url else url))
            code, left = answers[token].pop(0) if answers.get(token) else (200, "4000")
            body = {"workflow_runs": []} if method == "GET" else None
            if code in (403, 429) and left == "0":
                body = {"message": "API rate limit exceeded for installation."}
            return code, body, {"x-ratelimit-remaining": left}
        return call, sent

    def pass_with(self, answers, runs=(), pools="ghs_pool1 ghs_pool2", tip=HEAD, protected=False):
        import io
        from contextlib import redirect_stdout
        from unittest import mock
        call, sent = self.fake(answers)

        def wrapped(method, url, token):
            code, body, headers = call(method, url, token)
            if method == "GET" and "status=in_progress" in url and code == 200:
                body = {"workflow_runs": list(runs)}
            if method == "GET" and "/branches/" in url and code == 200:
                body = {"name": BRANCH, "commit": {"sha": tip}, "protected": protected}
            return code, body, headers
        env = {"GH_TOKENS": pools, "GH_TOKEN": "ghs_github", "GH_REPO": REPO, "PR_HEAD_REF": BRANCH,
               "PR_HEAD_SHA": HEAD, "GITHUB_STEP_SUMMARY": ""}
        out = io.StringIO()
        with mock.patch.dict("os.environ", env), mock.patch.object(c, "call", wrapped), redirect_stdout(out):
            c.main([])
        return [s for s in sent if "rate_limit" not in s[2]], out.getvalue()

    def test_a_pass_spends_the_pool_first_and_never_github_token(self):
        sent, out = self.pass_with({}, runs=[run(id=5)])
        self.assertEqual({token for token, _, _ in sent}, {"ghs_pool1"})
        self.assertEqual(len([s for s in sent if s[1] == "GET"]), len(c.LISTED) + 1)
        self.assertEqual(len(c.LISTED), 4)  # was 5: `requested` listed on every push
        self.assertIn(("ghs_pool1", "POST", f"{REPO}/actions/runs/5/cancel"), sent)
        self.assertIn("app-spend-pool: github-token", out)

    def test_delayed_event_cannot_cancel_the_new_branch_tip(self):
        for tip, protected in [(OLD, False), (HEAD, True), ("", False), (HEAD, None)]:
            sent, _ = self.pass_with({}, runs=[run()], tip=tip, protected=protected)
            self.assertFalse(any(method == "POST" for _, method, _ in sent))
            self.assertEqual(sent[-1][2], f"{REPO}/branches/lane%2Fx")

    def test_no_candidates_no_extra_read(self):
        sent, _ = self.pass_with({}, runs=[run(head_sha=HEAD)])
        self.assertEqual(len(sent), len(c.LISTED))

    def test_unreadable_tip_keeps_every_candidate(self):
        sent, _ = self.pass_with({"ghs_pool1": [(200, "4000")] * len(c.LISTED) + [(404, "4000")]},
                                 runs=[run(), run(id=2)])
        self.assertFalse(any(method == "POST" for _, method, _ in sent))

    def test_a_spent_pool_moves_to_the_next_pool(self):
        sent, _ = self.pass_with({"ghs_pool1": [(403, "0")]})
        self.assertEqual([t for t, _, _ in sent], ["ghs_pool1"] + ["ghs_pool2"] * len(c.LISTED))

    def test_github_token_stops_at_its_floor(self):
        floor = str(c.GITHUB_TOKEN_FLOOR)
        sent, out = self.pass_with({"ghs_github": [(200, floor)]}, runs=[run(id=5)], pools="")
        # its first answer put it at the floor: nothing more goes out on it, the cancel included
        self.assertEqual(len(sent), 1)
        self.assertIn("github-token at its floor", out)

    def test_every_token_spent_sends_nothing_more(self):
        sent, out = self.pass_with({"ghs_pool1": [(403, "0")], "ghs_pool2": [(429, "0")],
                                    "ghs_github": [(403, "0")]})
        self.assertEqual(len(sent), 3)
        self.assertIn("held:", out)

    def test_a_pool_without_the_permission_passes_its_cancel_to_the_next(self):
        sent, _ = self.pass_with({"ghs_pool1": [(200, "4000")] * 5 + [(403, "3990")]}, runs=[run(id=5)])
        posts = [t for t, m, _ in sent if m == "POST"]
        self.assertEqual(posts, ["ghs_pool1", "ghs_pool2"])

    def test_call_uses_keepalive_pool(self):
        from unittest import mock
        with mock.patch.object(c._HTTP_POOL, "request", return_value=(200, b'{"ok": 1}', {"x-ratelimit-remaining": "99"})) as pool_req:
            code, body, headers = c.call("GET", "https://api.github.com/rate_limit", "tok")
        self.assertEqual((code, body), (200, {"ok": 1}))
        self.assertEqual(headers["x-ratelimit-remaining"], "99")
        pool_req.assert_called_once()

    def test_lists_remaining_statuses_and_cancels_remaining_candidates_in_parallel(self):
        import io
        import threading
        from contextlib import redirect_stdout
        from unittest import mock

        list_barrier = threading.Barrier(len(c.LISTED) - 1, timeout=5.0)
        cancel_barrier = threading.Barrier(2, timeout=5.0)
        calls_lock = threading.Lock()
        post_tokens: list[tuple[str, str]] = []

        def fake_call(method, url, token):
            if method == "GET" and "/actions/runs?" in url:
                if f"status={c.LISTED[0]}" not in url:
                    list_barrier.wait()
                if "status=in_progress" in url:
                    return 200, {"workflow_runs": [run(id=10), run(id=11), run(id=12)]}, {"x-ratelimit-remaining": "4000"}
                return 200, {"workflow_runs": []}, {"x-ratelimit-remaining": "4000"}
            if method == "GET" and "/branches/" in url:
                return 200, {"name": BRANCH, "commit": {"sha": HEAD}, "protected": False}, {"x-ratelimit-remaining": "4000"}
            if method == "POST" and url.endswith("/cancel"):
                with calls_lock:
                    post_tokens.append((token, url.rsplit("/", 2)[-2]))
                if token == "ghs_pool1":
                    return 403, {"message": "Resource not accessible by integration"}, {"x-ratelimit-remaining": "3990"}
                if "/runs/10/" not in url:
                    cancel_barrier.wait()
                return 202, None, {"x-ratelimit-remaining": "3990"}
            return 200, {"resources": {"core": {"limit": 1000, "used": 1, "remaining": 999, "reset": 0}}}, {}

        env = {"GH_TOKENS": "ghs_pool1 ghs_pool2", "GH_TOKEN": "ghs_github", "GH_REPO": REPO,
               "PR_HEAD_REF": BRANCH, "PR_HEAD_SHA": HEAD, "GITHUB_STEP_SUMMARY": ""}
        out = io.StringIO()
        with mock.patch.dict("os.environ", env), mock.patch.object(c, "call", fake_call), redirect_stdout(out):
            c.main([])
        self.assertIn("3 cancelled", out.getvalue())
        # pool-1's 403 on run 10 is memoized so runs 11 and 12 skip straight to pool-2 without extra 403s.
        pool1_posts = [rid for tok, rid in post_tokens if tok == "ghs_pool1"]
        pool2_posts = sorted(rid for tok, rid in post_tokens if tok == "ghs_pool2")
        self.assertEqual(pool1_posts, ["10"])
        self.assertEqual(pool2_posts, ["10", "11", "12"])

    def test_the_workflow_hands_the_pool_tokens_and_github_token_last(self):
        doc = yaml.load(WORKFLOW.read_text(), Loader=yaml.BaseLoader)
        env = doc["jobs"]["cancel"]["steps"][-1]["env"]
        self.assertEqual(env["GH_TOKENS"], "${{ secrets.CI_POOL_TOKEN_1 }} ${{ secrets.CI_POOL_TOKEN_2 }}")
        self.assertEqual(env["GH_TOKEN"], "${{ github.token }}")


if __name__ == "__main__":
    unittest.main()
