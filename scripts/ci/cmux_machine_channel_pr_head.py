#!/usr/bin/env python3
"""Find the merged PR head's machine channel build for a feat-cmux-next push (PR_HEAD_FAST_LANE).

`find SHA` prints the pr-router run id whose machine-channel-* artifacts are this merge's code, or
nothing. It holds when SHA is the squash merge of a same-repository PR into feat-cmux-next whose head has
SHA's v2 tree key (an up-to-date head squashes to its own tree), and that head's pr-router run built
both thin Linux targets. A head behind the base squashes to another tree (every one of 18 merges on
2026-11-26 11:00-13:00Z), so a merge the train landed takes the train's combined tip instead: the
lane/merge-train head whose git tree is SHA's (its last member's squash is the tip's tree). A run
still building is waited for up to --wait seconds. A head whose own runs built nothing (its plan skipped the build
because an earlier head of its branch with the same tree key had built it: a base merge that moved no input,
cmux_machine_channel_head_built.py --key) takes that earlier head's run: the newest of the branch's runs with both
artifacts whose head has SHA's v2 tree key. Any miss prints nothing and the push run builds as before
(.github/workflows/cmux-machine-channel.yml).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import re
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402
import gh_http  # noqa: E402

_STDLIB_URLOPEN = urllib.request.urlopen

ROOT = Path(__file__).resolve().parents[2]
TARGETS = ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")
BASE = "feat-cmux-next"
ROUTER = "pr-router.yml"
# The merge train's combined tip (cmuxterm-hq tools/fleet-reconcilers/merge_train.py; standing PR #55855).
TRAIN_TIP = "lane/merge-train"
# The callee's job names in a pr-router run ("<caller> / <job>"): plan and the two builds.
JOB_MARKS = ("does the machine channel need this commit", "build-machine-channel")

Api = Callable[[str], object]


def log(msg: str) -> None:
    print(f"pr-head: {msg}", file=sys.stderr)


def rate_limited(code: int, body: str) -> bool:
    """A refusal another token's budget can answer: a 429, or a 403 naming a rate limit (not a permission)."""
    return code == 429 or (code == 403 and "rate limit" in body.lower())


def github_api(repo: str, token: str, fallback: str = "") -> Api:
    """GET on TOKEN; on a rate-limit refusal, once more on FALLBACK when one is given (QUOTA_FALLBACK)."""
    def once(path: str, tok: str) -> object:
        req = urllib.request.Request(
            f"https://api.github.com/repos/{repo}/{path}",
            headers={"Authorization": f"Bearer {tok}", "Accept": "application/vnd.github+json"},
        )
        try:
            opener = urllib.request.urlopen
            if opener is not _STDLIB_URLOPEN:
                with opener(req, timeout=30) as r:
                    return json.load(r)
            _, body, _ = gh_http.request(req, 30, raise_errors=True)
            return json.loads(body)
        except urllib.error.HTTPError as exc:
            # The refusal's own words: a spent quota and a missing permission are both a 403.
            body = exc.read(300).decode("utf-8", "replace").replace("\n", " ")
            raise RuntimeError(f"{path}: HTTP {exc.code}: {body}") from exc

    def get(path: str) -> object:
        try:
            return once(path, token)
        except RuntimeError as exc:
            cause = exc.__cause__
            if not (fallback and isinstance(cause, urllib.error.HTTPError) and rate_limited(cause.code, str(exc))):
                raise
            log(f"{path}: the App token is rate-limited; asking once on the run token")
            return once(path, fallback)

    return get


def tree_key(rev: str) -> str:
    # Skip the network fetch when rev is HEAD or an immutable 40-char commit SHA already present locally.
    is_local_immutable = rev == "HEAD" or (len(rev) == 40 and all(c in "0123456789abcdefABCDEF" for c in rev))
    have_local = (
        is_local_immutable
        and run_bounded(
            ["git", "-C", str(ROOT), "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}"],
            check=False, capture_output=True, text=True, timeout=30,
        ).returncode == 0
    )
    if not have_local:
        # --depth=1 only in a checkout that is already shallow (CI): in a full clone it would write .git/shallow
        # for every worktree sharing it (tests/test_ci_no_shallow_dev_fetch.py).
        shallow = run_bounded(
            ["git", "-C", str(ROOT), "rev-parse", "--is-shallow-repository"],
            check=False, capture_output=True, text=True, timeout=30,
        ).stdout.strip() == "true"
        run_bounded(
            ["git", "-C", str(ROOT), "fetch", "--no-tags", *(["--depth=1"] if shallow else []), "origin", rev],
            check=False, capture_output=True, timeout=120,
        )
    out = run_bounded(
        [sys.executable, str(ROOT / "scripts/ci/cmux_tui_tree_key.py"), "--version", "v2", rev],
        check=False, capture_output=True, text=True, timeout=120,
    )
    return out.stdout.strip() if out.returncode == 0 else ""


def git_tree(rev: str) -> str:
    out = run_bounded(
        ["git", "-C", str(ROOT), "rev-parse", f"{rev}^{{tree}}"],
        check=False, capture_output=True, text=True, timeout=60,
    )
    return out.stdout.strip() if out.returncode == 0 else ""


def train_tip(api: Api, tree: str) -> str:
    """The newest merge train tip whose tree is TREE, or ''."""
    if not tree:
        return ""
    branch = urllib.parse.quote(TRAIN_TIP, safe="")
    runs = (api(f"actions/workflows/{ROUTER}/runs?branch={branch}&event=pull_request&per_page=30") or {}).get(
        "workflow_runs", []
    )
    for run in sorted(runs, key=lambda r: r.get("id", 0), reverse=True):
        if (run.get("head_commit") or {}).get("tree_id") == tree:
            return run.get("head_sha") or ""
    return ""


def commit_subject(rev: str) -> str:
    out = run_bounded(
        ["git", "-C", str(ROOT), "log", "-1", "--format=%s", rev],
        check=False, capture_output=True, text=True, timeout=60,
    )
    return out.stdout.strip() if out.returncode == 0 else ""


SQUASH_NUMBER = re.compile(r"\(#(\d+)\)\s*$")


def merged_head(api: Api, repo: str, sha: str, subject: str = "") -> str:
    """The head of the same-repository PR squash-merged into BASE as SHA, or ''. The squash subject's own
    "(#N)" is read first (pulls/N, one call); commits/SHA/pulls is the fallback. That list is every PR
    whose branch holds SHA, 30 to a page: 2026-11-26 18:19Z (run 45874893836) #54329's own merge was not on
    its first page, which held 30 older PRs, so the merge rebuilt both legs (about 32 runner-min) its PR
    head had built."""
    def own(pr: dict) -> str:
        head = pr.get("head") or {}
        if (
            pr.get("merge_commit_sha") == sha
            and (pr.get("base") or {}).get("ref") == BASE
            and ((head.get("repo") or {}).get("full_name") == repo)
        ):
            return head.get("sha") or ""
        return ""

    m = SQUASH_NUMBER.search(subject)
    if m:
        found = own(api(f"pulls/{m.group(1)}") or {})
        if found:
            return found
    for pr in api(f"commits/{sha}/pulls?per_page=100") or []:
        found = own(pr)
        if found:
            return found
    return ""


def artifacts_ready(api: Api, run_id: int, prefix: str) -> bool:
    names = {
        a["name"]
        for a in (api(f"actions/runs/{run_id}/artifacts?per_page=100") or {}).get("artifacts", [])
        if not a.get("expired")
    }
    return all(f"{prefix}cmux-tui-{t}" in names for t in TARGETS)


def still_building(api: Api, run: dict) -> bool:
    """Whether this run may yet upload the artifacts: its machine channel jobs are not all done."""
    if run.get("status") == "completed":
        return False
    jobs = (api(f"actions/runs/{run['id']}/jobs?per_page=100") or {}).get("jobs", [])
    mine = [j for j in jobs if any(m in j.get("name", "") for m in JOB_MARKS)]
    if not mine:
        return True  # the router has not started its callees yet
    return any(j.get("status") != "completed" for j in mine)


# The earlier-head read's bounds: artifact lists read, then keys computed (each a depth-1 fetch).
EARLIER_ARTIFACT_READS = 6
EARLIER_KEY_READS = 3


def earlier_head_run(api: Api, branch: str, head: str, mine: str, prefix: str,
                     key: Callable[[str], str]) -> int | None:
    """The newest pr-router run of an earlier head of BRANCH with both artifacts whose v2 tree key is MINE."""
    if not branch or not mine:
        return None
    q = urllib.parse.quote(branch, safe="")
    runs = (api(f"actions/workflows/{ROUTER}/runs?branch={q}&event=pull_request&per_page=30") or {}).get(
        "workflow_runs", []
    )
    candidates = [
        run for run in sorted(runs, key=lambda r: r.get("id", 0), reverse=True)
        if (run.get("head_sha") or "") and run.get("head_sha") != head
    ][:EARLIER_ARTIFACT_READS]
    if not candidates:
        return None
    if len(candidates) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(candidates))) as pool:
            ready_flags = [fut.result() for fut in [pool.submit(artifacts_ready, api, run["id"], prefix) for run in candidates]]
    else:
        ready_flags = [artifacts_ready(api, candidates[0]["id"], prefix)]
    ready_runs = [run for run, ready in zip(candidates, ready_flags) if ready]
    distinct_shas: list[str] = []
    for run in ready_runs:
        other = run.get("head_sha") or ""
        if other and other not in distinct_shas:
            distinct_shas.append(other)
            if len(distinct_shas) >= EARLIER_KEY_READS:
                break
    keyed: dict[str, bool] = {}
    if len(distinct_shas) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(distinct_shas)) as pool:
            futs = {other: pool.submit(key, other) for other in distinct_shas}
            for other in distinct_shas:
                keyed[other] = futs[other].result() == mine
    elif distinct_shas:
        keyed[distinct_shas[0]] = key(distinct_shas[0]) == mine
    for run in ready_runs:
        other = run.get("head_sha") or ""
        if other not in keyed:
            break
        if keyed[other]:
            log(f"run {run['id']} built earlier head {other} of {branch} (tree key {mine})")
            return int(run["id"])
    return None


def find(api: Api, repo: str, sha: str, prefix: str, wait_s: float,
         key: Callable[[str], str] = tree_key, sleep: Callable[[float], None] = time.sleep,
         now: Callable[[], float] = time.monotonic, tree: Callable[[str], str] = git_tree,
         subject: Callable[[str], str] = commit_subject) -> int | None:
    head = merged_head(api, repo, sha, subject(sha))
    if not head:
        log(f"{sha} is not a same-repository squash merge into {BASE}")
        return None
    if head == sha:
        mine = theirs = key(sha)
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            mine_fut = pool.submit(key, sha)
            theirs_fut = pool.submit(key, head)
            mine = mine_fut.result()
            theirs = theirs_fut.result()
    if not mine or mine != theirs:
        tip = train_tip(api, tree(sha))
        if not tip:
            log(f"head {head} tree key {theirs or 'none'} != merge {mine or 'none'}, no train tip has its tree: build here")
            return None
        log(f"head {head} tree key {theirs or 'none'} != merge {mine or 'none'}; train tip {tip} has its tree")
        head = tip
    deadline = now() + wait_s
    while True:
        runs = (api(f"actions/workflows/{ROUTER}/runs?head_sha={head}&event=pull_request&per_page=20") or {}).get(
            "workflow_runs", []
        )
        ordered = sorted(runs, key=lambda r: r.get("id", 0), reverse=True)
        if len(ordered) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(ordered))) as pool:
                ready_flags = [fut.result() for fut in [pool.submit(artifacts_ready, api, run["id"], prefix) for run in ordered]]
        else:
            ready_flags = [artifacts_ready(api, run["id"], prefix) for run in ordered]
        for run, ready in zip(ordered, ready_flags):
            if ready:
                log(f"run {run['id']} built {head} (tree key {mine})")
                return int(run["id"])
        active = [run for run in ordered if run.get("status") != "completed"]
        if len(active) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(active))) as pool:
                waiting = any(fut.result() for fut in [pool.submit(still_building, api, run) for run in active])
        else:
            waiting = any(still_building(api, run) for run in active)
        if not waiting:
            branch = next((r.get("head_branch") or "" for r in runs if r.get("head_branch")), "")
            earlier = earlier_head_run(api, branch, head, mine, prefix, key)
            if earlier:
                return earlier
        if not waiting or now() >= deadline:
            log(f"no finished machine channel build of {head}{' in time' if waiting else ''}")
            return None
        sleep(30)


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("find")
    f.add_argument("sha")
    f.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
    f.add_argument("--wait", type=float, default=1500)
    f.add_argument("--prefix", default="")
    args = ap.parse_args(argv)
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        log("no GH_TOKEN")
        return 0
    prefix = args.prefix or json.loads(
        (ROOT / "scripts/cmux-next/cmux-tui-build-profiles.json").read_text()
    )["machine_channel"]["artifact_prefix"]
    try:
        run = find(github_api(args.repo, token), args.repo, args.sha, prefix, args.wait)
    except Exception as exc:  # a miss falls back to the canonical build
        log(f"lookup failed: {exc}")
        run = None
    if run:
        print(run)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
