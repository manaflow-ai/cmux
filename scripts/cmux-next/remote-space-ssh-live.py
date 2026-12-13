#!/usr/bin/env python3
"""Live end-to-end gate: a Space on an SSH host, in three lanes (terminal, browser, chat), against a real host.

  scripts/cmux-next/remote-space-ssh-live.py --tag <tag> --host <ssh destination> --app PATH [--out DIR] [--port N]
                                             [--lanes all|reconnect|chat] [--host-session NAME]

GUI host only (a tagged DEBUG build; never the person's own Mac). `--host` is an ssh destination this account
reaches with key-only ssh (BatchMode); the script never edits keys or ssh config. The app connects the host
(`remote.connect`; `remote.install` on a first connect), a new Space is bound to the host's session, and then:

  terminal  T1 the Space's computer is the host  T2 entering it shows a host workspace  T3 Cmd-N (`newTab`) makes
            the workspace on the host, nothing on this Mac  T4 its shell runs on the host (hostname, pid)
            T5 after the link's ssh process is ended by pid: same shell, scrollback kept  T6 offline: Cmd-N refused
            with "not connected"  T7 offline: New Workspace in Space refused, nothing starts on this Mac
  browser   B1 a Cmd-click on the host server's `http://localhost:PORT/` opens a browser split  B2 the page came
            from the host, whose server saw the host's cmux-tui daemon as the peer  B3 no listener for PORT here
            B4 WebSocket echo  B5 server-sent events  B6 a 64 MiB download, length and SHA-256 intact
            B6c a paced 64 MiB download with the link's ssh ended after 8 MiB: intact, or an error; a clean
            end with bytes missing fails
            B7 this Mac's localhost:PORT (a local workspace) and the host's stay separate side by side
            B8 during the outage a decoy on this Mac's PORT is never reached  B9 after it the host serves again
            B10 offline: the error page names the host, the decoy is never reached
  chat      C1 a new chat in the Space runs its agent on the host (pid, hostname), none on this Mac  C2 its tool
            call edits a file on the host, not here  C3 the streaming answer shows (chat state, window snapshot)
            C4 the turn runs on through the link drop and the transcript is complete after it  C5 a link in the
            chat opens with the chat's computer  C6 New Chat beside the host's terminal tab (`remote.openTerminalHere`)
            in a workspace of this Mac runs its agent on the host; a refusal that names the host passes as UNVERIFIED
            (its daemon is too old), a chat on this Mac fails  C6b the same after the link drop, beside a host
            terminal made after the reconnect  C7 `tab.moveToWorkspace` of the Space's chat into a workspace of this
            Mac is refused with "cannot move to a workspace on another machine" (never the daemon's error) and the
            chat stays in the Space  C7L the host's chat in a workspace of this Mac (C6's or C6b's): a click on its
            localhost link opens the host's page, not this Mac's  C8 a second window (reused or new; none is closed)
            shows a new chat of this Mac as its focused tab while C1-C5 run: the Space's chat runs on the host, the
            other window's chat gets no prompt (the agent view is found by its tab, never by window focus)
            T8 (judged with the chat lane): after the link drop, a new terminal (`newSurface`) beside a host terminal
            made after the reconnect runs on the host
            T9-T11 (judged with the chat lane; remote-spaces-DESIGN.md D3, each beside a host terminal in a workspace of
            this Mac): T9 a browser picked on the New Tab page (`newTab.page`, the Browser kind, a typed address)
            loads the host's page and the decoy on this Mac's PORT gets nothing  T10 New Tab from Text with a `!`
            command (`newTab.submit`) makes a terminal of the host, none on this Mac  T11 a divider's Insert New
            (`divider.insertNew`) makes a terminal of the host, none on this Mac
  reconnect R1 after `remote.disconnect`, `cmux action run space.newWorkspace` (the bundled CLI) is refused with
            "the machine is not connected" and the host stays offline  R2 the same for `newTab` over the socket
            R3 after a person's connect, a carrier loss (its ssh ended by pid) reconnects by itself at once, and
            nothing the refused acts asked for (R1, R2, T6, T7) nor the loss lands on the host later (the count)
            R4 Cmd-N right after a carrier loss makes exactly one workspace, on the host
            R5 Cmd-N in a Space that shows no workspace yet, while its host connects: one new workspace (the count)
            R6 the same with no pause between entering the Space and Cmd-N: with no workspace listed at the press,
            one workspace in all (Cmd-N takes the Space's first one, still on its way); with one listed, one more
            R7 R6 with one `space.newWorkspace` from the bundled CLI in place of Cmd-N: the same count, one path
            R8 R6 with Cmd-W at once before the Cmd-N: the close takes the Space's first workspace on its way, and the
            Cmd-N makes exactly one: one workspace in all at the end
            R9 a window waits in an empty Space while the host connects, and the CLI's `space.newWorkspace` for that
            Space runs while a second window is the active one (selectNextWindow), the link held down by the rig (its
            next ssh stopped until the CLI's press is in): the waiting window still gets its first workspace and the
            second window its own, two in all
            R10 carrier losses in a loop (8): a plain loss makes no workspace, a loss with Cmd-N exactly one, on the host
            R11 a window waiting in an empty Space of the host never falls back to a workspace of This Mac  R12 nor draws
            a workspace of another Space  R13 a launch with the window in the host's Space and the host disconnected
            draws no workspace of This Mac
            R14 the launch rule: a window in the host's Space waits in that Space at launch. The Default Space lists a
            workspace of This Mac, the host is connected (connect at launch kept), the app quits keeping its sessions
            and launches again; from the restored windows until the host is connected and its workspace shown (60 s at
            most) the window never leaves the host's Space nor selects or draws a workspace of This Mac, and the launch's
            reveal lines never name one. The host not back in 60 s with no bad sample: UNVERIFIED
            R15 the host daemon of this run's host session (`--host-session`), found by its exact argv and ended by
            pid, restarts while a host terminal prints a numbered line every 50 ms (each number also written to a host
            file): the link renews its session, the same tab shows the same terminal with its name, and the app's lines
            around the restart have no gap and no duplicate against the host's file. The program is ended by its pid
            A host reboot (the tab comes back with its name and scrollback) is the `host-reboot` row of
            scripts/cmux-next/remote-host-matrix.py (`--reboot`, a disposable host), not this script: this script never
            reboots the shared test host, where another tag's proof may run at the same time.
            R17 after a Connect over the live link, remote.machines reads the link connected again within 20 s
            (rs-int-19 run 3: an install over the live link left it "connecting" for 12 minutes). With
            `--r17-install` (off by default: the shared test host must not get a reinstall in each run) an install
            over the live link (refused for the build the host already runs, or installed and the daemon handed over)
            must read connected within the same bound.
            R16 (last) a window in the Space of a host the person removed (a real `remote.forget`) never waits with no
            end and never shows a workspace of This Mac there: the run's window in a Space that follows the host and a
            new window with no workspace in another Space, in a Space bound by its default session only, leave for a
            Space of This Mac with a workspace within 30 s, and so does a window of another Space instance (for a Space
            of its own instance); a switch into the Space is refused, before and after a
            relaunch. The host comes back through `remote.connect`. With an acpmux peer of the GUI Mac that reaches the
            host (only enroll adds one back) R16 does not forget: UNVERIFIED.
            Open fault (accepted in round 19, no check yet): a host bound while its first connect has not saved its
            record, then an app relaunch with the host offline, reads as removed (`hostForgotten`), although no Forget
            ran; workspaces of This Mac moved into its Space stay pinned there and are hidden until the host connects.
            `--lanes reconnect` runs only the setup (T1-T4) and R1-R16, for repeat runs of the reconnect checks. R14 and
            R15 run after R3 (the host connected again) and before R13, which ends with the host disconnected; R16 last.
            `--lanes chat` runs the setup, the browser lane (the host's server), the link drop and C1-C8, and judges
            C1-C8 and T8-T11 only.

T5's time (link drop to link back, and to the link leaving connected) is kept for every carrier loss of the run
(T5, R4, three more, R3) and summed up as min/median/max.

The chat's agent is a scripted stand-in (remote-space-proof/agent.py over acpmux's fake_agent.py): no model, no
credentials, nothing copied from a Mac but the two scripts. One line per check: `LANE <lane> <id> PASS|FAIL|
UNVERIFIED <what>`; a check whose setup failed is UNVERIFIED. Artifacts (`--out`, default $NX_ARTIFACTS):
app.log, steps.jsonl (every check and its evidence), hop.jsonl (the host server's log), chat-*.json, *.png,
app-relaunch-connected.log and app-relaunch.log (the app after R14's and R13's relaunch),
app-unified.log (the app's remote chat start and daemon timeout lines) and host-slow-requests.txt (the host daemon's
slow request log), so a chat that never got a session or a timed-out terminal create leaves its cause.
The app uses a host cmux-tui session of its own (`--host-session`, default rs-proof-<tag>), so a proof of another tag
that runs at the same time against the same host never adds to this run's workspace counts. Exits 1 unless every
check passes. The app quits and the tag's daemons stop at the end (the tag's host session keeps running, as a host's default
session does: a session that starts again lists its workspaces late, and a count would read them as new); the host's server, the
harness profile and the test folder are removed by exact path or pid.
"""
import argparse, hashlib, json, os, plistlib, random, re, shlex, signal, socket, statistics, subprocess, sys, tempfile, threading, time, traceback, uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tag_teardown import TagTeardown  # noqa: E402
from safe_log import safe_print  # noqa: E402
from state_wait import wait_until  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True, help="the app's build tag (its socket is /tmp/cmux-debug-<tag>.sock)")
parser.add_argument("--host", required=True, help="ssh destination reached with key-only ssh")
parser.add_argument("--app", required=True, help="the tagged DEBUG .app")
parser.add_argument("--out", default=os.environ.get("NX_ARTIFACTS") or tempfile.mkdtemp(prefix="remote-space-"))
parser.add_argument("--keep-host-files", action="store_true", help="leave the host's test folder (for a look after)")
parser.add_argument("--port", type=int, default=0, help="dev server port (default: random 41000-48999)")
parser.add_argument("--lanes", choices=("all", "reconnect", "chat", "r15"), default="all",
                    help="reconnect: only the setup (T1-T4) and R1-R16; chat: the steps C1-C8 stand on, judging C1-C8 and T8-T11; "
                    "r15: the setup and R15 alone, --r15-loop times, ending at the first FAIL")
parser.add_argument("--r15-loop", type=int, default=20, help="with --lanes r15: how many host daemon restarts (default 20)")
parser.add_argument("--r15-relaunch", action="store_true",
                    help="with --lanes r15: R14's relaunch (host connected) before each restart, the full run's order")
parser.add_argument("--r17-install", action="store_true",
                    help="R17 also installs over the live link (off by default: it reinstalls the shared test host's build)")
parser.add_argument("--host-session", help="the host's cmux-tui session this run uses (default: rs-proof-<tag>): another run "
                    "against the same host, on its own session, never adds to this run's workspace counts")
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)
SOCKET = f"/tmp/cmux-debug-{opts.tag}.sock"
PORT = opts.port or random.randint(41000, 48999)
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
RUN = f"{random.randint(16**5, 16**6):x}"
REMOTE_DIR = f"/tmp/rs-proof-{opts.tag}-{RUN}"
# The host session of its own: every count of host workspaces (R3-R10) reads this session only, so a proof of another
# tag that runs at the same time against the same host (its own app, the default session) never shows as an extra one.
HOST_SESSION = opts.host_session or re.sub(r"[^A-Za-z0-9._-]", "-", f"rs-proof-{opts.tag}")[:64]
# One harness profile per run: two runs on one host shared `rs-proof.toml`, and the first to end removed it under the
# other's chat (rs-chatp-4 run 10: "remote chat start failed code=agent_session.harness_missing", C1-C5 FAIL).
HARNESS = f"rs-proof-{RUN}"
HARNESS_FILE = f"~/.config/cmux/harnesses/{HARNESS}.toml"
BIG_MB = 64
LANES = {
    "terminal": {"T1": "the Space's computer is the host", "T2": "entering the Space shows a workspace on the host",
                 "T3": "Cmd-N in the Space makes the workspace on the host, nothing on this Mac",
                 "T4": "the terminal's shell runs on the host (hostname, pid)",
                 "T5": "after the link drop: same shell on the host, scrollback kept",
                 "T6": "offline: Cmd-N in the Space is refused with not connected",
                 "T7": "offline: New Workspace in Space is refused, nothing starts on this Mac",
                 "T8": "after the link drop: a new terminal beside a host terminal made after the reconnect runs on the host",
                 "T9": "a browser picked on the New Tab page beside a host terminal loads the host's page; this Mac's decoy gets nothing",
                 "T10": "New Tab from Text with a ! command beside a host terminal makes a terminal of the host, none on this Mac",
                 "T11": "a divider's Insert New beside a host terminal makes a terminal of the host, none on this Mac"},
    "browser": {"B1": "Cmd-click on the host's localhost link opens one browser split",
                "B2": "the page came from the host; its server's peer is the host's cmux-tui daemon",
                "B3": "no listener for the port on this Mac", "B4": "WebSocket echo through the host",
                "B5": "server-sent events from the host", "B6": f"a {BIG_MB} MiB download arrives intact",
                "B6c": f"a {BIG_MB} MiB download cut by a carrier loss mid-body arrives intact or ends in an error, never short and clean",
                "B7": "this Mac's and the host's localhost:PORT stay separate side by side",
                "B8": "during the link drop the decoy on this Mac's port is never reached",
                "B9": "after the link is back the host serves the page again",
                "B10": "offline: the error page names the host, the decoy is never reached"},
    "chat": {"C1": "a new chat in the Space runs its agent on the host, none on this Mac",
             "C2": "the chat's tool call edits a file on the host, not on this Mac",
             "C3": "the streaming answer shows in the chat pane (state and window snapshot)",
             "C4": "the turn runs on through the link drop; the transcript is complete after reconnect",
             "C5": "a link in the chat opens with the chat's computer",
             "C6": "New Chat beside the host's terminal tab in a workspace of this Mac runs the agent on the host",
             "C6b": "after the link drop: New Chat beside a host terminal made after the reconnect runs the agent on the host",
             "C7": "moving the host's chat to a workspace of this Mac is refused with the person's message; it stays on the host",
             "C7L": "the host's chat in a workspace of this Mac: its localhost link opens the host's page, not this Mac's",
             "C8": "a second window shows a chat on this Mac: the Space's chat still runs on the host, the other gets nothing"},
    "reconnect": {"R1": "after remote.disconnect, the CLI's space.newWorkspace is refused and the host stays offline",
                  "R2": "after remote.disconnect, newTab over the socket is refused and the host stays offline",
                  "R3": "after a person's connect, a carrier loss reconnects by itself at once; nothing is made later",
                  "R4": "Cmd-N right after a carrier loss makes exactly one workspace, on the host",
                  "R5": "Cmd-N in a Space that shows no workspace yet, while the host connects: one new workspace",
                  "R6": "entering an empty Space and Cmd-N at once, while the host connects: one new workspace in all",
                  "R7": "entering an empty Space and the CLI's space.newWorkspace at once, while the host connects: one in all",
                  "R8": "entering an empty Space, Cmd-W and Cmd-N at once, while the host connects: one workspace at the end",
                  "R9": "a window waits in an empty Space; the CLI's space.newWorkspace from another window: two in all",
                  "R10": "carrier losses in a loop: a plain loss makes no workspace, a loss with Cmd-N exactly one, on the host",
                  "R11": "a window waiting in an empty Space of the host never falls back to a workspace of This Mac",
                  "R12": "a window waiting in an empty Space of the host draws no workspace of another Space (the waiting view)",
                  "R13": "a launch with the window in the host's Space and the host offline draws no workspace of This Mac",
                  "R14": "a launch with the window in the host's Space and the host connected stays in that Space; no This Mac workspace shows",
                  "R15": "the host daemon restarts with output in flight: same terminal and tab name, no line lost or doubled, the dev server kept",
                  "R17": "after a Connect over a live link (and an install with --r17-install), the machine reads connected again within 20 s",
                  "R16": "after a real Forget, windows in the removed host's Spaces (one of another Space instance) leave for This Mac with a workspace; entering is refused (running and after a launch)"},
}
NOT_CONNECTED = "the machine is not connected"
results, steps = {}, open(os.path.join(opts.out, "steps.jsonl"), "a")


def record(lane, cid, verdict, **evidence):
    what = LANES[lane][cid]
    if (lane, cid) not in results or verdict == "FAIL":
        results[(lane, cid)] = (verdict, evidence)
    safe_print(f"{verdict:<10} {cid} {what}" + (f"  {json.dumps(evidence, default=str)[:700]}" if evidence else ""),
               flush=True)
    steps.write(json.dumps({"t": time.time(), "lane": lane, "id": cid, "verdict": verdict, "what": what, **evidence},
                           default=str) + "\n")
    steps.flush()


def check(lane, cid, ok, **evidence):
    # The rig's own ssh to the host that failed at the connection (after its retries) since the last verdict: the
    # rig could not look, so a FAIL is UNVERIFIED (rs-int-9: one "Connection closed" on T4's `ps` failed a run).
    lost, UNREACHED[:] = list(UNREACHED), []
    if not ok and lost:
        record(lane, cid, "UNVERIFIED", why="the rig's ssh could not reach the host", unreached=lost[-3:], **evidence)
        return False
    record(lane, cid, "PASS" if ok else "FAIL", **evidence)
    return bool(ok)


def no_mac_workspace(lane, *cids):
    """True (each check UNVERIFIED) when the run has no workspace of This Mac: a check that needs one never runs in a
    host's workspace and fails there (rs-int-17 run 9)."""
    if S.get("local_ws") and S.get("local_term"):
        return False
    for cid in cids:
        record(lane, cid, "UNVERIFIED", why="the run got no workspace of This Mac (capture_cli_env)")
    return True


def note(what, **evidence):
    safe_print(f"note       {what}  {json.dumps(evidence, default=str)[:700]}", flush=True)
    steps.write(json.dumps({"t": time.time(), "note": what, **evidence}, default=str) + "\n")
    steps.flush()


def link_event(kind, **evidence):
    """One step that changes the link (an ssh ended, a relaunch, a disconnect, a host daemon ended): trace_summary.py
    pairs each late reply with the last of these before it."""
    steps.write(json.dumps({"t": time.time(), "link_event": kind, **evidence}, default=str) + "\n")
    steps.flush()


def rpc(method, params=None, timeout=60):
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
    result = reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    return result if isinstance(result, dict) else {"value": result}


def act(action, args=None, target=None, focus=True):
    params = {"action": action, "args": args or {}, "origin": "script", "focus": focus, "wait": True}
    if not target and action == "space.switch" and S.get("main_window"):
        # With C8's second window open, a Space switch is the run's own window's, whichever window is in front.
        target = {"kind": "window", "id": S["main_window"]}
    if target:
        params["target"] = target
    reply = rpc("action.run", params, timeout=120)
    safe_print(f"action {action}: {json.dumps(reply)[:400]}", flush=True)
    return reply


def wait(predicate, what, seconds=30):
    return wait_until(predicate, what, timeout=seconds, interval=0.25, raise_on_timeout=False)


UNREACHED = []  # the rig's ssh calls that failed at the connection since the last verdict (check() reads them)
SSH_CONNECTION_FAULT = re.compile(r"Connection (closed|reset|refused|timed out)|Operation timed out|kex_exchange_identification|"
                                  r"Could not resolve hostname|No route to host|Broken pipe|ssh_exchange_identification")


def ssh(command, timeout=60, tries=3):
    """The rig's own command on the host. A fault of the connection itself (ssh's exit 255 with a connection error)
    is tried again, at most `tries` times; the command's own exit is never retried. After the last try the reply is
    `ERROR(unreachable ...)` and the next verdict is UNVERIFIED, not FAIL."""
    argv = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", opts.host, command]
    for attempt in range(1, tries + 1):
        try:
            done = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return f"ERROR(timeout {timeout}s)"
        if done.returncode == 0:
            return done.stdout.strip()
        err = done.stderr.strip()[-300:]
        if done.returncode != 255 or not SSH_CONNECTION_FAULT.search(err):
            return f"ERROR({done.returncode}): {err}"
        if attempt < tries:
            time.sleep(attempt)  # sleep-ok: a backoff for the rig's own ssh connection, never a wait on product state
    UNREACHED.append({"t": time.time(), "command": command[:120], "stderr": err})
    return f"ERROR(unreachable after {tries} tries): {err}"


def machine():
    rows = rpc("remote.machines").get("machines") or []
    return next((m for m in rows if (m.get("destination") == opts.host or m.get("name") == opts.host) and m.get("session") == HOST_SESSION), None)


def linked():
    row = machine() or {}
    return row if row.get("session_id") and str(row.get("link")).lower() == "connected" else None


def workspaces():
    return {w.get("id"): w for w in (rpc("snapshot.get").get("topology") or {}).get("workspaces") or []}


def remote_workspace_ids():
    """The topology ids (ws_...) of the host's workspaces: `remote.machines` lists their store keys, and a topology
    workspace names its key and its session (the last session id the row named: offline, the row has none)."""
    row = machine() or {}
    keys, session = {w.get("id") for w in row.get("workspaces") or []}, row.get("session_id") or S.get("host_session_id")
    if row.get("session_id"):
        S["host_session_id"] = row["session_id"]
    return {wid for wid, w in workspaces().items() if w.get("key") in keys or (session and w.get("session") == session)}


def tabs(workspace):
    return [tab | {"pane": pane.get("id")} for screen in (workspace or {}).get("screens") or []
            for pane in screen.get("panes") or [] for tab in pane.get("tabs") or []]


def described(ids):
    """Each workspace's machine and session as the topology reports them: evidence of where it runs."""
    ws = workspaces()
    return {wid: {k: (ws.get(wid) or {}).get(k) for k in ("machine", "session", "key", "name")} for wid in ids}


def all_tabs():
    return [t | {"workspace": wid} for wid, w in workspaces().items() for t in tabs(w)]


def selected_tab_of(tab_id):
    """The selected tab of the pane that has `tab_id` now (a split's pane is a stand-in at first, so found by the tab)."""
    return next((p.get("selected_tab") for w in workspaces().values() for sc in (w or {}).get("screens") or []
                 for p in sc.get("panes") or [] if any(t.get("id") == tab_id for t in p.get("tabs") or [])), None) if tab_id else None


def terminal_text(tab_id, scrollback=False):
    for window in rpc("debug.surfaces", {"text": True, "scrollback": scrollback}).get("windows") or []:
        for pane in window.get("panes") or []:
            if pane.get("selected_tab") == tab_id:
                return pane.get("text") or (pane.get("surface") or {}).get("text") or ""
    return ""


def send(tab_id, text):
    return act("terminal.sendText", {"text": text}, target={"kind": "tab", "id": tab_id}, focus=False)


def page_eval(tab_id, script):
    return rpc("browser.page.eval", {"tab": tab_id, "script": script}).get("value")


def page_text(tab_id):
    value = page_eval(tab_id, "document.title + '\\n' + document.body.innerText")
    return value if isinstance(value, str) else ""


def hop_log():
    raw = ssh(f"cat {REMOTE_DIR}/hop.jsonl 2>/dev/null || true")
    return [json.loads(line) for line in raw.splitlines() if line.startswith("{")]


DAEMON_EXE = {}


def is_host_daemon(owner, exe=None):
    """Whether `owner` (name:pid from the host server's log) is a cmux-tui process on the host. The session daemon
    re-executes itself through /proc/self/exe, so its name reads `exe`: its executable decides. `exe`: the file the
    server read at the hop (round 21: rs-int-19 run 3's B2 lost its proof when an install replaced the daemon before
    the check read /proc); the check reads /proc itself only for a hop without it."""
    name, _, pid = str(owner or "").rpartition(":")
    if name.startswith("cmux-tui") or "cmux-tui" in os.path.basename(str(exe or "")):
        return True
    if pid.isdigit() and pid not in DAEMON_EXE:
        DAEMON_EXE[pid] = ssh(f"readlink /proc/{pid}/exe; tr '\\0' ' ' < /proc/{pid}/cmdline")
    return pid.isdigit() and "cmux-tui" in DAEMON_EXE[pid].split("\n")[0]


def daemon_hops(since, path_prefix=""):
    """The host server's hops since `since` on paths starting with `path_prefix`, and whether a cmux-tui owns each."""
    hops = [h for h in hop_log() if h.get("t", 0) >= since - 2 and str(h.get("path", "")).startswith(path_prefix)
            and h.get("path") != "/healthz"]
    # An owner the server could not read (null: the peer closed before the lookup, runs 19 and 20) proves nothing
    # either way; every owner it did read must be the host's daemon, and at least one must be read.
    known = [h for h in hops if h.get("owner")]
    return hops, bool(known) and all([is_host_daemon(h.get("owner"), h.get("exe")) for h in known])


def mac_listeners():
    done = subprocess.run(["/usr/sbin/lsof", "-nP", f"-iTCP:{PORT}", "-sTCP:LISTEN"], capture_output=True, text=True)
    return done.stdout.strip()


def descendants(root):
    rows = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True).stdout.splitlines()
    table = [(int(r.split(None, 2)[0]), int(r.split(None, 2)[1]), r.split(None, 2)[2] if len(r.split(None, 2)) > 2 else "")
             for r in rows if r.strip()]
    found, frontier = [], {root}
    while frontier:
        layer = [row for row in table if row[1] in frontier]
        found += layer
        frontier = {row[0] for row in layer}
    return found


def mac_static_server(text):
    """A static server on this Mac's PORT that answers `text`, logging each request to a new file."""
    folder = tempfile.mkdtemp(prefix="rs-proof-mac-", dir=SCRATCH)
    # `/` and `/chat-link` (T9's and C7L's page) both answer `text`, so a page this Mac served says so.
    os.makedirs(os.path.join(folder, "chat-link"))
    for name in ("index.html", os.path.join("chat-link", "index.html")):
        with open(os.path.join(folder, name), "w") as f:
            f.write(f"<title>{text}</title><p>{text}</p>\n")
    log = os.path.join(opts.out, f"{text.lower()}.log")
    proc = subprocess.Popen([sys.executable, "-m", "http.server", str(PORT), "--bind", "127.0.0.1", "--directory", folder],
                            stdout=open(log, "w"), stderr=subprocess.STDOUT)
    wait(lambda: mac_listeners() != "", f"{text} listens", 10)
    return proc, log


def stop(proc):
    if proc and proc.poll() is None:
        proc.terminate()
        proc.wait(timeout=10)


def gets(log):
    with open(log) as f:
        return [line.strip() for line in f if "GET" in line]


CLI_ENV = {}


def capture_cli_env():
    """The environment a local terminal of this app gets (its daemon's socket and state): the bundled `cmux` CLI
    reaches the same daemon with it. One local workspace prints it to a file."""
    path = os.path.join(SCRATCH, "terminal-env.txt")
    if os.path.exists(path):  # an earlier call's file (R16 takes a new credential): never read in place of the new one
        os.remove(path)
    CLI_ENV.clear()  # nor its environment: with no new one the CLI reaches no daemon, never an ended terminal's
    before = set(workspaces())
    # The tag keeps windows of earlier runs, and the focused one can show a host workspace: a plain Cmd-N would start
    # there. A new workspace of the Default Space (This Mac's) starts on This Mac's daemon; newTab takes no machine.
    sessions = (rpc("snapshot.get").get("topology") or {}).get("sessions") or []
    home = next((x.get("id") for x in sessions if x.get("home")), None)
    # The new workspace of This Mac (it names no machine) with a terminal tab: another one can appear at the same time
    # (rs-int-17 run 5: the app's Chief workspace, made at a launch, was taken, and the CLI got no environment; run 9:
    # the host's own earlier workspaces, listed once its daemon linked after `before`, were taken for This Mac's).
    def local_made(before):
        ws = workspaces()
        new = [m for m in sorted(set(ws) - before) if not (ws.get(m) or {}).get("machine")]
        with_term = [m for m in new if any(t.get("kind") in ("terminal", "pty") for t in tabs(ws.get(m)))]
        return with_term + [m for m in new if m not in with_term] if with_term else None
    act("space.newWorkspace", {"space": "default"}, focus=False)
    made = wait(lambda: local_made(before), "a local workspace", 30) or []
    if not made:
        note("space.newWorkspace of the Default Space gave no workspace on This Mac; trying Cmd-N",
             made={m: workspaces().get(m) for m in made}, home=home)
        # Cmd-N makes a workspace in the active window's Space: the Default Space first.
        act("space.switch", {"space": "default"})
        before = set(workspaces())
        act("newTab", {"focus": False})
        made = wait(lambda: local_made(before), "a local workspace", 30) or []
    note("This Mac's workspace for the CLI environment", home=home, made={m: workspaces().get(m) for m in made})
    if not made:
        note("no workspace of This Mac for the CLI environment: the checks that need one are UNVERIFIED")
        return None, None
    # The workspace can reach the topology before its terminal tab does (run 19): wait for the tab.
    term = wait(lambda: next((t["id"] for t in tabs(workspaces().get(made[0]))
                              if t.get("kind") in ("terminal", "pty") and str(t.get("id")).startswith("tab_")), None),
                "This Mac's terminal tab", 30)
    if term:
        wait(lambda: terminal_text(term).strip(), "the local prompt", 20)
        send(term, f"env | grep -E '^(CMUX|TMPDIR)' > {path}.tmp && mv {path}.tmp {path}\n")
    wait(lambda: os.path.exists(path), "the terminal environment", 30)
    if os.path.exists(path):
        with open(path) as f:
            CLI_ENV.update(dict(line.rstrip("\n").split("=", 1) for line in f if "=" in line))
    return made[0], term


def cli(args):
    binary = os.path.join(opts.app, "Contents/Resources/bin/cmux")
    if not CLI_ENV:  # no terminal of this app gave its daemon: the CLI would reach another daemon of this Mac
        safe_print(f"cmux {' '.join(args)}: not run, no CLI environment", flush=True)
        return 1, "", "no CLI environment of this app (capture_cli_env)"
    env = {"HOME": os.environ["HOME"], "PATH": "/usr/bin:/bin", **CLI_ENV}
    done = subprocess.run([binary, *args], capture_output=True, text=True, env=env, timeout=60)
    safe_print(f"cmux {' '.join(args)}: {done.returncode} {done.stdout.strip()[:300]} {done.stderr.strip()[:300]}", flush=True)
    return done.returncode, done.stdout.strip(), done.stderr.strip()


def find_space(name):
    """The id of the space named `name`: `cmux room list --json` of the app's daemon."""
    code, out, _ = cli(["room", "list", "--json"])
    try:
        rows = json.loads(out) if code == 0 else []
    except ValueError:
        rows = []
    rows = (rows.get("rooms") or rows.get("profiles") or []) if isinstance(rows, dict) else rows
    return next((r.get("id") for r in rows if isinstance(r, dict) and r.get("name") == name), None)


def local_terminals():
    remote = remote_workspace_ids()
    return sorted(t["id"] for wid, w in workspaces().items() if wid not in remote
                  for t in tabs(w) if t.get("kind") in ("terminal", "pty"))


def chat(action, **params):
    # A chat this script found by its tab (chat_pane_of's handle `tab:<id>`) is driven by that tab, never by a pane key:
    # another tab or window can take a pane over, and two daemons can give the same pane id.
    if str(params.get("pane") or "").startswith("tab:") and not params.get("tab"):
        params = dict(params, tab=params["pane"][4:], pane=None)
    result = rpc("debug.agent_pane", dict({k: v for k, v in params.items() if v is not None}, action=action), timeout=40)
    if isinstance(result, dict) and isinstance(result.get("result"), str):
        try:
            result = dict(result, result=json.loads(result["result"]))
        except ValueError:
            pass
    return result


def chat_pane_of(opened, ws, before, exclude=()):
    """The handle (`tab:<id>`, which chat() drives by tab) of the chat newAgentChat opened, once its page answers: the tab is
    selected (`tab.focus`, as a person clicks it) and debug.agent_pane answers the pane of any window that shows it.
    Never an untargeted read: with two windows that takes the first window's focused pane, which can be another
    window's chat on this Mac (rs-int-6/7: "The folder ... no longer exists" from a chat on this Mac). `exclude` names
    tabs that are not this chat (an earlier one's)."""
    made = (opened.get("result") or {}) if isinstance(opened.get("result"), dict) else {}
    tab = wait(lambda: next((t for t in tabs(workspaces().get(ws)) if t["id"] == made.get("tab") or (
        not made.get("tab") and t["id"] not in before and t["id"] not in exclude and str(t["id"]).startswith("tab_")
        and t.get("kind") not in ("terminal", "pty", "browser", "remote-terminal"))), None), "the chat tab", 30) or {}
    if tab.get("id"):
        act("tab.focus", target={"kind": "tab", "id": tab["id"]})
    replies = []

    def found():
        reply = chat("chat_state", tab=tab.get("id"))
        replies.append(reply.get("error") or reply.get("pane"))
        return reply.get("pane") if "error" not in reply else None
    pane = wait(found, "the agent view of the chat's tab", 120) if tab.get("id") else None
    note("the chat tab and its pane", opened_result=made, tab={k: tab.get(k) for k in ("id", "kind", "pane", "agent", "agent_session")},
         pane=pane, replies=replies[-3:], windows=len(rpc("debug.windows", {}).get("windows") or []) if pane is None else None)
    return (f"tab:{tab['id']}" if pane else None), pane is not None


def trust_then_session(pane, seconds=60):
    """The new chat's session id; a host folder the chat has not run in asks "Trust <folder>?" first, answered here
    with a click on Trust folder, as a person answers it."""
    def trust_shown():
        found = chat("query", pane=pane, selector="button")
        return any("Trust folder" in str(e.get("text") or e.get("label") or "") for e in (found.get("elements") or []))
    got = wait(lambda: chat_state(pane).get("sessionId") or ("trust" if trust_shown() else None), "session or trust", seconds)
    if got == "trust" or not got:
        # The card can come after the first look (run 18: a fresh tag asked later): click until a click lands.
        clicks = []

        def answered():
            if trust_shown():
                clicks.append(chat("click", pane=pane, text="Trust folder"))
            return chat_state(pane).get("sessionId")
        got = wait(answered, "the chat session", seconds)
        note("the host folder's trust question; answering Trust folder", clicks=clicks[:3], session=got)
        if not got and not clicks:
            # rs-chatp-3 run 1, rs-chatp-4 run 12: acp.trust.get answered "undecided" and no Trust folder button was
            # found for 2 minutes; keep what the page drew to tell a card not drawn from a card this query misses.
            body = next(iter((chat("query", pane=pane, selector="body") or {}).get("elements") or []), {})
            shot = rpc("debug.window_snapshot", {"path": os.path.join(opts.out, "chat-no-trust-card.png")})
            # rs-chatp-6 run 4: one acp.trust.get, answered "unknown" (undecided) after 2.1 s, and no card and no second
            # read in 2 minutes: keep every trust frame the page sent and got.
            wire = (chat("acp_log", pane=pane) or {}).get("entries") or []  # the whole log: the one read can be old
            note("no Trust folder button found", trust_frames=[e for e in wire if "trust" in str(e.get("method") or "")][-12:],
                 body=(body.get("text") or "")[:1500],
                 buttons=[e.get("text") or e.get("label") for e in (chat("query", pane=pane, selector="button").get("elements") or [])][:40],
                 snapshot=shot.get("path") or shot.get("error"))
    return got


def chat_state(pane):
    reply = chat("chat_state", pane=pane)
    state = reply.get("result") if isinstance(reply.get("result"), dict) else reply
    return state if isinstance(state, dict) and "error" not in state else {}


def owns(*cids):
    """A step that judges `cids`; when it raises (its setup failed), each of them not yet judged is UNVERIFIED."""
    def decorate(step):
        def run():
            try:
                step()
            except Exception as error:  # noqa: BLE001 - a crash must leave every check judged
                note(f"step {step.__name__} raised", error=repr(error), trace=traceback.format_exc()[-1500:])
                for cid in cids:
                    name = next(n for n, checks in LANES.items() if cid in checks)
                    if (name, cid) not in results:
                        record(name, cid, "UNVERIFIED", why=f"{step.__name__} raised {error!r}")
        return run
    return decorate


with open(os.path.join(opts.app, "Contents/Info.plist"), "rb") as f:
    BINARY = os.path.join(opts.app, "Contents/MacOS", plistlib.load(f)["CFBundleExecutable"])
SCRATCH = tempfile.mkdtemp(prefix=f"remote-space-{opts.tag}-")
CONFIG = os.path.join(SCRATCH, "cmux.json")
with open(CONFIG, "w") as f:
    f.write("{}\n")
S = {"ticks": 60}  # what the lanes share: ids, pids, the marker
# rs-int-24 run 1: this first ssh timed out in its banner exchange, every check that compares a host name then failed
# against "ERROR(...)". It is tried again for 3 minutes; a run that never gets the name stops here.
host_name = wait(lambda: (lambda name: None if name.startswith("ERROR") else name)(ssh("hostname")), "the host's name", 180) or "ERROR"
note("key-only ssh reaches the host", host=opts.host, hostname=host_name, mac=socket.gethostname(),
     ok=not host_name.startswith("ERROR"))
if host_name.startswith("ERROR"):
    safe_print("RESULT UNVERIFIED (the rig's ssh never read the host's name)", flush=True)
    sys.exit(2)
note("listener on the port before the run", port=PORT, lsof=mac_listeners())
teardown = TagTeardown(opts.app)
teardown.install()
if os.path.exists(SOCKET):
    os.unlink(SOCKET)
def launch_app(log_name):
    return subprocess.Popen([BINARY], env={
        "HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_NO_ACTIVATE": "1",
        "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_CONFIG_FILE": CONFIG,
        # R15's evidence: each terminal attach stream's lines read, dropped and rendered (app-stream-trace.log).
        "CMUX_NEXT_TERMINAL_STREAM_TRACE": "1",
        "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,860"},
        stdout=open(os.path.join(opts.out, log_name), "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)


app = launch_app("app.log")
APP_PIDS = []  # an earlier launch's pid (R13 relaunches): app-unified.log reads every launch
CARRIER_STATE_DIRS = set()  # each host link carrier's --state-dir (its client.log): carrier-client.log at the end
RUN_STARTED = time.strftime("%Y-%m-%d %H:%M:%S")  # the start of app-unified.log
safe_print(f"app pid {app.pid}, port {PORT}, out {opts.out}", flush=True)
procs = {}


@owns("T1", "T2", "T3", "T4")
def setup_and_terminal():
    wait(lambda: os.path.exists(SOCKET) and "error" not in rpc("debug.focus"), "app socket", 180)
    if not wait(lambda: rpc("debug.focus").get("windows"), "a window", 20):
        act("newWindow")
    wait(lambda: rpc("debug.focus").get("windows"), "a window", 60)
    # The tag keeps its state between runs: a window left in an earlier run's Remote Space would put this Mac's
    # terminal on the host. The Default Space is This Mac's.
    act("space.switch", {"space": "default"})
    S["local_ws"], S["local_term"] = capture_cli_env()
    note("a local terminal gives the daemon environment for the bundled CLI", keys=len(CLI_ENV), workspace=S["local_ws"])
    act("remote.connect", {"destination": opts.host, "session": HOST_SESSION})
    row = wait(machine, "the host's machine row", 60)
    if row and not row.get("session_id") and wait(lambda: (machine() or {}).get("session_id"), "connected", 45) is None:
        act("remote.install", {"confirm": True}, target={"kind": "machine", "id": row["id"]})
    session = (wait(linked, "the host's daemon linked (installed or updated first when needed)", 600) or {}).get("session_id")
    wait(lambda: str((machine() or {}).get("status")) not in ("connecting", "installing"), "the host's status settles", 60)
    # The app installs its pinned published cmux-tui (bin/cmux-tui.version), not this build's own daemon: a host
    # feature this build adds can be missing there (`missing_features`); the lanes that need one say so.
    session = (machine() or {}).get("session_id")
    pin = open(os.path.join(opts.app, "Contents/Resources/bin/cmux-tui.version")).read()
    note("the host's daemon and the app's pin", status=(machine() or {}).get("status"), version=(machine() or {}).get("daemon_version"),
         pin=dict(l.split("=", 1) for l in pin.splitlines() if l.split("=", 1)[0] in ("mode", "key", "commit")),
         host_binary=ssh("~/.local/bin/cmux-tui --version"))
    row = machine() or {}
    note("the host's daemon", session=session, status=row.get("status"), detail=row.get("detail"), link=row.get("link"),
         version=row.get("daemon_version"), compatibility=row.get("compatibility"), missing=row.get("missing_features"),
         ps=ssh("ps -eo pid=,args= | grep -F 'cmux-tui' | grep -v grep | head -5"))
    rooms = cli(["room", "list", "--json"])[1]
    note("spaces right after remote.connect (which follows the host's session)", rooms=rooms[:1200])
    # The Space and its computer: the two daemon writes the Create a Space page's Computer row makes
    # (RemoteSpaceCoordinator.bind: update-profile default_session_id, set-profile-follows). No action or CLI verb
    # binds a Space to a computer, so the bind is the bundled daemon CLI, run as a terminal of this app runs it.
    before = set(workspaces())
    name = f"rs-proof {opts.tag} {RUN}"  # a run of its own: the tag's daemon keeps an earlier run's spaces
    act("space.new", {"name": name}, focus=False)
    space = S["space"] = wait(lambda: find_space(name), "the new space", 20)
    # space.new answers once the space is made; its first workspace on this Mac is made after the answer
    # (RoomHandlers.create's task): wait for it, or it is missed, never closed, and entering the Space shows it (T2).
    provisional = wait(lambda: sorted(set(workspaces()) - before - remote_workspace_ids()) or None,
                       "space.new's first workspace on this Mac", 20) or []
    bound = cli(["room", space, "update", "--default-session", session])
    followed = cli(["room", space, "follow", "--sessions", session])
    # After the bind, as the Create a Space page does: close the provisional workspace space.new made on this Mac.
    closed = [act("closeWorkspace", {"confirm": True}, target={"kind": "workspace", "id": w}, focus=False) for w in provisional]
    note("space.new's provisional workspace on this Mac, closed after the bind", made=provisional,
         closed=[c.get("ran") or c.get("error") for c in closed], space_still_listed=find_space(name) == space)
    check("terminal", "T1", bool(space) and bound[0] == 0 and followed[0] == 0, space=space, update=bound[:2],
          follow=followed[:2], surface="bundled cmux CLI (room update/follow); no action binds a Space to a computer")
    act("space.switch", {"space": space})
    # The Space follows the host's session: entering it shows the host's workspaces (an empty host gets a new one).
    # Judged on the window that shows the Space (debug.windows), not on the app's focus, which can still be the
    # previous Space's workspace right after the switch (rs-int-10: T2 passed on the Default Space's workspace). A
    # window in the Space that selects a workspace of This Mac fails T2 (remote-spaces-DESIGN.md D3), but only once
    # the switch is confirmed: from the first poll where a window reports the Space. Every poll is recorded.
    polls, seen_here = [], []

    def shown_in_space():
        ws = workspaces()
        by_key = {(w or {}).get("key"): wid for wid, w in ws.items()}
        rows = [w for w in rpc("debug.windows").get("windows") or [] if w.get("space") == space]
        polls.append({"t": round(time.time(), 2), "in_space": [{k: w.get(k) for k in ("id", "selected", "drawn")} for w in rows]})
        for w in rows:
            if not w.get("selected"):
                continue
            wid = w["selected"] if w["selected"] in ws else by_key.get(w["selected"])
            if wid is None:
                continue  # not in the topology yet (a host workspace just made): judged on the next poll
            row = ws[wid]
            if not row.get("machine"):
                seen_here.append({"window": w.get("id"), "selected": w.get("selected"), "workspace": wid, "t": polls[-1]["t"]})
                continue
            if row.get("session") == ((machine() or {}).get("session_id") or S.get("host_session_id")):
                return {"window": w.get("id"), "workspace": wid, **described([wid])[wid]}
        return None
    shown = wait(shown_in_space, "a window in the Space shows a host workspace", 60)
    confirmed = next((p["t"] for p in polls if p["in_space"]), None)
    check("terminal", "T2", bool(shown) and not seen_here, shown=shown, switch_confirmed_at=confirmed,
          this_mac_selected_in_the_space=seen_here[:5], polls=polls[:40])
    remote_before, local_before = remote_workspace_ids(), local_terminals()
    first = act("newTab", {"focus": True})
    if "not connected" in json.dumps(first):
        # Seen on rs-int-3: remote.machines says connected while Cmd-N answers "not connected to cmux-tui".
        note("Cmd-N refused while remote.machines says the link is connected; one retry after the link reads connected",
             reply=first, machine={k: (machine() or {}).get(k) for k in ("status", "link", "session_id")})
        wait(linked, "the link", 60)
        S["cmd_n_retry"] = act("newTab", {"focus": True})
    made = wait(lambda: sorted(remote_workspace_ids() - remote_before), "Cmd-N's workspace on the host", 60)
    check("terminal", "T3", bool(made) and local_terminals() == local_before, workspaces=described(made or []),
          first_reply_refused="not connected" in json.dumps(first),
          new_local_terminals=sorted(set(local_terminals()) - set(local_before)))
    S["ws"] = (made or [None])[0]
    term = S["term"] = next((t["id"] for t in tabs(workspaces().get(S["ws"])) if t.get("kind") in ("terminal", "pty")), None)
    marker = S["marker"] = f"RSPROOF-{random.randint(10**5, 10**6)}"
    send(term, f"printf '{marker} host=%s pid=%s\\n' \"$(hostname)\" \"$$\"\n")
    line = wait(lambda: next((l for l in terminal_text(term).splitlines() if l.startswith(marker)), None), "marker", 30)
    fields = dict(part.split("=", 1) for part in (line or "").split()[1:] if "=" in part)
    S["shell_pid"] = fields.get("pid")
    on_host = ssh(f"ps -o pid=,ppid=,comm= -p {S['shell_pid']}") if S["shell_pid"] else ""
    check("terminal", "T4", fields.get("host") == host_name and bool(on_host) and not on_host.startswith("ERROR"),
          tab=term, line=line, ps_on_host=on_host)


@owns("B1", "B2", "B3", "B4", "B5", "B6", "B7")
def browser_lane():
    term, ws = S["term"], S["ws"]
    ssh(f"mkdir -p {REMOTE_DIR}/www")
    files = [os.path.join(HERE, "proxy-demo", n) for n in ("devserver.py", "linuxsockets.py", "macsockets.py")]
    files += [os.path.join(HERE, "remote-space-proof", n) for n in ("server.py", "agent.py")]
    files += [os.path.join(REPO, "cmux-tui", "crates", "acpmux", "tests", "fake_agent.py")]
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", *files, f"{opts.host}:{REMOTE_DIR}/"], check=True, timeout=120)
    send(term, f"python3 {REMOTE_DIR}/server.py --port {PORT} --root {REMOTE_DIR}/www --hop-log {REMOTE_DIR}/hop.jsonl "
               f"2>{REMOTE_DIR}/server.log & echo $! > {REMOTE_DIR}/server.pid; echo http://localhost:{PORT}/\n")
    healthy = wait(lambda: ssh(f"curl -s -m 2 http://127.0.0.1:{PORT}/healthz") == "ok", "the host server", 30)
    if not healthy:  # the terminal's line did not run (a shell not ready yet): start it over ssh instead
        note("the server line in the host terminal did not start it; starting it over ssh", terminal=terminal_text(term)[-400:])
        ssh(f"cd {REMOTE_DIR} && setsid nohup python3 server.py --port {PORT} --root www --hop-log hop.jsonl "
            f"> server.log 2>&1 < /dev/null & echo $! > {REMOTE_DIR}/server.pid")
        healthy = wait(lambda: ssh(f"curl -s -m 2 http://127.0.0.1:{PORT}/healthz") == "ok", "the host server over ssh", 30)
    S["server_pid"] = ssh(f"cat {REMOTE_DIR}/server.pid")
    note("the host server answers on the host's loopback", ok=bool(healthy), pid=S["server_pid"])
    rpc("debug.terminal.links", {"clear": True})
    start = time.time()
    click = rpc("debug.terminal.links", {"open": f"http://localhost:{PORT}/", "tab": term})
    browser = wait(lambda: next((t for t in tabs(workspaces().get(ws)) if t.get("kind") == "browser"
                                 and str(t.get("id")).startswith("tab_")), None), "browser tab (its real id)", 30)
    term_pane = next((t["pane"] for t in tabs(workspaces().get(ws)) if t["id"] == term), None)
    bid = S["browser"] = (browser or {}).get("id")
    text = wait(lambda: (lambda s: s if "cmux proxy demo" in s else None)(page_text(bid)), "the host's page", 45) or page_text(bid)
    rpc("debug.terminal.links", {"open": f"http://localhost:{PORT}/", "tab": term})
    count = len([t for t in tabs(workspaces().get(ws)) if t.get("kind") == "browser"])
    check("browser", "B1", bool(browser) and browser.get("pane") != term_pane and count == 1, click=click,
          browser=browser, browser_tabs_after_second_click=count)
    hops, by_daemon = daemon_hops(start, "/")
    owners = sorted({h.get("owner") or "none" for h in hops})
    check("browser", "B2", by_daemon and "cmux proxy demo" in text, owners=owners, page=text[:300],
          exe={o: next((h.get("exe") for h in hops if h.get("owner") == o and h.get("exe")), None)
               or DAEMON_EXE.get(o.rpartition(":")[2]) for o in owners})
    check("browser", "B3", mac_listeners() == "", lsof=mac_listeners(), proxy=rpc("debug.remote-localhost"))
    expected = hashlib.sha256(bytes(range(256)) * 4096 * BIG_MB).hexdigest()
    start = time.time()
    started = page_eval(bid, """(() => { const r = window.__rs = {};
      try { const ws = new WebSocket('ws://' + location.host + '/ws');
        ws.onopen = () => ws.send('ping-rs'); ws.onmessage = (e) => { r.ws = e.data; ws.close(); };
        ws.onerror = () => { r.ws = r.ws || 'error'; }; } catch (e) { r.ws = 'threw ' + e; }
      const es = new EventSource('/ticks?count=5'), got = [];
      es.onmessage = (e) => got.push(e.data);
      es.addEventListener('done', () => { r.sse = got.slice(); es.close(); });
      es.onerror = () => { r.sseErrors = (r.sseErrors || 0) + 1; if (r.sseErrors > 3) { r.sse = r.sse || got.slice(); es.close(); } };
      const t0 = performance.now();
      fetch('/big?mb=%d', {cache: 'no-store'}).then(async (resp) => { const b = await resp.arrayBuffer();
        const d = crypto.subtle ? await crypto.subtle.digest('SHA-256', b) : null;
        r.big = {status: resp.status, len: b.byteLength, ms: Math.round(performance.now() - t0), header: resp.headers.get('x-sha256'),
                 sha: d ? Array.from(new Uint8Array(d)).map((x) => x.toString(16).padStart(2, '0')).join('') : null}; })
        .catch((e) => { r.big = {error: String(e)}; });
      return 'started'; })()""" % BIG_MB)
    got = wait(lambda: (lambda v: v if v and all(k in v for k in ("ws", "sse", "big")) else None)(
        json.loads(page_eval(bid, "JSON.stringify(window.__rs || null)") or "null")), "WebSocket, events, download", 120)
    got = got or json.loads(page_eval(bid, "JSON.stringify(window.__rs || null)") or "null") or {}
    hops = [h for h in hop_log() if h.get("t", 0) >= start - 2]
    owners = {p: sorted({h.get("owner") or "none" for h in hops if str(h.get("path")).startswith(p)}) for p in ("/ws", "/ticks", "/big")}
    exes = {h.get("owner"): h.get("exe") for h in hops if h.get("exe")}
    daemon = lambda p: owners[p] and all(is_host_daemon(o, exes.get(o)) for o in owners[p])  # noqa: E731
    check("browser", "B4", got.get("ws") == f"echo:ping-rs host={host_name}" and daemon("/ws"), started=started,
          ws=got.get("ws"), owners=owners["/ws"])
    sse = got.get("sse") or []
    check("browser", "B5", sse == [f"tick-{i} host={host_name}" for i in range(1, 6)] and daemon("/ticks"), sse=sse,
          errors=got.get("sseErrors"), owners=owners["/ticks"])
    big = got.get("big") or {}
    check("browser", "B6", big.get("len") == BIG_MB << 20 and big.get("sha") == expected and daemon("/big"), big=big,
          expected=expected, owners=owners["/big"])
    # B7: this Mac's own localhost:PORT in a local workspace, beside the host's in the Space.
    if no_mac_workspace("browser", "B7"):
        return
    mac_server, mac_log = mac_static_server("THIS-MAC-PAGE")
    known = {t["id"] for t in all_tabs() if t.get("kind") == "browser"}
    # debug.terminal.links finds only a mounted terminal: show This Mac's workspace (the Default Space) first,
    # then come back to the Space, so the chat lane draws in the Space's window.
    act("space.switch", {"space": "default"})
    act("tab.focus", target={"kind": "tab", "id": S["local_term"]})
    wait(lambda: "hovered" in rpc("debug.terminal.links", {"tab": S["local_term"]}), "This Mac's terminal mounted", 20)
    mac_click = rpc("debug.terminal.links", {"open": f"http://localhost:{PORT}/", "tab": S["local_term"]})
    found = wait(lambda: next((t for t in all_tabs() if t.get("kind") == "browser" and t["id"] not in known
                               and str(t["id"]).startswith("tab_")), None), "the Mac terminal's browser tab", 30) or {}
    local_browser = found.get("id")
    note("the Mac terminal's link", click=mac_click, tab=found, workspace=described([found.get("workspace")]))
    local_text = wait(lambda: (lambda s: s if "THIS-MAC-PAGE" in s else None)(page_text(local_browser)), "Mac page", 30) or ""
    mark = time.time()
    rpc("browser.page.reload", {"tab": bid})
    host_text = wait(lambda: (lambda s: s if "cmux proxy demo" in s else None)(page_text(bid)), "host page", 30) or ""
    hops, by_daemon = daemon_hops(mark, "/")
    stop(mac_server)
    if local_browser:  # its reloads and favicon would reach the decoy on this Mac's PORT later (B8, B10)
        act("closeTab", target={"kind": "tab", "id": local_browser}, focus=False)
    act("space.switch", {"space": S["space"]})
    act("tab.focus", target={"kind": "tab", "id": bid})
    check("browser", "B7", "THIS-MAC-PAGE" in local_text and "THIS-MAC-PAGE" not in host_text and by_daemon
          and "cmux proxy demo" in host_text and len(gets(mac_log)) >= 1, local_tab=local_browser,
          local_page=local_text[:120], host_page=host_text[:160], mac_server_gets=gets(mac_log)[:4], host_hops=hops[-2:])


def write_harness():
    """The stand-in harness profile on the host, once."""
    if "harness_written" in S:
        return
    # umask 022 first: the profile is never group-writable, not even between its write and the chmod (acpmux refuses a
    # profile another user can change, and a chmod alone did not reload its catalog).
    wrote = ssh(f"umask 022 && mkdir -p ~/.config/cmux/harnesses && test ! -e {HARNESS_FILE} && printf '%s\\n' 'id = \"{HARNESS}\"' "
                f"'name = \"rs-proof stand-in\"' 'family = \"rs-proof\"' 'command = \"/usr/bin/python3\"' 'args = [\"{REMOTE_DIR}/agent.py\"]' > {HARNESS_FILE} && chmod go-w {HARNESS_FILE} {REMOTE_DIR}/agent.py {REMOTE_DIR}/fake_agent.py")
    S["harness_written"] = not wrote.startswith("ERROR")
    note("the stand-in harness profile on the host", written=S["harness_written"], reply=wrote,
         profile=ssh(f"cat {HARNESS_FILE}"))


@owns("C1", "C2", "C3")
def chat_lane():
    write_harness()
    # The chat's own pane in the Space's workspace: split the browser's pane down, open a chat there.
    panes_before = {t["pane"] for t in tabs(workspaces().get(S["ws"]))}
    bpane = next((t["pane"] for t in tabs(workspaces().get(S["ws"])) if t["id"] == S["browser"]), None)
    split = act("splitDown", {}, target={"kind": "pane", "id": bpane}, focus=False)
    new_pane = wait(lambda: next((t["pane"] for t in tabs(workspaces().get(S["ws"])) if t["pane"] not in panes_before), None),
                    "the split's new pane", 30)
    opened = act("palette.newAgentChat", {"cwd": REMOTE_DIR, "harness": HARNESS}, target={"kind": "pane", "id": new_pane})
    pane, shown = chat_pane_of(opened, S["ws"], set(), exclude=set(S.get("other_chat_tabs") or ()))
    S["chat_pane"], S["chat_tab"] = pane, (pane[4:] if pane else None)
    if not shown:
        raise RuntimeError("no pane shows the chat's agent view: debug.agent_pane cannot drive it")
    state = wait(lambda: (lambda s: s if s.get("connection") else None)(chat_state(pane)), "the chat page", 60) or {}
    made = chat("new_chat", pane=pane, harness=HARNESS, cwd=REMOTE_DIR) if not state.get("sessionId") else {}
    started = S["chat_session"] = trust_then_session(pane)
    note("the chat session", new_chat=made, session=started, state=chat_state(pane))
    path, word = f"{REMOTE_DIR}/chat-edit.txt", f"edited-by-chat-{random.randint(10**5, 10**6)}"
    S["ticks"], S["chat_url"] = 60, f"http://localhost:{PORT}/chat-link"
    S["chat_sent"] = time.time()
    note("the host's harness list has the stand-in", list=[l for l in ssh("~/.local/bin/cmux-tui acp harnesses 2>&1").splitlines()
                                                          if HARNESS in l or "error" in l.lower()][:4])
    sent = chat("send_prompt", pane=pane, text=f"rs-proof: {path} {word} {S['ticks']} 500 {PORT}")
    # The whole transcript: the agent's first words are their own row, and the ticks' row follows at once.
    said = wait(lambda: next((r.get("text") for r in chat_state(pane).get("transcript") or []
                              if r.get("kind") == "assistant" and "agent host=" in (r.get("text") or "")), None),
                "the agent's first words", 60) or ""
    fields = dict(re.findall(r"(host|pid|cwd)=(\S+)", said))
    on_host = ssh(f"ps -o pid=,args= -p {fields['pid']}") if fields.get("pid", "").isdigit() else ""
    S["agent_pid"] = fields.get("pid")
    # This run's agent only: the app's own processes, or any naming this run's folder (another job on the GUI
    # host runs its own fake_agent.py).
    here = [r for r in descendants(app.pid) if "agent.py" in r[2]] + [r for r in descendants(1) if REMOTE_DIR in r[2]]
    S["c1_passed"] = check("chat", "C1", fields.get("host") == host_name and "agent.py" in on_host and fields.get("cwd") == REMOTE_DIR
          and not here, sent=sent, said=said[:200], ps_on_host=on_host, agent_processes_on_this_mac=here)
    content = ssh(f"cat {path}")
    check("chat", "C2", content == word and not os.path.exists(path), host_file=content, word=word,
          exists_on_this_mac=os.path.exists(path))
    # The pane as drawn (the body's text length, debug.agent_pane query) and as chat_state reports it: in run 10
    # chat_state's rows stayed at tick-2 while the window drew tick-15, so the check reads the drawn text.
    samples = []
    for _ in range(8):
        last = chat_state(pane).get("lastAssistant") or {}
        body = next(iter((chat("query", pane=pane, selector="body") or {}).get("elements") or []), {})
        samples.append((last.get("streaming"), len(re.findall(r"tick-\d+", last.get("text") or "")),
                        body.get("length") or len(body.get("text") or "")))
        time.sleep(0.4)  # sleep-ok: sampling the stream's progress, the check compares the samples
    shot = rpc("debug.window_snapshot", {"path": os.path.join(opts.out, "chat-streaming.png")})
    with open(os.path.join(opts.out, "chat-streaming.json"), "w") as f:
        json.dump(chat_state(pane), f, indent=1)
    drawn = [n for _, _, n in samples]
    check("chat", "C3", any(s for s, _, _ in samples) and drawn[-1] > drawn[0] and not shot.get("error"),
          samples=samples, drawn_grew=drawn[-1] > drawn[0], chat_state_ticks_grew=samples[-1][1] > samples[0][1],
          snapshot=shot)


def link_ssh(tree):
    """The ssh processes of this run's host link in `tree` (children of a `remote connect` carrier of HOST_SESSION),
    with their carrier, as [(carrier, ssh)]: each row is (pid, ppid, args)."""
    carriers = {r[0]: r for r in tree if " remote connect " in f" {r[2]} " and opts.host in r[2] and f" --session {HOST_SESSION} " in f" {r[2]} "}
    CARRIER_STATE_DIRS.update(m.group(1) for m in (re.search(r" --state-dir (.+?) --[a-z]", r[2]) for r in carriers.values()) if m)
    return [(carriers[r[1]], r) for r in tree if r[1] in carriers and "/ssh" in r[2].split()[0]]


def link_processes():
    """Every process on this Mac that can carry the host link, wherever its parent is (round 22: a link with no ssh
    under the app may run through an orphan or a shared ssh master): `remote connect` carriers, and ssh processes
    whose command names the host or a control master. Each row: pid, ppid, under_app, command (cut)."""
    rows = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True).stdout.splitlines()
    under = {r[0] for r in descendants(app.pid)}
    found = []
    for row in rows:
        parts = row.split(None, 2)
        if len(parts) < 3:
            continue
        command = parts[2]
        carrier = " remote connect " in f" {command} "
        first = command.split()[0]
        ssh_like = "/ssh" in first or first in ("ssh", "ssh:")  # "ssh: <socket> [mux]" is a control master's title
        if carrier or (ssh_like and any(word in command for word in (opts.host, "ControlMaster", "ControlPath", "[mux]"))):
            found.append({"pid": int(parts[0]), "ppid": int(parts[1]), "under_app": int(parts[0]) in under,
                          "rig": int(parts[1]) == os.getpid(), "command": command[:240]})
    return found


def carrier_ssh():
    """The ssh process of the host's link (the app's `remote connect` carrier's child) and its carrier, as (pid, ppid, args)."""
    found = link_ssh(descendants(app.pid))
    return found[0] if found else (None, None)


def probe_back(since, seconds=180):
    """Seconds from `since` until the host terminal's shell runs typed input again: once a second a line goes to the
    host terminal (terminal.sendText, through the link) that appends a token to a file on the host, read over ssh.
    It does not need the terminal on screen (a Cmd-N or a Space switch may show another). None after `seconds`."""
    sent, token = {"at": 0.0, "n": 0}, f"{random.randint(16**5, 16**6):x}"
    probe = f"{REMOTE_DIR}/probe.log"

    def answered():
        if time.time() - sent["at"] >= 1:
            sent["n"] += 1
            sent["at"] = time.time()
            send(S["term"], f"echo {token}-{sent['n']} >> {probe}\n")
        return token in ssh(f"cat {probe} 2>/dev/null || true", timeout=20)
    got = wait(answered, "the host terminal answers", seconds)
    return round(time.time() - since, 2) if got else None


def link_state():
    row = machine() or {}
    return str(row.get("link")), row.get("status"), row.get("detail")


def held_link(label, during):
    """The link dropped and held down by the rig (test-only timing): the link's ssh is ended by its pid, and the next ssh
    the app starts for the host is stopped (SIGSTOP) as soon as it shows, so the host stays away while `during()` runs;
    then that ssh continues (SIGCONT) and the link comes back. Returns (sample, during's result); `during` runs only
    once a next ssh was caught (`sample["held"]`) and the app read the link down (`sample["down"]`), and every retry
    the app starts meanwhile is held too."""
    carrier, ssh_proc = carrier_ssh()
    if not ssh_proc:
        raise RuntimeError(f"{label}: no ssh process of the link under the app")
    dropped, stopped = time.time(), []

    def catch():
        """Stops every new ssh of the link the app starts (a retry after its liveness check gives up on a held one).
        One that exits between the read and the signal is skipped."""
        found = [r for _, r in link_ssh(descendants(app.pid)) if r[0] != ssh_proc[0]]
        for r in found:
            if r[0] not in stopped:
                try:
                    os.kill(r[0], signal.SIGSTOP)
                    stopped.append(r[0])
                except ProcessLookupError:
                    pass
        return bool(found)
    os.kill(ssh_proc[0], 15)
    link_event("ssh ended", label=label, pid=ssh_proc[0])
    result, holding = None, threading.Event()

    def keep_holding():  # every retry the app starts while `during()` runs is held too
        while not holding.wait(0.2):
            catch()
    try:
        caught = wait(catch, "the link's next ssh", 20)
        # The app reads the link down only once its own liveness check gives up on the held ssh.
        down = wait(lambda: (catch(), not linked())[1], "the link reads down", 60) if caught else None
        if caught and down:
            holder = threading.Thread(target=keep_holding, daemon=True)
            holder.start()
            try:
                result = during()
            finally:
                holding.set()
                holder.join(5)
    finally:
        holding.set()
        live = {r[0] for _, r in link_ssh(descendants(app.pid))}  # a stopped pid the app ended is never signalled again
        for pid in stopped:
            if pid in live:
                try:
                    os.kill(pid, signal.SIGCONT)
                except ProcessLookupError:
                    pass
    back = probe_back(dropped)
    connected = wait(linked, "remote.machines reads connected", 30)
    sample = {"label": label, "pid": ssh_proc[0], "held": bool(caught), "down": bool(down), "stopped": stopped, "back": back,
              "connected": round(time.time() - dropped, 2) if connected else None}
    note("held link", **sample)
    return sample, result


class LaunchLinkHold:
    """R14's precondition, made sure (R9's held link, test-only timing): from the relaunch on, every ssh of the host's
    link that the new app starts is stopped (SIGSTOP) as soon as it shows, so the relaunched app cannot list the host
    until `release()`, which continues them (SIGCONT, only pids still under the app). The window's wait is then seen,
    never raced: without it a fast link listed the host before the first sample (rs-int-17 run 7: UNVERIFIED)."""

    def __init__(self, old_pid):
        self.old_pid, self.stopped, self.argv, self.done = old_pid, [], {}, threading.Event()
        self.lock = threading.Lock()
        self.thread = threading.Thread(target=self.hold, daemon=True)
        self.thread.start()

    def hold(self):
        while not self.done.wait(0.05):  # the rig's own watcher thread: how often it looks for a new ssh
            if app.pid == self.old_pid:
                continue
            for _, r in link_ssh(descendants(app.pid)):
                with self.lock:
                    if self.done.is_set() or r[0] in self.argv:
                        continue
                    try:
                        os.kill(r[0], signal.SIGSTOP)
                        self.stopped.append(r[0])
                        self.argv[r[0]] = r[2]
                    except ProcessLookupError:
                        pass

    def release(self):
        """Continues every ssh it stopped whose pid still runs the same command, whatever its parent is now (the app
        may have ended its carrier, or crashed): none stays stopped, and a reused pid is never signalled."""
        with self.lock:
            self.done.set()
        self.thread.join(5)
        for pid, argv in self.argv.items():
            now = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True).stdout.strip()
            if now and now == argv.strip():
                try:
                    os.kill(pid, signal.SIGCONT)
                except ProcessLookupError:
                    pass


def drop_carrier(label, after=None):
    """Ends the link's ssh by its pid, runs `after` at once (a Cmd-N), and keeps the drop's times in S["t5"]: `back`
    the seconds until the host terminal answers again (probe_back), `connected` until remote.machines reads the link
    connected again, `link_after_kill` what it read just after the kill."""
    carrier, ssh_proc = carrier_ssh()
    if not ssh_proc:
        raise RuntimeError(f"{label}: no ssh process of the link under the app")
    dropped = time.time()
    os.kill(ssh_proc[0], 15)
    link_event("ssh ended", label=label, pid=ssh_proc[0])
    did = after() if after else None
    after_kill = link_state()
    back = probe_back(dropped)
    connected = wait(linked, "remote.machines reads connected", 20)
    sample = {"label": label, "pid": ssh_proc[0], "back": back,
              "connected": round(time.time() - dropped, 2) if connected else None,
              "link_after_kill": after_kill[0][:160], "link_now": link_state()[0][:160], "detail_now": link_state()[2]}
    S.setdefault("t5", []).append(sample)
    note("carrier loss", **sample)
    return sample, did


@owns("B6c")
def cut_download():
    """B6c: a paced download (BIG_MB MiB, 100 ms after each MiB) in the host's browser tab, with the link's ssh ended by its
    pid once 8 MiB arrived. A forward cut that ended clean with bytes missing was a known fault (round 24): the page saw a
    short body and no error. Intact, or an error the page sees, passes; a clean end short of the length, a wrong digest or
    no end within 120 s fails. The byte counts at the cut and at the end are the evidence."""
    bid = S.get("browser")
    if not bid:
        record("browser", "B6c", "UNVERIFIED", why="no browser tab of the host (B1)")
        return
    total, expected = BIG_MB << 20, hashlib.sha256(bytes(range(256)) * 4096 * BIG_MB).hexdigest()
    page_eval(bid, """(() => { const r = window.__cut = {received: 0}, t0 = performance.now();
      fetch('/big?mb=%d&pace_ms=100', {cache: 'no-store'}).then(async (resp) => {
        r.status = resp.status; r.length = Number(resp.headers.get('content-length'));
        const reader = resp.body.getReader(), parts = [];
        try { for (;;) { const {done, value} = await reader.read(); if (done) break; parts.push(value); r.received += value.byteLength; } }
        catch (e) { r.error = String(e); }
        const b = new Uint8Array(r.received); let at = 0;
        for (const p of parts) { b.set(p, at); at += p.byteLength; }
        const d = crypto.subtle ? await crypto.subtle.digest('SHA-256', b) : null;
        r.sha = d ? Array.from(new Uint8Array(d)).map((x) => x.toString(16).padStart(2, '0')).join('') : null;
        r.ms = Math.round(performance.now() - t0); r.done = true; })
        .catch((e) => { r.error = String(e); r.done = true; });
      return 'started'; })()""" % BIG_MB)
    state = lambda: json.loads(page_eval(bid, "JSON.stringify(window.__cut || null)") or "null") or {}  # noqa: E731
    mid = wait(lambda: (lambda v: v if v.get("received", 0) >= 8 << 20 or v.get("done") else None)(state()), "8 MiB of the paced download", 60) or state()
    if mid.get("done") or mid.get("received", 0) < 8 << 20:
        record("browser", "B6c", "UNVERIFIED", why="the cut did not land in the body", at_cut=mid)
        return
    sample, _ = drop_carrier("B6c")
    at_cut = state()
    end = wait(lambda: (lambda v: v if v.get("done") else None)(state()), "the cut download ends", 120) or state()
    received, error = end.get("received", 0), end.get("error")
    intact = end.get("done") and not error and received == total and end.get("sha") == expected
    loud = end.get("done") and bool(error) and received < total
    check("browser", "B6c", intact or loud, outcome="intact" if intact else "error" if loud else
          "clean end with bytes missing" if end.get("done") and not error and received < total else
          "no end within 120 s" if not end.get("done") else "wrong digest",
          received_at_cut=at_cut.get("received"), received_at_end=received, total=total, length_header=end.get("length"),
          status=end.get("status"), error=error, ms=end.get("ms"), sha_ok=end.get("sha") == expected, reconnect=sample)


@owns("T5", "B8")
def outage():
    """The link drop: the ssh process of the carrier, ended by its pid, with a decoy on this Mac's PORT."""
    decoy, S["decoy_log"] = mac_static_server("DECOY-ON-THE-GUI-MAC")
    procs["decoy"] = decoy
    # rs-int-20 run 3: one lookup found no ssh under the app while the chat had just used the link; look again for 15 s.
    carrier, ssh_proc = wait(lambda: (lambda found: found if found[1] else None)(carrier_ssh()), "the link's ssh process", 15) or (None, None)
    carriers = link_processes()
    note("the link's ssh process under the app", carrier=carrier and carrier[:2], ssh=ssh_proc and ssh_proc[:2], link_processes=carriers)
    if not ssh_proc:
        tree = [(r[0], r[1], r[2][:200]) for r in descendants(app.pid)][:40]
        for lane, cid in (("terminal", "T5"), ("browser", "B8")):
            record(lane, cid, "UNVERIFIED", why="no ssh process of the host link under the app: the link drop was not made",
                   link=link_state()[:2], app_tree=tree, link_processes=carriers)
        return
    S["chat_working_at_drop"] = chat_state(S["chat_pane"]).get("isWorking") if S.get("chat_pane") else None
    dropped = S["dropped"] = time.time()
    os.kill(ssh_proc[0], 15)
    link_event("ssh ended", label="T5", pid=ssh_proc[0])
    down = wait(lambda: not linked() and machine(), "the link leaves connected", 20)
    down_at = time.time()
    if S.get("browser"):
        rpc("browser.page.reload", {"tab": S["browser"]})
        page = wait(lambda: page_text(S["browser"]) or None, "a page during the drop", 20) or ""
        names = any(n and n in page for n in (host_name, opts.host, "cmux proxy demo"))
        check("browser", "B8", "DECOY-ON-THE-GUI-MAC" not in page and not gets(S["decoy_log"]) and names,
              link=(down or {}).get("link"),
              page=page[:300], seconds=round(time.time() - dropped, 1))
    back = probe_back(dropped)
    connected = wait(linked, "remote.machines reads connected", 20)
    sample = {"label": "T5", "pid": ssh_proc[0], "back": back, "connected": round(time.time() - dropped, 2) if connected else None,
              "leave": round(down_at - dropped, 2) if down else None, "link_after_kill": str((down or {}).get("link"))[:160],
              "link_now": link_state()[0][:160], "detail_now": link_state()[2]}
    S.setdefault("t5", []).append(sample)
    note("the link reconnects", **sample)
    alive = ssh(f"ps -o pid=,comm= -p {S['shell_pid']}")
    kept = wait(lambda: S["marker"] in terminal_text(S["term"]), "scrollback", 30)
    check("terminal", "T5", back is not None and bool(alive) and not alive.startswith("ERROR") and bool(kept), ps=alive,
          scrollback_has_marker=bool(kept), terminal_answers_after=back, remote_machines_connected_after=sample["connected"],
          link_now=sample["link_now"])


@owns("B9")
def browser_after():
    mark = time.time()
    rpc("browser.page.reload", {"tab": S["browser"]})
    again = wait(lambda: (lambda s: s if "cmux proxy demo" in s else None)(page_text(S["browser"])), "reload", 45)
    hops, by_daemon = daemon_hops(mark, "/")
    check("browser", "B9", bool(again) and by_daemon, hops=hops[-3:], page=(again or "")[:200])


@owns("C4", "C5")
def chat_after():
    pane = S["chat_pane"]
    done = wait(lambda: (lambda s: s if not s.get("isWorking") and "RSPROOF-DONE" in ((s.get("lastAssistant") or {}).get("text") or "")
                         else None)(chat_state(pane)), "the turn's end", 120) or chat_state(pane)
    with open(os.path.join(opts.out, "chat-after.json"), "w") as f:
        json.dump(done, f, indent=1)
    text = (done.get("lastAssistant") or {}).get("text") or ""
    ticks = [int(n) for n in re.findall(r"tick-(\d+)", text)]
    complete = ticks == list(range(1, S["ticks"] + 1)) and "RSPROOF-DONE" in text
    if S.get("dropped") is None:  # round 22: the link drop was not made (no ssh of the link found): C4 has no drop to judge
        return record("chat", "C4", "UNVERIFIED", why="the link drop was not made", ticks=len(ticks), tail=text[-160:])
    if complete and S.get("chat_working_at_drop") is False:  # rs-int-17 run 6: the turn ended 2 s before the drop
        return record("chat", "C4", "UNVERIFIED", why="the turn had ended before the link drop: the drop was not reached mid-turn",
                      ticks=len(ticks), tail=text[-160:], working_at_drop=False)
    check("chat", "C4", complete and S.get("chat_working_at_drop"),
          ticks=len(ticks), first_gap=next((i + 1 for i, n in enumerate(ticks) if n != i + 1), None), tail=text[-160:],
          working_at_drop=S.get("chat_working_at_drop"), log=str(chat("acp_log", pane=pane, limit=5))[:400])
    before = {t["id"] for t in all_tabs() if t.get("kind") == "browser"}
    mark = time.time()
    route = rpc("debug.terminal.links", {"route": S["chat_url"], "clear": True})
    chat_tab = next((t for w in workspaces().values() for t in tabs(w) if t["id"] == S.get("chat_tab")), None)
    if chat_tab:  # a person clicks a chat they see
        act("tab.focus", target={"kind": "tab", "id": chat_tab["id"]})
    shot = rpc("debug.window_snapshot", {"path": os.path.join(opts.out, "chat-link-click.png")})
    click = chat("click", pane=pane, text=S["chat_url"])
    opened = wait(lambda: next((t for t in all_tabs() if t.get("kind") == "browser" and t["id"] not in before), None),
                  "the chat link's browser tab", 30)
    page = wait(lambda: (lambda s: s if "chat link host=" in s else None)(page_text((opened or {}).get("id"))), "chat link page", 30) or ""
    hops, by_daemon = daemon_hops(mark, "/chat-link")
    judged = ((click.get("result") if isinstance(click.get("result"), dict) else click) or {}).get("judged")
    check("chat", "C5", judged is True and f"chat link host={host_name}" in page and by_daemon and not gets(S["decoy_log"]),
          judged=judged, click=click,
          tab=opened, page=page[:160], hops=hops[-2:], route=route.get("route"), chat_tab=chat_tab,
          snapshot=shot.get("path") or shot.get("error"), engine=chat("engine", pane=pane),
          link_router_opened=rpc("debug.terminal.links", {}).get("opened"), decoy_gets=gets(S["decoy_log"])[:3])


MOVE_REFUSAL = "cannot move to a workspace on another machine"  # RemoteStrings.moveTabAcrossMachines (English)


def host_terminal_here(why):
    """A terminal of the host as a tab in This Mac's workspace (`remote.openTerminalHere` beside This Mac's terminal),
    selected in its pane and shown, as a person who clicked it sees it: New Chat and New Terminal take their computer
    from that tab (RemoteTerminalService.origin(of:home:), remote-spaces-DESIGN.md D3)."""
    ws = S["local_ws"]
    act("space.switch", {"space": "default"})
    act("tab.focus", target={"kind": "tab", "id": S["local_term"]})
    before = {t["id"] for t in tabs(workspaces().get(ws))}
    pane = next((t["pane"] for t in tabs(workspaces().get(ws)) if t["id"] == S["local_term"]), None)
    here = act("remote.openTerminalHere", {"machine": (machine() or {}).get("id"), "direction": "right"},
               target={"kind": "pane", "id": pane}, focus=False)
    # The split shows the reference tab in the source pane first and then in its new pane on the right (design 4.8):
    # the tab counts once it is in a pane other than the source (rs-chatp-diag aimed New Chat at the source pane).
    remote_tab = wait(lambda: next((t for t in tabs(workspaces().get(ws)) if t["id"] not in before
                                    and t.get("kind") == "remote-terminal" and t.get("pane") != pane), None),
                      f"the host's terminal tab in its own pane ({why})", 30) or {}
    if not remote_tab.get("pane"):
        seen = [t for t in tabs(workspaces().get(ws)) if t["id"] not in before]
        raise RuntimeError(f"the host's terminal tab is not in a pane of its own in This Mac's workspace ({why}): "
                           f"{json.dumps(here)[:300]} {json.dumps(seen)[:400]}")
    act("tab.focus", target={"kind": "tab", "id": remote_tab["id"]})
    selected = wait(lambda: (lambda p: p if p and p.get("selected_tab") == remote_tab["id"] else None)(
        next((p for sc in (workspaces().get(ws) or {}).get("screens") or [] for p in sc.get("panes") or []
              if p.get("id") == remote_tab["pane"]), None)), "the host's terminal selected in its pane", 20)
    return here, remote_tab, bool(selected)


def new_chat_beside_host(cid, why):
    """New Chat aimed at the pane whose selected tab is the host's terminal, in This Mac's workspace: the chat's agent
    must run on the host, or the app refuses and names the host (its daemon lacks detached conversations); never a
    chat on this Mac. `debug.remote.origin` reads the pane's tabs, their computers and New Chat's placement."""
    if no_mac_workspace("chat", cid):
        return
    ws = S["local_ws"]
    here, remote_tab, selected = host_terminal_here(why)
    write_harness()
    origin_before = rpc("debug.remote.origin", {"pane": remote_tab["pane"]})
    before = {t["id"] for t in tabs(workspaces().get(ws))}
    opened = act("palette.newAgentChat", {"cwd": REMOTE_DIR, "harness": HARNESS}, target={"kind": "pane", "id": remote_tab["pane"]})
    reason = str(((opened.get("error") or {}).get("data") or {}).get("reason") or (opened.get("error") or {}).get("message") or "")
    made = (opened.get("result") or {}) if isinstance(opened.get("result"), dict) else {}
    chat_tab = wait(lambda: next((t for t in tabs(workspaces().get(ws)) if t["id"] not in before and str(t["id"]).startswith("tab_")
                                  and t.get("kind") not in ("terminal", "pty", "browser", "remote-terminal")), None),
                    "the new chat tab", 10 if reason else 30)
    origin_after = rpc("debug.remote.origin", {"pane": remote_tab["pane"]})
    evidence = dict(here=here, remote_tab=remote_tab, host_tab_selected=selected, origin_before=origin_before,
                    opened=opened, chat_tab=chat_tab, places=(origin_after.get("places") or [])[-3:])
    names_host = any(n and n in reason for n in (opts.host, host_name, (machine() or {}).get("name")))
    if reason and chat_tab is None:
        row = machine() or {}
        if reason.startswith("Update cmux on") and names_host:
            # The host's daemon is the app's pinned release, which lacks detached conversations: the app refuses
            # and names the host, as D3 wants; the chat itself cannot run on this build's host.
            S.setdefault("c6_refusals", {})[cid] = reason
            record("chat", cid, "UNVERIFIED", why="refused and names the host: its daemon is the app's pinned release, "
                   "which lacks this feature", refusal=reason, missing=row.get("missing_features"),
                   host_daemon_version=row.get("daemon_version"), **evidence)
        else:
            check("chat", cid, False, why="refused without naming the host", refusal=reason, **evidence)
        return
    if not chat_tab:
        check("chat", cid, False, why="neither a refusal nor a chat tab", **evidence)
        return
    # A chat tab: the agent must run on the host. Select it so its agent view mounts, and drive that view only.
    S.setdefault("other_chat_tabs", set()).add(chat_tab["id"])
    cpane, shown = chat_pane_of({"result": {"tab": chat_tab["id"]}}, ws, before)
    state = wait(lambda: (lambda r: r if r.get("connection") else None)(chat_state(cpane)), "the chat page", 60) if shown else {}
    if not state:
        check("chat", cid, False, why="the new chat tab shows no agent view", state=chat("chat_state", tab=chat_tab["id"]), **evidence)
        return
    if (state.get("composerInputs") or {}).get("origin") == "local":
        evidence["origin"] = "local"  # the chat's composer says this Mac: the check below fails on the host fields
    if not state.get("sessionId"):
        note(f"{cid} new_chat", reply=chat("new_chat", pane=cpane, harness=HARNESS, cwd=REMOTE_DIR))
    session = trust_then_session(cpane)
    path, word = f"{REMOTE_DIR}/{cid}-edit.txt", f"{cid}-{random.randint(10**5, 10**6)}"
    sent = chat("send_prompt", pane=cpane, text=f"rs-proof: {path} {word} 3 100 {PORT}")
    replies = lambda: "".join(r.get("text") or "" for r in chat_state(cpane).get("transcript") or [] if r.get("kind") == "assistant")  # noqa: E731
    said = wait(lambda: (lambda t: t if "RSPROOF-DONE" in t else None)(replies()), f"{cid}'s turn", 60) or replies()
    fields = dict(re.findall(r"(host|pid|cwd)=(\S+)", said))
    on_host = ssh(f"ps -o pid=,args= -p {fields['pid']}") if fields.get("pid", "").isdigit() else ""
    content = ssh(f"cat {path}")
    if check("chat", cid, fields.get("host") == host_name and "agent.py" in on_host and content == word and not os.path.exists(path),
             sent=sent, said=said[:200], ps_on_host=on_host, host_file=content, session=session, **evidence):
        # Only a chat that ran on the host is C7L's host chat.
        S.setdefault("host_chats_here", []).append({"pane": cpane, "tab": chat_tab["id"], "session": session, "cid": cid})


def host_shells():
    """The host's shells whose parent is a cmux-tui terminal host (`cmux-tui __terminal-host`, its comm is `exe`), by
    pid, for T8: a new terminal there starts one. Shells of this script's own ssh commands have sshd as parent."""
    rows = [line.split(None, 3) for line in ssh("ps -eo pid=,ppid=,comm=,args=").splitlines() if len(line.split(None, 3)) == 4]
    args = {pid: rest for pid, _, _, rest in rows}
    return {pid for pid, ppid, name, _ in rows if name.lstrip("-").split("/")[-1] in ("bash", "zsh", "sh", "fish")
            and "__terminal-host" in args.get(ppid, "")}


def front_window():
    return (rpc("debug.windows").get("recency") or [None])[0]


def pane_origin(pane, tab=None, seconds=20):
    """debug.remote.origin's pane (its tabs, `daemon_local`) as a dict, once it lists `tab` when given; {} when the app
    does not know the pane (it answers a string then, as for a stand-in pane not made yet)."""
    if not pane:
        return {}
    def read():
        got = (rpc("debug.remote.origin", {"pane": pane}) or {}).get("pane")
        return got if isinstance(got, dict) and (tab is None or any(t.get("id") == tab for t in got.get("tabs") or [])) else None
    return wait(read, f"the app's origin of pane {pane}", seconds) or {}


def window_of_workspace(ws):
    """The window that lists `ws` (a topology id; debug.windows lists store keys): its id, the Space it shows and the
    workspace it selects (C8's evidence)."""
    key = (workspaces().get(ws) or {}).get("key")
    return next(({"window": w.get("id"), "space": w.get("space"), "selected": w.get("selected"), "shows_it": w.get("selected") in (ws, key)}
                 for w in rpc("debug.windows").get("windows") or [] if {ws, key} & set(w.get("workspaces") or [])), None)


def bring_to_front(window):
    for _ in range(len(window_ids()) + 1):
        if front_window() == window:
            return True
        act("selectNextWindow")
    return front_window() == window


@owns("C8")
def second_window_chat():
    """C8's setup (rs-int-6/7: with two windows the chat lane drove a chat of this Mac and read "The folder ... no
    longer exists"): a second window, in the Default Space, shows a new chat of this Mac as its focused tab; the run's
    own window comes back to the front. A window an earlier run left is reused; none is closed."""
    first = window_ids()
    main = next((w.get("id") for w in rpc("debug.focus").get("windows") or [] if w.get("is_key")), front_window())
    second = next((w for w in first if w != main), None)
    if not second:
        act("newWindow")
        second = wait(lambda: next(iter(set(window_ids()) - set(first)), None), "the second window", 20)
    if not second or not bring_to_front(second):
        record("chat", "C8", "UNVERIFIED", why="no second window in front", windows=window_ids(), main=main)
        return
    act("space.switch", {"space": "default"}, target={"kind": "window", "id": second})
    # A new workspace of This Mac in that window, so its New Chat is beside a tab of This Mac: the Default Space's
    # workspace also holds C6's host terminal, and New Chat beside that goes to the host (rs-chatp-4 run 1).
    spaces_before = set(workspaces())
    new_ws = act("space.newWorkspace", {"space": "default"})  # the front window's (it takes a room target, not a window)
    made = [c for c in new_ws.get("created") or [] if str(c).startswith("ws_")] or wait(
        lambda: sorted(set(workspaces()) - spaces_before), "a workspace of This Mac in the second window", 30) or []
    # space.newWorkspace acts in `windows.active` (the key window first, not the one in front): in runs 11 and 13 no
    # window's panes held the new workspace, so nothing presented the decoy and its chat had no page ("about:blank").
    # Put it in the second window by name; `placed` and `shown_at_setup` record where it is.
    for ws in made[:1]:
        act("moveWorkspaceToWindow", {"window": second}, target={"kind": "workspace", "id": ws})
    placed = window_of_workspace(made[0]) if made else None
    # New Chat in that workspace's terminal pane (untargeted, run 3 put it in a column beside Home's dock, which no
    # pane of the window showed): the chat of this Mac is the focused tab of a pane of the second window.
    term_pane = next((t.get("pane") for m in made for t in tabs(workspaces().get(m))), None)
    before = {t["id"] for t in all_tabs()}
    opened = act("palette.newAgentChat", {}, target={"kind": "pane", "id": term_pane} if term_pane else None)
    decoy = wait(lambda: next((t for t in all_tabs() if t["id"] not in before and str(t["id"]).startswith("tab_")
                               and t.get("kind") == "conversation"), None), "the second window's chat", 30) or {}
    if decoy.get("id"):
        act("tab.focus", target={"kind": "tab", "id": decoy["id"]})
    # Its state while its window is in front (a window behind another may not draw its selection).
    decoy_state = wait(lambda: (lambda r: r if "error" not in r else None)(chat("chat_state", tab=decoy["id"])),
                       "the second window's chat page", 30) if decoy.get("id") else None
    back = bring_to_front(main)
    S["main_window"] = main
    act("space.switch", {"space": S["space"]}, target={"kind": "window", "id": main})
    act("tab.focus", target={"kind": "tab", "id": S["browser"]})
    S["c8"] = {"windows": window_ids(), "main": main, "second": second, "decoy": decoy.get("id"), "opened": opened,
               "main_in_front": back, "decoy_state": decoy_state, "workspace": (made or [None])[0], "placed": placed,
               "shown_at_setup": window_of_workspace((made or [None])[0]) if made else None}
    note("C8: a second window shows a chat of this Mac", **{k: v for k, v in S["c8"].items() if k != "decoy_state"},
         decoy_origin=((S["c8"]["decoy_state"] or {}).get("composerInputs") or {}).get("origin"))
    if not back:
        # An untargeted New Chat would open in the second window: C8 cannot judge the chat lane.
        record("chat", "C8", "UNVERIFIED", why="the run's own window did not come back to the front", main=main, front=front_window())


@owns("C8")
def second_window_judge():
    c8 = S.get("c8") or {}
    if ("chat", "C8") in results:
        return
    if not c8.get("decoy") or len(c8.get("windows") or []) < 2 or "c1_passed" not in S:
        record("chat", "C8", "UNVERIFIED", why="no second window with a chat of this Mac, or C1 was not judged",
               c1_judged="c1_passed" in S, **c8)
        return
    space_chat = chat_state(S.get("chat_pane")) if S.get("chat_pane") else {}
    # The decoy is read with its window in front, then the run's window comes back for the steps after C8.
    if not bring_to_front(c8["second"]):
        bring_to_front(c8["main"])
        record("chat", "C8", "UNVERIFIED", why="the second window did not come to the front", front=front_window(), **c8)
        return
    decoy = wait(lambda: (lambda r: r if "error" not in r else None)(chat("chat_state", tab=c8["decoy"])),
                 "the second window's chat page", 30) or chat("chat_state", tab=c8["decoy"])
    if not bring_to_front(c8["main"]):
        raise RuntimeError(f"the run's window did not come back to the front after C8 (front {front_window()})")
    decoy_state = decoy.get("result") if isinstance(decoy.get("result"), dict) else decoy
    prompts = [r for r in (decoy_state or {}).get("transcript") or [] if r.get("kind") in ("user", "assistant")]
    origin = (space_chat.get("composerInputs") or {}).get("origin")
    # The decoy by its page (the second window shows its workspace), and as the daemon and the app's resolver see it:
    # a tab of This Mac's daemon with no session (nothing was sent to it).
    decoy_tab = next((t for t in all_tabs() if t["id"] == c8["decoy"]), {})
    where = pane_origin(decoy_tab.get("pane"), c8["decoy"])
    decoy_row = next((t for t in where.get("tabs") or [] if t.get("id") == c8["decoy"]), {})
    inputs = (decoy_state or {}).get("composerInputs") or {}
    page_origin = inputs.get("origin")
    on_this_mac = where.get("daemon_local") is True and decoy_row.get("origin") == "home"
    decoy_window = window_of_workspace(decoy_tab.get("workspace"))
    evidence = dict(space_chat_origin=origin, c1_passed=S.get("c1_passed"), decoy_rows=prompts[:3], decoy_error=decoy.get("error"),
                    decoy_window=decoy_window, setup_window=c8.get("placed"), decoy_tab=decoy_tab, decoy_resolver=decoy_row,
                    decoy_daemon_local=where.get("daemon_local"), decoy_page_origin=page_origin, decoy_page_local=inputs.get("local"),
                    decoy_page_connection=(decoy_state or {}).get("connection"), windows=c8.get("windows"), focus=rpc("debug.focus").get("windows"))
    if prompts or decoy_tab.get("agent_session") or page_origin == "remote":
        # The chat of this Mac got the run's prompt, a session, or a page of the host: wrong, whatever else is known.
        check("chat", "C8", False, why="the second window's chat of this Mac took the run's work or the host", **evidence)
        return
    if (decoy_window or {}).get("window") != c8["second"] or decoy.get("error") or "connection" not in (decoy_state or {}) or not where:
        # Not this check's question: the second window does not show the decoy's workspace, no page answered for it,
        # or the app's resolver does not know its pane.
        record("chat", "C8", "UNVERIFIED", why="the second window shows no page of the decoy chat, or its pane is not known", **evidence)
        return
    # The decoy's own page answers in the second window: it says This Mac (or names no computer yet, a chat with no
    # session), and the daemon and the app's resolver put the tab on This Mac; nothing reached it.
    check("chat", "C8", origin == "remote" and S.get("c1_passed") is True and not prompts and not decoy_tab.get("agent_session")
          and on_this_mac and page_origin != "remote" and inputs.get("local") is not False, **evidence)


@owns("C6")
def mixed_chat_before():
    try:
        new_chat_beside_host("C6", "before the link drop")
    finally:
        # Back where the browser lane left the window (the Space, its browser tab): C1 opens its chat there, and no
        # agent view of C6 keeps the focus (rs-chatp-diag drove C6's chat as C1's).
        act("space.switch", {"space": S["space"]})
        act("tab.focus", target={"kind": "tab", "id": S["browser"]})


@owns("C6b")
def mixed_chat_after():
    """After the link drop and reconnect: a host terminal made now, then New Chat beside it (C6b). It takes its
    computer from that tab; a tab that lost its computer would send it to this Mac."""
    new_chat_beside_host("C6b", "after the link drop")


@owns("T8")
def terminal_beside_host_after():
    """After the link drop and reconnect: a host terminal made now, then New Terminal beside it (T8): a terminal of the
    host, never one of this Mac. The host's shells are counted once the shell of that host terminal exists, so a late
    shell of it never counts as T8's."""
    if no_mac_workspace("terminal", "T8"):
        return
    ws = S["local_ws"]
    shells_start = host_shells()
    here, remote_tab, selected = host_terminal_here("after the link drop, for a new terminal")
    own_shell = wait(lambda: (lambda now: now if now - shells_start else None)(host_shells()), "the host terminal's shell", 30)
    if not own_shell:
        record("terminal", "T8", "UNVERIFIED", why="the host terminal made for T8 started no shell", host_tab=remote_tab)
        return
    origin = rpc("debug.remote.origin", {"pane": remote_tab["pane"]})
    before = {t["id"] for t in tabs(workspaces().get(ws))}
    local_before, shells_before = local_terminals(), host_shells()
    made = act("newSurface", {}, target={"kind": "tab", "id": remote_tab["id"]})
    new_tab = wait(lambda: next((t for t in tabs(workspaces().get(ws)) if t["id"] not in before
                                 and t.get("kind") in ("terminal", "pty", "remote-terminal")), None), "the new terminal tab", 30) or {}
    # terminal.sendText refuses a reference tab ("the tab is not a terminal", rs-chatp-3), so the shell is judged
    # by the reference (its session is the host's) and by a new shell process on the host, none on this Mac.
    row = machine() or {}
    after_origin = rpc("debug.remote.origin", {"pane": new_tab.get("pane")}) if new_tab.get("pane") else {}
    ref = next((t.get("remote") for t in (after_origin.get("pane") or {}).get("tabs") or [] if t.get("id") == new_tab.get("id")), None) or {}
    shells_after = wait(lambda: (lambda now: now if now - shells_before else None)(host_shells()), "a new shell on the host", 30) or host_shells()
    check("terminal", "T8", new_tab.get("kind") == "remote-terminal" and bool(row.get("session_id")) and ref.get("session") == row.get("session_id")
          and bool(shells_after - shells_before) and local_terminals() == local_before,
          host_tab=remote_tab, host_tab_selected=selected, origin=origin, made=made, new_tab=new_tab, reference=ref,
          host_session=row.get("session_id"), new_host_shells=sorted(shells_after - shells_before)[:4],
          new_local_terminals=sorted(set(local_terminals()) - set(local_before)))


def host_terminal_made(cid, why, make, prepare=None):
    """T10, T11: `make(remote_tab)` beside a host terminal of This Mac's workspace must give a terminal tab of the host
    (its reference names the host's session) and a new shell on the host, and no new terminal on this Mac (D3). The
    host terminal's own shell, and `prepare(remote_tab)`'s tabs and shells, are counted before `make`, so they never count
    as the new one."""
    if no_mac_workspace("terminal", cid):
        return
    ws = S["local_ws"]
    shells_start = host_shells()
    _, remote_tab, selected = host_terminal_here(why)
    if not wait(lambda: (lambda now: now if now - shells_start else None)(host_shells()), f"the host terminal's shell ({cid})", 30):
        record("terminal", cid, "UNVERIFIED", why="the host terminal made for this check started no shell", host_tab=remote_tab)
        return
    prepared = {}
    if prepare:
        shells_mid, tabs_mid = host_shells(), {t["id"] for t in tabs(workspaces().get(ws))}
        prepared = prepare(remote_tab)
        prepared["tabs"] = wait(lambda: [t for t in tabs(workspaces().get(ws)) if t["id"] not in tabs_mid], f"{cid}'s prepared tab", 30)
        prepared["shells"] = sorted(wait(lambda: (lambda now: now - shells_mid or None)(host_shells()), f"{cid}'s prepared shell", 30) or [])
    before = {t["id"] for t in tabs(workspaces().get(ws))}
    local_before, shells_before = local_terminals(), host_shells()
    made, extra = make(remote_tab)
    new_tab = wait(lambda: next((t for t in tabs(workspaces().get(ws)) if t["id"] not in before
                                 and t.get("kind") in ("terminal", "pty", "remote-terminal")), None), f"{cid}'s terminal tab", 30) or {}
    row = machine() or {}
    shells_after = wait(lambda: (lambda now: now if now - shells_before else None)(host_shells()), f"a new shell on the host ({cid})", 30) or host_shells()
    # Read once the new pane is made (a split's pane is a stand-in at first) and lists the tab.
    ref = next((t.get("remote") for t in pane_origin(new_tab.get("pane"), new_tab.get("id")).get("tabs") or []
                if t.get("id") == new_tab.get("id")), None) or {}
    typed = extra.pop("typed", None)  # T10: the command must show in the host terminal it made
    if typed and new_tab.get("id"):
        # The text is read from the pane's shown tab (`terminal_text`): show the new one first.
        extra["selected_after_make"] = selected_tab_of(new_tab["id"])
        act("tab.focus", target={"kind": "tab", "id": new_tab["id"]})
    text = wait(lambda: (lambda t: t if typed in t else None)(terminal_text(new_tab.get("id"))), f"{cid}'s typed command", 20) if typed else None
    if typed:
        extra["terminal_text"] = (text or terminal_text(new_tab.get("id")))[-300:]
    check("terminal", cid, new_tab.get("kind") == "remote-terminal" and bool(row.get("session_id")) and ref.get("session") == row.get("session_id")
          and bool(shells_after - shells_before) and local_terminals() == local_before
          and (not typed or (bool(text) and extra.get("selected_after_make") == new_tab.get("id"))),
          host_tab=remote_tab, host_tab_selected=selected, made=made, new_tab=new_tab, reference=ref, host_session=row.get("session_id"),
          new_host_shells=sorted(shells_after - shells_before)[:4], new_local_terminals=sorted(set(local_terminals()) - set(local_before)), prepared=prepared, **extra)


@owns("T9")
def d3_page_pick():
    """D3's three create paths that took This Mac in round 3's review, each beside a host terminal in This Mac's
    workspace: a New Tab page browser pick (T9), a typed `!` command (T10) and a divider's Insert New (T11). T9: the
    New Tab page opens beside the host terminal (its source tab); the Browser kind, a typed address, Return."""
    if no_mac_workspace("terminal", "T9"):
        return
    ws = S["local_ws"]
    shells_start = host_shells()
    _, remote_tab, selected = host_terminal_here("for the New Tab page's browser pick")
    # Its own shell first, so a late one never counts as T10's.
    wait(lambda: (lambda now: now if now - shells_start else None)(host_shells()), "T9's host terminal shell", 30)
    before = {t["id"] for t in all_tabs()}
    opened = act("newTab.page", {}, target={"kind": "pane", "id": remote_tab["pane"]})
    page_tab = wait(lambda: next((t for t in tabs(workspaces().get(ws)) if t["id"] not in before and t.get("pane") == remote_tab["pane"]
                                  and t.get("kind") not in ("terminal", "pty", "browser", "remote-terminal")), None), "the New Tab page", 30) or {}
    field = wait(lambda: (lambda r: r if (r.get("elements") or []) else None)(
        chat("query", tab=page_tab.get("id"), selector=".nt-field, .acpmux-newtab-field")), "the New Tab page's field", 30) if page_tab.get("id") else None
    # A page of the host's server that names the host (`/` with a query is its 404: rs-chatp-5's T9 read "not found").
    url = f"http://localhost:{PORT}/chat-link?d3=page-pick"
    if not field:
        record("terminal", "T9", "UNVERIFIED", why="the New Tab page beside the host terminal showed no field", opened=opened, page_tab=page_tab)
    else:
        # The New Tab screen (`.nt-field`) opens a typed address on Return; the classic page (`.acpmux-newtab-field`)
        # needs its Browser kind first. A click on the field gives it the keys.
        classic = bool(chat("query", tab=page_tab["id"], selector=".acpmux-newtab-field").get("elements"))
        kind = chat("click", tab=page_tab["id"], selector=".acpmux-newtab-switch button:nth-of-type(2)") if classic else None
        chosen = not classic or wait(lambda: next((e for e in chat("query", tab=page_tab["id"], selector=".acpmux-newtab-kind.is-selected").get("elements") or []
                                                   if "Browser" in (e.get("text") or "")), None), "the page's Browser kind selected", 10)
        focus = chat("click", tab=page_tab["id"], selector=".nt-field, .acpmux-newtab-field")
        if not chosen:
            record("terminal", "T9", "UNVERIFIED", why="the click on the page's Browser kind did not select it", kind_click=kind,
                   kinds=chat("query", tab=page_tab["id"], selector=".acpmux-newtab-kind").get("elements"))
            return
        decoy_before, mark = len(gets(S["decoy_log"])), time.time()
        # The page's folder chip: a page beside a host terminal shows the host's folder, never This Mac's (run 10: "fun",
        # with This Mac's Trust card, and the typed address never reached the field).
        page_folder = chat("query", tab=page_tab["id"], selector=".acpmux-trust-fold, [class*='folder']").get("elements")
        browsers = {t["id"] for t in all_tabs() if t.get("kind") == "browser"}
        typed = [rpc("debug.key", {"key": c, "window": S.get("main_window")} if S.get("main_window") else {"key": c}).get("error") for c in [*url, "return"]]
        typed = [e for e in typed if e]
        # The tab that has the typed address, else the first new browser tab (rs-chatp-5 runs 1 and 2 read an about:blank one
        # while the host served the pick); shown before the read, as the person sees it.
        new_browsers = lambda: [t for t in all_tabs() if t.get("kind") == "browser" and t["id"] not in browsers]
        wait(lambda: new_browsers() or None, "T9's browser tab", 30)
        tab = wait(lambda: next((t for t in new_browsers() if "d3=page-pick" in str(t.get("url"))), None), "T9's browser tab at the typed address", 15) \
            or next(iter(new_browsers()), {})
        shown = selected_tab_of(tab.get("id"))  # the person sees the new tab: it is its pane's selected tab
        if tab.get("id"):
            act("tab.focus", target={"kind": "tab", "id": tab["id"]})
        page = wait(lambda: (lambda s: s if "chat link host=" in s or "DECOY" in s else None)(page_text(tab.get("id"))), "T9's page", 30) or ""
        eval_reply = rpc("browser.page.eval", {"tab": tab.get("id"), "script": "JSON.stringify({href: location.href, ready: document.readyState, "
                         "title: document.title, body: document.body ? document.body.innerText.length : null, html: document.documentElement.outerHTML.slice(0, 200)})"}) if tab.get("id") else None
        if f"chat link host={host_name}" not in page:
            eval_reply = {"page_state": eval_reply, "snapshot": rpc("debug.window_snapshot", {"path": os.path.join(opts.out, "t9-page.png")})}
        hops, by_daemon = daemon_hops(mark, "/chat-link?d3=page-pick")
        decoy_new = gets(S["decoy_log"])[decoy_before:]
        where = pane_origin(tab.get("pane"), tab.get("id"))
        made = new_browsers()
        check("terminal", "T9", f"chat link host={host_name}" in page and "DECOY" not in page and by_daemon and not decoy_new and len(made) == 1
              and shown == tab.get("id"), page_folder=(page_folder or [])[:4], selected_before_focus=shown, host_tab=remote_tab, host_tab_selected=selected, page_tab=page_tab, classic_page=classic, kind_click=kind, field_click=focus, key_errors=typed[:3], browser_tab=tab, page=page[:160],
              hops=hops[-2:], decoy_gets=decoy_new[:3], origin=where.get("tabs"), href=eval_reply,
              new_browser_tabs=[{k: t.get(k) for k in ("id", "url", "pane", "workspace")} for t in made][:4],
              field=chat("query", tab=page_tab["id"], selector=".nt-field, .acpmux-newtab-field").get("elements"))


@owns("T10")
def d3_typed_command():
    """T10: New Tab from Text with a `!` command, aimed at the host terminal's pane (its selected tab)."""
    host_terminal_made("T10", "for New Tab from Text", lambda tab: (
        act("newTab.submit", {"text": "!echo rs-proof-t10"}, target={"kind": "pane", "id": tab["pane"]}), {"typed": "rs-proof-t10"}))


@owns("T11")
def d3_divider_insert():
    """T11: a divider whose first side is the host terminal's pane: split that pane down (its own host terminal), focus
    the host terminal again, then Insert New at the divider after it (`divider.insertNew` with no split names it)."""
    ws = S["local_ws"]

    def split_below(tab):
        split = act("splitDown", {}, target={"kind": "pane", "id": tab["pane"]})
        act("tab.focus", target={"kind": "tab", "id": tab["id"]})
        return {"split": split}
    host_terminal_made("T11", "for a divider's Insert New", lambda tab: (
        act("divider.insertNew", {"kind": "terminal"}, target={"kind": "workspace", "id": ws}), {}), prepare=split_below)


@owns("C7", "C7L")
def chat_in_mac_workspace():
    """C7: the Space's chat moved into This Mac's workspace (`tab.moveToWorkspace`) is refused with the person's
    message, never the daemon's error, and the chat stays in the Space on the host (design rules 1 and 2, D8: a chat
    belongs to its computer; a reference move is later work). C7L: the host's chat that is in This Mac's workspace
    (C6's or C6b's): a click on its localhost link opens the host's page, never this Mac's (the decoy on PORT)."""
    if no_mac_workspace("chat", "C7", "C7L"):
        return
    ws = S["local_ws"]
    chat_tab = next((t for w in workspaces().values() for t in tabs(w) if t["id"] == S.get("chat_tab")), None)
    if not chat_tab:
        record("chat", "C7", "UNVERIFIED", why="the Space's chat tab is not in the topology", tab=S.get("chat_tab"))
    else:
        before_move = {t["id"] for t in tabs(workspaces().get(ws))}
        moved = act("tab.moveToWorkspace", {"workspace": ws}, target={"kind": "tab", "id": chat_tab["id"]}, focus=False)
        message = json.dumps(moved.get("error") or {})
        stayed = wait(lambda: any(t["id"] == chat_tab["id"] for t in tabs(workspaces().get(S["ws"]))), "the chat still in the Space", 10)
        arrived = [t for t in tabs(workspaces().get(ws)) if t["id"] not in before_move and t.get("kind") == chat_tab.get("kind")]
        agent_alive = ssh(f"ps -o pid=,args= -p {S['agent_pid']}") if str(S.get("agent_pid", "")).isdigit() else ""
        check("chat", "C7", MOVE_REFUSAL in message and "machine_mismatch" not in message and "new-conversation-tab" not in message
              and bool(stayed) and not arrived, reply=moved, chat_tab=chat_tab, stayed_in_space=bool(stayed), arrived_here=arrived,
              agent_on_host=agent_alive)
    host_chats = [c for c in S.get("host_chats_here") or [] if c.get("session")]
    if not host_chats:
        record("chat", "C7L", "UNVERIFIED", why="no host chat in This Mac's workspace: C6 and C6b made none",
               c6_refusals=S.get("c6_refusals"))
        return
    host_chat = host_chats[-1]
    act("space.switch", {"space": "default"})
    act("tab.focus", target={"kind": "tab", "id": host_chat["tab"]})
    pane = host_chat["pane"]
    before = {t["id"] for t in all_tabs() if t.get("kind") == "browser"}
    decoy_before, mark = len(gets(S["decoy_log"])), time.time()
    click = chat("click", pane=pane, text=S["chat_url"])
    judged = ((click.get("result") if isinstance(click.get("result"), dict) else click) or {}).get("judged")
    opened = wait(lambda: next((t for t in all_tabs() if t.get("kind") == "browser" and t["id"] not in before), None),
                  "the host chat's link tab", 30) or {}
    page = wait(lambda: (lambda s: s if "chat link host=" in s or "DECOY" in s else None)(page_text(opened.get("id"))),
                "the host chat's link page", 30) or ""
    hops, by_daemon = daemon_hops(mark, "/chat-link")
    decoy_new = gets(S["decoy_log"])[decoy_before:]
    check("chat", "C7L", judged is True and f"chat link host={host_name}" in page and "DECOY" not in page and by_daemon
          and not decoy_new, judged=judged, host_chat=host_chat, click=click, tab=opened,
          tab_workspace=described([opened.get("workspace")]), page=page[:160], hops=hops[-2:], decoy_gets=decoy_new[:3])


def new_workspaces(before, remote_before):
    """The workspaces made since `before`: (on the host, on this Mac), each described."""
    remote, now = remote_workspace_ids(), workspaces()
    made = set(now) - before
    # On this Mac: no machine (a row of another host session is neither this run's host nor this Mac).
    return described(sorted(made & remote - remote_before)), described(sorted(w for w in made - remote if not now[w].get("machine")))


def in_background(call):
    """`call` on a thread (an action that waits for the link), so the carrier's times are measured meanwhile."""
    box = {}
    thread = threading.Thread(target=lambda: box.update(reply=call()), daemon=True)
    thread.start()
    return thread, box


@owns("R4", "R10")
def carrier_repeats():
    """R4 (Cmd-N right after a carrier loss), then three more carrier losses for T5's times."""
    act("space.switch", {"space": S["space"]})
    act("tab.focus", target={"kind": "tab", "id": S["term"]})
    probe_back(time.time(), 60)
    before, remote_before = set(workspaces()), remote_workspace_ids()
    box = {}
    sample, _ = drop_carrier("R4", after=lambda: box.update(job=in_background(lambda: act("newTab", {"focus": True}))))
    thread, reply = box["job"]
    thread.join(60)
    time.sleep(5)  # sleep-ok: an observation window after the link is back; the check counts what it made
    on_host, here = new_workspaces(before, remote_before)
    check("reconnect", "R4", len(on_host) == 1 and not here, reply=reply.get("reply"), carrier=sample,
          new_on_host=on_host, new_on_this_mac=here)
    for index in range(3):
        drop_carrier(f"T5-repeat-{index + 1}")
        alive = ssh(f"ps -o pid=,comm= -p {S['shell_pid']}")
        if not alive or alive.startswith("ERROR"):
            record("terminal", "T5", "FAIL", why=f"the host shell is gone after repeat {index + 1}", ps=alive)
    cut_loop()


def cut_loop(rounds=8):
    """R10: carrier losses in a loop, in the Space that shows the host's workspaces. Even rounds are a plain loss (no
    act: no new workspace anywhere); odd rounds press Cmd-N at once (exactly one new workspace, on the host). Each round
    counts after the link is back and an observation window, and one count spans the whole loop (an extra that lands
    between rounds); any extra fails the check, with the round named. A round whose link did not come back: UNVERIFIED."""
    rounds_seen, bad, unreached = [], [], []
    probe_back(time.time(), 60)
    loop_before, loop_remote_before = set(workspaces()), remote_workspace_ids()
    for index in range(rounds):
        probe_back(time.time(), 60)
        before, remote_before = set(workspaces()), remote_workspace_ids()
        box = {}
        press = index % 2 == 1
        sample, _ = drop_carrier(f"R10-{index + 1}", after=(lambda: box.update(job=in_background(lambda: act("newTab", {"focus": True}))))
                                 if press else None)
        if press:
            box["job"][0].join(60)
        time.sleep(5)  # sleep-ok: an observation window after the link is back; the count is what the loss made
        on_host, here = new_workspaces(before, remote_before)
        seen = {"round": index + 1, "cmd_n": press, "new_on_host": on_host, "new_on_this_mac": here, "back": sample.get("back")}
        rounds_seen.append(seen)
        if sample.get("back") is None or sample.get("connected") is None:
            unreached.append(index + 1)
        if len(on_host) != (1 if press else 0) or here:
            bad.append(index + 1)
    probe_back(time.time(), 60)
    time.sleep(5)  # sleep-ok: an observation window after the last round; the whole loop's count follows
    loop_on_host, loop_here = new_workspaces(loop_before, loop_remote_before)
    presses = rounds // 2
    evidence = dict(bad_rounds=bad, unreached_rounds=unreached, rounds=rounds_seen, loop_new_on_host=len(loop_on_host),
                    loop_new_on_this_mac=loop_here, loop_expected=presses)
    if unreached and not bad:
        record("reconnect", "R10", "UNVERIFIED", why="the link did not come back in a round", **evidence)
    else:
        check("reconnect", "R10", not bad and len(loop_on_host) == presses and not loop_here, **evidence)


@owns("R5", "R11", "R12")
def empty_space():
    """A second Space bound to the host that shows no workspace (it does not follow the host's session): a carrier
    loss, then entering it and Cmd-N at once. Every new workspace counts (two is the suspected double)."""
    session = (machine() or {}).get("session_id")
    name = f"rs-proof-empty {opts.tag} {RUN}"
    # The daemon's room create makes no workspace (space.new makes a provisional one on this Mac, and closing a
    # Space's last workspace removed the Space in run 15).
    made = cli(["room", "create", "--name", name])
    space = S["empty_space"] = wait(lambda: find_space(name), "the empty space", 20)
    bound = cli(["room", space, "update", "--default-session", session]) if space else (None, "", "")
    note("an empty Space bound to the host (no follow, no workspace)", space=space, create=made[:2], bound=bound[:2])
    if not space:
        record("reconnect", "R5", "UNVERIFIED", why="the bundled CLI made no Space", create=made)
        return
    probe_back(time.time(), 60)
    before, remote_before = set(workspaces()), remote_workspace_ids()
    box = {}
    this_mac_keys = {(w or {}).get("key") for w in workspaces().values() if not (w or {}).get("machine")}

    def enter_and_cmd_n():
        # Entering an empty Space makes its first workspace by itself (T2's rule); counted apart from Cmd-N's.
        box["log_from"] = len(app_log_lines())  # R11 judges only what follows the switch
        switched = act("space.switch", {"space": space})
        box["windows"] = [w.get("id") for w in rpc("debug.windows").get("windows") or [] if w.get("space") == space]
        box["draws"] = drawn_samples(space, 2.0)  # the observation window, so the count after the switch is apart from Cmd-N's
        after_switch = sorted(set(workspaces()) - before)
        return {"switch": switched, "after_switch": after_switch, "newTab": act("newTab", {"focus": True})}
    sample, _ = drop_carrier("R5", after=lambda: box.update(job=in_background(enter_and_cmd_n)))
    thread, reply = box["job"]
    thread.join(60)
    time.sleep(5)  # sleep-ok: an observation window after the link is back; the check counts what it made
    on_host, here = new_workspaces(before, remote_before)
    got = reply.get("reply") or {}
    by_switch = set(got.get("after_switch") or [])
    by_cmd_n = [w for w in on_host if w not in by_switch]
    check("reconnect", "R5", len(by_cmd_n) == 1 and not here and len(by_switch) <= 1, count=len(on_host) + len(here),
          made_by_entering_the_space=sorted(by_switch), made_after_cmd_n=by_cmd_n, new_on_host=on_host,
          new_on_this_mac=here, replies={k: v for k, v in got.items() if k != "after_switch"}, carrier=sample)
    # R11: while the window waits in the empty Space, its shown workspace never falls back to a member of another Space
    # (the window's first workspace, This Mac's CLI workspace in the Default Space). The app's log names each change
    # of a window's shown workspace and who made it (WindowState: "notification reveal ... via <who>").
    this_mac_keys |= {(w or {}).get("key") for w in workspaces().values() if not (w or {}).get("machine")}
    windows = box.get("windows") or []
    fallbacks = [line for line in app_log_lines()[box.get("log_from", 0):] if "via showWorkspace-fallback" in line
                 and any(f"window {w} " in line for w in windows) and line.split(" -> ")[-1].split(" ")[0] in this_mac_keys]
    if not windows:
        record("reconnect", "R11", "UNVERIFIED", why="no window showed the empty Space after the switch")
    else:
        check("reconnect", "R11", not fallbacks, windows=windows, this_mac_fallbacks=fallbacks[:6], count=len(fallbacks))
    # The empty Space shows only what was made in it during the lane (its first workspace, Cmd-N's), all on the host.
    now = workspaces()
    # A wait the samples missed (the host answered first) still shows in the log: the selection cleared on entry.
    waits = [l for l in app_log_lines()[box.get("log_from", 0):] if "via space-wait" in l and any(f"window {w} " in l for w in windows)]
    judge_draws("R12", box.get("draws") or [], wait_lines=waits, space_keys={(now.get(w) or {}).get("key") for w in set(now) - before if (now.get(w) or {}).get("machine")})
    act("space.switch", {"space": S["space"]})


@owns("R6")
def empty_space_at_once():
    """R5 with no pause: Cmd-N right after the switch returns, while the Space's own first workspace may still be on
    its way (its create held by the link drop). With none listed at the press the person saw no workspace, so one
    workspace in all is right; with one listed, Cmd-N makes exactly one more."""
    enter_empty_space_then("R6", "rs-proof-empty2", lambda space: {"newTab": act("newTab", {"focus": True})}, shown_before=shown_before_press)


@owns("R7")
def empty_space_cli_at_once():
    """R6 with one `space.newWorkspace` from the bundled CLI in place of Cmd-N: New Workspace in Space takes the same
    path, so the same count holds against what was listed at the call."""
    enter_empty_space_then("R7", "rs-proof-empty3", lambda space: {"cli": cli(["action", "run", "space.newWorkspace", "--space", space, "--wait"])},
                           shown_before=shown_before_press)


def press_made(got):
    """The workspace ids the press's own reply names as created (the CLI's text, or the action's `created`)."""
    text = (got.get("cli") or [0, ""])[1].split("idempotency_key")[0] + json.dumps((got.get("newTab") or {}).get("created") or [])
    return set(re.findall(r"ws_[0-9a-f]{32}", text))


def host_keys():
    """The store keys of the host's workspaces (the ones a host Space shows)."""
    return {(w or {}).get("key") for wid, w in workspaces().items() if wid in remote_workspace_ids()}


def drawn_samples(space, seconds, windows=None, until=None, tail=3.0):
    """Polls, for `seconds`, what each window in `space` (or each of `windows`, in any Space) selects and draws:
    debug.windows' `space`, `selected` and `drawn` (the workspace on screen; absent before rs-int-12), debug.daemon's
    `shows` (content or the waiting view) and the host's link. `until(samples)`: once true, `tail` seconds more (a
    late change after the condition still shows), never past `seconds`."""
    samples, end, settled = [], time.time() + seconds, False
    while True:
        if until and not settled and samples and until(samples):
            settled, end = True, min(end, time.time() + tail)
        shows = {w.get("id"): w.get("shows") for w in rpc("debug.daemon").get("windows") or []}
        link = str((machine() or {}).get("link")).lower()
        for w in rpc("debug.windows").get("windows") or []:
            if (w.get("id") in windows) if windows is not None else w.get("space") == space:
                samples.append({"t": round(time.time(), 2), "window": w.get("id"), "space": w.get("space"), "selected": w.get("selected"),
                                "drawn": w.get("drawn", "absent"), "shows": shows.get(w.get("id")), "link": link})
        if time.time() >= end:
            return samples
        time.sleep(0.2)  # sleep-ok: the poll interval of an observation window


def judge_draws(cid, samples, space_keys, wait_lines=()):
    """FAIL when a window in the Space draws a workspace the Space does not show: `drawn` outside `space_keys`, or (a
    build without `drawn`) content on screen while the window selects nothing of the Space."""
    if not samples:
        return record("reconnect", cid, "UNVERIFIED", why="no window showed the Space while it was sampled")
    bad = [x for x in samples if (x["drawn"] not in ("absent", None) and x["drawn"] not in space_keys)
           or (x["drawn"] == "absent" and x["shows"] == "content" and x["selected"] not in space_keys)]
    if not bad and not wait_lines and not any(x["selected"] not in space_keys for x in samples):
        return record("reconnect", cid, "UNVERIFIED", why="the Space showed its first workspace before the first sample: no wait seen",
                      samples=len(samples), first=samples[:3])
    check("reconnect", cid, not bad, other_space_drawn=bad[:6], bad=len(bad), samples=len(samples), wait_lines=list(wait_lines)[:3],
          waiting=sum(1 for x in samples if x["shows"] == "connecting"), first=samples[:3], last=samples[-3:])


def app_log_lines(name=None):
    """The lines of the running app's log (`name`, default: the log of the last launch, app.log until a relaunch)."""
    try:
        return open(os.path.join(opts.out, name or S.get("app_log", "app.log")), errors="replace").read().splitlines()
    except OSError:
        return []


def shown_before_press(on_host, got):
    """Whether the window showed the Space's first workspace before the press reached the app: the list read at the
    switch can be older than the press (the CLI starts as a process; an action waits for the app's turn). The app's log
    orders the window's reveals: another new workspace revealed before the press's own workspace's claim was shown at
    its press. Only a `via claim` line places the press's own workspace: reveal lines are written on arrival, so a
    `via reconcile-repair` line can follow a real double create held by the link drop (rs-int-15 had no claim line:
    None, the strict count)."""
    made = press_made(got)
    keys = {wid: (w or {}).get("key") for wid, w in on_host.items()}
    own = next((keys[w] for w in made if keys.get(w)), None)
    others = {k for w, k in keys.items() if k and w not in made}
    try:
        lines = open(os.path.join(opts.out, "app.log"), errors="replace").read().splitlines()
    except OSError:
        return None
    claim = next((i for i, l in enumerate(lines) if own and f"-> {own} via claim" in l), None)
    return None if claim is None else any(f"-> {k} " in l for l in lines[:claim] for k in others)


@owns("R8")
def empty_space_close_then_new():
    """R6 with Cmd-W at once between entering and Cmd-N: the close is the person's act on the Space's first workspace
    (on its way, or listed), so at the end exactly one workspace stays: the Cmd-N's own (none: it took the closed one)."""
    enter_empty_space_then("R8", "rs-proof-empty4", lambda space: {
        "close": act("closeWorkspace", {"confirm": True}), "newTab": act("newTab", {"focus": True})}, exactly=1)


def window_ids():
    return [w.get("id") for w in rpc("debug.focus").get("windows") or []]


@owns("R9")
def two_windows_one_waits():
    """Window W enters an empty Space while the host's link is down (its wait for the host), and the bundled CLI's
    `space.newWorkspace` for that Space runs while a second window W2, in the Default Space, is the active one (made so
    with selectNextWindow, read from debug.windows' recency). Once the host is back W gets its first workspace and W2
    its own: two in all, none on this Mac. UNVERIFIED when W2 never became the active window."""
    session = (machine() or {}).get("session_id")
    name = f"rs-proof-empty5 {opts.tag} {RUN}"
    made = cli(["room", "create", "--name", name])
    space = wait(lambda: find_space(name), "the R9 empty space", 20)
    bound = cli(["room", space, "update", "--default-session", session]) if space else (None, "", "")
    first = window_ids()
    if not space or not first:
        record("reconnect", "R9", "UNVERIFIED", why="no Space or no window", create=made, windows=first)
        return
    focus = rpc("debug.focus").get("windows") or []
    key = next((w.get("id") for w in focus if w.get("is_key")), first[0])  # the run's own window
    # Both windows in the main Space instance, which has the Default Space and the CLI's new Space: a window of another
    # instance (an earlier run's New Window) does not enter it (rs-int-18 run 2: the waiting window never waited).
    def in_main(window):
        act("space.switch", {"space": "default"}, target={"kind": "window", "id": window})
        return wait(lambda: (next((x for x in rpc("debug.windows").get("windows") or [] if x.get("id") == window), {})
                             .get("space") == "default") or None, "a window of the main instance", 5)
    main = [w for w in [key] + [w for w in first if w != key] if in_main(w)][:2]
    waiting = main[0] if main else key
    second = main[1] if len(main) > 1 else None  # a second window an earlier run opened: reused
    if not second:
        act("space.newWindow", {"space": "default"})  # a window of the main instance (a plain New Window starts its own)
        second = wait(lambda: next(iter(set(window_ids()) - set(first)), None), "the second window", 20)
    if not second:
        record("reconnect", "R9", "UNVERIFIED", why="newWindow opened no window", windows=window_ids())
        return
    act("space.switch", {"space": "default"}, target={"kind": "window", "id": second})
    front = lambda: ((rpc("debug.windows").get("recency") or [None])[0])
    for _ in range(len(window_ids()) + 1):
        if front() == second:
            break
        act("selectNextWindow")
    if front() != second:
        record("reconnect", "R9", "UNVERIFIED", why="the second window never became the active one", recency=rpc("debug.windows").get("recency"))
        return
    probe_back(time.time(), 60)
    before, remote_before = set(workspaces()), remote_workspace_ids()
    def enter_then_cli():
        in_front = front()
        switched = act("space.switch", {"space": space}, target={"kind": "window", "id": waiting})
        listed = sorted(set(workspaces()) - before)
        # No --wait: the CLI answers once the app took the act, which then waits for the host (held away by the rig).
        ran = cli(["action", "run", "space.newWorkspace", "--space", space])
        return {"front": in_front, "switch": switched, "listed_at_switch": listed, "cli": ran, "live_at_press": bool(linked())}
    sample, got = held_link("R9", enter_then_cli)
    time.sleep(5)  # sleep-ok: an observation window after the link is back; the check counts what it made
    on_host, here = new_workspaces(before, remote_before)
    got = got or {}
    shows = {w.get("id"): w.get("workspace") for w in rpc("debug.focus").get("windows") or []}
    evidence = dict(count=len(on_host) + len(here), new_on_host=on_host, new_on_this_mac=here, windows={"waiting": waiting, "second": second},
                    shown=shows, replies=got, bound=bound[:1], carrier=sample)
    shown_here = shows.get(waiting) in set(on_host) | {w.get("key") for w in on_host.values()}  # the waiting window shows one of them
    if not sample.get("held") or not sample.get("down") or not got:
        record("reconnect", "R9", "UNVERIFIED", why="the rig did not hold the link down (no next ssh caught, or the link never read down)", **evidence)
    elif got.get("front") != second or got.get("live_at_press") or got.get("listed_at_switch"):
        record("reconnect", "R9", "UNVERIFIED", why="the second window was not the active one, or the link read live at the press, "
               "or a workspace listed at the switch: the race was not reached", **evidence)
    else:
        check("reconnect", "R9", len(on_host) == 2 and not here and shown_here, **evidence)
    act("space.switch", {"space": "default"}, target={"kind": "window", "id": second})  # kept for the next run (closeWindow closes the active one)
    act("space.switch", {"space": S["space"]}, target={"kind": "window", "id": waiting})


def enter_empty_space_then(check_id, prefix, press, exactly=None, shown_before=None):
    """A new empty Space bound to the host, entered with its link's ssh ended by pid, and `press(space)` at once.
    `exactly`: the count at the end, whatever was listed at the press. `shown_before(on_host, replies)`: whether the
    window showed a workspace of the Space when the press reached the app (a later read than the list at the switch)."""
    session = (machine() or {}).get("session_id")
    name = f"{prefix} {opts.tag} {RUN}"
    made = cli(["room", "create", "--name", name])
    space = wait(lambda: find_space(name), "the second empty space", 20)
    bound = cli(["room", space, "update", "--default-session", session]) if space else (None, "", "")
    if not space:
        record("reconnect", check_id, "UNVERIFIED", why="the bundled CLI made no Space", create=made)
        return
    probe_back(time.time(), 60)
    before, remote_before = set(workspaces()), remote_workspace_ids()
    box = {}

    def enter_then_cmd_n():
        marks = {"t_switch": round(time.time(), 2), "log_line_at_switch": len(app_log_lines())}
        switched = act("space.switch", {"space": space})
        listed = sorted(set(workspaces()) - before)
        marks.update(t_press=round(time.time(), 2), log_line_at_press=len(app_log_lines()))
        pressed = press(space)
        marks.update(t_press_answered=round(time.time(), 2), log_line_at_answer=len(app_log_lines()))
        return {"switch": switched, "listed_at_press": listed, "marks": marks, **pressed}
    sample, _ = drop_carrier(check_id, after=lambda: box.update(job=in_background(enter_then_cmd_n)))
    thread, reply = box["job"]
    thread.join(60)
    time.sleep(5)  # sleep-ok: an observation window after the link is back; the check counts what it made
    on_host, here = new_workspaces(before, remote_before)
    got = reply.get("reply") or {}
    listed = set(got.get("listed_at_press") or [])
    shown = shown_before(on_host, got) if shown_before else None
    if shown and not listed:  # the first workspace showed before the press reached the app: it counts as listed
        listed = set(on_host) - press_made(got)
    # None listed at the press: the person saw no workspace, so one in all. One listed: the press makes exactly one more.
    counted = len(on_host) == exactly if exactly is not None else len(listed) <= 1 and len(set(on_host) - listed) == 1
    check("reconnect", check_id, counted and not here, count=len(on_host) + len(here),
          made_after_press=sorted(set(on_host) - listed), new_on_host=on_host,
          new_on_this_mac=here, listed_at_press=got.get("listed_at_press"), shown_before_press=shown, bound=bound[:1],
          replies={k: v for k, v in got.items() if k != "listed_at_press"}, carrier=sample, trail=workspace_trail(on_host, got))
    act("space.switch", {"space": S["space"]})


def workspace_trail(on_host, got):
    """R6-R8's evidence for a double create (rs-int-15's R7 made two with no claim line): each new host workspace's id,
    key and whether the press's reply names it, the app log's lines that name it, and the claim lines from the switch
    on, each with its line number. The log has no clock: `marks` give the time and the log's line count at the switch,
    at the press and at the press's answer, which place each line."""
    lines, made = app_log_lines(), press_made(got)
    start = (got.get("marks") or {}).get("log_line_at_switch", 0)
    trail = {"marks": got.get("marks"), "log": S.get("app_log", "app.log"), "workspaces": {}}
    for wid, w in on_host.items():
        names = [n for n in (wid, (w or {}).get("key")) if n]
        trail["workspaces"][wid] = {"key": (w or {}).get("key"), "made_by_press": wid in made,
                                    "lines": [(i, l[:240]) for i, l in enumerate(lines) if any(n in l for n in names)][:10]}
    trail["claims"] = [(i, l[:240]) for i, l in enumerate(lines[start:], start) if "claim" in l][:16]
    return trail


def t5_summary():
    backs = [x["back"] for x in S.get("t5") or [] if x.get("back") is not None]
    leaves = [x["connected"] for x in S.get("t5") or [] if x.get("connected") is not None]
    stats = lambda v: {"n": len(v), "min": min(v), "median": statistics.median(v), "max": max(v)} if v else {"n": 0}  # noqa: E731
    note("T5 timing over every carrier loss (seconds from the kill)", terminal_answers=stats(backs),
         remote_machines_connected=stats(leaves), losses=len(S.get("t5") or []),
         samples=S.get("t5"))


@owns("T6", "T7", "B10", "R1", "R2", "R3")
def offline():
    row = machine() or {}
    act("remote.disconnect", target={"kind": "machine", "id": row.get("id")})
    link_event("disconnect")
    gone = wait(lambda: not linked(), "offline", 30)
    note("remote.disconnect takes the host offline", ok=bool(gone), machine=machine())
    if S.get("browser"):  # the browser lane ran (not with --lanes reconnect)
        rpc("browser.page.reload", {"tab": S["browser"]})
        page = wait(lambda: (lambda s: s if s and "cmux proxy demo" not in s else None)(page_text(S["browser"])), "offline page", 20) \
            or page_text(S["browser"])
        check("browser", "B10", "DECOY-ON-THE-GUI-MAC" not in page and not gets(S["decoy_log"])
              and any(n and n in page for n in (host_name, opts.host, row.get("name"))), page=page[:400], link=(machine() or {}).get("link"))
    local_before, all_before = local_terminals(), set(workspaces())
    S["offline_before"] = (set(workspaces()), remote_workspace_ids())  # R3 counts what the refused acts made later
    # Cmd-N in the run's window, in the host's Space (rs-int-17 run 4: a window an earlier run left was in front, in a
    # Space of This Mac, and its Cmd-N rightly made a workspace of This Mac there).
    main = S.get("main_window") or (rpc("debug.windows").get("recency") or [None])[0]
    if main:
        bring_to_front(main)
        act("space.switch", {"space": S["space"]}, target={"kind": "window", "id": main})
        wait(lambda: any(w.get("id") == main and w.get("space") == S["space"] for w in rpc("debug.windows").get("windows") or []), "the run's window in the host's Space", 20)
    refused = act("newTab", {"focus": True})
    time.sleep(3)  # sleep-ok: an observation window; the check after it asserts that nothing started
    started = sorted(set(workspaces()) - all_before - remote_workspace_ids())
    check("terminal", "T6", "not connected" in json.dumps(refused).lower() and not started and local_terminals() == local_before,
          reply=refused, new_local_workspaces=described(started), link_after=(machine() or {}).get("link"))
    row_after = machine() or {}
    check("reconnect", "R2", NOT_CONNECTED in json.dumps(refused) and not linked() and not started,
          reply=refused, link=row_after.get("link"), status=row_after.get("status"), detail=row_after.get("detail"))
    if linked():
        note("the refused Cmd-N reconnected the host the person disconnected (daemonOrWait starts the wait)", machine=machine())
        act("remote.disconnect", target={"kind": "machine", "id": row.get("id")})
        link_event("disconnect")
        wait(lambda: not linked(), "offline again", 30)
    all_before = set(workspaces())
    code, out, err = cli(["action", "run", "space.newWorkspace", "--space", S["space"], "--wait"])
    if code != 0 and NOT_CONNECTED not in out + err and "socket" in (out + err).lower():
        code, out, err = cli(["--app-socket", SOCKET, "action", "run", "space.newWorkspace", "--space", S["space"], "--wait"])
    time.sleep(3)  # sleep-ok: an observation window; the check after it asserts that nothing started
    started = sorted(set(workspaces()) - all_before)
    row_after = machine() or {}
    check("reconnect", "R1", NOT_CONNECTED in out + err and not linked() and not started, exit=code, stdout=out[-400:],
          stderr=err[-400:], new_workspaces=described(started), link=row_after.get("link"), status=row_after.get("status"))
    if linked():
        note("the CLI's space.newWorkspace reconnected the host the person disconnected", machine=machine())
        act("remote.disconnect", target={"kind": "machine", "id": row.get("id")})
        link_event("disconnect")
        wait(lambda: not linked(), "offline again", 30)
    all_before = set(workspaces())
    in_space = act("space.newWorkspace", {"space": S["space"]})
    time.sleep(3)  # sleep-ok: an observation window; the check after it asserts that nothing started
    started = sorted(set(workspaces()) - all_before - remote_workspace_ids())
    check("terminal", "T7", "not connected" in json.dumps(in_space).lower() and not started and local_terminals() == local_before,
          reply=in_space, new_local_workspaces=described(started), link=(machine() or {}).get("link"))
    stop(procs.get("decoy"))
    hits = gets(S["decoy_log"]) if S.get("decoy_log") else []
    if hits:
        record("browser", "B10", "FAIL", decoy_gets=hits[:5])
    # R3: a person connects again (Connect, as remote.connect), then a carrier loss reconnects by itself.
    act("remote.connect", {"destination": opts.host, "session": HOST_SESSION})
    again = probe_back(time.time(), 120)
    if again is None:
        record("reconnect", "R3", "UNVERIFIED", why="the host terminal did not answer after remote.connect", machine=machine())
        return
    sample, _ = drop_carrier("R3")
    time.sleep(5)  # sleep-ok: an observation window after the link is back; the count is what the refused acts and the loss made
    on_host, here = new_workspaces(*S["offline_before"])
    check("reconnect", "R3", sample.get("back") is not None and sample["back"] <= 15 and sample.get("connected") is not None
          and not on_host and not here, carrier=sample, new_on_host=on_host, new_on_this_mac=here,
          note="back: the host terminal answers; connected: remote.machines reads the link connected; nothing the refused "
               "acts of R1, R2, T6 and T7 asked for lands later, and the loss makes nothing")


@owns("R17")
def live_link_state():
    """R17 (round 21): a Connect over the live link (`remote.connect`) and, with --r17-install only, an install over it
    (`remote.install`: the app refuses the build the host already runs, or installs it and hands the daemon over) left the link machine at
    `connecting` while the same link client keeps running; rs-int-19 run 3 read "connecting" for 12 minutes while
    terminals worked. After each, remote.machines must read the link connected within 20 s. The link's states are
    sampled every 0.25 s from the act to the end of the bound."""
    act("space.switch", {"space": S["space"]})
    if not wait(linked, "the host connected before R17", 120):
        return record("reconnect", "R17", "UNVERIFIED", why="the host is not connected", machine=machine())
    row = machine() or {}
    rounds = []
    steps = [("connect", "remote.connect", {"destination": opts.host, "session": HOST_SESSION}, None)]
    if opts.r17_install:  # off by default: an install reinstalls the shared test host's build
        steps.append(("install", "remote.install", {"confirm": True}, {"kind": "machine", "id": row.get("id")}))
    for label, action, args, target in steps:
        seen, done = [], threading.Event()

        def sample(seen=seen, done=done):
            while not done.is_set():
                seen.append(link_state()[:2])
                time.sleep(0.25)  # sleep-ok: the sampling interval of the link's state, not a synchronization

        sampler = threading.Thread(target=sample, daemon=True)
        sampler.start()
        started = time.time()
        reply = act(action, args, target=target)
        acted = time.time()
        back = wait(linked, f"R17 {label}: the link reads connected", 20)
        done.set()
        sampler.join(2)
        states = [s[0] for s in seen]
        rounds.append({"step": label, "reply": json.dumps(reply)[:300], "act_s": round(acted - started, 2),
                       "connected_s": round(time.time() - acted, 2) if back else None,
                       "states": sorted(set(states)), "installing": any("install" in s[1].lower() for s in seen if s[1]),
                       "last": seen[-1] if seen else None})
    check("reconnect", "R17", all(r["connected_s"] is not None for r in rounds), rounds=rounds,
          note="connected_s: from the end of the act until remote.machines reads the link connected (bound 20 s)")


def room_ids():
    """The ids of every Space the app's daemon has (`cmux room list --json`); None when the CLI could not list them."""
    code, out, _ = cli(["room", "list", "--json"])
    try:
        rows = json.loads(out) if code == 0 else None
    except ValueError:
        rows = None
    if rows is None:
        return None
    rows = (rows.get("rooms") or rows.get("profiles") or []) if isinstance(rows, dict) else rows
    return {r.get("id") for r in rows if isinstance(r, dict)}


def this_mac_keys():
    """The store keys of This Mac's workspaces (a workspace of This Mac names no machine)."""
    return {(w or {}).get("key") for w in workspaces().values() if not (w or {}).get("machine")}


def relaunch(log_name, windows, between=None):
    """R13's, R14's and R16's relaunch: the app quits keeping its sessions, `between()` runs while it is down (its
    daemon keeps running), and the app launches again (logging to `log_name`), and the socket answers. None then
    (after a wait for `windows`, whose ids survive a relaunch: the socket answers before the windows are restored),
    else why not."""
    global app
    rpc("action.run", {"action": "quitKeepSessions"})
    try:
        app.wait(timeout=60)
    except subprocess.TimeoutExpired:
        return "the app did not quit in 60 s"
    APP_PIDS.append(app.pid)
    link_event("app quit", pid=app.pid)
    if between:
        between()
    app = launch_app(log_name)
    APP_PIDS.append(app.pid)
    link_event("app launched", pid=app.pid)
    S["app_log"] = log_name
    if not wait(lambda: os.path.exists(SOCKET) and "error" not in rpc("debug.focus"), "app socket after the relaunch", 180):
        return "no socket after the relaunch"
    wait(lambda: any(w.get("id") in windows for w in rpc("debug.windows").get("windows") or []), "the windows restored", 90)
    return None


def launch_reveals(log_name, windows, keys_here):
    """Every change of `windows`' shown workspace since the launch (`notification reveal ... window <id> ... -> <key>
    via <who>`), from the first, before any sample; and those that name a workspace of This Mac."""
    reveals = [l for l in app_log_lines(log_name) if "notification reveal" in l and any(f"window {w} " in l for w in windows)]
    return reveals, [l for l in reveals if l.split(" -> ")[-1].split(" ")[0] in keys_here]


def left_or_this_mac(samples, keys_here, space_keys):
    """The samples where a window is not in the host's Space, selects or draws a workspace of This Mac, or (a build
    without `drawn`) shows content while it selects nothing of the host's Space."""
    return [x for x in samples if x["space"] != S["space"] or x["selected"] in keys_here
            or (x["drawn"] not in ("absent", None) and x["drawn"] in keys_here)
            or (x["drawn"] == "absent" and x["shows"] == "content" and x["selected"] not in space_keys)]


@owns("R13")
def relaunch_offline():
    """The reviewer's case: the window is in the host's Space, the host is disconnected, the app quits keeping its
    sessions and launches again. Until the host is back, the window draws the waiting view or a host workspace,
    never one of This Mac. Ends with the host disconnected (the run quits next)."""
    act("space.switch", {"space": S["space"]})
    wait(lambda: any(w.get("space") == S["space"] and w.get("selected") for w in rpc("debug.windows").get("windows") or []),
         "the window shows the host's Space", 30)
    keys_here, space_keys = this_mac_keys(), host_keys()
    windows = [w.get("id") for w in rpc("debug.windows").get("windows") or [] if w.get("space") == S["space"]]
    row = machine() or {}
    act("remote.disconnect", target={"kind": "machine", "id": row.get("id")})
    link_event("disconnect")
    if not wait(lambda: not linked(), "offline before the quit", 30):
        return record("reconnect", "R13", "UNVERIFIED", why="the host stayed connected after remote.disconnect")
    # rs-int-14 and -15: the host connected again after the relaunch. Its saved connect flag says why (the app's own
    # flag before the quit, and the one the relaunched app restored).
    at_quit = {k: (machine() or {}).get(k) for k in ("connect_at_launch", "link", "status")}
    why = relaunch("app-relaunch.log", windows)
    note("R13: the host's connect at launch around the relaunch", at_quit=at_quit,
         after_relaunch={k: (machine() or {}).get(k) for k in ("connect_at_launch", "link", "status")})
    if why:
        return record("reconnect", "R13", "UNVERIFIED", why=why)
    # The same windows, in any Space: one that leaves the host's Space fails too.
    samples = drawn_samples(S["space"], 12.0, windows=windows)
    reveals, revealed_here = launch_reveals("app-relaunch.log", windows, keys_here)
    note("relaunch with the host offline", windows=windows, samples=len(samples))
    bad = left_or_this_mac(samples, keys_here, space_keys) + revealed_here
    if not samples:
        return record("reconnect", "R13", "UNVERIFIED", why="the window in the host's Space did not come back", windows=windows,
                      after=[{k: w.get(k) for k in ("id", "space", "selected")} for w in rpc("debug.windows").get("windows") or []])
    if any(x["link"] == "connected" for x in samples) and not bad:
        return record("reconnect", "R13", "UNVERIFIED", why="the host connected again during the samples (not the offline case)",
                      first=samples[:3], last=samples[-3:])
    check("reconnect", "R13", not bad, this_mac_or_left=bad[:6], bad=len(bad), samples=len(samples), windows=windows, reveals=reveals[:12],
          waiting=sum(1 for x in samples if x["shows"] == "connecting"), first=samples[:3], last=samples[-3:])


@owns("R14")
def relaunch_connected():
    """R14, the launch rule (coordinator decision): a window in a Space on an SSH host waits in that Space at launch; it
    never moves to another Space because that Space lists workspaces of This Mac. R13's other case: the Default Space
    lists a workspace of This Mac (the CLI environment's, last shown by the window), the window is in the host's Space
    with the host connected and its connect at launch kept, the app quits keeping its sessions and launches again, so
    the relaunched app connects the host by itself. Its precondition is held, not raced (round 18): from the relaunch the
    rig stops each ssh of the host's link the new app starts (``LaunchLinkHold``), so the host is not listed until every
    restored window was sampled in the host's Space; then the ssh continues. Sampled from the restored windows until the
    host is connected and every window shows a host workspace (60 s at most, 3 s more after it). Ends with the app running, the host
    connected and the window in the host's Space: R15 needs that, and R13 disconnects by itself."""
    act("space.switch", {"space": "default"})
    if S.get("local_ws") in workspaces() and S.get("local_term"):
        act("tab.focus", target={"kind": "tab", "id": S["local_term"]})  # the window's last workspace is This Mac's
    if not this_mac_keys():
        act("space.newWorkspace", {"space": "default"}, focus=False)
        wait(this_mac_keys, "a workspace of This Mac in the Default Space", 30)
    keys_here = this_mac_keys()
    if not keys_here:
        return record("reconnect", "R14", "UNVERIFIED", why="no workspace of This Mac to fall back to")
    act("space.switch", {"space": S["space"]})
    if not wait(linked, "the host connected before the quit", 60):
        act("remote.connect", {"destination": opts.host, "session": HOST_SESSION})  # a person's connect: connect at launch
        if not wait(linked, "the host connected before the quit", 120):
            return record("reconnect", "R14", "UNVERIFIED", why="the host did not connect before the quit", machine=machine())
    space_keys = host_keys()
    windows = wait(lambda: [w.get("id") for w in rpc("debug.windows").get("windows") or []
                            if w.get("space") == S["space"] and w.get("selected") in space_keys] or None,
                   "the window shows a host workspace in the host's Space", 30)
    row = machine() or {}
    if not windows:
        return record("reconnect", "R14", "UNVERIFIED", why="no window showed a host workspace in the host's Space",
                      windows=[{k: w.get(k) for k in ("id", "space", "selected")} for w in rpc("debug.windows").get("windows") or []])
    if row.get("connect_at_launch") is False:
        return record("reconnect", "R14", "UNVERIFIED", why="the host's connect at launch is off: the relaunch would not connect it",
                      machine={k: row.get(k) for k in ("id", "status", "link", "connect_at_launch")})
    hold = LaunchLinkHold(app.pid)  # the host stays unlisted until the restored windows were seen in its Space
    try:
        why = relaunch("app-relaunch-connected.log", windows)
        in_space = lambda samples: (lambda last: all(w in last and last[w]["space"] == S["space"] for w in windows))(  # noqa: E731
            {x["window"]: x for x in samples})
        held = [] if why else drawn_samples(S["space"], 30.0, windows=windows, until=lambda xs: hold.stopped and in_space(xs), tail=2.0)
        held_link_state = str((machine() or {}).get("link"))
    finally:
        hold.release()
    if why:
        return record("reconnect", "R14", "UNVERIFIED", why=why)

    def settled(samples):  # connected, and each window's latest sample selects and draws a host workspace
        last = {x["window"]: x for x in samples}
        return all(w in last for w in windows) and all(
            x["link"] == "connected" and x["selected"] in space_keys
            and (x["drawn"] in space_keys or (x["drawn"] == "absent" and x["shows"] == "content")) for x in last.values())
    samples = held + drawn_samples(S["space"], 60.0, windows=windows, until=settled)
    reveals, revealed_here = launch_reveals("app-relaunch-connected.log", windows, keys_here)
    bad = left_or_this_mac(samples, keys_here, space_keys) + revealed_here
    # Settled at some sample: a link drop after it (the tail's sample, rs-int-17 run 3: connected and shown, then
    # `reconnecting` 8 s later) is not R14's case; every sample, the later ones too, still counts for `bad`.
    came_back = any(settled(samples[:i + 1]) for i in range(len(samples)))
    evidence = dict(last_link=samples[-1]["link"] if samples else None, this_mac_or_left=bad[:6], bad=len(bad), samples=len(samples), windows=windows, reveals=reveals[:12],
                    waiting=sum(1 for x in samples if x["shows"] == "connecting"), first=samples[:3], last=samples[-3:],
                    host_back=came_back, first_connected=next((x["t"] for x in samples if x["link"] == "connected"), None),
                    held_ssh=hold.stopped, held_samples=len(held), held_link=held_link_state,
                    waited_held=bool(held) and in_space(held) and not any(x["link"] == "connected" for x in held))
    note("relaunch with the host connected", windows=windows, samples=len(samples), host_back=came_back)
    if not samples:
        return record("reconnect", "R14", "UNVERIFIED", why="the window in the host's Space did not come back", **evidence)
    if not bad and not came_back and evidence["first_connected"] is not None and space_keys:
        return check("reconnect", "R14", False, why="the host connected but the window never showed its workspace in 60 s", **evidence)
    if not bad and not came_back:
        return record("reconnect", "R14", "UNVERIFIED", why="the host was not connected and shown in 60 s", **evidence)
    try:  # the window waited in the host's Space at least once (a sample, or the app's space-wait reveal)
        waited_line = any("space-wait" in l and any(f"window {w} " in l for w in windows)
                          for l in open(os.path.join(opts.out, "app-relaunch-connected.log"), errors="replace"))
    except OSError:
        waited_line = False
    if not bad and not evidence["waited_held"] and not evidence["waiting"] and not waited_line:
        return record("reconnect", "R14", "UNVERIFIED", why="the rig held no ssh of the relaunched app's link (or the windows were not seen in "
                      "the host's Space while it held one), and the host was listed before the window could wait", **evidence)
    check("reconnect", "R14", not bad, **evidence)


@owns("R16")
def removed_host():
    """R16 (``removed_host_steps``), and its windows closed on every way out: an early UNVERIFIED left W3, a window of
    another Space instance, open for the next run, whose R9 then took it as its waiting window (rs-int-18 run 2)."""
    made = S["r16_made"] = []
    try:
        removed_host_steps()
    finally:
        for window in made:
            if window and window in window_ids() and bring_to_front(window):
                act("closeWindow")
        if S.get("main_window") in window_ids():
            bring_to_front(S["main_window"])


def removed_host_steps():
    """R16, the reviewer's case: a window in the Space of a host the person removed never waits with no end and never
    shows a workspace of This Mac there (D3). A real Forget (`remote.forget`, written at once for automation): it removes
    the host's record with its pins and follows (the Spaces keep their default session), and the GUI Mac's acpmux peers
    that reach the host, which only the person's Add (enroll) adds back: with such a peer R16 does not forget
    (UNVERIFIED). The host connected first (R13 leaves it disconnected); Space A follows the host's session (the Create a
    Space page's bind) and holds the run's window W1, Space B is bound by its default session only (`room update`) and
    holds W2, made by New Window in Space B, whose only workspace is a new one there (a window with no workspace in
    another Space, which has no Space to fall back to). W3 is a window of another Space instance (New Window) in Space C
    of its instance, bound to the host, holding a host workspace and its workspaces of This Mac moved into C; its first
    Space S3 is then deleted, so its instance has no Space of This Mac left. After the Forget, within 30 s, W1 leaves
    for a Space of This Mac that shows a workspace, W2 does the same or closes with its last workspace, W3 goes to the
    Default Space (W3 closing: UNVERIFIED), and the workspaces of This Mac moved into C are listed in the sidebar of a
    window in a Space of This Mac (the Forget unpins them from C); no window selects or draws one of This Mac in A, B or C; a switch into A, and W3's
    into C unless the app deleted C with its ended instance, is refused (no window opens in C). Then the
    app quits keeping its sessions and launches: no open window is in A, B or C, W1 (W2 and W3 unless closed) is back, and a
    switch into A is still refused. Last, the host comes back through the product's own add path (`remote.connect`, as T1), never a
    hand edit of keys or known hosts. The CLI's credential is a local terminal's: an earlier relaunch can end that
    terminal (`credential_closed`), so R16 takes a new one first, in the Default Space."""
    act("space.switch", {"space": "default"})
    capture_cli_env()
    act("remote.connect", {"destination": opts.host, "session": HOST_SESSION})
    row = wait(linked, "the host connected for R16", 120) or {}
    real = row.get("session_id")
    if not real:
        return record("reconnect", "R16", "UNVERIFIED", why="the host did not connect before the Forget", machine=machine())
    code, out, err = cli(["acp", "host", "ls", "--json"])
    try:
        peers = json.loads(out).get("peers") or [] if code == 0 else None
    except (ValueError, AttributeError):
        peers = None
    # The names the host goes by: the --host text without user@ and :port, and the host name ssh resolves it to.
    bare = re.sub(r":\d+$", "", opts.host.split("@")[-1]).lower()
    resolved = subprocess.run(["ssh", "-G", opts.host], capture_output=True, text=True, timeout=20).stdout
    names = {bare} | {l.split(None, 1)[1].strip().lower() for l in resolved.splitlines() if l.startswith("hostname ")}
    ssh_peers = [p for p in peers or [] if str(p.get("url") or "").startswith("ssh://")]  # only an ssh peer can reach the host
    hosts = [(p, re.match(r"ssh://(?:[^@/]*@)?([^:/]+)", str(p.get("url")))) for p in ssh_peers]
    reaching = [p for p, m in hosts if not m or m[1].lower() in names]  # an ssh URL that does not parse counts as reaching
    if peers is None or reaching:
        return record("reconnect", "R16", "UNVERIFIED", why="the GUI Mac's acpmux peers could not be read, or one reaches the host (or "
                      "its URL does not parse): a Forget removes it and only the person's Add (enroll) adds it back, so R16 does "
                      "not forget", peers=out[:400], names=sorted(names), err=err[:200])
    evidence_peers = {"other_peers": [p.get("url") for p in peers if p not in ssh_peers][:5]}
    w1 = S.get("main_window") or (rpc("debug.windows").get("recency") or [None])[0] or next(iter(window_ids()), None)
    evidence = {"session": real, "w1": w1, "peers_before": len(peers), **evidence_peers}
    if not w1:
        return record("reconnect", "R16", "UNVERIFIED", why="the run's window is not known", **evidence)
    # `room create` puts a Space in the front window's instance (rs-int-17 runs 3 and 4: after the relaunches another
    # instance's window was in front, so W1's switch into A opened nothing): W1 comes to the front first.
    evidence["w1_front"] = bring_to_front(w1)
    spaces = {}
    for label, follow in (("a", True), ("b", False)):
        name = f"rs-proof-removed-{label} {opts.tag} {RUN}"
        cli(["room", "create", "--name", name])
        space = spaces[label] = wait(lambda: find_space(name), f"the R16 Space {label}", 20)
        bound = space and cli(["room", space, "update", "--default-session", real])[0] == 0
        if not bound or (follow and cli(["room", space, "follow", "--sessions", real])[0] != 0):
            return record("reconnect", "R16", "UNVERIFIED", why=f"Space {label} could not be made or bound to the host", **evidence)
    a, b = spaces["a"], spaces["b"]
    evidence.update(space_a=a, space_b=b)
    row_of = lambda w: next((x for x in rpc("debug.windows").get("windows") or [] if x.get("id") == w), {})  # noqa: E731
    act("space.switch", {"space": a}, target={"kind": "window", "id": w1})
    in_space = lambda w, space: row_of(w).get("space") == space  # noqa: E731
    if not wait(lambda: in_space(w1, a), "W1 in A", 20):
        # `room create` puts A in the main Space instance, and a switch of a window of another instance shows A in a
        # window of A's instance (rs-int-17 run 10: the run's window was of another instance): that window is W1.
        shown = next((w for w in window_ids() if w != w1 and in_space(w, a)), None)
        if shown:
            evidence.update(w1_of_another_instance=w1, w1=shown)
            w1 = shown
    if not in_space(w1, a):
        return record("reconnect", "R16", "UNVERIFIED", why="W1 did not enter A (A is not in W1's Space instance)", windows=window_ids(),
                      w1_row={k: row_of(w1).get(k) for k in ("space", "selected")}, **evidence)
    # W2: New Window in Space B (`space.newWindow`, the person's menu item): a new window of B's instance whose only
    # workspace is a new one on B's computer,
    # so it holds no workspace in another Space. A plain newWindow starts an instance of its own, and a switch of an older
    # window into B shows B in a window of B's instance instead (rs-int-17 runs 1 and 2).
    before = set(window_ids())
    made = act("space.newWindow", {"space": b})
    w2 = wait(lambda: next((w for w in set(window_ids()) - before if in_space(w, b)), None), "the R16 window in B", 30)
    S["r16_made"].append(w2)
    evidence.update(w2=w2, new_window=str(made)[:200])
    if not w2 or not in_space(w1, a):
        return record("reconnect", "R16", "UNVERIFIED", why="New Window in Space B made no window in B, or W1 left A", windows=window_ids(),
                      w1_row={k: row_of(w1).get(k) for k in ("space", "selected")}, **evidence)
    in_host = lambda w, space: (lambda r: r.get("space") == space and r.get("selected") and r.get("selected") in host_keys())(row_of(w))  # noqa: E731
    alone = lambda: not [x for x in row_of(w2).get("workspaces") or [] if x not in host_keys()]  # noqa: E731
    if not wait(lambda: in_host(w1, a) and in_host(w2, b) and alone(), "W1 and W2 each show a host workspace in their Space; W2 holds no other", 60):
        return record("reconnect", "R16", "UNVERIFIED", why="W1 or W2 did not show a host workspace in A or B, or W2 still holds a workspace of another Space",
                      w1_row={k: row_of(w1).get(k) for k in ("space", "selected", "workspaces")},
                      w2_row={k: row_of(w2).get(k) for k in ("space", "selected", "workspaces")}, **evidence)
    # W3 (round 18): a window of another Space instance in a Space of the host. New Window starts an instance with its
    # own first Space S3; the app's New Space with W3 in front puts Space C in that instance (the CLI's `room create`
    # writes the daemon's record only: the main instance; W3 entering C proves it, since a switch into another
    # instance's Space leaves the window where it is). W3's workspace of This Mac moves from S3 into C (Move to Space:
    # a pin to C) once W3 is in C, bound to the host, so after the Forget W3 still holds a workspace (it does not close
    # with its last one, as W2 does). The Forget unpins it from C (round 19), and with S3 deleted the instance has no
    # Space of This Mac: W3 must go to the Default Space, and C never shows it a workspace of This Mac. W3 closing
    # instead leaves the instance case not exercised: UNVERIFIED.
    before3 = set(window_ids())
    act("newWindow")
    w3 = wait(lambda: next(iter(set(window_ids()) - before3), None), "the R16 window of a new instance", 30)
    S["r16_made"].append(w3)
    s3 = row_of(w3).get("space") if w3 else None
    s3_workspaces = list((w3 and wait(lambda: row_of(w3).get("workspaces"), "W3's first workspace", 20)) or [])
    evidence.update(w3=w3, space_s3=s3, w3_front=bool(w3) and bring_to_front(w3))
    name_c = f"rs-proof-removed-c {opts.tag} {RUN}"
    evidence["w3_new_space"] = str(act("space.new", {"name": name_c}) if front_window() == w3 else "W3 not in front")[:200]
    c = wait(lambda: find_space(name_c), "the R16 Space c", 20)
    if not w3 or not s3 or s3 in (a, b, "default") or not c or cli(["room", c, "update", "--default-session", real])[0] != 0:
        return record("reconnect", "R16", "UNVERIFIED", why="New Window made no window in a Space of its own, or Space C could not be made or bound",
                      w3_row={k: row_of(w3).get(k) for k in ("space", "selected", "workspaces")} if w3 else None, space_c=c, **evidence)
    evidence["space_c"] = c
    act("space.switch", {"space": c}, target={"kind": "window", "id": w3})
    if not wait(lambda: row_of(w3).get("space") == c, "W3 in C", 30):
        return record("reconnect", "R16", "UNVERIFIED", why="W3 did not enter C (C is not in W3's Space instance)",
                      w3_row={k: row_of(w3).get(k) for k in ("space", "selected", "workspaces")}, **evidence)
    evidence["w3_moved"] = [str(act("workspace.moveToSpace", {"space": c}, target={"kind": "workspace", "id": w}, focus=False))[:160]
                            for w in s3_workspaces]
    kept3 = lambda: row_of(w3).get("space") == c and all(w in (row_of(w3).get("workspaces") or []) for w in s3_workspaces)  # noqa: E731
    if not wait(kept3, "W3 in C, holding its moved workspace", 30):
        return record("reconnect", "R16", "UNVERIFIED", why="W3 left C or lost its workspace of This Mac on the move to C",
                      w3_row={k: row_of(w3).get(k) for k in ("space", "selected", "workspaces")}, **evidence)
    # Round 19: W3's instance keeps no Space of This Mac (S3, now empty, is deleted), so after the Forget W3 must go to the
    # Default Space, and the workspaces of This Mac moved into C must show there (the Forget unpins them from C).
    evidence["s3_deleted"] = str(act("space.delete", {"confirm": True}, target={"kind": "room", "id": s3}, focus=False))[:160]
    if not wait(lambda: (lambda ids: ids is not None and s3 not in ids)(room_ids()), "S3 deleted", 20):
        return record("reconnect", "R16", "UNVERIFIED", why="S3 (W3's first Space, emptied) could not be deleted", **evidence)
    moved_keys = list(s3_workspaces)  # debug.windows rows name store keys, as the sidebar's `workspace(<key>)` rows do
    bring_to_front(w1)
    forgot = act("remote.forget", {"confirm": True}, target={"kind": "machine", "id": row.get("id")}, focus=False)
    gone = wait(lambda: machine() is None, "the host's machine row gone after the Forget", 30)
    evidence.update(forget=str(forgot)[:300], row_gone=gone is not None)
    # W2 lists only the host's workspaces: the Forget removes them all, and a window whose every workspace went closes
    # (as with a close of its last one), or it leaves like W1. W1 must leave for a Space of This Mac with a workspace.
    out = lambda x: x["space"] not in (a, b, c) and x["selected"]  # noqa: E731
    w2_done = lambda last: w2 not in window_ids() or (w2 in last and out(last[w2]))  # noqa: E731
    w3_done = lambda last: w3 not in window_ids() or (w3 in last and out(last[w3]) and last[w3]["space"] == "default")  # noqa: E731
    out_of_removed = lambda samples: (lambda last: w1 in last and out(last[w1]) and w2_done(last) and w3_done(last))(  # noqa: E731
        {x["window"]: x for x in samples})
    samples = drawn_samples(None, 30.0, windows=[w1, w2, w3], until=out_of_removed, tail=1.0)
    left = out_of_removed(samples)  # one sampling: W1 out of A, B and C selecting a workspace, W2 the same or closed, W3 in S3 or closed
    keys_here = this_mac_keys()
    bad = [x for x in samples if x["space"] in (a, b, c) and (x["selected"] in keys_here or (x["drawn"] not in ("absent", None) and x["drawn"] in keys_here))]
    last = {x["window"]: x for x in samples}
    w2_closed, w3_closed = w2 not in window_ids(), w3 not in window_ids()
    landed = last.get(w1, {}).get("selected") in keys_here and (w2_closed or last.get(w2, {}).get("selected") in keys_here) \
        and (w3_closed or last.get(w3, {}).get("selected") in keys_here)
    evidence.update(w2_closed_with_its_workspaces=w2_closed, w3_closed=w3_closed,
                    w3_last={k: last.get(w3, {}).get(k) for k in ("space", "selected", "shows")})
    # The moved workspaces of This Mac: each listed in the sidebar of a window in a Space of This Mac (never hidden).
    def moved_listed():
        shown = {r.get("window"): {str(x.get("key")) for x in r.get("rows") or []} for r in rpc("debug.sidebar_rows").get("windows") or []}
        here = [x.get("id") for x in rpc("debug.windows").get("windows") or [] if x.get("space") not in (a, b, c)]
        return [k for k in moved_keys if not any(f"workspace({k})" in shown.get(w, set()) for w in here)] or None
    missing = None if wait(lambda: moved_listed() is None or None, "the moved workspaces of This Mac listed in a Space of This Mac", 15) else moved_listed()
    evidence.update(moved_keys=moved_keys, moved_not_listed=missing)
    evidence.update(left=left, landed_on_this_mac=landed, this_mac_in_removed=bad[:4], last=list(last.values()),
                    waiting=sum(1 for x in samples if x["shows"] == "connecting"))
    removed_text = "computer was removed"  # RemoteStrings.spaceComputerRemoved (the app runs in English here)
    refused = act("space.switch", {"space": a}, target={"kind": "window", "id": w1})
    entered = drawn_samples(a, 5.0, windows=[w1])
    evidence.update(refusal=str(refused)[:300], refused=removed_text in json.dumps(refused), entered_after_refusal=[x for x in entered if x["space"] == a][:3])
    # W3's switch back into C is refused as well, and no window of any instance opens in C. With W3 in the Default
    # Space, C's instance has no window left and the app may delete C (an ended instance's Space with no pins or
    # follows): then there is no C to enter.
    c_ids = room_ids()
    evidence["c_deleted"] = c_ids is not None and c not in c_ids
    if not w3_closed and not evidence["c_deleted"]:
        before_c = set(window_ids())
        refused_c = act("space.switch", {"space": c}, target={"kind": "window", "id": w3})
        evidence.update(refusal_c=str(refused_c)[:300], refused_c=removed_text in json.dumps(refused_c),
                        entered_c=[x for x in drawn_samples(c, 5.0, windows=window_ids()) if x["space"] == c][:3],
                        new_windows_c=sorted(set(window_ids()) - before_c))
    why = relaunch("app-relaunch-removed.log", [w1, w2, w3])
    if why:
        evidence["relaunch"] = why
    else:
        # Every open window, by any id: none may be in A or B; W1 (and W2 unless it closed) must be among them.
        after = drawn_samples(None, 20.0, windows=window_ids())
        keys_here = this_mac_keys()
        seen = {x["window"] for x in after}
        evidence.update(launch_windows_missing=[w for w in [w1] + ([] if w2_closed else [w2]) + ([] if w3_closed else [w3]) if w not in seen])
        evidence.update(launch_in_removed=[x for x in after if x["space"] in (a, b, c)][:4],
                        launch_this_mac_in_removed=[x for x in after if x["space"] in (a, b, c) and (x["selected"] in keys_here or x["drawn"] in keys_here)][:4],
                        launch_last={x["window"]: x for x in after})
        refused = act("space.switch", {"space": a}, target={"kind": "window", "id": w1})
        evidence.update(launch_refusal=str(refused)[:300], launch_refused=removed_text in json.dumps(refused),
                        launch_entered=[x for x in drawn_samples(a, 5.0, windows=[w1]) if x["space"] == a][:3])
    capture_cli_env()  # the relaunch ended the CLI's terminal
    act("remote.connect", {"destination": opts.host, "session": HOST_SESSION})
    back = wait(linked, "the host back through remote.connect", 120) or {}
    evidence.update(restored=back.get("session_id") == real, restored_session=back.get("session_id"),
                    peers_after=(lambda r: r[1][:200])(cli(["acp", "host", "ls", "--json"])))
    if not evidence["restored"]:
        note("R16: the host did not come back through remote.connect; the next run's T1 adds it again", machine=machine())
    ok = (gone is not None and left and landed and not bad and evidence["refused"] and not evidence["entered_after_refusal"] and not why
          and evidence.get("refused_c", True) and not evidence.get("entered_c") and not evidence["moved_not_listed"]
          and not evidence["launch_in_removed"] and not evidence["launch_windows_missing"] and evidence["launch_refused"]
          and not evidence["launch_entered"])
    for made_here in (w2, w3):  # the run's window stays; W2 and W3 were made here
        if made_here in window_ids():
            bring_to_front(made_here) and act("closeWindow")
    bring_to_front(w1)
    if ok and w3_closed:
        return record("reconnect", "R16", "UNVERIFIED", why="W3 closed at the Forget although it held a workspace of This Mac: the "
                      "other instance's leave (spaceAway) was not exercised", **evidence)
    check("reconnect", "R16", ok, **evidence)


R15_AFTER = 10  # the numbered lines the program prints once the link is back
# The host's processes of the ssh user whose argv has `--session`: pid, executable, argv joined by spaces, and a `.`
# that ends the row (ssh's strip never eats the argv's last space). Run by `sh -c`, whatever the login shell is.
R15_LIST = ("for p in $(ps -u \"$(id -u)\" -o pid=); do c=$(tr '\\0' ' ' < /proc/$p/cmdline 2>/dev/null) || continue; "
            "case \"$c\" in *--session*) printf '%s\\t%s\\t%s\\t.\\n' \"$p\" \"$(readlink /proc/$p/exe 2>/dev/null)\" \"$c\";; esac; done")


def session_daemons():
    """The host's cmux-tui daemon of this run's host session only (R15): a process of the ssh user whose argv has
    `--session HOST_SESSION` as two exact words (never a prefix: rs-proof-a is not rs-proof-ab) and is the session's
    daemon (`--headless`: the mux owner the link starts; or `server start`), not its sidecar, link or terminal hosts.
    Returns ([(pid, argv)], the rows read, for evidence)."""
    raw = ssh(f"sh -c {shlex.quote(R15_LIST)}", timeout=30)
    found, rows = [], []
    for line in raw.splitlines():
        parts = line.split("\t")
        if len(parts) != 4 or not parts[0].strip().isdigit():
            continue
        pid, exe, argv = int(parts[0]), parts[1], parts[2]
        words = argv.split()
        if "cmux-tui" not in exe + " " + (words[0] if words else ""):
            continue
        rows.append(f"{pid} {argv.strip()}"[:240])
        ours = any(w == "--session" and words[i + 1] == HOST_SESSION for i, w in enumerate(words[:-1]))
        role = words[1] if len(words) > 1 else ""
        if ours and role not in ("remote-sidecar", "remote-link", "remote-stop", "__terminal-host") and (
                "--headless" in words or words[1:3] == ["server", "start"]):
            found.append((pid, argv))
    return found, rows


def r15_numbers(term, tag, scrollback=True):
    """The numbered lines (`<tag>-000123`) the app's terminal holds, in order: its whole scrollback (coordinator, round
    18: nothing lost on any cut), or only the viewport."""
    return [int(n) for n in re.findall(rf"{re.escape(tag)}-(\d{{6}})", terminal_text(term, scrollback=scrollback))]


def host_cli(args, timeout=30):
    """The host's cmux-tui CLI on this run's host session (R15's host-side evidence: the host's own screen, output
    offsets and attached clients)."""
    return ssh("~/.local/bin/cmux-tui --session " + shlex.quote(HOST_SESSION) + " " + " ".join(shlex.quote(a) for a in args),
               timeout=timeout)


def r15_ends(term, terminal_id, tag):
    """Both ends of R15's stream at one moment: the host daemon's screen and scrollback of the terminal (did the host
    get the lines), its output stream's end offset and tail, and the clients attached to it (is the app's view
    attached); the app's view of the pane (attach phase, link, its numbers in viewport and scrollback) and the input
    journal's attach transitions of its surface (opened, replay, ended, reconnect)."""
    try:  # evidence only: a reply of another shape never costs R15 its verdict
        return r15_ends_read(term, terminal_id, tag)
    except Exception as error:  # noqa: BLE001
        return {"error": repr(error)[:300]}


def r15_ends_read(term, terminal_id, tag):
    def as_json(text, kind):
        try:
            value = json.loads(text or "null")
        except ValueError:
            return kind()
        return value if isinstance(value, kind) else kind()
    host_lines = [int(n) for n in re.findall(rf"{re.escape(tag)}-(\d{{6}})", host_cli(["terminal", terminal_id, "screen", "read", "--lines", "400"]))]
    end = as_json(host_cli(["--json", "terminal", terminal_id, "output", "read", "--after", "end", "--max-bytes", "1"]), dict).get("end_offset")
    end = int(end) if str(end).isdigit() else None  # the CLI writes the offset as a string
    after = str(max(0, end - 200)) if isinstance(end, int) else "0"  # the stream's last 200 bytes, not its oldest
    out = as_json(host_cli(["--json", "terminal", terminal_id, "output", "read", "--after", after, "--max-bytes", "200"]), dict)
    clients = [c for c in as_json(host_cli(["--json", "client", "list"]), list) if isinstance(c, dict)]
    pane = next((p for w in rpc("debug.surfaces", {"text": False}).get("windows") or [] for p in w.get("panes") or []
                 if p.get("selected_tab") == term), {})
    names = [x for x in (terminal_id, str(pane.get("terminal_id") or "")) if x]  # the journal names the terminal, not the surface dict
    journal = [e for e in (rpc("debug.journal", {"last": 400}).get("entries") or [])
               if "attach" in json.dumps(e) and any(x in json.dumps(e) for x in names)][-24:]
    view = r15_numbers(term, tag, scrollback=False)
    return {"host": {"first": host_lines[:1], "last": host_lines[-1:], "count": len(host_lines),
                     "end_offset": end, "tail": str(out.get("text") or "")[-60:],
                     "clients_attached": [c.get("id") for c in clients if terminal_id in (c.get("attached_terminal_ids") or [])],
                     "clients": len(clients)},
            "app": {"attach": pane.get("attach"), "link": pane.get("link"), "surface": str(pane.get("surface"))[:400],
                    "viewport_last": view[-1:], "pane": {k: pane.get(k) for k in ("terminal_id", "host_pid", "status", "connection") if k in pane}},
            "journal": journal}


def tab_row(tab_id):
    return next((t for t in all_tabs() if t["id"] == tab_id), None)


@owns("R15")
def daemon_restart():
    """R15: the host daemon of this run's host session restarts while a host terminal prints. A program in the host
    terminal prints a numbered line every 50 ms and appends each number to a host file (the truth); the daemon, found
    by its exact argv (session_daemons), is ended by `kill <pid>` (SIGTERM: a planned stop, as a restart or an update; the
terminal hosts outlive it, session_shutdown.rs; a crash, SIGKILL, is not this check) after its argv is read again; 0.5 s later the program
    pauses (so the lines around the restart fit the viewport the app's text read shows), and once the session's daemon
    runs again and the link reads connected it prints R15_AFTER lines more and ends. Judged on the app's last view: the
    same tab in a host workspace with the same terminal and name; the browser lane's dev server on the host (when the
    lane ran) the same pid and still serving; its numbered lines one run with no gap and no
    duplicate, ending at the truth's last number and reaching back before the kill. The program is ended by its pid."""
    act("space.switch", {"space": S["space"]})
    if not wait(linked, "the host connected before the restart", 120):
        return record("reconnect", "R15", "UNVERIFIED", why="the host is not connected", machine=machine())
    remote = remote_workspace_ids()
    terms = [t for t in all_tabs() if t["workspace"] in remote and t.get("kind") in ("terminal", "pty")]
    tab = next((t for t in terms if t["id"] == S.get("term")), terms[0] if terms else None)
    if not tab:
        return record("reconnect", "R15", "UNVERIFIED", why="no host terminal in the host's Space", remote=sorted(remote))
    term = tab["id"]
    act("tab.focus", target={"kind": "tab", "id": term})  # the app's text read is the viewport of a shown terminal
    name = f"rs-proof-r15-{RUN}"
    renamed = act("renameTab", {"name": name}, target={"kind": "tab", "id": term}, focus=False)
    before = wait(lambda: (lambda t: t if t and t.get("name") == name else None)(tab_row(term)), "the tab's new name", 20) or tab_row(term) or {}
    wait(lambda: terminal_text(term).strip(), "the host terminal's text", 20)
    token = f"{random.randint(16**5, 16**6):x}"
    tag, folder = f"R15-{token}", f"{REMOTE_DIR}/r15-{token}"  # one folder per restart (the R15 loop)
    files = {k: f"{folder}/{k}" for k in ("pid", "truth", "pause", "resume", "done")}
    script = f"{folder}/print.sh"
    program = "\n".join([
        f"d={shlex.quote(folder)}",
        'echo $$ > "$d/pid"',
        "n=0",
        f"emit() {{ n=$((n + 1)); printf '{tag}-%06d\\n' \"$n\"; echo \"$n\" >> \"$d/truth\"; sleep 0.05; }}",
        'while [ ! -e "$d/pause" ] && [ "$n" -lt 4000 ]; do emit; done',
        'i=0; while [ ! -e "$d/resume" ] && [ "$i" -lt 6000 ]; do i=$((i + 1)); sleep 0.05; done',
        f'j=0; while [ "$j" -lt {R15_AFTER} ]; do j=$((j + 1)); emit; done',
        'touch "$d/done"', ""])
    wrote = ssh(f"mkdir -p {shlex.quote(folder)} && printf '%s' {shlex.quote(program)} > {shlex.quote(script)} && echo ok")
    try:
        if wrote != "ok":
            return record("reconnect", "R15", "UNVERIFIED", why="the program could not be written on the host", reply=wrote)
        send(term, f"clear; sh {shlex.quote(script)}\n")
        program_pid = wait(lambda: (lambda s: s if s.isdigit() else None)(ssh(f"cat {shlex.quote(files['pid'])} 2>/dev/null || true", timeout=20)),
                           "the printing program's pid", 30)
        if not program_pid:
            return record("reconnect", "R15", "UNVERIFIED", why="the program did not start in the host terminal", tab=term,
                          text=terminal_text(term)[-400:])
        if not wait(lambda: len(r15_numbers(term, tag, scrollback=False)) >= 20, "numbered lines in the app", 30):
            return record("reconnect", "R15", "UNVERIFIED", why="the app showed no numbered lines before the restart",
                          text=terminal_text(term)[-400:])
        found, rows = session_daemons()
        if len(found) != 1:
            return record("reconnect", "R15", "UNVERIFIED", why="no single daemon of this run's host session found; nothing ended",
                          session=HOST_SESSION, found=found, cmux_tui_rows=rows[:12])
        daemon_pid, argv = found[0]
        # The browser lane's dev server (started from a host terminal, a child of its shell): alive and serving before the restart.
        server = str(S.get("server_pid") or "")
        serving = (lambda: ssh(f"kill -0 {server} 2>/dev/null && curl -s -m 2 http://127.0.0.1:{PORT}/healthz || true", timeout=20) == "ok") \
            if server.isdigit() else None
        server_before = serving() if serving else None
        session_before, log_from, killed_at = (machine() or {}).get("session_id"), len(app_log_lines()), time.time()
        # The pid's argv and owner are read again in the same command: a pid that is no longer that daemon is not ended.
        kill = (f"p={daemon_pid}; [ \"$(stat -c %u /proc/$p 2>/dev/null)\" = \"$(id -u)\" ] && "
                f"[ \"$(tr '\\0' ' ' < /proc/$p/cmdline 2>/dev/null)\" = {shlex.quote(argv)} ] || {{ echo NOT-THE-DAEMON; exit 0; }}; "
                f"t=$(tail -n 1 {shlex.quote(files['truth'])}); kill \"$p\" && echo KILLED && echo \"$t\" && sleep 0.5 && "
                f"touch {shlex.quote(files['pause'])} && tail -n 1 {shlex.quote(files['truth'])}")
        killed = ssh(f"sh -c {shlex.quote(kill)}", timeout=30).splitlines()
        link_event("host daemon ended", pid=daemon_pid)
        if not killed or killed[0] != "KILLED" or len(killed) < 3 or not (killed[1].isdigit() and killed[2].isdigit()):
            return record("reconnect", "R15", "UNVERIFIED", why="the daemon was not ended (its argv changed, or the kill failed)",
                          pid=daemon_pid, argv=argv, reply=killed)
        kill_at, paused_at = int(killed[1]), int(killed[2])
        S.setdefault("r15_started", killed_at)  # the stream trace's start, kept even when a later step raises
        links = []

        def restarted():
            state = link_state()[0][:60]
            if not links or links[-1] != state:
                links.append(state)
            again = session_daemons()[0]
            return again if len(again) == 1 and again[0][0] != daemon_pid else None
        new_daemon = wait(restarted, "the session's daemon runs again", 120)
        back = wait(linked, "the link connected again", 120) if new_daemon else None
        renewed_after = round(time.time() - killed_at, 2) if back else None
        ssh(f"touch {shlex.quote(files['resume'])}")
        resumed_at = time.time()
        done = wait(lambda: ssh(f"test -e {shlex.quote(files['done'])} && echo done || true", timeout=20) == "done", "the program's end", 30)
        server_after = serving() if serving else None
        truth = [int(n) for n in ssh(f"cat {shlex.quote(files['truth'])}").split() if n.isdigit()]
        last = truth[-1] if truth else None
        # Polls read the viewport (the last line shows there); the whole scrollback is read once, after (a scrollback
        # read of every pane holds the main actor and each surface's lock: polled, it would load the path it measures).
        shown_last = wait(lambda: last is not None and last in r15_numbers(term, tag, scrollback=False), "the app shows the last line", 60) if back else None
        nums, after = r15_numbers(term, tag), tab_row(term) or {}
        ends = r15_ends(term, before.get("terminal") or "", tag)  # both ends, after the wait (where a missing line stopped)
        surfaces = [p for w in rpc("debug.surfaces", {"text": False}).get("windows") or [] for p in w.get("panes") or []
                    if p.get("selected_tab") == term]
        renewed = [l[:240] for l in app_log_lines()[log_from:] if "session-renewed" in l or "session-unavailable" in l]
        same_tab = bool(after) and bool(before.get("terminal")) and after.get("workspace") in remote_workspace_ids() \
            and after.get("terminal") == before.get("terminal") and not after.get("dead")
        one_run = bool(nums) and nums == list(range(nums[0], nums[0] + len(nums)))
        evidence = dict(daemon={"pid": daemon_pid, "argv": argv[:240]}, new_daemon=new_daemon, links_seen=links, renewed_after=renewed_after,
                        session_before=session_before, session_after=(machine() or {}).get("session_id"), app_log_renewals=renewed[:4],
                        tab=term, before={k: before.get(k) for k in ("terminal", "name", "title", "rows")},
                        after={k: after.get(k) for k in ("workspace", "terminal", "name", "title", "dead")}, rename=renamed.get("error"),
                        shown_terminal=[p.get("terminal_id") for p in surfaces][:2], kill_at=kill_at, paused_at=paused_at,
                        printed_after_kill=paused_at - kill_at, truth_last=last, truth_whole=truth == list(range(1, len(truth) + 1)), program_done=bool(done),
                        shown=nums[:3] + ["..."] + nums[-3:] if len(nums) > 6 else nums, shown_count=len(nums),
                        gaps=[(a, b) for a, b in zip(nums, nums[1:]) if b != a + 1][:6], shows_last=bool(shown_last), ends=ends,
                        killed_at=round(killed_at, 2), resumed_at=round(resumed_at, 2),
                        dev_server={"pid": server or None, "before": server_before, "after": server_after})
        if not new_daemon or not back:
            return check("reconnect", "R15", False, why="the session's daemon or the link did not come back in 120 s", **evidence)
        if not before.get("terminal"):
            return record("reconnect", "R15", "UNVERIFIED", why="the tab's terminal id was not known before the restart", **evidence)
        if not same_tab:
            return check("reconnect", "R15", False, why="the session the daemon restarted into does not show the same terminal in the same tab",
                         **evidence)
        # The program ran to its end (the shell survived the restart): the truth ends R15_AFTER lines after the pause.
        ok = bool(done) and last == paused_at + R15_AFTER and one_run and evidence["truth_whole"] and nums[-1] == last \
            and after.get("name") == before.get("name") and (not server_before or server_after)
        if ok and not nums[0] <= kill_at <= paused_at < nums[-1]:
            return record("reconnect", "R15", "UNVERIFIED", why="the app's view does not reach back to the restart point", **evidence)
        check("reconnect", "R15", ok, **evidence)
    finally:
        # The program, ended by the pid it wrote and only while its argv names this run's script.
        pid = ssh(f"cat {shlex.quote(files['pid'])} 2>/dev/null || true", timeout=20)
        if pid.isdigit():
            stop = (f"p={pid}; s={shlex.quote(script)}; touch {shlex.quote(files['pause'])} {shlex.quote(files['resume'])}; "
                    f"case \"$(tr '\\0' ' ' < /proc/$p/cmdline 2>/dev/null)\" in *\"$s\"*) kill \"$p\" && echo stopped;; *) echo ended;; esac")
            note("R15's printing program", pid=pid, stop=ssh(f"sh -c {shlex.quote(stop)}", timeout=20))


try:
    only_reconnect = opts.lanes == "reconnect"
    if only_reconnect:
        ssh(f"mkdir -p {REMOTE_DIR}")  # the probe file's folder (the browser lane makes it otherwise)
    # C6 before C1 (C4 needs C1's turn still working at the link drop); C1 never drives C6's pane. C6b after the drop.
    chat_steps = (setup_and_terminal, browser_lane, cut_download, mixed_chat_before, second_window_chat, chat_lane, outage, browser_after, chat_after,
                  second_window_judge, mixed_chat_after, terminal_beside_host_after,
                  d3_page_pick, d3_typed_command, d3_divider_insert, chat_in_mac_workspace)
    # R14 and R15 need the host connected: after offline (R3 connects it again, as a person does, so connect at launch
    # stays on), R14 first (a relaunch that ends with the host connected), then R15 (a host daemon restart: a failed
    # one leaves the link down, which R13 does on purpose anyway), R17 (a Connect over the live link; an install too with --r17-install), R13 (it ends with the host disconnected), and R16
    # last (a real Forget removes the host's record and its follows, so no check runs after it; it ends with the host
    # added back through remote.connect).
    reconnect_steps = (carrier_repeats, empty_space, empty_space_at_once, empty_space_cli_at_once, empty_space_close_then_new,
                       two_windows_one_waits, offline, relaunch_connected, daemon_restart, live_link_state, relaunch_offline,
                       removed_host)
    if opts.lanes == "r15":  # R15 alone, again and again, until one FAILs (round 18: find the cause)
        ssh(f"mkdir -p {REMOTE_DIR}")
        setup_and_terminal()
        loop = []
        for i in range(opts.r15_loop):
            results.pop(("reconnect", "R15"), None)
            if opts.r15_relaunch:  # the full run's order: R15 restarts the daemon of an app R14 just relaunched
                results.pop(("reconnect", "R14"), None)
                relaunch_connected()
            daemon_restart()
            verdict = results.get(("reconnect", "R15"), ("UNVERIFIED",))[0]
            loop.append(verdict)
            note("R15 loop", run=i + 1, of=opts.r15_loop, verdict=verdict)
            if verdict == "FAIL" or loop[-2:] == ["UNVERIFIED", "UNVERIFIED"]:  # a FAIL, or the host not coming back
                break
        results[("reconnect", "R15")] = ("FAIL" if "FAIL" in loop else "PASS" if loop and all(v == "PASS" for v in loop) else "UNVERIFIED", {})
        note("R15 loop result", verdicts=loop)
    for step in (() if opts.lanes == "r15" else (setup_and_terminal,) + reconnect_steps if only_reconnect else
                 chat_steps if opts.lanes == "chat" else
                 chat_steps + reconnect_steps):
        step()
    t5_summary()
finally:
    stop(procs.get("decoy"))
    if str(S.get("server_pid", "")).isdigit():
        safe_print(ssh(f"kill {S['server_pid']}; true"), flush=True)
    with open(os.path.join(opts.out, "hop.jsonl"), "w") as f:
        f.write(ssh(f"cat {REMOTE_DIR}/hop.jsonl 2>/dev/null || true") + "\n")
    # The app's remote chat start lines and daemon timeouts, and the host daemon's slow request log (C1, T8 causes).
    try:
        # `--info` and ssh.link: the link's interruptions and renewals (round 20: the link stalls had no record of them);
        # app.ssh: the link states, update checks, install offers and install refusals (round 22: why an install started).
        unified = subprocess.run(["/usr/bin/log", "show", "--info", "--style", "compact", "--start", RUN_STARTED, "--predicate",
                                  f'processID IN {{{", ".join(str(p) for p in sorted(set(APP_PIDS + [app.pid])))}}} AND subsystem == "com.cmuxterm.app.next" AND '
                                  'category IN {"agent-pane.remote", "daemon", "slow-requests", "ssh.link", "app.ssh"}'],
                                 capture_output=True, text=True, timeout=120).stdout
    except subprocess.TimeoutExpired:
        unified = "log show timed out after 120 s\n"
    with open(os.path.join(opts.out, "app-unified.log"), "w") as f:
        f.write(unified)
    if S.get("r15_started"):  # the stream trace from R15's first restart on (both ends of the stream: app-side lines)
        try:
            trace = subprocess.run(["/usr/bin/log", "show", "--style", "compact", "--start",
                                    time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(S["r15_started"] - 30)), "--predicate",
                                    f'processID IN {{{", ".join(str(p) for p in sorted(set(APP_PIDS + [app.pid])))}}} AND subsystem == "com.cmuxterm.app.next" AND '
                                    'category IN {"terminal.stream", "app.terminal", "terminal", "daemon"}'],
                                   capture_output=True, text=True, timeout=180).stdout
        except subprocess.TimeoutExpired:
            trace = "log show timed out after 180 s\n"
        with open(os.path.join(opts.out, "app-stream-trace.log"), "w") as f:
            f.write(trace)
    with open(os.path.join(opts.out, "host-client.log"), "w") as f:  # the host's link streams (loopback opens, closes)
        f.write(ssh("tail -n 4000 ~/.local/state/cmux-tui/client.log 2>/dev/null; true", timeout=60) + "\n")
    # The host binary the forward ran in: its version and the splice commands it knows (the forward path's evidence).
    host_exes = sorted({h.get("exe") for h in hop_log() if str(h.get("exe") or "").startswith("/")} or {"$HOME/.local/bin/cmux-tui"})
    with open(os.path.join(opts.out, "host-binary.txt"), "w") as f:
        for exe in host_exes:
            f.write(f"== {exe}\n" + ssh(f"{exe} --version 2>&1 | head -n 2; grep -aoE 'loopback-splice(-v2)?' {exe} | sort | uniq -c; true",
                                         timeout=60) + "\n")
    with open(os.path.join(opts.out, "host-slow-requests.txt"), "w") as f:
        f.write(ssh("find ~ -maxdepth 7 -name slow-requests.jsonl -mmin -360 "
                    "-exec sh -c 'for f; do echo \"== $f\"; tail -n 120 \"$f\"; done' sh {} + 2>/dev/null; true", timeout=90) + "\n")
    if S.get("harness_written"):
        ssh(f"rm -f {HARNESS_FILE}")
    if not opts.keep_host_files:
        ssh(f"rm -rf {REMOTE_DIR}")
    link_ssh(descendants(app.pid))  # the carrier still running: its --state-dir
    rpc("action.run", {"action": "quitEndSessions"})
    try:
        app.wait(timeout=30)
    except subprocess.TimeoutExpired:
        app.kill()  # the exact PID this script started
        app.wait()
    # The carriers' client logs (after the quit, so their last lines are written) and the run's trace summary.
    with open(os.path.join(opts.out, "carrier-state-dirs.txt"), "w") as f:
        f.write("".join(f"{folder} {sorted(os.listdir(folder)) if os.path.isdir(folder) else 'gone'}\n" for folder in sorted(CARRIER_STATE_DIRS)))
    with open(os.path.join(opts.out, "carrier-client.log"), "w") as f:
        for folder in sorted(CARRIER_STATE_DIRS):
            for name in ("client.log.1", "client.log"):
                path = os.path.join(folder, name)
                if os.path.exists(path):
                    with open(path, errors="replace") as log:
                        f.write(f"== {path}\n" + log.read())
    try:
        sys.path.insert(0, os.path.join(HERE, "remote-space-proof"))
        import trace_summary
        summary = trace_summary.summarize(opts.out)
        with open(os.path.join(opts.out, "trace-summary.json"), "w") as f:
            json.dump(summary, f, indent=1, default=str)
        for line in trace_summary.report(summary):
            safe_print(line, flush=True)
    except Exception as error:  # noqa: BLE001 - the summary never hides the verdicts below
        safe_print(f"TRACE summary failed: {error!r}", flush=True)
    teardown.end()

RAN = {"reconnect": {"R15": LANES["reconnect"]["R15"]}} if opts.lanes == "r15" else LANES if opts.lanes == "all" else {  # the checks this run judges
    "chat": LANES["chat"], "terminal": {c: LANES["terminal"][c] for c in ("T8", "T9", "T10", "T11")}} if opts.lanes == "chat" else {
    "terminal": {cid: what for cid, what in LANES["terminal"].items() if cid in ("T1", "T2", "T3", "T4")},
    "reconnect": LANES["reconnect"]}
for name, checks in RAN.items():
    for cid in checks:
        verdict = results.get((name, cid), ("UNVERIFIED",))[0]
        safe_print(f"LANE {name:<8} {cid:<3} {verdict:<10} {checks[cid]}", flush=True)
bad = [(n, c) for n in RAN for c in RAN[n] if results.get((n, c), ("UNVERIFIED",))[0] != "PASS"]
safe_print(f"RESULT {'FAIL' if bad else 'PASS'} ({len(bad)} not passed)", flush=True)
sys.exit(1 if bad else 0)
