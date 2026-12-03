#!/usr/bin/env python3
"""The `checks` job's repo checks, in fail mode, on a pull request: the fast gates' "checks job" gate.

cmux-next.yml's job `checks` (god files, concurrency, crash safety, l10n) runs on a pull request into feat-cmux-next
only with the full-ci label, and a push to the base coalesces it, so a change that broke one of its steps merged
silently and reddened the base (2026-11-27..29: containers concentric with their buttons, no literal state roots,
app capability references, checks job structure, companion workflows, the base-red classifier, connection notices,
the app FFI pin). This gate runs the same commands on the merge a pull request would make:

  scripts/ci/cmux-next-slow-checks.txt   the job's background pool (every group), and
  scripts/ci/cmux-next-pr-checks.txt     the job's plain steps (one script call each),

through run-checks-concurrently.sh --affected BASE, so a command whose inputs the change leaves as they were is not
run (check_pool_affected.py: the whole-tree ones always run). The commands are the job's own, not a second copy of
the rules; tests/test_checks_pr_gate.py keeps the second file equal to the workflow.

    checks_pr_gate.py --base BASE [--repo DIR] [--seconds N]

Exit 0 when every command that ran passed, 1 when any failed (each is named in the output), 2 on a usage error.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

NAME_LINE = re.compile(r"\[[A-Za-z0-9_.-]+\]")
POOL = "scripts/ci/cmux-next-slow-checks.txt"
STEPS = "scripts/ci/cmux-next-pr-checks.txt"


def command_lines(path: Path) -> list[str]:
    """The file's commands, in order: no blanks, comments or [group] names (the plain pool form has no groups)."""
    out = []
    for line in path.read_text(encoding="utf-8").splitlines():
        text = line.strip()
        if text and not text.startswith("#") and not NAME_LINE.fullmatch(text):
            out.append(text)
    return out


def pool_text(repo: Path) -> str:
    seen: set[str] = set()
    lines = []
    for command in command_lines(repo / POOL) + command_lines(repo / STEPS):
        if command not in seen:
            seen.add(command)
            lines.append(command)
    return "\n".join(lines) + "\n"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", required=True)
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--seconds", type=int, default=1000, help="the pool's deadline: a command still running stops")
    args = parser.parse_args(argv)
    repo = args.repo.resolve()
    text = pool_text(repo)
    with tempfile.TemporaryDirectory(prefix="checks-pr-gate-") as tmp:
        env = dict(os.environ, GITHUB_WORKSPACE=str(repo), RUNNER_TEMP=tmp, AFFECTED_BASE=args.base,
                   CMUX_NEXT_PR_CHECKS_GATE="1")
        deadline = str(int(time.time()) + args.seconds)
        started = time.monotonic()
        result = subprocess.run(
            ["bash", str(repo / "scripts/ci/run-checks-concurrently.sh"), "--affected", args.base,
             "--deadline-at", deadline],
            input=text, text=True, cwd=repo, env=env)
        print(f"checks job gate: {len(text.splitlines())} commands, {time.monotonic() - started:.0f}s, "
              f"exit {result.returncode}", flush=True)
    return 1 if result.returncode else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
