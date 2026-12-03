"""The cold-model checker's --model-stub mode: its scripts, and the login check on the stub's log."""
from __future__ import annotations

import hashlib
import json
import runpy
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts/cmux-next"
sys.path.insert(0, str(SCRIPTS))
checker = runpy.run_path(str(SCRIPTS / "ext-recipe-cold-model.py"))
PROMPTS = ROOT / "skills/cmux-extension-author/prompts"
ANSWERS = ROOT / "tests/fixtures/model-stub/customize-prompts"
sys.path.insert(0, str(ROOT / "tests/fixtures/model-stub"))
import model_stub  # noqa: E402


class ModelStubMode(unittest.TestCase):
    def test_every_prompt_has_a_stub_answer_and_a_valid_script(self):
        pages = sorted(p for p in PROMPTS.glob("*.md") if p.stem != "README")
        self.assertTrue(pages)
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        for page in pages:
            with self.subTest(page=page.stem):
                prompt = checker["PROMPT_BLOCK"].search(page.read_text()).group(1)
                folder = Path(root.name) / "cold-x"
                script = checker["stub_script"](page, prompt, folder)
                model_stub.load_script_value(script)
                steps = script["steps"]
                surface = checker["DOCS_SURFACE"].search(prompt).group(1)
                self.assertEqual(steps[0], {"shell": f"cmux customize docs {surface}"})
                writes = [s["tool"]["input"]["file_path"] for s in steps if "tool" in s]
                self.assertIn(str(folder / "cmux-app.json"), writes)
                self.assertTrue(all(w.startswith(str(folder) + "/") for w in writes))
                self.assertEqual(steps[-2], {"shell": "cmux ext dev --once --headless --json"})
                self.assertIn("text", steps[-1])

    def test_a_prompt_with_no_answer_is_refused(self):
        with tempfile.TemporaryDirectory() as root:
            page = Path(root) / "no-such-prompt.md"
            with self.assertRaisesRegex(ValueError, "no stub answer"):
                checker["stub_script"](page, "Run `cmux customize docs section`", Path(root))

    def test_the_login_check_reads_the_stub_log(self):
        token = "stub-abc"
        good = hashlib.sha256(token.encode()).hexdigest()
        with tempfile.TemporaryDirectory() as root:
            log = Path(root) / "requests.jsonl"
            verdict = checker["stub_verdict"]
            self.assertEqual(verdict(log, token), (0, "Claude Code sent the model stub no turn request"))
            log.write_text(json.dumps({"protocol": "anthropic", "side": True, "cred_sha256": good}) + "\n")
            self.assertIn("no turn request", verdict(log, token)[1])
            with log.open("a") as f:
                f.write(json.dumps({"protocol": "anthropic", "step": 0, "cred_sha256": good}) + "\n")
            self.assertEqual(verdict(log, token), (2, None))
            with log.open("a") as f:
                f.write(json.dumps({"protocol": "anthropic", "step": 1, "cred_sha256": "0" * 64}) + "\n")
            self.assertEqual(verdict(log, token), (3, "1 of 3 model requests did not carry the made-up login"))

    def test_claude_code_gets_no_real_login(self):
        import os
        config = tempfile.TemporaryDirectory()
        self.addCleanup(config.cleanup)
        saved = dict(os.environ)
        os.environ.update({"CLAUDE_CODE_OAUTH_TOKEN": "real", "ANTHROPIC_API_KEY": "real"})
        try:
            env = checker["stub_env"]("http://127.0.0.1:1", "stub-x", Path(config.name))
        finally:
            os.environ.clear()
            os.environ.update(saved)
        self.assertNotIn("CLAUDE_CODE_OAUTH_TOKEN", env)
        self.assertNotIn("ANTHROPIC_API_KEY", env)
        self.assertEqual((env["ANTHROPIC_BASE_URL"], env["ANTHROPIC_AUTH_TOKEN"]), ("http://127.0.0.1:1", "stub-x"))


if __name__ == "__main__":
    unittest.main()
