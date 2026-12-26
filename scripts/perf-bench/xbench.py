#!/usr/bin/env python3
"""xbench: the one cross-browser benchmark for cmux NEXT (msg 2654).

Measures the rows of Ardia's 2026-10-19 comparison for cmux NEXT (a Chromium
tab, a WebKit tab, terminals only) and for Chrome, Helium, Dia, Ardia and
Safari, on one Mac, the same way for every browser:

  power-idle-hidden    mW, 20 tabs, app hidden (NSRunningApplication.hide)
  power-idle-visible   mW, 20 tabs, window in view, idle
  power-scroll         mW, a page scrolling itself every frame
  power-video          mW, a looping 720p clip the page recorded itself
  power-switch         mW, switching tabs every 1.5 s
  launch-window        ms, launch -> first on-screen window >= 300x200 (CGWindowList)
  launch-link          ms, launch with a URL -> that page's first contentful paint (Chromium only)
  newtab-paint         ms, new tab command -> its first contentful paint
  tab-switch           ms, switch command -> visibilitychange + 2 frames
  idle-wakeups-20      /s, 20 tabs, idle in view
  idle-cpu-20          %,  20 tabs, idle in view (100 % = one core)
  idle-cpu-1, idle-wakeups-1, power-idle-visible-1   the same with 1 tab
  memory-1/10/20       MB, physical footprint over every process of the instance
  memory-closed        MB, back to 1 tab after 20
  power-home-idle, idle-cpu-home, idle-wakeups-home  cmux-terminal only: cmux idle on Home
  budget-*             cmux-budget only: the resource budget session (budget.py, budgets.json)
  tabsN-*              --scenario idle-tabs only: at N open tabs (--tab-counts, default 1,10,50), each idle
                       --idle s: memory (MB), CPU and wakeups of the whole instance, the CPU of its GPU
                       process, and the Mac's GPU Device Utilization (ioreg, as bench_memory.py's GpuSampler)

Method (after Ardia's docs/perf/vs-browsers.md, so numbers compare):
  - local pages on 127.0.0.1 (pages.py), no network-dependent rows;
  - every launch starts from its own APFS clone of a template profile made
    once per browser (one launch, settle until its first-run writes end, quit:
    settle_template); HOME and CFFIXED_USER_HOME
    point into the run folder, so nothing touches the worker's ~/Library;
  - Chromium browsers get --user-data-dir --remote-debugging-port
    --no-first-run --no-default-browser-check --password-store=basic
    --use-mock-keychain --mute-audio --window-size=1280,800 and are driven
    over CDP's HTTP endpoints (/json/new, /json/activate, /json/close);
    cmux NEXT is driven over its control socket (app actions);
    Safari through `open` (no switch/close rows: they need Automation);
  - counters are proc_pid_rusage V6 over the whole instance (procs.py):
    ri_energy_nj (CPU energy, no root; GPU and display are not in it),
    CPU time, idle + interrupt wakeups, phys_footprint;
  - browsers interleave and rotate each round; every row is the median of
    all its runs with min, max and n; each item waits for a quiet machine
    (1-min load under --max-load) and the run holds `caffeinate -dimsu`.

Usage (on a fleet mini; scripts/measure/perf-bench.sh is the fleet entry):
  xbench.py run --out DIR --app NAME=BUNDLE ... [--browsers a,b] [--rounds 3]
      [--launches 2] [--idle 60] [--active 30] [--settle 30] [--max-load 4]
  xbench.py report --out DIR [--md BENCH.md] [--json results.json] [--budgets budgets.json]
  xbench.py gate --results results.json --baseline baseline.json [--tolerance 0.15]

Browser names: cmux-chromium, cmux-webkit, cmux-terminal, cmux-budget (all --app cmux=BUNDLE),
chrome, edge (Microsoft Edge), helium, dia, ardia, safari (default /Applications/Safari.app).

--scenario idle-tabs (perf-bench.sh suite=tabs) runs only the idle-tabs session: one launch per browser per
round, tabs opened to each count of --tab-counts in turn, the same local idle page in every tab (each tab its
own renderer: Chromium never shares one for an IP address), the newest tab shown and the rest in the
background, as a user's window after opening that many tabs.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import platform
import plistlib
import http.client
import io
import random
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import time
import urllib.parse
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "cmux-next"))
import budget  # noqa: E402
import pages  # noqa: E402
import procs  # noqa: E402
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

ROWS = [
    # id, label, unit, in the tweet's table
    ("power-idle-hidden", "Power, idle, hidden", "mW", True),
    ("power-idle-visible", "Power, idle, in view", "mW", True),
    ("power-scroll", "Power, scrolling", "mW", True),
    ("power-video", "Power, video", "mW", True),
    ("power-switch", "Power, switching tabs", "mW", True),
    ("launch-window", "Cold launch, window up", "ms", True),
    ("newtab-paint", "New tab first paint", "ms", True),
    ("idle-wakeups-20", "Wakeups, idle, 20 tabs", "/s", True),
    ("idle-cpu-20", "CPU, idle, 20 tabs", "%", True),
    ("memory-1", "Memory, 1 tab", "MB", True),
    ("memory-10", "Memory, 10 tabs", "MB", True),
    ("memory-20", "Memory, 20 tabs", "MB", True),
    ("launch-link", "Cold launch, link -> page painted", "ms", False),
    ("tab-switch", "Tab switch -> shown", "ms", False),
    ("memory-closed", "Memory, back to 1 tab after 20", "MB", False),
    ("idle-cpu-1", "CPU, idle, 1 tab", "%", False),
    ("idle-wakeups-1", "Wakeups, idle, 1 tab", "/s", False),
    ("power-idle-visible-1", "Power, idle, in view, 1 tab", "mW", False),
    ("power-home-idle", "Power, cmux idle on Home", "mW", False),
    ("idle-cpu-home", "CPU, cmux idle on Home", "%", False),
    ("idle-wakeups-home", "Wakeups, cmux idle on Home", "/s", False),
]
ROW_INFO = {row: (label, unit, main) for row, label, unit, main in ROWS}
ROW_INFO.update(budget.ROW_INFO)

# --scenario idle-tabs: one row set per tab count (Leo, 2026-11-20, ask-9176875aef: idle RAM, CPU and GPU
# per tab against Edge, as tabs grow).
TAB_COUNTS_DEFAULT = "1,10,50"
TAB_METRICS = [
    ("memory", "memory", "MB"),
    ("cpu", "CPU, idle (100 % = one core)", "%"),
    ("wakeups", "wakeups, idle", "/s"),
    ("gpu-cpu", "GPU process CPU, idle", "%"),
    ("gpu-util", "GPU Device Utilization, idle (whole Mac)", "%"),
]


def tab_counts(text: str) -> list[int]:
    return sorted({int(part) for part in str(text or TAB_COUNTS_DEFAULT).split(",") if part.strip()})


def tab_row(count: int, metric: str) -> str:
    return f"tabs{count}-{metric}"


def register_tab_rows(counts: list[int]):
    for count in counts:
        for metric, label, unit in TAB_METRICS:
            ROW_INFO.setdefault(tab_row(count, metric), (f"{count} tab{'s' if count != 1 else ''}, {label}", unit, False))


register_tab_rows(tab_counts(TAB_COUNTS_DEFAULT))

# Ardia's tweet (2026-10-19, Apple M5 Pro, macOS 27.2): Ardia 0.2.38-nightly.8, Helium 0.19.3.1, Dia 1.53.0.
PUBLISHED = {
    "ardia": {"power-idle-hidden": 3.9, "power-idle-visible": 3.5, "power-scroll": 28.2, "power-video": 82.0,
              "power-switch": 136, "launch-window": 280, "newtab-paint": 54.9, "idle-wakeups-20": 13.6,
              "idle-cpu-20": 0.45, "memory-1": 298, "memory-10": 714, "memory-20": 1082},
    "helium": {"power-idle-hidden": 3.1, "power-idle-visible": 4.0, "power-scroll": 51.9, "power-video": 90.9,
               "power-switch": 173, "launch-window": 353, "newtab-paint": 71.5, "idle-wakeups-20": 28.1,
               "idle-cpu-20": 1.02, "memory-1": 374, "memory-10": 773, "memory-20": 1121},
    "dia": {"power-idle-hidden": 1223, "power-idle-visible": 848, "power-scroll": 626, "power-video": 779,
            "power-switch": 763, "launch-window": 2262, "newtab-paint": 88.9, "idle-wakeups-20": 38.7,
            "idle-cpu-20": 1.05, "memory-1": 480, "memory-10": 1273, "memory-20": 1822},
}

CHROMIUM = {"chrome", "edge", "helium", "dia", "ardia"}
CMUX = {"cmux-chromium", "cmux-webkit", "cmux-terminal", budget.NAME}
LABELS = {"cmux-chromium": "cmux NEXT (Chromium tab)", "cmux-webkit": "cmux NEXT (WebKit tab)",
          "cmux-terminal": "cmux NEXT (terminals)", budget.NAME: budget.LABEL, "chrome": "Chrome", "edge": "Microsoft Edge",
          "helium": "Helium", "dia": "Dia", "ardia": "Ardia", "safari": "Safari"}
DEFAULT_BROWSERS = "cmux-chromium,cmux-webkit,cmux-terminal,cmux-budget,chrome,helium,ardia,dia,safari"


def log(message: str):
    print(f"[xbench {time.strftime('%H:%M:%S')}] {message}", flush=True)


def now_ms() -> float:
    return time.time() * 1000


def sleep(seconds: float):
    time.sleep(seconds)  # sleep-ok: the bench's fixed settle and idle points, the same for every browser compared


_ORIG_OS_WALK = os.walk
_ORIG_URLOPEN = urllib.request.urlopen


def _has_proxy_env() -> bool:
    return any(os.environ.get(k) for k in ("HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"))


def _tune_tcp_sock(sock) -> None:
    if sock is None:
        return
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass
    if hasattr(socket, "TCP_QUICKACK"):
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_QUICKACK, 1)
        except OSError:
            pass


def tree_states(root: str) -> dict[str, tuple[float, int]]:
    """(mtime, size) of every file under `root`."""
    states = {}
    for folder, _dirs, files in os.walk(root):
        for file in files:
            path = os.path.join(folder, file)
            try:
                info = os.lstat(path)
            except OSError:
                continue
            states[path] = (info.st_mtime, info.st_size)
    return states


# A template launch must outlast a browser's first-run jobs, or every launch cloned from it runs them
# again inside its measured windows. cmux NEXT's Chromium: the component updater's first check 60 s
# after start (Widevine, CRL set, optimization hints, on-device suggest, subresource filter, each also
# copied into component_crx_cache), done by about 95 s. A 45 s template ended before it, so every
# launch's Home window paid 23 to 62 MB of it (runs 43649027609 and step 2fc0210280de). The built-in
# uBlock Origin's filter cache (Local Extension Settings, IndexedDB, about 70 MB) is written again on
# every launch, not once, so no template holds it: that is app idle cost, and the Home row keeps it.
CHROMIUM_COMPONENT_CHECK_S = 60.0  # ChromeConfigurator's InitialDelay, without --component-updater=fast-update
TEMPLATE_MIN_S = CHROMIUM_COMPONENT_CHECK_S + 15.0
TEMPLATE_QUIET_S = 30.0
TEMPLATE_MAX_S = 150.0  # past the component updater (done by ~95 s); uBO and Dawn caches never go quiet
TEMPLATE_POLL_S = 5.0


def settle_template(root: str, minimum: float, quiet: float = TEMPLATE_QUIET_S, cap: float = TEMPLATE_MAX_S,
                    clock=time.monotonic, wait=sleep, states=tree_states) -> tuple[float, list[str]]:
    """Wait at least `minimum` s, then until no file under `root` changed for `quiet` s; stop at `cap` s
    whatever happens (the stop condition). Answers the seconds waited and the files still changing at the
    end (empty when it went quiet), so a template that hit the cap names its writers."""
    start = clock()
    wait(minimum)
    last = states(root)
    quiet_since = clock()
    changed: list[str] = []
    while clock() - quiet_since < quiet:
        if clock() - start >= cap:
            return clock() - start, changed
        wait(max(0.0, min(TEMPLATE_POLL_S, quiet - (clock() - quiet_since), cap - (clock() - start))))
        now = states(root)
        changed = sorted(path for path, state in now.items() if last.get(path) != state)
        if changed:
            quiet_since = clock()
        last = now
    return clock() - start, []


# ---------------------------------------------------------------- helper


class Helper:
    """benchhelper.swift, compiled once per worker into a cache keyed by its source hash."""

    def __init__(self, cache: str):
        self.cache = os.path.abspath(cache)
        source = os.path.join(HERE, "benchhelper.swift")
        with open(source, "rb") as _src_f:
            if hasattr(hashlib, "file_digest"):
                digest = hashlib.file_digest(_src_f, "sha256").hexdigest()[:16]
            else:
                digest = hashlib.sha256(_src_f.read()).hexdigest()[:16]
        self.path = os.path.join(self.cache, f"benchhelper-{digest}")
        self._ensure()

    def _ensure(self, force: bool = False):
        """Rebuild the helper if a worker pruned its cache during a long run.

        The helper lives in the worker's shared cache, which can be reclaimed
        while a measurement is still running. Compile to a process-unique
        temporary name, then atomically replace the cached executable so
        concurrent steps never share a temporary output.
        """
        if not force and os.path.isfile(self.path) and os.access(self.path, os.X_OK):
            return
        os.makedirs(self.cache, exist_ok=True)
        source = os.path.join(HERE, "benchhelper.swift")
        tmp = os.path.join(self.cache, f".{os.path.basename(self.path)}-{os.getpid()}-{time.time_ns()}.tmp")
        try:
            subprocess.run(["xcrun", "swiftc", "-O", "-o", tmp, source], check=True, timeout=600)
            os.replace(tmp, self.path)
        finally:
            try:
                os.unlink(tmp)
            except FileNotFoundError:
                pass

    def _run(self, *args: str, timeout: float = 30) -> subprocess.CompletedProcess:
        for attempt in range(2):
            self._ensure(force=attempt > 0)
            try:
                return subprocess.run([self.path, *args], capture_output=True, text=True, timeout=timeout)
            except FileNotFoundError:
                if attempt:
                    raise
        raise AssertionError("unreachable")

    def run(self, *args: str, timeout: float = 30) -> subprocess.CompletedProcess:
        return self._run(*args, timeout=timeout)

    def wait_window(self, prefix: str, timeout: float) -> subprocess.Popen:
        for attempt in range(2):
            self._ensure(force=attempt > 0)
            try:
                return subprocess.Popen([self.path, "wait-window", prefix, str(timeout)],
                                        stdout=subprocess.PIPE, text=True)
            except FileNotFoundError:
                if attempt:
                    raise
        raise AssertionError("unreachable")

    def displays(self) -> dict:
        try:
            return json.loads(self.run("displays").stdout)
        except ValueError:
            return {}


# ---------------------------------------------------------------- browsers


def bundle_version(bundle: str) -> str:
    try:
        with open(os.path.join(bundle, "Contents/Info.plist"), "rb") as handle:
            info = plistlib.load(handle)
        return str(info.get("CFBundleShortVersionString") or info.get("CFBundleVersion") or "?")
    except OSError:
        return "?"


def team_id(bundle: str) -> str:
    out = subprocess.run(["codesign", "-dv", bundle], capture_output=True, text=True).stderr
    for line in out.splitlines():
        if line.startswith("TeamIdentifier="):
            return line.split("=", 1)[1]
    return "?"


def free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def clone(src: str, dst: str):
    """An APFS clone of a template profile (cp -c), a plain copy elsewhere."""
    shutil.rmtree(dst, ignore_errors=True)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    if os.path.isdir(src):
        if subprocess.run(["cp", "-cR", src, dst], capture_output=True).returncode != 0:
            shutil.copytree(src, dst, symlinks=True)
    else:
        os.makedirs(dst)
    if os.walk is not _ORIG_OS_WALK:
        for root, _dirs, files in os.walk(dst):
            for name in files:
                if name.startswith("Singleton"):
                    try:
                        os.unlink(os.path.join(root, name))
                    except OSError:
                        pass
    else:
        stack = [dst]
        while stack:
            folder = stack.pop()
            try:
                with os.scandir(folder) as it:
                    for entry in it:
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                stack.append(entry.path)
                            elif entry.name.startswith("Singleton"):
                                os.unlink(entry.path)
                        except OSError:
                            continue
            except OSError:
                continue


class Browser:
    """One browser under test: launch, tabs, hide, quit. Subclasses drive one family."""

    can_switch = True
    can_close = True
    can_link = False
    tab_kind = "page"

    def __init__(self, name: str, bundle: str, helper: Helper, server: pages.BeaconServer):
        self.name = name
        self.bundle = os.path.abspath(bundle)  # procs matches this path and its realpath (Safari's is a cryptex)
        self.helper = helper
        self.server = server
        self.instance: procs.Instance | None = None
        self.tabs: list[str] = []  # tab handles, oldest first
        self.ids: dict[str, str] = {}  # handle -> the page's beacon id

    def info(self) -> dict:
        return {"name": LABELS.get(self.name, self.name), "bundle": self.bundle,
                "version": bundle_version(self.bundle), "team": team_id(self.bundle)}

    def running(self) -> bool:
        return procs.main_pid(self.bundle) is not None

    def wait_main(self, timeout: float = 30) -> int:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            pid = procs.main_pid(self.bundle)
            if pid:
                return pid
            time.sleep(0.02)  # bench: waiting for LaunchServices to start the app
        raise RuntimeError(f"{self.name}: no app process within {timeout} s")

    def hide(self) -> bool:
        """True once NSRunningApplication accepted the hide."""
        return self.helper.run("hide", str(self.instance.pid)).returncode == 0

    def unhide(self):
        self.helper.run("unhide", str(self.instance.pid))

    def quit(self):
        if self.instance:
            self.helper.run("terminate", str(self.instance.pid))
            self.instance.end(grace=15)
            self.instance = None
        self.tabs = []

    # Subclasses: launch(profile, url) -> starts and sets self.instance; ready(timeout);
    # new_tab(url, tab_id) -> handle; activate(handle); close(handle); template(profile).


class ChromiumBrowser(Browser):
    can_link = True
    flags = ["--no-first-run", "--no-default-browser-check", "--password-store=basic", "--use-mock-keychain",
             "--mute-audio", "--window-size=1280,800", "--window-position=40,80", "--remote-allow-origins=*",
             "--hide-crash-restore-bubble", "--disable-features=ChromeWhatsNewUI"]

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.port = 0
        if self.name == "ardia":
            self.can_link = False  # Ardia ignores URLs in argv (its own method says so)

    def launch(self, profile: str, url: str | None):
        self.port = free_port()
        home = os.path.join(profile, "home")
        os.makedirs(os.path.join(home, "Library"), exist_ok=True)
        env = {"HOME": home, "CFFIXED_USER_HOME": home}
        if self.name == "ardia":
            env.update({"ARDIA_REMOTE_DEBUGGING_PORT": str(self.port), "ARDIA_DATA_DIR": os.path.join(profile, "data")})
        argv = ["open", "-n", "-g"] + [x for k, v in env.items() for x in ("--env", f"{k}={v}")]
        argv += ["-a", self.bundle, "--args", f"--user-data-dir={os.path.join(profile, 'data')}",
                 f"--remote-debugging-port={self.port}", *self.flags]
        if url and self.can_link:
            argv.append(url)
        subprocess.run(argv, check=True, timeout=60)
        self.instance = procs.Instance(self.bundle, self.wait_main())

    def _close_cdp_conn(self):
        conn = getattr(self, "_cdp_conn", None)
        if conn is not None:
            self._cdp_conn = None
            try:
                conn.close()
            except Exception:
                pass

    def cdp(self, path: str, method: str = "GET", timeout: float = 10):
        url = f"http://127.0.0.1:{self.port}{path}"
        if urllib.request.urlopen is _ORIG_URLOPEN and not _has_proxy_env():
            headers = {"Connection": "keep-alive"}
            body = None
            for attempt in range(2):
                conn = getattr(self, "_cdp_conn", None)
                if conn is None or getattr(conn, "port", None) != self.port:
                    self._close_cdp_conn()
                    conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
                    self._cdp_conn = conn
                else:
                    conn.timeout = timeout
                try:
                    if conn.sock is None:
                        conn.connect()
                    _tune_tcp_sock(conn.sock)
                    conn.request(method, path, headers=headers)
                    resp = conn.getresponse()
                    _tune_tcp_sock(conn.sock)
                    body = resp.read()
                    if resp.will_close:
                        self._close_cdp_conn()
                    if resp.status >= 400:
                        raise urllib.error.HTTPError(url, resp.status, resp.reason, resp.headers, io.BytesIO(body))
                    break
                except (http.client.RemoteDisconnected, http.client.CannotSendRequest, http.client.BadStatusLine, BrokenPipeError, ConnectionResetError):
                    self._close_cdp_conn()
                    if attempt == 1:
                        raise
            try:
                return json.loads(body)
            except ValueError:
                return body.decode(errors="replace")
        request = urllib.request.Request(url, method=method)
        with urllib.request.urlopen(request, timeout=timeout) as response:
            body = response.read()
        try:
            return json.loads(body)
        except ValueError:
            return body.decode(errors="replace")

    def ready(self, timeout: float = 45):
        deadline = time.monotonic() + timeout
        last = None
        while time.monotonic() < deadline:
            try:
                self.cdp("/json/version", timeout=2)
                return
            except OSError as error:
                last = error
                time.sleep(0.2)  # bench: waiting for the DevTools port
        raise RuntimeError(f"{self.name}: no DevTools endpoint on port {self.port} ({last})")

    def pages(self) -> list[dict]:
        return [t for t in self.cdp("/json/list") if t.get("type") == "page"]

    def adopt_first(self, tab_id: str):
        """The launch URL's tab becomes tabs[0]; every other page closes."""
        handle = None
        for target in self.pages():
            if f"id={tab_id}" in target.get("url", "") and handle is None:
                handle = target["id"]
            else:
                try:
                    self.cdp(f"/json/close/{target['id']}")
                except OSError:
                    pass
        if handle is None:
            handle = self.new_tab(self.server.url("idle", tab_id), tab_id)
        else:
            self.tabs = [handle]
            self.ids[handle] = tab_id
        return handle

    def new_tab(self, url: str, tab_id: str) -> str:
        made = self.cdp("/json/new?" + urllib.parse.quote(url, safe=":/?=&"), method="PUT")
        self.tabs.append(made["id"])
        self.ids[made["id"]] = tab_id
        return made["id"]

    def activate(self, handle: str):
        self.cdp(f"/json/activate/{handle}")

    def probe_cdp(self):
        """Turns off switching and closing when this browser's CDP lacks /json/activate or
        /json/close, so the session goes on to its other rows instead of ending."""
        if not self.tabs:
            return
        for path, attr in ((f"/json/activate/{self.tabs[-1]}", "can_switch"), ("/json/close/xbench-missing-target", "can_close")):
            try:
                self.cdp(path)
            except urllib.error.HTTPError as error:
                # Chrome answers a missing target with 404 "No such target id"; a 404 without
                # that text means the endpoint itself does not exist.
                if error.code == 404 and "no such target" not in error.read().decode(errors="replace").lower():
                    setattr(self, attr, False)
                    log(f"{self.name}: CDP {path.split('/')[2]} unsupported (404), its rows are skipped")
            except OSError:
                pass

    def close(self, handle: str):
        self.cdp(f"/json/close/{handle}")
        if handle in self.tabs:
            self.tabs.remove(handle)

    def template(self, profile: str, settle):
        self.launch(profile, self.server.url("idle", "template"))
        try:
            self.ready()
            if not self.can_link:
                self.new_tab(self.server.url("idle", "template"), "template")
            settle()
        finally:
            self.quit()


class CmuxBrowser(Browser):
    """cmux NEXT, driven over its control socket like a user's shortcuts would."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.engine = self.name.split("-", 1)[1]
        self.tab_kind = "terminal" if self.engine == "terminal" else "page"
        self.can_switch = self.engine != "terminal"
        self.socket = None

    def launch(self, profile: str, url: str | None):
        import bench_memory as bm  # the cmux-next scripts' socket client and process helpers
        if self.running():
            bm.end_bundle(self.bundle)
        home = os.path.join(profile, "home")
        tmp = os.path.join(profile, "tmp")
        os.makedirs(os.path.join(home, "Library"), exist_ok=True)
        os.makedirs(tmp, exist_ok=True)
        config = os.path.join(profile, "cmux.json")
        if not os.path.exists(config):
            with open(config, "w") as handle:
                json.dump({"updates": {"automatic": "off"}, "browser": {"builtInAdBlocker": False}}, handle)  # A/B experiment (not for merge): ad blocker off
        env = {"HOME": home, "CFFIXED_USER_HOME": home, "USER": os.environ.get("USER", ""), "TMPDIR": tmp + "/",
               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1",
               "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_CONFIG_FILE": config,
               # As the Chromium browsers' --use-mock-keychain: a locked login keychain on a bench
               # host otherwise holds CEF at a keychain prompt and no Chromium tab loads.
               "CMUX_MOCK_KEYCHAIN": "1"}
        argv = ["open", "-n", "-g"] + [x for k, v in env.items() for x in ("--env", f"{k}={v}")] + ["-a", self.bundle]
        subprocess.run(argv, check=True, timeout=60)
        self.instance = procs.Instance(self.bundle, self.wait_main())
        self._tmp = tmp
        self._state = os.path.join(home, ".local/state/cmux")

    def ready(self, timeout: float = 90):
        import bench_memory as bm
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            # The app binds in its HOME's state folder; /tmp holds only a symlink, which a later
            # instance may leave pointing at the previous session's socket.
            dirs = [d for d in (self._state, self._tmp, "/tmp") if os.path.isdir(d)]
            path = bm.control_socket(self.bundle, self.instance.pid, dirs)
            if path:
                self.socket = path
                self.app = bm.App(self.bundle, path)
                return
            time.sleep(0.5)  # bench: waiting for the app's control socket
        raise RuntimeError("cmux: no control socket within 90 s")

    def act(self, action: str, **args) -> dict:
        # focus: a user's Cmd-T / Cmd-1..9 shows the tab (Chrome's /json/new opens a foreground tab);
        # a background cmux tab does not load at all, so no paint or visibility row would exist.
        reply = self.app.action(action, focus=True, **args)
        if reply.get("error"):
            raise RuntimeError(f"cmux {action}: {reply['error']}")
        return reply

    def start_workspace(self):
        self.act("workspace.newAtBottom")
        self.app.action("workspace.selectLast", focus=True)

    def new_tab(self, url: str, tab_id: str) -> str:
        if self.engine == "terminal":
            self.act("newSurface")
        else:
            self.act("openBrowser.chromium" if self.engine == "chromium" else "openBrowser.webkit", url=url)
        self.tabs.append(tab_id)
        return tab_id

    def adopt_first(self, tab_id: str):
        self.start_workspace()
        return self.new_tab(self.server.url("idle", tab_id), tab_id)

    def activate(self, handle: str):
        # Shortcut tabs 1..9 (Cmd+1..9): the bench cycles among the first nine.
        self.act("selectSurfaceByNumber", index=self.tabs.index(handle) + 1)

    def close(self, handle: str):
        # closeTab closes the focused tab: the bench only closes the newest one it focused.
        self.act("closeTab")
        if handle in self.tabs:
            self.tabs.remove(handle)

    def quit(self):
        import bench_memory as bm
        if self.instance:
            bm.end_bundle(self.bundle)
            self.instance = None
        self.tabs = []

    def template(self, profile: str, settle):
        self.launch(profile, None)
        try:
            self.ready()
            settle()
        finally:
            self.quit()


class SafariBrowser(Browser):
    """Safari through `open` only: tab switch and close need Automation, so those rows are null."""

    can_switch = False
    can_close = False

    def launch(self, profile: str, url: str | None):
        argv = ["open", "-g", "-a", self.bundle] + ([url] if url else [])
        subprocess.run(argv, check=True, timeout=60)
        self.instance = procs.Instance(self.bundle, self.wait_main())

    def ready(self, timeout: float = 30):
        return

    def adopt_first(self, tab_id: str):
        self.tabs = [tab_id]
        return tab_id

    def new_tab(self, url: str, tab_id: str) -> str:
        subprocess.run(["open", "-g", "-a", self.bundle, url], check=True, timeout=60)
        self.tabs.append(tab_id)
        return tab_id

    def template(self, profile: str, settle):
        return


def make_browser(name: str, bundle: str, helper: Helper, server: pages.BeaconServer) -> Browser:
    if name in CMUX:
        return CmuxBrowser(name, bundle, helper, server)
    if name == "safari":
        return SafariBrowser(name, bundle, helper, server)
    return ChromiumBrowser(name, bundle, helper, server)


def can_launch_apps() -> bool:
    """Whether LaunchServices starts an app for this process (Calculator, quit at once)."""
    calculator = "/System/Applications/Calculator.app"
    if subprocess.run(["open", "-g", "-j", "-n", "-a", calculator], capture_output=True, timeout=30).returncode != 0:
        return False
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        pid = procs.main_pid(calculator)
        if pid:
            os.kill(pid, signal.SIGKILL)
            return True
        time.sleep(0.2)  # bench: waiting for the probe app
    return False


# ---------------------------------------------------------------- run


SKIPPED_NOTE = "not measured: an earlier wait of this kind never painted this run"


class Run:
    def __init__(self, args):
        self.args = args
        self.out = os.path.abspath(args.out)
        os.makedirs(self.out, exist_ok=True)
        self.samples_path = os.path.join(self.out, "samples.jsonl")
        self.work = args.work
        os.makedirs(self.work, exist_ok=True)
        self.helper = Helper(args.cache)
        self.server = pages.BeaconServer()
        self.counter = 0
        # (browser, wait) pairs that already waited out their whole limit once this run. A browser that never
        # paints (Dia's launch-link and first tab, run 46360356723) waited 30 s per launch, round and tab, so
        # the bench ran past the controller's limit and was stopped with no report. One miss is the measure:
        # later waits of that kind are recorded unmeasured at once.
        self.never_painted: set[tuple[str, str]] = set()

    def paint_wait(self, browser: str, kind: str, tab_id, timeout: float, after: float = 0):
        """The beacon `fcp` for tab_id within timeout s, or None at once when this browser's wait of this kind
        already missed once this run (returns (event or None, skipped))."""
        if (browser, kind) in self.never_painted:
            return None, True
        painted = self.server.wait("fcp", tab_id, after=after, timeout=timeout)
        if not painted:
            self.never_painted.add((browser, kind))
            log(f"{browser}: {kind} never painted within {timeout:.0f} s; its later {kind} waits are skipped this run")
        return painted, False

    def record(self, browser: str, round_no: int, row: str, value, **extra):
        sample = {"browser": browser, "round": round_no, "row": row,
                  "value": None if value is None else round(float(value), 3), "time": round(time.time()), **extra}
        with open(self.samples_path, "a") as handle:
            handle.write(json.dumps(sample) + "\n")
        log(f"{browser} r{round_no} {row} = {sample['value']}" + (f" ({extra.get('note')})" if extra.get("note") else ""))

    def quiet(self) -> float:
        """Waits (at most --quiet-wait s) for the 1-minute load to drop under --max-load."""
        deadline = time.monotonic() + self.args.quiet_wait
        while procs.load_average() > self.args.max_load and time.monotonic() < deadline:
            time.sleep(5)  # bench: waiting for a quiet machine
        return round(procs.load_average(), 2)

    def tab_id(self, prefix: str) -> str:
        self.counter += 1
        return f"{prefix}{self.counter}"

    def profile(self, browser: Browser, label: str) -> str:
        template = os.path.join(self.work, "templates", browser.name)
        run_dir = os.path.join(self.work, "runs", f"{browser.name}-{label}")
        clone(template, run_dir)
        return run_dir

    def make_template(self, browser: Browser):
        template = os.path.join(self.work, "templates", browser.name)
        if os.path.isdir(template) or browser.name == "safari":
            return
        log(f"{browser.name}: template profile (at least {self.args.template_settle:.0f} s, then until "
            f"{TEMPLATE_QUIET_S:.0f} s with no writes, at most {TEMPLATE_MAX_S:.0f} s)")
        os.makedirs(template)

        def settle():
            took, writing = settle_template(template, self.args.template_settle)
            if writing:
                log(f"{browser.name}: template still writing after {took:.0f} s (cap): "
                    + ", ".join(os.path.relpath(path, template) for path in writing[:5]))
            else:
                log(f"{browser.name}: template quiet after {took:.0f} s")
        browser.template(template, settle)

    # -- cold launches

    def launches(self, browser: Browser, round_no: int):
        for index in range(self.args.launches):
            load = self.quiet()
            profile = self.profile(browser, f"launch{round_no}-{index}")
            tab_id = self.tab_id("launch")
            url = self.server.url("idle", tab_id)
            watch = self.helper.wait_window(os.path.join(os.path.realpath(browser.bundle), "Contents/MacOS/"), 30)
            t0 = now_ms()
            try:
                browser.launch(profile, url if browser.can_link or browser.name == "safari" else None)
                line = (watch.communicate(timeout=40)[0] or "").split()
                window = float(line[0]) - t0 if line else None
                self.record(browser.name, round_no, "launch-window", window, load=load,
                            **({} if line else {"note": "no window within 30 s"}))
                if browser.can_link:
                    painted, skipped = self.paint_wait(browser.name, "launch-link", tab_id, 30)
                    note = {} if painted else {"note": SKIPPED_NOTE if skipped else "no paint within 30 s"}
                    self.record(browser.name, round_no, "launch-link", painted["t"] - t0 if painted else None,
                                load=load, **note)
                sleep(3)
            except Exception as error:  # noqa: BLE001 - one failed launch is logged, the run goes on
                self.record(browser.name, round_no, "launch-window", None, note=f"error: {error}"[:300])
            finally:
                if watch.poll() is None:
                    watch.kill()
                browser.quit()
                shutil.rmtree(profile, ignore_errors=True)

    # -- the session: memory, idle, new tab, switch, scroll, video, hidden

    def window(self, browser: Browser, round_no: int, rows: dict, seconds: float, during=None, **extra):
        load = round(procs.load_average(), 2)
        got = browser.instance.window(seconds, during)
        for row, key in rows.items():
            self.record(browser.name, round_no, row, got[key], load=load, kinds=got["kinds"], **extra)
        return got

    def memory(self, browser: Browser, round_no: int, row: str):
        got = browser.instance.memory()
        self.record(browser.name, round_no, row, got["mb"], processes=got["processes"], kinds=got["kinds"],
                    tabs=len(browser.tabs))

    def open_to(self, browser: Browser, count: int):
        while len(browser.tabs) < count:
            tab_id = self.tab_id("t")
            browser.new_tab(self.server.url("idle", tab_id), tab_id)
            sleep(0.3)  # bench: a user's pace between new tabs

    def session(self, browser: Browser, round_no: int):
        a = self.args
        load = self.quiet()
        profile = self.profile(browser, f"session{round_no}")
        first = self.tab_id("s")
        try:
            browser.launch(profile, self.server.url("idle", first) if browser.can_link or browser.name == "safari" else None)
            browser.ready()
            log(f"{browser.name} r{round_no}: session (load {load})")
            if browser.name == "cmux-terminal":
                sleep(a.settle)  # sleep-ok: --settle, the protocol's rest before the home idle window
                self.window(browser, round_no, {"power-home-idle": "mw", "idle-cpu-home": "cpu_pct",
                                                "idle-wakeups-home": "wakeups_per_s"}, a.idle)
            browser.adopt_first(first)
            if browser.tab_kind == "page":
                self.paint_wait(browser.name, "first-tab", first, 30)
            sleep(a.settle)  # sleep-ok: --settle, the protocol's rest before memory-1 and its idle window
            self.memory(browser, round_no, "memory-1")
            self.window(browser, round_no, {"power-idle-visible-1": "mw", "idle-cpu-1": "cpu_pct",
                                            "idle-wakeups-1": "wakeups_per_s"}, a.idle)
            if browser.tab_kind == "page":
                for _ in range(a.newtabs):
                    tab_id = self.tab_id("n")
                    t0 = now_ms()
                    handle = browser.new_tab(self.server.url("idle", tab_id), tab_id)
                    painted, skipped = self.paint_wait(browser.name, "newtab-paint", tab_id, 15, after=t0)
                    self.record(browser.name, round_no, "newtab-paint", painted["t"] - t0 if painted else None,
                                **({} if painted else {"note": SKIPPED_NOTE if skipped else "no paint within 15 s"}))
                    sleep(1)
                    if browser.can_close:
                        browser.close(handle)
                        sleep(1)
                    else:
                        browser.tabs.remove(handle)  # Safari keeps it open: it is one of the 20 below
                        browser.tabs.append(handle)
            self.open_to(browser, 10)
            sleep(10)  # sleep-ok: memory-10 is read 10 s after the tenth tab, the same for every browser
            self.memory(browser, round_no, "memory-10")
            self.open_to(browser, 20)
            sleep(15)  # sleep-ok: memory-20 is read 15 s after the twentieth tab, the same for every browser
            self.memory(browser, round_no, "memory-20")
            sleep(a.settle)  # sleep-ok: --settle, the protocol's rest before the 20-tab idle window
            self.window(browser, round_no, {"power-idle-visible": "mw", "idle-cpu-20": "cpu_pct",
                                            "idle-wakeups-20": "wakeups_per_s"}, a.idle)
            if isinstance(browser, ChromiumBrowser):
                browser.probe_cdp()  # Ardia's CDP has no /json/activate or /json/close
            if browser.can_switch or browser.name == "cmux-terminal":
                latencies = []

                def switch(seconds: float):
                    deadline = time.monotonic() + seconds
                    pool = browser.tabs[:9] if isinstance(browser, CmuxBrowser) else browser.tabs[:16]
                    index = 0
                    while time.monotonic() < deadline:
                        handle = pool[(index * 5 + 1) % len(pool)]
                        index += 1
                        t0 = now_ms()
                        browser.activate(handle)
                        if browser.tab_kind == "page":
                            # cmux's pane also holds the workspace's terminal, so its shortcut
                            # index is not the bench's: any page shown after the command counts.
                            shown = self.server.wait("shown", browser.ids.get(handle)
                                                     if isinstance(browser, ChromiumBrowser) else None,
                                                     after=t0, timeout=1.4)
                            if shown:
                                latencies.append(shown["t"] - t0)
                        left = 1.5 - (now_ms() - t0) / 1000
                        if left > 0:
                            time.sleep(left)  # bench: one switch every 1.5 s

                self.window(browser, round_no, {"power-switch": "mw"}, a.active, during=switch)
                if browser.tab_kind == "page":
                    value = statistics.median(latencies) if latencies else None
                    self.record(browser.name, round_no, "tab-switch", value, switches=len(latencies),
                                **({} if latencies else {"note": "no visibilitychange seen"}))
            if browser.tab_kind == "page":
                for page, row, settle, ready_ev in (("scroll", "power-scroll", 3, "load"),
                                                    ("video", "power-video", 3, "playing")):
                    tab_id = self.tab_id(page[0])
                    handle = browser.new_tab(self.server.url(page, tab_id), tab_id)
                    ok = self.server.wait(ready_ev, tab_id, timeout=40)
                    sleep(settle)
                    self.window(browser, round_no, {row: "mw"}, a.active,
                                **({} if ok else {"note": f"no {ready_ev} beacon"}))
                    if browser.can_close:
                        browser.close(handle)
                    sleep(2)
            browser.hide()
            sleep(10)  # sleep-ok: 10 s hidden before the hidden power window (the OS's hidden-app throttling starts in it)
            self.window(browser, round_no, {"power-idle-hidden": "mw"}, a.idle)
            browser.unhide()
            if browser.can_close:
                while len(browser.tabs) > 1:
                    browser.close(browser.tabs[-1])
                    sleep(0.2)  # bench: a user's pace closing tabs
                sleep(30)  # sleep-ok: memory-closed is read 30 s after the closes, the same for every browser
                self.memory(browser, round_no, "memory-closed")
        except Exception as error:  # noqa: BLE001 - a failed session is logged, the run goes on
            self.record(browser.name, round_no, "session-error", None, note=f"{type(error).__name__}: {error}"[:400])
        finally:
            browser.quit()
            shutil.rmtree(profile, ignore_errors=True)

    def idle_tabs(self, browser: Browser, round_no: int, counts: list[int]):
        """--scenario idle-tabs: idle cost at each tab count, one launch, tabs opened in ascending counts."""
        import bench_memory as bm  # GpuSampler: the same ioreg counters as perf-10x-idle.sh's axes
        a = self.args
        load = self.quiet()
        profile = self.profile(browser, f"tabs{round_no}")
        first = self.tab_id("i")
        try:
            browser.launch(profile, self.server.url("idle", first) if browser.can_link or browser.name == "safari" else None)
            browser.ready()
            log(f"{browser.name} r{round_no}: idle tabs {counts} (load {load})")
            browser.adopt_first(first)
            if browser.tab_kind == "page":
                self.paint_wait(browser.name, "first-tab", first, 30)
            for count in counts:
                self.open_to(browser, count)
                newest = browser.ids.get(browser.tabs[-1], browser.tabs[-1]) if browser.tabs else None
                painted = self.paint_wait(browser.name, "idle-tab", newest, 30)[0] if browser.tab_kind == "page" else True
                sleep(a.settle)
                got = browser.instance.memory()
                note = {} if painted else {"note": f"tab {newest} never painted"}
                self.record(browser.name, round_no, tab_row(count, "memory"), got["mb"], processes=got["processes"],
                            kinds=got["kinds"], tabs=len(browser.tabs), **note)
                gpu = bm.GpuSampler(interval=2.0)
                gpu.start()
                try:
                    window = browser.instance.window(a.idle)
                finally:
                    gpu_got = gpu.finish()
                kinds = window["kinds"]
                extra = {"load": round(procs.load_average(), 2), "tabs": len(browser.tabs), **note}
                self.record(browser.name, round_no, tab_row(count, "cpu"), window["cpu_pct"], kinds=kinds, **extra)
                self.record(browser.name, round_no, tab_row(count, "wakeups"), window["wakeups_per_s"], **extra)
                self.record(browser.name, round_no, tab_row(count, "gpu-cpu"),
                            sum(kinds.get(kind, {}).get("cpu_pct", 0.0) for kind in ("gpu", "webkit-gpu")), **extra)
                self.record(browser.name, round_no, tab_row(count, "gpu-util"), gpu_got.get("device_utilization_pct"),
                            gpu=gpu_got, **extra)
        except Exception as error:  # noqa: BLE001 - a failed session is logged, the run goes on
            self.record(browser.name, round_no, "session-error", None, note=f"{type(error).__name__}: {error}"[:400])
        finally:
            browser.quit()
            shutil.rmtree(profile, ignore_errors=True)

    def machine(self) -> dict:
        def sysctl(name):
            return subprocess.run(["sysctl", "-n", name], capture_output=True, text=True).stdout.strip()
        return {"host": subprocess.run(["scutil", "--get", "ComputerName"], capture_output=True, text=True).stdout.strip()
                or platform.node(), "model": sysctl("hw.model"), "chip": sysctl("machdep.cpu.brand_string"),
                "cores": int(sysctl("hw.ncpu") or 0), "ram_gb": int(sysctl("hw.memsize") or 0) // 2**30,
                "macos": platform.mac_ver()[0], "build": subprocess.run(["sw_vers", "-buildVersion"],
                                                                       capture_output=True, text=True).stdout.strip(),
                "load_start": round(procs.load_average(), 2), "displays": self.helper.displays(),
                "session": subprocess.run(["launchctl", "managername"], capture_output=True,
                                          text=True).stdout.strip()}

    def main(self):
        a = self.args
        apps = dict(item.split("=", 1) for item in a.app)
        apps.setdefault("safari", "/Applications/Safari.app")
        browsers = []
        for name in a.browsers.split(","):
            bundle = apps.get("cmux" if name in CMUX else name)
            if not bundle or not os.path.isdir(bundle):
                log(f"{name}: no bundle (--app {'cmux' if name in CMUX else name}=PATH), skipped")
                continue
            browsers.append(make_browser(name, bundle, self.helper, self.server))
        meta_path = os.path.join(self.out, "meta.json")
        meta = json.load(open(meta_path)) if os.path.exists(meta_path) else {}
        meta.update({"machine": self.machine(), "cmux_ref": a.cmux_ref, "args": vars(a),
                     "browsers": {b.name: b.info() for b in browsers}})
        with open(meta_path, "w") as handle:
            json.dump(meta, handle, indent=1)
        log(f"machine {json.dumps(meta['machine'])}")
        if not can_launch_apps():
            # LaunchServices refuses to start apps for a process outside a logged-in
            # console user's session (RBSRequestErrorDomain Code=5 "Launch failed"):
            # no row can be measured on this host.
            safe_print(f"PERF-BENCH-NO-GUI launchd domain {meta['machine']['session']!r}: `open` cannot start an app "
                       "here (needs a host with a logged-in console user)", flush=True)
            sys.exit(3)
        if not meta["machine"]["displays"].get("count"):
            log("WARNING: no active display: paint, switch and video rows may not be meaningful")
        caffeinate = subprocess.Popen(["caffeinate", "-dimsu"])
        try:
            for browser in browsers:
                try:
                    self.make_template(browser)
                except Exception as error:  # noqa: BLE001
                    log(f"{browser.name}: template failed: {error}")
                    browser.quit()
            order = list(browsers)
            for round_no in range(1, a.rounds + 1):
                order = order[1:] + order[:1] if round_no > 1 else order  # rotate each round
                for browser in order:
                    if a.scenario == "idle-tabs":
                        if browser.name != budget.NAME:
                            self.idle_tabs(browser, round_no, tab_counts(a.tab_counts))
                        continue
                    if browser.name == budget.NAME:
                        budget.session(self, browser, round_no, log, a.budgets)
                        continue
                    self.launches(browser, round_no)
                    self.session(browser, round_no)
        finally:
            caffeinate.terminate()


# ---------------------------------------------------------------- report


def aggregate(samples: list[dict]) -> dict:
    rows: dict[str, dict[str, dict]] = {}
    for sample in samples:
        if sample.get("value") is None or sample["row"] not in ROW_INFO:
            continue
        rows.setdefault(sample["row"], {}).setdefault(sample["browser"], []).append(sample["value"])
    result = {}
    for row, per in rows.items():
        result[row] = {b: {"median": round(statistics.median(v), 3), "min": min(v), "max": max(v), "n": len(v)}
                       for b, v in per.items()}
    return result


def tabs_lines(rows: dict, present: list[str], meta: dict) -> list[str]:
    """The idle-tabs section: one table row per tab count and metric, cmux against the best other and Edge."""
    counts = tab_counts(meta.get("args", {}).get("tab_counts"))
    register_tab_rows(counts)
    wanted = [tab_row(count, metric) for count in counts for metric, _label, _unit in TAB_METRICS]
    if not any(rows.get(row) for row in wanted):
        return []
    others = [b for b in present if b not in CMUX]
    head = ["Tabs, idle"] + [LABELS[b] for b in present] + ["best other", "cmux vs best other"]
    lines = ["## Idle cost as tabs grow", "",
             f"Each count opened in one window, {meta.get('args', {}).get('idle', '?')} s idle after "
             f"{meta.get('args', {}).get('settle', '?')} s settle; the newest tab shown. GPU Device Utilization is "
             "the whole Mac's (ioreg), GPU process CPU is the browser's own GPU process. Lower is better.", "",
             "| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    for row in wanted:
        per = rows.get(row, {})
        if not per:
            continue
        label, unit, _main = ROW_INFO[row]
        cells = [fmt(per.get(b, {}).get("median"), unit) for b in present]
        best = min((per[b]["median"], b) for b in others if b in per) if any(b in per for b in others) else None
        cmux_best = min((per[b]["median"] for b in CMUX if b in per), default=None)
        lines.append("| " + " | ".join([label] + cells + [
            f"{fmt(best[0], unit)} ({LABELS[best[1]]})" if best else "–", ratio(cmux_best, best[0] if best else None)]) + " |")
    return lines + [""]


def fmt(value, unit: str) -> str:
    if value is None:
        return "–"
    if unit == "MB":
        return f"{value:,.0f} MB"
    if unit == "ms":
        return f"{value:,.0f} ms" if value >= 100 else f"{value:.1f} ms"
    if unit == "%":
        return f"{value:.2f}%"
    if unit == "/s":
        return f"{value:.1f}/s"
    return f"{value:,.0f} mW" if value >= 100 else f"{value:.1f} mW"


def ratio(cmux_value, other) -> str:
    if cmux_value is None or other is None:
        return "–"
    if cmux_value <= 0:
        return "∞x less"
    r = other / cmux_value
    return f"{r:.1f}x less" if r >= 1 else f"{1 / r:.1f}x MORE"


TAB_SWITCH_KINDS = {"chromium": "Browser (Chromium)", "webkit": "Browser (WebKit)", "markdown": "Markdown",
                    "chat": "Chat", "terminal": "Terminal", "file": "Code file"}
TAB_SWITCH_BROWSER = "cmux-debug"  # the matrix needs a tagged Debug build (debug.key, debug.tab_switch)


def tab_switch_rows(path: str | None) -> tuple[dict, list[str]]:
    """Rows and BENCH.md lines from tab-switch-matrix.py's report: end-to-end ms (OS input event to
    the Core Animation commit that shows the tab) per kind, tab count and input, in a real window."""
    if not path or not os.path.exists(path):
        return {}, []
    data = json.load(open(path))
    rows, lines = {}, []
    lines += ["## Tab switch in a real window (cmux NEXT, tagged Debug build)", "",
              "**Debug only:** these rows come from a tagged Debug build (the timing hooks exist only in "
              "Debug), not the Release or nightly build in the table above. Compare them only with other "
              "Debug runs.", "",
              "tab-switch-matrix.py: one pane holding N tabs of a kind, warm; end-to-end = OS input event to "
              "the Core Animation commit that shows the tab (p50 / p90 ms); late = switches past their first frame.", "",
              "| Kind | Tabs | Ctrl-Tab | Cmd-Shift-] | Click | late | per hidden tab |", "|---|---|---|---|---|---|---|"]
    for scenario in data.get("scenarios", []):
        kind, count = scenario["kind"], scenario["count"]
        cells, late = [], []
        for input_kind in ("ctrl_tab", "cmd_shift_bracket", "click"):
            table = (scenario.get(input_kind) or {}).get("table") or {}
            # Keyed by the switched-to surface's kind: Markdown and chat tabs are both `page`.
            line = table.get(kind) or table.get("page") or next(
                (v for k, v in table.items() if k != "terminal"), {})
            e2e = line.get("e2e") or line.get("commit") or {}
            if e2e.get("p50") is None:
                cells.append("–")
                continue
            cells.append(f"{e2e['p50']:.1f} / {e2e['p90']:.1f}")
            late.append(f"{line.get('late_switches')}/{line.get('n')}")
            rows.setdefault(f"tab-switch-{kind}-{count}-{input_kind}", {})[TAB_SWITCH_BROWSER] = {
                "median": e2e["p50"], "p90": e2e["p90"], "n": line.get("n")}
        per_tab = scenario.get("per_tab") or {}
        lines.append(f"| {TAB_SWITCH_KINDS.get(kind, kind)} | {count} | " + " | ".join(cells) +
                     f" | {', '.join(late) or '–'} | {per_tab.get('footprint_mb', '–')} MB |")
    lines.append("")
    return rows, lines


def palette_rows(path: str | None) -> tuple[dict, list[str]]:
    """Rows and BENCH.md lines from palette-open-stages.py's report (a182): key-down to the palette's
    committed first frame, per focused surface, for Cmd-Shift-P (Command Palette) and Cmd-P."""
    if not path or not os.path.exists(path):
        return {}, []
    data = json.load(open(path))
    rows, lines = {}, []
    lines += ["## Palette open (cmux NEXT, tagged Debug build)", "",
              "**Debug only**, like the tab switch rows. palette-open-stages.py: key-down (`debug.key`, the key "
              "router's real path) to the Core Animation commit of the palette's first frame, warm, p50 / p90 ms; "
              "the budget is one 60 Hz frame (p90 <= 16 ms).", "",
              "| Focused surface | Cmd-Shift-P | Cmd-P | missed |", "|---|---|---|---|"]
    surfaces = {}
    for name, entry in (data.get("surfaces") or {}).items():
        label, _, key = name.rpartition(" ")
        key_stage = (entry.get("table") or {}).get("key") or {}
        surfaces.setdefault(label, {})[key] = (key_stage, entry.get("missed", 0), len(entry.get("samples") or []))
        if key_stage.get("p50") is not None:
            slug = re.sub(r"[^a-z0-9]+", "-", f"{label} {key}".lower()).strip("-")
            rows.setdefault(f"palette-open-{slug}", {})[TAB_SWITCH_BROWSER] = {
                "median": key_stage["p50"], "p90": key_stage["p90"], "n": len(entry.get("samples") or [])}
    for label, keys in surfaces.items():
        cells, missed = [], []
        for key in ("Cmd-Shift-P", "Cmd-P"):
            stage, miss, n = keys.get(key, ({}, 0, 0))
            cells.append(f"{stage['p50']:.1f} / {stage['p90']:.1f}" if stage.get("p50") is not None else "–")
            if miss + n:
                missed.append(f"{miss}/{miss + n}")
        lines.append(f"| {label} | " + " | ".join(cells) + f" | {', '.join(missed) or '–'} |")
    lines.append("")
    return rows, lines


def pane_drag_rows(path: str | None) -> tuple[dict, list[str]]:
    """Rows and BENCH.md lines from scripts/ci/frame-pacing/pane_drag.py's report (RFD 0022 item 1): tab drags and
    pane-header drags through the real mouse path at 2, 8 and 30 panes of mixed kinds. Report only."""
    if not path or not os.path.exists(path):
        return {}, []
    data = json.load(open(path))
    rows, lines = {}, []
    lines += ["## Pane and tab drag (cmux NEXT, tagged Debug build)", "",
              "**Debug only**, like the tab switch rows; report only (no threshold fails the bench). pane_drag.py: "
              "`debug.mouse` down, one drag event per 120 Hz frame, up. Input to move = the mouse-up's event time "
              "to the first display frame whose pane layout differs (p50 / max ms); lift = first drag event to "
              "the first frame the tab strip changes. Over 8.33 ms = frames whose main-thread work passed one "
              "120 Hz frame, while dragging + after the drop; missed = display intervals over 1.5 refreshes. Blank = "
              "frames from the commit on with a pane showing its late ground, at alpha 0, or not shown yet (the "
              "app's signal); pixel-late = frames after rest whose pane pixels still differ from their final "
              "picture (ScreenCaptureKit rows; noise = the same test at rest before the press). Jumps = a pane "
              "moving again after it rested.", "",
              "| Gesture | Panes | Landed | Input to move | Lift | Over 8.33 ms | Missed | Blank / drop | "
              "Pixel-late / drop (noise) | Jumps |", "|---|---|---|---|---|---|---|---|---|---|"]

    def ms(spread):
        return f"{spread['p50']:.1f} / {spread['max']:.1f}" if spread else "–"

    def both(entry, key):
        a, b = entry.get(f"drag_{key}"), entry.get(f"drop_{key}")
        return "–" if a is None and b is None else f"{a or 0} + {b or 0}"

    for count in data.get("counts") or []:
        panes = (count.get("setup") or {}).get("panes", count.get("asked"))
        if count.get("error"):
            lines.append(f"| – | {panes} | not run: {count['error']} | | | | | | | |")
            continue
        for gesture, label in (("tab", "Tab drag"), ("pane", "Pane header drag")):
            entry = count.get(gesture) or {}
            if not entry.get("drops"):
                first = next((d.get("error") for d in entry.get("each") or [] if d.get("error")), "no drop")
                lines.append(f"| {label} | {panes} | not run: {first} | | | | | | | |")
                continue
            pixel = "–" if entry.get("pixel_late_per_drop") is None else \
                f"{entry['pixel_late_per_drop']:g} ({entry.get('pixel_noise_frames')})"
            blank = "–" if entry.get("blank_frames_per_drop") is None else f"{entry['blank_frames_per_drop']:g}"
            lines.append(f"| {label} | {panes} | {entry['landed']}/{entry['drops']} | {ms(entry.get('drop_ms'))} | "
                         f"{ms(entry.get('lift_ms')) if gesture == 'tab' else 'n/a'} | {both(entry, 'main_over_8_33')} | "
                         f"{both(entry, 'missed')} | {blank} | {pixel} | {entry.get('jumps') if entry.get('jumps') is not None else '–'} |")
            slug = f"pane-drag-{gesture}-{count.get('asked', panes)}"
            if entry.get("drop_ms"):
                rows.setdefault(f"{slug}-input-to-move", {})[TAB_SWITCH_BROWSER] = {
                    "median": entry["drop_ms"]["p50"], "max": entry["drop_ms"]["max"], "n": entry["drop_ms"]["n"]}
            for key in ("blank_frames_per_drop", "pixel_late_per_drop", "jumps"):
                if entry.get(key) is not None:
                    rows.setdefault(f"{slug}-{key.replace('_', '-')}", {})[TAB_SWITCH_BROWSER] = {"median": entry[key]}
    theirs = data.get("theirs") or {}
    lines += ["", f"Claude Code desktop (the RFD's \"theirs\" column): "
              f"{'measured' if theirs.get('ran') else 'not run. ' + str(theirs.get('reason') or '')}", ""]
    return rows, lines


def transcript_fling_rows(path: str | None) -> tuple[dict, list[str]]:
    """Rows and BENCH.md lines from webviews/bench/transcript-fling.bench.ts's TRANSCRIPT_FLING_OUT (RFD 0121 item 2,
    the native transcript's "before"): one JSON line per arm. Report only."""
    if not path or not os.path.exists(path):
        return {}, []
    arms = [json.loads(line) for line in open(path) if line.strip()]
    rows, lines = {}, []
    lines += ["## Transcript fling (headless Chromium on this Mac)", "",
              "Report only. webviews/bench/transcript-fling.bench.ts: transcript = the shipped React transcript "
              "(test/browser/transcript-fling.html) flung bottom to top by its debug fling; web = plain DOM rows; "
              "bare = one text block (the floor). Frame interval p50 / p95 / max ms; late = intervals over 8.33 ms "
              "(one 120 Hz frame); blank = frames with no row under the viewport. Headless Chromium's frame clock "
              "is not the display's: compare arms within one run.", "",
              "| Arm | Rows | Frames | Interval p50 / p95 / max | Late (> 8.33 ms) | Blank |",
              "|---|---|---|---|---|---|"]
    for arm in arms:
        lines.append(f"| {arm['arm']} | {arm['rows']} | {arm['frames']} | {arm['frame_p50_ms']:g} / "
                     f"{arm['frame_p95_ms']:g} / {arm['frame_max_ms']:g} | {arm['late_frames']} | "
                     f"{arm['blank_frames']} |")
        slug = f"transcript-fling-{arm['arm']}-{arm['rows']}"
        rows.setdefault(f"{slug}-frame-p95", {})["headless-chromium"] = {"median": arm["frame_p95_ms"]}
        rows.setdefault(f"{slug}-late-frames", {})["headless-chromium"] = {"median": arm["late_frames"]}
    if not arms:
        lines.append("| – | | not run: no arm reported | | | |")
    return rows, lines + [""]


def report(out: str, md_path: str | None, json_path: str | None, tabswitch: str | None = None,
           palette: str | None = None, budgets: str | None = None,
           panedrag: str | None = None, transcriptfling: str | None = None):
    path = os.path.join(out, "samples.jsonl")
    samples = [json.loads(line) for line in open(path) if line.strip()] if os.path.exists(path) else []
    meta = json.load(open(os.path.join(out, "meta.json")))
    register_tab_rows(tab_counts(meta.get("args", {}).get("tab_counts")))  # a run's own --tab-counts
    rows = aggregate(samples)
    switch_rows, switch_lines = tab_switch_rows(tabswitch)
    rows.update(switch_rows)
    palette_found, palette_lines = palette_rows(palette)
    rows.update(palette_found)
    try:  # report only: a broken pane-drag file never turns the bench red
        drag_found, drag_lines = pane_drag_rows(panedrag)
    except (OSError, ValueError, KeyError, TypeError) as error:
        drag_found, drag_lines = {}, ["## Pane and tab drag (cmux NEXT, tagged Debug build)", "",
                                      f"Not read: {error!r}", ""]
    rows.update(drag_found)
    try:  # report only, as pane drag
        fling_found, fling_lines = transcript_fling_rows(transcriptfling)
    except (OSError, ValueError, KeyError, TypeError) as error:
        fling_found, fling_lines = {}, ["## Transcript fling (headless Chromium on this Mac)", "",
                                        f"Not read: {error!r}", ""]
    rows.update(fling_found)
    errors = [s for s in samples if s["row"] == "session-error" or (s.get("value") is None and s.get("note"))]
    budget_errors = sum(1 for sample in samples if sample["browser"] == budget.NAME and sample["row"] == "session-error")
    # The run's budgets file decides, so samples are judged against the scenario that collected them.
    budgets = budgets or meta.get("args", {}).get("budgets") or budget.DEFAULT_BUDGETS
    budget_result, budget_lines = budget.evaluate(rows, budget.NAME in meta.get("browsers", {}), budgets,
                                                  int(meta.get("args", {}).get("rounds") or 0), budget_errors)
    result = {"date": time.strftime("%Y-%m-%d"), "machine": meta["machine"], "cmux_ref": meta.get("cmux_ref"),
              "browsers": meta["browsers"], "rows": rows, "published": PUBLISHED,
              "errors": [{k: s.get(k) for k in ("browser", "round", "row", "note")} for s in errors],
              "budgets": budget_result, "method": "scripts/perf-bench/README.md", "samples": samples}
    if json_path:
        with open(json_path, "w") as handle:
            json.dump(result, handle, indent=1)
    m = meta["machine"]
    present = [b for b in ["cmux-chromium", "cmux-webkit", "cmux-terminal", "chrome", "edge", "helium", "ardia", "dia", "safari"]
               if any(b in per for per in rows.values())]
    others = [b for b in present if b not in CMUX]
    lines = [f"# xbench, {result['date']}: cmux NEXT against Chrome, Helium, Ardia, Dia, Safari", "",
             f"{m['chip']} ({m['model']}), {m['cores']} cores, {m['ram_gb']} GB, macOS {m['macos']} ({m['build']}), "
             f"host {m['host']}, cmux ref `{(result['cmux_ref'] or '?')[:12]}`. Medians over runs (n per cell in "
             "results.json, min-max there too). Lower is better.", ""]
    versions = ", ".join(f"{meta['browsers'][b]['name']} {meta['browsers'][b]['version']}" for b in present
                         + ([budget.NAME] if budget_result["measured"] and budget.NAME in meta["browsers"] else []))
    lines += [f"Versions: {versions}.", ""]
    if present:  # a budget-only run has no comparison table
        head = ["Metric"] + [LABELS[b] for b in present] + ["best other", "cmux vs best other", "Ardia (published, M5 Pro)",
                                                       "Helium (published)"]
        lines += ["| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
        for row, label, unit, main in ROWS:
            per = rows.get(row, {})
            if not per:
                continue
            cells = [fmt(per.get(b, {}).get("median"), unit) for b in present]
            best = min((per[b]["median"], b) for b in others if b in per) if any(b in per for b in others) else None
            cmux_best = min((per[b]["median"] for b in CMUX if b in per), default=None)
            lines.append("| " + " | ".join([label + ("" if main else " *")] + cells + [
                f"{fmt(best[0], unit)} ({LABELS[best[1]]})" if best else "–",
                ratio(cmux_best, best[0] if best else None),
                fmt(PUBLISHED["ardia"].get(row), unit), fmt(PUBLISHED["helium"].get(row), unit)]) + " |")
        lines += ["", "\\* not in Ardia's tweet. \"cmux vs best other\" uses the best cmux variant of the row. "
                  "Power is CPU energy (ri_energy_nj) over every process of the browser; GPU and display are not in it. "
                  "The 10x goal: every cmux cell at a tenth of the best other.", ""]
    lines += tabs_lines(rows, present, meta)
    lines += budget_lines
    lines += switch_lines
    lines += palette_lines
    lines += drag_lines
    lines += fling_lines
    if errors:
        lines += ["## Rows that could not be measured", ""]
        seen = set()
        for e in result["errors"]:
            key = (e["browser"], e["row"], (e.get("note") or "")[:80])
            if key not in seen:
                seen.add(key)
                lines.append(f"- {e['browser']} {e['row']}: {e.get('note')}")
        lines.append("")
    text = "\n".join(lines)
    if md_path:
        with open(md_path, "w") as handle:
            handle.write(text)
    print(text)
    return result


# ---------------------------------------------------------------- gate

FLOORS = {"ms": 5.0, "MB": 15.0, "mW": 2.0, "%": 0.1, "/s": 2.0}


def gate(results_path: str, baseline_path: str, tolerance: float) -> int:
    """Fail on regressions *or incomplete coverage*.

    A missing current cell used to be skipped, which made a timed-out or
    unsupported bench look like a clean pass. The baseline is the explicit
    expected row/browser matrix; callers can put a ``row|browser`` key in an
    ``unsupported`` list when a surface is intentionally unavailable.
    """
    with open(results_path) as handle:
        result_doc = json.load(handle)
    with open(baseline_path) as handle:
        baseline_doc = json.load(handle)
    results = result_doc.get("rows", {})
    baseline = baseline_doc.get("rows", {})
    def unsupported_entries(document):
        entries = {}
        for item in document.get("unsupported") or []:
            if isinstance(item, str):
                entries[item] = "explicitly allowlisted"
            elif isinstance(item, dict) and item.get("key"):
                entries[item["key"]] = item.get("reason") or "explicitly allowlisted"
        return entries

    allowlisted = unsupported_entries(baseline_doc)
    allowlisted.update(unsupported_entries(result_doc))
    failed = 0
    incomplete = []
    expected = measured = unsupported = 0
    if not baseline:
        incomplete.append("baseline has no rows")
    for row, per in baseline.items():
        if row not in ROW_INFO and not row.startswith(("tab-switch-", "palette-open-")):
            continue
        if row in budget.ROW_INFO:
            continue  # budgets.json gates these (advisory or enforced), not the baseline's 15 %
        unit = ROW_INFO[row][1] if row in ROW_INFO else "ms"
        for browser in (*CMUX, TAB_SWITCH_BROWSER):
            # The checked-in baseline is the manifest for each row. Resource
            # budget and Debug-only surfaces have separate reports and are not
            # present in the cross-browser baseline.
            if browser not in per:
                continue
            expected += 1
            base = per.get(browser, {}).get("median")
            now = results.get(row, {}).get(browser, {}).get("median")
            key = f"{row}|{browser}"
            if key in allowlisted:
                unsupported += 1
                print(f"PERF-BENCH-GATE UNSUPPORTED {key}: {allowlisted[key]}")
                continue
            if base is None:
                incomplete.append(f"{key}: missing baseline median")
                continue
            if now is None:
                incomplete.append(f"{key}: missing current median")
                continue
            measured += 1
            limit = base + max(base * tolerance, FLOORS[unit])
            verdict = "REGRESSED" if now > limit else "ok"
            failed += verdict != "ok"
            print(f"PERF-BENCH-GATE {verdict} {browser} {row} now={now} baseline={base} limit={round(limit, 3)} {unit}")
    # Rows newly emitted by a bench are not expected until a baseline records
    # them. This keeps an older sparse baseline usable while still failing
    # closed when one of its recorded cells disappears from the current run.
    for reason in incomplete:
        print(f"PERF-BENCH-GATE INCOMPLETE {reason}")
    verdict = "FAIL" if failed or incomplete else "PASS"
    print(f"PERF-BENCH-GATE {verdict} regressions={failed} incomplete={len(incomplete)} "
          f"expected={expected} measured={measured} unsupported={unsupported}")
    return 1 if failed or incomplete else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("run")
    run.add_argument("--out", required=True)
    run.add_argument("--app", action="append", default=[], metavar="NAME=BUNDLE")
    run.add_argument("--browsers", default=DEFAULT_BROWSERS)
    run.add_argument("--rounds", type=int, default=3)
    run.add_argument("--scenario", choices=("full", "idle-tabs"), default="full",
                     help="idle-tabs: only the idle cost at each --tab-counts count (perf-bench.sh suite=tabs)")
    run.add_argument("--tab-counts", default=TAB_COUNTS_DEFAULT, help="idle-tabs: the tab counts, ascending")
    run.add_argument("--launches", type=int, default=2, help="cold launches per browser per round")
    run.add_argument("--newtabs", type=int, default=5)
    run.add_argument("--idle", type=float, default=60)
    run.add_argument("--active", type=float, default=30)
    run.add_argument("--settle", type=float, default=30)
    run.add_argument("--template-settle", type=float, default=TEMPLATE_MIN_S,
                     help="template minimum, past Chromium's 60 s component-updater check (settle_template)")
    run.add_argument("--max-load", type=float, default=4)
    run.add_argument("--quiet-wait", type=float, default=120)
    run.add_argument("--cmux-ref", default="")
    run.add_argument("--work", default="/private/tmp/xbench")
    run.add_argument("--cache", default=os.path.expanduser("~/Library/Caches/cmux-perf-bench"))
    run.add_argument("--budgets", default=budget.DEFAULT_BUDGETS, type=os.path.abspath,
                     help="cmux-budget's scenario and budgets (kept in meta.json for report)")
    rep = sub.add_parser("report")
    rep.add_argument("--out", required=True)
    rep.add_argument("--md")
    rep.add_argument("--json")
    rep.add_argument("--tabswitch", help="tab-switch-matrix.py's --json report")
    rep.add_argument("--palette", help="palette-open-stages.py's --json report")
    rep.add_argument("--panedrag", help="scripts/ci/frame-pacing/pane_drag.py's --json report")
    rep.add_argument("--transcriptfling", help="webviews/bench/transcript-fling.bench.ts's TRANSCRIPT_FLING_OUT")
    rep.add_argument("--budgets", help="budgets.json (default: the one the run used); an enforced budget "
                     "the cmux-budget session broke exits 1")
    gat = sub.add_parser("gate")
    gat.add_argument("--results", required=True)
    gat.add_argument("--baseline", required=True)
    gat.add_argument("--tolerance", type=float, default=0.15)
    args = parser.parse_args()
    if args.command == "run":
        signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
        random.seed(0)
        Run(args).main()
    elif args.command == "report":
        result = report(args.out, args.md, args.json, args.tabswitch, args.palette, args.budgets, args.panedrag,
                        args.transcriptfling)
        sys.exit(1 if result["budgets"]["failed"] else 0)
    else:
        sys.exit(gate(args.results, args.baseline, args.tolerance))


if __name__ == "__main__":
    main()
