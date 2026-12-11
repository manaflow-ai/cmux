#!/usr/bin/env python3
"""scripts/cmux-next/check-objc-selectors.sh, the fleet step wrapper of check-objc-selectors.py.

The controller allowlists the wrapper with three argument lists only (none, --probe,
--probe --write); the wrapper refuses any other, so a step cannot point the check at another
tree (--root, --source). With no arguments it runs the table check on this checkout.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WRAPPER = ROOT / "scripts/cmux-next/check-objc-selectors.sh"
CHECK = ROOT / "scripts/cmux-next/check-objc-selectors.py"


def run(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["/bin/bash", str(WRAPPER), *args], capture_output=True, text=True, cwd="/")


class CheckObjcSelectorsStepTests(unittest.TestCase):
    def test_refuses_arguments_outside_the_allowlist(self) -> None:
        for args in (["--root", "/tmp"], ["--source", "x"], ["--write"], ["--probe", "--write", "--list"],
                     ["--write", "--probe"], ["--probe --write"], ["--probe", ""]):
            with self.subTest(args=args):
                done = run(*args)
                self.assertEqual(done.returncode, 2, done.stderr)
                self.assertIn("arguments must be none, --probe, or --probe --write", done.stderr)

    def test_no_arguments_checks_this_checkout_from_any_directory(self) -> None:
        # From `/`, the wrapper still checks this checkout: the same summary and exit code as the check run
        # here directly, with super calls found (an empty or wrong --root reports 0 and exits 0).
        done = run()
        direct = subprocess.run([sys.executable, "-I", str(CHECK)], capture_output=True, text=True, cwd=ROOT)
        summary = re.search(r"check-objc-selectors: (\d+) super calls", done.stdout)
        self.assertIsNotNone(summary, done.stdout + done.stderr)
        self.assertGreater(int(summary.group(1)), 0, done.stdout)
        self.assertEqual(done.stdout, direct.stdout)
        self.assertEqual(done.returncode, direct.returncode, done.stderr)


class MergeAnswersTests(unittest.TestCase):
    """--merge-answers (the base autofix's heal, base-autofix-repair.sh OBJC_PROBE_ANSWERS): records a Mac's answers
    for the keys a super call needs and the table lacks; leaves every row the table has, and keys no call needs."""

    def tree(self, table: dict) -> Path:
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        src = root / "Packages/macOS/CmuxNext/Sources/Mod"
        src.mkdir(parents=True)
        (src / "W.swift").write_text(
            "import AppKit\nfinal class W: NSWindow {\n"
            "    override func removeChildWindow(_ w: NSWindow) { super.removeChildWindow(w) }\n"
            "    override func resignKey() { super.resignKey() }\n}\n")
        (root / "scripts/cmux-next").mkdir(parents=True)
        (root / "scripts/cmux-next/objc-selector-table.json").write_text(json.dumps(table, indent=1) + "\n")
        return root

    def check(self, root: Path, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-I", str(CHECK), "--root", str(root), *args],
                              capture_output=True, text=True)

    def test_records_only_the_missing_needed_keys(self) -> None:
        root = self.tree({"macos": ["26.6"], "keys": {"NSWindow call:resignKey/0": {"26.6": True}}})
        self.assertEqual(self.check(root).returncode, 1)  # probe needed: removeChildWindow has no row
        answers = root / "answers.json"
        answers.write_text(json.dumps({"macos": "27.0.1", "keys": {
            "NSWindow call:removeChildWindow/1": True,
            "NSWindow call:resignKey/0": False,  # the table has a row: kept as it is
            "NSView call:gone/0": True,  # no super call needs it: not recorded
        }}))
        done = self.check(root, "--merge-answers", str(answers))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("fixed: scripts/cmux-next/objc-selector-table.json", done.stdout)
        written = json.loads((root / "scripts/cmux-next/objc-selector-table.json").read_text())
        self.assertEqual(written["keys"], {"NSWindow call:removeChildWindow/1": {"27.0.1": True},
                                           "NSWindow call:resignKey/0": {"26.6": True}})
        self.assertEqual(written["macos"], ["26.6", "27.0.1"])
        after = self.check(root)
        self.assertEqual(after.returncode, 0, after.stderr)
        again = self.check(root, "--merge-answers", str(answers))
        self.assertNotIn("fixed:", again.stdout)  # nothing left to record: no write


HEAL_PUSH = ROOT / "scripts/cmux-next/objc-probe-heal-push.sh"
HEAL_WORKFLOW = ROOT / ".github/workflows/cmux-next-objc-probe-heal.yml"
TABLE = "scripts/cmux-next/objc-selector-table.json"

# GitHub refuses a ref update by an App token without the workflows permission when the update changes
# .github/workflows: a new ref is compared with the default branch, an existing one with its old tip
# ("Unable to determine if workflow can be created or updated due to timeout; `workflows` scope may be
# required", runs 48511170390 and 48560756030 on lane/objc-probes-auto-<sha>). This hook refuses the same.
GITHUB_LIKE_HOOK = """#!/bin/bash
zero=0000000000000000000000000000000000000000
while read -r old new ref; do
  if [ "$old" = "$zero" ]; then old="$(git rev-parse refs/heads/main)"; fi
  if [ "$new" != "$zero" ] && [ -n "$(git diff --name-only "$old" "$new" -- .github/workflows)" ]; then
    echo "refusing to allow a GitHub App to create or update workflow without workflows permission: $ref" >&2
    exit 1
  fi
done
"""


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main",
                           *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class HealPushTests(unittest.TestCase):
    """objc-probe-heal-push.sh, the probe heal's push (cmux-next-objc-probe-heal.yml): it records a Mac's answers
    on the newest feat-cmux-next tip and fast-forwards feat-cmux-next by one commit that changes only the table,
    so the ref update changes no workflow file and needs no `workflows` permission on the App token."""

    def setUp(self) -> None:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        seed, self.origin, self.work = tmp / "seed", tmp / "origin.git", tmp / "work"
        seed.mkdir()
        git(seed, "init", "-q")
        src = seed / "Packages/macOS/CmuxNext/Sources/Mod"
        src.mkdir(parents=True)
        (src / "W.swift").write_text("import AppKit\nfinal class W: NSWindow {\n"
                                     "    override func resignKey() { super.resignKey() }\n}\n")
        (seed / "scripts/cmux-next").mkdir(parents=True)
        shutil.copy(CHECK, seed / "scripts/cmux-next/check-objc-selectors.py")
        (seed / TABLE).write_text(json.dumps({"macos": ["26.6"], "keys": {"NSWindow call:resignKey/0": {"26.6": True}}},
                                             indent=1) + "\n")
        (seed / ".github/workflows").mkdir(parents=True)
        (seed / ".github/workflows/a.yml").write_text("name: a\n")
        git(seed, "add", "-A")
        git(seed, "commit", "-qm", "main")
        git(seed, "checkout", "-qb", "feat-cmux-next")
        (seed / ".github/workflows/a.yml").write_text("name: a on next\n")  # next's workflows differ from main's
        git(seed, "commit", "-qam", "next workflows")
        git(tmp, "clone", "-q", "--bare", str(seed), str(self.origin))
        hook = self.origin / "hooks/pre-receive"
        hook.write_text(GITHUB_LIKE_HOOK)
        hook.chmod(0o755)
        git(tmp, "clone", "-q", "--branch", "feat-cmux-next", str(self.origin), str(self.work))
        # feat-cmux-next moves after the job's checkout: a new super call (probe needed) and a workflow change.
        git(tmp, "clone", "-q", "--branch", "feat-cmux-next", str(self.origin), str(tmp / "dev"))
        dev = self.dev = tmp / "dev"
        (dev / "Packages/macOS/CmuxNext/Sources/Mod/W.swift").write_text(
            "import AppKit\nfinal class W: NSWindow {\n    override func resignKey() { super.resignKey() }\n"
            "    override func removeChildWindow(_ w: NSWindow) { super.removeChildWindow(w) }\n}\n")
        (dev / ".github/workflows/a.yml").write_text("name: a moved again\n")
        git(dev, "commit", "-qam", "a super call and a workflow edit")
        hook.rename(hook.with_suffix(".off"))
        git(dev, "push", "-q", "origin", "feat-cmux-next")
        hook.with_suffix(".off").rename(hook)
        self.tip = git(self.origin, "rev-parse", "feat-cmux-next")
        self.answers = tmp / "answers.json"
        self.answers.write_text(json.dumps({"macos": "27.0", "keys": {"NSWindow call:removeChildWindow/1": True}}))

    def push(self) -> subprocess.CompletedProcess:
        return subprocess.run(["/bin/bash", str(HEAL_PUSH), str(self.answers)], cwd=self.work, capture_output=True,
                              text=True, env={"PATH": os.environ["PATH"], "HOME": str(self.work),
                                              "HEAL_REMOTE": str(self.origin), "PYTHON": sys.executable})

    def test_the_github_like_hook_refuses_the_old_table_branch_push(self) -> None:
        # The old step: a new lane/objc-probes-auto-<sha> branch at a feat-cmux-next commit. Refused.
        done = subprocess.run(["git", "push", "-q", str(self.origin), f"{self.tip}:refs/heads/lane/objc-probes-auto-x"],
                              cwd=self.dev, capture_output=True, text=True)
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("without workflows permission", done.stderr)

    def test_fast_forwards_next_by_one_table_only_commit(self) -> None:
        done = self.push()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        new = git(self.origin, "rev-parse", "feat-cmux-next")
        self.assertEqual(git(self.origin, "rev-parse", f"{new}^"), self.tip)  # on the newest tip, not the stale one
        self.assertEqual(git(self.origin, "diff", "--name-only", self.tip, new), TABLE)
        table = json.loads(git(self.origin, "show", f"{new}:{TABLE}"))
        self.assertEqual(table["keys"]["NSWindow call:removeChildWindow/1"], {"27.0": True})
        self.assertEqual(git(self.origin, "for-each-ref", "--format=%(refname)", "refs/heads"),
                         "refs/heads/feat-cmux-next\nrefs/heads/main")  # no branch created

    def test_pushes_nothing_when_the_tip_has_the_rows(self) -> None:
        self.assertEqual(self.push().returncode, 0)
        after_first = git(self.origin, "rev-parse", "feat-cmux-next")
        done = self.push()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(git(self.origin, "rev-parse", "feat-cmux-next"), after_first)

    def test_workflow_pushes_next_with_a_contents_only_token(self) -> None:
        text = HEAL_WORKFLOW.read_text()
        self.assertTrue("scripts/cmux-next/objc-probe-heal-push.sh" in text, "the probe job does not run the heal push")
        self.assertFalse("permission-workflows" in text, "App token scopes are not widened")
        self.assertFalse("lane/objc-probes-auto-" in text, "the job still pushes a feat-cmux-next-based table branch")


if __name__ == "__main__":
    unittest.main()
