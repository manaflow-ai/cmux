"""What both agent wires share: threads, turns run as tasks, goals, and the rollout.

`Engine` keeps the Codex state (threads, their turns, goals, usage) and runs scenarios. A wire
subclass (`appserver.AppServer`, `acp.Acp`) turns each item and event into its own lines.
"""
from __future__ import annotations

import os
import time

from . import content, hooks, rollout, scenarios
from .core import Cancelled, Rng, Task, log
from .turns import CONTEXT_WINDOW, Ctx, Thread, Turn, VERSION, thread_id

MODELS = [
    {"id": "gpt-6.2-sol", "model": "gpt-6.2-sol", "displayName": "GPT-6.2-Sol", "isDefault": True,
     "description": "Latest frontier agentic coding model.",
     "supportedReasoningEfforts": [{"reasoningEffort": e, "description": d} for e, d in (
         ("low", "Fast responses with lighter reasoning"), ("medium", "Balances speed and reasoning depth"),
         ("high", "Greater reasoning depth for complex problems"), ("xhigh", "Extra high reasoning depth"))],
     "defaultReasoningEffort": "medium", "inputModalities": ["text", "image"], "hidden": False},
    {"id": "gpt-6-astra", "model": "gpt-6-astra", "displayName": "GPT-6-Astra", "isDefault": False,
     "description": "Optimized for long-running agentic work.",
     "supportedReasoningEfforts": [{"reasoningEffort": e, "description": e} for e in ("low", "medium", "high", "xhigh")],
     "defaultReasoningEffort": "high", "inputModalities": ["text", "image"], "hidden": False},
    {"id": "gpt-6-luna", "model": "gpt-6-luna", "displayName": "GPT-6-Luna", "isDefault": False,
     "description": "Smaller, faster and cheaper.",
     "supportedReasoningEfforts": [{"reasoningEffort": e, "description": e} for e in ("low", "medium", "high")],
     "defaultReasoningEffort": "medium", "inputModalities": ["text"], "hidden": False},
]
DEFAULT_MODEL = "gpt-6.2-sol"
SUGGESTIONS = ["keep going", "run the tests", "commit it", "now do the phone", "check the sidebar too"]


def user_agent():
    try:
        u = os.uname()
        osname = "Mac OS %s" % u.release if u.sysname == "Darwin" else u.sysname
        arch = u.machine
    except AttributeError:
        osname, arch = "unknown", "unknown"
    return "codex_cli_rs/%s (%s; %s) cmux (codex-emulator; 1)" % (VERSION, osname, arch)


class Engine:
    def __init__(self, loop, opts):
        self.loop = loop
        self.opts = opts
        self.threads = {}
        self.seed = str(opts.get("seed") or "codex-emulator")
        self.speed = speed_of(opts.get("speed"), 1.0)
        self.limits = {"limitId": "codex", "limitName": None,
                       "primary": {"usedPercent": 18, "windowDurationMins": 300, "resetsAt": int(time.time()) + 3 * 3600},
                       "secondary": {"usedPercent": 37, "windowDurationMins": 10080, "resetsAt": int(time.time()) + 4 * 86400},
                       "credits": {"hasCredits": True, "unlimited": False, "balance": "0"}, "planType": "pro"}
        self.home = rollout.emulator_home()
        self.configure(opts.get("config") or {})

    def configure(self, config):
        """The `-c` overrides (and, in a terminal, config.toml) this Codex runs under. acpmux launches
        every Codex chat with `tools.update_plan.enabled=false` (cmux shows no to-do list), so a
        real Codex there never calls `update_plan`: plans go out only while that tool is on."""
        self.config = config
        self.plan_tool = hooks.get(config, "tools.update_plan.enabled", True) is not False

    # -- threads -----------------------------------------------------------------------------
    def new_thread(self, cwd, model=None, effort=None, tid=None, ephemeral=False):
        t = Thread(tid or thread_id(), cwd or os.getcwd(), model or self.opts.get("model") or DEFAULT_MODEL, effort,
                   ephemeral=ephemeral)
        self.threads[t.id] = t
        if self.home and not ephemeral:
            t.rollout = rollout.Rollout(self.home, t)
        return t

    def thread_for(self, tid, cwd=None):
        """A thread by id; one this process never saw (a resume after a restart) is taken in under
        that id, so a chat keeps its session across harness restarts."""
        t = self.threads.get(tid)
        if t is None:
            t = self.new_thread(cwd, tid=tid)
        return t

    # -- turns -------------------------------------------------------------------------------
    def begin(self, thread, prompt, kind="prompt", scenario=None, accepted=None):
        """Start a turn on `thread`; the scenario comes from the prompt unless named.

        `accepted(turn)` answers the request that started it before `turn/started` goes out, as
        Codex does: acpmux's translator sends a cancel or a steer queued behind the prompt only
        when the reply comes first."""
        thread.prompts += 1
        tid = "turn-%s" % Rng("%s|%s|%d" % (self.seed, thread.id, thread.prompts)).hex(12)
        name, params, rest = scenarios.parse(prompt, self.opts.get("defaults", {}))
        if scenario:
            name = scenario
        rng = Rng("%s|%s|%s|%d" % (params.get("seed") or self.seed, name, prompt, thread.prompts))
        speed = speed_of(params.get("speed"), self.speed)
        turn = Turn(thread, tid, prompt, params, rng, speed, kind)
        thread.turn = turn
        if not thread.preview:
            thread.preview = prompt[:200]
        ctx = Ctx(self, turn, thread, rng)
        if kind == "goal":
            gen = scenarios.goal_work(ctx, rest)
        elif kind == "title":
            gen = self.title_turn(ctx, prompt)
        else:
            gen = scenarios.RUN[name](ctx, rest)
        turn.task = Task(self.loop, gen, lambda err: self.end(turn, err), speed)
        if accepted is not None:
            accepted(turn)
        self.turn_started(turn)
        if thread.rollout:
            thread.rollout.turn_started(turn)
        turn.task.start()
        return turn

    def title_turn(self, ctx, prompt):
        first = prompt.split("User's first message:\n", 1)[-1]
        yield from ctx.say('{"title":"%s"}' % content.title_for(first).replace('"', "'"), final=True, stream=False)

    def end(self, turn, err):
        thread = turn.thread
        if isinstance(err, Cancelled):
            turn.status = "interrupted"
        elif err is not None:
            log("scenario failed: %r" % (err,))
            turn.status = "failed"
            turn.failure = {"message": "codex-emulator scenario error: %s" % err, "codexErrorInfo": "other",
                            "additionalDetails": None}
        elif turn.failure:
            turn.status = "failed"
        else:
            turn.status = "completed"
        # Whatever the turn left open ends with it.
        for item_thread, item in list(turn.open.values()):
            item = dict(item)
            if "status" in item:
                item["status"] = "interrupted" if turn.status == "interrupted" else "failed"
            self.item_completed(turn, item_thread, item)
        turn.open.clear()
        for child in turn.children:
            if child.sub_status == "running":
                child.sub_status = "interrupted"
                self.child_ended(turn, child, "interrupted", None)
        if thread.turn is turn:
            thread.turn = None
        thread.turns.append({"id": turn.id, "status": turn.status, "items": [], "error": turn.failure,
                             "durationMs": int((time.monotonic() - turn.started) * 1000)})
        if thread.rollout:
            thread.rollout.turn_ended(turn)
        self.turn_completed(turn)
        if self.goal_continues(turn):
            self.loop.later(1.0 / self.speed, lambda: self.goal_turn(thread))

    @staticmethod
    def goal_active(thread):
        return bool(thread.goal and thread.goal.get("status") == "active")

    def goal_continues(self, turn):
        """Whether another goal turn follows this one: after any turn that completes while its
        thread's goal is active, whatever started that turn (a prompt, a goal, `/goal`)."""
        return turn.status == "completed" and turn.kind != "title" and self.goal_active(turn.thread)

    def cancel(self, thread):
        if thread.turn and thread.turn.task:
            thread.turn.task.cancel()

    def steer(self, thread, text):
        if thread.turn is None:
            return False
        thread.turn.steers.append(text)
        return True

    # -- goals -------------------------------------------------------------------------------
    def set_goal(self, thread, goal):
        """Codex's ThreadGoal: objective, status (active, paused, budgetLimited, complete), spend."""
        now = int(time.time())
        if goal is None:
            thread.goal = None
            self.goal_changed(thread)
            return None
        g = dict(thread.goal or {"threadId": thread.id, "tokenBudget": None, "tokensUsed": 0,
                                 "timeUsedSeconds": 0, "createdAt": now})
        g.update({k: v for k, v in goal.items() if v is not None})
        g["tokensUsed"] = thread.total["totalTokens"]
        g["timeUsedSeconds"] = now - g["createdAt"]
        g["updatedAt"] = now
        thread.goal = g
        self.goal_changed(thread)
        return g

    def goal_turn(self, thread):
        if thread.turn is None and thread.goal and thread.goal.get("status") == "active":
            self.begin(thread, thread.goal.get("objective", ""), kind="goal")

    # -- bookkeeping around the wire --------------------------------------------------------
    def item_started(self, turn, thread, item):
        self.w_item_started(turn, thread, item)

    def item_completed(self, turn, thread, item):
        if thread.rollout:
            if item.get("type") == "agentMessage" and item.get("text"):
                thread.rollout.message(item["text"], item.get("phase") == "final_answer")
            elif item.get("type") == "contextCompaction":
                thread.rollout.compacted()
        self.w_item_completed(turn, thread, item)

    def usage(self, turn, thread):
        if thread.rollout:
            thread.rollout.usage(thread)
        self.w_usage(turn, thread)

    def child_started(self, turn, parent, child, task):
        self.threads[child.id] = child
        if self.home:
            child.rollout = rollout.Rollout(self.home, child)
        if parent.rollout:
            parent.rollout.spawn(child, task)
        self.w_child_started(turn, parent, child, task)

    def child_ended(self, turn, child, status, message):
        if child.rollout:
            child.rollout.flush_usage()
        self.w_child_ended(turn, child, status, message)
        parent = self.threads.get(child.parent)
        if parent is not None and status == "interrupted":
            # An interrupted turn closes its running agents, as Codex does.
            call = {"type": "collabAgentToolCall", "id": "call_%s" % turn.rng.hex(24), "tool": "closeAgent",
                    "status": "completed", "senderThreadId": parent.id, "receiverThreadIds": [child.id], "prompt": None,
                    "model": None, "reasoningEffort": None,
                    "agentsStates": {child.id: {"status": "interrupted", "message": None}}}
            self.item_completed(turn, parent, call)

    # -- what a wire implements --------------------------------------------------------------
    def pre_tool(self, ctx, item):
        """Before a tool runs (a generator): the reason a hook denies it, or None. Only the
        terminal Codex runs hooks; the agent wires have none."""
        return None
        yield

    def post_tool(self, ctx, item):
        return None
        yield

    def turn_started(self, turn): ...
    def turn_completed(self, turn): ...
    def w_item_started(self, turn, thread, item): ...
    def w_item_completed(self, turn, thread, item): ...
    def delta(self, turn, thread, kind, item_id, text, extra): ...
    def plan(self, turn, thread, plan, explanation): ...
    def w_usage(self, turn, thread): ...
    def goal_changed(self, thread): ...
    def w_child_started(self, turn, parent, child, task): ...
    def w_child_ended(self, turn, child, status, message): ...
    def request_approval(self, turn, thread, kind, item, reason): ...
    def request_permissions(self, turn, thread, reason): ...
    def request_question(self, turn, thread, question, options): ...
    def error_notice(self, turn, thread, message, details, will_retry): ...
    def rate_limits(self, used, resets_at=None): ...

    def suggestion(self, thread):
        return SUGGESTIONS[Rng("%s|%s|%d" % (self.seed, thread.id, thread.prompts)).randint(0, len(SUGGESTIONS) - 1)]


def window():
    return CONTEXT_WINDOW


def speed_of(value, default):
    """A `speed` knob or flag: a positive number; 0, junk or a negative falls back or clamps."""
    try:
        v = float(value) if value not in (None, "") else float(default)
    except (TypeError, ValueError):
        v = float(default)
    if v != v or v in (float("inf"), float("-inf")):
        v = float(default)
    return min(max(v, 0.01), 1000.0)
