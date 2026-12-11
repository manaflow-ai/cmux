#!/usr/bin/env python3
"""The Chief-vs-composer start bench (cmux#74099): `logs` reads a session's log into its start,
model, tool and retry timings, and tells a Chief-sent chat from a composer one."""
import importlib.util
import json
import tempfile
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

    def test_named_prompts_are_bounded_and_distinct(self):
        sizes = ["small", "medium", "large", "duress"]
        self.assertEqual(set(sizes), set(bench.SIZE_PROMPTS))
        lengths = [len(bench.SIZE_PROMPTS[size].encode()) for size in sizes]
        self.assertEqual(lengths, sorted(lengths))
        self.assertGreater(lengths[-1], lengths[0] * 50)


if __name__ == "__main__":
    unittest.main()
