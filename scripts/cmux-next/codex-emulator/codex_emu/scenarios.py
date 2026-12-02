"""Scenarios: what one turn does. The prompt's first word picks one; `key=value` words and bare
numbers set its knobs; flags and env set the defaults (see `parse`).

Every scenario is a generator over a `Ctx`. It yields `Sleep` between steps and `Answer` while it
waits on an approval, so one process runs any number of turns side by side.
"""
from __future__ import annotations

import time

from . import content
from .core import Sleep

# name -> (positional parameter names, one-line description)
SCENARIOS = {
    "chat": ((), "a short Codex turn: reasoning, one or two commands, an answer (the default)"),
    "busy": (("duration", "round"), "a long working turn: a round every `round` s for `duration` s"),
    "subagents": (("count", "duration"), "spawns `count` subagents (nested to `depth`) for `duration` s"),
    "pressure": (("k",), "one mixed 2-6 s turn of size k (the stress agent's `pressure: K`)"),
    "tools": (("count",), "`count` tool calls of every kind, then a summary"),
    "plan": (("steps",), "a plan of `steps` steps, worked through one by one"),
    "patch": (("files",), "an apply_patch over `files` files"),
    "ask": (("kind",), "an approval: kind exec, patch, permissions or question"),
    "goal": ((), "`goal: <objective>`: sets a Codex goal (also `/goal pause|resume|clear|<objective>`)"),
    "usage-limit": (("resets",), "fails the turn with Codex's usage-limit error; the limit resets in `resets` hours (96)"),
    "error": (("kind",), "fails the turn: kind fatal, capacity, auth or stream (stream recovers)"),
    "md": (("sections",), "a long markdown answer of `sections` sections"),
    "flood": (("chunks",), "`chunks` reply chunks with no delay"),
    "seq": (("count",), "`count` numbered chunks `k|`, 20 ms apart (order and loss checks)"),
    "long": (("duration",), "one chunk a second for `duration` s"),
    "think": (("lines",), "`lines` reasoning lines, 0.5 s apart"),
    "until-cancel": ((), "works until the turn is cancelled"),
    "echo": ((), "answers with the prompt's text"),
    "turns-done": ((), "answers `ok` (many-turn runs)"),
    "compact": ((), "a context compaction (also `/compact`)"),
}
ALIASES = {"run": "busy", "limit": "usage-limit", "usage_limit": "usage-limit", "usagelimit": "usage-limit",
           "approval": "ask", "subagent": "subagents", "agents": "subagents", "markdown": "md", "/compact": "compact"}
# The stress agent's names, kept so its prompts run here unchanged.
DEFAULTS = {
    "busy": {"duration": 300, "round": 15, "tools": 3, "size": 360, "patches": 3, "asks": 0, "subagents": 0},
    "subagents": {"count": 6, "duration": 120, "depth": 1, "fanout": 2, "fail": 6, "step": 1.0, "asks": 0},
    "chat": {"size": 420},
    "tools": {"count": 8},
    "plan": {"steps": 5},
    "patch": {"files": 3},
    "md": {"sections": 10},
    "flood": {"chunks": 500},
    "seq": {"count": 200},
    "long": {"duration": 60},
    "think": {"lines": 12},
    "pressure": {"k": 1},
    "until-cancel": {"duration": 3600},
}


# The words a `kind` parameter takes; any other word is the scenario's free text.
KINDS = {"ask": ("exec", "command", "patch", "edit", "file", "permissions", "network", "perm", "question", "input"),
         "error": ("fatal", "capacity", "auth", "stream")}


def parse(text, base):
    """(scenario, params, rest) for a prompt. `base` holds the flag and env defaults, and
    `base["scenario"]` the scenario a prompt that names none runs (its whole text is the rest)."""
    raw = (text or "").strip()
    first = raw.split(None, 1)[0] if raw else ""
    head, _, tail = raw.partition(":") if ":" in first else raw.partition(" ")
    name = ALIASES.get(head.strip().lower(), head.strip().lower())
    free = name not in SCENARIOS
    if free:
        name = (base.get("scenario") or "chat").lower()
        name = ALIASES.get(name, name)
        if name not in SCENARIOS:
            name = "chat"
    params = dict(DEFAULTS.get(name, {}))
    for k, v in base.items():
        if k != "scenario" and v not in (None, ""):
            params[k] = v
    if free:
        return name, params, raw
    rest = []
    positional = list(SCENARIOS[name][0])
    for word in tail.split():
        if "=" in word and not word.startswith("="):
            k, v = word.split("=", 1)
            params[k.strip().lower().replace("-", "_")] = v
        elif positional and positional[0] == "kind" and not rest and word.lower() in KINDS.get(name, ()):
            params["kind"] = word.lower()
            positional.pop(0)
        elif positional and positional[0] != "kind" and not rest and _numberish(word):
            params[positional.pop(0)] = word
        else:
            rest.append(word)
    return name, params, " ".join(rest)


def _numberish(w):
    try:
        float(w)
        return True
    except ValueError:
        return False


def _round_every(ctx):
    rate = ctx.p.get("rate")
    if rate not in (None, ""):
        try:
            return 60.0 / max(0.01, float(rate))
        except ValueError:
            pass
    return ctx.num("round", 15.0)


# -- the scenarios ---------------------------------------------------------------------------

def chat(ctx, rest):
    yield from ctx.think(1)
    for _ in range(ctx.rng.randint(1, 2)):
        yield from ctx.run()
    size = ctx.num("size", 420)
    topic = (rest or "").strip()[:120].rstrip(".?!")
    lead = "On \u201c%s\u201d: here is what I found." % topic if topic else "Here is what I found."
    text = "%s %s\n\n- %s\n- %s\n" % (lead, content.paragraph(ctx.rng, size), content.sentence(ctx.rng, 9),
                                      content.sentence(ctx.rng, 9))
    yield from ctx.say(text, final=True)


def busy(ctx, rest):
    """A long working turn, round after round, as a busy Codex works through a task."""
    dur = ctx.num("duration", 300.0)
    every = _round_every(ctx)
    tools = max(1, ctx.num("tools", 3))
    size = ctx.num("size", 360)
    patches = ctx.num("patches", 3)
    asks = ctx.num("asks", 0)
    kids = ctx.num("subagents", 0)
    steps = content.plan_steps(ctx.rng, 5)
    yield from ctx.think(1)
    ctx.plan(steps, 0, "Working through the list stress pass.")
    k = 0
    while ctx.elapsed() < dur:
        k += 1
        yield from ctx.think(1 + (k % 3 == 0))
        for _ in range(ctx.rng.randint(1, tools)):
            yield from ctx.run()
        if patches and k % patches == 0:
            yield from ctx.edit(ctx.rng.randint(1, 3))
        if asks and k % asks == 0:
            yield from ctx.run(ask=True, reason="Run the list benchmark with network access")
        if kids and k == 2:
            yield from _fan_out(ctx, kids, min(dur - ctx.elapsed(), 90), depth=1)
        if k % 3 == 0:
            ctx.plan(steps, min(len(steps) - 1, k // 3))
        text = content.section(ctx.rng, k, size + 140) if k % 4 == 0 else (
            "Round %d: %s " % (k, content.paragraph(ctx.rng, max(60, size // 3))))
        yield from ctx.say(text)
        yield from ctx.steered()
        due = k * every
        while ctx.elapsed() < min(due, dur):
            yield Sleep(min(1.0, max(0.05, due - ctx.elapsed())))
            if ctx.turn.steers:
                break
    ctx.plan(steps, len(steps))
    yield from ctx.say("Done: %d rounds in %d s. Every list check passed and the order held." % (k, int(ctx.elapsed())),
                       final=True)


def subagents(ctx, rest):
    count = ctx.num("count", 6)
    dur = ctx.num("duration", 120.0)
    yield from ctx.think(1)
    yield from ctx.say("I'll split this across %d agents and collect what each finds. " % count)
    yield from _fan_out(ctx, count, dur, depth=ctx.num("depth", 1))
    yield from ctx.say("All %d agents reported back. Summary: the list keeps one identity per row across pages, "
                       "and no agent found a duplicate." % count, final=True)


def _fan_out(ctx, count, dur, depth):
    """Children spawned over time, each stepping on its own thread until its end; every 5th
    top-level child (every 2nd below) spawns `fanout` children of its own, down to `depth`."""
    fanout = ctx.num("fanout", 2)
    fail = ctx.num("fail", 6)
    step = max(0.2, ctx.num("step", 1.0))
    asks = ctx.num("asks", 0)
    live = []
    top = [0]
    t0 = ctx.elapsed()

    def spawn(owner, label, level):
        task = "Audit the %s list (%s) and report duplicates" % (ctx.rng.choice(content.AREAS).lower(), label)
        child = owner.spawn(label, task)
        cctx = owner.child(child)
        life = max(8.0, ctx.rng.uniform(0.35, 1.0) * max(8.0, dur - (ctx.elapsed() - t0)))
        live.append({"ctx": cctx, "thread": child, "owner": owner, "end": ctx.elapsed() + life, "steps": 0,
                     "level": level, "kids": []})
        return live[-1]

    while True:
        now = ctx.elapsed()
        if top[0] < count and (top[0] == 0 or int((now - t0) / step) >= top[0] * 2):
            top[0] += 1
            entry = spawn(ctx, "Worker %02d" % top[0], 1)
            if depth > 1 and top[0] % 5 == 0:
                _nest(ctx, entry, spawn, fanout, depth, "%02d" % top[0])
        for kid in list(live):
            if "done" in kid:
                continue
            c = kid["ctx"]
            if ctx.elapsed() >= kid["end"] and all("done" in x for x in kid["kids"]):
                status = "errored" if ctx.rng.randint(1, 100) <= fail else "completed"
                text = "%s finished after %d steps: %s" % (kid["thread"].nickname, kid["steps"],
                                                           "a check failed" if status == "errored" else "no duplicates found")
                for _ in c.say(text, final=True, stream=False):
                    pass
                c.end_child(kid["thread"], status, text)
                kid["done"] = True
                owner = kid["owner"]
                owner.server.item_completed(owner.turn, owner.thread, owner.wait_call([kid["thread"]], True))
                continue
            kid["steps"] += 1
            s = kid["steps"]
            if asks and s % (asks * 5) == 0:
                yield from c.run(ask=True, reason="Run the benchmark in %s" % kid["thread"].nickname, line_delay=0)
            elif s % 3 == 0:
                for _ in c.run(line_delay=0):
                    pass
            elif s % 3 == 1:
                for _ in c.think(1, stream=False):
                    pass
            else:
                for _ in c.say("Step %d: %s " % (s, content.sentence(ctx.rng, 10)), stream=False):
                    pass
        if top[0] >= count and all("done" in k for k in live):
            break
        yield Sleep(step)


def _nest(ctx, entry, spawn, fanout, depth, label):
    if entry["level"] >= depth:
        return
    for j in range(1, fanout + 1):
        sub = spawn(entry["ctx"], "Helper %s.%d" % (label, j), entry["level"] + 1)
        entry["kids"].append(sub)
        if sub["level"] < depth and j % 2 == 1:
            _nest(ctx, sub, spawn, fanout, depth, "%s.%d" % (label, j))


def pressure(ctx, rest):
    k = ctx.num("k", 1)
    yield from ctx.think(1)
    for j in range(1 + k % 3):
        yield from ctx.run(line_delay=0.1)
    body = content.section(ctx.rng, k) if k % 2 == 0 else "Round %d: 500 operations, identity and duplicate checks pass.\n" % k
    yield from ctx.say(body, final=True)


def tools(ctx, rest):
    n = ctx.num("count", 8)
    yield from ctx.think(1)
    for k in range(n):
        roll = k % 6
        if roll == 4:
            yield from ctx.edit(ctx.rng.randint(1, 2))
        elif roll == 5:
            yield from ctx.tool("web" if k % 12 == 5 else "mcp")
        else:
            yield from ctx.run()
    yield from ctx.say("Ran %d tools." % n, final=True)


def plan(ctx, rest):
    steps = content.plan_steps(ctx.rng, max(1, ctx.num("steps", 5)))
    yield from ctx.think(1)
    for i in range(len(steps)):
        ctx.plan(steps, i, "Working step by step." if i == 0 else None)
        yield from ctx.run()
        yield from ctx.say("Step %d done: %s. " % (i + 1, steps[i]))
    ctx.plan(steps, len(steps))
    yield from ctx.say("All %d steps are done." % len(steps), final=True)


def patch(ctx, rest):
    files = max(1, ctx.num("files", 3))
    yield from ctx.think(1)
    yield from ctx.edit(files)
    yield from ctx.say("Edited %d file%s; the rows now keep one identity across pages." % (files, "" if files == 1 else "s"),
                       final=True)


def ask(ctx, rest):
    kind = ctx.word("kind", "exec")
    yield from ctx.think(1)
    if kind in ("patch", "edit", "file"):
        decision = yield from ctx.edit(2, ask=True)
    elif kind in ("permissions", "network", "perm"):
        rid = ctx.server.request_permissions(ctx.turn, ctx.thread, rest or "Reach registry.npmjs.org to install the bench tool")
        decision = yield _answer(rid)
        if decision in ("accept", "acceptForSession"):
            yield from ctx.run("npm install --no-save list-bench", None, 0)
    elif kind in ("question", "input"):
        rid = ctx.server.request_question(ctx.turn, ctx.thread, rest or "Which list should I stress first?",
                                          ["Sidebar", "Feed", "Agent chats"])
        decision = yield _answer(rid)
        if decision:
            yield from ctx.say("You picked %s; the stress run starts there." % decision, final=True)
        else:
            yield from ctx.say("No answer, so the stress run starts with the sidebar.", final=True)
        return
    else:
        cmd = rest or "cargo bench -p cmux-sidebar --bench list_diff"
        decision = yield from ctx.run(cmd, "    Finished bench profile in 4.12s\nlist_diff/500  time: [3.91 ms 3.96 ms 4.02 ms]\n",
                                      0, ask=True, reason="Run %s outside the sandbox" % cmd.split()[0])
    said = {"accept": "approved", "acceptForSession": "approved for this session", "decline": "declined",
            "cancel": "cancelled"}.get(decision, decision)
    yield from ctx.say("The request was %s." % said, final=True)


def _answer(rid):
    from .core import Answer
    return Answer(rid)


def goal(ctx, rest):
    """`goal: <objective>` (the stress prompt; `/goal` itself is Codex's command)."""
    objective = (rest or "Keep the list stress run green").strip()
    ctx.server.set_goal(ctx.thread, {"objective": objective, "status": "active"})
    yield from ctx.say("Goal set: %s" % objective, final=True)


def goal_work(ctx, rest):
    """A turn Codex starts for an active goal: works on it, then reports the goal complete."""
    name, params, tail = parse(ctx.thread.goal["objective"] if ctx.thread.goal else "", {})
    if name != "chat":
        ctx.p.update(params)
        yield from RUN[name](ctx, tail)
    else:
        yield from busy_short(ctx)
    g = ctx.thread.goal
    if g and g.get("status") == "active" and ctx.p.get("goal_keep") in (None, "", "0"):
        ctx.server.set_goal(ctx.thread, dict(g, status="complete"))


def busy_short(ctx):
    yield from ctx.think(1)
    yield from ctx.run()
    yield from ctx.say("Worked toward the goal: %s" % content.sentence(ctx.rng, 12), final=True)


USAGE_LIMIT = ("You've hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit "
               "https://chatgpt.com/codex/settings/usage to purchase more credits or try again at %s.")


def reset_text(hours):
    t = time.localtime(time.time() + hours * 3600)
    day = t.tm_mday
    suffix = "th" if 11 <= day <= 13 else {1: "st", 2: "nd", 3: "rd"}.get(day % 10, "th")
    hour = t.tm_hour % 12 or 12
    return "%s %d%s, %d %d:%02d %s" % (time.strftime("%b", t), day, suffix, t.tm_year, hour, t.tm_min,
                                      "AM" if t.tm_hour < 12 else "PM")


def usage_limit(ctx, rest):
    hours = ctx.num("resets", 96.0)  # hours to the reset; acpmux holds the chat until then
    ctx.server.rate_limits(100.0, time.time() + hours * 3600)
    ctx.turn.failure = {"message": USAGE_LIMIT % reset_text(hours), "codexErrorInfo": "usageLimitExceeded",
                        "additionalDetails": None}
    return
    yield


ERRORS = {
    "fatal": ("unexpected status 500 Internal Server Error: an error occurred while processing your request",
              {"responseStreamDisconnected": {"httpStatusCode": 500}}, None),
    "capacity": ("Selected model is at capacity. Please try a different model.", "serverOverloaded",
                 "Selected model is at capacity."),
    "auth": ("401 Unauthorized: your access token could not be refreshed. Please log out and sign in again "
             "(codex logout && codex login).", "unauthorized", None),
}


def error(ctx, rest):
    kind = ctx.word("kind", "fatal")
    if kind == "stream":
        yield from ctx.say("Starting the check. ")
        for attempt in range(1, 3):
            ctx.server.error_notice(ctx.turn, ctx.thread, "Reconnecting... %d/5" % attempt,
                                    "stream disconnected before completion", True)
            yield Sleep(0.4)
        yield from ctx.say("Reconnected; the check passed.", final=True)
        return
    if kind == "capacity":
        for attempt in range(1, 4):
            ctx.server.error_notice(ctx.turn, ctx.thread, "Reconnecting... %d/5" % attempt, "Selected model is at capacity.", True)
            yield Sleep(0.3)
    message, info, details = ERRORS.get(kind, ERRORS["fatal"])
    ctx.server.error_notice(ctx.turn, ctx.thread, message, details, False)
    ctx.turn.failure = {"message": message, "codexErrorInfo": info, "additionalDetails": details}


def md(ctx, rest):
    n = ctx.num("sections", 10)
    yield from ctx.think(1)
    body = "# Long answer, %d sections\n\n" % n + "".join(content.section(ctx.rng, k) for k in range(1, n + 1))
    yield from ctx.say(body + "Done: all sections streamed.\n", final=True, chunk=40, delay=0.03)


def flood(ctx, rest):
    n = ctx.num("chunks", 500)
    item = {"type": "agentMessage", "id": ctx.item_id("msg"), "text": "", "phase": "final_answer"}
    ctx.started(item)
    text = []
    for k in range(n):
        piece = "tok%05d " % k
        text.append(piece)
        ctx.server.delta(ctx.turn, ctx.thread, "agentMessage", item["id"], piece, {})
        if k % 100 == 99:
            yield Sleep(0)
    text.append("\nflood done")
    ctx.server.delta(ctx.turn, ctx.thread, "agentMessage", item["id"], "\nflood done", {})
    item["text"] = "".join(text)
    ctx.completed(item)
    ctx.turn.last_message = item["text"]
    ctx.spend(len(item["text"]))


def seq(ctx, rest):
    n = ctx.num("count", 200)
    text = "".join("%d|" % k for k in range(1, n + 1)) + " seq-end"
    pieces = ["%d|" % k for k in range(1, n + 1)] + [" seq-end"]
    item = {"type": "agentMessage", "id": ctx.item_id("msg"), "text": "", "phase": "final_answer"}
    ctx.started(item)
    for p in pieces:
        ctx.server.delta(ctx.turn, ctx.thread, "agentMessage", item["id"], p, {})
        yield Sleep(0.02)
    item["text"] = text
    ctx.completed(item)
    ctx.turn.last_message = text
    ctx.spend(len(text))


def long(ctx, rest):
    secs = ctx.num("duration", 60)
    item = {"type": "agentMessage", "id": ctx.item_id("msg"), "text": "", "phase": "final_answer"}
    ctx.started(item)
    out = []
    for k in range(secs):
        piece = "[%ds] " % (k + 1)
        out.append(piece)
        ctx.server.delta(ctx.turn, ctx.thread, "agentMessage", item["id"], piece, {})
        yield Sleep(1.0)
    out.append("long-done")
    ctx.server.delta(ctx.turn, ctx.thread, "agentMessage", item["id"], "long-done", {})
    item["text"] = "".join(out)
    ctx.completed(item)
    ctx.turn.last_message = item["text"]


def think(ctx, rest):
    n = ctx.num("lines", 12)
    item = {"type": "reasoning", "id": ctx.item_id("rs"), "summary": [], "content": []}
    ctx.started(item)
    for k in range(1, n + 1):
        line = "Thought line %d: checking the next part of the plan.\n" % k
        item["summary"].append(line)
        ctx.server.delta(ctx.turn, ctx.thread, "reasoning", item["id"], line, {"summaryIndex": 0})
        yield Sleep(0.5)
    ctx.completed(item)
    yield from ctx.say("Thought it through.", final=True)


def until_cancel(ctx, rest):
    yield from ctx.say("running ")
    t_end = ctx.num("duration", 3600)
    while ctx.elapsed() < t_end:
        yield Sleep(1.0)


def echo(ctx, rest):
    yield from ctx.say(rest or "echo", final=True, stream=False)


def turns_done(ctx, rest):
    yield from ctx.say("ok", final=True, stream=False)


def compact(ctx, rest):
    ctx.compact()
    yield Sleep(0.2)


RUN = {"chat": chat, "busy": busy, "subagents": subagents, "pressure": pressure, "tools": tools, "plan": plan,
       "patch": patch, "ask": ask, "goal": goal, "usage-limit": usage_limit, "error": error, "md": md,
       "flood": flood, "seq": seq, "long": long, "think": think, "until-cancel": until_cancel, "echo": echo,
       "turns-done": turns_done, "compact": compact}


def help_text():
    lines = ["Scenarios (the prompt's first word; `key=value` words or bare numbers set knobs):"]
    for name, (pos, desc) in SCENARIOS.items():
        args = " ".join("[%s]" % p for p in pos)
        lines.append("  %-13s %-22s %s" % (name, args, desc))
    lines.append("Knobs for every scenario: seed, speed, chunk (chars), delay (ms), size, tools, asks, "
                 "subagents, depth, fanout, rate (rounds/min).")
    return "\n".join(lines)
