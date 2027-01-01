"""Codex's session record (the rollout), so what reads Codex's own records reads ours.

acpmux's usage stats read `<CODEX_HOME>/sessions/YYYY/MM/DD/rollout-<time>-<thread id>.jsonl`
(`token_count` events, `compacted` items, `spawn_agent` calls), and a terminal Codex's hooks name
it as `transcript_path`. The emulator writes one only into an emulator home: `CODEX_HOME` must be
set and must not be the person's own `~/.codex`, which it never writes.
"""
from __future__ import annotations

import json
import os
import time

TOKEN_EVERY_S = 5.0


def real_codex_home():
    return os.path.realpath(os.path.expanduser("~/.codex"))


def emulator_home():
    """The CODEX_HOME rollouts go to, or None when there is none the emulator may write."""
    home = os.environ.get("CODEX_HOME", "").strip()
    if not home:
        return None
    real = os.path.realpath(os.path.expanduser(home))
    codex = real_codex_home()
    if real == codex or real.startswith(codex.rstrip(os.sep) + os.sep) or os.environ.get("CODEX_EMU_ROLLOUT") == "0":
        return None  # never ~/.codex, nor a folder inside it
    return real


def stamp(t=None):
    t = time.time() if t is None else t
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + ".%03dZ" % (int(t * 1000) % 1000)


def snake(u):
    return {"input_tokens": u["inputTokens"], "cached_input_tokens": u["cachedInputTokens"],
            "output_tokens": u["outputTokens"], "reasoning_output_tokens": u["reasoningOutputTokens"],
            "total_tokens": u["totalTokens"]}


class Rollout:
    def __init__(self, home, thread):
        day = time.strftime("%Y/%m/%d")
        folder = os.path.join(home, "sessions", *day.split("/"))
        self.path = os.path.join(folder, time.strftime("rollout-%Y-%m-%dT%H-%M-%S-") + thread.id + ".jsonl")
        self.thread = thread
        self.last_flush = 0.0
        self.pending = None
        self.ok = True
        try:
            os.makedirs(folder, exist_ok=True)
        except OSError:
            self.ok = False
        self.write("session_meta", {"id": thread.id, "timestamp": stamp(), "cwd": thread.cwd, "originator": "codex_cli_rs",
                                    "cli_version": "0.170.0", "instructions": None, "source": "cli",
                                    "model_provider": "openai", "emulator": "codex-emulator"})

    def write(self, kind, payload):
        if not self.ok:
            return
        try:
            with open(self.path, "a") as f:
                f.write(json.dumps({"timestamp": stamp(), "type": kind, "payload": payload}) + "\n")
        except OSError:
            self.ok = False

    def turn_started(self, turn):
        t = self.thread
        self.write("turn_context", {"turn_id": turn.id, "cwd": t.cwd, "approval_policy": t.approval, "model": t.model,
                                    "effort": t.effort, "summary": "auto", "sandbox_policy": {"type": "workspace-write"}})
        self.write("event_msg", {"type": "task_started", "turn_id": turn.id, "model_context_window": 272000})
        if turn.kind == "prompt":
            self.write("response_item", {"type": "message", "role": "user",
                                         "content": [{"type": "input_text", "text": turn.prompt}]})
            self.write("event_msg", {"type": "user_message", "message": turn.prompt, "images": []})

    def usage(self, thread):
        """A token_count at most every few seconds; its last usage is the sum since the one before."""
        last = thread.last
        if self.pending is None:
            self.pending = dict((k, 0) for k in last)
        for k, v in last.items():
            self.pending[k] += v
        now = time.monotonic()
        if now - self.last_flush >= TOKEN_EVERY_S:
            self.flush_usage()

    def flush_usage(self):
        if not self.pending:
            return
        t = self.thread
        self.write("event_msg", {"type": "token_count", "info": {
            "total_token_usage": snake(t.total), "last_token_usage": snake(self.pending), "model_context_window": 272000},
            "rate_limits": None})
        self.pending = None
        self.last_flush = time.monotonic()

    def spawn(self, child, task):
        self.write("response_item", {"type": "function_call", "name": "spawn_agent", "call_id": "call_" + child.id[-12:],
                                     "arguments": json.dumps({"message": task, "agent_type": child.role})})

    def message(self, text, final):
        self.write("response_item", {"type": "message", "role": "assistant", "phase": "final_answer" if final else "commentary",
                                     "content": [{"type": "output_text", "text": text}]})

    def compacted(self):
        self.write("compacted", {"message": ""})

    def turn_ended(self, turn):
        self.flush_usage()
        if turn.last_message:
            self.write("event_msg", {"type": "agent_message", "message": turn.last_message})
        self.write("event_msg", {"type": "task_complete", "turn_id": turn.id, "last_agent_message": turn.last_message or None})
