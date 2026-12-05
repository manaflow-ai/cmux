#!/usr/bin/env python3
"""The Chief-vs-composer start bench (cmux#74099): `logs` reads a session's log into its start,
model, tool and retry timings, and tells a Chief-sent chat from a composer one."""
import importlib.util
import json
import tempfile
from types import SimpleNamespace
from unittest.mock import patch, Mock
import unittest
from pathlib import Path

BENCH = Path(__file__).resolve().parents[1] / "chief-vs-composer-start.py"
spec = importlib.util.spec_from_file_location("chief_vs_composer_start", BENCH)
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


def session(root, sid, meta, evs):
    d = Path(root) / sid
    (d / "events").mkdir(parents=True)
    (d / "session.json").write_text(json.dumps(meta))
    (d / "events" / "000001.ndjson").write_text("".join(json.dumps(e) + "\n" for e in evs))


def ev(at, kind, msg=None, dir="mux"):
    return {"at": at, "kind": kind, "dir": dir, "msg": msg or {}}


def stream(at, t):
    return ev(at, "claude.stream_event", {"event": {"type": t}}, "in")


class Logs(unittest.TestCase):
    def test_a_chief_sent_chat_and_its_timings(self):
        with tempfile.TemporaryDirectory() as root:
            meta = {"createdAt": 1000, "harness": "claude-sr2",
                    "createdBy": {"kind": "agent", "session": "turn"},
                    "tags": {"cmux.chief.owner": {"value": "agent_mux"}},
                    "configOptions": [{"id": "model", "currentValue": "claude-opus-5-5"},
                                      {"id": "effort", "currentValue": "medium"}]}
            tool = lambda at, kind, status=None: ev(at, kind, {"params": {"update": {"toolCallId": "t1", "status": status}}}, "in")
            session(root, "s1", meta, [
                ev(1000, "created"), ev(3000, "host_started"), ev(4000, "turn_started"),
                stream(5000, "message_start"), stream(6000, "content_block_delta"),
                tool(6500, "tool_call"), tool(8500, "tool_call_update", "completed"),
                ev(8600, "claude.user", dir="in"),
                ev(9000, "claude.system.api_retry", {"error_status": 429}, "in"),
                ev(9100, "claude.system.api_retry", {"error_status": 429}, "in"),
                ev(39000, "turn_heard"), stream(40000, "message_start"),
                ev(41000, "stderr", {"text": "subrouter: exit status 143"}),
                ev(42000, "turn_end"),
            ])
            r = bench.analyze("s1", root)
        self.assertEqual(r["origin"], "chief")
        self.assertEqual((r["spawn_ms"], r["queue_ms"]), (2000, 3000))
        self.assertEqual((r["first_api_ms"], r["ttft_ms"]), (1000, 2000))
        self.assertEqual(r["model_calls"], 2)
        self.assertEqual(r["model_ms_p50"], 16200)  # 1000 and the 31400 the retry held it
        self.assertEqual((r["tool_calls"], r["tool_ms_p50"]), (1, 2000))
        self.assertEqual(r["retries"], {"429": 1})  # one wait, said twice
        self.assertEqual(r["retry_wait_s"], 30)
        self.assertEqual(r["exit143"], 1)
        self.assertEqual(r["turn_s"], [38])
        self.assertFalse(r["warm"])

    def test_who_made_it(self):
        self.assertEqual(bench.origin({"createdBy": {"kind": "person"}}), "composer")
        self.assertEqual(bench.origin({"createdBy": {"kind": "agent"}}), "agent")
        self.assertEqual(bench.origin({"createdBy": {"kind": "script"}}), "script")
        self.assertEqual(bench.origin({}), "unknown")

    def test_percentiles(self):
        self.assertEqual(bench.pct([5, 1, 3, 2, 4], .5), 3)
        self.assertEqual(bench.pct([1, 2, 3, 4, 5, 6, 7, 8, 9, 10], .9), 9)
        self.assertIsNone(bench.pct([], .5))


class StartPaths(unittest.TestCase):
    def args(self):
        return SimpleNamespace(harness="antigravity", model=None, effort=None,
                               cwd="/tmp/bench", prompt="OK", timeout=5)

    def test_current_chief_and_composer_start_for_person_but_legacy_does_not(self):
        # This is the #74192 transport contract; the old probe silently omitted this hint.
        for path in ("chief", "composer"):
            meta = bench.launch_meta(path, self.args(), 0)
            self.assertIs(meta["openedForPerson"], True)
            self.assertEqual(meta["harness"], "antigravity")
            self.assertNotIn("model", meta)  # do not send a Claude model to Agy
            self.assertNotIn("effort", meta)
        for path in ("chief-legacy", "chief-turn", "chief-turn-interactive"):
            self.assertNotIn("openedForPerson", bench.launch_meta(path, self.args(), 0))
        self.assertNotIn("tags", bench.launch_meta("chief-turn", self.args(), 0))
        self.assertEqual(bench.launch_meta("chief-turn-interactive", self.args(), 0)["tags"],
                         {"priority": "interactive"})

    def run_probe(self, notes):
        conn = Mock()
        def call(method, params, on_note=None):
            if method == "session/new":
                return {"sessionId": "me", "_meta": {"acpmux": {"startPool": "warm"}}}
            if on_note:
                for note in notes:
                    on_note(note)
            return {"stopReason": "end_turn"}
        conn.call.side_effect = call
        with patch.object(bench, "Conn", return_value=conn), \
             patch.dict(bench.os.environ, {"ACPMUX_SESSION_ID": "caller", "ACPMUX_SESSION_TOKEN": "token"}):
            row = bench.ab_run("chief", self.args(), 0)
        self.assertTrue(conn.call.call_args_list[0].args[1]["_meta"]["acpmux"]["openedForPerson"])
        conn.f.close.assert_called_once()
        conn.s.close.assert_called_once()
        return row

    @staticmethod
    def chunk(kind, text="hello", sid="me"):
        return {"params": {"sessionId": sid, "update": {"sessionUpdate": kind,
                           "content": {"type": "text", "text": text}}}}

    def test_empty_and_other_session_chunks_do_not_invent_first_output(self):
        row = self.run_probe([self.chunk("agent_message_chunk", ""),
                              self.chunk("agent_message_chunk", sid="other")])
        self.assertIsNone(row["ttft_ms"])
        self.assertIsNone(row["first_text_ms"])
        self.assertIsNotNone(row["turn_ms"])

    def test_thinking_does_not_count_as_visible_text(self):
        row = self.run_probe([self.chunk("agent_thought_chunk")])
        self.assertIsNotNone(row["ttft_ms"])
        self.assertIsNone(row["first_text_ms"])
        row = self.run_probe([self.chunk("agent_thought_chunk"), self.chunk("agent_message_chunk")])
        self.assertIsNotNone(row["first_text_ms"])
        self.assertGreaterEqual(row["first_text_ms"], row["ttft_ms"])

    def test_probe_connection_closes_on_failure(self):
        conn = Mock()
        conn.call.side_effect = TimeoutError("deadline")
        with patch.object(bench, "Conn", return_value=conn):
            with self.assertRaises(TimeoutError):
                bench.ab_run("composer", self.args(), 0)
        conn.f.close.assert_called_once()
        conn.s.close.assert_called_once()

    def test_missing_text_is_a_failed_measurement(self):
        args = SimpleNamespace(cwd="/tmp/bench", runs=1, paths="composer")
        row = {"path": "composer", "new_ms": 10, "ttft_ms": None,
               "first_text_ms": None, "turn_ms": 20}
        with patch.object(bench, "ab_run", return_value=row), patch("builtins.print"):
            self.assertEqual(bench.cmd_ab(args), 1)

    def test_one_deadline_bounds_notifications_as_well_as_silence(self):
        conn = bench.Conn.__new__(bench.Conn)
        conn.s, conn.f, conn.n, conn.deadline = Mock(), Mock(), 0, 5
        conn.f.readline.return_value = b'{"method":"session/update","params":{}}\n'
        with patch.object(bench.time, "monotonic", side_effect=[1, 6]):
            with self.assertRaises(TimeoutError):
                conn.call("session/prompt", {})
        conn.s.settimeout.assert_called_once_with(4)


if __name__ == "__main__":
    unittest.main()
