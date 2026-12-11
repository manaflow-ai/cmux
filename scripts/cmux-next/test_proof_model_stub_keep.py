"""proof_model_stub.keep_command against a scratch settings.json: a kept stub is reported, a lost one is pointed back
(run 47475882771: the proof's Claude turn went to the Cloud edge, "401 OAuth access token is invalid")."""
import json
import pathlib
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import proof_model_stub as pms  # noqa: E402


class KeepCommand(unittest.TestCase):
    def run_keep(self, settings, choice):
        with tempfile.TemporaryDirectory() as d:
            root = pathlib.Path(d)
            claude, guest, choice_dir = root / "claude", root / "guest", root / "choice"
            claude.mkdir()
            guest.mkdir()
            if settings is not None:
                (claude / "settings.json").write_text(json.dumps(settings))
            if choice is not None:
                choice_dir.mkdir()
                (choice_dir / "claude").write_text(choice + "\n")

            def local(text):
                return (text.replace(pms.CLAUDE_CHOICE_DIR, str(choice_dir)).replace(pms.GUEST_DIR, str(guest))
                        .replace("/home/cmux/.claude", str(claude)))
            (guest / "proof-model-stub-point.py").write_text(local(pms.CLAUDE_SETTINGS_PROGRAM))
            out = subprocess.run(["bash", "-c", local(pms.keep_command("4321", "made-up"))],
                                 capture_output=True, text=True, check=True).stdout
            return out, json.loads((claude / "settings.json").read_text())

    def test_kept_stub_is_left_alone(self):
        out, after = self.run_keep({"env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:4321"}}, "own")
        self.assertIn("@@stub-kept", out)
        self.assertTrue(pms.kept(out))
        self.assertNotIn("ANTHROPIC_API_KEY", after["env"])

    def test_lost_stub_is_pointed_back(self):
        out, after = self.run_keep({"env": {}}, None)
        self.assertIn("@@stub-lost", out)
        self.assertTrue(pms.kept(out))
        self.assertEqual(after["env"]["ANTHROPIC_BASE_URL"], "http://127.0.0.1:4321")
        self.assertEqual(after["env"]["ANTHROPIC_API_KEY"], "made-up")

    def test_lost_choice_counts_as_lost(self):
        out, _ = self.run_keep({"env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:4321"}}, "team")
        self.assertIn("@@stub-lost", out)

    def test_failed_repoint_is_not_kept(self):
        self.assertFalse(pms.kept("@@stub-lost settings.json missing\nTraceback"))


if __name__ == "__main__":
    unittest.main()
