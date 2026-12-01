#!/usr/bin/env python3
"""Real auto-update proof for cmux NIGHTLY (R114), socket-driven, no display.

Installs an older published nightly-next build into a scratch folder, starts
terminals, asks Sparkle to check (the palette action), waits until the update
is staged (downloaded and verified, delta when the feed has one), then:

  1. quit -> Sparkle installs on quit; the bundle becomes the newer build;
     relaunch -> same version as the feed's newest, the terminal still has
     its output and still answers (the daemon kept it across the update);
  2. (--click) a second older build, staged the same way, installs with the
     one-click action and Sparkle relaunches it by itself.
  3. (--idle) an older build with the nightly-next idle-install policy stages
     and replaces itself without a click, while its daemon terminal survives.

Rollback refusal is reported PENDING until `cmux update rollback` exists.

Host rules (coordinator 2026-10-04): an Aqua GUI session for this user, no
cmux NIGHTLY (com.cmuxterm.app.nightly) installed or running, no
/tmp/cmux-nightly.sock: the run
refuses at the start otherwise (preflight), so it never touches a person's Nightly.
Everything this run creates (scratch folder, Sparkle cache, defaults domain,
state dirs) is removed at the end; anything that existed before is kept.

Channels (--channel): `nightly` (default) is cmux NIGHTLY on the Nightly feed; `stable` is cmux NEXT Stable
(com.cmuxterm.app.nightly.cmux-next-stable, scripts/ci/stable-next-identity.sh) on the Stable feed, the build
people on the stable release run. The stable run installs the second-newest Stable build, has it find the newest
on the live Stable appcast and relaunch into it. Both only READ their feed (GET appcast, GET DMG); nothing is
published or written to either feed.

After every relaunch the run reads the build back three ways (the bundle's CFBundleVersion on disk, the running
app's `updates.status` build, the feed's expected build) and fails unless all three agree; the line
"[PASS] <leg>: relaunched build N is the new build" carries N.

  scripts/cmux-next/update-e2e.py [--channel nightly|stable] [--feed URL] [--from BUILD] [--to BUILD] [--click] [--idle] [--keep]
"""
import argparse, json, os, plistlib, re, shutil, socket, subprocess, sys, tempfile, time, urllib.request
from collections import deque

# nightly-next ships as cmux NIGHTLY (.github/workflows/nightly.yml, track nightly-next: bundleId
# com.cmuxterm.app.nightly, appName cmux NIGHTLY). Its control socket keeps the channel's /tmp name
# (ControlSocketPath: /tmp/cmux-nightly.sock, a link to the state folder's socket) and its acpmux home is
# ~/.acpmux (BuildIdentity.acpmuxHome: NIGHTLY keeps the shared roots). The installed bundle is checked
# against these (check_identity), so the next identity change fails here by name instead of as a socket wait.
BUNDLE_ID = "com.cmuxterm.app.nightly"
APP_NAME = "cmux NIGHTLY.app"
SOCKET = "/tmp/cmux-nightly.sock"
HOME = os.path.expanduser("~")

# cmux NEXT Stable (scripts/ci/stable-next-identity.sh) is a nightly-kind bundle with an id of its own, so
# BuildIdentity gives it names of its key (Packages/macOS/CmuxNext/Sources/CmuxNextCompat/BuildIdentity*.swift):
# control socket /tmp/cmux-nightly--<fnv1a32(key)>.sock, acpmux home ~/.acpmux/builds/<key>, key = the bundle id.
STABLE_BUNDLE_ID = "com.cmuxterm.app.nightly.cmux-next-stable"
STABLE_APP_NAME = "cmux NEXT Stable.app"
NIGHTLY_FEED = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"
STABLE_FEED = "https://files-next.cmux.com/nightly-next/stable/appcast-arm64.xml"


def fnv1a32(text):
    h = 0x811c9dc5
    for b in text.encode():
        h = ((h ^ b) * 0x01000193) & 0xFFFFFFFF
    return f"{h:08x}"


def use_channel(channel):
    """Points the identity globals (bundle, app name, control socket) at `channel`."""
    global BUNDLE_ID, APP_NAME, SOCKET
    if channel == "stable":
        BUNDLE_ID, APP_NAME = STABLE_BUNDLE_ID, STABLE_APP_NAME
        SOCKET = f"/tmp/cmux-nightly--{fnv1a32(STABLE_BUNDLE_ID)}.sock"

parser = argparse.ArgumentParser()
parser.add_argument("--channel", choices=("nightly", "stable"), default="nightly",
                    help="nightly: cmux NIGHTLY on the Nightly feed; stable: cmux NEXT Stable on the Stable feed")
# The one Nightly feed (#36287), the one nightly-next-launch-smoke.yml reads; the /next/ appcast froze on 2026-11-05.
parser.add_argument("--feed", default=None, help="appcast to read (default: the channel's live feed)")
parser.add_argument("--from", dest="from_build", help="installed build (default: the second newest build Nightly apps are offered)")
parser.add_argument("--to", dest="to_build", help="expected build after the update (default: the newest build Nightly apps are offered)")
parser.add_argument("--click", action="store_true", help="also prove the one-click install with an older build")
parser.add_argument("--idle", action="store_true", help="also prove automatic install after a quiet idle window")
parser.add_argument("--keep", action="store_true", help="keep the scratch folder (debugging)")
opts = parser.parse_args()
opts.feed = opts.feed or (STABLE_FEED if opts.channel == "stable" else NIGHTLY_FEED)
use_channel(opts.channel)
CHANNEL_LABEL = "cmux NEXT Stable" if opts.channel == "stable" else "cmux NIGHTLY"

results = []  # (check, PASS|FAIL|PENDING, detail)


def record(check, ok, detail=""):
    state = ok if isinstance(ok, str) else ("PASS" if ok else "FAIL")
    results.append((check, state, detail))
    print(f"[{state}] {check}" + (f": {detail}" if detail else ""), flush=True)


def run(*args, timeout=60, **kw):
    return subprocess.run(list(args), capture_output=True, text=True, timeout=timeout, **kw)


def wait(predicate, seconds, step=0.5):
    deadline = time.time() + seconds
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(step)
    return None


# ---- preflight -------------------------------------------------------------

def preflight():
    if run("launchctl", "print", f"gui/{os.getuid()}").returncode != 0:
        sys.exit("refused: no Aqua GUI session for this user (launchctl print gui/<uid> failed)")
    running = run("pgrep", "-fl", f"{APP_NAME}/Contents/MacOS").stdout.strip()
    if running:
        sys.exit(f"refused: a {CHANNEL_LABEL} runs here:\n{running}")
    installed = [p for p in run("mdfind", f"kMDItemCFBundleIdentifier == '{BUNDLE_ID}'").stdout.splitlines() if p.endswith(".app")]
    if installed:
        sys.exit("refused: an app with bundle id %s is installed: %s" % (BUNDLE_ID, ", ".join(installed)))
    if os.path.exists(SOCKET):
        sys.exit(f"refused: {SOCKET} exists (another {CHANNEL_LABEL}'s socket)")


# What may be created: compared before/after; only new entries are removed.
STATE_ROOTS = [f"{HOME}/Library/Application Support", f"{HOME}/Library/Caches", f"{HOME}/Library/Preferences",
               f"{HOME}/Library/HTTPStorages", f"{HOME}/Library/Saved Application State", f"{HOME}/Library/WebKit",
               f"{HOME}/.cmuxterm", f"{HOME}/.local/state/cmux", f"{HOME}/.config/cmux", "/tmp"]


def snapshot(depth=3):
    """Every path under the state roots, `depth` levels deep: the nightly's
    daemon writes inside shared folders (cmux-tui/sessions, cmux-next)."""
    found = set()
    for root in STATE_ROOTS:
        if not os.path.exists(root):
            continue
        found.add(root)
        base = root.rstrip("/").count("/")
        for current, dirs, files in os.walk(root):
            level = current.rstrip("/").count("/") - base
            if level >= depth or os.path.basename(current) == "cmux-cli-shims":
                dirs[:] = []
            for name in dirs + files:
                found.add(os.path.join(current, name))
    return found


SESSION_HINTS = [""]


def note_sessions(work):
    """Remembers the daemon session names of the app this run started."""
    SESSION_HINTS[0] += " " + run("pgrep", "-fl", work).stdout


def cleanup(before, work):
    # The app and its daemon end only through the app's own quit (end
    # everything). A process still running from the scratch folder is reported,
    # never signalled: it can be the daemon or a terminal host, and a match by
    # path is not a PID this script started.
    leftovers = [line.split(None, 1) for line in run("pgrep", "-fl", work).stdout.splitlines()]
    # The nightly's daemon session names (cmux-app-<hash>, terminal-hosts-<hash>).
    hashes = set(re.findall(r"(?:cmux-app|terminal-hosts)-([0-9a-f]{12,})", " ".join(c for _, c in leftovers) + SESSION_HINTS[0]))
    for pid, command in leftovers:
        print(f"NOT ended (still running after quit, check by hand): pid {pid}: {command[:120]}")
    run("defaults", "delete", BUNDLE_ID) if f"{HOME}/Library/Preferences/{BUNDLE_ID}.plist" not in before else None
    created = snapshot() - before
    # Only the topmost created path of each tree is removed.
    tops = [p for p in created if os.path.dirname(p) not in created]
    for path in sorted(tops, key=len, reverse=True):
        if not os.path.lexists(path):
            continue
        name = path.lower()
        # Only this run's paths.
        if path.startswith(work) or "cmux-next" in name or "cmux next" in name or any(h in name for h in hashes) \
                or os.path.basename(SOCKET) in name:
            print(f"removing created {path}")
            shutil.rmtree(path, ignore_errors=True) if os.path.isdir(path) and not os.path.islink(path) else os.unlink(path)
    for path in sorted(tops):
        if os.path.lexists(path) and re.search(r"(cmux-app|terminal-hosts)-[0-9a-f]+", path):
            print(f"NOT removed (unknown owner, check by hand): {path}")
    if not opts.keep:
        shutil.rmtree(work, ignore_errors=True)


# ---- feed and install -------------------------------------------------------

USER_AGENT = {"User-Agent": "cmux-update-e2e/1 (Sparkle-compatible test)"}


def fetch(url, timeout=600):
    return urllib.request.urlopen(urllib.request.Request(url, headers=USER_AGENT), timeout=timeout)


# The channels a Nightly app accepts (scripts/ci/nightly_next_launch_smoke.py NIGHTLY_CHANNELS): no channel,
# cmux-next-stable or cmux-next. A Dev-ring (cmux-next-dev) or Canary-only item is never offered to a Nightly app,
# so it is never the build an update is expected to reach, nor the one installed before it.
NIGHTLY_CHANNELS = (None, "cmux-next-stable", "cmux-next")


def feed_items():
    xml = fetch(opts.feed, timeout=30).read().decode()
    items = []
    for item in re.findall(r"<item>.*?</item>", xml, re.S):
        channel = re.search(r"<sparkle:channel>\s*([^<]*?)\s*</sparkle:channel>", item)
        if (channel.group(1) if channel else None) not in NIGHTLY_CHANNELS:
            continue
        build = re.search(r"<sparkle:version>(.*?)<", item)
        build = build.group(1) if build else re.search(r'sparkle:version="([^"]+)"', item).group(1)
        url = re.search(r'<enclosure[^>]*url="([^"]+\.dmg)"', item).group(1)
        deltas = {m.group(2): int(m.group(1)) for m in re.finditer(
            r'<enclosure[^>]*length="(\d+)"[^>]*sparkle:deltaFrom="([^"]+)"', item)}
        deltas.update({m.group(1): int(m.group(2)) for m in re.finditer(
            r'<enclosure[^>]*sparkle:deltaFrom="([^"]+)"[^>]*length="(\d+)"', item)})
        items.append({"build": build, "url": url, "deltas": deltas})
    return items


def install(item, folder):
    dmg = os.path.join(folder, "build.dmg")
    print(f"downloading {item['url']}")
    with fetch(item["url"]) as response, open(dmg, "wb") as out:
        shutil.copyfileobj(response, out, 1 << 20)
    mount = os.path.join(folder, "mnt")
    os.makedirs(mount, exist_ok=True)
    attach = run("hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", mount, dmg, timeout=300)
    if attach.returncode != 0:
        sys.exit(f"hdiutil attach failed: {attach.stderr}")
    try:
        app_name = next(n for n in os.listdir(mount) if n.endswith(".app"))
        app = os.path.join(folder, app_name)
        run("ditto", os.path.join(mount, app_name), app, timeout=300)
    finally:
        run("hdiutil", "detach", mount, timeout=120)
    os.unlink(dmg)
    return app


def check_identity(app):
    """The installed bundle is the identity this script drives; exits with the difference when it is not."""
    with open(os.path.join(app, "Contents/Info.plist"), "rb") as f:
        bundle_id = plistlib.load(f).get("CFBundleIdentifier")
    name = os.path.basename(app)
    ok = bundle_id == BUNDLE_ID and name == APP_NAME
    record("feed build is the identity this script drives", ok,
           f"{name} {bundle_id}; expected {APP_NAME} {BUNDLE_ID} (update BUNDLE_ID, APP_NAME and SOCKET)")
    if not ok:
        print(json.dumps({"results": results, "ok": False}, indent=1))
        sys.exit(1)


def bundle_build(app):
    with open(os.path.join(app, "Contents/Info.plist"), "rb") as f:
        return plistlib.load(f).get("CFBundleVersion")


def check_relaunched_build(app, path, expected, leg):
    """The relaunched app is the new build: the bundle on disk, the running app's own `updates.status` build and the
    feed's expected build are one number. Prints "relaunched build N" so a run log names what was read back."""
    on_disk = bundle_build(path)
    running = wait(lambda: app.status().get("build"), 60)
    ok = bool(expected) and on_disk == expected and running == expected
    record(f"{leg}: relaunched build {running} is the new build", ok,
           f"running {running}, bundle {on_disk}, feed expects {expected}")
    print(f"relaunched build ({leg}): {running}", flush=True)
    return ok


# ---- app control -------------------------------------------------------------

class App:
    def __init__(self, path, config):
        self.path, self.config = path, config

    @property
    def cli_path(self):
        return os.path.join(self.path, "Contents/Resources/bin/cmux")

    def cli(self, *args, timeout=30):
        env = {"HOME": HOME, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_QUIET": "1"}
        return run(self.cli_path, "--app-socket", SOCKET, *args, timeout=timeout, env=env)

    def cli_json(self, *args):
        r = self.cli("--json", *args)
        try:
            return json.loads(r.stdout)
        except ValueError:
            return {"error": (r.stdout + r.stderr).strip()}

    def rpc(self, method, params=None, timeout=10):
        """One request line on the app control socket (`{"id","method","params"}`)."""
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                sock.settimeout(timeout)
                sock.connect(SOCKET)
                sock.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
                data = b""
                while not data.endswith(b"\n"):
                    chunk = sock.recv(1 << 16)
                    if not chunk:
                        break
                    data += chunk
            reply = json.loads(data.decode() or "{}")
        except (OSError, ValueError) as error:
            return {"error": str(error)}
        if reply.get("ok") is False:
            return {"error": reply.get("error")}
        return reply.get("result", reply)

    def launch(self, log):
        # LaunchServices starts the app in the user's Aqua session even from
        # SSH; a plain child of an SSH shell has no window server.
        env = {"CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_CONFIG_FILE": self.config}
        args = ["open", "-n", "-g", "--stdout", log.name, "--stderr", log.name]
        for key, value in env.items():
            args += ["--env", f"{key}={value}"]
        opened = run(*args, self.path)
        if opened.returncode != 0:
            print(f"open failed: {opened.stderr}")
            return None
        return self.wait_ready()

    def pids(self):
        return [int(p) for p in run("pgrep", "-f", os.path.join(self.path, "Contents/MacOS/")).stdout.split()]

    def wait_ready(self):
        return wait(lambda: os.path.exists(SOCKET) and self.rpc("updates.status").get("build"), 90)

    def status(self):
        return self.rpc("updates.status")

    def quit(self, end_everything=False):
        pids = self.pids()
        # A remembered End Everything keeps the workspaces on a scripted quit;
        # the flag asks for End Everything outright.
        self.rpc("action.run", {"id": "quit", "args": {"endEverything": True}} if end_everything else {"id": "quit"})
        # Only the app's own quit ends it; a quit that hangs is reported, not signalled.
        if not wait(lambda: not any(run("kill", "-0", str(p)).returncode == 0 for p in pids), 90):
            print(f"quit did not end {pids} within 90 s; not signalling them")


def stage_update(app, label, expected_build=None):
    # Keep distinct recent responses, including RPC errors and lost sockets. The
    # last read alone can be empty after a failure or an automatic relaunch.
    states = deque(maxlen=12)
    def observe():
        state = app.status()
        if not states or state != states[-1]:
            states.append(state)
        return state

    observe()
    check_result = app.rpc("action.run", {"id": "palette.checkForUpdates"})
    def ready():
        state = observe()
        if state.get("phase") == "installing":
            return state
        if expected_build and bundle_build(app.path) == expected_build:
            return {"phase": "replaced", "build": expected_build}
        return None
    s = wait(ready, 900, 2)
    log = "\n".join(observe().get("log", []))
    print("[DIAGNOSTIC] " + json.dumps({"label": label, "check_result": check_result,
                                      "states": list(states)}), flush=True)
    record(f"{label}: update downloaded, verified and staged", bool(s), f"detected {s.get('detected_version') if s else None}")
    # `badge` describes staged availability. `card` is the separate notice
    # card, not the staged update card; this does not prove rendered placement.
    if label == "idle path" and s is not None and s.get("phase") == "replaced":
        record(f"{label}: update installed before a staged card was observed", True,
               f"bundle build {s.get('build')}")
    elif s is not None and "badge" in s:
        ok = bool(s.get("badge")) and s.get("card") is None
        record(f"{label}: status reports a staged badge and no notice card", ok,
               json.dumps({"badge": s.get("badge"), "card": s.get("card")}))
    elif s is not None:
        record(f"{label}: status reports a staged badge and no notice card", "PENDING", "this build predates the pill")
    return s, log



def print_install_logs(since, app_log):
    """A failed install on quit names its cause: the app's last updater lines, then the
    updater's and Sparkle's unified log from the quit on (c-3683c5e238)."""
    print("=== app updater log before the quit (updates.status)")
    print(app_log or "(empty)")
    for title, predicate in (
        ("updater", 'subsystem == "com.cmuxterm.app.next" AND category == "updater"'),
        ("sparkle", 'subsystem BEGINSWITH "org.sparkle-project" OR process CONTAINS "Autoupdate" OR process CONTAINS "Updater"'),
    ):
        out = run("log", "show", "--start", since, "--style", "compact", "--info", "--debug", "--predicate", predicate).stdout
        print(f"=== {title} unified log since {since} ({len(out.splitlines())} lines, last 150)")
        print("\n".join(out.splitlines()[-150:]))

class StableDone(Exception):
    """The stable run is finished (its one leg is the click path); skip the nightly-only legs."""


def stable_click_leg(app, path, to_item):
    """What a person on the stable release gets: the stable app does not download by itself (automatic downloads are
    off there, a default this run leaves alone), so it finds the newest build on the Stable feed, shows it, and one
    click (palette.applyUpdateIfAvailable, the Install button) downloads, installs and relaunches into it."""
    check = app.rpc("action.run", {"id": "palette.checkForUpdates"})
    detected = wait(lambda: app.status().get("detected_version") if str(app.status().get("detected_version") or "").endswith(to_item["build"]) else None, 120, 2)
    record("stable: the older build found the newest build on the Stable feed", bool(detected),
           f"detected {detected}; check {json.dumps((check or {}).get('result'))}")
    app.rpc("action.run", {"id": "palette.applyUpdateIfAvailable"})
    # Sparkle downloads, installs and relaunches by itself (no launch environment).
    relaunched = wait(lambda: bundle_build(path) == to_item["build"] and app.status().get("build") == to_item["build"], 900, 2)
    record("stable: one click installed and Sparkle relaunched", bool(relaunched), f"bundle {bundle_build(path)}")
    check_relaunched_build(app, path, to_item["build"], "stable click path")
    raise StableDone()


def main():
    preflight()
    before = snapshot()
    work = tempfile.mkdtemp(prefix="cmux-update-e2e-")
    config = os.path.join(work, "cmux.json")
    with open(config, "w") as f:
        json.dump({"app": {"quitBehavior": "keep"}, "updates": {"installOnQuit": True}}, f)
    log = open(os.path.join(work, "app.log"), "a")
    try:
        items = feed_items()
        by_build = {i["build"]: i for i in items}
        to_item = by_build[opts.to_build] if opts.to_build else items[0]
        from_item = by_build.get(opts.from_build) if opts.from_build else items[1]
        if from_item is None:
            # A build that fell off the feed: its DMG stays next to the feed (a regression can live in its updater).
            base = items[0]["url"].rsplit("-", 1)[0]
            from_item = {"build": opts.from_build, "url": f"{base}-{opts.from_build}.dmg", "deltas": {}}
        print(f"feed {opts.feed}: {len(items)} items; {from_item['build']} -> {to_item['build']}")
        apps = os.path.join(work, "apps")
        os.makedirs(apps)
        path = install(from_item, apps)
        check_identity(path)
        record("installed the older build", bundle_build(path) == from_item["build"], bundle_build(path))

        app = App(path, config)
        record("older build launched, control socket answers", bool(app.launch(log)))
        if opts.channel == "stable":
            stable_click_leg(app, path, to_item)
        note_sessions(work)
        app.cli("workspace", "create", "--name", "update-e2e")
        terminal = wait(lambda: next(iter(app.cli_json("terminal", "list") or []), None), 30)
        term = terminal.get("id") if isinstance(terminal, dict) else None
        token = f"before-update-{int(time.time())}"
        app.cli("terminal", term or "-", "write", "--text", f"echo {token}; echo $$ > {work}/shell.pid\n")
        screen = lambda: app.cli("terminal", term or "-", "screen", "read").stdout
        record("terminal ran before the update", bool(term and wait(lambda: token in screen(), 20)), f"terminal {term}")
        shell_pid = wait(lambda: open(f"{work}/shell.pid").read().strip() if os.path.exists(f"{work}/shell.pid") else None, 10)
        s, sparkle_log = stage_update(app, "idle path" if opts.idle else "quit path",
                                      expected_build=to_item["build"] if opts.idle else None)
        if to_item["deltas"].get(from_item["build"]):
            # Sparkle keeps the download in its cache until it installs.
            cache = f"{HOME}/Library/Caches/{BUNDLE_ID}"
            files = [f for _, _, names in os.walk(cache) for f in names]
            deltas = [f for f in files if f.endswith(".delta")]
            record("delta update used", bool(deltas), ", ".join(deltas) or f"no .delta in the Sparkle cache ({len(files)} files)")
        if opts.idle:
            replaced = wait(lambda: bundle_build(path) == to_item["build"], 300, 2)
            record("idle install replaced the bundle without a click", bool(replaced),
                   f"bundle build {bundle_build(path)}")
            record("idle install relaunched", bool(wait(lambda: app.status().get("build") == to_item["build"], 90)),
                   app.status().get("build"))
        else:
            # The quit leg needs updates.installOnQuit on (off by default, the nightly restart
            # policy). The harness's settings file asks for it; print what the app read from it,
            # then write the file again and read the value back.
            for key in ("updates.installOnQuit", "app.quitBehavior"):
                print(f"settings.get {key} at launch: {json.dumps(app.rpc('settings.get', {'path': key}))} (harness file {app.config})")
            # settings.set refuses these keys (setting_user_only: only a person may change them), so
            # the file is the harness's one route. Show what the file holds now and what the app
            # loaded from it, then write it again: the app's file watcher reloads it.
            with open(app.config) as f:
                print(f"harness file now: {f.read()}")
            root = (app.rpc("settings.get", {}) or {}).get("value")
            print(f"settings root keys: {sorted(root) if isinstance(root, dict) else root!r}; "
                  f"updates={json.dumps((root or {}).get('updates') if isinstance(root, dict) else None)}")
            with open(app.config, "w") as f:
                json.dump({"app": {"quitBehavior": "keep"}, "updates": {"installOnQuit": True}}, f)
            on = wait(lambda: (app.rpc("settings.get", {"path": "updates.installOnQuit"}) or {}).get("value") is True, 20)
            record("install on quit turned on before the quit", bool(on),
                   json.dumps(app.rpc("settings.get", {"path": "updates.installOnQuit"})))
            time.sleep(1)  # the updater follows the settings stream; let it apply the change
            for pid in app.pids():
                env = run("ps", "eww", "-o", "command=", "-p", str(pid)).stdout.split()
                print(f"app pid {pid} cmux env: {[e for e in env if e.startswith(('CMUX', 'MUX_'))]}")
            quit_started = time.strftime("%Y-%m-%d %H:%M:%S")
            still = app.pids()
            pre_quit_log = "\n".join(app.status().get("log", [])) or sparkle_log
            app.quit()
            left = [p for p in still if run("kill", "-0", str(p)).returncode == 0]
            print(f"quit: pids before {still}, still running after the quit wait {left}")
            installed = bool(wait(lambda: bundle_build(path) == to_item["build"], 300, 2))
            record("install on quit replaced the bundle", installed, f"bundle build {bundle_build(path)}")
            if not installed:
                print_install_logs(quit_started, pre_quit_log)
            record("relaunched", bool(app.launch(log)))
        record("running the newest build", app.status().get("build") == to_item["build"], app.status().get("build"))
        check_relaunched_build(app, path, to_item["build"], "idle path" if opts.idle else "quit path")
        record("terminal output kept across the update", bool(wait(lambda: token in screen(), 20)))
        alive = shell_pid and run("kill", "-0", shell_pid).returncode == 0
        record("terminal shell process survived (daemon kept it)", bool(alive), f"pid {shell_pid}")
        token2 = f"after-update-{int(time.time())}"
        app.cli("terminal", term or "-", "write", "--text", f"echo {token2}\n")
        record("terminal still answers after the update", bool(wait(lambda: token2 in screen(), 20)))
        if opts.click and len(items) > 2:
            app.quit()
            old = next(i for i in items if i["build"] not in (to_item["build"], from_item["build"]))
            shutil.rmtree(path)
            path = install(old, apps)
            app = App(path, config)
            record("click path: older build launched", bool(app.launch(log)))
            stage_update(app, "click path")
            app.rpc("action.run", {"id": "palette.applyUpdateIfAvailable"})
            # Sparkle relaunches the app by itself (no launch environment).
            relaunched = wait(lambda: bundle_build(path) == to_item["build"] and app.status().get("build") == to_item["build"], 300, 2)
            record("click path: one click installed and Sparkle relaunched", bool(relaunched), f"bundle {bundle_build(path)}")
            check_relaunched_build(app, path, to_item["build"], "click path")

        record("rollback refused when the store schema is newer", "PENDING", "cmux update rollback is not built yet")
    except StableDone:
        pass
    finally:
        try:
            with open(config, "w") as f:
                json.dump({"app": {"quitBehavior": "end-everything"}}, f)
            # The app reloads cmux.json from its file watcher: wait until it reports the new quit behavior.
            # Best effort (the quit below asks for End Everything outright too).
            if not wait(lambda: (app.rpc("settings.get", {"path": "app.quitBehavior"}) or {}).get("value") not in (None, "keep"), 10, 0.1):
                print("final quit: the app never reported the new app.quitBehavior in 10 s; quitting anyway")
            app.quit(end_everything=True)
        except Exception as error:  # noqa: BLE001 - cleanup continues
            print(f"final quit: {error}")
        log.close()
        cleanup(before, work)
    failed = [r for r in results if r[1] == "FAIL"]
    print(json.dumps({"results": results, "ok": not failed}, indent=1))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
