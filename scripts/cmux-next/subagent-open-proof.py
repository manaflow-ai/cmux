#!/usr/bin/env python3
"""Whether a subagent's pane shows the subagent, on its first open and on a reopen after Escape.

Leo, 2026-12-08: "whats the deal with me not being able to load in subagents in gui?"; asked what he sees: "only
parent chat". A click on a subagent opened its tab, and the tab showed the parent chat.

One seeded acpmux chat (chat_open_agent.py `subagents running: N`, left running so each chip is a button that opens: each subagent "Auditor k" thinks "Reading area k first."
and writes its own rows) in a workspace of its own, on a fresh app. Each case is a real click on the chat's page
(`debug.agent_pane {action: "click"}`, the person's gesture), then the subagent pane's page is read:

  first      a click on "Auditor 0": a new tab on the chat's right
  escape     Escape in that pane: it shows the parent chat (the subagent view's own close)
  reopen     the same click again: the open tab must show Auditor 0 again, not only take focus
  second     a click on "Auditor 1": another new tab
  restored   the app quit as a person quits and launched again: Auditor 0's tab as the launch restored it
  relaunch   then a click on "Auditor 2" (a first open after a relaunch)

A pane shows its subagent when its page draws the subagent view (`chat_state.subagentCorner`, the view's corner)
and the subagent's own row ("Reading area K first."), not the chat's only row "Splitting the audit across".
Each case writes a screenshot of the main display (screencapture) to --out. Exits 1 when any case shows the parent.

Usage: subagent-open-proof.py --app APP --out DIR [--json FILE]
Fleet: cmux-ci run --class isolated --display --script scripts/measure/subagent-open-proof.sh --ref SHA
       --artifact artifacts/subagent-open-proof.tgz [--arg=--before=BASE_SHA]
Kills only the processes it started (the app it launched, the seeding daemon).
"""
import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import bench_memory as bm  # noqa: E402
import idle_cost_load as icl  # noqa: E402
from bench_power import wipe_state  # noqa: E402
from state_wait import wait_stable  # noqa: E402
import importlib.util  # noqa: E402

parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
parser.add_argument("--app", required=True)
parser.add_argument("--out", required=True, help="screenshots and the JSON go here")
parser.add_argument("--json")
parser.add_argument("--label", default="app")
opts = parser.parse_args()
APP = os.path.realpath(opts.app.rstrip("/"))
AGENT = os.path.join(HERE, "chat_open_agent.py")
SUBAGENTS = 4
CONFIG = {"workspaces": {"newPlacement": "bottom"}}
PARENT_ONLY = "Splitting the audit across"


def say(*parts):
    print("subagent-open-proof:", *parts, flush=True)


spec = importlib.util.spec_from_file_location("perf_stress_session", os.path.join(HERE, "perf-stress-session.py"))
STRESS = importlib.util.module_from_spec(spec)
spec.loader.exec_module(STRESS)


def seed(root):
    """A chat with SUBAGENTS subagents written by acpmux on a seeding daemon, copied into the app's store."""
    peer = icl.PeerDaemon(APP, root, AGENT)
    peer.start()
    try:
        session = peer.new_chat("turn: 0")
        if not session:
            raise SystemExit("subagent-open-proof: the seeding daemon made no chat")
        sent = peer.acpmux("send", session, f"subagents running: {SUBAGENTS}", timeout=180)
        if sent.returncode != 0:
            raise SystemExit(f"subagent-open-proof: send: {(sent.stdout + sent.stderr).strip()[-2000:]}")
        template = peer.read_chat(session)
    finally:
        peer.stop()
    home = os.path.join(root, "acpmux")
    icl.private_dir(home)
    icl.private_dir(os.path.join(home, "sessions"))
    chat = str(uuid.uuid4())
    swap = lambda data: data.replace(template["id"].encode(), chat.encode())  # noqa: E731
    meta = json.loads(swap(template["meta"]))
    meta.update({"id": chat, "name": "Subagent proof", "title": "Subagent proof",
                 "updatedAt": int(time.time() * 1000), "status": "idle", "cwd": root})
    folder = os.path.join(home, "sessions", chat)
    icl.private_dir(folder)
    icl.private_dir(os.path.join(folder, "events"))
    icl.private_write(os.path.join(folder, "session.json"), json.dumps(meta, indent=2).encode())
    for name, data in template["events"].items():
        icl.private_write(os.path.join(folder, "events", name), swap(still_running(data)))
    return home, chat


def still_running(data):
    """The event log without the subagents' end records: acpmux ends a turn's subagents when the turn ends, and a
    finished subagent's chip is a face that opens nothing, so the copy keeps them running (their chips are buttons)."""
    return b"".join(line for line in data.splitlines(keepends=True)
                    if b'"subagent_state_update"' not in line and b'"subagentStateUpdate"' not in line)


class Run:
    def __init__(self, acpmux_home):
        self.env = {"ACPMUX_HOME": acpmux_home}
        self.pid = self.sock = self.scratch = None

    def launch(self):
        if self.scratch is None:
            self.pid, self.sock, self.scratch = bm.launch(APP, CONFIG, dict(self.env))
            self.env.update({"HOME": os.path.join(self.scratch, "home"), "TMPDIR": os.path.join(self.scratch, "tmp") + "/",
                             "CMUX_NEXT_CONFIG_FILE": os.path.join(self.scratch, "cmux.json")})
        else:
            self.pid, self.sock, _ = bm.launch(APP, CONFIG, dict(self.env), scratch=self.scratch)
        self.app = bm.App(APP, self.sock)
        deadline = time.monotonic() + 60
        while not self.app.ping() and time.monotonic() < deadline:
            time.sleep(0.5)  # test script: the app's socket answers once it runs

    def rpc(self, method, params=None, timeout=40):
        import socket
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
                conn.settimeout(timeout)
                conn.connect(self.sock)
                conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
                buf = b""
                while not buf.endswith(b"\n"):
                    chunk = conn.recv(1 << 20)
                    if not chunk:
                        break
                    buf += chunk
            answer = json.loads(buf or b"{}")
        except (OSError, ValueError) as error:
            return {"error": f"{method}: {error}"}
        return {"error": answer["error"]} if answer.get("error") else answer.get("result")

    def quit(self):
        self.rpc("action.run", {"action": "quitKeepSessions", "origin": "script"})
        if self.pid and not bm.wait_gone(self.pid, 30):
            bm.end_bundle(APP)
        bm.end_bundle(APP)

    def end(self):
        bm.end_bundle(APP)
        if self.scratch:
            shutil.rmtree(self.scratch, ignore_errors=True)


def settled(run, what, pane=None, timeout=15):
    def read():
        ready = run.rpc("debug.agent_pane", {"action": "readiness", **({"pane": pane} if pane else {})}) or {}
        return json.dumps({k: ready.get(k) for k in ("error", "pane", "body_text_length", "transcript_rows", "rows")},
                          sort_keys=True, default=str)
    if wait_stable(read, what, timeout=timeout, interval=0.25, reads=4, raise_on_timeout=False) is None:
        say(f"{what} never settled in {timeout} s")


class Chat:
    def __init__(self, run):
        self.run = run
        self.stress = STRESS.Stress(lambda m, p=None, timeout=60: run.rpc(m, p, timeout), log=say)
        self.workspace = self.pane = self.tab = None

    def open(self, session):
        key = str(uuid.uuid4())
        deadline = time.monotonic() + 30
        while True:
            opened = self.run.app.action("agent.openSessionWorkspace", focus=True, wait=False, session=session, key=key)
            # Right after launch the app answers "still placing its windows; retry" (not run, with retry_after_ms).
            if "retry_after_ms" not in str(opened.get("error") or "") or time.monotonic() > deadline:
                break
            time.sleep(0.25)  # test script: the app's windows are placed
        if opened.get("error"):
            raise SystemExit(f"subagent-open-proof: open the chat: {opened}")
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and self.run.app.action("goToWorkspace", focus=True, workspace=key).get("error"):
            time.sleep(0.05)  # test script: the workspace is not listed yet
        self.find()

    def find(self):
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            ready = self.run.rpc("debug.agent_pane", {"action": "readiness"}) or {}
            if (ready.get("body_text_length") or 0) > 0 and ready.get("pane"):
                self.pane = ready["pane"]
                break
            time.sleep(0.3)  # test script: waiting for the chat to show
        self.workspace = self.stress.focused_workspace()
        panes = self.stress.panes(self.stress.workspace(self.workspace))
        mine = next((p for p in panes if p.get("id") == self.pane), panes[0] if panes else {})
        self.pane = mine.get("id")
        tabs = mine.get("tabs") or []
        self.tab = next((t.get("id") for t in tabs if t.get("kind") == "conversation"), tabs[0].get("id") if tabs else None)
        settled(self.run, "the chat page's first reads")

    def layout(self):
        return [(p.get("id"), [t.get("id") for t in p.get("tabs") or []]) for p in self.stress.panes(self.stress.workspace(self.workspace))]

    def pane_of(self, tab):
        return next((pane for pane, tabs in self.layout() if tab in tabs), None)

    def tabs(self):
        return {t for _, tabs in self.layout() for t in tabs}

    def show_chat(self):
        self.pane = self.pane_of(self.tab) or self.pane
        self.stress.show(self.workspace)
        self.stress.focus_pane(self.pane)


RUN = {}


def screenshot(name):
    """The app's main window as it composites it (debug.window_snapshot: the native window and its pages), which a
    fleet console session can take where `screencapture` says "could not create image from display"."""
    path = os.path.abspath(os.path.join(opts.out, f"{opts.label}-{name}.png"))
    run = RUN.get("run")
    if run is not None:
        reply = run.rpc("debug.window_snapshot", {"path": path}, timeout=45) or {}
        if reply.get("error"):
            say(f"snapshot {name}: {reply['error']}")
    if not os.path.exists(path):
        subprocess.run(["screencapture", "-x", "-m", path], check=False, timeout=30, capture_output=True)
    return path if os.path.exists(path) else None


def page_view(run, pane, k):
    """What the page of `pane` shows: the subagent view's corner, subagent k's own row, the chat's own row."""
    state = run.rpc("debug.agent_pane", {"action": "chat_state", "pane": pane}) or {}
    texts = run.rpc("debug.agent_pane", {"action": "query", "selector": "body", "pane": pane}) or {}
    # The transcript's rows and paragraphs (a reply draws as markdown `p`): `body` reads the page's first text
    # only, and a long subagent turn scrolls its thought out of view, so its own reply ("Area K: ...") is what
    # the pane shows of it.
    rows = run.rpc("debug.agent_pane", {"action": "query", "selector": ".cv-message, p", "pane": pane}) or {}
    body = json.dumps(texts) + json.dumps(rows)
    return {"pane": pane, "subagent_corner": state.get("subagentCorner"), "summary_card": state.get("summaryCard"),
            "own_row": f"Reading area {k} first." in body or f"Area {k}: " in body, "parent_row": PARENT_ONLY in body,
            "error": state.get("error") or (texts.get("error") if isinstance(texts, dict) else None)}


def shows_subagent(view):
    return bool(view.get("subagent_corner")) and view.get("own_row") and not view.get("parent_row")


def focus_chat(run, chat):
    """Shows the chat's own page and returns its pane. Chats share one page host, which holds only the focused
    pane's document: with the subagent's pane focused, the chat's column is a still picture and its faces cannot be
    found. So the chat's tab is focused by id (as a person clicks it), and the pane the focused page reports is the
    chat's: the layout read can lose the chat's pane once a subagent pane opens beside it, and a relaunch renames it."""
    if chat.tab:
        chat.stress.action("tab.focus", target=f"tab:{chat.tab}", focus=True)

    def faces_pane():
        ready = run.rpc("debug.agent_pane", {"action": "readiness"}) or {}
        pane = ready.get("pane")
        faces = run.rpc("debug.agent_pane", {"action": "query", "selector": "button.cv-subagent-started__face",
                                             "pane": pane}) or {} if pane else {}
        return pane if faces.get("elements") else None
    found = wait_for(faces_pane, 10)
    if found:
        return found
    # After a relaunch `chat.tab` may name the restored subagent tab (the focused one when the chat was found again):
    # the chat is whichever tab of the workspace draws the faces.
    for tab in sorted(chat.tabs()):
        chat.stress.action("tab.focus", target=f"tab:{tab}", focus=True)
        found = wait_for(faces_pane, 5)
        if found:
            say(f"the chat is tab {tab}")
            chat.tab = tab
            return found
    return None


def click_subagent(run, chat, k):
    chat.show_chat()
    found = focus_chat(run, chat)
    if found and found != chat.pane:
        say(f"the chat shows in {found}, not {chat.pane}")
        chat.pane = found
    elif not found:
        say(f"the chat's faces did not show after focusing its tab {chat.tab}")
    # A crowd of subagents draws each as a face button named "Open <task>" (SubagentStartedLine.tsx), with no text
    # to click by: the face whose name is subagent k's task, then the text the chips and tray lines carry.
    for target in ({"selector": f'button.cv-subagent-started__face[aria-label*="Audit area {k}:"]'},
                   {"text": f"Auditor {k}"}, {"text": f"Audit area {k}: crashes, edge cases, slow paths"}):
        # The pages share one host: right after another pane took focus, the chat's page may not be the one drawn yet.
        for _ in range(12):
            reply = run.rpc("debug.agent_pane", {"action": "click", **target, "pane": chat.pane}) or {}
            if "no visible element matches" not in str(reply.get("error") or ""):
                return reply
            time.sleep(0.5)  # test script: the chat's page comes back to the pane
    return reply


def wait_for(predicate, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.2)  # test script: the app opens the tab in the background
    return predicate()


def case(run, chat, name, k, before=None, tab=None):
    """Clicks Auditor k; waits for its tab (a new one, or `tab`); reads its page twice (now and once settled)."""
    clicked = click_subagent(run, chat, k)
    if clicked.get("error"):
        return {"case": name, "error": f"click: {clicked['error']}"}
    if tab is None:
        new = wait_for(lambda: sorted(chat.tabs() - before), 20)
        if not new:
            return {"case": name, "error": "the click opened no tab"}
        tab = new[0]
    pane = wait_for(lambda: chat.pane_of(tab), 10)
    time.sleep(1.0)  # test script: the open's focus move and first draw
    early = page_view(run, pane, k)
    settled(run, f"{name}'s pane", pane=pane)
    late = page_view(run, pane, k)
    shot = screenshot(name)
    ok = shows_subagent(late)
    say(f"{name}: tab {tab} pane {pane}: {'SUBAGENT' if ok else 'PARENT CHAT'} {late}")
    return {"case": name, "tab": tab, "early": early, "settled": late, "shows_subagent": ok, "screenshot": shot}


def restored(run, chat, tab, k):
    """The subagent tab `tab` as the relaunch restored it, shown (a person's click on its tab)."""
    chat.stress.action("tab.focus", target=f"tab:{tab}", focus=True)
    pane = wait_for(lambda: chat.pane_of(tab), 10)
    if not pane:
        return {"case": "restored", "error": f"tab {tab} was not restored", "layout": chat.layout()}
    chat.stress.focus_pane(pane)
    settled(run, "the restored subagent tab", pane=pane)
    view = page_view(run, pane, k)
    ok = shows_subagent(view)
    say(f"restored: tab {tab} pane {pane}: {'SUBAGENT' if ok else 'PARENT CHAT'} {view}")
    return {"case": "restored", "tab": tab, "settled": view, "shows_subagent": ok, "screenshot": screenshot("restored")}


def escape(run, chat, pane, k):
    chat.stress.focus_pane(pane)
    # A person's Escape: the shell window's route (no `target`). `target: page` finds only a Chromium page window
    # over the pane, and a chat on the shared page host has none, so that key never left the script ("no
    # Chromium page window for pane"). The subagent view opens with the caret in its composer, whose first Escape
    # lets go of the caret (composerFocus.ts, subagentEscape.ts); the second closes the view.
    engine = (run.rpc("debug.agent_pane", {"action": "engine", "pane": pane}) or {}).get("engine")
    replies = []
    for _ in range(2):
        replies.append(run.rpc("debug.key", {"key": "escape"}) or {})
        if wait_for(lambda: not page_view(run, pane, k).get("subagent_corner"), 3):
            break
    reply = {"presses": len(replies), "replies": replies}
    by_key = not page_view(run, pane, k).get("subagent_corner")
    if not by_key:
        # The subagent view's own close in its corner, when the key did not reach the page.
        run.rpc("debug.agent_pane", {"action": "click", "selector": ".cv-subagent-corner button", "pane": pane})
    settled(run, "the pane after Escape", pane=pane)
    view = page_view(run, pane, k)
    shot = screenshot("escape")
    say(f"escape: engine {engine} key {reply} closed by the key: {by_key}: {view}")
    return {"case": "escape", "engine": engine, "key": reply, "closed_by_key": by_key, "view": view,
            "shows_parent": not view.get("subagent_corner"), "screenshot": shot}


def guarded(name, step):
    """One case; a failure is that case's record (`error`), never the run's end."""
    try:
        return step()
    except (Exception, SystemExit) as error:  # noqa: BLE001 - one case's failure is its record
        say(f"{name} did not finish: {error!r}")
        return {"case": name, "error": f"{type(error).__name__}: {str(error)[:600]}"}


def main():
    os.makedirs(opts.out, exist_ok=True)
    root = tempfile.mkdtemp(prefix="subagent-open-proof-")
    signal.signal(signal.SIGTERM, bm.interrupted)
    results = {"app": APP, "label": opts.label, "cases": []}
    run = None
    try:
        home, session = seed(root)
        wipe_state(APP)
        run = Run(home)
        RUN["run"] = run
        run.launch()
        results["app_version"] = (run.app.identify() or {}).get("version")
        chat = Chat(run)
        chat.open(session)
        screenshot("chat")
        before = chat.tabs()
        first = guarded("first", lambda: case(run, chat, "first", 0, before=before))
        results["cases"].append(first)
        if first.get("tab"):
            results["cases"].append(guarded("escape", lambda: escape(run, chat, chat.pane_of(first["tab"]), 0)))
            results["cases"].append(guarded("reopen", lambda: case(run, chat, "reopen", 0, tab=first["tab"])))
        results["cases"].append(guarded("second", lambda: case(run, chat, "second", 1, before=chat.tabs())))
        # The subagent tab still open at the quit (Escape closes a subagent's view, and the next open may take its
        # place): the one the relaunch must restore.
        open_now = chat.tabs()
        auditor = {"first": 0, "reopen": 0, "second": 1}
        kept = next(((c["tab"], auditor[c["case"]]) for c in reversed(results["cases"])
                     if c.get("case") in auditor and c.get("tab") in open_now), (None, None))
        run.quit()
        run.launch()
        chat_tab = chat.tab
        chat = Chat(run)
        chat.find()
        # Tab ids outlive a relaunch, and `find` takes the focused tab, which can be the restored subagent's.
        chat.tab = chat_tab or chat.tab
        if kept[0]:
            results["cases"].append(guarded("restored", lambda: restored(run, chat, kept[0], kept[1])))
        results["cases"].append(guarded("relaunch", lambda: case(run, chat, "relaunch", 2, before=chat.tabs())))
    finally:
        if run:
            run.end()
        shutil.rmtree(root, ignore_errors=True)
        path = opts.json or os.path.join(opts.out, f"{opts.label}.json")
        with open(path, "w") as handle:
            json.dump(results, handle, indent=1, default=str)
    opens = [c for c in results["cases"] if c["case"] != "escape"]
    table = " ".join(f"{c['case']}={'subagent' if c.get('shows_subagent') else ('error' if c.get('error') else 'PARENT')}" for c in opens)
    say(f"RESULT {opts.label}: {table}")
    if any(not c.get("shows_subagent") for c in opens):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
