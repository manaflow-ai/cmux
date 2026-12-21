#!/usr/bin/env python3
"""Cold launches of a tagged DEBUG build's agent chat with the Metal transcript beside it (`CMUX_METAL_TRANSCRIPT=1`):
how long the Metal half stays covered or blank after the window shows, while React shows its saved picture.

The first launch opens a detached agent session (the bundled CLI, no prompt) as a tab and injects a fixture's records into it
(`debug.metal_transcript` `inject`), then quits through the app's quit path, which saves the chat's kept tail. Each
later launch restores that chat and reads `debug.metal_transcript` `state` once the Metal half drew: `first_content_ms`
(after the window showed), `blank_frame_ms` (how long the half showed nothing a reader saw), `place_how`, and
`place_steps` (ms after the seed: the tail, the reset with when the feed made it, the place, the frame).

Two arms, alternated on one host: `launch` (the build as it ships: the kept tails read before the first window,
AgentPaneMetalLaunchTails) and `queue` (`CMUX_METAL_TRANSCRIPT_LAUNCH_TAIL=0`: the seed's read handed back through the
main queue). Only processes of this job's own copy of the app are stopped, by exact PID or bundle path.

Usage: metal-cold-launch.py --job <cmux-ci job id> --tag <the build's tag> [--runs N] [--fixture mixed-40]
(`MTCL_APP_ZIP=PATH`: that downloaded artifact instead of fetching the job's; `NX_ARTIFACTS`: the output folder.)
"""
import argparse, glob, json, os, plistlib, signal, socket, statistics, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from live_build import fetch_build  # noqa: E402
from tag_teardown import TagTeardown  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--job", required=True)
parser.add_argument("--tag", required=True)
parser.add_argument("--runs", type=int, default=4, help="launches of each arm")
parser.add_argument("--fixture", default="mixed-40")
opts = parser.parse_args()
OUT = os.path.abspath(os.environ.get("NX_ARTIFACTS") or os.path.join(os.path.expanduser("~"), "metal-cold-launch"))
os.makedirs(OUT, exist_ok=True)
LOG = open(os.path.join(OUT, "cold.log"), "a")


def say(*parts):
    line = " ".join(str(p) for p in parts)
    print(line, flush=True)
    LOG.write(line + "\n")
    LOG.flush()


zip_path = os.environ.get("MTCL_APP_ZIP") or os.path.join(OUT, "app.zip")
if not os.path.exists(zip_path):
    fetch_build(opts.job, zip_path)
app_dir = os.path.join(OUT, "app")
if not os.path.isdir(app_dir):
    subprocess.run(["ditto", "-x", "-k", zip_path, app_dir], check=True)
APP = next(iter(glob.glob(os.path.join(app_dir, "*.app"))), None) or sys.exit("no .app in the artifact")
APP = os.path.realpath(APP)  # ps names the real path (/private/tmp, not /tmp)
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    info = plistlib.load(f)
BINARY = os.path.join(APP, "Contents/MacOS", info["CFBundleExecutable"])
say("app", APP, "bundle", info.get("CFBundleIdentifier"), "commit", info.get("CMUXCommit"))
# The control socket in the user's state folder (ControlSocketPath), else its old /tmp name.
SOCKET = next((p for p in (os.path.expanduser(f"~/.local/state/cmux-next/cmux-debug-{opts.tag}.sock"),)
               if os.path.isdir(os.path.dirname(p))), f"/tmp/cmux-debug-{opts.tag}.sock")
acpmux_directory = tempfile.TemporaryDirectory(prefix="mtcl-", dir=os.path.realpath("/tmp"))
HOME_ACP = acpmux_directory.name
ACP_SOCKET = os.path.join(HOME_ACP, "acp.sock")
config = os.path.join(OUT, "cmux.json")
with open(config, "w") as f:
    f.write("{}\n")


def rpc(method, params=None, timeout=30):
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(SOCKET)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 22)
            if not chunk:
                break
            buf += chunk
        conn.close()
        reply = json.loads(buf)
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def wait(predicate, seconds, step=0.25):
    deadline = time.time() + seconds
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(step)  # sleep-ok: a harness polling the app's socket, not app code
    return None


def chat_state():
    s = rpc("debug.agent_pane", {"action": "chat_state"}, timeout=5)
    if isinstance(s, dict) and isinstance(s.get("result"), str):
        try:
            s = json.loads(s["result"])
        except ValueError:
            return None
    return s if isinstance(s, dict) and s.get("sessionId") else None


class Launched:
    """The app `open` started in the console's GUI session (also from an ssh shell): found by its executable path."""

    def __init__(self):
        self.pid = wait(lambda: next((pid for pid, command in mine() if command.startswith(BINARY)), None), 30)

    def poll(self):
        return None if self.pid and alive(self.pid) else 0


def mine():
    out = subprocess.run(["ps", "-A", "-o", "pid=,command="], capture_output=True, text=True).stdout
    return [(int(p), c) for p, c in (line.strip().split(None, 1) for line in out.splitlines() if line.strip())
            if c.startswith(APP + "/")]


def alive(pid):
    return subprocess.run(["kill", "-0", str(pid)], capture_output=True).returncode == 0


def launch(extra):
    if os.path.exists(SOCKET):
        os.unlink(SOCKET)
    env = {"CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation",
           "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,900",
           "CMUX_NEXT_CONFIG_FILE": config, "ACPMUX_HOME": HOME_ACP, "ACPMUX_SOCKET": ACP_SOCKET,
           "CMUX_METAL_TRANSCRIPT": "1", **extra}
    command = ["/usr/bin/open", "-n", "-g", "-a", APP, "--stdout", os.path.join(OUT, "app.log"),
               "--stderr", os.path.join(OUT, "app.log")]
    for key, value in env.items():
        command += ["--env", f"{key}={value}"]
    subprocess.run(command, check=True, env={"HOME": os.path.expanduser("~"), "PATH": "/usr/bin:/bin"})
    app = Launched()
    if not app.pid or not wait(lambda: os.path.exists(SOCKET) and "error" not in (rpc("debug.focus") or {"error": 1}), 120):
        raise SystemExit("the app did not come up")
    return app


def quit_app(app):
    rpc("action.run", {"action": "quit", "wait": False}, timeout=10)
    if not wait(lambda: app.poll() is not None, 60, 0.5):
        say("quit did not end the app in 60 s: SIGTERM to", app.pid)
        os.kill(app.pid, signal.SIGTERM)  # the app this harness started, by its exact PID
        wait(lambda: app.poll() is not None, 30, 0.5)


def kept_tails():
    roots = glob.glob(os.path.expanduser("~/Library/Application Support/cmux-next/**/agent-chat-tails/*.json"), recursive=True)
    return [p for p in roots if opts.tag in p or info.get("CFBundleIdentifier", "") in p] or roots


def tail_events():
    """The newest kept tail's event count: the next launch reads that file."""
    tails = sorted(kept_tails(), key=os.path.getmtime)
    if not tails:
        return 0
    with open(tails[-1]) as f:
        return len(json.load(f).get("events", []))


def keep_fixture(app, session):
    """Inject the fixture and quit, so the kept tail the next launch reads holds its records. The daemon never saw
    them: its own replay of the session (after each launch's first frames) would otherwise leave the tail empty."""
    injected = rpc("debug.metal_transcript", {"action": "inject", "fixture": opts.fixture, "session": session})
    say("inject", json.dumps(injected)[:300])
    # The page draws the records and hands its tail over; the quit saves it to the tail disk.
    wait(lambda: (rpc("debug.metal_transcript", {"action": "state"}) or {}).get("first_content_ms"), 20)
    quit_app(app)
    events = tail_events()
    say("kept tail events", events)
    if events < 10:
        raise SystemExit("the quit kept no fixture tail: a relaunch would read none")


TEARDOWN = TagTeardown(APP, acpmux_home=HOME_ACP, acpmux_socket=ACP_SOCKET, log=say)
TEARDOWN.install()
results = {"launch": [], "queue": []}
try:
    app = launch({})
    # A chat with a session needs no prompt (a new chat's first prompt waits on a folder trust gesture): the
    # bundled CLI makes a detached session in this app's daemon and opens it as a tab.
    cli = os.path.join(APP, "Contents/Resources/bin/cmux")
    cli_env = {**os.environ, "CMUX_SOCKET_PATH": SOCKET, "ACPMUX_HOME": HOME_ACP, "ACPMUX_SOCKET": ACP_SOCKET}
    work = os.path.join(HOME_ACP, "work")
    os.makedirs(work, exist_ok=True)
    made = subprocess.run([cli, "agent", "new", "-m", "claude", "--name", "mtcl", "--cwd", work, "--detach",
                           "--machine", "local", "--json"], capture_output=True, text=True, env=cli_env, timeout=120)
    say("agent new", made.returncode, (made.stdout + made.stderr)[-300:])
    listed = subprocess.run([cli, "agent", "ls", "--json"], capture_output=True, text=True, env=cli_env, timeout=60)
    sessions = [s.get("sessionId") for s in json.loads(listed.stdout or "{}").get("sessions", []) if s.get("name") == "mtcl"]
    if not sessions:
        raise SystemExit("the CLI made no session: " + listed.stdout[-300:] + listed.stderr[-300:])
    opened = subprocess.run([cli, "agent", "open-tab", sessions[0], "--focus"], capture_output=True, text=True,
                            env=cli_env, timeout=60)
    say("open-tab", opened.returncode, (opened.stdout + opened.stderr)[-200:])
    chat = wait(lambda: (lambda c: c if c and c.get("sessionId") == sessions[0] else None)(chat_state()), 60, 0.5)
    if not chat:
        raise SystemExit("the opened session's chat did not show")
    session = chat["sessionId"]
    say("chat", session, "harness", chat.get("harness"))
    keep_fixture(app, session)
    for run in range(opts.runs):
        for arm in ("queue", "launch") if run % 2 == 0 else ("launch", "queue"):
            app = launch({"CMUX_METAL_TRANSCRIPT_LAUNCH_TAIL": "0"} if arm == "queue" else {})
            state = wait(lambda: (lambda s: s if s.get("first_content_ms") else None)(
                rpc("debug.metal_transcript", {"action": "state"}) or {}), 20) or {}
            time.sleep(2)  # sleep-ok: the observation window: the blank clock records the 2 s after content showed
            state = rpc("debug.metal_transcript", {"action": "state"}) or state
            row = {k: state.get(k) for k in ("first_content_ms", "first_place_ms", "blank_frame_ms", "blank_why",
                                             "place_how", "place_steps")}
            results[arm].append(row)
            say("RUN", run, arm, json.dumps(row))
            keep_fixture(app, session)
    for arm, rows in results.items():
        shown = [r["first_content_ms"][0]["after_window_shown"] for r in rows if r.get("first_content_ms")]
        blank = [max(r["blank_frame_ms"]) for r in rows if r.get("blank_frame_ms")]  # the chat's pane; -1 elsewhere
        say("SUMMARY", arm, "first content after window shown ms", shown,
            "median", statistics.median(shown) if shown else None, "blank ms", blank)
finally:
    TEARDOWN.end()
    with open(os.path.join(OUT, "report.json"), "w") as f:
        json.dump(results, f, indent=1)
