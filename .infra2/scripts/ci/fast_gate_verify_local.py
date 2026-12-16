#!/usr/bin/env python3
"""Fast static checks on a feat-cmux-next pull request, scoped to the paths it changes.

ci.yml's "Fast static checks" job (scripts/verify-local.py, the full recipe) skips pull requests into feat-cmux-next
and lane/ branches, so a broken package group, string catalog or Xcode project showed up only after the merge
(hosted#738). This gate runs, from the same recipe, each check whose own declared inputs (its command script plus
verify-local.py's CHECK_INPUTS) the pull request changes. Unlike `verify-local.py --affected`, a path no check
declares selects nothing here: the push-time job still runs the full recipe.

A check that fails on the merge is run again on BASE (a sparse worktree of its inputs). If BASE fails it too, the
failure is a note (::warning), not this pull request's: the base-red owner fixes it, and every pull request that
touches the check's inputs is not held for it.

  fast_gate_static_checks.py --base BASE [--merge HEAD] [--repo .]
Exit 0: nothing selected, every selected check passed, or every failure is BASE's too. Exit 1: a check this pull
request breaks.
"""

from __future__ import annotations

import argparse
import fnmatch
import importlib.util
import subprocess
import sys
import tempfile
from pathlib import Path
import os  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

CHECK_TIMEOUT_S = 600


def load_recipe(repo: Path):
    """verify-local.py's CHECKS and CHECK_INPUTS, read from REPO (the merge) so a recipe change gates itself."""
    sys.path.insert(0, str(repo / "scripts"))
    spec = importlib.util.spec_from_file_location("verify_local", repo / "scripts" / "verify-local.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.CHECKS, module.CHECK_INPUTS


def patterns_for(name: str, argv: list[str], inputs: dict) -> tuple[str, ...]:
    return (argv[1],) + tuple(inputs.get(name, ()))


def select(changed: list[str], checks, inputs) -> dict[str, list[str]]:
    """{check name: the changed paths that select it}, in recipe order; only declared inputs select."""
    chosen: dict[str, list[str]] = {}
    for name, _, _, argv in checks:
        hits = [path for path in changed
                if any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns_for(name, argv, inputs))]
        if hits:
            chosen[name] = hits
    return chosen


def run_check(argv: list[str], cwd: Path) -> tuple[int, str]:
    try:
        done = run_bounded(argv, cwd=cwd, capture_output=True, text=True, errors="replace",
                              timeout=CHECK_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        return 124, f"(timed out after {CHECK_TIMEOUT_S} s)\n"
    return done.returncode, done.stdout + done.stderr


def base_worktree(repo: Path, base: str, patterns: list[str], into: Path) -> bool:
    """A sparse worktree of BASE holding PATTERNS and scripts/, tests/; False when git cannot make one."""
    steps = [["git", "-C", str(repo), "worktree", "add", "--no-checkout", "--detach", str(into), base],
             ["git", "-C", str(into), "sparse-checkout", "set", "--no-cone", "scripts/", "tests/", *patterns],
             ["git", "-C", str(into), "checkout", "--detach", base]]
    for step in steps:
        if subprocess.run(step, capture_output=True, text=True).returncode != 0:
            return False
    # The merge ran with ci-stable laid over scripts/ci and tests/; BASE runs with the same bytes, or a red they cause
    # is charged to the pull request (staged_tests.lay_base, cmux#82289).
    import staged_tests
    try:
        staged_tests.lay_base(into)
    except (SystemExit, OSError) as exc:
        print(f"::warning::static checks: could not lay ci-stable over BASE ({exc}); no red is excused")
        subprocess.run(["git", "-C", str(repo), "worktree", "remove", "--force", str(into)], capture_output=True)
        return False
    return True


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", required=True)
    parser.add_argument("--merge", default="HEAD")
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    args = parser.parse_args(argv)
    repo = args.repo.resolve()

    changed = subprocess.run(["git", "-C", str(repo), "diff", "--name-only", "--no-renames", args.base, args.merge],
                             capture_output=True, text=True, check=True).stdout.split()
    checks, inputs = load_recipe(repo)
    chosen = select(changed, checks, inputs)
    if not chosen:
        print("static checks: no changed path is a declared input of a verify-local check; nothing to run")
        return 0

    by_name = {name: argv for name, _, _, argv in checks}
    failed: dict[str, str] = {}
    for name, hits in chosen.items():
        more = f" (+{len(hits) - 3})" if len(hits) > 3 else ""
        print(f"static checks: {name} (selected by {', '.join(hits[:3])}{more})", flush=True)
        code, output = run_check(by_name[name], repo)
        if code != 0:
            failed[name] = output
            print(output.rstrip())
            print(f"static checks: {name} failed (exit {code}) on the merge", flush=True)

    if not failed:
        print(f"static checks: {len(chosen)} passed: {', '.join(chosen)}")
        return 0

    patterns = sorted({p for name in failed for p in patterns_for(name, by_name[name], inputs)})
    ours: list[str] = []
    with tempfile.TemporaryDirectory(prefix="static-base-") as tmp:
        tree = Path(tmp) / "base"
        made = base_worktree(repo, args.base, patterns, tree)
        try:
            for name in failed:
                if made and run_check(by_name[name], tree)[0] != 0:
                    print(f"::warning::static checks: {name} fails on BASE {args.base[:12]} too; "
                          "a note here, the base-red owner's to fix")
                else:
                    ours.append(name)
        finally:
            if made:
                subprocess.run(["git", "-C", str(repo), "worktree", "remove", "--force", str(tree)],
                               capture_output=True)
    if ours:
        print(f"static checks: this pull request breaks {', '.join(ours)}; rerun locally: "
              + " ".join(f"python3 scripts/verify-local.py --only {name}" for name in ours))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
