#!/usr/bin/env python3
"""slot_chat_seed.py: a slot's acpmux home gets one whole chat from a chat-sim fixture, and nothing else changes."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "slot_chat_seed.py"


def run(*args):
    return subprocess.run([sys.executable, "-I", str(SCRIPT), *map(str, args)], capture_output=True, text=True)


class SlotChatSeed(unittest.TestCase):
    def test_the_checked_in_default_fixture_seeds_a_readable_chat(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            other = home / "sessions" / "keep" / "session.json"
            other.parent.mkdir(parents=True)
            other.write_text("{}")
            done = run(home)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertIn("seeded", done.stdout)
            chat = home / "sessions" / "chat-sim-fixture"
            doc = json.loads((chat / "session.json").read_text())
            lines = (chat / "events" / "000001.ndjson").read_text().splitlines()
            self.assertEqual(doc["schema"], "acpmux.session.v1")
            self.assertEqual(doc["lastSeq"], json.loads(lines[-1])["seq"])
            self.assertTrue(all("sessionId" not in json.loads(l) for l in lines))
            self.assertEqual(other.read_text(), "{}")

    def test_a_reply_replaces_the_last_assistant_message_and_nothing_else(self):
        with tempfile.TemporaryDirectory() as tmp:
            reply = Path(tmp) / "reply.md"
            reply.write_text("see manaflow-ai/cmux#1 and #2")
            plain = Path(tmp) / "plain"
            said = Path(tmp) / "said"
            self.assertEqual(run(plain).returncode, 0)
            done = run(said, "--reply", reply)
            self.assertEqual(done.returncode, 0, done.stderr)
            read = lambda home: [json.loads(l) for l in (home / "sessions" / "chat-sim-fixture" / "events" / "000001.ndjson").read_text().splitlines()]
            texts = [r["msg"]["params"]["update"]["content"]["text"] for r in read(said) if r["kind"] == "agent_message_chunk"]
            self.assertEqual(texts, ["see manaflow-ai/cmux#1 and #2"])
            self.assertEqual(len(read(said)), len(read(plain)) - 4)
            self.assertIn("already there", run(said, "--reply", reply).stdout)
            reply.write_text("other")
            self.assertIn("seeded", run(said, "--reply", reply).stdout)

    def test_a_second_seed_changes_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(run(tmp).returncode, 0)
            again = run(tmp)
            self.assertIn("already there", again.stdout)

    def test_a_file_that_is_not_a_chat_is_refused_and_leaves_no_session(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / "bad.ndjson"
            bad.write_text('{"nope": 1}\n')
            done = run(Path(tmp) / "home", "--fixture", bad)
            self.assertNotEqual(done.returncode, 0)
            self.assertFalse((Path(tmp) / "home" / "sessions").exists())

    def test_a_fixture_name_cannot_leave_the_fixture_folder(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertNotEqual(run(tmp, "--fixture", "../../etc/passwd").returncode, 0)


if __name__ == "__main__":
    unittest.main()
