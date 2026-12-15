#!/usr/bin/env python3
"""Live check: Chromium internal pages on a tagged build (spec decision CHROME-INTERNAL-PAGES, cx-ldj).

  scripts/cmux-next/chrome-internal-pages-live.py --tag <tag> [--out DIR] [--app PATH]

Launches the tagged app (no activation, automation socket, empty config) and
drives the person's paths through the debug socket only, then the agent path:

  1. New Tab field: `chrome://extensions` (no trailing slash) + Return opens a
     Chromium tab on Chromium's canonical `chrome://extensions/`;
  2. omnibar: `chrome://ver` offers a `chrome://version` row;
  3. omnibar: `CHROME://Version` loads `chrome://version/`, and the omnibar
     then shows `chrome://version` with its scheme;
  4. omnibar: `about:history` shows cmux's History page, not Chromium's;
  5. omnibar: `chrome://settings` opens Settings > Browser;
  6. agent path (browser.page.*): navigate to `chrome://flags` is refused
     (`forbidden`), and the tab, now agent-driven, leaves `chrome://version`.
  7. New Tab page's toolbar address bar: `chrome://version` opens Chromium's
     version page in a Chromium tab, never a web search;
  8. from cmux's History page: `about:version` leaves History for Chromium's
     `chrome://version/`;
  9. from cmux's History page: `chrome://downloads` leaves History for
     Chromium's `chrome://downloads/`;
 10. a link from cmux's Bookmarks page (a click, then the page's own open call) to
     `chrome://version/` leaves Bookmarks for Chromium's page;
 11. About cmux names the Chromium and Ghostty versions.

Saves a window snapshot (debug.window_snapshot, Chromium pages composited)
after steps 1, 3 to 10. GUI host only (cmux-lawrence-2 or the M1 Max
through nx-remote). Quits the app and stops the tag's daemons at the end.
Exits 1 when a check fails.
"""
import argparse, glob, json, os, plistlib, socket, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tag_teardown import TagTeardown  # noqa: E402
from safe_log import safe_print  # noqa: E402  (a line before a kill never skips the kill)
from state_wait import wait_stable  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
parser.add_argument("--out", default=os.environ.get("NX_ARTIFACTS") or tempfile.mkdtemp(prefix="chrome-internal-pages-"))
parser.add_argument("--app", help="tagged .app (default: found in DerivedData)")
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)

APP = opts.app or next(iter(sorted(glob.glob(os.path.expanduser(
    f"~/Library/Developer/Xcode/DerivedData/*/Build/Products/Debug/cmux DEV {opts.tag}.app")))), None)
if not APP:
    sys.exit(f"no tagged app for {opts.tag}")
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    BINARY = os.path.join(APP, "Contents/MacOS", plistlib.load(f)["CFBundleExecutable"])
SOCKET = f"/tmp/cmux-debug-{opts.tag}.sock"
SCRATCH = tempfile.mkdtemp(prefix=f"chrome-internal-{opts.tag}-")
CONFIG = os.path.join(SCRATCH, "cmux.json")
with open(CONFIG, "w") as f:
    f.write("{}\n")
failures = []


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    if not ok:
        failures.append(what)


def call(method, params=None, timeout=30):
    """The raw reply: {"ok": true, "result": ...} or {"ok": false, "error": {...}}."""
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
        return json.loads(buf)
    except (OSError, ValueError) as error:
        return {"ok": False, "error": {"code": "socket", "message": str(error)}}


def rpc(method, params=None):
    reply = call(method, params)
    return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}


def wait_for(predicate, what, seconds=20):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:  # bounded wait for the app's own state
        value = predicate()
        if value:
            return value
        time.sleep(0.25)
    check(False, f"timed out: {what}")
    return None


def chromium_tabs():
    """Shown Chromium tabs: [{tab, pane, url, title}]."""
    report = rpc("debug.cef") or {}
    return report.get("devtools") or [] if isinstance(report, dict) else []


def focused_pane():
    for window in (rpc("debug.surfaces") or {}).get("windows") or []:
        for pane in window.get("panes") or []:
            if pane.get("focused"):
                return pane
    return None


def chromium_url():
    """The URL of the Chromium page in the focused pane, or None."""
    pane = focused_pane()
    for tab in chromium_tabs():
        if pane and tab.get("pane") == pane.get("pane"):
            return tab.get("url")
    return None


def painted_pane(what):
    """Before a snapshot: the focused pane's content is in and not blank, and its state and the omnibar hold for 0.5 s."""
    def read():
        pane = focused_pane() or {}
        if not pane.get("content_installed") or pane.get("blank") or pane.get("phase") == "loading":
            return None
        state = {k: pane.get(k) for k in ("pane", "kind", "selected_tab", "shown_tab", "content_installed", "blank", "phase")}
        return json.dumps([state, omnibar().get("text")], sort_keys=True)
    quiet_wait(read, 10)
    wait_stable(read, what, timeout=10, interval=0.1, reads=5, raise_on_timeout=False)


def omnibar(params=None):
    return rpc("debug.omnibar", params) or {}


def snapshot(name):
    reply = rpc("debug.window_snapshot", {"path": os.path.join(opts.out, f"{name}.png")})
    keys = ("method", "chromium_pages", "chromium_pages_composited", "refusal_hud", "path")
    print("snapshot", name, {k: reply.get(k) for k in keys} if isinstance(reply, dict) else reply, flush=True)


def quiet_wait(predicate, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:  # bounded wait for the app's own state
        value = predicate()
        if value:
            return value
        time.sleep(0.25)
    return None


def new_tab_submit(text):
    """The person's New Tab field: open the page, wait until its field has focus, type `text` key by
    key, and press Return once the field holds all of it. Test workaround for cx-9fl (keys typed into
    a New Tab page that is still starting are lost, even after its field has focus): retype, at most
    3 times, after deleting what arrived."""
    def field():
        f = rpc("debug.new_tab", {"action": "field"})
        return f if isinstance(f, dict) and "error" not in f else {}

    rpc("debug.new_tab", {"action": "open_and_type", "text": ""})
    if not quiet_wait(lambda: field() if field().get("focused") and field().get("text") == "" else None, 30):
        print(f"note: New Tab field not ready: {field()}", flush=True)
    for attempt in range(3):
        for character in text:
            rpc("debug.key", {"key": character})
        if quiet_wait(lambda: field().get("text") == text or None, 5):
            break
        arrived = field().get("text") or ""
        print(f"note: cx-9fl: New Tab field held {arrived!r} after typing {text!r} (attempt {attempt + 1})", flush=True)
        for _ in arrived:
            rpc("debug.key", {"key": "delete"})
        quiet_wait(lambda: field().get("text") == "" or None, 5)
    rpc("debug.key", {"key": "return"})


def type_in_omnibar(text, commit=True, any_bar=False):
    """`any_bar`: the focused pane's bar even when it is no browser tab's (the New Tab page's own)."""
    return rpc("debug.omnibar_type", {"text": text, "commit": commit, "any_bar": any_bar}) or {}


def find_id(value, url_prefix):
    """The id of the first bookmark in a `bookmark.list` reply whose url starts with `url_prefix`."""
    if isinstance(value, dict):
        if str(value.get("url") or "").startswith(url_prefix) and value.get("id"):
            return value["id"]
        value = list(value.values())
    if isinstance(value, list):
        for item in value:
            found = find_id(item, url_prefix)
            if found:
                return found
    return None


def show_app_page(address, what):
    """A person's Chromium tab, then `address` (about:history, about:bookmarks) typed in its omnibar:
    the tab shows cmux's own page, so no Chromium page is in the focused pane."""
    new_tab_submit("chrome://extensions")
    wait_for(lambda: (chromium_url() or "").startswith("chrome://extensions"), f"a Chromium tab before {what}", 60)
    type_in_omnibar(address)
    return wait_for(lambda: chromium_url() is None or None, f"the pane shows {what}", 20)


def leaves_for(expected, what, seconds=30):
    """The focused pane shows Chromium's `expected` page (not the cmux page it came from), and the
    omnibar names it."""
    url = wait_for(lambda: chromium_url() if (chromium_url() or "") == expected else None, what, seconds)
    check(url == expected, f"{what}: the pane shows Chromium's {expected}: {chromium_url()!r}")
    if url != expected:  # what the pane holds instead, for the failure's cause
        print(f"diagnose {what}: pane {json.dumps(focused_pane(), sort_keys=True)}", flush=True)
        print(f"diagnose {what}: chromium tabs {json.dumps(chromium_tabs(), sort_keys=True)}", flush=True)
    shown = omnibar().get("text")
    check(shown == expected.rstrip("/"), f"{what}: the omnibar shows {expected.rstrip('/')}: {shown!r}")
    return url


teardown = TagTeardown(APP)
teardown.install()
if os.path.exists(SOCKET):
    os.unlink(SOCKET)
app = subprocess.Popen([BINARY], env={
    "HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation",
    "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_CONFIG_FILE": CONFIG,
    "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1200,800"},
    stdout=open(os.path.join(opts.out, "app.log"), "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
safe_print(f"app pid {app.pid}, scratch {SCRATCH}, out {opts.out}", flush=True)
try:
    wait_for(lambda: os.path.exists(SOCKET) and "error" not in (rpc("debug.focus") or {"error": 1}), "app socket", 180)
    if not (rpc("debug.surfaces") or {}).get("windows"):
        rpc("action.run", {"action": "newWindow", "origin": "script"})
    # A fresh launch can open on Home with no workspace: make one, so a pane exists for the New Tab page.
    if not quiet_wait(focused_pane, 15):
        safe_print("run newTab", rpc("action.run", {"action": "newTab", "origin": "script", "focus": True}), flush=True)
    wait_for(focused_pane, "a focused pane", 60)

    # 1. The New Tab field, no trailing slash.
    new_tab_submit("chrome://extensions")
    url = wait_for(lambda: chromium_url() if (chromium_url() or "").startswith("chrome://extensions") else None,
                   "a Chromium tab on chrome://extensions", 90)
    check(url == "chrome://extensions/", f"New Tab chrome://extensions loads the canonical URL: {url}")
    if url is None:
        safe_print(f"note: focused pane {focused_pane()}; chromium tabs {chromium_tabs()}", flush=True)
    wait_for(lambda: any((t.get("title") or "") for t in chromium_tabs()), "the extensions page title", 20)
    snapshot("1-extensions-no-slash")

    # 2. Completion and display (in a Chromium tab, also when step 1 failed).
    if not chromium_url():
        new_tab_submit("chrome://version")
        wait_for(lambda: chromium_url(), "a Chromium tab for the omnibar steps", 90)
    type_in_omnibar("chrome://ver", commit=False)
    # Rows arrive from the suggestion actor after the keystroke.
    rows = wait_for(lambda: [r for r in omnibar().get("rows") or [] if "chrome://version" in r], "a chrome://version row", 10)
    check(bool(rows), f"chrome://ver offers chrome://version: {omnibar().get('rows')}")
    # Escape closes the popup first, then reverts the text.
    for _ in range(4):
        if omnibar().get("phase") in ("idle", "focused"):
            break
        rpc("debug.key", {"key": "escape"})

    # 3. Case and canonical form.
    type_in_omnibar("CHROME://Version")
    url = wait_for(lambda: chromium_url() if (chromium_url() or "").startswith("chrome://version") else None,
                   "chrome://version", 30)
    check(url == "chrome://version/", f"CHROME://Version loads chrome://version/: {url}")
    # After a commit the field is not edited: it shows the display text, with the scheme.
    deadline = time.monotonic() + 10
    while omnibar().get("phase") not in ("idle", "committing") and time.monotonic() < deadline:
        time.sleep(0.25)  # bounded wait for the reducer to leave editing
    shown = omnibar().get("text")
    check(shown == "chrome://version", f"the omnibar shows chrome://version with its scheme: {shown!r}")
    painted_pane("the chrome://version pane")  # paint before the snapshot (screenshot only)
    snapshot("2-version")

    # 6. The agent path (browser.page.*, the focused tab) on this Chromium page. It marks the tab
    #    agent-driven, so step 4 opens a new person tab.
    # The first agent op on a person's tab rebuilds it (`unavailable`, retry), and an agent-driven
    # tab leaves Chromium's own page (CEFAgentURLGuard).
    nav = call("browser.page.navigate", {"url": "chrome://flags"})
    if (nav.get("error") or {}).get("code") == "unavailable":
        wait_for(lambda: chromium_url() is not None or None, "the rebuilt page", 20)
        nav = call("browser.page.navigate", {"url": "chrome://flags"})
    code = (nav.get("error") or {}).get("code")
    check(not nav.get("ok") and code == "forbidden", f"agent navigate to chrome://flags is refused: {nav}")
    left = wait_for(lambda: not (chromium_url() or "").startswith("chrome://") or None, "the agent-driven tab leaves chrome://", 20)
    check(bool(left) and not (chromium_url() or "").startswith("chrome://flags"),
          f"the agent-driven tab shows no Chromium page: {chromium_url()}")
    snapshot("3-agent-refused")

    # 4. A page cmux shows itself: a new person tab, so the agent-driven tab above is not reused.
    new_tab_submit("chrome://extensions")
    wait_for(lambda: (chromium_url() or "").startswith("chrome://extensions"), "a second extensions tab", 60)
    type_in_omnibar("about:history")
    left = wait_for(lambda: chromium_url() is None or None, "the pane leaves Chromium for the History page", 20)
    check(bool(left) and not any((t.get("url") or "").startswith("chrome://history") for t in chromium_tabs()),
          f"about:history shows cmux's History page, not Chromium's: {chromium_tabs()}")
    shown = omnibar().get("text")
    check(shown in ("history", "cmux://history"), f"the omnibar names the History page: {shown!r}")
    painted_pane("the History pane")
    snapshot("4-about-history")

    # 5. chrome://settings opens Settings > Browser.
    new_tab_submit("chrome://settings")
    page = wait_for(lambda: (lambda s: s if isinstance(s, dict) and s.get("painted") else None)(
        rpc("debug.page", {"page": "cmux.settings"})), "Settings painted", 40)
    check(bool(page), "chrome://settings opens Settings")
    check(not any((t.get("url") or "").startswith("chrome://settings") for t in chromium_tabs()),
          f"no Chromium settings tab: {chromium_tabs()}")
    painted_pane("the Settings pane")
    snapshot("5-settings")

    # 7. The New Tab page's toolbar address bar (not its center field): a Chromium page, never a search.
    rpc("debug.new_tab", {"action": "open_and_type", "text": ""})
    quiet_wait(lambda: (rpc("debug.new_tab", {"action": "field"}) or {}).get("focused") or None, 30)
    typed = type_in_omnibar("chrome://version", any_bar=True)
    check(typed.get("typed") is True, f"the New Tab toolbar bar took the text: {typed}")
    url = wait_for(lambda: chromium_url() if (chromium_url() or "").startswith("chrome://version") else None,
                   "New Tab toolbar chrome://version", 60)
    check(url == "chrome://version/", f"New Tab toolbar chrome://version opens Chromium's page: {url!r}")
    check(not any("google." in (t.get("url") or "") for t in chromium_tabs()),
          f"New Tab toolbar chrome://version is not a web search: {chromium_tabs()}")
    painted_pane("the New Tab chrome://version pane")
    snapshot("7-new-tab-toolbar-version")

    # 8. From cmux's History page: about:version normalizes and leaves History.
    check(bool(show_app_page("about:history", "the History page")), "about:history shows the History page")
    type_in_omnibar("about:version")
    leaves_for("chrome://version/", "History page about:version")
    painted_pane("the version pane after History")
    snapshot("8-history-about-version")

    # 9. From cmux's History page: chrome://downloads is Chromium's page (cmux has no downloads page of its own).
    check(bool(show_app_page("about:history", "the History page")), "about:history shows the History page again")
    type_in_omnibar("chrome://downloads")
    leaves_for("chrome://downloads/", "History page chrome://downloads")
    painted_pane("the downloads pane after History")
    snapshot("9-history-downloads")

    # 10. A link out of cmux's Bookmarks page (the page's own open call, as a double-click sends it).
    added = rpc("action.run", {"action": "bookmark.add", "args": {"url": "chrome://version/", "title": "Chromium version"},
                               "origin": "script"})
    bookmark = wait_for(lambda: find_id(rpc("bookmark.list"), "chrome://version"), "the chrome://version bookmark", 20)
    check(bool(bookmark), f"bookmark.add made a chrome://version bookmark: {added}")
    if bookmark and show_app_page("about:bookmarks", "the Bookmarks page"):
        wait_for(lambda: (lambda st: st if isinstance(st, dict) and st.get("painted") else None)(
            rpc("debug.page", {"page": "cmux.bookmarks"})), "the Bookmarks page painted", 30)
        # The page opens only on a person's input (its gesture gate): a real click into the page first.
        rpc("debug.mouse", {"pane": "focused"})
        opened = rpc("debug.page", {"page": "cmux.bookmarks", "action": "call", "op": "cmux.bookmarkPage.open",
                                    "params": {"bookmark": bookmark, "url": "chrome://version/", "disposition": "current"}})
        safe_print(f"bookmark open call: {opened}", flush=True)
        check(not (isinstance(opened, dict) and opened.get("error")), f"the Bookmarks page's open call ran: {opened}")
        leaves_for("chrome://version/", "Bookmarks page link to chrome://version")
        painted_pane("the version pane after Bookmarks")
        snapshot("10-bookmarks-link-version")

    # 11. About cmux names its engines: Chromium (a Chromium tab ran above, so its full version) and Ghostty.
    rpc("action.run", {"action": "about", "origin": "script"})
    texts = wait_for(lambda: (lambda r: r if isinstance(r, list) and any(  # debug.about_panel: the panel's texts
        line.startswith("Chromium ") for line in "\n".join(map(str, r)).splitlines()) else None)(
        rpc("debug.about_panel")), "About cmux shows the Chromium version", 20) or []
    lines = "\n".join(texts).splitlines()
    chromium = next((line for line in lines if line.startswith("Chromium ")), "")
    ghostty = next((line for line in lines if line.startswith("Ghostty ")), "")
    check(chromium.count(".") == 3, f"About cmux shows Chromium's full version: {chromium!r}")
    check(len(ghostty) > len("Ghostty "), f"About cmux shows the Ghostty version: {ghostty!r}")
    snapshot("11-about")
finally:
    rpc("action.run", {"action": "quitEndSessions"})
    try:
        app.wait(timeout=20)
    except subprocess.TimeoutExpired:
        app.kill()  # the exact PID this script started
        app.wait()
    teardown.end()

print(f"{len(failures)} failure(s); artifacts in {opts.out}")
sys.exit(1 if failures else 0)
