#!/usr/bin/env python3
"""cloud-chat-proof.py --moved-chat (cloud_moved_chat.py) passes only when the moved chat itself answers in Cloud."""
import json
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
import cloud_moved_chat  # noqa: E402


class MovedChatTests(unittest.TestCase):
    def run_proof(self, *, moved=None, send=None, cli_send=(1, "", '{"code": "chat.out_of_scope"}'),
                  bridge_beside=True):
        self.calls, self.steps = [], {}

        def word(words):
            return re.search(r"exactly: (\S+)", " ".join(words)).group(1)

        def cmux(*words, timeout=0):
            self.calls.append(words)
            if words[0] == "acp":
                return 0, json.dumps({"exe": f"{folder}/bin/acpmux", "build": "1.2.3"}), ""
            if words[:2] == ("chat", "move"):
                return moved or (0, json.dumps({"path": "cloud_v2_move", "session": "s1", "status": "moved", "to": "cloud",
                                                "answer": {"thread": "th_1"}}), "")
            if words[:2] == ("chat", "send"):
                return cli_send
            return 0, json.dumps({"session_id": "s1", "reply": word(words)}), ""

        def bridge(*words, timeout=0):
            self.calls.append(words)
            if words[0] == "status":
                return 0, json.dumps({"thread_id": "th_1", "machine_id": "vm_1"}), ""
            if words[0] == "exec":
                return 0, json.dumps({"stdout": "@@port 4000\n"}), ""
            answer = {"thread_id": "th_1", "machine_id": "vm_1", "timed_out": False, "state": "ended", "reply": word(words)}
            answer.update(send or {})
            return 0, json.dumps(answer), ""

        def record(name, code, out, err, **extra):
            self.steps[name] = {"exit": code, **extra}

        with tempfile.TemporaryDirectory() as folder:
            Path(folder, "bin").mkdir()
            if bridge_beside:
                Path(folder, "bin", cloud_moved_chat.BRIDGE).touch(mode=0o755)
            self.proof = cloud_moved_chat.MovedChat(cmux=cmux, bridge=bridge, record=record,
                                                    why=lambda err, out: err or out, tag="ccp-1",
                                                    work=Path(folder), home=Path(folder))
            with mock.patch.object(cloud_moved_chat, "stub_home", lambda *_: (0, "echo @@port 4000", "")):
                return self.proof.prove(Path(folder))

    def test_a_reply_from_the_moved_chat_passes_and_the_cli_send_is_only_noted(self):
        self.assertEqual(self.run_proof(), "pass")
        self.assertEqual(self.proof.machine, "vm_1")
        self.assertIn(("chat", "move", "s1", "--on", "cloud", "--json"), self.calls)
        self.assertFalse(self.steps["note: cmux chat send to the moved chat"]["works"])
        self.assertEqual(self.steps["note: cmux chat send to the moved chat"]["exit"], 0)

    def test_no_reply_a_wrong_reply_or_another_chats_reply_fails(self):
        for send in ({"reply": ""}, {"reply": "here-old"}, {"thread_id": "th_2"}, {"machine_id": "vm_2"},
                     {"timed_out": True}):
            self.assertEqual(self.run_proof(send=send), "fail: the moved chat gave no reply in Cloud", send)
            self.assertEqual(self.proof.machine, "vm_1", "the machine is still named for cleanup")

    def test_the_app_runs_the_acpmux_it_was_built_with(self):
        env = {"PATH": "/bin", "ACPMUX_HOME": "/tmp/a", "CMUX_NEXT_ACPMUX_BIN": "/tmp/fresh/acpmux"}
        self.assertEqual(cloud_moved_chat.app_env(env), {"PATH": "/bin", "ACPMUX_HOME": "/tmp/a"})
        proof = (ROOT / "scripts/cmux-next/cloud-chat-proof.py").read_text()
        self.assertLess(proof.index("ENV = cloud_moved_chat.app_env(ENV)"), proof.index("env=launch_env(ENV)"))

    def test_an_acpmux_with_no_bridge_beside_it_stops_before_the_move(self):
        said = self.run_proof(bridge_beside=False)
        self.assertRegex(said, r"^fail: the app's acpmux can't offer Cloud \(.*/bin/acpmux; no cmux-cloud-v2-bridge beside it\)$")
        self.assertFalse([words for words in self.calls if words[:2] == ("chat", "move")])
        self.assertFalse(self.steps["the acpmux that moves the chat"]["bridge_beside_it"])
        self.run_proof()
        self.assertTrue(self.steps["the acpmux that moves the chat"]["bridge_beside_it"])

    def test_a_refused_move_or_one_that_was_there_already_sends_nothing(self):
        for moved in ((1, "", "refused"), (0, json.dumps({"status": "already", "to": "cloud"}), "")):
            self.assertEqual(self.run_proof(moved=moved), "fail: the chat did not move to Cloud")
            self.assertFalse([words for words in self.calls if words[0] == "send"])


if __name__ == "__main__":
    unittest.main()
