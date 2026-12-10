#!/usr/bin/env python3
"""The agent scan guard (scripts/agent_scan_guard.py) refuses walks of the home folder, the worktree
farm and `/`, lets a checkout's own searches run, and is wired into the Claude and Codex hooks
(cmux#74402: a dozen agent `find` scans of ~ ran for hours on a Mac at 100% CPU)."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / "scripts" / "agent_scan_guard.py"
BASE_GUARDS = "origin/feat-cmux-next:scripts/ci/guards-from-base.sh"
sys.path.insert(0, str(GUARD.parent))
import agent_scan_guard  # noqa: E402


class AgentScanGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        base = Path(self.temp.name).resolve()
        self.home = base / "home"
        self.farm = self.home / "code" / "farm"
        self.checkout = self.farm / "cmux-1234-fix"
        (self.checkout / "Packages").mkdir(parents=True)
        (self.checkout / ".git").write_text("gitdir: elsewhere\n")
        self.cwd = str(self.checkout / "Packages")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def refused(self, command, cwd: str | None = None) -> bool:
        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": cwd or self.cwd}
        return agent_scan_guard.verdict(payload, home=str(self.home)) is not None

    def test_walks_of_home_disk_and_farm_are_refused(self) -> None:
        for command in [
            "find ~ -name '*.log'",
            "find $HOME -type d -name .git",
            f"find {self.home}/code -type d -name .git -print | head -80",
            f"find {self.farm} -name AGENTS.md",
            "rg -n TODO /",
            "timeout 30 rg -n TODO ~",
            "cd ~ && rg foo",
            "grep -rn foo ../..",
            f"du -sh {self.home}/code",
            "ls -R ~",
            "fd -t f node_modules ~",
            "xargs -0 -n 4 rg needle ~",
        ]:
            with self.subTest(command=command):
                self.assertTrue(self.refused(command))

    def test_searches_inside_the_checkout_and_shallow_looks_run(self) -> None:
        for command in [
            "find . -name x",
            "find .. -name AGENTS.md -print",
            "rg foo",
            "grep -rn foo ..",
            "git grep foo",
            "ls -lrt ~",
            "grep foo ~/notes.txt",
            f"find {self.farm} -maxdepth 2 -name 'cmux-1234*'",
            "rg --max-depth 1 foo ~",
            "fd -d 2 x ~",
            f"du -sh {self.checkout}",
            "CMUX_ALLOW_BROAD_SCAN=1 find ~ -name x",
            "echo find ~",
        ]:
            with self.subTest(command=command):
                self.assertFalse(self.refused(command))

    def test_codex_shell_argv_is_read(self) -> None:
        self.assertTrue(self.refused(["bash", "-lc", "find ~ -name x"]))
        self.assertFalse(self.refused(["bash", "-lc", "find . -name x"]))

    def test_the_hook_exits_2_with_the_reason_and_never_fails_closed(self) -> None:
        env = {**os.environ, "HOME": str(self.home)}
        payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": "find ~ -name x"}, "cwd": self.cwd})
        result = subprocess.run([sys.executable, "-I", str(GUARD)], input=payload, capture_output=True, text=True, env=env)
        self.assertEqual(result.returncode, 2)
        self.assertIn("agent scan guard", result.stderr)
        self.assertIn("CMUX_ALLOW_BROAD_SCAN=1", result.stderr)
        for garbage in ["", "not json", "[]", json.dumps({"tool_input": "x"})]:
            result = subprocess.run([sys.executable, "-I", str(GUARD)], input=garbage, capture_output=True, text=True, env=env)
            self.assertEqual(result.returncode, 0, garbage)

    def test_a_checkout_without_the_guard_never_blocks(self) -> None:
        # Python exits 2 on a missing script, which Claude Code reads as "refuse": the hook command must
        # let every command run in a checkout from before the guard existed.
        # Claude Code runs it through scripts/ci/guards-from-base.sh read from origin/feat-cmux-next, which this
        # temporary folder lacks; Codex from the checkout.
        for name, hooks in [("claude", ROOT / ".claude" / "settings.json"), ("codex", ROOT / ".codex" / "hooks.json")]:
            config = json.loads(hooks.read_text())
            command = next(hook["command"] for entry in config["hooks"]["PreToolUse"] for hook in entry["hooks"]
                           if "agent_scan_guard.py" in hook["command"] or BASE_GUARDS in hook["command"])
            payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": "find ~ -name x"}})
            env = {**os.environ, "CLAUDE_PROJECT_DIR": self.temp.name}
            result = subprocess.run(["bash", "-c", command], input=payload, capture_output=True, text=True,
                                    env=env, cwd=self.temp.name)
            self.assertEqual(result.returncode, 0, f"{name}: {result.stderr}")

    def test_claude_and_codex_hooks_run_it_before_every_shell_command(self) -> None:
        claude = json.loads((ROOT / ".claude" / "settings.json").read_text())
        commands = [hook["command"] for entry in claude["hooks"]["PreToolUse"] if entry.get("matcher") == "Bash"
                    for hook in entry["hooks"]]
        # From the base, never the checkout (tests/test_guard_hooks_from_base.py): guards-from-base.sh runs the
        # base's copy for every shell command.
        self.assertTrue(any(BASE_GUARDS in command for command in commands), commands)
        self.assertFalse(any("scripts/agent_scan_guard.py" in command for command in commands), commands)
        self.assertIn("scripts/agent_scan_guard.py", (ROOT / "scripts/ci/guards-from-base.sh").read_text())
        codex = json.loads((ROOT / ".codex" / "hooks.json").read_text())
        commands = [hook["command"] for entry in codex["hooks"]["PreToolUse"] for hook in entry["hooks"]]
        self.assertTrue(any("scripts/agent_scan_guard.py" in command for command in commands), commands)


if __name__ == "__main__":
    unittest.main()
