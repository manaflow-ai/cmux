#!/usr/bin/env python3
"""Chief-sent chats vs composer chats (cmux#74099): how fast each starts and runs.

  logs [--since MS] [IDS...]   Read this machine's acpmux session logs (~/.acpmux/sessions) and
                               print one JSON row per Claude chat: who created it (chief,
                               composer, agent, script), harness/model/effort/mode, spawn and
                               queue delay, time to the first model output, per-call model
                               latency and per-tool latency (median, p90), 429/529 retries and
                               the time they waited, `exit status 143` lines, prompt and context
                               size, whether it took a warm agent (`pool_taken`).
  ab [--runs N] [--paths ...]  Start the same small chat both ways through the acpmux socket and
                               time it: `chief` is an agent's create with `openedForPerson`, as `cmux agents chat new`
                               from a Chief turn makes it (run it inside a chat: its caller token
                               is in the env); `composer` is the pane's (a `_acpmux/prewarm` hint
                               while the person types, then a person-class create);
                               `chief-legacy` reproduces the old agent create without that hint.
                               `chief-turn` and `chief-turn-interactive` simulate Chief's own
                               script-created turn before/after asking for interactive priority.
                               These are ACP transport probes, not UI gesture timings. Runs interleave so both see the same gateway load. Prints one
                               JSON row per run, then median and p90 per path.

Nothing here clicks or reads the screen; `ab` makes real chats (named `bench74099-*`, purge them after) and
spends a few model calls each.
"""
import argparse
import glob
import json
import os
import socket
import sys
import time
import uuid

ROOT = os.path.expanduser(os.environ.get("ACPMUX_HOME", "~/.acpmux"))
SESSIONS = os.path.join(ROOT, "sessions")
PATHS = ("chief", "composer", "chief-legacy", "chief-turn", "chief-turn-interactive")
SOCK = os.environ.get("ACPMUX_SOCKET", os.path.join(ROOT, "acpmux.sock"))
CHIEF_PARTICIPANT = "cmux.chief.participant"
CHIEF_OWNER = "cmux.chief.owner"


def pct(xs, p):
    xs = sorted(x for x in xs if x is not None)
    if not xs:
        return None
    k = (len(xs) - 1) * p
    f = int(k)
    c = min(f + 1, len(xs) - 1)
    return round(xs[f] + (xs[c] - xs[f]) * (k - f))


def origin(s):
    """Who made the chat: `chief` (an agent create whose chat carries a Chief owner), `composer`
    (the person), `agent` (any other agent), `script`, or `unknown`."""
    kind = (s.get("createdBy") or {}).get("kind")
    tags = s.get("tags") or {}
    if kind == "agent":
        return "chief" if CHIEF_OWNER in tags else "agent"
    if kind == "person":
        return "composer"
    return kind or "unknown"


def events(d):
    for f in sorted(glob.glob(os.path.join(d, "events", "*.ndjson"))):
        with open(f) as fh:
            for line in fh:
                try:
                    yield json.loads(line)
                except ValueError:
                    pass


def analyze(sid, root=SESSIONS):
    d = os.path.join(root, sid)
    with open(os.path.join(d, "session.json")) as fh:
        s = json.load(fh)
    co = {c["id"]: c.get("currentValue") for c in s.get("configOptions") or []}
    created = s["createdAt"]
    host = first_turn = first_api = first_out = None
    retries, retry_wait, open_retry, exits143, warm = {}, 0, None, 0, False
    turns, cur, tools, tool_ms, model_ms, req_at = [], None, {}, [], [], None
    prompt_bytes, images = None, 0
    for e in events(d):
        k, at, m = e["kind"], e["at"], e.get("msg") or {}
        if k == "host_started" and host is None:
            host = at
        elif k == "pool_taken":
            warm = True
        elif k == "stderr" and "143" in (m.get("text") or ""):
            exits143 += 1
        elif k == "turn_started":
            cur = {"start": at, "end": None}
            turns.append(cur)
            req_at = at
            first_turn = first_turn or at
        elif k == "session/prompt" and e.get("dir") == "out" and prompt_bytes is None:
            prompt_bytes = (e.get("_acpmux") or {}).get("bodiesLeftOut") or len(json.dumps(m))
            images = sum(1 for p in (m.get("params") or {}).get("prompt") or [] if p.get("type") == "image")
        elif k == "claude.stream_event":
            t = (m.get("event") or {}).get("type")
            if t == "message_start":
                first_api = first_api or at
                if req_at:
                    model_ms.append(at - req_at)
                    req_at = None
            elif t == "content_block_delta":
                first_out = first_out or at
        elif k == "claude.user":
            req_at = at  # a tool result goes back: the next model request starts
        elif k == "claude.system.api_retry" and open_retry is None:
            code = str(m.get("error_status"))
            retries[code] = retries.get(code, 0) + 1
            open_retry = at
        elif k == "turn_heard" and open_retry is not None:
            retry_wait += at - open_retry
            open_retry = None
        elif k == "turn_end" and cur:
            cur["end"] = at
            if open_retry is not None:
                retry_wait += at - open_retry
                open_retry = None
        elif k == "tool_call":
            u = (m.get("params") or {}).get("update") or {}
            if u.get("toolCallId"):
                tools[u["toolCallId"]] = at
        elif k == "tool_call_update":
            u = (m.get("params") or {}).get("update") or {}
            if u.get("toolCallId") in tools and u.get("status") in ("completed", "failed"):
                tool_ms.append(at - tools.pop(u["toolCallId"]))

    def span(a, b):
        return (b - a) if (a and b) else None

    return {
        "id": sid, "origin": origin(s), "name": s.get("name"), "createdAt": created,
        "harness": s.get("harness"), "model": co.get("model"), "effort": co.get("effort"),
        "mode": co.get("mode"), "fast": co.get("fast-mode"), "warm": warm,
        "spawn_ms": span(created, host), "queue_ms": span(created, first_turn),
        "first_api_ms": span(first_turn, first_api), "ttft_ms": span(first_turn, first_out),
        "turns": len(turns), "turn_s": [round((t["end"] - t["start"]) / 1000) for t in turns if t["end"]],
        "model_calls": len(model_ms), "model_ms_p50": pct(model_ms, .5), "model_ms_p90": pct(model_ms, .9),
        "tool_calls": len(tool_ms), "tool_ms_p50": pct(tool_ms, .5), "tool_ms_p90": pct(tool_ms, .9),
        "retries": retries, "retry_wait_s": round(retry_wait / 1000), "exit143": exits143,
        "prompt_bytes": prompt_bytes, "images": images, "ctx": (s.get("usage") or {}).get("used"),
    }


def cmd_logs(a):
    ids = list(a.ids)
    if not ids:
        for sid in os.listdir(SESSIONS):
            try:
                with open(os.path.join(SESSIONS, sid, "session.json")) as fh:
                    s = json.load(fh)
            except (OSError, ValueError):
                continue
            if a.since and s.get("createdAt", 0) < a.since:
                continue
            if str(s.get("harness", "")).startswith("claude"):
                ids.append(sid)
    rows = []
    for sid in ids:
        full = [x for x in os.listdir(SESSIONS) if x.startswith(sid)]
        if full:
            rows.append(analyze(full[0]))
    for r in sorted(rows, key=lambda r: r["createdAt"]):
        print(json.dumps(r))


class Conn:
    """One ACP connection to the acpmux socket (newline-delimited JSON-RPC)."""

    def __init__(self, caller, timeout=120):
        self.deadline = time.monotonic() + timeout
        self.s = socket.socket(socket.AF_UNIX)
        self.s.settimeout(timeout)
        self.s.connect(SOCK)
        self.f = self.s.makefile("rb")
        self.n = 0
        meta = {"acpmux": {"callerSession": caller}} if caller else {}
        try:
            self.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}, "_meta": meta})
        except Exception:
            self.f.close()
            self.s.close()
            raise

    def call(self, method, params, on_note=None):
        self.n += 1
        i = self.n
        self.s.sendall((json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n").encode())
        while True:
            left = self.deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError(f"{method}: probe deadline exceeded")
            self.s.settimeout(left)
            line = self.f.readline()
            if not line:
                raise RuntimeError("socket closed")
            m = json.loads(line)
            if m.get("id") == i and ("result" in m or "error" in m):
                if "error" in m:
                    raise RuntimeError(f"{method}: {m['error']}")
                return m["result"]
            if "method" in m and "id" in m:  # the agent asks the client something: decline
                err = {"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32601, "message": "bench"}}
                self.s.sendall((json.dumps(err) + "\n").encode())
            elif on_note:
                on_note(m)


def launch_meta(path, a, k):
    """Match the CLI's local session_meta and the composer's person-class start.

    Keep legacy metadata explicit; omitting openedForPerson in `chief` would benchmark
    the bug fixed by #74192 instead of the path the current CLI actually sends.
    """
    acp = {"harness": a.harness,
           "name": f"bench74099-{path}-{k}-{uuid.uuid4().hex[:6]}"}
    for key in ("model", "effort"):
        if getattr(a, key, None):
            acp[key] = getattr(a, key)
    if path in ("chief", "composer"):
        acp["openedForPerson"] = True
    if path == "chief-turn-interactive":
        acp["tags"] = {"priority": "interactive"}
    return acp


def ab_run(path, a, k):
    caller = None
    if path in ("chief", "chief-legacy"):
        caller = {"sessionId": os.environ["ACPMUX_SESSION_ID"], "token": os.environ["ACPMUX_SESSION_TOKEN"]}
    c = Conn(caller, a.timeout)
    try:
        acp = launch_meta(path, a, k)
        row = {"path": path, "run": k, "harness": a.harness, "model": a.model, "effort": a.effort}
        if path == "composer":
            t = time.monotonic()
            c.call("_acpmux/prewarm", {"harness": a.harness, "cwd": a.cwd, "model": a.model,
                                      "wait": True, "immediate": True})
            row["prewarm_s"] = round(time.monotonic() - t, 2)  # off the create-to-output clock
        t0 = time.monotonic()
        res = c.call("session/new", {"cwd": a.cwd, "mcpServers": [], "_meta": {"acpmux": acp}})
        row["session"] = res["sessionId"]
        row["startPool"] = (res.get("_meta") or {}).get("acpmux", {}).get("startPool")
        row["new_ms"] = round((time.monotonic() - t0) * 1000)
        first = {}

        def note(m):
            params = m.get("params") or {}
            if params.get("sessionId") != row["session"]:
                return
            update = params.get("update") or {}
            kind = update.get("sessionUpdate")
            content = update.get("content") or {}
            if content.get("type") != "text" or not content.get("text"):
                return
            if kind in ("agent_message_chunk", "agent_thought_chunk"):
                first.setdefault("output", time.monotonic())
            if kind == "agent_message_chunk":
                first.setdefault("text", time.monotonic())

        result = c.call("session/prompt", {"sessionId": row["session"],
                        "prompt": [{"type": "text", "text": a.prompt}]}, note)
        t2 = time.monotonic()
        for key, metric in (("output", "ttft_ms"), ("text", "first_text_ms")):
            row[metric] = round((first[key] - t0) * 1000) if key in first else None
        row["turn_ms"] = round((t2 - t0) * 1000)
        row["stop_reason"] = result.get("stopReason")
        return row
    finally:
        c.f.close()
        c.s.close()


def cmd_ab(a):
    os.makedirs(a.cwd, exist_ok=True)
    rows = []
    paths = a.paths.split(",")
    for k in range(a.runs):
        # Alternate which arm starts first, so cache warming cannot always favor one path.
        for p in paths if k % 2 == 0 else list(reversed(paths)):
            try:
                r = ab_run(p, a, k)
            except Exception as e:  # noqa: BLE001 - one failed run is a row, not the end
                r = {"path": p, "run": k, "harness": a.harness, "model": a.model,
                     "effort": a.effort, "error": str(e)}
            rows.append(r)
            print(json.dumps(r), flush=True)
    for p in a.paths.split(","):
        ok = [r for r in rows if r["path"] == p and "error" not in r]
        summary = {"path": p, "runs": len(ok), "failed": a.runs - len(ok),
                   "missing_text": sum(r["first_text_ms"] is None for r in ok)}
        for m in ("new_ms", "ttft_ms", "first_text_ms", "turn_ms"):
            summary[m] = {"p50": pct([r[m] for r in ok], .5), "p90": pct([r[m] for r in ok], .9)}
        print(json.dumps({"summary": summary}), flush=True)
    return int(any("error" in r or r.get("first_text_ms") is None for r in rows))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    lg = sub.add_parser("logs")
    lg.add_argument("--since", type=float, help="unix ms")
    lg.add_argument("ids", nargs="*")
    ab = sub.add_parser("ab")
    ab.add_argument("--runs", type=int, default=6)
    ab.add_argument("--paths", default="chief,composer")
    ab.add_argument("--harness", default="claude-sr2")
    ab.add_argument("--model", help="omit to use the harness default (also works with Agy)")
    ab.add_argument("--effort", help="omit to use the harness default")
    ab.add_argument("--timeout", type=float, default=120, help="deadline in seconds per probe, including prewarm")
    ab.add_argument("--cwd", default="/tmp/bench74099/wd")
    ab.add_argument("--prompt", default="Reply with exactly the word OK and nothing else. Do not use any tools.")
    a = ap.parse_args(argv)
    if a.cmd == "ab" and (a.runs < 1 or a.timeout <= 0 or any(p not in PATHS for p in a.paths.split(","))):
        ap.error(f"positive runs/timeout required; paths: {', '.join(PATHS)}")
    return {"logs": cmd_logs, "ab": cmd_ab}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
