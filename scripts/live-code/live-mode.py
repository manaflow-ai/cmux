#!/usr/bin/env python3
"""Swift live mode: restart a running tagged cmux NEXT into its live code build, and back.

Leo (2026-11-05): "toggling it on will slow things because the functions become more... loose? But
there should likely be a way to switch it on and off for when you're hot-building", then: "Yes
build that 'restart into the live-code build and back'".

The live code build (scripts/live-code/build.sh: CmuxNextApp unoptimized, a file at a time,
interposable calls) is slower and bigger than the normal build, and that cost is in how the app is
built, so live mode swaps builds instead of flipping a setting.

Then: "For the swift bit why can't we simply apply after switching the build?" So it is one flow:

  start   build (once per commit, cached) the live code build of the checkout's HEAD, turn
          Labs > Live Code (`labs.liveCode`) on, restart into it keeping every session, and patch
          in every CmuxNextApp file that differs from what that build compiled: the edits apply now.
          When the tag already has a live code build of an earlier commit and everything since
          patches in, start reuses it and patches the difference in: no build (`--fresh` builds).
  watch   (started by start, in the background) patch each saved file in; once saves go quiet,
          make the optimized build of the edited checkout. Ends when live mode does.
  stop    turn Live Code off and restart into that optimized build, sessions kept (`--discard`:
          the build that ran before live mode).
  status  one line: which build runs, since when, the patches, what waits for the stop build.
  patch   compile edited Swift files against the running live code build (scripts/live-code/patch.py).
  reload-patch (scripts/reload.sh, before building) patch a running tagged DEV live build when
          every change since its build patches in: the reload is the patch. Exit 3: build.
  adopt   (scripts/reload.sh, after a tagged DEV launch) the DEV build is already the live code build:
          record it as the tag's live build and start the watcher. No build, no restart.

Leo (2026-12-08): "what even causes us to need to rebuild the whole app JUST for swift/its ui
anyways. shouldn't there be ways to just... not?" So a tagged Debug build is the live code build
(scripts/reload.sh, `--no-live-code` opts out) and every save patches in from its first launch:
`adopt` is the whole of start for it, and stop only ends the watcher.

  scripts/live-code/live-mode.py start [--tag TAG] [--fresh] [--detach] [--json]
  scripts/live-code/live-mode.py stop [--discard] [--tag TAG] [--detach] [--json]
  scripts/live-code/live-mode.py status [--tag TAG] [--json]
  scripts/live-code/live-mode.py patch [--tag TAG] FILE.swift...

Edits that can't apply live wait for the stop build: a stored property or other change of a
type's layout (the app refuses the patch), a file of another module, a new or deleted file.

Only a tagged DEV build switches (`scripts/reload.sh --tag TAG`). A NIGHTLY has no live code
variant to restart into yet, and a Release build loads only team-signed patches (cmux#13742).

~/Library/Caches/cmux-next/live-mode/<tag>/ keeps, per commit, the live build folder (its
xcodebuild.log is what patches compile with), the Swift it compiled and live.app while it is not
installed; before.app, the build that ran before live mode; edited.app, the optimized build of the
edited checkout. A swap is two renames on one volume.
"""
import argparse
import fcntl
import hashlib
import json
import mmap
import os
import plistlib
import queue
import pwd
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass
try:
    import live_frames  # noqa: E402  (a frame of each applied patch in the chat, RFD 0152)
except ImportError:  # a copy outside scripts/: no frames
    live_frames = None

TREE = Path(__file__).resolve().parents[2]
QUIT_TIMEOUT_S = 30
FORCE_EXIT_TIMEOUT_S = 5
LAUNCH_TIMEOUT_S = 120
LOADED_TIMEOUT_S = 60
PREVIEW_NAME = "preview.json"
NIGHTLY_REFUSAL = (
    "live mode switches only a tagged DEV build (scripts/reload.sh --tag TAG). This app is {bundle}: "
    "a NIGHTLY has no live code build of its commit to restart into, and a Release build would load "
    "only team-signed patches (cmux#13742), which a person's own checkout cannot make. On a NIGHTLY "
    "you can try a pull request's web side live (cmux live start) and its Swift side in a copy "
    "(scripts/cmux-next/try-pr.sh N --live-code LOG); you can't patch the NIGHTLY's own Swift."
)


class Refused(Exception):
    """What the person reads, with exit code 1."""


_SLUG_RE = re.compile(r"[^a-z0-9]+")
_SOCK_TAG_RE = re.compile(r"/cmux-debug-([a-z0-9-]+)\.sock$")
_HEX_COMMIT_RE = re.compile(r"[0-9a-f]{7,40}")


def slug(tag):
    """reload.sh's tag slug (scripts/lib/mobile-attach.sh cmux_attach__slug_raw)."""
    return _SLUG_RE.sub("-", tag.lower()).strip("-")


def cache_root(tag_slug, home=None):
    home = Path(home or account_home())
    return home / "Library/Caches/cmux-next/live-mode" / tag_slug


def live_folder(home=None):
    """The folder Labs > Live Code watches (LiveCode.labsSwitch, LiveFolder.standard): under the
    account home, as the app resolves it, not $HOME."""
    home = Path(home or account_home())
    return home / "Library/Caches/cmux-next/live-code"


def state_folder(state):
    """The live folder the tag's app watches: a DEV live build's own (its Info.plist's
    CMUX_LIVE_CODE_DIR, one per tag, so two tags never load each other's patches), else the
    person's (Labs > Live Code)."""
    return Path(state["folder"]) if state.get("folder") else live_folder()


def socket_path(args):
    if args.socket:
        return args.socket
    tag = args.tag or os.environ.get("CMUX_TAG")
    if not tag:
        named = _SOCK_TAG_RE.search(os.environ.get("CMUX_SOCKET_PATH", ""))
        tag = named.group(1) if named else None
    if tag:
        return tagged_socket(slug(tag))
    raise Refused("name the tagged build: --tag TAG (or run this in one of its terminals)")


def account_home():
    """The home the app resolves (`FileManager.homeDirectoryForCurrentUser`): the password
    database's, which a shell's $HOME can differ from (a fleet step sets its own)."""
    try:
        return pwd.getpwuid(os.getuid()).pw_dir
    except KeyError:
        return str(Path.home())


def tagged_socket(tag_slug, home=None):
    """A tagged DEV build's control socket (ControlSocketPath.swift): the state folder's, which the
    app keeps a /tmp link to; the /tmp name when only it is there (a path too long to move)."""
    name = f"cmux-debug-{tag_slug}.sock"
    homes = [home] if home else [account_home(), os.environ.get("HOME")]
    states = [Path(h) / ".local/state/cmux" / name for h in homes if h]
    for path in [*states, Path("/tmp") / name]:
        if path.exists():
            return str(path)
    return str(states[0])


def call(path, method, params=None, timeout=10.0):
    """One request on the app's control socket; the result, or raises Refused with its error."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(timeout)
        conn.connect(path)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        chunks = []
        while True:
            chunk = conn.recv(1 << 20)
            if not chunk:
                break
            chunks.append(chunk)
            if chunk.endswith(b"\n"):
                break
        data = b"".join(chunks)
    answer = json.loads(data or b"{}")
    if answer.get("error"):
        error = answer["error"]
        raise Refused(error.get("message") if isinstance(error, dict) else str(error))
    return answer.get("result")


def answers(path):
    try:
        call(path, "system.ping", timeout=2.0)
        return True
    except (OSError, ValueError, Refused):
        return False


def app_info(app):
    with open(Path(app) / "Contents/Info.plist", "rb") as f:
        return plistlib.load(f)


def executable(app):
    info = app_info(app)
    return Path(app) / "Contents/MacOS" / info.get("CFBundleExecutable", "cmux")


def binary_id(app):
    """The installed executable's identity: a rename keeps it, a new build changes it."""
    st = os.stat(executable(app))
    return f"{st.st_dev}:{st.st_ino}"


def git(tree, *argv):
    out = subprocess.run(["git", "-C", str(tree), *argv], capture_output=True, text=True)
    return out.stdout.strip() if out.returncode == 0 else ""


def same_commit(left, right):
    """Whether two commit names (full or abbreviated, at least 7 hex digits) name one commit."""
    short = min(len(left), len(right))
    return short >= 7 and left[:short] == right[:short]


def sessions(path):
    """Workspace ids and terminal ids the app shows (snapshot.get), to compare across a restart."""
    topology = (call(path, "snapshot.get", timeout=10.0) or {}).get("topology") or {}
    return topology_sessions(topology)


def topology_sessions(topology):
    """Workspace ids, tab ids and the terminals still running (a tab whose terminal is not `dead`)."""
    workspaces, tabs, terminals = set(), set(), set()
    for workspace in topology.get("workspaces") or []:
        if workspace.get("id"):
            workspaces.add(workspace["id"])
        for screen in workspace.get("screens") or []:
            for pane in screen.get("panes") or []:
                for tab in pane.get("tabs") or []:
                    if tab.get("id"):
                        tabs.add(tab["id"])
                    if tab.get("terminal") and not tab.get("dead"):
                        terminals.add(tab["terminal"])
    return {"workspaces": sorted(workspaces), "tabs": sorted(tabs), "terminals": sorted(terminals),
            "loaded": bool(topology.get("loaded"))}


def kept(before, after):
    """Every workspace, tab and running terminal from before the restart is there after it."""
    out, lost = {}, []
    for key in ("workspaces", "tabs", "terminals"):
        gone = sorted(set(before.get(key, [])) - set(after.get(key, [])))
        out[key] = f"{len(before.get(key, [])) - len(gone)}/{len(before.get(key, []))}"
        lost += gone
    return {**out, "all": not lost, "lost": lost}


def wait_exit(pid, timeout):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.05)
    return False


def quit_keep_sessions(pid):
    """SIGTERM is "Quit, keep sessions" with no alert (QuitSignal.swift), the stop reload.sh uses
    (scripts/lib/stop-app-instances.sh): a second SIGTERM is the force exit, never SIGKILL."""
    os.kill(pid, signal.SIGTERM)
    if wait_exit(pid, QUIT_TIMEOUT_S):
        return
    os.kill(pid, signal.SIGTERM)
    if not wait_exit(pid, FORCE_EXIT_TIMEOUT_S):
        raise Refused(f"cmux (pid {pid}) did not quit; nothing was swapped")


def bundle_pids(app):
    """Pids of the processes running an executable inside `app` (the bundle this script launched)."""
    inside = str(Path(app)) + "/Contents/MacOS/"
    listing = subprocess.run(["/bin/ps", "-axo", "pid=,comm="], capture_output=True, text=True).stdout
    pids = []
    for line in listing.splitlines():
        pid, _, command = line.strip().partition(" ")
        if command.strip().startswith(inside) and pid.isdigit():
            pids.append(int(pid))
    return pids


def move(source, target):
    """Rename `source` to `target` (one volume: instant), else copy it with ditto and remove it."""
    source, target = Path(source), Path(target)
    if target.exists():
        shutil.rmtree(target)
    target.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.rename(source, target)
    except OSError:
        subprocess.run(["/usr/bin/ditto", str(source), str(target)], check=True)
        shutil.rmtree(source)


def launch(app, bundle_id):
    """Start the swapped bundle the way its last reload did: the tag's one-shot launchd job holds the
    tagged environment (reload.sh), so run it again; without one, open the bundle (its LSEnvironment
    carries the same values)."""
    label = f"gui/{os.getuid()}/{bundle_id}.reload"
    if subprocess.run(["/bin/launchctl", "print", label], capture_output=True).returncode == 0:
        if subprocess.run(["/bin/launchctl", "kickstart", label], capture_output=True).returncode == 0:
            return "launchd"
    subprocess.run(["/usr/bin/open", "-n", "-g", str(app)], check=True)
    return "open"


def wait_ready(path, timeout_answer=LAUNCH_TIMEOUT_S, timeout_loaded=LOADED_TIMEOUT_S):
    end = time.monotonic() + timeout_answer
    while not answers(path):
        if time.monotonic() > end:
            raise Refused(f"the restarted app did not answer on {path} within {timeout_answer} s")
        time.sleep(0.1)
    end = time.monotonic() + timeout_loaded
    while True:
        try:
            if sessions(path)["loaded"]:
                return
        except (OSError, ValueError, Refused):
            pass
        if time.monotonic() > end:
            # Answering but never loaded is a failed start: the caller puts the old build back.
            raise Refused(f"the restarted app answered but did not load its windows within {timeout_loaded} s")
        time.sleep(0.1)


def swap(path, ident, into, keep_as, swapped=None):
    """Quit the app behind `path` keeping sessions, install `into` at its bundle path (the
    installed one goes to `keep_as`), start it, and wait for it. `swapped(binary)` runs once the
    bundles are renamed, before the launch, so the state on disk already names what is installed.
    A launch that fails puts the old bundle back and starts it. Returns the timings and sessions."""
    app = ident["app_bundle_path"]
    before = sessions(path)
    started = time.monotonic()
    quit_keep_sessions(int(ident["pid"]))
    down = time.monotonic()
    move(app, keep_as)
    try:
        move(into, app)
    except Exception:
        move(keep_as, app)
        launch(app, ident["bundle_id"])
        raise
    if swapped:
        swapped(binary_id(app))
    try:
        how = launch(app, ident["bundle_id"])
        wait_ready(path)
    except (OSError, subprocess.CalledProcessError, Refused) as failure:
        undo_failed_launch(path, ident, app, into, keep_as, swapped)
        raise Refused(f"{failure}; the build that ran before is back") from failure
    ready = time.monotonic()
    after = sessions(path)
    return {"restart_s": round(ready - started, 2), "quit_s": round(down - started, 2),
            "launch_s": round(ready - down, 2), "launched_by": how, "sessions": kept(before, after),
            "binary": binary_id(app)}


def undo_failed_launch(path, ident, app, into, keep_as, swapped):
    """The swapped build did not come up: quit whatever of it runs, rename the bundles back and
    start the old one, so the person is never left without their app. One that hangs before its
    socket opens is found by its executable in the bundle this script just started; while one still
    runs, the old build is put back on disk but not started, so two apps never share the tag."""
    pids = set(bundle_pids(app))
    if answers(path):
        try:
            pids.add(int((call(path, "system.identify") or {}).get("pid") or 0))
        except (OSError, ValueError, Refused):
            pass
    stuck = []
    for pid in sorted(pids - {0}):
        try:
            quit_keep_sessions(pid)
        except ProcessLookupError:
            pass
        except (OSError, Refused):
            stuck.append(pid)
    move(app, into)
    move(keep_as, app)
    if swapped:
        swapped(None)
    if stuck:
        raise Refused(f"the replacement build (pid {', '.join(map(str, stuck))}) did not quit; the build that ran "
                      "before is back on disk but not started")
    launch(app, ident["bundle_id"])
    try:
        wait_ready(path)
    except Refused:
        pass  # the old build is back on disk and started; the caller reports the first failure


def live_code_setting(path, on):
    """Labs > Live Code. A socket write of this user-only key asks the person on a native sheet
    (`--confirm`), so an agent cannot turn it on alone; the app's own button sets it first."""
    current = (call(path, "settings.get", {"path": ["labs", "liveCode"]}) or {}).get("value")
    if bool(current) == on:
        return "unchanged"
    print(f"live mode: approve Labs > Live Code {'on' if on else 'off'} in cmux", file=sys.stderr, flush=True)
    call(path, "settings.set", {"path": ["labs", "liveCode"], "value": on, "confirm": True}, timeout=125.0)
    return "set"


def read_state(root):
    try:
        return json.loads((root / "state.json").read_text())
    except (OSError, ValueError):
        return {}


def write_state(root, state):
    root.mkdir(parents=True, exist_ok=True)
    # A temporary file renamed over state.json: a reader (stop, watch, status) never sees half of it.
    temp = root / f"state.json.{os.getpid()}.tmp"
    temp.write_text(json.dumps(state, indent=2) + "\n")
    os.replace(temp, root / "state.json")
    # `cmux live stop|status --swift` finds this checkout's script from here when run elsewhere.
    (root.parent / "tree").write_text(str(TREE) + "\n")
    name_preview(root.parent, state)


def name_preview(folder, state):
    """While a live-code build runs, preview.json names its control socket, so acpmux's turn frames
    (`hub/turn_frames.rs` live_socket) shoot that window in the chat's preview, not the app the chat
    runs in (RFD 0152: Swift Debug live-code in the preview window). Gone once live mode is off."""
    named = folder / PREVIEW_NAME
    tag = state.get("tag")
    if state.get("mode") == "live" and state.get("binary") and tag:
        temp = folder / f"{PREVIEW_NAME}.{os.getpid()}.tmp"
        temp.write_text(json.dumps({"socket": tagged_socket(slug(tag)), "tag": tag}) + "\n")
        os.replace(temp, named)
    else:
        named.unlink(missing_ok=True)


def identify(path):
    if not answers(path):
        raise Refused(f"no tagged cmux answers on {path}")
    ident = call(path, "system.identify") or {}
    bundle = ident.get("bundle_id") or "?"
    if not bundle.startswith("com.cmuxterm.app.debug.") or not ident.get("app_bundle_path"):
        raise Refused(NIGHTLY_REFUSAL.format(bundle=bundle))
    return ident


def build_live(tree, tag, entry, log, installed):
    """scripts/live-code/build.sh, build-only: the running app keeps running while it builds. It
    builds in the tag's own live derived data (beside the commits' entries, reused from commit to
    commit), so the normal build's derived data is untouched and a patch compiles against the live
    build's intermediates."""
    entry.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, CMUX_LIVE_CODE_KEEP_APP=str(entry / "live.app"),
               CMUX_LIVE_CODE_DERIVED_DATA=str(entry.parent / "derived-data"), CMUX_RELOAD_INSTALLED_APP=str(installed))
    started = time.monotonic()
    with open(log, "a") as out:
        done = subprocess.run(["bash", str(tree / "scripts/live-code/build.sh"), str(entry / "build"), tag, "debug"],
                              cwd=tree, env=env, stdout=out, stderr=subprocess.STDOUT)
    if done.returncode != 0 or not (entry / "live.app").is_dir():
        raise Refused(f"the live code build failed; its log is {log}")
    return round(time.monotonic() - started, 1)


def now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# The edited tree. The live code build compiles the checkout as it is; a patch compiles a file of
# CmuxNextApp against that build. So each live build records the Swift it was compiled from, and
# every file that differs from it later is patched in (start), or waits for a build (stop).
SOURCES = "Packages/macOS/CmuxNext/Sources"
# Existing files of every CmuxNext module patch live: the live code build compiles each one a file at
# a time and links them all into the one executable, and patch.py compiles a file with its own module's
# command. The views live in many modules (CmuxNextHome, CmuxNextSettingsWindow, CmuxNextCloudUI...).
# The watcher reads these modules' commands before the first save; any other's on its first save.
PATCHED_MODULES = ("CmuxNextApp", "CmuxNextDesign")
PATCHED_PREFIX = "CmuxNext"


def in_patched_module(rel):
    parts = rel[len(SOURCES) + 1:].split("/") if rel.startswith(f"{SOURCES}/") else []
    return len(parts) > 1 and parts[0].startswith(PATCHED_PREFIX)
QUIET_S = 20  # no save for this long: the optimized build of the edits starts in the background
WATCH_MAX_S = 24 * 3600
POLL_S = 1.0  # how often the watcher checks live mode is still on, and the scan interval without file events
SETTLE_S = 0.01  # events this close to a save's first are the same save


def _sha1_raw_fd(path):
    """SHA-1 hex digest via raw POSIX open/read/close (3 syscalls/file instead of Python open()'s 6)."""
    fd = os.open(path, os.O_RDONLY)
    try:
        h = hashlib.sha1()
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            h.update(chunk)
        return h.hexdigest()
    finally:
        os.close(fd)


def _mtime_and_sha1_raw_fd(path):
    """(mtime_ns, sha1_hex) in one open + fstat(fd) + read + close (avoids path-based stat walk)."""
    fd = os.open(path, os.O_RDONLY)
    try:
        mtime = os.fstat(fd).st_mtime_ns
        h = hashlib.sha1()
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            h.update(chunk)
        return mtime, h.hexdigest()
    finally:
        os.close(fd)


def swift_sources(tree, seen=None):
    """{relative path: (mtime_ns, sha1)} of the app's Swift sources. `seen` (the last answer) skips
    hashing a file whose mtime did not move, so a watcher's scan reads only what was saved."""
    out = {}
    seen_get = seen.get if seen else None
    stack = [(os.path.join(str(tree), SOURCES), SOURCES)]
    while stack:
        cur_dir, rel_dir = stack.pop()
        try:
            it = os.scandir(cur_dir)
        except OSError:
            continue
        with it:
            for entry in it:
                name = entry.name
                try:
                    is_dir = entry.is_dir(follow_symlinks=False)
                except OSError:
                    continue
                rel = f"{rel_dir}/{name}"
                if is_dir:
                    stack.append((entry.path, rel))
                    continue
                if not name.endswith(".swift"):
                    continue
                if seen_get is None:
                    try:
                        out[rel] = _mtime_and_sha1_raw_fd(entry.path)
                    except OSError:
                        continue
                    continue
                try:
                    mtime = entry.stat(follow_symlinks=True).st_mtime_ns
                except OSError:
                    continue
                old = seen_get(rel)
                if old and old[0] == mtime:
                    out[rel] = old
                    continue
                try:
                    out[rel] = (mtime, _sha1_raw_fd(entry.path))
                except OSError:
                    continue
    return out


def rescanned(tree, seen, paths):
    """`seen` with only `paths` (absolute, as file events name them) looked at again: a save costs the
    files it touched, not a walk of every Swift source."""
    out = dict(seen)
    roots = {os.path.realpath(tree), os.path.abspath(tree)}
    for path in paths:
        rel = next((os.path.relpath(path, root) for root in roots if path.startswith(root + os.sep)), None)
        if not rel or not rel.endswith(".swift") or not rel.startswith(SOURCES + "/"):
            continue
        try:
            mtime = os.stat(path).st_mtime_ns
        except OSError:
            out.pop(rel, None)  # deleted, or renamed away
            continue
        old = seen.get(rel)
        if old and old[0] == mtime:
            continue
        try:
            out[rel] = (mtime, _sha1_raw_fd(path))
        except OSError:
            out.pop(rel, None)
    return out


class FileEvents:
    """FSEvents on one folder (macOS, through ctypes): file-level events, no latency, no deferral, the
    same stream the dev-loop probe measured (scripts/measure/dev-loop/swift_inject/probe.swift).
    `wait(timeout)` answers the paths changed since the last call, an empty set when none changed in
    `timeout`, or None when the paths are unknown (events were dropped): then the caller scans all."""

    NO_DEFER, FILE_EVENTS = 0x02, 0x10
    MUST_SCAN = 0x01 | 0x02 | 0x04 | 0x20  # MustScanSubDirs, UserDropped, KernelDropped, RootChanged
    IS_DIR, DIR_MOVED = 0x20000, 0x100 | 0x200 | 0x800  # a folder made, removed or renamed: its files moved
    SINCE_NOW = 0xFFFFFFFFFFFFFFFF

    def __init__(self, folder):
        import ctypes
        self.events = queue.Queue()
        cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        cs = ctypes.CDLL("/System/Library/Frameworks/CoreServices.framework/CoreServices")
        system = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        cf.CFStringCreateWithCString.restype = ctypes.c_void_p
        cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
        cf.CFArrayCreate.restype = ctypes.c_void_p
        cf.CFArrayCreate.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p), ctypes.c_long, ctypes.c_void_p]
        callback_type = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t,
                                         ctypes.POINTER(ctypes.c_char_p), ctypes.POINTER(ctypes.c_uint32),
                                         ctypes.c_void_p)
        cs.FSEventStreamCreate.restype = ctypes.c_void_p
        cs.FSEventStreamCreate.argtypes = [ctypes.c_void_p, callback_type, ctypes.c_void_p, ctypes.c_void_p,
                                           ctypes.c_uint64, ctypes.c_double, ctypes.c_uint32]
        cs.FSEventStreamSetDispatchQueue.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        cs.FSEventStreamStart.restype = ctypes.c_bool
        cs.FSEventStreamStart.argtypes = [ctypes.c_void_p]
        system.dispatch_queue_create.restype = ctypes.c_void_p
        system.dispatch_queue_create.argtypes = [ctypes.c_char_p, ctypes.c_void_p]

        def heard(_stream, _info, count, paths, flags, _ids):
            at = time.time()
            batch = []
            for i in range(count):
                if flags[i] & self.MUST_SCAN or (flags[i] & self.IS_DIR and flags[i] & self.DIR_MOVED):
                    batch = None
                    break
                batch.append(os.fsdecode(paths[i]))
            self.events.put((at, batch))

        self.callback = callback_type(heard)  # kept: the stream calls it for as long as it runs
        path = cf.CFStringCreateWithCString(None, os.fsencode(os.path.realpath(folder)), 0x08000100)
        values = (ctypes.c_void_p * 1)(path)
        callbacks = ctypes.addressof(ctypes.c_char.in_dll(cf, "kCFTypeArrayCallBacks"))
        paths = cf.CFArrayCreate(None, values, 1, callbacks)
        self.stream = cs.FSEventStreamCreate(None, self.callback, None, paths, self.SINCE_NOW, 0.0,
                                             self.NO_DEFER | self.FILE_EVENTS)
        if not self.stream:
            raise OSError("FSEventStreamCreate failed")
        cs.FSEventStreamSetDispatchQueue(self.stream, system.dispatch_queue_create(b"cmux.live-mode.watch", None))
        if not cs.FSEventStreamStart(self.stream):
            raise OSError("FSEventStreamStart failed")

    def wait(self, timeout, settle=SETTLE_S):
        """(first event's time, paths or None), or (None, set()) when nothing changed in `timeout`.
        Events within `settle` of the first are one save (an editor's write, then its rename)."""
        try:
            first, paths = self.events.get(timeout=timeout)
        except queue.Empty:
            return None, set()
        paths = None if paths is None else set(paths)
        deadline = time.monotonic() + settle
        while True:
            try:
                _, more = self.events.get(timeout=max(0.0, deadline - time.monotonic()))
            except queue.Empty:
                return first, paths
            paths = None if paths is None or more is None else paths | set(more)


class PollEvents:
    """Where FSEvents is not there (not macOS, or it failed to start): every `timeout` the caller
    scans all, as the watcher always did."""

    def wait(self, timeout, settle=0.0):
        time.sleep(timeout)
        return time.time(), None


def file_events(folder):
    try:
        return FileEvents(folder) if sys.platform == "darwin" else PollEvents()
    except (OSError, AttributeError, ValueError) as failure:
        safe_print(f"{now()} file events unavailable ({failure}); scanning every {POLL_S:.0f} s", flush=True)
        return PollEvents()


def changed_sources(built, now_sources):
    """Classify edits to existing CmuxNext module files as patchable. Other modules, additions,
    and deletions wait for the optimized build that stop restarts into."""
    patchable, waiting = [], []
    built_get = built.get
    matched = 0
    for rel, is_ in now_sources.items():
        was = built_get(rel)
        if was is not None:
            matched += 1
            if (was and was[1]) == (is_ and is_[1]):
                continue
            (patchable if in_patched_module(rel) and was and is_ else waiting).append(rel)
        else:
            if not is_ or is_[1] is None:
                continue
            waiting.append(rel)
    if matched < len(built):
        for rel in built:
            if rel not in now_sources:
                waiting.append(rel)
    patchable.sort()
    waiting.sort()
    return patchable, waiting


def save_sources(path, sources):
    path.write_text(json.dumps({rel: list(v) for rel, v in sources.items()}) + "\n")


def load_sources(path):
    try:
        return {rel: tuple(v) for rel, v in json.loads(path.read_text()).items()}
    except (OSError, ValueError):
        return {}


def tree_hash(tree):
    """The checkout as it is on disk, edits and new files included, as one git tree id: a copy of
    the index takes `git add -A` (only changed files are hashed again) and `git write-tree`."""
    index = git(tree, "rev-parse", "--git-path", "index")
    if not index:
        return ""
    index = Path(index) if Path(index).is_absolute() else Path(tree) / index
    with tempfile.TemporaryDirectory(prefix="cmux-live-mode-") as scratch:
        copy = Path(scratch) / "index"
        if index.exists():
            shutil.copyfile(index, copy)
        env = dict(os.environ, GIT_INDEX_FILE=str(copy))
        if subprocess.run(["git", "-C", str(tree), "add", "-A"], env=env, capture_output=True).returncode != 0:
            return ""
        out = subprocess.run(["git", "-C", str(tree), "write-tree"], env=env, capture_output=True, text=True)
        return out.stdout.strip() if out.returncode == 0 else ""


class SwapLock:
    """One start or stop at a time per tag: a second one is refused at once instead of renaming
    bundles under the first or quitting a process the first already replaced."""

    def __init__(self, root):
        root.mkdir(parents=True, exist_ok=True)
        self.file = open(root / "swap.lock", "w")

    def __enter__(self):
        try:
            fcntl.flock(self.file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            self.file.close()
            raise Refused("another live mode start or stop runs for this build; wait for it") from None
        return self

    def __exit__(self, *exc):
        fcntl.flock(self.file, fcntl.LOCK_UN)
        self.file.close()


def with_setting_back(path, on, changed, swap_it):
    """Runs the swap; if it fails after Labs > Live Code was changed for it, puts the setting back,
    so a failed start leaves no normal build watching and a failed stop no live build blind."""
    try:
        return swap_it()
    except Refused:
        if changed:
            try:
                live_code_setting(path, not on)
            except (OSError, ValueError, Refused):
                pass
        raise


class BuildLock:
    """One optimized build at a time per tag (the watcher's background one, or stop's)."""

    def __init__(self, root):
        root.mkdir(parents=True, exist_ok=True)
        self.file = open(root / "build.lock", "w")

    def __enter__(self):
        fcntl.flock(self.file, fcntl.LOCK_EX)
        return self

    def __exit__(self, *exc):
        fcntl.flock(self.file, fcntl.LOCK_UN)
        self.file.close()


def build_optimized(tree, tag, root, installed, log, wanted=None):
    """The normal build of the edited checkout, under the tag's build lock. `wanted()`, asked once
    the lock is held, says whether it is still worth making (the watcher's: live mode still on, since
    a stop holds the lock until its swap is done). None when it was not."""
    with BuildLock(root):
        if wanted and not wanted():
            return None
        return build_optimized_locked(tree, tag, root, installed, log)


def build_optimized_locked(tree, tag, root, installed, log):
    """The normal build of the edited checkout (scripts/reload.sh --tag TAG --build-only), in the
    tag's own derived data, so it is the incremental build a reload of this checkout is, kept beside
    the installed app as edited.app with the tree it was built from. At background priority. The
    caller holds the tag's BuildLock."""
    tree_id = tree_hash(tree)
    if tree_id and read_json(root / "edited.json").get("tree") == tree_id and (root / "edited.app").is_dir():
        return {"tree": tree_id, "built_s": 0}
    building = root / "edited-building.app"
    env = dict(os.environ, CMUX_RELOAD_INSTALLED_APP=str(installed))
    started = time.monotonic()
    with open(log, "a") as out:
        out.write(f"\n== {now()} optimized build of {tree_id[:12]}\n")
        out.flush()
        done = subprocess.run(["nice", "-n", "10", "bash", str(Path(tree) / "scripts/reload.sh"), "--tag", tag,
                               "--build-only", "--keep-app", str(building)],
                              cwd=tree, env=env, stdout=out, stderr=subprocess.STDOUT)
    if done.returncode != 0 or not building.is_dir():
        raise Refused(f"the optimized build of your edits failed; its log is {log}")
    move(building, root / "edited.app")
    (root / "edited.json").write_text(json.dumps({"tree": tree_id, "built": now()}) + "\n")
    return {"tree": tree_id, "built_s": round(time.monotonic() - started, 1)}


def read_json(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return {}


def apply_edits(tree, entry, files, folder=None):
    """Compile `files` (of the CmuxNext modules) against the running live build into one patch."""
    if not files:
        return {"files": [], "exit": 0}
    command = [sys.executable, str(TREE / "scripts/live-code/patch.py"), "--log", str(entry / "build/xcodebuild.log"),
               "--live", str(folder or live_folder()), *[str(Path(tree) / f) for f in files]]
    began = time.monotonic()
    done = subprocess.run(command, cwd=tree, capture_output=True, text=True)
    return {"files": files, "exit": done.returncode, "output": (done.stdout + done.stderr).strip()[-2000:],
            "seconds": time.monotonic() - began}


PATCH_LINE = re.compile(r"^patch\.py: (.+?\.dylib) (.*)$", re.MULTILINE)
APPLIED_LINE = re.compile(r"applied (\S+) .*?load_ms=(\d+) at=([\d.]+)")
_PHASE_KV_RE = re.compile(r"(\w+_s)=([\d.]+)")
_PHASE_STARTED_RE = re.compile(r"started=([\d.]+)")


class Phases:
    """One line per save in the cache's phases.jsonl, from the saved file's mtime to the app's "applied"
    line: saved_at -> heard (the file event) -> patch start -> lookup, compile, link, place (patch.py's
    times) -> applied (the app's live-code.log: when it loaded the patch, and load_ms). A patch waits
    here, never in the loop, until its applied line shows or APPLIED_WAIT_S passes."""

    APPLIED_WAIT_S = 10.0

    def __init__(self, path, log=None, tree=None):
        self.path, self.log = path, log or (live_folder() / "live-code.log")
        self.tree = tree  # the checkout, so every chat working in it gets the frame (live_frames)
        self.waiting = {}  # dylib name -> the save's row
        try:
            self.offset = self.log.stat().st_size
        except OSError:
            self.offset = 0

    def add(self, files, tree, seen, heard, patching, applied):
        if not files:
            return
        saved = [seen[f][0] / 1e9 for f in files if f in seen]
        row = {"files": files, "exit": applied["exit"], "saved_at": round(min(saved), 3) if saved else None,
               "heard_at": round(heard, 3), "patch_at": round(patching, 3), "patch_s": round(applied["seconds"], 3)}
        if row["saved_at"]:
            row["saved_to_heard_s"] = round(heard - row["saved_at"], 3)
        row["heard_to_patch_s"] = round(patching - heard, 3)
        found = PATCH_LINE.search(applied.get("output") or "")
        if found:
            row.update({key: float(value) for key, value in _PHASE_KV_RE.findall(found.group(2))})
            began = _PHASE_STARTED_RE.search(found.group(2))
            row["placed_at"] = round(float(began.group(1)) + row["total_s"] if began and "total_s" in row
                                     else patching + applied["seconds"], 3)
            self.waiting[os.path.basename(found.group(1))[:-len(".dylib")]] = (time.monotonic(), row)
        else:
            self.write(row)

    def wait_s(self):
        """How long the loop may wait for a save: shorter while a patch waits for its applied line."""
        return 0.05 if self.waiting else POLL_S

    def settle(self):
        if not self.waiting:
            return
        try:
            with open(self.log, errors="replace") as f:
                f.seek(self.offset)
                text = f.read()
                self.offset = f.tell()
        except OSError:
            text = ""
        for name, load_ms, at in APPLIED_LINE.findall(text):
            name = name[:-len(".dylib")] if name.endswith(".dylib") else name
            _, row = self.waiting.pop(name, (None, None))
            if row:
                row.update(applied_at=round(float(at), 3), load_ms=int(load_ms),
                           placed_to_applied_s=round(float(at) - row["placed_at"], 3),
                           heard_to_applied_s=round(float(at) - row["heard_at"], 3))
                if row.get("saved_at"):
                    row["saved_to_applied_s"] = round(float(at) - row["saved_at"], 3)
                    edit_to_see(row["saved_to_applied_s"])
                self.write(row)
                if live_frames:
                    live_frames.built("swift", tree=self.tree)  # the app runs the patch: the chat's frame shows it
        for name, (since, row) in list(self.waiting.items()):
            if time.monotonic() - since > self.APPLIED_WAIT_S:
                del self.waiting[name]
                self.write({**row, "applied_at": None})  # refused, or the app was not watching

    def write(self, row):
        try:
            with open(self.path, "a") as f:
                f.write(json.dumps(row) + "\n")
        except OSError:
            pass


# NOW's speed chain reads one line per Swift UI save that reached the running app
# (the ui-edit-to-see p95 the dev loop is held to).
EDIT_TO_SEE = Path(os.environ.get("CMUX_SPEED_CHAIN_DIR") or Path.home() / ".local/state/speed-chain") / "ui-edit-to-see.jsonl"


def edit_to_see(seconds):
    try:
        EDIT_TO_SEE.parent.mkdir(parents=True, exist_ok=True)
        with open(EDIT_TO_SEE, "a") as f:
            f.write(json.dumps({"at": now(), "seconds": seconds}) + "\n")
    except OSError:
        pass


def wait_patch_receipt(log, offset, output, timeout=10.0):
    """A published dylib can still be refused by the running app. Wait for its own receipt."""
    found = PATCH_LINE.search(output)
    if not found:
        return "patch compiler gave no dylib name"
    name = os.path.basename(found.group(1))
    stem = name[:-len(".dylib")]
    refused = re.compile(r"(?<![\w.-])" + re.escape(stem) + r"(?:\.dylib)? refused:")
    deadline = time.monotonic() + timeout
    while True:
        try:
            with open(log, "rb") as f:
                f.seek(offset if os.fstat(f.fileno()).st_size >= offset else 0)
                text = f.read().decode(errors="replace")
        except OSError:
            text = ""
        for line in text.splitlines():
            if refused.search(line):
                return line[-300:]
            if any(patch in (name, stem) for patch, _, _ in APPLIED_LINE.findall(line)):
                return None
        if time.monotonic() >= deadline:
            return f"no app receipt for {name} within {timeout:g} s"
        time.sleep(0.05)


def snapshot(args):
    """What a DEV live build compiles (scripts/reload.sh writes it before xcodebuild runs): a file that
    differs from it later patches in."""
    save_sources(Path(args.out), swift_sources(args.tree))
    # Every other input of the build: its commit, and whether nothing but CmuxNext Swift differed from it, so a
    # later reload knows a Swift-only edit since needs no build (reload_patch).
    head = git(args.tree, "rev-parse", "HEAD")
    inputs = {"commit": head, "clean": bool(head) and only_app_swift_changed(args.tree, head)}
    Path(args.out).with_name("inputs.next.json").write_text(json.dumps(inputs) + "\n")
    return 0


LOG_MODULE = re.compile(r"-module-name (\S+) ")
_MOD_NEEDLE_B = f"-module-name {PATCHED_PREFIX}".encode("utf-8")


def _iter_lines_matching(path, needle_b):
    """Yield raw lines (bytes, without trailing \n) from `path` containing `needle_b` using mmap+find."""
    with open(path, "rb") as f:
        size = os.fstat(f.fileno()).st_size
        if size == 0:
            return
        try:
            buf = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
            is_mmap = True
        except (OSError, ValueError):
            buf = f.read()
            is_mmap = False
        try:
            pos = 0
            n = len(buf)
            while True:
                hit = buf.find(needle_b, pos)
                if hit == -1:
                    break
                ls = buf.rfind(b"\n", 0, hit) + 1
                le = buf.find(b"\n", hit)
                if le == -1:
                    le = n
                yield buf[ls:le]
                pos = le + 1
                if pos >= n:
                    break
        finally:
            if is_mmap:
                buf.close()


def merge_log(args):
    """Keep in INTO each CmuxNext module's last compile command (frontend and driver lines) from LOG,
    a tagged DEV build's log, over what an earlier build of the tag left: an incremental build logs
    only the modules it compiled, and patch.py reads each module's last command (latest wins)."""
    into = Path(args.into)
    keep = {}
    for source in (into, Path(args.log)):
        try:
            matches = list(_iter_lines_matching(source, _MOD_NEEDLE_B))
        except OSError:
            continue
        for raw in matches:
            is_driver = b"builtin-SwiftDriver " in raw and b".SwiftFileList" in raw
            is_frontend = not is_driver and b"/swift-frontend" in raw and b" -frontend" in raw and b" -c" in raw
            if not (is_driver or is_frontend):
                continue
            decoded = raw.decode("utf-8", errors="replace")
            parts = decoded.splitlines() if "\r" in decoded else (decoded,)
            for part in parts:
                found = LOG_MODULE.search(part)
                if not found or not found.group(1).startswith(PATCHED_PREFIX):
                    continue
                line = part.strip()
                if line.startswith("builtin-SwiftDriver ") and ".SwiftFileList" in line:
                    keep[(found.group(1), "driver")] = line
                elif "/swift-frontend" in line and " -frontend" in line and " -c" in line:
                    keep[(found.group(1), "frontend")] = line
    into.parent.mkdir(parents=True, exist_ok=True)
    temp = into.with_name(f"{into.name}.{os.getpid()}.tmp")
    temp.write_text("".join(line + "\n" for line in keep.values()))
    os.replace(temp, into)
    Path(f"{into}.commands.json").unlink(missing_ok=True)  # patch.py's cache of the old commands
    return 0


def adopt(args):
    """A tagged DEV build that is already the live code build (scripts/reload.sh): it becomes the
    tag's live build as it runs, with its own live folder, and the watcher starts. No build, no
    restart: the app came up live."""
    tag = args.tag or ""
    root = cache_root(slug(tag))
    dev = Path(args.dev_dir)
    app = str(Path(args.app))
    with SwapLock(root):
        state = {"mode": "live", "kind": "dev", "commit": git(args.tree, "rev-parse", "HEAD"), "built_commit": None,
                 "tag": tag, "app": app, "since": now(), "entry": str(dev), "tree": str(args.tree),
                 "folder": str(dev / "live-code"), "binary": binary_id(app), "waiting": []}
        write_state(root, state)
        baseline = load_sources(dev / "sources.json")
        if baseline:
            save_sources(root / "watch-baseline.json", baseline)
    watcher = detach(["watch", "--tag", tag, "--tree", str(args.tree)], root, quiet=True)
    print(f"live mode: on for cmux DEV {tag}: each saved CmuxNext Swift file patches into it (watcher log {watcher})")
    return 0


def reload_patch(args):
    """scripts/reload.sh of a tag whose DEV live code build runs: patch the edits in instead of building.

    Leo (2026-12-08): "what even causes us to need to rebuild the whole app JUST for swift/its ui anyways.
    shouldn't there be ways to just... not?" A tagged Debug build is the live code build, yet a second
    `reload.sh --tag T` after a one-file edit rebuilt and relaunched the app (95 s warm). When that app runs
    live, every Swift file that differs from what it compiled patches in (an existing file of a CmuxNext
    module), and nothing else changed since its build (git: only CmuxNext Swift differs from its commit, no
    untracked file), the reload is the patch: exit 0. Anything else (a new, deleted or other-module file, a
    non-Swift change, a refused patch such as a layout change, no live app) exits 3 and reload.sh builds."""
    tag = args.tag or ""
    root = cache_root(slug(tag))
    began = time.monotonic()

    def build(reason):
        print(f"live patch: {reason}: building tag {tag}", file=sys.stderr, flush=True)
        return 3

    state = read_state(root)
    if state.get("mode") != "live" or state.get("kind") != "dev":
        return build("no live code build of this tag runs")
    path = tagged_socket(slug(tag))
    try:
        ident = identify(path)
        if binary_id(ident["app_bundle_path"]) != state.get("binary") or not ident.get("pid"):
            return build("cannot identify the running tag's live code process")
    except (OSError, ValueError, Refused) as refusal:
        return build(str(refusal))
    tree = Path(args.tree).resolve()
    if Path(state.get("tree") or "").resolve() != tree:
        return build(f"the running build is of {state.get('tree')}")
    entry = Path(state.get("entry") or "")
    inputs = read_json(entry / "inputs.json")
    if not inputs.get("clean") or not inputs.get("commit"):
        return build("its build had uncommitted changes besides CmuxNext Swift")
    if not only_app_swift_changed(tree, inputs["commit"]):
        return build("something besides CmuxNext Swift changed since its build")
    patchable, waiting = changed_sources(load_sources(entry / "sources.json"), swift_sources(tree))
    if waiting:
        return build(f"{len(waiting)} file(s) cannot patch in (new, deleted or another module): {', '.join(waiting[:3])}")
    if not patchable:
        return build("no Swift changed since its build")
    folder = state_folder(state)
    log = folder / "live-code.log"
    try:
        offset = log.stat().st_size
    except OSError:
        offset = 0
    applied = apply_edits(tree, entry, patchable, folder)
    if applied["exit"]:
        tail = applied["output"].splitlines()[-1:] or [""]
        return build(f"the patch did not compile (exit {applied['exit']}: {tail[0]})")
    reason = wait_patch_receipt(log, offset, applied["output"])
    if reason:
        return build(reason)
    try:
        current = identify(path)
        if (current.get("pid") != ident["pid"] or binary_id(current["app_bundle_path"]) != state["binary"]
                or read_state(root).get("binary") != state["binary"]):
            return build("the live app changed while applying the patch")
    except (OSError, ValueError, Refused) as refusal:
        return build(str(refusal))
    print(f"live patch: {len(patchable)} file(s) patched into the running cmux DEV {tag} in "
          f"{time.monotonic() - began:.1f} s, no build (--raw or CMUX_RELOAD_PATCH=0 builds)", flush=True)
    return 0


def start(args):
    path = socket_path(args)
    ident = identify(path)
    tag = ident.get("tag") or args.tag or os.environ.get("CMUX_TAG") or ""
    root = cache_root(slug(tag))
    with SwapLock(root):
        return start_locked(args, path, identify(path), tag, root)


def reusable_build(root, tree):
    """The tag's last live code build, to patch the checkout into instead of building it again.

    Leo (2026-11-05): "do you need it to be a build versus do you need actually just to be able to
    test out that change on its own ... We can just reuse an existing copy ... propagating from the
    previous change". The watcher already patches a pull in while live mode is on; this does the
    same across starts. (entry, commit, patchable files) when the tag's live derived data still holds
    that build's intermediates and every file that differs from what it compiled patches in (an
    existing CmuxNextApp file); None when there is no such build or a file would wait for a build.
    Every other input of the build counts too (shared packages, resources, webviews, manifests): git
    must show nothing changed since that build's commit but CmuxNextApp Swift, and the build itself
    must have been of a checkout with nothing else uncommitted (its `reusable` mark)."""
    holds = root / "derived-data.commit"
    current = holds.read_text().strip() if holds.is_file() else ""
    if not _HEX_COMMIT_RE.fullmatch(current):
        return None
    entry = root / current[:12]
    built_from = entry / "sources.json"
    if not ((entry / "live.app").is_dir() and (entry / "build/xcodebuild.log").is_file() and built_from.is_file()
            and (entry / "reusable").is_file()):
        return None
    if not only_app_swift_changed(tree, current):
        return None
    patchable, waiting = changed_sources(load_sources(built_from), swift_sources(tree))
    if waiting:
        return None
    return entry, current, patchable


def only_app_swift_changed(tree, commit):
    """Whether every tracked file that differs from `commit` (committed since or edited) is a
    CmuxNextApp Swift file, and no untracked file can be a build input. False when git cannot tell.
    An untracked file is a possible input when it sits at the top level or inside a top-level
    directory `commit` tracks (a new webviews/src/x.ts, a new package); one in a directory git has
    never tracked (a measure's rpp-out/, a scratch dir) feeds no target and leaves the build reusable."""
    tree_s = str(tree)
    diff_proc = subprocess.Popen(
        ["git", "-C", tree_s, "diff", "--ignore-submodules=none", "--no-renames", "--name-only", commit, "--"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    untracked_proc = subprocess.Popen(
        ["git", "-C", tree_s, "ls-files", "--others", "--exclude-standard"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    diff_out, _ = diff_proc.communicate()
    untracked_out, _ = untracked_proc.communicate()
    if diff_proc.returncode != 0 or untracked_proc.returncode != 0:
        return False
    for f in diff_out.splitlines():
        if f and not (in_patched_module(f) and f.endswith(".swift")):
            return False
    untracked_files = [f for f in untracked_out.splitlines() if f]
    if not untracked_files:
        return True
    for f in untracked_files:
        if "/" not in f:
            return False
    dirs = subprocess.run(["git", "-C", tree_s, "ls-tree", "-d", "--name-only", commit], capture_output=True, text=True)
    if dirs.returncode != 0:
        return False
    tracked_dirs = set(dirs.stdout.splitlines())
    return not any(f.split("/", 1)[0] in tracked_dirs for f in untracked_files)


def start_locked(args, path, ident, tag, root):
    state = read_state(root)
    app = ident["app_bundle_path"]
    if state.get("mode") == "live" and state.get("binary") == binary_id(app):
        return {"mode": "live", "already": True, **state}
    dev = root / "dev"
    if app_info(app).get("CMUXLiveCodeBuild") and (dev / "build/xcodebuild.log").is_file():
        # The tagged DEV build is the live code build already (scripts/reload.sh): watch it.
        state = {"mode": "live", "kind": "dev", "commit": git(args.tree, "rev-parse", "HEAD"), "built_commit": None,
                 "tag": tag, "app": app, "since": now(), "entry": str(dev), "tree": str(args.tree),
                 "folder": str(dev / "live-code"), "binary": binary_id(app), "waiting": []}
        write_state(root, state)
        save_sources(root / "watch-baseline.json", swift_sources(args.tree))
        detach(["watch", "--tag", tag, "--tree", str(args.tree)], root, quiet=True)
        return {**state, "already": True}
    info = app_info(app)
    head = git(args.tree, "rev-parse", "HEAD")
    if not head:
        raise Refused(f"{args.tree} is not a git checkout")
    log = root / "live-mode.log"
    built_s = None
    reused = None if args.fresh else reusable_build(root, args.tree)
    if reused:
        # The app restarts into that build and the difference patches in, so the running app's
        # commit need not be HEAD: what runs after the swap is the reused build, patched.
        entry, built_commit, _ = reused
        print(f"live mode: reusing the live code build of {built_commit[:12]} and patching {head[:12]}'s "
              f"difference in (no build; --fresh builds {head[:12]})", file=sys.stderr, flush=True)
    else:
        commit = info.get("CMUXCommit") or ""
        if _HEX_COMMIT_RE.fullmatch(commit) and not same_commit(commit, head):
            raise Refused(f"the running app is {commit[:12]}, {args.tree} is at {head[:12]}: check that commit out "
                          f"(or pass --tree) so the live code build and your patches match the app")
        entry, built_commit = root / head[:12], head
    # The tag's live derived data holds one commit's intermediates, which patches compile against:
    # an entry is good only while it is that commit's.
    holds = root / "derived-data.commit"
    current = holds.read_text().strip() if holds.is_file() else ""
    built_from = entry / "sources.json"
    # --fresh builds even when HEAD's own build is cached: a layout change the app refused needs it.
    # HEAD's own cached build is run again only when nothing but CmuxNextApp Swift was uncommitted when
    # it was made (its `reusable` mark): another uncommitted input of it may be reverted by now.
    if not reused and (args.fresh or not ((entry / "live.app").is_dir() and (entry / "build/xcodebuild.log").is_file()
                                          and current == head and built_from.is_file()
                                          and (entry / "reusable").is_file())):
        print(f"live mode: building the live code build of {head[:12]} (once per commit; log {log})",
              file=sys.stderr, flush=True)
        holds.unlink(missing_ok=True)  # a build that stops half way leaves no commit's intermediates
        entry.mkdir(parents=True, exist_ok=True)
        save_sources(built_from, swift_sources(args.tree))  # before: a save during the build patches in after
        # A build of a checkout with an uncommitted edit outside CmuxNextApp's Swift compiled an input
        # git cannot compare later (reverted, it would look unchanged): such a build is never reused.
        (entry / "reusable").unlink(missing_ok=True)
        if only_app_swift_changed(args.tree, head):
            (entry / "reusable").write_text(head + "\n")
        built_s = build_live(args.tree, tag, entry, log, app)
        holds.write_text(head + "\n")
    setting = "skipped" if args.setting_done else live_code_setting(path, True)
    state = {"mode": "live", "commit": head, "built_commit": built_commit, "tag": tag, "app": app, "since": now(),
             "entry": str(entry), "tree": str(args.tree)}

    def swapped(binary):
        write_state(root, {**state, "binary": binary} if binary else {**state, "mode": "normal", "binary": None})

    result = with_setting_back(path, True, setting != "unchanged", lambda: swap(
        path, ident, into=entry / "live.app", keep_as=root / "before.app", swapped=swapped))
    state["binary"] = result["binary"]
    # The person's edits since the live build compiled: in right away, then every save (watch).
    on_disk = swift_sources(args.tree)
    patchable, waiting = changed_sources(load_sources(built_from), on_disk)
    # The watcher starts from what was patched here, so a save from now until it runs patches in too.
    save_sources(root / "watch-baseline.json", on_disk)
    applied = apply_edits(args.tree, entry, patchable)
    if applied["exit"]:
        waiting = sorted(set(waiting) | set(patchable))  # did not compile: they wait for the stop build
        if reused:
            applied["hint"] = f"`cmux live start --swift --fresh` after a stop builds {head[:12]} instead"
    write_state(root, {**state, "waiting": waiting})
    watcher = detach(["watch", "--tag", tag, "--tree", str(args.tree)], root, quiet=True)
    return {**state, **result, "built_s": built_s, "setting": setting, "edits": applied, "waiting": waiting,
            "watcher": watcher}


def stop(args):
    path = socket_path(args)
    ident = identify(path)
    tag = ident.get("tag") or args.tag or os.environ.get("CMUX_TAG") or ""
    root = cache_root(slug(tag))
    # The build lock too, from stop's build to the end of its swap: the watcher never replaces
    # edited.app while stop installs it.
    with SwapLock(root), BuildLock(root):
        return stop_locked(args, path, identify(path), tag, root)


def stop_locked(args, path, ident, tag, root):
    state = read_state(root)
    app = ident["app_bundle_path"]
    if state.get("mode") != "live" or state.get("binary") != binary_id(app):
        return {"mode": "normal", "already": True}
    if state.get("kind") == "dev":
        # A DEV live build has no other build to restart into: the watcher ends, the app stays.
        # Edits that did not patch in wait for the next scripts/reload.sh.
        write_state(root, {**state, "mode": "normal"})
        return {"mode": "normal", "already": True, "tag": tag}
    entry = Path(state["entry"])
    tree = Path(state.get("tree") or args.tree)
    log = root / "live-mode.log"
    built = None
    if args.discard:
        into, what = root / "before.app", "the build that ran before live mode (your edits stay on disk, not in it)"
        if not into.is_dir():
            raise Refused(f"the build from before live mode is gone from {root}: run scripts/reload.sh --tag {tag}")
    else:
        print("live mode: making the optimized build of your edits (the background one, if it is current)",
              file=sys.stderr, flush=True)
        built = build_optimized_locked(tree, tag, root, app, log)
        into, what = root / "edited.app", "the optimized build of your edits"
    setting = "skipped" if args.setting_done else live_code_setting(path, False)
    off = {"mode": "normal", "commit": state["commit"], "tag": tag, "app": app, "since": now(),
           "entry": str(entry), "tree": str(tree)}

    def swapped(binary):
        write_state(root, {**off, "binary": binary} if binary else state)

    result = with_setting_back(path, False, setting != "unchanged", lambda: swap(
        path, ident, into=into, keep_as=entry / "live.app", swapped=swapped))
    if not args.discard:
        (root / "edited.json").unlink(missing_ok=True)  # edited.app is installed now
    write_state(root, {**off, "binary": result["binary"]})
    return {**off, **result, "setting": setting, "into": what, "optimized": built}


def watch_generation(state):
    """Inputs held by one watcher; a replacement adoption must rebuild all of them."""
    return tuple(state.get(key) for key in ("binary", "tree", "entry", "folder", "since"))


def watch(args):
    """While live mode is on: patch each saved CmuxNextApp file in, and once saves go quiet for
    QUIET_S, make the optimized build of the edited checkout so stop is only a restart. Stop
    condition: live mode is off (the installed build is not the live one), or WATCH_MAX_S."""
    tag = args.tag or ""
    root = cache_root(slug(tag))
    pid_file = root / "watch.pid"
    try:
        other = int(pid_file.read_text())
        os.kill(other, 0)
        if other != os.getpid():
            return 0  # one watcher per tag
    except (OSError, ValueError):
        pass
    pid_file.write_text(f"{os.getpid()}\n")
    started = time.monotonic()
    while time.monotonic() - started < WATCH_MAX_S:
        try:
            with SwapLock(root):
                state = read_state(root)
                tree = Path(state.get("tree") or args.tree)
                seen = load_sources(root / "watch-baseline.json") or swift_sources(tree)
            break
        except Refused:
            # A start/adopt publishes state and baseline under this lock. Stay alive until
            # both belong to the same adoption; its detached child may yield to our PID.
            time.sleep(POLL_S)
    else:
        pid_file.unlink(missing_ok=True)
        return 0
    generation = watch_generation(state)
    tree, entry = Path(state.get("tree") or args.tree), Path(state.get("entry") or "")
    # Files whose last patch did not compile: they wait for the stop build until a save compiles.
    refused = {f for f in state.get("waiting") or [] if in_patched_module(f)}
    built_tree, last_save = None, time.monotonic()
    folder = state_folder(state)
    folder.mkdir(parents=True, exist_ok=True)
    # The build's command, read from its log once now, so the first save goes straight to the compile.
    if (entry / "build/xcodebuild.log").exists():
        warm_procs = [
            subprocess.Popen([sys.executable, str(TREE / "scripts/live-code/patch.py"), "--log",
                              str(entry / "build/xcodebuild.log"), "--module", module, "--live", str(folder), "--warm"],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            for module in PATCHED_MODULES
        ]
        for proc in warm_procs:
            proc.wait()
    built_sources_path = entry / "sources.json"
    built_sources_key = None
    built_sources_cache = {}
    events = file_events(tree / SOURCES)
    pending = Phases(root / "phases.jsonl", log=folder / "live-code.log", tree=tree)
    heard, paths = time.time(), None  # the first pass scans everything: saves since the baseline
    while time.monotonic() - started < WATCH_MAX_S:
        if heard is None:
            heard, paths = events.wait(pending.wait_s())
        pending.settle()
        try:
            with SwapLock(root):
                state = read_state(root)
        except Refused:
            time.sleep(POLL_S)
            continue  # retain the event until adoption finishes
        app = state.get("app")
        if state.get("mode") != "live" or not app or not Path(app).exists() or binary_id(app) != state.get("binary"):
            break
        if watch_generation(state) != generation:
            # adopt's new child may already have yielded to this PID. Keep that PID, but replace
            # its event stream, compile inputs, source baseline and pending receipts together.
            # exec also releases the old native FSEvents callbacks before a new stream starts.
            os.execv(sys.executable, [sys.executable, str(Path(__file__).resolve()), "watch",
                                     "--tag", tag, "--tree", str(state.get("tree") or args.tree)])
        if heard is not None:
            now_sources = swift_sources(tree, seen) if paths is None else rescanned(tree, seen, paths)
            patchable, waiting = changed_sources(seen, now_sources)
            seen = now_sources
        else:
            patchable, waiting = [], []
        if patchable or waiting:
            last_save = time.monotonic()
            patching = time.time()
            applied = apply_edits(tree, entry, patchable, folder)
            pending.add(patchable, tree, seen, heard, patching, applied)
            refused = (refused | set(patchable)) if applied["exit"] else (refused - set(patchable))
            safe_print(f"{now()} saved {len(patchable) + len(waiting)} file(s): patch exit {applied['exit']}"
                       + (f" in {applied['seconds']:.2f} s (heard {patching - heard:.3f} s before)" if patchable else "")
                       + (f"; waiting for the stop build: {', '.join(waiting)}" if waiting else ""), flush=True)
            # What waits is what differs from the live build now: a reverted file no longer waits.
            try:
                st = os.stat(built_sources_path)
                key = (st.st_mtime_ns, st.st_size)
            except OSError:
                key = None
            if key != built_sources_key:
                built_sources_cache = load_sources(built_sources_path) if key is not None else {}
                built_sources_key = key
            patchable_now, waiting_now = changed_sources(built_sources_cache, now_sources)
            refused &= set(patchable_now)  # a reverted file no longer waits
            still = sorted(set(waiting_now) | refused)
            if still != (state.get("waiting") or []):
                try:
                    with SwapLock(root):  # never over a start or stop's state
                        fresh = read_state(root)
                        if fresh.get("mode") == "live" and fresh.get("binary") == state.get("binary"):
                            write_state(root, {**fresh, "waiting": still})
                except Refused:
                    pass  # a start or stop runs; the next save writes it
        heard = None
        if state.get("kind") != "dev" and time.monotonic() - last_save >= QUIET_S:
            tree_id = tree_hash(tree)
            if tree_id and tree_id != built_tree and read_json(root / "edited.json").get("tree") != tree_id:
                try:
                    def still_live():
                        fresh = read_state(root)
                        return fresh.get("mode") == "live" and fresh.get("binary") == state.get("binary")
                    built = build_optimized(tree, tag, root, app, root / "live-mode.log", wanted=still_live)
                    if built is None:
                        break  # a stop ran while this waited for the lock: live mode is off
                    safe_print(f"{now()} optimized build of {built['tree'][:12]} ready in {built['built_s']} s", flush=True)
                except Refused as failure:
                    safe_print(f"{now()} {failure}", flush=True)
            built_tree = tree_id
    pid_file.unlink(missing_ok=True)
    return 0


def patches(home=None):
    """Applied and refused lines in the live folder's log since the watcher last started."""
    try:
        data = (live_folder(home) / "live-code.log").read_bytes()
    except OSError:
        return {"applied": 0, "refused": 0}
    pos = data.rfind(b"live code: watching")
    if pos != -1:
        nl = data.find(b"\n", pos)
        cr = data.find(b"\r", pos)
        if cr != -1 and (nl == -1 or cr < nl):
            end = cr + 2 if cr + 1 < len(data) and data[cr + 1:cr + 2] == b"\n" else cr + 1
        elif nl != -1:
            end = nl + 1
        else:
            end = len(data)
        tail = data[end:]
    else:
        tail = data
    applied = refused = 0
    for line in tail.splitlines():
        if b"applied" in line and b" applied " in (b" " + line + b" "):
            applied += 1
        if b"rolled back" in line:
            applied -= 1
        if b"refused" in line:
            refused += 1
    return {"applied": applied, "refused": refused}


def recorded_live_tag(home=None):
    """The tag a live mode was last started for, when no tag is named (a terminal outside cmux)."""
    newest = None
    for state_file in cache_root("", home).glob("*/state.json"):
        state = read_json(state_file)
        if state.get("mode") == "live" and state.get("tag") and (newest is None or state.get("since", "") > newest[0]):
            newest = (state.get("since", ""), state["tag"])
    return newest[1] if newest else None


def status(args):
    tag = args.tag or os.environ.get("CMUX_TAG") or ""
    try:
        path = socket_path(args)
    except Refused:
        tag = recorded_live_tag() or ""
        path = tagged_socket(slug(tag)) if tag else None
    ident = {}
    if path and answers(path):
        ident = call(path, "system.identify") or {}
        tag = ident.get("tag") or tag
    root = cache_root(slug(tag)) if tag else None
    state = read_state(root) if root else {}
    app = ident.get("app_bundle_path")
    on = bool(state.get("mode") == "live" and app and state.get("binary") == binary_id(app))
    result = {"mode": "live" if on else "normal", "tag": tag or None, "running": bool(ident),
              "commit": state.get("commit"), "built_commit": state.get("built_commit"),
              "since": state.get("since") if on else None}
    if on:
        result.update(patches())
        result["waiting"] = state.get("waiting") or []
        edited = read_json(root / "edited.json")
        result["stop_build"] = "ready" if edited.get("tree") and edited.get("tree") == tree_hash(state.get("tree") or args.tree) \
            else "not yet"
    return result


def line(result):
    """`cmux live status`'s Swift line."""
    if result.get("mode") == "live":
        text = (f"Swift live mode: on, cmux DEV {result.get('tag')} runs the live code build of "
                f"{built_text(result)} since {result.get('since')}")
        if "applied" in result:
            text += f"; {result['applied']} patch(es) applied, {result['refused']} refused"
        if result.get("waiting"):
            text += f"; {len(result['waiting'])} file(s) wait for the stop build"
        if "stop_build" in result:
            text += f"; the optimized build of your edits is {result['stop_build']}"
        return text
    if result.get("running") is False and result.get("tag"):
        return f"Swift live mode: off (cmux DEV {result['tag']} is not running)"
    return "Swift live mode: off" + (f", cmux DEV {result['tag']} runs its normal build" if result.get("tag") else "")


def built_text(result):
    """The live code build's commit, and the commit it was patched up to when start reused it."""
    commit, built = (result.get("commit") or "")[:12], (result.get("built_commit") or "")[:12]
    return f"{built}, patched up to {commit}" if built and not same_commit(built, commit) else commit


def summary(verb, result):
    if result.get("already"):
        return line(dict(result, mode=result["mode"]))
    sessions_kept = result["sessions"]
    kept_text = (f"sessions kept: {sessions_kept['workspaces']} workspaces, {sessions_kept['tabs']} tabs, "
                 f"{sessions_kept['terminals']} running terminals"
                 + ("" if sessions_kept["all"] else f" (lost {', '.join(sessions_kept['lost'][:5])})"))
    what = f"the live code build of {built_text(result)}" if verb == "start" else result.get("into", "the normal build")
    built = f"; built in {result['built_s']} s" if result.get("built_s") else ""
    if verb == "start" and result.get("built_s") is None:
        built = "; no build"
    text = (f"Swift live mode {'on' if verb == 'start' else 'off'}: restarted into {what} in {result['restart_s']} s "
            f"(quit {result['quit_s']} s, launch {result['launch_s']} s); {kept_text}{built}")
    edits = result.get("edits") or {}
    if edits.get("files"):
        text += f"; your edits to {len(edits['files'])} file(s) patched in (exit {edits['exit']})"
    if edits.get("hint"):
        text += f"; {edits['hint']}"
    if result.get("waiting"):
        text += (f"; {len(result['waiting'])} file(s) cannot patch in (another module, a new or deleted file) "
                 f"and wait for the stop build")
    return text


def patch(args):
    path = socket_path(args)
    ident = identify(path)
    root = cache_root(slug(ident.get("tag") or ""))
    state = read_state(root)
    if state.get("mode") != "live" or state.get("binary") != binary_id(ident["app_bundle_path"]):
        raise Refused("live mode is off: run `cmux live start --swift` first")
    command = [sys.executable, str(TREE / "scripts/live-code/patch.py"), "--log",
               str(Path(state["entry"]) / "build/xcodebuild.log"), 
               "--live", str(state_folder(state)), *args.files]
    return subprocess.run(command, cwd=args.tree).returncode


def detach(argv, root, quiet=False):
    """Run this command again in its own session, so the app quitting does not end it (the app's
    Live Mode buttons run it as their child; start runs its watcher so). Its output goes to the log."""
    root.mkdir(parents=True, exist_ok=True)
    log = root / "live-mode.log"
    with open(log, "a") as out:
        out.write(f"\n== {now()} {' '.join(argv)}\n")
        subprocess.Popen([sys.executable, __file__, *argv], stdout=out, stderr=subprocess.STDOUT,
                         stdin=subprocess.DEVNULL, start_new_session=True, cwd=TREE)
    return str(log)


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("verb", choices=["start", "stop", "status", "patch", "watch", "adopt", "snapshot", "merge-log", "reload-patch"])
    parser.add_argument("files", nargs="*")
    parser.add_argument("--tag")
    parser.add_argument("--socket")
    parser.add_argument("--tree", type=Path, default=TREE)
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--detach", action="store_true", help="start or stop in the background (the app's buttons)")
    parser.add_argument("--discard", action="store_true",
                        help="stop: restart into the build from before live mode, not the optimized build of your edits")
    parser.add_argument("--fresh", action="store_true",
                        help="start: build the live code build of HEAD even when the last one could be reused and patched")
    parser.add_argument("--setting-done", action="store_true",
                        help="the app already set labs.liveCode (its Live Mode button, the person's click)")
    parser.add_argument("--app", help="adopt: the tagged DEV app that runs")
    parser.add_argument("--dev-dir", help="adopt: the tag's DEV live build folder (build/xcodebuild.log, sources.json)")
    parser.add_argument("--out", help="snapshot: where the Swift sources' record goes")
    parser.add_argument("--log", help="merge-log: a tagged DEV build's log")
    parser.add_argument("--into", help="merge-log: the tag's merged compile commands")
    args = parser.parse_args(argv)
    try:
        if args.verb == "adopt":
            return adopt(args)
        if args.verb == "reload-patch":
            return reload_patch(args)
        if args.verb == "snapshot":
            return snapshot(args)
        if args.verb == "merge-log":
            return merge_log(args)
        if args.verb == "patch":
            return patch(args)
        if args.verb == "watch":
            return watch(args)
        if args.detach and args.verb in ("start", "stop"):
            tag = args.tag or os.environ.get("CMUX_TAG") or ""
            if not tag:
                tag = (call(socket_path(args), "system.identify") or {}).get("tag") or ""
            rest = [a for a in argv if a != "--detach"] + ([] if args.tag else ["--tag", tag])
            log = detach(rest, cache_root(slug(tag)))
            print(f"live mode: {args.verb} runs in the background; cmux restarts when it is ready (log {log})")
            return 0
        result = {"start": start, "stop": stop, "status": status}[args.verb](args)
    except Refused as refusal:
        print(f"live mode: {refusal}", file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(result, indent=2))
    elif args.verb == "status":
        print(line(result))
    else:
        print(summary(args.verb, result))
    return 0 if args.verb == "status" or result.get("already") or result["sessions"]["all"] else 2


if __name__ == "__main__":
    sys.exit(main())
