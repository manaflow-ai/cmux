#!/usr/bin/env python3
"""Detector for the class "a Cloud chat proof reds on a real model's quota or login" (run 46320933731: the claude
proof stopped at "pick claude login", HTTP 429): the nightly's chat steps run --model-stub (no real model call), and
the stub's turn, logins and verdict hold their shape.

Leo, 2026-11-30: "id rather we just remove all the true calls to models" / "honestly cant we just simulate the response".
"""
import hashlib
import base64
import json
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
sys.path.insert(0, str(ROOT / "tests/fixtures/model-stub"))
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
            self.assertIn("PROOF_MODEL_STUB: --model-stub", step)

    def test_no_real_login_reaches_a_chat_step(self):
        for step in chat_steps():
            for secret in ("CLAUDE_CODE_OAUTH_TOKEN", "CODEX_AUTH_JSON", "CMUX_JOURNEY_CLAUDE"):
                self.assertNotIn(f"secrets.{secret}", step)

    def test_empty_folder_turn_calls_this_folder_in_both_agents(self):
        import model_stub
        turn = proof_model_stub.script("https://example.com/", "M", None, "e.txt", "emptyab")
        model_stub.check_steps("turn", turn["steps"])
        results = ["/home/cmux/work\n", "/home/cmux/work is a live projection of x. It is not a git repository.", "projected=true\n"]
        call = model_stub.anthropic_tool_call(turn["steps"][1], ["Bash", "mcp__cmux-cloud-repos__this_folder"], "n", results[:1])
        self.assertEqual(call, {"name": "mcp__cmux-cloud-repos__this_folder", "input": {"path": "/home/cmux/work"}})
        self.assertEqual(model_stub.openai_tool_call(turn["steps"][1], ["exec_command", "cmux-cloud-repos__this_folder"],
                                                     "n", results[:1])["name"], "cmux-cloud-repos__this_folder")
        reply = model_stub.render(turn["steps"][-1]["text"], "n", results + ["Example Domain\nExample Domain\n"])
        self.assertIn("\nprojected=true /home/cmux/work is a live projection", reply)


class StubShape(unittest.TestCase):
    def test_made_up_claude_login_passes_the_cache_check(self):
        self.assertTrue(claude_login_cache.valid(proof_model_stub.claude_login()))

    def test_codex_login_bearer_is_its_access_token(self):
        login = proof_model_stub.codex_login(now=1_700_000_000)
        self.assertEqual(proof_model_stub.bearer(False, login), json.loads(login)["tokens"]["access_token"])
        self.assertEqual(proof_model_stub.bearer(True, "tok"), "tok")

    def test_codex_login_passes_acpmux_chatgpt_import(self):
        # chatgpt/import.rs: refresh, access and ID tokens; the ID token's aud names Codex's client and it has a sub.
        rust = (ROOT / "cmux-tui/crates/acpmux/src/chatgpt/mod.rs")
        if rust.exists():
            self.assertIn(f'CODEX_CLIENT_ID: &str = "{proof_model_stub.CODEX_CLIENT_ID}"', rust.read_text())
        tokens = json.loads(proof_model_stub.codex_login(now=1_700_000_000))["tokens"]
        for key in ("refresh_token", "access_token", "id_token"):
            self.assertTrue(tokens[key])
        body = tokens["id_token"].split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
        self.assertIn(proof_model_stub.CODEX_CLIENT_ID, claims["aud"])
        self.assertTrue(claims["sub"])
        self.assertTrue(claims["https://api.openai.com/auth"]["chatgpt_account_id"])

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
