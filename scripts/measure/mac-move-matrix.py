#!/usr/bin/env python3
"""Mac to Mac move matrix, the parts mac-move-matrix.sh runs in Python.

  serve --bind IP --port P --token HEX --dir DIR   the target's rendezvous: GET /TOKEN/info.json, PUT /TOKEN/client.pub
                                                    and /TOKEN/done (nothing else, nothing without the token)
  laps --cli ACPMUX --peer mac-b --ssh mmxb ...     the driver's laps: per harness and folder kind one stub session moves
                                                    to the peer and back LAPS times; one "MMM " JSON line per move and
                                                    matrix.md with p50/p95/n/fail, each stage's p50 and the slowest three
"""
from __future__ import annotations
import argparse
import http.server
import json
import os
import statistics
import subprocess
import sys
import time
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

PROMPT = "Reply with the single word OK."
PROFILE = {"claude": "claude", "codex": "codex"}
KINDS = ("git", "plain")
ORDER = ["target", "ask", "prestage", "precopy", "data.precopy", "freeze", "folder", "folder.read", "folder.make",
         "copy", "readback", "cleanup", "frozen", "other"]


# --- serve ------------------------------------------------------------------------------------------------------
def serve(a) -> None:
    root = Path(a.dir)
    token = a.token

    class H(http.server.BaseHTTPRequestHandler):
        def name(self):
            parts = self.path.split("/")
            return parts[2] if len(parts) == 3 and parts[1] == token else None

        def do_GET(self):
            n = self.name()
            f = root / n if n == "info.json" else None
            if not f or not f.is_file():
                self.send_response(404); self.end_headers(); return
            body = f.read_bytes()
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
            self.wfile.write(body)

        def do_PUT(self):
            n = self.name()
            size = int(self.headers.get("Content-Length") or 0)
            if n not in ("client.pub", "done") or size > 4096:
                self.send_response(404); self.end_headers(); return
            data = self.rfile.read(size)
            tmp = root / (n + ".tmp")
            tmp.write_bytes(data)
            tmp.rename(root / n)
            self.send_response(204); self.end_headers()

        def log_message(self, fmt, *args):
            sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    http.server.ThreadingHTTPServer((a.bind, a.port), H).serve_forever()


# --- laps -------------------------------------------------------------------------------------------------------
def run(words, timeout, log: Path):
    t = time.monotonic()
    try:
        p = subprocess.run(words, capture_output=True, text=True, timeout=timeout)
        code, out, err = p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        code, out, err = 124, (e.stdout or b"").decode() if isinstance(e.stdout, bytes) else (e.stdout or ""), f"timeout after {timeout}s"
    ms = int((time.monotonic() - t) * 1000)
    with log.open("a") as f:
        f.write(f"$ {' '.join(words)}\n[{code}, {ms} ms]\n{out}\n{err}\n")
    return code, out, err, ms


def last_json(text: str):
    dec = json.JSONDecoder()
    found = None
    i = 0
    while i < len(text):
        j = text.find("{", i)
        if j < 0:
            break
        try:
            obj, end = dec.raw_decode(text, j)
            found = obj
            i = end
        except ValueError:
            i = j + 1
    return found


def find_key(obj, *keys):
    if isinstance(obj, dict):
        for k in keys:
            if isinstance(obj.get(k), (str, int)) and obj.get(k) != "":
                return obj[k]
        for v in obj.values():
            r = find_key(v, *keys)
            if r is not None:
                return r
    if isinstance(obj, list):
        for v in obj:
            r = find_key(v, *keys)
            if r is not None:
                return r
    return None


def why(code, out, err):
    j = last_json(out) or {}
    msg = find_key(j, "error", "message", "reason") if isinstance(j, dict) else None
    tail = (err.strip() or out.strip()).splitlines()[-1:] or [""]
    return f"exit {code}: {str(msg or tail[0])[:300]}"


def make_folder(home: Path, harness: str, kind: str) -> Path:
    d = home / "mmx" / f"{harness}-{kind}"
    d.mkdir(parents=True, exist_ok=True)
    (d / "README.md").write_text(f"mac move matrix, {harness}, {kind} folder\n")
    (d / "notes").mkdir(exist_ok=True)
    (d / "notes" / "a.txt").write_text("a\n" * 200)
    if kind == "git":
        env = dict(os.environ, GIT_AUTHOR_NAME="mmx", GIT_AUTHOR_EMAIL="mmx@cmux.invalid",
                   GIT_COMMITTER_NAME="mmx", GIT_COMMITTER_EMAIL="mmx@cmux.invalid")
        for words in (["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-q", "-m", "mmx"]):
            subprocess.run(["git", "-C", str(d), *words], check=True, env=env, capture_output=True)
    return d


def remote_exists(a, path: str, log: Path) -> bool | None:
    code, out, _, _ = run(["ssh", a.ssh, f"test -e '{path}' && echo yes || echo no"], 30, log)
    return None if code != 0 else out.strip().endswith("yes")


def moved_id(receipt, fallback):
    m = (receipt or {}).get("moves") if isinstance(receipt, dict) else None
    if isinstance(m, list) and m and isinstance(m[0], dict):
        return m[0].get("targetSessionId") or fallback, m[0]
    return find_key(receipt, "targetSessionId") or fallback, receipt if isinstance(receipt, dict) else {}


def stages(move: dict) -> dict:
    s = move.get("stagesMs") or {}
    flat = {}
    for k, v in s.items():
        if isinstance(v, (int, float)):
            flat[k] = int(v)
        elif isinstance(v, dict):
            for k2, v2 in v.items():
                if isinstance(v2, (int, float)):
                    flat[f"{k}.{k2}"] = int(v2)
    if isinstance(move.get("frozenMs"), (int, float)):
        flat["frozen"] = int(move["frozenMs"])
    return flat


def laps(a) -> int:
    out = Path(a.out)
    log = out / "commands.log"
    home = Path(a.home)
    rows = []
    cli = a.cli

    def emit(row):
        rows.append(row)
        print("MMM " + json.dumps(row, separators=(",", ":")), flush=True)
        with (out / "moves.jsonl").open("a") as f:
            f.write(json.dumps(row) + "\n")

    for harness in a.harness.split(","):
        for kind in KINDS:
            folder = make_folder(home, harness, kind)
            rel = folder.relative_to(home)
            target_folder = f"{a.target_home}/{rel}"
            name = f"mmx-{harness}-{kind}-{int(time.time())}"
            code, o, e, ms = run([cli, "--json", "new", "-m", PROFILE[harness], "-n", name, "--cwd", str(folder), "-d",
                                  "--policy", "approve-all", "--wait", "--timeout", "180", PROMPT], 240, log)
            sid = find_key(last_json(o) or {}, "sessionId", "session_id", "id")
            emit({"harness": harness, "kind": kind, "step": "start", "ok": code == 0 and bool(sid), "ms": ms,
                  "session": sid, "why": None if code == 0 and sid else why(code, o, e)})
            if not sid or code != 0:
                continue
            cur = sid
            for lap in range(1, a.laps + 1):
                for direction in ("out", "back"):
                    pre = {"target_home_existed": remote_exists(a, f"{a.target_home}/.acpmux", log),
                           "target_folder_existed": remote_exists(a, target_folder, log)} if direction == "out" else \
                          {"local_folder_existed": folder.exists()}
                    words = [cli, "--json", "session", "move", cur, "--machine", a.peer] if direction == "out" else \
                            [cli, "--json", "session", "move", cur, "--from", a.peer, "--machine", "local"]
                    code, o, e, ms = run(words, 600, log)
                    receipt = last_json(o)
                    nid, mv = moved_id(receipt, None)
                    ok = code == 0 and bool(mv.get("moved", True)) and bool(nid)
                    st = stages(mv)
                    if st:
                        # The wall time no stage accounts for: the CLI's start, the peer link, the receipt.
                        st["other"] = ms - sum(v for k, v in st.items() if "." not in k and k != "frozen")
                    emit({"harness": harness, "kind": kind, "lap": lap, "dir": direction, "ok": ok, "ms": ms,
                          "stages": st, **pre, "from": cur, "to": nid,
                          "why": None if ok else why(code, o, e)})
                    if not ok:
                        break
                    cur = nid
                else:
                    # The session answers again here after the round trip: a liveness turn, timed apart.
                    code, o, e, ms = run([cli, "--json", "send", cur, "--wait", "--timeout", "120", PROMPT], 180, log)
                    emit({"harness": harness, "kind": kind, "lap": lap, "step": "reply-after-back", "ok": code == 0,
                          "ms": ms, "why": None if code == 0 else why(code, o, e)})
                    continue
                break
    summarize(rows, out, a)
    moves = [r for r in rows if r.get("dir")]
    return 0 if moves and all(r["ok"] for r in rows) else 1


def pct(vals, q):
    v = sorted(vals)
    if not v:
        return None
    return v[min(len(v) - 1, max(0, int(round(q * (len(v) - 1)))))]


def summarize(rows, out: Path, a) -> None:
    moves = [r for r in rows if r.get("dir")]
    lines = [f"# Mac to Mac move matrix ({a.role}, client {a.client}, laps {a.laps})", "",
             "| harness | folder | direction | n | fail | p50 ms | p95 ms | target home existed | target folder existed |",
             "|---|---|---|---|---|---|---|---|---|"]
    stage_all: dict[tuple, list] = {}
    for h in a.harness.split(","):
        for k in KINDS:
            for d in ("out", "back"):
                rs = [r for r in moves if r["harness"] == h and r["kind"] == k and r["dir"] == d]
                ok = [r["ms"] for r in rs if r["ok"]]
                home = sorted({str(r.get("target_home_existed")) for r in rs if "target_home_existed" in r})
                fold = [r.get("target_folder_existed") for r in rs if "target_folder_existed" in r]
                fold_s = f"{sum(1 for f in fold if f)}/{len(fold)}" if fold else "-"
                lines.append(f"| {h} | {k} | {d} | {len(ok)} | {len(rs) - len(ok)} | {pct(ok, .5)} | {pct(ok, .95)} | "
                             f"{','.join(home) or '-'} | {fold_s} |")
                for r in rs:
                    if r["ok"]:
                        for s, v in r.get("stages", {}).items():
                            stage_all.setdefault((h, k, d, s), []).append(v)
    starts = [r for r in rows if r.get("step") == "start"]
    replies = [r for r in rows if r.get("step") == "reply-after-back"]
    lines += ["", "Session start (first turn) ms: " + ", ".join(f"{r['harness']}/{r['kind']} {r['ms']}{'' if r['ok'] else ' FAIL'}" for r in starts),
              f"Reply after back: n {sum(r['ok'] for r in replies)}, fail {sum(not r['ok'] for r in replies)}, "
              f"p50 {pct([r['ms'] for r in replies if r['ok']], .5)} ms", "",
              "## Each step's p50 ms (acpmux stagesMs; other = wall minus the top-level stages)", ""]
    names = sorted({s for (_, _, _, s) in stage_all}, key=lambda n: (ORDER.index(n) if n in ORDER else len(ORDER), n))
    lines += ["| harness | folder | dir | wall | " + " | ".join(names) + " |", "|---" * (4 + len(names)) + "|"]
    for h in a.harness.split(","):
        for k in KINDS:
            for d in ("out", "back"):
                wall = [r["ms"] for r in moves if r["harness"] == h and r["kind"] == k and r["dir"] == d and r["ok"]]
                if not wall:
                    continue
                cells = [str(pct(stage_all.get((h, k, d, n), []), .5) if stage_all.get((h, k, d, n)) else "-") for n in names]
                lines.append(f"| {h} | {k} | {d} | {pct(wall, .5)} | " + " | ".join(cells) + " |")
    # The slowest stages over everything: leaf stages only (folder.read is inside folder), by p50.
    pooled: dict[str, list] = {}
    for (h, k, d, s), v in stage_all.items():
        pooled.setdefault(f"{d} {s}", []).extend(v)
    parents = {s.split(".")[0] for s in (key.split(" ", 1)[1] for key in pooled) if "." in s}
    leaf = {key: v for key, v in pooled.items() if key.split(" ", 1)[1] not in parents and key.split(" ", 1)[1] != "frozen"}
    top = sorted(leaf.items(), key=lambda kv: -(pct(kv[1], .5) or 0))[:3]
    lines += ["", "## Slowest three stages (p50 over all harnesses and folders)", ""]
    lines += [f"{i}. {key}: p50 {pct(v, .5)} ms (n {len(v)})" for i, (key, v) in enumerate(top, 1)]
    fails = [r for r in rows if not r["ok"]]
    if fails:
        lines += ["", "## Failures", ""] + [f"- {r['harness']}/{r['kind']} {r.get('dir') or r.get('step')} lap {r.get('lap', '-')}: {r['why']}" for r in fails[:20]]
    text = "\n".join(lines) + "\n"
    (out / "matrix.md").write_text(text)
    print(text)


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("serve")
    s.add_argument("--bind", required=True); s.add_argument("--port", type=int, required=True)
    s.add_argument("--token", required=True); s.add_argument("--dir", required=True)
    l = sub.add_parser("laps")
    for k in ("cli", "peer", "ssh", "target-home", "home", "harness", "out", "client", "role"):
        l.add_argument("--" + k, required=True)
    l.add_argument("--laps", type=int, required=True)
    a = ap.parse_args()
    if a.cmd == "serve":
        serve(a)
        return 0
    return laps(a)


if __name__ == "__main__":
    sys.exit(main())
