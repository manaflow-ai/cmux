#!/usr/bin/env python3
"""Move this repository's ci-stable branch forward to a main commit whose cmux-guards run passed.

Leo, 2026-12-09, on CI fixes that reach NIGHTLY only once cmux copies scripts from here (the pin bump): "man ok i want
us to not need ot rely on this tho". cmux's workflows fetch cmux/scripts/ci from this repository at ci-stable when a job
starts (cmux's "Run cmux-infra's CI scripts" step, docs: cmux/README.md "Live ref"), so a fix here reaches cmux's
NIGHTLY as soon as ci-stable moves, with no cmux PR. ci-stable moves only:
  - to a commit on main whose cmux-guards run (every guard against cmux feat-cmux-next) passed: the bar the pin bump
    had, so the live ref is no less safe than the copy was;
  - forward: the update is sent with force false, so GitHub refuses one that is not a fast-forward, and an older run
    that finishes after a newer one leaves ci-stable where it is (newest wins).

A library: the only caller is `publish_stable.py move --ref ci-stable` (RFD 0284 amendment 2: one writer, which runs the
public scan first). cmux-guards.yml called this file directly until 2026-12-09 and moved ci-stable with no scan.
"""
from __future__ import annotations

import json
import os
import re
import urllib.error
import urllib.request
from typing import Callable

BRANCH = "ci-stable"
API = os.environ.get("GITHUB_API_URL", "https://api.github.com")
SHA_RE = re.compile(r"[0-9a-f]{40}")

Call = Callable[[str, str, dict | None], tuple[int, dict]]


def api_call(method: str, path: str, body: dict | None = None) -> tuple[int, dict]:
    req = urllib.request.Request(f"{API}{path}", method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": f"Bearer {os.environ['GITHUB_TOKEN']}",
                                          "Accept": "application/vnd.github+json",
                                          "X-GitHub-Api-Version": "2022-11-28"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except ValueError:
            return e.code, {}


def advance(repo: str, sha: str, call: Call = api_call) -> tuple[bool, str]:
    """(moved or already there or newer, what happened). False only when GitHub refused for another reason."""
    if not SHA_RE.fullmatch(sha):
        return False, f"not a full commit sha: {sha!r}"
    status, ref = call("GET", f"/repos/{repo}/git/ref/heads/{BRANCH}", None)
    if status == 404:
        status, doc = call("POST", f"/repos/{repo}/git/refs", {"ref": f"refs/heads/{BRANCH}", "sha": sha})
        return (status == 201, f"created {BRANCH} at {sha[:12]}" if status == 201
                else f"creating {BRANCH} answered HTTP {status}: {doc.get('message', '')}")
    if status != 200:
        return False, f"reading {BRANCH} answered HTTP {status}"
    at = str((ref.get("object") or {}).get("sha") or "")
    if at == sha:
        return True, f"{BRANCH} already at {sha[:12]}"
    status, doc = call("PATCH", f"/repos/{repo}/git/refs/heads/{BRANCH}", {"sha": sha, "force": False})
    if status == 200:
        return True, f"{BRANCH} {at[:12]} -> {sha[:12]}"
    if status == 422:
        # Not a fast-forward: ci-stable is already past this commit (a newer run won), or it left main's line. Read the
        # ref again first: the `at` read above can be stale. On 2026-12-14 the guards runs for e1d83852 and 070444c2
        # (its child) both started advance-ci-stable at 20:57:58Z; both read 3150f55f, 070444c2 moved first, and
        # e1d83852's PATCH answered 422. Compared with the stale 3150f55f ("behind": an ancestor, so a fast-forward)
        # it was judged "not an ancestor" and the job went red though a newer run had already moved ci-stable past it.
        status, ref = call("GET", f"/repos/{repo}/git/ref/heads/{BRANCH}", None)
        if status == 200:
            at = str((ref.get("object") or {}).get("sha") or "") or at
        if at == sha:
            return True, f"{BRANCH} already at {sha[:12]}"
        status, cmp = call("GET", f"/repos/{repo}/compare/{sha}...{at}", None)
        if status == 200 and cmp.get("status") in ("ahead", "identical"):
            return True, f"{BRANCH} at {at[:12]} is already past {sha[:12]}: left as is"
        return False, (f"{BRANCH} at {at[:12]} is not an ancestor of {sha[:12]} "
                       f"(compare: {cmp.get('status', status)}); not forced")
    return False, f"moving {BRANCH} answered HTTP {status}: {doc.get('message', '')}"

