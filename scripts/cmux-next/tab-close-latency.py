#!/usr/bin/env python3
"""Tab close latency: a person's close of a browser tab to the frame that no longer shows it, in a running DEV app.

Leo 2026-12-04: "closing tabs is really slow for some reason. it's like... waiting for a tab to load then closing
instead of just closing it?" The app's own `debug.action_stages` (Debug and bench builds) times each close from the
request to `chrome`, the first display frame whose strip no longer holds the tab. Each tab is closed the way a person
closes it (`origin: user`), its page served by a local server:

  active       the shown tab, its destination held (never answers in time): Cmd-W
  background   the same tab after another tab of the pane was selected again: its close button's action (`closeTab`)
  never        a tab opened in the background, never shown: its close button's action (`watch_tab`)
  loaded       the shown tab, its page fully loaded: Cmd-W
  midload      the shown tab, its document committed and still loading (the server sent half the body and holds
               the rest): Cmd-W
  navigating   the shown tab, a loaded page whose own script started a navigation to a held destination: Cmd-W
  beforeunload the shown tab, a loaded page whose `beforeunload` handler returns nothing (after a click in the page,
               so Chromium runs it): Cmd-W
  busy         the shown tab, a loaded page whose script keeps its renderer busy (400 ms of every 450 ms): Cmd-W
  heavy        the shown tab, its page's script still running at load (3 s of script, closed 1 s into it): Cmd-W
  burst        BURST loaded tabs, BURST Cmd-W keys sent at once: from the first key to the strip without any of them
               (polled, so it includes the poll's round trip)

  scripts/cmux-next/tab-close-latency.py --socket /tmp/cmux-debug-TAG.sock --rounds 15 --label base --out base.json

It prints one JSON object: for each kind, every round's `chrome` (ms), its median and p90, and the rounds that timed
out (the tab still showed at TIMEOUT_MS).
"""

from __future__ import annotations

import argparse, http.server, json, os, socket, sys, threading, time, uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import action_stages as stages  # noqa: E402

HOLD_S = 60.0
TIMEOUT_MS = 8000
SETTLE_S = 1.0  # after a tab opens: its browser was made and its first document committed
LOADED_S = 1.5  # after a loaded page opens: its load ended
BURST = 4
ALL_KINDS = ("active", "background", "never", "loaded", "midload", "navigating", "beforeunload", "busy", "heavy", "burst")

PAGE = "<!doctype html><title>{kind}</title><body style='height:2000px'><h1>{kind}</h1>{extra}</body>"
EXTRA = {
    "beforeunload": "<script>window.onbeforeunload = function () {}; addEventListener('beforeunload', () => {});</script>",
    "navigating": "<script>setTimeout(() => { location.href = '/held/' + Math.random(); }, 800);</script>",
    "heavy": "<script>const t0 = Date.now(); while (Date.now() - t0 < 3000) {}</script>",
    "busy": "<script>setInterval(() => { const t = Date.now(); while (Date.now() - t < 400) {} }, 450);</script>",
}


class Hold(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        kind = self.path.strip("/").split("/")[0]
        try:
            if kind in ("loaded", "beforeunload", "busy", "heavy", "burst", "navigating"):
                body = PAGE.format(kind=kind, extra=EXTRA.get(kind, "")).encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if kind == "midload":  # committed, still loading: half a body, the rest held
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                half = (PAGE.format(kind=kind, extra="") + " " * 2048).encode()
                self.wfile.write(b"%x\r\n%s\r\n" % (len(half), half))
                self.wfile.flush()
                time.sleep(HOLD_S)
                return
            time.sleep(HOLD_S)
            self.send_response(200)
            self.send_header("Content-Length", "4")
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

    def key(self, key, *modifiers):
        return rpc(self.path, "debug.key", {"key": key, "modifiers": list(modifiers)})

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

    def opened(self, before, made):
        new = (made or {}).get("created") or [tab for tab in self.tabs() if tab not in before]
        if len(new) != 1:
            raise SystemExit(f"tab-close-latency: the open made {len(new)} tabs: {str(made)[:300]}")
        return new[0]


def chrome(reply):
    return stages.number(((reply or {}).get("stages_ms") or {}).get("chrome"))


def click_in_page(bench):
    """A click in the shown page, then a key: the user activation Chromium needs before it runs a `beforeunload`
    handler. `debug.mouse`'s page click goes straight to Chromium's view (no AppKit dispatch), so the app's input
    tracker never sees it; the key reaches the page through the app as a person's does."""
    click = rpc(bench.path, "debug.mouse", {"target": "page", "action": "click"})
    time.sleep(0.2)
    return {"click": click, "key": bench.key("a")}


def burst(bench, kept, port, n):
    tabs = []
    kept = bench.tabs()
    for i in range(BURST):
        made = bench.act("openBrowser", url=f"http://127.0.0.1:{port}/burst/{n}/{i}/{uuid.uuid4().hex[:6]}")
        tabs += (made or {}).get("created") or []
        if len(tabs) != i + 1:
            raise SystemExit(f"tab-close-latency: burst open made {len(tabs)} tabs: {str(made)[:300]}")
    time.sleep(LOADED_S)
    bench.show(tabs[-1])  # a script's open does not always show its tab: the closes start on the last one
    start = time.monotonic()
    for _ in tabs:
        bench.key("w", "command")
    while time.monotonic() - start < TIMEOUT_MS / 1000:
        now = bench.tabs()
        if not [t for t in now if t in tabs]:
            return round((time.monotonic() - start) * 1000, 1), False, len([t for t in kept if t not in now])
        time.sleep(0.01)
    return None, True, 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--socket", required=True)
    parser.add_argument("--rounds", type=int, default=10)
    parser.add_argument("--kinds", default=",".join(ALL_KINDS))
    parser.add_argument("--label", default="")
    parser.add_argument("--out")
    args = parser.parse_args()
    kinds = [k for k in args.kinds.split(",") if k]
    server = Server(("127.0.0.1", 0), Hold)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    bench = Bench(args.socket)
    kept = bench.tabs()
    if not kept:
        raise SystemExit("tab-close-latency: the focused pane has no tab")
    home = kept[0]
    bench.show(home)
    rows = {k: [] for k in kinds}
    notes = {k: [] for k in kinds}
    for n in range(args.rounds):
        for kind in kinds:
            if kind == "burst":
                ms, timed_out, collateral = burst(bench, kept, port, n)
                rows[kind].append(ms)
                notes[kind].append({"timed_out": timed_out, "other_tabs_closed": collateral})
            else:
                path = kind
                url = f"http://127.0.0.1:{port}/{path}/{n}/{uuid.uuid4().hex[:6]}"
                pages, before = bench.pages(), bench.tabs()
                made = bench.act("openBrowser", url=url, background=kind == "never")
                time.sleep(LOADED_S if kind in ("loaded", "beforeunload", "busy", "navigating") else SETTLE_S)
                tab = bench.opened(before, made)
                made_page = bench.pages() > pages
                prep = None
                if kind != "never" and kind != "background":
                    bench.show(tab)  # a script's open does not always show its tab: Cmd-W closes the shown one
                if kind == "beforeunload":
                    prep = click_in_page(bench)
                if kind in ("active", "loaded", "midload", "navigating", "beforeunload", "busy", "heavy"):
                    reply = bench.stage(f"close_{kind}", key=("w", "command"))
                else:
                    if kind == "background":
                        bench.show(home)
                    reply = bench.stage(f"close_{kind}", run="closeTab", target=f"tab:{tab}", watch=tab)
                rows[kind].append(chrome(reply))
                notes[kind].append({"page_made": made_page, "timed_out": bool((reply or {}).get("timed_out")),
                                    "local": stages.number(((reply or {}).get("stages_ms") or {}).get("local")),
                                    "prep": str(prep)[:200] if prep is not None else None,
                                    "error": (reply or {}).get("error")})
            time.sleep(0.5)
            left = [t for t in bench.tabs() if t not in kept]
            for t in left:  # a close that never finished: out before the next round
                bench.act("closeTab", target=f"tab:{t}")
                time.sleep(1.0)
            now = bench.tabs()
            kept = [t for t in kept if t in now]
            if not kept:
                raise SystemExit("tab-close-latency: every tab the run started with closed")
            home = kept[0]
            bench.show(home)
    report = {"label": args.label, "rounds": args.rounds, "kinds": {}}
    for kind, values in rows.items():
        got = [v for v in values if v is not None]
        report["kinds"][kind] = {"chrome_ms": values, "median": stages.pct(got, 0.5), "p90": stages.pct(got, 0.9),
                                 "timed_out": sum(1 for x in notes[kind] if x["timed_out"]), "rounds": notes[kind]}
    text = json.dumps(report, indent=1)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text)
    print(text)
    server.shutdown()


if __name__ == "__main__":
    main()
