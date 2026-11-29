#!/usr/bin/env python3
"""The Codex emulator (scripts/cmux-next/codex-emulator): its wires, its terminal and its setup.

- The app-server JSON-RPC that acpmux bridges as a real Codex: initialize, items, approvals,
  interrupts, the usage-limit failure, `-c tools.update_plan.enabled=false`, seeded output.
- The ACP wire (codex_emu/acp.py): agentInfo, native and legacy subagents, asks with the
  translator's options, cancel withdrawing an ask, goals, a second prompt refused while busy.
- The terminal Codex: the hooks cmux's wrapper hands it (`--enable hooks -c hooks.<Event>=...`),
  a hook denying a tool, a Stop hook blocking, `notify`, the title and working line on a pty, and
  rollouts written only into an emulator CODEX_HOME, never ~/.codex.
- What a stress run leans on: the turn/start reply before turn/started (or acpmux drops a queued
  cancel), goal turns after any completed turn, the running turn in thread/read, "Deny and stop"
  ending the turn, and one chat's bad input never ending the process.
- stress.py: only a tagged build's own acpmux home (the tag one folder name), never a shared one or
  anything under ~/.codex.

Each wire run goes at CODEX_EMU_SPEED=50 (seconds of work in tens of milliseconds); the file runs in
about 25 s with no app, no network and nothing outside its temp folders.
"""
from __future__ import annotations

import argparse
import ast
import fcntl
import importlib.util
import json
import os
import pty
import re
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOL = os.path.join(ROOT, "scripts/cmux-next/codex-emulator")
EMULATOR = os.path.join(TOOL, "codex-emulator")
STRESS = os.path.join(TOOL, "stress.py")
# Every file of the tool, by repo path, so a change to any one of them selects this test.
COVERS = (
    "scripts/cmux-next/codex-emulator/codex-emulator",
    "scripts/cmux-next/codex-emulator/bin/codex",
    "scripts/cmux-next/codex-emulator/stress.py",
    "scripts/cmux-next/codex-emulator/integration_check.py",
    "scripts/cmux-next/codex-emulator/codex_emu/__init__.py",
    "scripts/cmux-next/codex-emulator/codex_emu/acp.py",
    "scripts/cmux-next/codex-emulator/codex_emu/appserver.py",
    "scripts/cmux-next/codex-emulator/codex_emu/cli.py",
    "scripts/cmux-next/codex-emulator/codex_emu/content.py",
    "scripts/cmux-next/codex-emulator/codex_emu/core.py",
    "scripts/cmux-next/codex-emulator/codex_emu/engine.py",
    "scripts/cmux-next/codex-emulator/codex_emu/hooks.py",
    "scripts/cmux-next/codex-emulator/codex_emu/rollout.py",
    "scripts/cmux-next/codex-emulator/codex_emu/scenarios.py",
    "scripts/cmux-next/codex-emulator/codex_emu/tui.py",
    "scripts/cmux-next/codex-emulator/codex_emu/turns.py",
)
sys.path.insert(0, TOOL)

from codex_emu import hooks, scenarios  # noqa: E402

EVENTS = ["SessionStart", "UserPromptSubmit", "Stop", "PermissionRequest", "PreToolUse", "PostToolUse",
          "PreCompact", "PostCompact", "SubagentStart", "SubagentStop", "SessionEnd"]


def clean_env(tmp, **extra):
    env = {k: v for k, v in os.environ.items() if not k.startswith(("CODEX_", "CMUX_", "ACPMUX_"))}
    env.update(HOME=tmp, CODEX_EMU_SPEED="50", CODEX_HOME=os.path.join(tmp, "emu-home"))
    env.update(extra)
    return env


class Wire:
    """One emulator process on stdio: send JSON lines, read them back with a deadline."""

    def __init__(self, mode, env, args=()):
        self.err = tempfile.TemporaryFile()
        self.p = subprocess.Popen([sys.executable, EMULATOR] + list(args) + [mode], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=self.err, env=env)
        self.buf = b""
        self.seen = []
        self.acp = mode == "acp"

    def send(self, obj):
        if self.acp:
            obj = dict(obj, jsonrpc="2.0")
        self.p.stdin.write((json.dumps(obj) + "\n").encode())
        self.p.stdin.flush()

    def recv(self, deadline):
        while b"\n" not in self.buf:
            left = deadline - time.time()
            if left <= 0 or not select.select([self.p.stdout], [], [], left)[0]:
                return None
            data = os.read(self.p.stdout.fileno(), 65536)
            if not data:
                return None
            self.buf += data
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line)

    def until(self, pred, timeout=20, answer=None):
        deadline = time.time() + timeout
        while True:
            m = self.recv(deadline)
            if m is None:
                self.err.seek(0)
                raise AssertionError("no match in %ss; last %s; stderr %s" % (
                    timeout, json.dumps(self.seen[-3:])[:1500], self.err.read()[-1500:]))
            self.seen.append(m)
            if answer and "method" in m and "id" in m:
                reply = answer(m)
                if reply is not None:
                    self.send(reply)
            if pred(m):
                return m

    def close(self):
        try:
            self.p.stdin.close()
        except OSError:
            pass
        try:
            self.p.wait(10)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()
        self.p.stdout.close()
        self.err.close()


CSI = re.compile(r"\x1b\[([0-9;?]*)([A-Za-z])")


def render(raw, rows, cols):
    """The screen a terminal shows after `raw`: just what the emulator's TUI writes (cursor moves,
    erases, a scroll region, line feeds; colors and titles skipped)."""
    screen = [[" "] * cols for _ in range(rows)]
    r = c = 0
    top, bot = 0, rows - 1
    i = 0
    while i < len(raw):
        ch = raw[i]
        if raw.startswith("\x1b]", i):  # OSC, to BEL or ST
            ends = [e for e in (raw.find("\x07", i), raw.find("\x1b\\", i)) if e >= 0]
            i = (min(ends) + 1) if ends else len(raw)
            continue
        m = CSI.match(raw, i)
        if m:
            args = [int(a) if a.isdigit() else 0 for a in m.group(1).lstrip("?").split(";")]
            op = m.group(2)
            if op == "H":
                r = min(rows, max(1, args[0] if args and args[0] else 1)) - 1
                c = min(cols, max(1, args[1] if len(args) > 1 and args[1] else 1)) - 1
            elif op == "J" and args[:1] == [2]:
                screen = [[" "] * cols for _ in range(rows)]
            elif op == "K":
                screen[r] = [" "] * cols if args[:1] == [2] else screen[r][:c] + [" "] * (cols - c)
            elif op == "r" and not m.group(1).startswith("?"):
                top = (args[0] - 1) if args and args[0] else 0
                bot = (args[1] - 1) if len(args) > 1 and args[1] else rows - 1
                r, c = 0, 0
            i = m.end()
            continue
        if ch == "\x1b":
            i += 2
            continue
        if ch == "\r":
            c = 0
        elif ch == "\n":
            if r == bot:
                del screen[top]
                screen.insert(bot, [" "] * cols)
            else:
                r = min(rows - 1, r + 1)
        else:
            if c >= cols:
                c = 0
                r = min(rows - 1, r + 1)
            screen[r][c] = ch
            c += 1
        i += 1
    return ["".join(row).rstrip() for row in screen]


def methods(msgs):
    return [m.get("method") for m in msgs if m.get("method")]


class Tmp(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="codex-emu-test-")
        self.proj = os.path.join(self.tmp, "proj")
        os.makedirs(self.proj)
        self.wires = []

    def tearDown(self):
        for w in self.wires:
            w.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def wire(self, mode, args=(), **env):
        w = Wire(mode, clean_env(self.tmp, **env), args)
        self.wires.append(w)
        return w


class AppServerTest(Tmp):
    def start(self, w, prompt, approval=None):
        w.send({"id": 1, "method": "initialize", "params": {"clientInfo": {"name": "test", "version": "1"}}})
        init = w.until(lambda m: m.get("id") == 1)
        params = {"cwd": self.proj}
        if approval:
            params["approvalPolicy"] = approval
        w.send({"id": 2, "method": "thread/start", "params": params})
        tid = w.until(lambda m: m.get("id") == 2)["result"]["thread"]["id"]
        w.send({"id": 3, "method": "turn/start", "params": {"threadId": tid, "input": [{"type": "text", "text": prompt}]}})
        return init, tid

    def done(self, tid):
        return lambda m: m.get("method") == "turn/completed" and m["params"]["threadId"] == tid

    def test_initialize_items_and_usage(self):
        w = self.wire("app-server")
        init, tid = self.start(w, "tools 6")
        self.assertTrue(init["result"]["userAgent"].startswith("codex_cli_rs/0.170.0 "))
        end = w.until(self.done(tid))
        self.assertEqual(end["params"]["turn"]["status"], "completed")
        types = {m["params"]["item"]["type"] for m in w.seen if m.get("method") == "item/completed"}
        for t in ("userMessage", "reasoning", "commandExecution", "fileChange", "agentMessage"):
            self.assertIn(t, types)
        ms = methods(w.seen)
        for m in ("turn/started", "item/commandExecution/outputDelta", "item/agentMessage/delta",
                  "thread/tokenUsage/updated"):
            self.assertIn(m, ms)
        self.assertNotIn("jsonrpc", end)  # Codex's app-server leaves the field out

    def test_plan_tool_follows_update_plan_flag(self):
        on = self.wire("app-server")
        _, tid = self.start(on, "plan 3")
        on.until(self.done(tid))
        self.assertIn("turn/plan/updated", methods(on.seen))
        # acpmux launches every Codex chat this way (harness_limits.rs CODEX_CONFIG): no plan tool.
        off = self.wire("app-server", args=["-c", "tools.update_plan.enabled=false"])
        _, tid = self.start(off, "plan 3")
        off.until(self.done(tid))
        self.assertNotIn("turn/plan/updated", methods(off.seen))
        self.assertIn("item/agentMessage/delta", methods(off.seen))

    def test_exec_approval_declined(self):
        w = self.wire("app-server")
        _, tid = self.start(w, "ask exec", approval="untrusted")
        asked = w.until(lambda m: m.get("method") == "item/commandExecution/requestApproval")
        self.assertTrue(asked["params"]["command"])
        self.assertTrue(asked["params"]["reason"])
        w.send({"id": asked["id"], "result": {"decision": "decline"}})
        w.until(self.done(tid))
        execs = [m["params"]["item"] for m in w.seen if m.get("method") == "item/completed"
                 and m["params"]["item"]["type"] == "commandExecution"]
        self.assertTrue(any(i["status"] == "declined" for i in execs), execs)

    def test_usage_limit_fails_the_turn(self):
        w = self.wire("app-server")
        _, tid = self.start(w, "usage-limit")
        end = w.until(self.done(tid))
        turn = end["params"]["turn"]
        self.assertEqual(turn["status"], "failed")
        self.assertEqual(turn["error"]["codexErrorInfo"], "usageLimitExceeded")
        self.assertIn("usage limit", turn["error"]["message"])
        limits = [m["params"]["rateLimits"] for m in w.seen if m.get("method") == "account/rateLimits/updated"]
        self.assertEqual(limits[-1]["primary"]["usedPercent"], 100.0)

    def test_usage_limit_names_its_reset(self):
        # acpmux holds the chat until the windows' resetsAt: `resets=` (hours) moves both.
        w = self.wire("app-server")
        before = time.time()
        _, tid = self.start(w, "usage-limit resets=0.5")
        w.until(self.done(tid))
        limits = [m["params"]["rateLimits"] for m in w.seen if m.get("method") == "account/rateLimits/updated"][-1]
        for window in ("primary", "secondary"):
            self.assertAlmostEqual(limits[window]["resetsAt"], before + 1800, delta=120)

    def test_interrupt(self):
        w = self.wire("app-server")
        _, tid = self.start(w, "until-cancel")
        started = w.until(lambda m: m.get("method") == "turn/started")
        w.send({"id": 9, "method": "turn/interrupt", "params": {"threadId": tid, "turnId": started["params"]["turn"]["id"]}})
        end = w.until(self.done(tid))
        self.assertEqual(end["params"]["turn"]["status"], "interrupted")

    def test_subagents_are_threads(self):
        w = self.wire("app-server")
        _, tid = self.start(w, "subagents: 2 4")
        w.until(self.done(tid))
        children = [m["params"]["thread"] for m in w.seen if m.get("method") == "thread/started"
                    and m["params"]["thread"]["id"] != tid]
        self.assertEqual(len(children), 2)
        spawns = [m["params"]["item"] for m in w.seen if m.get("method") == "item/completed"
                  and m["params"]["item"]["type"] == "collabAgentToolCall" and m["params"]["item"]["tool"] == "spawnAgent"]
        self.assertEqual(len(spawns), 2)
        self.assertEqual({c["id"] for c in children}, {r for s in spawns for r in s["receiverThreadIds"]})

    def test_turn_start_reply_comes_first(self):
        # acpmux's translator sends a cancel or steer queued behind a prompt only when the
        # turn/start reply arrives before turn/started (Codex's order); otherwise it is lost.
        w = self.wire("app-server")
        _, tid = self.start(w, "chat")
        w.until(lambda m: m.get("method") == "turn/started")
        order = [m.get("id") if "id" in m else m.get("method") for m in w.seen]
        self.assertIn(3, order)
        self.assertLess(order.index(3), order.index("turn/started"), order)
        w.until(self.done(tid))

    def test_goal_set_mid_turn_runs_after_it(self):
        w = self.wire("app-server")
        _, tid = self.start(w, "busy duration=60 round=10")
        w.until(lambda m: m.get("method") == "turn/started")
        w.send({"id": 5, "method": "thread/goal/set", "params": {"threadId": tid, "objective": "tools 2"}})
        w.until(self.done(tid))
        second = w.until(lambda m: m.get("method") == "turn/started")
        end = w.until(self.done(tid))
        self.assertEqual(end["params"]["turn"]["id"], second["params"]["turn"]["id"])
        self.assertEqual(end["params"]["turn"]["status"], "completed")
        goals = [m["params"]["goal"] for m in w.seen if m.get("method") == "thread/goal/updated"]
        self.assertEqual(goals[-1]["status"], "complete")

    def test_running_turn_is_read(self):
        w = self.wire("app-server")
        _, tid = self.start(w, "until-cancel")
        started = w.until(lambda m: m.get("method") == "turn/started")["params"]["turn"]["id"]
        w.send({"id": 5, "method": "thread/read", "params": {"threadId": tid, "includeTurns": True}})
        turns = w.until(lambda m: m.get("id") == 5)["result"]["thread"]["turns"]
        self.assertEqual((turns[-1]["id"], turns[-1]["status"]), (started, "inProgress"))
        w.send({"id": 6, "method": "turn/interrupt", "params": {"threadId": tid, "turnId": started}})
        w.until(self.done(tid))

    def test_bad_input_never_ends_the_server(self):
        # One chat's `speed=0` or a response with an odd id used to end the process, and every
        # chat on it with it.
        w = self.wire("app-server")
        _, tid = self.start(w, "busy speed=0 duration=60")
        started = w.until(lambda m: m.get("method") == "turn/started")["params"]["turn"]["id"]
        w.send({"id": [1], "result": {}})
        w.send({"id": {"x": 1}, "result": {}})
        w.send({"id": 6, "method": "turn/interrupt", "params": {"threadId": tid, "turnId": started}})
        self.assertEqual(w.until(self.done(tid))["params"]["turn"]["status"], "interrupted")
        w.send({"id": 7, "method": "model/list", "params": {}})
        self.assertTrue(w.until(lambda m: m.get("id") == 7)["result"]["data"])
        self.assertIsNone(w.p.poll())

    def test_cancel_decision_interrupts_the_turn(self):
        w = self.wire("app-server")
        _, tid = self.start(w, "ask exec", approval="untrusted")
        asked = w.until(lambda m: m.get("method") == "item/commandExecution/requestApproval")
        w.send({"id": asked["id"], "result": {"decision": "cancel"}})
        self.assertEqual(w.until(self.done(tid))["params"]["turn"]["status"], "interrupted")

    def text_of(self, seed):
        w = self.wire("app-server", CODEX_EMU_SEED=seed)
        _, tid = self.start(w, "chat")
        w.until(self.done(tid))
        return "".join(m["params"]["delta"] for m in w.seen if m.get("method") == "item/agentMessage/delta")

    def test_seeded_output_repeats(self):
        a, b, c = self.text_of("one"), self.text_of("one"), self.text_of("two")
        self.assertTrue(a)
        self.assertEqual(a, b)
        self.assertNotEqual(a, c)


class AcpTest(Tmp):
    def start(self, w, prompt):
        w.send({"id": 1, "method": "initialize", "params": {"protocolVersion": 1}})
        init = w.until(lambda m: m.get("id") == 1)
        w.send({"id": 2, "method": "session/new", "params": {"cwd": self.proj, "mcpServers": []}})
        sid = w.until(lambda m: m.get("id") == 2)["result"]["sessionId"]
        w.send({"id": 3, "method": "session/prompt", "params": {"sessionId": sid, "prompt": [{"type": "text", "text": prompt}]}})
        return init, sid

    def updates(self, w, kind=None):
        out = [m["params"]["update"] for m in w.seen if m.get("method") == "session/update"]
        return [u for u in out if kind is None or u["sessionUpdate"] == kind]

    def test_identity_and_tools(self):
        w = self.wire("acp")
        init, sid = self.start(w, "tools 4")
        info = init["result"]["agentInfo"]
        self.assertEqual((info["name"], info["title"]), ("cmux-codex-acp", "Codex"))
        end = w.until(lambda m: m.get("id") == 3)
        self.assertEqual(end["result"]["stopReason"], "end_turn")
        self.assertIn("usage", end["result"])
        kinds = {u["sessionUpdate"] for u in self.updates(w)}
        for k in ("tool_call", "tool_call_update", "agent_message_chunk", "agent_thought_chunk", "usage_update",
                  "available_commands_update"):
            self.assertIn(k, kinds)

    def test_native_subagents(self):
        w = self.wire("acp")
        self.start(w, "subagents: 2 4")
        w.until(lambda m: m.get("id") == 3)
        spawned = self.updates(w, "subagent_spawned")
        self.assertEqual(len(spawned), 2)
        self.assertTrue(all(s.get("name") and s.get("task") for s in spawned), spawned)
        self.assertTrue(self.updates(w, "subagent_state_update"))

    def test_legacy_subagents(self):
        w = self.wire("acp", CODEX_EMU_SUBAGENT_STYLE="legacy")
        self.start(w, "subagents: 2 4")
        w.until(lambda m: m.get("id") == 3)
        self.assertFalse(self.updates(w, "subagent_spawned"))
        collab = [u for u in self.updates(w) if ((u.get("_meta") or {}).get("codex") or {}).get("collaboration")]
        self.assertTrue(any(u["_meta"]["codex"]["collaboration"]["tool"] == "spawnAgent" for u in collab), collab[:2])

    def test_question_ask(self):
        w = self.wire("acp")
        self.start(w, "ask question")
        asked = w.until(lambda m: m.get("method") == "session/request_permission")
        call = asked["params"]["toolCall"]
        self.assertTrue(call["title"].startswith("Question: "))
        self.assertEqual(asked["params"]["options"][0]["optionId"], "option-0")
        w.send({"id": asked["id"], "result": {"outcome": {"outcome": "selected", "optionId": "option-0"}}})
        self.assertEqual(w.until(lambda m: m.get("id") == 3)["result"]["stopReason"], "end_turn")

    def test_exec_ask_options_and_cancel(self):
        w = self.wire("acp")
        _, sid = self.start(w, "ask exec")
        asked = w.until(lambda m: m.get("method") == "session/request_permission")
        opts = {o["optionId"]: o["kind"] for o in asked["params"]["options"]}
        self.assertEqual(opts.get("accept"), "allow_once")
        self.assertEqual(opts.get("decline"), "reject_once")
        call = asked["params"]["toolCall"]
        self.assertEqual(call["kind"], "execute")  # the translator asks every command as `execute`
        self.assertIn("proposedExecpolicyAmendment", call["_meta"]["codexAppServer"])
        w.send({"method": "session/cancel", "params": {"sessionId": sid}})
        withdrawn = w.until(lambda m: m.get("method") == "$/cancel_request")
        self.assertEqual(withdrawn["params"]["requestId"], asked["id"])
        self.assertEqual(w.until(lambda m: m.get("id") == 3)["result"]["stopReason"], "cancelled")

    def test_goal(self):
        w = self.wire("acp")
        self.start(w, "goal: keep the list green")
        goals = []
        w.until(lambda m: m.get("method") == "session/update" and
                ((m["params"]["update"].get("_meta") or {}).get("goal") is not None) and not goals.append(m))
        self.assertEqual(goals[0]["params"]["update"]["_meta"]["goal"]["objective"], "keep the list green")

    def test_goal_request_mid_prompt(self):
        # acpmux's stop condition sends `_session/goal` right after the first prompt; it is
        # answered when the goal's own turns end.
        w = self.wire("acp")
        _, sid = self.start(w, "busy duration=60 round=10")
        w.until(lambda m: m.get("method") == "session/update")
        w.send({"id": 5, "method": "_session/goal", "params": {"sessionId": sid, "objective": "tools 2"}})
        self.assertEqual(w.until(lambda m: m.get("id") == 3)["result"]["stopReason"], "end_turn")
        self.assertEqual(w.until(lambda m: m.get("id") == 5).get("result"), {})
        goals = [u["_meta"]["goal"] for u in self.updates(w) if (u.get("_meta") or {}).get("goal")]
        self.assertEqual(goals[-1]["status"], "complete")
        self.assertTrue(self.updates(w, "tool_call"))

    def test_deny_and_stop_cancels(self):
        w = self.wire("acp")
        self.start(w, "ask exec")
        asked = w.until(lambda m: m.get("method") == "session/request_permission")
        names = {o["name"]: o["optionId"] for o in asked["params"]["options"]}
        w.send({"id": asked["id"], "result": {"outcome": {"outcome": "selected", "optionId": names["Deny and stop"]}}})
        self.assertEqual(w.until(lambda m: m.get("id") == 3)["result"]["stopReason"], "cancelled")

    def test_usage_limit_error(self):
        w = self.wire("acp")
        self.start(w, "usage-limit")
        end = w.until(lambda m: m.get("id") == 3)
        self.assertEqual(end["error"]["code"], -32603)
        self.assertIn("usage limit", end["error"]["message"])
        self.assertEqual(end["error"]["data"]["codexErrorInfo"], "usageLimitExceeded")

    def test_second_prompt_while_busy(self):
        w = self.wire("acp")
        _, sid = self.start(w, "until-cancel")
        w.until(lambda m: m.get("method") == "session/update" and m["params"]["update"]["sessionUpdate"] == "agent_message_chunk")
        w.send({"id": 4, "method": "session/prompt", "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "hi"}]}})
        self.assertIn("already running", w.until(lambda m: m.get("id") == 4)["error"]["message"])
        w.send({"method": "session/cancel", "params": {"sessionId": sid}})
        self.assertEqual(w.until(lambda m: m.get("id") == 3)["result"]["stopReason"], "cancelled")


class TerminalTest(Tmp):
    def hook_args(self, script, events=EVENTS):
        args = ["--enable", "hooks"]
        for e in events:
            args += ["-c", 'hooks.%s=[{hooks=[{type="command",command="%s",timeout=30}]}]' % (e, script)]
        return args

    def script(self, name, body):
        path = os.path.join(self.tmp, name)
        with open(path, "w") as f:
            f.write("#!/bin/sh\n" + body + "\n")
        os.chmod(path, 0o755)
        return path

    def run_codex(self, args, timeout=40, **env):
        r = subprocess.run([sys.executable, EMULATOR] + args, cwd=self.proj, env=clean_env(self.tmp, **env),
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
        return r

    def logged(self):
        path = os.path.join(self.tmp, "hooks.jsonl")
        with open(path) as f:
            return [json.loads(line) for line in f if line.strip()]

    def test_hooks_fire_like_codex(self):
        log = os.path.join(self.tmp, "hooks.jsonl")
        hook = self.script("hook.sh", 'cat >> "%s"; echo >> "%s"' % (log, log))
        notify = self.script("notify.sh", 'printf "%%s\\n" "$1" >> "%s/notify.jsonl"' % self.tmp)
        r = self.run_codex(["exec"] + self.hook_args(hook) + ["-c", 'notify=["%s"]' % notify, "tools 6"])
        self.assertEqual(r.returncode, 0, r.stderr)
        got = self.logged()
        names = [e["hook_event_name"] for e in got]
        self.assertEqual(names[:2], ["SessionStart", "UserPromptSubmit"])
        self.assertEqual(names[-2:], ["Stop", "SessionEnd"])
        self.assertIn("PreToolUse", names)
        self.assertIn("PostToolUse", names)
        bash = [e for e in got if e["hook_event_name"] == "PreToolUse" and e["tool_name"] == "Bash"]
        self.assertTrue(bash and isinstance(bash[0]["tool_input"]["command"], str))
        patch = [e for e in got if e["hook_event_name"] == "PreToolUse" and e["tool_name"] == "apply_patch"]
        self.assertTrue(patch and patch[0]["tool_input"]["command"].startswith("*** Begin Patch"))
        sid = {e["session_id"] for e in got}
        self.assertEqual(len(sid), 1)
        stop = got[names.index("Stop")]
        self.assertTrue(stop["last_assistant_message"])
        self.assertTrue(stop["transcript_path"].startswith(os.path.join(os.path.realpath(self.tmp), "emu-home", "sessions")))
        self.assertTrue(os.path.exists(stop["transcript_path"]))
        notes = os.path.join(self.tmp, "notify.jsonl")
        deadline = time.time() + 10  # notify runs detached, as in Codex
        while not (os.path.exists(notes) and os.path.getsize(notes)) and time.time() < deadline:
            time.sleep(0.1)
        with open(notes) as f:
            note = json.loads(f.readline())
        self.assertEqual(note["type"], "agent-turn-complete")
        self.assertEqual(note["thread-id"], stop["session_id"])

    def test_hooks_need_the_feature(self):
        log = os.path.join(self.tmp, "hooks.jsonl")
        hook = self.script("hook.sh", 'cat >> "%s"' % log)
        args = [a for a in self.hook_args(hook) if a not in ("--enable", "hooks")]
        self.assertEqual(self.run_codex(["exec"] + args + ["chat"]).returncode, 0)
        self.assertFalse(os.path.exists(log))

    def test_pre_tool_hook_denies(self):
        deny = self.script("deny.sh", "cat >/dev/null; printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":"
                                       "\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":"
                                       "\"blocked by the test\"}}'")
        r = self.run_codex(["exec", "--json"] + self.hook_args(deny, ["PreToolUse"]) + ["tools 4"])
        self.assertEqual(r.returncode, 0, r.stderr)
        events = [json.loads(line) for line in r.stdout.splitlines() if line.startswith("{")]
        cmds = [e["item"] for e in events if e.get("type") == "item.completed"
                and e["item"].get("type") == "command_execution"]
        self.assertTrue(cmds)
        self.assertTrue(all(c["status"] == "declined" for c in cmds), cmds)
        self.assertFalse([line for line in r.stdout.splitlines() if line.strip() and not line.startswith("{")])
        self.assertTrue(all("blocked by the test" in c["aggregated_output"] for c in cmds), cmds)

    def test_stop_hook_blocks_once(self):
        flag = os.path.join(self.tmp, "blocked")
        log = os.path.join(self.tmp, "hooks.jsonl")
        stop = self.script("stop.sh", 'cat >> "%s"; echo >> "%s"; [ -e "%s" ] && exit 0; touch "%s"; '
                                      "printf '%%s' '{\"decision\":\"block\",\"reason\":\"echo again\"}'"
                                      % (log, log, flag, flag))
        r = self.run_codex(["exec"] + self.hook_args(stop, ["Stop"]) + ["echo first"])
        self.assertEqual(r.returncode, 0, r.stderr)
        names = [e["hook_event_name"] for e in self.logged()]
        self.assertEqual(names.count("Stop"), 2)
        self.assertTrue(self.logged()[-1]["stop_hook_active"])

    def test_rollouts_only_in_an_emulator_home(self):
        self.assertEqual(self.run_codex(["exec", "chat"]).returncode, 0)
        rollouts = [os.path.join(d, f) for d, _, fs in os.walk(os.path.join(self.tmp, "emu-home")) for f in fs]
        self.assertEqual(len(rollouts), 1)
        with open(rollouts[0]) as f:
            kinds = [json.loads(line)["type"] for line in f]
        self.assertEqual(kinds[0], "session_meta")
        real = os.path.join(self.tmp, ".codex")  # HOME is the temp folder: this is "~/.codex"
        inside = os.path.join(real, "codex-home")
        os.makedirs(inside)
        for home in (real, inside):
            self.assertEqual(self.run_codex(["exec", "chat"], CODEX_HOME=home).returncode, 0)
        self.assertEqual(os.listdir(real), ["codex-home"])
        self.assertEqual(os.listdir(inside), [])

    def test_tty_title_working_line_and_ask(self):
        pid, fd = pty.fork()
        if pid == 0:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
            os.chdir(self.proj)
            env = clean_env(self.tmp, CODEX_EMU_SPEED="2", CODEX_EMU_FPS="10", TERM="xterm-256color")
            os.execve(sys.executable, [sys.executable, EMULATOR, "--approve-after", "1", "--exit", "ask exec"], env)
        out = b""
        deadline = time.time() + 40
        try:
            while time.time() < deadline:
                if not select.select([fd], [], [], 1)[0]:
                    continue
                try:
                    data = os.read(fd, 65536)
                except OSError:
                    break
                if not data:
                    break
                out += data
        finally:
            done, status = os.waitpid(pid, os.WNOHANG)
            if not done:  # still running at the deadline: fail, never hang the job
                os.kill(pid, 9)
                _, status = os.waitpid(pid, 0)
            os.close(fd)
        text = out.decode("utf-8", "replace")
        self.assertEqual(os.WEXITSTATUS(status), 0, text[-2000:])
        self.assertIn("esc to interrupt", text)
        self.assertIn("\x1b]0;Action Required", text)  # what cmux's codex manifest reads as blocked
        self.assertRegex(text, "\x1b\\]0;[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏] proj")
        self.assertIn("Press enter to confirm or esc to cancel", text)
        self.assertIn("You approved Codex to run this time", text)
        # The screen after the turn: the composer stays, the status line went with the turn.
        shown = render(text, 40, 120)
        self.assertTrue(any("Ask Codex to do anything" in row for row in shown), shown)
        self.assertFalse([row for row in shown if "esc to interrupt" in row], shown)
        self.assertTrue(any("You approved Codex to run this time" in row for row in shown), shown)


class ScenarioAndConfigTest(unittest.TestCase):
    def test_covers_every_file(self):
        files = set()
        for d, _, names in os.walk(TOOL):
            if "__pycache__" in d:
                continue
            for n in names:
                if not n.endswith((".md", ".pyc")):
                    files.add(os.path.relpath(os.path.join(d, n), ROOT))
        self.assertEqual(files, set(COVERS))
        self.assertEqual(os.readlink(os.path.join(ROOT, COVERS[1])), "../codex-emulator")

    def test_python39_source(self):
        # CI runs the runner's own python3, so this is what holds the tool to 3.9: the 3.9
        # grammar, and postponed annotations wherever there is a `def`.
        for rel in COVERS:
            path = os.path.join(ROOT, rel)
            if os.path.islink(path):
                continue
            with open(path) as f:
                text = f.read()
            if rel.endswith(".py") or text.startswith("#!/usr/bin/env python3"):
                ast.parse(text, rel, feature_version=(3, 9))
            if rel.endswith(".py") and "def " in text:
                self.assertIn("from __future__ import annotations", text, rel)

    def test_parse(self):
        name, params, rest = scenarios.parse("subagents: 3 12 depth=2", {})
        self.assertEqual(name, "subagents")
        self.assertEqual((str(params["count"]), str(params["duration"]), str(params["depth"])), ("3", "12", "2"))
        name, params, rest = scenarios.parse("look at the sidebar", {"scenario": "busy", "duration": "60"})
        self.assertEqual((name, str(params["duration"]), rest), ("busy", "60", "look at the sidebar"))
        self.assertEqual(scenarios.parse("limit", {})[0], "usage-limit")
        self.assertEqual(scenarios.parse("ask question", {})[1]["kind"], "question")
        self.assertEqual(scenarios.parse("", {})[0], "chat")

    def test_wrapper_overrides(self):
        # The shapes cmux's codex wrapper passes (codex_wrapper.rs): a command with quotes, a state table.
        config = hooks.apply_overrides({}, [
            'hooks.Stop=[{hooks=[{type="command",command="\'/A B/cmux\' hooks codex stop",timeout=600}]}]',
            'hooks.state={"/h/hooks.json:stop:0:0"={enabled=false}}',
            'notify=["/bin/echo", "x"]', "tools.update_plan.enabled=false", "plain=text with spaces",
        ])
        self.assertEqual(config["hooks"]["Stop"][0]["hooks"][0]["command"], "'/A B/cmux' hooks codex stop")
        self.assertEqual(config["hooks"]["Stop"][0]["hooks"][0]["timeout"], 600)
        self.assertIs(config["hooks"]["state"]["/h/hooks.json:stop:0:0"]["enabled"], False)
        self.assertEqual(config["notify"], ["/bin/echo", "x"])
        self.assertIs(hooks.get(config, "tools.update_plan.enabled"), False)
        self.assertEqual(config["plain"], "text with spaces")

    def test_hooks_json_state_disables(self):
        tmp = tempfile.mkdtemp()
        try:
            with open(os.path.join(tmp, "hooks.json"), "w") as f:
                json.dump({"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "true"}]}],
                                     "SessionStart": [{"hooks": [{"type": "command", "command": "true"}]}]}}, f)
            key = "%s:stop:0:0" % os.path.join(tmp, "hooks.json")
            config = hooks.apply_overrides({"features": {"hooks": True}}, ['hooks.state={"%s"={enabled=false}}' % key])
            events = sorted(h.event for h in hooks.load_hooks(config, tmp))
            self.assertEqual(events, ["SessionStart"])
        finally:
            shutil.rmtree(tmp)


class StressSetupTest(Tmp):
    def stress(self, *args):
        env = clean_env(self.tmp)
        return subprocess.run([sys.executable, STRESS] + list(args), env=env, capture_output=True, text=True,
                              timeout=60)

    def test_refuses_untagged_and_shared_homes(self):
        home = os.path.join(self.tmp, "acpmux-home")
        os.makedirs(home)
        for bundle in ("com.cmuxterm.app", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug."):
            r = self.stress("setup", "--bundle-id", bundle, "--acpmux-home", home, "--no-reload")
            self.assertNotEqual(r.returncode, 0, bundle)
        shared = os.path.join(self.tmp, ".acpmux")  # HOME is the temp folder: this is "~/.acpmux"
        os.makedirs(shared)
        r = self.stress("setup", "--bundle-id", "com.cmuxterm.app.debug.x", "--acpmux-home", shared, "--no-reload")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(os.listdir(shared), [])
        self.assertEqual(os.listdir(home), [])

    def test_bundle_id_is_one_path_component(self):
        codex = os.path.join(self.tmp, ".codex")  # HOME is the temp folder: this is "~/.codex"
        home = os.path.join(self.tmp, "acpmux-home")
        os.makedirs(home)
        for bundle in ("com.cmuxterm.app.debug./../../../.codex", "com.cmuxterm.app.debug.x/../y",
                       "com.cmuxterm.app.debug.x..y", "com.cmuxterm.app.debug.-x"):
            for cmd in (["terminal-line"], ["setup", "--acpmux-home", home, "--no-reload"]):
                r = self.stress(*cmd, "--bundle-id", bundle)
                self.assertNotEqual(r.returncode, 0, (cmd, bundle, r.stdout))
        r = self.stress("terminal-line", "--emulator-home", os.path.join(codex, "emu"))
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertFalse(os.path.exists(codex))
        self.assertEqual(os.listdir(home), [])

    def test_terminal_line_quotes_the_checkout(self):
        spec = importlib.util.spec_from_file_location("codex_emu_stress", STRESS)
        stress = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(stress)
        stress.BIN = os.path.join(self.tmp, 'a "b" $HOME `x` c', "bin")
        args = argparse.Namespace(scenario="busy", duration="5", seed="s")
        line = stress.terminal_line(args, os.path.join(self.tmp, "emu"))
        r = subprocess.run(["bash", "-c", 'codex() { printf "%s\\n" "$PATH"; }; ' + line],
                           env={"PATH": "/usr/bin:/bin", "CMUX_TUI_AGENT_SHIMS": "/shims"}, capture_output=True,
                           text=True, timeout=20)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip().split(":")[:2], ["/shims", stress.BIN])

    def test_setup_and_remove(self):
        home = os.path.join(self.tmp, "acpmux-home")
        os.makedirs(home)
        cfg = os.path.join(home, "config.json")
        with open(cfg, "w") as f:
            json.dump({"harnesses": {"mine": {"argv": ["x"]}}, "other": 1}, f)
        emu = os.path.join(self.tmp, "emu")
        r = self.stress("setup", "--bundle-id", "com.cmuxterm.app.debug.x", "--acpmux-home", home,
                        "--emulator-home", emu, "--no-reload")
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(cfg) as f:
            doc = json.load(f)
        entry = doc["harnesses"]["codex-emu"]
        self.assertEqual(entry["argv"], [EMULATOR, "app-server"])
        self.assertEqual(entry["env"]["CODEX_HOME"], os.path.join(emu, "com.cmuxterm.app.debug.x", "codex-home"))
        self.assertEqual(doc["harnesses"]["mine"], {"argv": ["x"]})
        self.assertEqual(doc["other"], 1)
        self.assertTrue(os.path.exists(cfg + ".before-codex-emu"))
        r = self.stress("remove", "--bundle-id", "com.cmuxterm.app.debug.x", "--acpmux-home", home, "--no-reload")
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(cfg) as f:
            self.assertEqual(json.load(f), {"harnesses": {"mine": {"argv": ["x"]}}, "other": 1})

    def test_chats_and_terminal_line(self):
        r = self.stress("chats", "2", "--bundle-id", "com.cmuxterm.app.debug.x", "--prompt", "busy duration=60")
        lines = r.stdout.strip().splitlines()
        self.assertEqual(len(lines), 2)
        self.assertIn("agents chat new --harness codex-emu --name emu-chat-01", lines[0])
        self.assertIn("busy duration=60 seed=emu-chat-01", lines[0])
        r = self.stress("terminal-line", "--bundle-id", "com.cmuxterm.app.debug.x", "--emulator-home",
                        os.path.join(self.tmp, "emu"), "--scenario", "busy", "--duration", "60")
        line = r.stdout.strip()
        self.assertIn("export CODEX_HOME=", line)
        self.assertIn("${CMUX_TUI_AGENT_SHIMS:+$CMUX_TUI_AGENT_SHIMS:}", line)
        self.assertTrue(line.endswith("codex --scenario busy --duration 60"), line)


if __name__ == "__main__":
    unittest.main()
