#!/usr/bin/env python3
"""Replay choose_ci_suite.py over merged commits: what a pull request would have run.

Measures the app-host unit-test selection (test_impact.py forward from a
cmuxTests/ diff, reverse_test_impact.py from an app diff) on real history,
with the production routing script itself, so a change to the selector is
judged on the commits it would have served. Per commit it prints the selected
suites, their measured serial minutes against the whole suite's, and whether
the reverse search had to leave suites out to fit the changed-suites budget
(`left_out`, which a pull request run never executes).

`--truth FIX=CULPRIT[,CULPRIT...]` is the recall check: FIX is a commit that
repaired app-host tests which went red on main after CULPRIT merged (the suites
it edited are the failing ones). It passes when the selection for CULPRIT
contains every one of those suites, or selects every suite.

It reads each commit in a scratch worktree of its own (sparse: the app, package,
CLI and test trees), so the checkout it runs from is never touched:

  cmux-ci test -- python3 scripts/ci/selection_replay.py --since 2026-11-05 \\
      --truth 62b61b7593d3=264c36f4d554
"""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent

def load_timings(path: Path) -> dict | None:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


APP_PATHS = ["Sources", "Packages/macOS", "Packages/Shared", "CLI"]
TEST_PATHS = ["cmuxTests", ".github/workflows/ci-macos.yml"]


def git(root: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True).stdout


def select(root: Path, commit: str, work: Path, tools: Path) -> dict:
    """What ci.yml's `changes` job would hand choose_ci_suite.py for this squash commit."""
    git(root, "checkout", "-q", "--detach", commit)
    base = f"{commit}^"
    (work / "files").write_text(git(root, "diff", "--no-renames", "--name-only", base, commit))
    (work / "tests.diff").write_text(git(root, "diff", "--no-renames", "-U0", base, commit, "--", *TEST_PATHS))
    (work / "app.diff").write_text(git(root, "diff", "--no-renames", "-U0", base, commit, "--", *APP_PATHS))
    (work / "event.json").write_text('{"pull_request":{"labels":[]}}')
    out = subprocess.run(
        [
            sys.executable, str(tools / "choose_ci_suite.py"),
            "--event-name", "pull_request", "--pull-request-policy", "compile-only",
            "--event-path", str(work / "event.json"), "--files-from", str(work / "files"),
            "--diff-from", str(work / "tests.diff"), "--app-diff-from", str(work / "app.diff"),
            "--root", str(root),
        ],
        check=True, capture_output=True, text=True,
    ).stdout
    result = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    result["selectors"] = result.get("unit_selectors", "").split()
    left_out = 0
    unattributed = 0
    app_diff = (work / "app.diff").read_text(errors="replace")
    if app_diff.strip():
        import reverse_test_impact as reverse

        selection = reverse.select(reverse.read_root(root), app_diff)
        # Declarations whose tests the search gave up on (a name too common to
        # follow), as against a name no test mentions: a change only they carry
        # is one the selection cannot attribute.
        unattributed = sum(1 for _, reason in selection.dropped if reason.startswith(("hot", "ambiguous")))
        if selection.reached:
            timings = load_timings(tools / "cmux-unit-test-timings.json")
            costs = reverse.suite_costs(root, timings)
            data = reverse.report(selection, costs, (timings or {}).get("default_test_ms", reverse.FALLBACK_TEST_MS))
            left_out = len(data["suites"]) - len(data["would_run"])
    result["left_out"] = left_out
    result["unattributed"] = unattributed
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--ref", default="origin/main")
    parser.add_argument("--since", default="2026-11-05")
    parser.add_argument("--limit", type=int, default=40)
    parser.add_argument("--tools", type=Path, default=HERE, help="the scripts/ci directory whose selector to judge")
    parser.add_argument("--truth", action="append", default=[], metavar="FIX=CULPRIT[,CULPRIT]")
    args = parser.parse_args()
    root = args.root.resolve()
    # The selector under test is this working tree's, applied to each commit's
    # sources: copy it before the first checkout replaces it.
    keep = tempfile.TemporaryDirectory()
    tools = Path(keep.name) / "ci"
    shutil.copytree(args.tools.resolve(), tools, ignore=shutil.ignore_patterns("__pycache__"))
    sys.path.insert(0, str(tools))

    timings = load_timings(tools / "cmux-unit-test-timings.json") or {}
    suite_ms = timings.get("suites", {})
    total_ms = sum(suite_ms.values())
    shards = 7

    def minutes(selectors: list[str]) -> float:
        return sum(suite_ms.get(s.split("/", 1)[1], timings.get("default_test_ms", 200)) for s in selectors) / 60000

    scratch = Path(keep.name) / "tree"
    git(root, "worktree", "add", "-q", "--no-checkout", "--detach", str(scratch), args.ref)
    git(scratch, "sparse-checkout", "set", "--no-cone", *(f"/{path}/" for path in (*APP_PATHS, "cmuxTests")),
        "/scripts/ci/", "/.github/workflows/ci-macos.yml")
    commits = git(
        root, "log", args.ref, f"--since={args.since}", "--format=%h", "--", *APP_PATHS, "cmuxTests"
    ).split()[: args.limit]
    print(f"full suite: {total_ms / 60000:.1f} serial min, {total_ms / 60000 / shards:.1f} min over {shards} shards")
    print(f"{'commit':14}{'unit':>6}{'suites':>8}{'serial min':>11}{'left out':>9}{'unattrib':>9}  note")
    rows = {}
    with tempfile.TemporaryDirectory() as tmp:
        for commit in commits:
            work = Path(tmp) / commit
            work.mkdir()
            row = rows[commit] = select(scratch, commit, work, tools)
            selectors = row["selectors"]
            note = "every suite" if row["unit_suite"] == "true" and not selectors else ""
            note = note or ("no unit tests" if row["unit_suite"] != "true" else "")
            print(f"{commit:14}{row['unit_suite']:>6}{len(selectors):>8}{minutes(selectors):>11.1f}{row['left_out']:>9}{row['unattributed']:>9}  {note}")
        missed = 0
        for case in args.truth:
            fix, _, culprits = case.partition("=")
            failing = {
                f"cmuxTests/{Path(path).stem}"
                for path in git(root, "show", "--name-only", "--format=", fix).split()
                if path.startswith("cmuxTests/") and path.endswith(".swift")
            }
            for culprit in culprits.split(","):
                row = rows.get(culprit) or select(scratch, culprit, Path(tmp), tools)
                chosen = set(row["selectors"])
                every = row["unit_suite"] == "true" and not chosen
                lost = sorted(failing - chosen) if not every else []
                # A fix's edited files are suites or their helpers; only report suites the culprit's run could name.
                verdict = "every suite" if every else ("caught" if not lost else "MISSED " + " ".join(lost))
                missed += bool(lost)
                print(f"truth {fix} <- {culprit}: {verdict}")
    git(root, "worktree", "remove", "--force", str(scratch))
    return 1 if missed else 0


if __name__ == "__main__":
    sys.exit(main())
