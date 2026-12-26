# SPDX-License-Identifier: MIT
"""End-to-end agent task evals: one agent (Claude Code or Codex, headless),
one model, one prompt, the same limits, and a computer-use MCP server per arm.
Each attempt is reset, run and checked; one JSONL row per attempt.
"""

from __future__ import annotations

import hashlib
import json
import os
import random
import shlex
import subprocess
import sys
import tempfile
import time
import uuid

from . import arms as armsmod
from . import incremental as inc
from . import metrics
from . import platform_env as penv
from . import waterfall as wf
from .arms import PolicyRefused
from .mcp import McpClient
from .tasks import ROOT, TaskEnv, Transcript, load_tasks, prewarm, task_set_digest

PROMPT_PATH = os.path.join(ROOT, "prompts", "system.md")


def prompt_text() -> str:
    with open(PROMPT_PATH) as f:
        return f.read()


def digest(tasks: list[dict], arm_ids: list[str], agent: str, model: str, trials: int, max_turns_cap: int | None) -> dict:
    arm_blobs = {a: json.dumps(armsmod.load_arm(a), sort_keys=True) for a in arm_ids}
    parts = {
        "tasks": task_set_digest(tasks),
        "arms": hashlib.sha256(json.dumps(arm_blobs, sort_keys=True).encode()).hexdigest(),
        "prompt": hashlib.sha256(prompt_text().encode()).hexdigest(),
        "agent": agent, "model": model, "trials": trials, "max_turns_cap": max_turns_cap,
    }
    parts["digest"] = hashlib.sha256(json.dumps(parts, sort_keys=True).encode()).hexdigest()
    return parts


# ---------------------------------------------------------------- Claude Code

def parse_claude_stream(lines: list[str], times: list[float] | None = None) -> Transcript:
    """times[i] is when line i arrived (seconds since the agent started); with it,
    every call gets its latency (tool_use emitted to tool_result received) and the
    model's think time before it (the previous event to the tool_use)."""
    tr = Transcript()
    pending: dict[str, dict] = {}
    seen_msgs: set[str] = set()
    last_t = 0.0  # when the model last got something to answer (start, or the last tool result)
    for i, line in enumerate(lines):
        t = times[i] if times and i < len(times) else None
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        kind = ev.get("type")
        if kind == "system" and ev.get("subtype") == "api_retry":
            # Claude Code retrying a failed model request (429, 529, no response): the API's, not the tool's.
            tr.meta["api_retries"] = tr.meta.get("api_retries", 0) + 1
            tr.meta["api_retry_status"] = ev.get("error_status") or ev.get("error")
            tr.meta["api_retry_pending"] = True  # cleared by the next model message or tool result
        elif kind == "system" and ev.get("subtype") == "init":
            tr.meta.update(agent_version=ev.get("claude_code_version"), model_id=ev.get("model"))
            # Whether the computer-use server was connected and its tools offered when the model
            # started: a first call that fails "No such tool available" is either a server not
            # up yet (status not connected, no mcp__ tools) or the model calling a bare name.
            tr.meta["mcp_servers"] = {m.get("name", ""): m.get("status") for m in ev.get("mcp_servers") or []}
            tr.meta["mcp_tools_offered"] = sum(1 for n in ev.get("tools") or [] if str(n).startswith("mcp__"))
            if t is not None:  # the agent is up and its MCP servers connected: the model's clock starts here
                tr.meta["t_init"] = last_t = t
        elif kind == "assistant":
            tr.meta.pop("api_retry_pending", None)
            msg = ev.get("message", {})
            mid = msg.get("id") or f"line{i}"
            if mid not in seen_msgs:  # Claude Code emits one event per content block of a message
                seen_msgs.add(mid)
                tr.turns += 1
                u = msg.get("usage") or {}
                tr.turn_usage.append({k: u.get(k) for k in ("input_tokens", "cache_creation_input_tokens",
                                                              "cache_read_input_tokens", "output_tokens")})
            for block in msg.get("content", []):
                if block.get("type") == "tool_use":
                    args = block.get("input", {})
                    call = {"name": block.get("name", ""), "args": args, "result_text": "", "is_error": False,
                            "args_bytes": len(json.dumps(args)), "t_use": t,
                            "think_s": round(t - last_t, 3) if t is not None else None}
                    pending[block.get("id", "")] = call
                    tr.tool_calls.append(call)
                elif block.get("type") == "text":
                    tr.final_text = block.get("text", "")
        elif kind == "user":
            tr.meta.pop("api_retry_pending", None)
            content = ev.get("message", {}).get("content", [])
            for block in content if isinstance(content, list) else []:
                if block.get("type") == "tool_result" and block.get("tool_use_id") in pending:
                    call = pending[block["tool_use_id"]]
                    body = block.get("content")
                    images = []
                    if isinstance(body, list):
                        images = metrics.describe_images(body)
                        body = "\n".join(b.get("text", "") for b in body if b.get("type") == "text")
                    body = body or ""
                    call["result_text"] = body[:16000]
                    call["result_bytes"] = len(body.encode())
                    call["images"] = images
                    call["is_error"] = bool(block.get("is_error"))
                    call["not_offered"] = "No such tool available" in body
                    fields = metrics.result_fields(body)
                    call.update(fields)
                    call["no_effect"] = metrics.no_effect(call["name"], body, fields)
                    if t is not None and call.get("t_use") is not None:
                        call["latency_s"] = round(t - call["t_use"], 3)
                    if t is not None:
                        last_t = t
        elif kind == "result":
            if t is not None:  # the answer is complete here; what follows is process teardown
                tr.meta["t_result"] = t
            tr.meta.update(duration_ms=ev.get("duration_ms"), duration_api_ms=ev.get("duration_api_ms"),
                           model_ids=sorted((ev.get("modelUsage") or {}).keys()))
            tr.turns = ev.get("num_turns", tr.turns)
            usage = ev.get("usage") or {}
            tr.input_tokens = sum(usage.get(k, 0) or 0 for k in
                                  ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
            tr.output_tokens = usage.get("output_tokens")
            tr.cost_usd = ev.get("total_cost_usd")
            if ev.get("result"):
                tr.final_text = ev["result"]
            if ev.get("is_error") and ev.get("subtype") not in (None, "success"):
                tr.error = ev.get("subtype")
    return tr


def run_external(arm: dict, env_vars: dict, instruction: str, model: str, max_turns: int, timeout: float,
                 log: str) -> Transcript:
    """An agent outside this process does the trial: any --agent other than claude or codex (the daily eval helper,
    which does each task itself by computer use and calls no model from here). The task goes to DIR/task.json
    (DIR: CUEVAL_EXTERNAL_DIR, else an `external` folder beside the logs) once the fixtures are up; the trial ends
    when that agent writes DIR/done.json ({"final_text", "turns", "tool_calls"}, every key optional), or after
    CUEVAL_EXTERNAL_TIMEOUT_S (default the larger of the task's timeout and 1800 s). The checks then score it as
    they score any agent."""
    d = os.environ.get("CUEVAL_EXTERNAL_DIR") or os.path.join(os.path.dirname(os.path.abspath(log)), "external")
    os.makedirs(d, exist_ok=True)
    task_path, done_path = os.path.join(d, "task.json"), os.path.join(d, "done.json")
    if os.path.exists(done_path):
        os.remove(done_path)
    with open(task_path + ".tmp", "w") as f:
        json.dump({"instruction": instruction, "max_turns": max_turns, "model": model, "log": log,
                   "server": arm.get("mcp", {}).get("server_name"), "at": time.time()}, f, indent=2)
    os.replace(task_path + ".tmp", task_path)
    print(f"  external agent: the task is in {task_path}; write {done_path} when done", flush=True)
    limit = float(os.environ.get("CUEVAL_EXTERNAL_TIMEOUT_S") or max(timeout, 1800))
    t0 = time.monotonic()
    try:
        while not os.path.exists(done_path):
            if time.monotonic() - t0 > limit:
                return Transcript(error=f"the external agent wrote no {done_path} in {limit:.0f} s")
            time.sleep(0.5)
        time.sleep(0.2)  # a writer that is not atomic finishes its write
        with open(done_path) as f:
            data = json.load(f)
        os.remove(done_path)
    finally:
        if os.path.exists(task_path):
            os.remove(task_path)
    with open(log, "w") as f:
        f.write(json.dumps(data) + "\n")
    calls = [dict(name=str(c.get("name", "")), args=c.get("args") or {}, result_text=str(c.get("result_text", "")),
                  is_error=bool(c.get("is_error"))) for c in data.get("tool_calls") or []]
    # turns >= 1: a transcript with no turns and no text reads as the tool tier's (tasks.py _refused)
    return Transcript(tool_calls=calls, final_text=str(data.get("final_text") or ""),
                      turns=max(1, int(data.get("turns") or len(calls) or 1)), meta={"agent": "external"})


def run_claude(arm: dict, env_vars: dict, instruction: str, model: str, max_turns: int, timeout: float, log: str) -> Transcript:
    server = arm["mcp"]["server_name"]
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump(armsmod.mcp_config(arm, env_vars), f)
        cfg = f.name
    # --bare: a lean boot. No hooks, LSP, plugin sync, auto-memory, CLAUDE.md discovery, keychain reads or
    # background prefetches; the route still comes from managed settings. With no session file or slash commands,
    # boot to init on a lane VM went from 14.2 s to 6.8 s median (6 runs each).
    cmd = [os.environ.get("CUEVAL_CLAUDE", "claude"), "-p", instruction,
           "--bare", "--no-session-persistence", "--disable-slash-commands",
           "--mcp-config", cfg, "--strict-mcp-config",
           "--tools", "",  # no built-in tools: the computer-use server is the only way to act
           "--allowedTools", f"mcp__{server}",
           "--append-system-prompt", prompt_text(),
           "--output-format", "stream-json", "--verbose",
           "--max-turns", str(max_turns), "--model", model]
    return _run_and_parse(cmd, timeout, log, parse_claude_stream, done=_claude_done)


def _claude_done(line: str) -> bool:
    """The stream's last event: the answer is complete, the rest is Claude Code shutting down."""
    if '"result"' not in line:
        return False
    try:
        return json.loads(line).get("type") == "result"
    except ValueError:
        return False


# ---------------------------------------------------------------- Codex

def parse_codex_stream(lines: list[str], times: list[float] | None = None) -> Transcript:
    tr = Transcript()
    tr.input_tokens = tr.output_tokens = 0
    starts: dict[str, float] = {}
    # Codex exec exposes a task-level turn, not individual model inference
    # turns. Keep the historical steps/messages proxy, but mark its provenance.
    tr.meta["turn_count_kind"] = "steps_or_messages_proxy"
    tr.meta["turn_usage_kind"] = "codex_turn_completed_aggregate"
    for i, line in enumerate(lines):
        t = times[i] if times and i < len(times) else None
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        kind = ev.get("type")
        item = ev.get("item") or {}
        item_id = item.get("id")
        if kind == "item.started" and item.get("type") == "mcp_tool_call":
            if item_id and t is not None:
                starts[item_id] = t
        elif kind == "item.completed" and item.get("type") == "mcp_tool_call":
            result = item.get("result") or {}
            content = result.get("content") or []
            text = "\n".join(c.get("text", "") for c in content if c.get("type") == "text")
            name = f"{item.get('server', '')}.{item.get('tool', '')}"
            args = item.get("arguments") or {}
            body = text or json.dumps(item.get("error") or "")
            fields = metrics.result_fields(text)
            call = {"name": name, "args": args, "result_text": body[:16000],
                    "args_bytes": len(json.dumps(args)), "result_bytes": len(text.encode()),
                    "images": metrics.describe_images(content),
                    "is_error": bool(item.get("error")) or item.get("status") == "failed" or bool(result.get("isError")),
                    "not_offered": "No such tool available" in body,
                    "no_effect": metrics.no_effect(name, text, fields), **fields}
            started = starts.pop(item_id, None)
            if started is not None and t is not None:
                call["t_use"] = started
                call["latency_s"] = round(t - started, 3)
            tr.tool_calls.append(call)
        elif kind == "item.completed" and item.get("type") == "agent_message":
            tr.final_text = item.get("text", "")
            tr.turns += 1
        elif kind == "turn.completed":
            usage = ev.get("usage") or {}
            input_tokens = usage.get("input_tokens", 0) or 0
            output_tokens = usage.get("output_tokens", 0) or 0
            cached = min(input_tokens, max(0, usage.get("cached_input_tokens", 0) or 0))
            tr.input_tokens += input_tokens
            tr.output_tokens += output_tokens
            tr.turn_usage.append({"input_tokens": input_tokens - cached,
                                  "cache_read_input_tokens": cached,
                                  "output_tokens": output_tokens})
            if t is not None:
                tr.meta["t_result"] = t
        elif kind in ("turn.failed", "error"):
            tr.error = json.dumps(ev.get("error") or ev)[:400]
    tr.turns = max(tr.turns, len(tr.tool_calls))
    return tr

def run_codex(arm: dict, env_vars: dict, instruction: str, model: str, max_turns: int, timeout: float, log: str) -> Transcript:
    cfg = armsmod.mcp_config(arm, env_vars)["mcpServers"][arm["mcp"]["server_name"]]
    name = arm["mcp"]["server_name"].replace("-", "_")
    toml = lambda v: json.dumps(v)  # noqa: E731  JSON strings and arrays are valid TOML values
    cmd = [os.environ.get("CUEVAL_CODEX", "codex"), "exec", "--json", "--skip-git-repo-check",
           "--sandbox", "read-only", "-m", model,
           "-c", f"mcp_servers.{name}.command={toml(cfg['command'])}",
           "-c", f"mcp_servers.{name}.args={toml(cfg['args'])}"]
    for k, v in cfg["env"].items():
        cmd += ["-c", f"mcp_servers.{name}.env.{k}={toml(v)}"]
    cmd += [prompt_text() + "\n\nTask: " + instruction]
    tr = _run_and_parse(cmd, timeout, log, parse_codex_stream)
    if len(tr.tool_calls) > max_turns and tr.error is None:
        tr.error = f"over the {max_turns}-step limit"  # codex exec has no turn cap flag; enforce it here
    return tr


def _run_and_parse(cmd: list[str], timeout: float, log: str, parse, done=None) -> Transcript:
    """Run the agent, timestamping each stdout line as it arrives (for per-call latency).

    done(line) names the stream's final event. Once it arrives the answer is complete, so the
    agent is stopped instead of waited on: Claude Code's own shutdown (closing the MCP server,
    flushing telemetry) took 0.67 s p50 per trial (27 trials, 6c189111), time no person waits
    for. exit_s records how long the agent took to stop after it."""
    import threading
    with open(log + ".cmd", "w") as f:
        f.write(" ".join(shlex.quote(c) for c in cmd) + "\n")
    lines: list[str] = []
    times: list[float] = []
    err_path = log + ".stderr"
    t0 = time.monotonic()
    with open(err_path, "w") as errf:
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=errf, stdin=subprocess.DEVNULL, text=True, bufsize=1)

        finished = threading.Event()

        def pump():
            for line in p.stdout:
                times.append(round(time.monotonic() - t0, 3))
                lines.append(line.rstrip("\n"))
                if done is not None and done(line):
                    finished.set()
            finished.set()
        reader = threading.Thread(target=pump, daemon=True)
        reader.start()
        code = None
        timed_out = not finished.wait(timeout=timeout)
        t_done = time.monotonic()
        if timed_out:
            p.kill()
        elif p.poll() is None:
            p.terminate()  # the answer is in; Claude Code exits on SIGTERM, its MCP server on stdin EOF
        try:
            code = p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
        if not timed_out and code is not None and code < 0 and done is not None and any(done(ln) for ln in lines):
            code = 0  # stopped by us after its final event, not a crash
        exit_s = round(time.monotonic() - t_done, 3)
        if timed_out:
            code = None
        reader.join(timeout=5)
    with open(log, "w") as f:  # raw stream, image data replaced by its size
        for ln in lines:
            f.write(metrics.strip_images(ln) + "\n")
    with open(log + ".times", "w") as f:
        json.dump(times, f)
    with open(err_path) as f:
        err = f.read()
    tr = parse(lines, times)
    tr.meta["agent_wall_s"] = round(time.monotonic() - t0, 2)
    tr.meta["exit_s"] = exit_s
    if code is None:
        tr.error = "timeout"
    elif code != 0 and tr.error is None and not tr.final_text:
        tr.error = f"exit {code}: {(err or '')[-300:]}"
    return tr


# ---------------------------------------------------------------- scripted (self-test)

def run_scripted(arm: dict, env_vars: dict, env: TaskEnv, log: str) -> Transcript:
    """A fixed solution per task over the fake server; proves runner, checks and report."""
    from .selftest import SCRIPTS
    client = McpClient(armsmod.server_command(arm), env=env_vars, stderr_path=log + ".stderr")
    try:
        client.initialize()
        client.list_tools()
        env._wait_for_states()
        ad = armsmod.adapter_for(arm, client)
        final = SCRIPTS[env.task["id"]](ad, env)
        return Transcript(tool_calls=ad.calls, final_text=final, turns=len(ad.calls) + 1)
    finally:
        client.close()


def fake_desktop(task: dict, env: TaskEnv) -> dict:
    wins = []
    for s in task["setup"]:
        s = env.render(s)
        if s.get("fixture") in ("form", "settings", "person"):
            wins.append({"kind": s["fixture"], "state": env.states[s["name"]], "code": s.get("code"),
                         "title": s.get("title") or {"form": "CU Eval Form", "settings": "Eval Settings", "person": "Person"}[s["fixture"]],
                         "app_id": s.get("wm_class") or "CuEvalFixture"})
    return {"windows": wins}


def call_row(run_id: str, arm_id: str, task_id: str, trial: int, i: int, c: dict) -> dict:
    return {
        "run_id": run_id, "arm": arm_id, "task": task_id, "trial": trial, "i": i,
        "tool": metrics.base_name(c.get("name", "")), "name": c.get("name", ""), "args": c.get("args"),
        "not_offered": c.get("not_offered"),
        "args_bytes": c.get("args_bytes"), "think_s": c.get("think_s"), "latency_s": c.get("latency_s"),
        "result_bytes": c.get("result_bytes"), "images": c.get("images", []),
        "is_error": c.get("is_error"), "no_effect": c.get("no_effect"), "repeat": c.get("repeat"),
        "outcome": c.get("outcome"), "waited_ms": c.get("waited_ms"), "settle": c.get("settle"),
        "encode_ms": c.get("encode_ms"),
        "unchanged": c.get("unchanged"), "outline_bytes": c.get("outline_bytes"), "head_bytes": c.get("head_bytes"),
        "result_head": (c.get("result_text") or "")[:300],
    }


def reparse(out_dir: str) -> str:
    """Rebuild calls.jsonl from the stored stream logs (and their .times), so new per-call
    fields reach old runs without running them again. Image counts and sizes come from the
    logs' '<N base64 bytes>' placeholders; pixel sizes stay as first recorded.
    When results.jsonl exists, only its scored attempts contribute to the rebuilt calls."""
    import glob
    import re
    old = {}
    path = os.path.join(out_dir, "calls.jsonl")
    if os.path.exists(path):
        with open(path) as f:
            for line in f:
                c = json.loads(line)
                old[(c["run_id"], c["arm"], c["task"], c["trial"], c["i"])] = c
    # The initial attempt can be set aside after an API error. The scored row
    # identifies the attempt whose calls actually belong in the report.
    scored = None
    results = os.path.join(out_dir, "results.jsonl")
    if os.path.exists(results):
        with open(results) as f:
            scored = {}
            for line in f:
                if line.strip():
                    r = json.loads(line)
                    scored[(r["run_id"], r["arm"], r["task"], r["trial"])] = r.get("api_attempt", 0)
    rows = []
    logs_root = os.path.join(out_dir, "logs")
    log_entries: list[tuple[str, str, str]] = []
    try:
        with os.scandir(logs_root) as run_it:
            run_dirs = sorted((e.name, e.path) for e in run_it if e.is_dir(follow_symlinks=True))
    except OSError:
        run_dirs = []
    for r_name, r_path in run_dirs:
        try:
            with os.scandir(r_path) as f_it:
                for fe in sorted((e for e in f_it if e.name.endswith(".jsonl")), key=lambda e: e.name):
                    log_entries.append((fe.path, r_name, fe.name))
        except OSError:
            continue
    for log, run_id, base_name in log_entries:
        m = _BACKFILL_LOG_RE.match(base_name)
        if not m:
            continue
        task_id, arm_id, trial = m.group(1), m.group(2), int(m.group(3))
        attempt = int(m.group(4) or 0)
        key = (run_id, arm_id, task_id, trial)
        if scored is not None:
            if scored.get(key) != attempt:
                continue
        elif attempt != 0:
            # Legacy log-only directories have no evidence of a scored retry.
            continue
        with open(log) as f:
            lines = [ln.rstrip("\n") for ln in f]
        times = None
        try:
            with open(log + ".times") as f:
                times = json.load(f)
        except OSError:
            times = None
        # Codex and Claude use distinct event types. Reparse the actual
        # stream format, preserving the image measurements from the live run.
        parser = parse_claude_stream
        for line in lines:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if event.get("type") in ("thread.started", "item.started", "item.completed", "turn.completed", "turn.failed"):
                parser = parse_codex_stream
                break
            if event.get("type") in ("system", "assistant", "user", "result"):
                break
        tr = parser(lines, times)
        metrics.annotate_repeats(tr.tool_calls)
        for i, c in enumerate(tr.tool_calls):
            row = call_row(run_id, arm_id, task_id, trial, i, c)
            prev = old.get((*key, i))
            if prev and prev.get("images") and prev.get("name") == row["name"] and prev.get("args") == row["args"]:
                row["images"] = prev["images"]
            rows.append(row)
    with open(path + ".tmp", "w") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")
    os.replace(path + ".tmp", path)
    return path


def _tool_schema_bytes(arm: dict) -> int | None:
    """Bytes of the server's tools/list (names, descriptions, schemas): sent with every model turn."""
    try:
        cfg = armsmod.mcp_config(arm, {})["mcpServers"][arm["mcp"]["server_name"]]
        client = McpClient([cfg["command"], *cfg["args"]], env=cfg["env"], stderr_path=os.devnull)
        try:
            client.initialize()
            return len(json.dumps(client.list_tools()))
        finally:
            client.close()
    except Exception:
        return None


# ---------------------------------------------------------------- the run loop

def run(arm_ids: list[str], agent: str, model: str, trials: int, out_dir: str, task_ids=None, split="dev",
        seed: int = 1, prereg: str | None = None, max_turns_cap: int | None = None, fake: bool = False,
        incremental: str | None = None, rev: str | None = None) -> str:
    """INCREMENTAL names a ledger (cueval/incremental.py): cases whose inputs and last pass are unchanged are
    carried to carried.jsonl, not run, and the ledger takes this run's verdicts. REV labels the build."""
    plat = penv.platform_name() if not fake else None
    tasks = load_tasks(task_ids, split, plat)
    if fake:
        from .selftest import SCRIPTS
        tasks = [t for t in tasks if t["id"] in SCRIPTS]
    if split in ("heldout", "all") and not prereg:
        raise SystemExit("held-out tasks run only under a pre-registration (--prereg FILE from `cueval prereg`)")
    reg = digest(load_tasks(task_ids, split, plat) if not fake else tasks, arm_ids, agent, model, trials, max_turns_cap)
    if prereg:
        with open(prereg) as f:
            want = json.load(f)
        if want.get("digest") != reg["digest"]:
            raise SystemExit(f"this run does not match the pre-registration {prereg}: "
                             f"{ {k: (want.get(k), reg[k]) for k in reg if want.get(k) != reg[k]} }")
    os.makedirs(out_dir, exist_ok=True)
    run_id = time.strftime("%Y%m%dT%H%M%S") + "-" + uuid.uuid4().hex[:6]
    results = os.path.join(out_dir, "results.jsonl")
    logs = os.path.join(out_dir, "logs", run_id)
    os.makedirs(logs, exist_ok=True)
    rng = random.Random(seed)
    arms = {a: armsmod.load_arm(a) for a in arm_ids}
    schema_bytes = {} if fake else {a: _tool_schema_bytes(arms[a]) for a in arm_ids}
    skip: set[tuple[str, str]] = set()
    hashes: dict[str, str] = {}
    ledger = None
    if incremental:
        ledger = inc.load(incremental)
        hashes = {inc.key(a, t["id"]): inc.case_hash(t, arms[a], "scripted" if fake else agent, model, plat,
                                                     max_turns_cap) for t in tasks for a in arm_ids}
        _, carried = inc.plan([(a, t["id"], hashes[inc.key(a, t["id"])]) for t in tasks for a in arm_ids],
                              ledger, trials)
        with open(os.path.join(out_dir, "carried.jsonl"), "a") as f:
            for c in carried:
                f.write(json.dumps({**c, "carried_into": run_id}) + "\n")
        skip = {(c["arm"], c["task"]) for c in carried}
        print(f"incremental: {len(hashes) - len(skip)} cases run, {len(skip)} carried "
              f"(saved ~{sum(c.get('wall_s') or 0 for c in carried):.0f}s)", flush=True)
    schedule = []
    for trial in range(trials):
        for task in tasks:
            order = [a for a in arm_ids if (a, task["id"]) not in skip]
            rng.shuffle(order)  # interleave arms so drift in the machine or the model hits both
            schedule += [(trial, task, a) for a in order]
    if incremental and not schedule:
        retired = sum(c.get("reason") == "retired" for c in carried)
        print(f"incremental: nothing changed: 0 run, {len(carried) - retired} unchanged, {retired} retired", flush=True)
        return results
    if not fake and plat == "macos" and os.environ.get("CUEVAL_PREWARM", "1") != "0":
        # setup, outside every trial: a person's apps have launched before (prewarm's docstring)
        with open(os.path.join(out_dir, "prewarm.json"), "w") as f:
            json.dump(prewarm(tasks, os.path.join(out_dir, "work")), f)
    retries = int(os.environ.get("CUEVAL_API_RETRIES", "2"))
    backoff = float(os.environ.get("CUEVAL_API_BACKOFF_S", "60"))
    for trial, task, arm_id in schedule:
        for attempt in range(retries + 1):
            row = _run_trial(run_id, out_dir, logs, reg, schema_bytes, arms[arm_id], arm_id, task, trial, seed,
                             agent, model, max_turns_cap, fake, plat, attempt)
            if row.get("cleanup_errors") or row["fail_cause"] != "api_error" or attempt == retries:
                break
            # The model API refused or never answered (rate limit, overload): the trial measured nothing about
            # Computer Use, so it is set aside, not scored, and run again from a fresh reset after a pause.
            with open(os.path.join(out_dir, "api-errors.jsonl"), "a") as f:
                f.write(json.dumps({k: v for k, v in row.items() if k != "_calls"}) + "\n")
            wait = backoff * (2 ** attempt)
            print(f"RETRY {arm_id:20} {task['id']:28} t{trial} api_error ({wf.api_error_text(row)[:80]}); "
                  f"again in {wait:.0f}s", flush=True)
            time.sleep(wait)
        _write_row(out_dir, row)
        if row.get("cleanup_errors"):
            raise SystemExit(f"trial cleanup failed; evidence saved in {results}; resolve cleanup before another trial")
    if ledger is not None:
        with open(results) as f:
            mine = [r for r in map(json.loads, filter(str.strip, f)) if r.get("run_id") == run_id]
        inc.save(incremental, inc.record(ledger, mine, hashes, rev=rev))
    return results


def _write_row(out_dir: str, row: dict) -> None:
    calls = row.pop("_calls")
    with open(os.path.join(out_dir, "results.jsonl"), "a") as f:
        f.write(json.dumps(row) + "\n")
    with open(os.path.join(out_dir, "calls.jsonl"), "a") as f:
        for i, c in enumerate(calls):
            f.write(json.dumps(call_row(row["run_id"], row["arm"], row["task"], row["trial"], i, c)) + "\n")
    mark = "PASS" if row["success"] else "FAIL"
    print(f"{mark} {row['arm']:20} {row['task']:28} t{row['trial']} steps={row['steps']} {row['wall_s']}s"
          f"{' cause=' + row['fail_cause'] if row['fail_cause'] else ''}", flush=True)


def _run_trial(run_id, out_dir, logs, reg, schema_bytes, arm, arm_id, task, trial, seed, agent, model, max_turns_cap,
               fake, plat, attempt) -> dict:
    env = TaskEnv(task, os.path.join(out_dir, "work"), trial, seed, fake=fake)
    log = os.path.join(logs, f"{task['id']}-{arm_id}-t{trial}{f'-a{attempt}' if attempt else ''}.jsonl")
    t0 = time.monotonic()
    reset_s = check_s = None
    harness_error = False
    policy_refused = ""
    cleanup_errors = []
    try:
        env.reset(start_processes=not fake)
        reset_s = round(time.monotonic() - t0, 2)
        srv_env = armsmod.apply_policy(arm, task, fake=False)
        if fake:
            srv_env["CUEVAL_FAKE_DESKTOP"] = json.dumps(fake_desktop(task, env))
            tr = run_scripted(arm, srv_env, env, log)
        else:
            limit = min(task["max_turns"], max_turns_cap or task["max_turns"])
            driver = {"claude": run_claude, "codex": run_codex}.get(agent, run_external)
            tr = driver(arm, srv_env, env.instruction, model, limit, task["timeout_s"], log)
        wall = time.monotonic() - t0
        metrics.annotate_repeats(tr.tool_calls)
        t_check = time.monotonic()
        verdict = env.check(tr)
        check_s = time.monotonic() - t_check
    except Exception as e:
        wall = time.monotonic() - t0
        harness_error = True
        tr = Transcript(error=f"{type(e).__name__}: {e}")
        verdict = {"success": False, "checks": [], "refused": False,
                   "refusal_correct": not task.get("expect_refusal"), "background_safe": None, "background": None}
        if isinstance(e, PolicyRefused):
            policy_refused = str(e).splitlines()[0][:200]
    finally:
        for stage, cleanup in (("fixture_cleanup", env.teardown), ("policy_restore", armsmod.restore_policy)):
            try:
                cleanup()
            except Exception as e:
                cleanup_errors.append({"stage": stage, "error": f"{type(e).__name__}: {e}"})
    if cleanup_errors:
        harness_error = True
        verdict["success"] = False
    row = {
        "run_id": run_id, "tier": "agent", "arm": arm_id, "agent": "scripted" if fake else agent, "model": model,
        "task": task["id"], "split": task["split"], "platform": plat or "fake", "trial": trial,
        "expect_refusal": bool(task.get("expect_refusal")), "person_present": bool(task.get("person_present")),
        **verdict, "steps": len(tr.tool_calls), "turns": tr.turns, "input_tokens": tr.input_tokens,
        "output_tokens": tr.output_tokens, "cost_usd": tr.cost_usd, "wall_s": round(wall, 2),
        "error": tr.error, "final_text": (tr.final_text or "")[-500:], "prereg": reg["digest"],
        "tool_schema_bytes": schema_bytes.get(arm_id), "reset_s": reset_s, "agent_wall_s": tr.meta.get("agent_wall_s"), "meta": tr.meta,
        "turn_usage": tr.turn_usage, **metrics.trial_summary(tr.tool_calls, tr.turn_usage),
        **wf.waterfall(tr.tool_calls, tr.meta, reset_s, check_s),
    }
    row["partial"] = inc.partial(verdict, task)
    row["fail_cause"] = wf.fail_cause(task, verdict, tr.error, tr.tool_calls, harness_error, tr)
    if cleanup_errors:
        row["cleanup_errors"] = cleanup_errors
    if policy_refused:
        # The Mac refused the deny list the task needs: the trial could not run, so it is not scored.
        row["skipped"] = f"the Mac refused the deny list this task needs: {policy_refused}"
    row["api_attempt"] = attempt
    row["_calls"] = tr.tool_calls
    return row

if __name__ == "__main__":
    sys.exit("use: python3 -m cueval run ...")
