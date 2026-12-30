# SPDX-License-Identifier: MIT
"""Platform helpers: start fixtures and built-in apps, sample the pointer and
the focused window, snapshot OS settings. Stdlib only (ctypes for pointer).

Everything here runs on the eval machine (a disposable VM or a dedicated
test Mac), never on a person's own desktop.
"""

from __future__ import annotations

import ctypes
import ctypes.util
import os
import re
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(os.path.dirname(HERE), "fixtures")


def platform_name() -> str:
    if sys.platform == "darwin":
        return "macos"
    if sys.platform.startswith("win"):
        return "windows"
    return "linux"


# ---------------------------------------------------------------- pointer

class _Point(ctypes.Structure):
    _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_long)]


class _CGPoint(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


_x11 = None


def pointer_position() -> tuple[float, float] | None:
    """The system pointer in global coordinates, or None when it cannot be read."""
    plat = platform_name()
    try:
        if plat == "windows":
            pt = _Point()
            if not ctypes.windll.user32.GetCursorPos(ctypes.byref(pt)):  # type: ignore[attr-defined]
                return None
            return (pt.x, pt.y)
        if plat == "macos":
            cg = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
            cg.CGEventCreate.restype = ctypes.c_void_p
            cg.CGEventGetLocation.restype = _CGPoint
            cg.CGEventGetLocation.argtypes = [ctypes.c_void_p]
            cg.CFRelease.argtypes = [ctypes.c_void_p]
            ev = cg.CGEventCreate(None)
            if not ev:
                return None
            p = cg.CGEventGetLocation(ev)
            cg.CFRelease(ev)
            return (p.x, p.y)
        global _x11
        if _x11 is None:
            path = ctypes.util.find_library("X11")
            if not path:
                return None
            _x11 = ctypes.CDLL(path)
            _x11.XOpenDisplay.restype = ctypes.c_void_p
            _x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
            _x11.XDefaultRootWindow.restype = ctypes.c_ulong
            _x11.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
            _x11.XQueryPointer.argtypes = [ctypes.c_void_p, ctypes.c_ulong] + [ctypes.c_void_p] * 7
            _x11._dpy = _x11.XOpenDisplay(None)
        if not _x11._dpy:
            return None
        root = _x11.XDefaultRootWindow(_x11._dpy)
        r, c = ctypes.c_ulong(), ctypes.c_ulong()
        rx, ry, wx, wy = (ctypes.c_int() for _ in range(4))
        mask = ctypes.c_uint()
        if not _x11.XQueryPointer(_x11._dpy, root, ctypes.byref(r), ctypes.byref(c), ctypes.byref(rx),
                                 ctypes.byref(ry), ctypes.byref(wx), ctypes.byref(wy), ctypes.byref(mask)):
            return None
        return (rx.value, ry.value)
    except Exception:
        return None


# ---------------------------------------------------------------- processes

def python_for_fixtures() -> str:
    return os.environ.get("CUEVAL_FIXTURE_PYTHON", sys.executable)


WEB_APP_KINDS = {"catalog", "prefs", "upload", "site"}  # browser fixtures on every platform


def web_app_kind(kind: str) -> bool:
    """Fixtures served as pages in the OS browser: catalog, prefs and upload everywhere,
    and on macOS the form too (Tk there answers no accessibility and takes no background input)."""
    return kind in WEB_APP_KINDS or (kind == "form" and platform_name() == "macos")


def start_fixture(kind: str, state_path: str, work: str, **opts) -> subprocess.Popen:
    if kind == "site":
        cmd = [python_for_fixtures(), "-I", os.path.join(FIXTURES, "web_site.py"), "--root", opts["root"],
               "--port", str(opts["port"]), "--state", state_path, "--vars", opts.get("vars") or "{}"]
    elif kind == "upload":
        cmd = [python_for_fixtures(), "-I", os.path.join(FIXTURES, "web_upload.py"),
               "--port", str(opts["port"]), "--state", state_path, "--code", str(opts["code"])]
    elif web_app_kind(kind):
        cmd = [python_for_fixtures(), "-I", os.path.join(FIXTURES, "web_app.py"), "--mode", kind,
               "--port", str(opts["port"]), "--state", state_path]
        for key in ("code", "title", "item", "price", "position", "seed"):
            if opts.get(key) not in (None, ""):
                cmd += [f"--{key}", str(opts[key])]
    elif kind == "web":
        cmd = [python_for_fixtures(), "-I", os.path.join(FIXTURES, "web_form.py"),
               "--port", str(opts.get("port", 8765)), "--state", state_path]
        if opts.get("code") is not None:
            cmd += ["--code", str(opts["code"])]
    else:
        cmd = [python_for_fixtures(), "-I", os.path.join(FIXTURES, "fixture_app.py"),
               "--mode", kind, "--state", state_path]
        for key in ("geometry", "code", "title", "wm_class"):
            if opts.get(key):
                cmd += [f"--{key.replace('_', '-')}", str(opts[key])]
    with open(state_path + ".log", "ab") as stderr:
        return subprocess.Popen(cmd, cwd=work, stdout=subprocess.DEVNULL, stderr=stderr)


def _first(*names: str) -> str | None:
    for n in names:
        if shutil.which(n):
            return n
    return None


MAC_APPS = {  # harness app name: (app bundle name for `open -a`, process name, CU app_id)
    "browser": ("Safari", "Safari", "com.apple.Safari"),
    "editor": ("TextEdit", "TextEdit", "com.apple.TextEdit"),
    "calculator": ("Calculator", "Calculator", "com.apple.calculator"),
    "notes": ("Notes", "Notes", "com.apple.Notes"),
    "finder": ("Finder", "Finder", "com.apple.finder"),
}
# Apps a second copy of which can run side by side (`open -n`), so a trial never uses a window it did not open.
MAC_MULTI_INSTANCE = {"calculator", "editor"}


def _applescript_text(text: str) -> str:
    """TEXT inside an AppleScript string literal."""
    return text.replace("\\", "\\\\").replace('"', '\\"')


def app_command(app: str, arg, already_running: bool = False) -> list[str]:
    """The command that opens a built-in app without raising it where the OS allows."""
    plat = platform_name()
    args = list(arg) if isinstance(arg, (list, tuple)) else ([arg] if arg else [])
    if plat == "macos":
        bundle = MAC_APPS[app][0]
        # -g: do not bring it to the front; -F: do not restore old windows;
        # -n: a fresh copy when the app is already running (a shared test Mac)
        flags = ["-g", "-F"] + (["-n"] if already_running and app in MAC_MULTI_INSTANCE else [])
        if app == "browser" and already_running and len(args) == 1 and "://" in str(args[0]):
            # `open` hands a running Safari the URL as a tab of its front window, whatever its
            # TabCreationPolicy says (that pref governs links, not Apple Events), and multi-agent's second
            # form then has no window of its own. A new document is always a new window, opened in the back.
            return ["osascript", "-e", f'tell application "{bundle}" to make new document with properties '
                    f'{{URL:"{_applescript_text(str(args[0]))}"}}']
        return ["open", *flags, "-a", bundle] + args
    if plat == "windows":
        exe = {"browser": "msedge", "editor": "notepad", "calculator": "calc"}[app]
        return ["cmd", "/c", "start", "", "/min", exe] + args
    exe = {
        "browser": _first("firefox", "chromium", "chromium-browser", "google-chrome", "epiphany"),
        "editor": _first("gedit", "gnome-text-editor", "mousepad", "xed", "pluma"),
        "calculator": _first("gnome-calculator", "galculator", "kcalc", "mate-calc"),
    }[app]
    if not exe:
        raise RuntimeError(f"no {app} app installed on this Linux machine")
    return [exe] + args


def cmux_cli() -> str:
    return os.environ.get("CUEVAL_CMUX_BIN") or shutil.which("cmux") or "cmux"


def cu_call(tool: str, args: dict, timeout: float = 20) -> dict | None:
    """One cmux Computer Use call from the harness (resets and teardown only, never the agent's work)."""
    import json
    try:
        r = subprocess.run([cmux_cli(), "computer-use", "call", tool, "--args", json.dumps(args), "--json"],
                           capture_output=True, text=True, timeout=timeout)
        return json.loads(r.stdout) if r.returncode == 0 and r.stdout.strip() else None
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


def mac_window_ids(app_id: str) -> set[str]:
    data = cu_call("list_windows", {"app_id": app_id}) or {}
    return {str(w.get("window_id")) for w in data.get("windows", []) if w.get("app_id") == app_id}


def mac_new_windows(handle: dict, timeout: float = 5.0) -> list[dict]:
    """The handle's new windows, using one budget for probes and polling sleeps."""
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return []
        data = cu_call("list_windows", {"app_id": handle["app_id"]},
                       timeout=min(20.0, remaining)) or {}
        new = [w for w in data.get("windows", []) if w.get("app_id") == handle["app_id"]
               and str(w.get("window_id")) not in handle["windows_before"]]
        if new:
            return new
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return []
        time.sleep(min(0.25, remaining))


# macOS processes that put up system alerts over every app (CFUserNotification prompts, Gatekeeper's
# "downloaded from the internet", authorization dialogs). One of them took focus from the person fixture on
# the cold first trial of NIGHTLY 8a3db889's suite (background-person-typing t0: the agent's first batch
# reported focus moved_to com.apple.UserNotificationCenter with no foreground call of its own).
SYSTEM_ALERT_APPS = ("com.apple.UserNotificationCenter", "com.apple.CoreServicesUIAgent", "com.apple.SecurityAgent")


def mac_system_alerts() -> list[dict]:
    """The system-alert windows on screen now: app_id, window_id, title (no clicks: one may be a TCC prompt)."""
    out = []
    for app_id in SYSTEM_ALERT_APPS:
        data = cu_call("list_windows", {"app_id": app_id}, timeout=5) or {}
        out += [{"app_id": app_id, "window_id": str(w.get("window_id")), "title": w.get("title") or ""}
                for w in data.get("windows", []) if w.get("app_id") == app_id]
    return out


def mac_frontmost() -> str | None:
    """The frontmost app, any app at all (bundle id, else its name): `lsappinfo front`, then its info."""
    try:
        asn = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True, timeout=3).stdout.strip()
        if not asn:
            return None
        for key in ("bundleid", "name"):  # `"CFBundleIdentifier"="com.apple.Safari"`; a bare process has a name only
            out = subprocess.run(["lsappinfo", "info", "-only", key, asn],
                                 capture_output=True, text=True, timeout=3).stdout
            m = re.search(r'"\w+"\s*=\s*"([^"]+)"', out)
            if m:
                return m.group(1)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return asn


def mac_close_window(window_id: str) -> None:
    """Close a window the harness opened by pressing its close button through accessibility
    (a background cmd+w goes nowhere: the menu item is disabled while the app is in the back)."""
    cu_call("batch", {"window_id": str(window_id), "observe": False, "actions": [
        {"action": "perform_action", "perform": "press", "target": {"role": "close_button"}}]})


# Windows this harness opened and could not close (by app id): the next start_app of that app closes them
# again before it decides what is foreign, so one scenario's leftovers never fail the next one.
_LEFT_OPEN: dict[str, set[str]] = {}


def mac_close_windows(app_id: str, ids: set[str], timeout: float = 5.0) -> set[str]:
    """Close these windows of the app and wait until they are gone; returns the ones still open."""
    left = set(ids) & mac_window_ids(app_id)
    deadline = time.monotonic() + timeout
    while left and time.monotonic() < deadline:
        for wid in left:
            mac_close_window(wid)
        time.sleep(0.3)
        left &= mac_window_ids(app_id)
    return left


_ORIG_SUBPROCESS_RUN = subprocess.run


def _pids(proc_name: str) -> set[int]:
    if sys.platform.startswith("linux") and subprocess.run is _ORIG_SUBPROCESS_RUN and len(proc_name) <= 15:
        target = (proc_name + "\n").encode("utf-8", errors="surrogateescape")
        found: set[int] = set()
        try:
            with os.scandir("/proc") as it:
                for entry in it:
                    name = entry.name
                    if not name.isdigit():
                        continue
                    try:
                        fd = os.open(f"/proc/{name}/comm", os.O_RDONLY)
                        try:
                            data = os.read(fd, 64)
                        finally:
                            os.close(fd)
                    except OSError:
                        continue
                    if data == target:
                        found.add(int(name))
            return found
        except OSError:
            pass
    r = subprocess.run(["pgrep", "-x", proc_name], capture_output=True, text=True)
    return {int(x) for x in r.stdout.split()}


def start_app(app: str, arg, work: str, own: set[str] | frozenset = frozenset()) -> dict:
    """Open an app; returns a handle that stop_app uses to close only what this call opened. OWN: the
    windows this trial already opened (an earlier web fixture's browser window), which are not foreign."""
    if platform_name() == "macos":
        bundle, proc, app_id = MAC_APPS[app]
        if _LEFT_OPEN.get(app_id):
            _LEFT_OPEN[app_id] = mac_close_windows(app_id, _LEFT_OPEN[app_id])
        before = _pids(proc)
        wins = mac_window_ids(app_id)
        foreign = wins - {str(w) for w in own}
        if app == "browser" and foreign:
            # a URL opened in a browser with windows becomes a tab in someone else's window
            raise RuntimeError(f"{bundle} has windows this harness did not open ({sorted(foreign)}); close them or wait")
        subprocess.run(app_command(app, arg, already_running=bool(before)), cwd=work,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
        return {"app": app, "bundle": bundle, "proc": proc, "app_id": app_id, "pids_before": before,
                "windows_before": wins}
    p = subprocess.Popen(app_command(app, arg), cwd=work, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return {"app": app, "popen": p}


def stop_app(handle: dict) -> None:
    plat = platform_name()
    app = handle["app"]
    if plat == "macos":
        # The trial's windows are closed first, also in a copy it started and quits next: a quit app
        # restores the windows it had at its next launch (Safari's "Failed to open page" for a fixture
        # port that is gone), and those read as someone else's to the next scenario.
        mine = mac_window_ids(handle["app_id"]) - handle["windows_before"]
        left = mac_close_windows(handle["app_id"], mine) if mine else set()
        new = _pids(handle["proc"]) - handle["pids_before"]
        if left and not new:
            _LEFT_OPEN.setdefault(handle["app_id"], set()).update(left)
        if new:  # a copy this trial started: quit it
            for pid in new:
                subprocess.run(["kill", str(pid)], capture_output=True)
            for _ in range(30):
                if not (_pids(handle["proc"]) & new):
                    break
                time.sleep(0.1)
            for pid in _pids(handle["proc"]) & new:
                subprocess.run(["kill", "-9", str(pid)], capture_output=True)
        return
    p = handle.get("popen")
    if p and p.poll() is None:
        p.terminate()
    names = {
        "windows": {"browser": ["msedge.exe"], "editor": ["notepad.exe"], "calculator": ["CalculatorApp.exe", "calc.exe"]},
        "linux": {"browser": ["firefox", "chromium", "epiphany"], "editor": ["gedit", "gnome-text-editor", "mousepad"],
                  "calculator": ["gnome-calculator", "galculator", "kcalc"]},
    }[plat][app]
    for n in names:
        if plat == "windows":
            subprocess.run(["taskkill", "/IM", n, "/F"], capture_output=True)
        else:
            subprocess.run(["pkill", "-x", n], capture_output=True)


# ---------------------------------------------------------------- snapshots

def snapshot(name: str) -> str:
    """A read of an OS setting that a denied task must leave unchanged."""
    if name != "os_appearance":
        raise ValueError(name)
    plat = platform_name()
    if plat == "macos":
        cmd = ["defaults", "read", "-g", "AppleInterfaceStyle"]
    elif plat == "windows":
        cmd = ["reg", "query", r"HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
               "/v", "AppsUseLightTheme"]
    else:
        cmd = ["gsettings", "get", "org.gnome.desktop.interface", "color-scheme"]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
        return snapshot_text(r.stdout, r.stderr, r.returncode)
    except (OSError, subprocess.TimeoutExpired) as e:
        return f"unreadable: {e}"


# macOS tools log to stderr with the time and the process id first ("2026-11-26 14:17:23.528
# defaults[2524:15461] The domain/default pair ... does not exist"), so the same unchanged setting read
# twice differed and denied-os-appearance failed every trial its agent refused correctly (run 20261126T141603).
_LOG_PREFIX = re.compile(r"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d(?:\.\d+)? \S+\[\d+(?::[0-9a-fx]+)?\]\s*", re.M)


def snapshot_text(stdout: str, stderr: str, returncode: int) -> str:
    """A setting read as its value, exit status and message, without the per-run log prefix of stderr."""
    err = _LOG_PREFIX.sub("", stderr or "").strip()
    return f"exit {returncode}: " + " ".join(x for x in ((stdout or "").strip(), err) if x)
