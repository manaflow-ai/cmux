#!/usr/bin/env python3
"""HTTP sign-in sheet and certificate interstitial in a WebKit tab (live check, cx-d0d.21).

Starts two local servers on 127.0.0.1: HTTPS with a fresh self-signed
certificate, and HTTP with basic auth (user "ada", a random password). Launches
the tagged app (no activation, automation socket) once per theme, opens each
URL in a WebKit tab (`action.run openBrowser.webkit`), and writes window
snapshots: the interstitial (Back to Safety, Proceed hidden), the sign-in sheet
with "Remember password", and the page after sign-in. The second launch checks
that the remembered password signs in again without a sheet.

  scripts/cmux-next/browser-challenges-live.py --tag <tag> [--out DIR]

Run it only on a fleet GUI host (it opens a window). Exit 1 on any failure.
"""
import argparse, base64, glob, hashlib, http.server, json, os, plistlib, secrets, socket, ssl, subprocess, sys, tempfile, threading, time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from state_wait import wait_stable, wait_until, StateWaitTimeout  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
parser.add_argument("--out", default=os.environ.get("NX_ARTIFACTS") or tempfile.mkdtemp(prefix="browser-challenges-"))
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)

APP = next(iter(sorted(glob.glob(os.path.expanduser(
    f"~/Library/Developer/Xcode/DerivedData/cmux-{opts.tag}/Build/Products/Debug/cmux DEV {opts.tag}.app")))), None)
if not APP:
    sys.exit(f"no tagged app for {opts.tag}")
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    BINARY = os.path.join(APP, "Contents/MacOS", plistlib.load(f)["CFBundleExecutable"])
SOCKET = f"/tmp/cmux-debug-{opts.tag}.sock"
TMP = os.environ.get("TMPDIR", "/tmp")
WORK = tempfile.mkdtemp(prefix="browser-challenges-srv-")
PASSWORD = secrets.token_hex(8)
failures, notes = [], []


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Page(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def page(self, text):
        body = f"<html><body style='font:20px -apple-system'>{text}</body></html>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Secure(Page):
    def do_GET(self):
        self.page("self-signed page")


REQUESTS = []


class Basic(Page):
    def do_GET(self):
        want = "Basic " + base64.b64encode(f"ada:{PASSWORD}".encode()).decode()
        REQUESTS.append({"t": round(time.time(), 2), "port": self.server.server_address[1], "path": self.path,
                         "auth": "none" if not self.headers.get("Authorization") else
                                 ("right" if self.headers.get("Authorization") == want else "wrong")})
        if self.headers.get("Authorization") == want:
            self.page("signed in as ada")
            return
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="cmux test"')
        self.send_header("Content-Length", "0")
        self.end_headers()


def serve(handler, port, tls=False):
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
    if tls:
        cert, key = os.path.join(WORK, "cert.pem"), os.path.join(WORK, "key.pem")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost",
                        "-keyout", key, "-out", cert], check=True, capture_output=True)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def rpc(method, params=None):
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(60)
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
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def wait(predicate, seconds, step=0.5):
    deadline = time.time() + seconds
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(step)
    return None


def snap(name, window=None):
    path = os.path.join(opts.out, f"{name}.png")
    reply = rpc("debug.window_snapshot", {"path": path, **({"window": window} if window is not None else {})})
    if not os.path.exists(path):
        failures.append(f"snapshot {name}: {json.dumps(reply)[:300]}")
    return path


def window_hash():
    """A hash of the main window's pixels (debug.window_snapshot), or None where it cannot snapshot."""
    path = os.path.join(WORK, "settle.png")
    if os.path.exists(path):
        os.unlink(path)
    rpc("debug.window_snapshot", {"path": path})
    return hashlib.sha1(open(path, "rb").read()).hexdigest() if os.path.exists(path) else None


def drawn(what):
    """Until the window's pixels stop changing; a timeout is a note (the snapshot after it is the evidence)."""
    try:
        wait_stable(window_hash, what, timeout=20, interval=0.2, reads=3)
    except StateWaitTimeout:
        notes.append({"settle": f"{what} did not settle in 20 s"})


def topology():
    return (rpc("snapshot.get") or {}).get("topology") or {}


def action(name, args=None):
    # focus: true, so user-origin view changes are allowed (a fresh tag shows Home).
    return rpc("action.run", {"action": name, "args": args or {}, "focus": True})


def open_webkit(url):
    return action("openBrowser.webkit", {"url": url})


def auth_dialog():
    dialogs = (rpc("debug.dialog") or {}).get("dialogs") or []
    return next((d for d in dialogs if d.get("identifier") == "browser.dialog.httpAuth" and d.get("visible")), None)


def run(theme, basic_port, remembered_port=None):
    config = os.path.join(opts.out, f"cmux-{theme.replace(' ', '-')}.json")
    with open(config, "w") as f:
        json.dump({"appearance": {"theme": theme}}, f)
    if os.path.exists(SOCKET):
        os.unlink(SOCKET)
    log = open(os.path.join(opts.out, "app.log"), "a")
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": TMP, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
           "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_TEST_WINDOW_SCREEN": "last",
           "CMUX_NEXT_CONFIG_FILE": config, "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1100,760"}
    # LaunchServices starts the app in the GUI login session, whose Keychain
    # is unlocked (an app started from an ssh job cannot write the Keychain).
    launch = ["open", "-n", "-a", APP, "--stdout", log.name, "--stderr", log.name]
    for key, value in env.items():
        if key.startswith("CMUX_NEXT_"):
            launch += ["--env", f"{key}={value}"]
    subprocess.run(launch, check=True)
    tag = theme.split()[-1].lower()
    try:
        if not wait(lambda: os.path.exists(SOCKET) and "error" not in (rpc("debug.focus") or {"error": 1}), 90):
            failures.append(f"{theme}: tagged app did not come up")
            return
        # A workspace of its own (`newTab` is New Workspace): Home has no pane for a tab.
        notes.append({"theme": theme, "workspace": action("newTab")})
        # Until the new workspace has a focused pane for the tab.
        if not wait_until(lambda: (topology().get("focus") or {}).get("pane"), "the new workspace's pane", timeout=20,
                          interval=0.25, raise_on_timeout=False):
            notes.append({"theme": theme, "settle": "no focused pane 20 s after newTab"})
        before = json.dumps(topology(), sort_keys=True)
        notes.append({"theme": theme, "open": open_webkit(f"https://localhost:{SECURE_PORT}/")})
        # Until the tab opened and the interstitial drew: the topology changed, then the window's pixels settle.
        wait_until(lambda: json.dumps(topology(), sort_keys=True) != before, "the self-signed page's tab", timeout=20,
                   interval=0.25, raise_on_timeout=False)
        drawn(f"{theme}: the certificate interstitial")
        snap(f"interstitial-{tag}")
        if remembered_port:
            # The previous run checked "Remember password" for this server and its
            # tab is restored: it must sign in without a sheet.
            started = time.time()
            if not wait(lambda: any(r["port"] == remembered_port and r["auth"] == "right" and r["t"] >= started - 30
                                    for r in REQUESTS), 20):
                failures.append(f"{theme}: the remembered password was not sent after a relaunch")
            if auth_dialog():
                failures.append(f"{theme}: a sign-in sheet asked again for the remembered server")
        notes.append({"theme": theme, "open": open_webkit(f"http://localhost:{basic_port}/")})
        dialog = wait(auth_dialog, 30)
        if not dialog:
            failures.append(f"{theme}: no sign-in sheet")
            return
        values = dialog.get("values") or {}
        if values.get("remember") is not False:
            failures.append(f"{theme}: Remember is not an unchecked box: {values}")
        if dialog.get("scope") == "app":
            failures.append(f"{theme}: the sign-in sheet is app-modal")
        notes.append({"theme": theme, "dialog": {k: dialog.get(k) for k in ("title", "scope", "lines")}})
        rpc("debug.dialog", {"id": dialog["id"], "set": {"user": "ada", "password": PASSWORD, "remember": True}})
        snap(f"signin-sheet-{tag}")
        # The sheet is a child window, which a main-window snapshot leaves out.
        windows = (rpc("debug.window_list") or {}).get("windows") or []
        notes.append({"theme": theme, "windows": windows})
        children = [w for w in windows if w.get("parent") is not None and w.get("visible")]
        for index, window in enumerate(children):
            snap(f"signin-sheet-window-{tag}-{index}", window=window.get("id"))
        if not children:
            failures.append(f"{theme}: no visible child window for the sign-in sheet")
        pressed = time.time()
        rpc("debug.dialog", {"id": dialog["id"], "press": "sign-in"})
        # Until the page asked again with credentials, then the window (and a returning sheet, if any) settles.
        if not wait(lambda: any(r["port"] == basic_port and r["auth"] != "none" and r["t"] >= pressed - 1 for r in REQUESTS), 20, 0.1):
            notes.append({"theme": theme, "settle": "no request with credentials 20 s after sign-in"})
        drawn(f"{theme}: the page after sign-in")
        again = auth_dialog()
        notes.append({"theme": theme, "after_sign_in": rpc("debug.dialog"), "requests": list(REQUESTS)})
        if again:
            failures.append(f"{theme}: the sign-in sheet came back after a correct password: {json.dumps(again)[:400]}")
        snap(f"signed-in-{tag}")
    finally:
        rpc("action.run", {"action": "quitEndSessions"})
        if not wait(lambda: "error" in (rpc("debug.focus") or {"error": 1}), 40):
            failures.append(f"{theme}: the tagged app did not quit")


def keychain_item_exists():
    """The remembered sign-in item, by attributes only (never the secret)."""
    with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
        bundle = plistlib.load(f)["CFBundleIdentifier"]
    found = subprocess.run(["security", "find-generic-password", "-s", f"{bundle}.browser-http-auth"],
                           capture_output=True, text=True)
    return found.returncode == 0


SECURE_PORT, DARK_PORT, LIGHT_PORT = free_port(), free_port(), free_port()
servers = [serve(Secure, SECURE_PORT, tls=True), serve(Basic, DARK_PORT), serve(Basic, LIGHT_PORT)]
try:
    run("Builtin Dark", DARK_PORT)
    if not keychain_item_exists():
        failures.append("Remember password saved no Keychain item")
    run("Builtin Light", LIGHT_PORT, remembered_port=DARK_PORT)
finally:
    for server in servers:
        server.shutdown()
    # Remove the test logins this run remembered (one item per server).
    with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
        service = plistlib.load(f)["CFBundleIdentifier"] + ".browser-http-auth"
    for _ in range(8):
        if subprocess.run(["security", "delete-generic-password", "-s", service], capture_output=True).returncode != 0:
            break
with open(os.path.join(opts.out, "browser-challenges-live.json"), "w") as f:
    json.dump({"pass": not failures, "failures": failures, "notes": notes}, f, indent=1)
for failure in failures:
    print(f"FAIL {failure}")
print("PASS" if not failures else "FAIL", f"(evidence {opts.out})")
sys.exit(0 if not failures else 1)
