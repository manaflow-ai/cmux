#!/usr/bin/env python3
"""base_red_fix_dedup.py: a second fix pull request for a base red that already has an open fix is
refused at `gh pr create`, naming the open one (2026-12-06: five fix pull requests for the #75699
compile break in two hours); other pull requests, and a fix with a stated reason, go ahead."""
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("base_red_fix_dedup", ROOT / "scripts/ci/base_red_fix_dedup.py")
dedup = importlib.util.module_from_spec(SPEC)
sys.modules["base_red_fix_dedup"] = dedup
SPEC.loader.exec_module(dedup)
HOOK = ROOT / "scripts/ci/base-red-fix-hook.sh"

PROVIDER = "Packages/macOS/CmuxNext/Sources/CmuxNextPages/FileTreePageProvider.swift"
SERVICE = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/Pages/FileTree/FileTreePageService.swift"


def fix(number: int, title: str, body: str, files: list[str], branch: str = "") -> dict:
    text = f"{title}\n{body}"
    return {"number": number, "title": title, "url": f"https://github.com/o/r/pull/{number}",
            "branch": branch or f"b{number}", "refs": dedup.refs(text, number), "files": files}


OPEN_75795 = fix(75795, "fix(files): type the remote listing closures so feat-cmux-next compiles again "
                 "(base red from #75699)", "Base-red-sig: cmux-next/compile ...", [PROVIDER, SERVICE])


class Repo:
    """A git checkout with an origin/feat-cmux-next and a branch that changes `files`."""

    made: list = []

    def __init__(self, files: list[str]):
        self.dir = tempfile.TemporaryDirectory()
        Repo.made.append(self.dir)
        d = self.dir.name
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        git = lambda *a: subprocess.run(["git", "-C", d, *a], check=True, capture_output=True, env=env)
        git("init", "-q", "-b", "fix")
        git("-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q", "--allow-empty", "-m", "base")
        git("update-ref", "refs/remotes/origin/feat-cmux-next", "HEAD")
        git("remote", "add", "origin", "https://github.com/o/r.git")
        for name in files:
            path = Path(d) / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x\n")
        git("add", "-A")
        git("-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q", "-m", "fix")

    def payload(self, command: str) -> dict:
        return {"tool_name": "Bash", "cwd": self.dir.name, "tool_input": {"command": command}}


def decide(payload: dict, fixes: list[dict] | None) -> dict | None:
    return dedup.claude_hook(payload, fixes_of=lambda slug: fixes)


class Dedup(unittest.TestCase):
    def tearDown(self):
        while Repo.made:
            Repo.made.pop().cleanup()

    def test_the_fourth_fix_for_75699_is_refused_and_names_the_open_one(self):
        repo = Repo([PROVIDER, SERVICE])
        body = Path(repo.dir.name) / "body.md"
        body.write_text("Since #75699, feat-cmux-next does not compile.\n")
        answer = decide(repo.payload(
            f"gh pr create -R o/r --base feat-cmux-next --title 'Files page is Data (fixes the #75699 base red)' "
            f"--body-file {body}"), [OPEN_75795])
        spec = answer["hookSpecificOutput"]
        self.assertEqual(spec["permissionDecision"], "deny")
        self.assertIn("#75795", spec["permissionDecisionReason"])
        self.assertIn("base-red-fix-duplicate-ok:", spec["permissionDecisionReason"])

    def test_same_break_by_a_shared_file_with_no_pull_request_named(self):
        repo = Repo([PROVIDER])
        answer = decide(repo.payload("gh pr create --title 'base red: provider parses Data' --body 'x'"),
                        [OPEN_75795])
        self.assertEqual(answer["hookSpecificOutput"]["permissionDecision"], "deny")

    def test_a_stated_reason_lets_it_through(self):
        repo = Repo([PROVIDER])
        answer = decide(repo.payload(
            "gh pr create --title 'base red: provider' --body 'why\nbase-red-fix-duplicate-ok: #75795 does not compile'"),
            [OPEN_75795])
        self.assertIsNone(answer)

    def test_other_pull_requests_go_ahead(self):
        # Not a base-red fix.
        repo = Repo([PROVIDER])
        self.assertIsNone(decide(repo.payload("gh pr create --title 'files: a nicer tree' --body 'x'"), [OPEN_75795]))
        # Another break: other files, no shared pull request.
        other = Repo(["Packages/macOS/CmuxNext/Sources/CmuxNextMobile/MobileHost/X.swift"])
        self.assertIsNone(decide(other.payload(
            "gh pr create --title 'base red: invalid redeclaration of SessionExposureError (#74898)' --body x"),
            [OPEN_75795]))
        # Into another base.
        self.assertIsNone(decide(repo.payload("gh pr create --base main --title 'base red' --body x"), [OPEN_75795]))
        # Its own pull request (the same branch) is not a duplicate.
        mine = dict(OPEN_75795, branch="fix")
        self.assertIsNone(decide(repo.payload("gh pr create --title 'base red: x' --body '#75699'"), [mine]))
        # GitHub unread refuses nothing.
        self.assertIsNone(decide(repo.payload("gh pr create --title 'base red: x' --body '#75699'"), None))
        # Not a create.
        self.assertIsNone(decide(repo.payload("gh pr view 75795"), [OPEN_75795]))

    def test_land_queue_mode_lists_the_other_fixes_of_its_break(self):
        mine = fix(75808, "Files page is Data (fixes the #75699 base red)", "", [PROVIDER, SERVICE])
        unrelated = fix(75818, "a check for duplicate Swift types", "", ["scripts/x.py"])
        found = dedup.for_pr("o/r", 75808, fixes_of=lambda slug: [OPEN_75795, mine, unrelated])
        self.assertEqual([d["number"] for d in found], [75795])

    def test_the_hook_script_skips_python_for_other_commands(self):
        done = subprocess.run(["bash", str(HOOK)], input=json.dumps({"tool_input": {"command": "ls"}}),
                              capture_output=True, text=True, timeout=10)
        self.assertEqual((done.returncode, done.stdout), (0, ""))


if __name__ == "__main__":
    unittest.main()
