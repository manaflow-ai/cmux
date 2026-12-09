#!/usr/bin/env python3
"""The classic deploy guard refuses a classic cmux.com deploy from main without Leo's label, and cancels it."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
import urllib.error
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts" / "ci"
CONFIG = SCRIPTS / "classic-auto-deploy.json"
WORKFLOW = ROOT / ".github" / "workflows" / "classic-deploy-guard.yml"
DOCS = ROOT / ".github" / "workflows" / "docs-channels.yml"
IGNORE = ROOT / "web" / "tools" / "vercel-ignore-build.sh"

spec = importlib.util.spec_from_file_location("classic_deploy_guard", SCRIPTS / "classic_deploy_guard.py")
assert spec and spec.loader
guard = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = guard
spec.loader.exec_module(guard)

CFG = guard.load_config(CONFIG)
SHA = "a" * 40
LANE = {"login": "teamleaderleo", "id": 13091533, "type": "User"}
MATE = {"login": "lawrencecchen", "id": 54008264, "type": "User"}


def pr(number: int = 1, user: dict = LANE, labels: tuple[str, ...] = (), sha: str = SHA, base: str = "main") -> dict:
    return {"number": number, "user": user, "labels": [{"name": n} for n in labels], "merged_at": "2026-11-09T00:00:00Z",
            "merge_commit_sha": sha, "base": {"ref": base}}


def judge(files: list[str], pulls: list[dict]) -> tuple[list[str], list[str]]:
    return guard.judge(CFG, [SHA], lambda _sha: files, lambda _sha: pulls)


class JudgeTests(unittest.TestCase):
    def test_lane_change_to_classic_api_without_label_is_refused(self) -> None:
        refusals, _ = judge(["web/app/api/vm/route.ts"], [pr()])
        self.assertEqual(len(refusals), 1)
        self.assertIn("classic-migration", refusals[0])
        self.assertIn("teamleaderleo", refusals[0])

    def test_site_page_counts_too(self) -> None:
        refusals, _ = judge(["web/app/(site)/next/page.tsx"], [pr()])
        self.assertEqual(len(refusals), 1)

    def test_leo_label_approves(self) -> None:
        refusals, notices = judge(["web/app/api/vm/route.ts", "web/db/schema.ts"], [pr(labels=("classic-migration",))])
        self.assertEqual(refusals, [])
        self.assertIn("classic-migration", notices[0])

    def test_other_labels_do_not_approve(self) -> None:
        refusals, _ = judge(["web/proxy.ts"], [pr(labels=("ready-to-land", "leo-named-fix"))])
        self.assertEqual(len(refusals), 1)

    def test_teammate_classic_work_passes(self) -> None:
        refusals, notices = judge(["web/app/(site)/pricing/page.tsx"], [pr(user=MATE)])
        self.assertEqual(refusals, [])
        self.assertIn("lawrencecchen", notices[0])

    def test_teammate_login_with_another_id_or_a_bot_is_refused(self) -> None:
        self.assertEqual(len(judge(["web/proxy.ts"], [pr(user={**MATE, "id": 1})])[0]), 1)
        self.assertEqual(len(judge(["web/proxy.ts"], [pr(user={**MATE, "type": "Bot"})])[0]), 1)

    def test_direct_push_is_refused(self) -> None:
        refusals, _ = judge(["web/app/api/vm/route.ts"], [])
        self.assertIn("direct push", refusals[0])

    def test_pr_into_another_base_does_not_count(self) -> None:
        refusals, _ = judge(["web/app/api/vm/route.ts"], [pr(labels=("classic-migration",), base="feat-cmux-next")])
        self.assertEqual(len(refusals), 1)

    def test_non_deployed_paths_pass(self) -> None:
        refusals, notices = judge(["web/tests/foo.test.ts", "web/scripts/x.ts", "web/README.md", "Sources/A.swift"],
                                  [])
        self.assertEqual(refusals, [])
        self.assertIn("no deployed classic path", notices[0])

    def test_relay_catalog_and_changelog_deploy(self) -> None:
        for path in ("config/iroh/managed-relay-catalog.json", "CHANGELOG.md", ".vercelignore"):
            self.assertEqual(len(judge([path], [pr()])[0]), 1, path)

    def test_unreadable_answers_refuse(self) -> None:
        def boom(_sha: str) -> list:
            raise guard.Unreadable("HTTP 502")

        refusals, _ = guard.judge(CFG, [SHA], boom, lambda _sha: [])
        self.assertIn("could not be read", refusals[0])
        refusals, _ = guard.judge(CFG, [SHA], lambda _sha: ["web/proxy.ts"], boom)
        self.assertIn("could not be read", refusals[0])

    def test_each_commit_of_a_push_is_judged(self) -> None:
        other = "b" * 40
        files = {SHA: ["web/proxy.ts"], other: ["web/app/api/vm/route.ts"]}
        pulls = {SHA: [pr(1, labels=("classic-migration",))], other: [pr(2, sha=other)]}
        refusals, _ = guard.judge(CFG, [SHA, other], files.__getitem__, pulls.__getitem__)
        self.assertEqual(len(refusals), 1)
        self.assertIn("#2", refusals[0])


class FakeApi:
    def __init__(self, routes: dict[str, object]):
        self.routes, self.calls, self.bodies = routes, [], []

    def __call__(self, url: str, token: str | None, method: str = "GET", accept: str = "", timeout: float = 30,
                 sleep: object = None, body: object = None):
        self.calls.append((method, url))
        if body is not None:
            self.bodies.append(body)
        for key, value in self.routes.items():
            if re.search(key, url) and (method == "GET" or key.startswith(method)):
                return value(url) if callable(value) else value
        if method == "PATCH":
            return {"state": "CANCELED"}
        if method == "POST":
            return {"id": "dpl_new", "url": "cmux-new.vercel.app", "readyState": "QUEUED"}
        raise guard.Unreadable(f"no route for {url}")


class GitHubReaderTests(unittest.TestCase):
    def test_no_baseline_is_not_forward(self) -> None:
        with self.assertRaises(guard.NotForward):
            guard.GitHub("o/r", None, FakeApi({})).commits(guard.ZERO_SHA, SHA)

    def test_compare_lists_the_pushed_commits(self) -> None:
        api = FakeApi({"compare/": {"status": "ahead", "total_commits": 2, "commits": [{"sha": "1"}, {"sha": "2"}],
                                    "files": [{"filename": "web/a.ts", "previous_filename": "web/b.ts"}]}})
        self.assertEqual(guard.GitHub("o/r", None, api).commits("0" * 39 + "1", SHA), ["1", "2"])

    def test_compare_pages_past_250_commits(self) -> None:
        shas = [f"{i:040x}" for i in range(260)]

        def page(url: str) -> dict:
            n = int(re.search(r"[?&]page=(\d+)", url).group(1))
            return {"status": "ahead", "total_commits": 260,
                    "commits": [{"sha": s} for s in shas[(n - 1) * 100:n * 100]]}

        api = FakeApi({"compare/": page})
        self.assertEqual(guard.GitHub("o/r", None, api).commits("c" * 40, SHA), shas)
        self.assertEqual(len(api.calls), 3)

    def test_a_push_that_rewrote_history_is_not_forward(self) -> None:
        for status in ("diverged", "behind"):
            api = FakeApi({"compare/": {"status": status, "total_commits": 1, "commits": [{"sha": "1"}]}})
            with self.assertRaises(guard.NotForward):
                guard.GitHub("o/r", None, api).commits("c" * 40, SHA)

    def test_a_truncated_compare_is_unreadable(self) -> None:
        api = FakeApi({"compare/": {"status": "ahead", "total_commits": 300, "commits": [{"sha": "1"}]}})
        with self.assertRaises(guard.Unreadable):
            guard.GitHub("o/r", None, api).commits("c" * 40, SHA)

    def test_files_include_renamed_paths_and_pages(self) -> None:
        page1 = {"files": [{"filename": f"x/{i}"} for i in range(99)] + [{"filename": "a", "previous_filename":
                                                                            "web/proxy.ts"}]}
        api = FakeApi({r"page=1$": page1, r"page=2$": {"files": [{"filename": "web/db/schema.ts"}]}})
        files = guard.GitHub("o/r", None, api).files(SHA)
        self.assertIn("web/proxy.ts", files)
        self.assertIn("web/db/schema.ts", files)

    def test_check_cli_exit_codes(self) -> None:
        for labels, code in (((), 1), (("classic-migration",), 0)):
            api = FakeApi({rf"commits/{SHA}\?": {"files": [{"filename": "web/app/api/vm/route.ts"}]},
                           rf"commits/{SHA}/pulls": [pr(labels=labels)], "actions/workflows/": NO_RUNS})
            got, out = run_check(api, "--before", "", "--after", SHA, "--baseline", "before")
            self.assertEqual(got, code, out)


    def test_a_merge_github_never_linked_to_its_pr_is_found_by_its_title(self) -> None:
        # 515fdc0 (#42462, lawrencecchen, squash): commits/{sha}/pulls and associatedPullRequests both stayed
        # empty, so the guard read a teammate's merge as a direct push and cancelled cmux.com's deploy.
        page = {"commit": {"message": "web: Sign in with ChatGPT (#42462)\n\nbody"},
                "files": [{"filename": "web/app/env.ts"}]}
        for merged_sha, code in ((SHA, 0), ("b" * 40, 1)):
            api = FakeApi({rf"commits/{SHA}\?": page, rf"commits/{SHA}/pulls": [],
                           r"pulls/42462$": pr(42462, user=MATE, sha=merged_sha), "actions/workflows/": NO_RUNS})
            got, out = run_check(api, "--before", "", "--after", SHA, "--baseline", "before")
            self.assertEqual(got, code, out)  # a #N whose merge commit is another sha proves nothing
            if code:
                self.assertIn("direct push", out)


NO_RUNS = {"workflow_runs": []}
BASE, A, R, B = "0" * 39 + "1", "1" * 40, "2" * 40, "3" * 40
SEED = CFG["deploy_guard"]["seed_baseline"]
API, PAGE = "web/app/api/vm/route.ts", "web/app/(site)/pricing/page.tsx"


def run_check(api: "FakeApi", *args: str) -> tuple[int, str]:
    original = guard._request
    guard._request = api
    try:
        with contextlib.redirect_stdout(io.StringIO()) as out:
            got = guard.main(["check", "--repo", "o/r", *args])
    finally:
        guard._request = original
    return got, out.getvalue()


def push_api(baseline: str | None, compare: dict, files: dict[str, list[str]], pulls: dict[str, list[dict]]) -> "FakeApi":
    routes: dict[str, object] = {
        "actions/workflows/classic-deploy-guard.yml/runs\\?branch=main&event=push&status=success":
            {"workflow_runs": [{"head_sha": baseline}] if baseline else []},
        "compare/": lambda url: {**compare, "_url": url},
    }
    for sha, paths in files.items():
        routes[rf"commits/{sha}\?"] = {"files": [{"filename": p} for p in paths]}
        routes[rf"commits/{sha}/pulls"] = pulls[sha]
    return FakeApi(routes)


def git(cwd: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout.strip()


class GitFilesTests(unittest.TestCase):
    """2026-11-21 06:23Z (run 44875353541): the range since the last green run was 204 commits, one REST call each
    for its files on the repository's shared workflow-token hour, and 108 of them came back 403: each an
    unreadable commit, so a refusal. A commit's changed files never change, so git answers them with no REST call."""

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.origin = Path(self.tmp.name) / "origin"
        self.origin.mkdir()
        git(self.origin, "init", "-q", "-b", "main")
        (self.origin / "web").mkdir()
        (self.origin / "web" / "old.ts").write_text("x\n" * 50)
        (self.origin / "README.md").write_text("r\n")
        git(self.origin, "add", "-A")
        git(self.origin, "commit", "-qm", "base")
        self.base = git(self.origin, "rev-parse", "HEAD")
        git(self.origin, "mv", "web/old.ts", "web/proxy.ts")
        git(self.origin, "commit", "-qm", "rename into a deployed path")
        self.rename = git(self.origin, "rev-parse", "HEAD")
        (self.origin / "README.md").write_text("r2\n")
        git(self.origin, "commit", "-qam", "readme")
        self.readme = git(self.origin, "rev-parse", "HEAD")
        # The guard's own checkout: one commit deep, like actions/checkout fetch-depth 1.
        self.work = Path(self.tmp.name) / "work"
        git(Path(self.tmp.name), "clone", "-q", "--depth=1", f"file://{self.origin}", str(self.work))

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_files_come_from_git_with_no_rest_call(self) -> None:
        api = FakeApi({})
        reader = guard.GitFiles(self.work, guard.GitHub("o/r", None, api))
        reader.prefetch(self.readme, 2)
        self.assertEqual(sorted(reader.files(self.rename)), ["web/old.ts", "web/proxy.ts"], "a rename: both names")
        self.assertEqual(reader.files(self.readme), ["README.md"])
        self.assertEqual(api.calls, [], "no REST call for a commit git holds")
        self.assertEqual((reader.from_git, reader.from_rest), (2, 0))

    def test_a_commit_git_cannot_read_falls_back_to_rest(self) -> None:
        api = FakeApi({r"commits/" + "b" * 40: {"files": [{"filename": "web/proxy.ts"}]}})
        reader = guard.GitFiles(self.work, guard.GitHub("o/r", None, api))
        reader.prefetch(self.readme, 2)
        self.assertEqual(reader.files("b" * 40), ["web/proxy.ts"])
        self.assertEqual((reader.from_git, reader.from_rest), (0, 1))

    def test_a_failed_fetch_still_answers_from_rest(self) -> None:
        api = FakeApi({r"commits/": {"files": [{"filename": "web/proxy.ts"}]}})
        reader = guard.GitFiles(Path(self.tmp.name) / "not-a-repo", guard.GitHub("o/r", None, api))
        reader.prefetch(self.readme, 2)
        self.assertEqual(reader.files(self.rename), ["web/proxy.ts"])


class BaselineTests(unittest.TestCase):
    """F1 and F2 of the #40119 review: what ships is everything since the last passed deploy, not only the push."""

    def test_two_pushes_a_later_approved_push_does_not_ship_an_earlier_refused_one(self) -> None:
        # Push 1 lands A (our lane, no label): refused, so the baseline stays at BASE.
        api1 = push_api(BASE, {"status": "ahead", "total_commits": 1, "commits": [{"sha": A}],
                               "files": [{"filename": API}]}, {A: [API]}, {A: [pr(1, sha=A)]})
        code1, out1 = run_check(api1, "--before", BASE, "--after", A)
        self.assertEqual(code1, 1, out1)
        # Push 2 lands B (a teammate's page): B alone passes, but the deploy ships A's change too.
        compare = {"status": "ahead", "total_commits": 2, "commits": [{"sha": A}, {"sha": B}],
                   "files": [{"filename": API}, {"filename": PAGE}]}
        api2 = push_api(BASE, compare, {A: [API], B: [PAGE]}, {A: [pr(1, sha=A)], B: [pr(2, user=MATE, sha=B)]})
        code2, out2 = run_check(api2, "--before", A, "--after", B)
        self.assertEqual(code2, 1, out2)
        self.assertIn(A[:12], out2)
        self.assertIn(f"compare/{BASE}...{B}", " ".join(url for _m, url in api2.calls))
        # The same second push judged only before..after (the old behaviour) would have passed.
        api3 = push_api(None, {"status": "ahead", "total_commits": 1, "commits": [{"sha": B}],
                               "files": [{"filename": PAGE}]}, {B: [PAGE]}, {B: [pr(2, user=MATE, sha=B)]})
        self.assertEqual(run_check(api3, "--before", A, "--after", B, "--baseline", "before")[0], 0)

    def test_labelling_the_refused_pr_later_lets_the_next_push_through(self) -> None:
        compare = {"status": "ahead", "total_commits": 2, "commits": [{"sha": A}, {"sha": B}],
                   "files": [{"filename": API}, {"filename": PAGE}]}
        api = push_api(BASE, compare, {A: [API], B: [PAGE]},
                       {A: [pr(1, sha=A, labels=("classic-migration",))], B: [pr(2, user=MATE, sha=B)]})
        self.assertEqual(run_check(api, "--before", A, "--after", B)[0], 0)

    def test_a_revert_does_not_clear_a_refusal(self) -> None:
        compare = {"status": "ahead", "total_commits": 3, "commits": [{"sha": A}, {"sha": R}, {"sha": B}],
                   "files": [{"filename": PAGE}]}  # A's API change and its revert R cancel out
        api = push_api(BASE, compare, {A: [API], R: [API], B: [PAGE]},
                       {A: [pr(1, sha=A)], R: [pr(3, sha=R)], B: [pr(2, user=MATE, sha=B)]})
        code, out = run_check(api, "--before", R, "--after", B)
        self.assertEqual(code, 1, out)  # only the label on A's pull request clears it
        self.assertIn(A[:12], out)

    def test_a_rename_cannot_carry_an_unapproved_add_through(self) -> None:
        # A (our lane, unlabelled) adds an API file; B (a teammate) renames it. The tip shows only the new name.
        added, renamed = "web/app/api/x/route.ts", "web/app/api/y/route.ts"
        compare = {"status": "ahead", "total_commits": 2, "commits": [{"sha": A}, {"sha": B}],
                   "files": [{"filename": renamed, "status": "added"}]}
        api = push_api(BASE, compare, {A: [added], B: [renamed, added]},
                       {A: [pr(1, sha=A)], B: [pr(2, user=MATE, sha=B)]})
        code, out = run_check(api, "--before", A, "--after", B)
        self.assertEqual(code, 1, out)
        self.assertIn(A[:12], out)

    def test_a_force_push_past_the_baseline_is_refused(self) -> None:
        api = push_api(BASE, {"status": "diverged", "total_commits": 1, "commits": [{"sha": B}]},
                       {B: ["web/README.md"]}, {B: []})
        code, out = run_check(api, "--before", A, "--after", B)
        self.assertEqual(code, 1)
        self.assertIn("does not contain", out)

    def test_before_the_first_green_run_the_seed_is_the_baseline(self) -> None:
        # The two-push bypass with no green run yet: push 2's own before (A) must not become the baseline.
        seed = CFG["deploy_guard"]["seed_baseline"]
        compare = {"status": "ahead", "total_commits": 2, "commits": [{"sha": A}, {"sha": B}]}
        api = push_api(None, compare, {A: [API], B: [PAGE]}, {A: [pr(1, sha=A)], B: [pr(2, user=MATE, sha=B)]})
        code, out = run_check(api, "--before", A, "--after", B)
        self.assertEqual(code, 1, out)
        self.assertIn(f"compare/{seed}...{B}", " ".join(url for _m, url in api.calls))

    def test_the_seed_is_the_guards_own_merge_commit(self) -> None:
        self.assertRegex(CFG["deploy_guard"]["seed_baseline"], r"^[0-9a-f]{40}$")

    def test_unreadable_runs_refuse(self) -> None:
        api = FakeApi({})
        self.assertEqual(run_check(api, "--before", A, "--after", B)[0], 1)

    def test_dispatch_judges_one_commit_without_the_baseline(self) -> None:
        api = push_api("f" * 40, {}, {B: [PAGE]}, {B: [pr(2, user=MATE, sha=B)]})
        self.assertEqual(run_check(api, "--before", "", "--after", B, "--baseline", "before")[0], 0)
        self.assertFalse([url for _m, url in api.calls if "actions/workflows" in url])


def live_api(live: object, compares: dict[str, str], commits: list[str]) -> "FakeApi":
    """BASE is the last green run; production serves LIVE; the push lands B. COMPARES maps "X...Y" to a status."""
    routes: dict[str, object] = {
        "actions/workflows/classic-deploy-guard.yml/runs\\?branch=main&event=push&status=success":
            {"workflow_runs": [{"head_sha": BASE}]},
        r"api\.vercel\.com/v13/deployments/cmux\.com\?": live,
        r"actions/workflows/classic-deploy-guard\.yml/runs\?head_sha=": {"workflow_runs": [{"status": "completed"}]},
    }
    for pair, status in compares.items():
        routes[rf"compare/{re.escape(pair)}\?per_page=1$"] = {"status": status, "total_commits": 1, "commits": []}
    files = {A: [API], B: [PAGE]}
    pulls = {A: [pr(1, sha=A)], B: [pr(2, user=MATE, sha=B)]}
    for sha in commits:
        routes[rf"commits/{sha}\?"] = {"files": [{"filename": p} for p in files[sha]]}
        routes[rf"commits/{sha}/pulls"] = pulls[sha]
    routes[rf"compare/{BASE}\.\.\.{B}\?per_page=100"] = {
        "status": "ahead", "total_commits": 2, "commits": [{"sha": A}, {"sha": B}]}
    routes[rf"compare/{A}\.\.\.{B}\?per_page=100"] = {"status": "ahead", "total_commits": 1, "commits": [{"sha": B}]}
    return FakeApi(routes)


def production(sha: str, state: str = "READY", name: str = "cmux") -> dict:
    return {"name": name, "target": "production", "readyState": state, "meta": {"githubCommitSha": sha}}


class LiveProductionBaselineTests(unittest.TestCase):
    """2026-12-02 (run 46811508130): main's guard stayed red on refused commits that were already live on cmux.com,
    so every later push was cancelled, an approved teammate merge included, and production needed a hand deploy.
    A commit production already serves has shipped; refusing it again only blocks what comes after it.

    Accepted trade-off (Lawrence, 2026-12-02: "check only commits since the live deploy sha"): a refused commit
    whose deploy went live before the cancel step reached it (the cancel step fails "went live ... roll it back")
    is not refused again by the next push unless production is rolled back first."""

    def run_live(self, api: "FakeApi", env: dict[str, str] | None = None,
                 extra: tuple[str, ...] = ()) -> tuple[int, str]:
        env = {"VERCEL_TOKEN": "t", "VERCEL_ORG_ID": "team_x"} if env is None else env
        with unittest.mock.patch.dict(os.environ, env, clear=False):
            for key in ("VERCEL_TOKEN", "VERCEL_ORG_ID"):
                if key not in env:
                    os.environ.pop(key, None)
            return run_check(api, "--before", A, "--after", B, *extra)

    def test_a_refused_commit_already_live_is_not_judged_again(self) -> None:
        api = live_api(production(A), {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [B])
        code, out = self.run_live(api)
        self.assertEqual(code, 0, out)
        self.assertIn(f"compare/{A}...{B}?per_page=100", " ".join(url for _m, url in api.calls))
        self.assertIn("production", out)

    def test_a_cli_deploy_names_its_commit_as_git_commit_sha(self) -> None:
        # 2026-12-02: `vercel deploy --prod` (dpl_G6z45v8gpxcXiqC8W9ZqP93PfX5R, ad5ddb94) set only meta.gitCommitSha;
        # githubCommitSha comes from the Git integration alone, so the guard fell back and stayed red.
        live = production(A)
        live["meta"] = {"gitCommitSha": A, "gitCommitRef": "HEAD"}
        api = live_api(live, {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [B])
        code, out = self.run_live(api)
        self.assertEqual(code, 0, out)
        self.assertIn(f"compare/{A}...{B}?per_page=100", " ".join(url for _m, url in api.calls))

    def test_a_dirty_cli_deploy_naming_git_commit_sha_is_not_a_baseline(self) -> None:
        live = production(A)
        live["meta"] = {"gitCommitSha": A, "gitDirty": "1"}
        api = live_api(live, {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [A, B])
        self.assertEqual(self.run_live(api)[0], 1)

    def test_a_malformed_github_commit_sha_falls_through_to_git_commit_sha(self) -> None:
        live = production(A)
        live["meta"] = {"githubCommitSha": A[:8], "gitCommitSha": A}
        api = live_api(live, {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [B])
        self.assertEqual(self.run_live(api)[0], 0)

    def test_a_refused_commit_that_went_live_before_its_cancel_passes_the_next_push(self) -> None:
        # A is a non-teammate PR without the label (refused); its deploy reached READY before the cancel.
        api = live_api(production(A), {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [B])
        self.assertEqual(self.run_live(api)[0], 0)
        self.assertFalse([url for _m, url in api.calls if f"commits/{A}" in url])

    def test_the_pushs_own_live_deploy_does_not_pass_it(self) -> None:
        # Review of #72548: B's refused deploy is READY before the check reads Vercel. B is still judged.
        api = live_api(production(B), {f"{BASE}...{B}": "ahead", f"{B}...{B}": "identical"}, [A, B])
        api.routes[rf"commits/{B}/pulls"] = [pr(2, sha=B)]
        api.routes[rf"commits/{B}\?"] = {"files": [{"filename": API}]}
        api.routes[rf"compare/{B}\.\.\.{B}\?per_page=100"] = {"status": "identical", "total_commits": 0, "commits": []}
        code, out = self.run_live(api)
        self.assertEqual(code, 1, out)
        self.assertIn(f"commits/{B}/pulls", " ".join(url for _m, url in api.calls))

    def test_a_live_commit_whose_own_guard_run_is_still_going_is_not_a_baseline(self) -> None:
        # Review of #72548: overlapping pushes. A's deploy is READY before A's run cancels it; B's run must not
        # skip A while A's run can still refuse it.
        api = live_api(production(A), {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [A, B])
        api.routes[r"actions/workflows/classic-deploy-guard\.yml/runs\?head_sha="] = {
            "workflow_runs": [{"status": "in_progress"}]}
        code, out = self.run_live(api)
        self.assertEqual(code, 1, out)
        self.assertIn(f"head_sha={A}", " ".join(url for _m, url in api.calls))

    def test_a_live_commit_with_no_guard_run_listed_yet_is_not_a_baseline(self) -> None:
        api = live_api(production(A), {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [A, B])
        api.routes[r"actions/workflows/classic-deploy-guard\.yml/runs\?head_sha="] = {"workflow_runs": []}
        self.assertEqual(self.run_live(api)[0], 1)

    def test_the_docs_seed_check_waits_out_a_rate_limit(self) -> None:
        # Review of #72548: only the best-effort live read gives up at once; the docs seed check waits like the rest.
        waited: list[str] = []
        api = live_api(production(A), {}, [A, B])
        api.routes["actions/workflows/docs-channels.yml/runs\\?branch=main&event=push&status=success"] = {
            "workflow_runs": [{"head_sha": BASE}]}

        def compare(url: str, token: object, method: str = "GET", accept: str = "", timeout: float = 30,
                    sleep: object = None) -> object:
            if f"compare/{SEED}...{BASE}?per_page=1" in url:
                waited.append("no-wait" if sleep is guard._no_wait else "waits")
                return {"status": "ahead"}
            return api(url, token, method, accept, timeout, sleep)

        original = guard._request
        guard._request = compare
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                guard.main(["check", "--repo", "o/r", "--before", A, "--after", B,
                            "--baseline-workflow", "docs-channels.yml"])
        finally:
            guard._request = original
        self.assertEqual(waited, ["waits"])

    def test_a_live_deploy_of_another_vercel_project_keeps_the_green_baseline(self) -> None:
        api = live_api(production(A, name="cmux-next-site"), {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"},
                       [A, B])
        self.assertEqual(self.run_live(api)[0], 1)

    def test_a_live_deploy_off_mains_history_keeps_the_green_baseline(self) -> None:
        api = live_api(production(A), {f"{BASE}...{A}": "ahead", f"{A}...{B}": "diverged"}, [A, B])
        code, out = self.run_live(api)
        self.assertEqual(code, 1, out)
        self.assertIn(A[:12], out)

    def test_a_live_deploy_older_than_the_green_baseline_keeps_it(self) -> None:
        api = live_api(production(A), {f"{BASE}...{A}": "behind", f"{A}...{B}": "ahead"}, [A, B])
        self.assertEqual(self.run_live(api)[0], 1)

    def test_a_production_deploy_that_is_not_ready_is_not_a_baseline(self) -> None:
        api = live_api(production(A, "BUILDING"), {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [A, B])
        self.assertEqual(self.run_live(api)[0], 1)

    def test_an_unreadable_production_deploy_keeps_the_green_baseline(self) -> None:
        api = live_api(lambda _url: (_ for _ in ()).throw(guard.Unreadable("vercel down")),
                       {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [A, B])
        code, out = self.run_live(api)
        self.assertEqual(code, 1, out)
        self.assertIn("vercel down", out)

    def test_without_vercel_credentials_the_green_baseline_stays(self) -> None:
        api = live_api(production(A), {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [A, B])
        self.assertEqual(self.run_live(api, env={})[0], 1)
        self.assertFalse([url for _m, url in api.calls if "vercel" in url])

    def test_the_check_step_gets_the_vercel_read_credentials(self) -> None:
        text = WORKFLOW.read_text()
        check = text[text.index("Judge the commits"):text.index("Cancel the refused")]
        # Not on workflow_dispatch: a dry run of one commit never reads the live deploy.
        self.assertIn("VERCEL_TOKEN: ${{ github.event_name != 'workflow_dispatch' && secrets.VERCEL_TOKEN || '' }}",
                      check)
        self.assertIn("VERCEL_ORG_ID: ${{ github.event_name != 'workflow_dispatch' && secrets.VERCEL_ORG_ID || '' }}",
                      check)
        self.assertEqual(CFG["deploy_guard"]["production_domain"], "cmux.com")

    def test_the_docs_caller_passes_the_vercel_read_credentials(self) -> None:
        # 2026-12-02: the docs caller passed no Vercel token, so the docs role never saw what cmux.com serves and
        # judged every commit since the seed. Refused commits that production had long served (one a direct push,
        # which no label can ever approve) refused every docs deploy from 2026-11-15 on.
        text = DOCS.read_text()
        guard_job = text[text.index("  guard:"):text.index("  nightly:")]
        self.assertIn("VERCEL_TOKEN: ${{ secrets.VERCEL_TOKEN }}", guard_job)
        self.assertIn("VERCEL_ORG_ID: ${{ secrets.VERCEL_ORG_ID }}", guard_job)

    def docs_live_api(self, live: dict, commits: list[str]) -> "FakeApi":
        """The docs role with no green docs run (the seed baseline); cmux.com serves LIVE; the push lands B."""
        api = live_api(live, {f"{SEED}...{A}": "ahead", f"{A}...{B}": "ahead"}, commits)
        api.routes["actions/workflows/docs-channels.yml/runs\\?branch=main&event=push&status=success"] = {
            "workflow_runs": []}
        api.routes[rf"compare/{SEED}\.\.\.{B}\?per_page=100"] = {
            "status": "ahead", "total_commits": 2, "commits": [{"sha": A}, {"sha": B}]}
        return api

    def test_the_docs_role_does_not_judge_again_what_cmux_com_serves(self) -> None:
        # A: a lane API change without the label (refused on its own), long live on cmux.com. B: a teammate's page.
        api = self.docs_live_api(production(A), [B])
        code, out = self.run_live(api, extra=("--baseline-workflow", "docs-channels.yml"))
        self.assertEqual(code, 0, out)
        calls = " ".join(url for _m, url in api.calls)
        self.assertIn(f"compare/{A}...{B}?per_page=100", calls)
        self.assertNotIn(f"commits/{A}", calls)

    def test_the_docs_role_still_refuses_an_unapproved_commit_production_does_not_serve(self) -> None:
        # Leo's rule is unchanged: B, a lane API change without the label that cmux.com does not serve yet, is refused.
        api = self.docs_live_api(production(A), [B])
        api.routes[rf"commits/{B}/pulls"] = [pr(2, sha=B)]
        api.routes[rf"commits/{B}\?"] = {"files": [{"filename": API}]}
        code, out = self.run_live(api, extra=("--baseline-workflow", "docs-channels.yml"))
        self.assertEqual(code, 1, out)
        self.assertIn(f"{B[:12]} (#2 by teamleaderleo)", out)

    def test_the_docs_role_judges_a_live_commit_whose_own_guard_run_is_still_going(self) -> None:
        api = self.docs_live_api(production(A), [A, B])
        api.routes[r"actions/workflows/classic-deploy-guard\.yml/runs\?head_sha="] = {
            "workflow_runs": [{"status": "in_progress"}]}
        code, out = self.run_live(api, extra=("--baseline-workflow", "docs-channels.yml"))
        self.assertEqual(code, 1, out)
        self.assertIn(A[:12], out)

    def test_the_docs_role_judges_from_its_own_last_green_docs_run(self) -> None:
        # Review of #72548: a push run green through the live skip must not move the docs projects' baseline.
        api = live_api(production(A), {f"{SEED}...{BASE}": "ahead"}, [A, B])
        api.routes["actions/workflows/docs-channels.yml/runs\\?branch=main&event=push&status=success"] = {
            "workflow_runs": [{"head_sha": BASE}]}
        api.routes["actions/workflows/classic-deploy-guard.yml/runs"] = {"workflow_runs": [{"head_sha": A}]}
        code, out = self.run_live(api, env={}, extra=("--baseline-workflow", "docs-channels.yml"))
        self.assertEqual(code, 1, out)
        self.assertFalse([url for _m, url in api.calls if "classic-deploy-guard.yml/runs" in url])

    def test_a_docs_run_older_than_the_seed_is_not_a_baseline(self) -> None:
        api = live_api(production(A), {f"{SEED}...{BASE}": "behind"}, [A, B])
        api.routes["actions/workflows/docs-channels.yml/runs\\?branch=main&event=push&status=success"] = {
            "workflow_runs": [{"head_sha": BASE}]}
        api.routes[rf"compare/{SEED}\.\.\.{B}\?per_page=100"] = {
            "status": "ahead", "total_commits": 2, "commits": [{"sha": A}, {"sha": B}]}
        code, out = self.run_live(api, env={}, extra=("--baseline-workflow", "docs-channels.yml"))
        self.assertIn(f"compare/{SEED}...{B}?per_page=100", " ".join(url for _m, url in api.calls), out)
        self.assertEqual(code, 1, out)  # A (a non-teammate API change since the seed) is refused

    def test_the_check_step_names_the_docs_baseline_for_the_docs_role(self) -> None:
        text = WORKFLOW.read_text()
        check = text[text.index("Judge the commits"):text.index("Cancel the refused")]
        self.assertIn("inputs.role == 'docs' && 'docs-channels.yml' || 'classic-deploy-guard.yml'", check)
        self.assertIn('--baseline-workflow "$BASELINE_WORKFLOW"', check)

    def test_the_live_read_does_not_wait_out_a_rate_limit(self) -> None:
        url = "https://api.vercel.com/v13/deployments/cmux.com"
        limited = urllib.error.HTTPError(url, 429, "Too Many Requests", {"retry-after": "60"}, io.BytesIO(b"{}"))
        with unittest.mock.patch.object(guard.urllib.request, "urlopen", side_effect=limited):
            with self.assertRaisesRegex(guard.Unreadable, "rate limited for 60 s"):
                guard.live_production_sha(CFG, "t", "team_x")

    def test_a_dirty_cli_deploy_is_not_a_baseline(self) -> None:
        # Review of #72548: a hand deploy from an edited tree does not serve the commit it names.
        for key in ("gitDirty", "githubCommitDirty"):
            live = production(A)
            live["meta"][key] = "1"
            api = live_api(live, {f"{BASE}...{A}": "ahead", f"{A}...{B}": "ahead"}, [A, B])
            self.assertEqual(self.run_live(api)[0], 1, key)


class CancelTests(unittest.TestCase):
    def run_cancel(self, lists: list[list[dict]], wait: float = 60) -> tuple[int, list[str], FakeApi]:
        answers = iter(lists)
        last = {"deployments": []}

        def listing(_url: str) -> dict:
            nonlocal last
            last = {"deployments": next(answers, last["deployments"])}
            return last

        api = FakeApi({r"/v6/deployments": listing})
        now = [0.0]
        code, lines = guard.cancel_deploy(CFG, SHA, "t", "team", wait, step_s=15, request=api,
                                          sleep=lambda s: now.__setitem__(0, now[0] + s), clock=lambda: now[0])
        return code, lines, api

    @staticmethod
    def dep(state: str, sha: str = SHA, uid: str = "dpl_1") -> dict:
        return {"uid": uid, "url": "cmux-x.vercel.app", "state": state, "meta": {"githubCommitSha": sha}}

    def test_a_building_deployment_is_cancelled(self) -> None:
        code, lines, api = self.run_cancel([[], [self.dep("BUILDING"), self.dep("BUILDING", sha="f" * 40, uid="o")]])
        self.assertEqual(code, 0)
        patched = [url for method, url in api.calls if method == "PATCH"]
        self.assertEqual(len(patched), 1)
        self.assertIn("/v12/deployments/dpl_1/cancel", patched[0])
        self.assertIn("Cancelled", lines[0])

    def test_a_cli_deployment_of_the_refused_commit_is_cancelled(self) -> None:
        # A `vercel deploy --prod` names its commit only as meta.gitCommitSha.
        cli = self.dep("BUILDING")
        cli["meta"] = {"gitCommitSha": SHA}
        code, lines, api = self.run_cancel([[cli]])
        self.assertEqual(code, 0, lines)
        self.assertEqual(len([url for method, url in api.calls if method == "PATCH"]), 1)

    def test_a_live_deployment_is_an_error(self) -> None:
        code, lines, api = self.run_cancel([[self.dep("READY")]])
        self.assertEqual(code, 1)
        self.assertIn("roll it back", lines[-1])
        self.assertFalse([c for c in api.calls if c[0] == "PATCH"])

    def test_no_deployment_waits_then_gives_up(self) -> None:
        code, lines, api = self.run_cancel([], wait=60)
        self.assertEqual(code, 0)
        self.assertIn("No Vercel production deployment", lines[-1])
        self.assertEqual(len(api.calls), 5)  # at 0, 15, 30, 45 and 60 s

    def test_an_already_cancelled_deployment_needs_nothing(self) -> None:
        code, lines, _ = self.run_cancel([[self.dep("CANCELED")]])
        self.assertEqual(code, 0)
        self.assertIn("already stopped", lines[-1])


class EnsureDeployTests(unittest.TestCase):
    """Vercel's Git integration made no deployment at all for most main pushes from 2026-11-22 (#50837, #72717):
    after the guard approves a push, the push run makes sure Vercel builds it."""
    OLD, NEW = "f" * 40, "c" * 40  # OLD precedes SHA, SHA precedes NEW

    def run_ensure(self, lists: list[list[dict]], live: object = None, wait: float = 60,
                   count_cancelled: bool = True, covering: str | None = None) -> tuple[int, list[str], FakeApi]:
        answers = iter(lists)
        last = {"deployments": []}

        def listing(_url: str) -> dict:
            nonlocal last
            last = {"deployments": next(answers, last["deployments"])}
            return last

        order = [self.OLD, SHA, self.NEW]
        api = FakeApi({r"/v6/deployments": listing})
        now = [0.0]
        def serving() -> str | None:
            if isinstance(live, Exception):
                raise live
            return live if live is not None else self.OLD

        code, lines = guard.ensure_deploy(
            CFG, SHA, "t", "team", 1144115288, serving, lambda a, b: order.index(a) < order.index(b), wait,
            lambda: covering, count_cancelled=count_cancelled, step_s=15,
            request=api, sleep=lambda s: now.__setitem__(0, now[0] + s), clock=lambda: now[0])
        return code, lines, api

    @staticmethod
    def posts(api: FakeApi) -> list[str]:
        return [url for method, url in api.calls if method == "POST"]

    def test_vercel_s_own_deployment_is_left_alone(self) -> None:
        code, lines, api = self.run_ensure([[], [CancelTests.dep("BUILDING")]])
        self.assertEqual(code, 0, lines)
        self.assertFalse(self.posts(api))
        self.assertIn("dpl_1", lines[-1])

    def test_an_ignore_step_skip_counts_but_not_on_a_re_run(self) -> None:
        code, lines, api = self.run_ensure([[CancelTests.dep("CANCELED")]])
        self.assertFalse(self.posts(api), lines)
        # A re-run: the CANCELED one may be the guard's own cancel of a run approved since.
        code, lines, api = self.run_ensure([[CancelTests.dep("CANCELED")]], count_cancelled=False)
        self.assertEqual(len(self.posts(api)), 1, lines)

    def test_a_failed_build_is_a_warning(self) -> None:
        code, lines, api = self.run_ensure([[CancelTests.dep("ERROR")]])
        self.assertEqual(code, 0)
        self.assertFalse(self.posts(api))
        self.assertIn("::warning::", lines[-1])

    def test_no_deployment_creates_one_from_git(self) -> None:
        code, lines, api = self.run_ensure([[CancelTests.dep("READY", sha=self.OLD, uid="older")]], wait=60)
        self.assertEqual(code, 0, lines)
        posts = self.posts(api)
        self.assertEqual(len(posts), 1)
        self.assertIn("/v13/deployments", posts[0])
        self.assertIn("teamId=team", posts[0])
        self.assertEqual(api.bodies, [{"name": "cmux", "project": "cmux", "target": "production",
                                       "gitSource": {"type": "github", "repoId": 1144115288, "ref": "main",
                                                     "sha": SHA}}])
        self.assertIn("dpl_new", lines[-1])
        self.assertEqual(len([c for c in api.calls if "/v6/deployments" in c[1]]), 5)  # waited 60 s first

    def test_production_already_serving_it_or_newer_is_never_rolled_back(self) -> None:
        for live in (SHA, self.NEW):
            code, lines, api = self.run_ensure([], live=live)
            self.assertFalse(self.posts(api), (live, lines))
            self.assertIn("already serves", lines[-1])

    def test_a_newer_build_under_way_holds_it(self) -> None:
        code, lines, api = self.run_ensure([[CancelTests.dep("BUILDING", sha=self.NEW, uid="newer")]])
        self.assertFalse(self.posts(api), lines)
        self.assertIn("newer", lines[-1])

    def test_an_unreadable_live_commit_still_deploys(self) -> None:
        # Vercel's own integration builds every push whatever production serves.
        for live in ("", guard.Unreadable("GET /v13/deployments/cmux.com: timed out")):
            code, lines, api = self.run_ensure([], live=live)
            self.assertEqual(len(self.posts(api)), 1, (live, lines))

    def test_a_newer_head_with_its_own_guard_run_covers_it(self) -> None:
        # Two pushes close together: only the newest one's run builds, so builds never finish out of order.
        code, lines, api = self.run_ensure([], covering=self.NEW)
        self.assertFalse(self.posts(api), lines)
        self.assertIn("whose own guard run deploys it", lines[-1])


class EnsureStagingTests(unittest.TestCase):
    """cmux-staging's production target follows main too, and Vercel skipped the same main pushes there (none after
    435d8365): ensure covers every project in deploy_guard.ensure_projects, waiting once."""

    def test_config_lists_both_projects_with_their_production_domains(self) -> None:
        self.assertEqual(CFG["deploy_guard"]["ensure_projects"],
                         [{"project": "cmux", "domain": "cmux.com"},
                          {"project": "cmux-staging", "domain": "cmux-staging.vercel.app"}])

    def test_each_project_gets_its_own_deployment_after_one_wait(self) -> None:
        api = FakeApi({r"/v6/deployments": {"deployments": []}})
        now = [0.0]
        served: list[str] = []

        def serving(project: dict) -> str:
            served.append(project["project"])
            return "f" * 40

        code, lines = guard.ensure_all(
            CFG, SHA, "t", "team", 1144115288, serving, lambda a, b: a == "f" * 40, 60, lambda: None,
            step_s=15, request=api, sleep=lambda s: now.__setitem__(0, now[0] + s), clock=lambda: now[0])
        self.assertEqual(code, 0, lines)
        self.assertEqual([b["name"] for b in api.bodies], ["cmux", "cmux-staging"])
        self.assertEqual(served, ["cmux", "cmux-staging"])
        lists = [url for method, url in api.calls if "/v6/deployments" in url]
        self.assertEqual(len([u for u in lists if "projectId=cmux&" in u]), 5)  # waited 60 s
        self.assertEqual(len([u for u in lists if "projectId=cmux-staging&" in u]), 1)  # no second wait

    def run_all(self, listing: object, count_cancelled: bool = True) -> tuple[FakeApi, list[str], list[int]]:
        api = FakeApi({r"/v6/deployments": listing})
        now = [0.0]
        heads: list[int] = []

        def covering() -> None:
            heads.append(1)

        _, lines = guard.ensure_all(
            CFG, SHA, "t", "team", 1144115288, lambda _t: "f" * 40, lambda a, b: a == "f" * 40, 60, covering,
            count_cancelled=count_cancelled, step_s=15, request=api,
            sleep=lambda s: now.__setitem__(0, now[0] + s), clock=lambda: now[0])
        return api, lines, heads

    def test_staging_gets_what_is_left_of_one_wait(self) -> None:
        # Vercel listed cmux's own deployment at once, staging's 30 s later: no second build of staging.
        polls = {"cmux-staging": 0}

        def listing(url: str) -> dict:
            if "projectId=cmux&" in url:
                return {"deployments": [CancelTests.dep("BUILDING")]}
            polls["cmux-staging"] += 1
            return {"deployments": [CancelTests.dep("BUILDING")] if polls["cmux-staging"] > 2 else []}

        api, lines, heads = self.run_all(listing)
        self.assertFalse([c for c in api.calls if c[0] == "POST"], lines)
        self.assertEqual(polls["cmux-staging"], 3)

    def test_the_head_is_read_once_and_a_re_run_ignores_cancels_only_in_cmux(self) -> None:
        api, lines, heads = self.run_all({"deployments": [CancelTests.dep("CANCELED")]}, count_cancelled=False)
        self.assertEqual([b["name"] for b in api.bodies], ["cmux"], lines)  # staging's CANCELED is its ignore step
        self.assertEqual(len(heads), 1)

    def test_the_staging_live_commit_is_read_from_its_own_domain(self) -> None:
        live = {"target": "production", "name": "cmux-staging", "readyState": "READY",
                "meta": {"githubCommitSha": SHA}}
        api = FakeApi({r"/v13/deployments/cmux-staging\.vercel\.app": live})
        staging = CFG["deploy_guard"]["ensure_projects"][1]
        self.assertEqual(guard.live_production_sha(CFG, "t", "team", request=api, target=staging), SHA)
        live["name"] = "cmux"
        self.assertIsNone(guard.live_production_sha(CFG, "t", "team", request=api, target=staging))


class WiringTests(unittest.TestCase):
    def test_config_names_known_deploys_and_teammates_with_ids(self) -> None:
        g = CFG["deploy_guard"]
        self.assertEqual(g["label"], "classic-migration")
        self.assertTrue(all(isinstance(m["id"], int) and m["login"] for m in g["teammates"]))
        self.assertNotIn("teamleaderleo", {m["login"] for m in g["teammates"]})

    def test_exclude_matches_the_vercel_ignore_script(self) -> None:
        # The ignore script's own exclusions; a checkout without web/ compares against this copy of them.
        skipped = ["tests/", "e2e/", "scripts/", "README.md", "AGENTS.md", "CLAUDE.md"]
        if IGNORE.exists():
            skipped = re.findall(r'":\(exclude\)([^"]+)"', IGNORE.read_text())
        want = sorted("web/" + (s + "**" if s.endswith("/") else s) for s in skipped)
        self.assertEqual(sorted(CFG["deploy_guard"]["exclude"]), want)

    def test_workflow_runs_on_main_pushes_and_cancels_only_there(self) -> None:
        text = WORKFLOW.read_text()
        self.assertRegex(text, r"push:\n\s+branches: \[main\]")
        self.assertIn('- "web/**"', text)
        self.assertIn("classic_deploy_guard.py check", text)
        cancel = text[text.index("Cancel the refused"):]
        self.assertIn("github.event_name == 'push'", cancel)
        self.assertIn("inputs.role != 'docs'", cancel)
        self.assertIn("steps.check.outcome == 'failure'", cancel)
        self.assertIn("actions: read", text)
        self.assertIn("'before' || 'auto'", text)
        self.assertNotIn("pull_request", text.split("jobs:")[0])

    def test_workflow_ensures_the_deploy_only_after_a_passed_push_run(self) -> None:
        text = WORKFLOW.read_text()
        ensure = text[text.index("Make sure Vercel deploys"):text.index("Cancel the refused")]
        self.assertIn("classic_deploy_guard.py ensure", ensure)
        self.assertIn("success()", ensure)
        self.assertIn("github.event_name == 'push'", ensure)
        self.assertIn("inputs.role != 'docs'", ensure)
        self.assertIn("continue-on-error: true", ensure)
        self.assertIn("github.repository_owner == 'manaflow-ai'", ensure)
        self.assertIn("timeout-minutes: 6", ensure)

    def test_docs_deploy_waits_for_the_guard(self) -> None:
        text = DOCS.read_text()
        self.assertIn("uses: ./.github/workflows/classic-deploy-guard.yml", text)
        nightly = text[text.index("  nightly:"):text.index("  release:")]
        self.assertIn("needs: guard", nightly)
        self.assertIn("actions: read", text[text.index("  guard:"):text.index("  nightly:")])


class RateLimitedReads(unittest.TestCase):
    """2026-12-09 00:06Z (runs 48193020068, 48193020161): the App token's hour was spent and both callers refused.
    A spent token moves the read to the next one at once; with all spent the run waits, bounded, then says so."""

    def setUp(self) -> None:
        self.now = [1000.0]
        self.slept: list[float] = []
        self.calls: list[str | None] = []

    def sleep(self, seconds: float) -> None:
        self.slept.append(seconds)
        self.now[0] += seconds

    def github(self, limited: dict, wait_s: float = 600.0, fallback: str | None = "job") -> "guard.GitHub":
        """LIMITED: token -> the clock time its budget is back."""

        def request(url: str, token: str | None, sleep=None, **_kw) -> object:  # noqa: ANN001
            self.calls.append(token)
            back = limited.get(token, 0.0)
            if self.now[0] < back:
                sleep(back - self.now[0])  # _request hands a rate limit to its sleep
            return {"token": token}

        return guard.GitHub("o/r", "app", request, fallback=fallback, wait_s=wait_s, clock=lambda: self.now[0],
                            sleep=self.sleep)

    def test_a_spent_app_token_moves_to_the_job_token_without_waiting(self) -> None:
        gh = self.github({"app": 1000.0 + 3000})
        with contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(gh.get("x"), {"token": "job"})
            self.assertEqual(gh.get("y"), {"token": "job"})  # the spent token is not asked again
        self.assertEqual((self.calls, self.slept), (["app", "job", "job"], []))
        self.assertIn("moving to the next token", out.getvalue())

    def test_every_token_spent_waits_for_the_earliest_reset(self) -> None:
        gh = self.github({"app": 1000.0 + 300, "job": 1000.0 + 120})
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(gh.get("x"), {"token": "job"})
        self.assertEqual(self.slept, [120.0])

    def test_past_the_bound_it_refuses_as_rate_limited(self) -> None:
        gh = self.github({"app": 1000.0 + 3000, "job": 1000.0 + 3000})
        with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(guard.RateLimited) as caught:
            gh.get("actions/workflows/docs-channels.yml/runs?branch=main")
        self.assertEqual(self.slept, [])
        self.assertIn("rate limited on all 2 token(s)", str(caught.exception))
        self.assertIn("600 s wait bound", str(caught.exception))

    def test_the_bound_is_summed_over_the_run(self) -> None:
        gh = self.github({"app": 1000.0 + 400}, wait_s=600, fallback=None)
        with contextlib.redirect_stdout(io.StringIO()):
            gh.get("x")
            gh.spent_until["app"] = self.now[0] + 400  # spent again: 400 more would pass 600 in all
            with self.assertRaises(guard.RateLimited):
                gh.get("y")
        self.assertEqual(self.slept, [400.0])

    def test_a_no_wait_read_never_waits(self) -> None:
        gh = self.github({"app": 1000.0 + 30, "job": 1000.0 + 30})
        with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(guard.RateLimited, "does not wait"):
            gh.get("x", sleep=guard._no_wait)
        self.assertEqual(self.slept, [])

    def test_check_says_rate_limited_and_passes_both_tokens(self) -> None:
        seen: list[tuple] = []

        class Spent(guard.GitHub):
            def __init__(self, repo, token, request=None, fallback=None, wait_s=0.0, **kw):  # noqa: ANN001
                seen.append((token, fallback, wait_s))
                super().__init__(repo, token, request, fallback=fallback, wait_s=wait_s, **kw)

            def get(self, path, sleep=None):  # noqa: ANN001
                raise guard.RateLimited("GET x: rate limited on all 2 token(s)", 900)

        env = {"GH_TOKEN": "app", "GH_FALLBACK_TOKEN": "job"}
        with unittest.mock.patch.object(guard, "GitHub", Spent), unittest.mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            code = guard.main(["check", "--repo", "o/r", "--before", "a" * 40, "--after", "b" * 40,
                               "--rate-limit-wait", "240"])
        self.assertEqual(code, 1)
        self.assertEqual(seen, [("app", "job", 240.0)])
        self.assertIn("GitHub rate limited the reads", out.getvalue())

    def test_the_workflow_spreads_the_read_token_and_falls_back_to_the_job_token(self) -> None:
        text = WORKFLOW.read_text()
        self.assertIn("uses: ./.github/actions/app-token-spread", text)
        self.assertIn("            .github/actions/app-token-spread\n", text)  # in the sparse checkout
        check = text[text.index("Judge the commits"):text.index("Make sure Vercel deploys")]
        self.assertIn("GH_FALLBACK_TOKEN: ${{ github" + ".token }}", check)
        self.assertIn('--rate-limit-wait "$RATE_LIMIT_WAIT"', check)
        docs = DOCS.read_text()
        guard_job = docs[docs.index("  guard:"):docs.index("  nightly:")]
        for name in ("CMUX_BOT_APP_KEY", "GLAEDA_ROUTE_APP_KEY", "CI_POOL_TOKEN_1", "CI_POOL_TOKEN_2"):
            self.assertIn(f"{name}: ${{{{ secrets.{name} }}}}", guard_job)
            self.assertIn(f"      {name}:\n", text)


class RequestErrors(unittest.TestCase):
    """_request says what GitHub answered with an HTTP error, and waits out a short rate-limit reset."""

    def answer(self, answers: list[object]) -> tuple[object, list[float]]:
        import email.message
        import urllib.error
        import urllib.request

        slept: list[float] = []

        def fake_urlopen(request, timeout=0):  # noqa: ANN001
            got = answers.pop(0)
            if isinstance(got, tuple):
                code, headers, body = got
                msg = email.message.Message()
                for k, v in headers.items():
                    msg[k] = v
                raise urllib.error.HTTPError(request.full_url, code, "Forbidden", msg, io.BytesIO(body))
            return contextlib.nullcontext(io.BytesIO(json.dumps(got).encode()))

        original = urllib.request.urlopen
        urllib.request.urlopen = fake_urlopen
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                return guard._request("https://api.github.com/repos/o/r/x", "t", sleep=slept.append), slept
        finally:
            urllib.request.urlopen = original

    def test_a_403_says_what_github_answered(self) -> None:
        body = json.dumps({"message": "Resource not accessible by integration"}).encode()
        with self.assertRaises(guard.Unreadable) as caught:
            self.answer([(403, {"x-ratelimit-remaining": "812", "x-ratelimit-resource": "core"}, body)])
        self.assertIn("Resource not accessible by integration", str(caught.exception))
        self.assertIn("x-ratelimit-remaining 812", str(caught.exception))

    def test_a_short_rate_limit_is_waited_out(self) -> None:
        body = json.dumps({"message": "API rate limit exceeded for installation"}).encode()
        got, slept = self.answer([(403, {"retry-after": "30", "x-ratelimit-remaining": "0"}, body), {"ok": 1}])
        self.assertEqual(got, {"ok": 1})
        self.assertEqual(slept, [30.0])

    def test_a_long_rate_limit_still_refuses_and_says_so(self) -> None:
        import time

        body = json.dumps({"message": "API rate limit exceeded for installation"}).encode()
        reset = str(int(time.time()) + 1800)
        with self.assertRaises(guard.Unreadable) as caught:
            self.answer([(403, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": reset}, body)])
        self.assertIn("rate limit exceeded", str(caught.exception))

    def test_retry_after_zero_cannot_spin(self) -> None:
        body = json.dumps({"message": "secondary rate limit"}).encode()
        answers = [(429, {"retry-after": "0"}, body)] * 10
        with self.assertRaises(guard.Unreadable):
            self.answer(answers)
        self.assertEqual(len(answers), 10 - 1 - guard.RATE_LIMIT_RETRIES)

    def test_a_rate_limit_named_only_in_the_message_waits_a_minute(self) -> None:
        body = json.dumps({"message": "You have exceeded a secondary rate limit"}).encode()
        got, slept = self.answer([(403, {}, body), {"ok": 2}])
        self.assertEqual((got, slept), ({"ok": 2}, [60.0]))

    def test_a_body_that_is_not_json_is_shown_raw(self) -> None:
        with self.assertRaises(guard.Unreadable) as caught:
            self.answer([(403, {}, b"<html>denied</html>")])
        self.assertIn("<html>denied</html>", str(caught.exception))


if __name__ == "__main__":
    unittest.main()
