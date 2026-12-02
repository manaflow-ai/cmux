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
take the pages' spare placeholder: Debug Settings, Settings, a New Tab page, and the New Tab page of a new window. For
each it waits until the pages' spare window is live (`debug.cef` page_spare_window, on a build that reports it),
opens the page, and through `debug.cef_page_devtools` reads `document.visibilityState` every 150 ms for 3 s and
counts animation frames over 800 ms. A page took the placeholder when its browser was the placeholder's
(`debug.cef_pages` before the open). Each must be visible from its first second and draw frames.

Then the web side: a Chromium tab of a local page takes the web spare page (thawed the same way). It must be visible
and draw frames. The hidden-tab freeze (BrowserHibernation, `browser.freezeHiddenTabs`, 30 s) also freezes through
DevTools while the shim has no renderer-path freeze, so its thaw reads visibility too: the tab's workspace is hidden
until the tab freezes (`debug.surfaces` hibernation.frozen; only the app's own state is read meanwhile), then an agent
call (`browser.page.eval`) thaws it. It must stay hidden (no animation frames, no `visibilitychange` to visible) while
its workspace is hidden, and be visible once shown.

`--in-tree on|off` checks the build runs in that mode (`debug.cef` in_tree); `--shots` writes each page's window
picture through CuaDriver (never focus). Writes DIR/results.json. Exit 0: every check passed; 1: a check failed; 2:
inconclusive (setup failed, the mode differs, or the hidden tab never froze). It never activates the app or posts
system-wide input.
"""
import argparse, http.server, json, os, socket, subprocess, sys, threading, time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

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
const d = document.documentElement.dataset, log = [[Math.round(performance.now()), document.visibilityState, 'start']];
const keep = () => { d.vis = JSON.stringify(log); };
document.addEventListener('visibilitychange', () => { log.push([Math.round(performance.now()), document.visibilityState, 'change']); keep(); });
document.addEventListener('freeze', () => { log.push([Math.round(performance.now()), 'frozen', 'freeze']); keep(); });
document.addEventListener('resume', () => { log.push([Math.round(performance.now()), document.visibilityState, 'resume']); keep(); });
keep();
const tick = (now) => { document.getElementById('t').textContent = (now / 1000).toFixed(1) + ' s'; requestAnimationFrame(tick); };
requestAnimationFrame(tick);
</script>"""

# Counts animation frames over 800 ms (a hidden page runs none: the timer answers at 1.5 s, or later when throttled).
RAF = ("new Promise(r => { let n = 0, done = false; const t0 = performance.now();"
       " const out = (x) => { if (!done) { done = true; r(JSON.stringify(Object.assign({vs: document.visibilityState,"
       " raf: n, ms: Math.round(performance.now() - t0), w: innerWidth, h: innerHeight,"
       " log: document.documentElement.dataset.vis ? JSON.parse(document.documentElement.dataset.vis) : null}, x))) } };"
       " const f = () => { n++; if (performance.now() - t0 < 800) requestAnimationFrame(f); else out({}) };"
       " requestAnimationFrame(f); setTimeout(() => out({timeout: true}), 1500) })")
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


def spare_live(seconds):
    """Waits for the pages' spare window to be live; its state ("unreported" on a build without the field)."""
    state = cef().get("page_spare_window")
    if state is None:
        time.sleep(3.0)  # sleep-ok: a build without the field: one idle moment for its spare (it is not readable)
        return "unreported"
    return wait(lambda: (lambda s: s if s == "live" else None)(cef().get("page_spare_window")), seconds, 0.25) or cef().get("page_spare_window")


def probe_page(name, open_page, origin):
    """Opens a cmux page and reads its visibility from its first answer; the record."""
    spare = spare_live(30)
    before, adopted_before = pages(), cef().get("page_placeholders_adopted")
    reads_before = (cef().get("thaw_visibility") or {}).get("reads")
    opened_at = time.monotonic()
    opened = open_page()
    found = wait(lambda: next((b for b, p in pages().items() if p.get("origin") == origin and (b not in before or before[b].get("origin") != origin)), None), 10, 0.03)
    record = {"page": name, "origin": origin, "spare_before": spare, "opened": opened, "browser": found}
    if found is None:
        record["error"] = "no new %s page" % origin
        RESULTS["pages"].append(record)
        check(False, "%s: the page opened (%s)" % (name, opened))
        return record
    record["adopted_placeholder"] = found in before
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
    record["windows"] = [{k: w.get(k) for k in ("id", "visible", "occluded", "key", "frame")} for w in shell_windows()]
    after = cef()
    record["adopted_counter"] = None if adopted_before is None else (after.get("page_placeholders_adopted") or 0) - adopted_before
    record["thaw_visibility_reads"] = None if reads_before is None else (after.get("thaw_visibility") or {}).get("reads", 0) - reads_before
    RESULTS["pages"].append(record)
    save()
    visible_from = next((t for t, v in samples if v == "visible"), None)
    raf = record["raf"] if isinstance(record["raf"], dict) else {}
    seen = "adopted=%s first=%s visible_from=%ss last=%s raf=%s (%s ms) reads=%s" % (
        record["adopted_placeholder"], first, visible_from, samples[-1][1] if samples else None, raf.get("raf"), raf.get("ms"),
        record["thaw_visibility_reads"])
    check(visible_from is not None and visible_from <= 1.5 and all(v == "visible" for t, v in samples if t >= 1.5),
          "%s: the page is visible within 1.5 s of its open and stays so (%s)" % (name, seen))
    check(raf.get("vs") == "visible" and (raf.get("raf") or 0) >= 20, "%s: the page draws animation frames (%s)" % (name, seen))
    return record


def tab_ids(kind=None):
    found = []

    def walk(node):
        if isinstance(node, dict):
            for tab in node.get("tabs") or []:
                if isinstance(tab, dict) and tab.get("id") and (kind is None or tab.get("kind") == kind):
                    found.append(tab["id"])
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)
    walk(rpc("snapshot.get"))
    return found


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
    print("in_tree=%s page_spare_window=%s" % (in_tree, state.get("page_spare_window")), flush=True)
    setup_ok = bool(ready)
    if opts.in_tree and (in_tree == "on") != (opts.in_tree == "on"):
        print("INCONCLUSIVE: the build runs with in_tree=%s, not %s" % (in_tree, opts.in_tree), flush=True)
        setup_ok = False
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
        if cef().get("page_spare_window") == "none":
            probe_page("first-settings", lambda: action("openSettings"), "cmux-page://cmux.settings")
        probe_page("debug-settings", lambda: action("openDebugSettings"), "cmux-page://cmux.debug-settings")
        probe_page("settings", lambda: action("openSettings"), "cmux-page://cmux.settings")
        probe_page("new-tab-page", lambda: action("newTab.page"), "cmux-page://cmux.agent")
        if not opts.no_new_window:
            def new_window_page():
                made = action("newWindow")
                wait(lambda: len(shell_windows()) >= 2, 10)
                time.sleep(1.0)  # sleep-ok: the new window's first workspace settles before its New Tab page
                return {"window": made, "page": action("newTab.page")}
            probe_page("new-window-new-tab-page", new_window_page, "cmux-page://cmux.agent")
            show(home)

        # The web side: a Chromium tab takes the web spare page.
        web = RESULTS["web"]
        web["spare_before"] = {k: cef().get(k) for k in ("spare_window", "spare_page", "spare_pages_taken")}
        made = action("openBrowser.chromium", {"url": URL})
        tab = (made.get("created") or [None])[0]
        web["tab"], web["opened"] = tab, made
        loaded = wait(lambda: (lambda v: v if isinstance(v, dict) and v.get("vs") else None)(
            page_eval(tab, "JSON.stringify({vs: document.visibilityState, log: document.documentElement.dataset.vis || null})", 10)), 20, 0.25) if tab else None
        web["loaded"] = loaded
        time.sleep(1.0)  # sleep-ok: an observation window after the load: the page runs frames once shown
        web["shown"] = page_eval(tab, RAF) if tab else None
        web["spare_after"] = {k: cef().get(k) for k in ("spare_window", "spare_page", "spare_pages_taken")}
        web["shot"] = shot("web-tab")
        took = (web["spare_after"].get("spare_pages_taken") or 0) > (web["spare_before"].get("spare_pages_taken") or 0)
        web["took_spare_page"] = took
        shown = web["shown"] if isinstance(web["shown"], dict) else {}
        check(shown.get("vs") == "visible" and (shown.get("raf") or 0) >= 20,
              "web tab (took the web spare page: %s): visible and drawing (%s raf=%s)" % (took, shown.get("vs"), shown.get("raf")))
        save()

        if tab and not opts.no_hidden_tab:
            hidden = RESULTS["hidden_tab"]
            action("workspace.newAtBottom")
            away = wait(lambda: (lambda w: w if w and w != home else None)(current_workspace()), 10)
            hidden["away"] = away
            hidden_at = time.monotonic()
            froze_at = wait(lambda: round(time.monotonic() - hidden_at, 1) if tab in frozen() else None, opts.freeze_wait, 1.0)
            hidden["froze_at_s"] = froze_at
            if froze_at is None:
                print("INCONCLUSIVE: the hidden tab did not freeze in %s s" % opts.freeze_wait, flush=True)
                status = 2
            else:
                reads = (cef().get("thaw_visibility") or {}).get("reads")
                hidden["thaw"] = page_eval(tab, RAF)  # an agent call: thaws the tab (BrowserHibernation.noteAgentUse)
                time.sleep(1.5)  # sleep-ok: the thaw's answer and its visibility read land before the second read
                hidden["after_thaw"] = page_eval(tab, RAF)
                hidden["frozen_after_thaw"] = tab in frozen()
                after = (cef().get("thaw_visibility") or {}).get("reads")
                hidden["thaw_visibility_reads"] = None if reads is None else after - reads
                late = hidden["after_thaw"] if isinstance(hidden["after_thaw"], dict) else {}
                log = late.get("log") or []
                # The page's own visibility changes: none back to visible after the workspace hid it.
                hid = next((i for i, entry in enumerate(log) if entry[1] == "hidden"), len(log))
                woke = [entry for entry in log[hid:] if entry[1] == "visible"]
                check(late.get("vs") == "hidden" and (late.get("raf") or 0) == 0 and not woke,
                      "hidden tab: thawed by an agent call while its workspace is hidden, it stays hidden (froze at %ss; %s raf=%s; "
                      "visibility reads: %s; log: %s)" % (froze_at, late.get("vs"), late.get("raf"), hidden["thaw_visibility_reads"], log))
                hidden["shown_back"] = show(home)
                time.sleep(1.5)  # sleep-ok: the shown tab's first frames
                hidden["after_show"] = page_eval(tab, RAF)
                hidden["shot"] = shot("web-tab-shown-again")
                back = hidden["after_show"] if isinstance(hidden["after_show"], dict) else {}
                check(back.get("vs") == "visible" and (back.get("raf") or 0) >= 20,
                      "hidden tab: visible and drawing once its workspace shows (%s raf=%s)" % (back.get("vs"), back.get("raf")))
            save()
        RESULTS["cef_at_end"] = {k: cef().get(k) for k in ("in_tree", "page_spare_window", "page_placeholders_adopted", "thaw_visibility",
                                                            "spare_pages_taken")}
        if any(not c["ok"] for c in RESULTS["checks"]):
            status = 1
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
