#!/usr/bin/env python3
"""Tab close latency: a person's close of a browser tab to the frame that no longer shows it, in a running DEV app.

#74058, Leo 2026-12-04: "closing tabs is really slow for some reason. it's like... waiting for a tab to load then
closing instead of just closing it?" The app's own `debug.action_stages` (Debug and bench builds) times each close from
the request to `chrome`, the first display frame whose strip no longer holds the tab. Three kinds of tab, each closed
the way a person closes it (`origin: user`), while its page is still on its way:

  active      the shown Chromium tab, its destination still loading (the initial empty document committed, the
              destination held by a local server that never answers in time): Cmd-W
  background  the same tab after another tab of the pane was selected again: its close button's action (`closeTab`)
  never       a tab opened in the background, never shown, so no browser was made for it (`page_made` says whether one
              was): its close button's action. Both run with `watch_tab`, the closing tab

The destination is a local server that holds every request (`HOLD_S`), so no round sees its page commit. Run it on
the Mac that shows the app, against the app's debug socket:

  scripts/cmux-next/tab-close-latency.py --socket /tmp/cmux-debug-TAG.sock --rounds 10 --label base --out base.json

It prints one JSON object: for each kind, every round's `chrome` (ms) and its median and p90, and the rounds that
timed out (the tab still showed at TIMEOUT_MS).
"""

from __future__ import annotations

import argparse, http.server, json, os, socket, sys, threading, time, uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import action_stages as stages  # noqa: E402

HOLD_S = 60.0
TIMEOUT_MS = 8000
SETTLE_S = 1.0  # after a tab opens: its browser was made and its empty document committed


class Hold(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        time.sleep(HOLD_S)
        try:
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"late")
        except OSError:
            pass

    def log_message(self, *_):
        pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def server_bind(self):  # no reverse DNS on bind (a macOS Local Network ask)
        socket.socket.bind(self.socket, self.server_address)
        self.server_address = self.socket.getsockname()


def rpc(path, method, params=None, timeout=60):
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.settimeout(timeout)
    try:
        conn.connect(path)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 22)
            if not chunk:
                break
            buf += chunk
    finally:
        conn.close()
    reply = json.loads(buf)
    return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}


class Bench:
    def __init__(self, path):
        self.path = path

    def act(self, action, target=None, background=False, **args):
        params = {"action": action, "args": args, "wait": True, "origin": "script", "idempotency_key": f"mutation_{uuid.uuid4().hex}"}
        if target:
            params["target"] = target
        if background:
            params["background"] = True
        return rpc(self.path, "action.run", params)

    def tabs(self):
        """The focused pane's tab ids (`debug.new_tab` `switch_and_type` without a tab: a read, nothing selected)."""
        reply = rpc(self.path, "debug.new_tab", {"action": "switch_and_type"}) or {}
        return [tab.get("id") for tab in reply.get("tabs") or []]

    def show(self, tab):
        self.act("tab.focus", target=f"tab:{tab}")
        time.sleep(0.3)

    def pages(self):
        return len((rpc(self.path, "debug.cef_pages") or {}).get("pages") or [])

    def stage(self, row, key=None, run=None, target=None, watch=None):
        params = {"id": row, "expect": "tab_removed", "timeout_ms": TIMEOUT_MS, "sent_at": stages.uptime(), "content": "none", "focus": False}
        if key:
            params["key"], params["modifiers"] = key[0], list(key[1:])
        else:
            params["run"] = run
        if target:
            params["target"] = target
        if watch:
            params["watch_tab"] = watch
        return rpc(self.path, "debug.action_stages", params)

    def opened(self, kept, made):
        new = [tab for tab in self.tabs() if tab not in kept]
        if len(new) != 1:
            raise SystemExit(f"tab-close-latency: the open made {len(new)} tabs: {str(made)[:300]}")
        return new[0]


def chrome(reply):
    return stages.number(((reply or {}).get("stages_ms") or {}).get("chrome"))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--socket", required=True)
    parser.add_argument("--rounds", type=int, default=10)
    parser.add_argument("--label", default="")
    parser.add_argument("--out")
    args = parser.parse_args()
    server = Server(("127.0.0.1", 0), Hold)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    bench = Bench(args.socket)
    kept = bench.tabs()
    if not kept:
        raise SystemExit("tab-close-latency: the focused pane has no tab")
    home = kept[0]
    bench.show(home)
    rows = {"active": [], "background": [], "never": []}
    notes = {"active": [], "background": [], "never": []}
    for n in range(args.rounds):
        for kind in ("active", "background", "never"):
            url = f"http://127.0.0.1:{port}/{kind}/{n}/{uuid.uuid4().hex[:6]}"
            pages = bench.pages()
            made = bench.act("openBrowser", url=url, background=kind == "never")
            time.sleep(SETTLE_S)
            tab = bench.opened(kept, made)
            made_page = bench.pages() > pages
            if kind == "active":
                reply = bench.stage(f"close_{kind}", key=("w", "command"))
            else:
                if kind == "background":
                    bench.show(home)
                reply = bench.stage(f"close_{kind}", run="closeTab", target=f"tab:{tab}", watch=tab)
            rows[kind].append(chrome(reply))
            notes[kind].append({"page_made": made_page, "timed_out": bool((reply or {}).get("timed_out")),
                                "local": stages.number(((reply or {}).get("stages_ms") or {}).get("local")),
                                "error": (reply or {}).get("error")})
            time.sleep(0.5)
            left = [t for t in bench.tabs() if t not in kept]
            for t in left:  # a close that never finished: out before the next round
                bench.act("closeTab", target=f"tab:{t}")
                time.sleep(1.0)
            bench.show(home)
    report = {"label": args.label, "rounds": args.rounds, "kinds": {}}
    for kind, values in rows.items():
        got = [v for v in values if v is not None]
        report["kinds"][kind] = {"chrome_ms": values, "median": stages.pct(got, 0.5), "p90": stages.pct(got, 0.9),
                                 "timed_out": sum(1 for x in notes[kind] if x["timed_out"]),
                                 "page_made": sum(1 for x in notes[kind] if x["page_made"]), "rounds": notes[kind]}
    text = json.dumps(report, indent=1)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text)
    print(text)
    server.shutdown()


if __name__ == "__main__":
    main()
