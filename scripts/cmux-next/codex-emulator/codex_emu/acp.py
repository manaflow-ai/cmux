"""ACP straight from the emulator: what acpmux sees from a Codex chat, with no app-server between.

The updates are what cmux-codex-acp (the translator acpmux bridges `codex app-server` with) makes
of the same Codex items, ported from its `items.rs`, `server.rs` and `requests.rs`: tool calls from
`tool_fields` (a `tool_call` at start, a `tool_call_update` at the end, a `tool_call` for an end
nobody saw start), chunks with their `messageId`, `terminal_output_delta`, plans, `usage_update`,
`_meta.goal`, native subagent sessions, and approvals as `session/request_permission` with Codex's
decisions as options. With `CODEX_EMU_SUBAGENT_STYLE=legacy` (or `--subagent-style legacy`) subagents come as
codex-acp's older `_meta.codex.collaboration` calls and `_meta.codex.subagent` activity instead.
"""
from __future__ import annotations

import json
import os
import time

from . import content
from .core import LineIO, log
from .engine import MODELS, Engine, user_agent
from .turns import VERSION, shell_script

OUTPUT_TAIL = 16 * 1024
INTERNAL = -32603
INVALID_PARAMS = -32602
STEER_NO_TURN = "steer: no turn is running"
ADAPTER_VERSION = "0.1.0"

# (id, name, description, approval policy) in the translator's picker order.
MODES = [("ask", "Ask", "Asks before every command and every edit", "untrusted"),
         ("read-only", "Read Only", "Reads files; asks before any edit or command that needs more", "on-request"),
         ("agent", "Agent", "Edits and runs commands in the workspace; asks to go outside it", "on-request"),
         ("agent-full-access", "Agent (full access)", "Edits and runs anything without asking", "never")]
APPROVAL = dict((m[0], m[3]) for m in MODES)
BUILTINS = [("plan", "Turn plan mode on.", None), ("mcp", "List configured Model Context Protocol (MCP) tools.", None),
            ("skills", "List available skills.", None), ("status", "Display session configuration and token usage.", None),
            ("review", "Review uncommitted changes, or review with custom instructions.", "optional review instructions"),
            ("review-branch", "Review changes relative to a base branch.", "branch name"),
            ("review-commit", "Review a specific commit.", "commit sha"),
            ("compact", "Summarize conversation to avoid hitting the context limit.", None),
            ("goal", "Set a goal to keep pursuing.", "[<objective>|clear|pause|resume]"),
            ("rename", "Rename the current session.", "new name"),
            ("logout", "Sign out of Codex. This option is available when you are logged in via ChatGPT.", None)]
SUB_STATE = {"completed": "completed", "interrupted": "cancelled", "errored": "failed", "shutdown": "failed",
             "notFound": "failed"}


def text(t):
    return {"type": "content", "content": {"type": "text", "text": t}}


def file_name(p):
    return os.path.basename(p) or p


def item_status(item):
    s = item.get("status")
    if s == "completed":
        return "completed"
    if s in ("failed", "declined", "interrupted"):
        return "failed"
    return "in_progress"


def command_kind_title(item, script):
    actions = item.get("commandActions") or []
    first = (script.splitlines() or [""])[0][:160]
    if len(actions) == 1:
        a = actions[0]
        if a.get("type") == "read":
            return "read", "Read %s" % (a.get("name") or first)
        if a.get("type") == "search":
            return "search", ("Search %s" % a["query"]) if a.get("query") else first
        if a.get("type") == "listFiles":
            return "search", "List %s" % (a.get("path") or ".")
    return "execute", first


def file_diffs(item):
    """The diff blocks of a fileChange. Real Codex edits files that exist, so each change shows as
    the before and after of its hunks (the translator reads the file; the emulator's files are
    never on disk, so it takes both sides from the hunk)."""
    out = []
    for c in item.get("changes") or []:
        kind = (c.get("kind") or {}).get("type", "update")
        diff = c.get("diff") or ""
        lines = diff.splitlines()
        if kind == "add":
            new = "".join(line[1:] + "\n" for line in lines if line.startswith("+"))
            out.append({"type": "diff", "path": c["path"], "oldText": None, "newText": new})
            continue
        old = "".join(line[1:] + "\n" for line in lines if line[:1] in (" ", "-"))
        new = "".join(line[1:] + "\n" for line in lines if line[:1] in (" ", "+"))
        target = (c.get("kind") or {}).get("move_path") or c["path"]
        out.append({"type": "diff", "path": target, "oldText": old, "newText": "" if kind == "delete" else new})
    return out


def collab_title(item):
    n = len(item.get("receiverThreadIds") or [])
    t = item.get("tool")
    named = {"spawnAgent": "Start agent", "wait": "Wait for agents", "sendInput": "Message agent",
             "sendMessage": "Message agent", "followupTask": "Message agent", "resumeAgent": "Resume agent",
             "interruptAgent": "Interrupt agent", "closeAgent": "Close agent", "listAgents": "List agents"}
    if t in named:
        return named[t]
    return "Agents (%d)" % n if n else "Agents"


def tool_fields(item, done, diffs=None):
    """cmux-codex-acp's `tool_fields`: an item as the fields of a tool_call or of its update."""
    t = item.get("type")
    f = {"toolCallId": item["id"], "status": item_status(item) if done else "in_progress"}
    if t == "commandExecution":
        command = item.get("command") or ""
        script = shell_script(command)
        kind, title = command_kind_title(item, script)
        f.update(kind=kind, title=title, rawInput={"command": script, "cwd": item.get("cwd"), "commandLine": command})
        paths = [{"path": a["path"]} for a in item.get("commandActions") or [] if a.get("path")]
        if paths:
            f["locations"] = paths
        if done:
            f["content"] = [text(item.get("aggregatedOutput") or "")]
            f["rawOutput"] = {"exit_code": item.get("exitCode"), "duration_ms": item.get("durationMs"),
                              "status": item.get("status")}
    elif t == "fileChange":
        changes = item.get("changes") or []
        if len(changes) == 1:
            verb = {"add": "Write", "delete": "Delete"}.get((changes[0].get("kind") or {}).get("type"), "Edit")
            title = "%s %s" % (verb, file_name(changes[0].get("path", "")))
        else:
            title = "Edit %d files" % len(changes)
        f.update(kind="edit", title=title, locations=[{"path": c["path"]} for c in changes])
        if diffs is not None:
            f["content"] = list(diffs)
        f["rawInput"] = {"changes": changes}
    elif t == "mcpToolCall":
        f.update(kind="read" if item.get("readOnlyHint") is True else "other",
                 title="%s: %s" % (item.get("server") or "mcp", item.get("tool") or "tool"),
                 rawInput=item.get("arguments"))
        if done:
            blocks = ((item.get("result") or {}).get("content") or [])
            f["content"] = [text(b.get("text", "")) for b in blocks]
            if (item.get("error") or {}).get("message"):
                f["content"].append(text(item["error"]["message"]))
            f["rawOutput"] = item.get("result")
    elif t == "webSearch":
        q = item.get("query") or ""
        f.update(kind="fetch", title=("Search %s" % q) if q else "Web search", rawInput={"query": q, "action": item.get("action")})
        if done:
            f["status"] = "completed"
    elif t == "collabAgentToolCall":
        f.update(kind="think", title=collab_title(item), rawInput=dict((k, item.get(k)) for k in (
            "tool", "prompt", "model", "reasoningEffort", "receiverThreadIds", "agentsStates")))
    else:
        return None
    f["_meta"] = {"codexAppServer": {"itemType": t}}
    return f


def modes_value(current):
    return {"currentModeId": current, "availableModes": [{"id": i, "name": n, "description": d} for i, n, d, _ in MODES]}


def effort_name(e):
    return {"xhigh": "Extra High", "default": "Default"}.get(e, e[:1].upper() + e[1:])


def config_options(model, effort, mode, collab):
    models = []
    for m in MODELS:
        o = {"value": m["id"], "name": m["displayName"], "description": m["description"]}
        if m.get("inputModalities"):
            o["_meta"] = {"inputModalities": m["inputModalities"]}
        models.append(o)
    efforts = [{"value": "default", "name": "Default", "description": "The model's own level"}]
    for m in MODELS:
        if m["id"] == model:
            efforts += [{"value": e["reasoningEffort"], "name": effort_name(e["reasoningEffort"]), "description": e["description"]}
                        for e in m["supportedReasoningEfforts"]]
    return [
        {"id": "model", "name": "Model", "type": "select", "category": "model", "currentValue": model, "options": models},
        {"id": "reasoning_effort", "name": "Reasoning effort", "type": "select", "category": "thought_level",
         "currentValue": effort, "options": efforts},
        {"id": "mode", "name": "Approval mode", "type": "select", "category": "mode", "currentValue": mode,
         "options": [{"value": i, "name": n, "description": d} for i, n, d, _ in MODES]},
        {"id": "collaboration_mode", "name": "Collaboration mode", "description": "How Codex collaborates for subsequent turns",
         "category": "collaboration_mode", "type": "select", "currentValue": collab,
         "options": [{"value": "default", "name": "Default"},
                     {"value": "plan", "name": "Plan", "description": "Plan before making changes"}]},
    ]


def command_list():
    cmds = []
    for name, desc, hint in BUILTINS:
        c = {"name": name, "description": desc, "input": {"hint": hint} if hint else None}
        if name == "plan":
            c["_meta"] = {"commandAction": {"kind": "setConfigOption", "configId": "collaboration_mode", "value": "plan",
                                            "resetValue": "default", "presentation": "state"}}
        cmds.append(c)
    return cmds


def policy_prefix(command):
    """The command prefix Codex proposes to always allow (`acceptWithExecpolicyAmendment`)."""
    words = shell_script(command).split()
    return words[:2] if words else None


class Session:
    """What the translator keeps per ACP session (thread): mode, streamed ids, started tool calls."""

    def __init__(self):
        self.mode = "agent"
        self.effort = "default"
        self.collab = "default"
        self.streamed = set()
        self.output = {}
        self.tools = {}
        self.titled = False
        self.goal_rid = None
        self.sub_state = None
        self.prompt_rid = None
        self.usage_at_start = None
        self.fallback = None


class Acp(Engine):
    def __init__(self, loop, opts):
        Engine.__init__(self, loop, opts)
        self.io = LineIO(loop, self.on_line, loop.stop)
        style = str(opts.get("subagents_style") or os.environ.get("CODEX_EMU_SUBAGENT_STYLE", "native")).lower()
        self.legacy = style == "legacy"
        self.next_id = 0
        self.asked = {}
        self.sessions = {}

    # -- the wire ----------------------------------------------------------------------------
    def send(self, obj):
        obj["jsonrpc"] = "2.0"
        self.io.write(json.dumps(obj, separators=(",", ":")) + "\n")

    def update(self, sid, upd):
        self.send({"method": "session/update", "params": {"sessionId": sid, "update": upd}})

    def reply(self, rid, result):
        self.send({"id": rid, "result": result})

    def fail(self, rid, code, message, data=None):
        e = {"code": code, "message": message}
        if data is not None:
            e["data"] = data
        self.send({"id": rid, "error": e})

    def s(self, thread):
        s = self.sessions.get(thread.id)
        if s is None:
            s = self.sessions[thread.id] = Session()
            parent = self.sessions.get(thread.parent) if thread.parent else None
            if parent is not None:
                s.mode, s.effort = parent.mode, parent.effort
        return s

    def on_line(self, line):
        try:
            msg = json.loads(line)
        except ValueError:
            return
        if not isinstance(msg, dict):
            return
        method, rid = msg.get("method"), msg.get("id")
        if method is None:
            try:
                if isinstance(rid, (str, int)) and rid in self.asked:
                    self.answered(rid, msg)
            except Exception as e:  # a malformed answer never ends the agent
                log("response %r failed: %r" % (rid, e))
            return
        params = msg.get("params") or {}
        try:
            if rid is None:
                return self.notification(method, params)
            self.request(method, rid, params)
        except Exception as e:  # one bad request never ends the agent
            log("request %s failed: %r" % (method, e))
            if rid is not None:
                self.fail(rid, INTERNAL, "codex-emulator: %s" % e)

    def answered(self, rid, msg):
        turn, decisions, on_cancel = self.asked.pop(rid)
        outcome = (msg.get("result") or {}).get("outcome") or {}
        if outcome.get("outcome") == "selected" and outcome.get("optionId") in decisions:
            decision = decisions[outcome["optionId"]]
        else:
            decision = on_cancel
        if turn.task:
            turn.task.answer(decision, rid)

    def notification(self, method, p):
        if method == "session/cancel":
            t = self.threads.get(p.get("sessionId"))
            if t is not None:
                self.cancel(t)

    def cancel(self, thread):
        """A cancel withdraws the session's open asks (answered as cancelled), then stops the turn."""
        for rid, (turn, _, on_cancel) in list(self.asked.items()):
            if turn.thread is thread:
                self.asked.pop(rid)
                self.send({"method": "$/cancel_request", "params": {"requestId": rid}})
        Engine.cancel(self, thread)

    # -- requests ----------------------------------------------------------------------------
    def request(self, method, rid, p):
        sid = p.get("sessionId")
        if method == "initialize":
            return self.reply(rid, {
                "protocolVersion": 1,
                "agentCapabilities": {"loadSession": True,
                                      "promptCapabilities": {"image": True, "audio": False, "embeddedContext": True},
                                      "mcpCapabilities": {"http": True, "sse": False},
                                      "sessionCapabilities": {"fork": {}, "resume": {}, "list": {}, "close": {}}},
                "agentInfo": {"name": "cmux-codex-acp", "title": "Codex", "version": ADAPTER_VERSION},
                "authMethods": [],
                "_meta": {"steering": {"supported": True},
                          "codexAppServer": {"userAgent": user_agent(), "testedVersion": VERSION},
                          "codexEmulator": {"wire": "acp", "seed": self.seed,
                                            "subagents": "legacy" if self.legacy else "native"}}})
        if method == "authenticate":
            return self.reply(rid, {})
        if method in ("session/new", "session/load", "session/resume", "session/fork"):
            return self.session(method, rid, p)
        if method == "session/list":
            rows = [{"sessionId": t.id, "cwd": t.cwd, "title": t.name or content.title_for(t.preview),
                     "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
                    for t in self.threads.values() if not t.parent and not t.ephemeral]
            return self.reply(rid, {"sessions": rows, "nextCursor": None})
        if method == "session/close":
            if not sid:
                return self.fail(rid, INVALID_PARAMS, "sessionId is required")
            t = self.threads.get(sid)
            if t is not None:
                self.cancel(t)
            return self.reply(rid, {})
        if method == "session/set_mode":
            t = self.thread_for(sid)
            self.set_mode(t, p.get("modeId") or "agent")
            self.reply(rid, {})
            self.update(t.id, {"sessionUpdate": "current_mode_update", "currentModeId": self.s(t).mode})
            return self.update(t.id, {"sessionUpdate": "config_option_update", "configOptions": self.options(t)})
        if method == "session/set_model":
            t = self.thread_for(sid)
            t.model = p.get("modelId") or t.model
            self.reply(rid, {})
            return self.update(t.id, {"sessionUpdate": "config_option_update", "configOptions": self.options(t)})
        if method == "session/set_config_option":
            t = self.thread_for(sid)
            key, value = p.get("configId"), p.get("value")
            if key == "model":
                t.model = value
            elif key == "reasoning_effort":
                self.s(t).effort = value
                t.effort = None if value == "default" else value
            elif key == "mode":
                self.set_mode(t, value)
            elif key == "collaboration_mode":
                self.s(t).collab = value
            else:
                return self.fail(rid, INVALID_PARAMS, "unknown config option %s" % key)
            return self.reply(rid, {"configOptions": self.options(t)})
        if method == "session/prompt":
            return self.prompt(rid, p)
        if method == "_session/goal":
            return self.goal_control(rid, p)
        return self.fail(rid, -32601, "Method not found: %s" % method)

    def set_mode(self, t, mode):
        if mode in APPROVAL:
            self.s(t).mode = mode
            t.approval = APPROVAL[mode]

    def options(self, t):
        s = self.s(t)
        return config_options(t.model, s.effort, s.mode, s.collab)

    def session(self, method, rid, p):
        cwd = p.get("cwd")
        if method == "session/new":
            t = self.new_thread(cwd)
        elif method == "session/fork":
            base = self.thread_for(p.get("sessionId"), cwd)
            t = self.new_thread(cwd or base.cwd, base.model)
            t.total, t.context = dict(base.total), base.context
        else:
            t = self.thread_for(p.get("sessionId"), cwd)
            if cwd:
                t.cwd = cwd
        s = self.s(t)
        t.approval = APPROVAL[s.mode]
        result = {"sessionId": t.id, "modes": modes_value(s.mode),
                  "models": {"currentModelId": t.model, "availableModels": [
                      {"modelId": x["id"], "name": x["displayName"], "description": x["description"]} for x in MODELS]},
                  "configOptions": self.options(t)}
        if method == "session/new":
            result["_meta"] = {"codexAppServer": {"threadPath": t.rollout.path if t.rollout else None,
                                                  "cliVersion": VERSION, "model": t.model}}
        self.reply(rid, result)
        self.update(t.id, {"sessionUpdate": "available_commands_update", "availableCommands": command_list()})
        if t.goal:
            self.goal_changed(t)

    def prompt(self, rid, p):
        sid = p.get("sessionId")
        t = self.threads.get(sid)
        if t is None:
            return self.fail(rid, INVALID_PARAMS, "unknown session %s" % sid)
        blocks = [b for b in p.get("prompt") or [] if isinstance(b, dict)]
        words = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text").strip()
        if (p.get("_meta") or {}).get("steer") is True:
            if t.turn is None:
                return self.fail(rid, INTERNAL, STEER_NO_TURN)
            self.steer(t, words)
            return self.reply(rid, {"stopReason": "steered"})
        if t.turn is not None:
            # A goal turn Codex started by itself takes the prompt as a steer, as the translator does.
            if t.turn.client_id is None and t.goal and t.goal.get("status") == "active":
                self.steer(t, words)
                return self.reply(rid, {"stopReason": "steered"})
            return self.fail(rid, INTERNAL, "a turn is already running in this session")
        s = self.s(t)
        if words.startswith("/goal"):
            return self.goal_command(rid, t, words[5:].strip())
        if words == "/compact":
            turn = self.begin(t, "compact", kind="command", scenario="compact")
            turn.client_id = rid
            s.usage_at_start = t.usage()
            return
        if not s.titled and words:
            s.fallback = " ".join(words.split())
        s.usage_at_start = t.usage()
        turn = self.begin(t, words)
        turn.client_id = rid

    def goal_command(self, rid, t, rest):
        lower = rest.lower()
        if not rest:
            self.update(t.id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text",
                               "text": "Command \"/goal\" requires [<objective>|clear|pause|resume]."}})
            return self.reply(rid, {"stopReason": "end_turn"})
        if lower in ("pause", "clear"):
            if t.goal is None:
                self.update(t.id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "No goal is set."}})
            else:
                self.set_goal(t, None if lower == "clear" else {"status": "paused"})
            return self.reply(rid, {"stopReason": "end_turn"})
        if lower == "resume" and not t.goal:
            self.update(t.id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "No goal is set."}})
            return self.reply(rid, {"stopReason": "end_turn"})
        self.set_goal(t, {"status": "active"} if lower == "resume" else {"objective": rest, "status": "active"})
        self.s(t).usage_at_start = t.usage()
        turn = self.begin(t, t.goal["objective"], kind="goal")
        turn.client_id = rid

    def goal_control(self, rid, p):
        """acpmux's stop-condition goal: answered once the goal's turns end."""
        t = self.thread_for(p.get("sessionId"))
        action = p.get("action") or "set"
        if action == "clear":
            self.set_goal(t, None)
            return self.reply(rid, {})
        if action == "pause":
            self.set_goal(t, {"status": "paused"})
            return self.reply(rid, {})
        objective = p.get("objective") or (t.goal or {}).get("objective") or "Keep going"
        self.set_goal(t, {"objective": objective, "status": "active"})
        self.s(t).goal_rid = rid
        if t.turn is None:
            self.begin(t, objective, kind="goal")

    # -- engine output -----------------------------------------------------------------------
    def turn_started(self, turn):
        s = self.s(turn.thread)
        s.streamed.clear()
        s.output.clear()
        s.tools.clear()

    def turn_completed(self, turn):
        t = turn.thread
        s = self.s(t)
        s.streamed.clear()
        s.output.clear()
        s.tools.clear()
        if s.goal_rid is not None and not self.goal_continues(turn):
            self.reply(s.goal_rid, {})  # no goal turn follows this one
            s.goal_rid = None
        rid = turn.client_id
        if rid is None:
            return
        if turn.status == "failed":
            f = turn.failure or {}
            return self.fail(rid, INTERNAL, f.get("message") or "the turn failed",
                             {"codexErrorInfo": f.get("codexErrorInfo"), "additionalDetails": f.get("additionalDetails")})
        if turn.status == "completed" and turn.kind == "prompt" and not s.titled:
            # The translator's two titles: the prompt at once, then the title thread's.
            s.titled = True
            if s.fallback:
                self.update(t.id, {"sessionUpdate": "session_info_update", "title": s.fallback})
            t.name = t.name or content.title_for(turn.prompt)
            self.loop.later(0.3 / self.speed, lambda: self.update(t.id, {"sessionUpdate": "session_info_update", "title": t.name}))
        before = (s.usage_at_start or {}).get("total") or {}
        d = lambda k: max(0, t.total[k] - before.get(k, 0))
        self.reply(rid, {"stopReason": "cancelled" if turn.status == "interrupted" else "end_turn",
                         "_meta": {"codexAppServer": {"turnId": turn.id, "durationMs": int((time.monotonic() - turn.started) * 1000)}},
                         "usage": {"inputTokens": d("inputTokens"), "outputTokens": d("outputTokens"),
                                   "totalTokens": d("totalTokens"), "cachedReadTokens": d("cachedInputTokens"),
                                   "thoughtTokens": d("reasoningOutputTokens")}})

    def hidden(self, thread):
        """In legacy mode a subagent's own items stay in its thread: the client sees only activity."""
        return self.legacy and thread.parent is not None

    def w_item_started(self, turn, thread, item):
        if self.hidden(thread):
            return
        kind = item.get("type")
        if kind in ("userMessage", "agentMessage", "reasoning", "plan"):
            return
        if kind == "contextCompaction":
            return self.update(thread.id, {"sessionUpdate": "tool_call", "toolCallId": item["id"], "kind": "think",
                                           "title": "Compact conversation", "status": "in_progress",
                                           "_meta": {"contextCompaction": {"version": 1}}})
        if kind == "collabAgentToolCall":
            if self.legacy:
                return
            self.collab(thread, item)
        f = tool_fields(item, False, file_diffs(item) if kind == "fileChange" else None)
        if f is None:
            return
        self.s(thread).tools[item["id"]] = dict(f)
        f["sessionUpdate"] = "tool_call"
        self.update(thread.id, f)

    def w_item_completed(self, turn, thread, item):
        kind = item.get("type")
        s = self.s(thread)
        if self.legacy and kind == "collabAgentToolCall":
            return self.legacy_collab(thread, item)
        if self.hidden(thread):
            if kind == "agentMessage" and item.get("text"):
                self.legacy_activity(thread, "working", item["text"])
            return
        if kind == "agentMessage":
            if item["id"] not in s.streamed and item.get("text"):
                self.update(thread.id, {"sessionUpdate": "agent_message_chunk", "messageId": item["id"],
                                        "content": {"type": "text", "text": item["text"]}})
            s.streamed.discard(item["id"])
            return
        if kind == "reasoning":
            if item["id"] not in s.streamed and item.get("summary"):
                self.update(thread.id, {"sessionUpdate": "agent_thought_chunk",
                                        "content": {"type": "text", "text": "\n\n".join(item["summary"])}})
            s.streamed.discard(item["id"])
            return
        if kind == "contextCompaction":
            self.update(thread.id, {"sessionUpdate": "tool_call_update", "toolCallId": item["id"], "title": "Compact conversation",
                                    "status": "completed", "_meta": {"contextCompaction": {"version": 1}}})
            return self.update(thread.id, {"sessionUpdate": "agent_message_chunk", "content": {
                "type": "text", "text": "*Context compacted to fit the model's context window.*\n\n"}})
        if kind == "collabAgentToolCall":
            self.collab(thread, item)
        started = s.tools.pop(item["id"], None)
        s.output.pop(item["id"], None)
        diffs = None
        if kind == "fileChange":
            diffs = (started or {}).get("content") or file_diffs(item)
        f = tool_fields(item, True, diffs)
        if f is None:
            return
        f["sessionUpdate"] = "tool_call_update" if started is not None else "tool_call"
        self.update(thread.id, f)

    def collab(self, thread, item):
        """Subagents a collaboration call names: a spawn of an unseen child, or a state change."""
        spawn = item.get("tool") == "spawnAgent"
        for cid in item.get("receiverThreadIds") or []:
            st = ((item.get("agentsStates") or {}).get(cid) or {}).get("status")
            state = SUB_STATE.get(st, "running")
            child = self.threads.get(cid)
            cs = self.sessions.get(cid)
            if cs is None or cs.sub_state is None:
                if not spawn:
                    continue
                # A spawn the client never saw start: named "agent", as the translator names it.
                cs = self.s(child) if child else self.sessions.setdefault(cid, Session())
                cs.sub_state = "running"
                u = {"sessionUpdate": "subagent_spawned", "subagentSessionId": cid, "name": "agent",
                     "task": item.get("prompt") or "agent", "capabilities": {},
                     "_meta": {"codexAppServer": {"model": item.get("model"), "reasoningEffort": item.get("reasoningEffort"),
                                                  "toolCallId": item.get("id")}}}
                if item.get("prompt"):
                    u["prompt"] = item["prompt"]
                self.update(thread.id, u)
                if state == "running":
                    continue
            if cs.sub_state == state:
                continue
            cs.sub_state = state
            self.update(thread.id, {"sessionUpdate": "subagent_state_update", "subagentSessionId": cid, "state": state})

    def root(self, thread):
        while thread.parent and thread.parent in self.threads:
            thread = self.threads[thread.parent]
        return thread

    def legacy_path(self, thread):
        parts = []
        while thread is not None and thread.parent:
            parts.append((thread.nickname or "agent").replace(" ", "_").lower())
            thread = self.threads.get(thread.parent)
        return "/root/" + "/".join(reversed(parts))

    def legacy_collab(self, thread, item):
        """codex-acp before native subagent sessions: a spawnAgent call lists its children and states."""
        if item.get("tool") != "spawnAgent" and not any(
                ((item.get("agentsStates") or {}).get(c) or {}).get("status") in ("errored", "shutdown", "notFound")
                for c in item.get("receiverThreadIds") or []):
            return
        f = tool_fields(item, True)
        f.update(sessionUpdate="tool_call", title="Start subagent" if item.get("tool") == "spawnAgent" else f["title"],
                 kind="other", status="completed",
                 rawInput={"prompt": item.get("prompt"), "agentsStates": item.get("agentsStates")})
        f["_meta"] = {"codex": {"collaboration": {"tool": "spawnAgent", "senderThreadId": item.get("senderThreadId"),
                                                  "receiverThreadIds": item.get("receiverThreadIds")}}}
        if item.get("model"):
            f["model"] = item["model"]
        self.update(self.root(thread).id, f)

    def legacy_activity(self, child, activity, message=None):
        meta = {"threadId": child.id, "path": self.legacy_path(child), "activity": activity, "model": child.model}
        if message:
            meta["lastMessage"] = message[:240]
        self.update(self.root(child).id, {"sessionUpdate": "tool_call_update", "toolCallId": "activity-%s" % child.id,
                                          "_meta": {"codex": {"subagent": meta}}})

    def delta(self, turn, thread, kind, item_id, chunk, extra):
        if self.hidden(thread):
            return
        s = self.s(thread)
        if kind == "agentMessage":
            s.streamed.add(item_id)
            self.update(thread.id, {"sessionUpdate": "agent_message_chunk", "messageId": item_id,
                                    "content": {"type": "text", "text": chunk}})
        elif kind == "reasoning":
            s.streamed.add(item_id)
            self.update(thread.id, {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": chunk}})
        elif kind == "summaryPartAdded":
            if extra.get("summaryIndex", 0) > 0:
                self.update(thread.id, {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "\n\n"}})
        elif kind == "commandExecution":
            buf = s.output.setdefault(item_id, ["", 0])
            buf[0] += chunk
            buf[1] += len(chunk.encode("utf-8"))
            if len(buf[0]) > 2 * OUTPUT_TAIL:
                buf[0] = buf[0][-OUTPUT_TAIL:]
            u = {"sessionUpdate": "tool_call_update", "toolCallId": item_id,
                 "_meta": {"terminal_output_delta": {"terminal_id": item_id, "data": chunk}}}
            shown = buf[0][-OUTPUT_TAIL:]
            size = len(shown.encode("utf-8"))
            if size <= 4096 or buf[1] * 8 >= size:
                u["content"] = [text(shown)]
                buf[1] = 0
            self.update(thread.id, u)

    def plan(self, turn, thread, plan, explanation):
        if self.hidden(thread):
            return
        entries = [{"content": st["step"], "priority": "medium",
                    "status": {"completed": "completed", "inProgress": "in_progress"}.get(st["status"], "pending")}
                   for st in plan]
        u = {"sessionUpdate": "plan", "entries": entries}
        if isinstance(explanation, str):
            u["_meta"] = {"codexAppServer": {"explanation": explanation}}
        self.update(thread.id, u)

    def w_usage(self, turn, thread):
        if self.hidden(thread):
            return
        usage = thread.usage()
        self.update(thread.id, {"sessionUpdate": "usage_update", "used": usage["last"]["totalTokens"],
                                "size": usage["modelContextWindow"], "_meta": {"codexAppServer": {"tokenUsage": usage}}})

    def goal_changed(self, thread):
        self.update(thread.id, {"sessionUpdate": "session_info_update", "_meta": {"goal": thread.goal}})

    def w_child_started(self, turn, parent, child, task):
        cs = self.s(child)
        if self.legacy:
            cs.sub_state = "running"  # its spawnAgent call, which completes next, announces it
            return
        if cs.sub_state is not None:
            return
        cs.sub_state = "running"
        # The translator's `thread_started`: the nickname names it, and the task is the name.
        self.update(parent.id, {"sessionUpdate": "subagent_spawned", "subagentSessionId": child.id, "name": child.nickname,
                                "task": child.nickname, "capabilities": {},
                                "_meta": {"codexAppServer": {"agentRole": child.role, "model": None}}})

    def w_child_ended(self, turn, child, status, message):
        if self.legacy and status in ("completed", "interrupted"):
            self.legacy_activity(child, status, message)

    def request_approval(self, turn, thread, kind, item, reason):
        s = self.s(thread)
        call = dict(s.tools.get(item["id"]) or tool_fields(item, False, file_diffs(item) if kind == "fileChange" else None))
        if kind == "fileChange":
            call["content"] = list(call.get("content") or []) + [text(reason)]
            call["_meta"] = {"codexAppServer": {"grantRoot": None}}
            decisions = [("accept", "Allow", "allow_once"), ("acceptForSession", "Allow for this session", "allow_always"),
                         ("decline", "Deny", "reject_once")]
            on_cancel = "decline"
        else:
            # What is asked is running a command, whatever Codex's parse of it shows.
            call["kind"] = "execute"
            call["content"] = [text(reason)]
            prefix = policy_prefix(item.get("command") or "")
            call["_meta"] = {"codexAppServer": {"kind": None, "approvalId": None, "network": None,
                                                "proposedExecpolicyAmendment": prefix}}
            decisions = [("accept", "Allow", "allow_once"), ("acceptForSession", "Allow for this session", "allow_always")]
            if prefix:
                decisions.append(("acceptWithExecpolicyAmendment", "Always allow `%s`" % " ".join(prefix), "allow_always"))
            decisions += [("decline", "Deny", "reject_once"), ("cancel", "Deny and stop", "reject_once")]
            on_cancel = "cancel"
        options = [{"optionId": i, "name": n, "kind": k} for i, n, k in decisions]
        # An always-allow prefix is a session approval to the turn.
        mapped = dict((i, "acceptForSession" if i == "acceptWithExecpolicyAmendment" else i) for i, _, _ in decisions)
        return self.ask_permission(turn, thread, call, options, mapped, on_cancel)

    def request_permissions(self, turn, thread, reason):
        asked = {"network": {"enabled": True}, "fileSystem": None}
        call = {"toolCallId": "perm_%s" % turn.rng.hex(16), "kind": "other", "title": "Allow network access",
                "rawInput": asked, "content": [text(reason)]}
        options = [{"optionId": "turn", "name": "Allow for this turn", "kind": "allow_once"},
                   {"optionId": "session", "name": "Allow for this session", "kind": "allow_always"},
                   {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]
        return self.ask_permission(turn, thread, call, options,
                                   {"turn": "accept", "session": "acceptForSession", "deny": "decline"}, "decline")

    def request_question(self, turn, thread, question, choices):
        questions = [{"id": "q1", "header": "Pick one", "question": question, "isOther": False, "isSecret": False,
                      "options": [{"label": c, "description": "Start with the %s list" % c.lower()} for c in choices]}]
        call = {"toolCallId": "ask_%s" % turn.rng.hex(16), "kind": "other", "title": "Question: %s" % question,
                "rawInput": {"questions": questions},
                "_meta": {"codexAppServer": {"question": True, "header": "Pick one"}}}
        options = [{"optionId": "option-%d" % i, "name": c, "kind": "allow_once",
                    "_meta": {"description": questions[0]["options"][i]["description"]}} for i, c in enumerate(choices)]
        return self.ask_permission(turn, thread, call, options, dict(("option-%d" % i, c) for i, c in enumerate(choices)), "")

    def ask_permission(self, turn, thread, call, options, decisions, on_cancel):
        self.next_id += 1
        rid = self.next_id
        call.pop("sessionUpdate", None)
        call["status"] = "pending"
        self.asked[rid] = (turn, decisions, on_cancel)
        self.send({"id": rid, "method": "session/request_permission",
                   "params": {"sessionId": thread.id, "toolCall": call, "options": options}})
        return rid

    def error_notice(self, turn, thread, message, details, will_retry):
        return  # the translator drops app-server `error` notifications; a failed turn carries its error

    def rate_limits(self, used, resets_at=None):
        reset = {"resetsAt": int(resets_at)} if resets_at else {}
        self.limits = dict(self.limits, primary=dict(self.limits["primary"], usedPercent=used, **reset),
                           secondary=dict(self.limits["secondary"], usedPercent=used, **reset))
        for t in self.threads.values():
            if not t.parent and not t.ephemeral:
                self.update(t.id, {"sessionUpdate": "session_info_update", "_meta": {"codexAppServer": {"rateLimits": self.limits}}})
