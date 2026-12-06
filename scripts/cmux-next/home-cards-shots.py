#!/usr/bin/env python3
"""Before/after window snapshots and clips of the Chief chat cards (docs/cmux-next/chat-cards.md) on a
dev build. Run on cmux-lawrence-2 or a fleet Mac, never on a laptop: it launches the app itself
(no-activate, scratch config, classic Home), opens the Home fixture tab per shot, has the fixture's
Chief post a message, and captures the window with `debug.window_snapshot` (no Screen Recording
permission). "Before" is the message an agent writes today (the card's Markdown fallback: a link line,
a picture table, "Reply `x` or `y`"); "after" is the same message as a card. Clicks go through
`debug.mouse` at the boxes `debug.home.drive {action: rows}` reads (its `cards`), so they take the real path.

Usage: home-cards-shots.py --app "/path/cmux DEV TAG.app" [--out DIR] [--size 1000x700]
           [--machine NAME --address HOST] [--modes light,dark] [--clips]
Writes OUT/{before,after}-{screen,preview,compare,question}-{light,dark}.png, the question after its
click (after-question-answered-*.png), the page card enlarged (after-preview-expanded-*.png), and with
--clips the frame folders OUT/clip-{screen,preview,question}/ (`debug.window_record`).
"""
import argparse, glob, http.server, json, os, plistlib, signal, socket, subprocess, sys, tempfile, threading, time

parser = argparse.ArgumentParser()
parser.add_argument("--app", required=True)
parser.add_argument("--out", default="/tmp/home-cards-shots")
parser.add_argument("--size", default="1000x700")
parser.add_argument("--machine", default="cmux-lawrences-mac-mini")
parser.add_argument("--address", default="100.89.225.106")
parser.add_argument("--modes", default="light,dark")
parser.add_argument("--clips", action="store_true")
opts = parser.parse_args()
WIDTH, HEIGHT = (int(v) for v in opts.size.split("x"))
APP = os.path.abspath(opts.app)
info = plistlib.load(open(os.path.join(APP, "Contents/Info.plist"), "rb"))
BINARY = os.path.join(APP, "Contents/MacOS", info["CFBundleExecutable"])
SCRATCH = tempfile.mkdtemp(prefix="cardshots-")
BUNDLE = info["CFBundleIdentifier"]
TAG = BUNDLE.split(".debug.", 1)[1] if ".debug." in BUNDLE else ""
# The app names its socket from its own identity (CmuxNextControl ControlSocketPath), never the environment.
SOCKETS = [p for t in dict.fromkeys([TAG, TAG.replace(".", "-")]) for p in (
    os.path.expanduser(f"~/.local/state/cmux-next/cmux-debug-{t}.sock"), f"/tmp/cmux-debug-{t}.sock")] if TAG \
    else [os.path.expanduser("~/.local/state/cmux-next/cmux-debug.sock")]
SOCKET = SOCKETS[0]
CONFIG = os.path.join(SCRATCH, "cmux.json")
GHOSTTY = os.path.join(SCRATCH, "ghostty")
open(CONFIG, "w").write("{}")
open(GHOSTTY, "w").write("")
os.makedirs(opts.out, exist_ok=True)
OUT = os.path.abspath(opts.out)


def rpc(method, params=None, timeout=30):
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(SOCKET)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 20)
            if not chunk:
                break
            buf += chunk
        conn.close()
        reply = json.loads(buf)
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def wait(predicate, seconds, step=0.25):
    end = time.time() + seconds
    while time.time() < end:
        value = predicate()
        if value:
            return value
        time.sleep(step)  # test harness wait on the app's socket, not app code
    return None


# A local page for the preview card: it loads on sight (a page elsewhere waits for Show Preview).
PAGE = b"""<!doctype html><html><head><title>Settings</title><style>
body{margin:0;font:15px -apple-system,system-ui;background:#f5f5f7;color:#1d1d1f}
header{height:56px;background:#fff;border-bottom:1px solid #e5e5ea;display:flex;align-items:center;padding:0 28px;font-weight:600}
main{display:grid;grid-template-columns:220px 1fr;gap:24px;padding:28px}
nav div{padding:9px 12px;border-radius:8px}nav div.on{background:#0a84ff;color:#fff}
section{background:#fff;border-radius:12px;padding:20px 24px}
.row{display:flex;justify-content:space-between;padding:14px 0;border-bottom:1px solid #f0f0f2}
.sw{width:42px;height:24px;border-radius:12px;background:#34c759}
</style></head><body><header>Settings</header><main><nav><div class=on>Appearance</div><div>Sidebar</div>
<div>Terminal</div><div>Browser</div><div>Shortcuts</div></nav><section>
<div class=row><span>Theme</span><span>System</span></div><div class=row><span>Show tabs under workspaces</span><span class=sw></span></div>
<div class=row><span>Reduce motion</span><span>Off</span></div><div class=row><span>Font size</span><span>13</span></div>
</section></main></body></html>"""


class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(PAGE)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Page)
threading.Thread(target=server.serve_forever, daemon=True).start()
PAGE_URL = f"http://localhost:{server.server_address[1]}/settings"


def fence(body):
    return "```cmux-card\n" + json.dumps(body) + "\n```"


def cards_text(kind, shots):
    if kind == "screen":
        card = {"card": "screen", "machine": opts.machine, "address": opts.address, "note": "Icon Composer is open"}
        return "The build is on the mini.", card, \
            f"Screen Sharing: [{opts.machine}](vnc://{opts.address}) · Icon Composer is open"
    if kind == "preview":
        card = {"card": "preview", "url": PAGE_URL, "title": "Settings page"}
        return "The settings page runs here.", card, f"[Settings page]({PAGE_URL})"
    if kind == "compare":
        card = {"card": "compare", "title": "Screen Sharing card", "columns": ["Before", "After"],
                "rows": [{"label": "Light", "shots": shots["light"]}, {"label": "Dark", "shots": shots["dark"]}]}
        table = "**Screen Sharing card**\n\n| | Before | After |\n|---|---|---|\n" + "".join(
            f"| {look} | ![{look} · Before]({s[0]}) | ![{look} · After]({s[1]}) |\n" for look, s in
            (("Light", shots["light"]), ("Dark", shots["dark"])))
        return "The shots.", card, table.rstrip("\n")
    card = {"card": "question", "id": "mobbin", "question": "Buy Mobbin for the design gallery ($120/year)?",
            "reason": "money", "options": [{"label": "Buy it", "reply": "buy Mobbin"}, {"label": "Skip", "reply": "skip Mobbin"}]}
    return "One thing needs you.", card, \
        "**Buy Mobbin for the design gallery ($120/year)?**\nReply `buy Mobbin` or `skip Mobbin`."


def open_fixture():
    rpc("debug.home_native_fixture.open", {"new": True})
    wait(lambda: (rpc("debug.home.drive", {"action": "texts"}) or {}).get("texts"), 30)


def post(text):
    rpc("debug.home.drive", {"action": "stream", "text": text, "done": True})
    lead = text.split("\n", 1)[0]
    wait(lambda: any(lead in t for t in (rpc("debug.home.drive", {"action": "texts"}) or {}).get("texts") or []), 20)


def cards():
    return (rpc("debug.home.drive", {"action": "rows"}) or {}).get("cards") or []


def snapshot(name):
    time.sleep(0.6)  # sleep-ok: the transcript's scroll-to-newest settles before a still (no signal to wait on)
    path = os.path.join(OUT, name)
    print("snapshot", name, rpc("debug.window_snapshot", {"path": path}), flush=True)
    return path


def click(box, height):
    x = box["x"] + box["width"] / 2
    y = height - (box["y"] + box["height"] / 2)
    return rpc("debug.mouse", {"x": x, "y": y, "action": "click"})


def window_height():
    return (rpc("debug.home.drive", {"action": "rows"}) or {}).get("windowHeight") or HEIGHT


def record(name, seconds):
    folder = os.path.join(OUT, f"clip-{name}")
    os.makedirs(folder, exist_ok=True)
    print("record", name, rpc("debug.window_record", {"dir": folder, "seconds": seconds}), flush=True)


app = None
report = {"shots": [], "checks": {}}
try:
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation",
           "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_CONFIG_FILE": CONFIG, "CMUX_NEXT_GHOSTTY_CONFIG": GHOSTTY,
           "CMUX_NEXT_TEST_WINDOW_FRAME": f"40,40,{WIDTH},{HEIGHT}", "CMUX_NEXT_CLASSIC_HOME": "1"}
    log = open(os.path.join(OUT, "app.log"), "a")
    app = subprocess.Popen([BINARY], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
    print(f"launched pid {app.pid}", flush=True)
    for path in SOCKETS:
        if os.path.exists(path):
            os.unlink(path)

    def up():
        global SOCKET
        for path in SOCKETS:
            SOCKET = path
            answer = rpc("debug.surfaces") if os.path.exists(path) else None
            if isinstance(answer, dict) and "error" not in answer:
                return True
        return False
    if not wait(up, 120):
        sys.exit("the app did not come up (sockets %s)" % SOCKETS)
    print("socket", SOCKET, flush=True)
    open_fixture()  # the first fixture tab takes longest to show; warm it up before any shot
    modes = opts.modes.split(",")
    screen_shots = {}
    for mode in modes:
        print("appearance", rpc("debug.appearance", {"mode": mode}), flush=True)
        time.sleep(1)  # sleep-ok: the appearance change redraws the window before the first still
        for kind in ("screen", "preview", "question"):
            lead, card, fallback = cards_text(kind, {})
            open_fixture()
            post(lead + "\n\n" + fallback)
            before = snapshot(f"before-{kind}-{mode}.png")
            open_fixture()
            post(lead + "\n\n" + fence(card))
            if kind == "screen":
                wait(lambda: any(c.get("online") is not None for c in cards()), 10)
            if kind == "preview":
                wait(lambda: any(c.get("thumbnail") for c in cards()), 30)
            after = snapshot(f"after-{kind}-{mode}.png")
            report["shots"] += [before, after]
            if kind == "screen":
                screen_shots[mode] = [before, after]
            shown = cards()
            report["checks"][f"{kind}-{mode}"] = shown
            if kind == "preview" and shown:
                click(shown[-1]["picture"], window_height())
                wait(lambda: any(c.get("expanded") for c in cards()), 5)
                report["shots"].append(snapshot(f"after-preview-expanded-{mode}.png"))
            if kind == "question" and shown:
                skip = [b for b in shown[-1]["buttons"] if b["title"] == "Skip"]
                if skip:
                    click(skip[0]["box"], window_height())
                    wait(lambda: any(c.get("question", "").startswith("answered") for c in cards()), 10)
                    report["shots"].append(snapshot(f"after-question-answered-{mode}.png"))
                    report["checks"][f"question-answered-{mode}"] = cards()
                    report["checks"][f"question-texts-{mode}"] = (rpc("debug.home.drive", {"action": "texts"}) or {}).get("texts")
    for mode in modes:
        if mode not in screen_shots:
            continue
        print("appearance", rpc("debug.appearance", {"mode": mode}), flush=True)
        time.sleep(1)  # sleep-ok: as above
        lead, card, fallback = cards_text("compare", {m: screen_shots.get(m, screen_shots[mode]) for m in ("light", "dark")})
        open_fixture()
        post(lead + "\n\n" + fallback)
        time.sleep(4)  # sleep-ok: as below
        report["shots"].append(snapshot(f"before-compare-{mode}.png"))
        open_fixture()
        post(lead + "\n\n" + fence(card))
        time.sleep(4)  # sleep-ok: the pictures decode off the main thread; the shimmer has no signal to wait on
        report["shots"].append(snapshot(f"after-compare-{mode}.png"))
    if opts.clips:
        rpc("debug.appearance", {"mode": "light"})
        for kind in ("screen", "preview", "question"):
            lead, card, _ = cards_text(kind, {})
            open_fixture()
            record(kind, 8)
            time.sleep(0.8)  # sleep-ok: the clip opens on the empty fixture before the message arrives
            post(lead + "\n\n" + fence(card))
            time.sleep(2.0)  # sleep-ok: the card stays in view, as a person reads it, before the click
            shown = cards()
            if shown:
                target = shown[-1]
                if kind == "question":
                    box = next((b["box"] for b in target["buttons"] if b["title"] == "Skip"), None)
                else:
                    box = target["buttons"][-1]["box"] if target["buttons"] else None
                if box:
                    report["checks"][f"clip-click-{kind}"] = click(box, window_height())
            time.sleep(5.5)  # sleep-ok: the recording runs out (debug.window_record stops by itself)
            if kind == "screen":
                report["checks"]["screen-sharing-windows"] = subprocess.run(
                    ["/usr/bin/pgrep", "-lf", "Screen Sharing"], capture_output=True, text=True).stdout
    json.dump(report, open(os.path.join(OUT, "report.json"), "w"), indent=1, default=str)
    print("report", os.path.join(OUT, "report.json"), flush=True)
finally:
    server.shutdown()
    if app and app.poll() is None:
        app.send_signal(signal.SIGKILL)
        print(f"killed {app.pid}", flush=True)
