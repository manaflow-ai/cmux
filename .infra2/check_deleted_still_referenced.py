#!/usr/bin/env python3
"""Refuse a change here that deletes a cmux copy file (cmux/scripts/ci/**, cmux/tests/*) that cmux still names.

cmux-infra#3285 (2026-12-09, 2c02f666b) deleted cmux/scripts/ci/check_short_timeouts.py as "unreferenced" while
cmux's tests/test_short_timeout_guard.py loaded it by path. the retired sync_to_cmux deleted in cmux what this tree no longer
has or lists in infra-only.txt, so the next sync would have broken that guard. A deletion is a file gone between BASE
and HEAD, or a path newly listed in infra-only.txt. It is refused while any file of cmux's tree at a given rev
(feat-cmux-next and main) names its path, or, for a Python module, imports it by name; the manifest, the test registry
entries the sync deletes with a test, the file itself, files this change also deletes and the copy
files this tree has at HEAD (the sync writes them over cmux's; HEAD's text is judged below) do not count. Delete or repoint the reference in cmux first.

A file this change deletes outright is also refused while this repository's own tree at HEAD still names it: a file
under cmux/ that names its path or imports it by module name, or any file outside vendor/ that names its cmux/ path.
cmux-infra#3254 deleted owned_pool_rescue.py, queue_janitor.py and starved_labels.py while owned_pool_sources.py,
ci_health_report.py, python-test-lane-seconds.json and tools/cmux-names-ratchet.json still named them. cmux CI reads
this tree's cmux/ at ci-stable (RFD 0284), so it has to hold together on its own; no cmux-side fix reaches it. A line
that names another tree's file on purpose (cmux main's own copy, read with `git show`) carries `deleted-ref-ok:` and
why. A path only newly listed in infra-only.txt stays in this tree, so this tree may keep naming it.

  check_deleted_still_referenced.py --infra PATH [--base REV] [--head REV] --cmux PATH --cmux-rev REV...

Exit 1 with one line per refused path; 0 otherwise.
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

COPY = ("cmux/scripts/ci/", "cmux/tests/")  # what the retired sync_to_cmux wrote into cmux (its docstring, step 1)
INFRA_ONLY = "cmux/infra-only.txt"
MANIFEST = ".github/ci-infra.manifest"
EXEC_DIR = "tests/test-execution.d"  # the retired sync deleted a deleted test's entries here with it
# This tree's guard run list (cmux/guards.txt links to it); it names infra-only tests on purpose, cmux runs none of it.
GUARD_LIST = "tests/fixtures/ci_infra_guards.txt"

OK_MARK = "deleted-ref-ok:"  # a line that names another tree's file on purpose; honored in both trees


def git(repo: Path, *args: str, ok=(0,)) -> str:
    p = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, timeout=60)
    if p.returncode not in ok:
        raise SystemExit(f"git {' '.join(args)}: {p.stderr.strip()}")
    return p.stdout


def listed(repo: Path, rev: str) -> set[str]:
    text = git(repo, "show", f"{rev}:{INFRA_ONLY}", ok=(0, 128))
    return {line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")}


def deleted(infra: Path, base: str, head: str) -> set[str]:
    gone = git(infra, "diff", "--name-only", "--no-renames", "--diff-filter=D", base, head, "--", *COPY).split()
    paths = {p.removeprefix("cmux/") for p in gone}
    return paths | (listed(infra, head) - listed(infra, base))


def referrers(cmux: Path, rev: str, path: str, skip: set[str]) -> list[str]:
    # Fixed strings for the path; POSIX ERE (no \b: git's portable regex lacks it) for an import by module name.
    searches = [["-F", "-e", path]]
    if path.endswith(".py") and re.fullmatch(r"\w+", Path(path).stem):
        name, edge = Path(path).stem, "([^A-Za-z0-9_]|$)"
        searches.append(["-E", "-e", f"(^|[^A-Za-z0-9_.])import {name}{edge}", "-e", f"(^|[^A-Za-z0-9_.])from {name} import"])
    hits = set()
    for search in searches:
        out = git(cmux, "grep", "-n", "-I", *search, rev, "--", ".", f":!{MANIFEST}", f":!{EXEC_DIR}",
                  f":!{GUARD_LIST}", ok=(0, 1))
        for line in out.splitlines():
            parts = line.split(":", 3)  # rev:file:line:text
            if len(parts) == 4 and OK_MARK not in parts[3]:
                hits.add(parts[1])
    return sorted(h for h in hits if h != path and h not in skip)


OWN_SKIP = ("vendor/",)  # another repository's tree vendored here, linted in its own repository


def removed(infra: Path, base: str, head: str) -> set[str]:
    """Copy files this change deletes outright (not only lists in infra-only.txt), relative to cmux/."""
    gone = git(infra, "diff", "--name-only", "--no-renames", "--diff-filter=D", base, head, "--", *COPY).split()
    return {p.removeprefix("cmux/") for p in gone}


def own_referrers(infra: Path, head: str, path: str, skip: set[str]) -> list[str]:
    """Files of this tree at HEAD that still name a deleted copy file, outside lines marked OK_MARK."""
    searches = [(["-F", "-e", path], ["cmux/"]), (["-F", "-e", f"cmux/{path}"], ["."])]
    if path.endswith(".py") and re.fullmatch(r"\w+", Path(path).stem):
        name, edge = Path(path).stem, "([^A-Za-z0-9_]|$)"
        searches.append((["-E", "-e", f"(^|[^A-Za-z0-9_.])import {name}{edge}",
                          "-e", f"(^|[^A-Za-z0-9_.])from {name} import"], ["cmux/"]))
    hits = set()
    for search, where in searches:
        out = git(infra, "grep", "-n", "-I", *search, head, "--", *where, *(f":!{p}" for p in OWN_SKIP), ok=(0, 1))
        for line in out.splitlines():
            parts = line.split(":", 3)
            if len(parts) == 4 and OK_MARK not in parts[3]:
                hits.add(parts[1])
    own = {f"cmux/{p}" for p in skip | {path}}
    return sorted(h for h in hits if h not in own)


def synced(infra: Path, head: str) -> set[str]:
    """Copy files this tree has at HEAD, relative to cmux/: the sync writes them over cmux's copy.

    cmux's copy of such a file is replaced by HEAD's, so what it names is judged on HEAD's text (own_referrers), not
    on cmux's stale bytes. cmux-infra#2967 deleted runner_routing_table.py and edited workflow_guard_groups.py and
    a test that named it; cmux's old copies still did, and this check refused the PR for them."""
    files = git(infra, "ls-tree", "-r", "--name-only", head, "--", *COPY).split()
    return {p.removeprefix("cmux/") for p in files} - listed(infra, head)


def findings(infra: Path, base: str, head: str, cmux: Path, revs: list[str]) -> list[str]:
    gone = deleted(infra, base, head)
    rewritten = synced(infra, head)
    out = []
    for path in sorted(gone):
        named = {}
        for rev in revs:
            for h in referrers(cmux, rev, path, gone | rewritten):
                named.setdefault(h, rev)
        if named:
            where = ", ".join(f"{h} (at {rev[:12]})" for h, rev in sorted(named.items()))
            out.append(f"{path}: deleted here, so the next sync deletes it in cmux, but cmux still names it: {where}")
    gone_here = removed(infra, base, head)
    for path in sorted(gone_here):
        named = own_referrers(infra, head, path, gone_here)
        if named:
            out.append(f"{path}: deleted here, but this tree still names it: {', '.join(named)} "
                       f"(repoint or drop the reference; `{OK_MARK} why` on a line that means another tree's copy)")
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--infra", type=Path, default=Path("."))
    ap.add_argument("--base", default="HEAD^1")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--cmux", type=Path, required=True)
    ap.add_argument("--cmux-rev", action="append", required=True)
    a = ap.parse_args()
    found = findings(a.infra, a.base, a.head, a.cmux, a.cmux_rev)
    for line in found:
        print(f"::error::{line}")
    if found:
        print("delete or repoint the reference first (or keep the file here)")
        return 1
    print(f"deleted-still-referenced: ok ({len(deleted(a.infra, a.base, a.head))} deletion(s) checked)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
