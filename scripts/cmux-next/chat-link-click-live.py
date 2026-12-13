#!/usr/bin/env python3
"""Live proof that a person's click on a link in an agent chat opens it (https://github.com/manaflow-ai/cmux/issues/74662).

Through a tagged DEBUG app's own socket, with no other app touched. The chat is a real one shown in Chromium
(in-tree pages, the default). Every click is `debug.agent_pane {action: click}`: a press in the pane's window judged
by the pane's gesture monitor as a real click is (the host's click check that https://github.com/manaflow-ai/cmux/pull/74366
broke), then Chromium's own press and release on the link, so the page's navigation and the link rule run as they
do for the person. It runs on a fresh state root, so the chat it makes is the one the window shows. Checks:
  1. the chat shows in Chromium;
  2. a github.com pull request link, a cmux app link (Settings), a plain web link and a file path in a reply each
     open: a cmux browser tab (recorded `browser:<url>`), the app's own link path (`cmux:<url>`), and a file tab;
  3. before any click the chat has no gesture, so a link page script opens by itself opens nothing.
The app records opens meant for another app instead of opening them (CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS=1), and it
launches with CMUX_NEXT_NO_ACTIVATE=1, so it never takes the focus. It quits at the end.
Usage: chat-link-click-live.py TAG APP OUT_DIR
"""
import json, os, socket, subprocess, sys, tempfile, time

TAG, APP, OUT = sys.argv[1], sys.argv[2], sys.argv[3]
CLI = os.path.join(APP, "Contents/Resources/bin/cmux")
SOCKET = os.path.expanduser("~/.local/state/cmux-next/cmux-debug-%s.sock" % TAG)  # ControlSocketPath.swift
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


def agent_panes():
    """Every pane that shows an agent chat (a fresh state root has the one `agent new-chat` made)."""
    panes = []
    for workspace in (rpc("snapshot.get").get("topology") or {}).get("workspaces") or []:
        for screen in workspace.get("screens") or []:
            for pane in screen.get("panes") or []:
                if "error" not in rpc("debug.agent_pane", {"action": "engine", "pane": pane.get("id")}):
                    panes.append(pane.get("id"))
    return panes


def tab_titles():
    titles = []
    for workspace in (rpc("snapshot.get").get("topology") or {}).get("workspaces") or []:
        for screen in workspace.get("screens") or []:
            for pane in screen.get("panes") or []:
                titles += [str(tab.get("title") or tab.get("name") or "") for tab in pane.get("tabs") or []]
    return titles


def file_tabs():
    """The ids of tabs that show FILE (one an earlier run left in the restored session included)."""
    return [tab.get("id") for workspace in (rpc("snapshot.get").get("topology") or {}).get("workspaces") or []
            for screen in workspace.get("screens") or [] for pane in screen.get("panes") or []
            for tab in pane.get("tabs") or [] if os.path.basename(FILE) in str(tab.get("title") or "")]


def pointer_off_links(pane):
    """Moves the chat page's pointer onto its composer, as a person's hand leaves a link it clicked, and whether no link
    hover card is open. The synthetic click leaves the pointer on the link, so its card (a pull request's opens when
    its data comes) stays up, and in a narrow pane it covers the next lines and takes their clicks."""
    for page in rpc("debug.page", {"action": "list"}).get("pages") or []:
        if page.get("page") == "cmux.agent":
            rpc("debug.page", {"action": "hover", "page": "cmux.agent", "instance": page.get("instance"),
                               "selector": ".acpmux-composer-box"})
    time.sleep(0.5)
    return not rpc("debug.agent_pane", {"action": "query", "pane": pane, "selector": ".cv-link-preview"}).get("elements")


def click_link(pane, href):
    """A click on the link `href` (an anchor, or a path chip's `data-path`) in the chat's page, as a person's:
    `debug.agent_pane {action: click}` presses in the pane's window through the pane's gesture monitor (the
    host's click check), then Chromium's own press and release on the element's center."""
    selector = 'a[href="%s"], [data-path="%s"]' % (href, href)
    return rpc("debug.agent_pane", {"action": "click", "pane": pane, "selector": selector})


scratch = os.path.realpath(tempfile.mkdtemp(prefix="chat-link-click-"))
# A fresh state root: no tabs an earlier run restores (they hide the new chat), no sign-in, no shared Chromium profile.
STATE = os.path.join(scratch, "state")
CONFIG = os.path.join(scratch, "cmux.json")
open(CONFIG, "w").write("{}\n")
open(FILE, "w").write("# link kinds\n\nOpened from a chat link.\n")
env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
       "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_NO_ACTIVATE": "1",
       "CMUX_NEXT_CONFIG_FILE": CONFIG, "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,900",
       "CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS": "1", "CMUX_NEXT_STATE_ROOT": STATE, "CMUX_NEXT_SKIP_ONBOARDING": "1"}
if os.path.lexists(SOCKET):
    if "error" not in rpc("debug.windows", timeout=2):
        sys.exit("%s answers: quit that %s app first" % (SOCKET, TAG))
    os.unlink(SOCKET)  # an earlier run's link, its app gone
log = os.path.join(OUT, "app-%s.log" % TAG)
launch = ["open", "-g", "-n", "--stdout", log, "--stderr", log] + [a for k, v in env.items() for a in ("--env", "%s=%s" % (k, v))]
print("open:", subprocess.run(launch + [APP], capture_output=True, text=True).returncode, flush=True)
try:
    check("launch", wait(lambda: os.path.exists(SOCKET) and (rpc("debug.windows") or {}).get("windows"), 180, 0.5))
    cli_env = dict({k: v for k, v in os.environ.items() if not k.startswith("CMUX_")}, CMUX_NEXT_STATE_ROOT=STATE)
    def new_chat():
        made = subprocess.run([CLI, "--app-socket", SOCKET, "agent", "new-chat", "--cwd", "/tmp"], env=cli_env,
                              capture_output=True, text=True, timeout=60)
        print("new-chat:", made.returncode, made.stdout[-300:].replace("\n", " "), made.stderr[-300:], flush=True)
        return made.returncode == 0
    # A window still starting can drop the first new chat: one more if none shows.
    check("agent new-chat", new_chat() and (wait(agent_panes, 30, 1) or (new_chat() and wait(agent_panes, 30, 1))), agent_panes())
    def seeded(candidate):
        """Seeds the reply until its links show (a page still loading drops the rows)."""
        rpc("debug.agent_pane", {"action": "seed_rows", "pane": candidate, "fixture": "link-kinds"})
        time.sleep(1)
        found = rpc("debug.agent_pane", {"action": "query", "pane": candidate, "selector": 'a[href="%s"]' % GITHUB})
        return bool(found.get("elements"))

    def seeded_panes():
        """The panes that show a chat with the reply, found again each try: a new window's first moments can swap the
        tab a pane shows."""
        return [candidate for candidate in agent_panes() if seeded(candidate)]
    panes = wait(seeded_panes, 90, 1) or []
    check("a chat shows the reply with every kind of link", panes, agent_panes())
    time.sleep(1.5)
    rpc("debug.terminal.links", {"clear": True})

    # 3. No click yet: no gesture, so page script opening a link opens nothing.
    for candidate in panes:
        gesture = rpc("debug.agent_pane", {"action": "gesture_state", "pane": candidate})
        check("no gesture before any click (%s)" % candidate, gesture.get("available") is False, gesture)

    # The chat the person sees: the first whose link takes a click.
    pane, clicked = None, {}
    for candidate in panes:
        clicked = click_link(candidate, GITHUB)
        if clicked.get("clicked"):
            pane = candidate
            break
    check("a shown chat with the links", pane, clicked)

    # 1. The shape the bug needed: the chat shows in Chromium (in tree, the default).
    engine = rpc("debug.agent_pane", {"action": "engine", "pane": pane}).get("engine") if pane else None
    check("the chat shows in Chromium", engine == "cef", engine)

    # 2. Each kind, clicked as the person clicks it; after each, the pointer leaves the link and its card closes
    # (``pointer_off_links``). The app link goes second: after the github tab opened on the right, Settings opens there
    # and the chat stays where it is.
    for href, name, want in [(GITHUB, "github pull request", "browser:" + GITHUB), (APP_LINK, "cmux app link", "cmux:" + APP_LINK),
                             (WEB, "web page", "browser:" + WEB), (FILE, "file path", None)]:
        if href == FILE:
            for tab in file_tabs():
                subprocess.run([CLI, "--app-socket", SOCKET, "tab", tab, "close"], env=cli_env, capture_output=True, timeout=30)
            check("no file tab before the click", wait(lambda: not file_tabs(), 10), file_tabs())
        if href != GITHUB:
            clicked = click_link(pane, href) if pane else {}
        check("%s: the click reached the page" % name, clicked.get("clicked"), json.dumps(clicked)[:300])
        if want:
            got = wait(lambda: [o for o in opened() if o == want], 10)
            check("%s opens" % name, got, opened())
        else:
            check("%s opens a file tab" % name, wait(file_tabs, 15), tab_titles())
        # Each open spends the click before the next one (a path chip's open answers asynchronously).
        wait(lambda: rpc("debug.agent_pane", {"action": "gesture_state", "pane": pane}).get("available") is False, 5)
        check("%s: no hover card left over the next link" % name, wait(lambda: pointer_off_links(pane), 10),
              rpc("debug.agent_pane", {"action": "query", "pane": pane, "selector": ".cv-link-preview"}))
    rpc("debug.window_snapshot", {"window": ((rpc("debug.windows").get("windows") or [{}])[0]).get("id"), "path": os.path.join(OUT, "after-clicks.png")}, timeout=60)
    json.dump({"results": results, "opened": opened()}, open(os.path.join(OUT, "chat-link-click-live.json"), "w"), indent=2)
finally:
    print("teardown quit:", json.dumps(rpc("action.run", {"action": "quit", "args": {"endSessions": True}}, timeout=10))[:200])
    wait(lambda: not os.path.exists(SOCKET) or "error" in (rpc("debug.windows", timeout=2) or {}), 60, 0.5)
    subprocess.run([CLI, "server", "stop", "--session", SESSION, "--end-terminals"],
                   env=dict({k: v for k, v in os.environ.items() if not k.startswith("CMUX_")}, CMUX_NEXT_STATE_ROOT=STATE), capture_output=True, timeout=30)
failed = [name for name, ok in results if not ok]
print("RESULT pass=%d fail=%d %s" % (len(results) - len(failed), len(failed), " ".join(failed)), flush=True)
sys.exit(1 if failed else 0)
