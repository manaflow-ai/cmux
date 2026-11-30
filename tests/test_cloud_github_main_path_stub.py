#!/usr/bin/env python3
"""The GitHub main path recording calls no real model: cloud-chat-proof.yml's step passes no Claude login and runs
cloud-github-main-path.py --model-stub, whose chat and pr steps are SKIP with the reason (never a pass) until the
composer can be pointed at a machine the run made first.

Leo, 2026-11-30: "id rather we just remove all the true calls to models cuz we've basically got a handle on what kinds
of tools and folders they expect at this point".
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cloud-chat-proof.yml"
SCRIPT = ROOT / "scripts/cmux-next/cloud-github-main-path.py"


def step(name: str) -> str:
    for s in re.split(r"\n      - name: ", WORKFLOW.read_text(encoding="utf-8")):
        if s.startswith(name):
            return s
    raise AssertionError(f"no step {name!r}")


class GitHubMainPathCallsNoRealModel(unittest.TestCase):
    def test_step_passes_no_model_secret(self) -> None:
        text = step("GitHub main path recording")
        for name in ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "CODEX_AUTH_JSON",
                     "CMUX_JOURNEY_CLAUDE_OAUTH_POOL"):
            self.assertNotIn(f"secrets.{name}", text, name)
        self.assertIn("--model-stub", text)

    def test_stub_skips_chat_and_pr_never_passes_them(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        self.assertIn('"--model-stub"', src)
        self.assertIn('claude = "" if args.model_stub else', src)
        block = src[src.index("    if args.model_stub:\n        for name in"):src.index('    begin("chat")')]
        self.assertIn('("chat", "pr")', block)
        self.assertIn('"ok": None', block)
        self.assertIn('"SKIP', src[src.index("def ok_word"):src.index("def api_get")])


if __name__ == "__main__":
    unittest.main()
