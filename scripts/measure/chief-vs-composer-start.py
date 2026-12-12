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
                               time it: `chief` is an agent's create, as `cmux agents chat new`
                               from a Chief turn makes it (run it inside a chat: its caller token
                               is in the env); `composer` is the pane's (a `_acpmux/prewarm` hint
                               while the person types, then a person-class create);
                               `chief-interactive` is the Chief create at the interactive class
                               only. Runs interleave so both see the same gateway load. Prints one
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
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.expanduser(os.environ.get("ACPMUX_HOME", "~/.acpmux"))
SESSIONS = os.path.join(ROOT, "sessions")
SOCK = os.environ.get("ACPMUX_SOCKET", os.path.join(ROOT, "acpmux.sock"))
CHIEF_PARTICIPANT = "cmux.chief.participant"
CHIEF_OWNER = "cmux.chief.owner"

SIZE_PROMPTS = {
    "small": "Reply with exactly the word OK and nothing else. Do not use any tools.",
    "medium": "Reply with exactly the word OK and nothing else. Do not use any tools.\n"
    + ("Context line for the medium chat. " * 64),
    "large": "Reply with exactly the word OK and nothing else. Do not use any tools.\n"
    + ("Context line for the large chat. " * 1024),
    "duress": "Reply with exactly the word OK and nothing else. Do not use any tools.\n"
    + ("Context line for the duress chat. " * 4096),
}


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

    def __init__(self, caller):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.connect(SOCK)
        self.f = self.s.makefile("rb")
        self.n = 0
        meta = {"acpmux": {"callerSession": caller}} if caller else {}
        self.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}, "_meta": meta})

    def call(self, method, params, on_note=None):
        self.n += 1
        i = self.n
        self.s.sendall((json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n").encode())
        while True:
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


def ab_run(path, a, k, size):
    caller = None
    if path.startswith("chief"):
        caller = {"sessionId": os.environ["ACPMUX_SESSION_ID"], "token": os.environ["ACPMUX_SESSION_TOKEN"]}
    c = Conn(caller)
    acp = {"harness": a.harness, "model": a.model, "effort": a.effort,
           "name": f"bench74099-{size}-{path}-{k}-{uuid.uuid4().hex[:6]}"}
    row = {"size": size, "path": path, "run": k}
    if path == "chief":
        # `cmux agents chat new` asks acpmux to open the chat for the person even though
        # the Chief's caller token proves an agent. This production signal selects the
        # warm person-shaped pool.
        acp["openedForPerson"] = True
    if path == "composer":
        t = time.time()
        c.call("_acpmux/prewarm", {"harness": a.harness, "cwd": a.cwd, "model": a.model, "wait": True, "immediate": True})
        row["prewarm_s"] = round(time.time() - t, 2)  # while the person types: off the clock
        acp["tags"] = {"priority": "interactive"}
    if path == "chief-interactive":
        acp["tags"] = {"priority": "interactive"}
    t0 = time.time()
    res = c.call("session/new", {"cwd": a.cwd, "mcpServers": [], "_meta": {"acpmux": acp}})
    row["session"] = res["sessionId"]
    row["startPool"] = (res.get("_meta") or {}).get("acpmux", {}).get("startPool")
    row["new_ms"] = round((time.time() - t0) * 1000)
    first = {}

    def note(m):
        kind = ((m.get("params") or {}).get("update") or {}).get("sessionUpdate")
        if kind in ("agent_message_chunk", "agent_thought_chunk"):
            first.setdefault("at", time.time())

    prompt = a.prompt if a.prompt is not None else SIZE_PROMPTS[size]
    row["prompt_bytes"] = len(prompt.encode())
    c.call("session/prompt", {"sessionId": row["session"], "prompt": [{"type": "text", "text": prompt}]}, note)
    t2 = time.time()
    row["ttft_ms"] = round((first.get("at", t2) - t0) * 1000)  # from the create, as the person waits
    row["turn_ms"] = round((t2 - t0) * 1000)
    c.s.close()
    return row


def _ab_row(a, path, k, size):
    try:
        return ab_run(path, a, k, size)
    except Exception as e:  # noqa: BLE001 - one failed run is a row, not the end
        return {"size": size, "path": path, "run": k, "error": str(e)}


def cmd_ab(a):
    os.makedirs(a.cwd, exist_ok=True)
    rows = []
    paths = a.paths.split(",")
    sizes = [s.strip() for s in a.sizes.split(",") if s.strip()]
    unknown = [s for s in sizes if s not in SIZE_PROMPTS]
    if unknown:
        raise SystemExit(f"unknown size(s): {', '.join(unknown)}")
    for size in sizes:
        for k in range(a.runs):
            jobs = [(p, k, size) for p in paths]
            # The duress arm keeps the matrix bounded while exercising the shared gateway with
            # both creation paths active at once. Other arms remain interleaved for attribution.
            if size == "duress":
                with ThreadPoolExecutor(max_workers=len(jobs)) as pool:
                    results = list(pool.map(lambda job: _ab_row(a, *job), jobs))
            else:
                results = [_ab_row(a, *job) for job in jobs]
            for r in results:
                rows.append(r)
                print(json.dumps(r), flush=True)
    for size in sizes:
        for p in paths:
            ok = [r for r in rows if r["size"] == size and r["path"] == p and "error" not in r]
            summary = {"size": size, "path": p, "runs": len(ok)}
            for m in ("new_ms", "ttft_ms", "turn_ms"):
                summary[m] = {"p50": pct([r[m] for r in ok], .5), "p90": pct([r[m] for r in ok], .9)}
            print(json.dumps({"summary": summary}), flush=True)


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
    ab.add_argument("--model", default="claude-opus-5-5")
    ab.add_argument("--effort", default="medium")
    ab.add_argument("--cwd", default="/tmp/bench74099/wd")
    ab.add_argument("--sizes", default="small", help="comma-separated sizes: small,medium,large,duress")
    ab.add_argument("--prompt", help="override the size prompt for every arm")
    a = ap.parse_args(argv)
    {"logs": cmd_logs, "ab": cmd_ab}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
