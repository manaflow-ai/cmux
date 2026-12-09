#!/usr/bin/env python3
"""GUI proof: an agent CLI without hooks, started in a terminal, raises the resume offer toast
("Install agent startup hook": Install, Never, close = Not now), and
Settings holds the same choices (Offer Resume for Other Agents, Never Offer Resume For; the Agent
integrations card's Ask switches are covered by webviews/src/pages/settings/agentIntegrations.test.tsx).

Launches the tagged app itself (no activation, a scratch cmux.json, an isolated Chief home). A
stand-in `agy` (a shell script that prints one line and waits) runs in the first terminal, so the
daemon sees a command start whose program word is `agy` (Antigravity). Nothing is installed: the
script never presses Install. It writes window shots to --out ($NX_CAPTURE, or the app's own
`window screenshot` on a host without a Screen Recording grant):

  1-terminal-agy.png    the main window after `agy` started (with the feature: the toast)
  2-settings-agents.png the Settings window on the resume rows (--setting)

Run it on a build before the feature too, for the before shots: it checks only that agy started,
the Settings window opened and both shots were taken.

Usage (nx-remote --needs gui --app-from-fleet cmux --tag T --ref SHA):
  agent-resume-offer-proof.py --app "$NX_APP" --tag "$NX_APP_TAG" --out "$NX_ARTIFACTS/LABEL"
Stop the app afterwards with "$NX_APP_STOP".
"""
import argparse, json, os, socket, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)

parser = argparse.ArgumentParser()
parser.add_argument("--app", required=True)
parser.add_argument("--tag", required=True)
parser.add_argument("--out", required=True)
parser.add_argument("--setting", default="sessions.askAgentResume",
                    help="the Settings row to open on (a build before the feature: sessions.resumeAgents)")
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)
SOCKET = f"/tmp/cmux-debug-{opts.tag}.sock"
SCRATCH = tempfile.mkdtemp(prefix=f"resumeoffer-{opts.tag}-")
CONFIG = os.path.join(SCRATCH, "cmux.json")
GHOSTTY = os.path.join(SCRATCH, "ghostty")
BIN = os.path.join(SCRATCH, "bin")
CLI = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "cmux-debug-cli.sh")
CAPTURE = os.environ.get("NX_CAPTURE")
failures = []


def check(ok, what):
    safe_print(("ok   " if ok else "FAIL ") + what, flush=True)
    if not ok:
        failures.append(what)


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
    except (OSError, ValueError) as error:
        return {"error": str(error)}
    return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}


def cli(*args):
    # The debug CLI finds the tag's bundled CLI under CMUX_DERIVED_DATA: point it at --app, so an app
    # that reload.sh did not build (a downloaded dev build) answers too.
    products = os.path.join(SCRATCH, "dd", "Build", "Products", "Debug")
    linked = os.path.join(products, f"cmux DEV {opts.tag}.app")
    if not os.path.lexists(linked):
        os.makedirs(products, exist_ok=True)
        os.symlink(os.path.abspath(opts.app), linked)
    env = dict(os.environ, CMUX_TAG=opts.tag, CMUX_DERIVED_DATA=os.path.join(SCRATCH, "dd"))
    done = subprocess.run([CLI, "--app-socket", SOCKET, *args], env=env, capture_output=True, text=True, timeout=60)
    safe_print("cli", " ".join(args)[:80], "->", done.returncode, (done.stdout + done.stderr).strip()[-200:], flush=True)
    return done


def wait(predicate, seconds, step=0.25):
    end = time.time() + seconds
    while time.time() < end:  # bounded wait for the live app
        try:
            value = predicate()
        except Exception:  # the app may not answer yet
            value = None
        if value:
            return value
        time.sleep(step)
    return None


def action(name, args=None):
    reply = rpc("action.run", {"action": name, "args": args or {}, "focus": True, "origin": "script"})
    safe_print("action", name, json.dumps(reply)[:200], flush=True)
    return reply


def focused_terminal():
    snap = rpc("snapshot.get") or {}
    topology = snap.get("topology") or snap
    tab_id = (topology.get("focus") or {}).get("tab")
    for ws in topology.get("workspaces") or []:
        for screen in ws.get("screens") or []:
            for pane in screen.get("panes") or []:
                for tab in pane.get("tabs") or []:
                    if tab.get("id") == tab_id:
                        return next((v for v in tab.values() if isinstance(v, str) and v.startswith("term_")), None)
    return None


def windows(pid):
    done = subprocess.run(["bash", CAPTURE, "windows", "--pid", str(pid)], capture_output=True, text=True, timeout=60)
    try:
        data = json.loads(done.stdout)
    except ValueError:
        return []
    found = []

    def walk(node):
        if isinstance(node, dict):
            if "window_id" in node:
                found.append(node)
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(data)
    return found


def shot(pid, name, window_id=None):
    out = os.path.join(opts.out, name)
    args = ["bash", CAPTURE, "shot", "--pid", str(pid), "--with-popups", "--out", out]
    if window_id is not None:
        args = ["bash", CAPTURE, "shot", "--pid", str(pid), "--window-id", str(window_id), "--out", out]
    done = subprocess.run(args, capture_output=True, text=True, timeout=120)
    safe_print("shot", name, done.returncode, (done.stdout + done.stderr).strip()[-300:], flush=True)
    if done.returncode != 0 or not os.path.exists(out):
        # No Screen Recording grant on the host: the app's own window image needs none.
        done = cli("window", "screenshot", "--out", out)
    check(done.returncode == 0 and os.path.exists(out), f"{name} is captured")


def screen_text(terminal):
    done = cli("terminal", terminal, "screen", "read")
    return done.stdout if done.returncode == 0 else ""


app = None
try:
    with open(CONFIG, "w") as f:
        json.dump({"appearance": {"theme": "Catppuccin Mocha"}}, f)
    open(GHOSTTY, "w").write("")
    os.makedirs(BIN)
    agy = os.path.join(BIN, "agy")
    with open(agy, "w") as f:
        f.write("#!/bin/sh\necho 'Antigravity CLI (stand-in for this proof)'\nread _\n")
    os.chmod(agy, 0o755)
    if os.path.exists(SOCKET):
        os.unlink(SOCKET)
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_SKIP_ONBOARDING": "1",
           "CMUX_NEXT_CONFIG_FILE": CONFIG, "CMUX_NEXT_GHOSTTY_CONFIG": GHOSTTY, "CMUX_NEXT_CHIEF_ISOLATED": "1",
           "CMUX_NEXT_CHIEF_HOME": os.path.join(SCRATCH, "chief"), "CMUX_NEXT_TEST_WINDOW_FRAME": "60,60,1000,640"}
    log_path = os.path.join(opts.out, "app.log")
    log = open(log_path, "a")
    app = subprocess.Popen([os.path.join(opts.app, "Contents/MacOS/cmux DEV")], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
    safe_print("launched pid", app.pid, flush=True)
    up = wait(lambda: os.path.exists(SOCKET) and "error" not in (rpc("snapshot.get") or {"error": 1}), 180)
    terminal = wait(focused_terminal, 20)
    if up and not terminal:
        # A first launch can open on Home (no terminal in front): a new workspace has one.
        action("workspace.newAtBottom")
        terminal = wait(focused_terminal, 30)
    with open(os.path.join(opts.out, "snapshot.json"), "w") as f:
        json.dump(rpc("snapshot.get"), f, indent=1)
    if not terminal:
        sys.exit(f"the tagged app did not come up with a terminal (socket answered: {bool(up)})")
    # The shell is ready when its prompt drew; then put the stand-in on PATH and clear the screen.
    wait(lambda: screen_text(terminal).strip(), 30, step=0.5)
    cli("terminal", terminal, "write", "--text", f"export PATH=\"{BIN}:$PATH\"; clear\n")
    cli("terminal", terminal, "write", "--text", "agy\n")
    check(bool(wait(lambda: "stand-in for this proof" in screen_text(terminal), 20, step=0.5)), "agy started in the terminal")
    # The offer travels daemon -> subscribe -> app; wait until the app lists the toast
    # (`debug.toast`) on two reads 0.5 s apart, so the shot shows it past its entrance. A build
    # before the feature never lists one.
    seen = []

    def offer_toast():
        listed = rpc("debug.toast") or {}
        with open(os.path.join(opts.out, "toasts.json"), "w") as f:
            json.dump(listed, f, indent=1)
        if "agentResumeOffer.antigravity" in json.dumps(listed):
            seen.append(True)
        return len(seen) >= 2

    check(bool(wait(offer_toast, 20, step=0.5)) or opts.setting != "sessions.askAgentResume",
          "the app lists the resume offer toast for Antigravity")
    if opts.setting == "sessions.askAgentResume":
        listed = [t for w in (rpc("debug.toast") or {}).get("windows", []) for t in w.get("toasts", [])
                  if t.get("id") == "agentResumeOffer.antigravity"]
        offer = listed[0] if listed else {}
        words = (offer.get("message"), offer.get("action"), offer.get("secondary"), offer.get("close"))
        check(words == ("Install agent startup hook", "Install", "Never", "Not now") and "Antigravity" in (offer.get("detail") or ""),
              f"the offer reads Install agent startup hook: Install, Never, Not now (got {words})")
    main = next((w for w in windows(app.pid) if w.get("is_on_screen") and w.get("title", "").startswith("cmux")), None)
    shot(app.pid, "1-terminal-agy.png", main.get("window_id") if main else None)

    # Settings opens as a page (cmux.settings): in its own window, or as a tab of the main window.
    # Wait until the page painted, then shoot the on-screen window that shows it.
    before = {w.get("window_id") for w in windows(app.pid) if w.get("is_on_screen")}
    action("openSettings", {"setting": opts.setting})

    def settings_painted():
        state = rpc("debug.page", {"page": "cmux.settings", "action": "state"}) or {}
        state = state.get("result", state) if isinstance(state, dict) else {}
        return state if isinstance(state, dict) and state.get("painted") else None

    painted = wait(settings_painted, 30, step=0.5)
    check(painted is not None, "the Settings page painted")
    on_screen = [w for w in windows(app.pid) if w.get("is_on_screen")]
    fresh = next((w for w in on_screen if w.get("window_id") not in before), None)
    target = fresh or (on_screen[0] if on_screen else None)
    if target is not None:
        shot(app.pid, "2-settings-agents.png", target.get("window_id"))
    with open(os.path.join(opts.out, "windows.json"), "w") as f:
        json.dump(windows(app.pid), f, indent=1)
finally:
    if app is not None:
        app.terminate()
        try:
            app.wait(timeout=20)
        except subprocess.TimeoutExpired:
            app.kill()
    safe_print(f"{len(failures)} failure(s)", flush=True)
sys.exit(1 if failures else 0)
