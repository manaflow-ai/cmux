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


class PoolTests(unittest.TestCase):
    """The journey's login pool (claude-login-pool.ts), as the proof and the matrix pick from it: run 46236449453's
    start-chat hit the shared login's limit ("API Error 429 rate limit") on staging and prod."""
    SPENT = "sk-ant-oat01-" + "s" * 40
    FRESH = "sk-ant-oat01-" + "f" * 40

    def test_candidates_are_the_pool_lines_then_the_shared_login_each_once(self):
        env = {claude_login_cache.POOL_ENV: f"{self.SPENT}\n\n# note\n {self.FRESH} \n{TOKEN}",
               claude_login_cache.TOKEN_ENV: TOKEN}
        self.assertEqual(claude_login_cache.candidates(env), [self.SPENT, self.FRESH, TOKEN])
        self.assertEqual(claude_login_cache.candidates({claude_login_cache.TOKEN_ENV: TOKEN}), [TOKEN])
        self.assertEqual(claude_login_cache.token_from(env), self.SPENT)

    def test_the_journey_login_comes_after_the_pool_and_before_the_shared_login(self):
        # Proof run 46252005432's prod job (cmux-next-cloud-journey) had no pool, only the shared login, spent (429).
        env = {claude_login_cache.JOURNEY_TOKEN_ENV: self.FRESH, claude_login_cache.TOKEN_ENV: TOKEN}
        self.assertEqual(claude_login_cache.candidates(env), [self.FRESH, TOKEN])
        env[claude_login_cache.POOL_ENV] = self.SPENT
        self.assertEqual(claude_login_cache.candidates(env), [self.SPENT, self.FRESH, TOKEN])
        answers = {self.SPENT: ("spent", "HTTP 429"), self.FRESH: ("ok", "HTTP 200"), TOKEN: ("spent", "HTTP 429")}
        self.assertEqual(claude_login_cache.pick(env, ask=answers.__getitem__)[0], self.FRESH)

    def test_pick_skips_a_spent_login_and_names_slots_never_tokens(self):
        env = {claude_login_cache.POOL_ENV: self.SPENT, claude_login_cache.TOKEN_ENV: self.FRESH}
        answers = {self.SPENT: ("spent", "HTTP 429 unified=rejected"), self.FRESH: ("ok", "HTTP 200")}
        token, lines = claude_login_cache.pick(env, ask=answers.__getitem__)
        self.assertEqual(token, self.FRESH)
        self.assertEqual(lines, ["slot 0 of 2 spent (HTTP 429 unified=rejected)", "slot 1 of 2 ok (HTTP 200)"])
        self.assertNotIn("sk-ant", " ".join(lines))

    def test_pick_fails_open_on_unknown_and_empty_when_all_are_spent(self):
        env = {claude_login_cache.POOL_ENV: self.SPENT, claude_login_cache.TOKEN_ENV: self.FRESH}
        unknown = {self.SPENT: ("spent", "HTTP 429"), self.FRESH: ("unknown", "no answer (URLError)")}
        self.assertEqual(claude_login_cache.pick(env, ask=unknown.__getitem__)[0], self.FRESH)
        self.assertEqual(claude_login_cache.pick(env, ask=lambda _: ("spent", "HTTP 429"))[0], "")

    def test_classify_reads_the_status_and_unified_headers(self):
        self.assertEqual(claude_login_cache.classify(200, {}), ("ok", "HTTP 200"))
        self.assertEqual(claude_login_cache.classify(200, {"anthropic-ratelimit-unified-status": "rejected"})[0], "spent")
        self.assertEqual(claude_login_cache.classify(429, {"anthropic-ratelimit-unified-reset": "1764403200"}),
                         ("spent", "HTTP 429 resets 2025-11-29T08:00Z"))
        self.assertEqual(claude_login_cache.classify(401, {})[0], "invalid")
        self.assertEqual(claude_login_cache.classify(529, {})[0], "unknown")


if __name__ == "__main__":
    unittest.main()
