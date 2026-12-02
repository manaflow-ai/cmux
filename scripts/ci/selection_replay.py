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
import re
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
    return subprocess.run(["/usr/bin/git", "-C", str(root), *args], check=True, capture_output=True, text=True).stdout


SUITE_DECL = re.compile(r"^[ \t]*(?:@\w+(?:\([^)\n]*\))?\s+)*(?:(?:final|public|internal|open|private|fileprivate)\s+)*(?:class|struct)\s+(\w+Tests)\b", re.M)


def fix_suites(root: Path, fix: str) -> set[str]:
    """Suites declared in the cmuxTests/ files a fix commit edits: what it repaired."""
    paths = [
        path for path in git(root, "show", "--name-only", "--format=", fix).split()
        if path.startswith("cmuxTests/") and path.endswith(".swift")
    ]
    if not paths:
        return set()
    git(root, "checkout", "-q", "--detach", fix)
    names: set[str] = set()
    for path in paths:
        try:
            text = (root / path).read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue  # deleted by the fix
        names |= {f"cmuxTests/{name}" for name in SUITE_DECL.findall(text)}
    return names


def red_fix_pairs(root: Path, ref: str, since: str, pattern: str) -> list[tuple[str, str]]:
    """(fix, culprit): commits that repaired cmuxTests after main went red, and the
    app-touching commits their message names as #N."""
    pairs = []
    fixes = git(root, "log", ref, f"--since={since}", "-i", "-E", f"--grep={pattern}", "--format=%H", "--", "cmuxTests").split()
    for fix in fixes:
        message = git(root, "show", "-s", "--format=%B", fix)
        own = re.findall(r"\(#(\d+)\)", message.splitlines()[0])
        numbers = list(dict.fromkeys(re.findall(r"#(\d+)", message)))
        if len(numbers) > 6:
            continue  # a sweep message names many PRs: which one broke which suite is unknowable
        for number in numbers:
            if number in own:
                continue
            # The squash commit whose subject ends in (#N); a message that only
            # mentions #N is not it.
            for line in git(root, "log", ref, "--format=%H %s", f"--grep=(#{number})", "--", *APP_PATHS).splitlines():
                sha, _, subject = line.partition(" ")
                if subject.rstrip().endswith(f"(#{number})") and sha != fix:
                    pairs.append((fix, sha))
                    break
    return pairs


def explain(root: Path, work: Path, selection) -> str:
    """For a miss: the files the culprit changed and the names the search dropped, with reasons."""
    files = [f for f in (work / "files").read_text().split() if f.startswith(("Sources/", "CLI/", "Packages/"))]
    dropped = []
    if selection is not None:
        dropped = [f"{getattr(seed, 'name', seed)}:{reason}" for seed, reason in selection.dropped[:6]]
    return f"files={len(files)} {' '.join(files[:3])} | dropped {len(selection.dropped) if selection else 0}: {'; '.join(dropped)}"


def select(root: Path, commit: str, work: Path, tools: Path) -> dict:
    """What ci.yml's `changes` job would hand choose_ci_suite.py for this squash commit."""
    git(root, "checkout", "-q", "--detach", commit)
    base = f"{commit}^"
    (work / "files").write_text(git(root, "diff", "--no-renames", "--name-only", base, commit))
    (work / "tests.diff").write_text(git(root, "diff", "--no-renames", "-U0", base, commit, "--", *TEST_PATHS))
    (work / "app.diff").write_text(git(root, "diff", "--no-renames", "-U0", base, commit, "--", *APP_PATHS))
    (work / "event.json").write_text('{"pull_request":{"labels":[]}}')
    chosen = subprocess.run(
        [
            sys.executable, str(tools / "choose_ci_suite.py"),
            "--event-name", "pull_request", "--pull-request-policy", "compile-only",
            "--event-path", str(work / "event.json"), "--files-from", str(work / "files"),
            "--diff-from", str(work / "tests.diff"), "--app-diff-from", str(work / "app.diff"),
            "--root", str(root),
        ],
        capture_output=True, text=True,
    )
    if chosen.returncode != 0:
        # In CI this step fails the run loudly; it is never a silent skip.
        return {"unit_suite": "error", "selectors": [], "left_out": 0, "unattributed": 0,
                "error": chosen.stderr.strip().splitlines()[-1:] or ["?"]}
    out = chosen.stdout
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
    result["why"] = explain(root, work, selection if app_diff.strip() else None)
    result["unattributed"] = unattributed
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--ref", default="origin/main")
    parser.add_argument("--since", default="2026-11-05")
    parser.add_argument("--limit", type=int, default=40)
    parser.add_argument("--tools", type=Path, default=HERE, help="the scripts/ci directory whose selector to judge")
    parser.add_argument("--reds", action="store_true", help="also find main-red fix commits in the window and replay their culprits")
    parser.add_argument(
        "--reds-pattern",
        default=r"(main|base)[^.]{0,30}(red|broke|fail)|(red|broken|failing)[^.]{0,20}main|unbreak|fix main|main.s (red|ci)",
    )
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
    git(scratch, "config", "core.sparseCheckout", "true")
    git(scratch, "sparse-checkout", "init", "--no-cone")
    git(scratch, "sparse-checkout", "set", "--no-cone", *(f"/{path}/" for path in (*APP_PATHS, "cmuxTests")),
        "/scripts/ci/", "/.github/workflows/ci-macos.yml")
    git(scratch, "checkout", "-q")
    commits = git(
        root, "log", args.ref, f"--since={args.since}", "--format=%h", "--", *APP_PATHS, "cmuxTests"
    ).split()[: args.limit] if args.limit else []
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
        pairs = [(fix, culprit) for case in args.truth for fix, _, culprits in [case.partition("=")] for culprit in culprits.split(",")]
        if args.reds:
            pairs += red_fix_pairs(root, args.ref, args.since, args.reds_pattern)
        cache: dict[str, dict] = {}
        suites_caught = suites_failing = pairs_missed = 0
        print(f"\n{'fix':14}{'culprit':14}{'failing':>8}{'caught':>7}  verdict")
        for fix, culprit in pairs:
            failing = fix_suites(scratch, fix)
            if not failing:
                continue
            row = cache.get(culprit) or rows.get(culprit)
            if row is None:
                work = Path(tmp) / f"truth-{culprit}"
                work.mkdir(exist_ok=True)
                row = cache[culprit] = select(scratch, culprit, work, tools)
            chosen = set(row["selectors"])
            every = row["unit_suite"] == "true" and not chosen
            lost = [] if every else sorted(failing - chosen)
            suites_failing += len(failing)
            suites_caught += len(failing) - len(lost)
            pairs_missed += bool(lost)
            verdict = "every suite" if every else ("caught" if not lost else "MISSED " + " ".join(name.split("/")[1] for name in lost))
            print(f"{fix[:12]:14}{culprit[:12]:14}{len(failing):>8}{len(failing) - len(lost):>7}  {verdict}")
            if lost:
                print(f"{'':14}{'':14}  why: {row.get('why', '')}")
        if pairs:
            print(f"recall: {suites_caught}/{suites_failing} failing suites selected over {len(pairs)} (fix, culprit) pairs; {pairs_missed} pairs with a miss")
        missed = pairs_missed
    git(root, "worktree", "remove", "--force", str(scratch))
    return 1 if missed else 0


if __name__ == "__main__":
    sys.exit(main())
