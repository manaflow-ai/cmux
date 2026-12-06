#!/usr/bin/env python3
"""Every Cargo.lock still matches its manifests on a pull request's merge, before it lands; only locks the merge
makes stale fail.

Leo, 2026-11-29: "a lot of these should be deterministic/should honestly block changes from going in, like this is
lint level stuff you would've seen block scompiles and thereforeshouldnt merge". A stale Cargo.lock is that: every
`--locked` cargo step on the base stops with "cannot update the lock file", and the check that names it
(scripts/cmux-next/cargo-locks.py check, all 30 workspaces in about 10 s, no build) ran before the merge only in
rust-workspaces.yml, which a feat-cmux-next pull request skips (the post-merge tier), and in the local pre-push gate,
which a push that skips the hook never runs.

Runs cargo-locks.py check --strict in REPO (the merge checked out). When it names stale locks, the same check runs on
BASE in a detached worktree, and only the locks stale at the merge and not at the base fail: a lock the base already
has stale is the base's red (printed as a warning, with its fix command), never this pull request's. A workspace
cargo could not judge (exit 2) warns and passes: the runner's registry, not the change. Exit 0 or 1.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
LOCKS = HERE.parent / "cmux-next" / "cargo-locks.py"
STALE = re.compile(r"^stale: (\S+): ")
FIX = "python3 scripts/cmux-next/cargo-locks.py fix"


def stale_locks(repo: Path, base: str, deadline: float, script: Path = LOCKS) -> tuple[int, set[str], str]:
    """(exit code, the stale lock paths, the output) of cargo-locks.py check --strict in REPO."""
    done = subprocess.run([sys.executable, "-I", str(script), "check", "--strict", "--base", base,
                           "--deadline", str(deadline)], cwd=repo, capture_output=True, text=True)
    output = done.stdout + done.stderr
    return done.returncode, {m.group(1) for line in output.splitlines() if (m := STALE.match(line))}, output


def base_stale(repo: Path, base: str, deadline: float, script: Path = LOCKS) -> set[str] | None:
    """The locks stale at BASE (a detached worktree of it), or None when the base could not be checked."""
    holder = Path(tempfile.mkdtemp(prefix="fast-gate-cargo-locks-"))
    tree = holder / "base"
    try:
        added = subprocess.run(["git", "-C", str(repo), "worktree", "add", "--detach", "--quiet", str(tree), base],
                               capture_output=True, text=True)
        if added.returncode != 0:
            print(f"cargo locks: could not check out the base {base[:12]}: {added.stderr.strip()[:300]}")
            return None
        code, stale, _ = stale_locks(tree, base, deadline, script)
        return stale if code in (0, 1) else None
    finally:
        subprocess.run(["git", "-C", str(repo), "worktree", "remove", "--force", str(tree)], capture_output=True)
        shutil.rmtree(holder, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path("."))
    parser.add_argument("--base", required=True, help="the merge's first parent (the base it was merged with)")
    parser.add_argument("--deadline", type=float, default=240, help="seconds each cargo-locks check may take")
    parser.add_argument("--script", type=Path, default=LOCKS, help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    repo = args.repo.resolve()
    annotate = "::error title=stale Cargo.lock::" if os.environ.get("GITHUB_ACTIONS") == "true" else "error: "
    warn = "::warning title=stale Cargo.lock::" if os.environ.get("GITHUB_ACTIONS") == "true" else "warning: "

    code, stale, output = stale_locks(repo, args.base, args.deadline, args.script)
    print(output, end="" if output.endswith("\n") else "\n")
    if code == 0:
        return 0
    if code not in (0, 1):
        print(f"{warn}cargo locks: a workspace could not be judged on this runner (exit {code}, the unchecked: lines "
              "above); not this change's red")
        return 0
    before = base_stale(repo, args.base, args.deadline, args.script)
    if before is None:
        print(f"{warn}cargo locks: the base {args.base[:12]} could not be checked, so every stale lock here counts")
        before = set()
    for lock in sorted(stale & before):
        print(f"{warn}{lock} is stale on the base {args.base[:12]} too: the base's red, not this change's ({FIX})")
    new = sorted(stale - before)
    for lock in new:
        print(f"{annotate}{lock} no longer matches its manifests on this merge; every --locked cargo step would "
              f"stop on it. Run `{FIX}` and commit the locks")
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main())
