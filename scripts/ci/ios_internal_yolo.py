#!/usr/bin/env python3
"""iPhone YOLO: a cmux INTERNAL TestFlight build of feat-cmux-next plus a named list of pull requests.

Design: docs/design/ios-dev-channels.md in cmuxterm-hq (step 2, "iPhone YOLO"). Same app, same signing path as the
nightly INTERNAL build (ios-internal-nightly.yml on rc/cnx-ios-builder, scripts/ci/ios_ci_profiles.py): no new Apple
setup. The next nightly INTERNAL build replaces it on the phone.

Which PRs: every open PR labelled `ios-yolo`, or the list a person dispatches (ios-internal-yolo.yml). Each is merged
in number order onto the feat-cmux-next head; one that conflicts is left out and told so. The stack is pushed to
`ios-yolo/<UTC stamp>` (kept YOLO_KEEP so the nightly plan can tell its runs from nightlies), then the INTERNAL
builder is dispatched with that commit and the feat-cmux-next head as base, so TestFlight's "What to Test" lists
exactly the stacked PRs and its first line names them.

  ios_internal_yolo.py run [--prs "N M ..."] [--dry-run]   (GitHub Actions: needs GH_TOKEN, a full clone)

Only PRs from this repository's own branches: the build is signed with the team's distribution certificate.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import dataclasses
import datetime as dt
import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pr_head_ref  # noqa: E402  (a missing refs/pull/N/head falls back to the head commit)

REPO = os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux")
BASE = "feat-cmux-next"
LABEL = "ios-yolo"
PREFIX = "ios-yolo/"
BUILDER_WORKFLOW = "ios-internal-nightly.yml"
BUILDER_BRANCH = "rc/cnx-ios-builder"
YOLO_KEEP = dt.timedelta(days=14)
MERGE_SUBJECT = "ios-yolo: merge #{number}"
MAX_PRS = 20


@dataclasses.dataclass
class PullRequest:
    number: int
    title: str
    sha: str
    cross_repo: bool = False
    state: str = "OPEN"


@dataclasses.dataclass
class Stack:
    base: str
    head: str = ""
    included: list[PullRequest] = dataclasses.field(default_factory=list)
    dropped: list[tuple[PullRequest, str]] = dataclasses.field(default_factory=list)


# ---- pure logic (tests/test_ios_internal_yolo.py) ----

def parse_numbers(text: str) -> list[int]:
    """'#12, 34 56' -> [12, 34, 56]; anything else in the list is an error."""
    out = []
    for word in re.split(r"[\s,]+", text.strip()):
        if not word:
            continue
        m = re.fullmatch(r"#?(\d+)", word)
        if not m:
            raise ValueError(f"not a PR number: {word!r}")
        if int(m.group(1)) not in out:
            out.append(int(m.group(1)))
    return out


def choose(prs: list[PullRequest]) -> tuple[list[PullRequest], list[tuple[PullRequest, str]]]:
    """The PRs to stack, in number order, and the ones refused with why."""
    take, refused = [], []
    for pr in sorted(prs, key=lambda p: p.number):
        if pr.state != "OPEN":
            refused.append((pr, f"is {pr.state.lower()}"))
        elif pr.cross_repo:
            refused.append((pr, "is from a fork; a YOLO build signs only this repository's branches"))
        elif len(take) >= MAX_PRS:
            refused.append((pr, f"is past the first {MAX_PRS}"))
        else:
            take.append(pr)
    return take, refused


def branch_name(now: dt.datetime) -> str:
    return PREFIX + now.astimezone(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def expired(ref: str, now: dt.datetime, keep: dt.timedelta = YOLO_KEEP) -> bool:
    """An ios-yolo/<stamp> branch older than keep; a name this script did not make is never expired."""
    m = re.fullmatch(r"(?:refs/heads/)?" + re.escape(PREFIX) + r"(\d{8}T\d{6}Z)", ref)
    if not m:
        return False
    made = dt.datetime.strptime(m.group(1), "%Y%m%dT%H%M%SZ").replace(tzinfo=dt.timezone.utc)
    return now - made > keep


def summary(stack: Stack, branch: str, dispatched: bool, refused: list[tuple[PullRequest, str]]) -> str:
    lines = ["## iPhone YOLO build", ""]
    if stack.included:
        lines.append(f"`{BASE}` {stack.base[:12]} + " + " ".join(f"#{p.number}" for p in stack.included)
                     + f" = `{stack.head[:12]}` on `{branch}`")
        lines.append("")
        lines += [f"- #{p.number} {p.title}" for p in stack.included]
    else:
        lines.append("Nothing to build: no PR stacked.")
    for pr, why in [*refused, *stack.dropped]:
        lines.append(f"- left out #{pr.number}: {why}")
    lines.append("")
    lines.append("Dispatched to cmux INTERNAL; TestFlight installs it, and the next nightly INTERNAL build replaces it."
                 if dispatched else "Not dispatched.")
    return "\n".join(lines) + "\n"


# ---- git ----

def git(*args: str, check: bool = True, input_text: str | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(["git", *args], capture_output=True, text=True, check=check, input=input_text)


def build_stack(base: str, prs: list[PullRequest]) -> Stack:
    """Merge prs in order onto base in the current clone (detached); a PR that conflicts is left out."""
    git("checkout", "--quiet", "--force", "--detach", base)
    stack = Stack(base=base)
    for pr in prs:
        merged = git("-c", "user.name=cmux iPhone YOLO", "-c", "user.email=noreply@cmux.dev",
                     "merge", "--no-ff", "--no-edit", "-m", MERGE_SUBJECT.format(number=pr.number),
                     "-m", pr.title, pr.sha, check=False)
        if merged.returncode != 0:
            conflicted = git("diff", "--name-only", "--diff-filter=U", check=False).stdout.split()
            git("merge", "--abort", check=False)
            why = ("conflicts with feat-cmux-next or an earlier PR in the stack"
                   + (f" ({', '.join(conflicted[:5])})" if conflicted else ""))
            stack.dropped.append((pr, why))
            continue
        stack.included.append(pr)
    stack.head = git("rev-parse", "HEAD").stdout.strip()
    return stack


# ---- GitHub ----

def gh(*args: str, input_text: str | None = None, token: str | None = None) -> str:
    """gh, failing loudly: a refused call prints GitHub's reason (run 46080212141, 2026-11-27, failed the ref create
    with only "exit status 1" because stderr was captured and dropped)."""
    env = {**os.environ, "GH_TOKEN": token} if token else None
    done = subprocess.run(["gh", *args], capture_output=True, text=True, check=False, input=input_text, env=env)
    if done.returncode != 0:
        print(f"yolo: gh {' '.join(args[:4])} failed ({done.returncode}): {done.stderr.strip()[-2000:]}",
              file=sys.stderr)
        raise subprocess.CalledProcessError(done.returncode, ["gh", *args], done.stdout, done.stderr)
    return done.stdout


PR_FIELDS = "number title headRefOid isCrossRepository state"


def dispatch_builder(sha: str, base: str, **seams) -> None:
    """The nightly trigger's dispatch (ios_internal_builder.cmd_dispatch): waits out a spent API limit and tries
    GH_FALLBACK_TOKEN, where a bare `gh workflow run` lost a pushed stack to one 403 (run 46103940180, 2026-11-28:
    "API rate limit exceeded for installation"). Raises when it never got through, so the job stays red."""
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import ios_internal_builder as builder
    if builder.cmd_dispatch(sha, base, **seams) != 0:
        raise RuntimeError(f"yolo: the builder dispatch of {sha[:12]} never got through")


def read_prs(numbers: list[int] | None) -> list[PullRequest]:
    owner, name = REPO.split("/")
    if numbers is None:
        query = ("query($q:String!){search(query:$q,type:ISSUE,first:50){nodes{... on PullRequest{%s}}}}" % PR_FIELDS)
        data = json.loads(gh("api", "graphql", "-f", f"query={query}",
                             "-f", f"q=repo:{REPO} is:pr is:open label:{LABEL} base:{BASE}"))
        nodes = data["data"]["search"]["nodes"]
    else:
        query = ("query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){%s}}}"
                 % PR_FIELDS)

        def _fetch_pr(n: int) -> dict:
            data = json.loads(gh("api", "graphql", "-f", f"query={query}", "-f", f"o={owner}", "-f", f"r={name}",
                                 "-F", f"n={n}"))
            node = data["data"]["repository"]["pullRequest"]
            if node is None:
                raise SystemExit(f"yolo: #{n} is not a pull request in {REPO}")
            return node

        if len(numbers) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(numbers))) as pool:
                nodes = [fut.result() for fut in [pool.submit(_fetch_pr, n) for n in numbers]]
        else:
            nodes = [_fetch_pr(n) for n in numbers]
    return [PullRequest(number=n["number"], title=n["title"], sha=n["headRefOid"],
                        cross_repo=bool(n["isCrossRepository"]), state=n["state"]) for n in nodes if n]


def push_branch(branch: str, base: str, head: str) -> None:
    """Create the branch at base through the API, then fast-forward it: a new branch pushed with the job token is
    compared with main's workflows and refused; created at base, the push carries only the stacked PRs
    (next_batch.py's push does the same)."""
    token = os.environ.get("YOLO_PUSH_TOKEN") or os.environ.get("GH_TOKEN", "")
    gh("api", "-X", "POST", f"repos/{REPO}/git/refs", "--input", "-",
       input_text=json.dumps({"ref": f"refs/heads/{branch}", "sha": base}), token=token or None)
    auth = []
    if token:
        import base64
        basic = base64.b64encode(f"x-access-token:{token}".encode()).decode()
        auth = ["-c", f"http.https://github.com/.extraheader=AUTHORIZATION: basic {basic}"]
    git(*auth, "push", "--quiet", "origin", f"{head}:refs/heads/{branch}")


def prune(now: dt.datetime) -> list[str]:
    try:
        refs = json.loads(gh("api", f"repos/{REPO}/git/matching-refs/heads/{PREFIX}"))
    except (subprocess.CalledProcessError, json.JSONDecodeError):
        return []
    expired_refs = [r.get("ref", "") for r in refs if expired(r.get("ref", ""), now)]

    def _delete_ref(ref: str) -> str | None:
        try:
            gh("api", "-X", "DELETE", f"repos/{REPO}/git/{ref}")
            return ref
        except subprocess.CalledProcessError:
            return None

    if len(expired_refs) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(expired_refs))) as pool:
            deleted = [fut.result() for fut in [pool.submit(_delete_ref, ref) for ref in expired_refs]]
    else:
        deleted = [_delete_ref(ref) for ref in expired_refs]
    return [ref for ref in deleted if ref is not None]


def tell_dropped(dropped: list[tuple[PullRequest, str]], run_url: str) -> None:
    def _comment(item: tuple[PullRequest, str]) -> None:
        pr, why = item
        try:
            gh("pr", "comment", str(pr.number), "-R", REPO,
               "--body", f"iPhone YOLO build left this PR out: it {why}. Merge {BASE} into it and relabel "
                         f"`{LABEL}` (or dispatch the build again) to put it in. Run: {run_url}")
        except subprocess.CalledProcessError as error:
            print(f"yolo: could not comment on #{pr.number}: {error.stderr.strip()[-200:]}", file=sys.stderr)

    if len(dropped) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(dropped))) as pool:
            for fut in [pool.submit(_comment, item) for item in dropped]:
                fut.result()
    else:
        for item in dropped:
            _comment(item)


def cmd_run(prs_text: str, dry_run: bool) -> int:
    numbers = parse_numbers(prs_text) if prs_text.strip() else None
    prs = read_prs(numbers)
    take, refused = choose(prs)
    pr_head_ref.fetch_pull_heads(
        lambda specs: git("fetch", "--quiet", "--no-tags", "origin", *specs),
        [f"+refs/heads/{BASE}:refs/remotes/origin/{BASE}",
         *[pr_head_ref.spec(p.number, f"refs/ios-yolo/pr/{p.number}") for p in take]],
        {p.number: p.sha for p in take})
    base = git("rev-parse", f"refs/remotes/origin/{BASE}").stdout.strip()
    stack = build_stack(base, take)
    now = dt.datetime.now(dt.timezone.utc)
    branch = branch_name(now)
    run_url = f"{os.environ.get('GITHUB_SERVER_URL', 'https://github.com')}/{REPO}/actions/runs/" \
              f"{os.environ.get('GITHUB_RUN_ID', '0')}"
    dispatched = False
    if stack.included and not dry_run:
        push_branch(branch, base, stack.head)
        dispatch_builder(stack.head, base)
        dispatched = True
        if stack.dropped:
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                prune_fut = pool.submit(prune, now)
                tell_fut = pool.submit(tell_dropped, stack.dropped, run_url)
                prune_fut.result()
                tell_fut.result()
        else:
            prune(now)
    elif not dry_run and stack.dropped:
        tell_dropped(stack.dropped, run_url)
    text = summary(stack, branch, dispatched, refused)
    print(text)
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a") as fh:
            fh.write(text)
    if not stack.included and not dry_run:
        # Nothing stacked (every PR conflicted, was refused, or none is labelled) is the request's outcome, not a
        # broken build: each left-out PR was told above and the summary says why. A failure here was a red on
        # feat-cmux-next that no later run could clear, since push runs skip this job (run 46581173792,
        # 2026-12-01: #70569 conflicted, the job exited 1 and stayed NOW's base red). Warn instead.
        print("::warning title=iPhone YOLO::Nothing to build: no PR stacked, nothing dispatched (see the summary).")
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--prs", default="", help="PR numbers; empty takes every open PR labelled ios-yolo")
    r.add_argument("--dry-run", action="store_true", help="stack only: no push, dispatch or comment")
    args = parser.parse_args(argv)
    return cmd_run(args.prs, args.dry_run)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
