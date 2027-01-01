"""Threads, turns and the scenario context.

A scenario never speaks a wire format. It calls the context (`Ctx`), which records Codex's own
items (agentMessage, reasoning, commandExecution, fileChange, collabAgentToolCall, ...) and hands
each one to the server, which writes it as app-server JSON-RPC or as ACP. The item shapes are
Codex app-server v2's, so the app-server wire is a straight pass-through and the ACP wire is a
port of cmux-codex-acp's translation of them.
"""
from __future__ import annotations

import os
import time

from . import content
from .core import Answer, Cancelled, Rng, Sleep, uuid_like

CONTEXT_WINDOW = 272000
# The tokens a Codex thread holds before its first prompt: instructions, tools, AGENTS.md.
BASE_CONTEXT = 11800


def zero_usage():
    return {"totalTokens": 0, "inputTokens": 0, "cachedInputTokens": 0, "outputTokens": 0, "reasoningOutputTokens": 0}


def thread_id():
    """A globally unique Codex thread id (never seeded: two chats must never share one)."""
    return uuid_like(Rng(os.urandom(16).hex()))


class Thread:
    def __init__(self, tid, cwd, model, effort=None, parent=None, nickname=None, role=None, depth=0,
                 ephemeral=False):
        self.id = tid
        self.cwd = cwd
        self.model = model
        self.effort = effort
        self.parent = parent
        self.nickname = nickname
        self.role = role
        self.depth = depth
        self.ephemeral = ephemeral
        self.created = int(time.time())
        self.name = None
        self.preview = ""
        self.goal = None
        self.turn = None
        self.turns = []
        self.prompts = 0
        self.total = zero_usage()
        self.last = zero_usage()
        self.context = BASE_CONTEXT
        self.calls = 0
        self.rollout = None
        self.approval = "on-request"
        self.sandbox = {"type": "workspaceWrite", "writableRoots": [], "networkAccess": False,
                        "excludeTmpdirEnvVar": False, "excludeSlashTmp": False}
        self.permission_profile = None
        self.sub_status = None

    def usage(self):
        return {"total": dict(self.total), "last": dict(self.last), "modelContextWindow": CONTEXT_WINDOW}

    def summary(self, include_turns=False):
        t = {"id": self.id, "preview": self.preview, "modelProvider": "openai", "createdAt": self.created,
             "updatedAt": int(time.time()), "cwd": self.cwd, "cliVersion": VERSION, "name": self.name,
             "path": self.rollout.path if self.rollout else None, "status": {"type": "idle" if not self.turn else "active"},
             "source": "vscode" if not self.parent else {"subAgent": {"thread_spawn": {
                 "parent_thread_id": self.parent, "depth": self.depth, "agent_nickname": self.nickname}}}}
        if self.parent:
            t["parentThreadId"] = self.parent
            t["agentNickname"] = self.nickname
            t["agentRole"] = self.role
        t["turns"] = [dict(x) for x in self.turns] if include_turns else []
        if include_turns and self.turn is not None:
            # The running turn too: acpmux steers or cancels the last `inProgress` turn it reads.
            t["turns"].append({"id": self.turn.id, "status": "inProgress", "items": [], "error": None,
                               "durationMs": None})
        return t


VERSION = "0.170.0"


class Turn:
    def __init__(self, thread, tid, prompt, params, rng, speed, kind="prompt"):
        self.thread = thread
        self.id = tid
        self.prompt = prompt
        self.params = params
        self.rng = rng
        self.speed = speed
        self.kind = kind
        self.started = time.monotonic()
        self.started_wall = time.time()
        self.open = {}
        self.children = []
        self.steers = []
        self.task = None
        self.last_message = ""
        self.failure = None
        self.status = "inProgress"
        self.client_id = None
        self.answers = {}


def stop_on_cancel(decision):
    """`cancel` ("Deny and stop", Esc on the approval) denies the tool and ends the turn, which
    Codex then reports as interrupted."""
    if decision == "cancel":
        raise Cancelled()


class Ctx:
    """What a scenario sees: one thread of one turn (the session's, or a subagent's)."""

    def __init__(self, server, turn, thread, rng):
        self.server = server
        self.turn = turn
        self.thread = thread
        self.rng = rng
        self.p = turn.params
        self.n = 0

    # -- parameters --------------------------------------------------------------------------
    def num(self, key, default):
        v = self.p.get(key)
        if v is None or v == "":
            return default
        try:
            return float(v) if isinstance(default, float) else int(float(v))
        except (TypeError, ValueError):
            return default

    def word(self, key, default):
        v = self.p.get(key)
        return default if v in (None, "") else str(v)

    def elapsed(self):
        """Seconds of scenario time since the turn began (speed scales it with the sleeps)."""
        return (time.monotonic() - self.turn.started) * self.turn.speed

    def chunk(self):
        return max(1, self.num("chunk", 48))

    def delay(self):
        return self.num("delay", 40) / 1000.0

    def child(self, thread):
        return Ctx(self.server, self.turn, thread, self.rng.fork(thread.id))

    def item_id(self, prefix):
        self.n += 1
        return "%s_%s" % (prefix, self.rng.hex(24))

    # -- items -------------------------------------------------------------------------------
    def started(self, item):
        self.turn.open[item["id"]] = (self.thread, item)
        self.server.item_started(self.turn, self.thread, item)

    def completed(self, item):
        self.turn.open.pop(item["id"], None)
        self.server.item_completed(self.turn, self.thread, item)

    def think(self, parts=1, stream=True):
        """A reasoning item: its summary parts streamed as Codex streams them."""
        item = {"type": "reasoning", "id": self.item_id("rs"), "summary": [], "content": []}
        self.started(item)
        for k in range(parts):
            text = content.reasoning(self.rng)
            if k:
                self.server.delta(self.turn, self.thread, "summaryPartAdded", item["id"], "", {"summaryIndex": k})
            if stream:
                for piece in pieces(text, self.chunk()):
                    self.server.delta(self.turn, self.thread, "reasoning", item["id"], piece, {"summaryIndex": k})
                    yield Sleep(self.delay())
            else:
                self.server.delta(self.turn, self.thread, "reasoning", item["id"], text, {"summaryIndex": k})
            item["summary"].append(text)
        self.completed(item)
        self.spend(len("".join(item["summary"])), reasoning=True)

    def say(self, text, final=False, stream=True, chunk=None, delay=None):
        """An agentMessage: `commentary` between tool calls, `final_answer` at the end."""
        item = {"type": "agentMessage", "id": self.item_id("msg"), "text": "",
                "phase": "final_answer" if final else "commentary"}
        self.started(item)
        size = chunk or self.chunk()
        wait = self.delay() if delay is None else delay
        if stream:
            for piece in pieces(text, size):
                self.server.delta(self.turn, self.thread, "agentMessage", item["id"], piece, {})
                if wait:
                    yield Sleep(wait)
        else:
            self.server.delta(self.turn, self.thread, "agentMessage", item["id"], text, {})
        item["text"] = text
        self.completed(item)
        if self.thread is self.turn.thread:
            self.turn.last_message = text
        self.spend(len(text))

    def run(self, cmd=None, output=None, exit_code=0, actions=None, line_delay=None, ask=False, reason=None):
        """A commandExecution: started, its output streamed line by line, completed."""
        if cmd is None:
            cmd, actions, output, exit_code = content.command(self.rng, self.thread.cwd)
        shell = "/bin/zsh -lc %s" % shlex_quote(cmd)
        item = {"type": "commandExecution", "id": self.item_id("call"), "command": shell, "cwd": self.thread.cwd,
                "processId": str(self.rng.randint(10000, 99999)), "source": "agent", "status": "inProgress",
                "commandActions": actions or [{"type": "unknown", "command": cmd}], "aggregatedOutput": None,
                "exitCode": None, "durationMs": None}
        self.started(item)
        t0 = time.monotonic()
        denied = yield from self.server.pre_tool(self, item)
        if denied:
            item.update(status="declined", aggregatedOutput=denied, exitCode=None, durationMs=0)
            self.completed(item)
            return "decline"
        if ask:
            decision = yield from self.approve("commandExecution", item, reason or "Run %s outside the sandbox" % cmd.split()[0])
            if decision not in ("accept", "acceptForSession"):
                item.update(status="declined", aggregatedOutput="", exitCode=None, durationMs=0)
                self.completed(item)
                stop_on_cancel(decision)
                return decision
        out = []
        wait = self.num("line_delay", 30) / 1000.0 if line_delay is None else line_delay
        for line in (output or "").splitlines(True):
            out.append(line)
            self.server.delta(self.turn, self.thread, "commandExecution", item["id"], line, {})
            if wait:
                yield Sleep(wait)
        item.update(status="completed" if exit_code == 0 else "failed", aggregatedOutput="".join(out),
                    exitCode=exit_code, durationMs=int((time.monotonic() - t0) * 1000) + self.rng.randint(40, 900))
        self.completed(item)
        yield from self.server.post_tool(self, item)
        self.spend(0, tool_chars=len(item["aggregatedOutput"]))
        return "accept"

    def edit(self, files=1, ask=False):
        """An apply_patch: a fileChange item with unified diffs. Nothing on disk changes."""
        changes = content.changes(self.rng, self.thread.cwd, files)
        item = {"type": "fileChange", "id": self.item_id("call"), "changes": changes, "status": "inProgress"}
        self.started(item)
        denied = yield from self.server.pre_tool(self, item)
        if denied:
            item["status"] = "declined"
            self.completed(item)
            return "decline"
        if ask:
            decision = yield from self.approve("fileChange", item, "Edit %d file%s" % (files, "" if files == 1 else "s"))
            if decision not in ("accept", "acceptForSession"):
                item["status"] = "declined"
                self.completed(item)
                stop_on_cancel(decision)
                return decision
        yield Sleep(self.num("patch_delay", 250) / 1000.0)
        item["status"] = "completed"
        self.completed(item)
        yield from self.server.post_tool(self, item)
        self.spend(sum(len(c["diff"]) for c in changes))
        return "accept"

    def tool(self, kind):
        """One quick tool of another kind: a web search or an MCP call."""
        if kind == "web":
            q = "%s %s" % (self.rng.choice(content.AREAS).lower(), self.rng.choice(["list diffing", "scroll anchor", "UICollectionView diffable"]))
            item = {"type": "webSearch", "id": self.item_id("ws"), "query": q, "action": {"type": "search", "query": q}}
        else:
            item = {"type": "mcpToolCall", "id": self.item_id("call"), "server": "cmux", "tool": "cmux_exec",
                    "status": "inProgress", "arguments": {"script": "return (await cmux.workspace_list()).items.length"},
                    "result": None, "error": None, "durationMs": None}
        self.started(item)
        denied = (yield from self.server.pre_tool(self, item)) if kind != "web" else None
        if denied:
            item.update(status="failed", error={"message": denied})
            self.completed(item)
            return
        yield Sleep(self.num("tool_delay", 300) / 1000.0)
        if kind != "web":
            item.update(status="completed", durationMs=self.rng.randint(20, 400),
                        result={"content": [{"type": "text", "text": str(self.rng.randint(40, 520))}], "structuredContent": None})
        self.completed(item)
        if kind != "web":
            yield from self.server.post_tool(self, item)
        self.spend(80)

    def approve(self, kind, item, reason):
        """Ask the client for an approval; returns accept, acceptForSession, decline or cancel."""
        if self.thread.approval == "never":
            return "accept"  # full access: Codex runs it without asking
        rid = self.server.request_approval(self.turn, self.thread, kind, item, reason)
        decision = yield Answer(rid)
        return decision or "decline"

    def plan(self, steps, done, explanation=None):
        """turn/plan/updated: steps before `done` completed, the one at `done` in progress."""
        if not getattr(self.server, "plan_tool", True):
            return  # `tools.update_plan.enabled=false`: Codex has no plan tool to call
        plan = [{"step": s, "status": "completed" if i < done else ("inProgress" if i == done else "pending")}
                for i, s in enumerate(steps)]
        self.server.plan(self.turn, self.thread, plan, explanation)

    def compact(self):
        item = {"type": "contextCompaction", "id": self.item_id("cc")}
        self.started(item)
        self.completed(item)
        self.thread.context = BASE_CONTEXT + self.thread.context // 12

    def spend(self, out_chars, reasoning=False, tool_chars=0):
        """One model call's tokens: the context read (mostly cached) and the text written."""
        t = self.thread
        out = max(6, out_chars // 4)
        inp = t.context
        cached = int(inp * 0.92) if t.calls else int(inp * 0.4)
        last = {"totalTokens": inp + out, "inputTokens": inp, "cachedInputTokens": cached,
                "outputTokens": out, "reasoningOutputTokens": out if reasoning else out // 5}
        t.calls += 1
        for k, v in last.items():
            t.total[k] += v
        t.last = last
        t.context += out + tool_chars // 4
        self.server.usage(self.turn, t)
        if t.context > CONTEXT_WINDOW * 0.86:
            self.compact()

    # -- subagents ---------------------------------------------------------------------------
    def spawn(self, nickname, task, role="worker"):
        """spawn_agent: a child thread under this one, announced as Codex announces it."""
        child = Thread(thread_id(), self.thread.cwd, self.thread.model, self.thread.effort, parent=self.thread.id,
                       nickname=nickname, role=role, depth=self.thread.depth + 1)
        child.sub_status = "running"
        child.approval, child.sandbox = self.thread.approval, dict(self.thread.sandbox)
        # As Codex: the call starts with no receiver, the child thread starts, the call completes naming it.
        call = {"type": "collabAgentToolCall", "id": self.item_id("call"), "tool": "spawnAgent", "status": "inProgress",
                "senderThreadId": self.thread.id, "receiverThreadIds": [], "prompt": task,
                "model": child.model, "reasoningEffort": child.effort, "agentsStates": {}}
        self.started(call)
        self.server.child_started(self.turn, self.thread, child, task)
        call = dict(call, status="completed", receiverThreadIds=[child.id],
                    agentsStates={child.id: {"status": "running", "message": None}})
        self.completed(call)
        self.turn.children.append(child)
        return child

    def end_child(self, child, status, message=None):
        """The child's last turn ended: `completed`, `errored` or `interrupted`."""
        if child.sub_status != "running":
            return
        child.sub_status = status
        self.server.child_ended(self.turn, child, status, message)

    def wait_call(self, children, done):
        """The parent's `wait` for its agents, with each one's state."""
        states = {c.id: {"status": c.sub_status if c.sub_status != "running" else "running", "message": None} for c in children}
        call = {"type": "collabAgentToolCall", "id": self.item_id("call"), "tool": "wait",
                "status": "completed" if done else "inProgress", "senderThreadId": self.thread.id,
                "receiverThreadIds": [c.id for c in children], "prompt": None, "model": None,
                "reasoningEffort": None, "agentsStates": states}
        return call

    def steered(self):
        """Input a person steered into the running turn: Codex reads it at its next step."""
        while self.turn.steers and self.thread is self.turn.thread:
            text = self.turn.steers.pop(0)
            yield from self.say("Noted: %s. I'll fold that into the next step. " % text.strip()[:200])


def pieces(text, size):
    for i in range(0, len(text), size):
        yield text[i:i + size]


def shell_script(command):
    """The script a shell wrapper runs (`/bin/zsh -lc 'cat a'` is `cat a`), as cmux-codex-acp reads it."""
    for shell in ("/bin/zsh", "/bin/bash", "/bin/sh", "zsh", "bash", "sh", "/usr/bin/env bash"):
        for flag in (" -lc ", " -c "):
            if command.startswith(shell + flag):
                rest = command[len(shell + flag):].strip()
                if len(rest) >= 2 and rest[0] == rest[-1] == "'":
                    return rest[1:-1].replace("'\\''", "'").replace("'\"'\"'", "'")
                if len(rest) >= 2 and rest[0] == rest[-1] == '"':
                    return rest[1:-1].replace('\\"', '"')
                return rest
    return command


def shlex_quote(s):
    if s and all(c.isalnum() or c in "@%+=:,./-_" for c in s):
        return s
    return "'" + s.replace("'", "'\\''") + "'"
