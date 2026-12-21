#!/usr/bin/env python3
"""Every commit of a pull request has an author who can sign manaflow-ai/cmux's CLA.

usage: commit_authors.py --api FILE      the pull request's commits as GitHub lists them
                                         (GET repos/OWNER/REPO/pulls/N/commits, one JSON array or one per page)
       commit_authors.py --commits RANGE the commits of a git range (the depth-2 checkout's HEAD^1..HEAD^2)

The local commit-msg hook refuses these authors, but `git commit-tree`, the Git Data API and
CLA_AUTHOR_CHECK=0 all skip it. A pull request then carries a commit whose author can never sign:
cmux#79612 and cmux#79713 (2026-12-10), authored as a GitHub App bot. This check reads the commits
GitHub holds, so no client-side skip gets past it.

Refused: a GitHub App bot (NAME[bot]@users.noreply.github.com) other than ALLOWED_BOTS,
<noreply@anthropic.com> (the account "claude", which never signs), and an address whose domain has no dot
(a test fixture's identity). A merge commit by such an author passes only when it is clean: two parents and a tree
equal to `git merge-tree --write-tree` of them (glaeda land's local merge of the base in a repository that takes no
update-branch, cmux#79806 at 831bf99, adds no authored change). A merge that resolves a conflict or carries any other
change is that author's content and is refused, so the exemption cannot carry code past the CLA. A merge by a person who
can sign passes as before. Exit 1 when any commit is refused.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time

# Bots whose commits the CLA check exempts and whose changes are generated, never written by an agent.
ALLOWED_BOTS = {"dependabot[bot]", "github-actions[bot]", "renovate[bot]"}
BOT = re.compile(r"^\d+\+(?P<name>[^@]+\[bot\])@users\.noreply\.github\.com$", re.IGNORECASE)
FIX = "re-commit it as the lane's author (wt new sets it in the checkout), keep the Co-Authored-By trailer, and push a new branch"


def refusal(email: str) -> str | None:
    email = (email or "").strip().lower()
    m = BOT.match(email)
    if m:
        return None if m.group("name") in ALLOWED_BOTS else f"a GitHub App bot ({m.group('name')}) cannot sign the CLA"
    if email == "noreply@anthropic.com":
        return "<noreply@anthropic.com> is the account claude, which never signs the CLA"
    if "@" not in email or "." not in email.rsplit("@", 1)[1]:
        return f"<{email}> is no person's address (a test fixture's identity)"
    return None


def from_api(path: str) -> list[dict]:
    text = open(path).read().strip()
    pages = []
    dec = json.JSONDecoder()
    i = 0
    while i < len(text):  # `gh api --paginate` writes one array per page, back to back
        page, i = dec.raw_decode(text, i)
        pages.extend(page)
        while i < len(text) and text[i].isspace():
            i += 1
    return [{"sha": c["sha"], "name": c["commit"]["author"]["name"], "email": c["commit"]["author"]["email"],
             "parents": [p["sha"] for p in c.get("parents") or []]} for c in pages]


def from_git(rng: str) -> list[dict]:
    out = subprocess.run(["git", "log", "--format=%H%x00%an%x00%ae%x00%P", rng], check=True,
                         capture_output=True, text=True).stdout
    commits = []
    for line in out.splitlines():
        sha, name, email, _ = line.split("\0")
        commits.append({"sha": sha, "name": name, "email": email, "parents": parent_shas(sha)})
    return commits


def parent_shas(sha: str) -> list[str]:
    """The parents the commit object names. %P reads none for a commit at a shallow clone's boundary, so the depth-2
    checkout's PR head, the lander's merge of the base, read as a bot's own commit (cmux#79529, run 48643143791, when
    the commits API was rate-limited); the raw object keeps its parent lines."""
    raw = subprocess.run(["git", "cat-file", "commit", sha], check=True, capture_output=True, text=True).stdout
    return [line.split()[1] for line in raw.split("\n\n", 1)[0].splitlines() if line.startswith("parent ")]


def git(*args: str) -> str | None:
    res = subprocess.run(["git", *args], capture_output=True, text=True)
    return res.stdout.strip() if res.returncode == 0 else None


def merge_base(p1: str, p2: str) -> str | None:
    """The merge base: from local history, else GitHub's compare (the depth-2 checkout holds no history)."""
    base = git("merge-base", p1, p2)
    if base:
        return base
    repo = os.environ.get("GITHUB_REPOSITORY")
    if not repo:
        return None
    # GH_TOKEN runs out under load (cmux#79369); GH_TOKEN_FALLBACK has its own rate pool.
    tokens = [t for t in (os.environ.get("GH_TOKEN"), os.environ.get("GH_TOKEN_FALLBACK")) if t] or [None]
    for token in tokens:
        env = dict(os.environ, GH_TOKEN=token) if token else None
        res = subprocess.run(["gh", "api", f"repos/{repo}/compare/{p1}...{p2}", "--jq", ".merge_base_commit.sha"],
                             capture_output=True, text=True, env=env)
        out = res.stdout.strip()
        if res.returncode == 0 and re.fullmatch(r"[0-9a-f]{40}", out):
            return out
    return None


def fetch_depth() -> list[str]:
    """--depth=1 only in an already shallow checkout (the CI one): in a full clone it would write .git/shallow and
    truncate history for every worktree sharing it (tests/test_ci_no_shallow_dev_fetch.py)."""
    return ["--depth=1"] if git("rev-parse", "--is-shallow-repository") == "true" else []


FETCH_WAITS = (2, 5)  # seconds before the second and third try


def first_error(res: subprocess.CompletedProcess) -> str:
    """git's first fatal or error line (the one naming the cause), else its last line, else the exit code."""
    lines = [line.strip() for line in res.stderr.splitlines() if line.strip()]
    named = [line for line in lines if line.startswith(("fatal:", "error:"))]
    return (named or lines or [f"exit {res.returncode}"])[0 if named else -1]


def missing(commits: list[str]) -> list[str]:
    return [c for c in commits if git("cat-file", "-e", f"{c}^{{commit}}") is None]


def _fetch_waits() -> tuple[float, ...]:
    raw = os.environ.get("CMUX_COMMIT_AUTHORS_FETCH_WAITS", "").strip()
    if not raw:
        return FETCH_WAITS
    try:
        waits = tuple(float(part) for part in raw.split(",") if part.strip())
    except ValueError:
        return FETCH_WAITS
    return waits if waits and all(0.0 <= w <= 60.0 for w in waits) else FETCH_WAITS


def fetch(commits: list[str]) -> str | None:
    """Fetch what the checkout lacks; None once every commit is here, else git's last error line.

    The linux job runs its steps side by side in one checkout, so a fetch can find another git's lock and fail at
    once: it is tried three times."""
    err = ""
    for wait in (0, *_fetch_waits()):
        want = missing(commits)
        if not want:
            return None
        if wait > 0:
            time.sleep(wait)
        res = subprocess.run(["git", "fetch", "--no-recurse-submodules", "-q", "--no-tags", *fetch_depth(), "origin",
                              *want], capture_output=True, text=True, timeout=60)
        err = first_error(res)
    return None if not missing(commits) else err


def unclean_merge(sha: str, parents: list[str]) -> str | None:
    """None when the merge adds nothing beyond its parents: its tree is what git merges them to with no conflict.

    A commit that cannot be read is no conflict: the merge is still refused, as not shown clean, with git's error
    (cmux#80974 and cmux#80985, 2026-12-12: four merges touching no file both parents changed read as conflicts)."""
    if len(parents) != 2:
        return f"a merge of {len(parents)} parents is not a clean two-parent merge"
    err = fetch([sha, *parents])
    if err:
        return f"its commits could not be fetched ({err}), so it is not shown to be a clean merge"
    base = merge_base(*parents)
    if not base:
        return "its parents' merge base could not be read, so it is not shown to be a clean merge"
    err = fetch([base])
    if err:
        return f"its parents' merge base {base[:12]} could not be fetched ({err}), so it is not shown to be a clean merge"
    res = subprocess.run(["git", "merge-tree", "--write-tree", f"--merge-base={base}", *parents],
                         capture_output=True, text=True)
    tree = git("rev-parse", f"{sha}^{{tree}}")
    if res.returncode == 1:
        return "its parents do not merge cleanly, so it carries a conflict resolution"
    if res.returncode != 0 or not tree:
        why = first_error(res)
        return f"git merge-tree could not re-merge its parents ({why}), so it is not shown to be a clean merge"
    if res.stdout.split("\n", 1)[0].strip() != tree:
        return "its tree differs from the clean merge of its parents, so it carries its own change"
    return None


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--api", metavar="FILE")
    src.add_argument("--commits", metavar="RANGE")
    args = ap.parse_args(argv)
    commits = from_api(args.api) if args.api else from_git(args.commits)
    bad = 0
    for c in commits:
        why = refusal(c["email"])
        if why and len(c["parents"]) > 1:
            unclean = unclean_merge(c["sha"], c["parents"])
            why = f"a merge by an author who cannot sign: {unclean}" if unclean else None
        if why:
            bad += 1
            print(f"::error title=commit author::{c['sha'][:12]} by {c['name']} <{c['email']}>: {why}; {FIX}")
    print(f"commit authors: {len(commits)} commits, {bad} refused")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
