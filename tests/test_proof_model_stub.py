#!/usr/bin/env python3
"""Detector for the class "a Cloud chat proof reds on a real model's quota or login" (run 46320933731: the claude
proof stopped at "pick claude login", HTTP 429): the nightly's chat steps run --model-stub (no real model call), and
the stub's turn, logins and verdict hold their shape.

Leo, 2026-11-30: "id rather we just remove all the true calls to models" / "honestly cant we just simulate the response".
"""
import base64
import hashlib
import json
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
import claude_login_cache  # noqa: E402
import proof_model_stub  # noqa: E402

WORKFLOW = ROOT / ".github/workflows/cloud-chat-proof.yml"


def chat_steps() -> list[str]:
    """The staging and prod "Cloud chat and reply" steps' text (env and run)."""
    text = WORKFLOW.read_text(encoding="utf-8")
    steps = re.split(r"\n      - name: ", text)
    return [s for s in steps if re.match(r"(Staging|Prod) Cloud chat and reply", s)]


class WorkflowCallsNoRealModel(unittest.TestCase):
    def test_both_chat_steps_run_the_stub(self):
        steps = chat_steps()
        self.assertEqual(len(steps), 2, "expected the staging and prod chat steps")
        for step in steps:
            self.assertIn("$PROOF_MODEL_STUB", step)
            self.assertIn("PROOF_MODEL_STUB: ${{ !inputs.empty_folder && '--model-stub' || '' }}", step)

    def test_real_logins_only_reach_the_unscripted_empty_folder_turn(self):
        for step in chat_steps():
            for line in step.splitlines():
                if "secrets.CLAUDE_CODE_OAUTH_TOKEN" in line or "secrets.CODEX_AUTH_JSON" in line:
                    self.assertIn("inputs.empty_folder &&", line, line)


class StubShape(unittest.TestCase):
    def test_made_up_claude_login_passes_the_cache_check(self):
        self.assertTrue(claude_login_cache.valid(proof_model_stub.claude_login()))

    def test_codex_login_bearer_is_its_access_token(self):
        login = proof_model_stub.codex_login(now=1_700_000_000)
        self.assertEqual(proof_model_stub.bearer(False, login), json.loads(login)["tokens"]["access_token"])
        self.assertEqual(proof_model_stub.bearer(True, "tok"), "tok")

    def test_codex_login_passes_acpmux_import_checks(self):
        # Run 46450289766: acpmux refused the stub's Codex login (chatgpt.wrong_client): its ID token had no `aud`.
        # The import (chatgpt/import.rs, jwt::unverified + claims_of) needs aud = CODEX_CLIENT_ID, a sub, an account.
        rs = proof_model_stub.ACPMUX_CODEX_CLIENT_RS.read_text(encoding="utf-8")
        self.assertIn(f'pub const CODEX_CLIENT_ID: &str = "{proof_model_stub.CODEX_CLIENT_ID}";', rs)
        tokens = json.loads(proof_model_stub.codex_login(now=1_700_000_000))["tokens"]
        body = tokens["id_token"].split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
        self.assertIn(proof_model_stub.CODEX_CLIENT_ID, claims["aud"])
        self.assertTrue(claims["sub"])
        self.assertTrue(claims["https://api.openai.com/auth"]["chatgpt_account_id"])
        self.assertTrue(tokens["refresh_token"] and tokens["access_token"])

    def test_turn_reads_folder_and_browser_then_replies(self):
        turn = proof_model_stub.script("https://example.com/?x=1", "MARK", "cmux-folder-proof.txt")
        steps = turn["steps"]
        self.assertEqual(steps[0], {"shell": "cat cmux-folder-proof.txt"})
        self.assertIn("agent-browser open", steps[1]["shell"])
        self.assertTrue(steps[2]["text"].startswith("MARK title="))
        self.assertIn("folder={{result.0", steps[2]["text"])
        no_folder = proof_model_stub.script("https://example.com/", "MARK", None)["steps"]
        self.assertEqual(len(no_folder), 2)
        self.assertNotIn("folder=", no_folder[1]["text"])

    def test_install_command_points_the_agent_and_says_ready(self):
        for claude in (True, False):
            cmd = proof_model_stub.install_command(claude, "nonce123", {"version": 1, "steps": []})
            self.assertTrue(cmd.endswith('echo "stub-ready $port"'))
            self.assertIn("nonce123", cmd)

    def test_verdict(self):
        want = "tok"
        sha = hashlib.sha256(want.encode()).hexdigest()
        row = lambda **kw: json.dumps({"method": "POST", "step": 0, "protocol": "anthropic", **kw})  # noqa: E731
        ok, cause, summary = proof_model_stub.verdict("\n".join([row(cred_sha256=sha), row(cred_sha256="x", side=True)]), want)
        self.assertTrue(ok, cause)
        self.assertEqual(summary["turn_requests"], 1)
        ok, cause, _ = proof_model_stub.verdict("", want)
        self.assertFalse(ok)
        self.assertIn("no model request", cause)
        ok, cause, _ = proof_model_stub.verdict(row(cred_sha256="other"), want)
        self.assertFalse(ok)
        self.assertIn("did not carry the login", cause)


if __name__ == "__main__":
    unittest.main()
