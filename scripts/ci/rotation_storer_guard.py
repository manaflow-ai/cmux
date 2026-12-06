#!/usr/bin/env python3
"""Refuse a credential rotation that nobody present can finish storing.

A rotation has two halves. Setting the new password in Stack, or putting a new token on a Worker, takes effect the
moment it runs. Storing the sealed copy where its other consumers read it (`sealed_secrets.py put`,
docs/ci-sealed-secrets.md) needs an account with secrets write on the storing repository, which no bot, App or lane
holds. So a rotation dispatched by something that cannot store the result signs every consumer out until a person
notices: cmux run 46317135814 (2026-11-29 22:19Z, quota-goblin-9008[bot], cloud-capture-provision.yml) rotated the
staging capture account, nobody stored the bundle, and every development synthetic probe failed sign-in (HTTP 400)
from 22:20Z (cmuxterm-hq docs/handbook/rotation-with-no-one-to-store-it.md).

Every workflow that rotates and leaves a sealed half runs this as a step before the rotation
(tests/test_rotation_storer_guard.py refuses one that does not). It exits 1, having changed nothing, when:
  - the dispatcher (github.triggering_actor) is a bot or App (`NAME[bot]`), or
  - GitHub says the dispatcher's role on the storing repository is below admin (only an admin, or an owner, writes
    environment and repository secrets), so `put` would be refused to them.
When GitHub will not say (the storing repository is another one this job's token cannot read), only the bot check
applies, and the log says so. The store repository comes from --store-repo, or from cloud_capture_provision.py's
TARGETS with --capture-target.

Usage (in a workflow step, before the rotation):
  ACTOR=${{ github.triggering_actor }} GH_TOKEN=${{ github.token }} \
    python3 scripts/ci/rotation_storer_guard.py --store-repo manaflow-ai/cmux --what "INTERNAL_TOKEN"
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.request

API = "https://api.github.com"
# Roles that may write a repository's or an environment's secrets.
STORER_ROLES = {"admin"}


def is_bot(actor: str) -> bool:
    return actor.endswith("[bot]")


def role_on(repo: str, actor: str, token: str, opener=None) -> str | None:
    """The actor's role on repo (admin, maintain, write, triage, read, none), or None when GitHub will not say."""
    if not token:
        return None
    opener = opener or urllib.request.urlopen
    req = urllib.request.Request(f"{API}/repos/{repo}/collaborators/{actor}/permission", headers={
        "Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "rotation-storer-guard"})
    try:
        with opener(req, timeout=20) as resp:
            body = json.load(resp)
    except urllib.error.HTTPError as e:
        # 404 is both "not a collaborator" and "this token cannot see that repository": GitHub does not say which.
        print(f"rotation-storer-guard: GitHub answered HTTP {e.code} for {actor}'s role on {repo}", file=sys.stderr)
        return None
    except (urllib.error.URLError, OSError, ValueError) as e:
        print(f"rotation-storer-guard: could not read {actor}'s role on {repo}: {e}", file=sys.stderr)
        return None
    role = body.get("role_name") or body.get("permission")
    return role if isinstance(role, str) and role else None


def verdict(actor: str, store_repo: str, what: str, role: str | None) -> tuple[bool, str]:
    """(allowed, message). Pure, so the test covers every branch without GitHub."""
    nothing = "Nothing was rotated."
    next_step = (f"Next step: a person with admin on {store_repo} dispatches it and runs "
                 f"`python3 scripts/ci/sealed_secrets.py put` on its sealed-secrets artifact in the same sitting "
                 f"(docs/ci-sealed-secrets.md). Read-only and grant-only modes stay open to bots.")
    if not actor:
        return False, f"no dispatcher named (github.triggering_actor is empty), so nobody is known to store {what}. {nothing} {next_step}"
    if is_bot(actor):
        return False, (f"{actor} is a bot: it can rotate {what} but cannot store the sealed copy in {store_repo} "
                       f"(no App or lane holds secrets write), so every consumer would sign in with the old value "
                       f"until a person noticed (cmux run 46317135814). {nothing} {next_step}")
    if role is None:
        return True, (f"{actor} is a person; GitHub did not say their role on {store_repo}, so the store check is "
                      f"theirs: run `sealed_secrets.py put` on this run's bundle now")
    if role not in STORER_ROLES:
        return False, (f"{actor}'s role on {store_repo} is {role}, and only admin writes its secrets, so the new "
                       f"{what} would be made with nobody here able to store it. {nothing} {next_step}")
    return True, f"{actor} is {role} on {store_repo}: they store {what} with `sealed_secrets.py put` from this run"


def store_repo_for(capture_target: str) -> str:
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import cloud_capture_provision as provision  # noqa: PLC0415

    if capture_target not in provision.TARGETS:
        raise SystemExit(f"rotation-storer-guard: unknown capture target {capture_target!r}")
    return provision.TARGETS[capture_target].repo


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    where = ap.add_mutually_exclusive_group(required=True)
    where.add_argument("--store-repo", help="OWNER/REPO whose secrets receive the sealed bundle")
    where.add_argument("--capture-target", help="a cloud_capture_provision.py target; its store repository")
    ap.add_argument("--what", required=True, help="the credential, by name only (never a value)")
    args = ap.parse_args(argv)
    store_repo = args.store_repo or store_repo_for(args.capture_target)
    actor = os.environ.get("ACTOR", "").strip()
    role = None if (not actor or is_bot(actor)) else role_on(store_repo, actor, os.environ.get("GH_TOKEN", ""))
    ok, message = verdict(actor, store_repo, args.what, role)
    if ok:
        print(f"rotation-storer-guard: {message}")
        return 0
    print(f"::error::{message}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
