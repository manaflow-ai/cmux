#!/usr/bin/env python3
"""A superseded cmux-tui artifacts push skips its builds and daemon tests.

On 2026-10-14 the owned Macs' side lane had ~285 queued jobs and 37% of the
queued cmux-tui artifacts runs were superseded: 61 cmux-tui-pin-* merge trees
of pull requests that had moved on, and 24 lane-branch pushes whose branch had
moved. They were cancelled by hand. The workflow group keeps them: a queued
run is already admitted, and GitHub replaces only a pending one.

This runs the workflow's own steps against a fake GitHub API and real commits:
tree-preflight's superseded check and the daemon-test job's re-check, then
tree-preflight's daemon policy and inspect steps with the verdict, and checks
the jobs that consume it. main, feat-cmux-next and next-batch/* runs, pull
request runs and dispatches are never superseded.
"""

import datetime
import http.server
import json
import os
import stat
import subprocess
import sys
import tempfile
import threading

import yaml
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKFLOW = os.path.join(ROOT, ".github", "workflows", "cmux-tui-artifacts.yml")
REPO = "manaflow-ai/cmux"
KEY = "c" * 40
FAILURES = []


def _check(ok, message):
    print(("ok: " if ok else "FAIL: ") + message)
    if not ok:
        FAILURES.append(message)


def jobs():
    with open(WORKFLOW, encoding="utf-8") as handle:
        return yaml.safe_load(handle)["jobs"]


def step(job, step_id):
    found = [s for s in jobs()[job]["steps"] if s.get("id") == step_id]
    if len(found) != 1:
        raise SystemExit(f"FAIL: {job} has no step with id {step_id}")
    return found[0]


class FakeApi:
    """Serves ROUTES (path without query -> (status, body)) and logs requests."""

    def __init__(self):
        self.routes = {}
        self.requests = []
        api = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                api.requests.append(self.path)
                status, body = api.routes.get(self.path.split("?")[0], (404, {"message": "Not Found"}))
                data = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def reset(self, routes):
        self.routes = {f"/repos/{REPO}/{path}": value for path, value in routes.items()}
        self.requests = []


def git(repo, *args, env=None):
    base = ["git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com"]
    return subprocess.run(base + list(args), check=True, capture_output=True, text=True, env=env).stdout.strip()


def make_commits(repo):
    subprocess.run(["git", "init", "-q", repo], check=True)
    git(repo, "commit", "-q", "--allow-empty", "-m", "base")
    base = git(repo, "rev-parse", "HEAD")
    git(repo, "commit", "-q", "--allow-empty", "-m", "lane head")
    head = git(repo, "rev-parse", "HEAD")
    tree = git(repo, "rev-parse", "HEAD^{tree}")
    merge = git(repo, "commit-tree", tree, "-p", base, "-p", head, "-m", f"Merge {head} into {base}")
    other = git(repo, "commit-tree", tree, "-p", base, "-p", head, "-m", "next-batch: stack 3 PRs")
    os.symlink(os.path.join(ROOT, "scripts"), os.path.join(repo, "scripts"))
    return base, head, merge, other


def run_check(api, repo, script, event, ref, sha, extra=None):
    output = os.path.join(repo, "github-output")
    open(output, "w").close()
    env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "HOME": repo, "GITHUB_OUTPUT": output,
           "GITHUB_API_URL": api.url, "GITHUB_REPOSITORY": REPO, "GH_TOKEN": "x",
           "EVENT_NAME": event, "REF": ref, "SHA": sha, "KEY": "", "RUN_ID": "100", "RUN_ATTEMPT": "1"})
    env.update(extra or {})
    result = subprocess.run(["bash", "-e", "-c", script], cwd=repo, env=env, capture_output=True, text=True, timeout=60)
    values = dict(line.split("=", 1) for line in open(output).read().splitlines() if "=" in line)
    if result.returncode != 0:
        return f"exit {result.returncode}: {result.stderr.strip()[-300:]}"
    return values.get("stale")


def commit(sha, parents, message):
    """GET commits/<sha>: the pin check reads parents and subject from here."""
    return (200, {"sha": sha, "parents": [{"sha": p} for p in parents], "commit": {"message": message}})


def shallow_clone(source, branch, into):
    """A depth-1 checkout of BRANCH, as actions/checkout leaves it: no parents."""
    subprocess.run(["git", "clone", "-q", "--depth", "1", "--branch", branch, f"file://{source}", into],
                   check=True, capture_output=True)
    os.symlink(os.path.join(ROOT, "scripts"), os.path.join(into, "scripts"))
    return into


def pull(number, head, state="open", repo=REPO, merged=False, base="feat-cmux-next"):
    return {"number": number, "state": state, "head": {"sha": head, "repo": {"full_name": repo}},
            "base": {"ref": base}, "merged_at": "2026-10-21T18:00:00Z" if merged else None}


def check_verdicts():
    preflight_step = step("tree-preflight", "stale")
    daemon_step = step("cmux-next-daemon-tests", "current")
    api = FakeApi()
    with tempfile.TemporaryDirectory() as repo:
        base, head, merge, other = make_commits(repo)
        newer = "d" * 40
        # An integration branch keeps the plain moved-branch rule (TRUNK_PREFIXES).
        lane = "refs/heads/feat-cmux-next-some-lane"
        pin = f"refs/heads/cmux-tui-pin-{merge[:12]}"
        ref_path = "git/ref/heads/feat-cmux-next-some-lane"
        pulls_path = f"commits/{head}/pulls"
        deferred_path = "actions/artifacts"
        merge_path = f"commits/{merge}"
        merge_commit = {merge_path: commit(merge, [base, head], f"Merge {head} into {base}")}
        dispatch_path = "actions/workflows/cmux-next.yml/runs"
        no_dispatch = (200, {"total_count": 0, "workflow_runs": []})
        script = preflight_step["run"]
        cases = [
            ("a lane push whose branch moved is superseded", "push", lane, head,
             {ref_path: (200, {"object": {"sha": newer}})}, "true"),
            ("a lane push that is still the branch head runs", "push", lane, head,
             {ref_path: (200, {"object": {"sha": head}})}, "false"),
            ("a lane push of a deleted branch runs (fail open)", "push", lane, head, {}, "false"),
            ("a lane push runs when the API fails", "push", lane, head,
             {ref_path: (500, {"message": "boom"})}, "false"),
            ("a pin whose pull request has a newer head is superseded", "push", pin, merge,
             dict(merge_commit, **{pulls_path: (200, [pull(7, newer)])}), "true"),
            ("a pin of the pull request's current head runs", "push", pin, merge,
             dict(merge_commit, **{pulls_path: (200, [pull(7, head)])}), "false"),
            # Once the pull request merged, feat-cmux-next's push of it tests its own tree (2026-10-21: pin
            # daemon tests of merged pull requests held the side lane for hours).
            ("a pin of a merged pull request's final head is superseded", "push", pin, merge,
             dict(merge_commit, **{pulls_path: (200, [pull(7, head, state="closed", merged=True)])}), "true"),
            ("a pin of a pull request merged into another branch runs", "push", pin, merge,
             dict(merge_commit, **{pulls_path: (200, [pull(7, head, state="closed", merged=True, base="some-lane")])}),
             "false"),
            ("a pin of a merged fork pull request runs", "push", pin, merge,
             dict(merge_commit, **{pulls_path: (200, [pull(7, head, state="closed", merged=True, repo="someone/cmux")])}),
             "false"),
            ("a pin of a pull request closed without merging runs", "push", pin, merge,
             dict(merge_commit, **{pulls_path: (200, [pull(7, head, state="closed")])}), "false"),
            ("a pin whose head is still open in another pull request runs", "push", pin, merge,
             dict(merge_commit, **{pulls_path: (200, [pull(7, head, state="closed", merged=True), pull(8, head)])}),
             "false"),
            ("a pin of a commit no pull request has runs", "push", pin, merge,
             dict(merge_commit, **{pulls_path: (200, [])}), "false"),
            ("a pin of a non-merge commit (pin-cmux-tui.sh) runs", "push", f"refs/heads/cmux-tui-pin-{head[:12]}", head,
             {f"commits/{head}": commit(head, [base], "lane head"), pulls_path: (200, [pull(7, newer)])}, "false"),
            ("a pin of a merge that is not GitHub's pull request merge (next_batch.py) runs", "push",
             f"refs/heads/cmux-tui-pin-{other[:12]}", other,
             {f"commits/{other}": commit(other, [base, head], "next-batch: stack 3 PRs"),
              pulls_path: (200, [pull(7, newer)])}, "false"),
            ("a pin runs when the API fails", "push", pin, merge, dict(merge_commit, **{pulls_path: (502, {})}), "false"),
            ("a pin runs when its commit lookup fails", "push", pin, merge,
             {merge_path: (502, {}), pulls_path: (200, [pull(7, newer)])}, "false"),
            # 2026-11-20 (ask-f0b851df7a): tree-preflight builds only the feat-cmux-next tip; the newer push's
            # run publishes it, and a re-run (cmux-tui-tree-request.yml) builds any one commit on demand.
            ("a feat-cmux-next push that is no longer the tip still builds (a landed push keeps publishing)", "push",
             "refs/heads/feat-cmux-next",
             head, {"git/ref/heads/feat-cmux-next": (200, {"object": {"sha": newer}})}, "false"),
            ("a feat-cmux-next push at the tip builds", "push", "refs/heads/feat-cmux-next", head,
             {"git/ref/heads/feat-cmux-next": (200, {"object": {"sha": head}})}, "false"),
            ("a feat-cmux-next push builds when its head cannot be read", "push", "refs/heads/feat-cmux-next", head,
             {"git/ref/heads/feat-cmux-next": (502, {})}, "false"),
            ("a main push is never superseded here", "push", "refs/heads/main", head,
             {"git/ref/heads/main": (200, {"object": {"sha": newer}})}, "false"),
            ("a next-batch push is never superseded here", "push", "refs/heads/next-batch/abc", head,
             {"git/ref/heads/next-batch/abc": (200, {"object": {"sha": newer}})}, "false"),
            ("a dispatch is never superseded", "workflow_dispatch", lane, head,
             {ref_path: (200, {"object": {"sha": newer}})}, "false"),
            ("a pull request run is never superseded here", "pull_request_target", lane, head,
             {ref_path: (200, {"object": {"sha": newer}})}, "false"),
            # cp/, lane/ and perf/ agent branches publish only a head an open pull request has (2026-10-26).
            ("a lane/ head no open pull request has is superseded", "push", "refs/heads/lane/x", head,
             {pulls_path: (200, []), dispatch_path: no_dispatch,
              "git/ref/heads/lane/x": (200, {"object": {"sha": head}})}, "true"),
            ("a cp/ head whose only pull request closed is superseded", "push", "refs/heads/cp/x", head,
             {pulls_path: (200, [pull(7, head, state="closed")]), dispatch_path: no_dispatch,
              "git/ref/heads/cp/x": (200, {"object": {"sha": head}})}, "true"),
            ("a perf/ head of a fork's pull request is superseded", "push", "refs/heads/perf/x", head,
             {pulls_path: (200, [pull(7, head, repo="someone/cmux")]), dispatch_path: no_dispatch,
              "git/ref/heads/perf/x": (200, {"object": {"sha": head}})}, "true"),
            # A cmux-next dispatch on the branch (#22303) probes this exact tree with no base fallback.
            ("a lane/ head a cmux-next dispatch asked for runs", "push", "refs/heads/lane/x", head,
             {pulls_path: (200, []), dispatch_path: (200, {"total_count": 1, "workflow_runs": [{"id": 9}]}),
              "git/ref/heads/lane/x": (200, {"object": {"sha": head}})}, "false"),
            ("a lane/ push runs when the dispatch lookup fails", "push", "refs/heads/lane/x", head,
             {pulls_path: (200, []), dispatch_path: (502, {})}, "false"),
            ("a lane/ head an open pull request has runs", "push", "refs/heads/lane/x", head,
             {pulls_path: (200, [pull(7, head)]), "git/ref/heads/lane/x": (200, {"object": {"sha": head}})}, "false"),
            ("a lane/ head of an open pull request is still superseded once the branch moved", "push",
             "refs/heads/lane/x", head,
             {pulls_path: (200, [pull(7, head)]), "git/ref/heads/lane/x": (200, {"object": {"sha": newer}})}, "true"),
            ("a lane/ push runs when the pull request lookup fails", "push", "refs/heads/lane/x", head,
             {pulls_path: (502, {})}, "false"),
            ("an integration branch keeps the moved-branch rule", "push", lane, head,
             {pulls_path: (200, []), ref_path: (200, {"object": {"sha": head}})}, "false"),
            # 2026-11-04: every non-trunk branch publishes only a head an open pull request has, not only
            # cp/, lane/ and perf/ (fix/, rust-migration/, test/ ... built 85% of the branch minutes on 11-02).
            ("a fix/ head no open pull request has is superseded", "push", "refs/heads/fix/x", head,
             {pulls_path: (200, []), dispatch_path: no_dispatch,
              "git/ref/heads/fix/x": (200, {"object": {"sha": head}})}, "true"),
            ("a codex/ head no open pull request has is superseded", "push", "refs/heads/codex/some-lane", head,
             {pulls_path: (200, []), dispatch_path: no_dispatch,
              "git/ref/heads/codex/some-lane": (200, {"object": {"sha": head}})}, "true"),
            ("a bare branch head no open pull request has is superseded", "push", "refs/heads/some-lane", head,
             {pulls_path: (200, []), dispatch_path: no_dispatch,
              "git/ref/heads/some-lane": (200, {"object": {"sha": head}})}, "true"),
            ("a rust-migration/ head an open pull request has runs", "push", "refs/heads/rust-migration/x", head,
             {pulls_path: (200, [pull(7, head)]), "git/ref/heads/rust-migration/x": (200, {"object": {"sha": head}})},
             "false"),
            ("a nightly-next push keeps the moved-branch rule", "push", "refs/heads/nightly-next", head,
             {pulls_path: (200, []), dispatch_path: no_dispatch,
              "git/ref/heads/nightly-next": (200, {"object": {"sha": head}})}, "false"),
            ("a release-next push keeps the moved-branch rule", "push", "refs/heads/release-next", head,
             {pulls_path: (200, []), dispatch_path: no_dispatch,
              "git/ref/heads/release-next": (200, {"object": {"sha": head}})}, "false"),
        ]
        for why, event, ref, sha, routes, want in cases:
            api.reset(routes)
            got = run_check(api, repo, script, event, ref, sha)
            _check(got == want, f"tree-preflight: {why} ({got!r}, want {want!r})")
            if ref == "refs/heads/main" or event != "push":
                _check(api.requests == [], f"tree-preflight: {why} without asking the API ({api.requests})")

        # A re-run of a feat-cmux-next push is a request for that commit's tree (cmux-tui-tree-request.yml
        # re-runs the commit's own run): it builds even though the branch moved.
        api.reset({"git/ref/heads/feat-cmux-next": (200, {"object": {"sha": newer}})})
        got = run_check(api, repo, script, "push", "refs/heads/feat-cmux-next", head, {"RUN_ATTEMPT": "2"})
        _check(got == "false", f"tree-preflight: a re-run of a moved feat-cmux-next push builds ({got!r}, want 'false')")
        _check(api.requests == [], f"tree-preflight: a feat-cmux-next re-run asks the API nothing ({api.requests})")
        # A coalescing window's one build (base-coalesce.yml's base output is set) builds even once the tip
        # moved: the window's later pushes are coalesced and build nothing (2026-11-23 05:48-07:50Z).
        for base_out in (newer, "unknown"):
            api.reset({"git/ref/heads/feat-cmux-next": (200, {"object": {"sha": newer}})})
            got = run_check(api, repo, script, "push", "refs/heads/feat-cmux-next", head, {"COALESCE_BASE": base_out})
            _check(got == "false", f"tree-preflight: a coalesce window's build of a moved feat-cmux-next push builds "
                   f"(base {base_out!r}: {got!r}, want 'false')")
        # A window's one build skips when a feat-cmux-next dispatch (request-nightly-next.sh's backfill) started
        # within CMUX_TUI_WINDOW_DISPATCH_GAP_MIN and has not failed: that run builds the tip (2026-11-30: 3 of 7
        # window builds rebuilt it 3-27 min later). An old, failed or cancelled dispatch, gap 0 and a failed
        # lookup keep the build.
        runs_path = "actions/workflows/cmux-tui-artifacts.yml/runs"

        def dispatch_run(minutes_ago, status="in_progress", conclusion=None):
            created = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=minutes_ago)
            return (200, {"workflow_runs": [{"id": 7, "head_sha": newer, "status": status, "conclusion": conclusion,
                                             "created_at": created.strftime("%Y-%m-%dT%H:%M:%SZ")}]})

        gap_cases = [
            ("an in-flight dispatch 24 min old supersedes", dispatch_run(24), "40", "false"),
            ("a successful dispatch 27 min old supersedes", dispatch_run(27, "completed", "success"), "40", "false"),
            ("a dispatch 55 min old keeps", dispatch_run(55), "40", "false"),
            ("a failed dispatch keeps", dispatch_run(10, "completed", "failure"), "40", "false"),
            ("a cancelled dispatch keeps", dispatch_run(10, "completed", "cancelled"), "40", "false"),
            ("no dispatch keeps", (200, {"workflow_runs": []}), "40", "false"),
            ("a failed lookup keeps", (500, {"message": "boom"}), "40", "false"),
            ("a rate-limited lookup keeps", (403, {"message": "rate limited"}), "40", "false"),
            ("gap 0 keeps without a lookup", dispatch_run(5), "0", "false"),
        ]
        for why, runs, gap, want in gap_cases:
            api.reset({runs_path: runs, "git/ref/heads/feat-cmux-next": (200, {"object": {"sha": newer}})})
            got = run_check(api, repo, script, "push", "refs/heads/feat-cmux-next", head,
                            {"COALESCE_BASE": newer, "CMUX_TUI_WINDOW_DISPATCH_GAP_MIN": gap})
            _check(got == want, f"tree-preflight: window build, {why} ({got!r}, want {want!r})")
            if gap == "0":
                _check(api.requests == [], f"tree-preflight: gap 0 asks the API nothing ({api.requests})")
        # A re-run (a requested build of this commit) never asks.
        api.reset({runs_path: dispatch_run(5)})
        got = run_check(api, repo, script, "push", "refs/heads/feat-cmux-next", head,
                        {"COALESCE_BASE": newer, "CMUX_TUI_WINDOW_DISPATCH_GAP_MIN": "40", "RUN_ATTEMPT": "2"})
        _check(got == "false" and api.requests == [],
               f"tree-preflight: a re-run of a window build is kept without the dispatch lookup ({got!r})")
        api.reset({"git/ref/heads/feat-cmux-next": (200, {"object": {"sha": newer}})})
        got = run_check(api, repo, script, "push", "refs/heads/feat-cmux-next", head, {"COALESCE_BASE": ""})
        _check(got == "false", f"tree-preflight: with coalescing off, a moved feat-cmux-next push still builds ({got!r})")
        # The daemon-test re-check keeps its rule: a feat-cmux-next push is never superseded there.
        api.reset({"git/ref/heads/feat-cmux-next": (200, {"object": {"sha": newer}})})
        got = run_check(api, repo, daemon_step["run"], "push", "refs/heads/feat-cmux-next", head,
                        {"KEY": KEY, "RUN_ID": "100"})
        _check(got == "false", f"daemon tests: a feat-cmux-next push is never superseded there ({got!r})")

        # actions/checkout fetches depth 1 in both jobs, so the pin commit is a
        # shallow boundary and git shows it without parents (run 38608893139
        # kept a superseded pin that way). The verdict must come from the API.
        git(repo, "branch", "pin", merge)
        git(repo, "branch", "batch", other)
        with tempfile.TemporaryDirectory() as tmp:
            shallow = shallow_clone(repo, "pin", os.path.join(tmp, "pin"))
            _check(git(shallow, "log", "-1", "--format=%P", merge) == "",
                   "the shallow checkout shows the pin commit without parents")
            api.reset(dict(merge_commit, **{pulls_path: (200, [pull(7, newer)])}))
            got = run_check(api, shallow, script, "push", pin, merge)
            _check(got == "true", f"tree-preflight: a superseded pin in a depth-1 checkout is superseded ({got!r}, want 'true')")
            api.reset(dict(merge_commit, **{pulls_path: (200, [pull(7, newer)]),
                                            deferred_path: (200, {"artifacts": []})}))
            got = run_check(api, shallow, daemon_step["run"], "push", pin, merge, {"KEY": KEY, "RUN_ID": "100"})
            _check(got == "true", f"daemon tests: a superseded pin in a depth-1 checkout skips ({got!r}, want 'true')")
            batch = shallow_clone(repo, "batch", os.path.join(tmp, "batch"))
            api.reset({f"commits/{other}": commit(other, [base, head], "next-batch: stack 3 PRs"),
                       pulls_path: (200, [pull(7, newer)])})
            got = run_check(api, batch, script, "push", f"refs/heads/cmux-tui-pin-{other[:12]}", other)
            _check(got == "false", f"tree-preflight: a depth-1 pin whose API subject is not a pull request merge runs ({got!r})")

        # The daemon-test job re-checks when it gets a Mac, with the run's key.
        moved = dict(merge_commit, **{pulls_path: (200, [pull(7, newer)])})
        other_run = {"artifacts": [{"expired": False, "workflow_run": {"id": 200}}]}
        own_run = {"artifacts": [{"expired": False, "workflow_run": {"id": 100}}]}
        daemon_cases = [
            ("the daemon tests of a superseded pin skip", dict(moved, **{deferred_path: (200, {"artifacts": []})}), "true"),
            ("the daemon tests run when another run deferred the key to this one",
             dict(moved, **{deferred_path: (200, other_run)}), "false"),
            ("this run's own deferral marker does not keep it", dict(moved, **{deferred_path: (200, own_run)}), "true"),
            ("the daemon tests run when the deferral lookup fails", dict(moved, **{deferred_path: (500, {})}), "false"),
            ("the daemon tests of a current pin run", dict(merge_commit, **{pulls_path: (200, [pull(7, head)])}), "false"),
            ("the daemon tests of a merged pull request's pin skip",
             dict(merge_commit, **{pulls_path: (200, [pull(7, head, state="closed", merged=True)]),
                                   deferred_path: (200, {"artifacts": []})}), "true"),
        ]
        for why, routes, want in daemon_cases:
            api.reset(routes)
            got = run_check(api, repo, daemon_step["run"], "push", pin, merge, {"KEY": KEY, "RUN_ID": "100"})
            _check(got == want, f"daemon tests: {why} ({got!r}, want {want!r})")
        api.reset({ref_path: (200, {"object": {"sha": newer}})})
        got = run_check(api, repo, daemon_step["run"], "pull_request_target", lane, head, {"KEY": KEY})
        _check(got == "false" and api.requests == [], f"daemon tests: a pull request run is never superseded ({got!r})")
        # A lane/ head that asks for the daemon tests keeps its run without a pull request.
        git(repo, "commit", "-q", "--allow-empty", "-m", "opt in\n\nCmux-Daemon-Tests: run")
        opted = git(repo, "rev-parse", "HEAD")
        api.reset({f"commits/{opted}/pulls": (200, []), "git/ref/heads/lane/x": (200, {"object": {"sha": opted}})})
        got = run_check(api, repo, script, "push", "refs/heads/lane/x", opted)
        _check(got == "false", f"tree-preflight: a lane/ head with Cmux-Daemon-Tests: run keeps its run ({got!r})")
        _check(not any("/pulls" in r for r in api.requests),
               f"tree-preflight: an opted-in lane/ head asks no pull request lookup ({api.requests})")

        # With CMUX_TUI_REF_REMOTE (the workflow sets it) a branch head is read
        # over git, never GET git/ref, and a moved branch is superseded before
        # any API lookup.
        for name in ("preflight", "daemon tests"):
            job, step_id = ("tree-preflight", "stale") if name == "preflight" else ("cmux-next-daemon-tests", "current")
            want = "${{ github.server_url }}/${{ github.repository }}.git"
            _check(step(job, step_id).get("env", {}).get("CMUX_TUI_REF_REMOTE") == want,
                   f"{name}: the superseded check reads branch heads over git")
        with tempfile.TemporaryDirectory() as tmp:
            remote = os.path.join(tmp, "remote.git")
            git_fixture_env.init_repo(remote, "--bare")
            git(repo, "push", "-q", remote, f"{head}:refs/heads/lane/moved", f"{head}:refs/heads/lane/current",
                f"{head}:refs/heads/feat-cmux-next-x-current", f"{base}:refs/heads/feat-cmux-next-x-moved",
                f"{head}:refs/heads/fix/current")
            git(remote, "update-ref", "refs/heads/lane/moved", base)
            over_git = {"CMUX_TUI_REF_REMOTE": f"file://{remote}"}
            # Pull request heads are read over git too (refs/pull/N/head), never commits/{sha}/pulls.
            git_cases = [
                ("a moved lane/ branch is superseded with no API call", "refs/heads/lane/moved", {}, "true", [], None),
                # Build on request (#53129): a pull request's head alone builds nothing; a dispatch asked for it runs.
                ("a current lane/ head with a pull request nobody asked about is superseded",
                 "refs/heads/lane/current", {dispatch_path: no_dispatch}, "true", [dispatch_path], head),
                ("a current lane/ head with a pull request a dispatch asked for runs",
                 "refs/heads/lane/current", {dispatch_path: (200, {"total_count": 1, "workflow_runs": [{"id": 1}]})},
                 "false", [dispatch_path], head),
                ("a current lane/ head no pull request has is still superseded", "refs/heads/lane/current",
                 {dispatch_path: no_dispatch}, "true", [dispatch_path], None),
                ("a current lane/ head another pull request's head does not match is superseded",
                 "refs/heads/lane/current", {dispatch_path: no_dispatch}, "true", [dispatch_path], base),
                ("a deleted lane/ branch still asks its dispatches", "refs/heads/lane/gone",
                 {dispatch_path: no_dispatch}, "true", [dispatch_path], None),
                # INTEGRATION-ON-REQUEST: a feat-cmux-next-* head no pull request reads builds nothing (2026-11-29: two of
                # four tree builds in 05:00-06:26Z were such branches with no pull request at all).
                ("an integration branch at a pull request's head runs with no API call",
                 "refs/heads/feat-cmux-next-x-current", {}, "false", [], head),
                ("an integration branch an open pull request is based on runs", "refs/heads/feat-cmux-next-x-current",
                 {"pulls": (200, [pull(8, base, base="feat-cmux-next-x-current")])}, "false", ["pulls"], None),
                ("an integration branch a dispatch asked for runs", "refs/heads/feat-cmux-next-x-current",
                 {"pulls": (200, []), dispatch_path: (200, {"total_count": 1, "workflow_runs": [{"id": 1}]})},
                 "false", ["pulls", "pulls", dispatch_path], None),
                ("an integration branch nobody reads is superseded", "refs/heads/feat-cmux-next-x-current",
                 {"pulls": (200, []), dispatch_path: no_dispatch}, "true", ["pulls", "pulls", dispatch_path], None),
                ("an integration branch whose pull request lookup fails keeps its run",
                 "refs/heads/feat-cmux-next-x-current", {"pulls": (403, {})}, "false", ["pulls"], None),
                ("an integration branch that moved is superseded with no API call", "refs/heads/feat-cmux-next-x-moved", {}, "true", [], None),
                ("a current fix/ head no pull request has is superseded", "refs/heads/fix/current",
                 {dispatch_path: no_dispatch}, "true", [dispatch_path], None),
                ("a deleted integration branch keeps its run", "refs/heads/feat-cmux-next-x-gone", {}, "false", [], None),
            ]
            for why, ref, routes, want, asked, pull_head in git_cases:
                if pull_head:
                    git(remote, "update-ref", "refs/pull/7/head", pull_head)
                else:
                    subprocess.run(["git", "-C", remote, "update-ref", "-d", "refs/pull/7/head"], check=False)
                api.reset(routes)
                # A pull request's head runs only with build on request off (ci-min-per-pr-30 made it the default:
                # CMUX_TUI_BRANCH_ON_REQUEST=1 asks for a dispatch instead).
                env = dict(over_git, CMUX_TUI_BRANCH_ON_REQUEST="0") if pull_head == head and want == "false" else over_git
                got = run_check(api, repo, script, "push", ref, head, env)
                _check(got == want, f"over git: {why} ({got!r}, want {want!r})")
                paths = [r.split("?")[0].removeprefix(f"/repos/{REPO}/") for r in api.requests]
                _check(paths == asked, f"over git: {why} asks exactly {asked} ({paths})")
            # A rate-limited dispatch lookup is not a request: the head builds nothing (11-26: every sampled
            # branch build was this fail-open). CMUX_TUI_ON_REQUEST_LOOKUP_FAIL_OPEN=1 keeps the run as before.
            git(remote, "update-ref", "refs/pull/7/head", head)
            for code in (403, 429):
                api.reset({dispatch_path: (code, {"message": "API rate limit exceeded"})})
                got = run_check(api, repo, script, "push", "refs/heads/lane/current", head, over_git)
                _check(got == "true", f"over git: a {code} dispatch lookup skips an on-request head ({got!r})")
                api.reset({dispatch_path: (code, {"message": "API rate limit exceeded"})})
                got = run_check(api, repo, script, "push", "refs/heads/lane/current", head,
                                dict(over_git, CMUX_TUI_ON_REQUEST_LOOKUP_FAIL_OPEN="1"))
                _check(got == "false", f"over git: the undo keeps the run on a {code} lookup ({got!r})")
            # CMUX_TUI_BRANCH_ON_REQUEST=0 keeps the old open-PR-head rule: that head runs, read over git only.
            git(remote, "update-ref", "refs/pull/7/head", head)
            api.reset({})
            got = run_check(api, repo, script, "push", "refs/heads/lane/current", head,
                            dict(over_git, CMUX_TUI_BRANCH_ON_REQUEST="0"))
            _check(got == "false", f"over git: the old rule runs a current lane/ head with a pull request ({got!r})")
            _check(api.requests == [], f"over git: the old rule asks no API for a pull request's head ({api.requests})")
            # vars.CMUX_TUI_INTEGRATION_ON_REQUEST=0 keeps the plain moved-branch rule for feat-cmux-next-*.
            subprocess.run(["git", "-C", remote, "update-ref", "-d", "refs/pull/7/head"], check=False)
            api.reset({})
            got = run_check(api, repo, script, "push", "refs/heads/feat-cmux-next-x-current", head,
                            dict(over_git, CMUX_TUI_INTEGRATION_ON_REQUEST="0"))
            _check(got == "false" and api.requests == [],
                   f"over git: the undo runs an unread integration head with no API call ({got!r}, {api.requests})")
            for step_job, step_id in (("tree-preflight", "stale"), ("cmux-next-daemon-tests", "current")):
                _check(step(step_job, step_id).get("env", {}).get("CMUX_TUI_INTEGRATION_ON_REQUEST")
                       == "${{ vars.CMUX_TUI_INTEGRATION_ON_REQUEST }}", f"{step_job}: the undo variable reaches the check")
            api.reset({})
            got = run_check(api, repo, script, "push", "refs/heads/feat-cmux-next-x-current", head,
                            {"CMUX_TUI_REF_REMOTE": f"file://{tmp}/missing.git"})
            _check(got == "false", f"over git: an unreadable remote keeps the run ({got!r})")
    api.server.shutdown()


FAKE_CURL = r"""#!/usr/bin/env python3
import sys
url = next(a for a in sys.argv[1:] if a.startswith("http"))
if "/actions/" in url:
    print("{}")
    sys.exit(0)
sys.exit(22)
"""


def check_preflight_consumers():
    # daemon-policy: a superseded push runs no daemon tests, even on a testing ref.
    policy = step("tree-preflight", "daemon-policy")
    _check(str(policy.get("env", {}).get("STALE")) == "${{ steps.stale.outputs.stale }}",
           "daemon-policy reads the superseded verdict")
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["git", "init", "-q", tmp], check=True)
        git(tmp, "commit", "-q", "--allow-empty", "-m", "x\n\nCmux-Daemon-Tests: run")
        for stale, ref, want in (("true", "refs/heads/cmux-tui-pin-0123456789ab", "false"),
                                 ("true", "refs/heads/codex/lane", "false"),
                                 ("false", "refs/heads/cmux-tui-pin-0123456789ab", "true"),
                                 ("false", "refs/heads/codex/lane", "true")):
            output = os.path.join(tmp, "out")
            open(output, "w").close()
            env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "HOME": tmp, "GITHUB_OUTPUT": output,
                   "EVENT_NAME": "push", "REF": ref, "STALE": stale,
                   # The step reads the head message from the event (HEAD_MESSAGE), not `git log`.
                   "HEAD_MESSAGE": "x\n\nCmux-Daemon-Tests: run"})
            subprocess.run(["bash", "-e", "-c", policy["run"]], cwd=tmp, env=env, check=True, capture_output=True, stdin=subprocess.DEVNULL)
            got = dict(l.split("=", 1) for l in open(output).read().splitlines()).get("daemon_tests")
            _check(got == want, f"daemon-policy with stale={stale} on {ref} -> daemon_tests {got!r}, want {want!r}")

    # inspect: a superseded push neither claims its tree key nor builds.
    inspect = step("tree-preflight", "inspect")
    _check(str(inspect.get("env", {}).get("STALE")) == "${{ steps.stale.outputs.stale }}",
           "inspect reads the superseded verdict")
    sha = git(ROOT, "rev-parse", "HEAD")
    for stale in ("true", "false"):
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = os.path.join(tmp, "bin")
            os.makedirs(bin_dir)
            curl = os.path.join(bin_dir, "curl")
            with open(curl, "w") as handle:
                handle.write(FAKE_CURL)
            os.chmod(curl, os.stat(curl).st_mode | stat.S_IXUSR)
            output = os.path.join(tmp, "out")
            open(output, "w").close()
            env = {k: v for k, v in os.environ.items() if not k.startswith("ACTIONS_ID_TOKEN")}
            env.update(PATH=f"{bin_dir}:{os.environ['PATH']}", EVENT_NAME="push", REF="refs/heads/codex/lane",
                       SHA=sha, SOURCE_COMMIT=sha, HEAD_REPOSITORY=REPO, REPOSITORY=REPO,
                       SERVER_URL="https://github.invalid", API_URL="https://api.github.invalid", RUN_ID="5",
                       GITHUB_RUN_ID="5", GH_TOKEN="x", GITHUB_OUTPUT=output, RUNNER_TEMP=tmp, STALE=stale)
            result = subprocess.run(["bash", "-e", "-c", inspect["run"]], cwd=ROOT, env=env,
                                    capture_output=True, text=True, timeout=120)
            out = dict(l.split("=", 1) for l in open(output).read().splitlines() if "=" in l)
            claimed = "tree claim:" in result.stderr or "tree-claim authority" in result.stdout
            want_macos = "false" if stale == "true" else "true"
            _check(result.returncode == 0 and out.get("run_macos") == want_macos,
                   f"inspect with stale={stale}: run_macos {out.get('run_macos')!r}, want {want_macos!r} "
                   f"({result.returncode}, {result.stderr.strip()[-200:]})")
            _check(claimed == (stale != "true"),
                   f"inspect with stale={stale}: {'claims' if claimed else 'does not claim'} the tree key")
            _check(out.get("owner_run_id", "") == "", f"inspect with stale={stale} elects no other owner")


def check_wiring():
    all_jobs = jobs()
    preflight = all_jobs["tree-preflight"]
    names = [s.get("id") for s in preflight["steps"]]
    _check(names.index("stale") < names.index("daemon-policy") < names.index("inspect"),
           "tree-preflight decides superseded before the daemon policy and the claim")
    _check(preflight["permissions"].get("pull-requests") == "read",
           "tree-preflight can read a pin's pull request")
    _check(preflight["outputs"].get("stale") == "${{ steps.stale.outputs.stale }}", "tree-preflight exports stale")
    _check("needs.tree-preflight.outputs.stale != 'true'" in str(all_jobs["tree-owner-wait"].get("if", "")),
           "a superseded push skips tree-owner-wait")
    # A non-trunk run may turn out superseded and then hands nothing off, so the same-commit
    # election makes only a trunk run the owner another run waits for.
    inspect_run = str(step("tree-preflight", "inspect")["run"])
    election = inspect_run[inspect_run.index("same_sha_json="):]
    _check('feat-cmux-next|feat-cmux-next-*|next-batch/*|nightly-next|release-next|cmux-tui-pin-*) ;;' in election
           and "*) continue ;;" in election,
           "the same-commit election elects only a trunk run (a non-trunk run may be superseded)")

    owner_wait = all_jobs["tree-owner-wait"]
    owner_steps = {s.get("id"): s for s in owner_wait["steps"]}
    _check("read-token" in owner_steps, "owner-wait keeps its bounded status read on the routing App")
    expected_token = "${{ steps.read-token.outputs.token || github.token }}"
    _check(owner_steps["wait"]["env"]["GH_TOKEN"] == expected_token,
           "owner-wait falls back to github.token only when the routing token cannot be minted")
    recheck = next(s for s in owner_wait["steps"] if s.get("id") == "recheck")
    _check(recheck["env"]["GH_TOKEN"] == expected_token,
           "owner hand-off recheck stays off the shared workflow-token budget")
    _check((owner_wait.get("environment") or {}).get("name") == "ci-routing-agent",
           "owner-wait's protected routing token stays in its environment")
    # cmux-next-daemon-tests enters next-cache-writer on feat-cmux-next for its R2 cargo cache (#55067); it never
    # enters the routing environment. darwin-fallback-plan enters it only to read the CI pool's keys, which live
    # there (#64913): a job in the environment that reads none of its secrets holds an unused protected token.
    for name in ("darwin-fallback-plan", "cmux-next-daemon-tests"):
        environment = all_jobs[name].get("environment")
        environment = environment.get("name") if isinstance(environment, dict) else environment
        uses_environment = "secrets.CMUX_CI_POOL_KEYS" in str(all_jobs[name].get("steps"))
        _check("ci-routing-agent" not in str(environment or "") or (name != "cmux-next-daemon-tests" and uses_environment),
               f"{name} has no unused routing environment")

    daemon = all_jobs["cmux-next-daemon-tests"]
    steps = daemon["steps"]
    index = next(i for i, s in enumerate(steps) if s.get("id") == "current")
    # The re-check uses the workflow token directly; the routing App is reserved
    # for runner placement and must not spend its Actions quota here.
    # The owned-lane checkout repair (tests/test_ci_owned_route_checkout_repair.py) may sit between them: it is
    # local git only and spends no Actions quota.
    before = [s.get("id") or str(s.get("uses", "")).split("@")[0] for s in steps[:index]
              if s.get("name") != "Repair a reused self-hosted checkout"
              # The host-mirror serve (.github/actions/mirror-checkout) is local git only too.
              and s.get("id") != "mirror-action" and s.get("uses") != "./.github/actions/mirror-checkout"]
    _check(before == ["actions/checkout"], "the daemon tests re-check immediately after checkout")
    current = steps[index]
    _check(str(current.get("if")) == "github.event_name == 'push'", "only push runs re-check")
    for later in steps[index + 1:]:
        if later.get("name") == "Drop the mirror-borrowing git store":
            continue  # always(): it only drops a borrowed .git
        _check("steps.current.outputs.stale != 'true'" in str(later.get("if", "")),
               f"daemon-test step {later.get('name') or later.get('id') or later.get('uses')} is skipped when superseded")
    _check(daemon["permissions"].get("pull-requests") == "read" and daemon["permissions"].get("actions") == "read",
           "the daemon-test job can read pull requests and deferral artifacts")
    _check(daemon["outputs"].get("superseded") == "${{ steps.current.outputs.stale }}",
           "the daemon-test job exports superseded")
    _check(daemon["outputs"].get("key") == "${{ steps.key.outputs.key }}",
           "a skipped key step leaves the key empty, so nothing publishes or marks the tree tested")

    notify = all_jobs["notify-unpublished-tree"]
    report = next(s for s in notify["steps"] if str(s.get("name", "")).startswith("Report the unpublished tree"))
    _check("needs.cmux-next-daemon-tests.outputs.superseded != 'true'" in str(report.get("if", "")),
           "a superseded run does not report its tree as failed to cmux-next")
    hand = next(s for s in notify["steps"] if str(s.get("name", "")).startswith("Hand the key"))
    _check("superseded" not in str(hand.get("if", "")), "a superseded owner still hands its key to a deferred run")


def main():
    check_verdicts()
    check_preflight_consumers()
    check_wiring()
    if FAILURES:
        print(f"{len(FAILURES)} failure(s)")
        sys.exit(1)
    print("PASS: superseded lane and pin pushes skip their builds and daemon tests; promotion refs keep theirs")


if __name__ == "__main__":
    main()
