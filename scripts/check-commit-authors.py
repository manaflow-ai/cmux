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
(a test fixture's identity). A merge commit is skipped: a base branch merged into the pull request
(the lander's update-branch) adds no authored change. Exit 1 when any commit is refused.
"""
import argparse
import json
import re
import subprocess
import sys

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
    while i < len(text):  # gh api --paginate writes one array per page, back to back
        page, i = dec.raw_decode(text, i)
        pages.extend(page)
        while i < len(text) and text[i].isspace():
            i += 1
    return [{"sha": c["sha"], "name": c["commit"]["author"]["name"], "email": c["commit"]["author"]["email"],
             "merge": len(c.get("parents") or []) > 1} for c in pages]


def from_git(rng: str) -> list[dict]:
    out = subprocess.run(["git", "log", "--format=%H%x00%an%x00%ae%x00%P", rng], check=True,
                         capture_output=True, text=True).stdout
    commits = []
    for line in out.splitlines():
        sha, name, email, _ = line.split("\0")
        commits.append({"sha": sha, "name": name, "email": email, "merge": parent_count(sha) > 1})
    return commits


def parent_count(sha: str) -> int:
    """The parents the commit object names. %P reads none for a commit at a shallow clone's boundary, so the depth-2
    checkout's PR head, the lander's merge of the base, read as a bot's own commit (cmux#79529, run 48643143791, when
    the commits API was rate-limited); the raw object keeps its parent lines."""
    raw = subprocess.run(["git", "cat-file", "commit", sha], check=True, capture_output=True, text=True).stdout
    return sum(1 for line in raw.split("\n\n", 1)[0].splitlines() if line.startswith("parent "))


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--api", metavar="FILE")
    src.add_argument("--commits", metavar="RANGE")
    args = ap.parse_args(argv)
    commits = from_api(args.api) if args.api else from_git(args.commits)
    bad = 0
    for c in commits:
        why = None if c["merge"] else refusal(c["email"])
        if why:
            bad += 1
            print(f"::error title=commit author::{c['sha'][:12]} by {c['name']} <{c['email']}>: {why}; {FIX}")
    print(f"commit authors: {len(commits)} commits, {bad} refused")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
