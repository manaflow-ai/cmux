#!/usr/bin/env python3
"""Stand-in agent of remote-space-ssh-live.py's chat lane: acpmux's test agent (fake_agent.py) with one prompt more.

  "rs-proof: PATH WORD TICKS MS PORT"
      says where it runs ("agent host=<hostname> pid=<pid> cwd=<cwd>"), then edits PATH to hold WORD as one
      tool call (kind edit, with its diff), then streams "tick-1 " ... "tick-TICKS " one every MS ms, then says
      "RSPROOF-DONE http://localhost:PORT/chat-link" and ends the turn (the prompt names only the
      port, so the one link in the chat is the agent's); a session/cancel ends it at the next tick.

Every other prompt is fake_agent.py's. It runs no model and reads no credentials. fake_agent.py sits beside this
file (the proof copies it from cmux-tui/crates/acpmux/tests/). Harness profile on the host
(~/.config/cmux/harnesses/<id>.toml): id, name, command = "/usr/bin/python3", args = ["<this file>"].
The sessions report no modes (FAKE_NO_MODES=1), so an SSH host's asking-mode rule has nothing to move.
"""
import importlib.util
import os
import socket
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
os.environ["FAKE_NO_MODES"] = "1"
spec = importlib.util.spec_from_file_location("fake_agent", os.path.join(HERE, "fake_agent.py"))
fake = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fake)
original = fake.handle_prompt


def say(sid, text):
    fake.update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}})


def handle_prompt(rid, params):
    said = fake.prompt_text(params)
    if "rs-proof:" not in said:
        original(rid, params)
        return
    sid = params["sessionId"]
    path, word, ticks, ms, port = said.split("rs-proof:", 1)[1].split()[:5]
    url = f"http://localhost:{port}/chat-link"
    say(sid, f"agent host={socket.gethostname()} pid={os.getpid()} cwd={os.getcwd()}\n\n")
    call = {"toolCallId": "rs-edit-1", "title": f"Edit {path}", "kind": "edit", "status": "in_progress",
            "locations": [{"path": path}], "rawInput": {"file_path": path, "content": word}}
    fake.update(sid, dict(call, sessionUpdate="tool_call"))
    try:
        with open(path) as f:
            old = f.read()
    except OSError:
        old = None
    with open(path, "w") as f:
        f.write(word + "\n")
    fake.update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "rs-edit-1", "status": "completed",
                      "content": [{"type": "diff", "path": path, "oldText": old, "newText": word + "\n"}]})
    reason = "end_turn"
    for index in range(1, int(ticks) + 1):
        if sid in fake.cancelled:
            fake.cancelled.discard(sid)
            reason = "cancelled"
            break
        say(sid, f"tick-{index} ")
        time.sleep(int(ms) / 1000)  # sleep-ok: the stand-in model's own pacing
    if reason == "end_turn":
        say(sid, f"\n\nRSPROOF-DONE {url}\n")
    fake.send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": reason}})


fake.handle_prompt = handle_prompt

if __name__ == "__main__":
    sys.argv[0] = os.path.join(HERE, "fake_agent.py")
    fake.main()
