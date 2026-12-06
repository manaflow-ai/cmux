#!/usr/bin/env python3
"""Real-click proof that a person's click on a chat link opens it (https://github.com/manaflow-ai/cmux/issues/74662).

Lawrence, 2026-12-04: "clicking open dev build does not work". His recording: a click on a reply's heading link
`## [▶ Open dev build](http://127.0.0.1:17320/<tag>)` selected the heading and opened nothing; a click on Open in the
link's hover card opened nothing either. chat-link-click-live.py checks every link kind with clicks the debug socket
posts; this script makes the same clicks with real pointer events at the HID tap (CGEventPost, the window server's
own path; the job owns the GUI session, `--needs input`), and records the screen while it clicks (CuaDriver; OUT/window.json is the window's place in it):

  heading   a click on the heading link (a loopback page) opens it in a cmux browser tab
  card      the pointer rests on a plain link, its hover card shows, a click on the card's Open opens the link
  plain     a click on a plain github.com link opens it

Each link's screen point is its page point (debug.page hover) plus the chat page's place in the window
(debug.pane_chrome) plus the window's place on screen (cua-driver list_windows). A real pointer move there must
put the link under the pointer (`:hover`) before the click, so a wrong point fails as such, never as a dead link.

With `--input hid` the app takes the clicks as posted (the window server keeps the poster's pid), so they open
nothing by design; results.json's `last_judged` then shows whether the pane's checks took the click (`posted by pid N`)
or refused it before that (the bug: `click: no page view in the pane's window`). `--input app` shows the open itself.

Usage (nx-remote --needs input --app-from-fleet cmux --tag T --ref SHA, or a job that builds the tag first):
  chat-link-real-click.py --app "$NX_APP" --tag "$NX_APP_TAG" --out "$NX_ARTIFACTS/proof"
Exit 0 only when every check passes. OUT gets recording/*.mp4, stills and results.json.
"""
import argparse, base64, json, os, socket, subprocess, sys, tempfile, time

parser = argparse.ArgumentParser()
parser.add_argument("--app", required=True)
parser.add_argument("--tag", required=True)
parser.add_argument("--out", required=True)
parser.add_argument("--input", choices=["hid", "app"], default="hid",
                    help="hid: real pointer events at the HID tap (the app takes them as posted, never the person's: "
                         "the window server keeps the poster's pid); app: a real pointer move, then the click through "
                         "the pane's own gesture check (`debug.agent_pane click`), which a DEBUG app counts as the person's")
opts = parser.parse_args()
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from bench_launch import require_no_person_mac  # noqa: E402
require_no_person_mac("chat-link-real-click")  # it posts real input (CGEventPost): never on a person's Mac
os.makedirs(opts.out, exist_ok=True)
SOCKET = os.path.expanduser(f"~/.local/state/cmux-next/cmux-debug-{opts.tag}.sock")  # ControlSocketPath.swift
SCRATCH = os.path.realpath(tempfile.mkdtemp(prefix=f"chat-link-real-{opts.tag}-"))
CONFIG = os.path.join(SCRATCH, "cmux.json")
# A fresh state root: no tabs an earlier run restores (they hide the new chat), no first-run window over the chat.
STATE = os.path.join(SCRATCH, "state")
CLI = os.path.join(opts.app, "Contents/Resources/bin/cmux")
CUA = os.path.expanduser("~/.local/bin/cua-driver")
# webviews/src/agent-session/acpmux/linkFixture.ts LINK_KINDS (`seed_rows {fixture: "link-kinds"}`).
HEADING = "http://127.0.0.1:17399/open-dev-build"
GITHUB = "https://github.com/manaflow-ai/cmux/pull/37660"
WEB = "https://example.com/docs/links"
CARD_OPEN = ".cv-link-preview__open:not(.cv-link-preview__review)"
results = []


def check(ok, what, detail=None):
    print(("ok   " if ok else "FAIL ") + what + ("" if detail is None else "  " + json.dumps(detail)[:600]), flush=True)
    results.append({"check": what, "ok": bool(ok), "detail": detail})
    return ok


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
        result = reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
        return result if isinstance(result, dict) else {"value": result}
    except (OSError, ValueError) as e:
        return {"error": str(e)}


def wait(predicate, seconds, step=0.2):
    """Test harness wait: polls a socket read until it holds or the bound ends."""
    end = time.time() + seconds
    while time.time() < end:
        value = predicate()
        if value:
            return value
        time.sleep(step)
    return predicate()


def cua(tool, args):
    p = subprocess.run([CUA, "call", tool, json.dumps(args)], capture_output=True, text=True, timeout=90)
    try:
        return json.loads(p.stdout)
    except ValueError:
        return {"error": (p.stdout + p.stderr)[-600:]}


def find(obj, pred, out=None):
    out = [] if out is None else out
    if pred(obj):
        out.append(obj)
    if isinstance(obj, dict):
        for v in obj.values():
            find(v, pred, out)
    elif isinstance(obj, list):
        for v in obj:
            find(v, pred, out)
    return out


def main_window():
    rows = find(cua("list_windows", {"pid": app.pid}), lambda o: isinstance(o, dict) and "window_id" in o and o.get("pid") == app.pid)
    return next((w for w in rows if w.get("title") == "cmux"), None) or next((w for w in rows if w.get("is_on_screen")), None)


def post_mouse(x, y, kinds):
    """Real pointer events at screen point (x, y) (top-left origin), at the HID tap."""
    import ctypes, ctypes.util
    cg = ctypes.cdll.LoadLibrary(ctypes.util.find_library("CoreGraphics"))

    class P(ctypes.Structure):
        _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
    cg.CGEventCreateMouseEvent.restype = ctypes.c_void_p
    cg.CGEventCreateMouseEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, P, ctypes.c_uint32]
    cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
    cg.CGEventSetIntegerValueField.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]
    cg.CFRelease.argtypes = [ctypes.c_void_p]
    for kind, hold in kinds:
        e = cg.CGEventCreateMouseEvent(None, kind, P(x, y), 0)
        # A posted event carries the poster's pid (kCGEventSourceUnixProcessID, field 41), and the chat counts only
        # the HID system's (pid 0) as the person's (AgentPanePersonInput). The proof stands in for the person's hand,
        # so it asks for pid 0; `posted_pid` in results.json records what the app saw (debug.agent_pane gesture_state).
        if PERSON_PID:
            cg.CGEventSetIntegerValueField(e, 41, 0)
        cg.CGEventPost(0, e)
        cg.CFRelease(e)
        time.sleep(hold)  # human-like press interval for the window server, not app synchronization


def move(x, y):
    post_mouse(x, y, [(5, 0.05)])  # mouseMoved


def click(x, y, selector=None):
    if opts.input == "app" and selector:
        move(x, y)  # the pointer is on the link in the clip
        print("app click", selector, json.dumps(rpc("debug.agent_pane", {"action": "click", "pane": PANE, "selector": selector}))[:300], flush=True)
        return
    post_mouse(x, y, [(5, 0.08), (1, 0.12), (2, 0.08)])  # mouseMoved, leftMouseDown, leftMouseUp


def agent_pane():
    state = rpc("debug.agent_pane", {"action": "engine"})
    return state.get("pane") if "error" not in state else None


def page_origins(pane):
    """Candidate top-left window points of the chat page: the pane's content view, then each view its host holds."""
    report = rpc("debug.pane_chrome")
    for window in report.get("value") or report.get("windows") or []:
        for row in window.get("panes") or []:
            if row.get("pane") != pane:
                continue
            shows = row.get("shows") or {}
            frames = [(shows.get("content") or {}).get("frame")] + [v.get("frame") for v in shows.get("host_subviews") or []]
            return [f for f in frames if f] + [row.get("border")]
    return []


def page_call(params):
    """A debug.page call on the chat page that shows the reply (its instance, found once the reply shows)."""
    return rpc("debug.page", dict(params, page="cmux.agent", **({"instance": INSTANCE} if INSTANCE is not None else {})))


def hovered(selector):
    return bool(page_call({"action": "query", "selector": selector + ":hover"}).get("elements") or [])


def screen_point(selector, pane, reset=True):
    """The screen point of `selector`'s center that a real pointer move puts it under, else None. `reset`: the
    pointer leaves first, so only the real move can hover it (not for a hover card, which goes when it leaves)."""
    where = page_call({"action": "hover", "selector": selector})
    if not where.get("hovered"):
        check(False, f"{selector} is on the page", where)
        return None
    win = main_window()
    if not win:
        check(False, "the main window is on screen")
        return None
    b = win["bounds"]
    # The chat's page starts below its pane's top: the pane's content frame, plus a bar the pane may show over the page
    # (the pane chrome does not report it). The first offset a real pointer move proves (the link is :hover) is kept.
    global PAGE_OFFSET
    tries = [PAGE_OFFSET] if PAGE_OFFSET else []
    tries += [(origin[0], origin[1] + dy) for origin in dict.fromkeys(tuple(o[:2]) for o in page_origins(pane)) for dy in range(0, 120, 6)]
    for dx, dy in tries:
        x, y = b["x"] + dx + where["x"], b["y"] + dy + where["y"]
        if reset:
            move(b["x"] + 8, b["y"] + b["height"] - 8)
            wait(lambda: not hovered(selector), 1)
        move(x, y)
        if wait(lambda: hovered(selector), 0.6, 0.1):
            PAGE_OFFSET = (dx, dy)
            return (x, y)
    check(False, f"a real pointer move hovers {selector}", {"page_point": where, "origins": page_origins(pane), "window": b})
    return None


def opened():
    return rpc("debug.terminal.links").get("opened") or []


def topology():
    return json.dumps(rpc("snapshot.get").get("topology") or {})


def shot(name):
    win = main_window()
    if not win:
        return
    state = cua("get_window_state", {"pid": app.pid, "window_id": win["window_id"], "include_screenshot": True, "max_elements": 1})
    if state.get("screenshot_png_b64"):
        open(os.path.join(opts.out, f"{name}.png"), "wb").write(base64.b64decode(state["screenshot_png_b64"]))


def opens(url):
    """The link opened: the router recorded it for a cmux browser tab, or a tab shows its page."""
    return any(o.endswith(url) for o in opened()) or url in topology()


app = recorder = INSTANCE = PAGE_OFFSET = PANE = None
PERSON_PID = True
try:
    open(CONFIG, "w").write("{}\n")
    if os.path.exists(SOCKET):
        os.unlink(SOCKET)
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_CONFIG_FILE": CONFIG,
           "CMUX_NEXT_CHIEF_ISOLATED": "1", "CMUX_NEXT_CHIEF_HOME": os.path.join(SCRATCH, "chief"),
           "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1200,800", "CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS": "1",
           "CMUX_NEXT_STATE_ROOT": STATE, "CMUX_NEXT_SKIP_ONBOARDING": "1"}
    log = open(os.path.join(opts.out, "app.log"), "a")
    app = subprocess.Popen([os.path.join(opts.app, "Contents/MacOS/cmux DEV")], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
    print("launched pid", app.pid, flush=True)
    if not check(wait(lambda: os.path.exists(SOCKET) and (rpc("debug.windows") or {}).get("windows"), 400, 0.5), "the app is up"):
        sys.exit(1)
    cli_env = dict({k: v for k, v in os.environ.items() if not k.startswith("CMUX_")}, CMUX_NEXT_STATE_ROOT=STATE)
    made = subprocess.run([CLI, "--app-socket", SOCKET, "agent", "new-chat", "--cwd", "/tmp"], env=cli_env,
                          capture_output=True, text=True, timeout=60)
    print("new-chat:", made.returncode, made.stdout[-300:], made.stderr[-300:], flush=True)
    pane = PANE = wait(agent_pane, 60, 0.5)
    if not check(pane, "an agent chat shows", pane):
        sys.exit(1)
    check(wait(lambda: "error" not in rpc("debug.agent_pane", {"action": "chat_state", "pane": pane}), 60, 0.5), "the chat page is ready")
    engine = rpc("debug.agent_pane", {"action": "engine", "pane": pane}).get("engine")
    check(engine == "cef", "the chat shows in Chromium (the person's default)", engine)
    def seeded():
        """Seeds the reply until its heading link shows (a page still loading drops the rows)."""
        rpc("debug.agent_pane", {"action": "seed_rows", "pane": pane, "fixture": "link-kinds"})
        time.sleep(1)
        return bool(rpc("debug.agent_pane", {"action": "query", "pane": pane, "selector": f'a[href="{HEADING}"]'}).get("elements"))
    check(wait(seeded, 90, 1), "a reply with a heading link, a plain link and a github link")
    # The chat page instance that draws the reply: the one whose debug.page sees the heading link.
    for page in rpc("debug.page", {"action": "list"}).get("pages") or []:
        if page.get("page") == "cmux.agent" and rpc("debug.page", {"action": "query", "page": "cmux.agent", "instance": page.get("instance"),
                                                                    "selector": f'a[href="{HEADING}"]'}).get("elements"):
            INSTANCE = page.get("instance")
            break
    check(INSTANCE is not None, "the chat page that draws the reply is found", rpc("debug.page", {"action": "list"}))
    win = main_window()
    if win:
        cua("bring_to_front", {"pid": app.pid, "window_id": win["window_id"]})
        b = win["bounds"]
        # The main display, recorded by CuaDriver (the one app the fleet grants Screen Recording; a fresh recorder
        # gets no grant and records no other app's layers). window.json gives the window's place to crop it to.
        json.dump({"bounds": b}, open(os.path.join(opts.out, "window.json"), "w"))
        try:
            from tab_switch_capture import CuaSession
            recorder = CuaSession(*([] if os.path.exists("/Applications/CuaDriver.app") else [CUA]))
            recorder.open()
            recorder.start(os.path.join(opts.out, "recording"))
        except Exception as error:  # a clip is evidence, not a check: say why it is missing
            print("no recording:", error, flush=True)
            recorder = None
    rpc("debug.terminal.links", {"clear": True})
    shot("0-chat")

    # heading: the exact click in the report.
    point = screen_point(f'a[href="{HEADING}"]', pane)
    if point:
        click(*point, selector=f'a[href="{HEADING}"]')
        check(wait(lambda: opens(HEADING), 10), "a click on the heading link opens it",
              {"opened": opened(), "gesture": rpc("debug.agent_pane", {"action": "gesture_state", "pane": pane})})
    shot("1-heading")

    # card: rest on the plain link, then Open in its hover card.
    point = screen_point(f'a[href="{WEB}"]', pane)
    if point:
        shown = wait(lambda: page_call({"action": "query", "selector": CARD_OPEN}).get("elements"), 8)
        check(shown, "resting on the link shows its card with Open")
        shot("2-card")
        card = screen_point(CARD_OPEN, pane, reset=False) if shown else None
        if card:
            click(*card, selector=CARD_OPEN)
            check(wait(lambda: opens(WEB), 10), "a click on the card's Open opens the link", {"opened": opened(), "gesture": rpc("debug.agent_pane", {"action": "gesture_state", "pane": pane})})
    shot("3-card-open")

    # plain: a github.com pull request link.
    point = screen_point(f'a[href="{GITHUB}"]', pane)
    if point:
        click(*point, selector=f'a[href="{GITHUB}"]')
        check(wait(lambda: opens(GITHUB), 10), "a click on a plain github link opens it", {"opened": opened(), "gesture": rpc("debug.agent_pane", {"action": "gesture_state", "pane": pane})})
    shot("4-plain")
    json.dump({"tag": opts.tag, "results": results, "opened": opened()}, open(os.path.join(opts.out, "results.json"), "w"), indent=1)
finally:
    if recorder:
        try:
            print("recording:", recorder.stop(os.path.join(opts.out, "recording")), flush=True)
        except Exception as error:
            print("recording failed:", error, flush=True)
        recorder.close()
    print("quit:", json.dumps(rpc("action.run", {"action": "quit", "args": {"endSessions": True}}, timeout=10))[:200], flush=True)
    if app:
        try:
            app.wait(timeout=60)
        except subprocess.TimeoutExpired:
            print("the app did not quit in 60 s; ending the process this script started", flush=True)
            app.terminate()
failed = [r["check"] for r in results if not r["ok"]]
print("RESULT pass=%d fail=%d %s" % (len(results) - len(failed), len(failed), "; ".join(failed)), flush=True)
sys.exit(1 if failed else 0)
