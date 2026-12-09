#!/usr/bin/env python3
"""Live proof: a Space on an SSH host (Remote Spaces S2, S3, S6, S7) against a real host.

  scripts/cmux-next/remote-space-ssh-live.py --tag <tag> --host <ssh destination> [--app PATH] [--out DIR] [--port N]

GUI host only (a tagged DEBUG build; never the person's own Mac). `--host` is an ssh destination that this
account reaches with key-only ssh (BatchMode); the script never edits keys or ssh config. It runs:

  S2  the app connects the host (`remote.connect`, installing its pinned cmux-tui there on a first connect),
      a new Space is bound to the host's session (default session + follow, as the Create a Space page's
      Computer row saves it), the window enters it, and Cmd-N (`newTab`) makes a workspace on the host's
      daemon: the terminal reports the host's hostname and a shell pid that runs on the host.
  S3  a dev server on the host prints `http://localhost:PORT/`; a Cmd-click on it (`debug.terminal.links`)
      opens a browser split whose page came from the host (the server's hop log names the host's cmux-tui
      daemon as the peer), and no listener for PORT exists on this Mac.
  S6  the ssh process of the link is ended by its recorded pid. While a decoy server answers PORT on this
      Mac, a reload shows an error page or the host's page, never the decoy. After the link is back the
      same shell pid runs on the host, the terminal still shows its earlier output, and a reload is served
      by the host again.
  S7  `remote.disconnect`: Cmd-N in the Space and New Workspace in Space are refused, no workspace or
      terminal starts on this Mac, and a page request gets the error page that names the host.

Artifacts (`--out`, default $NX_ARTIFACTS): app.log, steps.jsonl (every check with its evidence), hop.jsonl
(the host server's log). Exits 1 when a check fails. The app quits and the tag's daemons stop at the end; the
host's dev server and the remote daemon session stop by their exact pids.
"""
import argparse, json, os, plistlib, random, shlex, socket, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tag_teardown import TagTeardown  # noqa: E402
from safe_log import safe_print  # noqa: E402
from state_wait import wait_until  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
parser.add_argument("--host", required=True, help="ssh destination reached with key-only ssh")
parser.add_argument("--app", required=True, help="the tagged DEBUG .app")
parser.add_argument("--out", default=os.environ.get("NX_ARTIFACTS") or tempfile.mkdtemp(prefix="remote-space-"))
parser.add_argument("--port", type=int, default=0, help="dev server port (default: random 41000-48999)")
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)
SOCKET = f"/tmp/cmux-debug-{opts.tag}.sock"
PORT = opts.port or random.randint(41000, 48999)
HERE = os.path.dirname(os.path.abspath(__file__))
REMOTE_DIR = f"/tmp/rs-proof-{opts.tag}"
failures, steps = [], open(os.path.join(opts.out, "steps.jsonl"), "a")


def check(ok, what, **evidence):
    safe_print(("ok   " if ok else "FAIL ") + what + (f"  {json.dumps(evidence)[:600]}" if evidence else ""), flush=True)
    steps.write(json.dumps({"t": time.time(), "ok": bool(ok), "what": what, **evidence}) + "\n")
    steps.flush()
    if not ok:
        failures.append(what)
    return ok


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
    done = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
    return done.stdout.strip() if done.returncode == 0 else f"ERROR({done.returncode}): {done.stderr.strip()[-300:]}"


def machine():
    rows = rpc("remote.machines").get("machines") or []
    return next((m for m in rows if m.get("destination") == opts.host or m.get("name") == opts.host), None)


def workspaces():
    return {w.get("id"): w for w in (rpc("snapshot.get").get("topology") or {}).get("workspaces") or []}


def remote_workspace_ids():
    return {w.get("id") for w in ((machine() or {}).get("workspaces") or [])}


def tabs(workspace):
    return [tab | {"pane": pane.get("id")} for screen in (workspace or {}).get("screens") or []
            for pane in screen.get("panes") or [] for tab in pane.get("tabs") or []]


def terminal_text(tab_id):
    for window in rpc("debug.surfaces", {"text": True}).get("windows") or []:
        for pane in window.get("panes") or []:
            if pane.get("selected_tab") == tab_id:
                return pane.get("text") or (pane.get("surface") or {}).get("text") or ""
    return ""


def send(tab_id, text):
    return act("terminal.sendText", {"text": text}, target={"kind": "tab", "id": tab_id}, focus=False)


def page_text(tab_id):
    reply = rpc("browser.page.eval", {"tab": tab_id, "script": "document.title + '\\n' + document.body.innerText"})
    return reply.get("value") if isinstance(reply.get("value"), str) else ""


def hop_log():
    raw = ssh(f"cat {REMOTE_DIR}/hop.jsonl 2>/dev/null || true")
    return [json.loads(line) for line in raw.splitlines() if line.startswith("{")]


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


CLI_ENV = {}


def capture_cli_env():
    """The environment a local terminal of this app gets (its daemon's socket and state): the bundled `cmux` CLI
    reaches the same daemon with it. One local workspace prints it to a file."""
    path = os.path.join(SCRATCH, "terminal-env.txt")
    before = set(workspaces())
    act("newTab", {"focus": False})
    made = wait(lambda: sorted(set(workspaces()) - before), "a local workspace", 30) or []
    term = next((t["id"] for t in tabs(workspaces().get(made[0] if made else None))
                 if t.get("kind") in ("terminal", "pty")), None)
    if term:
        wait(lambda: terminal_text(term).strip(), "the local prompt", 20)
        send(term, f"env | grep -E '^(CMUX|TMPDIR)' > {path}.tmp && mv {path}.tmp {path}\n")
    wait(lambda: os.path.exists(path), "the terminal environment", 30)
    if os.path.exists(path):
        with open(path) as f:
            CLI_ENV.update(dict(line.rstrip("\n").split("=", 1) for line in f if "=" in line))
    return made, term


def cli(args):
    binary = os.path.join(opts.app, "Contents/Resources/bin/cmux")
    env = {"HOME": os.environ["HOME"], "PATH": "/usr/bin:/bin", **CLI_ENV}
    done = subprocess.run([binary, *args], capture_output=True, text=True, env=env, timeout=60)
    safe_print(f"cmux {' '.join(args)}: {done.returncode} {done.stdout.strip()[:300]} {done.stderr.strip()[:300]}", flush=True)
    return done.returncode, done.stdout.strip()[:300], done.stderr.strip()[:300]


def find_space(name):
    """The id of the space named `name`: `cmux room list --json` of the app's daemon."""
    code, out, _ = cli(["room", "list", "--json"])
    try:
        rows = json.loads(out) if code == 0 else []
    except ValueError:
        rows = []
    rows = rows.get("rooms") or rows.get("profiles") or [] if isinstance(rows, dict) else rows
    return next((r.get("id") for r in rows if isinstance(r, dict) and r.get("name") == name), None)


def local_terminals():
    remote = remote_workspace_ids()
    return sorted(t["id"] for wid, w in workspaces().items() if wid not in remote
                  for t in tabs(w) if t.get("kind") in ("terminal", "pty"))


with open(os.path.join(opts.app, "Contents/Info.plist"), "rb") as f:
    BINARY = os.path.join(opts.app, "Contents/MacOS", plistlib.load(f)["CFBundleExecutable"])
SCRATCH = tempfile.mkdtemp(prefix=f"remote-space-{opts.tag}-")
CONFIG = os.path.join(SCRATCH, "cmux.json")
with open(CONFIG, "w") as f:
    f.write("{}\n")
host_name = ssh("hostname")
check(not host_name.startswith("ERROR"), "key-only ssh reaches the host", host=opts.host, hostname=host_name,
      mac=socket.gethostname())
check(mac_listeners() == "", f"no listener on port {PORT} on this Mac before the run", port=PORT)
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
decoy = None
remote_pids = {}
try:
    check(bool(wait(lambda: os.path.exists(SOCKET) and "error" not in rpc("debug.focus"), "app socket", 180)), "app socket")
    if not wait(lambda: rpc("debug.focus").get("windows"), "a window", 20):
        act("newWindow")
    check(bool(wait(lambda: rpc("debug.focus").get("windows"), "a window", 60)), "a window")
    local_ws, local_term = capture_cli_env()
    check(bool(CLI_ENV), "a local terminal gives the daemon environment for the bundled CLI", keys=sorted(CLI_ENV),
          workspace=local_ws)

    # S2: connect the host through the app's own path (install its pinned cmux-tui on a first connect).
    act("remote.connect", {"destination": opts.host})
    row = wait(machine, "the host's machine row", 60)
    check(bool(row), "remote.connect lists the host", machine=row)
    if row and not row.get("session_id"):
        if wait(lambda: (machine() or {}).get("session_id"), "connected", 45) is None:
            act("remote.install", {"confirm": True}, target={"kind": "machine", "id": row["id"]})
    session = wait(lambda: (machine() or {}).get("session_id"), "the host daemon's session id", 600)
    row = machine() or {}
    check(bool(session), "the host's daemon is connected and reports its session id", session=session,
          status=row.get("status"), link=row.get("link"), version=row.get("daemon_version"),
          compatibility=row.get("compatibility"), missing=row.get("missing_features"))
    remote_daemon = ssh("ps -eo pid=,args= | grep -F 'cmux-tui' | grep -v grep | head -5")
    check("cmux-tui" in remote_daemon, "a cmux-tui daemon runs on the host", ps=remote_daemon)

    # The Space and its computer: the same two daemon writes the Create a Space page's Computer row makes
    # (RemoteSpaceCoordinator.bind: update-profile default_session_id, set-profile-follows).
    before = set(workspaces())
    act("space.new", {"name": f"rs-proof {opts.tag}"}, focus=False)
    space = wait(lambda: find_space(f"rs-proof {opts.tag}"), "the new space", 20)
    check(bool(space), "space.new made the Space", space=space)
    made_local = sorted(set(workspaces()) - before - remote_workspace_ids())
    check(True, "workspaces space.new made on this Mac (the composer closes such a provisional one)", made=made_local)
    # No action or CLI verb binds a Space to a computer (only the composer page's Create does), so the bind
    # is the daemon CLI `room update --default-session` run as a terminal of this app's own daemon runs it.
    bound = cli(["room", space, "update", "--default-session", session])
    followed = cli(["room", space, "follow", "--sessions", session])
    profile = cli(["room", "list", "--json"])
    check(bound[0] == 0 and followed[0] == 0, "the Space's default computer is the host's session", update=bound,
          follow=followed, profile=profile)
    remote_before = remote_workspace_ids()
    act("space.switch", {"space": space})
    first = wait(lambda: sorted(remote_workspace_ids() - remote_before), "a workspace on the host after entering", 60)
    check(bool(first), "entering the Space shows a workspace on the host's daemon (S2)", workspaces=first)
    remote_before = remote_workspace_ids()
    local_before = local_terminals()
    act("newTab", {"focus": True})
    made = wait(lambda: sorted(remote_workspace_ids() - remote_before), "Cmd-N's workspace on the host", 60)
    check(bool(made), "Cmd-N in the Space makes the workspace on the host's daemon (S2)", workspaces=made)
    check(local_terminals() == local_before, "Cmd-N started no terminal on this Mac", local=local_terminals())
    ws = workspaces().get((made or [None])[0])
    term = next((t["id"] for t in tabs(ws) if t.get("kind") in ("terminal", "pty")), None)
    check(bool(term), "the host workspace has a terminal", tab=term)
    marker = f"RSPROOF-{random.randint(10**5, 10**6)}"
    send(term, f"printf '{marker} host=%s pid=%s\\n' \"$(hostname)\" \"$$\"\n")
    line = wait(lambda: next((l for l in terminal_text(term).splitlines() if l.startswith(marker)), None), "marker", 30)
    fields = dict(part.split("=", 1) for part in (line or "").split()[1:] if "=" in part)
    shell_pid = fields.get("pid")
    on_host = ssh(f"ps -o pid=,ppid=,comm= -p {shell_pid}") if shell_pid else ""
    check(fields.get("host") == host_name and bool(on_host) and not on_host.startswith("ERROR"),
          "the terminal's shell runs on the host (hostname and pid seen on the host)", line=line, ps_on_host=on_host)

    # S3: a dev server on the host; Cmd-click its link; the page comes from the host through its daemon.
    ssh(f"mkdir -p {REMOTE_DIR}/www")
    for name in ("devserver.py", "linuxsockets.py", "macsockets.py"):
        subprocess.run(["scp", "-q", "-o", "BatchMode=yes", os.path.join(HERE, "proxy-demo", name),
                        f"{opts.host}:{REMOTE_DIR}/{name}"], check=True, timeout=60)
    send(term, f"python3 {REMOTE_DIR}/devserver.py --port {PORT} --root {REMOTE_DIR}/www --hop-log {REMOTE_DIR}/hop.jsonl "
               f"2>{REMOTE_DIR}/server.log & echo $! > {REMOTE_DIR}/server.pid; echo http://localhost:{PORT}/\n")
    healthy = wait(lambda: ssh(f"curl -s -m 2 http://127.0.0.1:{PORT}/healthz") == "ok", "dev server up", 30)
    remote_pids["server"] = ssh(f"cat {REMOTE_DIR}/server.pid")
    check(bool(healthy), "the dev server answers on the host's loopback", pid=remote_pids["server"])
    rpc("debug.terminal.links", {"clear": True})
    click = rpc("debug.terminal.links", {"open": f"http://localhost:{PORT}/", "tab": term})
    browser = wait(lambda: next((t for t in tabs(workspaces().get(made[0])) if t.get("kind") == "browser"), None),
                   "a browser tab in the workspace", 30)
    check(bool(browser) and browser.get("pane") != next((t["pane"] for t in tabs(workspaces().get(made[0])) if t["id"] == term), None),
          "the Cmd-click opened a browser split beside the terminal", click=click, browser=browser)
    bid = (browser or {}).get("id")
    text = wait(lambda: (lambda s: s if "through the workspace proxy" in s or "direct" in s else None)(page_text(bid)),
                "the page's hop line", 45) or page_text(bid)
    hops = [h for h in hop_log() if h.get("path") in ("/", "/hop")]
    owners = sorted({h.get("owner") or "none" for h in hops})
    daemon_pid = (owners[0].rpartition(":")[2] if owners and owners[0] != "none" else "")
    daemon_ps = ssh(f"ps -o pid=,args= -p {daemon_pid}") if daemon_pid.isdigit() else ""
    check(bool(hops) and all(o.startswith("cmux-tui") for o in owners) and "cmux-tui" in daemon_ps,
          "the host's server saw only the host's cmux-tui daemon as the peer (S3)", owners=owners, daemon=daemon_ps,
          page=text[:300])
    check("cmux proxy demo" in text and "through the workspace proxy" in text, "the page content came from the host (S3)",
          page=text[:300])
    check(mac_listeners() == "", f"no listener for {PORT} on this Mac (S3)", lsof=mac_listeners())
    rpc("debug.terminal.links", {"open": f"http://localhost:{PORT}/", "tab": term})
    count = len([t for t in tabs(workspaces().get(made[0])) if t.get("kind") == "browser"])
    check(count == 1, "a second Cmd-click on the same URL opens no second tab (S3)", browser_tabs=count)
    check(True, "proxy report after S3", report=rpc("debug.remote-localhost"))

    # S6: drop the link (the ssh process of its carrier, by recorded pid) with a decoy on this Mac's PORT.
    decoy_log = os.path.join(opts.out, "decoy.log")
    decoy = subprocess.Popen([sys.executable, "-m", "http.server", str(PORT), "--bind", "127.0.0.1",
                              "--directory", SCRATCH], stdout=open(decoy_log, "w"), stderr=subprocess.STDOUT)
    with open(os.path.join(SCRATCH, "index.html"), "w") as f:
        f.write("DECOY-ON-THE-GUI-MAC\n")
    wait(lambda: mac_listeners() != "", "decoy listens", 10)
    tree = descendants(app.pid)
    carrier = next((r for r in tree if " remote connect " in f" {r[2]} " and opts.host in r[2]), None)
    ssh_proc = next((r for r in tree if carrier and r[1] == carrier[0] and "/ssh" in r[2].split()[0]), None)
    check(bool(ssh_proc), "found the link's ssh process under the app", carrier=carrier and carrier[:2], ssh=ssh_proc and ssh_proc[:2])
    if ssh_proc:
        dropped_at = time.time()
        os.kill(ssh_proc[0], 15)
        down = wait(lambda: (machine() or {}).get("link") not in ("connected", "Connected", None) and machine(),
                    "the link leaves connected", 20)
        rpc("browser.page.reload", {"tab": bid})
        outage = wait(lambda: page_text(bid) or None, "a page during the outage", 20) or ""
        check("DECOY-ON-THE-GUI-MAC" not in outage, "during the outage the page never came from this Mac (S6)",
              link=(down or {}).get("link"), page=outage[:300], seconds=round(time.time() - dropped_at, 1))
        back = wait(lambda: (machine() or {}).get("session_id") and "onnected" in str((machine() or {}).get("link")) and machine(),
                    "the link back", 180)
        check(bool(back), "the link reconnects (S6)", link=(back or {}).get("link"), seconds=round(time.time() - dropped_at, 1))
        alive = ssh(f"ps -o pid=,comm= -p {shell_pid}")
        check(bool(alive) and not alive.startswith("ERROR"), "the same shell still runs on the host (S6)", ps=alive)
        check(bool(wait(lambda: marker in terminal_text(term), "scrollback", 30)), "the terminal still shows its earlier output (S6)")
        mark = time.time()
        rpc("browser.page.reload", {"tab": bid})
        again = wait(lambda: (lambda s: s if "through the workspace proxy" in s else None)(page_text(bid)), "reloaded page", 45)
        fresh = [h for h in hop_log() if h.get("t", 0) >= mark - 2]
        check(bool(again) and fresh and all((h.get("owner") or "").startswith("cmux-tui") for h in fresh),
              "after the reconnect the page loads from the host again (S6)", hops=fresh[-3:], page=(again or "")[:200])

    # S7: the host offline: Cmd-N and New Workspace in Space are refused; nothing starts on this Mac.
    row = machine() or {}
    act("remote.disconnect", target={"kind": "machine", "id": row.get("id")})
    offline = wait(lambda: not (machine() or {}).get("session_id") or "onnected" not in str((machine() or {}).get("link")),
                   "offline", 30)
    check(bool(offline), "remote.disconnect takes the host offline", machine=machine())
    local_before, all_before = local_terminals(), set(workspaces())
    refused = act("newTab", {"focus": True})
    in_space = act("space.newWorkspace", {"space": space})
    time.sleep(3)  # sleep-ok: an observation window; the checks after it assert that nothing started
    started = sorted(set(workspaces()) - all_before - remote_workspace_ids())
    check("not connected" in json.dumps(refused).lower(), "Cmd-N in the offline Space is refused with not connected (S7)",
          reply=refused)
    check(not started and local_terminals() == local_before, "nothing started on this Mac (S7)",
          new_local_workspaces=started, space_new_workspace=in_space, link=(machine() or {}).get("link"))
    rpc("browser.page.reload", {"tab": bid})
    page = wait(lambda: (lambda s: s if s and "cmux proxy demo" not in s else None)(page_text(bid)), "offline page", 20) or page_text(bid)
    check("DECOY-ON-THE-GUI-MAC" not in page and (host_name in page or opts.host in page or (row.get("name") or "?") in page),
          "an offline page request gets the error page naming the host, never this Mac's localhost (S7)", page=page[:400])
    decoy.terminate()
    decoy.wait(timeout=10)
    with open(decoy_log) as f:
        hits = [line for line in f if "GET" in line]
    check(not hits, "the decoy on this Mac's port saw no request in the whole run", hits=hits[:5])
finally:
    if decoy and decoy.poll() is None:
        decoy.terminate()
    if remote_pids.get("server", "").isdigit():
        safe_print(ssh(f"kill {remote_pids['server']}; true"), flush=True)
    log = ssh(f"cat {REMOTE_DIR}/hop.jsonl 2>/dev/null || true")
    with open(os.path.join(opts.out, "hop.jsonl"), "w") as f:
        f.write(log + "\n")
    rpc("action.run", {"action": "quitEndSessions"})
    try:
        app.wait(timeout=30)
    except subprocess.TimeoutExpired:
        app.kill()  # the exact PID this script started
        app.wait()
    teardown.end()

safe_print(f"RESULT {'FAIL' if failures else 'PASS'} ({len(failures)} failed)", flush=True)
sys.exit(1 if failures else 0)
