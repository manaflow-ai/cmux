#!/usr/bin/env python3
"""Git merge driver for .github/workflows/*.yml: the generated ci-infra-overlay `if` never conflicts.

The overlay job's `if` (RFD 0284) is not written by hand: `python3 tests/test_ci_infra_overlay_steps.py --write`
sets it to the OR of the `if`s of the jobs that need the overlay. So a base change to any such job rewrites
that one line, and every open pull request that also rewrote it stopped on a conflict in a line nobody chose
(cmux#79390 stopped on it three times in one night, 17 then 23 workflows, each a whole-file merge by hand).

This merges the three versions with that line taken out (git's own `git merge-file`), then puts one back:
the side that changed it from the merge base, or this branch's when both did. Everything else in the file is
an ordinary three-way merge, and a real conflict stays one. The `if` it puts back can be stale when both
sides changed the jobs it is made from; the overlay guard (tests/test_ci_infra_overlay_steps.py) then names
the file and the command that rewrites it, and the post-merge hook reruns that command after a base merge.
A workflow with no ci-infra-overlay job merges exactly as git's default would.

Usage (git): merge-workflow-overlay-if.py %O %A %B %P [%L]; writes the result to %A and exits 1 when a
conflict remains. Standard library only: it runs as an installed copy, never from the work tree.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile

# The overlay job's header, the comment lines above its `if`, and the `if` itself (as --write lays it out).
OVERLAY_IF = re.compile(r"(^  ci-infra-overlay:[ \t]*\n(?:    #[^\n]*\n)*)(    if: [^\n]*\n)", re.M)


def split(text: str) -> tuple[str, str | None]:
    """(TEXT without the overlay job's `if` line, that line or None)."""
    found = OVERLAY_IF.search(text)
    if not found:
        return text, None
    return text[:found.start(2)] + text[found.end(2):], found.group(2)


def put_back(text: str, line: str | None) -> str:
    if line is None:
        return text
    found = re.search(r"^  ci-infra-overlay:[ \t]*\n(?:    #[^\n]*\n)*", text, re.M)
    if not found:
        return text
    return text[:found.end()] + line + text[found.end():]


def chosen(base: str | None, ours: str | None, theirs: str | None) -> str | None:
    """Ours unless only theirs changed it."""
    return theirs if ours == base and theirs != base else ours


def merge(base: str, ours: str, theirs: str, size: int = 7) -> tuple[str, int]:
    """(the merged text, git merge-file's status: 0 clean, >0 conflicts)."""
    (b, base_if), (o, ours_if), (t, theirs_if) = split(base), split(ours), split(theirs)
    with tempfile.TemporaryDirectory() as tmp:
        paths = []
        for name, text in (("ours", o), ("base", b), ("theirs", t)):
            path = os.path.join(tmp, name)
            with open(path, "w", encoding="utf-8", newline="") as handle:
                handle.write(text)
            paths.append(path)
        done = subprocess.run(["git", "merge-file", "-p", f"--marker-size={size}", "-L", "ours", "-L", "base",
                               "-L", "theirs", *paths], capture_output=True, check=False)
    if done.returncode < 0 or done.returncode > 127:
        raise SystemExit(f"git merge-file failed: {done.stderr.decode(errors='replace').strip()}")
    return put_back(done.stdout.decode("utf-8"), chosen(base_if, ours_if, theirs_if)), done.returncode


def main(argv: list[str]) -> int:
    if len(argv) not in (5, 6):
        print("usage: merge-workflow-overlay-if.py %O %A %B %P [%L]", file=sys.stderr)
        return 2
    base, ours, theirs, path = argv[1:5]
    size = int(argv[5]) if len(argv) == 6 else 7
    texts = []
    for name in (base, ours, theirs):
        with open(name, encoding="utf-8", newline="") as handle:
            texts.append(handle.read())
    result, status = merge(*texts, size=size)
    with open(ours, "w", encoding="utf-8", newline="") as handle:
        handle.write(result)
    if status == 0 and len({split(t)[1] for t in texts}) > 2:
        print(f"cmux merge: {path}: both sides changed the generated ci-infra-overlay `if`; kept this branch's. "
              "Run `python3 tests/test_ci_infra_overlay_steps.py --write` if the overlay guard says it is stale.",
              file=sys.stderr)
    return 1 if status else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
