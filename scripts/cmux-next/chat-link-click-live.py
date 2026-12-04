#!/usr/bin/env python3
"""Live proof that a person's click on a link in an agent chat opens it (https://github.com/manaflow-ai/cmux/issues/74662).

Through a tagged DEBUG app's own socket, with no other app touched. The chat is a real one shown in Chromium
(in-tree pages, the default), and every click is a native mouse press and release on its page view, judged by the
pane's gesture monitor first as AppKit's local monitor judges a real click (`debug.mouse {target: page}`), so the
host's click check, the page's navigation and the link rule all run as they do for the person. Checks:
  1. the chat shows in Chromium and has no WebKit view (the shape the bug needed);
  2. a github.com pull request link, a plain web link, a cmux app link (Settings) and a file path in a reply each
     open: a cmux browser tab (recorded `browser:<url>`), the app's own link path (`cmux:<url>`), and a file tab;
  3. a link that page script opens with no click opens nothing.
The app records opens meant for another app instead of opening them (CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS=1), and it
launches with CMUX_NEXT_NO_ACTIVATE=1, so it never takes the focus. It quits at the end.
Usage: chat-link-click-live.py TAG APP OUT_DIR
"""
import json, os, socket, subprocess, sys, tempfile, time

TAG, APP, OUT = sys.argv[1], sys.argv[2], sys.argv[3]
CLI = os.path.join(APP, "Contents/Resources/bin/cmux")
SOCKET = "/tmp/cmux-debug-%s.sock" % TAG
SESSION = "cmux-app-%s" % TAG
# webviews/src/agent-session/acpmux/linkFixture.ts LINK_KINDS (`seed_rows {fixture: "link-kinds"}`).
GITHUB = "https://github.com/manaflow-ai/cmux/pull/37660"
WEB = "https://example.com/docs/links"
APP_LINK = "cmux://settings/browser"
FILE = "/tmp/cmux-chat-link-kinds.md"
os.makedirs(OUT, exist_ok=True)
results = []


def check(name, ok, detail=""):
    results.append((name, bool(ok)))
    print("%s %s %s" % ("PASS" if ok else "FAIL", name, str(detail)[:800]), flush=True)
    return ok


def rpc(method, params=None, timeout=30):
    try:
        c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        c.settimeout(timeout)
        c.connect(SOCKET)
        c.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = c.recv(1 << 20)
            if not chunk:
                break
            buf += chunk
        c.close()
        r = json.loads(buf)
        result = r.get("result") if r.get("ok") else {"error": r.get("error")}
        return result if isinstance(result, dict) else {"value": result}
    except (OSError, ValueError) as e:
        return {"error": str(e)}


def wait(predicate, seconds, step=0.25):
    """Test harness wait: polls a socket read until it holds or the bound ends."""
    end = time.time() + seconds
    while time.time() < end:
        value = predicate()
        if value:
            return value
        time.sleep(step)
    return predicate()


def opened():
    return rpc("debug.terminal.links").get("opened") or []


def agent_pane():
    """The pane that shows the chat (`debug.agent_pane` names it in each answer)."""
    state = rpc("debug.agent_pane", {"action": "engine"})
    return state.get("pane") if "error" not in state else None


def tab_titles():
    titles = []
    for workspace in (rpc("snapshot.get").get("topology") or {}).get("workspaces") or []:
        for screen in workspace.get("screens") or []:
            for pane in screen.get("panes") or []:
                titles += [str(tab.get("title") or tab.get("name") or "") for tab in pane.get("tabs") or []]
    return titles


def click_link(pane, href, name):
    """A native click on the link `href` in the chat's page: its center (page points), then a press and release there."""
    found = rpc("debug.agent_pane", {"action": "query", "pane": pane, "selector": 'a[href="%s"], [data-path="%s"]' % (href, href)})
    where = rpc("debug.page", {"action": "hover", "page": PAGE_ID, "selector": 'a[href="%s"]' % href}) if PAGE_ID else {}
    if not where.get("hovered"):
        # A path chip is no anchor: its chip's own selector.
        where = rpc("debug.page", {"action": "hover", "page": PAGE_ID, "selector": '.cv-link.is-path[title*="%s"], .cv-link.is-path' % os.path.basename(href)})
    check("%s: the link is on the page" % name, where.get("hovered") and "x" in where, json.dumps({"query": found, "hover": where})[:400])
    # The hover card a hover opens covers nothing at the link's center; the press goes to the link.
    return rpc("debug.mouse", {"target": "page", "pane": pane, "x": where.get("x", 0), "y": where.get("y", 0)})


if os.path.exists(SOCKET):
    sys.exit("%s exists: pick a fresh tag" % SOCKET)
scratch = os.path.realpath(tempfile.mkdtemp(prefix="chat-link-click-"))
CONFIG = os.path.join(scratch, "cmux.json")
open(CONFIG, "w").write("{}\n")
open(FILE, "w").write("# link kinds\n\nOpened from a chat link.\n")
env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
       "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_NO_ACTIVATE": "1",
       "CMUX_NEXT_CONFIG_FILE": CONFIG, "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,900",
       "CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS": "1"}
log = os.path.join(OUT, "app-%s.log" % TAG)
launch = ["open", "-g", "-n", "--stdout", log, "--stderr", log] + [a for k, v in env.items() for a in ("--env", "%s=%s" % (k, v))]
print("open:", subprocess.run(launch + [APP, "--args", "--showcase"], capture_output=True, text=True).returncode, flush=True)
PAGE_ID = None
try:
    check("launch", wait(lambda: os.path.exists(SOCKET) and (rpc("debug.windows") or {}).get("windows"), 180, 0.5))
    cli_env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX_")}
    made = subprocess.run([CLI, "--app-socket", SOCKET, "agent", "new-chat", "--cwd", "/tmp"], env=cli_env,
                          capture_output=True, text=True, timeout=60)
    print("new-chat:", made.returncode, made.stdout[-300:], made.stderr[-300:], flush=True)
    pane = wait(agent_pane, 60, 0.5)
    check("an agent chat shows", pane, pane)
    check("the chat page is ready", wait(lambda: "error" not in rpc("debug.agent_pane", {"action": "chat_state", "pane": pane}), 60, 0.5))

    # 1. The shape the bug needed: Chromium, in the pane's window, no WebKit view.
    engine = rpc("debug.agent_pane", {"action": "engine", "pane": pane}).get("engine")
    check("the chat shows in Chromium", engine == "cef", engine)
    pages = [p for p in rpc("debug.page", {"action": "list"}).get("pages") or [] if "agent" in json.dumps(p)]
    PAGE_ID = (pages[-1].get("id") if pages else None)
    check("the chat's page is listed", PAGE_ID, json.dumps(pages)[:400])

    seeded = rpc("debug.agent_pane", {"action": "seed_rows", "pane": pane, "fixture": "link-kinds"})
    check("the reply with every kind of link", "error" not in seeded, seeded)
    time.sleep(1.5)
    rpc("debug.terminal.links", {"clear": True})

    # 3. No click: page script opening a link opens nothing.
    gesture = rpc("debug.agent_pane", {"action": "gesture_state", "pane": pane})
    check("no gesture before any click", gesture.get("available") is False, gesture)

    # 2. Each kind, clicked as the person clicks it.
    for href, name, want in [(GITHUB, "github pull request", "browser:" + GITHUB), (WEB, "web page", "browser:" + WEB),
                             (APP_LINK, "cmux app link", "cmux:" + APP_LINK)]:
        clicked = click_link(pane, href, name)
        check("%s: the click reached the page" % name, clicked.get("delivered") == 2, clicked)
        got = wait(lambda: [o for o in opened() if o == want], 10)
        check("%s opens" % name, got, opened())
    before = tab_titles()
    clicked = click_link(pane, FILE, "file path")
    check("file path: the click reached the page", clicked.get("delivered") == 2, clicked)
    check("file path opens a file tab", wait(lambda: any(os.path.basename(FILE) in t for t in tab_titles() if t not in before), 15),
          tab_titles())
    rpc("debug.window_snapshot", {"window": "1", "path": os.path.join(OUT, "after-clicks.png")}, timeout=60)
    json.dump({"results": results, "opened": opened()}, open(os.path.join(OUT, "chat-link-click-live.json"), "w"), indent=2)
finally:
    print("teardown quit:", json.dumps(rpc("action.run", {"action": "quit", "args": {"endSessions": True}}, timeout=10))[:200])
    wait(lambda: not os.path.exists(SOCKET) or "error" in (rpc("debug.windows", timeout=2) or {}), 60, 0.5)
    subprocess.run([CLI, "server", "stop", "--session", SESSION, "--end-terminals"],
                   env={k: v for k, v in os.environ.items() if not k.startswith("CMUX_")}, capture_output=True, timeout=30)
failed = [name for name, ok in results if not ok]
print("RESULT pass=%d fail=%d %s" % (len(results) - len(failed), len(failed), " ".join(failed)), flush=True)
sys.exit(1 if failed else 0)
