"""claude_login_cache.connect/disconnect: the proof's Claude connection, added from stdin and removed with its item."""
import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/cmux-next"))
import claude_login_cache  # noqa: E402

TOKEN = "sk-ant-oat01-" + "x" * 40


class ConnectTests(unittest.TestCase):
    def test_connect_sends_the_token_on_stdin_only_and_reads_the_id(self):
        answer = {"connection": {"id": "c-1", "serves_cloud": True},
                  "keychain": {"service": "cmux-model-key", "account": "claude-token-0a1b2c3d"}}
        done = subprocess.CompletedProcess([], 0, json.dumps(answer), "")
        with patch.object(claude_login_cache.subprocess, "run", return_value=done) as run:
            code, err, added = claude_login_cache.connect("/cmux", {}, TOKEN, "proof t")
        words = run.call_args.args[0]
        self.assertEqual(words[1:4], ["cloud", "connect", "claude"])
        self.assertIn("--token-stdin", words)
        self.assertFalse(any(TOKEN in w for w in words))
        self.assertEqual(run.call_args.kwargs["input"], TOKEN)
        self.assertEqual((code, added), (0, {"id": "c-1", "account": "claude-token-0a1b2c3d", "serves_cloud": True}))

    def test_connect_failure_adds_nothing(self):
        done = subprocess.CompletedProcess([], 2, "", "refused")
        with patch.object(claude_login_cache.subprocess, "run", return_value=done):
            self.assertEqual(claude_login_cache.connect("/cmux", {}, TOKEN, "l"), (2, "refused", None))

    def test_connect_asks_again_while_the_app_daemon_is_not_listening(self):
        # Tagged run 46214019386 proof-prod: the NIGHTLY's first connect found no daemon yet.
        refused = subprocess.CompletedProcess([], 1, "", '{"code":"cloud_connect.no_daemon"}')
        answer = {"connection": {"id": "c-1", "serves_cloud": True}, "keychain": {"account": "a"}}
        done = subprocess.CompletedProcess([], 0, json.dumps(answer), "")
        naps = []
        with patch.object(claude_login_cache.subprocess, "run", side_effect=[refused, refused, done]) as run:
            code, _, added = claude_login_cache.connect("/cmux", {}, TOKEN, "l", sleep=naps.append, clock=lambda: 0.0)
        self.assertEqual((code, added["id"], run.call_count, naps), (0, "c-1", 3, [3, 3]))

    def test_connect_stops_asking_at_the_bound_and_says_how_long(self):
        refused = subprocess.CompletedProcess([], 1, "", "cloud_connect.no_daemon")
        ticks = iter([0.0, 0.0, 50.0, 100.0])
        with patch.object(claude_login_cache.subprocess, "run", return_value=refused) as run:
            code, err, added = claude_login_cache.connect("/cmux", {}, TOKEN, "l", daemon_wait=90,
                                                          sleep=lambda _: None, clock=lambda: next(ticks))
        self.assertEqual((code, added, run.call_count), (1, None, 3))
        self.assertIn("asked 3 times over 90s", err)

    def test_connect_does_not_ask_again_on_another_refusal(self):
        done = subprocess.CompletedProcess([], 2, "", "cloud_connect.bad_token")
        with patch.object(claude_login_cache.subprocess, "run", return_value=done) as run:
            claude_login_cache.connect("/cmux", {}, TOKEN, "l", sleep=lambda _: self.fail("slept"))
        self.assertEqual(run.call_count, 1)

    def test_disconnect_names_the_keychain_item(self):
        done = subprocess.CompletedProcess([], 0, "{}", "")
        with patch.object(claude_login_cache.subprocess, "run", return_value=done) as run:
            claude_login_cache.disconnect("/cmux", {}, {"id": "c-1", "account": "claude-token-0a1b2c3d"})
            claude_login_cache.disconnect("/cmux", {}, {"id": "c-2", "account": None})
        self.assertEqual(run.call_args_list[0].args[0][1:],
                         ["cloud", "connections", "--remove", "c-1", "--keychain-account", "claude-token-0a1b2c3d"])
        self.assertEqual(run.call_args_list[1].args[0][1:], ["cloud", "connections", "--remove", "c-2"])


if __name__ == "__main__":
    unittest.main()
