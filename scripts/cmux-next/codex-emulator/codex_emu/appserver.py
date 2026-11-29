"""`codex app-server`: Codex's own JSON-RPC, so acpmux bridges it in process exactly as it bridges
a real Codex (`codex_app_server.rs`, the cmux-codex-acp translator).

Lines are JSON-RPC without the `jsonrpc` field, as Codex writes them. Each request the
translator sends is answered as Codex answers it; turns stream `turn/*`, `item/*` and
`thread/*` notifications with Codex's item shapes; approvals go out as Codex's server requests.
"""
from __future__ import annotations

import json
import time

from . import content
from .core import LineIO, log
from .engine import DEFAULT_MODEL, MODELS, Engine, user_agent
from .turns import shell_script

NOT_FOUND = -32601
INVALID = -32600


class AppServer(Engine):
    def __init__(self, loop, opts):
        Engine.__init__(self, loop, opts)
        self.io = LineIO(loop, self.on_line, loop.stop)
        self.asked = {}
        self.next_id = 0

    # -- the wire ----------------------------------------------------------------------------
    def send(self, obj):
        self.io.write(json.dumps(obj, separators=(",", ":")) + "\n")

    def notify(self, method, params):
        self.send({"method": method, "params": params})

    def reply(self, rid, result):
        self.send({"id": rid, "result": result})

    def fail(self, rid, code, message):
        self.send({"id": rid, "error": {"code": code, "message": message}})

    def ask(self, method, params, turn):
        self.next_id += 1
        rid = "emu-%d" % self.next_id
        self.asked[rid] = (turn, method)
        self.send({"id": rid, "method": method, "params": params})
        return rid

    def cancel(self, thread):
        """An interrupt withdraws the turn's open asks (`serverRequest/resolved`), then stops it."""
        for rid, (turn, _) in list(self.asked.items()):
            if turn.thread is thread:
                self.asked.pop(rid)
                self.notify("serverRequest/resolved", {"threadId": thread.id, "requestId": rid})
        Engine.cancel(self, thread)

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
            except Exception as e:  # a malformed answer never ends the server
                log("response %r failed: %r" % (rid, e))
            return
        params = msg.get("params") or {}
        if rid is None:
            return  # `initialized` and other notifications
        try:
            self.request(method, rid, params)
        except Exception as e:  # one bad request never ends the server
            log("request %s failed: %r" % (method, e))
            self.fail(rid, -32603, "codex-emulator: %s" % e)

    def answered(self, rid, msg):
        turn, method = self.asked.pop(rid)
        result = msg.get("result") or {}
        if "error" in msg:
            decision = "cancel"
        elif method == "item/permissions/requestApproval":
            scope = result.get("scope")
            decision = "decline" if not result.get("permissions") else ("acceptForSession" if scope == "session" else "accept")
        elif method == "item/tool/requestUserInput":
            answers = result.get("answers") or {}
            picked = [a for v in answers.values() for a in ((v or {}).get("answers") or [])]
            decision = picked[0] if picked else None
        else:
            d = result.get("decision")
            decision = d if isinstance(d, str) else ("acceptForSession" if isinstance(d, dict) and d else "decline")
        if turn.task:
            turn.task.answer(decision, rid)

    # -- requests ----------------------------------------------------------------------------
    def request(self, method, rid, p):
        tid = p.get("threadId")
        if method == "initialize":
            return self.reply(rid, {"userAgent": user_agent(), "codexHome": self.home, "platformFamily": "unix",
                                    "platformOs": "macos"})
        if method == "model/list":
            return self.reply(rid, {"data": MODELS, "nextCursor": None})
        if method in ("thread/start", "thread/resume", "thread/fork"):
            return self.thread_request(method, rid, p)
        if method == "thread/list":
            data = [t.summary() for t in self.threads.values() if not t.parent and not t.ephemeral]
            return self.reply(rid, {"data": data, "nextCursor": None})
        if method == "thread/read":
            t = self.threads.get(tid)
            if t is None:
                return self.fail(rid, INVALID, "thread not found: %s" % tid)
            return self.reply(rid, {"thread": t.summary(include_turns=bool(p.get("includeTurns")))})
        if method == "thread/unsubscribe":
            t = self.threads.get(tid)
            if t is not None and t.ephemeral:
                self.cancel(t)
                self.threads.pop(tid, None)
            return self.reply(rid, {"status": "unsubscribed"})
        if method == "thread/settings/update":
            return self.settings(rid, p)
        if method == "thread/name/set":
            t = self.thread_for(tid)
            t.name = p.get("name")
            self.reply(rid, {})
            return self.notify("thread/name/updated", {"threadId": t.id, "threadName": t.name})
        if method == "thread/goal/get":
            t = self.threads.get(tid)
            return self.reply(rid, {"goal": t.goal if t else None})
        if method == "thread/goal/set":
            return self.goal_set(rid, p)
        if method == "thread/goal/clear":
            t = self.thread_for(tid)
            had = t.goal is not None
            self.set_goal(t, None)
            return self.reply(rid, {"cleared": had})
        if method == "thread/compact/start":
            t = self.thread_for(tid)
            self.reply(rid, {})
            return self.begin(t, "compact", kind="command", scenario="compact")
        if method == "turn/start":
            return self.turn_start(rid, p)
        if method == "turn/steer":
            t = self.threads.get(tid)
            if t is None or t.turn is None or (p.get("expectedTurnId") and p["expectedTurnId"] != t.turn.id):
                return self.fail(rid, INVALID, "no active turn to steer")
            self.steer(t, text_of(p.get("input")))
            return self.reply(rid, {"turnId": t.turn.id})
        if method == "turn/interrupt":
            t = self.threads.get(tid)
            self.reply(rid, {})
            if t is not None and t.turn is not None and (not p.get("turnId") or p["turnId"] == t.turn.id):
                self.cancel(t)
            return
        if method == "skills/list":
            cwds = p.get("cwds") or [""]
            return self.reply(rid, {"data": [{"cwd": c, "skills": [], "errors": []} for c in cwds]})
        if method == "account/read":
            return self.reply(rid, {"account": {"type": "chatgpt", "email": "codex-emulator@example.invalid",
                                                "planType": "pro"}, "requiresOpenaiAuth": False})
        if method == "account/rateLimits/read":
            return self.reply(rid, {"rateLimits": self.limits, "rateLimitsByLimitId": None})
        if method == "account/login/start":
            self.reply(rid, {"type": p.get("type") or "chatgpt"})
            return self.notify("account/login/completed", {"success": True, "error": None, "loginId": None})
        if method == "account/logout":
            return self.reply(rid, {})
        if method == "thread/prediction/request":
            t = self.threads.get(tid)
            self.reply(rid, {})
            if t is not None:
                return self.notify("thread/prediction/updated", {"threadId": t.id, "sourceTurnId": p.get("sourceTurnId"),
                                                                 "result": {"type": "completed", "text": self.suggestion(t)}})
            return
        if method == "review/start":
            t = self.thread_for(tid)
            self.begin(t, "tools: 3", kind="command", accepted=lambda turn: self.reply(
                rid, {"turn": {"id": turn.id, "status": "inProgress", "items": []}, "reviewThreadId": t.id}))
            return
        if method == "thread/backgroundTerminals/terminate":
            return self.reply(rid, {"terminated": False})
        return self.fail(rid, NOT_FOUND, "method not found: %s" % method)

    def thread_request(self, method, rid, p):
        cwd = p.get("cwd")
        if method == "thread/start":
            t = self.new_thread(cwd, p.get("model"), p.get("effort") or p.get("reasoningEffort"),
                                ephemeral=bool(p.get("ephemeral")))
        elif method == "thread/resume":
            t = self.thread_for(p.get("threadId"), cwd)
            if cwd:
                t.cwd = cwd
            if p.get("model"):
                t.model = p["model"]
        else:
            base = self.thread_for(p.get("threadId"), cwd)
            t = self.new_thread(cwd or base.cwd, p.get("model") or base.model, base.effort,
                                ephemeral=bool(p.get("ephemeral")))
            t.total, t.context, t.preview = dict(base.total), base.context, base.preview
        self.apply_policy(t, p)
        result = {"thread": t.summary(include_turns=method == "thread/resume"), "model": t.model,
                  "modelProvider": "openai", "reasoningEffort": t.effort, "cwd": t.cwd,
                  "approvalPolicy": t.approval, "sandbox": t.sandbox}
        if t.permission_profile:
            result["activePermissionProfile"] = {"id": t.permission_profile}
        self.reply(rid, result)
        if method != "thread/resume":
            self.notify("thread/started", {"thread": t.summary()})
        if t.goal:
            self.goal_changed(t)

    def apply_policy(self, t, p):
        if p.get("approvalPolicy"):
            t.approval = p["approvalPolicy"]
        if p.get("permissions"):
            t.permission_profile = p["permissions"]
            t.sandbox = {"type": "readOnly", "networkAccess": False}
        sandbox = p.get("sandbox") or p.get("sandboxPolicy")
        if isinstance(sandbox, dict):
            t.sandbox, t.permission_profile = sandbox, None
        elif sandbox:
            t.permission_profile = None
            t.sandbox = {"read-only": {"type": "readOnly", "networkAccess": False},
                         "danger-full-access": {"type": "dangerFullAccess"}}.get(
                sandbox, {"type": "workspaceWrite", "writableRoots": [], "networkAccess": False,
                          "excludeTmpdirEnvVar": False, "excludeSlashTmp": False})

    def settings(self, rid, p):
        t = self.thread_for(p.get("threadId"))
        self.apply_policy(t, p)
        if p.get("model"):
            t.model = p["model"]
        self.reply(rid, {})
        mode = (p.get("collaborationMode") or {}).get("mode")
        if mode:
            self.notify("thread/settings/updated", {"threadId": t.id, "threadSettings": {"collaborationMode": {"mode": mode}}})

    def turn_start(self, rid, p):
        t = self.threads.get(p.get("threadId"))
        if t is None:
            return self.fail(rid, INVALID, "thread not found: %s" % p.get("threadId"))
        if t.turn is not None:
            return self.fail(rid, INVALID, "thread already has an active turn")
        self.apply_policy(t, p)
        if p.get("model"):
            t.model = p["model"]
        if p.get("effort"):
            t.effort = p["effort"]
        text = text_of(p.get("input"))
        # The reply goes out before `turn/started` (see Engine.begin).
        self.begin(t, text, kind="title" if t.ephemeral and p.get("outputSchema") else "prompt",
                   accepted=lambda turn: self.reply(rid, {"turn": {"id": turn.id, "status": "inProgress", "items": []}}))

    def goal_set(self, rid, p):
        t = self.thread_for(p.get("threadId"))
        status = p.get("status") or "active"
        goal = {"status": status}
        if p.get("objective"):
            goal["objective"] = p["objective"]
        elif not t.goal:
            return self.fail(rid, INVALID, "no goal to update")
        if p.get("tokenBudget") is not None:
            goal["tokenBudget"] = p["tokenBudget"]
        g = self.set_goal(t, goal)
        self.reply(rid, {"goal": g})
        if status == "active":
            self.loop.later(0.05, lambda: self.goal_turn(t))

    # -- engine output -----------------------------------------------------------------------
    def turn_started(self, turn):
        t = turn.thread
        self.notify("turn/started", {"threadId": t.id, "turn": {"id": turn.id, "status": "inProgress", "items": []}})
        if turn.kind == "prompt" and not t.ephemeral:
            uid = "user_%s" % turn.rng.hex(16)
            item = {"type": "userMessage", "id": uid, "content": [{"type": "text", "text": turn.prompt, "text_elements": []}]}
            self.notify("item/started", {"threadId": t.id, "turnId": turn.id, "item": item})
            self.notify("item/completed", {"threadId": t.id, "turnId": turn.id, "item": item})

    def turn_completed(self, turn):
        t = turn.thread
        body = {"id": turn.id, "status": turn.status, "items": [], "error": turn.failure,
                "durationMs": int((time.monotonic() - turn.started) * 1000)}
        if turn.failure:
            self.notify("error", {"threadId": t.id, "turnId": turn.id, "willRetry": False, "error": turn.failure})
        self.notify("turn/completed", {"threadId": t.id, "turn": body})

    def w_item_started(self, turn, thread, item):
        self.notify("item/started", {"threadId": thread.id, "turnId": self.turn_of(turn, thread), "item": item})

    def w_item_completed(self, turn, thread, item):
        self.notify("item/completed", {"threadId": thread.id, "turnId": self.turn_of(turn, thread), "item": item})
        if item.get("type") == "contextCompaction":
            self.notify("thread/compacted", {"threadId": thread.id, "turnId": self.turn_of(turn, thread)})

    def turn_of(self, turn, thread):
        return turn.id if thread is turn.thread else "turn-%s" % thread.id[-12:]

    def delta(self, turn, thread, kind, item_id, text, extra):
        base = {"threadId": thread.id, "turnId": self.turn_of(turn, thread), "itemId": item_id}
        if kind == "agentMessage":
            self.notify("item/agentMessage/delta", dict(base, delta=text))
        elif kind == "reasoning":
            self.notify("item/reasoning/summaryTextDelta", dict(base, delta=text, summaryIndex=extra.get("summaryIndex", 0)))
        elif kind == "summaryPartAdded":
            self.notify("item/reasoning/summaryPartAdded", dict(base, summaryIndex=extra.get("summaryIndex", 0)))
        elif kind == "commandExecution":
            self.notify("item/commandExecution/outputDelta", dict(base, delta=text))

    def plan(self, turn, thread, plan, explanation):
        self.notify("turn/plan/updated", {"threadId": thread.id, "turnId": self.turn_of(turn, thread),
                                          "explanation": explanation, "plan": plan})

    def w_usage(self, turn, thread):
        self.notify("thread/tokenUsage/updated", {"threadId": thread.id, "turnId": self.turn_of(turn, thread),
                                                  "tokenUsage": thread.usage()})

    def goal_changed(self, thread):
        if thread.goal is None:
            self.notify("thread/goal/cleared", {"threadId": thread.id})
        else:
            self.notify("thread/goal/updated", {"threadId": thread.id, "goal": thread.goal})

    def w_child_started(self, turn, parent, child, task):
        self.notify("thread/started", {"thread": child.summary()})
        cturn = self.turn_of(turn, child)
        self.notify("turn/started", {"threadId": child.id, "turn": {"id": cturn, "status": "inProgress", "items": []}})

    def w_child_ended(self, turn, child, status, message):
        cturn = self.turn_of(turn, child)
        self.notify("turn/completed", {"threadId": child.id, "turn": {
            "id": cturn, "status": {"completed": "completed", "interrupted": "interrupted"}.get(status, "failed"),
            "items": [], "error": None if status == "completed" else {"message": message or status}}})

    def request_approval(self, turn, thread, kind, item, reason):
        base = {"threadId": thread.id, "turnId": self.turn_of(turn, thread), "itemId": item["id"], "reason": reason}
        if kind == "fileChange":
            return self.ask("item/fileChange/requestApproval", dict(base, grantRoot=None), turn)
        cmd = item.get("command", "")
        return self.ask("item/commandExecution/requestApproval", dict(
            base, command=cmd, cwd=thread.cwd, approvalId=None, commandActions=item.get("commandActions"),
            proposedExecpolicyAmendment=(shell_script(cmd).split()[:2] or None)), turn)

    def request_permissions(self, turn, thread, reason):
        item = "perm_%s" % turn.rng.hex(16)
        return self.ask("item/permissions/requestApproval", {
            "threadId": thread.id, "turnId": self.turn_of(turn, thread), "itemId": item, "reason": reason,
            "permissions": {"network": {"enabled": True}, "fileSystem": None}}, turn)

    def request_question(self, turn, thread, question, options):
        item = "ask_%s" % turn.rng.hex(16)
        return self.ask("item/tool/requestUserInput", {
            "threadId": thread.id, "turnId": self.turn_of(turn, thread), "itemId": item,
            "questions": [{"id": "q1", "header": "Pick one", "question": question, "isOther": False, "isSecret": False,
                           "options": [{"label": o, "description": "Start with the %s list" % o.lower()} for o in options]}]}, turn)

    def error_notice(self, turn, thread, message, details, will_retry):
        self.notify("error", {"threadId": thread.id, "turnId": self.turn_of(turn, thread), "willRetry": will_retry,
                              "error": {"message": message, "codexErrorInfo": None, "additionalDetails": details}})

    def rate_limits(self, used, resets_at=None):
        reset = {"resetsAt": int(resets_at)} if resets_at else {}
        self.limits = dict(self.limits, primary=dict(self.limits["primary"], usedPercent=used, **reset),
                           secondary=dict(self.limits["secondary"], usedPercent=used, **reset))
        self.notify("account/rateLimits/updated", {"rateLimits": self.limits})


def text_of(items):
    """The text of Codex `UserInput` items (images become a mention)."""
    out = []
    for i in items or []:
        if not isinstance(i, dict):
            continue
        if i.get("type") == "text":
            out.append(i.get("text") or "")
        elif i.get("type") in ("image", "localImage"):
            out.append("[image]")
        elif i.get("type") in ("skill", "mention"):
            out.append("$" + (i.get("name") or ""))
    return "\n".join(out).strip()


def default_model():
    return DEFAULT_MODEL


__all__ = ["AppServer", "content"]
