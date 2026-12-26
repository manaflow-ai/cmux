"""Parity rig driver (feat-cnx-ios-parity): the iOS app in ONE headless simulator on
this laptop, the real tagged cmux-next Mac app on a cmux Mac mini (rmac.py there).
Every flow goes phone app -> real link -> cmux-mobile-host -> the Mac's daemon and acpmux.
The Mac side is read only to check what the phone did (its bundled CLI over ssh).

    python3 -c 'import pq; pq.setup()'          # simulator, install, sign in, pick the rig Mac
    python3 -c 'import pq; pq.run("browser")'   # one creation flow, recorded

State: ~/cmux-next-ios-e2e/parity-state.json. Videos: ~/cmux-next-ios-e2e/parity-raw/<flow>.mp4.
"""
import glob
import json
import os
import plistlib
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "../e2e"))
os.environ.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
from sim import Sim  # noqa: E402
import journey as journey_mod  # noqa: E402
from journey import Journey, Fail, check  # noqa: E402

# PQ_SIM / PQ_STATE / PQ_RAW: one simulator, state file and video folder per agent.
STATE = os.path.expanduser(os.environ.get("PQ_STATE", "~/cmux-next-ios-e2e/parity-state.json"))
RAW = os.path.expanduser(os.environ.get("PQ_RAW", "~/cmux-next-ios-e2e/parity-raw"))
ART = os.path.join(HERE, "artifacts")
HOST = os.environ.get("PQ_HOST", "mini-cmux11s-mac-mini")
RBASE = os.environ.get("PQ_RBASE", "~/cmux-next-ios-e2e/parity")
BUNDLE = journey_mod.BUNDLE
SIM_NAME = os.environ.get("PQ_SIM", "cmux-mobile-parity-1")
DEVICE = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"


def load():
    try:
        with open(STATE) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def save(st):
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    with open(STATE, "w") as f:
        json.dump(st, f, indent=2)


def log(msg):
    print(f"{time.strftime('%H:%M:%S')} {msg}", flush=True)


_ORIG_SUBPROCESS_RUN = subprocess.run


def _subprocess_run_is_real():
    fn = subprocess.run
    return (
        fn is _ORIG_SUBPROCESS_RUN
        and getattr(fn, "__module__", None) == "subprocess"
        and getattr(fn, "__qualname__", None) == "run"
    )


def rsh(cmd, timeout=180):
    if HOST == "local":
        # The rig Mac on this machine (PQ_HOST=local): the same commands, no ssh.
        return subprocess.run(["/bin/bash", "-c", cmd.replace("~/", os.path.expanduser("~") + "/", 1) if cmd.startswith("cd ~/") else cmd],
                              capture_output=True, text=True, timeout=timeout)
    return subprocess.run(["ssh", "-o", "ConnectTimeout=10", "-o", "BatchMode=yes", HOST, cmd],
                          capture_output=True, text=True, timeout=timeout)


_ORIG_RSH = rsh
_RIG_TAG_CACHE = {}
_GLOB_MAGIC = ("*", "?", "[")


def can_local_rsh(rsh_fn=None):
    return (
        HOST == "local"
        and _subprocess_run_is_real()
        and rsh is _ORIG_RSH
        and (rsh_fn is None or rsh_fn is _ORIG_RSH)
    )


def _read_proc_file(path, limit=65536):
    fd = os.open(path, os.O_RDONLY)
    try:
        chunks = []
        total = 0
        while total < limit:
            chunk = os.read(fd, min(16384, limit - total))
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        return b"".join(chunks)
    finally:
        os.close(fd)


def _proc_cmdline(pid):
    try:
        raw = _read_proc_file(f"/proc/{pid}/cmdline")
    except OSError:
        return None
    if not raw:
        return ""
    return raw.replace(b"\x00", b" ").decode("utf-8", "replace").rstrip()


def _proc_iter_cmdlines(skip_self=True):
    me = os.getpid() if skip_self else -1
    with os.scandir("/proc") as it:
        for ent in it:
            name = ent.name
            if not name.isdigit():
                continue
            pid = int(name)
            if pid == me:
                continue
            cmd = _proc_cmdline(pid)
            if cmd:
                yield pid, cmd


def local_matching_pids(needle):
    out = []
    for pid, cmd in _proc_iter_cmdlines(skip_self=True):
        if needle in cmd:
            out.append(str(pid))
    out.sort(key=int)
    return out


def local_agent_tab_host(needle):
    key = b"CMUX_MOBILE_AGENT_TAB_HOST="
    for pid, cmd in _proc_iter_cmdlines(skip_self=True):
        if needle not in cmd:
            continue
        try:
            raw = _read_proc_file(f"/proc/{pid}/environ", limit=131072)
        except OSError:
            continue
        for entry in raw.split(b"\x00"):
            if entry.startswith(key):
                val = entry[len(key):].decode("utf-8", "replace").strip()
                if val:
                    return val
    return ""


def local_rig_tag(rbase=None):
    base = os.path.expanduser(rbase or RBASE)
    mac_dir = os.path.join(base, "rig", "mac")
    app_name = None
    with os.scandir(mac_dir) as it:
        for ent in it:
            if ent.name.endswith(".app"):
                app_name = ent.name
                break
    if not app_name:
        raise RuntimeError(f"no .app bundle under {mac_dir}")
    info = os.path.join(mac_dir, app_name, "Contents", "Info.plist")
    st = os.stat(info)
    ckey = (info, st.st_mtime_ns, st.st_size)
    cached = _RIG_TAG_CACHE.get(info)
    if cached is not None and cached[0] == ckey:
        return cached[1]
    with open(info, "rb") as f:
        plist = plistlib.load(f)
    tag = str((plist.get("LSEnvironment") or {}).get("CMUX_TAG") or "").strip()
    if not tag:
        raise RuntimeError(f"CMUX_TAG missing in {info}")
    _RIG_TAG_CACHE[info] = (ckey, tag)
    return tag


def _resolve_daemon_sock(tag, search_dirs=None):
    dirs = search_dirs if search_dirs is not None else (os.environ.get("TMPDIR", "/tmp"), "/tmp")
    uid_dir = f"cmux-tui-{os.getuid()}"
    sock_name = f"cmux-app-{tag}.sock"
    has_glob = any(ch in tag for ch in _GLOB_MAGIC)
    seen = set()
    for d in dirs:
        if d in seen:
            continue
        seen.add(d)
        cand = os.path.join(d, uid_dir, sock_name)
        if not has_glob:
            if os.path.exists(cand):
                return cand
        else:
            matches = glob.glob(cand)
            if matches:
                return matches[0]
    raise FileNotFoundError(f"daemon socket not found for tag {tag!r}")


def local_daemon_rpc(tag, payload_line, want_id, client_name, hello_id=0, search_dirs=None, timeout=60):
    sock_path = _resolve_daemon_sock(tag, search_dirs=search_dirs)
    hello = json.dumps({
        "id": hello_id,
        "cmd": "set-client-info",
        "name": client_name,
        "kind": "cli",
        "capabilities": ["conversation-tabs-v1", "agent-session-tabs-v1"],
    })
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(timeout)
        s.connect(sock_path)
        with s.makefile("rw") as f:
            f.write(hello + "\n" + payload_line + "\n")
            f.flush()
            while True:
                line = f.readline()
                if not line:
                    raise RuntimeError(f"daemon closed before id {want_id!r}")
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if obj.get("id") == want_id:
                    return obj


def _resolve_latest_glob(pattern):
    expanded = os.path.expanduser(pattern)
    if not any(ch in expanded for ch in _GLOB_MAGIC):
        if os.path.exists(expanded):
            return expanded
        raise FileNotFoundError(f"socket not found: {expanded}")
    paths = glob.glob(expanded)
    if not paths:
        raise FileNotFoundError(f"no socket matching {expanded}")
    if len(paths) == 1:
        return paths[0]
    return max(paths, key=os.path.getmtime)


def local_acpmux_rpc(sock_glob, method, params=None, client_name="pq", timeout=60):
    sock_path = _resolve_latest_glob(sock_glob)
    init_msg = json.dumps({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "protocolVersion": 1,
            "clientInfo": {"name": client_name, "version": "1"},
            "clientCapabilities": {},
        },
    })
    req_msg = json.dumps({
        "jsonrpc": "2.0",
        "id": 2,
        "method": method,
        "params": params or {},
    })
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(timeout)
        s.connect(sock_path)
        with s.makefile("rw") as f:
            f.write(init_msg + "\n" + req_msg + "\n")
            f.flush()
            while True:
                line = f.readline()
                if not line:
                    raise RuntimeError(f"acpmux closed before reply to {method}")
                m = json.loads(line)
                if m.get("id") == 2:
                    return m.get("result", m)


def local_app_call(sock_path, method, params, timeout=90):
    req = json.dumps({"id": 1, "method": method, "params": params})
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(timeout)
        s.connect(sock_path)
        with s.makefile("rw") as f:
            f.write(req + "\n")
            f.flush()
            line = f.readline()
            if not line:
                raise RuntimeError(f"app socket closed before reply to {method}")
            return json.loads(line).get("result")


def local_chief_messages(tag_app, limit, text_cap=600, include_id=False, include_reply_to=False, timeout=60):
    line = None
    for _, cmd in _proc_iter_cmdlines(skip_self=True):
        if cmd.startswith(tag_app) and " --session cmux-chief-" in cmd:
            line = cmd
            break
    if line is None:
        raise RuntimeError(f"no cmux-chief daemon starting with {tag_app!r}")
    path = line.split("--socket ", 1)[1].split(" --")[0].strip()
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(timeout)
        s.connect(path)
        with s.makefile("rw") as f:
            def ask(req_id, req):
                f.write(json.dumps(dict(req, id=req_id)) + "\n")
                f.flush()
                while True:
                    raw = f.readline()
                    if not raw:
                        raise RuntimeError(f"chief socket closed before id {req_id}")
                    m = json.loads(raw)
                    if m.get("id") == req_id:
                        return m.get("data", m)

            conv = ask(1, {"cmd": "conversation-list"})["conversations"]
            chief = next(c for c in conv if any(p.get("agent_class") == "mux" for p in c.get("participants", [])))
            hist = ask(2, {"cmd": "conversation-snapshot", "conversation": chief["id"], "tail": int(limit)})
    out = []
    for m in hist.get("messages", []):
        row = {
            "author": m.get("author"),
            "seq": m.get("seq"),
            "text": " ".join(p.get("text", "") for p in m.get("parts", []) if p.get("type") == "text")[:text_cap],
        }
        if include_id:
            row["id"] = m.get("id")
        if include_reply_to:
            row["reply_to"] = m.get("reply_to")
        out.append(row)
    return out


def local_stop_pidfiles(site_dir, pidfiles_expect):
    base = os.path.expanduser(site_dir)
    for pidfile, expect in pidfiles_expect:
        path = os.path.join(base, pidfile)
        try:
            with open(path) as f:
                raw_pid = f.read().strip()
        except OSError:
            raw_pid = ""
        if raw_pid.isdigit():
            pid = int(raw_pid)
            cmd = _proc_cmdline(pid)
            if cmd and expect in cmd:
                try:
                    os.kill(pid, signal.SIGTERM)
                except OSError:
                    pass
        try:
            os.unlink(path)
        except OSError:
            pass


def _stop_record_video(udid):
    needle = f"io {udid} recordVideo"
    cmd = ["pkill", "-INT", "-f", needle]
    exe = shutil.which(cmd[0])
    if sys.platform == "linux" and _subprocess_run_is_real() and exe is not None and os.path.dirname(exe) in ("/usr/bin", "/bin"):
        for pid, c in _proc_iter_cmdlines(skip_self=True):
            if needle in c:
                try:
                    os.kill(pid, signal.SIGINT)
                except OSError:
                    pass
        return
    subprocess.run(cmd, capture_output=True, timeout=15)


class RemoteMac:
    """The Mac half on HOST, with the surface Journey uses."""

    def __init__(self):
        self.pid = None
        self._name = None

    def _rmac(self, *args, timeout=180):
        return rsh(f"cd {RBASE} && python3 rmac.py " + " ".join(shlex.quote(a) for a in args), timeout=timeout)

    def cmux(self, *args, check=True, timeout=60, json_out=False):
        a = (["--json"] if json_out else []) + list(args)
        r = self._rmac("cli", *a, timeout=timeout + 20)
        if check and r.returncode != 0:
            raise RuntimeError(f"cmux {' '.join(args)}: {(r.stderr or r.stdout).strip()[:400]}")
        if json_out and r.returncode == 0:
            out = r.stdout.strip()
            try:
                return json.loads(out) if out else None
            except ValueError:
                return [json.loads(line) for line in out.splitlines() if line.strip()]
        return r

    def computer_name(self):
        if not self._name:
            self._name = self._rmac("name").stdout.strip()
        return self._name

    def device_id(self):
        return self._rmac("device-id").stdout.strip() or None

    def link_events(self, since):
        return []


def ctx():
    st = load()
    sim = Sim(st["udid"], os.path.join(ART, "shots"))
    mac = RemoteMac()
    j = Journey(sim, mac, ART, st.get("app_path"), log)
    j.device_id = st.get("device_id")
    j.ws_name = st.get("ws_name", j.ws_name)
    return sim, mac, j


def setup(app_path=os.path.expanduser("~/cmux-next-ios-e2e/parity/CmuxMobileApp.app")):
    """One simulator (named in the rig Mac's pairing seed), the app, sign-in, the rig Mac."""
    st = load()
    lst = json.loads(subprocess.run(["xcrun", "simctl", "list", "devices", "-j"], capture_output=True, text=True).stdout)
    udid = next((d["udid"] for devs in lst["devices"].values() for d in devs if d["name"] == SIM_NAME), None)
    if not udid:
        udid = subprocess.run(["xcrun", "simctl", "create", SIM_NAME, DEVICE, RUNTIME], capture_output=True, text=True).stdout.strip()
    subprocess.run(["xcrun", "simctl", "boot", udid], capture_output=True)
    subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], capture_output=True, timeout=600)
    mac = RemoteMac()
    st.update(udid=udid, app_path=app_path, device_id=mac.device_id(), mac_name=mac.computer_name(),
              ws_name=f"parity-{time.strftime('%H%M%S')}")
    save(st)
    sim, mac, j = ctx()
    # A workspace in a project folder, so the phone has a folder to start agent chats in.
    proj = f"{RBASE}/proj"
    rsh(f"mkdir -p {proj} && printf '# parity\\n' > {proj}/README.md")
    created = mac.cmux("workspace", "create", "--name", st["ws_name"], "--cwd",
                       rsh(f"cd {proj} && pwd").stdout.strip(), json_out=True)
    log(f"seed workspace: {created}")
    for sid, fn in (("fresh_install", j.s_fresh_install), ("sign_in", j.s_sign_in), ("choose_space", j.s_choose_space)):
        j.step(sid, sid, "parity", fn)
    j.step("pick_mac", "the rig Mac", "parity", lambda: pick_mac(j))
    return j.results


def pick_mac(j):
    j.tab("Workspaces")
    if j.sim.wait(ident="workspaces.filter", timeout=8):
        j.choose_mac()
    t = time.time()
    while time.time() - t < 45:
        if j.sim.find(prefix=load()["ws_name"], kind="Button"):
            return f"rig Mac rows in {time.time() - t:.1f} s"
        time.sleep(0.5)
    raise Fail("the rig Mac's seed workspace never listed")


# ---------------------------------------------------------------- recording

def rec_start(name):
    st = load()
    os.makedirs(RAW, exist_ok=True)
    path = os.path.join(RAW, f"{name}.mp4")
    _stop_record_video(st["udid"])
    p = subprocess.Popen(["xcrun", "simctl", "io", st["udid"], "recordVideo", "--codec", "h264", "--force", path],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    st["rec"] = {"pid": p.pid, "path": path}
    save(st)
    time.sleep(1.5)
    return path


def rec_stop():
    import signal
    st = load()
    r = st.pop("rec", None)
    save(st)
    if not r:
        return None
    try:
        os.kill(r["pid"], signal.SIGINT)
    except ProcessLookupError:
        return r["path"]
    for _ in range(60):
        try:
            os.kill(r["pid"], 0)
            time.sleep(0.25)
        except ProcessLookupError:
            break
    return r["path"]


# ---------------------------------------------------------------- flows

def open_workspace(j):
    j.back_to_list()
    row = j.sim.wait(prefix=load()["ws_name"], kind="Button", timeout=30)
    check(row, "seed workspace not on the phone")
    j.sim.tap_el(row)
    time.sleep(2.5)


def open_grid(j):
    """The tab grid (Safari's tab button: the bottom-right toolbar control)."""
    for ident in ("tabs.toolbar.tabs", "tabsKit.tabs"):
        e = j.sim.find(ident=ident)
        if e:
            j.sim.tap_el(e[0]); time.sleep(1.2)
            return
    e = [x for x in j.sim.find(kind="Button") if (x.label or "") in ("Tabs", "Show Tabs", "Tab Overview")]
    check(e, "no tab grid button")
    j.sim.tap_el(e[0]); time.sleep(1.2)


def new_tab(j, title):
    """Grid (+) then the menu row titled `title`."""
    open_grid(j)
    plus = [x for x in j.sim.find(kind="Button") if (x.label or "") in ("New Tab", "Add", "New tab")] or \
        j.sim.find(ident="tabsKit.newTab")
    check(plus, "no (+) in the grid")
    j.sim.tap_el(plus[0]); time.sleep(1.0)
    item = j.sim.wait(label=title, timeout=6)
    check(item, f"no {title!r} in the new-tab menu; menu: {[x.label for x in j.sim.find(kind='Button')][:12]}")
    return j.sim.tap_el(item)


def mac_tabs():
    """Every tab on the rig Mac (the CLI's `tab list`)."""
    out = RemoteMac().cmux("tab", "list", json_out=True)
    return out if isinstance(out, list) else (out or {}).get("tabs", out)


def shot(name):
    """A small JPEG of the simulator screen (for reading)."""
    st = load()
    os.makedirs(os.path.join(ART, "shots"), exist_ok=True)
    raw = f"/tmp/parity-{name}.png"
    subprocess.run(["xcrun", "simctl", "io", st["udid"], "screenshot", raw], capture_output=True)
    out = os.path.join(ART, "shots", f"{name}.jpg")
    subprocess.run(["sips", "-Z", "874", "-s", "format", "jpeg", "-s", "formatOptions", "70", raw, "--out", out],
                   capture_output=True)
    return out


def ax(contains=None, ident=None, label=None, kind=None):
    s, _, _ = ctx()
    for e in s.find(contains=contains, ident=ident, label=label, kind=kind):
        print(repr(e))


def plus_menu(j, title):
    """From a workspace page or its grid: the grid's (+), then the row `title`."""
    s = j.sim
    if not s.find(label="1 Tab") and not s.find(contains=" Tabs"):
        b = s.find(label="Tabs", kind="Button")
        check(b, "neither the grid nor a page's Tabs button")
        s.tap_el(b[0]); time.sleep(1.5)
    s.tap(62, 812); time.sleep(1.5)
    e = s.wait(label=title, kind="Button", timeout=5)
    check(e, f"no {title!r} in the + menu")
    return s.tap_el(e)


def type_text(text):
    """Types with axe (hardware keyboard events)."""
    subprocess.run(["axe", "type", text, "--udid", load()["udid"]], capture_output=True, timeout=60)


def wait_opened(j, timeout=60):
    """Until the "Opening …" pill is gone; returns (seconds, toast or None)."""
    t = time.time()
    seen = False
    while time.time() - t < timeout:
        time.sleep(0.5)
        if j.sim.find(contains="Opening"):
            seen = True
            continue
        bad = [e.label for e in j.sim.find(contains="Couldn")] + [e.label for e in j.sim.find(contains="Trust ")] + \
              [e.label for e in j.sim.find(contains="Update cmux")]
        if bad:
            return time.time() - t, bad[0]
        if seen or time.time() - t > 3:
            return time.time() - t, None
    raise Fail("still opening after the timeout")


def chat_prompt(j, prompt, expect, timeout=180):
    """Types into the chat composer, sends, waits for `expect` in a reply."""
    s = j.sim
    f = s.wait(kind="TextView", timeout=10) or s.wait(kind="TextField", timeout=5)
    check(f, "no chat composer")
    s.tap_el(f); time.sleep(0.6)
    type_text(prompt)
    time.sleep(0.5)
    send = s.find(label="Send", kind="Button")
    if send:
        s.tap_el(send[0])
    else:
        x, y, w, h = f.frame
        s.tap(363, y + h + 25 if h < 60 else y + h - 10)
    t = time.time()
    while time.time() - t < timeout:
        hits = [e for e in s.find(contains=expect) if prompt not in (e.label or "")
                and e.kind not in ("TextView", "TextField") and prompt not in (e.value or "")]
        if hits:
            return time.time() - t, hits[0].label
        if s.find(contains="Agent stopped"):
            raise Fail("Agent stopped: " + " ".join(e.label for e in s.find(contains="Error"))[:200])
        time.sleep(1)
    raise Fail(f"no {expect!r} reply within {timeout} s")
