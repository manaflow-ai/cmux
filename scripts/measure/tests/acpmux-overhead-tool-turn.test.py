#!/usr/bin/env python3
"""The overhead bench's tool turn (cmux#65869): the stand-in answers each API's main-loop request with
one shell call in the shape its harness offers, times the call to the request carrying its output
(`tool_rt`), and answers "ok" after; the raw drivers allow each harness's permission ask."""
import http.client
import importlib.util
import json
import threading
import unittest
from pathlib import Path

BENCH = Path(__file__).resolve().parents[2] / "cmux-next/acpmux-overhead-bench.py"
spec = importlib.util.spec_from_file_location("overhead_tool_turn", BENCH)
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


class ToolTurn(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.stand = bench.StandIn()
        threading.Thread(target=cls.stand.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.stand.shutdown()

    def post(self, path, body):
        conn = http.client.HTTPConnection("127.0.0.1", self.stand.server_address[1], timeout=10)
        conn.request("POST", path, json.dumps(body), {"content-type": "application/json"})
        text = conn.getresponse().read().decode()
        conn.close()
        return text

    def nonce(self, prompt):
        return bench.TOOL_TURN_RE.search(prompt).group(1)

    def round_trip(self, path, first, then):
        """`first`(prompt) is the request offering the tool; `then`(prompt, output) carries its result."""
        prompt = bench.tool_turn_prompt()
        n = self.nonce(prompt)
        before = len(self.stand.tool_rts)
        call = self.post(path, first(prompt))
        self.assertIn(f"echo {n} | rev", call.replace("\\", ""))
        done = self.post(path, then(prompt, f"res-{n[::-1]}-0 prio 0 31"))
        self.assertNotIn(f"echo {n} | rev", done.replace("\\", ""))
        self.assertEqual(len(self.stand.tool_rts), before + 1)
        self.assertGreaterEqual(self.stand.tool_rts[-1], 0)
        return call

    def test_anthropic_bash(self):
        tools = [{"name": "Bash"}]
        call = self.round_trip(
            "/v1/messages",
            lambda p: {"stream": True, "tools": tools, "messages": [{"role": "user", "content": p}]},
            lambda p, out: {"stream": True, "tools": tools, "messages": [
                {"role": "user", "content": p},
                {"role": "user", "content": [{"type": "tool_result", "content": out}]}]})
        self.assertIn('"tool_use"', call)

    def test_responses_exec_command(self):
        tools = [{"type": "function", "name": "exec_command"}]
        call = self.round_trip(
            "/v1/responses",
            lambda p: {"stream": True, "tools": tools, "input": [{"role": "user", "content": p}]},
            lambda p, out: {"stream": True, "tools": tools, "input": [
                {"role": "user", "content": p}, {"type": "function_call_output", "output": out}]})
        self.assertIn('"function_call"', call)
        self.assertIn('exec_command', call)

    def test_responses_codex_code_mode_exec(self):
        # Codex 0.172+: no top-level tools; one `exec` (JavaScript) tool in an additional_tools
        # namespace, the shell nested under it. Before this, codex made 0 tool calls a turn.
        extra = {"type": "additional_tools", "role": "developer", "tools": [
            {"type": "namespace", "name": "functions", "tools": [
                {"type": "custom", "name": "exec"}, {"type": "function", "name": "wait"}]}]}
        call = self.round_trip(
            "/v1/responses",
            lambda p: {"stream": True, "model": bench.MODELS["codex"], "input": [extra, {"role": "user", "content": p}]},
            lambda p, out: {"stream": True, "model": bench.MODELS["codex"], "input": [
                extra, {"role": "user", "content": p}, {"type": "custom_tool_call_output", "output": out}]})
        self.assertIn('"custom_tool_call"', call)
        self.assertIn("tools.exec_command", call)

    def test_responses_side_model_gets_no_tool_call(self):
        extra = {"type": "additional_tools", "tools": [{"type": "namespace", "tools": [{"type": "custom", "name": "exec"}]}]}
        self.assertFalse(bench.offers_shell("/v1/responses", {"model": "gpt-5.6-luna", "input": [extra]}))
        self.assertTrue(bench.offers_shell("/v1/responses", {"model": bench.MODELS["codex"], "input": [extra]}))

    def test_chat_bash_takes_only_its_schema_arguments(self):
        tools = [{"type": "function", "function": {"name": "bash", "parameters": {"properties": {"command": {}}}}}]
        call = self.round_trip(
            "/v1/chat/completions",
            lambda p: {"stream": True, "tools": tools, "messages": [{"role": "user", "content": p}]},
            lambda p, out: {"stream": True, "tools": tools, "messages": [
                {"role": "user", "content": p}, {"role": "tool", "content": out}]})
        self.assertIn("tool_calls", call)
        self.assertNotIn("description", call)

    def test_gemini_run_command_fills_its_required_arguments(self):
        tools = [{"functionDeclarations": [{"name": "run_command", "parametersJsonSchema": {"properties": {
            "CommandLine": {}, "toolSummary": {}, "WaitMsBeforeAsync": {}}}}]}]
        call = self.round_trip(
            "/v1beta/models/g:streamGenerateContent",
            lambda p: {"tools": tools, "contents": [{"role": "user", "parts": [{"text": p}]}]},
            lambda p, out: {"tools": tools, "contents": [
                {"role": "user", "parts": [{"text": p}]},
                {"role": "user", "parts": [{"functionResponse": {"response": {"output": out}}}]}]})
        args = json.loads(call.split("data: ", 1)[1])["candidates"][0]["content"]["parts"][0]["functionCall"]["args"]
        self.assertEqual(set(args), {"CommandLine", "toolSummary", "WaitMsBeforeAsync"})

    def test_calls_in_a_row_record_each_round_trip_and_priority(self):
        """tool_calls=3: each output gets the next call, the last gets "ok"; each call's priority, as
        its output printed it, is kept (the never-again check for cmux#55856), and a side request
        that carries an output moves nothing."""
        tools = [{"name": "Bash"}]
        prompt = bench.tool_turn_prompt()
        n = self.nonce(prompt)
        self.stand.tool_calls = 3
        try:
            rts, prios = len(self.stand.tool_rts), len(self.stand.tool_prios)
            msgs = [{"role": "user", "content": prompt}]
            call = self.post("/v1/messages", {"stream": True, "tools": tools, "messages": msgs})
            self.assertIn("-0 prio", call)
            for i, out in enumerate(["0 31", "10 20", "0 4"]):
                msgs = msgs + [{"role": "user", "content": [
                    {"type": "tool_result", "content": f"res-{n[::-1]}-{i} prio {out}"}]}]
                side = self.post("/v1/messages", {"stream": True, "tools": [], "messages": msgs})
                self.assertIn('"ok"', side)
                reply = self.post("/v1/messages", {"stream": True, "tools": tools, "messages": msgs})
                if i < 2:
                    self.assertIn(f"-{i + 1} prio", reply)
                else:
                    self.assertIn('"ok"', reply)
                    self.assertNotIn('"tool_use"', reply)
            self.assertEqual(len(self.stand.tool_rts), rts + 3)
            self.assertEqual(self.stand.tool_prios[prios:], [(0, 31), (10, 20), (0, 4)])
            again = self.post("/v1/messages", {"stream": True, "tools": tools, "messages": msgs})
            self.assertNotIn('"tool_use"', again)
        finally:
            self.stand.tool_calls = 1

    def test_the_command_prints_its_own_priority(self):
        import subprocess
        out = subprocess.run(["bash", "-c", bench.tool_turn_cmd("abc123", 2)], capture_output=True, text=True).stdout
        self.assertRegex(out, r"^res-321cba-2 prio -?\d+ -?\d+$")
        niced = subprocess.run(["nice", "-n", "7", "bash", "-c", bench.tool_turn_cmd("abc123", 0)],
                               capture_output=True, text=True).stdout
        # The test may itself run reniced: the call runs 7 above it.
        self.assertEqual(int(niced.split()[2]), min(19, int(out.split()[2]) + 7))

    def test_a_side_request_with_no_shell_tool_gets_ok(self):
        prompt = bench.tool_turn_prompt()
        text = self.post("/v1/messages", {"stream": True, "tools": [], "messages": [{"role": "user", "content": prompt}]})
        self.assertIn('"ok"', text)
        self.assertNotIn(self.nonce(prompt), self.stand.tool_sent)

    def test_approvals(self):
        claude = bench.approval({"type": "control_request", "request_id": "r1",
                                 "request": {"subtype": "can_use_tool", "input": {"command": "x"}}})
        self.assertEqual(claude["response"]["response"], {"behavior": "allow", "updatedInput": {"command": "x"}})
        acp = bench.approval({"jsonrpc": "2.0", "id": 7, "method": "session/request_permission", "params": {
            "options": [{"kind": "reject_once", "optionId": "no"}, {"kind": "allow_once", "optionId": "yes"}]}})
        self.assertEqual(acp["result"]["outcome"], {"outcome": "selected", "optionId": "yes"})
        codex = bench.approval({"jsonrpc": "2.0", "id": 3, "method": "item/commandExecution/requestApproval"})
        self.assertEqual(codex["result"], {"decision": "accept"})
        self.assertIsNone(bench.approval({"jsonrpc": "2.0", "method": "session/update", "params": {}}))


if __name__ == "__main__":
    unittest.main()
