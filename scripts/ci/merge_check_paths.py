#!/usr/bin/env python3
"""The check-path gate gh-merge-green applies to pull requests into feat-cmux-next.

    merge_check_paths.py OWNER/REPO NUMBER SHA [--base feat-cmux-next] [--timeout SECONDS] [--budget SECONDS]
        [--rerun] [--interval SECONDS] [--check-only]

A pull request's CI judges it against the base it ran on. When a check path changed on the base after that, the
result is stale though no file of the pull request changed: on 2026-10-21 #22967, #22975 and #23094 merged after
#23365 added check:fixed-waits, never ran it, and turned it red on feat-cmux-next. The check paths are the base's
scripts/ci/check-paths.txt (fnmatch patterns, one list shared with next-autoland): the check scripts, their
baselines, the fast gates and the workflows that run them.

The pull request's CI base is the `base <sha>` its `cmux-next/fast-gates` status names (the merge's first parent).
The gate passes when that status is a success and its base is the tip, or an ancestor of it whose newer commits
change no check path. Otherwise (no status, a status that is not a success, such as a red or a stopped run's
"no verdict", a status that names no base, or a base that is not an ancestor, too far behind, or older than a check
path change) it
dispatches cmux-next-fast-gates.yml for the pull request, which merges the head into the current tip and runs the
cheap gates and the webviews checks there, and waits for that run's status: a success whose base is fresh again
passes; a red, or a run that never reports within --timeout, refuses. When the base changed a check path again
during the run (feat-cmux-next lands often: on 2026-11-09 this race refused #39632, #39631 twice and #39705), the
success proves nothing for the new tip, so it dispatches again there and waits again, while --budget lasts
(gh-merge-green passes what its --wait left; the default is --timeout). The first run always gets its full
--timeout (default 1200s; not with --rerun: gh-merge-green dispatched one earlier in this merge); any other run starts only with
one run's time (MIN_RUN) of the budget left and stops at its end, and a budget that runs out refuses with the
last reason. A run that stopped with no verdict (a pending "stopped ..., no verdict" status, or the dispatched run
completed with no status: a whole-run cancel skips the post job) is dispatched again the same way. The list is read
again after each run, so a pattern that landed meanwhile counts. Not strict up-to-date protection or a merge
queue: only a stale pull request gets cheap Linux runs, and nothing is rebased. gh-merge-green runs this gate again
right before gh pr merge (the base may change a check path after the first pass).

Before each dispatch it reads the pull request's mergeable state: a pull request GitHub reports as conflicting
(mergeable false, or mergeable_state dirty) refuses with "conflicting: rebase" and dispatches nothing, since every
run of it is red and gh pr merge refuses it. UNKNOWN (GitHub computes it lazily) is no evidence of a conflict: the
gate goes on at once with a note, never polling for it; the next dispatch reads it again, and gh pr merge refuses a
real conflict.

--check-only (gh-merge-green --dry-run) says whether it would dispatch and dispatches nothing. Before the file
is on the base (its read answers 404) the gate passes with a note. Each poll is one REST read of
the head's combined status and one of the dispatched run (a dispatch whose answer names no workflow_run_id
refuses).
The list is read from local git when gh-merge-green names its cmux checkout (--repo-dir): a fetch of the base
into refs/gh-merge-green/check-paths/PID/BRANCH, then git show, then the ref is deleted. gh-quota refuses source reads through the API, and on
2026-12-13 that read refused #82136 twice as "not green". Without a checkout, or when its fetch fails, it is read
with no API call and no gh (public_read: git ls-remote, then raw.githubusercontent.com at that
commit), and only then from the contents API: on 2026-12-15 a host with no local git refused #80968 as "couldn't
read" while the gh-quota hub could not judge the contents call. A list none can read is "couldn't read" (exit 4),
never a failed check, and its reason names each route's own failure, not gh-quota's progress lines.
An API 404 is "no list" only when no checkout was named: after a failed local read it may be a list that is
there but unread, which would skip the gate.

Prints `checked=<what>` and `waited=<seconds>`. Exit 0: pass; 1: refused (the reason on stderr); 3: GitHub
rate-limited a read (the reset time on stderr); 4: the check-path list could not be read (nothing was judged).
"""
from __future__ import annotations

import argparse
import fnmatch
import importlib.util
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Callable
from urllib.parse import quote

BRANCH = "feat-cmux-next"
CHECK_PATHS = "scripts/ci/check-paths.txt"
CONTEXT = "cmux-next/fast-gates"
WORKFLOW = "cmux-next-fast-gates.yml"
STATUS_BASE = re.compile(r"\bbase ([0-9a-f]{40})\b")
MAX_AHEAD = 250  # as next-autoland: further behind than this, the compare is not trusted
MAX_FILES = 300  # GitHub's compare lists at most 300 files
# A rerun is dispatched only with this much of the budget left: the fastest successful dispatched run on
# 2026-11-09 took 370s (most 440-830s), so a rerun with less could not report and would waste a Linux run.
MIN_RUN = 370
# How long one dispatched run may take to post its result: successful runs took up to 826s on 2026-11-09.
TIMEOUT = 1200
# How long the gate follows a dispatched run that GitHub still reports queued or in progress past --timeout, by its
# run id. 2026-12-12: #81679's dispatched run 49024509948 posted success after 24 minutes, but the gate refused at
# 1200s ("posted no result"), so the merge was retried and dispatched again. A run that is still going is waited on.
RUN_CAP = 3600
ACTIVE = ("queued", "in_progress", "waiting", "pending", "requested")
NO_VERDICT = "no verdict"  # a pending fast-gates status whose gates job was cancelled or timed out
# One `gh api` call. A busy machine's gh wrapper can spend over a minute before gh sends a call, so a 60 s bound with
# no retry refused merges after 20 minutes of waiting on one slow read or dispatch (2026-12-12: five refusals in
# 40 minutes, on four different endpoints). Each attempt now gets GH_TIMEOUT, and a call that times out is asked
# again; only GH_ATTEMPTS timeouts in a row refuse.
GH_TIMEOUT = 150
GH_ATTEMPTS = 3
# The local fetch of the base for the check-path list; past it the contents API is asked instead.
GIT_TIMEOUT = 60
NO_CHECKOUT = "no local cmux checkout named, or none at that path"
GH_RETRY_PAUSE = 5


class Refused(Exception):
    pass


class RateLimited(Refused):
    pass


class Unreadable(Refused):
    """The check-path list could not be read: nothing was judged, so it is never reported as a red."""


def _load_rate_limit():
    spec = importlib.util.spec_from_file_location("_merge_check_paths_rate_limit",
                                                  Path(__file__).with_name("gh_rate_limit.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_rate = _load_rate_limit()


# A public repository's file at a branch or a commit, with no GitHub API call and no gh: `git ls-remote` names the
# branch's commit (git's smart HTTP, no API quota), and raw.githubusercontent.com serves the file at that commit. A
# commit URL there never goes stale; a branch URL is cached for minutes, so a branch is always resolved first. A
# private repository, a missing file and an unreachable host all raise PublicUnanswered, and the caller asks its next
# route: a 404 here is never taken for "the file is not there". gh-merge-green's workflow_source asks it too
# (`merge_check_paths.py public-read OWNER/REPO REV PATH`). GH_MERGE_GREEN_PUBLIC_READ=0 turns it off (the
# gh-merge-green tests, whose fixtures must not be answered by the real repository).
PUBLIC_TIMEOUT = 40  # each step; the guarded git wrapper on a busy host took 23 s for one ls-remote on 2026-12-15
RAW = "https://raw.githubusercontent.com"
FULL_SHA = re.compile(r"[0-9a-f]{40}")


class PublicUnanswered(Exception):
    """The no-API read could not answer; the caller tries its next route."""


def _public_run(argv: list[str], **kwargs) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(argv, capture_output=True, text=True, timeout=PUBLIC_TIMEOUT, **kwargs)
    except subprocess.TimeoutExpired:
        raise PublicUnanswered(f"{argv[0]} {argv[1]} took over {PUBLIC_TIMEOUT}s") from None
    except OSError as error:
        raise PublicUnanswered(f"{argv[0]}: {error}") from None


def public_read(repo: str, rev: str, path: str) -> str:
    if os.environ.get("GH_MERGE_GREEN_PUBLIC_READ") == "0":
        raise PublicUnanswered("turned off (GH_MERGE_GREEN_PUBLIC_READ=0)")
    sha = rev if FULL_SHA.fullmatch(rev) else None
    if sha is None:
        ref = f"refs/heads/{rev}"
        out = _public_run(["git", "ls-remote", f"https://github.com/{repo}.git", ref],
                          env={**os.environ, "GIT_TERMINAL_PROMPT": "0"})
        if out.returncode != 0:
            raise PublicUnanswered(f"git ls-remote {ref} failed: {(out.stderr or out.stdout).strip()[-200:]}")
        sha = next((line.split("\t", 1)[0] for line in out.stdout.splitlines()
                    if line.endswith(f"\t{ref}") and FULL_SHA.fullmatch(line.split("\t", 1)[0])), None)
        if sha is None:
            raise PublicUnanswered(f"git ls-remote named no {ref}")
    url = f"{RAW}/{repo}/{sha}/{quote(path)}"
    out = _public_run(["curl", "-fsSL", "--max-time", str(PUBLIC_TIMEOUT), url])
    if out.returncode != 0:
        raise PublicUnanswered(f"{url} failed: {(out.stderr or out.stdout).strip()[-200:]}")
    return out.stdout


# The gh-quota wrapper's own progress lines on stderr. 2026-12-15: a failed contents read reported only
# "gh-quota: waiting up to 80s for the gh hub (pid 46956) to judge this call..." because the reason kept the first
# 200 characters of stderr, which these lines filled; the wrapper's real refusal came after them.
GH_NOISE = re.compile(r"^(gh-quota: waiting |Deprecated command\. Use cmux-gh)")


def gh_failure(text: str) -> str:
    """What a failed gh call said, without gh-quota's progress lines; the end of it when it is long."""
    lines = [line for line in text.strip().splitlines() if line.strip() and not GH_NOISE.match(line)]
    return " ".join(lines)[-300:] or text.strip()[-300:]


def wrapper_failure(text: str) -> bool:
    """A gh call the gh-quota wrapper failed before GitHub answered it: it said only its own progress lines, or its
    first word after them is its own. 2026-12-15: #80968's gate refused twice on one such call (a contents read, then
    actions/runs/ID) while the wrapper's hub restarted (pid 65152, 46956, 23683): the call was never sent, and the
    next ask, a few seconds later, was answered."""
    lines = [line for line in text.strip().splitlines() if line.strip() and not GH_NOISE.match(line)]
    return not lines or lines[0].startswith("gh-quota:")


class Api:
    """The GitHub reads and the one dispatch, through gh."""

    def __init__(self, repo: str, repo_dir: str | None = None):
        self.repo = repo
        self.repo_dir = repo_dir

    def gh(self, *args: str) -> str:
        # The dispatch (-X POST) is asked again too: a timed-out dispatch may have started a run, so a second ask can
        # start a second one, and the gate waits for the run id the answered ask names. One spare run beats a
        # refused merge after 20 minutes of waiting.
        what = next((a for a in args if a.startswith("repos/")), args[0] if args else "")
        for attempt in range(1, GH_ATTEMPTS + 1):
            try:
                # A contents read is asked only after local git could not answer it. The gh-quota wrapper (cmux-gh)
                # refuses an API read of source a checkout here holds unless GLAEDA_GH_ALLOW_API_SOURCE=1 says so.
                env = ({**os.environ, "GLAEDA_GH_ALLOW_API_SOURCE": "1"}
                       if any("/contents/" in arg for arg in args) else None)
                out = subprocess.run(["gh", "api", *args], capture_output=True, text=True, timeout=GH_TIMEOUT, env=env)
            except subprocess.TimeoutExpired:
                if attempt == GH_ATTEMPTS:
                    raise Refused(f"gh api {what} took over {GH_TIMEOUT}s, {GH_ATTEMPTS} times in a row") from None
                print(f"note: gh api {what} took over {GH_TIMEOUT}s (attempt {attempt} of {GH_ATTEMPTS}); asking again",
                      file=sys.stderr)
                time.sleep(GH_RETRY_PAUSE)
                continue
            if (out.returncode == 0 or attempt == GH_ATTEMPTS or _rate.is_rate_limited(out.stderr)
                    or not wrapper_failure(out.stderr or out.stdout)):
                break
            print(f"note: gh api {what} failed in the gh-quota wrapper, not at GitHub (attempt {attempt} of "
                  f"{GH_ATTEMPTS}): {gh_failure(out.stderr or out.stdout)}; asking again", file=sys.stderr)
            time.sleep(GH_RETRY_PAUSE)
        if out.returncode != 0:
            if _rate.is_rate_limited(out.stderr):
                raise RateLimited(f"GitHub rate-limited gh api {args[0]} ({out.stderr.strip()[:200]}); "
                                  + _rate.describe(_rate.read_limits(), after_limit=True))
            raise Refused(f"gh api {args[0]} failed: {gh_failure(out.stderr or out.stdout)}")
        return out.stdout

    def _git(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(["git", "-C", str(self.repo_dir), *args], capture_output=True, text=True,
                              timeout=GIT_TIMEOUT)

    def _remote(self) -> str:
        """The local checkout's remote for this repository (origin when none names it)."""
        try:
            out = self._git("remote", "-v").stdout
        except (OSError, subprocess.TimeoutExpired):
            return "origin"
        pattern = re.compile(r"github\.com[/:]" + re.escape(self.repo) + r"(\.git)?$", re.IGNORECASE)
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 2 and pattern.search(parts[1]):
                return parts[0]
        return "origin"

    def _local_check_paths(self, branch: str) -> tuple[bool, str | None]:
        """(True, the list or None when the base has none) from local git, or (False, why it could not)."""
        if not self.repo_dir or not os.path.isdir(self.repo_dir):
            return False, NO_CHECKOUT
        # Keyed by this run and deleted after the read: parallel runs share the checkout, and gh-merge-green
        # leaves no ref under refs/gh-merge-green behind (its merged-head refs are keyed and pruned too).
        ref = f"refs/gh-merge-green/check-paths/{os.getpid()}/{branch}"
        try:
            fetch = self._git("fetch", "--quiet", "--no-tags", self._remote(), f"+refs/heads/{branch}:{ref}")
            if fetch.returncode != 0:
                return False, (f"git fetch of {branch} failed (exit {fetch.returncode}): "
                               f"{(fetch.stderr or fetch.stdout).strip()[:200] or 'no output'}")
            # ls-tree tells a path the tree lacks (empty output) from git failing to read the tree (nonzero).
            tree = self._git("ls-tree", "--name-only", ref, "--", CHECK_PATHS)
            if tree.returncode != 0:
                return False, f"git ls-tree of {branch} failed: {(tree.stderr or tree.stdout).strip()[:200]}"
            if not tree.stdout.strip():
                return True, None
            show = self._git("show", f"{ref}:{CHECK_PATHS}")
        except (OSError, subprocess.TimeoutExpired) as error:
            return False, f"local git failed: {error}"
        finally:
            try:
                self._git("update-ref", "-d", ref)
            except (OSError, subprocess.TimeoutExpired):
                pass
        if show.returncode != 0:
            return False, f"git show {CHECK_PATHS} failed: {show.stderr.strip()[:200]}"
        return True, show.stdout

    def check_paths(self, branch: str) -> str | None:
        """The base's check-paths.txt, or None when it is not there: local git, the no-API read, the contents API.

        Raises Unreadable when neither can read it, RateLimited when the API fallback is rate-limited.
        """
        ok, local = self._local_check_paths(branch)
        if ok:
            return local
        try:
            return public_read(self.repo, branch, CHECK_PATHS)
        except PublicUnanswered as error:
            public = str(error)
        try:
            return self.gh(f"repos/{self.repo}/contents/{CHECK_PATHS}?ref={branch}",
                           "-H", "Accept: application/vnd.github.raw")
        except RateLimited:
            raise
        except Refused as error:
            # A 404 says the base has no list only when local git was never asked: after a failed local read it
            # may be a read the API could not make either, and a list that is there but unread would skip the gate.
            if local == NO_CHECKOUT and re.search(r"HTTP 404|Not Found", str(error)):
                return None
            raise Unreadable(f"couldn't read {CHECK_PATHS} on {branch}: local git: {local}; "
                             f"the no-API read: {public}; the contents API: {error}") from None

    def status(self, sha: str) -> dict | None:
        data = self.json(f"repos/{self.repo}/commits/{sha}/status?per_page=100")
        return next((s for s in data.get("statuses") or [] if isinstance(s, dict) and s.get("context") == CONTEXT),
                    None)

    def json(self, *args: str) -> dict:
        """A JSON object answer; anything else refuses (an unreadable answer proves nothing)."""
        text = self.gh(*args)
        try:
            data = json.loads(text)
        except ValueError:
            data = None
        if not isinstance(data, dict):
            raise Refused(f"gh api {args[0]} answered no JSON object: {text.strip()[:120]!r}")
        return data

    def tip(self, branch: str) -> str:
        sha = self.gh(f"repos/{self.repo}/branches/{branch}", "--jq", ".commit.sha").strip()
        if not re.fullmatch(r"[0-9a-f]{40}", sha):
            raise Refused(f"the {branch} tip read answered {sha[:60]!r}, not a commit sha")
        return sha

    def compare(self, base: str, tip: str) -> dict:
        return self.json(f"repos/{self.repo}/compare/{base}...{tip}", "--jq",
                         "{status, ahead_by, files: [(.files // [])[] | .filename, (.previous_filename // empty)]}")

    def dispatch(self, number: str, branch: str) -> int | None:
        """Dispatch the fast gates; the run's id from GitHub's 200 answer (workflow_run_id), else None (refused)."""
        # return_run_details: without it GitHub (API 2022-11-28) answers 204 with no body, so no run id.
        text = self.gh("-X", "POST", f"repos/{self.repo}/actions/workflows/{WORKFLOW}/dispatches",
                       "-f", f"ref={branch}", "-f", f"inputs[pr]={number}", "-F", "return_run_details=true")
        try:
            run_id = json.loads(text).get("workflow_run_id") if text.strip() else None
        except (ValueError, AttributeError):
            run_id = None
        return run_id if isinstance(run_id, int) and run_id > 0 else None

    def inflight(self, number: str) -> int | None:
        """The newest queued or in-progress fast-gates run for pull request NUMBER, else None.

        2026-12-12: two gate loops for #81507 (a merge retry and an orphan of the attempt before it) each dispatched,
        each dispatch cancelled the other's run through the workflow's per-PR concurrency group, each read its run as
        stopped and dispatched again: 13 cancelled runs in 17 minutes, none finished. A run already going for the
        pull request is followed, not cancelled by a new one.
        """
        # A best-effort read: when it fails the gate dispatches, as it did before this lookup existed.
        try:
            data = self.json(f"repos/{self.repo}/actions/workflows/{WORKFLOW}/runs?event=workflow_dispatch&per_page=50",
                             "--jq", "{runs: [.workflow_runs[] | {id, status, display_title}]}")
        except Refused:
            return None
        title = f"pr={number}"
        for item in data.get("runs") or []:
            if (isinstance(item, dict) and item.get("status") in ACTIVE
                    and str(item.get("display_title") or "").split()[-1:] == [title]
                    and isinstance(item.get("id"), int)):
                return item["id"]
        return None

    def mergeable(self, number: str) -> str:
        """CONFLICTING (mergeable false, or mergeable_state dirty), UNKNOWN (not computed yet) or MERGEABLE."""
        data = self.json(f"repos/{self.repo}/pulls/{number}", "--jq", "{mergeable, mergeable_state}")
        if data.get("mergeable") is False or data.get("mergeable_state") == "dirty":
            return "CONFLICTING"
        return "UNKNOWN" if data.get("mergeable") is None else "MERGEABLE"

    def run(self, run_id: int) -> dict:
        """The dispatched run's {status, conclusion}."""
        return self.json(f"repos/{self.repo}/actions/runs/{run_id}", "--jq", "{status, conclusion}")


def patterns(text: str) -> list[str]:
    return [line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")]


def hits(files, pats: list[str]) -> list[str]:
    """The files a check path pattern matches, sorted."""
    return sorted(path for path in set(files) if any(fnmatch.fnmatchcase(path, p) for p in pats))


def stale(api: Api, status: dict | None, tip: str, pats: list[str]) -> str:
    """Why a fast-gates status does not prove TIP ("" when it does): it must be a success at a fresh base."""
    if not status:
        return f"{CONTEXT} has not run on this head"
    # A red, an error or a stopped run's pending "no verdict" proves nothing at any base: a new run decides.
    if status.get("state") != "success":
        return f"{CONTEXT} is {status.get('state') or 'unknown'} ({(status.get('description') or '')[:160]})"
    found = STATUS_BASE.search(status.get("description") or "")
    if not found:
        return f"{CONTEXT} names no base"
    base = found.group(1)
    if base == tip:
        return ""
    compare = api.compare(base, tip)
    if compare.get("status") not in ("ahead", "identical"):
        return f"{CONTEXT} ran at base {base[:12]}, not an ancestor of {BRANCH}'s tip {tip[:12]}"
    if int(compare.get("ahead_by") or 0) > MAX_AHEAD:
        return f"{CONTEXT} ran at base {base[:12]}, {compare['ahead_by']} commits behind {BRANCH}"
    moved = compare.get("files") or []
    if len(set(moved)) >= MAX_FILES:
        return f"{CONTEXT} ran at base {base[:12]}; {BRANCH} changed too many files since to tell"
    changed = hits(moved, pats)
    if changed:
        return f"{CONTEXT} ran at base {base[:12]}; {BRANCH} has changed the check path {changed[0]} since"
    return ""


def conflicts(api: Api, number: str) -> str:
    """Refused when GitHub reports the pull request as conflicting; else MERGEABLE or UNKNOWN, from one read.

    2026-11-09: the #39027 try spent 4m39s and dispatched the fast gates, then gh pr merge refused ("the merge
    commit cannot be cleanly created"). UNKNOWN (GitHub computes it lazily) is no evidence of a conflict, so the
    gate goes on at once, with no re-read loop; gh pr merge still refuses a real conflict.
    """
    state = api.mergeable(number)
    if state == "CONFLICTING":
        raise Refused(f"conflicting: rebase #{number} onto its base (GitHub reports it cannot be merged cleanly); "
                      "nothing was dispatched")
    if state == "UNKNOWN":
        print(f"note: GitHub is still computing whether #{number} merges cleanly; going on (gh pr merge refuses a "
              "conflict)", file=sys.stderr)
    return state


def gate(api: Api, number: str, sha: str, branch: str, timeout: float, interval: float,
         clock: Callable[[], float] = time.time, sleep: Callable[[float], None] = time.sleep,
         check_only: bool = False, budget: float | None = None, rerun: bool = False,
         min_run: float = MIN_RUN, run_cap: float | None = None) -> tuple[str, float]:
    """(what was checked, seconds waited), or Refused.

    timeout bounds each dispatched run (no result within it refuses); budget (default: timeout) bounds the whole
    loop. The first run always gets its full timeout, unless rerun (gh-merge-green already dispatched one in this
    merge); any other run is dispatched only with min_run of the budget left, and waits no longer than its end.
    A run GitHub still reports queued or in progress at its timeout is followed by run id up to run_cap seconds
    (none: timeout). A run already going for the pull request is followed instead of dispatching another.
    """
    started = clock()
    budget = timeout if budget is None else max(budget, 0.0)
    text = api.check_paths(branch)
    if text is None:
        print(f"note: {CHECK_PATHS} is not on {branch}; the check-path gate is skipped", file=sys.stderr)
        return f"check paths (no {CHECK_PATHS} on {branch})", 0.0
    pats = patterns(text)
    before = api.status(sha)
    tip = api.tip(branch)
    why = stale(api, before, tip, pats)
    if not why:
        return "check paths fresh", 0.0
    if check_only:
        print(f"note: {why}; a merge would dispatch {WORKFLOW} for #{number} against the current tip and wait",
              file=sys.stderr)
        return "check paths stale (check only: nothing dispatched)", 0.0
    runs = 0
    while True:
        first = runs == 0 and not rerun
        left = started + budget - clock()
        if not first and left < min_run:
            raise Refused(f"after {runs} dispatched run(s) of {WORKFLOW}, the wait budget of {int(budget)}s "
                          f"(what gh-merge-green --wait left) has {max(int(left), 0)}s left, less than one run "
                          f"({int(min_run)}s): {why}; retry, or pass --wait with more seconds")
        if runs == 0:
            print(f"note: {why}; dispatching {WORKFLOW} for #{number} against the current tip", file=sys.stderr)
        else:
            print(f"note: after dispatched run {runs}, {why}; dispatching {WORKFLOW} for #{number} again against "
                  f"the new tip {tip[:12]} ({int(left)}s of the {int(budget)}s wait budget left)",
                  file=sys.stderr)
        # A conflict makes every run red and the merge impossible: check before each dispatch.
        conflicts(api, number)
        runs += 1
        run_started = clock()
        # The first run keeps its own timeout (a slow fast gate may have spent the budget before it); any other
        # run also stops at the end of the budget.
        by_budget = not first and started + budget < run_started + timeout
        limit = started + budget if by_budget else run_started + timeout
        hard = limit if by_budget else run_started + max(timeout, run_cap or 0)
        run_id = api.inflight(number)
        if run_id is not None:
            print(f"note: {WORKFLOW} run {run_id} is already going for #{number}; following it instead of "
                  "dispatching another (a new one would cancel it)", file=sys.stderr)
        else:
            run_id = api.dispatch(number, branch)
        if run_id is None:
            # Without it a stop or a whole-run cancel of this run cannot be told from another run's: fail closed.
            raise Refused(f"{why}; dispatched {WORKFLOW}, but GitHub's answer named no workflow_run_id, so the gate "
                          "cannot follow its run; retry (a status that run posts counts then)")
        kind, status = _result(api, sha, before, run_id, limit, interval, clock, sleep, hard)
        if kind is None and by_budget:
            raise Refused(f"{why}; the wait budget of {int(budget)}s (what gh-merge-green --wait left) ran out "
                          f"before dispatched run {runs} of {WORKFLOW} posted its result; retry once it reports, "
                          "or pass --wait with more seconds")
        if kind is None:
            raise Refused(f"{why}; the dispatched {WORKFLOW} posted no result within {int(timeout)}s; "
                          "retry once it reports")
        if kind == "stopped":
            # Cancelled or timed out: it judged nothing, so run it again (its run's own link names why).
            what = (status or {}).get("description") or "the run ended and posted no status"
            why = f"dispatched run {runs} stopped with no verdict ({what})"
            before = status or before
            tip = api.tip(branch)
            continue
        if status.get("state") != "success":
            raise Refused(f"{CONTEXT} is {status.get('state')} on the pull request merged with the current tip "
                          f"({status.get('target_url') or 'no run link'}): a check that landed since fails it")
        # The base's list again: a pattern that landed during the run counts for the next freshness check.
        text = api.check_paths(branch)
        if text is not None:
            pats = patterns(text)
        tip = api.tip(branch)
        again = stale(api, status, tip, pats)
        if not again:
            return "check paths (fast gates rerun on the current tip)", clock() - started
        # A check path changed during the run: its success proves nothing for the new tip, so run it there.
        before, why = status, again


def _new(status: dict | None, seen: tuple) -> bool:
    return bool(status) and (status.get("updated_at"), status.get("description")) != seen


def _result(api: Api, sha: str, before: dict | None, run_id: int, limit: float, interval: float,
            clock: Callable[[], float], sleep: Callable[[float], None],
            hard: float | None = None) -> tuple[str | None, dict | None]:
    """("result", status), ("stopped", status or None), or (None, None) after LIMIT (after HARD while RUN_ID is
    still queued or in progress).

    A result is the first non-pending status on SHA other than BEFORE. A stopped run is a new pending status
    with no verdict from RUN_ID, or RUN_ID completed with no new status (a whole-run cancel skips the post job).
    """
    # The run's post job writes only its final state; a status other than the one read before the dispatch is it.
    seen = (before or {}).get("updated_at"), (before or {}).get("description")
    while True:
        sleep(interval)
        status = api.status(sha)
        if _new(status, seen):
            if (status.get("state") or "") != "pending":
                return "result", status
            ours = str(status.get("target_url") or "").endswith(f"/actions/runs/{run_id}")
            if NO_VERDICT in (status.get("description") or "") and ours:
                return "stopped", status
        state = api.run(run_id).get("status") or ""
        if state == "completed":
            # The post job writes before the run completes: a status still missing now never comes.
            status = api.status(sha)
            if _new(status, seen) and (status.get("state") or "") != "pending":
                return "result", status
            return "stopped", status if _new(status, seen) else None
        if clock() > limit and not (hard is not None and clock() <= hard and state in ACTIVE):
            return None, None


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["public-read"]:
        if len(argv) != 4:
            print("usage: merge_check_paths.py public-read OWNER/REPO REV PATH", file=sys.stderr)
            return 2
        try:
            sys.stdout.write(public_read(*argv[1:]))
        except PublicUnanswered as error:
            print(f"public-read: {error}", file=sys.stderr)
            return 1
        return 0
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("repo")
    parser.add_argument("number")
    parser.add_argument("sha")
    parser.add_argument("--base", default=BRANCH)
    parser.add_argument("--timeout", type=float, default=TIMEOUT)
    parser.add_argument("--budget", type=float, default=None)
    parser.add_argument("--run-cap", type=float, default=RUN_CAP,
                        help="follow a dispatched run still queued or in progress past --timeout up to this long")
    parser.add_argument("--rerun", action="store_true",
                        help="a run was dispatched earlier in this merge: no run gets a timeout past the budget")
    parser.add_argument("--interval", type=float, default=20)
    parser.add_argument("--check-only", action="store_true")
    parser.add_argument("--repo-dir", default=None,
                        help="a cmux checkout: the check-path list is read from its git (a fetch of the base) first")
    args = parser.parse_args(argv)
    if args.base != BRANCH:
        print(f"checked=check paths (not {BRANCH})")
        return 0
    if not re.fullmatch(r"[0-9a-f]{40}", args.sha) or not args.number.isdigit():
        print("merge_check_paths: SHA must be a full commit sha and NUMBER digits", file=sys.stderr)
        return 1
    try:
        checked, waited = gate(Api(args.repo, repo_dir=args.repo_dir), args.number, args.sha, args.base, args.timeout, args.interval,
                               check_only=args.check_only, budget=args.budget, rerun=args.rerun,
                               run_cap=args.run_cap)
    except RateLimited as error:
        print(f"rate-limited: {error}", file=sys.stderr)
        return 3
    except Unreadable as error:
        print(str(error), file=sys.stderr)
        return 4
    except Refused as error:
        print(str(error), file=sys.stderr)
        return 1
    print(f"checked={checked}")
    print(f"waited={int(waited)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
