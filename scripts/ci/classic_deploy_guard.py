#!/usr/bin/env python3
"""Refuse a classic cmux.com deploy from main that nobody approved, before Vercel ships it.

Every push to main that changes a web build input redeploys classic cmux.com and its API: the Vercel Git
integration builds it (web/vercel.json `deploymentEnabled {main: true}`), and docs-channels.yml deploys the docs
projects from the same web/. scripts/ci/classic-auto-deploy.json lists those deploys; its `deploy_guard` section
names what this check reads.

For each commit a push lands on main, this check reads the commit's changed paths and the pull request it came
from. A commit that changes a deployed classic path passes only when that pull request carries the
`classic-migration` label (Leo's approval, the same one classic-frozen-guard accepts) or was opened by a teammate
listed in `deploy_guard.teammates` (classic is their product: Leo, 2026-11-04, "Lawrence/the team should be allowed
to merge wherever"). Anything else is refused: our lanes' pull requests without the label, outside contributors,
bots and direct pushes. Unreadable answers refuse too.

`check` exits 1 on a refusal; .github/workflows/classic-deploy-guard.yml then runs `cancel`, which cancels the
Vercel production deployment of that commit while it is still queued or building, and docs-channels.yml does not
deploy. When `check` passes a push, the workflow runs `ensure`: Vercel's Git integration skipped most main pushes
from 2026-11-22, so with no Vercel production deployment of the push after a few minutes, `ensure` creates it from
Git. The pull request checks (classic-api-guard, classic-frozen-guard) judge a change before merge; this one
judges the commit that is about to ship.

The range is everything since the last deploy this guard passed (this workflow's last green push run), not only
the push: a refused commit stays on main after its deployment is cancelled, so the next push would ship it too.
It stays refused until its pull request gets the label, or until production serves it: a later revert does not
clear it, because a path's name alone cannot show its content is gone (a rename carries it on under another name).
Before the first green run the baseline is `deploy_guard.seed_baseline` (the commit this guard landed in), so
refusals can never move it forward.

A commit production already serves has shipped, so the baseline moves up to the live production deployment's
commit when that commit is on main strictly between the green baseline and the push (2026-12-02, run 46811508130:
refused commits that were already live on cmux.com cancelled every later push, an approved teammate merge
included). The live commit is read from Vercel (`deploy_guard.production_domain`); when it cannot be read, is not
READY, was deployed from an edited tree, belongs to another Vercel project, is not older than the push, or is not
newer than the green baseline, the green baseline stays. Anyone who can set it can deploy production directly, so
trusting it grants nothing new; it also means a hand deploy of a main commit approves every commit up to it (a CLI
deploy names its checkout's commit, prebuilt or not). While the live commit's own push run has not finished (it may
still refuse it), the green baseline stays. Accepted trade-off: a refused commit whose deploy went live before the
cancel step reached it passes the next push unless production is rolled back first (the cancel step's failure says
so).

The docs role (docs-channels.yml) judges from its own last green docs-channels run (`--baseline-workflow`), which a
green push run cannot move, and reads the same live cmux.com commit: what classic production serves is approved for
the docs projects too, which build the same tree. So the docs projects never get a commit that is neither approved
nor already served by cmux.com; served includes a hand deploy and a refused commit that went live before its cancel
(the trade-off above holds for the docs projects too). Without that read (2026-11-15 to 2026-12-02) the docs role
judged every commit since the seed, and refused commits production had long served blocked every docs deploy for
good; one, d421b4bf6c6d, was a direct push that no label can approve.

A push that does not contain the baseline (a history rewrite) is refused, since its commits cannot all be listed.

Leo, 2026-11-04: "apparently the api if we change it it'll auto deploy so we wanna make extra sure we dont change
it for clasisc".
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable, Iterable

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CONFIG = ROOT / "scripts" / "ci" / "classic-auto-deploy.json"
ZERO_SHA = "0" * 40
WORKFLOW = "classic-deploy-guard.yml"
COMPARE_PAGE = 100
MAX_COMPARE_PAGES = 100  # 10,000 commits since the last passed deploy; past that, the range is unreadable
GITHUB_API = "https://api.github.com"
VERCEL_API = "https://api.vercel.com"
# Vercel states in which a deployment has not gone live yet and can still be cancelled.
CANCELLABLE = frozenset({"QUEUED", "INITIALIZING", "BUILDING"})
FINISHED = frozenset({"READY", "ERROR", "CANCELED"})

sys.path.insert(0, str(Path(__file__).resolve().parent))
from classic_api_guard import glob_regex  # noqa: E402  (one glob dialect for every classic guard)


class Unreadable(RuntimeError):
    """An answer the check needs could not be read; the deploy is refused."""


class NotForward(RuntimeError):
    """The push is not a fast-forward from the baseline; the deploy is refused."""


class RateLimited(Unreadable):
    """GitHub's rate limit refused a read; WAIT is how long its headers ask to wait, in seconds."""

    def __init__(self, message: str, wait: float) -> None:
        super().__init__(message)
        self.wait = wait


def load_config(path: Path) -> dict:
    config = json.loads(path.read_text())
    guard = config.get("deploy_guard")
    if not isinstance(guard, dict) or not guard.get("deploys") or not guard.get("label"):
        raise ValueError(f"{path} has no deploy_guard section with deploys and a label")
    if not re.fullmatch(r"[0-9a-f]{40}", str(guard.get("seed_baseline") or "")):
        raise ValueError(f"{path} deploy_guard.seed_baseline must be a full commit sha")
    known = {d["id"] for d in config["deploys"]}
    missing = [d for d in guard["deploys"] if d not in known]
    if missing:
        raise ValueError(f"deploy_guard names deploys {missing} that {path} does not list")
    return config


def deployed_paths(config: dict, paths: Iterable[str]) -> list[str]:
    """The paths whose change redeploys classic from main (deploy_guard.deploys, less deploy_guard.exclude)."""
    guard = config["deploy_guard"]
    include = [glob_regex(p) for d in config["deploys"] if d["id"] in guard["deploys"] for p in d["paths"]]
    exclude = [glob_regex(p) for p in guard.get("exclude", [])]
    return [p for p in paths if any(r.match(p) for r in include) and not any(r.match(p) for r in exclude)]


def approval(config: dict, pr: dict) -> str | None:
    """Why PR may redeploy classic, or None."""
    guard = config["deploy_guard"]
    labels = {str(label.get("name")) for label in pr.get("labels") or []}
    if guard["label"] in labels:
        return f"#{pr.get('number')} carries Leo's `{guard['label']}` label"
    user = pr.get("user") or {}
    for mate in guard.get("teammates", []):
        if user.get("login") == mate["login"] and user.get("id") == mate["id"] and user.get("type") != "Bot":
            return f"#{pr.get('number')} is teammate {mate['login']}'s classic work"
    return None


def merged_pr(pulls: list[dict], sha: str, branch: str) -> dict | None:
    """The pull request that landed SHA on BRANCH (merge, squash or merge-queue commit), or None."""
    for pr in pulls:
        if (pr.get("merged_at") and (pr.get("base") or {}).get("ref") == branch
                and pr.get("merge_commit_sha") == sha):
            return pr
    landed = [pr for pr in pulls if pr.get("merged_at") and (pr.get("base") or {}).get("ref") == branch]
    # A rebase merge lands the PR's own commits, whose merge_commit_sha is the last of them.
    return landed[0] if len(landed) == 1 else None


def judge(config: dict, commits: list[str], files_of: Callable[[str], list[str]],
          pulls_of: Callable[[str], list[dict]], branch: str = "main") -> tuple[list[str], list[str]]:
    """(refusals, notices) for COMMITS landing on BRANCH. Any exception from a reader is a refusal.

    Every commit is judged by its own changed paths, a rename's old and new name both: never by whether a path
    still differs at the tip, which a rename or a revert-and-re-add would hide."""
    refusals: list[str] = []
    notices: list[str] = []
    for sha in commits:
        try:
            hits = deployed_paths(config, files_of(sha))
        except Exception as exc:  # noqa: BLE001  (an unread file list cannot show classic is untouched)
            refusals.append(f"{sha[:12]}: its changed files could not be read ({exc})")
            continue
        if not hits:
            notices.append(f"{sha[:12]}: no deployed classic path changed")
            continue
        shown = ", ".join(hits[:8]) + (f" and {len(hits) - 8} more" if len(hits) > 8 else "")
        try:
            pr = merged_pr(pulls_of(sha), sha, branch)
        except Exception as exc:  # noqa: BLE001
            refusals.append(f"{sha[:12]} changes {shown}; its pull request could not be read ({exc})")
            continue
        if pr is None:
            refusals.append(f"{sha[:12]} changes {shown} with no pull request merged into {branch} behind it "
                            "(a direct push)")
            continue
        why = approval(config, pr)
        if why:
            notices.append(f"{sha[:12]} changes {shown}: approved, {why}")
        else:
            refusals.append(f"{sha[:12]} (#{pr.get('number')} by {(pr.get('user') or {}).get('login')}) changes "
                            f"{shown} without Leo's `{config['deploy_guard']['label']}` label")
    return refusals, notices


# --- GitHub and Vercel readers -------------------------------------------------------------------------------------

# How long one request may wait for a rate limit to reset, and how many times it retries, before it hands the limit
# back as RateLimited. GitHub reads go through GitHub.get, which lets no request wait itself: a spent token moves the
# read at once to the next token it holds (the minted read token, then the job token: each its own hourly budget),
# and only with every token spent does it wait for the earliest reset, at most --rate-limit-wait seconds in one run
# (RATE_LIMIT_TOTAL_WAIT_S unless the workflow says less), then refuses as "rate limited". 2026-12-09 00:06Z (runs
# 48193020068, 48193020161): the cmux-bot App's hour (installation 175618676, minted by 124 workflow steps) was spent
# with its reset past the 120 s one request waited, so the push guard and the docs deploy refused a range they never
# judged and main stayed red. Every wait is at least RATE_LIMIT_MIN_WAIT_S, so "retry-after: 0" cannot spin.
RATE_LIMIT_WAIT_S = 120.0
RATE_LIMIT_TOTAL_WAIT_S = 600.0
RATE_LIMIT_RETRIES = 3
RATE_LIMIT_MIN_WAIT_S = 1.0


def _http_error_detail(exc: urllib.error.HTTPError) -> tuple[str, float | None]:
    """What GitHub said with an HTTP error (its message and rate-limit headers), and how long its rate limit asks
    to wait (None when it is not a rate limit). From 2026-11-24 every push run failed on "HTTP Error 403:
    Forbidden" alone, with Actions: read granted, and the log could not show why."""
    headers = exc.headers or {}
    try:
        body = exc.read().decode("utf-8", "replace")
    except Exception:  # noqa: BLE001
        body = ""
    try:
        message = str(json.loads(body).get("message") or "")
    except (ValueError, AttributeError):
        message = body.strip()[:300]
    remaining, reset, retry_after = (headers.get("x-ratelimit-remaining"), headers.get("x-ratelimit-reset"),
                                     headers.get("retry-after"))
    detail = f"{exc}: {message or 'no message'}"
    if remaining is not None:
        detail += f" (x-ratelimit-remaining {remaining}, resource {headers.get('x-ratelimit-resource') or '?'})"
    wait = None
    if exc.code in (403, 429):
        if retry_after and retry_after.strip().isdecimal() and retry_after.strip().isascii():
            wait = max(RATE_LIMIT_MIN_WAIT_S, float(retry_after))
        elif remaining == "0" and reset and reset.strip().isdecimal() and reset.strip().isascii():
            wait = max(0.0, float(reset) - time.time()) + RATE_LIMIT_MIN_WAIT_S
        elif "rate limit" in message.lower():
            wait = 60.0
    return detail, wait


def _request(url: str, token: str | None, method: str = "GET", accept: str = "application/vnd.github+json",
             timeout: float = 30, sleep: Callable[[float], None] = time.sleep, body: object = None) -> object:
    headers = {"Accept": accept, "User-Agent": "classic-deploy-guard"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = b"" if method == "PATCH" else None
    if body is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode()
    waited, retries = 0.0, 0
    while True:
        request = urllib.request.Request(url, method=method, headers=headers, data=data)
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return json.loads(response.read() or b"null")
        except urllib.error.HTTPError as exc:
            detail, wait = _http_error_detail(exc)
            if wait is not None and retries < RATE_LIMIT_RETRIES and waited + wait <= RATE_LIMIT_WAIT_S:
                print(f"::notice::{method} {url.split('?')[0]}: rate limited ({detail}); retrying in {wait:.0f} s")
                sleep(wait)
                waited, retries = waited + wait, retries + 1
                continue
            if wait is not None:
                raise RateLimited(f"{method} {url.split('?')[0]}: rate limited ({detail})", wait) from exc
            raise Unreadable(f"{method} {url.split('?')[0]}: {detail}") from exc
        except (urllib.error.URLError, TimeoutError, ValueError) as exc:
            raise Unreadable(f"{method} {url.split('?')[0]}: {exc}") from exc


class GitHub:
    """GitHub REST reads on TOKEN, moving to FALLBACK while TOKEN's rate limit is spent (each its own hourly
    budget: the minted read token's installation, and the repository's job token). With every token spent a read
    waits for the earliest reset, at most WAIT_S summed over the run; past that, or for a read passed
    sleep=_no_wait, it raises RateLimited."""

    def __init__(self, repo: str, token: str | None, request: Callable[..., object] | None = None,
                 fallback: str | None = None, wait_s: float = RATE_LIMIT_TOTAL_WAIT_S,
                 clock: Callable[[], float] = time.time, sleep: Callable[[float], None] = time.sleep):
        self.repo, self.token, self.request = repo, token, request
        self.tokens: list[str | None] = list(dict.fromkeys(t for t in (token, fallback) if t)) or [token]
        self.spent_until: dict[str | None, float] = {}
        self.wait_s, self.waited, self.clock, self.sleep = wait_s, 0.0, clock, sleep

    def get(self, path: str, sleep: Callable[[float], None] | None = None) -> object:
        url, where = f"{GITHUB_API}/repos/{self.repo}/{path}", path.split("?")[0]
        while True:
            now = self.clock()
            ready = [t for t in self.tokens if self.spent_until.get(t, 0.0) <= now]
            if ready:
                token = ready[0]
                try:
                    # _hand_back: a rate limit comes back here at once, so the next token or the run's one bounded
                    # wait answers it, never a second wait inside _request.
                    return (self.request or _request)(url, token, sleep=_hand_back)
                except RateLimited as exc:
                    self.spent_until[token] = self.clock() + max(exc.wait, RATE_LIMIT_MIN_WAIT_S)
                    index = self.tokens.index(token) + 1
                    print(f"::notice::GET {where}: token {index} of {len(self.tokens)} is rate limited "
                          f"({str(exc)[:300]}); " + ("moving to the next token" if len(ready) > 1
                                                     else "no other token has budget"))
                    continue
            wait = max(RATE_LIMIT_MIN_WAIT_S, min(self.spent_until[t] for t in self.tokens) - now)
            if sleep is _no_wait or self.waited + wait > self.wait_s:
                why = ("this read does not wait" if sleep is _no_wait else
                       f"past this run's {self.wait_s:.0f} s wait bound ({self.waited:.0f} s already waited)")
                raise RateLimited(f"GET {where}: rate limited on all {len(self.tokens)} token(s); the earliest "
                                  f"resets in {wait:.0f} s, {why}", wait)
            print(f"::notice::GET {where}: every token is rate limited; waiting {wait:.0f} s for the earliest reset "
                  f"({self.waited + wait:.0f} of at most {self.wait_s:.0f} s this run)")
            (sleep or self.sleep)(wait)
            self.waited += wait

    def baseline(self, workflow: str, branch: str) -> str | None:
        """The commit of WORKFLOW's last green push run on BRANCH: the last deploy the guard let through. Every
        commit after it ships with the next deploy, refused ones included until they are approved."""
        runs = self.get(f"actions/workflows/{workflow}/runs?branch={branch}&event=push&status=success&per_page=1")
        if not isinstance(runs, dict):
            raise Unreadable(f"{workflow}'s runs returned no object")
        listed = runs.get("workflow_runs") or []
        return listed[0].get("head_sha") if listed else None

    def precedes(self, older: str, newer: str, wait: bool = True) -> bool:
        """OLDER is a strict ancestor of NEWER (compare OLDER...NEWER is ahead). WAIT=False: give up on a rate limit."""
        compare = self.get(f"compare/{older}...{newer}?per_page=1", sleep=None if wait else _no_wait)
        return isinstance(compare, dict) and compare.get("status") == "ahead"

    def run_going(self, workflow: str, sha: str) -> bool:
        """A push run of WORKFLOW for SHA has not finished, or none is listed yet (it may still refuse SHA)."""
        runs = self.get(f"actions/workflows/{workflow}/runs?head_sha={sha}&event=push", sleep=_no_wait)
        listed = runs.get("workflow_runs") if isinstance(runs, dict) else None
        return not listed or any(run.get("status") != "completed" for run in listed)  # none listed: not yet

    def commits(self, before: str, after: str) -> list[str]:
        """The commits from BEFORE to AFTER, oldest first, all of them (compare pages past its 250-commit answer).

        AFTER must contain BEFORE. A force push that rewrote BEFORE away is not a range this can judge, so it
        raises NotForward: what ships is AFTER's whole tree, and the commits that built it are not all listed."""
        if not before or before == ZERO_SHA:
            raise NotForward(f"no baseline to judge {after[:12]} from")
        commits: list[str] = []
        total = 0
        for page in range(1, MAX_COMPARE_PAGES + 1):
            compare = self.get(f"compare/{before}...{after}?per_page={COMPARE_PAGE}&page={page}")
            if not isinstance(compare, dict):
                raise Unreadable("compare returned no object")
            if compare.get("status") not in ("ahead", "identical"):
                raise NotForward(f"{after[:12]} does not contain {before[:12]} (compare: {compare.get('status')}); "
                                 "a history rewrite on main cannot be validated commit by commit")
            total = int(compare.get("total_commits") or 0)
            batch = [c["sha"] for c in compare.get("commits") or []]
            commits.extend(sha for sha in batch if sha not in commits)
            if len(commits) >= total or not batch:
                break
        if len(commits) < total:
            raise Unreadable(f"the range lands {total} commits; compare listed {len(commits)}")
        return commits

    def files(self, sha: str) -> list[str]:
        paths: list[str] = []
        for page in range(1, 31):  # GitHub lists at most 3,000 files of a commit, 100 a page
            commit = self.get(f"commits/{sha}?per_page=100&page={page}")
            if not isinstance(commit, dict):
                raise Unreadable(f"commit {sha[:12]} returned no object")
            batch = commit.get("files") or []
            for f in batch:
                paths.append(f["filename"])
                if f.get("previous_filename"):
                    paths.append(f["previous_filename"])
            if len(batch) < 100:
                return paths
        raise Unreadable(f"commit {sha[:12]} changes more files than GitHub lists")

    def pulls(self, sha: str) -> list[dict]:
        """The pull requests that landed SHA: GitHub's commit-to-PR link, else the PRs its message names.

        GitHub sometimes never links a merge to its pull request (515fdc0 of #42462 stayed unlinked, so the
        guard took a teammate's squash merge for a direct push and cancelled the deploy). A `#N` the message
        names counts only when pull N's own merge_commit_sha is SHA, so a message cannot borrow another PR."""
        pulls = self.get(f"commits/{sha}/pulls?per_page=100")
        if not isinstance(pulls, list):
            raise Unreadable(f"commit {sha[:12]}'s pull requests returned no list")
        if any(pr.get("merged_at") and pr.get("merge_commit_sha") == sha for pr in pulls):
            return pulls
        commit = self.get(f"commits/{sha}?per_page=100&page=1")
        message = str(((commit or {}).get("commit") or {}).get("message") or "") if isinstance(commit, dict) else ""
        named = list(dict.fromkeys(re.findall(r"#(\d+)", message)))[:5]
        for number in named:
            pr = self.get(f"pulls/{number}")
            if isinstance(pr, dict) and pr.get("merged_at") and pr.get("merge_commit_sha") == sha:
                pulls = [pr, *pulls]
        return pulls


class GitFiles:
    """A commit's changed paths from git, so the guard spends no REST call on them (REST stays the fallback).

    2026-11-21 06:23Z (run 44875353541): the range since the last green run was 204 commits, and each one's file
    list was one REST call on the repository's shared workflow-token hour; 108 came back 403, each an unreadable
    commit and so a refusal of every cmux.com deploy. A commit's changed paths never change, and its id pins its
    tree, so one blobless fetch of the range answers them all. `--no-renames` lists a rename as its old and new
    path, as GitHub's `previous_filename` did. A commit git cannot read (a failed fetch, a parent past the fetched
    depth) is read from REST as before."""

    def __init__(self, cwd: Path, rest: "GitHub"):
        self.cwd, self.rest = Path(cwd), rest
        self.from_git = self.from_rest = 0

    def _git(self, *args: str, timeout: float = 120) -> str:
        env = {**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0"}
        return subprocess.run(["git", *args], cwd=self.cwd, env=env, check=True, capture_output=True, text=True,
                              timeout=timeout).stdout

    def prefetch(self, after: str, count: int) -> None:
        """Fetch AFTER's last COUNT+1 commits without blobs: every commit of a COUNT-commit range that AFTER
        contains, and its parents, is within COUNT+1 of AFTER (each path from AFTER to it stays in the range)."""
        try:
            # Only CI's own shallow checkout is deepened: a depth fetch would turn a full clone shallow (a full clone
            # already holds the range, and anything it lacks is read from REST).
            if self._git("rev-parse", "--is-shallow-repository").strip() != "true":
                return
            self._git("fetch", "--quiet", "--no-tags", "--filter=blob:none", f"--depth={count + 1}", "origin", after,
                      timeout=600)
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"::notice::git fetch of the range failed ({str(exc)[:200]}); file lists come from REST")

    def files(self, sha: str) -> list[str]:
        try:
            parents = self._git("rev-list", "--parents", "-n", "1", sha).split()[1:]
            base = ["--root", sha] if not parents else [parents[0], sha]  # a merge: against its first parent
            out = self._git("diff-tree", "-r", "--no-renames", "--name-only", "--no-commit-id", *base)
        except (OSError, subprocess.SubprocessError):
            self.from_rest += 1
            return self.rest.files(sha)
        self.from_git += 1
        return [line for line in out.splitlines() if line]


def deployment_commit(deployment: dict) -> str | None:
    """The commit a Vercel deployment names: githubCommitSha from the Git integration, or gitCommitSha from
    `vercel deploy` run in a checkout (the CLI sets only that one). The first well-formed one wins."""
    meta = deployment.get("meta") or {}
    for key in ("githubCommitSha", "gitCommitSha"):
        sha = str(meta.get(key) or "")
        if re.fullmatch(r"[0-9a-f]{40}", sha):
            return sha
    return None


def live_production_sha(config: dict, token: str, team: str, request: Callable[..., object] | None = None,
                        target: dict | None = None) -> str | None:
    """The commit the production domain serves now (its READY production deployment), or None. TARGET: one of
    deploy_guard.ensure_projects ({project, domain}); default the guarded cmux.com."""
    guarded = config["deploy_guard"]
    target = target or {"project": guarded["vercel_project"], "domain": guarded["production_domain"]}
    domain = target["domain"]
    url = f"{VERCEL_API}/v13/deployments/{domain}?{urllib.parse.urlencode({'teamId': team})}"
    if request:
        live = request(url, token, accept="application/json")
    else:  # no rate-limit wait: the green baseline is the answer at once, and the cancel step must not be delayed
        live = _request(url, token, accept="application/json", timeout=10, sleep=_no_wait)
    if not isinstance(live, dict) or live.get("target") != "production":
        return None
    if live.get("name") != target["project"]:
        return None  # the domain moved to another project: its commit says nothing about classic's deploys
    if (live.get("readyState") or live.get("state")) != "READY":
        return None
    meta = live.get("meta") or {}
    if any(str(meta.get(key, "")).lower() in ("1", "true") for key in ("gitDirty", "githubCommitDirty")):
        return None  # deployed from an edited tree: it does not serve the commit it names
    return deployment_commit(live)


def _no_wait(seconds: float) -> None:
    raise RateLimited(f"rate limited for {seconds:.0f} s", seconds)


def _hand_back(seconds: float) -> None:
    """_request's sleep inside GitHub.get: return the rate limit to GitHub.get, which owns the run's waiting."""
    raise RateLimited(f"rate limited for {seconds:.0f} s", seconds)


def live_baseline(config: dict, github: "GitHub", base: str, after: str) -> tuple[str, str | None]:
    """BASE, or the live production commit when it is later than BASE and earlier than AFTER. (base, notice)

    Never AFTER itself: a push whose own deploy went live before this read is still judged."""
    token, team = os.environ.get("VERCEL_TOKEN"), os.environ.get("VERCEL_ORG_ID")
    if not token or not team:
        return base, None
    try:
        live = live_production_sha(config, token, team)
        if not live or live == base:
            return base, None
        if github.precedes(base, live, wait=False) and github.precedes(live, after, wait=False):
            if github.run_going(WORKFLOW, live):
                return base, (f"production serves {live[:12]}, whose own guard run has not finished; "
                              f"judging from {base[:12]}")
            return live, (f"{live[:12]} is live in production ({config['deploy_guard']['production_domain']}), "
                          f"after {base[:12]}: production approved its commits, so they are not judged again")
        return base, f"production serves {live[:12]}, which is not between {base[:12]} and {after[:12]} on main"
    except Exception as exc:  # noqa: BLE001  (the green baseline is the stricter answer)
        return base, f"the live production commit could not be read ({exc}); judging from {base[:12]}"


def cancel_deploy(config: dict, sha: str, token: str, team: str, wait_s: float, step_s: float = 15,
                  request: Callable[..., object] | None = None, sleep: Callable[[float], None] = time.sleep,
                  clock: Callable[[], float] = time.monotonic) -> tuple[int, list[str]]:
    """Cancel the Vercel production deployment of SHA before it goes live. (exit code, lines).

    The Git integration may not have created the deployment yet when this runs, so the list is re-read every
    STEP_S seconds for up to WAIT_S. No deployment by then: Vercel's ignore step skipped the build (nothing to
    cancel) or it has not started; the refusal stays red either way. A deployment already READY went live before
    the guard could stop it: an error, and the commit needs a rollback by a person."""
    request = request or _request
    project = config["deploy_guard"]["vercel_project"]
    query = urllib.parse.urlencode({"projectId": project, "teamId": team, "target": "production", "limit": 50})
    deadline = clock() + wait_s
    out: list[str] = []
    while True:
        listed = request(f"{VERCEL_API}/v6/deployments?{query}", token, accept="application/json")
        deployments = [d for d in (listed or {}).get("deployments", [])
                       if deployment_commit(d) == sha]
        live = [d for d in deployments if (d.get("state") or d.get("readyState")) == "READY"]
        pending = [d for d in deployments if (d.get("state") or d.get("readyState")) in CANCELLABLE]
        for d in pending:
            request(f"{VERCEL_API}/v12/deployments/{d['uid']}/cancel?teamId={urllib.parse.quote(team)}", token,
                    method="PATCH", accept="application/json")
            out.append(f"::notice::Cancelled Vercel production deployment {d.get('url') or d['uid']} of {sha[:12]}")
        if live:
            out.append(f"::error::{sha[:12]} went live on Vercel ({live[0].get('url')}) before the guard could "
                       "cancel it; roll it back by hand (Vercel Instant Rollback) now: once a later push run "
                       "passes while production serves it, the guard does not judge it again")
            return 1, out
        if pending:
            return 0, out
        if deployments and all((d.get("state") or d.get("readyState")) in FINISHED for d in deployments):
            out.append(f"::notice::Vercel's deployment of {sha[:12]} already stopped "
                       f"({', '.join(sorted({d.get('state') or d.get('readyState') for d in deployments}))})")
            return 0, out
        if clock() >= deadline:
            out.append(f"::notice::No Vercel production deployment of {sha[:12]} appeared within {int(wait_s)} s "
                       "(the ignore step skipped it, or it has not started)")
            return 0, out
        sleep(step_s)


def ensure_deploy(config: dict, sha: str, token: str, team: str, repo_id: int, serving: Callable[[], str | None],
                  precedes: Callable[[str, str], bool], wait_s: float, covering_head: Callable[[], str | None],
                  branch: str = "main",
                  count_cancelled: bool = True, step_s: float = 15, request: Callable[..., object] | None = None,
                  sleep: Callable[[float], None] = time.sleep, clock: Callable[[], float] = time.monotonic,
                  project: str | None = None) -> tuple[int, list[str]]:
    """Make sure Vercel builds the push SHA the guard just approved, in PROJECT (default the guarded cmux).

    From 2026-11-22 Vercel's Git integration created no deployment at all for about two of three main pushes, in
    both projects linked to main; closing an open pull request whose head was main (#50837) and reconnecting the
    Git links did not bring them back (#72717). This waits up to WAIT_S for Vercel's own production deployment of
    SHA. Any state counts, a CANCELED one (the ignore step's skip) too, except with COUNT_CANCELLED false: a re-run,
    where it may be this guard's own cancel of a refused run approved since. An ERROR one is a warning.

    With none, it creates the same build Vercel would: production, from Git, ref BRANCH at SHA, so the ignore step
    and the migration gate (a read-only wait) run as usual. It creates nothing when cmux.com already serves SHA or a
    newer commit (that would roll production back), or while a production build of a newer commit is under way (it
    holds SHA; if its own guard refuses it, the next approved push carries SHA), or when BRANCH moved past SHA to a
    head with its own guard push run (COVERING_HEAD): that run deploys the head, so two builds never race to finish
    in the wrong order. ensure_all runs this for every project in deploy_guard.ensure_projects."""
    request = request or _request
    project = project or config["deploy_guard"]["vercel_project"]
    query = urllib.parse.urlencode({"projectId": project, "teamId": team, "target": "production", "limit": 50})
    state = lambda d: d.get("state") or d.get("readyState")  # noqa: E731
    deadline = clock() + wait_s
    while True:
        deployments = (request(f"{VERCEL_API}/v6/deployments?{query}", token, accept="application/json")
                       or {}).get("deployments", [])
        ours = [d for d in deployments if deployment_commit(d) == sha and (count_cancelled or state(d) != "CANCELED")]
        if ours:
            d = ours[0]
            if state(d) == "ERROR":
                return 0, [f"::warning::Vercel's production build of {sha[:12]} in {project} failed "
                           f"({d.get('uid')}); {project} does not have it"]
            return 0, [f"::notice::Vercel made its own {project} production deployment of {sha[:12]}: {d.get('uid')} "
                       f"({state(d)}{', skipped or cancelled' if state(d) == 'CANCELED' else ''})"]
        if clock() >= deadline:
            break
        sleep(step_s)
    try:
        live = serving()
    except Unreadable:
        live = None  # Vercel's own integration builds every push whatever production serves
    if live and (live == sha or precedes(sha, live)):
        return 0, [f"::notice::{project} already serves {live[:12]}, which holds {sha[:12]}"]
    newer = [d for d in deployments if state(d) in CANCELLABLE and deployment_commit(d) not in (None, sha)
             and precedes(sha, deployment_commit(d))]
    if newer:
        return 0, [f"::notice::No Vercel deployment of {sha[:12]} within {int(wait_s)} s, but a production build of "
                   f"the newer {deployment_commit(newer[0])[:12]} is under way ({newer[0].get('uid')}); it holds it"]
    head = covering_head()
    if head:
        return 0, [f"::notice::No Vercel deployment of {sha[:12]} within {int(wait_s)} s, but {branch} moved on to "
                   f"{head[:12]}, whose own guard run deploys it"]
    body = {"name": project, "project": project, "target": "production",
            "gitSource": {"type": "github", "repoId": repo_id, "ref": branch, "sha": sha}}
    created = request(f"{VERCEL_API}/v13/deployments?{urllib.parse.urlencode({'teamId': team})}", token,
                      method="POST", accept="application/json", body=body) or {}
    return 0, [f"::notice::Vercel made no {project} deployment of {sha[:12]} within {int(wait_s)} s; created "
               f"{created.get('id')} (https://{created.get('url')}) from {branch} at {sha[:12]}"]


def ensure_all(config: dict, sha: str, token: str, team: str, repo_id: int, serving: Callable[[dict], str | None],
               precedes: Callable[[str, str], bool], wait_s: float, covering_head: Callable[[], str | None],
               branch: str = "main", count_cancelled: bool = True, step_s: float = 15,
               request: Callable[..., object] | None = None, sleep: Callable[[float], None] = time.sleep,
               clock: Callable[[], float] = time.monotonic) -> tuple[int, list[str]]:
    """ensure_deploy for every project in deploy_guard.ensure_projects (cmux.com, then cmux-staging, whose production
    target also follows main, as it did when Vercel's Git integration deployed main: an approved main push replaces a
    hand deploy there). One WAIT_S window from the start covers all of them: a project gets what is left of it. The
    newer-head check is read once, so every project decides on the same answer. COUNT_CANCELLED applies only to the
    guarded project (the only one the guard cancels in). A failure in one project does not stop the next."""
    code, out = 0, []
    deadline = clock() + wait_s
    head: list[str | None] = []

    def covering_once() -> str | None:
        if not head:
            head.append(covering_head())
        return head[0]

    guarded = config["deploy_guard"]["vercel_project"]
    for target in config["deploy_guard"]["ensure_projects"]:
        try:
            one, lines = ensure_deploy(config, sha, token, team, repo_id, lambda t=target: serving(t), precedes,
                                       max(0.0, deadline - clock()), covering_once, branch,
                                       count_cancelled or target["project"] != guarded, step_s, request, sleep,
                                       clock, project=target["project"])
        except Exception as exc:  # noqa: BLE001
            one, lines = 1, [f"::warning::Could not make sure {target['project']} deploys {sha[:12]} ({exc})"]
        code, out = max(code, one), out + lines
    return code, out


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    sub = parser.add_subparsers(dest="command", required=True)
    check = sub.add_parser("check", help="judge the commits a push lands on main")
    check.add_argument("--repo", required=True)
    check.add_argument("--before", default="")
    check.add_argument("--after", required=True)
    check.add_argument("--branch", default="main")
    check.add_argument("--baseline-workflow", default=WORKFLOW,
                       help="whose last green push run is the baseline: this workflow for the push run, "
                            "docs-channels.yml for the docs role (a green push run has not deployed the docs "
                            "projects); both then skip what cmux.com serves when VERCEL_TOKEN is set")
    check.add_argument("--rate-limit-wait", type=float, default=RATE_LIMIT_TOTAL_WAIT_S,
                       help="seconds the run may wait in all for GitHub rate limits once every token is spent")
    check.add_argument("--baseline", choices=("auto", "before"), default="auto",
                       help="auto: judge every commit since this workflow's last green push run (else the seed "
                            "baseline); before: a dry run of --after alone")
    cancel = sub.add_parser("cancel", help="cancel the Vercel production deployment of --sha")
    cancel.add_argument("--sha", required=True)
    cancel.add_argument("--wait", type=float, default=300)
    ensure = sub.add_parser("ensure", help="make sure Vercel deploys the approved push --sha to production")
    ensure.add_argument("--repo", required=True)
    ensure.add_argument("--repo-id", type=int, required=True, help="the GitHub repository id Vercel builds from")
    ensure.add_argument("--sha", required=True)
    ensure.add_argument("--branch", default="main")
    ensure.add_argument("--wait", type=float, default=180)
    args = parser.parse_args(argv)
    config = load_config(args.config)

    if args.command == "check":
        github = GitHub(args.repo, os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN"),
                        fallback=os.environ.get("GH_FALLBACK_TOKEN"), wait_s=args.rate_limit_wait)
        base = args.before
        try:
            if args.baseline == "auto":
                seed = config["deploy_guard"]["seed_baseline"]
                approved = github.baseline(args.baseline_workflow, args.branch)
                if approved and args.baseline_workflow != WORKFLOW and approved != seed \
                        and not github.precedes(seed, approved):
                    approved = None  # a green docs run from before this guard judged nothing
                base = approved or seed
                print(f"::notice::The last deploy this guard passed is {base[:12]}"
                      + ("" if approved else " (the seed baseline: no green run yet)"))
                base, note = live_baseline(config, github, base, args.after)
                if note:
                    print(f"::notice::{note}")
                print(f"::notice::Judging every commit since {base[:12]}")
                commits = github.commits(base, args.after)
            else:
                commits = [args.after]  # a dry run of one commit
        except NotForward as exc:
            print(f"::error::Refused classic deploy: {exc}")
            return 1
        except RateLimited as exc:
            print(f"::error::Refused: GitHub rate limited the reads of {base[:12]}..{args.after[:12]} ({exc})")
            return 1
        except Exception as exc:  # noqa: BLE001
            print(f"::error::Refused: the commits of {base[:12]}..{args.after[:12]} could not be read ({exc})")
            return 1
        reader = GitFiles(Path.cwd(), github)
        reader.prefetch(args.after, len(commits))
        refusals, notices = judge(config, commits, reader.files, github.pulls, args.branch)
        print(f"::notice::Changed files of {len(commits)} commits: {reader.from_git} from git, {reader.from_rest} "
              "from REST")
        for line in notices:
            print(f"::notice::{line}")
        for line in refusals:
            print(f"::error::Refused classic deploy: {line}")
        if refusals:
            print(f"::error::A deploy of classic cmux.com from {args.branch} needs Leo's "
                  f"`{config['deploy_guard']['label']}` label on the pull request (or a teammate's own classic "
                  "pull request); scripts/ci/classic-auto-deploy.json lists what deploys.")
            return 1
        return 0

    token, team = os.environ.get("VERCEL_TOKEN"), os.environ.get("VERCEL_ORG_ID")
    if args.command == "ensure":
        if not token or not team:
            print(f"::error::VERCEL_TOKEN and VERCEL_ORG_ID are needed to make sure {args.sha[:12]} deploys")
            return 1
        github = GitHub(args.repo, os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN"),
                        fallback=os.environ.get("GH_FALLBACK_TOKEN"))
        try:
            def covering_head() -> str | None:
                head = str(((github.get(f"git/ref/heads/{args.branch}", sleep=_no_wait) or {}).get("object")
                            or {}).get("sha") or "")
                if not re.fullmatch(r"[0-9a-f]{40}", head) or head == args.sha \
                        or not github.precedes(args.sha, head, wait=False):
                    return None
                runs = github.get(f"actions/workflows/{WORKFLOW}/runs?head_sha={head}&event=push", sleep=_no_wait)
                return head if isinstance(runs, dict) and runs.get("workflow_runs") else None

            code, lines = ensure_all(
                config, args.sha, token, team, args.repo_id,
                lambda target: live_production_sha(config, token, team, target=target),
                lambda a, b: github.precedes(a, b, wait=False), args.wait, covering_head, args.branch,
                count_cancelled=os.environ.get("GITHUB_RUN_ATTEMPT", "1") == "1")
        except Exception as exc:  # noqa: BLE001
            print(f"::warning::Could not make sure Vercel deploys {args.sha[:12]} ({exc}); production may not have it")
            return 1
        for line in lines:
            print(line)
        return code
    if not token or not team:
        print("::error::VERCEL_TOKEN and VERCEL_ORG_ID are needed to cancel the deployment; it was not cancelled")
        return 1
    try:
        code, lines = cancel_deploy(config, args.sha, token, team, args.wait)
    except Exception as exc:  # noqa: BLE001
        print(f"::error::The Vercel deployment of {args.sha[:12]} could not be cancelled ({exc})")
        return 1
    for line in lines:
        print(line)
    return code


if __name__ == "__main__":
    sys.exit(main())
