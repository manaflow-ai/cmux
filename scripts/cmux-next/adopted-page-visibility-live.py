#!/usr/bin/env python3
"""Live check: a Chromium page shown from a DevTools freeze is visible to its document, and a hidden one stays hidden
(2026-12-02: Debug Settings opened blank).

  adopted-page-visibility-live.py (--app "/path/cmux DEV <tag>.app" | --socket SOCK --pid PID) --out DIR
      [--in-tree on|off] [--freeze-wait 75] [--no-hidden-tab] [--no-new-window] [--shots]

The cmux pages' spare window holds an about:blank placeholder that is frozen through DevTools as soon as it exists
(`Page.setWebLifecycleState frozen`: Chromium hides the page, then freezes it). The next cmux page takes that browser
as its own and thaws it. The thaw only unfreezes it: in child-window mode the page stayed hidden to its document
(`document.visibilityState` "hidden", no animation frames, a blank page area) until a tab switch, an app hide or a
resize. Since the fix every DevTools thaw has the page read its visibility again once Chromium answered.

It attaches to a running tagged DEV build (`--socket`/`--pid`, as a capture slot's launch prints them) or launches one
(`--app`, BenchApp: fresh state, no activation). In a new workspace it opens, one after another, each page that may
take the pages' spare placeholder: Debug Settings, a New Tab page (the agent page, as an agent chat), the New Tab page
of a new window, and, when they open as Chromium pages, Settings and the Diff viewer (Settings is a WebKit page). For
each it waits until the pages' spare window is live (`debug.cef` page_spare_window, on a build that reports it),
opens the page, and through `debug.cef_page_devtools` reads `document.visibilityState` every 150 ms for 3 s and
counts animation frames over 800 ms. A page took the placeholder when its browser was the placeholder's
(`debug.cef_pages` before the open). Each must be visible within 2.5 s of its open, stay visible, and draw frames.

Then the web side: a first Chromium tab of a local page, then, once the web spare page waits (`debug.cef` spare_page),
a second that takes it (thawed the same way). It must be visible and draw frames (its own rAF counter, read twice 1 s
apart through `browser.page.eval`).

The hidden-tab freeze (BrowserHibernation, `browser.freezeHiddenTabs`, 30 s) also freezes through DevTools while the
shim has no renderer-path freeze, so its thaw reads visibility too, and a page that is still hidden must stay hidden. A
background tab freezes; showing its neighbor thaws it (the neighbor wake, `browser.keepNeighborTabsAwake`) while it is
still a background tab; then it is shown. Its own log (each `visibilitychange`, `freeze` and `resume` with wall time
and frame count) and its 250 ms samples must show it hidden from the thaw to the show, at no higher frame rate than
while frozen (none in child-window mode). (An agent call is no such thaw:
an agent-driven hidden tab is lent an off-screen render window on purpose, `CEFAgentRelay.needsRenderWindow`, and runs
visible there; the page is only read once shown.)

`--in-tree on|off` checks the build runs in that mode (`debug.cef` in_tree); `--shots` writes each page's window
picture through CuaDriver (never focus). Writes DIR/results.json. Exit 0: every check passed; 1: a check failed; 2:
inconclusive (setup failed, the mode differs, or the hidden tab never froze). It never activates the app or posts
system-wide input.
"""
import argparse, http.server, json, os, socket, subprocess, sys, threading, time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '.'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

HERE = os.path.dirname(os.path.abspath(__file__))
CUA = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"

parser = argparse.ArgumentParser()
parser.add_argument("--app")
parser.add_argument("--socket")
parser.add_argument("--pid", type=int)
parser.add_argument("--out", required=True)
parser.add_argument("--in-tree", choices=["on", "off"], help="the mode the build must run in (debug.cef in_tree)")
parser.add_argument("--freeze-wait", type=float, default=75.0, help="seconds to wait for the hidden tab to freeze")
parser.add_argument("--no-hidden-tab", action="store_true")
parser.add_argument("--no-new-window", action="store_true")
parser.add_argument("--shots", action="store_true", help="window pictures through CuaDriver (needs --pid or --app)")
parser.add_argument("--label", default="", help="a name for this run in results.json")
opts = parser.parse_args()
if not opts.app and not opts.socket:
    parser.error("--app or --socket is required")
OUT = os.path.abspath(opts.out)
os.makedirs(OUT, exist_ok=True)
RESULTS = {"label": opts.label, "app": opts.app, "socket": opts.socket, "checks": [], "pages": [], "web": {}, "hidden_tab": {}}

PAGE = """<!doctype html><title>visibility probe</title><body style="margin:0;background:#16324a;color:#fff;font:28px -apple-system">
<div id=t style="padding:24px">visibility probe</div><script>
window.__frames = 0;
const d = document.documentElement.dataset, log = [];
const note = (state, kind) => { log.push([Math.round(performance.now()), state, kind, Date.now(), window.__frames]); d.vis = JSON.stringify(log); };
note(document.visibilityState, 'start');
document.addEventListener('visibilitychange', () => note(document.visibilityState, 'change'));
document.addEventListener('freeze', () => note('frozen', 'freeze'));
document.addEventListener('resume', () => note(document.visibilityState, 'resume'));
window.__samples = [];
setInterval(() => { window.__samples.push([Date.now(), window.__frames, document.visibilityState]); if (window.__samples.length > 400) window.__samples.shift(); }, 250);
const tick = (now) => { window.__frames++; document.getElementById('t').textContent = (now / 1000).toFixed(1) + ' s'; requestAnimationFrame(tick); };
requestAnimationFrame(tick);
</script>"""

# Counts animation frames over 800 ms (a hidden page runs none: the timer answers at 1.5 s, or later when throttled).
RAF = ("new Promise(r => { let n = 0, done = false; const t0 = performance.now();"
       " const out = (x) => { if (!done) { done = true; r(JSON.stringify(Object.assign({vs: document.visibilityState,"
       " raf: n, ms: Math.round(performance.now() - t0), w: innerWidth, h: innerHeight,"
       " log: document.documentElement.dataset.vis ? JSON.parse(document.documentElement.dataset.vis) : null}, x))) } };"
       " const f = () => { n++; if (performance.now() - t0 < 800) requestAnimationFrame(f); else out({}) };"
       " requestAnimationFrame(f); setTimeout(() => out({timeout: true}), 1500) })")
# A web tab's state, read synchronously (`browser.page.eval` answers no promise): its frames so far and visibility log.
FRAMES = ("JSON.stringify({vs: document.visibilityState, frames: window.__frames,"
          " log: document.documentElement.dataset.vis ? JSON.parse(document.documentElement.dataset.vis) : null,"
          " samples: window.__samples || null})")
WATCH = ("(() => { if (!window.__cmuxVis) { window.__cmuxVis = [[Math.round(performance.now()), document.visibilityState, 'first']];"
         " document.addEventListener('visibilitychange', () => window.__cmuxVis.push([Math.round(performance.now()),"
         " document.visibilityState, 'change'])) } return JSON.stringify([location.protocol, document.visibilityState]) })()")


class Pages(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        body = PAGE.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
threading.Thread(target=server.serve_forever, daemon=True).start()
URL = "http://127.0.0.1:%d/probe.html" % server.server_address[1]

bench = None
if opts.app:
    sys.path.insert(0, HERE)
    from bench_launch import BenchApp  # noqa: E402
    bench = BenchApp(opts.app, out=OUT, window=(40, 40, 1300, 860), screen="0")


def rpc(method, params=None, timeout=60):
    if bench is not None:
        reply = bench.rpc(method, params, timeout=timeout)
        return reply if isinstance(reply, dict) else {"value": reply}
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(opts.socket)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 22)
            if not chunk:
                break
            buf += chunk
        conn.close()
        reply = json.loads(buf)
    except (OSError, ValueError) as error:
        return {"error": str(error), "unreachable": True}
    result = reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    return result if isinstance(result, dict) else {"value": result}


def action(name, args=None, target=None):
    query = {"action": name, "focus": True, "origin": "script"}
    if args:
        query["args"] = args
    if target:
        query["target"] = target
    return rpc("action.run", query)


def wait(check, seconds, step=0.25):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:  # bounded wait for the app's own state
        value = check()
        if value:
            return value
        time.sleep(step)  # sleep-ok: the poll tick of a bounded wait on the app's state
    return None


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    RESULTS["checks"].append({"ok": bool(ok), "what": what})


def save():
    with open(os.path.join(OUT, "results.json"), "w") as f:
        json.dump(RESULTS, f, indent=1, default=str)


def cef():
    return rpc("debug.cef")


def pages():
    """{browser: page} of every live Chromium page (`debug.cef_pages`)."""
    return {int(p["browser"]): p for p in (rpc("debug.cef_pages").get("pages") or []) if "browser" in p}


def evaluate(browser, expression, timeout_ms=4000):
    """A cmux page's `Runtime.evaluate` value (`debug.cef_page_devtools`), or {"error": ...}."""
    reply = rpc("debug.cef_page_devtools", {"browser": browser, "method": "Runtime.evaluate", "timeout_ms": timeout_ms,
                                            "params": {"expression": expression, "returnByValue": True, "awaitPromise": True}},
                timeout=timeout_ms / 1000 + 10)
    if "result" not in reply:
        return {"error": reply.get("error") or reply}
    try:
        value = json.loads(reply["result"]).get("result", {}).get("value")
        return json.loads(value) if isinstance(value, str) and value[:1] in "[{" else value
    except ValueError:
        return {"error": reply["result"]}


def page_eval(tab, script, timeout=20):
    value = rpc("browser.page.eval", {"script": script, "tab": tab}, timeout=timeout).get("value")
    try:
        return json.loads(value) if isinstance(value, str) else {"error": value}
    except ValueError:
        return {"error": value}


def current_workspace():
    window = ((rpc("debug.focus").get("windows") or [{}])[0]).get("workspace")
    return window.get("workspace") if isinstance(window, dict) else window


NUMBERS = {}


def show(workspace):
    """Selects `workspace` by its sidebar number (learnt once by trying 1 to 9)."""
    if current_workspace() == workspace:
        return True
    if workspace in NUMBERS:
        action("selectWorkspaceByNumber", {"index": NUMBERS[workspace]})
        if wait(lambda: current_workspace() == workspace, 5, 0.05):
            return True
    for number in range(1, 10):
        action("selectWorkspaceByNumber", {"index": number})
        if wait(lambda: current_workspace() == workspace, 1.5, 0.05):
            NUMBERS[workspace] = number
            return True
    return False


def frozen():
    return set((rpc("debug.surfaces").get("hibernation") or {}).get("frozen") or [])


def shell_windows():
    """The app's windows (`debug.window_list` ShellWindow), oldest first, with whether macOS counts each occluded."""
    windows = [w for w in (rpc("debug.window_list").get("windows") or []) if w.get("class") == "ShellWindow"]
    return sorted(windows, key=lambda w: w.get("id") or 0)


def shot(name, newest=False):
    """The app's first (or newest) window through CuaDriver (no focus taken); the file, or None."""
    pid = opts.pid or (bench.process.pid if bench is not None and bench.process else None)
    if not opts.shots or not pid or not os.path.exists(CUA):
        return None
    windows = shell_windows()
    window = (windows[-1] if newest else windows[0]) if windows else None
    if not window:
        return None
    path = os.path.join(OUT, name + ".png")
    subprocess.run([CUA, "call", "get_window_state", json.dumps({"pid": int(pid), "window_id": int(window["id"]),
                    "include_accessibility_tree": False, "screenshot_out_file": path})], capture_output=True, timeout=60)
    return path if os.path.exists(path) else None


def placeholders():
    """The about:blank placeholders live now (`debug.cef_pages`): one per spare window, the web tabs' and the cmux pages'."""
    return [b for b, p in pages().items() if p.get("origin") == "about:"]


def spare_live(seconds):
    """Waits for the pages' spare window to be live; its state. A build without `page_spare_window` (before the fix)
    is read from its placeholders: one more about:blank page than the web spare window holds."""
    def state():
        report = cef()
        if "page_spare_window" in report:
            return report["page_spare_window"]
        web = 1 if report.get("spare_window") == "live" else 0
        return "live (placeholders)" if len(placeholders()) > web else "unreported"
    return wait(lambda: (lambda s: s if s.startswith("live") else None)(state()), seconds, 0.25) or state()


def close_page_tabs(origin, title=None):
    """Closes each tab that shows `origin` (by its snapshot page, or `title`), so the next open makes a new page."""
    for pane in panes():
        for tab in pane["tabs"]:
            text = json.dumps(tab.get("page"))
            if origin.split("//", 1)[-1] in text or (title and tab.get("title") == title):
                close_tab(tab["id"])


class Inconclusive(Exception):
    """The run cannot judge the build (exit 2)."""


def close_tab(tab):
    """Closes `tab` (`closeTab`); a refused close ends the run, since a page left open makes later opens reuse it."""
    reply = action("closeTab", target=tab)
    if reply.get("error"):
        raise Inconclusive("could not close %s: %s" % (tab, reply["error"]))


def probe_adopting(name, open_page, origin, attempts=3):
    """Opens the page up to `attempts` times, closing the tab each open made between them, until one open took the
    pages' spare placeholder; every open is checked. On a build before the fix only an open by adoption shows the bug."""
    for attempt in range(attempts):
        record = probe_page(name if attempt == 0 else "%s-%d" % (name, attempt + 1), open_page, origin)
        if record.get("adopted_placeholder") or record.get("browser") is None:
            return record
        # The tabs this open added, read again now: a tab read while it was still pending has its own id since.
        made = {t["id"] for p in panes() for t in p["tabs"]} - set(record.get("tabs_before") or [])
        for tab in sorted(made):
            close_tab(tab)
        wait(lambda: not made & {t["id"] for p in panes() for t in p["tabs"]}, 5, 0.1)
    print("note %s: no open took the placeholder in %d tries" % (name, attempts), flush=True)
    return None


def probe_page(name, open_page, origin, required=True):
    """Opens a cmux page and reads its visibility from its first answer; the record. A page that is not `required`
    and opens as no Chromium page (a WebKit page) is recorded, not failed."""
    spare = spare_live(30)
    before, adopted_before = pages(), cef().get("page_placeholders_adopted")
    tabs_before = {t["id"] for p in panes() for t in p["tabs"]}
    reads_before = (cef().get("thaw_visibility") or {}).get("reads")
    opened_at = time.monotonic()
    opened = open_page()
    def opened_page():
        # The page the open shows (`on_screen`: its pane shows it): a new browser (its own, or the placeholder it took),
        # or one made ahead and hidden until now. A page of the same origin made beside it (an agent pane's next page,
        # made ahead and kept hidden) is not the one shown.
        return next((b for b, p in pages().items() if p.get("origin") == origin and p.get("on_screen")
                     and (b not in before or before[b].get("origin") != origin or not before[b].get("on_screen"))), None)
    found = wait(opened_page, 10, 0.03)
    record = {"page": name, "origin": origin, "spare_before": spare, "opened": opened, "browser": found,
              "before": before.get(found) if found is not None else None}
    if found is None:
        record["error"] = "no new %s Chromium page" % origin
        RESULTS["pages"].append(record)
        if required:
            check(False, "%s: the page opened (%s)" % (name, opened))
        else:
            print("note %s: opened no Chromium page (WebKit or not shown): not checked" % name, flush=True)
        save()
        return record
    record["adopted_placeholder"] = found in before and before[found].get("origin") != origin
    record["tabs_before"] = sorted(tabs_before)
    record["tabs_made"] = sorted({t["id"] for p in panes() for t in p["tabs"]} - tabs_before)
    first = wait(lambda: (lambda v: v if isinstance(v, list) else None)(evaluate(found, WATCH)), 6, 0.03)
    record["first_answer_s"] = round(time.monotonic() - opened_at, 3)
    record["first"] = first
    samples = []
    start = time.monotonic()
    while time.monotonic() - start < 3.0:  # the timeline: one read every 150 ms for 3 s
        value = evaluate(found, "document.visibilityState")
        samples.append([round(time.monotonic() - opened_at, 3), value])
        time.sleep(0.15)  # sleep-ok: the sampling interval of the visibility timeline
    record["samples"] = samples
    record["changes"] = evaluate(found, "JSON.stringify(window.__cmuxVis || null)")
    record["raf"] = evaluate(found, RAF, timeout_ms=6000)
    record["shot"] = shot("page-" + name, newest=name.startswith("new-window"))
    # Every cmux page now, and the visibility of each that took a placeholder without being shown (made ahead and
    # kept hidden): Chromium's own read keeps such a page hidden.
    now = pages()
    record["pages_after"] = {b: {k: p.get(k) for k in ("origin", "path", "on_screen", "hidden")} for b, p in now.items()}
    record["made_ahead"] = {b: evaluate(b, "document.visibilityState") for b, p in now.items()
                            if b != found and p.get("origin", "").startswith("cmux-page://") and not p.get("on_screen")
                            and b in before and not before[b].get("origin", "").startswith("cmux-page://")}
    record["windows"] = [{k: w.get(k) for k in ("id", "visible", "occluded", "key", "frame")} for w in shell_windows()]
    after = cef()
    record["adopted_counter"] = None if adopted_before is None else (after.get("page_placeholders_adopted") or 0) - adopted_before
    record["thaw_visibility_reads"] = None if reads_before is None else (after.get("thaw_visibility") or {}).get("reads", 0) - reads_before
    RESULTS["pages"].append(record)
    save()
    visible_from = next((t for t, v in samples if v == "visible"), None)
    raf = record["raf"] if isinstance(record["raf"], dict) else {}
    seen = "browser %s adopted=%s first=%s visible_from=%ss last=%s raf=%s (%s ms) reads=%s; pages made ahead off screen: %s" % (
        found, record["adopted_placeholder"], first, visible_from, samples[-1][1] if samples else None, raf.get("raf"), raf.get("ms"),
        record["thaw_visibility_reads"], record["made_ahead"] or "none")
    check(visible_from is not None and visible_from <= 2.5 and all(v == "visible" for t, v in samples if t >= visible_from),
          "%s: the page is visible within 2.5 s of its open and stays so (%s)" % (name, seen))
    check(raf.get("vs") == "visible" and (raf.get("raf") or 0) >= 20, "%s: the page draws animation frames (%s)" % (name, seen))
    return record


def panes():
    """Every pane of the app (`snapshot.get` topology): {"id", "selected_tab", "tabs": [{"id", "kind", "page", ...}]}."""
    found = []

    def walk(node):
        if isinstance(node, dict):
            if isinstance(node.get("tabs"), list) and str(node.get("id", "")).startswith("pane_"):
                found.append(node)
                return
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)
    walk(rpc("snapshot.get").get("topology") or {})
    return found


def pane_of(tab):
    return next((pane for pane in panes() if any(t.get("id") == tab for t in pane["tabs"])), None)


def hidden_tab_check():
    """A frozen background tab thawed by the neighbor wake (no agent call, no render window) stays hidden until shown.

    In a new workspace's pane: the probe page P, then four more tabs; the last is shown, so with
    `browser.keepNeighborTabsAwake` 1 (the default) P is no neighbor and freezes after `browser.freezeHiddenTabs`.
    Showing the tab next to P makes P a neighbor: BrowserHibernation.warm thaws it (CEFTab.setFrozen(false)) while it
    is still a background tab. Then P is shown. Its own log (visibilitychange with wall time and frame count) must say
    it stayed hidden, with no frames, from the thaw to the moment it was shown."""
    hidden = RESULTS["hidden_tab"]
    first = current_workspace()
    action("workspace.newAtBottom")
    workspace = wait(lambda: (lambda w: w if w and w != first else None)(current_workspace()), 10)
    if not workspace:
        # Never add the probe tabs to a workspace that was already there.
        print("INCONCLUSIVE: the hidden-tab workspace did not open", flush=True)
        return False
    tabs = []
    for index in range(5):
        made = action("openBrowser.chromium", {"url": URL + "?n=%d" % index})
        tab = (made.get("created") or [None])[0]
        if tab:
            wait(lambda: (lambda v: v if isinstance(v, dict) and v.get("vs") else None)(page_eval(tab, FRAMES, 10)), 20, 0.25)
        tabs.append(tab)
    probe = tabs[0]
    pane = pane_of(probe)
    order = [t["id"] for t in (pane or {}).get("tabs") or []]
    hidden.update({"workspace": workspace, "probe": probe, "tabs": tabs, "order": order})
    if not probe or probe not in order or not all(tabs):
        print("INCONCLUSIVE: the hidden-tab pane did not open (%s)" % hidden, flush=True)
        return False
    index = order.index(probe)
    # Show a tab two or more steps from P (no neighbor of it, wrapping), wait for P to freeze, then show P's neighbor.
    far = next((t for t in order if t in tabs and min((order.index(t) - index) % len(order), (index - order.index(t)) % len(order)) >= 2), None)
    near = order[(index + 1) % len(order)]
    hidden.update({"far": far, "near": near})
    action("tab.focus", target=far)
    shown_far = wait(lambda: (pane_of(probe) or {}).get("selected_tab") == far, 5, 0.1)
    hidden_at = time.monotonic()
    froze_at = wait(lambda: round(time.monotonic() - hidden_at, 1) if probe in frozen() else None, opts.freeze_wait, 1.0)
    hidden.update({"shown_far": bool(shown_far), "froze_at_s": froze_at})
    if froze_at is None:
        print("INCONCLUSIVE: the background tab did not freeze in %s s" % opts.freeze_wait, flush=True)
        return False
    reads = (cef().get("thaw_visibility") or {}).get("reads")
    thaw_at = time.time() * 1000
    action("tab.focus", target=near)
    thawed = wait(lambda: probe not in frozen(), 10, 0.1)
    hidden["thawed_by_neighbor"] = bool(thawed)
    time.sleep(2.0)  # sleep-ok: P stays a thawed background tab for 2 s, the window in which it must stay hidden
    after = (cef().get("thaw_visibility") or {}).get("reads")
    hidden["thaw_visibility_reads"] = None if reads is None or after is None else after - reads
    shown_at = time.time() * 1000
    action("tab.focus", target=probe)
    wait(lambda: (pane_of(probe) or {}).get("selected_tab") == probe, 5, 0.05)
    time.sleep(1.0)  # sleep-ok: the shown tab's first frames
    state = page_eval(probe, FRAMES)
    hidden["shown_at_ms"] = shown_at
    hidden["state"] = state
    hidden["shot"] = shot("hidden-tab-shown")
    log = state.get("log") if isinstance(state, dict) else None
    log = log or []
    samples = (state.get("samples") if isinstance(state, dict) else None) or []
    hidden["log"] = log
    hidden["thaw_at_ms"] = thaw_at
    if not thawed:
        print("INCONCLUSIVE: the neighbor wake did not thaw the tab (log %s)" % log, flush=True)
        return False
    # Between the thaw (its neighbor shown) and the show, less 50 ms of clock slack each side: the page's own
    # visibility changes ([page ms, state, kind, wall ms, frames]) and its 250 ms samples ([wall ms, frames, state]).
    window = [entry for entry in log if thaw_at + 50 < entry[3] < shown_at - 50]
    in_window = [sample for sample in samples if thaw_at + 50 < sample[0] < shown_at - 50]
    early = [entry for entry in window if entry[1] == "visible"] + [sample for sample in in_window if sample[2] == "visible"]
    def rate(points):
        return (points[-1][1] - points[0][1]) * 1000.0 / (points[-1][0] - points[0][0]) if len(points) >= 2 and points[-1][0] > points[0][0] else 0.0
    # The frame rate before the thaw (4 s while frozen) and after it: the thaw adds none. A hidden child-window page runs
    # none; a hidden in-tree page already ran some before this fix (reported, not judged here).
    before_thaw = [sample for sample in samples if thaw_at - 4000 < sample[0] < thaw_at - 50]
    rates = {"before_thaw_fps": round(rate(before_thaw), 1), "after_thaw_fps": round(rate(in_window), 1)}
    hidden["window"] = {"events": window, "samples": in_window, "rates": rates}
    resumed = any(entry[2] == "resume" for entry in log)
    # At least one of the page's own samples between the thaw and the show: no observation is no evidence.
    check(bool(in_window) and not early and rates["after_thaw_fps"] <= rates["before_thaw_fps"] * 1.5 + 2,
          "hidden tab: frozen as a background tab (at %ss), thawed by the neighbor wake (page resume event: %s), it stayed "
          "hidden until shown and the thaw added no frames (%d samples in the %.1f s before the show, all %s; frames/s "
          "before the thaw %s, after %s; visibility reads %s; events then: %s)" % (
              froze_at, resumed, len(in_window), (shown_at - thaw_at) / 1000, sorted({sample[2] for sample in in_window}),
              rates["before_thaw_fps"], rates["after_thaw_fps"], hidden["thaw_visibility_reads"], window))
    shown = next((entry for entry in log if entry[1] == "visible" and entry[3] >= shown_at - 50), None)
    check(isinstance(state, dict) and state.get("vs") == "visible" and shown is not None,
          "hidden tab: visible once shown (%s, became visible %s ms after the show)" % (
              state.get("vs") if isinstance(state, dict) else state, round(shown[3] - shown_at) if shown else None))
    return True


status = 0
try:
    if bench is not None:
        bench.launch(timeout=180)
    ready = wait(lambda: (lambda t: t if t.get("loaded") and not t.get("settling") else None)(rpc("snapshot.get", {}, 10).get("topology") or {}), 90, 0.5)
    state = cef()
    RESULTS["cef_at_start"] = {k: state.get(k) for k in ("in_tree", "state", "spare_window", "spare_page", "spare_pages_taken",
                                                          "page_spare_window", "page_placeholders_adopted", "thaw_visibility")}
    in_tree = state.get("in_tree")
    RESULTS["in_tree"] = in_tree
    safe_print("in_tree=%s page_spare_window=%s" % (in_tree, state.get("page_spare_window")), flush=True)
    setup_ok = bool(ready)
    if opts.in_tree and (in_tree == "on") != (opts.in_tree == "on"):
        safe_print("INCONCLUSIVE: the build runs with in_tree=%s, not %s" % (in_tree, opts.in_tree), flush=True)
        setup_ok = False
    # A Debug Settings tab a restored session kept: closed, so the open below makes a new page.
    close_page_tabs("cmux-page://cmux.debug-settings", "Debug Settings")
    first = current_workspace()
    action("workspace.newAtBottom")
    home = wait(lambda: (lambda w: w if w and w != first else None)(current_workspace()), 10)
    RESULTS["home"] = home
    setup_ok = setup_ok and bool(home)
    check(setup_ok, "setup: the app answers, runs in the asked mode and opened a workspace (in_tree=%s)" % in_tree)
    save()
    if not setup_ok:
        status = 2
    else:
        # A build with no cmux page yet has no pages' spare: its first page builds its own window.
        probe_adopting("debug-settings", lambda: action("openDebugSettings"), "cmux-page://cmux.debug-settings")
        probe_adopting("new-tab-page", lambda: action("newTab.page"), "cmux-page://cmux.agent")
        probe_page("settings", lambda: action("openSettings"), "cmux-page://cmux.settings", required=False)
        probe_page("diff-viewer", lambda: action("openDiffViewer"), "cmux-page://cmux.diff", required=False)
        if not opts.no_new_window:
            def new_window_page():
                made = action("newWindow")
                wait(lambda: len(shell_windows()) >= 2, 10)
                time.sleep(1.0)  # sleep-ok: the new window's first workspace settles before its New Tab page
                # Its first tab, so the page opens in the new window's pane (a script's action runs in the active one).
                first_tab = next((c for c in made.get("created") or [] if str(c).startswith("tab_")), None)
                pane = (pane_of(first_tab) or {}).get("id") if first_tab else None
                return {"window": made, "pane": pane, "page": action("newTab.page", target=pane)}
            probe_page("new-window-new-tab-page", new_window_page, "cmux-page://cmux.agent")
            show(home)

        # The web side: a first Chromium tab, then a second that takes the web spare page made after it.
        web = RESULTS["web"]

        def open_web():
            made = action("openBrowser.chromium", {"url": URL})
            tab = (made.get("created") or [None])[0]
            loaded = wait(lambda: (lambda v: v if isinstance(v, dict) and v.get("vs") else None)(page_eval(tab, FRAMES, 10)), 20, 0.25) if tab else None
            return tab, made, loaded

        def frames_over(tab, seconds):
            first = page_eval(tab, FRAMES)
            time.sleep(seconds)  # sleep-ok: the observation window over which the page's own frame counter must move
            second = page_eval(tab, FRAMES)
            moved = (second.get("frames") or 0) - (first.get("frames") or 0) if isinstance(first, dict) and isinstance(second, dict) else None
            return {"vs": second.get("vs") if isinstance(second, dict) else None, "frames": moved, "seconds": seconds,
                    "log": second.get("log") if isinstance(second, dict) else None}

        web["first_tab"], _, _ = open_web()
        web["spare_waiting"] = wait(lambda: cef().get("spare_page") == "waiting", 45, 0.5)
        web["spare_before"] = {k: cef().get(k) for k in ("spare_window", "spare_page", "spare_pages_taken")}
        tab, web["opened"], web["loaded"] = open_web()
        web["tab"] = tab
        web["shown"] = frames_over(tab, 1.0) if tab else None
        web["spare_after"] = {k: cef().get(k) for k in ("spare_window", "spare_page", "spare_pages_taken")}
        web["shot"] = shot("web-tab")
        took = (web["spare_after"].get("spare_pages_taken") or 0) > (web["spare_before"].get("spare_pages_taken") or 0)
        web["took_spare_page"] = took
        shown = web["shown"] or {}
        check(shown.get("vs") == "visible" and (shown.get("frames") or 0) >= 20,
              "web tab (took the web spare page: %s): visible and drawing (%s, %s frames in 1 s)" % (took, shown.get("vs"), shown.get("frames")))
        save()

        if not opts.no_hidden_tab and not hidden_tab_check() and status == 0:
            status = 2
        save()
        adopted = [p["page"] for p in RESULTS["pages"] if p.get("adopted_placeholder")]
        RESULTS["adopted_pages"] = adopted
        safe_print("pages that took the placeholder: %s" % adopted, flush=True)
        if not adopted and status == 0:
            safe_print("INCONCLUSIVE: no page took the pages' spare placeholder", flush=True)
            status = 2
        RESULTS["cef_at_end"] = {k: cef().get(k) for k in ("in_tree", "page_spare_window", "page_placeholders_adopted", "thaw_visibility",
                                                            "spare_pages_taken")}
        if any(not c["ok"] for c in RESULTS["checks"]):
            status = 1
except Inconclusive as reason:
    safe_print("INCONCLUSIVE: %s" % reason, flush=True)
    status = 2
finally:
    try:
        if bench is not None:
            bench.stop()
    finally:
        server.shutdown()
        RESULTS["status"] = status
        save()
print("PASS" if status == 0 else ("FAILED" if status == 1 else "INCONCLUSIVE"), flush=True)
sys.exit(status)
