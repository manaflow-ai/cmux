"""Import contract for claude-vs-acpmux: a CLAUDE-VS-ACPMUX line becomes rows per arm and turn; nothing measured
publishes nothing. And the harness's own math: its stream-json turn marks and its guard."""
import importlib.util
import contextlib
import hashlib
import io
import itertools
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "bench"))
from benchlib.bench import BenchError, Context
from benches.claude_vs_acpmux import BENCH

HARNESS = ROOT / "scripts" / "measure" / "claude-vs-acpmux.py"
spec = importlib.util.spec_from_file_location("claude_vs_acpmux_harness", HARNESS)
harness = importlib.util.module_from_spec(spec)
spec.loader.exec_module(harness)


class ImportTest(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.path = Path(self.folder.name) / "run.log"
        self.ctx = Context(bench=BENCH, build={"channel": "sha", "sha": "a" * 40}, host_role="anywhere")

    def write(self, rows, **updates):
        # Synthetic contract values, not performance evidence.
        line = {"bench": "claude-vs-acpmux", "rows": rows, "errors": [], "complete": True,
                "env": {"model": "test-model", "effort": "medium", "harness": "test-harness"}}
        line.update(updates)
        self.path.write_text("| table |\nCLAUDE-VS-ACPMUX " + json.dumps(line) + "\n")

    def test_rows_per_arm_and_turn(self):
        self.write([
            {"arm": "stdio", "turn": "cold", "run": 1, "start_wait": 2, "total": 5000, "throughput": 150},
            {"arm": "stdio", "turn": "cold", "run": 2, "start_wait": 4, "total": 7000},
            {"arm": "acpmux", "turn": "cold", "run": 1, "start_wait": 1300, "cpu_s": 0.4},
            {"arm": "mcp", "turn": "cold", "run": 1, "first_list": 1260},
        ])
        BENCH.ingest(self.ctx, self.path)
        rows = {(r["metric"], r["labels"]["arm"], r["labels"]["turn"]): r for r in self.ctx.rows}
        self.assertEqual(rows[("start_wait", "stdio", "cold")]["n"], 2)
        self.assertEqual(rows[("start_wait", "acpmux", "cold")]["value"], 1300)
        self.assertEqual(rows[("throughput", "stdio", "cold")]["better"], "higher")
        self.assertEqual(rows[("cpu_s", "acpmux", "cold")]["unit"], "s")
        self.assertEqual(rows[("first_list", "mcp", "cold")]["unit"], "ms")
        self.assertEqual(rows[("total", "stdio", "cold")]["labels"]["model"], "test-model")

    def test_nothing_measured_publishes_nothing(self):
        self.write([{"arm": "acpmux", "turn": "cold", "run": 1}])
        with self.assertRaises(BenchError):
            BENCH.ingest(self.ctx, self.path)
        self.assertEqual(self.ctx.rows, [])

    def test_failed_or_unconfirmed_report_publishes_nothing(self):
        for changes in ({"errors": ["run 1 gui: timed out"]}, {"complete": False}, {"complete": None}):
            with self.subTest(changes=changes):
                self.write([{"arm": "stdio", "turn": "cold", "total": 1}], **changes)
                with self.assertRaises(BenchError):
                    BENCH.ingest(self.ctx, self.path)
                self.assertEqual(self.ctx.rows, [])

    def test_legacy_report_without_completion_receipt_is_not_comparable(self):
        self.path.write_text('CLAUDE-VS-ACPMUX {"rows": [{"arm":"stdio","turn":"cold","total":1}]}\n')
        with self.assertRaises(BenchError):
            BENCH.ingest(self.ctx, self.path)
        self.assertEqual(self.ctx.rows, [])

    def test_invalid_metric_cannot_publish_partial_aggregates(self):
        for value in (True, -1, float("nan"), float("inf")):
            with self.subTest(value=value):
                self.write([{"arm": "stdio", "turn": "cold", "total": 1},
                            {"arm": "stdio", "turn": "warm", "total": value}])
                with self.assertRaises(BenchError):
                    BENCH.ingest(self.ctx, self.path)
                self.assertEqual(self.ctx.rows, [])

    def test_nonzero_process_retains_diagnostics_and_never_imports(self):
        self.ctx.workdir = Path(self.folder.name)
        self.ctx.args["claude"] = "/test/claude"
        with mock.patch("benches.claude_vs_acpmux.subprocess.run",
                        return_value=SimpleNamespace(returncode=1, stdout="partial report\n", stderr="failed\n")) as run, \
                mock.patch.object(BENCH, "ingest") as ingest:
            with self.assertRaisesRegex(BenchError, "harness exited 1"):
                BENCH.run(self.ctx)
        ingest.assert_not_called()
        self.assertIn("--claude", run.call_args.args[0])
        self.assertIn("/test/claude", run.call_args.args[0])
        self.assertEqual((self.ctx.workdir / "claude-vs-acpmux.log").read_text(), "partial report\nfailed\n")


def complete_turns(arm="stdio", run=1):
    # Contract fixtures, never runtime performance evidence.
    return [{"arm": arm, "run": run, "turn": turn, "total": 2, "first_tool": 0, "first_token": 1}
            for turn in ("cold", "warm")]


class HarnessReceiptTest(unittest.TestCase):
    def test_provider_failure_reaps_native_child(self):
        args = SimpleNamespace(claude="/test/claude", model="test-model", effort="high", cwd="/test")
        child = mock.Mock(stdin=io.StringIO(), stdout=io.StringIO(
            '{"type":"control_response"}\n'
            '{"type":"result","is_error":true,"result":"provider unavailable"}\n'))
        with mock.patch.object(harness.subprocess, "Popen", return_value=child), \
                mock.patch.object(harness, "Sampler"):
            with self.assertRaisesRegex(RuntimeError, "provider unavailable"):
                harness.arm_stdio(args, 1)
        child.terminate.assert_called_once_with()
        child.wait.assert_called_once_with(timeout=5)
        self.assertTrue(child.stdin.closed)
        self.assertTrue(child.stdout.closed)

    def test_provider_error_after_partial_output_is_not_a_completed_turn(self):
        turn = harness.Turn(0)
        turn.feed({"type": "assistant", "message": {"content": [{"type": "tool_use"}]}}, 1)
        with self.assertRaisesRegex(RuntimeError, "Claude turn failed"):
            turn.feed({"type": "result", "is_error": True, "result": "provider unavailable"}, 2)
        self.assertIsNone(turn.metrics()["total"])

    def test_daemon_requires_positive_terminal_receipt_after_partial_output(self):
        events = [
            {"kind": "turn_started", "at": 1000},
            {"kind": "agent_message_chunk", "at": 2000},
            {"kind": "turn_end", "at": 3000, "msg": {"stopReason": "end_turn"}},
        ]
        self.assertEqual(harness._acp_turns(events), [])
        for status in ("failed", "cancelled", None):
            with self.subTest(status=status), self.assertRaisesRegex(RuntimeError, "did not complete"):
                harness._acp_turns(events + [{"kind": "turn_result", "at": 3000, "msg": {"status": status}}])
        with self.assertRaisesRegex(RuntimeError, "daemon turn failed"):
            harness._acp_turns(events + [{"kind": "turn_error", "at": 3000, "msg": {"error": "provider failed"}}])
        confirmed = harness._acp_turns(events + [
            {"kind": "turn_result", "at": 3000, "msg": {"status": "completed"}}])
        self.assertEqual(len(confirmed), 1)
        self.assertEqual(confirmed[0].metrics()["total"], 2000)

    def test_mcp_needs_successful_matching_responses(self):
        for text in ("", '{"id":1,"error":{"message":"failed"}}\n', '{"id":2,"result":{}}\n'):
            with self.subTest(text=text), self.assertRaises(RuntimeError):
                harness.mcp_response(io.StringIO(text), 1)
        stream = io.StringIO('{"method":"notification"}\n{"id":1,"result":{}}\n')
        self.assertEqual(harness.mcp_response(stream, 1)["result"], {})

    def run_main(self, arm):
        output = io.StringIO()
        with mock.patch.object(sys, "argv", [str(HARNESS), "--arms=stdio", "--runs=1", "--cwd=/test"]), \
                mock.patch.dict(harness.ARMS, {"stdio": arm}), \
                mock.patch.object(harness, "file_identity", return_value={"sha256": "b" * 64}), \
                mock.patch.object(harness.subprocess, "run", return_value=SimpleNamespace(stdout="a" * 40)), \
                contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
            code = harness.main()
        receipt = json.loads(next(line.split(" ", 1)[1] for line in output.getvalue().splitlines()
                                  if line.startswith("CLAUDE-VS-ACPMUX ")))
        return code, receipt

    def test_arm_exception_and_missing_turn_exit_nonzero_with_receipt(self):
        for arm in (mock.Mock(side_effect=RuntimeError("provider failed")), lambda a, run: complete_turns()[:1]):
            with self.subTest(arm=arm):
                code, receipt = self.run_main(arm)
                self.assertEqual(code, 1)
                self.assertFalse(receipt["complete"])
                self.assertTrue(receipt["errors"])

    def test_complete_run_exits_zero_with_identity_and_requested_matrix(self):
        code, receipt = self.run_main(lambda a, run: complete_turns())
        self.assertEqual(code, 0)
        self.assertTrue(receipt["complete"])
        self.assertEqual(receipt["env"]["source_sha"], "a" * 40)
        self.assertEqual(receipt["env"]["identities"]["claude"]["sha256"], "b" * 64)
        self.assertEqual(receipt["requested"]["arms"], ["stdio"])

    def test_required_marks_are_finite_nonnegative_and_cells_unique(self):
        self.assertEqual(harness.completeness_errors(complete_turns(), ["stdio"], 1, 1), [])
        for value in (None, -1, float("nan"), float("inf"), True):
            with self.subTest(value=value):
                rows = complete_turns()
                rows[0]["first_token"] = value
                self.assertTrue(harness.completeness_errors(rows, ["stdio"], 1, 1))
        self.assertTrue(harness.completeness_errors(complete_turns() * 2, ["stdio"], 1, 1))
        self.assertTrue(harness.completeness_errors(complete_turns(), ["stdio"], 2, 1))
        mcp = [{"arm": "mcp", "run": 1, "turn": "cold", "initialize": 0, "first_list": 1}]
        self.assertEqual(harness.completeness_errors(mcp, ["mcp"], 5, 1), [])
        self.assertTrue(harness.completeness_errors(mcp, ["mcp"], 1, 2))

    def test_executable_identity_hashes_observed_bytes(self):
        with tempfile.TemporaryDirectory() as folder:
            executable = Path(folder) / "launcher"
            executable.write_bytes(b"benchmark fixture")
            identity = harness.file_identity(str(executable))
        self.assertEqual(identity["path"], str(executable))
        self.assertEqual(identity["sha256"], hashlib.sha256(b"benchmark fixture").hexdigest())

    def test_socket_identity_uses_observed_darwin_peer_not_caller_pid(self):
        peer = mock.MagicMock()
        peer.__enter__.return_value = peer
        peer.getsockopt.return_value = 1234
        with mock.patch.object(harness.sys, "platform", "darwin"), \
                mock.patch.object(harness.socket, "socket", return_value=peer), \
                mock.patch.object(harness.subprocess, "run", return_value=SimpleNamespace(stdout="/test/app\n")), \
                mock.patch.object(harness, "file_identity", return_value={"sha256": "c" * 64}) as identity:
            receipt = harness.socket_identity("/test/socket")
        peer.getsockopt.assert_called_once_with(0, 2)
        identity.assert_called_once_with("/test/app")
        self.assertEqual(receipt["pid"], 1234)


class GuiMeasurementTest(unittest.TestCase):
    def args(self):
        return SimpleNamespace(app_socket="/test/socket", pane="test-pane", harness="test-harness",
                               model="test-model", effort="high", cwd="/test", tool_selector="tool",
                               text_selector="text", acpmux_home=None)

    def test_gui_sets_model_and_requires_new_output_on_both_turns(self):
        args = self.args()
        sent, queries, selections = 0, 0, []
        started = False

        def rpc(method, params, timeout):
            nonlocal sent, queries, started
            if method == "agent.acpmux":
                return {"home": "/observed/home", "socket_path": "/observed/daemon.sock"}
            action = params["action"]
            if action == "new_chat":
                started = True
                return {"pending": True, "sessionId": "preceding-session"}
            if action == "set_model":
                selections.append(params)
                return {"model": args.model, "effort": args.effort}
            if action == "send_prompt":
                sent += 1
                queries = 0
            if action == "chat_state":
                return {"sessionId": "observed-session" if started else "preceding-session", "isWorking": False}
            if action == "query":
                queries += 1
                # The first poll still has only the preceding turn's DOM nodes.
                count = sent - 1 if sent and queries <= 2 else sent
                return {"elements": [{"text": "visible output"}] * count}
            return {}

        events = [event for index in (1, 2) for event in (
            {"kind": "turn_started", "at": index * 1000},
            {"kind": "turn_end", "at": index * 1000 + 100},
            {"kind": "turn_result", "at": index * 1000 + 110, "msg": {"status": "completed"}},
        )]
        with mock.patch.object(harness, "App") as app, \
                mock.patch.object(harness, "now", side_effect=itertools.count(0, .4)), \
                mock.patch.object(harness, "socket_identity", return_value={"pid": 1234, "sha256": "d" * 64}), \
                mock.patch.object(harness, "_events", return_value=events) as recorded, \
                mock.patch.object(harness.time, "sleep"):
            app.return_value.rpc.side_effect = rpc
            rows = harness.arm_gui(args, 1)
        self.assertEqual([(r["turn"], r["session_id"]) for r in rows],
                         [("cold", "observed-session"), ("warm", "observed-session")])
        self.assertTrue(all(r["first_token"] >= 1200 for r in rows))
        self.assertEqual([(p["model"], p["effort"]) for p in selections], [(args.model, args.effort)])
        recorded.assert_called_once_with(Path("/observed/home"), "observed-session")

    def test_gui_refuses_unconfirmed_model(self):
        with mock.patch.object(harness, "App") as app:
            app.return_value.rpc.side_effect = [
                {"sessionId": "previous"}, {"sessionId": "new"}, {"sessionId": "new"},
                {"model": "other-model", "effort": "high"}]
            with self.assertRaisesRegex(RuntimeError, "did not confirm model"):
                harness.arm_gui(self.args(), 1)

    def test_gui_never_sends_to_a_pending_previous_session(self):
        with mock.patch.object(harness, "App") as app, \
                mock.patch.object(harness, "now", side_effect=itertools.count(0, 20)), \
                mock.patch.object(harness.time, "sleep"):
            app.return_value.rpc.return_value = {"pending": True, "sessionId": "previous"}
            with self.assertRaisesRegex(RuntimeError, "fresh session"):
                harness.arm_gui(self.args(), 1)
        actions = [call.args[1]["action"] for call in app.return_value.rpc.call_args_list]
        self.assertNotIn("set_model", actions)
        self.assertNotIn("send_prompt", actions)

    def test_acpmux_model_argument_keeps_profile_and_requested_model(self):
        args = self.args()
        args.harness = "test-harness/previous-model"
        self.assertEqual(harness.harness_model(args), "test-harness/test-model")

    def test_native_and_daemon_launches_receive_same_requested_model_and_effort(self):
        args = self.args()
        args.claude, args.acpmux_bin, args.acpmux_home = "/test/claude", "/test/acpmux", "/test/home"
        with mock.patch.object(harness.subprocess, "Popen", side_effect=RuntimeError("stop before launch")) as launch:
            with self.assertRaisesRegex(RuntimeError, "stop before launch"):
                harness.arm_stdio(args, 1)
        native = launch.call_args.args[0]
        self.assertEqual(native[native.index("--model") + 1], args.model)
        self.assertEqual(native[native.index("--effort") + 1], args.effort)
        with mock.patch.object(harness.subprocess, "run", side_effect=RuntimeError("stop before launch")) as launch:
            with self.assertRaisesRegex(RuntimeError, "stop before launch"):
                harness.arm_acpmux(args, 1)
        daemon = launch.call_args.args[0]
        self.assertEqual(daemon[daemon.index("-m") + 1], f"{args.harness}/{args.model}")
        self.assertEqual(daemon[daemon.index("-e") + 1], args.effort)


class HarnessMathTest(unittest.TestCase):
    def test_turn_marks(self):
        turn = harness.Turn(100.0)
        lines = [
            (100.01, {"type": "command_lifecycle", "state": "queued"}),
            (101.50, {"type": "command_lifecycle", "state": "started"}),
            (102.00, {"type": "stream_event", "event": {"type": "content_block_start",
                                                        "content_block": {"type": "tool_use"}}}),
            (102.10, {"type": "stream_event", "event": {"type": "content_block_delta",
                                                        "delta": {"type": "input_json_delta"}}}),
            (102.20, {"type": "assistant", "message": {"content": [{"type": "tool_use"}]}}),
            (102.30, {"type": "user", "message": {"content": [{"type": "tool_result"}]}}),
            (103.30, {"type": "stream_event", "event": {"type": "content_block_delta",
                                                        "delta": {"type": "text_delta", "text": "x" * 200}}}),
            (103.40, {"type": "result"}),
        ]
        for at, line in lines:
            done = turn.feed(line, at)
        self.assertTrue(done)
        m = turn.metrics()
        self.assertEqual(m["start_wait"], 1490)
        self.assertEqual(m["first_tool"], 2000)
        self.assertEqual(m["first_token"], 2100)
        self.assertEqual(m["tool_rt"], 100)
        self.assertEqual(m["model_after_tool"], 1000)
        self.assertEqual(m["throughput"], 200)
        self.assertEqual(m["total"], 3400)

    def test_guard(self):
        summary = {("acpmux", "cold", "start_wait"): [1300, 1400, 900], ("mcp", "cold", "first_list"): [90, 120],
                   ("acpmux", "warm", "tool_rt"): [400], ("stdio", "warm", "tool_rt"): [20]}
        failed = harness.guard(summary)
        self.assertTrue(any("acpmux cold start_wait" in f for f in failed))
        self.assertTrue(any("tool_rt_over_stdio" in f for f in failed))
        self.assertFalse(any("first_list" in f for f in failed))


if __name__ == "__main__":
    unittest.main()
