#!/usr/bin/env python3
"""A job that lays ci-stable scripts/ci over its cmux checkout never diffs, stages or commits that overlay.

RFD 0284 lays cmux-infra's scripts/ci at ci-stable over the checkout ("Lay ci-stable scripts/ci"), so in such a job
`git status`, `git diff` and `git add -A` see every file where ci-stable and the commit differ. The base autofix's
cargo-repairs job wrote that difference into cargo.patch, and the autofix job (which lays the same overlay) could not
apply it: run 48818380861 at 03165f640f53 printed 106 `patch does not apply` lines for scripts/ci/* and made every
cargo repair again cold. Its Commit step's `git add -A` then stages the overlay into the repair commit it pushes.

This guard refuses, in a job after its lay step, a run line that reads or stages the whole tree
(git add -A/--all/., git commit -a, a working-tree git diff --binary or > file, git status --porcelain, git stash) unless
it names pathspecs that leave scripts/ci out (`:(exclude)scripts/ci`, or only paths outside scripts/ci), or the
step runs in a directory other than the checkout root. A job that also lays ci-stable's copied tests must leave those
out too (`:(exclude)tests`, or the step reads .github/ci-infra.manifest). Keep the overlay; exclude it from what is recorded.
"""
from __future__ import annotations

import re
import shlex
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
GUARD = "[deterministic guard]"
OVERLAY = "scripts/ci"
EXCLUDES = (":(exclude)scripts/ci", ":!scripts/ci", ":^scripts/ci", ":(exclude)scripts/ci/", ":!scripts/ci/")
WHOLE_TREE = re.compile(
    r"\bgit\s+(?:-C\s+\S+\s+)?(?:"
    r"add\s+(?:-A|--all|\.)(?:\s|$)"
    r"|commit\s+(?:[^|;&]*\s)?-a(?:\s|$)"
    r"|diff(?:\s+[^|;&>]*)?\s*(?:>|\|\s*git\s+apply)"
    r"|diff\s+[^|;&]*--binary"
    r"|status\s+[^|;&]*--porcelain"
    r"|stash(?:\s|$)"
    r")"
)


def lays_overlay(step: dict) -> bool:
    name = str(step.get("name", ""))
    with_ = step.get("with") if isinstance(step.get("with"), dict) else {}
    dest = str(with_.get("path", "")).strip().strip('"').rstrip("/")
    if "ci-infra-overlay" in str(with_.get("pattern", "")) or "ci-infra-overlay" in str(with_.get("name", "")):
        return dest in ("scripts/ci", "./scripts/ci")
    return "ci-stable scripts/ci" in name and dest in ("", "scripts/ci", "./scripts/ci")


def reads_commits_only(line: str) -> bool:
    """A `git diff` of two revisions, or of the index, never sees the working tree's overlay."""
    m = re.search(r"\bgit\s+(?:-C\s+\S+\s+)?diff\b([^|;&>]*)", line)
    if not m or re.search(r"\bgit\s+(?:-C\s+\S+\s+)?(?:add|commit|status|stash)\b", line):
        return False
    args = m.group(1).split(" -- ", 1)[0].split()
    if any(a in ("--cached", "--staged", "--quiet", "--exit-code") for a in args):
        return True
    revs = [a for a in args if not a.startswith("-")]
    return len(revs) >= 2 or any(".." in r for r in revs)


def leaves_out_overlay(line: str) -> bool:
    if reads_commits_only(line):
        return True
    if any(e in line for e in EXCLUDES):
        return True
    if " -- " not in line:
        return False
    tail = line.split(" -- ", 1)[1]
    tail = re.split(r"[|;&>]", tail, 1)[0]
    try:
        paths = shlex.split(tail)
    except ValueError:
        paths = tail.split()
    if not paths:
        return False
    for p in paths:
        p = p.strip("'\"")
        if p in (".", "./", ":/", "*", "scripts", "scripts/") or p.startswith(OVERLAY):
            return False
    return True


def covers_tests(line: str) -> bool:
    """A recording line whose pathspec can reach tests/, where a job lays ci-stable's copied tests."""
    if reads_commits_only(line):
        return False
    if " -- " not in line:
        return True
    tail = re.split(r"[|;&>]", line.split(" -- ", 1)[1], 1)[0]
    paths = [p.strip("'\"") for p in tail.split()]
    if any(p in (":(exclude)tests", ":!tests", ":^tests") for p in paths):
        return False
    return any(p in (".", "./", ":/", "*") or p.startswith("tests") for p in paths)


def other_repo(line: str) -> bool:
    m = re.search(r"\bgit\s+-C\s+(\S+)", line)
    return bool(m) and m.group(1).strip("'\"") not in (".", "$GITHUB_WORKSPACE", "${GITHUB_WORKSPACE}", '"$GITHUB_WORKSPACE"')


def lays_tests(step: dict) -> bool:
    with_ = step.get("with") if isinstance(step.get("with"), dict) else {}
    return "ci-infra-tests" in str(with_.get("pattern", ""))


def findings(name: str, text: str) -> list[str]:
    doc = yaml.safe_load(text) or {}
    out = []
    for job_name, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        laid = tests = False
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            if lays_overlay(step):
                laid = True
                continue
            if lays_tests(step):
                tests = True
                continue
            if not laid or "run" not in step:
                continue
            cwd = str(step.get("working-directory") or "").strip().rstrip("/")
            if cwd not in ("", ".", "${{ github.workspace }}"):
                continue
            joined = re.sub(r"\\\n\s*", " ", str(step["run"]))
            moved = False
            for line in joined.splitlines():
                if line.lstrip().startswith("#"):
                    continue
                if re.match(r"\s*cd\s+(?!\"?\$\{?GITHUB_WORKSPACE)", line):
                    moved = True  # the step left the checkout: what it records is another tree
                if moved or not WHOLE_TREE.search(line) or other_repo(line):
                    continue
                if not leaves_out_overlay(line):
                    out.append(f"{name}:{job_name}:{step.get('name', '?')}: {line.strip()}")
                elif tests and covers_tests(line) and "ci-infra.manifest" not in str(step["run"]):
                    out.append(f"{name}:{job_name}:{step.get('name', '?')}: leaves the copied tests in: {line.strip()}")
    return out


class OverlayNotCommitted(unittest.TestCase):
    def test_fixture_whole_tree_add_after_lay_is_refused(self) -> None:
        bad = """
jobs:
  j:
    steps:
      - name: Lay ci-stable scripts/ci (RFD 0284)
        uses: actions/download-artifact@x
        with: {pattern: ci-infra-overlay-*, merge-multiple: true, path: scripts/ci}
      - run: |
          git add -A
          git diff --binary --ignore-submodules=all > out.patch
"""
        self.assertEqual(len(findings("f.yml", bad)), 2)

    def test_fixture_excluded_or_scoped_is_accepted(self) -> None:
        good = """
jobs:
  j:
    steps:
      - run: git add -A
      - name: Lay ci-stable scripts/ci (RFD 0284)
        uses: actions/download-artifact@x
        with: {pattern: ci-infra-overlay-*, merge-multiple: true, path: scripts/ci}
      - run: |
          git add -A -- . ':(exclude)scripts/ci'
          git diff --binary -- cmux-tui > clippy.patch
          git status --porcelain -- . ':!scripts/ci'
      - working-directory: webviews
        run: git diff --binary -- . > w.patch
"""
        self.assertEqual(findings("f.yml", good), [])

    def test_no_job_records_the_overlay(self) -> None:
        bad = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            bad += findings(path.name, path.read_text())
        self.assertEqual(bad, [], f"{GUARD} a job records the laid ci-stable scripts/ci (exclude it with "
                         f"`-- . ':(exclude)scripts/ci'`):\n" + "\n".join(bad))


if __name__ == "__main__":
    unittest.main()
