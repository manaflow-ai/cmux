"""Regression coverage for scripts/cmux-next/agent-pane-live.py."""

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/cmux-next"))
from agent_pane_live_state import (
    daemon_log_diagnostics, daemon_route_matches, daemon_status, focused_terminal,
    ready_latency_ms, settled_topology, switched_chat, terminal_at_cwd,
)
from bench_arms import stats


class AgentPaneLiveStateTests(unittest.TestCase):
    def test_uses_focus_only_after_workspace_restore(self):
        stale = {"loaded": False, "settling": True, "focus": {"pane": "pane_replaced"}}
        self.assertIsNone(settled_topology({"topology": stale}))
        self.assertIsNone(settled_topology({"topology": dict(stale, loaded=True)}))
        self.assertIsNone(settled_topology({"error": "socket closed"}))
        settled = dict(stale, loaded=True, settling=False)
        self.assertEqual(settled_topology({"topology": settled}), settled)

    def test_split_target_is_the_focused_terminal_in_the_created_workspace(self):
        topology = {"workspaces": [{"id": "ws_harness", "screens": [{"panes": [
            {"id": "pane_main", "tabs": [
                {"id": "tab_chat", "kind": "agent"},
                {"id": "tab_term", "terminal": "term_main"},
            ]},
        ]}]}]}
        focus = {"workspace": "ws_harness", "pane": "pane_main", "tab": "tab_term"}
        self.assertEqual(focused_terminal(dict(topology, focus=focus), "ws_harness"), ("pane_main", "tab_term"))
        for wrong in ({"workspace": "ws_old"}, {"pane": "pane_replaced"}, {"tab": "tab_chat"}):
            with self.subTest(wrong=wrong):
                self.assertIsNone(focused_terminal(dict(topology, focus={**focus, **wrong}), "ws_harness"))

    def test_working_directory_must_belong_to_a_terminal_tab(self):
        topology = {"workspaces": [{"id": "ws_harness", "screens": [{"panes": [
            {"id": "pane_other", "tabs": [
                {"id": "tab_web", "title": "/run/work", "cwd": "/run/work"},
                {"id": "tab_old", "cwd": "/run/work-old", "terminal": "term_old"},
            ]},
            {"id": "pane_split", "tabs": [{"id": "tab_split", "cwd": "/run/work", "terminal": "term_split"}]},
        ]}]}]}
        self.assertEqual(terminal_at_cwd(topology, "ws_harness", "/run/work"), ("pane_split", "tab_split"))
        self.assertIsNone(terminal_at_cwd(topology, "ws_old", "/run/work"))
        self.assertIsNone(terminal_at_cwd(topology, "ws_harness", "/run"))
        self.assertIsNone(terminal_at_cwd(None, "ws_harness", "/run/work"))

    def test_daemon_diagnostics_exclude_old_failures_and_raw_log_lines(self):
        with tempfile.TemporaryDirectory() as work:
            path = Path(work) / "daemon.log"
            self.assertEqual(daemon_log_diagnostics(path, 0), [])
            old = b"Address already in use\n"
            path.write_bytes(old + b"dyld: Library not loaded: /private/test-lib\n"
                             b"ERROR cmux app: cannot reach acpmux: the daemon exited before it was ready\n")
            self.assertEqual(daemon_log_diagnostics(path, len(old)), ["exited_before_ready", "dynamic_loader"])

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
