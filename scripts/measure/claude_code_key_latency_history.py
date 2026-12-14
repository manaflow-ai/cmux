#!/usr/bin/env python3
"""Write a long Claude Code conversation to disk for scripts/measure/claude-code-key-latency.sh, so the terminal
(`claude --resume ID`) and a cmux NEXT chat (`acpmux chats open claude-code:ID`) both open the same history.

  python3 claude_code_key_latency_history.py --config-dir DIR --cwd DIR [--turns 2000] [--version 2.1.332]

The turns follow `longRun` in webviews/src/agent-session/acpmux/sim/scenarios.ts (what `bun scripts/chat-sim.ts
--long N` feeds the reducer): each turn is a prompt, 2 + turn % 5 tool calls with thinking before the even ones,
a progress paragraph after the second call, and a closing "Turn N done." line. chat-sim's compactions, background
tasks and incoming notices have no on-disk form a resumed conversation replays, so they are left out.

It writes DIR/projects/<cwd slug>/<session id>.jsonl in the record shape Claude Code 2.1.x writes itself, and
prints one JSON line: {"session_id", "path", "turns", "records", "bytes"}. Everything is derived from the turn
number, so two runs give the same file.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
import uuid
from datetime import datetime, timedelta, timezone

SPACE = uuid.UUID("6b65796c-6174-4000-8000-000000000000")
START = datetime(2026, 1, 1, tzinfo=timezone.utc)


def ident(*parts) -> str:
    return str(uuid.uuid5(SPACE, "/".join(str(part) for part in parts)))


def slug(cwd: str) -> str:
    """Claude Code's folder name for a working directory: every character outside [A-Za-z0-9] becomes '-'."""
    return re.sub(r"[^A-Za-z0-9]", "-", cwd)


def records(turns: int, cwd: str, version: str, session: str):
    clock = [0]
    parent = [None]

    def base(kind: str, key: str) -> dict:
        clock[0] += 1
        stamp = (START + timedelta(milliseconds=250 * clock[0])).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        record = {"parentUuid": parent[0], "isSidechain": False, "type": kind, "uuid": ident(session, key),
                  "timestamp": stamp, "userType": "external", "entrypoint": "cli", "cwd": cwd, "sessionId": session,
                  "version": version, "gitBranch": "HEAD"}
        parent[0] = record["uuid"]
        return record

    def assistant(key: str, block: dict, stop: str | None = None) -> dict:
        record = base("assistant", key)
        record["message"] = {"id": "msg_keylat_" + ident(session, key, "m").replace("-", "")[:20], "type": "message",
                             "role": "assistant", "model": "claude-keylat", "content": [block], "stop_reason": stop,
                             "stop_sequence": None,
                             "usage": {"input_tokens": 10, "output_tokens": 10, "cache_creation_input_tokens": 0,
                                       "cache_read_input_tokens": 0}}
        record["requestId"] = "req_keylat"
        return record

    yield {"type": "mode", "mode": "normal", "sessionId": session}
    yield {"type": "permission-mode", "permissionMode": "default", "sessionId": session}
    for turn in range(turns):
        prompt = base("user", f"{turn}/prompt")
        prompt["message"] = {"role": "user", "content": f"Turn {turn}: keep going on the import and tell me what changed."}
        prompt["promptId"] = ident(session, turn, "promptId")
        yield prompt
        for call in range(2 + turn % 5):
            if call % 2 == 0:
                yield assistant(f"{turn}/{call}/thinking", {
                    "type": "thinking", "signature": "",
                    "thinking": f"Turn {turn}, call {call}: check the next file before changing anything."})
            tool = "toolu_keylat_" + ident(session, turn, call, "t").replace("-", "")[:20]
            command = f"grep -n 'row_{turn}_{call}' src/import/batch_{turn % 40}.rs"
            yield assistant(f"{turn}/{call}/use", {
                "type": "tool_use", "id": tool, "name": "Bash",
                "input": {"command": command, "description": f"Search batch {turn % 40} for row {call}"}}, "tool_use")
            output = "\n".join(f"{line + 10}:    let row_{turn}_{call}_{line} = parse(&batch[{line}])?;" for line in range(4))
            result = base("user", f"{turn}/{call}/result")
            result["message"] = {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": tool, "content": output, "is_error": False}]}
            result["toolUseResult"] = {"stdout": output, "stderr": "", "interrupted": False, "isImage": False}
            result["sourceToolAssistantUUID"] = ident(session, f"{turn}/{call}/use")
            yield result
            if call == 1:
                yield assistant(f"{turn}/progress", {"type": "text", "text": (
                    f"Progress on turn {turn}: the batch parser reads each row once now, and the second pass only "
                    "runs for rows that failed.\n\n- `parse` returns the row and its line\n- the retry list is sorted "
                    "before it is written")})
        yield assistant(f"{turn}/done", {"type": "text", "text": f"Turn {turn} done."}, "end_turn")
    yield {"type": "last-prompt", "lastPrompt": f"Turn {turns - 1}: keep going on the import and tell me what changed.",
           "leafUuid": parent[0], "sessionId": session}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--config-dir", required=True, help="Claude Code's config folder (CLAUDE_CONFIG_DIR)")
    parser.add_argument("--cwd", required=True, help="the folder the conversation is resumed from")
    parser.add_argument("--turns", type=int, default=2000)
    parser.add_argument("--version", default="2.1.332")
    args = parser.parse_args()
    if not 1 <= args.turns <= 20000:
        print("claude_code_key_latency_history: --turns 1..20000", file=sys.stderr)
        return 2
    cwd = os.path.realpath(args.cwd)
    session = ident("session", args.turns)
    folder = os.path.join(args.config_dir, "projects", slug(cwd))
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, session + ".jsonl")
    count = 0
    with open(path, "w") as handle:
        for record in records(args.turns, cwd, args.version, session):
            handle.write(json.dumps(record, separators=(",", ":")) + "\n")
            count += 1
    print(json.dumps({"session_id": session, "path": path, "turns": args.turns, "records": count,
                      "bytes": os.path.getsize(path)}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
