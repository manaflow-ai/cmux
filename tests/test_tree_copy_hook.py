#!/usr/bin/env python3
"""The project's PreToolUse(Bash) hook refuses a whole checkout written into a temp folder.

An agent that makes a fresh copy of this tree per experiment (`git worktree add /tmp/...`, `git archive | tar -x`,
a local `git clone`, `cp -R` of the checkout) writes tens of thousands of files, then removes them. macOS keeps one
file event per file for every process that watches the disk, and on a developer Mac that memory was not given back
until the machine had to be reset. The judge is scripts/agent-hooks/tree_copy.py, a byte copy of the agent guard
the cmux maintainers keep beside their other guards; .claude/settings.json runs it through
scripts/agent-hooks/pre-tool-use-tree-copy.sh.
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / "scripts/agent-hooks/pre-tool-use-tree-copy.sh"
JUDGE = ROOT / "scripts/agent-hooks/tree_copy.py"
SETTINGS = ROOT / ".claude/settings.json"


def run_hook(command: str, cwd: str, env_dir: str | None = None) -> str:
    payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": command}, "cwd": cwd})
    env = {k: v for k, v in os.environ.items() if k != "CLAUDE_PROJECT_DIR"}
    if env_dir:
        env["CLAUDE_PROJECT_DIR"] = env_dir
    return subprocess.run(["bash", str(HOOK)], input=payload, capture_output=True, text=True, timeout=60,
                          env=env, cwd=cwd).stdout


class TreeCopyHook(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.checkout = Path(self.tmp.name) / "checkout"
        (self.checkout / ".git").mkdir(parents=True)

    def test_the_project_settings_run_the_hook_on_bash(self):
        entries = json.loads(SETTINGS.read_text())["hooks"]["PreToolUse"]
        commands = [h["command"] for e in entries if e.get("matcher") == "Bash" for h in e["hooks"]]
        self.assertTrue(any("scripts/agent-hooks/pre-tool-use-tree-copy.sh" in c for c in commands), commands)

    def test_whole_tree_copies_into_a_temp_folder_are_refused(self):
        for command in (
            'd=$(mktemp -d) && git worktree add --detach "$d" HEAD',
            "git worktree add ${TMPDIR}/exp HEAD",
            'git archive HEAD | tar -x -C "$(mktemp -d)"',
            f"git clone {self.checkout} /private/tmp/copy",
            f"cp -R {self.checkout} /tmp/copy",
            "# one more experiment\ngit worktree add /tmp/x HEAD",
            "# don't keep the old one\ngit worktree add /tmp/x HEAD",
            "git archive --format=tar HEAD 2>/dev/null | tar -x -C /tmp/x",
        ):
            with self.subTest(command=command):
                out = run_hook(command, str(self.checkout), str(ROOT))
                self.assertIn('"permissionDecision": "deny"', out)
                self.assertIn("checkout --detach -f REF", out)

    def test_narrow_or_kept_work_passes(self):
        for command in (
            "ls",
            "git worktree add ../exp HEAD",
            "git archive HEAD -- scripts/ci | tar -x -C /tmp/x",
            "git show HEAD:README.md > /tmp/r",
            "git -C /tmp/x checkout --detach -f HEAD && git -C /tmp/x clean -fdx",
            "CMUX_TREE_COPY_OK=bisect git worktree add /tmp/x HEAD",
        ):
            with self.subTest(command=command):
                self.assertEqual(run_hook(command, str(ROOT), str(ROOT)), "")  # a checkout outside the temp folders

    def test_a_relative_destination_from_a_temp_folder_is_refused(self):
        out = run_hook("git worktree add ../exp-3 HEAD", str(self.checkout), str(ROOT))  # under the temp folder
        self.assertIn('"permissionDecision": "deny"', out)

    def test_the_settings_command_finds_the_hook_without_the_project_dir(self):
        # Claude runs the settings.json command in the session's folder; without CLAUDE_PROJECT_DIR it falls back to
        # the checkout's top.
        entries = json.loads(SETTINGS.read_text())["hooks"]["PreToolUse"]
        command = next(h["command"] for e in entries if e.get("matcher") == "Bash" for h in e["hooks"]
                       if "pre-tool-use-tree-copy.sh" in h["command"])
        payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": "git worktree add /tmp/x HEAD"},
                              "cwd": str(ROOT)})
        env = {k: v for k, v in os.environ.items() if k != "CLAUDE_PROJECT_DIR"}
        out = subprocess.run(["bash", "-c", command], input=payload, capture_output=True, text=True, timeout=60,
                             env=env, cwd=ROOT / "scripts").stdout
        self.assertIn('"permissionDecision": "deny"', out)

    def test_input_the_judge_cannot_read_allows(self):
        self.assertTrue(JUDGE.is_file())
        for text in ("worktree {", '{"tool_input": "worktree"}', '{"tool_input": {"command": 7}, "x": "worktree"}'):
            with self.subTest(text=text):
                out = subprocess.run(["bash", str(HOOK)], input=text, capture_output=True, text=True,
                                     timeout=60).stdout
                self.assertEqual(out, "")


if __name__ == "__main__":
    unittest.main()
