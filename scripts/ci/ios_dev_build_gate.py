#!/usr/bin/env python3
"""The iOS dev-build gate: an iOS pull request into feat-cmux-next lands on a dev build of its exact head, made after
the head took in a recent feat-cmux-next, instead of on simulator CI.

Aziz, 2026-11-30: "id like us to stop iOS PR checks. all i care about is that it builds, then we can move all checks to
our CI which produces cmux INTERNAL. since we are producing dev builds for our tasks, we can consider dev builds proof
that there's no compilation failure as long as the dev build aligns with latest commits of PR (non-stale)"; "all dev
builds produced for anyone in our team should be a union of latest merge target and current branch"; and of the rule
that the PR sit close to the tip of feat-cmux-next: "i like this".

Before, `cmux/ios-fast` passed only after the ios fast verdict built the merge commit and ran its kit tests on a Mac and
`cmux ios verify` posted a passing simulator proof (pr-router.yml ios-fast-status). The proof's fleet simulator steps
waited 2-4 h (88 queued on 2026-11-30), so iOS PRs waited on simulator CI that the dev build the task already made
proves the compile half of. The simulator suites now run after merge, on feat-cmux-next, with the INTERNAL build
(cmux-next-ios-postmerge-verify.yml), and a red one is bisected to the PR that broke it.

The rule, for an iOS-affecting head (pr_router.ios_touched: cmux-next-ios, the packages it links, the FFI's Rust):

  1. The head carries a `cmux/ios-dev-build` success: a dev build (fleet or a teammate's Mac) of exactly this commit.
  2. The head is a union with a recent base: it holds feat-cmux-next's tip, or the newest feat-cmux-next commit it
     holds landed less than BASE_MAX_AGE_H hours before the tip moved past it. A builder makes the union first
     (`sync-base`), so the build is of the merged tree.

Both hold: `cmux/ios-fast` success. Else pending, naming what is missing. A head that moves (a push, the base merge)
needs a new dev build, since the status is per commit.

    python3 scripts/ci/ios_dev_build_gate.py evaluate --sha HEAD [--post]      (env REPO, TOKENS or GH_TOKEN)
    python3 scripts/ci/ios_dev_build_gate.py sync-base --pr N                  (before a dev build; prints the head)
    python3 scripts/ci/ios_dev_build_gate.py record --sha HEAD --builder WHO [--url URL] [--tag TAG]
                                                                               (after a dev build succeeded)

`record` posts `cmux/ios-dev-build` with the caller's gh login and dispatches ios-dev-build-gate.yml on feat-cmux-next,
which evaluates the head and posts `cmux/ios-fast` with the CI App's token. vars.CI_IOS_GATE=sim restores the
simulator gate (pr_router.ios_gate_dev_build).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import subprocess
import sys
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import gh_http  # noqa: E402

DEV_BUILD_CONTEXT = "cmux/ios-dev-build"
GATE_CONTEXT = "cmux/ios-fast"
BASE_REF = "feat-cmux-next"
REPO_DEFAULT = "manaflow-ai/cmux"
GATE_WORKFLOW = "ios-dev-build-gate.yml"
# How stale the base a head holds may be. feat-cmux-next lands about 100 PRs a day; 4 h keeps a head within a few dozen
# merges of the tip, so a compile break between them is rare and the post-merge suite names it.
BASE_MAX_AGE_H = float(os.environ.get("CI_IOS_DEV_BUILD_BASE_MAX_AGE_H") or 4)

PENDING_NO_BUILD = ("Waiting for a dev build of this exact head ({builder}): run your dev build after "
                    "`ios_dev_build_gate.py sync-base`")
PENDING_STALE = ("Base too old: this head holds feat-cmux-next from {age:.1f} h before the tip moved on (max {max:g} h); "
                 "merge the base and dev-build again")


def _get(path: str, token: str) -> dict | list:
    req = urllib.request.Request(f"https://api.github.com/{path}", headers={
        "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
        **({"Authorization": f"Bearer {token}"} if token else {})})
    status, body, _ = gh_http.request(req, 20)
    if status != 200:
        raise RuntimeError(f"GET {path}: HTTP {status}: {body[:200]!r}")
    return json.loads(body)


def _when(stamp: str) -> dt.datetime:
    return dt.datetime.fromisoformat(stamp.replace("Z", "+00:00"))


def dev_build_status(statuses: list[dict]) -> dict | None:
    """The newest `cmux/ios-dev-build` status in a commit's status list (GitHub lists newest first), or None."""
    for s in statuses:
        if s.get("context") == DEV_BUILD_CONTEXT:
            return s
    return None


def base_age_h(compare: dict, tip_commits: list[dict] | None = None) -> float:
    """How long the head has lagged the tip, in hours: 0 when the head holds the tip (behind_by 0), else the time from
    the first tip commit the head lacks back to now. COMPARE is GitHub's compare TIP...HEAD; TIP_COMMITS, the tip-side
    commits the head lacks (compare HEAD...TIP's `commits`, oldest first)."""
    if int(compare.get("behind_by") or 0) == 0:
        return 0.0
    now = dt.datetime.now(dt.timezone.utc)
    if tip_commits:
        first = _when(tip_commits[0]["commit"]["committer"]["date"])
    else:
        first = _when(compare["merge_base_commit"]["commit"]["committer"]["date"])
    return max(0.0, (now - first).total_seconds() / 3600)


def verdict(statuses: list[dict], age_h: float, max_age_h: float = BASE_MAX_AGE_H) -> tuple[str, str]:
    """(state, description) for `cmux/ios-fast` from the head's statuses and how stale its base is."""
    build = dev_build_status(statuses)
    if not build or build.get("state") != "success":
        builder = "none yet" if not build else f"the last one is {build.get('state')}"
        return "pending", PENDING_NO_BUILD.format(builder=builder)
    if age_h > max_age_h:
        return "pending", PENDING_STALE.format(age=age_h, max=max_age_h)
    who = (build.get("description") or "").split(" ", 1)[0] or "dev build"
    return "success", f"Dev build at this head ({who}); base {age_h:.1f} h behind the tip (max {max_age_h:g} h)"[:140]


def router_owns(statuses: list[dict]) -> bool:
    """Whether the router's own `cmux/ios-fast` at this head is one the dev build does not decide: a success that is
    not this gate's (a head that touches nothing iOS builds, a human PR, the gate off), or no status at all (not a
    routed pull request head). --only-ios-heads then posts nothing, so a recorded dev build never turns those pending."""
    for s in statuses:
        if s.get("context") == GATE_CONTEXT:
            return s.get("state") == "success" and not (s.get("description") or "").startswith("Dev build")
    return True


def evaluate(repo: str, sha: str, token: str, base: str = BASE_REF,
             statuses: list[dict] | None = None) -> tuple[str, str]:
    if statuses is None:
        statuses = _get(f"repos/{repo}/commits/{sha}/statuses?per_page=100", token)
    compare = _get(f"repos/{repo}/compare/{base}...{sha}", token)
    tip_side = None
    if int(compare.get("behind_by") or 0):
        # The commits on the base the head lacks, oldest first (compare HEAD...BASE lists them as "ahead").
        tip_side = _get(f"repos/{repo}/compare/{sha}...{base}?per_page=1", token).get("commits")
    return verdict(statuses, base_age_h(compare, tip_side))


def _tokens() -> list[str]:
    return [t for t in (os.environ.get("TOKENS") or os.environ.get("GH_TOKEN") or "").split() if t]


def gh(*args: str) -> str:
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True,
                          stdin=subprocess.DEVNULL).stdout.strip()


def sync_base(repo: str, pr: str) -> str:
    """Make the PR's head a union with the base tip (GitHub's update-branch, pinned to the head it read), when it does
    not hold the tip yet; print and return the head to dev-build. A conflict is the author's to resolve."""
    view = json.loads(gh("pr", "view", pr, "-R", repo, "--json", "headRefOid,baseRefName,state"))
    if view["state"] != "OPEN":
        raise SystemExit(f"ios dev build gate: #{pr} is {view['state'].lower()}")
    head = view["headRefOid"]
    compare = json.loads(gh("api", f"repos/{repo}/compare/{view['baseRefName']}...{head}"))
    if int(compare.get("behind_by") or 0) == 0:
        print(head)
        return head
    p = subprocess.run(["gh", "api", "-X", "PUT", f"repos/{repo}/pulls/{pr}/update-branch",
                        "-f", f"expected_head_sha={head}"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    if p.returncode:
        raise SystemExit(f"ios dev build gate: GitHub refused to merge {view['baseRefName']} into #{pr} "
                         f"({' '.join((p.stdout + p.stderr).split())[-300:]}); merge it yourself, push, then build")
    import time
    for _ in range(60):
        new = json.loads(gh("pr", "view", pr, "-R", repo, "--json", "headRefOid"))["headRefOid"]
        if new != head:
            print(new)
            return new
        time.sleep(3)
    raise SystemExit(f"ios dev build gate: #{pr}'s head did not move after the base merge; rerun")


def record(repo: str, sha: str, builder: str, url: str = "", tag: str = "") -> None:
    """Post `cmux/ios-dev-build` success on SHA, then ask the gate workflow to evaluate it."""
    desc = f"{builder} built this exact head" + (f" (tag {tag})" if tag else "")
    gh("api", "-X", "POST", f"repos/{repo}/statuses/{sha}", "-f", "state=success",
       "-f", f"context={DEV_BUILD_CONTEXT}", "-f", f"description={desc[:140]}",
       *(["-f", f"target_url={url}"] if url else []))
    print(f"{DEV_BUILD_CONTEXT}: success on {sha[:12]} ({desc})")
    try:
        gh("workflow", "run", GATE_WORKFLOW, "-R", repo, "--ref", BASE_REF, "-f", f"sha={sha}")
        return
    except subprocess.CalledProcessError as e:
        # GitHub dispatches a workflow by file name only when the file is on the default branch (main), and this
        # gate lives on feat-cmux-next, so judge the head here with the builder's own token instead.
        print(f"ios dev build gate: the gate workflow did not start ({(e.stderr or '').strip()[:160]}); "
              "judging the head here", file=sys.stderr)
    try:
        token = gh("auth", "token")
    except subprocess.CalledProcessError:
        token = ""
    judge(repo, sha, [token] if token else [], post=True, only_ios_heads=True)


def judge(repo: str, sha: str, tokens: list[str], post: bool, only_ios_heads: bool) -> int:
    """Decide `cmux/ios-fast` at SHA from its dev build and base age; post it when asked."""
    token = tokens[0] if tokens else ""
    statuses = _get(f"repos/{repo}/commits/{sha}/statuses?per_page=100", token)
    if only_ios_heads and router_owns(statuses):
        print(f"{GATE_CONTEXT}: not the dev build's to decide at {sha[:12]}; nothing posted")
        return 0
    state, desc = evaluate(repo, sha, token, statuses=statuses)
    print(f"{state}\t{desc}")
    if post:
        import ios_fast_verdict
        if not ios_fast_verdict.post_status(state, desc, repo, sha, tokens,
                                            target_url=os.environ.get("RUN_URL", "")):
            print(f"{GATE_CONTEXT}: not posted", file=sys.stderr)
            return 1
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    e = sub.add_parser("evaluate")
    e.add_argument("--sha", required=True)
    e.add_argument("--post", action="store_true")
    e.add_argument("--only-ios-heads", action="store_true",
                   help="post nothing where the router's cmux/ios-fast is not the dev build's to decide")
    s = sub.add_parser("sync-base")
    s.add_argument("--pr", required=True)
    r = sub.add_parser("record")
    r.add_argument("--sha", required=True)
    r.add_argument("--builder", required=True)
    r.add_argument("--url", default="")
    r.add_argument("--tag", default="")
    for p in (e, s, r):
        p.add_argument("--repo", default=os.environ.get("REPO") or REPO_DEFAULT)
    a = ap.parse_args(argv)
    if a.cmd == "evaluate":
        return judge(a.repo, a.sha, _tokens(), a.post, a.only_ios_heads)
    if a.cmd == "sync-base":
        sync_base(a.repo, a.pr)
        return 0
    record(a.repo, a.sha, a.builder, a.url, a.tag)
    return 0


if __name__ == "__main__":
    sys.exit(main())
