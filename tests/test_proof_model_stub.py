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
sys.path.insert(0, str(ROOT / "tests/fixtures/model-stub"))
import claude_login_cache  # noqa: E402
import proof_model_stub  # noqa: E402
import importlib.util  # noqa: E402
import base64  # noqa: E402

_spec = importlib.util.spec_from_file_location("cloud_chat_matrix", ROOT / "scripts/cmux-next/cloud-chat-matrix.py")
matrix = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(matrix)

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


def matrix_steps() -> list[str]:
    """The staging and prod "Cloud workspace matrix" steps' text (env and run)."""
    steps = re.split(r"\n      - name: ", WORKFLOW.read_text(encoding="utf-8"))
    return [s for s in steps if re.match(r"(Staging|Prod) Cloud workspace matrix", s)]


class MatrixCallsNoRealModel(unittest.TestCase):
    # Leo, 2026-11-30: "id rather we just remove all the true calls to models cuz we've basically got a handle on
    # what kinds of tools and folders they expect at this point".
    def test_both_matrix_steps_run_the_stub_with_no_real_login(self):
        steps = matrix_steps()
        self.assertEqual(len(steps), 2, "expected the staging and prod matrix steps")
        for step in steps:
            self.assertIn("--model-stub", step)
            self.assertNotIn("secrets.CLAUDE_CODE_OAUTH_TOKEN", step)
            self.assertNotIn("secrets.CODEX_AUTH_JSON", step)
            self.assertNotIn("CMUX_JOURNEY_CLAUDE_OAUTH_POOL", step)

    def test_cell_turns(self):
        claude = matrix.stub_cell_script("claude", ask_word=True, projection=False, form="MATRIX_OK word=<the word>")
        self.assertEqual(claude["steps"][0]["tool"]["name"], "Grep")  # a file tool: the prompt forbids a shell
        self.assertEqual(claude["steps"][0]["tool"]["input"]["path"], matrix.WORD_FILE)
        self.assertEqual(claude["steps"][-1]["text"], "MATRIX_OK word={{result.0~(w[0-9a-f]{10})}}")
        codex = matrix.stub_cell_script("codex", ask_word=True, projection=False, form="MATRIX_OK word=<the word>")
        self.assertEqual(codex["steps"][0], {"shell": f"cat {matrix.WORD_FILE}"})
        empty = matrix.stub_cell_script("claude", ask_word=False, projection=False, form="MATRIX_OK")
        self.assertEqual(empty["steps"], [{"text": "MATRIX_OK"}])
        proj = matrix.stub_cell_script("claude", ask_word=True, projection=True, form="PROJECTION_OK")
        self.assertEqual(len(proj["steps"]), 3)
        for word in ("projection-edit.txt", "rm projection-delete.txt", "projection-rename-new.txt",
                     "projection-created.txt", "caseonly.txt"):
            self.assertIn(word, proj["steps"][1]["shell"])
        self.assertEqual(proj["steps"][-1]["text"], "PROJECTION_OK word={{result.0~(w[0-9a-f]{10})}}")

    def test_stub_route_fails_the_cell(self):
        cell = {"start_exit": 0, "model_stub": {"ok": False, "verdict": "no model request"}}
        self.assertIn("model stub route (no model request)", matrix.verdict(cell, "canary"))


class StubShape(unittest.TestCase):
    def test_codex_login_names_the_codex_client(self):
        token = json.loads(proof_model_stub.codex_login())["tokens"]["id_token"].split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(token + "=" * (-len(token) % 4)))
        self.assertEqual(claims["aud"], "app_EMoamEEZ73f0CkXaXp7hrann")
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


class CheckStub(unittest.TestCase):
    def test_starts_and_answers_models(self):
        import tempfile, urllib.request
        with tempfile.TemporaryDirectory() as home:
            proc, base, why = proof_model_stub.start_check_stub(home)
            self.assertIsNotNone(proc, why)
            try:
                with urllib.request.urlopen(base + "/v1/models", timeout=10) as r:
                    self.assertEqual(r.status, 200)
            finally:
                proc.kill()
                proc.wait()

    def test_a_stub_that_does_not_listen_says_why(self):
        import tempfile
        from unittest import mock
        with tempfile.TemporaryDirectory() as home:
            broken = Path(home, "broken.py")
            broken.write_text("import sys\nsys.stderr.write('bind refused here')\nsys.exit(3)\n")
            with mock.patch.object(proof_model_stub, "STUB_PY", broken):
                proc, base, why = proof_model_stub.start_check_stub(home, wait_s=5)
        self.assertIsNone(proc)
        self.assertIn("exited 3", why)
        self.assertIn("bind refused here", why)


if __name__ == "__main__":
    unittest.main()
