#!/usr/bin/env python3
"""A cold chat open's V8 parse+compile ms and script bytes in cmux NEXT's own Chromium (CEF), with and without the code cache.

Each of --runs pairs launches a tagged DEBUG cmux-next app twice (extra Chromium switches are accepted only there),
with CMUX_NEXT_CEF_EXTRA_SWITCHES=remote-debugging-port=PORT:
  uncached: the profile's `Code Cache` folders moved aside before the launch: the first open after an install;
  cached:   the next launch, the folders as the uncached launch left them: every later app launch.
In each launch it waits for CEF, lets the app settle, starts a whole-browser trace
(scripts/measure/chat-cold-open-trace.mjs), opens a new agent chat (palette.newAgentChat) and traces --settle ms more.
The chat is the renderer that fetched pane.js. Prints CHAT-COLD-OPEN lines and writes runs.json (every load) and
summary.json (p50/p90 per arm of parseCompileMs, mainParseCompileMs, scriptBytes, cacheConsumed).

With --set-storage KEY=VALUE (repeatable) one warm-up launch before the pairs opens a chat and sets that localStorage
key on its page (the cmux-page origin; the profile keeps it across launches, and the pairs move aside only the
`Code Cache` folders), e.g. --set-storage cmux.paneClassicChunks=1 for the classic lazy chunks (cmux#65619).

With --ab-storage KEY the step is an A/B on one app build and one Mac: alternating blocks of --block pairs with
KEY="0" then KEY="1" (each block after its own warm-up launch), --runs pairs per arm, and summary.json gives
off, on and onVsOff (parseCompileMs p50 deltas), e.g. --ab-storage cmux.paneClassicChunks.

  chat-cold-open.py --app "<cmux DEV tag.app>" --out DIR [--runs 10] [--port 9334] [--settle 8000]
                    [--set-storage KEY=VALUE ... | --ab-storage KEY [--block 2]]
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import plistlib
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "cmux-next"))
from bench_launch import BenchApp  # noqa: E402
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

METRICS = ("parseCompileMs", "mainParseCompileMs", "scriptBytes", "scriptFiles", "cacheConsumed", "cacheProduced")


def pct(values, q):
    xs = sorted(v for v in values if v is not None)
    if not xs:
        return None
    return xs[min(len(xs) - 1, int(round(q * (len(xs) - 1))))]


def code_cache_dirs(app):
    """`Code Cache` folders of this bundle's Chromium root (CEFProfileStorage: <Application Support>/<folder>/Chromium,
    the folder named for the bundle id), every profile."""
    with open(os.path.join(app, "Contents", "Info.plist"), "rb") as f:
        bundle_id = plistlib.load(f).get("CFBundleIdentifier", "")
    support = os.path.expanduser("~/Library/Application Support")
    found = []
    for root in glob.glob(os.path.join(support, "*", "Chromium")):
        folder = os.path.basename(os.path.dirname(root))
        if bundle_id and (folder == bundle_id or folder.startswith(bundle_id + ".") or folder.lower().startswith(bundle_id.lower())):
            found += glob.glob(os.path.join(root, "*", "Code Cache"))
    return bundle_id, found


def one_open(app, out, port, settle, label):
    """Launches, opens one chat under a whole-browser trace, quits. The trace summary, or None."""
    env = {"CMUX_NEXT_CEF_EXTRA_SWITCHES": f"remote-debugging-port={port}:remote-allow-origins=*"}
    bench = BenchApp(app, out=out, env=env)
    trace_out = os.path.join(out, f"{label}.json")
    try:
        bench.launch()
        deadline = time.time() + 90
        while time.time() < deadline and (bench.rpc("debug.cef") or {}).get("state") != "ready":
            time.sleep(0.5)
        time.sleep(5)  # launch work settles before the open
        tracer = subprocess.Popen(
            ["node", os.path.join(HERE, "chat-cold-open-trace.mjs"), "--port", str(port), "--out", trace_out, "--settle", str(settle)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        line = tracer.stdout.readline()
        if "TRACING" not in line:
            safe_print(f"CHAT-COLD-OPEN {label} tracer did not start: {line!r} {tracer.stderr.read()[-400:]}", flush=True)
            tracer.kill()
            return None
        opened = bench.rpc("action.run", {"action": "palette.newAgentChat", "focus": True})
        try:
            # communicate() writes and closes stdin itself; closing it first makes
            # Python 3.14's communicate() flush a closed file (ValueError).
            stdout, stderr = tracer.communicate(input="opened\n", timeout=settle / 1000 + 120)
        except subprocess.TimeoutExpired:
            tracer.kill()
            safe_print(f"CHAT-COLD-OPEN {label} tracer timed out", flush=True)
            return None
        try:
            summary = json.loads(stdout.strip().splitlines()[-1])
        except (ValueError, IndexError):
            safe_print(f"CHAT-COLD-OPEN {label} rc={tracer.returncode} no summary: {stderr[-400:]}", flush=True)
            return None
        summary["opened"] = opened
        return summary
    finally:
        bench.stop()


SET_STORAGE_JS = r"""
const [port, pairs] = [process.argv[1], JSON.parse(process.argv[2])];
for (let i = 0; i < 600; i++) {
  let targets = [];
  try { targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json(); } catch {}
  const page = targets.find((t) => t.type === "page" && /^cmux-page:/.test(t.url) && t.webSocketDebuggerUrl);
  if (page) {
    const ws = new WebSocket(page.webSocketDebuggerUrl);
    await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
    const expr = `(${JSON.stringify(pairs)}).map(([k, v]) => (localStorage.setItem(k, v), k + "=" + localStorage.getItem(k))).join(" ")`;
    const reply = await new Promise((r) => {
      ws.onmessage = (m) => { const msg = JSON.parse(String(m.data)); if (msg.id === 1) r(msg); };
      ws.send(JSON.stringify({ id: 1, method: "Runtime.evaluate", params: { expression: expr, returnByValue: true } }));
    });
    console.log(`${page.url} ${JSON.stringify(reply.result?.result?.value ?? reply)}`);
    process.exit(0);
  }
  await new Promise((r) => setTimeout(r, 100));
}
console.error("no cmux-page target");
process.exit(3);
"""


def set_storage(app, out, port, pairs):
    """One launch that opens a chat and sets localStorage `pairs` on its cmux-page origin; True once it read them back."""
    env = {"CMUX_NEXT_CEF_EXTRA_SWITCHES": f"remote-debugging-port={port}:remote-allow-origins=*"}
    bench = BenchApp(app, out=out, env=env)
    try:
        bench.launch()
        deadline = time.time() + 90
        while time.time() < deadline and (bench.rpc("debug.cef") or {}).get("state") != "ready":
            time.sleep(0.5)
        bench.rpc("action.run", {"action": "palette.newAgentChat", "focus": True})
        done = subprocess.run(["node", "--input-type=module", "-e", SET_STORAGE_JS, str(port), json.dumps(pairs)],
                              capture_output=True, text=True, timeout=120)
        print(f"CHAT-COLD-OPEN set-storage rc={done.returncode} {done.stdout.strip()} {done.stderr.strip()[-300:]}", flush=True)
        time.sleep(2)  # localStorage reaches disk before the quit
        return done.returncode == 0
    finally:
        bench.stop()


def one_pair(o, i, tag, runs):
    """Pair i: the `Code Cache` folders moved aside, then the uncached and the cached launch. Rows go to runs."""
    bundle_id, dirs = code_cache_dirs(o.app)
    aside = os.path.join(o.out, f"code-cache-aside-{i}")
    for n, d in enumerate(dirs):
        shutil.move(d, os.path.join(aside, str(n)))
    print(f"CHAT-COLD-OPEN pair {i}{' ' + tag if tag else ''} {bundle_id}: moved {len(dirs)} Code Cache folder(s) aside", flush=True)
    for arm in ("uncached", "cached"):
        label = f"{tag + '-' if tag else ''}{arm}-{i}"
        summary = one_open(o.app, o.out, o.port, o.settle, label)
        chat = (summary or {}).get("chat") or {}
        row = {"pair": i, "arm": arm, **({"flag": tag} if tag else {}), **{k: chat.get(k) for k in METRICS},
               "threads": chat.get("threads")}
        runs.append(row)
        print(f"CHAT-COLD-OPEN {label} {json.dumps(row)}", flush=True)
        with open(os.path.join(o.out, "runs.json"), "w") as f:
            json.dump(runs, f, indent=1)
    shutil.rmtree(aside, ignore_errors=True)  # this run's own copies


def arm_summary(runs):
    out = {}
    for arm in ("uncached", "cached"):
        rows = [r for r in runs if r["arm"] == arm and r["parseCompileMs"] is not None]
        out[arm] = {"n": len(rows), **{f"{k}_p50": pct([r[k] for r in rows], 0.5) for k in METRICS},
                    **{f"{k}_p90": pct([r[k] for r in rows], 0.9) for k in ("parseCompileMs", "mainParseCompileMs")}}
    u, c = out["uncached"].get("parseCompileMs_p50"), out["cached"].get("parseCompileMs_p50")
    out["cachedCutPct_p50"] = round(100 * (1 - c / u), 1) if u and c is not None else None
    return out


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--app", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--runs", type=int, default=10)
    p.add_argument("--port", type=int, default=9334)
    p.add_argument("--settle", type=int, default=8000)
    p.add_argument("--set-storage", action="append", default=[], metavar="KEY=VALUE")
    p.add_argument("--ab-storage", metavar="KEY",
                   help='A/B in one step, one app: blocks of --block pairs with KEY="0" (off) and KEY="1" (on), '
                        "alternating, --runs pairs per arm; summary.json has off, on and on-vs-off")
    p.add_argument("--block", type=int, default=2)
    o = p.parse_args()
    os.makedirs(o.out, exist_ok=True)
    pairs = [kv.split("=", 1) for kv in o.set_storage]
    if any(len(kv) != 2 for kv in pairs):
        p.error("--set-storage takes KEY=VALUE")
    if o.ab_storage and pairs:
        p.error("--ab-storage sets its own key; pass --set-storage without it")
    runs = []
    if o.ab_storage:
        # Alternating blocks (off, on, off, on, ...): a drift over the step (thermals, a neighbour) hits both arms.
        done = {"off": 0, "on": 0}
        i = 0
        while min(done.values()) < o.runs:
            for flag, value in (("off", "0"), ("on", "1")):
                n = min(o.block, o.runs - done[flag])
                if n <= 0:
                    continue
                if not set_storage(o.app, o.out, o.port, [[o.ab_storage, value]]):
                    print(f"CHAT-COLD-OPEN set-storage {o.ab_storage}={value} failed: no run", flush=True)
                    return 1
                for _ in range(n):
                    one_pair(o, i, flag, runs)
                    i += 1
                done[flag] += n
        summary = {"abStorage": o.ab_storage, "block": o.block}
        for flag in ("off", "on"):
            summary[flag] = arm_summary([r for r in runs if r.get("flag") == flag])
        summary["onVsOff"] = {}
        for arm in ("uncached", "cached"):
            off, on = summary["off"][arm].get("parseCompileMs_p50"), summary["on"][arm].get("parseCompileMs_p50")
            summary["onVsOff"][f"{arm}_parseCompileMs_p50_delta"] = on - off if off is not None and on is not None else None
            summary["onVsOff"][f"{arm}_parseCompileMs_p50_pct"] = round(100 * (on / off - 1), 1) if off and on is not None else None
        ok = all(summary[f][a]["n"] for f in ("off", "on") for a in ("uncached", "cached"))
    else:
        if pairs and not set_storage(o.app, o.out, o.port, pairs):
            print("CHAT-COLD-OPEN set-storage failed: no run", flush=True)
            return 1
        for i in range(o.runs):
            one_pair(o, i, "", runs)
        summary = {"setStorage": dict(pairs), **arm_summary(runs)}
        ok = summary["uncached"]["n"] and summary["cached"]["n"]
    with open(os.path.join(o.out, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1)
    print(f"CHAT-COLD-OPEN summary {json.dumps(summary)}", flush=True)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
