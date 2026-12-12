"""Regression coverage for scripts/cmux-next/agent-pane-live.py."""

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/cmux-next"))
from agent_pane_live_state import daemon_route_matches, daemon_status, ready_latency_ms, switched_chat
from bench_arms import stats


class AgentPaneLiveStateTests(unittest.TestCase):
    def test_daemon_route_must_match_both_paths(self):
        with tempfile.TemporaryDirectory() as work:
            home = Path(work) / "home"
            home.mkdir()
            alias = Path(work) / "alias"
            alias.symlink_to(home, target_is_directory=True)
            socket_path = home / "acp.sock"
            route = {"home": str(alias), "socket_path": str(alias / "acp.sock")}
            self.assertEqual(daemon_route_matches(route, home, socket_path), (True, True))
            route["socket_path"] = str(alias / "other.sock")
            self.assertEqual(daemon_route_matches(route, home, socket_path), (True, False))
            self.assertEqual(daemon_route_matches(None, home, socket_path), (False, False))

    def test_daemon_status_requires_a_running_daemon_reply(self):
        for reply in (None, {"error": "connecting"}, {"result": {}}, {"result": {"pid": None}}):
            with self.subTest(reply=reply):
                self.assertIsNone(daemon_status(reply))
        self.assertEqual(daemon_status({"result": {"pid": 123}}), {"pid": 123})

    def test_missing_stale_or_wrong_sessions_do_not_add_latency_samples(self):
        states = (
            None,
            {"sessionId": "old", "harness": "codex", "connection": "connected"},
            {"sessionId": "new", "harness": "claude-sr", "connection": "connected"},
            {"sessionId": "new", "harness": "codex", "connection": "connecting"},
            {"sessionId": "new", "harness": "codex", "connection": "connected"},
        )
        samples = [ready_latency_ms(switched_chat(state, "old", "codex"), 1.0, 1.25) for state in states]
        self.assertEqual(samples, [None, None, None, None, 250])
        self.assertEqual(stats(samples)["missed"], 4)
        self.assertEqual(stats(samples)["p95"], 250)

    def test_a_switch_without_a_ready_spare_is_a_missed_warm_sample(self):
        ready = switched_chat(
            {"sessionId": "new", "harness": "claude-sr", "connection": "connected"}, "old", "claude"
        )
        self.assertEqual(ready_latency_ms(ready, 1.0, 1.25), 250)
        self.assertIsNone(ready_latency_ms(ready, 1.0, 1.25, warmed=False))


if __name__ == "__main__":
    unittest.main()
