#!/usr/bin/env python3
"""Fail when a change adds an outbound site outside the egress gate, whatever the base's own state.

tests/test_egress_gate.py checks the whole tree against tests/egress_ungated.json. On a pull request into
feat-cmux-next it runs only in the "cmux-next CI guard group" job, which a pull request skips unless labeled
full-ci or ready-to-land, and there guards_new_reds.py excuses a step that is red on the base too. So once one
ungated site reached the base, the step was red on every later head and base alike, and each later site merged
as "not new": between 11-24 and 11-26 ten more reached feat-cmux-next that way (acpmux send_trace and
forum_hosted, cmux-git-cache, autocloud, mcp_servers, runnable links, machine state push and others).

This check compares the change with its own base, file by file, from git objects only (under a second): a file
whose count of any ungated form (test_egress_gate.FORMS) is higher on the merge than on the base fails, so a
red base never excuses a new site. A rename compares the new path with the old one. It runs in cmux-next fast
gates (scripts/ci/cmux_next_fast_gates.py) and in cmux-next-guards.yml's egress-new-sites job, which runs on every
pull request head into feat-cmux-next: fast-gates skips one under the land tier unless a merger dispatches it, so
#54956 merged two sites by hand with no fast-gates run.

Run it: python3 scripts/ci/egress_new_sites.py --base BASE_SHA --head MERGE_SHA [--repo DIR]
"""
from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
from test_egress_gate import COMPILED, GATES, sites_in  # noqa: E402
from test_outbound_hosts import SCAN  # noqa: E402
from test_classic_cloud_routes import in_scope  # noqa: E402

_GIT_OBJ_TYPES = (b"blob", b"tree", b"commit", b"tag")


def git(repo: Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True)


def changed(repo: Path, base: str, head: str) -> list[tuple[str | None, str]]:
    """(base path or None, head path) for every file BASE..HEAD adds, changes or renames into."""
    p = git(repo, "diff", "--name-status", "-z", "-M", base, head)
    if p.returncode != 0:
        raise RuntimeError(p.stderr.decode(errors="replace"))
    parts = [x for x in p.stdout.decode().split("\0")]
    out: list[tuple[str | None, str]] = []
    i = 0
    while i < len(parts) and parts[i]:
        status = parts[i]
        if status[0] in "RC":
            out.append((parts[i + 1], parts[i + 2]))
            i += 3
        else:
            path = parts[i + 1]
            if status[0] != "D":
                out.append((path if status[0] != "A" else None, path))
            i += 2
    return out


def scanned(rel: str) -> bool:
    return Path(rel).suffix in COMPILED and in_scope(rel, SCAN) and not rel.startswith(GATES)


def sites_at(repo: Path, rev: str, rel: str | None) -> dict[str, int]:
    if rel is None:
        return {}
    p = git(repo, "show", f"{rev}:{rel}")
    if p.returncode != 0:
        return {}
    return sites_in(p.stdout.decode("utf-8", errors="replace"), rel)


def _read_blobs_batch(repo: Path, specs: list[str]) -> dict[str, str | None]:
    """Read many `<rev>:<rel>` blobs in one `git cat-file --batch` call instead of spawning `git show` per file."""
    unique = list(dict.fromkeys(specs))
    if not unique:
        return {}
    batch_specs = [s for s in unique if "\n" not in s and "\r" not in s]
    result: dict[str, str | None] = {}
    if batch_specs:
        payload = "".join(f"{s}\n" for s in batch_specs).encode("utf-8")
        proc = subprocess.run(
            ["git", "-C", str(repo), "cat-file", "--batch"],
            input=payload,
            capture_output=True,
        )
        if proc.returncode == 0:
            stdout = proc.stdout
            pos = 0
            n = len(stdout)
            for s in batch_specs:
                if pos >= n:
                    result[s] = None
                    continue
                nl = stdout.find(b"\n", pos)
                if nl < 0:
                    result[s] = None
                    pos = n
                    continue
                header = stdout[pos:nl]
                pos = nl + 1
                parts = header.split(b" ")
                if len(parts) == 3 and parts[1] in _GIT_OBJ_TYPES and parts[2].isdigit():
                    size = int(parts[2])
                    body = stdout[pos:pos + size]
                    pos += size + 1
                    if parts[1] == b"blob":
                        result[s] = body.decode("utf-8", errors="replace")
                    else:
                        result[s] = None
                else:
                    result[s] = None
    for s in unique:
        if s not in result:
            p = git(repo, "show", s)
            result[s] = p.stdout.decode("utf-8", errors="replace") if p.returncode == 0 else None
    return result


_DEFAULT_GIT = git
_DEFAULT_SITES_AT = sites_at


def new_sites(repo: Path, base: str, head: str) -> list[str]:
    pairs = [(old, new) for old, new in changed(repo, base, head) if scanned(new)]
    if not pairs:
        return []
    blobs: dict[str, str | None] | None = None
    if git is _DEFAULT_GIT and sites_at is _DEFAULT_SITES_AT:
        specs: list[str] = []
        for old, new in pairs:
            if old is not None and scanned(old):
                specs.append(f"{base}:{old}")
            specs.append(f"{head}:{new}")
        blobs = _read_blobs_batch(repo, specs)
    out = []
    for old, new in pairs:
        old_rel = old if old is None or scanned(old) else None
        if blobs is not None:
            before_text = blobs.get(f"{base}:{old_rel}") if old_rel is not None else None
            before = sites_in(before_text, old_rel) if (before_text is not None and old_rel is not None) else {}
            after_text = blobs.get(f"{head}:{new}")
            after = sites_in(after_text, new) if after_text is not None else {}
        else:
            before = sites_at(repo, base, old_rel)
            after = sites_at(repo, head, new)
        for form in sorted(after):
            n, was = after[form], before.get(form, 0)
            if n > was:
                out.append(f"{new}: {n - was} new {form} site(s) outside the egress gate: make the client through "
                           "the gate (cmux_egress in Rust, CmuxEgress in Swift; docs/privacy.md, Egress gate) "
                           "instead of by hand")
    return out


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--base", required=True)
    ap.add_argument("--head", required=True)
    ap.add_argument("--repo", type=Path, default=ROOT)
    args = ap.parse_args(argv)
    found = new_sites(args.repo.resolve(), args.base, args.head)
    for line in found:
        print(f"::error title=egress gate::{line}", flush=True)
    if found:
        print(f"egress gate: {len(found)} new ungated site(s) against base {args.base}")
        return 1
    print("egress gate: no new ungated site")
    return 0


if __name__ == "__main__":
    sys.exit(main())
