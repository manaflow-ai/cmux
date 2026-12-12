#!/usr/bin/env python3
"""Live check: in-tree Chromium pages and the windows around them (CMUX-1255, 1256, 1257, 1271, 1272, 1474).

  scripts/cmux-next/intree-windows-live.py --app PATH.app --out DIR --onscreen BIN [--only ROWS] [--bitwarden DIR]

Launches the tagged DEV app (activated: window keys and page focus are what it checks) with two test extensions: the
passkey probe of tests/passkeys/extension-fallback (it takes a WebAuthn get the way Bitwarden does and opens a
chrome.windows.create popout) and tests/intree-windows/extension (an action popup). The page is
tests/intree-windows/page.html, served on localhost. Each press is a `debug.mouse` press posted to the app's event
queue, so it takes the path a person's click takes (NSApplication and NSWindow sendEvent, hit testing, first click).

Rows (each `ok` true or false in result.json, and one PASS or FAIL line each):

- 1255 popup-focus: a click on "Open popup" (window.open with window features) shows a popup window that is key, and
  its page has the keyboard (document.hasFocus() in the popup, its autofocus field focused).
- 1256 click-focus: with the popup key, a press in the opener's page content makes the cmux window key and gives its
  page the keyboard (document.hasFocus() in the page).
- 1257 close-gone: closing the popup (its close button's path, then window.close() from its opener) leaves no window of the app on screen where the
  popup was, sampled by the window server every 16 ms for 1.5 s (`--onscreen`, tests/intree-windows/onscreen.swift).
- 1271 action-popup-closes: an extension's action popup closes on a press in the page outside it.
- 1272 one-popout: one press on "Verify" (the page's WebAuthn get, taken by the passkey probe) opens one popout.
- 1474 devtools-close-gone: DevTools open in their own window (`devtools.openInWindow`), then closed by the close button's
  path (`devtools.close`, the window's performClose runs the same `perform(.close)`): no window of the app stays on
  screen past the close, sampled every 16 ms for 1.5 s.
- 1272 bitwarden (`--bitwarden DIR`, the unpacked Bitwarden extension in place of the passkey probe): what one press on
  "Verify" does with the real extension: whether it took the WebAuthn get, and how many popouts it opened.

`--only` runs the named rows (comma list of 1255, 1256, 1257, 1271, 1272, window, split, 1474, bitwarden); 1255 runs
first whenever 1256 or 1257 runs (they use its popup).

Exit 0 when every row passed.
"""
import argparse
import functools
import http.server
import json
import os
import plistlib
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from state_wait import wait_stable

parser = argparse.ArgumentParser()
parser.add_argument("--app", required=True)
parser.add_argument("--out", required=True)
parser.add_argument("--onscreen", required=True, help="the built tests/intree-windows/onscreen.swift (window server samples; rows 1257, 1271 and 1272 measure with it)")
parser.add_argument("--record", action="store_true", help="debug.window_record each row (frames under --out)")
parser.add_argument("--only", default="", help="comma list of rows to run (default: every row but bitwarden)")
parser.add_argument("--bitwarden", default="", help="an unpacked Bitwarden extension: loaded in place of the passkey probe")
parser.add_argument("--bitwarden-server", default="", help="a test Bitwarden server (Vaultwarden) URL the bitwarden row signs in to")
parser.add_argument("--bitwarden-account", default="", help="a JSON file {email, password} of a throwaway account on --bitwarden-server")
parser.add_argument("--ax", default="", help="the built scripts/cmux-next/ax-press.swift (the bitwarden row's sign-in)")
opts = parser.parse_args()
ROWS = {"1255": 1, "1256": 1, "1257": 1, "1271": 1, "1272": 1, "window": 2, "split": 1, "1474": 1, "bitwarden": 1}  # rows each records
ONLY = {x.strip() for x in opts.only.split(",") if x.strip()}
if ONLY - set(ROWS):
    sys.exit(f"--only: unknown rows {sorted(ONLY - set(ROWS))}; known: {', '.join(ROWS)}")
if opts.bitwarden and "1272" in ONLY:
    sys.exit("--bitwarden replaces the passkey probe that row 1272 reads; run 1272 without --bitwarden")
if ONLY & {"1256", "1257"}:
    ONLY.add("1255")
if opts.bitwarden and not ONLY:
    ONLY = {"bitwarden"}


def runs(name):
    return name in ONLY if ONLY else name != "bitwarden"
os.makedirs(opts.out, exist_ok=True)
REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../.."))
ROOT = os.path.join(REPO, "tests/intree-windows")
APP = os.path.abspath(opts.app)
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    INFO = plistlib.load(f)
PREFIX = "com.cmuxterm.app.debug."
if not INFO.get("CFBundleIdentifier", "").startswith(PREFIX):
    sys.exit(f"refusing {INFO.get('CFBundleIdentifier')}: not a tagged DEV bundle")
BINARY = os.path.join(APP, "Contents/MacOS", INFO["CFBundleExecutable"])
SOCKET = f"/tmp/cmux-debug-{re.sub(r'[^a-z0-9]+', '-', INFO['CFBundleIdentifier'][len(PREFIX):].lower()).strip('-')}.sock"
RESULT = {"rows": {}, "steps": []}


def step(name, **fields):
    RESULT["steps"].append({"step": name, **fields})
    print(name, json.dumps(fields)[:900], flush=True)


def row(key, ok, **fields):
    RESULT["rows"][key] = {"ok": bool(ok), **fields}
    print(("PASS " if ok else "FAIL ") + key, json.dumps(fields)[:900], flush=True)


def guarded(key, body):
    """Runs one row's steps; a harness error fails that row only, so the rows after it still run."""
    try:
        body()
    except Exception as error:  # noqa: BLE001 - the row records it and the run goes on
        import traceback
        row(key, False, harness_error=repr(error), trace=traceback.format_exc()[-1500:])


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
    except (OSError, ValueError) as error:
        return {"error": str(error)}
    return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}


def wait(predicate, seconds, every=0.1):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:  # bounded wait for the app's own state
        try:
            value = predicate()
        except Exception:  # noqa: BLE001 - a reply that is not there yet
            value = None
        if value:
            return value
        time.sleep(every)
    return None


def js(script, tab=None):
    # No `agent`: an agent mark would refuse the page's WebAuthn (the 1272 row needs it).
    reply = rpc("browser.page.eval", {"script": script, **({"tab": tab} if tab else {})}) or {}
    return reply.get("value") if isinstance(reply, dict) and "error" not in reply else None


def jsj(script):
    value = js(f"JSON.stringify({script})")
    return json.loads(value) if value else None


def devtools(method, params=None):
    reply = rpc("debug.cef.devtools", {"method": method, "params": params or {}}) or {}
    if reply.get("error"):
        return {"__error": reply["error"]}
    try:
        return json.loads(reply.get("result") or "{}")
    except ValueError:
        return {"raw": reply.get("result")}


MAIN = {}  # the first window's id, once known


def main_window():
    layers = rpc("debug.layers") or {}
    windows = layers.get("windows") or []
    if MAIN.get("id"):
        windows = [w for w in windows if w.get("id") == MAIN["id"]] or windows
    return windows[0] if windows else {}


def page_point(selector=None, at=None):
    """Window top-left points of `selector`'s center in the shown in-tree page (or `at`, page points)."""
    window = main_window()
    views = [v for v in window.get("page_views") or [] if not v.get("parked")]
    if not views:
        return None
    x0, y0, w, h = views[0]["frame_in_window"]
    frame = window.get("frame") or [0, 0, 0, 0]  # [x, y, width, height]
    height = frame[3] if isinstance(frame, list) else frame["height"]
    if selector:
        rect = jsj(f"document.querySelector('{selector}').getBoundingClientRect()") or {}
        px, py = rect.get("x", 0) + rect.get("width", 0) / 2, rect.get("y", 0) + rect.get("height", 0) / 2
    else:
        px, py = at
    return {"x": x0 + px, "y": height - (y0 + h) + py, "window": window.get("id")}


def press(point):
    return rpc("debug.mouse", {"window": point["window"], "x": point["x"], "y": point["y"], "action": "click"})


def focus():
    report = rpc("debug.focus") or {}
    win = (report.get("windows") or [{}])[0]
    return {"key_window": report.get("key_window"), "app_active": report.get("app_active"), "is_key": win.get("is_key"),
            "first_responder": (win.get("appkit") or {}).get("first_responder"),
            "classified": (win.get("appkit") or {}).get("classified"), "in_tree": report.get("in_tree")}


def panels():
    return (rpc("debug.popups") or {}).get("panels") or []


def onscreen(pid, every_ms=0, for_ms=0):
    if not opts.onscreen:
        return []
    out = subprocess.run([opts.onscreen, str(pid), str(every_ms), str(for_ms)], capture_output=True, text=True, timeout=30)
    return [json.loads(line) for line in out.stdout.splitlines() if line.strip()]


def sample_close(pid, close):
    """Runs `close()` while the window server samples the app's windows every 16 ms for 1.5 s. Returns the samples
    and the close's asked and answered times on the sampler's own clock: its first line (a sample before the close) is
    read first, and the close counts from that line. Counting from the sampler's launch instead put every sample later
    than its `t_ms` said by the sampler's start-up time, so a window that lingered that long read as gone."""
    sampler = subprocess.Popen([opts.onscreen, str(pid), "16", "1500"], stdout=subprocess.PIPE, text=True)
    first = sampler.stdout.readline()
    zero = time.monotonic()
    base = json.loads(first)["t_ms"] if first.strip() else 0
    time.sleep(0.05)  # test harness: a few samples before the close
    asked_ms = base + (time.monotonic() - zero) * 1000
    reply = close()
    answered_ms = base + (time.monotonic() - zero) * 1000
    rest = sampler.communicate(timeout=30)[0]
    samples = [json.loads(line) for line in [first] + rest.splitlines() if line.strip()]
    return samples, asked_ms, answered_ms, reply


def record(name):
    if opts.record:
        # One recording at a time: a row starts its clip once the row before's has ended.
        ask = lambda: rpc("debug.window_record", {"dir": os.path.join(opts.out, f"rec-{name}"), "seconds": 5})  # noqa: E731
        reply = ask()
        if "running" in str((reply or {}).get("error", "")):
            wait(lambda: "running" not in str((ask() or {}).get("error", "")), 8, 0.25)
            reply = {"started_after_previous": True}
        step("record", row=name, reply=reply)


def serve():
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=ROOT)
    handler.log_message = lambda *args: None
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://localhost:{server.server_address[1]}/page.html"


scratch = tempfile.mkdtemp(prefix="intree-windows-")
config = os.path.join(scratch, "cmux.json")
with open(config, "w") as f:
    json.dump({}, f)
if os.path.exists(SOCKET):
    os.unlink(SOCKET)
extensions = ":".join([os.path.abspath(opts.bitwarden) if opts.bitwarden else os.path.join(REPO, "tests/passkeys/extension-fallback/extension"),
                       os.path.join(ROOT, "extension")])
app = subprocess.Popen([BINARY], env={
    "HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_CONFIG_FILE": config,
    "CMUX_NEXT_TEST_WINDOW_SCREEN": "main", "CMUX_NEXT_TEST_WINDOW_FRAME": "60,60,1200,800",
    "CMUX_NEXT_CEF_LOAD_EXTENSIONS": extensions, **({"NX_JOB_ID": os.environ["NX_JOB_ID"]} if "NX_JOB_ID" in os.environ else {})},
    stdout=open(os.path.join(opts.out, "app.log"), "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
try:
    if not wait(lambda: os.path.exists(SOCKET) and "error" not in (rpc("debug.focus") or {"error": 1}), 180, 0.25):
        raise SystemExit("the app socket never answered")
    rpc("action.run", {"action": "newTab", "origin": "script", "focus": True})
    wait_stable(lambda: json.dumps([[(p.get("id"), p.get("focused")) for p in w.get("panes") or []]
                                    for w in (rpc("debug.surfaces") or {}).get("windows") or []]),
                "the new workspace's panes", timeout=15, interval=0.1, raise_on_timeout=False)
    url = serve()
    opened = rpc("action.run", {"action": "openBrowser.chromium", "args": {"url": url}, "focus": True})
    step("open", reply=opened)
    if not wait(lambda: js("document.title") == "in-tree windows", 90, 0.25):
        raise SystemExit("the page did not load in a Chromium tab")
    subprocess.run(["/usr/bin/open", APP], check=False)
    step("activate", active=wait(lambda: (rpc("debug.focus") or {}).get("app_active"), 10), focus=focus())
    wait(lambda: page_point("#open"), 20)
    MAIN["id"] = main_window().get("id")
    TAB = ((opened or {}).get("created") or [None])[0] if isinstance((opened or {}).get("created"), list) else None
    step("in tree", status=main_window().get("in_tree"), page_views=len(main_window().get("page_views") or []), window=MAIN["id"], tab=TAB)

    # The app's windows on screen before any popup (1257 reads what lingers past it).
    BASELINE = {w["n"] for s in onscreen(app.pid) for w in s["windows"]}
    step("baseline windows", count=len(BASELINE))

    pop = []

    # 1255: the popup window takes the keys, and its page the keyboard.
    def row_1255():
        global pop
        record("1255")
        p = page_point("#open")
        step("press Open popup", point=p, reply=press(p))
        shown = wait(lambda: panels() and jsj("window.__pop && window.__pop.document.readyState === 'complete'"), 20)
        wait_stable(lambda: json.dumps([(x.get("key"), x.get("visible")) for x in panels()]) + str(jsj("window.__pop && window.__pop.document.hasFocus()")),
                    "the popup's key and focus", timeout=6, interval=0.1, reads=8, raise_on_timeout=False)
        pop = panels()
        popup_focus = jsj("window.__pop && {has: window.__pop.document.hasFocus(), active: window.__pop.document.activeElement && window.__pop.document.activeElement.id, log: window.__pop.__log || []}") or {}
        row("1255 popup-focus", shown and pop and pop[0].get("key") and popup_focus.get("has") is True,
            popup_key=pop[0].get("key") if pop else None, popup_page=popup_focus, focus=focus())
    if runs("1255"):
        guarded('1255 popup-focus', row_1255)

    # 1256: a press in the opener's page content, the popup key, gives that page the keyboard.
    def row_1256():
        record("1256")
        p = page_point(at=(60, 420))
        before = focus()
        step("press page content", point=p, before=before, reply=press(p))
        wait_stable(lambda: json.dumps(focus()) + str(js("document.hasFocus()")), "focus after the press", timeout=4,
                    interval=0.1, reads=8, raise_on_timeout=False)
        after = focus()
        has = js("document.hasFocus()")
        row("1256 click-focus", after.get("is_key") and has is True, page_has_focus=has, after=after,
            log=(jsj("window.__log") or [])[-6:])
    if runs("1256"):
        guarded('1256 click-focus', row_1256)

    # 1257: the popup closes and nothing of it stays on screen: once by its close button's path (`debug.popups
    # {action: close}`, BrowserPopupWindow.close), once by window.close() from its opener. A window of the app that was
    # not on screen before the popup opened and is still on screen after the close lingers.
    def row_1257():
        record("1257")
        frame = pop[0]["frame"] if pop else None
        lingered = {}
        for how in ("close-button", "window.close"):
            if how == "window.close":
                p = page_point("#open")
                step("press Open popup again", reply=press(p))
                wait(lambda: panels() and jsj("window.__pop && window.__pop.document.readyState === 'complete'"), 20)
                wait_stable(lambda: json.dumps([(x.get("key"), x.get("visible")) for x in panels()]), "the popup again",
                            timeout=5, interval=0.1, reads=6, raise_on_timeout=False)
            if not panels():
                raise RuntimeError(f"no popup open to close ({how}): row 1255 or the reopen did not leave one")
            samples, asked_ms, answered_ms, _ = sample_close(app.pid, (lambda: rpc("debug.popups", {"action": "close"}))
                                                             if how == "close-button" else (lambda: js("window.__pop && window.__pop.close()")))
            gone = wait(lambda: not panels(), 5)
            # Visible: a window of the app not on screen before the popup, alpha above 5%, sampled after the close
            # call answered (the window's close ran by then: debug.popups closes in its call; window.close() asks
            # Chromium, whose close comes back to the app within a frame or two).
            visible = lambda w: w["n"] not in BASELINE and w["alpha"] > 0.05  # noqa: E731
            lingering = [{"t_ms": s["t_ms"], "windows": [w for w in s["windows"] if visible(w)]}
                         for s in samples if s["t_ms"] >= answered_ms and any(visible(w) for w in s["windows"])]
            lingered[how] = {"gone": bool(gone), "close_asked_ms": round(asked_ms), "close_answered_ms": round(answered_ms),
                             "until_ms": round(lingering[-1]["t_ms"] - answered_ms) if lingering else 0, "last": lingering[-1:],
                             "samples": len(samples),
                             # Each lingering window's alpha over time: a fade-out, or a window shown as it was.
                             "series": [(x["t_ms"], [(w["n"], w["x"], w["y"], w["w"], w["h"], round(w["alpha"], 3)) for w in x["windows"]])
                                        for x in lingering][::2]}
        row("1257 close-gone", all(v["gone"] and v["until_ms"] <= 50 for v in lingered.values()), popup_frame=frame, **lingered)
    if runs("1257"):
        guarded('1257 close-gone', row_1257)

    # 1271: an extension's action popup closes on a press outside it.
    def row_1271():
        record("1271")
        toolbar = rpc("debug.extensions.toolbar") or {}
        # The probe's action is not pinned: its id comes from the Extensions menu's row for it.
        rpc("debug.extensions.click", {"button": "extensions"})
        wait(lambda: (rpc("debug.extensions.menu") or {}).get("open"), 5)
        items = (rpc("debug.extensions.menu") or {}).get("items") or []
        action = next((i.get("extension") for i in items if isinstance(i, dict) and i.get("extension")
                       and "in-tree action popup probe" in (i.get("title") or "")), None)
        rpc("debug.extensions.menu", {"dismiss": True})
        wait(lambda: not (rpc("debug.extensions.menu") or {}).get("open"), 5)
        step("extension toolbar", toolbar=toolbar, action=action, menu=items[:12])
        before_windows = onscreen(app.pid)
        clicked = rpc("debug.extensions.click", {"extension": action}) if action else {"error": "no action"}
        opened = wait(lambda: (rpc("debug.extensions.popup") or {}).get("open_popup"), 10)
        wait_stable(lambda: json.dumps([(w["w"], w["h"]) for s in onscreen(app.pid) for w in s["windows"]]), "the action popup",
                    timeout=5, interval=0.1, reads=6, raise_on_timeout=False)
        with_popup = onscreen(app.pid)
        p = page_point(at=(60, 420))
        step("press outside the action popup", clicked=clicked, opened=opened, point=p, reply=press(p))
        closed = wait(lambda: not (rpc("debug.extensions.popup") or {}).get("open_popup"), 3)
        wait_stable(lambda: json.dumps([(w["w"], w["h"]) for s in onscreen(app.pid) for w in s["windows"]]), "after the press",
                    timeout=3, interval=0.1, reads=6, raise_on_timeout=False)
        after_windows = onscreen(app.pid)
        count = lambda samples: len(samples[0]["windows"]) if samples else None  # noqa: E731
        shown = lambda samples: [(w["n"], w["x"], w["y"], w["w"], w["h"], round(w["alpha"], 2))  # noqa: E731
                                 for x in samples[:1] for w in x["windows"]]
        # Closed: the app's popup state says so, and no window is left on screen that was not there before the popup.
        row("1271 action-popup-closes", bool(opened) and bool(closed)
            and (count(after_windows) is not None and count(after_windows) <= count(before_windows) if opts.onscreen else True),
            opened=opened, closed=bool(closed), windows_before=count(before_windows), windows_with_popup=count(with_popup),
            windows_after=count(after_windows), shown_before=shown(before_windows), shown_with_popup=shown(with_popup),
            shown_after=shown(after_windows))
        rpc("debug.extensions.popup", {"hide": True})
    if runs("1271"):
        guarded('1271 action-popup-closes', row_1271)

    # 1272: one press on Verify opens one popout.
    def row_1272():
        record("1272")
        devtools("WebAuthn.enable", {"enableUI": False})
        devtools("WebAuthn.addVirtualAuthenticator", {"options": {
            "protocol": "ctap2", "transport": "internal", "hasResidentKey": True, "hasUserVerification": True,
            "isUserVerified": True, "automaticPresenceSimulation": True}})
        js("window.__reg = null; register().then(id => window.__reg = 'ok ' + id, e => window.__reg = 'failed ' + e)")
        step("register", result=wait(lambda: js("window.__reg"), 30))
        wrapped = js("!String(navigator.credentials.get).includes('[native code]')")
        p = page_point("#signin")
        step("press Verify", wrapped=wrapped, point=p, reply=press(p))
        wait(lambda: panels(), 15)
        wait_stable(lambda: json.dumps([x.get("url") for x in panels()]) + json.dumps(jsj("(window.__probe||[]).length")),
                    "the popouts", timeout=8, interval=0.2, reads=10, raise_on_timeout=False)
        probe = jsj("window.__probe || []") or []
        created = [e for e in probe if "popout created" in e.get("event", "")]
        gets = [e for e in probe if e.get("event") == "get: to the extension"]
        # What the person sees: the app's windows on screen now that were not before any popup (one popout window,
        # not two copies of it).
        shown = [(w["n"], w["x"], w["y"], w["w"], w["h"], round(w["alpha"], 2)) for x in onscreen(app.pid)[:1]
                 for w in x["windows"] if w["n"] not in BASELINE and w["alpha"] > 0.05]
        # A popout is its panel plus the page's child window inside it: count windows not inside another shown one.
        inside = lambda a, b: a is not b and b[1] <= a[1] and b[2] <= a[2] and a[1] + a[3] <= b[1] + b[3] and a[2] + a[4] <= b[2] + b[4]  # noqa: E731
        outer = [a for a in shown if not any(inside(a, b) for b in shown)]
        row("1272 one-popout", len(panels()) == 1 and len(created) == 1 and (len(outer) == 1 if opts.onscreen else True),
            outer_windows=len(outer),
            on_screen=shown, panel_frames=[x.get("frame") for x in panels()], panels=len(panels()), popouts_created=len(created),
            gets=len(gets), clicks=js("window.__clicks"), probe=probe[-8:], cef_popup_windows=(rpc("debug.cef") or {}).get("popup_windows"))
        rpc("debug.popups", {"action": "close"})
    if runs("1272"):
        guarded('1272 one-popout', row_1272)

    # 1474: DevTools in their own window close with nothing left on screen. The close runs `devtools.close`, the path of
    # the window's close button (CEFDevToolsWindow.performClose and the close key run the controller's perform(.close)).
    def row_1474():
        record("1474")
        p = page_point(at=(60, 420))
        step("press the page first", point=p, reply=press(p))
        wait(lambda: js("document.hasFocus()", tab=TAB) is True, 5)
        before = {w["n"] for s in onscreen(app.pid) for w in s["windows"]}

        def tools():
            # The DevTools window: a window of the app not on screen before, window sized (its title bar panel holds
            # the DevTools view, which brings no window of its own in tree).
            return [w for s in onscreen(app.pid)[:1] for w in s["windows"]
                    if w["n"] not in before and w["alpha"] > 0.05 and w["w"] >= 300 and w["h"] >= 200]
        step("open DevTools in a window", reply=rpc("action.run", {"action": "devtools.openInWindow"}))
        shown = wait(tools, 30)
        wait_stable(lambda: json.dumps([(w["n"], w["w"], w["h"]) for w in tools()]), "the DevTools window", timeout=10,
                    interval=0.2, reads=10, raise_on_timeout=False)
        # The DevTools frontend drew (its document loaded), so the close has the tools to show.
        wait(lambda: (rpc("debug.cef.devtools_layout") or {}).get("open"), 15)
        layout = rpc("debug.cef.devtools_layout") or {}
        numbers = {w["n"] for w in tools()}
        samples, asked_ms, answered_ms, reply = sample_close(app.pid, lambda: rpc("action.run", {"action": "devtools.close"}))
        visible = lambda w: w["n"] not in before and w["alpha"] > 0.05  # noqa: E731
        lingering = [{"t_ms": x["t_ms"], "windows": [w for w in x["windows"] if visible(w)]}
                     for x in samples if x["t_ms"] >= answered_ms and any(visible(w) for w in x["windows"])]
        until_ms = round(lingering[-1]["t_ms"] - answered_ms) if lingering else 0
        closed = wait(lambda: not (rpc("debug.cef.devtools_layout") or {}).get("open"), 5)
        row("1474 devtools-close-gone", bool(shown) and bool(numbers) and bool(closed) and "error" not in (reply or {"error": 1})
            and until_ms <= 50,
            opened=bool(shown), devtools_windows=sorted(numbers), layout_open=layout.get("open"), dock=layout.get("dock"),
            close_reply=reply, closed=bool(closed), close_asked_ms=round(asked_ms), close_answered_ms=round(answered_ms),
            until_ms=until_ms, samples=len(samples),
            # Each lingering window's alpha over time: a fade-out, or a window shown as it was.
            series=[(x["t_ms"], [(w["n"], w["x"], w["y"], w["w"], w["h"], round(w["alpha"], 3)) for w in x["windows"]])
                    for x in lingering][::2])
    if runs("1474"):
        try:
            guarded("1474 devtools-close-gone", row_1474)
        finally:
            # The rows after this one need no DevTools window (it can hold the keys).
            if (rpc("debug.cef.devtools_layout") or {}).get("open"):
                rpc("action.run", {"action": "devtools.close"})
                wait(lambda: not (rpc("debug.cef.devtools_layout") or {}).get("open"), 5)

    # 1272 with the real Bitwarden extension (`--bitwarden`): whether it took the page's WebAuthn get (its page script
    # wraps navigator.credentials only for a signed-in account), and how many popouts one press on Verify opened.
    def bitwarden_sign_in(extension):
        """Signs Bitwarden in to the test server (`--bitwarden-server`, an account from `--bitwarden-account`) as a person
        does: its login page, the region picker's Self-hosted, the server URL, the email, then the master password.
        Automation may not script an extension's own pages (AgentURLPolicy), so the page opens in a new tab typed into the
        address bar (the toolbar popup's content has no accessibility tree in in-tree mode) and the form is filled
        through the accessibility API (`--ax`, scripts/cmux-next/ax-press.swift: AXValue and AXPress). Returns each
        stage's outcome."""
        with open(opts.bitwarden_account) as f:
            account = json.load(f)
        if not (isinstance(account, dict) and account.get("email") and account.get("password")):
            raise ValueError("--bitwarden-account needs a JSON object with email and password")
        seen = {}

        def ax(*argv, value=None, name=None):
            env = {**os.environ, **({"AX_VALUE": value} if value is not None else {})}
            out = subprocess.run([opts.ax, str(app.pid), *argv], capture_output=True, text=True, timeout=60, env=env)
            if name:
                seen[name] = out.stdout.strip()[-160:] or f"exit {out.returncode}"
            return out.returncode == 0

        def dump(name):
            with open(os.path.join(opts.out, f"ax-{name}.txt"), "w") as f:
                subprocess.run([opts.ax, str(app.pid), "dump"], stdout=f, stderr=subprocess.STDOUT, timeout=120)

        seen["trusted"] = subprocess.run([opts.ax, str(app.pid), "trusted"], capture_output=True, text=True).stdout.strip()
        # A blank tab of its own (Cmd-T's New Tab page holds typed keys for its own field), then its address bar.
        opened = rpc("action.run", {"action": "openBrowser.chromium", "args": {"url": "about:blank"}, "focus": True}) or {}
        seen["blank_tab"] = (opened.get("created") or [None])[0] if isinstance(opened.get("created"), list) else opened
        # The open leaves the test page selected: select the blank tab by its tab strip button, as a click does.
        ax("click", "", f"cmux.tabs.tab.{seen['blank_tab']}", name="select_blank")
        # No page script on this tab (`js`): any page operation marks a tab agent-driven, and an agent-driven tab
        # never loads an extension's page (AgentURLPolicy), typed or not.
        seen["blank_shown"] = bool(wait(lambda: ax("has", "about:blank") or ax("has", "New Tab"), 10))
        if opts.record:
            clip = lambda: rpc("debug.window_record", {"dir": os.path.join(opts.out, "rec-signin"), "seconds": 25})  # noqa: E731
            wait(lambda: "running" not in str((clip() or {}).get("error", "")), 8, 0.25)
        login = f"chrome-extension://{extension}/popup/index.html#/login"
        typing = lambda: any(k in str(focus().get("first_responder")) for k in ("Text", "Field", "Omni"))  # noqa: E731
        seen["location"] = (rpc("debug.key", {"key": "l", "modifiers": ["command"]}) or {}).get("trace")
        seen["responder"] = wait(typing, 5) and focus().get("first_responder") or focus().get("first_responder")
        dump("0-blank")
        if typing():
            for c in login:
                rpc("debug.key", {"key": c})
        else:
            # The address bar by its accessibility identifier (BrowserChromeView.omnibarIdentifier): focus, then value.
            ax("set", "", "browser.toolbar.omnibar", value=login, name="omnibar")
            seen["responder_ax"] = focus().get("first_responder")
        dump("0-typed")
        seen["go"] = (rpc("debug.key", {"key": "return"}) or {}).get("trace")
        def frame(anchor, label):
            out = subprocess.run([opts.ax, str(app.pid), "frame", anchor, label], capture_output=True, text=True, timeout=60)
            try:
                return {**json.loads(out.stdout), "window": MAIN["id"]}
            except ValueError:
                return None

        def tap(anchor, label, name):
            # A real click where the element is: the page in the window's tree does not act on AXPress.
            p = frame(anchor, label)
            seen[name] = p and {"at": [round(p["x"]), round(p["y"])], "role": p.get("role"), "reply": bool(press(p))}
            return bool(p)

        def enter(anchor, label, value, name, field_id):
            # Click the field, then type into it as a person does (a value set through AX fires no input event).
            # Keys go only once the field has the focus: a key sent first was lost ("ttp://..." for "http://...").
            if tap(anchor, f"field:{label}", name):
                seen[name]["focused"] = bool(wait(lambda: ax("focused", field_id), 5))
                if not seen[name]["focused"]:
                    return False  # never type a value (a password) into whatever else has the focus
                for c in value:
                    rpc("debug.key", {"key": c})
                return True
            return False

        # A fresh install starts on its intro carousel (#/intro-carousel): its Log in button opens the login form.
        seen["intro"] = bool(wait(lambda: ax("has", "Create account") or ax("has", "Email"), 30))
        if not ax("has", "Email"):
            tap("Create account", "Log in", "intro_log_in")
        seen["login_shown"] = bool(wait(lambda: ax("has", "Email"), 30))
        dump("1-login")
        # The region picker ("bitwarden.com"), then Self-hosted, then the server URL.
        tap("Accessing", "bitwarden.com", "region")
        # The menu item reads "self-hosted" (lower case in Bitwarden 2026.11), the dialog after it "Self-hosted".
        seen["region_menu"] = bool(wait(lambda: ax("has", "elf-hosted"), 10))
        tap("", "elf-hosted", "self_hosted")
        wait(lambda: ax("has", "Server URL"), 10)
        dump("2-server")
        enter("", "Server URL", opts.bitwarden_server, "server_url", "base_url")
        tap("Server URL", "Save", "save")
        wait(lambda: not ax("has", "Server URL") and ax("has", "Email"), 15)
        dump("3-email")
        enter("", "Email", account["email"], "email", "email")
        tap("Email", "Continue", "continue")
        seen["password_shown"] = bool(wait(lambda: ax("has", "Master password"), 30))
        dump("4-password")
        enter("", "Master password", account["password"], "password", "masterPassword")
        tap("Master password", "Log in", "submit")
        # Signed in: the master password field is gone (the vault, or a page after it, shows).
        # Signed in: the vault page shows its account button ("Bitwarden account <email>"), a positive marker.
        seen["signed_in"] = seen["login_shown"] and seen["password_shown"] and bool(
            wait(lambda: ax("has", "Bitwarden account " + account["email"]), 60))
        dump("5-after")
        return seen

    def page(script):
        """The test page's own tab (TAB), whatever tab has the focus (Bitwarden opens its welcome page on install)."""
        return js(script, tab=TAB)

    def show_test_page():
        """The test page's tab (TAB) selected by its id (`tab.focus`), as a click on its tab does. Nothing is closed:
        Bitwarden's welcome or vault tab stays open beside it."""
        reply = rpc("tab.focus", {"tab": TAB}) if TAB else None
        shown = bool(wait(lambda: js("document.title") == "in-tree windows", 10))
        step("select the test page", tab=TAB, reply=reply, shown=shown)
        return shown

    def bitwarden_verify(label):
        """One press on Verify: what Bitwarden's page script saw and how many popouts opened."""
        page("window.__bw = []; if (!window.__bwListen) { window.__bwListen = true; window.addEventListener('message', (e) => {"
           " const d = e.data; if (d && d.SENDER === 'bitwarden-webauthn') window.__bw.push({t: Math.round(performance.now()),"
           " type: d.type, sender: String(d.senderId).slice(0, 8)}) }) }")
        wrapped = wait(lambda: page("!String(navigator.credentials.get).includes('[native code]')"), 15)
        p = page_point("#signin")
        step(f"press Verify ({label})", wrapped=wrapped, point=p, reply=press(p))
        wait(lambda: panels() or str(page("window.__status") or "").startswith(("signed", "failed")), 15)
        wait_stable(lambda: json.dumps([x.get("url") for x in panels()]), "the popouts", timeout=8, interval=0.2, reads=10,
                    raise_on_timeout=False)
        shown = [(w["n"], w["x"], w["y"], w["w"], w["h"], round(w["alpha"], 2)) for x in onscreen(app.pid)[:1]
                 for w in x["windows"] if w["n"] not in BASELINE and w["alpha"] > 0.05]
        inside = lambda a, b: a is not b and b[1] <= a[1] and b[2] <= a[2] and a[1] + a[3] <= b[1] + b[3] and a[2] + a[4] <= b[2] + b[4]  # noqa: E731
        outer = [a for a in shown if not any(inside(a, b) for b in shown)]
        mine = [x for x in panels() if "chrome-extension://" in str(x.get("url", ""))]
        result = {"wrapped": wrapped, "bitwarden_popouts": len(mine), "panel_urls": [x.get("url") for x in panels()],
                  "outer_windows": len(outer), "on_screen": shown, "page_status": page("window.__status"),
                  "page_messages": json.loads(page("JSON.stringify(window.__bw || [])") or "[]"),
                  "log": json.loads(page("JSON.stringify(window.__log || [])") or "[]")[-6:]}
        rpc("debug.popups", {"action": "close"})
        wait(lambda: not panels(), 10)
        page("window.__status = 'idle'")
        return result

    def row_bitwarden():
        record("bitwarden")
        rpc("debug.extensions.click", {"button": "extensions"})
        wait(lambda: (rpc("debug.extensions.menu") or {}).get("open"), 5)
        items = (rpc("debug.extensions.menu") or {}).get("items") or []
        rpc("debug.extensions.menu", {"dismiss": True})
        mine = [i for i in items if isinstance(i, dict) and "bitwarden" in str(i.get("title", "")).lower()]
        loaded = [i.get("title") for i in mine]
        extension = next((i.get("extension") for i in mine if i.get("extension")), None)
        # Each pass presses Verify in the test page: a pass run with another page in front checks nothing.
        shown = [show_test_page()]
        wanted = bool(opts.bitwarden_server)
        missing = [n for n, v in (("--ax", opts.ax), ("--bitwarden-account", opts.bitwarden_account),
                                  ("the extension id", extension)) if not v]
        if wanted and missing:
            step("Bitwarden sign-in skipped", missing=missing)
        signed = bitwarden_sign_in(extension) if wanted and not missing else None
        if signed is not None:
            step("Bitwarden sign-in", **signed)
            # The page was open before the sign-in: Bitwarden's sign-in puts its passkey scripts in every open tab.
            shown.append(show_test_page())
            open_before = bitwarden_verify("page open before the sign-in")
            # A page loaded after the sign-in gets the scripts Bitwarden registered, as a site a person opens does.
            shown.append(show_test_page())
            # A marker the reload clears: readyState and the title alone also match the old document.
            page("window.__preReload = 1; location.reload()")
            reloaded = wait(lambda: page("window.__preReload") is None and page("document.readyState") == "complete"
                            and page("document.title") == "in-tree windows", 20)
            step("reload the test page", reloaded=bool(reloaded))
            shown.append(bool(reloaded))
            loaded_after = bitwarden_verify("page loaded after the sign-in")
            passes = {"open_before": open_before, "loaded_after": loaded_after}
        else:
            # Signed out: the browser's own passkey (a CDP virtual authenticator) answers, if Bitwarden passes the get on.
            devtools("WebAuthn.enable", {"enableUI": False})
            devtools("WebAuthn.addVirtualAuthenticator", {"options": {
                "protocol": "ctap2", "transport": "internal", "hasResidentKey": True, "hasUserVerification": True,
                "isUserVerified": True, "automaticPresenceSimulation": True}})
            js("window.__reg = null; register().then(id => window.__reg = 'ok ' + id, e => window.__reg = 'failed ' + e)")
            registered = wait(lambda: js("window.__reg"), 30)
            step("register", result=registered)
            passes = {"signed_out": bitwarden_verify("signed out")}
        # One press, one request: one Bitwarden popout. A get Bitwarden never took (no signed-in or locked account:
        # its passkey scripts are not registered) checks nothing, so the row fails as inconclusive.
        took = bool(loaded) and all(shown) and all(v["wrapped"] is True for v in passes.values())
        row("1272 bitwarden", took and all(v["bitwarden_popouts"] == 1 and v["outer_windows"] <= 1 for v in passes.values()),
            verdict=("checked" if took else "inconclusive: the test page was not in front" if not all(shown)
                     else "inconclusive: Bitwarden did not take the get (signed out?)"),
            bitwarden_loaded=loaded, extension=extension, signed_in=(signed or {}).get("signed_in"), **passes)
    if runs("bitwarden"):
        guarded("1272 bitwarden", row_bitwarden)

    # 1255 (Cmd-Shift-N) and 1256 (a press behind another window): a new cmux window takes the keys; then a press in the page
    # of the window behind it brings that window forward and gives its page the keyboard, as Chrome's activation does.
    def row_window():
        record("window")
        # From the page with the keyboard (the app active, the page pressed), Cmd-Shift-N as the person types it.
        subprocess.run(["/usr/bin/open", APP], check=False)
        wait(lambda: (rpc("debug.focus") or {}).get("app_active"), 10)
        p = page_point(at=(60, 420))
        step("press the page first", point=p, reply=press(p), focus=focus())
        wait(lambda: js("document.hasFocus()", tab=TAB) is True, 5)
        known = {w.get("id") for w in (rpc("debug.focus") or {}).get("windows") or []}
        # cmux NEXT's new window is Cmd-Shift-N (Cmd-N is a new tab).
        step("Cmd-Shift-N", page_had_focus=js("document.hasFocus()", tab=TAB), windows_before=sorted(known),
             reply=rpc("debug.key", {"key": "n", "modifiers": ["command", "shift"]}))
        wait(lambda: any(w.get("id") not in known for w in (rpc("debug.focus") or {}).get("windows") or []), 15)
        # Which window holds the key, read every 100 ms for 2 s: whether the new window never took it, or took it and
        # lost it again.
        keys = []
        for _ in range(20):
            r = rpc("debug.focus") or {}
            keys.append([("new" if w.get("id") not in known else "first" if w.get("id") == MAIN["id"] else "other")
                         for w in r.get("windows") or [] if w.get("is_key")]
                        or [r.get("key_window")])
            time.sleep(0.1)  # test harness: a fixed read cadence, not app synchronization
        wait_stable(lambda: json.dumps([(w.get("id"), w.get("is_key")) for w in (rpc("debug.focus") or {}).get("windows") or []]),
                    "the new window's key", timeout=6, interval=0.1, reads=8, raise_on_timeout=False)
        report = rpc("debug.focus") or {}
        new = [w for w in report.get("windows") or [] if w.get("id") not in known]
        row("1255 cmd-n-key", bool(new) and new[0].get("is_key") is True, key_window=report.get("key_window"),
            app_active=report.get("app_active"), windows=len(report.get("windows") or []), key_series=keys,
            given_back=report.get("keyboard_given_back"), invariants=report.get("window_invariants"),
            new_window=(new or [{}])[0].get("appkit"))
        p = page_point(at=(60, 420))
        step("press page behind the new window", point=p, reply=press(p))
        wait_stable(lambda: json.dumps([(w.get("id"), w.get("is_key")) for w in (rpc("debug.focus") or {}).get("windows") or []])
                    + str(js("document.hasFocus()", tab=TAB)), "focus after the press", timeout=5, interval=0.1, reads=8,
                    raise_on_timeout=False)
        report = rpc("debug.focus") or {}
        mine = next((w for w in report.get("windows") or [] if w.get("id") == MAIN["id"]), {})
        has = js("document.hasFocus()", tab=TAB)
        row("1256 click-behind-window", mine.get("is_key") is True and has is True, page_has_focus=has, is_key=mine.get("is_key"),
            app_active=report.get("app_active"), key_window=report.get("key_window"),
            appkit=mine.get("appkit"), in_tree=report.get("in_tree"))
    if runs("window"):
        guarded("1256 click-behind-window", row_window)

    # 1256 in a split: a press on the page of the pane that is not focused focuses that pane and its page.
    def row_split():
        record("split")
        def mine():
            r = rpc("debug.focus") or {}
            w = next((w for w in r.get("windows") or [] if w.get("id") == MAIN["id"]), {})
            a = w.get("appkit") or {}
            return {"is_key": w.get("is_key"), "first_responder": a.get("first_responder"), "classified": a.get("classified")}
        p = page_point(at=(60, 420))
        press(p)
        wait(lambda: js("document.hasFocus()", tab=TAB) is True, 5)
        page_pane = mine().get("classified")
        step("split", page_pane=page_pane, reply=rpc("action.run", {"action": "splitRight"}))
        wait_stable(lambda: json.dumps([v.get("frame_in_window") for v in main_window().get("page_views") or []]), "the split",
                    timeout=5, interval=0.1, reads=8, raise_on_timeout=False)
        window = main_window()
        views = [v for v in window.get("page_views") or [] if not v.get("parked")]
        x0, _, w, _ = views[0]["frame_in_window"]
        width, height = window["frame"][2], window["frame"][3]
        other = {"x": x0 + w + (width - x0 - w) / 2 if width - x0 - w > 80 else x0 / 2, "y": height / 2, "window": window.get("id")}
        step("press the other pane", point=other, reply=press(other))
        wait_stable(lambda: json.dumps(mine()), "focus in the other pane", timeout=5, interval=0.1, reads=8, raise_on_timeout=False)
        away = mine()
        p = page_point(at=(60, 420))
        step("press the page", point=p, reply=press(p))
        wait_stable(lambda: json.dumps(mine()) + str(js("document.hasFocus()", tab=TAB)), "focus after the press", timeout=5,
                    interval=0.1, reads=8, raise_on_timeout=False)
        back, has = mine(), js("document.hasFocus()", tab=TAB)
        row("1256 split-press-focuses-pane", away.get("classified") != page_pane and back.get("classified") == page_pane
            and back.get("first_responder") == "RenderWidgetHostViewCocoa" and has is True,
            page_pane=page_pane, away=away, back=back, page_has_focus=has, in_tree=(rpc("debug.focus") or {}).get("in_tree"))
    if runs("split"):
        guarded("1256 split-press-focuses-pane", row_split)

finally:
    with open(os.path.join(opts.out, "result.json"), "w") as f:
        json.dump(RESULT, f, indent=1)
    rpc("action.run", {"action": "app quit"})
    try:
        app.wait(timeout=30)
    except subprocess.TimeoutExpired:
        app.terminate()
failed = [k for k, v in RESULT["rows"].items() if not v["ok"]]
enough = len(RESULT["rows"]) >= sum(n for name, n in ROWS.items() if runs(name))
print("ALL PASS" if not failed and enough else f"FAILED {failed}", flush=True)
sys.exit(0 if not failed and enough else 1)
