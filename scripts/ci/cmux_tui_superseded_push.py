#!/usr/bin/env python3
"""Is this cmux-tui artifacts push superseded, so its run can skip its work?

On 2026-10-14 the owned Macs' side lane had ~285 queued jobs, and 37% of the
queued cmux-tui artifacts runs were already superseded: 61 cmux-tui-pin-* merge
trees whose pull request had a newer head, and 24 lane-branch pushes whose
branch had moved. Nobody needs their trees: a pull request's same-tree checks
use its newest head's merge tree, and a branch's newest push publishes its own.

The workflow's concurrency group cannot drop them. A run is admitted into its
group as soon as it is queued, so GitHub replaces only a newer pending run, and
cancel-in-progress would also stop runs that are uploading. So a run asks this
script when it gets a runner (tree-preflight, before it claims its tree key)
and again when its daemon tests get a Mac, and skips its builds and daemon
tests when the answer is yes. It never cancels anything.

Superseded means, for a push event only:
  - a lane branch (any ref but main, feat-cmux-next, next-batch/* and
    cmux-tui-pin-*) whose head is no longer SHA;
  - a cmux-tui-pin-* ref at GitHub's merge commit for a pull request
    ("Merge <head> into <base>", made by the retired PR merge-tree publisher) whose
    pull request is open with a different head now, and no pull request has
    that head any more;
  - such a pin whose pull request merged into feat-cmux-next at that head, and
    no open pull request has it: feat-cmux-next's push of the merge tests its own tree, and the pin's
    daemon tests held the side lane for hours after the merge (2026-10-21);
  - a push to any other branch (not a trunk ref, see TRUNK_REFS) whose head is
    no open pull request's head, unless its head commit asks for the daemon
    tests (Cmux-Daemon-Tests: run) or a cmux-next dispatch asked for it. On
    2026-10-26 cp/*, lane/* and perf/* branches started about 215 cmux-tui
    artifacts runs an hour, 93% of them at a head no open pull request had,
    while the workflow token's hourly budget ran out, and only those three
    families got this rule. On 2026-11-02 the other families (fix/*,
    rust-migration/*, test/*, scratch/*, dogfood-train/*, base-red/* and the
    like) built about 85% of the non-trunk build minutes, and a fifth of the
    branches that built had no pull request at all. A pull request's same-tree
    checks read its own head's publication only while that head is open; fleet
    builds request a missing tree themselves (cmux-tui-tree-request.yml), so a
    head nobody opened a pull request for has no reader.
With --trunk-tip-only (tree-preflight only), a feat-cmux-next push's first
attempt is superseded once feat-cmux-next has moved: the newer push's run
builds and publishes the tip, so every intermediate trunk commit no longer
builds three targets of its own (cmux-tui artifacts was the largest workflow,
about 47,000 runner-minutes on 2026-11-19; ask-f0b851df7a). A re-run is
never superseded: cmux-tui-tree-request.yml re-runs a commit's own run when a
dev build, base-red bisect or anything else asks for that commit's tree. Nor
is the one push of a coalescing window that builds (--coalesce-base, from
base-coalesce.yml): every later push of its window is coalesced and builds
nothing, so no newer run builds the tip. On 2026-11-23 05:48-07:50Z windows
whose first push was superseded within minutes built no tree, and the nightly
cut commits 40-87 minutes old. That window build is superseded only when a
dispatch run on feat-cmux-next (request-nightly-next.sh's backfill, every 25+
minutes) started within CMUX_TUI_WINDOW_DISPATCH_GAP_MIN minutes (unset or 0:
off) and has not failed: that run builds the tip, the next tick dispatches the
newer one, and cmux-tui-channel-heal.yml backstops a lagging channel. On
2026-11-30 15:10-21:10Z 3 of 7 window builds started 3-27 minutes after such a
dispatch and rebuilt the same hour's tree (about 135 runner-min each).
nightly-next and release-next pushes keep their own rule below.
Otherwise main, feat-cmux-next and next-batch/* runs gate latest/ and nightly-next
promotion and are never superseded here, nor is a dispatch, a pull request run,
or a pin of anything other than a pull request merge commit (pin-cmux-tui.sh,
next_batch.py). With --key, a run that another run of the key deferred to
(a cmux-tui-tree-deferred-<key> artifact, tree-owner-wait) is not superseded:
that run waits for its tree.

Every API failure answers no: the run then does its work as before.

A lane branch's head is read over git (`git ls-remote` on CMUX_TUI_REF_REMOTE,
which the workflow sets to the repository's clone URL), not the REST API: a
git ref read spends none of the installation's GITHUB_TOKEN budget, which ran
out every hour on 2026-10-26 with this workflow at about 260 runs an hour.
Whether a pull request has the head is read the same way (refs/pull/*/head), not
commits/{sha}/pulls. Without CMUX_TUI_REF_REMOTE the REST reads are used, as before. For every
non-trunk branch the head is read first, so a moved branch is superseded
without the pull request and dispatch lookups.

Usage: cmux_tui_superseded_push.py --event E --ref REF --sha SHA [--key KEY --run-id ID]
Environment: GH_TOKEN (contents, pull-requests and actions read), GH_TOKEN_SPARES (tried in order on 403 or 429),
GITHUB_REPOSITORY, GITHUB_API_URL (default https://api.github.com).
Prints the reason and writes stale=true|false to $GITHUB_OUTPUT. Exits 0.
"""

from __future__ import annotations

import argparse
import base64
import concurrent.futures
import datetime
import json
import os
import re
import subprocess
import sys
import threading
import urllib.error
import urllib.parse
import urllib.request

_STDLIB_URLOPEN = urllib.request.urlopen
_HTTP_POOL = None
_HTTP_POOL_LOCK = threading.Lock()


def _http_pool():
    global _HTTP_POOL
    if _HTTP_POOL is None:
        with _HTTP_POOL_LOCK:
            if _HTTP_POOL is None:
                try:
                    ci_dir = os.path.dirname(os.path.abspath(__file__))
                    if ci_dir not in sys.path:
                        sys.path.insert(0, ci_dir)
                    import deadline_http  # noqa: PLC0415
                    _HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
                except ImportError:
                    return None
    return _HTTP_POOL
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

PROTECTED = ("refs/heads/main", "refs/heads/feat-cmux-next")
PIN_PREFIX = "refs/heads/cmux-tui-pin-"
RC_PREFIX = "refs/heads/rc/"  # release candidates: never superseded as unrequested (verdict)
# Trunk and integration refs keep the plain moved-branch rule: nightly-next and
# release-next are promoted only to published feat-cmux-next trees, and a
# feat-cmux-next-* integration branch is a base other heads build on. Every
# other branch publishes nothing unless an open pull request has that head (or
# a cmux-next dispatch or the Cmux-Daemon-Tests trailer asks for it).
TRUNK_REFS = ("refs/heads/nightly-next", "refs/heads/release-next")
TRUNK_PREFIXES = ("refs/heads/feat-cmux-next-",)


def needs_open_pull_request(ref: str) -> bool:
    """Whether a push of REF publishes only a head an open pull request (or a dispatch) asked for."""
    return (ref.startswith("refs/heads/") and ref not in TRUNK_REFS
            and not ref.startswith(TRUNK_PREFIXES) and not ref.startswith(PIN_PREFIX))


class ApiError(Exception):
    pass


def api(path: str) -> tuple[int, object]:
    """GET PATH with GH_TOKEN, then each of GH_TOKEN_SPARES while the answer is 403 or 429.

    A rate-limited github.token answered 403 to the cmux-next dispatch lookup on most branch pushes
    (2026-11-24 23Z..11-25 01Z): "could not tell" kept the run, and an on-request head nobody asked
    for built its three targets (about 100 runner-min) anyway. tree-preflight mints CI pool tokens
    (scripts/ci/ci_pool_tokens.py) and lists github.token last among the spares."""
    base = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
    repo = os.environ["GITHUB_REPOSITORY"]
    tokens = list(dict.fromkeys(t for t in [os.environ.get("GH_TOKEN", ""),
                                            *os.environ.get("GH_TOKEN_SPARES", "").split()] if t)) or [""]
    status = 0
    for token in tokens:
        request = urllib.request.Request(
            f"{base}/repos/{repo}/{path}",
            headers={
                "Authorization": f"Bearer {token}",
                "Accept": "application/vnd.github+json",
            },
        )
        try:
            opener = urllib.request.urlopen
            pool = _http_pool() if opener is _STDLIB_URLOPEN else None
            if pool is not None:
                resp_status, raw, _ = pool.request(request, 20, raise_errors=True)
                return resp_status, json.loads(raw.decode() or "null")
            with opener(request, timeout=20) as response:
                return response.status, json.loads(response.read().decode() or "null")
        except urllib.error.HTTPError as error:
            status = error.code
            if status not in (403, 429):
                return status, None
        except (urllib.error.URLError, OSError, ValueError) as error:
            raise ApiError(f"GET {path}: {error}") from error
    return status, None


def ls_remote(remote: str, *patterns: str) -> str:
    command = ["git"]
    token = os.environ.get("GH_TOKEN", "")
    if token and remote.startswith("https://"):
        basic = base64.b64encode(f"x-access-token:{token}".encode()).decode()
        command += ["-c", f"http.extraHeader=Authorization: Basic {basic}"]
    command += ["ls-remote", remote, *patterns]
    try:
        return run_bounded(command, capture_output=True, text=True, timeout=30, check=True).stdout
    except (OSError, subprocess.SubprocessError) as error:
        raise ApiError(f"git ls-remote {' '.join(patterns)}: {type(error).__name__}") from error


def has_pull_request_head(sha: str) -> bool | None:
    """Whether some pull request's head ref (refs/pull/N/head, over git) is SHA; None without
    CMUX_TUI_REF_REMOTE. The refs stay after a pull request closes and include forks', so a
    closed or fork pull request at SHA also keeps the run: a lookup that can only keep extra
    runs, at no REST cost (it replaced commits/{sha}/pulls, ~200 calls an hour)."""
    remote = os.environ.get("CMUX_TUI_REF_REMOTE", "")
    if not remote:
        return None
    listed = ls_remote(remote, "refs/pull/*/head")
    return any(line.partition("\t")[0] == sha for line in listed.splitlines())


def branch_head(branch: str) -> str | None:
    """BRANCH's head sha, or None when the branch does not exist."""
    remote = os.environ.get("CMUX_TUI_REF_REMOTE", "")
    if remote:
        listed = ls_remote(remote, "--heads", f"refs/heads/{branch}")
        for line in listed.splitlines():
            head, _, name = line.partition("\t")
            if name == f"refs/heads/{branch}" and re.fullmatch(r"[0-9a-f]{40}", head):
                return head
        return None
    status, data = api(f"git/ref/heads/{urllib.parse.quote(branch)}")
    if status == 404:
        return None
    if status != 200 or not isinstance(data, dict):
        raise ApiError(f"GET git/ref/heads/{branch}: HTTP {status}")
    return data.get("object", {}).get("sha", "")


GONE = "no longer exists; keeping the run"


def lane_verdict(ref: str, sha: str) -> tuple[bool, str]:
    branch = ref.removeprefix("refs/heads/")
    head = branch_head(branch)
    if head is None:
        return False, f"{branch} {GONE}"
    if head == sha:
        return False, f"{sha[:12]} is still the head of {branch}"
    return True, f"{branch} moved to {head[:12]}; its newest push publishes that tree"


def asks_for_daemon_tests(sha: str) -> bool:
    """Whether the checked-out head commit carries the trailer Cmux-Daemon-Tests: run (daemon-policy's opt-in)."""
    try:
        value = run_bounded(
            ["git", "log", "-1", "--format=%(trailers:key=Cmux-Daemon-Tests,valueonly)", sha],
            capture_output=True, text=True, timeout=20, check=True).stdout
    except (OSError, subprocess.SubprocessError):
        return False
    return "".join(value.split()).lower() == "run"


def unreviewed_verdict(ref: str, sha: str) -> tuple[bool, str] | None:
    """Superseded when no open pull request of this repository has SHA at its head; None asks lane_verdict."""
    if asks_for_daemon_tests(sha):
        return None
    # Build on request (ci-min-per-pr-30): an open pull request's head used to be enough. It was 343 runs and
    # 29.8k runner-min a day (11-22 21Z..11-23 21Z, 25.8 per merged PR), three ~28-min target builds per head,
    # for trees only the hot verify rust look reads. That look now dispatches the build itself, so a head
    # no dispatch asked for is not built. CMUX_TUI_BRANCH_ON_REQUEST=0 keeps the old open-PR-head rule.
    on_request = os.environ.get("CMUX_TUI_BRANCH_ON_REQUEST", "1") != "0"
    has_pull = None if on_request else has_pull_request_head(sha)
    if has_pull:
        return None
    if has_pull is None and not on_request:
        status, data = api(f"commits/{sha}/pulls?per_page=100")
        if status != 200 or not isinstance(data, list):
            raise ApiError(f"GET commits/{sha}/pulls: HTTP {status}")
        repo = os.environ["GITHUB_REPOSITORY"]
        if any(pr.get("state") == "open" and (pr.get("head") or {}).get("sha") == sha
               and ((pr.get("head") or {}).get("repo") or {}).get("full_name") == repo for pr in data):
            return None
    # A cmux-next dispatch on the branch (#22303) probes this exact commit's tree with no base fallback,
    # so a head some dispatch already asked about keeps its publisher.
    status, data = api(f"actions/workflows/cmux-next.yml/runs?head_sha={sha}&event=workflow_dispatch&per_page=1")
    branch = ref.removeprefix("refs/heads/")
    if on_request and status in (403, 429) and os.environ.get("CMUX_TUI_ON_REQUEST_LOOKUP_FAIL_OPEN", "") != "1":
        # A rate-limited lookup is not a request. Every token answered 403 or 429 (the REST budget is spent), and
        # "could not tell" used to keep the run: the head nobody asked for built its three ~28-min targets anyway.
        # 11-26 20Z..11-27 02Z every sampled branch build (4 of 4: runs 45890032616, 45890500677, 45893698901,
        # 45904278325) was this fail-open, about 470 of 3,207 runner-min in those 6 h (~1.9k a day). A head that
        # wants its tree still has the trailer, a dispatch of this workflow (never this check), or
        # cmux-tui-tree-request.yml. Undo: vars.CMUX_TUI_ON_REQUEST_LOOKUP_FAIL_OPEN = '1'.
        return True, (f"{sha[:12]} ({branch}) is built on request only, and the cmux-next dispatch lookup was "
                      f"rate-limited (HTTP {status}), which is not a request. To publish this tree, add the trailer "
                      "Cmux-Daemon-Tests: run or dispatch cmux-tui-artifacts.yml on the branch")
    if status != 200 or not isinstance(data, dict):
        raise ApiError(f"GET cmux-next.yml dispatches of {sha}: HTTP {status}")
    if data.get("total_count") or data.get("workflow_runs"):
        return None
    if on_request:
        return True, (f"{sha[:12]} ({branch}) is built on request only: nobody asked for its tree. "
                      "A pull request's same-tree checks use its merge tree or the base tree, and a hot verify "
                      "rust look dispatches this workflow on the branch itself. To publish this tree anyway, add "
                      "the trailer Cmux-Daemon-Tests: run, dispatch cmux-tui-artifacts.yml on the branch, "
                      "or dispatch cmux-next.yml before pushing")
    return True, (f"no open pull request has {sha[:12]} ({branch}) at its head and no cmux-next dispatch "
                  "asked for it; a pull request's same-tree checks use its merge tree or the base tree. "
                  "To publish this tree anyway, add the trailer Cmux-Daemon-Tests: run, dispatch "
                  "cmux-tui-artifacts.yml on the branch, or dispatch cmux-next.yml before pushing")


def integration_verdict(ref: str, sha: str) -> tuple[bool, str] | None:
    """Superseded when a feat-cmux-next-* branch at SHA has no reader; None keeps the run.

    TRUNK_PREFIXES keeps feat-cmux-next-* as "a base other heads build on", but most such branches are
    neither a base nor a head: 2026-11-29 the repository had 1,957 of them, and in 05:00-06:26Z two of the four
    cmux-tui artifacts runs that built a tree (about 180 runner-min each: two fat-LTO musl legs and darwin) were
    pushes of feat-cmux-next-in-tree-pages-never-waits and feat-cmux-next-itp-cc64979u-ofe-holdred2-ce7d19f3,
    with no pull request at either branch as head or base. The run is kept when its head commit asks for the
    daemon tests, a pull request has SHA at its head (refs/pull/N/head over git: a closed one keeps it too), an
    open pull request is based on the branch, or a cmux-next dispatch asked for SHA. A re-run (attempt > 1,
    cmux-tui-tree-request.yml) is never superseded. Undo: vars.CMUX_TUI_INTEGRATION_ON_REQUEST = '0'."""
    if os.environ.get("CMUX_TUI_INTEGRATION_ON_REQUEST", "1") == "0" or asks_for_daemon_tests(sha):
        return None
    if has_pull_request_head(sha):
        return None
    branch = ref.removeprefix("refs/heads/")
    owner = os.environ["GITHUB_REPOSITORY"].partition("/")[0]
    base_q = f"base={urllib.parse.quote(branch)}"
    head_q = f"head={urllib.parse.quote(f'{owner}:{branch}')}"
    dispatch_path = f"actions/workflows/cmux-next.yml/runs?head_sha={sha}&event=workflow_dispatch&per_page=1"
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        base_fut = pool.submit(api, f"pulls?state=open&{base_q}&per_page=1")
        head_fut = pool.submit(api, f"pulls?state=open&{head_q}&per_page=1")
        dispatch_fut = pool.submit(api, dispatch_path)
        for query, fut in ((base_q, base_fut), (head_q, head_fut)):
            status, data = fut.result()
            if status != 200 or not isinstance(data, list):
                raise ApiError(f"GET pulls?{query}: HTTP {status}")
            if data:
                return None
        status, data = dispatch_fut.result()
    if status != 200 or not isinstance(data, dict):
        raise ApiError(f"GET cmux-next.yml dispatches of {sha}: HTTP {status}")
    if data.get("total_count") or data.get("workflow_runs"):
        return None
    return True, (f"{sha[:12]} ({branch}) has no reader: no pull request has it at its head or is based on it, "
                  "and no cmux-next dispatch asked for it. To publish this tree anyway, add the trailer "
                  "Cmux-Daemon-Tests: run, dispatch cmux-tui-artifacts.yml on the branch, or open the pull request")


def pin_verdict(sha: str) -> tuple[bool, str]:
    # Both jobs check out at depth 1, where git shows the pin commit without
    # parents (run 38608893139), so the parents and subject come from the API.
    status, data = api(f"commits/{sha}")
    if status != 200 or not isinstance(data, dict):
        raise ApiError(f"GET commits/{sha}: HTTP {status}")
    parents = [str((parent or {}).get("sha", "")) for parent in data.get("parents") or []]
    subject = str((data.get("commit") or {}).get("message") or "").partition("\n")[0].strip()
    if len(parents) != 2 or subject != f"Merge {parents[1]} into {parents[0]}":
        return False, "the pin is not a pull request merge commit; keeping the run"
    head = parents[1]
    status, data = api(f"commits/{head}/pulls?per_page=100")
    if status != 200 or not isinstance(data, list):
        raise ApiError(f"GET commits/{head}/pulls: HTTP {status}")
    repo = os.environ["GITHUB_REPOSITORY"]
    owners = [pr for pr in data if pr.get("head", {}).get("sha") == head]
    if any(pr.get("state") == "open" for pr in owners):
        return False, f"{head[:12]} is still a pull request head"
    merged = [pr for pr in owners if pr.get("merged_at") and (pr.get("base") or {}).get("ref") == "feat-cmux-next"
              and (pr.get("head", {}).get("repo") or {}).get("full_name") == repo]
    if merged:
        return True, f"#{merged[0].get('number')} merged at {head[:12]}; feat-cmux-next's push of it tests its own tree"
    if owners:
        return False, f"{head[:12]} is the head of a pull request closed without merging; keeping the run"
    moved = [pr for pr in data if pr.get("state") == "open"
             and (pr.get("head", {}).get("repo") or {}).get("full_name") == repo]
    if not moved:
        return False, f"no open pull request has {head[:12]}; keeping the run"
    pr = moved[0]
    return True, f"#{pr.get('number')} moved from {head[:12]} to {pr['head']['sha'][:12]}; its newer merge tree is pinned on its own"


def deferred_to(key: str, run_id: str) -> str:
    """A run of the key that deferred to this one, or ""."""
    status, data = api(f"actions/artifacts?name=cmux-tui-tree-deferred-{key}&per_page=100")
    if status != 200 or not isinstance(data, dict):
        raise ApiError(f"GET deferred artifacts of {key}: HTTP {status}")
    for artifact in data.get("artifacts", []):
        other = str((artifact.get("workflow_run") or {}).get("id", ""))
        if not artifact.get("expired") and other and other != run_id:
            return other
    return ""


TRUNK_TIP_REF = "refs/heads/feat-cmux-next"
WORKFLOW_FILE = "cmux-tui-artifacts.yml"


def recent_trunk_dispatch(now: datetime.datetime | None = None) -> str:
    """A workflow_dispatch run of this workflow on feat-cmux-next created within
    CMUX_TUI_WINDOW_DISPATCH_GAP_MIN minutes that has not failed or been cancelled, described; else "".

    request-nightly-next.sh's backfill dispatches the tip at most every 25 minutes, and a coalesce
    window's push built the tip again 3-27 minutes after it (2026-11-30 15:10-21:10Z: 3 of 7 window
    builds, about 135 runner-min each). One read; any API failure raises ApiError, which keeps the run."""
    try:
        gap = float(os.environ.get("CMUX_TUI_WINDOW_DISPATCH_GAP_MIN", "0") or "0")
    except ValueError:
        return ""
    if gap <= 0:
        return ""
    branch = TRUNK_TIP_REF.removeprefix("refs/heads/")
    status, data = api(f"actions/workflows/{WORKFLOW_FILE}/runs?branch={branch}&event=workflow_dispatch&per_page=1")
    if status != 200 or not isinstance(data, dict):
        raise ApiError(f"dispatch lookup answered {status}")
    runs = data.get("workflow_runs") or []
    if not runs:
        return ""
    run = runs[0]
    if run.get("conclusion") in ("failure", "cancelled", "timed_out", "startup_failure"):
        return ""
    try:
        created = datetime.datetime.fromisoformat(str(run.get("created_at", "")).replace("Z", "+00:00"))
    except ValueError:
        return ""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    age = (now - created).total_seconds() / 60
    if age > gap:
        return ""
    return (f"dispatch run {run.get('id')} of {str(run.get('head_sha', ''))[:12]} started {age:.0f} min ago "
            f"({run.get('status')}{'/' + run['conclusion'] if run.get('conclusion') else ''})")


def verdict(event: str, ref: str, sha: str, key: str, run_id: str,
            trunk_tip_only: bool = False, attempt: int = 1,
            coalesce_base: str = "") -> tuple[bool, str]:
    if event != "push":
        return False, f"a {event} run is never superseded here"
    if trunk_tip_only and ref == TRUNK_TIP_REF:
        if attempt > 1:
            return False, f"attempt {attempt} of a {ref} push is a requested build of this commit; kept"
        if coalesce_base:
            recent = recent_trunk_dispatch()
            if recent:
                reason = (f"this {ref} push is its coalesce window's one build, but {recent}: that run builds "
                          "the tip, and the next nightly-next tick dispatches the newer tip")
                if key:
                    waiting = deferred_to(key, run_id)
                    if waiting:
                        return False, f"{reason}, but run {waiting} deferred tree {key[:12]} to this run; keeping it"
                return True, reason
            return False, (f"this {ref} push is its coalesce window's one build (the window's later pushes "
                           "build nothing, so no newer run builds the tip); kept")
        stale, reason = lane_verdict(ref, sha)
        if stale and key:
            waiting = deferred_to(key, run_id)
            if waiting:
                return False, f"{reason}, but run {waiting} deferred tree {key[:12]} to this run; keeping it"
        return stale, reason
    if ref in PROTECTED or ref.startswith("refs/heads/next-batch/"):
        return False, f"{ref} gates promotion; its runs are kept"
    if ref.startswith(RC_PREFIX):
        # A release-candidate push is its RC's one build of the universal (arm64 + x86_64) cmux-tui manifest that
        # its Nightly macOS build waits on (pin-cmux-tui.sh CMUX_TUI_TREE_REQUIRE_X86_64). Run 48672197751 on
        # rc/v2.0.0 was superseded as "built on request only" when the cmux-next lookup was rate-limited, and its
        # nightly run 48672197757 failed after 50 min waiting for that manifest.
        return False, f"{ref} is a release candidate; its push builds its universal manifest and is kept"
    if needs_open_pull_request(ref):
        # A moved branch is superseded whatever its pull requests say, so its
        # head (a free git read) goes first and the API lookups only follow
        # for a current head or a deleted branch.
        stale, reason = lane_verdict(ref, sha)
        if not stale:
            unreviewed = unreviewed_verdict(ref, sha)
            if unreviewed is not None:
                stale, reason = unreviewed
    else:
        stale, reason = pin_verdict(sha) if ref.startswith(PIN_PREFIX) else lane_verdict(ref, sha)
        # A deleted integration branch keeps its run with no API call: no pull request can be based on a branch
        # that is gone, and its lookups would only spend the shared budget.
        if not stale and ref.startswith(TRUNK_PREFIXES) and attempt == 1 and not reason.endswith(GONE):
            unread = integration_verdict(ref, sha)
            if unread is not None:
                stale, reason = unread
    if stale and key:
        waiting = deferred_to(key, run_id)
        if waiting:
            return False, f"{reason}, but run {waiting} deferred tree {key[:12]} to this run; keeping it"
    return stale, reason


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--event", required=True)
    parser.add_argument("--ref", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--key", default="")
    parser.add_argument("--run-id", default="")
    parser.add_argument("--trunk-tip-only", action="store_true",
                        help="a feat-cmux-next push's first attempt is superseded once the branch moved")
    parser.add_argument("--attempt", type=int, default=1, help="github.run_attempt")
    parser.add_argument("--coalesce-base", default="",
                        help="base-coalesce.yml's base output: set when this push is its window's one build")
    args = parser.parse_args(argv)
    if not re.fullmatch(r"[0-9a-f]{40}", args.sha) or (args.key and not re.fullmatch(r"[0-9a-f]{40}", args.key)):
        print("error: --sha and --key must be 40-hex", file=sys.stderr)
        return 2
    try:
        stale, reason = verdict(args.event, args.ref, args.sha, args.key, args.run_id,
                                args.trunk_tip_only, args.attempt, args.coalesce_base)
    except (ApiError, KeyError) as error:
        stale, reason = False, f"could not tell ({error}); keeping the run"
        print(f"::warning title=superseded check::{reason}")
    if stale:
        print(f"::notice title=superseded push::{args.sha[:12]} is superseded: {reason}. This run skips its builds and daemon tests.")
    else:
        print(f"Not superseded: {reason}")
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"stale={'true' if stale else 'false'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
