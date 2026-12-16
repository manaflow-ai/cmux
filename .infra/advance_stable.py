#!/usr/bin/env python3
"""Move cmux-infra's `stable` branch: the ref every cmux CI job reads its scripts and guard tests from.

Leo, 2026-12-08: "man ok i want us to not need ot rely on this tho" and "we should have better solutions which dont
require this sync ceremony". Replaces the retired pin bump: no PR in cmux, no pin there. cmux's jobs run cmux/infra_overlay.py,
which reads `stable` at job start, so this ref is the one switch for what cmux CI runs.

  main(["--sha", SHA])          fast-forward `stable` to SHA when the cmux-guards push run at SHA passed
  main(["--rollback", SHA])     point `stable` at SHA (any earlier commit); the guard verdict is not asked

A library: the only caller is `publish_stable.py move --ref stable` (RFD 0284 amendment 2: one writer, which runs the
public scan first and then calls main here).

The canary is cmux-guards: it runs this tree's cmux/ over a checkout of cmux's feat-cmux-next, so a candidate that
disagrees with cmux's workflows or its other tests is red there and never becomes `stable`. Guards run on every
push to main (cmux-guards.yml); .github/workflows/cmux-stable.yml calls this when one finishes green. Skipped or
cancelled runs are no verdict: the next push's green run moves `stable` past them. `stable` only moves forward on
the advance path (a non-fast-forward is refused), and a rollback is one dispatch of cmux-stable.yml with `rollback`.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.request

REPO = os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux-infra")
BRANCH = "stable"
WORKFLOW = "cmux-guards.yml"


def api(method: str, path: str, body: dict | None = None) -> tuple[int, dict]:
    req = urllib.request.Request(
        f"https://api.github.com/repos/{REPO}/{path}", method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": f"Bearer {os.environ['GITHUB_TOKEN']}", "Accept": "application/vnd.github+json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def guards_passed(sha: str) -> bool:
    st, d = api("GET", f"actions/workflows/{WORKFLOW}/runs?head_sha={sha}&event=push&per_page=20")
    return st == 200 and any(r["head_sha"] == sha and r["status"] == "completed" and r["conclusion"] == "success"
                             for r in d.get("workflow_runs", []))


class RefReadError(Exception):
    """GitHub could not establish the current ref or its relationship to the candidate."""


def current() -> str | None:
    st, d = api("GET", f"git/ref/heads/{BRANCH}")
    if st == 404:
        return None
    sha = (d.get("object") or {}).get("sha")
    if st != 200 or not isinstance(sha, str) or not sha:
        raise RefReadError(f"cannot read {BRANCH} (HTTP {st})")
    return sha


def is_ahead(base: str, head: str) -> bool:
    st, d = api("GET", f"compare/{base}...{head}")
    relation = d.get("status")
    if st != 200 or relation not in ("ahead", "identical", "behind"):
        raise RefReadError(f"cannot establish {base}...{head} ancestry (HTTP {st}, status {relation})")
    return relation == "ahead"


def move(cur: str | None, sha: str, force: bool) -> int:
    # A non-forced PATCH still checks the live ref if another publisher won the race.
    if cur is None:
        st, d = api("POST", "git/refs", {"ref": f"refs/heads/{BRANCH}", "sha": sha})
        ok = st == 201
    else:
        st, d = api("PATCH", f"git/refs/heads/{BRANCH}", {"sha": sha, "force": force})
        ok = st == 200
    print(f"stable {cur or '(none)'} -> {sha}" if ok else f"advance_stable: ref update refused ({st}): {d}")
    return 0 if ok else 1


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--sha")
    g.add_argument("--rollback")
    a = ap.parse_args(argv)
    try:
        cur = current()
        if a.rollback:
            return move(cur, a.rollback, force=True)
        if cur == a.sha or (cur and not is_ahead(cur, a.sha)):
            print(f"stable {cur} already includes {a.sha}")
            return 0
    except RefReadError as error:
        print(f"advance_stable: {error}", file=sys.stderr)
        return 1
    if not guards_passed(a.sha):
        print(f"advance_stable: no passed cmux-guards push run at {a.sha}: stable stays at {cur}")
        return 1
    return move(cur, a.sha, force=False)

