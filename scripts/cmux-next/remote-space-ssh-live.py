#!/usr/bin/env python3
"""Live end-to-end gate: a Space on an SSH host, in three lanes (terminal, browser, chat), against a real host.

  scripts/cmux-next/remote-space-ssh-live.py --tag <tag> --host <ssh destination> --app PATH [--out DIR] [--port N]
                                             [--lanes all|reconnect] [--host-session NAME]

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
            B7 this Mac's localhost:PORT (a local workspace) and the host's stay separate side by side
            B8 during the outage a decoy on this Mac's PORT is never reached  B9 after it the host serves again
            B10 offline: the error page names the host, the decoy is never reached
  chat      C1 a new chat in the Space runs its agent on the host (pid, hostname), none on this Mac  C2 its tool
            call edits a file on the host, not here  C3 the streaming answer shows (chat state, window snapshot)
            C4 the turn runs on through the link drop and the transcript is complete after it  C5 a link in the
            chat opens with the chat's computer  C6 New Chat beside the host's terminal tab (`remote.openTerminalHere`)
            in a workspace of this Mac runs its agent on the host  C7 the Space's chat moved into a workspace of this
            Mac (`tab.moveToWorkspace`): a click on its localhost link opens the host's page, not this Mac's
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
            `--lanes reconnect` runs only the setup (T1-T4) and R1-R10, for repeat runs of the reconnect checks.

T5's time (link drop to link back, and to the link leaving connected) is kept for every carrier loss of the run
(T5, R4, three more, R3) and summed up as min/median/max.

The chat's agent is a scripted stand-in (remote-space-proof/agent.py over acpmux's fake_agent.py): no model, no
credentials, nothing copied from a Mac but the two scripts. One line per check: `LANE <lane> <id> PASS|FAIL|
UNVERIFIED <what>`; a check whose setup failed is UNVERIFIED. Artifacts (`--out`, default $NX_ARTIFACTS):
app.log, steps.jsonl (every check and its evidence), hop.jsonl (the host server's log), chat-*.json, *.png.
The app uses a host cmux-tui session of its own (`--host-session`, default rs-proof-<tag>), so a proof of another tag
that runs at the same time against the same host never adds to this run's workspace counts. Exits 1 unless every
check passes. The app quits and the tag's daemons and its host session stop at the end; the host's server, the
harness profile and the test folder are removed by exact path or pid.
"""
import argparse, hashlib, json, os, plistlib, random, re, signal, socket, statistics, subprocess, sys, tempfile, threading, time, traceback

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
parser.add_argument("--lanes", choices=("all", "reconnect"), default="all", help="reconnect: only the setup (T1-T4) and R1-R10")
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
HARNESS = "rs-proof"
HARNESS_FILE = f"~/.config/cmux/harnesses/{HARNESS}.toml"
BIG_MB = 64
LANES = {
    "terminal": {"T1": "the Space's computer is the host", "T2": "entering the Space shows a workspace on the host",
                 "T3": "Cmd-N in the Space makes the workspace on the host, nothing on this Mac",
                 "T4": "the terminal's shell runs on the host (hostname, pid)",
                 "T5": "after the link drop: same shell on the host, scrollback kept",
                 "T6": "offline: Cmd-N in the Space is refused with not connected",
                 "T7": "offline: New Workspace in Space is refused, nothing starts on this Mac"},
    "browser": {"B1": "Cmd-click on the host's localhost link opens one browser split",
                "B2": "the page came from the host; its server's peer is the host's cmux-tui daemon",
                "B3": "no listener for the port on this Mac", "B4": "WebSocket echo through the host",
                "B5": "server-sent events from the host", "B6": f"a {BIG_MB} MiB download arrives intact",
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
             "C7": "the host's chat in a workspace of this Mac: its localhost link opens the host's page, not this Mac's"},
    "reconnect": {"R1": "after remote.disconnect, the CLI's space.newWorkspace is refused and the host stays offline",
                  "R2": "after remote.disconnect, newTab over the socket is refused and the host stays offline",
                  "R3": "after a person's connect, a carrier loss reconnects by itself at once; nothing is made later",
                  "R4": "Cmd-N right after a carrier loss makes exactly one workspace, on the host",
                  "R5": "Cmd-N in a Space that shows no workspace yet, while the host connects: one new workspace",
                  "R6": "entering an empty Space and Cmd-N at once, while the host connects: one new workspace in all",
                  "R7": "entering an empty Space and the CLI's space.newWorkspace at once, while the host connects: one in all",
                  "R8": "entering an empty Space, Cmd-W and Cmd-N at once, while the host connects: one workspace at the end",
                  "R9": "a window waits in an empty Space; the CLI's space.newWorkspace from another window: two in all",
                  "R10": "carrier losses in a loop: a plain loss makes no workspace, a loss with Cmd-N exactly one, on the host"},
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
    record(lane, cid, "PASS" if ok else "FAIL", **evidence)
    return bool(ok)


def note(what, **evidence):
    safe_print(f"note       {what}  {json.dumps(evidence, default=str)[:700]}", flush=True)
    steps.write(json.dumps({"t": time.time(), "note": what, **evidence}, default=str) + "\n")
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
    if target:
        params["target"] = target
    reply = rpc("action.run", params, timeout=120)
    safe_print(f"action {action}: {json.dumps(reply)[:400]}", flush=True)
    return reply


def wait(predicate, what, seconds=30):
    return wait_until(predicate, what, timeout=seconds, interval=0.25, raise_on_timeout=False)


def ssh(command, timeout=60):
    argv = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", opts.host, command]
    try:
        done = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return f"ERROR(timeout {timeout}s)"
    return done.stdout.strip() if done.returncode == 0 else f"ERROR({done.returncode}): {done.stderr.strip()[-300:]}"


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


def terminal_text(tab_id):
    for window in rpc("debug.surfaces", {"text": True}).get("windows") or []:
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


def is_host_daemon(owner):
    """Whether `owner` (name:pid from the host server's log) is a cmux-tui process on the host. The session daemon
    re-executes itself through /proc/self/exe, so its name reads `exe`: its executable decides."""
    name, _, pid = str(owner or "").rpartition(":")
    if name.startswith("cmux-tui"):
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
    return hops, bool(known) and all([is_host_daemon(h.get("owner")) for h in known])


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
    with open(os.path.join(folder, "index.html"), "w") as f:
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
    before = set(workspaces())
    # This Mac's own machine, named: the tag keeps windows of earlier runs, and the most recent one can be in a
    # Remote Space, where a plain new workspace would start on the host.
    # The tag keeps windows of earlier runs, and the focused one can show a host workspace: a plain Cmd-N would start
    # there. A new workspace of the Default Space (This Mac's) starts on This Mac's daemon; newTab takes no machine.
    sessions = (rpc("snapshot.get").get("topology") or {}).get("sessions") or []
    home = next((x.get("id") for x in sessions if x.get("home")), None)
    act("space.newWorkspace", {"space": "default"}, focus=False)
    made = wait(lambda: sorted(set(workspaces()) - before), "a local workspace", 30) or []
    # A workspace of This Mac names no machine (a host's names its ssh machine).
    if not made or workspaces().get(made[0], {}).get("machine") is not None:
        note("space.newWorkspace of the Default Space gave no workspace on This Mac; trying Cmd-N",
             made={m: workspaces().get(m) for m in made}, home=home)
        before = set(workspaces())
        act("newTab", {"focus": False})
        made = wait(lambda: sorted(set(workspaces()) - before), "a local workspace", 30) or []
    note("This Mac's workspace for the CLI environment", home=home, made={m: workspaces().get(m) for m in made})
    # The workspace can reach the topology before its terminal tab does (run 19): wait for the tab.
    term = wait(lambda: next((t["id"] for t in tabs(workspaces().get(made[0] if made else None))
                              if t.get("kind") in ("terminal", "pty") and str(t.get("id")).startswith("tab_")), None),
                "This Mac's terminal tab", 30)
    if term:
        wait(lambda: terminal_text(term).strip(), "the local prompt", 20)
        send(term, f"env | grep -E '^(CMUX|TMPDIR)' > {path}.tmp && mv {path}.tmp {path}\n")
    wait(lambda: os.path.exists(path), "the terminal environment", 30)
    if os.path.exists(path):
        with open(path) as f:
            CLI_ENV.update(dict(line.rstrip("\n").split("=", 1) for line in f if "=" in line))
    return (made or [None])[0], term


def cli(args):
    binary = os.path.join(opts.app, "Contents/Resources/bin/cmux")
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
    result = rpc("debug.agent_pane", dict({k: v for k, v in params.items() if v is not None}, action=action), timeout=40)
    if isinstance(result, dict) and isinstance(result.get("result"), str):
        try:
            result = dict(result, result=json.loads(result["result"]))
        except ValueError:
            pass
    return result


def chat_pane_of(opened, ws, before, exclude=()):
    """The pane key debug.agent_pane knows for the chat newAgentChat opened: the opened tab's pane when that pane shows
    an agent view, else the one pane that does (debug.agent_pane names the panes that show one); never a pane of
    `exclude` (an earlier chat's)."""
    made = (opened.get("result") or {}) if isinstance(opened.get("result"), dict) else {}
    tab = wait(lambda: next((t for t in tabs(workspaces().get(ws)) if t["id"] == made.get("tab") or (
        not made.get("tab") and t["id"] not in before and t.get("kind") not in ("terminal", "pty", "browser"))), None),
        "the chat tab", 30) or {}
    replies = {}

    def found():
        for pane in (tab.get("pane"), made.get("pane"), None):
            reply = replies[str(pane)] = chat("chat_state", pane=pane)
            if "error" not in reply and (pane or reply.get("pane")) not in exclude:
                return pane or reply.get("pane") or "focused"
            fresh = [p for p in reply.get("agent_panes") or [] if p not in exclude]
            if pane is None and len(fresh) == 1:
                return fresh[0]
        return None
    pane = wait(found, "a pane that shows the chat's agent view", 120)
    last = chat("chat_state")
    note("the chat tab and its pane", opened_result=made, tab={k: tab.get(k) for k in ("id", "kind", "pane", "agent", "agent_session")},
         pane=pane, without_pane=(last.get("error"), last.get("agent_panes")),
         replies={k: (v.get("error"), v.get("agent_panes"), v.get("pane")) for k, v in replies.items()})
    return None if pane == "focused" else pane, pane is not None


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
host_name = ssh("hostname")
note("key-only ssh reaches the host", host=opts.host, hostname=host_name, mac=socket.gethostname(),
     ok=not host_name.startswith("ERROR"))
note("listener on the port before the run", port=PORT, lsof=mac_listeners())
teardown = TagTeardown(opts.app)
teardown.install()
if os.path.exists(SOCKET):
    os.unlink(SOCKET)
app = subprocess.Popen([BINARY], env={
    "HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_NO_ACTIVATE": "1",
    "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_CONFIG_FILE": CONFIG,
    "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,860"},
    stdout=open(os.path.join(opts.out, "app.log"), "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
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
    provisional = sorted(set(workspaces()) - before - remote_workspace_ids())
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
    focused = lambda: (rpc("snapshot.get").get("topology") or {}).get("focus", {}).get("workspace")  # noqa: E731
    shown = wait(lambda: (lambda w: w if w and w in remote_workspace_ids() else None)(focused()), "a host workspace shown", 60)
    check("terminal", "T2", bool(shown), focused=described([focused()]))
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
          exe={o: DAEMON_EXE.get(o.rpartition(":")[2]) for o in owners})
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
    daemon = lambda p: owners[p] and all(is_host_daemon(o) for o in owners[p])  # noqa: E731
    check("browser", "B4", got.get("ws") == f"echo:ping-rs host={host_name}" and daemon("/ws"), started=started,
          ws=got.get("ws"), owners=owners["/ws"])
    sse = got.get("sse") or []
    check("browser", "B5", sse == [f"tick-{i} host={host_name}" for i in range(1, 6)] and daemon("/ticks"), sse=sse,
          errors=got.get("sseErrors"), owners=owners["/ticks"])
    big = got.get("big") or {}
    check("browser", "B6", big.get("len") == BIG_MB << 20 and big.get("sha") == expected and daemon("/big"), big=big,
          expected=expected, owners=owners["/big"])
    # B7: this Mac's own localhost:PORT in a local workspace, beside the host's in the Space.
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


@owns("C1", "C2", "C3")
def chat_lane():
    wrote = ssh(f"mkdir -p ~/.config/cmux/harnesses && test ! -e {HARNESS_FILE} && printf '%s\\n' 'id = \"{HARNESS}\"' "
                f"'name = \"rs-proof stand-in\"' 'family = \"rs-proof\"' 'command = \"/usr/bin/python3\"' 'args = [\"{REMOTE_DIR}/agent.py\"]' > {HARNESS_FILE} && chmod go-w {HARNESS_FILE} {REMOTE_DIR}/agent.py {REMOTE_DIR}/fake_agent.py")
    S["harness_written"] = not wrote.startswith("ERROR")
    note("the stand-in harness profile on the host", written=S["harness_written"], reply=wrote,
         profile=ssh(f"cat {HARNESS_FILE}"))
    # The chat's own pane in the Space's workspace: split the browser's pane down, open a chat there.
    panes_before = {t["pane"] for t in tabs(workspaces().get(S["ws"]))}
    bpane = next((t["pane"] for t in tabs(workspaces().get(S["ws"])) if t["id"] == S["browser"]), None)
    split = act("splitDown", {}, target={"kind": "pane", "id": bpane}, focus=False)
    new_pane = wait(lambda: next((t["pane"] for t in tabs(workspaces().get(S["ws"])) if t["pane"] not in panes_before), None),
                    "the split's new pane", 30)
    opened = act("palette.newAgentChat", {"cwd": REMOTE_DIR, "harness": HARNESS}, target={"kind": "pane", "id": new_pane})
    pane, shown = chat_pane_of(opened, S["ws"], set())
    S["chat_pane"] = pane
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
    check("chat", "C1", fields.get("host") == host_name and "agent.py" in on_host and fields.get("cwd") == REMOTE_DIR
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
    return [(carriers[r[1]], r) for r in tree if r[1] in carriers and "/ssh" in r[2].split()[0]]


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


def drop_carrier(label, after=None):
    """Ends the link's ssh by its pid, runs `after` at once (a Cmd-N), and keeps the drop's times in S["t5"]: `back`
    the seconds until the host terminal answers again (probe_back), `connected` until remote.machines reads the link
    connected again, `link_after_kill` what it read just after the kill."""
    carrier, ssh_proc = carrier_ssh()
    if not ssh_proc:
        raise RuntimeError(f"{label}: no ssh process of the link under the app")
    dropped = time.time()
    os.kill(ssh_proc[0], 15)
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


@owns("T5", "B8")
def outage():
    """The link drop: the ssh process of the carrier, ended by its pid, with a decoy on this Mac's PORT."""
    decoy, S["decoy_log"] = mac_static_server("DECOY-ON-THE-GUI-MAC")
    procs["decoy"] = decoy
    carrier, ssh_proc = carrier_ssh()
    note("the link's ssh process under the app", carrier=carrier and carrier[:2], ssh=ssh_proc and ssh_proc[:2])
    S["chat_working_at_drop"] = chat_state(S["chat_pane"]).get("isWorking") if S.get("chat_pane") else None
    dropped = S["dropped"] = time.time()
    os.kill(ssh_proc[0], 15)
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
    check("chat", "C4", ticks == list(range(1, S["ticks"] + 1)) and "RSPROOF-DONE" in text and S.get("chat_working_at_drop"),
          ticks=len(ticks), first_gap=next((i + 1 for i, n in enumerate(ticks) if n != i + 1), None), tail=text[-160:],
          working_at_drop=S.get("chat_working_at_drop"), log=str(chat("acp_log", pane=pane, limit=5))[:400])
    before = {t["id"] for t in all_tabs() if t.get("kind") == "browser"}
    mark = time.time()
    route = rpc("debug.terminal.links", {"route": S["chat_url"], "clear": True})
    chat_tab = next((t for w in workspaces().values() for t in tabs(w) if t.get("pane") == pane
                     and t.get("kind") not in ("terminal", "pty", "browser")), None)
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


@owns("C6")
def mixed_chat():
    """A terminal of the host in a workspace of this Mac, and New Chat beside it: the chat's agent runs on the host."""
    ws = S["local_ws"]
    before = {t["id"] for t in tabs(workspaces().get(ws))}
    pane = next((t["pane"] for t in tabs(workspaces().get(ws)) if t["id"] == S["local_term"]), None)
    here = act("remote.openTerminalHere", {"machine": (machine() or {}).get("id"), "direction": "right"},
               target={"kind": "pane", "id": pane}, focus=False)
    remote_tab = wait(lambda: next((t for t in tabs(workspaces().get(ws)) if t["id"] not in before
                                    and str(t["id"]).startswith("tab_")), None), "the host's terminal tab here", 30) or {}
    before = {t["id"] for t in tabs(workspaces().get(ws))}
    opened = act("palette.newAgentChat", {"cwd": REMOTE_DIR, "harness": HARNESS}, target={"kind": "pane", "id": remote_tab.get("pane")})
    reason = str(((opened.get("error") or {}).get("data") or {}).get("reason") or "")
    if reason.startswith("Update cmux on"):
        # The host's daemon lacks what this needs (missing_features: detached-conversations-v1, remote-terminal-tab-
        # split-v1): the app installs the published pin, not this build's daemon, so the run cannot reach it.
        row = machine() or {}
        record("chat", "C6", "UNVERIFIED", why="the host's daemon is the app's pinned release, which lacks this feature",
               refusal=reason, here=here, remote_tab=remote_tab, missing=row.get("missing_features"),
               host_daemon_status=row.get("status"), host_daemon_detail=row.get("detail"),
               host_daemon_version=row.get("daemon_version"), compatibility=row.get("compatibility"))
        return
    cpane, shown = chat_pane_of(opened, ws, before, exclude={S.get("chat_pane")})
    chat_tab = {"pane": cpane, "shown": shown}
    if not shown:
        raise RuntimeError("no pane shows the mixed chat's agent view: debug.agent_pane cannot drive it")
    wait(lambda: chat_state(cpane).get("connection"), "the chat page", 60)
    if not chat_state(cpane).get("sessionId"):
        note("mixed chat new_chat", reply=chat("new_chat", pane=cpane, harness=HARNESS, cwd=REMOTE_DIR))
    trust_then_session(cpane)
    path, word = f"{REMOTE_DIR}/mixed-edit.txt", f"mixed-{random.randint(10**5, 10**6)}"
    sent = chat("send_prompt", pane=cpane, text=f"rs-proof: {path} {word} 3 100 {PORT}")
    # Every assistant row: the agent's first words and its ticks are separate rows.
    replies = lambda: "".join(r.get("text") or "" for r in chat_state(cpane).get("transcript") or [] if r.get("kind") == "assistant")  # noqa: E731
    said = wait(lambda: (lambda t: t if "RSPROOF-DONE" in t else None)(replies()), "the mixed chat's turn", 60) or replies()
    fields = dict(re.findall(r"(host|pid|cwd)=(\S+)", said))
    on_host = ssh(f"ps -o pid=,args= -p {fields['pid']}") if fields.get("pid", "").isdigit() else ""
    content = ssh(f"cat {path}")
    check("chat", "C6", fields.get("host") == host_name and "agent.py" in on_host and content == word and not os.path.exists(path), here=here,
          remote_tab=remote_tab, opened=opened, chat_tab=chat_tab, sent=sent, said=said[:200], ps_on_host=on_host,
          host_file=content)


@owns("C7")
def chat_in_mac_workspace():
    """The Space's chat (its agent on the host) moved into This Mac's workspace: its localhost link must open the
    host's page, never this Mac's (the decoy on this Mac's PORT)."""
    ws = S["local_ws"]
    chat_tab = next((t for w in workspaces().values() for t in tabs(w) if t.get("pane") == S.get("chat_pane")
                     and t.get("kind") not in ("terminal", "pty", "browser")), None)
    if not chat_tab:
        record("chat", "C7", "UNVERIFIED", why="the Space's chat tab is not in the topology", pane=S.get("chat_pane"))
        return
    moved = act("tab.moveToWorkspace", {"workspace": ws}, target={"kind": "tab", "id": chat_tab["id"]}, focus=False)
    here = wait(lambda: next((t for t in tabs(workspaces().get(ws)) if t.get("kind") == chat_tab.get("kind")
                              and t["id"] not in (S.get("local_term"),)), None), "the chat tab in This Mac's workspace", 30)
    if not here:
        record("chat", "C7", "UNVERIFIED", why="no way to put the host's chat in This Mac's workspace on this build: "
               "tab.moveToWorkspace refuses (a session of another machine never binds to it), and New Chat there is C6, "
               "refused by the host's pinned daemon", reply=moved, chat_tab=chat_tab)
        return
    act("space.switch", {"space": "default"})
    act("tab.focus", target={"kind": "tab", "id": here["id"]})

    def pane_of():
        for key in (here.get("pane"), None):
            reply = chat("chat_state", pane=key)
            state = reply.get("result") if isinstance(reply.get("result"), dict) else reply
            if "error" not in reply and isinstance(state, dict) and state.get("sessionId") == S.get("chat_session"):
                return key or reply.get("pane") or state.get("pane")
        return None
    pane = wait(pane_of, "the moved chat's agent view", 60)
    if not pane:
        record("chat", "C7", "UNVERIFIED", why="no agent view shows the moved chat", reply=moved, tab=here,
               state=chat("chat_state", pane=here.get("pane")))
        return
    before = {t["id"] for t in all_tabs() if t.get("kind") == "browser"}
    decoy_before, mark = len(gets(S["decoy_log"])), time.time()
    click = chat("click", pane=pane, text=S["chat_url"])
    judged = ((click.get("result") if isinstance(click.get("result"), dict) else click) or {}).get("judged")
    opened = wait(lambda: next((t for t in all_tabs() if t.get("kind") == "browser" and t["id"] not in before), None),
                  "the moved chat's link tab", 30) or {}
    page = wait(lambda: (lambda s: s if "chat link host=" in s or "DECOY" in s else None)(page_text(opened.get("id"))),
                "the moved chat's link page", 30) or ""
    hops, by_daemon = daemon_hops(mark, "/chat-link")
    decoy_new = gets(S["decoy_log"])[decoy_before:]
    agent_alive = ssh(f"ps -o pid=,args= -p {S['agent_pid']}") if str(S.get("agent_pid", "")).isdigit() else ""
    check("chat", "C7", judged is True and f"chat link host={host_name}" in page and "DECOY" not in page and by_daemon
          and not decoy_new, judged=judged, moved=moved, chat_tab=here, pane=pane, session=S.get("chat_session"),
          agent_on_host=agent_alive, click=click, tab=opened, tab_workspace=described([opened.get("workspace")]),
          page=page[:160], hops=hops[-2:], decoy_gets=decoy_new[:3])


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


@owns("R5")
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

    def enter_and_cmd_n():
        # Entering an empty Space makes its first workspace by itself (T2's rule); counted apart from Cmd-N's.
        switched = act("space.switch", {"space": space})
        time.sleep(2)  # sleep-ok: an observation window, so the count after the switch is apart from Cmd-N's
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


def shown_before_press(on_host, got):
    """Whether the window showed the Space's first workspace before the press reached the app: the list read at the
    switch can be older than the press (the CLI starts as a process; an action waits for the app's turn). The app's log
    orders the window's reveals: another new workspace revealed before the press's own workspace's claim was shown at
    its press."""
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
    waiting = next((w.get("id") for w in focus if w.get("is_key")), first[0])  # the run's own window
    second = next((w for w in first if w != waiting), None)  # a second window an earlier run opened: reused
    if not second:
        act("newWindow")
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
        switched = act("space.switch", {"space": space})
        listed = sorted(set(workspaces()) - before)
        return {"switch": switched, "listed_at_press": listed, **press(space)}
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
          replies={k: v for k, v in got.items() if k != "listed_at_press"}, carrier=sample)
    act("space.switch", {"space": S["space"]})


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


try:
    only_reconnect = opts.lanes == "reconnect"
    if only_reconnect:
        ssh(f"mkdir -p {REMOTE_DIR}")  # the probe file's folder (the browser lane makes it otherwise)
    for step in ((setup_and_terminal, carrier_repeats, empty_space, empty_space_at_once, empty_space_cli_at_once, empty_space_close_then_new,
                  two_windows_one_waits, offline) if only_reconnect else
                 (setup_and_terminal, browser_lane, chat_lane, outage, browser_after, chat_after, mixed_chat,
                  chat_in_mac_workspace, carrier_repeats, empty_space, empty_space_at_once, empty_space_cli_at_once,
                  empty_space_close_then_new, two_windows_one_waits, offline)):
        step()
    t5_summary()
finally:
    stop(procs.get("decoy"))
    if str(S.get("server_pid", "")).isdigit():
        safe_print(ssh(f"kill {S['server_pid']}; true"), flush=True)
    with open(os.path.join(opts.out, "hop.jsonl"), "w") as f:
        f.write(ssh(f"cat {REMOTE_DIR}/hop.jsonl 2>/dev/null || true") + "\n")
    if S.get("harness_written"):
        ssh(f"rm -f {HARNESS_FILE}")
    if not opts.keep_host_files:
        ssh(f"rm -rf {REMOTE_DIR}")
    rpc("action.run", {"action": "quitEndSessions"})
    try:
        app.wait(timeout=30)
    except subprocess.TimeoutExpired:
        app.kill()  # the exact PID this script started
        app.wait()
    # The run's own host session stops (its topology stays for the tag's next run); the host's other sessions are not touched.
    safe_print(ssh(f"~/.local/bin/cmux-tui daemon stop --session {HOST_SESSION} --end-terminals 2>&1 | tail -2; true"), flush=True)
    teardown.end()

RAN = LANES if opts.lanes == "all" else {  # the checks this run judges
    "terminal": {cid: what for cid, what in LANES["terminal"].items() if cid in ("T1", "T2", "T3", "T4")},
    "reconnect": LANES["reconnect"]}
for name, checks in RAN.items():
    for cid in checks:
        verdict = results.get((name, cid), ("UNVERIFIED",))[0]
        safe_print(f"LANE {name:<8} {cid:<3} {verdict:<10} {checks[cid]}", flush=True)
bad = [(n, c) for n in RAN for c in RAN[n] if results.get((n, c), ("UNVERIFIED",))[0] != "PASS"]
safe_print(f"RESULT {'FAIL' if bad else 'PASS'} ({len(bad)} not passed)", flush=True)
sys.exit(1 if bad else 0)
