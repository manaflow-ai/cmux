#!/usr/bin/env python3
"""hybrid-start-bench: the perceived time of a new Cloud chat, hybrid start vs Cloud only.

Leo, 2026-11-29: "we also probably ned to hill climb the cloud startup times. after today's
outages and stuff, i imagine we have (or at least SHOULD have) a few more ideas on what solutions
we have/can try/that failed and that we can improve on".

A hybrid start (`cmux chat --on cloud`, cli/chat_start/hybrid_start.rs; RFD 0078) answers the
chat on this computer at once and moves it to the VM between turns once the VM is ready. A Cloud
only start (CMUX_HYBRID_START=0) answers on the VM, so the person waits for the VM. The perceived
time is Send -> the first reply text the person sees. This is the one harness for both, n runs
each, p50/p95 and failure share.

Arms (one JSON line a run; --arm both runs both):
  local   the hybrid start's first reply: one acpmux daemon (the app's daemon is already up when a
          person sends), a fresh Claude Code session a run (`session/new` harness claude), one
          prompt; perceived_ms = session/new sent -> the first `agent_message_chunk`. The model is
          the stand-in of hybrid-move-bench.py (answers at once), so the number is cmux's own
          share, as the cloud arm's is.
  cloud   the Cloud only start: cloud-journey.ts against a backend (default staging, a fresh
          account a run, --model stub: the same instant model, on the VM). perceived_ms = the
          journey's create -> first streamed reply text, less its own model stub setup step: the
          time a person waits with no hybrid start. ready_ms (create -> the agent's session ready)
          is when a hybrid chat could move to the VM.

--summary FILE.jsonl reads the lines back and prints one row an arm: n, ok, failure share,
p50/p95 of perceived_ms (and of ready_ms for cloud).

Usage:
  hybrid-start-bench.py --arm local --acpmux PATH [-n 16] [--out FILE.jsonl]
  hybrid-start-bench.py --arm cloud [-n 16] [--parallel 4] [--backend staging] [--out FILE.jsonl]
  hybrid-start-bench.py --summary FILE.jsonl
Requires `claude` (Claude Code) on PATH for local and `bun` for cloud.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))

def move_bench():
    """hybrid-move-bench.py's stand-in model, daemon and socket client (its name has dashes)."""
    spec = importlib.util.spec_from_file_location("hybrid_move_bench", os.path.join(HERE, "hybrid-move-bench.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def pct(xs: list[float], p: float) -> float | None:
    """Nearest-rank percentile (p in 0..100)."""
    if not xs:
        return None
    s = sorted(xs)
    k = max(0, min(len(s) - 1, -(-len(s) * p // 100) - 1))
    return s[int(k)]


def summarize(rows: list[dict]) -> list[dict]:
    out = []
    for arm in ("local", "cloud"):
        rs = [r for r in rows if r.get("arm") == arm]
        if not rs:
            continue
        ok = [r for r in rs if r.get("ok")]
        per = [r["perceived_ms"] for r in ok if r.get("perceived_ms") is not None]
        row = {"arm": arm, "n": len(rs), "ok": len(ok), "fail_share": round(1 - len(ok) / len(rs), 3),
               "p50_ms": pct(per, 50), "p95_ms": pct(per, 95)}
        ready = [r["ready_ms"] for r in ok if r.get("ready_ms") is not None]
        if ready:
            row["ready_p50_ms"], row["ready_p95_ms"] = pct(ready, 50), pct(ready, 95)
        out.append(row)
    return out


def table(summary: list[dict]) -> str:
    lines = ["| arm | n | ok | failure share | p50 | p95 | VM ready p50 / p95 |", "|---|---|---|---|---|---|---|"]
    fmt = lambda v: "-" if v is None else f"{v / 1000:.2f} s"
    for s in summary:
        ready = f"{fmt(s.get('ready_p50_ms'))} / {fmt(s.get('ready_p95_ms'))}" if "ready_p50_ms" in s else "-"
        lines.append(f"| {s['arm']} | {s['n']} | {s['ok']} | {s['fail_share']:.0%} | {fmt(s['p50_ms'])} | "
                     f"{fmt(s['p95_ms'])} | {ready} |")
    return "\n".join(lines)


# ---------------------------------------------------------------- local arm (the hybrid start's reply)


def run_local(args, emit, log):
    hmb = move_bench()
    scratch = tempfile.mkdtemp(prefix="hsb-", dir="/tmp")
    hmb.private_dir(scratch)
    marks, fifo = os.path.join(scratch, "marks"), os.path.join(scratch, "fifo")
    stand = hmb.StandIn("local", marks, fifo, 1, 0)
    threading.Thread(target=stand.serve_forever, daemon=True).start()
    env = hmb.scrubbed_env(scratch, "local", stand.url)
    version = subprocess.run([args.acpmux, "--version"], capture_output=True, text=True).stdout.strip()
    daemon = hmb.Daemon(args.acpmux, env, "local")
    rpc = daemon.rpc
    try:
        for i in range(args.n):
            cwd = os.path.join(scratch, "local", f"project-{i}")
            os.makedirs(cwd, exist_ok=True)
            row = {"arm": "local", "run": i, "acpmux": version, "ok": False}
            try:
                t0 = time.perf_counter()
                made = rpc.call("session/new", {"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": {
                    "harness": "claude", "policy": "approve-all", "model": hmb.MODEL}}}, timeout=args.timeout)
                t_new = time.perf_counter()
                sid = made["sessionId"]
                rid, start = hmb.prompt(rpc, sid, f"{hmb.PREFIX}PING {i}")
                is_text = lambda m: (m.get("method") == "session/update"
                                     and (m.get("params") or {}).get("sessionId") == sid
                                     and ((m.get("params") or {}).get("update") or {}).get("sessionUpdate")
                                     == "agent_message_chunk")
                t_first, _ = rpc.wait(is_text, args.timeout, start, "first reply text")
                rpc.result(rid, start, args.timeout, "session/prompt")
                row.update(ok=True, perceived_ms=round((t_first - t0) * 1000),
                           session_new_ms=round((t_new - t0) * 1000))
                try:
                    rpc.call("_acpmux/session_close", {"sessionId": sid}, timeout=30)
                except Exception:
                    pass  # an older daemon: the session stays, the daemon's exit ends it
            except Exception as e:
                row["error"] = f"{type(e).__name__}: {e}"[:600]
            log(f"local {i}: {row.get('perceived_ms', row.get('error'))}")
            emit(row)
    finally:
        stand.release.set()
        daemon.close()
        stand.shutdown()
        shutil.rmtree(scratch, ignore_errors=True)


# ---------------------------------------------------------------- cloud arm (Cloud only start)


def journey_row(steps: list[dict]) -> dict:
    """perceived_ms and ready_ms from a journey.json's steps (the `first text` step's create marks,
    ms from the create call): perceived = create -> the first streamed reply text, less the
    journey's own model stub setup (login_ready -> session_start, a step no person's start has);
    ready = create -> the agent's session ready, when a hybrid chat could move. ok only when the
    first text came."""
    by = {s.get("step"): s for s in steps}
    first = by.get("first text")
    if not first or first.get("status") != "pass":
        bad = [f"{s.get('step')} {s.get('status')}: {str(s.get('detail'))[:200]}"
               for s in steps if s.get("status") == "fail"]
        return {"ok": False, "error": "; ".join(bad[:3]) or "no first text step"}
    f = first.get("fields") or {}
    marks = f.get("create_marks_ms") or {}
    stub = max(0, marks.get("session_start", 0) - marks.get("login_ready", marks.get("session_start", 0)))
    total = f.get("create_to_first_text_ms", marks.get("first_text"))
    if total is None:
        return {"ok": False, "error": "first text step has no create marks"}
    return {"ok": True, "perceived_ms": total - stub, "ready_ms": marks.get("session_ready", total) - stub,
            "running_ms": marks.get("running"), "stub_setup_ms": stub, "model_ms": f.get("model_ms"),
            "agent_init_ms": (f.get("guest_ms") or {}).get("split_agent_init"),
            "machine": ((by.get("create machine") or {}).get("detail") or "").split(" ")[0]}


def one_journey(i: int, args, base: str) -> dict:
    out = os.path.join(base, f"run-{i}")
    os.makedirs(out, exist_ok=True)
    cmd = ["bun", os.path.join(HERE, "cloud-journey.ts"), "--backend", args.backend, "--model", "stub",
           "--skip", "lifecycle,scroll,keys", "--out", out]
    if args.fresh_account:
        cmd.append("--fresh-account")
    t0 = time.perf_counter()
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=args.journey_timeout)
    row = {"arm": "cloud", "run": i, "backend": args.backend, "wall_ms": round((time.perf_counter() - t0) * 1000)}
    try:
        steps = json.load(open(os.path.join(out, "journey.json")))
        steps = steps.get("steps", steps) if isinstance(steps, dict) else steps
        row.update(journey_row(steps))
    except (OSError, ValueError) as e:
        row.update(ok=False, error=f"no journey.json ({e}); exit {p.returncode}: {(p.stdout + p.stderr)[-400:]}")
    return row


def run_cloud(args, emit, log):
    base = args.keep or tempfile.mkdtemp(prefix="hsb-cloud-", dir="/tmp")
    with concurrent.futures.ThreadPoolExecutor(args.parallel) as pool:
        futs = {pool.submit(one_journey, i, args, base): i for i in range(args.n)}
        for f in concurrent.futures.as_completed(futs):
            i = futs[f]
            try:
                row = f.result()
            except Exception as e:
                row = {"arm": "cloud", "run": i, "ok": False, "error": f"{type(e).__name__}: {e}"[:600]}
            log(f"cloud {i}: {row.get('perceived_ms', row.get('error'))}")
            emit(row)
    if not args.keep:
        shutil.rmtree(base, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--arm", choices=("local", "cloud", "both"))
    ap.add_argument("--summary", metavar="FILE.jsonl", help="print the table for these lines and exit")
    ap.add_argument("-n", type=int, default=16, help="runs an arm (default 16)")
    ap.add_argument("--acpmux", help="the acpmux binary the local arm's daemon runs")
    ap.add_argument("--timeout", type=float, default=120.0, help="local arm: per-step deadline, seconds")
    ap.add_argument("--backend", default="staging", help="cloud arm: cloud-journey.ts --backend")
    ap.add_argument("--no-fresh-account", dest="fresh_account", action="store_false",
                    help="cloud arm: sign in as the agent test account instead of a fresh sign-up a run")
    ap.add_argument("--parallel", type=int, default=4, help="cloud arm: journeys at once (quota: 5 machines)")
    ap.add_argument("--journey-timeout", type=float, default=900.0)
    ap.add_argument("--keep", help="cloud arm: keep each journey's --out under this directory")
    ap.add_argument("--out", help="also append each JSON line here")
    args = ap.parse_args()
    if args.summary:
        rows = [json.loads(l) for l in open(args.summary) if l.strip()]
        s = summarize(rows)
        print(json.dumps(s))
        print(table(s))
        return
    if not args.arm:
        ap.error("--arm or --summary")
    if args.arm in ("local", "both"):
        if not args.acpmux:
            ap.error("the local arm needs --acpmux")
        if not shutil.which("claude"):
            sys.exit("hybrid-start-bench: the local arm needs `claude` (Claude Code) on PATH")
        args.acpmux = os.path.abspath(args.acpmux)
    if args.parallel > 4:
        ap.error("--parallel at most 4 (the account's 5-machine quota; a journey may make 2)")
    log = lambda s: print(f"[hsb] {s}", file=sys.stderr, flush=True)
    rows, lock = [], threading.Lock()

    def emit(row):
        line = json.dumps(row, sort_keys=True)
        with lock:
            rows.append(row)
            print(line, flush=True)
            if args.out:
                with open(args.out, "a") as f:
                    f.write(line + "\n")

    if args.arm in ("local", "both"):
        run_local(args, emit, log)
    if args.arm in ("cloud", "both"):
        run_cloud(args, emit, log)
    s = summarize(rows)
    print(table(s), file=sys.stderr)
    sys.exit(0 if all(r.get("ok") for r in rows) else 1)


if __name__ == "__main__":
    main()
