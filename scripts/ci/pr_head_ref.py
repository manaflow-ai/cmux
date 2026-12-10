"""Fetch a pull request's head when GitHub has no refs/pull/N/head: the one place a PR head is fetched.

GitHub can leave an open PR with refs/pull/N/merge and no refs/pull/N/head. Every fetch that names the missing ref then
fails "fatal: couldn't find remote ref refs/pull/N/head", on each retry and on a rerun: cmux run 48388177307 (#78672,
2026-12-09, the hot verify plan, twice), cmux-infra#3595 (2026-12-09, land-judge read it `unreadable` for 40+ min),
and 5 of 9097 open cmux PRs that day. In a fetch of many PR heads one missing ref fails them all.

fetch_pull_heads() runs a caller's own fetch, and when git names a missing refs/pull/N/head it fetches again with that
refspec's source swapped for the head commit the caller knows (GitHub serves a reachable commit by its full id), or
without it when the caller knows none. The common case costs nothing: no ls-remote first, one fetch.

tools/pr_head_ref.py is the source; cmux/scripts/ci/pr_head_ref.py is its byte copy for cmux's CI (cmux-infra's cmux/
tree is what cmux CI overlays). Detector: tools/test_pr_head_ref.py fails on any refs/pull/{N}/head written outside
this module unless its line says `pr-head-ref: <why>` (a read, a message), and on a byte copy that drifted.
"""
from __future__ import annotations

import re
import subprocess
from typing import Any, Callable, Iterable, Mapping

SHA_RE = re.compile(r"[0-9a-f]{40}")
SPEC_RE = re.compile(r"^(\+?)refs/pull/(\d+)/head(:.*)?$")
MISSING_RE = re.compile(r"couldn't find remote ref refs/pull/(\d+)/head")
TRIES = 8  # git names one missing ref per failure; a batch with more than this many missing is left failed


def spec(number: int | str, dest: str = "") -> str:
    """PR NUMBER's head refspec: `+refs/pull/N/head:DEST`, or the bare source with no DEST."""
    n = int(number)
    return f"+refs/pull/{n}/head:{dest}" if dest else f"refs/pull/{n}/head"


def missing(text: str) -> set[int]:
    """The PR numbers whose refs/pull/N/head git said the remote does not have."""
    return {int(n) for n in MISSING_RE.findall(text or "")}


def swap(specs: Iterable[str], gone: set[int], heads: Mapping[int, str] | None) -> list[str]:
    """SPECS with each refs/pull/N/head of GONE fetched by its head commit instead (HEADS[N]), or dropped."""
    out = []
    for item in specs:
        m = SPEC_RE.match(item)
        if not m or int(m[2]) not in gone:
            out.append(item)
            continue
        sha = str((heads or {}).get(int(m[2])) or "").lower()
        if SHA_RE.fullmatch(sha):
            out.append(f"{m[1]}{sha}{m[3] or ''}")
    return out


def _text(result: Any) -> str:
    if isinstance(result, subprocess.CompletedProcess):
        return f"{result.stderr or ''}\n{result.stdout or ''}" if result.returncode else ""
    if isinstance(result, tuple) and result and isinstance(result[0], int):
        return " ".join(str(x) for x in result[1:]) if result[0] else ""
    if isinstance(result, str):
        return result
    return ""


def fetch_pull_heads(fetch: Callable[[list[str]], Any], specs: Iterable[str],
                     heads: Mapping[int, str] | None = None, tries: int = TRIES) -> Any:
    """FETCH(specs) as the caller runs it, again with each refs/pull/N/head git says is missing swapped (swap()).

    FETCH returns a CompletedProcess, an (rc, ...) tuple whose later items hold git's stderr, or a str that is the
    failure ("" on success), or raises with git's stderr in the message; the last one's answer is returned (or
    raised). A fetch whose refspecs would end up empty is not run: the first failure stands."""
    specs = list(specs)
    for _ in range(max(1, tries)):
        error: BaseException | None = None
        try:
            result = fetch(specs)
            text = _text(result)
        except (Exception, SystemExit) as caught:  # noqa: BLE001 - re-raised below unless it names a missing ref
            error, result = caught, None
            text = " ".join(str(x or "") for x in (caught, getattr(caught, "stderr", ""), getattr(caught, "output", "")))
        gone = missing(text)
        retry = swap(specs, gone, heads) if gone else specs
        if not gone or retry == specs or not retry:
            if error is not None:
                raise error
            return result
        specs = retry
    if error is not None:
        raise error
    return result
