"""pair-e2e's move leg: Move to <machine>, Mac to Mac over the hub, end to end in two running apps (cmux#78245).

Leo, 2026-12-08: "do we want to eb able to do mac to mac transfers? i kinda almost feel like we should."
On with the trailer `Pair-E2E-Move: 1` on the commit under test (`cmux-ci run --class simulator --script
scripts/ci/cmux-next-ios-sim.sh --sign-in agent --arg pair-e2e --ref SHA`); the step script and the controller's
pair-e2e words are reviewed-only, as for `Pair-E2E-Screens`. The phone is not used.

1. A is the rig's tagged Mac app, signed in with the step's agent session. B is a copy of it under a second tag of
   this run (its own bundle id, control socket, acpmux daemon and hub machine), signed in to the same account (the
   step's agent session, or the CI auth profile's email and password on a VM run).
   A tagged build enrolls in the hub as `<host>-<tag>` (acpmux cli/cloud_join/enroll.rs enroll_name), so A and B are
   two of the account's machines, as two Macs are.
2. Both daemons enroll; A's `acpmux machine ls` lists B and B's lists A.
3. A starts a chat on the acpmux test agent (fake_agent.py as harness `movefake`), one turn of history, then a
   long `ticking:` turn, and while it streams A runs `agent.moveToMachine` on the chat's tab with B as the
   machine: the action the Move to <machine> menu items run.
4. Passes when B's acpmux holds the chat with A's history (the first turn's marker) and its transfer record, and A's
   copy is fenced as moved; then the chat moves back (B's own `agent.moveToMachine` when B shows the chat in a tab,
   else B's `acpmux session move --machine A`, the command that action runs) and A holds it again with both.
5. Window shots of both apps at each stage (screens/move-*.png), and frames of both every 2 s through the moves
   joined into move.mp4 where ffmpeg is on the Mac.
"""
import glob
import json
import os
import plistlib
import re
import secrets
import shutil
import socket
import subprocess
import tempfile
import threading
import time

HARNESS = "movefake"
HARNESS_DIRS = ("cmux-next", "cmux")
TICKS = "ticking:400:150"  # a word every 150 ms for a minute: the turn the move cuts
PLATFORMS = {"production": "https://cmux-platform-production.debussy.workers.dev",
             "staging": "https://cmux-platform-staging.debussy.workers.dev",
             "development": "https://cmux-platform-development.debussy.workers.dev"}
TRANSFER_RECORDS = ("transfer_out", "transferred", "transferred_in", "moved", "transfer_aborted")


def _wait_for(fn, seconds, every=2.0):
    deadline = time.monotonic() + seconds
    while True:
        value = fn()
        if value or time.monotonic() > deadline:
            return value
        time.sleep(every)


def second_tag(tag):
    """B's tag: still this run's own (OWN_TAG `iospair-<hex>-<pid>`), and neither tag contains the other."""
    m = re.fullmatch(r"(iospair-[0-9a-f]+)-(\d+)", tag)
    if not m:
        raise RuntimeError(f"the rig's tag {tag!r} is not iospair-<hex>-<pid>")
    return f"{m.group(1)}b-{m.group(2)}"


def _swap(value, old, new):
    if isinstance(value, str):
        return value.replace(old, new)
    if isinstance(value, list):
        return [_swap(v, old, new) for v in value]
    if isinstance(value, dict):
        return {k: _swap(v, old, new) for k, v in value.items()}
    return value


def make_copy(app, tag, tag_b, work):
    """B: a clone of A's bundle whose Info.plist names tag_b wherever it named the tag (bundle id, LSEnvironment's
    tag, socket and paths), signed ad hoc again, as reload.sh signs A."""
    dest = os.path.join(work, "move-b", os.path.basename(app).replace(tag, tag_b) or "move-b.app")
    shutil.rmtree(os.path.dirname(dest), ignore_errors=True)
    os.makedirs(os.path.dirname(dest), mode=0o700)
    subprocess.run(["/bin/cp", "-Rc", app, dest], check=True, capture_output=True)
    plist_path = os.path.join(dest, "Contents/Info.plist")
    info = plistlib.load(open(plist_path, "rb"))
    bundle_a = info.get("CFBundleIdentifier", "")
    # reload.sh spells the tag in the bundle id with dots (com.cmuxterm.app.debug.iospair.<hex>.<pid>), and the app
    # reads its tag, socket and state paths from both: swap both spellings, so B's bundle id names B's tag.
    info = _swap(_swap(info, tag, tag_b), tag.replace("-", "."), tag_b.replace("-", "."))
    if info.get("CFBundleIdentifier") == bundle_a:  # a bundle id that does not spell the tag
        info["CFBundleIdentifier"] = bundle_a + "b"
    with open(plist_path, "wb") as f:
        plistlib.dump(info, f)
    signed = subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", dest], capture_output=True, text=True)
    if signed.returncode != 0:
        raise RuntimeError(f"codesign of B: {signed.stderr.strip()[-300:]}")
    ls_env = {k: str(v) for k, v in (info.get("LSEnvironment") or {}).items()}
    exe = os.path.join(dest, "Contents/MacOS", info["CFBundleExecutable"])
    return dest, info["CFBundleIdentifier"], ls_env, exe


def acpmux_socket(home):
    """The socket acpmux binds for ACPMUX_HOME=home (as scripts/measure/chat-move-nightly-readback.py reads it)."""
    preferred = os.path.join(home, "acpmux.sock")
    if len(preferred.encode()) < 96:
        return preferred
    h = 0xCBF29CE484222325
    for byte in home.encode():
        h = ((h ^ byte) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"/tmp/acpmux-{os.getuid()}/{h:016x}.sock"


def acpmux_home(root, bundle):
    """The app's daemon home under its acpmux root: builds/<bundle id> or builds/<bundle id>--<tag>."""
    found = [p for p in glob.glob(os.path.join(root, "builds", bundle + "*"))
             if os.path.basename(p) == bundle or os.path.basename(p).startswith(bundle + "--")]
    return sorted(found, key=len)[0] if found else None


class Side:
    """One of the two apps: its control socket, bundled CLIs and daemon."""

    def __init__(self, name, app, bundle, sock, root):
        self.name, self.app, self.bundle, self.sock, self.root = name, app, bundle, sock, root
        self.cli = os.path.join(app, "Contents/Resources/bin/cmux")
        self.acpmux = os.path.join(app, "Contents/Resources/bin/acpmux")
        self.machine = None  # its hub name, as the other side's `machine ls` lists it
        self.pid = None
        self._selection = None

    def selection(self):
        """The app's own Cloud selection (`cmux --json cloud env get`): its name and the hub (platform) it uses."""
        if self._selection is None:
            code, answer, _ = self.cmux(["--json", "cloud", "env", "get", "--cache-first"], timeout=60)
            got = _body(answer) if code == 0 else {}
            name = str(got.get("name") or "")
            platform = str(got.get("platform_origin") or got.get("platformOrigin") or PLATFORMS.get(name.lower(), ""))
            self._selection = {"name": name, "platform": platform, "keys": sorted(got)[:20]}
        return self._selection

    def rpc(self, method, params=None, timeout=30):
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
            reply = json.loads(buf)
            if not reply.get("ok"):
                return {"error": reply.get("error")}
            return reply["result"] if isinstance(reply.get("result"), dict) else {"result": reply.get("result")}
        except (OSError, ValueError) as error:
            return {"error": str(error)}

    def cmux(self, words, timeout=120):
        env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX")}
        env.update(CMUX_SOCKET_PATH=self.sock, CMUX_NEXT_SOCKET_PATH=self.sock, CMUX_BUNDLE_ID=self.bundle, CMUX_QUIET="1")
        return _run([self.cli, *words], env, timeout)

    def home(self):
        return acpmux_home(self.root, self.bundle)

    def acp(self, words, timeout=120):
        home = self.home()
        if not home:
            return 69, {}, f"no acpmux home for {self.bundle} under {self.root}/builds"
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CMUX", "ACPMUX"))}
        env.update(ACPMUX_HOME=home, ACPMUX_SOCKET=acpmux_socket(home))
        platform = self.selection().get("platform")
        if platform:  # the hub the app's daemon uses (the app passes it as CMUX_PLATFORM_ORIGIN), never the default
            env["CMUX_PLATFORM_ORIGIN"] = platform
        return _run([self.acpmux, "--json", *words], env, timeout)

    def peers(self):
        code, answer, _ = self.acp(["machine", "ls"], timeout=60)
        rows = answer.get("peers") if isinstance(answer.get("peers"), list) else answer.get("machines") or []
        return [r for r in rows if isinstance(r, dict)] if code == 0 else []

    def shot(self, screens, name):
        path = os.path.join(screens, f"{name}.png")
        try:
            os.remove(path)
        except OSError:
            pass
        code, _, text = self.cmux(["window", "screenshot", "--out", path], timeout=60)
        _wait_for(lambda: os.path.exists(path) and os.path.getsize(path) > 0, 15, every=0.5)
        return f"screens/{name}.png" if os.path.exists(path) else f"no shot (exit {code}: {text[-160:]})"

    def tab_of(self, sid):
        """(tab id, pane id) of the conversation tab bound to chat `sid`, or (None, None)."""
        snap = self.rpc("snapshot.get")
        top = snap.get("topology") or snap
        for ws in top.get("workspaces") or []:
            for screen in ws.get("screens") or [{"panes": ws.get("panes") or []}]:
                for p in screen.get("panes") or []:
                    for t in p.get("tabs") or []:
                        if t.get("kind") == "conversation" and sid in json.dumps(t):
                            return t.get("id"), p.get("id")
        return None, None


def names_tag(name, tag, other):
    """Whether hub name NAME is `<host>-<tag>` (enroll_name), also when the hub's 63-character cap cut it: its end
    is then a start of TAG long enough to tell TAG from OTHER (the two tags differ only after their hex)."""
    name, tag, other = name.lower(), tag.lower(), other.lower()
    if name.endswith("-" + tag):
        return True
    if len(name) < 60 or "-" + tag[:8] not in name:
        return False
    cut = name[name.rindex("-" + tag[:8]) + 1:]
    split = next((i for i, (x, y) in enumerate(zip(tag, other)) if x != y), min(len(tag), len(other)))
    return len(cut) > split and tag.startswith(cut)


def _public(text, limit=400):
    """TEXT for the run's summary: no address, token or email shapes, one line, at most LIMIT characters."""
    text = re.sub(r"[\w.+-]+@[\w.-]+", "<email>", " ".join(str(text).split()))
    text = re.sub(r"\b(ey[\w-]{10,}|[A-Za-z0-9_-]{32,})\b", "<redacted>", text)
    text = re.sub(r"\b\d{1,3}(\.\d{1,3}){3}\b", "<ip>", text)
    return text[:limit]


def machines_evidence(side, out):
    """Why SIDE lists no other machine: its acpmux home, `machine ls` (exit, row names) and `machine join --status`."""
    home = side.home()
    if not home:
        roots = sorted(os.path.basename(p) for p in glob.glob(os.path.join(side.root, "builds", "*")))
        return f"no acpmux home for {side.bundle} under its root ({side.root}/builds has {roots[:8]})"
    code, answer, text = side.acp(["machine", "ls"], timeout=60)
    rows = answer.get("peers") if isinstance(answer.get("peers"), list) else answer.get("machines")
    names = [str(r.get("name")) for r in rows or [] if isinstance(r, dict)]
    jcode, janswer, jtext = side.acp(["machine", "join", "--status"], timeout=60)
    with open(os.path.join(out, f"move-join-{side.name}.txt"), "w") as f:
        f.write(f"exit {jcode}\n{jtext}\n")
    join = {k: janswer.get(k) for k in ("hubOrigin", "hubReachable", "credentialPresent", "joinIncomplete", "lastRefusal",
                                        "revoked") if k in janswer}
    join["userId"] = "set" if janswer.get("userId") else None
    acode, aanswer, _ = side.cmux(["--json", "auth", "status"], timeout=60)
    auth = {k: (v if isinstance(v, (bool, int)) or v is None else "set") for k, v in _body(aanswer).items()
            if k in ("signed_in", "signedIn", "authenticated", "user", "user_id", "userId", "state", "status")}
    lines = app_log_lines(side, out)
    return (f"Cloud selection {side.selection()}; auth status exit {acode} {auth}; home {os.path.basename(home)}; "
            f"machine ls exit {code}, rows {names[:10]}; join {join}; app log {lines}")


def app_log_lines(side, out):
    """The app's own sign-in, enroll and join lines (unified log, its pid, the last 20 minutes) to
    move-applog-<side>.txt; returns how many and the last few, redacted."""
    if not side.pid:
        return "no pid"
    done = subprocess.run(["/usr/bin/log", "show", "--last", "20m", "--info", "--style", "compact", "--predicate",
                           f"processID == {side.pid}"], capture_output=True, text=True, timeout=120)
    keep = [l for l in done.stdout.splitlines()
            if re.search(r"enroll|signed.?in|machine_signed|join|hub|sign-in|signIn|auth|cloud env|Cloud environment",
                         l, re.I)]
    with open(os.path.join(out, f"move-applog-{side.name}.txt"), "w") as f:
        f.write("\n".join(_public(l, 400) for l in keep) + "\n")
    return f"{len(keep)} lines; last {[_public(l[l.find(']') + 1:], 160) for l in keep[-4:]]}"


def _run(argv, env, timeout):
    try:
        done = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return 124, {}, f"timed out after {timeout:.0f}s"
    except OSError as error:
        return 127, {}, str(error)
    text = done.stdout.strip()
    try:
        value = json.loads(text) if text else {}
    except ValueError:
        value = {}
    return done.returncode, value if isinstance(value, dict) else {"value": value}, (text or done.stderr.strip())[-3000:]


def _body(answer):
    for key in ("result", "data"):
        if isinstance(answer.get(key), dict):
            return answer[key]
    return answer


def write_harness(homes, fake_agent):
    """The acpmux test agent as harness `movefake`, in each HOME both apps and daemons read. Returns the files made."""
    made = []
    for home in homes:
        for name in HARNESS_DIRS:
            folder = os.path.join(home, ".config", name, "harnesses")
            os.makedirs(folder, exist_ok=True)
            path = os.path.join(folder, f"{HARNESS}.toml")
            if os.path.exists(path):
                continue
            with open(path, "w") as f:
                # Session ids as long as a real agent's (FAKE_SESSION_PREFIX): a move refuses a native id under 8
                # characters ("agent session id \"fake-1\" is not a plain id", run 48513908954).
                f.write(f'schema = 1\nid = "{HARNESS}"\nname = "Move test agent"\nprotocol = "acp"\n'
                        f'command = "/usr/bin/env"\nargs = ["FAKE_SESSION_PREFIX=movefake-session-", "/usr/bin/python3", '
                        f'{json.dumps(fake_agent)}]\n')
            os.chmod(path, 0o600)
            made.append(path)
    return made


def tail(side, sid):
    """Chat `sid`'s events on side (`acpmux session tail`, JSON lines), or '' when side has no such chat."""
    home = side.home()
    if not home:
        return ""
    env = {k: v for k, v in os.environ.items() if not k.startswith(("CMUX", "ACPMUX"))}
    env.update(ACPMUX_HOME=home, ACPMUX_SOCKET=acpmux_socket(home))
    try:
        done = subprocess.run([side.acpmux, "session", "tail", sid], env=env, capture_output=True, text=True,
                              timeout=60, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return done.stdout if done.returncode == 0 else ""


def kinds(text):
    found = {}
    for line in text.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        kind = event.get("kind") if isinstance(event, dict) else None
        if isinstance(kind, str):
            found[kind] = found.get(kind, 0) + 1
    return found


def holds(side, sid, marker, out=None, stage=""):
    """(has A's history, how many `transferred_in` records, the move records) of chat `sid` on side."""
    text = tail(side, sid)
    if out and stage:
        with open(os.path.join(out, f"move-tail-{side.name}-{stage}.jsonl"), "w") as f:
            f.write(text)
    k = kinds(text)
    return marker in text, k.get("transferred_in", 0), {r: k[r] for r in TRANSFER_RECORDS if r in k}


class Frames(threading.Thread):
    """Window frames of both apps every 2 s, side by side in time, for move.mp4."""

    def __init__(self, sides, folder):
        super().__init__(daemon=True)
        self.sides, self.folder, self.stop_at, self.n = sides, folder, threading.Event(), 0
        os.makedirs(folder, exist_ok=True)

    def run(self):
        while not self.stop_at.is_set():
            self.n += 1
            for s in self.sides:
                s.cmux(["window", "screenshot", "--out", os.path.join(self.folder, f"{s.name}-{self.n:04d}.png")],
                       timeout=20)
            self.stop_at.wait(2)

    def finish(self, out):
        self.stop_at.set()
        self.join(30)
        ffmpeg = shutil.which("ffmpeg") or next((p for p in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg")
                                                 if os.path.exists(p)), None)
        made = []
        for s in self.sides:
            if not ffmpeg:
                break
            dest = os.path.join(out, f"move-{s.name}.mp4")
            done = subprocess.run([ffmpeg, "-y", "-loglevel", "error", "-framerate", "2", "-pattern_type", "glob",
                                   "-i", os.path.join(self.folder, f"{s.name}-*.png"), "-vf",
                                   "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-pix_fmt", "yuv420p", dest],
                                  capture_output=True, timeout=300)
            if done.returncode == 0:
                made.append(os.path.basename(dest))
        return made or [f"frames/ ({self.n} per app; no ffmpeg)"]


def move_leg(*, mac_app, tag, mac_bundle, sock, rpc, exe_env, account, token_store, write_session, step_root,
             fake_agent, launch, on_b, home, work, out, screens, note, app_pid=None):
    """Returns True when the chat moved A -> B mid-turn and back, each time with its history and transfer record."""
    a = Side("a", mac_app, mac_bundle, sock, step_root)
    a.pid = app_pid
    tag_b = second_tag(tag)
    made_files, made_dirs, b_proc, b_sock, ok = [], [], None, None, False
    try:
        b_app, b_bundle, b_ls_env, b_exe = make_copy(mac_app, tag, tag_b, work)
        b_teardown = on_b(b_app, b_bundle, tag_b, b_ls_env)  # the rig ends B's daemons and forgets its tag
        b_sock = b_ls_env.get("CMUX_SOCKET_PATH") or f"/tmp/cmux-debug-{tag_b}.sock"
        if os.path.exists(b_sock):
            os.unlink(b_sock)
        b = Side("b", b_app, b_bundle, b_sock, step_root)
        b_rig = os.path.join(work, "move-b-rig")
        os.makedirs(b_rig, mode=0o700, exist_ok=True)
        with open(os.path.join(b_rig, "cmux-next.json"), "w") as f:
            json.dump({}, f)
        creds = os.path.join(b_rig, "dev-auth.env")
        with os.fdopen(os.open(creds, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            if "password" in account:  # the CI auth profile's account (a VM run), as the rig writes A's
                f.write(f"CMUX_UITEST_STACK_EMAIL={account['email']}\nCMUX_UITEST_STACK_PASSWORD={account['password']}\n")
        env_b = {k: v for k, v in exe_env.items() if not k.startswith("CMUX")}
        env_b.update(b_ls_env)
        env_b.update({k: v for k, v in exe_env.items() if k.startswith("CMUX_NEXT_") and k not in b_ls_env})
        env_b.pop("CMUX_NEXT_NO_ACTIVATE", None)  # B follows its sign-in into acpmux and joins the hub, as A does
        env_b.update(CMUX_NEXT_CONFIG_FILE=os.path.join(b_rig, "cmux-next.json"), CMUX_AUTH_CREDENTIALS_FILE=creds,
                     CMUX_NEXT_MOBILE_DEVICE_NAME="0 e2e rig Mac B",
                     CMUX_NEXT_MOBILE_MACHINE_ID=exe_env.get("CMUX_NEXT_MOBILE_MACHINE_ID", "0")[:31] + "b")
        if "refresh_token" in account:  # the step's agent session (cmux-ci run --sign-in agent)
            store = token_store(b_app, b_bundle, b_exe, env_b, account["project"], home)
            write_session(store, account["refresh_token"])
        # Proof only (cmux#80229): the hub answers nothing for B's first HUB_SILENT_S seconds. B's first enroll and
        # its 30 s retry miss; the fix's 90 s retry must join it.
        silent_s = int(os.environ.get("CMUX_PAIR_MOVE_HUB_SILENT_S") or 120)
        hub_host = "cmux-platform-development.debussy.workers.dev"
        def hosts(block):
            text = open("/etc/hosts").read()
            lines = [l for l in text.splitlines() if not l.endswith("# cmux-hub-silent")]
            if block:
                lines += [f"127.0.0.1 {hub_host} # cmux-hub-silent", f"::1 {hub_host} # cmux-hub-silent"]
            subprocess.run(["sudo", "-n", "tee", "/etc/hosts"], input="\n".join(lines) + "\n", text=True,
                           capture_output=True, check=True)
            subprocess.run(["sudo", "-n", "dscacheutil", "-flushcache"], capture_output=True)
            subprocess.run(["sudo", "-n", "killall", "-HUP", "mDNSResponder"], capture_output=True)
        if silent_s:
            hosts(True)
            probe = subprocess.run(["curl", "-s", "-o", "/dev/null", "-m", "5", "-w", "%{http_code}",
                                    f"https://{hub_host}/"], capture_output=True, text=True).stdout
            note(f"- move: hub silent for B's first {silent_s} s ({hub_host} -> 127.0.0.1; probe answered {probe!r})")
        b_proc = launch([b_exe], os.path.join(out, "mac-app-b.log"), env_b)
        if silent_s:
            def unblock():
                time.sleep(silent_s)
                hosts(False)
                note(f"- move: hub answers again ({silent_s} s after B started)")
            threading.Thread(target=unblock, daemon=True).start()
        if not _wait_for(lambda: b_proc.poll() is None and "error" not in b.rpc("debug.focus", timeout=5), 180):
            socks = sorted(glob.glob("/tmp/cmux-debug-*.sock"))
            try:
                tail_b = [l.strip()[:200] for l in open(os.path.join(out, "mac-app-b.log"), errors="replace")
                          if "@" not in l][-6:]
            except OSError:
                tail_b = []
            note(f"- move: B ({b_bundle}) never answered on its control socket {b_sock} in 180 s "
                 f"(B {'runs' if b_proc.poll() is None else f'exited {b_proc.poll()}'}; sockets {socks}; "
                 f"its log ends {tail_b}) -> FAIL")
            return False
        b_teardown.remember()
        b.pid = b_proc.pid
        note(f"- move: B is a copy of A under tag {tag_b} ({b_bundle}), pid {b_proc.pid}, signed in to the same account")

        made_files = write_harness(sorted({home, os.environ.get("HOME") or home}), fake_agent)
        for s in (a, b):
            s.cmux(["harness", "reload"], timeout=60)

        def lists(side, other_tag, own_tag):
            rows = side.peers()
            return next((r for r in rows if names_tag(str(r.get("name", "")), other_tag, own_tag)), None)
        t0 = time.monotonic()
        b_row = _wait_for(lambda: lists(a, tag_b, tag), 420, every=5)
        a_row = _wait_for(lambda: lists(b, tag, tag_b), 120, every=5) if b_row else None
        for s in (a, b):
            code, answer, text = s.acp(["machine", "ls"], timeout=60)
            open(os.path.join(out, f"move-machines-{s.name}.json"), "w").write(text + "\n")
        if not (b_row and a_row):
            note(f"- move: the hub never listed both machines in {time.monotonic() - t0:.0f} s "
                 f"(A sees B: {bool(b_row)}, B sees A: {bool(a_row)}; move-machines-*.json) -> FAIL")
            for s in (a, b):
                note(f"- move, why ({s.name}): {machines_evidence(s, out)}")
            return False
        b.machine, a.machine = str(b_row["name"]), str(a_row["name"])
        b_teardown.remember()
        note(f"- move: Cloud selections A {a.selection()}, B {b.selection()}")
        note(f"- move: both enrolled in {time.monotonic() - t0:.0f} s: A is {a.machine}, B is {b.machine}")

        # A plain folder under the daemons' HOME and outside any checkout: the step's work folder is inside the
        # runner's checkout of the commit under test, a detached HEAD ("check out a branch first", run 48470705847),
        # and a folder outside HOME has no place on the target ("outside this machine's home", run 48487658898).
        folder = tempfile.mkdtemp(prefix="cmux-move-proof-", dir=os.environ.get("HOME") or home)
        made_dirs.append(folder)
        with open(os.path.join(folder, "README.txt"), "w") as f:
            f.write("move proof folder\n")
        a.cmux(["setup", "trust", folder], timeout=60)
        marker = f"move-history-{secrets.token_hex(4)}"
        sid, last = None, ""
        for _ in range(4):
            code, answer, last = a.cmux(["chat", "--on", "here", "--cwd", folder, "--name", "Move proof", "--json",
                                         "--harness", HARNESS, "--prompt", f"{marker} first turn"], timeout=180)
            body = _body(answer)
            sid = body.get("chat") or body.get("session_id") or body.get("sessionId") or body.get("id")
            if code == 0 and sid:
                break
            time.sleep(10)
        open(os.path.join(out, "move-start.json"), "w").write(last + "\n")
        if not sid:
            note(f"- move: A could not start the chat on harness {HARNESS} (move-start.json) -> FAIL")
            return False
        sid = str(sid)
        rested = _wait_for(lambda: holds(a, sid, marker)[0], 90)
        a_in_before = holds(a, sid, marker, out, "1-start")[1]
        tab, _ = _wait_for(lambda: a.tab_of(sid)[0] and a.tab_of(sid), 60) or (None, None)
        note(f"- move: chat {sid[:12]} on A, first turn {'in its transcript' if rested else 'NOT in its transcript'}, "
             f"tab {tab or 'NONE'}; A {a.shot(screens, 'move-1-a-before')}, B {b.shot(screens, 'move-1-b-before')}")
        if not tab:
            return False

        frames = Frames([a, b], os.path.join(out, "frames"))
        frames.start()
        try:
            sender = subprocess.Popen([a.cli, "chat", "send", sid, "--json", TICKS],
                                      env={**{k: v for k, v in os.environ.items() if not k.startswith("CMUX")},
                                           "CMUX_SOCKET_PATH": a.sock, "CMUX_BUNDLE_ID": a.bundle, "CMUX_QUIET": "1"},
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
            time.sleep(6)  # the turn streams
            note(f"- move: A mid-turn ({TICKS}) {a.shot(screens, 'move-2-a-midturn')}")
            t1 = time.monotonic()
            answer = a.rpc("action.run", {"action": "agent.moveToMachine", "target": f"tab:{tab}", "origin": "script",
                                          "wait": True, "args": {"machine": b.machine}}, timeout=240)
            open(os.path.join(out, "move-there.json"), "w").write(json.dumps(answer) + "\n")
            there = _wait_for(lambda: (lambda h: h if h[0] and h[1] else None)(holds(b, sid, marker)), 240)
            took = time.monotonic() - t1
            holds(b, sid, marker, out, "2-there")
            fenced = holds(a, sid, marker, out, "2-there")[2]
            time.sleep(4)
            note(f"- move A -> B: action {json.dumps(answer)[:160]}; B "
                 f"{'holds the history and ' + json.dumps(there[2]) if there else 'does NOT hold the chat with its history'}"
                 f" in {took:.1f} s; A's records {fenced}; A {a.shot(screens, 'move-3-a-after')}, "
                 f"B {b.shot(screens, 'move-3-b-after')}")
            if not there:
                return False
            try:
                sender.wait(5)
            except subprocess.TimeoutExpired:
                sender.terminate()

            # Back: B's own Move to <machine> when B shows the chat, else the same session move by CLI.
            _wait_for(lambda: not (b.rpc("debug.agent_pane", {"action": "chat_state"}) or {}).get("isWorking"), 90)
            # B's app shows the chat that moved in as a sidebar workspace (cmux#79693): the move back is B's own.
            b_tab = _wait_for(lambda: b.tab_of(sid)[0], 60)
            note(f"- move: B shows the moved chat in {'tab ' + str(b_tab) if b_tab else 'NO tab (B app never showed it)'}; "
                 f"B {b.shot(screens, 'move-3b-b-shows')}")
            t2 = time.monotonic()
            if b_tab:
                how = "B's agent.moveToMachine"
                back = b.rpc("action.run", {"action": "agent.moveToMachine", "target": f"tab:{b_tab}", "origin": "script",
                                            "wait": True, "args": {"machine": a.machine}},
                             timeout=240)
            else:
                # The command B's Move to <A> runs (the app's ssh_move plan). `place-set --undo` only pins the
                # chat to A's local label and moves nothing (run 48532955384: pinned "Mac-...", no transfer_out).
                how = "B's acpmux session move --machine A (B shows no tab of it)"
                code, back, text = b.acp(["session", "move", sid, "--machine", a.machine], timeout=240)
                back = back or {"exit": code, "text": text[-400:]}
            open(os.path.join(out, "move-back.json"), "w").write(json.dumps(back) + "\n")
            home_again = _wait_for(lambda: (lambda h: h if h[0] and h[1] > a_in_before else None)(holds(a, sid, marker)), 240)
            holds(a, sid, marker, out, "3-back")
            holds(b, sid, marker, out, "3-back")
            time.sleep(4)
            note(f"- move B -> A ({how}): A {'holds the history and ' + json.dumps(home_again[2]) if home_again else 'does NOT hold it again'}"
                 f" in {time.monotonic() - t2:.1f} s; A {a.shot(screens, 'move-4-a-back')}, "
                 f"B {b.shot(screens, 'move-4-b-back')}")
            ok = bool(home_again) and bool(b_tab)
        finally:
            note(f"- move: video {', '.join(frames.finish(out))}")
        return ok
    except Exception as error:  # noqa: BLE001  the leg fails; the run still tears down
        note(f"- move: FAIL ({type(error).__name__}: {str(error)[:300]})")
        return False
    finally:
        if b_proc is not None and b_proc.poll() is None and b_sock:
            # B leaves the hub and signs out first; A's own teardown ends the step session after.
            Side("b", "", "", b_sock, step_root).rpc("debug.cloud.end_session", timeout=30)
            Side("b", "", "", b_sock, step_root).rpc("action.run", {"action": "quitEndSessions"})
            try:
                b_proc.wait(30)
            except subprocess.TimeoutExpired:
                b_proc.terminate()
                try:
                    b_proc.wait(15)
                except subprocess.TimeoutExpired:
                    b_proc.kill()
        shutil.rmtree(os.path.join(work, "move-b-rig"), ignore_errors=True)  # B's settings and credential file
        for path in made_dirs:
            shutil.rmtree(path, ignore_errors=True)
        for path in made_files:
            try:
                os.remove(path)
            except OSError:
                pass
        note(f"- move: {'PASS' if ok else 'FAIL'}")
