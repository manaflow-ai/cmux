#!/usr/bin/env python3
"""A look flow's test agent echoes cmux message ids fixed for a seed, so a flow's before and after shots differ
only by the change.

cmux#74932 (2026-12-14): its chat-snapshot look ran the flow before and after the change in, and the shots differed
in the echoed "Message id: msg_..." lines, which the daemon draws at random for each send. Leo asked that
such looks be caught before they land.

    python3 -m unittest scripts/cmux-next/tests/test_look_fixed_ids.py
"""

from __future__ import annotations

import importlib.util
import json
import os
import secrets
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ENGINE = HERE.parent / "hot-verify.py"
FAKE = HERE.parents[2] / "cmux-tui/crates/acpmux/tests/fake_agent.py"

hv = sys.modules.get("hot_verify")
if hv is None:
    _spec = importlib.util.spec_from_file_location("hot_verify", ENGINE)
    hv = importlib.util.module_from_spec(_spec)
    sys.modules["hot_verify"] = hv
    _spec.loader.exec_module(hv)


def envelope(msg_id: str, body: str) -> str:
    """An agent message as the daemon delivers it (cmux-tui-core agent_message_prompt.rs render)."""
    return (f"[cmux agent message] from cli\nMessage id: {msg_id}\nThis message was delivered by cmux.\n---\n{body}\n"
            f"--- end of message {msg_id} ---")


def echoes(extra: dict[str, str], prompts: list[str]) -> list[str]:
    """The fake agent's echo of each of PROMPTS, sent in one new session, with EXTRA in its environment."""
    env = {key: value for key, value in os.environ.items() if not key.startswith("FAKE_")}
    env.update(extra)
    lines = [{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1}},
             {"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": "/tmp", "mcpServers": []}}]
    out: list[str] = []
    with subprocess.Popen([sys.executable, "-I", str(FAKE)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, env=env, text=True) as proc:
        try:
            def write(message):
                proc.stdin.write(json.dumps(message) + "\n")
                proc.stdin.flush()

            def until(rid):
                text = ""
                while True:
                    raw = proc.stdout.readline()
                    if not raw:
                        raise AssertionError(f"fake agent ended before answering request {rid}")
                    reply = json.loads(raw)
                    update = (reply.get("params") or {}).get("update") or {}
                    if update.get("sessionUpdate") == "agent_message_chunk":
                        text += (update.get("content") or {}).get("text", "")
                    if reply.get("id") == rid and ("result" in reply or "error" in reply):
                        return reply, text

            for line in lines:
                write(line)
            sid = until(2)[0]["result"]["sessionId"]
            for index, prompt in enumerate(prompts):
                rid = 10 + index
                write({"jsonrpc": "2.0", "id": rid, "method": "session/prompt",
                       "params": {"sessionId": sid, "prompt": [{"type": "text", "text": prompt}]}})
                out.append(until(rid)[1])
        finally:
            proc.kill()
    return out


def run_of_a_flow() -> list[str]:
    """Two turns of one flow pass: each message gets a new random id, as the daemon draws them."""
    first, second = (f"msg_{secrets.token_hex(16)}" for _ in range(2))
    # The fake agent unwraps the delivery envelope before echoing (#85506). Put ids in the body
    # so these checks still exercise renaming, including repeated references across turns.
    return [envelope(first, f"History turn {first}."), envelope(second, f"Retry {first} as {second}.")]


class FixedIds(unittest.TestCase):
    def test_two_passes_echo_the_same_text(self) -> None:
        before, after = (run_of_a_flow() for _ in range(2))
        seeded = {"FAKE_STABLE_IDS": "look"}
        got_before, got_after = echoes(seeded, before), echoes(seeded, after)
        self.assertEqual(got_before, got_after)
        self.assertRegex(got_before[0], r"^echo: History turn msg_[0-9a-f]{32}\.$")
        first = got_before[0].split()[-1].rstrip(".")
        self.assertRegex(got_before[1], rf"^echo: Retry {first} as msg_[0-9a-f]{{32}}\.$")
        self.assertNotEqual(first, got_before[1].split()[-1].rstrip("."))
        self.assertNotEqual(echoes({"FAKE_STABLE_IDS": "other"}, before), got_before)

    def test_without_the_switch_the_ids_are_echoed_as_sent(self) -> None:
        prompts = run_of_a_flow()
        bodies = [p.split("\n---\n", 1)[1].split("\n--- end of message", 1)[0] for p in prompts]
        self.assertEqual(echoes({}, prompts), [f"echo: {body}" for body in bodies])

    def test_a_look_flow_gives_its_test_agent_the_seed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = hv.fake_chat_state([{"chat": {"prompt": "hi", "harness": "claude"}}], Path(tmp))
            state = json.loads(Path(path).read_text())
        self.assertEqual(state["fakeHarness"]["env"].get("FAKE_STABLE_IDS"), hv.LOOK_ID_SEED)
        self.assertTrue(hv.LOOK_ID_SEED)


if __name__ == "__main__":
    unittest.main()
