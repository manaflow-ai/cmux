#!/usr/bin/env python3
"""scripts/ci/fresh_home_launch_smoke.py, the nightly-next fresh-home launch gate, against stub apps.

A stub that aborts at launch fails it, a healthy stub (it serves snapshot.get with Home selected
in a visible window and streams the launch marks) passes it, a stub that stays up but never shows
Home fails it, and every run leaves no process and no private root behind. The healthy stub also
checks what the gate promises the app: an empty HOME, no runner variables, and its defaults set
aside and put back.

The second arm (--arms empty,seeded) launches the stub again from the home seed_cookie_sync_home makes. A stub
that reads the seeded cookie store as the app's cookie sync does (and saves its baseline) passes it, one that
aborts only in that home fails the run as a crash of that arm, and one that never reads the store leaves the
arm "not-run" and the first arm's verdict standing.

Time: a run here asks for no up-time (--seconds 0, --seeded-seconds 0), so its watch ends at Home; only a test that
reads the up-time, or that cuts a run that is up, asks for some. A stub that is up does all the work of a launch
(its helpers, its reports, the cookie sync, its marks) before it opens its socket, so Home is its last event; a
report that a stub writes while it quits, or after it, is part of the stop and not of the up-time. What a run needs
after Home is waited for as an event (a file that is there), not as seconds of up-time. The waits that stay: of the
tool itself (a launch with no Home ends only at --startup-timeout, a seeded launch with no cookie sync at the scan
wait, a report that names no process at NO_PROCESS_REREAD_SECONDS, a daemon that is not connected is read again);
the stub's stand-ins for what macOS does late (a report's body after its head, a process that dies a moment after
its start); and a few fixed sleeps of single tests that give another process its start, as they were.
"""
from __future__ import annotations

import argparse
import contextlib
from datetime import datetime, timezone
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
import urllib.parse

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "fresh_home_launch_smoke.py"
# The crash report that macOS 27 wrote for the seeded launch of commit 2616865988e1 on a fleet host (controller step
# 5490aa2042ea, 2026-11-11): the crash of nightly 4294166855401. Only the fields a reader needs; the host's and the
# account's identifiers are left out. Its process is pid 79502, a child of the validator (pid 78738).
REAL_REPORT = ROOT / "tests" / "fixtures" / "launch-smoke" / "cmux-dev-cookie-sync-crash.ips"
spec = importlib.util.spec_from_file_location("fresh_home_launch_smoke", SCRIPT)
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)

BUNDLE = "com.example.fresh-smoke-stub"

# The stub app: MODE (crash | healthy | no-home | new-tab | first-run | first-run-unmarked | first-chat | sync-crash | no-sync |
# seeded-no-home | empty-sync | own-report | quit-report | helper-report | first-report | other-report |
# home-report | blank-report | blank-crash | torn-report) comes from the bundle's Resources/mode file. sync-crash,
# no-sync, empty-sync (the sync saves a baseline of no site) and seeded-no-home are healthy in an empty home. own-report: healthy, and in the seeded home a crash report that names
# this process appears while it is up. quit-report: healthy, and the empty home's process "crashes while it quits":
# a crash report that names it appears once the seeded home's launch is up, as ReportCrash writes one seconds later.
# helper-report: the same, but the report is of the empty home's HELPER, which died when its app went away: its
# parent is pid 1 by then and its path is in the app copy, so only the time it died says whose it is.
# first-report, other-report, home-report, blank-report: healthy, and while the EMPTY home's launch is up a crash
# report appears that names this process, a process of another build's app copy (as another tagged build that
# crashes on the same host does), a detached process whose program is in this run's HOME (a daemon that the app
# put there), or no process at all (blank-report: in each home's launch). blank-crash: a report of no process, then
# the app aborts. torn-report: healthy, and when it is stopped a report of this process is there with its head
# only, as one that is read while macOS writes it; its body comes a second later.
# MODE@DAEMON: what the app's snapshot says of its daemon (topology.daemon_state, daemon_failure). The smoke's
# reads while it waits for Home have the request id 1, its read when the watch ends 2, its read again 3. No
# DAEMON: connected in each read. none: the snapshot has no such field (a build from before it). down: not
# connected from the read 2 on. seeded-down: the same, in the seeded home only. reconnects: "disconnected" in
# the read 2 alone. failed: the state "failed" with a failure text from the read 2 on. The stub starts a daemon
# of its own as the real app does (its program in the bundle, cmux-tui's arguments, the session of
# Resources/session); a DAEMON that ends in "other" (other, down-other) starts none, as an app that got the daemon
# of another launch of its session.
STUB = r'''#!PYTHON
import json, os, signal, socket, subprocess, sys, time
here = os.path.dirname(os.path.abspath(__file__))
mode, _, daemon = open(os.path.join(here, "..", "Resources", "mode")).read().strip().partition("@")
home = os.environ["HOME"]
report = {"home_entries": sorted(os.listdir(home)), "cffixed": os.environ.get("CFFIXED_USER_HOME"),
          "leaked": sorted(k for k in os.environ if k in ("GH_TOKEN", "FRESH_SMOKE_SECRET", "RUNNER_TEMP"))}
open(os.path.join(home, "stub-report.json"), "w").write(json.dumps(report))
# A detached helper, as the real app's daemons are: cleanup must stop it by the run's root.
helper = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(600)", os.path.abspath(__file__)],
                          start_new_session=True)
open(os.path.join(home, "helper.pid"), "w").write(str(helper.pid))
resources = os.path.join(os.path.dirname(here), "Resources")
if daemon.endswith("other"):
    daemon = daemon[:-len("other")].rstrip("-")
else:
    subprocess.Popen([os.path.join(resources, "bin", "cmux-tui"), "-c", "import time; time.sleep(600)", "--headless",
                      "--session", open(os.path.join(resources, "session")).read(), "--socket", "s"],
                     start_new_session=True)
# A terminal host, as the real app's are: detached, its command line never names the root, its cwd is /. Only its
# record under HOME names it, so cleanup must stop it by that record's host_pid.
host = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(600)", "__terminal-host"], cwd="/",
                        start_new_session=True)
records = os.path.join(home, "Library", "Application Support", "cmux-next", "tags", "stub", "tui", "terminal-hosts-0")
os.makedirs(records, exist_ok=True)
open(os.path.join(records, "abc.json"), "w").write(json.dumps({"terminal_id": "abc", "host_pid": host.pid}))
# The daemon's request log, as the real daemon keeps it: in its session's folder under this launch's HOME. The
# lines are the test's (Resources/request_log: {"empty" | "seeded": {file name: [line, ...]}}), for this home.
wanted = os.path.join(resources, "request_log")
if os.path.exists(wanted):
    arm = "seeded" if os.path.basename(os.path.dirname(home)) == "seeded" else "empty"
    session = os.path.join(os.path.dirname(records), "cmux-app-stub-0123456789abcdef")
    os.makedirs(session, exist_ok=True)
    for name, lines in json.load(open(wanted)).get(arm, {}).items():
        open(os.path.join(session, name), "w").write("".join(line + "\n" for line in lines))
# Outside the run's root, so the test can read it after cleanup removed the root.
pid_path = os.path.join(here, "..", "Resources", "host_pid_path")
if os.path.exists(pid_path):
    open(open(pid_path).read().strip(), "w").write(str(host.pid))
if mode == "crash":
    time.sleep(0.5)
    os.abort()
# The seeded home (the smoke's second arm): an import store that names sources whose cookies are kept in sync.
import glob
seeded = glob.glob(os.path.join(home, "Library", "Application Support", "*", "BrowserImport", "sources.json"))
if seeded and mode == "sync-crash":  # as build 4294166855401: dead in its cookie sync, only with such a home
    time.sleep(0.5)
    os.abort()
if seeded and mode != "no-sync":
    # As the app's cookie sync: with the setting on, each such source's store is opened and read, then the
    # baseline of what it holds is saved.
    import sqlite3, urllib.parse
    wanted = json.load(open(os.path.join(home, ".config", "cmux", "cmux-next.json")))["browser"]["import"]
    for record in json.load(open(seeded[0])) if wanted["enabled"] and wanted["cookieSync"] else []:
        database = urllib.parse.unquote(urllib.parse.urlparse(record["syncedCookieFile"]).path)
        conn = sqlite3.connect("file:" + urllib.parse.quote(database) + "?mode=ro", uri=True)
        hosts = {host: str(rows) for host, rows in conn.execute(
            "SELECT host_key, count(*) FROM cookies WHERE length(encrypted_value) > 0 GROUP BY host_key")}
        conn.close()
        state = os.path.join(os.path.dirname(seeded[0]), "cookie-sync")
        os.makedirs(state, exist_ok=True)
        saved = {"version": 1, "source": record["browser"] + "/" + record["profileDirectory"],
                 "hosts": {} if mode == "empty-sync" else hosts}
        open(os.path.join(state, "seed-0123456789abcdef.fingerprint"), "w").write(json.dumps(saved))
if mode in ("sync-crash", "no-sync", "empty-sync"):
    mode = "healthy"
if mode == "seeded-no-home":
    mode = "no-home" if seeded else "healthy"
if mode in ("own-report", "quit-report", "helper-report", "first-report", "other-report", "home-report",
            "blank-report", "blank-crash", "torn-report", "again-report", "other-hidden-report", "late-report",
            "late-seeded-report"):
    folder = open(os.path.join(here, "..", "Resources", "diagnostics_path")).read().strip()
    os.makedirs(folder, exist_ok=True)
    name = os.path.join(folder, "stub-2026-11-11-000000.ips")
    kind = mode
    def stamp(when):
        return time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(when)) + ".%04d +0000" % int(when % 1 * 10000)
    def ips(pid, parent, died=None, path=os.path.abspath(__file__), born=None):
        # As an .ips: a header line, then the report's JSON with the crashed process's pid, parent and path, and
        # (DIED given) the time it died and (BORN given) the time it was started, as macOS writes them.
        body = {"pid": pid, "parentPid": parent, "procPath": path, "procName": "stub"}
        if born is not None:
            body["procLaunch"] = stamp(born)
        if died is not None:
            body["captureTime"] = stamp(died)
        return json.dumps({"app_name": "stub", "bug_type": "309"}) + "\n" + json.dumps(body, indent=2) + "\n"
    if mode == "own-report" and seeded:
        open(name, "w").write(ips(os.getpid(), os.getppid(), time.time()))
    if mode == "first-report" and not seeded:
        open(name, "w").write(ips(os.getpid(), os.getppid(), time.time()))
    if mode == "other-report" and not seeded:
        # Another tagged build's launch on this host: its own pid, its own copy of the app.
        open(name, "w").write(ips(4190001, 1, time.time(),
                                  "/private/tmp/cmux-fresh-other00/app/Stub capfeedface00.app/Contents/MacOS/stub"))
    if mode == "home-report" and not seeded:
        # Not this process and not a child of it by the time it died, and not in the app copy: in the run's HOME.
        open(name, "w").write(ips(4190002, 1, time.time(), os.path.join(home, ".cmux", "bin", "stub-daemon")))
    # As macOS writes the path of a program under /tmp: the folders above the app copy are one `*`.
    hidden = "/tmp/*/%s/Contents/MacOS/stub"
    if mode == "again-report" and not seeded:
        # The app started itself again, not as its child (its parent is launchd), and that process crashed.
        open(name, "w").write(ips(4190003, 1, time.time(), hidden % os.path.basename(os.path.dirname(os.path.dirname(here))),
                                  born=time.time()))
    if mode == "other-hidden-report" and not seeded:
        # Another tagged build's launch from /tmp on this host, in these seconds: another name of the app copy.
        open(name, "w").write(ips(4190004, 1, time.time(), hidden % "Stub capfeedface00.app", born=time.time()))
    if mode == "late-report" or (mode == "late-seeded-report" and seeded):
        # The app crashes; macOS writes its report only after the verdict looked for it (the test's caller makes
        # a file then, named by this launch's pid), and its header line some seconds before the rest.
        writer = ("import os, time\n"
                  "deadline = time.time() + 60\n"
                  "while time.time() < deadline and not os.path.exists(os.environ['STUB_WAIT_FOR']):\n"
                  "    time.sleep(0.05)\n"
                  "whole = os.environ['STUB_REPORT_TEXT']\n"
                  "open(os.environ['STUB_REPORT'], 'w').write(whole.partition('\\n')[0] + '\\n')\n"
                  "time.sleep(2.5)\n"
                  "open(os.environ['STUB_REPORT'], 'w').write(whole)\n")
        subprocess.Popen([sys.executable, "-c", writer], cwd="/", start_new_session=True, env={
            "STUB_WAIT_FOR": os.path.join(os.path.dirname(folder), "verdict-looked-%d" % os.getpid()),
            "STUB_REPORT": name, "STUB_REPORT_TEXT": ips(os.getpid(), os.getppid(), time.time())})
        time.sleep(0.5)
        os.abort()
    if mode in ("blank-report", "blank-crash"):
        open(name, "w").write(json.dumps({"app_name": "stub", "bug_type": "309"}) + "\n")
    if mode == "blank-crash":
        time.sleep(0.5)
        os.abort()
    if mode == "torn-report":
        def torn_then_whole(*_):
            whole = ips(os.getpid(), os.getppid(), time.time())
            open(name, "w").write(whole.partition("\n")[0] + "\n")
            subprocess.Popen([sys.executable, "-c", "import os, time\ntime.sleep(1)\n"
                              "open(os.environ['STUB_REPORT'], 'w').write(os.environ['STUB_REPORT_TEXT'])\n"],
                             cwd="/", start_new_session=True, env={"STUB_REPORT": name, "STUB_REPORT_TEXT": whole})
            os._exit(0)
        signal.signal(signal.SIGTERM, torn_then_whole)
    if mode in ("quit-report", "helper-report") and not seeded:
        # Detached, its command line never names the root: it outlives this launch as ReportCrash does.
        writer = ("import os, time\n"
                  "deadline = time.time() + 20\n"
                  "while time.time() < deadline and not os.path.exists(os.environ['STUB_WAIT_FOR']):\n"
                  "    time.sleep(0.05)\n"
                  "open(os.environ['STUB_REPORT'] + '.part', 'w').write(os.environ['STUB_REPORT_TEXT'])\n"
                  "os.replace(os.environ['STUB_REPORT'] + '.part', os.environ['STUB_REPORT'])\n")
        def quit_then_report(*_):
            # quit-report: this process, and the report says no time. helper-report: this launch's helper (an
            # orphan once this process is gone), with the time it died, which is now.
            text = ips(helper.pid, 1, time.time()) if kind == "helper-report" else ips(os.getpid(), os.getppid())
            subprocess.Popen([sys.executable, "-c", writer], cwd="/", start_new_session=True, env={
                "STUB_WAIT_FOR": os.path.join(os.path.dirname(home), "seeded", "h", "stub-report.json"),
                "STUB_REPORT": name, "STUB_REPORT_TEXT": text})
            os._exit(0)
        signal.signal(signal.SIGTERM, quit_then_report)
    if mode in ("quit-report", "helper-report") and seeded:
        # The first launch's report lands while this launch is up: Home (below) comes only after the report. The wait
        # is shorter than the tool's wait for Home, so a report that never comes shows in the test as that report.
        deadline = time.time() + 8
        while time.time() < deadline and not os.path.exists(name):
            time.sleep(0.05)
    mode = "healthy"
marks = int(os.environ["CMUX_NEXT_LAUNCH_MARKS_FD"])
os.write(marks, b"main_start 10.0\n")
if mode in ("healthy", "new-tab", "first-run", "first-run-unmarked", "first-chat"):
    os.write(marks, b"first_window_frame_committed 120.5\n")
# first-run: a fresh NEXT Nightly since #33215. The Bring your history page covers Home, which parks Home's pane
# (no selected tab), and the app marks that it opened the page. first-run-unmarked: the same topology, no mark.
if mode == "first-run":
    os.write(marks, b"first_run.history_import_shown 300.0\n")
# new-tab: what a fresh launch of feat shows (2026-11-04): its first frame, a New Tab tab selected, Home not.
page = {"healthy": "home-dock", "new-tab": "new-tab", "first-run": "home-dock", "first-run-unmarked": "home-dock"}.get(mode, "terminal")
selected = None if mode.startswith("first-run") else "tab_1"
topology = {"windows": [{"id": "win_1", "visible": True, "workspace": "ws_1"}],
            "workspaces": [{"id": "ws_1", "name": "Home", "screens": [{"panes": [
                {"id": "pane_1", "selected_tab": selected, "tabs": [{"id": "tab_1", "kind": "page", "page": page}]}]}]}]}
# first-chat: a fresh NEXT Nightly since #48416. The app opens the first agent chat in its own workspace on the
# window's stage, so Home's tab is not selected and no first-run mark is written.
if mode == "first-chat":
    topology["windows"][0]["workspace"] = "ws_2"
    topology["workspaces"].append({"id": "ws_2", "name": "Chat", "screens": [{"panes": [
        {"id": "pane_2", "selected_tab": "tab_2", "tabs": [{"id": "tab_2", "kind": "agent", "page": None}]}]}]})
def daemon_facts(read):
    kind = ("down" if seeded else "") if daemon == "seeded-down" else daemon
    if kind == "none":
        return {}
    if read >= 2 and kind == "failed":
        return {"daemon_state": "failed", "daemon_failure": "cmux-tui did not start"}
    if (read >= 2 and kind == "down") or (read == 2 and kind == "reconnects"):
        return {"daemon_state": "disconnected", "daemon_failure": None}
    return {"daemon_state": "connected", "daemon_failure": None}
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(os.environ["CMUX_NEXT_SOCKET_PATH"])
server.listen(8)
while True:
    conn, _ = server.accept()
    data = b""
    while b"\n" not in data:
        chunk = conn.recv(65536)
        if not chunk:
            break
        data += chunk
    if data:
        request = json.loads(data.split(b"\n", 1)[0])
        said = {**topology, **daemon_facts(request["id"])}
        conn.sendall((json.dumps({"id": request["id"], "ok": True, "result": {"topology": said}}) + "\n").encode())
    conn.close()
'''

# The app's bundled status command, run from the same fresh home as the app.
COMPUTER_USE_CLI = r'''#!PYTHON
import json, os, sys
from pathlib import Path
home = Path(os.environ["HOME"])
assert Path.cwd().samefile(home) and os.environ["CFFIXED_USER_HOME"] == str(home)
assert "GH_TOKEN" not in os.environ and "FRESH_SMOKE_SECRET" not in os.environ
assert sys.argv[1:] == ["computer-use", "status", "--json"]
arm = "seeded" if home.parent.name == "seeded" else "empty"
fixtures = Path(__file__).resolve().parents[1] / "computer_use.json"
replies = json.loads(fixtures.read_text()) if fixtures.exists() else {}
status, body = replies.get(arm, [0, {"mode": "fullAccess"}])
print(json.dumps(body), file=sys.stderr if status else sys.stdout)
sys.exit(status)
'''

# A `defaults` stand-in: export writes the domain's file, delete removes it, import restores it.
DEFAULTS = r'''#!PYTHON
import os, plistlib, shutil, sys
store = os.environ["FAKE_DEFAULTS_DIR"]
verb, domain = sys.argv[1], sys.argv[2]
path = os.path.join(store, domain + ".plist")
with open(os.path.join(store, "calls.log"), "a") as log:
    log.write(" ".join(sys.argv[1:3]) + "\n")
if os.environ.get("FAKE_DEFAULTS_FAIL") == verb:
    sys.exit(1)
if verb == "export":  # as macOS does: a missing domain exports as an empty dictionary
    if os.path.exists(path):
        plistlib.dump({"stored": open(path, "rb").read()}, open(sys.argv[3], "wb"))
    else:
        plistlib.dump({}, open(sys.argv[3], "wb"))
elif verb == "delete" or verb == "read":
    if not os.path.exists(path):
        sys.exit(1)
    if verb == "delete":
        os.remove(path)
elif verb == "import":
    data = plistlib.load(open(sys.argv[3], "rb"))
    if data:
        open(path, "wb").write(data["stored"])
'''


def until(condition, seconds: float = 10) -> bool:
    """Until condition() holds (a stopped process gone, say), SECONDS at most: whether it held."""
    deadline = time.monotonic() + seconds
    while not condition():
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.02)
    return True


def write_executable(path: Path, text: str) -> None:
    path.write_text(text.replace("PYTHON", sys.executable, 1))
    path.chmod(0o755)


def make_app(parent: Path, mode: str) -> Path:
    app = parent / f"Stub {mode}.app"
    (app / "Contents" / "MacOS").mkdir(parents=True)
    (app / "Contents" / "Resources").mkdir()
    with open(app / "Contents" / "Info.plist", "wb") as handle:
        plistlib.dump({"CFBundleIdentifier": BUNDLE, "CFBundleExecutable": "stub"}, handle)
    (app / "Contents" / "Resources" / "mode").write_text(mode)
    # The stub's daemon: a program file in the bundle (Python by another name) and a session of this test alone.
    (app / "Contents" / "Resources" / "bin").mkdir()
    write_executable(app / "Contents" / "Resources" / "bin" / "cmux", COMPUTER_USE_CLI)
    os.symlink(sys.executable, app / "Contents" / "Resources" / "bin" / "cmux-tui")
    (app / "Contents" / "Resources" / "session").write_text(f"cmux-app-stub-{parent.parent.name}")
    # Where the stub puts a crash report of its own (the test's diagnostics folder), outside the run's root.
    (app / "Contents" / "Resources" / "diagnostics_path").write_text(str(parent.parent / "diagnostics"))
    write_executable(app / "Contents" / "MacOS" / "stub", STUB)
    return app


def gate_verdicts():
    """The publish gate's verdict helper (scripts/ci/nightly_next_launch_smoke.py)."""
    # Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
    if str(ROOT / "scripts" / "ci") not in sys.path:
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
    return importlib.import_module("nightly_next_launch_smoke")


def request_line(name: str = "session.journal.subscribe", error: str = "validation.invalid", kind: str = "plugin",
                 **more) -> str:
    """A request line of the daemon's request log, with the keys that cmux-tui's request_log.rs writes
    (request_line): `client_kind` only for a connection that has a kind, `error` only for a request that failed,
    `client_name` and `repeats` (in MORE) only when the daemon has them; a key of MORE that is None is left out (a
    request whose client had gone has no `reply_ms`)."""
    record = {"kind": "request", "side": "daemon", "at": "2026-11-14T19:30:00.000Z", "at_ms": 1794684600000,
              "name": name, "client": 7}
    if kind:
        record["client_kind"] = kind
    record.update(request_bytes=96, total_ms=0.4, queue_ms=0.1, handler_ms=0.2, lock_wait_ms=0.0,
                  registry_wait_ms=0.0, reply_ms=0.1, reply_bytes=88, outcome="error" if error else "ok")
    if error:
        record["error"] = error
    record.update(more)
    return json.dumps({key: value for key, value in record.items() if value is not None})


# The line that the daemon writes when it starts, before any request.
START_LINE = json.dumps({"kind": "start", "side": "daemon", "at": "2026-11-14T19:29:59.000Z", "at_ms": 1794684599000,
                         "pid": 4242, "version": "0.0.0", "session_hash": "0123456789abcdef", "workspaces": 1,
                         "surfaces": 1, "clients": 0, "registry_bytes": 4096, "registry_wal_bytes": 0, "slow_ms": 100,
                         "file_bytes": 1048576})
# What the smoke says of a refused request of the plugin (a failure, or a finding where it is no failure).
REFUSED = ("request log: the daemon refused a request of a client of kind plugin: "
           "session.journal.subscribe / validation.invalid")


class FreshHomeLaunchSmokeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.defaults_dir = self.dir / "defaults-store"
        self.defaults_dir.mkdir()
        write_executable(self.dir / "defaults", DEFAULTS)
        self.env = {
            **os.environ,
            "CMUX_FRESH_SMOKE_DEFAULTS_TOOL": str(self.dir / "defaults"),
            "CMUX_FRESH_SMOKE_LOCK_DIR": str(self.dir),
            "CMUX_FRESH_SMOKE_DIAGNOSTIC_DIR": str(self.dir / "diagnostics"),
            "CMUX_FRESH_SMOKE_SKIP_SESSION_CHECK": "1",
            "CMUX_FRESH_SMOKE_CRASH_REPORT_WAIT_SECONDS": "0",  # short knob: 0: one look for a crash report, no wait; the fixture app never crashes
            "CMUX_FRESH_SMOKE_CRASH_EVIDENCE_WAIT_SECONDS": "0",  # short knob: 0: one look for crash evidence, no wait; the fixture app never crashes
            "CMUX_FRESH_SMOKE_SEEDED_SCAN_WAIT_SECONDS": "4",
            "CMUX_FRESH_SMOKE_DAEMON_REREAD_SECONDS": "0.2",
            "CMUX_FRESH_SMOKE_LAUNCH_TIMES_WAIT": "0",
            "FAKE_DEFAULTS_DIR": str(self.defaults_dir),
            "FRESH_SMOKE_SECRET": "must-not-reach-the-app",
            "GH_TOKEN": "must-not-reach-the-app",
        }
        self.env.pop("RUNNER_TEMP", None)
        self.env.pop("CMUX_SIGNING_KEYCHAIN_STATE_DIR", None)
        self.roots_before = set(Path("/tmp").glob("cmux-fresh-*"))

    def tearDown(self):
        self.tmp.cleanup()

    def run_smoke(self, mode: str, *extra: str, env: dict | None = None, ready: str = "",
                  setup: str = "", computer_use: dict | None = None) -> tuple[int, str, dict]:
        """The smoke on a stub of MODE. `ready`: a caller's READY (a Python expression over `smoke`), set by a small
        caller script as scripts/cmux-next/idle_cpu.py sets it; `setup`: statements over `smoke` that such a caller
        runs first; both empty runs the smoke itself."""
        self.runs = getattr(self, "runs", 0) + 1
        app = make_app(self.dir / f"run-{self.runs}", mode)
        if computer_use:
            (app / "Contents" / "Resources" / "computer_use.json").write_text(json.dumps(computer_use))
        if getattr(self, "host_pid_path", None):
            (app / "Contents" / "Resources" / "host_pid_path").write_text(str(self.host_pid_path))
        if getattr(self, "request_log", None):
            (app / "Contents" / "Resources" / "request_log").write_text(json.dumps(self.request_log))
        out = self.dir / f"out-{mode}-{self.runs}"
        argv = [str(SCRIPT), "--app", str(app), "--out", str(out), *extra]
        if ready or setup:
            caller = ("import importlib.util, sys\n"
                      f"spec = importlib.util.spec_from_file_location('smoke', {str(SCRIPT)!r})\n"
                      "smoke = importlib.util.module_from_spec(spec); spec.loader.exec_module(smoke)\n"
                      + (f"smoke.READY = {ready}\n" if ready else "") + (f"{setup}\n" if setup else "")
                      + "sys.exit(smoke.main(sys.argv[1:]))\n")
            argv = ["-c", caller, *argv[1:]]
        result = subprocess.run([sys.executable, *argv],
                                env=env or self.env, capture_output=True, text=True, timeout=120)
        report = json.loads((out / "report.json").read_text())
        return result.returncode, result.stdout + result.stderr, report

    def assert_cleaned_up(self, report: dict) -> None:
        root = Path(report["root"])
        self.assertFalse(root.exists(), f"{root} was left behind")
        self.assertEqual(set(Path("/tmp").glob("cmux-fresh-*")) - self.roots_before, set())
        if report.get("pid"):
            self.assertFalse(smoke.alive(report["pid"]), "the app outlived the run")

    def test_home_docked_at_a_visible_windows_edge_is_shown(self):
        # Fresh install, startup-matrix rerun at dc3cf1be: Home is the store's home workspace docked at the window's
        # left edge, the stage holds a terminal tab, and a stage-only check missed Home for 150 s.
        topology = {"windows": [{"id": "win_1", "key": "W", "visible": True, "workspace": "ws_stage"}],
                    "workspaces": [{"id": "ws_stage", "key": "S", "screens": [{"panes": [
                                       {"selected_tab": "tab_t", "tabs": [{"id": "tab_t", "kind": "terminal", "page": None}]}]}]},
                                   {"id": "ws_home", "key": "H", "screens": [{"panes": [
                                       {"selected_tab": "tab_h", "tabs": [{"id": "tab_h", "kind": "page", "page": "home-dock"}]}]}]}]}
        docked = {"topology": topology, "window_docks": [{"window": "W", "edge": "left", "workspace": "H", "hidden": False}]}
        self.assertEqual(smoke.home_tab(docked)["id"], "tab_h")
        self.assertIsNone(smoke.home_tab({"topology": topology}))
        hidden = {"topology": topology, "window_docks": [{"window": "W", "edge": "left", "workspace": "H", "hidden": True}]}
        self.assertIsNone(smoke.home_tab(hidden))
        elsewhere = {"topology": topology, "window_docks": [{"window": "other", "edge": "left", "workspace": "H", "hidden": False}]}
        self.assertIsNone(smoke.home_tab(elsewhere))

    def test_app_launch_reading_uses_the_newest_persisted_reveal_mark(self):
        home = self.dir / "h"
        path = home / "Library" / "Application Support" / BUNDLE / "launch-times.jsonl"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"build": "old", "reveal_home_ms": 11, "home_revealed_by": "mark"}) + "\n"
                        + json.dumps({"build": "new", "reveal_home_ms": 3210.44, "home_revealed_by": "mark"}) + "\n")
        self.assertEqual(smoke.app_launch_reading(home, BUNDLE, 4.5),
                         {"ms": 3210.4, "source": "launch-times.jsonl", "revealed_by": "mark",
                          "harness_ms": 4500, "record": {"build": "new", "reveal_home_ms": 3210.44,
                                                          "home_revealed_by": "mark"}})

    def test_app_launch_reading_keeps_a_deadline_reveal_and_wall_clock(self):
        home = self.dir / "h"
        path = home / "Library" / "Application Support" / BUNDLE / "launch-times.jsonl"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"reveal_home_ms": 3209, "home_revealed_by": "deadline"}) + "\n")
        reading = smoke.app_launch_reading(home, BUNDLE, 4.478)
        self.assertEqual((reading["ms"], reading["revealed_by"], reading["harness_ms"]), (3209.0, "deadline", 4478))

    def test_a_stub_that_aborts_at_launch_fails(self):
        status, output, report = self.run_smoke("crash", "--seconds", "3", "--startup-timeout", "5")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual(report["verdict"], "fail")
        self.assertRegex(report["failures"][0], r"the app exited \(signal 6\)")
        self.assertIn("FAIL: the app exited", output)
        self.assert_cleaned_up(report)

    def test_a_healthy_stub_passes_with_a_fresh_home_and_no_runner_secrets(self):
        (self.defaults_dir / f"{BUNDLE}.plist").write_bytes(b"account defaults")
        status, output, report = self.run_smoke("healthy", "--seconds", "3", "--startup-timeout", "10")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["verdict"], "pass")
        self.assertEqual(report["home_tab"]["page"], "home-dock")
        self.assertIn("first_window_frame_committed", report["marks"])
        self.assertGreaterEqual(report["seconds_up"], 3)
        # Without --arms there is one launch, from the empty home, and the report says nothing of arms.
        self.assertNotIn("arms", report)
        self.assertNotIn("seeded-home", output)
        # The account's defaults were set aside for the run and are back, byte for byte.
        calls = (self.defaults_dir / "calls.log").read_text().split("\n")
        self.assertEqual(calls[:2], [f"export {BUNDLE}", f"delete {BUNDLE}"])
        self.assertEqual((self.defaults_dir / f"{BUNDLE}.plist").read_bytes(), b"account defaults")
        self.assert_cleaned_up(report)

    def test_defaults_a_killed_run_left_aside_are_put_back_first(self):
        domain = self.defaults_dir / f"{BUNDLE}.plist"
        domain.write_bytes(b"what the killed run's app wrote")
        aside = self.dir / f"{smoke.lock_stem(BUNDLE)}.aside.plist"
        aside.write_bytes(plistlib.dumps({"stored": b"account defaults"}))
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(domain.read_bytes(), b"account defaults")
        self.assertFalse(aside.exists())

    def test_a_domain_that_did_not_exist_is_removed_again(self):
        domain = self.defaults_dir / f"{BUNDLE}.plist"
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.PASS, output)
        self.assertFalse(domain.exists())
        self.assertFalse((self.dir / f"{smoke.lock_stem(BUNDLE)}.aside.plist").exists())

    def test_an_export_that_fails_is_cannot_run_and_touches_nothing(self):
        domain = self.defaults_dir / f"{BUNDLE}.plist"
        domain.write_bytes(b"account defaults")
        status, output, report = self.run_smoke("healthy", "--seconds", "0",
                                                env={**self.env, "FAKE_DEFAULTS_FAIL": "export"})
        self.assertEqual(status, smoke.CANNOT_RUN, output)
        self.assertNotIn("pid", report)
        self.assertEqual(domain.read_bytes(), b"account defaults")

    def test_a_delete_that_fails_keeps_the_copy_and_does_not_launch(self):
        domain = self.defaults_dir / f"{BUNDLE}.plist"
        domain.write_bytes(b"account defaults")
        status, output, report = self.run_smoke("healthy", "--seconds", "0",
                                                env={**self.env, "FAKE_DEFAULTS_FAIL": "delete"})
        self.assertEqual(status, smoke.CANNOT_RUN, output)
        self.assertNotIn("pid", report)
        aside = self.dir / f"{smoke.lock_stem(BUNDLE)}.aside.plist"
        self.assertEqual(plistlib.loads(aside.read_bytes()), {"stored": b"account defaults"})

    def test_defaults_that_cannot_be_put_back_fail_closed_and_stay_aside(self):
        domain = self.defaults_dir / f"{BUNDLE}.plist"
        domain.write_bytes(b"account defaults")
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10",
                                                env={**self.env, "FAKE_DEFAULTS_FAIL": "import"})
        self.assertEqual(status, smoke.CANNOT_RUN, output)
        aside = self.dir / f"{smoke.lock_stem(BUNDLE)}.aside.plist"
        self.assertEqual(plistlib.loads(aside.read_bytes()), {"stored": b"account defaults"})
        self.assert_cleaned_up(report)

    def test_every_started_copy_has_its_updater_off_unless_asked(self):
        """A copy of an older build must never update itself on an unattended Mac (Sparkle's installer then asks
        for an administrator password): fresh_env sets CMUX_DISABLE_AUTO_UPDATE=1, the app's forced
        DisableAutoUpdate (ManagedUpdatePolicy.environmentKey), unless a harness that measures a real update asks."""
        root = Path(tempfile.mkdtemp(prefix="cmux-fresh-", dir="/tmp"))
        try:
            self.assertEqual(smoke.UPDATER_OFF_VARIABLE, "CMUX_DISABLE_AUTO_UPDATE")
            self.assertEqual(smoke.fresh_env(root, root / "s.sock", 3)["CMUX_DISABLE_AUTO_UPDATE"], "1")
            self.assertNotIn("CMUX_DISABLE_AUTO_UPDATE", smoke.fresh_env(root, root / "s.sock", 3, updater=True))
        finally:
            subprocess.run(["rm", "-rf", str(root)], check=False)

    def test_a_bench_arm_sets_only_allowlisted_app_variables(self):
        """A bench arm (beachball-long-chat.sh arm-env=) names app variables in CMUX_FRESH_HOME_ARM_ENV: an
        allowlisted one reaches the app, any other name is refused rather than passed or dropped."""
        root = Path(tempfile.mkdtemp(prefix="cmux-fresh-", dir="/tmp"))
        try:
            with mock.patch.dict(os.environ, {smoke.ARM_ENV_VARIABLE: "CMUX_NEXT_LARGE_CHAT_RENDERERS=0"}):
                self.assertEqual(smoke.fresh_env(root, root / "s.sock", 3)["CMUX_NEXT_LARGE_CHAT_RENDERERS"], "0")
            with mock.patch.dict(os.environ, {smoke.ARM_ENV_VARIABLE: ""}):
                self.assertNotIn("CMUX_NEXT_LARGE_CHAT_RENDERERS", smoke.fresh_env(root, root / "s.sock", 3))
            for bad in ("GITHUB_TOKEN=x", "CMUX_NEXT_LARGE_CHAT_RENDERERS", "CMUX_NEXT_LARGE_CHAT_RENDERERS=1+PATH=/x"):
                with self.subTest(bad), self.assertRaises(ValueError):
                    smoke.arm_env(bad)
        finally:
            subprocess.run(["rm", "-rf", str(root)], check=False)

    def test_only_a_warm_launch_asks_for_stage_zero(self):
        """Stage 0 (the saved image of the last window) runs in a no-activate launch only when the harness asks
        (CMUX_NEXT_LAUNCH_SHELL, AppEnvironment.launchShellKey): the warm launches do, so the board's saved-image row
        fills; every other harness's copy keeps the no-activate launch with no stage 0."""
        root = Path(tempfile.mkdtemp(prefix="cmux-fresh-", dir="/tmp"))
        try:
            self.assertEqual(smoke.LAUNCH_SHELL_VARIABLE, "CMUX_NEXT_LAUNCH_SHELL")
            self.assertNotIn(smoke.LAUNCH_SHELL_VARIABLE, smoke.fresh_env(root, root / "s.sock", 3))
            asked = smoke.fresh_env(root, root / "s.sock", 3, launch_shell=True)
            self.assertEqual(asked[smoke.LAUNCH_SHELL_VARIABLE], "1")
            self.assertEqual(asked["CMUX_NEXT_NO_ACTIVATE"], "1")
        finally:
            subprocess.run(["rm", "-rf", str(root)], check=False)

    def test_the_app_sees_an_empty_home_and_none_of_the_runner_environment(self):
        app = make_app(self.dir, "healthy")
        root = Path(tempfile.mkdtemp(prefix="cmux-fresh-", dir="/tmp"))
        try:
            fd_r, fd_w = os.pipe()
            env = smoke.fresh_env(root, root / "s.sock", fd_w)
            self.assertEqual(env["HOME"], env["CFFIXED_USER_HOME"])
            self.assertNotIn("GH_TOKEN", env)
            self.assertNotIn("FRESH_SMOKE_SECRET", env)
            entries = sorted(os.listdir(env["HOME"]))
            self.assertEqual(entries, ["Library"])
            os.close(fd_r)
            os.close(fd_w)
        finally:
            subprocess.run(["rm", "-rf", str(root)], check=False)
        self.assertTrue(app.exists())

    def seeded(self, mode: str, *extra: str, setup: str = "") -> tuple[int, str, dict, Path]:
        status, output, report = self.run_smoke(mode, "--seconds", "0", "--startup-timeout", "10",
                                                "--arms", "empty,seeded", "--seeded-seconds", "0", *extra,
                                                setup=setup)
        return status, output, report, self.dir / f"out-{mode}-{self.runs}"

    def test_the_seed_tool_makes_a_home_with_cookie_sync_on_and_a_store_with_rows(self):
        home = self.dir / "seeded-home"
        seed = smoke.seed_cookie_sync_home(home, BUNDLE, now=1_800_000_000)
        settings = json.loads((home / ".config" / "cmux" / "cmux-next.json").read_text())
        self.assertEqual(settings, {"browser": {"import": {"enabled": True, "cookieSync": True}}})
        store = home / "Library" / "Application Support" / BUNDLE / "BrowserImport"
        (record,) = json.loads((store / "sources.json").read_text())
        # What ImportSourceRecord decodes: the four required strings, and the store the cookies are kept in sync from.
        for key in ("browser", "profileDirectory", "displayName", "proposedProfileID", "targetProfileID"):
            self.assertIsInstance(record[key], str)
        self.assertEqual(seed["source"], f"{record['browser']}/{record['profileDirectory']}")
        self.assertEqual(seed["source"], f"{smoke.SEED_BROWSER}/Default")
        # Not "default": the app moves such an import into a new browser profile at launch (migrateImports).
        self.assertNotEqual(record["targetProfileID"], "default")
        self.assertTrue(record["syncedCookieFile"].startswith("file:///"))
        # A file URL as Foundation writes one (the space of "Application Support" percent-encoded).
        self.assertIn("/Application%20Support/", record["syncedCookieFile"])
        database = Path(urllib.parse.unquote(urllib.parse.urlparse(record["syncedCookieFile"]).path))
        self.assertTrue(database.is_file())
        # Outside every browser's own folder, so the app's browser detection finds no browser in this home.
        for browser in ("Google", "Chromium", "BraveSoftware", "Microsoft Edge", "Arc", "Firefox"):
            self.assertFalse((home / "Library" / "Application Support" / browser).exists())
        conn = sqlite3.connect(str(database))
        try:
            # The columns the app's sync and importer read (cmux-cookie-sync fingerprint.rs, ChromiumCookieReader).
            rows = conn.execute("SELECT host_key, top_frame_site_key, name, path, value, encrypted_value, expires_utc, "
                                "has_expires, is_secure, is_httponly, samesite FROM cookies").fetchall()
        finally:
            conn.close()
        self.assertEqual(len(rows), seed["rows"])
        self.assertGreater(len(rows), 100)
        self.assertEqual(len({row[0] for row in rows}), seed["hosts"])
        for host, _site, _name, _path, value, blob, expires, *_ in rows:
            self.assertRegex(host, r"^(\.|www\.|app\.|login\.)example\.(com|org|net)$")
            self.assertEqual(value, "")
            self.assertTrue(blob.startswith(b"v10") and len(blob) > 3)
            self.assertGreater(expires, (1_800_000_000 + smoke.CHROMIUM_EPOCH_OFFSET) * 1_000_000)
        # No baseline: the sync's first read then saves its own and asks the Keychain for nothing.
        self.assertFalse(Path(seed["state_dir"]).exists())
        self.assertIsNone(smoke.cookie_sync_scanned(seed))
        # The proof of a read is a baseline of this source that names sites, and nothing else.
        state = Path(seed["state_dir"])
        state.mkdir()
        (state / "other.fingerprint").write_text(json.dumps({"version": 1, "source": "arc/Default", "hosts": {"a": "1"}}))
        (state / "torn.fingerprint").write_text("{")
        self.assertIsNone(smoke.cookie_sync_scanned(seed))
        (state / "x.fingerprint").write_text(json.dumps({"version": 1, "source": seed["source"], "hosts": {"a": "1"}}))
        self.assertEqual(smoke.cookie_sync_scanned(seed), {"hosts": 1})

    def test_the_seeds_browser_has_no_keychain_item_name_in_the_app(self):
        # The app asks the Keychain for a browser's cookie key by the item name that its table gives that browser
        # (browser-sources.json `safeStorage`, ImportBrowser.safeStorageService). The seed's browser is in no row of
        # it, so the app has no name to ask for, also if a later build imports the seeded cookies at launch.
        table = json.loads((ROOT / "Packages" / "macOS" / "CmuxNext" / "Sources" / "CmuxNextBrowserImport" / "Resources"
                            / "browser-sources.json").read_text())
        rows = table["browsers"] if isinstance(table, dict) else table
        self.assertGreater(len(rows), 50)
        self.assertIn("Chrome Safe Storage", [(row.get("safeStorage") or {}).get("service") for row in rows])
        self.assertNotIn(smoke.SEED_BROWSER, [row["id"] for row in rows])
        self.assertFalse(smoke.SEED_BROWSER.startswith("found."))  # the app's own prefix for a browser it found on disk
        home = self.dir / "named-home"
        smoke.seed_cookie_sync_home(home, BUNDLE)
        (record,) = json.loads((home / "Library" / "Application Support" / BUNDLE / "BrowserImport" / "sources.json").read_text())
        self.assertEqual(record["browser"], smoke.SEED_BROWSER)

    def test_a_caller_can_read_that_crash_reports_are_matched_by_process(self):
        # cmux-ci fresh-home gives a validator the account's real crash folder only when it has this.
        self.assertEqual(smoke.CRASH_FILTER, "pid")

    def test_the_seeded_arm_passes_when_the_app_reads_the_seeded_store(self):
        (self.defaults_dir / f"{BUNDLE}.plist").write_bytes(b"account defaults")
        self.host_pid_path = self.dir / "host.pid"
        status, output, report, out = self.seeded("healthy", "--seeded-seconds", "2")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual((report["verdict"], report["arm"]), ("pass", "empty"))
        self.assertEqual(report["arms"]["empty"]["verdict"], "pass")
        arm = report["arms"]["seeded"]
        self.assertEqual(arm["verdict"], "pass", output)
        self.assertEqual(arm["cookie_sync"]["scanned_hosts"], len(smoke.SEED_HOSTS))
        self.assertGreaterEqual(arm["seconds_up"], 2)
        self.assertNotEqual(arm["pid"], report["pid"])
        self.assertIn("seeded-home arm OK", output)
        # The report still describes the first arm; each arm has its log.
        self.assertEqual(report["home_tab"]["page"], "home-dock")
        self.assertTrue((out / "app.log").is_file() and (out / "app-seeded.log").is_file())
        # The defaults were set aside for each launch and are back; the second launch and its hosts are gone.
        calls = (self.defaults_dir / "calls.log").read_text().split("\n")
        self.assertEqual(calls.count(f"delete {BUNDLE}"), 4)
        self.assertEqual((self.defaults_dir / f"{BUNDLE}.plist").read_bytes(), b"account defaults")
        self.assertTrue(until(lambda: not smoke.alive(arm["pid"])), "the seeded launch outlived the run")
        host = int(self.host_pid_path.read_text())
        self.assertTrue(until(lambda: not smoke.alive(host)), "the seeded launch's terminal host outlived the run")
        self.assert_cleaned_up(report)

    def test_the_report_keeps_the_hosts_load_for_each_arm_and_the_seeded_launchs_marks(self):
        # One build was slow on one fleet Mac (daemon.ensure 24.5 s in the seeded launch) and not on another (Home
        # at 5.5 s). The report could not tell a loaded host from a slow app: it had no load of the host, and a
        # seeded launch that passed kept none of its launch marks.
        status, output, report, _out = self.seeded("healthy")
        self.assertEqual(status, smoke.PASS, output)
        empty, seeded = report["arms"]["empty"], report["arms"]["seeded"]
        for host in (report["host"], empty["host"], seeded["host"]):
            self.assertEqual(host["cpus"], os.cpu_count())
            self.assertIsInstance(host["load_at_launch"], float)
            self.assertIsInstance(host["load_at_home"], float)
        self.assertEqual(empty["host"], report["host"])
        self.assertIn(smoke.RENDER_MARK, report["marks"])
        self.assertIn(smoke.RENDER_MARK, seeded["marks"])
        self.assertEqual(seeded["verdict"], "pass", output)

    def test_each_arms_host_is_of_its_own_launch(self):
        # The real load cannot say which launch a number is of (2 launches seconds apart read nearly the same
        # load). Here the validator's host_load is a counter, so each value names its read: 1 and 2 are the first
        # launch's start and Home, 3 and 4 the seeded launch's.
        ticks = "import itertools\nticks = itertools.count(1)\nsmoke.host_load = lambda: float(next(ticks))"
        args = ("--seconds", "0", "--startup-timeout", "10", "--arms", "empty,seeded", "--seeded-seconds", "0")
        cpus = os.cpu_count()
        first = {"cpus": cpus, "load_at_launch": 1.0, "load_at_home": 2.0}
        status, output, report = self.run_smoke("healthy", *args, setup=ticks)
        self.assertEqual(status, smoke.PASS, output)
        # A seeded launch that passed: the report still describes the first launch.
        self.assertEqual(report["arms"]["empty"]["host"], first)
        self.assertEqual(report["host"], first)
        self.assertEqual(report["arms"]["seeded"]["host"], {"cpus": cpus, "load_at_launch": 3.0, "load_at_home": 4.0})
        self.assertEqual(report["arms"]["seeded"]["verdict"], "pass", output)
        # A seeded launch that ran and gave no verdict (the app never read the store): as one that passed.
        status, output, report = self.run_smoke("no-sync", *args, setup=ticks)
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["arms"]["seeded"]["verdict"], "not-run", output)
        self.assertEqual((report["arm"], report["host"]), ("empty", first))
        self.assertEqual(report["arms"]["seeded"]["host"], {"cpus": cpus, "load_at_launch": 3.0, "load_at_home": 4.0})
        status, output, report = self.run_smoke("sync-crash", *args, setup=ticks)
        self.assertEqual(status, smoke.FAIL, output)
        # A seeded launch that failed with no Home: the report describes it, and the first arm keeps its own.
        died = {"cpus": cpus, "load_at_launch": 3.0, "load_at_home": None}
        self.assertEqual(report["arms"]["empty"]["host"], first)
        self.assertEqual(report["arms"]["seeded"]["host"], died)
        self.assertEqual((report["arm"], report["host"]), ("seeded", died))
        self.assertEqual(report["arms"]["seeded"]["marks"], report["marks"])

    def test_the_load_at_home_is_read_when_home_rendered_not_when_the_watch_ends(self):
        # The validator's load is the count of its own poll waits so far, and each "Home rendered" line prints
        # that count. Each watch polls until 2 s after its launch, so a read at its end is a larger count when
        # Home rendered before that. (On a host where Home takes longer than 2 s the 2 counts are equal and this
        # test proves nothing.) Both launches: a read at the end in the seeded launch alone is a wrong form too.
        polls = ("count, nap, say = [0], smoke.wait_for_marks, smoke.log\n"
                 "def counted(fd, seconds):\n    count[0] += 1\n    nap(fd, seconds)\n"
                 "def said(message):\n"
                 "    say(message)\n"
                 "    if 'Home rendered' in message:\n        say(f'polls at Home: {count[0]}')\n"
                 "smoke.wait_for_marks, smoke.log, smoke.host_load = counted, said, lambda: float(count[0])")
        status, output, report, _out = self.seeded("healthy", "--seconds", "2", "--seeded-seconds", "2", setup=polls)
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["arms"]["seeded"]["verdict"], "pass", output)
        first, seeded = [float(line.split(": ")[1]) for line in output.splitlines()
                         if line.startswith("polls at Home: ")]
        self.assertEqual(report["host"]["load_at_home"], first)
        self.assertEqual(report["arms"]["seeded"]["host"]["load_at_home"], seeded)

    # The stub writes the same marks in each launch. With this hook each read of a marks file adds one key that
    # names the launch of that file (the seeded launch's is in the folder SEEDED), so the marks say whose they are.
    MARKS_NAME_THEIR_LAUNCH = ("read = smoke.read_marks\n"
                               "smoke.read_marks = lambda path: {**read(path), 'launch: ' + "
                               "('seeded' if path.parent.name == smoke.SEEDED else 'first'): 1.0}")

    def test_a_passed_seeded_launch_keeps_its_own_marks_not_the_first_launchs(self):
        status, output, report, _out = self.seeded("healthy", setup=self.MARKS_NAME_THEIR_LAUNCH)
        self.assertEqual(status, smoke.PASS, output)
        seeded = report["arms"]["seeded"]
        self.assertEqual(seeded["verdict"], "pass", output)
        self.assertEqual([key for key in seeded["marks"] if key.startswith("launch: ")], ["launch: seeded"])
        self.assertIn(smoke.RENDER_MARK, seeded["marks"])
        # The report of a run that passed describes the first launch.
        self.assertEqual([key for key in report["marks"] if key.startswith("launch: ")], ["launch: first"])

    def test_a_seeded_launch_with_no_verdict_keeps_its_own_marks_not_the_first_launchs(self):
        # The seeded launch ran with Home and gave no verdict (the app never read the store): as one that passed.
        status, output, report, _out = self.seeded("no-sync", setup=self.MARKS_NAME_THEIR_LAUNCH)
        self.assertEqual(status, smoke.PASS, output)
        seeded = report["arms"]["seeded"]
        self.assertEqual(seeded["verdict"], "not-run", output)
        self.assertEqual([key for key in seeded["marks"] if key.startswith("launch: ")], ["launch: seeded"])
        self.assertIn(smoke.RENDER_MARK, seeded["marks"])
        self.assertEqual(report["arm"], "empty")
        self.assertEqual([key for key in report["marks"] if key.startswith("launch: ")], ["launch: first"])

    def test_the_hosts_load_is_the_one_minute_number_with_two_decimals(self):
        with mock.patch.object(os, "getloadavg", return_value=(1.234, 9.0, 9.0)):
            self.assertEqual(smoke.host_load(), 1.23)

    def test_a_host_that_cannot_say_its_load_leaves_it_empty(self):
        with mock.patch.object(os, "getloadavg", side_effect=OSError("no load here")):
            self.assertIsNone(smoke.host_load())
        # A platform with no getloadavg at all.
        with mock.patch.object(os, "getloadavg", side_effect=AttributeError("no getloadavg")):
            self.assertIsNone(smoke.host_load())

    def test_a_crash_from_the_seeded_home_fails_the_run_as_that_arms_crash(self):
        status, output, report, out = self.seeded("sync-crash")
        self.assertEqual(status, smoke.FAIL, output)
        # The report now describes the seeded launch, in the fields the publish gate reads for a crash verdict.
        self.assertEqual((report["verdict"], report["arm"]), ("fail", "seeded"))
        self.assertEqual(report["exit"], -6)
        self.assertEqual(report["pid"], report["arms"]["seeded"]["pid"])
        self.assertRegex(report["failures"][0], r"^seeded home: the app exited \(signal 6\)")
        self.assertEqual(report["arms"]["empty"]["verdict"], "pass")
        self.assertEqual(report["arms"]["seeded"]["verdict"], "fail")
        self.assertIn("FAIL: seeded home: the app exited", output)
        self.assertTrue((out / "app.log").is_file() and (out / "app-empty.log").is_file())
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.CRASH)
        self.assert_cleaned_up(report)

    def test_a_crash_report_of_the_first_arms_app_never_fails_the_seeded_arm(self):
        # The first arm's app crashes while it quits: its report lands while the seeded launch is watched. The
        # seeded app is healthy, so the run passes; the report is said and kept, never counted for this launch.
        status, output, report, out = self.seeded("quit-report")
        self.assertEqual(status, smoke.PASS, output)
        arm = report["arms"]["seeded"]
        self.assertEqual((report["verdict"], report["arm"], arm["verdict"]), ("pass", "empty", "pass"), output)
        self.assertEqual(arm["crash_reports"], [])
        self.assertEqual([Path(found).name for found in arm["crash_reports_not_counted"]], ["stub-2026-11-11-000000.ips"])
        self.assertIn("stub-2026-11-11-000000.ips is not counted for the seeded launch: "
                      f"it is of pid {report['pid']}, this run's earlier launch", output)
        # Kept, but not beside the counted reports: the gate shows every report at the top of --out as a crash.
        self.assertTrue((out / "not-counted" / "stub-2026-11-11-000000.ips").is_file())
        self.assertFalse((out / "stub-2026-11-11-000000.ips").exists())
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.PASS)
        self.assert_cleaned_up(report)

    def test_a_crash_report_of_a_first_arm_helper_never_fails_the_seeded_arm(self):
        # The first arm's helper crashes when its app goes away. By then its parent is pid 1, and its path is in the
        # app copy that both arms launch, so neither says whose it is: the time it died does (before the seeded
        # launch started).
        status, output, report, out = self.seeded("helper-report")
        self.assertEqual(status, smoke.PASS, output)
        arm = report["arms"]["seeded"]
        self.assertEqual((report["verdict"], report["arm"], arm["verdict"]), ("pass", "empty", "pass"), output)
        self.assertEqual(arm["crash_reports"], [])
        self.assertEqual([Path(found).name for found in arm["crash_reports_not_counted"]], ["stub-2026-11-11-000000.ips"])
        self.assertRegex(output, r"stub-2026-11-11-000000\.ips is not counted for the seeded launch: "
                                 r"its process died at .* before this launch started")
        self.assertTrue((out / "not-counted" / "stub-2026-11-11-000000.ips").is_file())
        self.assertFalse((out / "stub-2026-11-11-000000.ips").exists())
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.PASS)
        self.assert_cleaned_up(report)

    def test_a_crash_report_of_the_seeded_launch_fails_it_while_the_app_is_up(self):
        status, output, report, out = self.seeded("own-report")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["arm"], report["exit"]), ("fail", "seeded", None))
        self.assertEqual([Path(found).name for found in report["crash_reports"]], ["stub-2026-11-11-000000.ips"])
        self.assertEqual(report["failures"], ["seeded home: crash report: stub-2026-11-11-000000.ips"])
        self.assertEqual(report["arms"]["seeded"]["crash_reports_not_counted"], [])
        self.assertTrue((out / "stub-2026-11-11-000000.ips").is_file())
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.CRASH)
        self.assert_cleaned_up(report)

    def test_which_crash_reports_are_of_a_launch(self):
        app = self.dir / "root" / "app" / "cmux NEXT.app"
        (app / "Contents" / "MacOS").mkdir(parents=True)
        binary = str(app / "Contents" / "MacOS" / "cmux NEXT")
        elsewhere = "/Applications/cmux NEXT.app/Contents/MacOS/cmux NEXT"

        def ips(name: str, **body) -> Path:
            found = self.dir / f"{name}.ips"
            found.write_text(json.dumps({"app_name": "cmux NEXT"}) + "\n" + json.dumps(body, indent=2) + "\n")
            return found

        def why(found: Path) -> str | None:
            return smoke.not_of_launch(found, 200, app, frozenset({100}))

        self.assertEqual(smoke.crash_report_process(ips("own", pid=200, parentPid=1, procPath=binary)),
                         {"pid": 200, "parent": 1, "path": binary})
        # Counted: the launch itself, a child of it, another process of this run's copy.
        self.assertIsNone(why(ips("own", pid=200, parentPid=1, procPath=binary)))
        self.assertIsNone(why(ips("own-moved", pid=200, parentPid=1, procPath=elsewhere)))
        self.assertIsNone(why(ips("child", pid=300, parentPid=200, procPath=elsewhere)))
        self.assertIsNone(why(ips("copy", pid=300, parentPid=1, procPath=binary)))
        # A report that names no process is no crash alone: it counts only for a launch whose app ended.
        unreadable = self.dir / "unreadable.ips"
        unreadable.write_text("{}")
        self.assertIsNone(smoke.crash_report_process(unreadable))
        for found in (ips("no-pid", exception={"type": "EXC_BAD_ACCESS"}), unreadable, self.dir / "gone.ips"):
            self.assertIn("names no process", why(found))
            self.assertIsNone(smoke.not_of_launch(found, 200, app, frozenset({100}), ended=True))
        # Not counted: the earlier launch (also a child of it, also from this run's copy), another copy of the app,
        # another process that names no path.
        self.assertIn("this run's earlier launch", why(ips("earlier", pid=100, parentPid=1, procPath=binary)))
        self.assertIn("this run's earlier launch", why(ips("earlier-child", pid=300, parentPid=100, procPath=binary)))
        self.assertIn("not this run's copy of the app", why(ips("other", pid=300, parentPid=1, procPath=elsewhere)))
        self.assertIn("names no path", why(ips("pathless", pid=300, parentPid=1)))
        # A launch's own folder (its HOME is there): a detached process whose program is in it is of that launch.
        home = self.dir / "root" / "seeded"
        daemon = str(home / "h" / ".cmux" / "bin" / "cmux-tui")
        first_home = str(self.dir / "root" / "h" / ".cmux" / "bin" / "cmux-tui")
        self.assertIsNone(smoke.not_of_launch(ips("daemon", pid=300, parentPid=1, procPath=daemon), 200, app,
                                              frozenset({100}), None, home))
        self.assertIn("not this run's copy of the app and not this launch's files",
                      smoke.not_of_launch(ips("first-daemon", pid=300, parentPid=1, procPath=first_home), 200, app,
                                          frozenset({100}), None, home))
        self.assertIn("not this run's copy of the app", why(ips("daemon", pid=300, parentPid=1, procPath=daemon)))
        # The older text format says the same in its head.
        text = self.dir / "old.crash"
        text.write_text(f"Process:               cmux NEXT [200]\nPath:                  {binary}\n"
                        "Identifier:            com.cmuxterm.app\nParent Process:        launchd [1]\n\nThread 0 Crashed:\n")
        self.assertEqual(smoke.crash_report_process(text), {"pid": 200, "parent": 1, "path": binary})
        text.write_text(f"Process:               cmux NEXT [100]\nPath:                  {binary}\n"
                        "Parent Process:        launchd [1]\n")
        self.assertIn("this run's earlier launch", why(text))

    def test_a_daemons_report_is_found_by_a_release_apps_name_and_counts_only_from_this_run(self):
        # A Release or NIGHTLY app's executable is `cmux`, so the name match (`cmux-*.ips`) also finds a report of
        # its daemon, `cmux-tui`. The daemon is detached (its parent is pid 1): only its path and its start time
        # say whose it is. The same daemon of another copy (the installed app, another build's copy under /tmp,
        # another run's home) crashes on the same host: that report must never fail this launch.
        root = self.dir / "root"
        app = root / "app" / "cmux NIGHTLY.app"
        bundled = app / "Contents" / "Resources" / "bin" / "cmux-tui"
        bundled.parent.mkdir(parents=True)
        bundled.write_text("")
        reports = self.dir / "reports"
        reports.mkdir()
        found = reports / "cmux-tui-2026-11-11-090004.ips"
        started = datetime(2026, 11, 11, 9, 0, 0, tzinfo=timezone.utc).timestamp()
        after, before = "2026-11-11 09:00:01.0000 +0000", "2026-11-11 08:59:20.5000 +0000"

        def look(where: str, born: str = after) -> tuple[list[str], str]:
            body = {"pid": 300, "parentPid": 1, "procPath": where, "procName": "cmux-tui", "procLaunch": born,
                    "captureTime": "2026-11-11 09:00:04.0000 +0000"}
            found.write_text(json.dumps({"app_name": "cmux-tui", "bug_type": "309"}) + "\n" + json.dumps(body) + "\n")
            crashes, others = smoke.launch_crash_reports(reports, "cmux", 0, False, 200, app, frozenset({100}),
                                                         started, root)
            return [path.name for path in crashes], " ".join(others.values())

        # The name: `cmux-` takes the daemon's report; a Debug executable's name (`cmux DEV`) does not.
        look(str(bundled))
        self.assertEqual([path.name for path in smoke.crash_reports(reports, "cmux", 0)], [found.name])
        self.assertEqual(smoke.crash_reports(reports, "cmux DEV", 0), [])
        # Counted: the daemon of this run's copy (the full path, and the path as macOS writes it under /tmp), and
        # one that the app put in this launch's home.
        for where in (str(bundled), "/tmp/*/cmux NIGHTLY.app/Contents/Resources/bin/cmux-tui",
                      str(root / "h" / ".cmux" / "bin" / "cmux-tui")):
            self.assertEqual(look(where), ([found.name], ""), where)
        # Not counted: the daemon of each other copy.
        for where in ("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux-tui",
                      "/Applications/cmux.app/Contents/Resources/bin/cmux-tui",
                      "/tmp/*/cmux DEV capfeedface00.app/Contents/Resources/bin/cmux-tui",
                      "/private/tmp/cmux-fresh-other00/h/.cmux/bin/cmux-tui",
                      str(self.dir / "other-root" / "h" / ".cmux" / "bin" / "cmux-tui")):
            crashes, why = look(where)
            self.assertEqual(crashes, [], where)
            self.assertIn("not this run's copy of the app and not this launch's files", why, where)
        # Nor one of a copy with this copy's NAME that was started before this launch (another run's, or an
        # earlier launch's). Started after it, the path cannot tell such a copy from this run's: the limit of the rule.
        crashes, why = look("/tmp/*/cmux NIGHTLY.app/Contents/Resources/bin/cmux-tui", before)
        self.assertEqual(crashes, [])
        self.assertRegex(why, r"its process was started at 08:59:20Z, 39\.5s before this launch started")

    def real_app_copy(self, name: str = "cmux DEV cap2616865988.app", whole: bool = True) -> Path:
        app = self.dir / name.replace(" ", "-") / "app" / name
        (app / "Contents" / "MacOS").mkdir(parents=True)
        if whole:
            (app / "Contents" / "MacOS" / "cmux DEV").write_text("")
        return app

    def test_a_real_crash_report_is_read_and_is_of_its_launch(self):
        self.assertEqual(smoke.crash_report_process(REAL_REPORT),
                         {"pid": 79502, "parent": 78738, "path": "/tmp/*/cmux DEV cap2616865988.app/Contents/MacOS/cmux DEV"})
        died, born = smoke.crash_report_time(REAL_REPORT), smoke.crash_report_launch_time(REAL_REPORT)
        self.assertEqual((round(died[0] - born, 4), died[1]), (3.1366, 0.0))
        app = self.real_app_copy()
        for pid in (79502, 78738):  # the launch itself, and a child of the launch
            self.assertIsNone(smoke.not_of_launch(REAL_REPORT, pid, app, frozenset(), born - 1, app.parent.parent))

    def test_a_real_report_of_this_runs_app_copy_counts_by_the_path_that_macos_wrote(self):
        # macOS writes the path of a program under /tmp with the folders above the app copy hidden
        # (`/tmp/*/NAME.app/...`), so the full path of this run's copy never matches a real report. A process that is
        # not the launch and not its child (the app started again through launchd) is still this launch's when the
        # rest of the path is a file of this run's copy and the process was started after this launch.
        app = self.real_app_copy()
        born = smoke.crash_report_launch_time(REAL_REPORT)

        def why(copy: Path, started: float | None, earlier: frozenset = frozenset(), found: Path = REAL_REPORT):
            return smoke.not_of_launch(found, 4242, copy, earlier, started, copy.parent.parent)

        self.assertIsNone(why(app, born - 1))
        # Started before this launch: of an earlier launch of the same copy (the first arm's, for the seeded arm).
        self.assertIn("before this launch started", why(app, born + 1))
        self.assertIn("this run's earlier launch", why(app, born - 1, frozenset({79502})))
        # Another tag's copy, and a copy that has no such file: a crash of another launch on this host.
        for other in (self.real_app_copy("cmux DEV capfeedface00.app"), self.real_app_copy("other/cmux DEV.app"),
                      self.real_app_copy("hollow/cmux DEV cap2616865988.app", whole=False)):
            self.assertIn("not this run's copy of the app", why(other, born - 1), other)
        # macOS hides the folders of a program under /tmp, where each run's root is. A `*` in another place, two of
        # them, or a `..` after it is not the path of this run's copy.
        head, _, body = REAL_REPORT.read_text().partition("\n")
        inner = "cmux DEV cap2616865988.app/Contents/MacOS/cmux DEV"
        moved = self.dir / "moved.ips"
        for where, counts in ((f"/private/tmp/*/{inner}", True), (f"/Users/cmux/*/{inner}", False),
                              (f"*/{inner}", False), (f"/tmp/*/*/{inner}", False), (f"/var/tmp/*/{inner}", False),
                              ("/tmp/*/cmux DEV cap2616865988.app/Contents/../Contents/MacOS/cmux DEV", False),
                              (f"/tmp/*/{inner[:-8]}{'x' * 300}/../cmux DEV", False),
                              (f"/tmp/*/{inner[:-8]}{'x' * 300}", False), (f"/tmp/*/{inner}\0", False)):
            moved.write_text(head + "\n" + json.dumps({**json.loads(body), "procPath": where}))
            said = why(app, born - 1, found=moved)
            self.assertEqual(said is None, counts, (where, said))
            if not counts:
                self.assertRegex(said, "not this run's copy of the app|its path cannot be read", where)
        # The hidden path says less than a full one: without the time of the process's start it is not enough.
        self.assertIn("no start time of this launch was given", why(app, None))
        timeless = self.dir / "timeless.ips"
        timeless.write_text("".join(line for line in REAL_REPORT.read_text().splitlines(keepends=True)
                                    if '"procLaunch"' not in line))
        self.assertEqual(smoke.crash_report_process(timeless)["pid"], 79502)
        self.assertIn("does not say when its process was started", why(app, born - 1, found=timeless))

    def test_a_crash_of_the_app_that_was_started_again_fails_the_launch_by_its_hidden_path(self):
        status, output, report = self.run_smoke("again-report", "--seconds", "0", "--startup-timeout", "20")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["exit"]), ("fail", None))
        self.assertEqual([Path(found).name for found in report["crash_reports"]], ["stub-2026-11-11-000000.ips"])
        self.assertEqual(report["crash_reports_not_counted"], [])
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.CRASH)
        self.assert_cleaned_up(report)

    def test_a_hidden_path_of_another_builds_app_copy_never_fails_a_healthy_launch(self):
        status, output, report = self.run_smoke("other-hidden-report", "--seconds", "0", "--startup-timeout", "20")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual((report["verdict"], report["crash_reports"]), ("pass", []))
        self.assertEqual([Path(found).name for found in report["crash_reports_not_counted"]], ["stub-2026-11-11-000000.ips"])
        self.assertIn("it is of pid 4190004 at /tmp/*/Stub capfeedface00.app/Contents/MacOS/stub, "
                      "not this run's copy of the app", output)
        self.assert_cleaned_up(report)

    def test_a_report_that_comes_after_the_verdicts_wait_is_kept_as_evidence_of_a_failed_launch(self):
        # macOS can take longer than the verdict waits to write a build's first report. The verdict is the app's
        # end and does not wait for it; after a FAIL the evidence does, and never changes the verdict's fields.
        late = {**self.env, "CMUX_FRESH_SMOKE_CRASH_EVIDENCE_WAIT_SECONDS": "20"}
        looked = ("verdict_look = smoke.launch_crash_reports\n"
                  "def look_and_say(*args):\n"
                  "    found = verdict_look(*args)\n"
                  f"    open({str(self.dir)!r} + '/verdict-looked-%d' % args[4], 'w').close()\n"
                  "    return found\n"
                  "smoke.launch_crash_reports = look_and_say")
        for mode, arms in (("late-report", ()), ("late-seeded-report", ("--arms", "empty,seeded", "--seeded-seconds", "0"))):
            with self.subTest(mode=mode):
                status, output, report = self.run_smoke(mode, "--seconds", "0", "--startup-timeout", "10", *arms,
                                                        env=late, setup=looked)
                self.assertEqual(status, smoke.FAIL, output)
                self.assertEqual((report["verdict"], report["exit"], report["crash_reports"]), ("fail", -6, []))
                self.assertEqual(len(report["failures"]), 1, report["failures"])
                self.assertRegex(report["failures"][0], r"the app exited \(signal 6\)")
                self.assertEqual([Path(found).name for found in report["crash_reports_late"]],
                                 ["stub-2026-11-11-000000.ips"])
                self.assertIn("--- stub-2026-11-11-000000.ips (first 6000 bytes)", output)
                # The report was half written when the look first saw it: it is kept when it names this launch.
                kept = smoke.crash_report_process(self.dir / f"out-{mode}-{self.runs}" / "stub-2026-11-11-000000.ips")
                self.assertEqual(kept and kept["pid"], report["pid"])
                # The failure is told before the report is waited for.
                self.assertLess(output.index("FAIL: "), output.index("--- stub-2026-11-11-000000.ips"))
                self.assert_cleaned_up(report)
                (self.dir / "diagnostics" / "stub-2026-11-11-000000.ips").unlink()

    def test_a_run_that_is_cut_while_it_waits_for_a_late_report_has_told_the_failure(self):
        # The gate's watchdog cuts an attempt that takes too long. The wait for a late report is the last thing a
        # failed launch does: the report on disk and the log have the failure before it, in each arm.
        # The late look says when it begins (a caller script, then the real look), and the run is cut there: the
        # look then waits far longer than this test, so the run cannot end by itself.
        late = {**self.env, "CMUX_FRESH_SMOKE_CRASH_EVIDENCE_WAIT_SECONDS": "600"}
        begins = "the late look begins"
        caller = ("import importlib.util, sys\n"
                  f"spec = importlib.util.spec_from_file_location('smoke', {str(SCRIPT)!r})\n"
                  "smoke = importlib.util.module_from_spec(spec); spec.loader.exec_module(smoke)\n"
                  "real_look = smoke.late_crash_reports\n"
                  f"smoke.late_crash_reports = lambda *a, **k: smoke.log({begins!r}) or real_look(*a, **k)\n"
                  "sys.exit(smoke.main(sys.argv[1:]))\n")
        for mode, arms, arm, told in (("crash", (), None, "FAIL: the app exited"),
                                      ("sync-crash", ("--arms", "empty,seeded", "--seeded-seconds", "0"), "seeded",
                                       "FAIL: seeded home: the app exited")):
            with self.subTest(mode=mode):
                app, out = make_app(self.dir / f"cut-{mode}", mode), self.dir / f"out-cut-{mode}"
                harness = subprocess.Popen([sys.executable, "-c", caller, "--app", str(app), "--out", str(out),
                                            "--seconds", "0", "--startup-timeout", "10", *arms],
                                           env=late, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, stdin=subprocess.DEVNULL)
                lines, before_the_look = [], None
                try:
                    for line in harness.stdout:
                        if line.startswith(begins) and before_the_look is None:
                            before_the_look = list(lines)
                            harness.terminate()
                        lines.append(line)
                    status = harness.wait(timeout=60)
                finally:
                    if harness.poll() is None:
                        harness.kill()
                    harness.stdout.close()
                output = "".join(lines)
                self.assertIsNotNone(before_the_look, f"the late look did not begin:\n{output}")
                self.assertTrue(any(line.startswith(told) for line in before_the_look),
                                f"the failure was not told before the late look began:\n{output}")
                self.assertEqual(status, 128 + signal.SIGTERM, output)
                report = json.loads((out / "report.json").read_text())
                self.assertEqual((report["verdict"], report["exit"], report.get("arm"), report["crash_reports_late"]),
                                 ("fail", -6, arm, []), output)
                self.assertRegex(report["failures"][0], r"the app exited \(signal 6\)")
                self.assert_cleaned_up(report)
                # The gate gives a cut attempt the status 124 and reads this report: it is that attempt's crash.
                gate = gate_verdicts()
                self.assertEqual(gate.attempt_result(124, report), gate.CRASH, report)

    def test_a_crash_stays_a_crash_when_its_crash_reports_cannot_be_read(self):
        # The verdict of an app that ended is its end. A report folder or a report that cannot be read must not make
        # that launch a cannot-run, in either arm (LOOKS: how many looks at the folder still work).
        refuse = ("looks = []\n"
                  "def refuse(*_a, **_k):\n"
                  "    looks.append(1)\n"
                  "    if len(looks) > LOOKS:\n"
                  "        raise OSError('no reports today')\n"
                  "    return []\n"
                  "smoke.crash_reports = refuse")
        for mode, arms, arm, looks in (("crash", (), None, 0),
                                       ("sync-crash", ("--arms", "empty,seeded", "--seeded-seconds", "0"), "seeded", 1)):
            with self.subTest(mode=mode):
                status, output, report = self.run_smoke(mode, "--seconds", "0", "--startup-timeout", "10", *arms,
                                                        setup=refuse.replace("LOOKS", str(looks)))
                self.assertEqual(status, smoke.FAIL, output)
                self.assertEqual((report["verdict"], report["exit"], report.get("arm"), report["crash_reports"]),
                                 ("fail", -6, arm, []), output)
                self.assertIn("crash reports could not be read: OSError: no reports today", output)
                self.assertRegex(output, r"FAIL: (seeded home: )?the app exited \(signal 6\)")
                verdicts = gate_verdicts()
                self.assertEqual(verdicts.attempt_result(status, report), verdicts.CRASH)
                self.assert_cleaned_up(report)

    def test_a_crash_of_another_runs_copy_between_the_two_arms_never_fails_the_seeded_arm(self):
        # The first arm gives the defaults lock back before the seeded arm takes it. Another run of a copy with the
        # same name can launch and crash in between, and macOS writes that report while the seeded launch is up: its
        # process was started after the first arm ended, but before the seeded launch was.
        report_path = self.dir / "diagnostics" / "stub-2026-11-11-000000.ips"
        between = ("seed = smoke.seed_cookie_sync_home\n"
                   "def seed_after_another_run(home, bundle_id):\n"
                   "    import json, subprocess, sys, time\n"
                   "    at = time.time()\n"
                   "    now = time.strftime('%Y-%m-%d %H:%M:%S', time.gmtime(at)) + ('%.4f' % (at % 1))[1:] + ' +0000'\n"
                   "    body = {'pid': 4190005, 'parentPid': 1, 'procLaunch': now, 'captureTime': now,\n"
                   "            'procPath': '/tmp/*/Stub healthy.app/Contents/MacOS/stub'}\n"
                   "    writer = ('import os, sys, time\\n'\n"
                   "              'deadline = time.time() + 60\\n'\n"
                   "              'while time.time() < deadline and not os.path.exists(sys.argv[1]):\\n'\n"
                   "              '    time.sleep(0.05)\\n'\n"
                   "              'os.makedirs(os.path.dirname(sys.argv[2]), exist_ok=True)\\n'\n"
                   "              'open(sys.argv[2] + \".part\", \"w\").write(sys.argv[3])\\n'\n"
                   "              'os.replace(sys.argv[2] + \".part\", sys.argv[2])\\n')\n"
                   "    subprocess.Popen([sys.executable, '-c', writer, str(home / 'stub-report.json'),\n"
                   f"                      {str(report_path)!r}, json.dumps({{'app_name': 'stub'}}) + '\\n' + json.dumps(body)],\n"
                   "                     cwd='/', start_new_session=True)\n"
                   "    time.sleep(2.2)\n"
                   "    return seed(home, bundle_id)\n"
                   "smoke.seed_cookie_sync_home = seed_after_another_run\n"
                   # The seeded launch stays up until that report is there (the watch's end is else its Home).
                   "watch = smoke.watch\n"
                   "def watch_until_the_report(*args, **kwargs):\n"
                   "    import os, time\n"
                   "    seen = watch(*args, **kwargs)\n"
                   "    deadline = time.time() + 60\n"
                   "    while kwargs.get('seed') is not None and time.time() < deadline \\\n"
                   f"            and not os.path.exists({str(report_path)!r}):\n"
                   "        time.sleep(0.05)\n"
                   "    return seen\n"
                   "smoke.watch = watch_until_the_report")
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10",
                                                "--arms", "empty,seeded", "--seeded-seconds", "0", setup=between)
        self.assertEqual(status, smoke.PASS, output)
        arm = report["arms"]["seeded"]
        self.assertEqual((arm["verdict"], arm["crash_reports"]), ("pass", []), output)
        self.assertEqual([Path(found).name for found in arm["crash_reports_not_counted"]], [report_path.name])
        self.assertRegex(output, r"is not counted for the seeded launch: its process died at [0-9:]+Z, "
                                 r"[0-9.]+s before this launch started")
        self.assert_cleaned_up(report)

    def test_only_a_launch_whose_app_ended_waits_for_a_late_report(self):
        # A pass, and a failure of an app that stayed up (no Home), must not get slower: no crash, no report to come.
        # The late look itself says when it runs (no clock): it does for an app that ended, and only for that.
        # The evidence wait is far longer than run_smoke's bound: a wait for a report in ANY other place stops there.
        told = "smoke.late_crash_reports = lambda *a, **k: smoke.log('the late look ran') or []"
        long_wait = {**self.env, "CMUX_FRESH_SMOKE_CRASH_EVIDENCE_WAIT_SECONDS": "600"}
        for mode, verdict, looked in (("healthy", "pass", False), ("no-home", "fail", False), ("crash", "fail", True)):
            with self.subTest(mode=mode):
                status, output, report = self.run_smoke(mode, "--seconds", "0", "--startup-timeout", "3",
                                                        env=long_wait, setup=told)
                self.assertEqual(report["verdict"], verdict, output)
                self.assertEqual("the late look ran" in output, looked, output)
                self.assertEqual(report.get("crash_reports_late", []), [])

    def test_a_crash_report_of_another_builds_launch_never_fails_a_healthy_first_arm(self):
        # Fleet builds all have one executable name, so the name and the file's time also match a crash of another
        # tagged build on the same host. The report says whose it is: another pid, another copy of the app.
        status, output, report = self.run_smoke("other-report", "--seconds", "0", "--startup-timeout", "20")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual((report["verdict"], report["crash_reports"]), ("pass", []))
        self.assertEqual([Path(found).name for found in report["crash_reports_not_counted"]], ["stub-2026-11-11-000000.ips"])
        # One read tells the owner whose crash it was: the report's name, its process and that process's app.
        self.assertIn("note: crash report stub-2026-11-11-000000.ips is not counted for this launch: it is of pid 4190001 "
                      "at /private/tmp/cmux-fresh-other00/app/Stub capfeedface00.app/Contents/MacOS/stub, "
                      "not this run's copy of the app", output)
        out = self.dir / f"out-other-report-{self.runs}"
        self.assertTrue((out / "not-counted" / "stub-2026-11-11-000000.ips").is_file())
        self.assertFalse((out / "stub-2026-11-11-000000.ips").exists())
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.PASS)
        self.assert_cleaned_up(report)

    def test_a_crash_report_that_names_no_process_is_no_crash_alone_in_either_arm(self):
        # Such a report says nothing of whose it is: any app with this executable name on the host can have written
        # it. Both homes' launches are healthy, so the run passes; the report is said and kept, never counted.
        status, output, report, out = self.seeded("blank-report")
        self.assertEqual(status, smoke.PASS, output)
        arm = report["arms"]["seeded"]
        self.assertEqual((report["verdict"], report["arm"], arm["verdict"]), ("pass", "empty", "pass"), output)
        for launch, said in ((report, "this launch"), (arm, "the seeded launch")):
            self.assertEqual(launch["crash_reports"], [])
            self.assertEqual([Path(found).name for found in launch["crash_reports_not_counted"]],
                             ["stub-2026-11-11-000000.ips"])
            self.assertIn(f"stub-2026-11-11-000000.ips is not counted for {said}: it names no process", output)
        self.assertTrue((out / "not-counted" / "stub-2026-11-11-000000.ips").is_file())
        self.assertFalse((out / "stub-2026-11-11-000000.ips").exists())
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.PASS)
        self.assert_cleaned_up(report)

    def test_a_report_of_no_process_is_evidence_of_a_launch_whose_app_ended(self):
        # The end of the app is the crash verdict; the report beside it is kept as its evidence.
        status, output, report = self.run_smoke("blank-crash", "--seconds", "3", "--startup-timeout", "5")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["exit"]), ("fail", -6))
        self.assertEqual([Path(found).name for found in report["crash_reports"]], ["stub-2026-11-11-000000.ips"])
        self.assertEqual(report["crash_reports_not_counted"], [])
        self.assertTrue((self.dir / f"out-blank-crash-{self.runs}" / "stub-2026-11-11-000000.ips").is_file())
        self.assert_cleaned_up(report)

    def test_a_report_that_is_read_while_it_is_written_is_read_again(self):
        # Its head alone names no process. A second later its body does: this launch's. It still fails the launch.
        status, output, report = self.run_smoke("torn-report", "--seconds", "0", "--startup-timeout", "20")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["exit"]), ("fail", None))
        self.assertEqual([Path(found).name for found in report["crash_reports"]], ["stub-2026-11-11-000000.ips"])
        self.assertEqual(report["crash_reports_not_counted"], [])
        self.assert_cleaned_up(report)

    def test_a_crash_report_of_the_first_arms_own_launch_fails_it_as_before(self):
        # home-report: a detached process whose program is under the run's HOME, not in the app copy. It is of this
        # run (nothing else writes under the run's private root), so it counts, as it did before the filter.
        for mode in ("first-report", "home-report"):
            with self.subTest(mode=mode):
                status, output, report = self.run_smoke(mode, "--seconds", "0", "--startup-timeout", "20")
                self.assertEqual(status, smoke.FAIL, output)
                self.assertEqual((report["verdict"], report["exit"]), ("fail", None))
                self.assertEqual([Path(found).name for found in report["crash_reports"]], ["stub-2026-11-11-000000.ips"])
                self.assertEqual(report["crash_reports_not_counted"], [])
                self.assertEqual(report["failures"], ["crash report: stub-2026-11-11-000000.ips"])
                self.assertTrue((self.dir / f"out-{mode}-{self.runs}" / "stub-2026-11-11-000000.ips").is_file())
                verdicts = gate_verdicts()
                self.assertEqual(verdicts.attempt_result(status, report), verdicts.CRASH)
                self.assert_cleaned_up(report)
                (self.dir / "diagnostics" / "stub-2026-11-11-000000.ips").unlink()

    def test_a_report_of_a_process_that_died_before_the_launch_started_is_not_of_it(self):
        app = self.dir / "root" / "app" / "cmux NEXT.app"
        (app / "Contents" / "MacOS").mkdir(parents=True)
        helper = str(app / "Contents" / "Resources" / "bin" / "cmux-tui")
        started = 1794387600.0  # 2026-11-11 09:00:00 UTC: every earlier launch of the run was stopped by then

        def ips(name: str, header: dict, **body) -> Path:
            found = self.dir / f"{name}.ips"
            found.write_text(json.dumps({"app_name": "cmux", **header}) + "\n" + json.dumps(body, indent=2) + "\n")
            return found

        def why(found: Path, pid: int = 200) -> str | None:
            return smoke.not_of_launch(found, pid, app, frozenset({100}), started)

        orphan = {"pid": 300, "parentPid": 1, "procPath": helper}
        # The time the process died: the body's captureTime as written, else the header's timestamp, which macOS
        # writes to the whole second (the second value is how exact the time is).
        self.assertEqual(smoke.crash_report_time(ips("exact", {"timestamp": "2026-11-11 08:59:58.00 +0000"},
                                                     captureTime="2026-11-11 08:59:58.7500 +0000", **orphan)),
                         (started - 1.25, 0.0))
        self.assertEqual(smoke.crash_report_time(ips("zone", {}, captureTime="2026-11-11 00:59:58.7500 -0800", **orphan)),
                         (started - 1.25, 0.0))
        self.assertEqual(smoke.crash_report_time(ips("header", {"timestamp": "2026-11-11 08:59:58.00 +0000"}, **orphan)),
                         (started - 2, 1.0))
        self.assertIsNone(smoke.crash_report_time(ips("no-time", {}, **orphan)))
        self.assertIsNone(smoke.crash_report_time(ips("bad-time", {"timestamp": "yesterday"}, captureTime=7, **orphan)))
        self.assertIsNone(smoke.crash_report_time(self.dir / "gone.ips"))
        # Not counted: an orphan helper of this run's app copy that died before the launch started, and a report
        # that names this launch's pid but an earlier time (the pid of a process that is gone).
        self.assertIn("before this launch started", why(ips("early", {}, captureTime="2026-11-11 08:59:59.9990 +0000", **orphan)))
        self.assertIn("before this launch started",
                      why(ips("early-own", {}, captureTime="2026-11-11 08:59:50.0000 +0000", pid=200, parentPid=1, procPath=helper)))
        self.assertIn("before this launch started", why(ips("early-header", {"timestamp": "2026-11-11 08:59:58.00 +0000"}, **orphan)))
        half = self.dir / "half.ips"
        half.write_text(json.dumps({"app_name": "cmux", "timestamp": "2026-11-11 08:59:50.00 +0000"}) + '\n{\n  "pid" : 3')
        self.assertIn("before this launch started", why(half))
        # Counted, as before: the same orphan when it died after the launch started, when the report says no time,
        # and when a whole-second time can still be after the start.
        self.assertIsNone(why(ips("late", {}, captureTime="2026-11-11 09:00:00.0010 +0000", **orphan)))
        self.assertIsNone(why(ips("no-time", {}, **orphan)))
        self.assertIsNone(why(ips("same-second", {"timestamp": "2026-11-11 08:59:59.00 +0000"}, **orphan)))
        self.assertIsNone(smoke.not_of_launch(ips("no-start", {}, captureTime="2026-11-11 08:00:00.0000 +0000", **orphan),
                                              200, app, frozenset({100})))
        # The older text format.
        text = self.dir / "old.crash"
        text.write_text(f"Process:               cmux-tui [300]\nPath:                  {helper}\n"
                        "Date/Time:             2026-11-11 08:59:58.750 +0000\nParent Process:        launchd [1]\n")
        self.assertEqual(smoke.crash_report_time(text), (started - 1.25, 0.0))
        self.assertIn("before this launch started", why(text))

    def test_a_report_of_a_process_that_was_started_before_the_launch_is_not_of_it(self):
        # A process of an earlier launch that died AFTER this launch started (the run did not find it, or macOS
        # took the time of death late): the time it was started says whose it is.
        app = self.dir / "root" / "app" / "cmux NEXT.app"
        (app / "Contents" / "MacOS").mkdir(parents=True)
        helper = str(app / "Contents" / "Resources" / "bin" / "cmux-tui")
        started = 1794387600.0  # 2026-11-11 09:00:00 UTC

        def ips(name: str, **body) -> Path:
            found = self.dir / f"{name}.ips"
            found.write_text(json.dumps({"app_name": "cmux"}) + "\n" + json.dumps(body, indent=2) + "\n")
            return found

        def why(found: Path) -> str | None:
            return smoke.not_of_launch(found, 200, app, frozenset({100}), started)

        late = {"pid": 300, "parentPid": 1, "procPath": helper, "captureTime": "2026-11-11 09:00:04.0000 +0000"}
        self.assertEqual(smoke.crash_report_launch_time(ips("born", procLaunch="2026-11-11 08:59:20.5000 +0000", **late)),
                         started - 39.5)
        self.assertIsNone(smoke.crash_report_launch_time(ips("unborn", **late)))
        self.assertIsNone(smoke.crash_report_launch_time(ips("bad", procLaunch=12, **late)))
        self.assertRegex(why(ips("earlier", procLaunch="2026-11-11 08:59:20.5000 +0000", **late)),
                         r"its process was started at 08:59:20Z, 39\.5s before this launch started")
        # Counted, as before: started after the launch did, or the report does not say when.
        self.assertIsNone(why(ips("ours", procLaunch="2026-11-11 09:00:01.0000 +0000", **late)))
        self.assertIsNone(why(ips("silent", **late)))
        self.assertIsNone(smoke.not_of_launch(ips("no-start", procLaunch="2026-11-11 08:00:00.0000 +0000", **late),
                                              200, app, frozenset({100})))
        text = self.dir / "old.crash"
        text.write_text(f"Process:               cmux-tui [300]\nPath:                  {helper}\n"
                        "Date/Time:             2026-11-11 09:00:04.000 +0000\n"
                        "Launch Time:           2026-11-11 08:59:20.500 +0000\nParent Process:        launchd [1]\n")
        self.assertEqual(smoke.crash_report_launch_time(text), started - 39.5)
        self.assertIn("was started at 08:59:20Z", why(text))

    def test_a_seed_that_cannot_be_made_leaves_the_arm_cannot_run(self):
        (self.defaults_dir / f"{BUNDLE}.plist").write_bytes(b"account defaults")
        refuse = "def refuse(*_a, **_k):\n    raise RuntimeError('no seed today')\nsmoke.seed_cookie_sync_home = refuse"
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10",
                                                "--arms", "empty,seeded", "--seeded-seconds", "0", setup=refuse)
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual((report["verdict"], report["arm"]), ("pass", "empty"))
        arm = report["arms"]["seeded"]
        self.assertEqual((arm["verdict"], arm["reason"]), ("cannot-run", "RuntimeError: no seed today"))
        self.assertNotIn("pid", arm)
        self.assertIn("seeded-home arm CANNOT RUN: RuntimeError: no seed today; the first arm's verdict stands", output)
        self.assertEqual((self.defaults_dir / f"{BUNDLE}.plist").read_bytes(), b"account defaults")
        self.assert_cleaned_up(report)

    def test_a_fault_of_the_seeded_arm_itself_is_never_a_crash_on_both_attempts_too(self):
        # The post-publish smoke takes a build back from the feed when it crashed on both attempts. A fault of this
        # tool in the seeded arm (the seed cannot be made, its folder cannot be written, the app cannot be started,
        # the watch breaks) is not a crash of the app: each attempt passes on its first arm, says that the seeded
        # arm could not run, and two such attempts are a pass, so nothing is rolled back.
        wrap = "make = smoke.seed_cookie_sync_home\ndef seed(home, *a, **k):\n{body}\nsmoke.seed_cookie_sync_home = seed"
        faults = {
            "the seed tool refuses": (
                "def refuse(*_a, **_k):\n    raise RuntimeError('no seed today')\nsmoke.seed_cookie_sync_home = refuse",
                r"^RuntimeError: no seed today$", False),
            "a file is where the seed's folder must be": (
                wrap.format(body="    (home / '.config').write_text('not a folder')\n    return make(home, *a, **k)"),
                r"^(NotADirectoryError|FileExistsError): .*\.config", False),
            "the app cannot be started": (
                "import subprocess\nreal, launches = subprocess.Popen, []\n"
                "def popen(*a, **k):\n"
                "    argv = a[0] if a else k.get('args')\n"
                "    if isinstance(argv, list) and '/Contents/MacOS/' in str(argv[0]):\n"
                "        launches.append(argv)\n"
                "        if len(launches) == 2:\n"
                "            raise OSError(8, 'Exec format error')\n"
                "    return real(*a, **k)\n"
                "subprocess.Popen = popen",
                r"^OSError: \[Errno 8\] Exec format error$", False),
            "the watch of the seeded launch breaks": (
                "real = smoke.watch\n"
                "def watch(*a, **k):\n"
                "    if k.get('seed') is not None:\n"
                "        raise RuntimeError('the watch broke')\n"
                "    return real(*a, **k)\n"
                "smoke.watch = watch",
                r"^RuntimeError: the watch broke$", True),
        }
        if os.geteuid() != 0:  # root writes a folder of any mode
            faults["the seeded home is not writable"] = (
                wrap.format(body="    os.chmod(home, 0o500)\n    try:\n        return make(home, *a, **k)\n"
                                 "    finally:\n        os.chmod(home, 0o700)").replace("make =", "import os\nmake =", 1),
                r"^PermissionError: \[Errno 13\] .*\.config", False)
        verdicts = gate_verdicts()
        (self.defaults_dir / f"{BUNDLE}.plist").write_bytes(b"account defaults")
        for name, (setup, reason, started) in faults.items():
            with self.subTest(fault=name):
                attempts = []
                for _attempt in (1, 2):
                    status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10",
                                                            "--arms", "empty,seeded", "--seeded-seconds", "0",
                                                            setup=setup)
                    self.assertEqual(status, smoke.PASS, output)
                    self.assertEqual((report["verdict"], report["arm"]), ("pass", "empty"), output)
                    arm = report["arms"]["seeded"]
                    self.assertEqual(arm["verdict"], "cannot-run", output)
                    self.assertRegex(arm["reason"], reason)
                    self.assertIn("==> seeded-home arm CANNOT RUN: ", output)
                    self.assertNotIn("FAIL", output)
                    # The seeded app, when the fault came after its start, is stopped as the first arm's is.
                    self.assertEqual("pid" in arm, started, arm)
                    if started:
                        self.assertFalse(smoke.alive(arm["pid"]), "the seeded app outlived the run")
                    self.assertEqual((self.defaults_dir / f"{BUNDLE}.plist").read_bytes(), b"account defaults")
                    self.assert_cleaned_up(report)
                    self.assertEqual(verdicts.attempt_result(status, report), verdicts.PASS)
                    attempts.append((status, report))
                self.assertEqual(verdicts.verdict(attempts), verdicts.PASS)

    def test_a_seeded_crash_stays_a_crash_when_its_evidence_cannot_be_kept(self):
        refuse = "def refuse(*_a, **_k):\n    raise RuntimeError('no evidence today')\nsmoke.explain = refuse"
        status, output, report = self.run_smoke("sync-crash", "--seconds", "0", "--startup-timeout", "10",
                                                "--arms", "empty,seeded", "--seeded-seconds", "0", setup=refuse)
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["arm"], report["exit"]), ("fail", "seeded", -6))
        self.assertIn("the seeded launch's evidence is not complete: RuntimeError: no evidence today", output)
        self.assertIn("FAIL: seeded home: the app exited", output)
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.CRASH)
        self.assert_cleaned_up(report)

    def test_a_seeded_crash_stays_a_crash_when_the_evidence_and_its_warning_both_fail(self):
        # As a log that went away while the evidence was told: the arm's verdict was a failure before that.
        refuse = ("def refuse(*_a, **_k):\n    raise RuntimeError('no evidence today')\nsmoke.explain = refuse\n"
                  "say = smoke.log\n"
                  "def log(message):\n"
                  "    if message.startswith('warning: the seeded launch'):\n"
                  "        raise BrokenPipeError('the log went away')\n"
                  "    say(message)\n"
                  "smoke.log = log")
        status, output, report = self.run_smoke("sync-crash", "--seconds", "0", "--startup-timeout", "10",
                                                "--arms", "empty,seeded", "--seeded-seconds", "0", setup=refuse)
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["arm"], report["exit"]), ("fail", "seeded", -6))
        self.assertEqual(report["arms"]["seeded"]["verdict"], "fail")
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.CRASH)
        self.assert_cleaned_up(report)

    def test_a_first_arm_crash_stays_a_crash_when_its_evidence_cannot_be_kept(self):
        refuse = "def refuse(*_a, **_k):\n    raise OSError('no evidence today')\nsmoke.explain = refuse"
        status, output, report = self.run_smoke("crash", "--seconds", "0", "--startup-timeout", "10", setup=refuse)
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["exit"]), ("fail", -6))
        self.assertIn("this launch's evidence is not complete: OSError: no evidence today", output)
        self.assertIn("FAIL: the app exited", output)
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.CRASH)
        self.assert_cleaned_up(report)

    def test_a_seeded_app_that_stays_up_without_home_fails_the_run_but_is_no_crash(self):
        status, output, report, _out = self.seeded("seeded-no-home")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["arm"], report["exit"]), ("fail", "seeded", None))
        self.assertRegex(report["failures"][0], r"^seeded home: Home did not render within \d+s")
        self.assertEqual(report["arms"]["empty"]["verdict"], "pass")
        # A live app is not a launch crash: the publish gate calls this attempt cannot-run and holds nothing.
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(status, report), verdicts.CANNOT_RUN)
        self.assert_cleaned_up(report)

    def test_a_run_stopped_in_the_seeded_arm_stops_that_app_and_puts_the_defaults_back(self):
        # What the gate's watchdog does to an attempt that takes too long: SIGTERM to the harness.
        (self.defaults_dir / f"{BUNDLE}.plist").write_bytes(b"account defaults")
        app, out = make_app(self.dir / "run-1", "healthy"), self.dir / "out-stopped"
        harness = subprocess.Popen([sys.executable, str(SCRIPT), "--app", str(app), "--out", str(out), "--seconds", "0",
                                    "--startup-timeout", "10", "--arms", "empty,seeded", "--seeded-seconds", "60"],
                                   env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, stdin=subprocess.DEVNULL)
        lines = []
        try:
            for line in harness.stdout:
                lines.append(line)
                if line.startswith("ok: the cookie sync read the seeded store"):
                    harness.terminate()
            status = harness.wait(timeout=60)
        finally:
            if harness.poll() is None:
                harness.kill()
            harness.stdout.close()
        output = "".join(lines)
        self.assertEqual(status, 128 + signal.SIGTERM, output)
        report = json.loads((out / "report.json").read_text())
        # The report on disk is the first arm's pass; the seeded arm reached no verdict.
        self.assertEqual((report["verdict"], report["arm"]), ("pass", "empty"))
        arm = report["arms"]["seeded"]
        self.assertEqual(arm["verdict"], "not-run")
        self.assertFalse(smoke.alive(arm["pid"]), "the seeded launch outlived the stopped run")
        self.assertEqual((self.defaults_dir / f"{BUNDLE}.plist").read_bytes(), b"account defaults")
        verdicts = gate_verdicts()
        self.assertEqual(verdicts.attempt_result(124, report), verdicts.CANNOT_RUN)
        self.assert_cleaned_up(report)

    def test_a_healthy_launch_that_the_gate_cuts_is_never_a_crash_for_the_gate(self):
        # The gate reads a cut attempt (status 124) by its report. A healthy app that the harness itself stops at
        # the cut must leave no evidence of an end: `exit` and the crash reports are only what the watch saw while
        # the app ran, and the stop at the cut writes nothing of the app into the report. In each phase of each arm.
        verdicts = gate_verdicts()
        cuts = (("==> fresh-home launch of", ("--seconds", "60")),
                ("ok: Home rendered in a visible window", ("--seconds", "60")),
                ("==> seeded-home launch of", ("--seconds", "0", "--seeded-seconds", "60")),
                ("ok: the cookie sync read the seeded store", ("--seconds", "0", "--seeded-seconds", "60")))
        for name, (cut_at, extra) in enumerate(cuts):
            with self.subTest(cut_at=cut_at):
                app, out = make_app(self.dir / f"cut-healthy-{name}", "healthy"), self.dir / f"out-cut-healthy-{name}"
                harness = subprocess.Popen([sys.executable, str(SCRIPT), "--app", str(app), "--out", str(out),
                                            "--startup-timeout", "10", "--arms", "empty,seeded", *extra],
                                           env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, stdin=subprocess.DEVNULL)
                lines = []
                try:
                    for line in harness.stdout:
                        lines.append(line)
                        if line.startswith(cut_at):
                            harness.terminate()
                    status = harness.wait(timeout=60)
                finally:
                    if harness.poll() is None:
                        harness.kill()
                    harness.stdout.close()
                output = "".join(lines)
                self.assertEqual(status, 128 + signal.SIGTERM, output)
                report = json.loads((out / "report.json").read_text())
                self.assertIsNone(report.get("exit"), output)
                self.assertFalse(report.get("crash_reports") or report.get("run_exceptions"), output)
                self.assertNotEqual(report.get("verdict"), "fail", output)
                self.assertEqual(verdicts.attempt_result(124, report), verdicts.CANNOT_RUN, report)
                self.assertEqual(verdicts.verdict([(124, report), (124, report)]), verdicts.CANNOT_RUN, report)
                for pid in (report.get("pid"), ((report.get("arms") or {}).get("seeded") or {}).get("pid")):
                    self.assertFalse(pid and smoke.alive(pid), "an app outlived the stopped run")
                self.assert_cleaned_up(report)

    # The daemon check (--daemon: the publish gate asks for it, the post-publish smoke does not). A NEXT build whose
    # daemon (cmux-tui) is dead shows Home and takes no key: the app stays up, so the watch of the app's process
    # alone said PASS for it.
    CONNECTED = {"state": "connected", "failure": None}
    DISCONNECTED = {"state": "disconnected", "failure": None}

    def test_computer_use_off_or_unreadable_fails_the_fresh_home(self):
        for reply, state in (({"mode": "off"}, "off"), ({"unexpected": {}}, "error")):
            with self.subTest(reply=reply):
                status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10",
                                                        "--daemon", computer_use={"empty": [0, reply]})
                self.assertEqual(status, smoke.FAIL, output)
                self.assertEqual(report["computer_use"]["state"], state)
                self.assertIn("Computer Use:", report["failures"][0])

    def test_computer_use_permission_missing_passes_but_a_reason_naming_remote_fails_the_seeded_arm(self):
        args = ("--seconds", "0", "--startup-timeout", "10", "--arms", "empty,seeded", "--seeded-seconds", "0", "--daemon")
        denied = [1, {"code": "computer_use_unavailable", "message": "Screen Recording permission is not granted"}]
        status, output, report = self.run_smoke("healthy", *args, computer_use={"empty": denied})
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["computer_use"], {"state": "unavailable", "reason": denied[1]["message"]})
        self.assertEqual(report["arms"]["seeded"]["computer_use"]["state"], "ready")
        legacy = [1, {"code": "computer_use_unavailable", "message": "cmux Remote needs Screen Recording permission"}]
        status, output, report = self.run_smoke("healthy", *args, computer_use={"seeded": legacy})
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual(report["arm"], "seeded")
        self.assertEqual(report["arms"]["empty"]["computer_use"]["state"], "ready")
        self.assertEqual(report["computer_use"], report["arms"]["seeded"]["computer_use"])
        self.assertEqual(report["failures"], [f"seeded home: Computer Use: {legacy[1]['message']}"])

    def test_a_daemon_that_is_not_connected_when_the_watch_ends_fails_the_launch(self):
        verdicts = gate_verdicts()
        status, output, report = self.run_smoke("healthy@down", "--seconds", "0", "--startup-timeout", "10", "--daemon")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual(report["verdict"], "fail")
        self.assertIsNone(report["exit"])  # the app is up: only its word on the daemon fails the launch
        self.assertIsNotNone(report["rendered_at"])
        self.assertEqual(report["daemon"], [self.DISCONNECTED, self.DISCONNECTED])
        self.assertRegex(report["failures"][0],
                         r"daemon .* not connected .*\(disconnected\) and at the next read \(disconnected\)")
        self.assertEqual(report["daemon_down"], report["failures"][0])
        self.assertIn("FAIL: the app's daemon", output)
        self.assertEqual(output.count("daemon: disconnected\n"), 2, output)
        self.assert_cleaned_up(report)
        # For the publish gate it is evidence as the app's end is: one attempt holds nothing, both hold the build.
        self.assertEqual(verdicts.attempt_result(1, report, True), verdicts.CRASH)
        self.assertEqual(verdicts.attempt_result(124, report, True), verdicts.CRASH)
        self.assertEqual(verdicts.verdict([(1, report)], daemon=True), verdicts.CANNOT_RUN)
        self.assertEqual(verdicts.verdict([(1, report), (1, report)], daemon=True), verdicts.CRASH)
        # And for a caller that does not ask (the post-publish smoke's verdict) it is no crash.
        self.assertEqual(verdicts.verdict([(1, report), (1, report)]), verdicts.CANNOT_RUN)

    def daemon_of_another_launch(self, session: str) -> subprocess.Popen:
        """A live app daemon of SESSION whose program is not in the run's app copy: another launch's."""
        program = self.dir / f"other-{session}" / "cmux-tui"
        program.parent.mkdir()
        os.symlink(sys.executable, program)
        other = subprocess.Popen([str(program), "-c", "import time; time.sleep(600)", "--headless", "--session",
                                  session, "--socket", "s"])
        self.addCleanup(other.wait)
        self.addCleanup(other.kill)
        # How a daemon failure names it. The program is all before the first option: for this stand-in, Python's
        # own -c and its text too (the real daemon's first argument is --headless).
        other.said = f"pid {other.pid} {program} -c import time; time.sleep(600) ({session})"
        return other

    def test_a_connected_daemon_that_is_not_of_this_launch_is_not_judged_and_is_no_pass_for_the_gate(self):
        # The daemon's socket is the account's, by session, not the home's (FOUND 5): with an installed build of the
        # same channel live, the launched app gets THAT daemon, and "connected" says nothing of this build's.
        verdicts = gate_verdicts()
        self.daemon_of_another_launch(f"cmux-app-stub-{self.dir.name}")
        status, output, report = self.run_smoke("healthy@other", "--seconds", "0", "--startup-timeout", "10", "--daemon")
        self.assertEqual(status, smoke.PASS, output)  # the launch itself passed; what a caller makes of the mark is its
        self.assertEqual(report["daemon"], [{**self.CONNECTED, "of_launch": False}])
        self.assertIsNone(report["daemon_down"])
        self.assertIsNone(report["computer_use"])
        self.assertIn("\ndaemon: not judged (not of this launch)\n", output)
        self.assertNotIn("daemon: connected", output)
        self.assert_cleaned_up(report)
        self.assertEqual(verdicts.attempt_result(0, report, True), verdicts.CANNOT_RUN)
        self.assertEqual(verdicts.attempt_result(0, report), verdicts.PASS)  # the post-publish smoke: as before
        # The seeded home's launch has the same rule, and the report says which home.
        status, output, report = self.run_smoke("healthy@other", "--seconds", "0", "--startup-timeout", "10", "--arms",
                                                "empty,seeded", "--seeded-seconds", "0", "--daemon")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["arms"]["seeded"]["daemon"], [{**self.CONNECTED, "of_launch": False}])
        self.assertEqual(output.count("daemon: not judged (not of this launch)\n"), 2, output)
        self.assertEqual(verdicts.attempt_result(0, report, True), verdicts.CANNOT_RUN)

    def test_a_daemon_failure_names_the_daemons_of_its_session_that_are_not_of_this_launch_or_none(self):
        # A reader of a held build must know at once whether another launch's daemon can be the cause.
        session = f"cmux-app-stub-{self.dir.name}"
        status, output, report = self.run_smoke("healthy@down", "--seconds", "0", "--startup-timeout", "10", "--daemon")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertTrue(report["daemon_down"].endswith(
            f"at the next read (disconnected); daemons of {session} that are not of this launch: none"), output)
        other = self.daemon_of_another_launch(session)
        stranger = self.daemon_of_another_launch(session + "-2")  # another session: not the launch's socket
        status, output, report = self.run_smoke("healthy@failed", "--seconds", "0", "--startup-timeout", "10", "--daemon")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertTrue(report["daemon_down"].endswith(
            f"did not start; daemons of {session} that are not of this launch: {other.said}"), output)
        self.assertEqual(report["daemon_down"], report["failures"][0])
        self.assertIn(f"FAIL: {report['daemon_down']}", output)
        # A launch with no daemon of its own (a dead daemon has no process) does not know its session: each app
        # session's daemons are named, with their session.
        status, output, report = self.run_smoke("healthy@down-other", "--seconds", "0", "--startup-timeout", "10", "--daemon")
        self.assertEqual(status, smoke.FAIL, output)
        said = report["daemon_down"].partition("; daemons of an app session that are not of this launch: ")[2]
        self.assertTrue(said, report["daemon_down"])
        # 3 at most are named, and a developer's Mac can have app daemons of its own.
        self.assertTrue({other.said, stranger.said} & set(said.split(", ")) or len(said.split(", ")) == 3, said)
        self.assert_cleaned_up(report)

    def test_a_daemon_that_is_connected_again_at_the_second_read_is_no_failure(self):
        # A reconnect in work when the watch ends: the app says "not connected" one time and "connected" the next.
        status, output, report = self.run_smoke("healthy@reconnects", "--seconds", "0", "--startup-timeout", "10",
                                                "--daemon")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report.get("daemon"), [self.DISCONNECTED, self.CONNECTED], output)
        self.assertIsNone(report["daemon_down"])
        self.assertIn("\ndaemon: disconnected\ndaemon: connected\n", output)
        self.assert_cleaned_up(report)

    def test_a_connected_daemon_is_read_one_time_and_adds_no_wait(self):
        env = {**self.env, "CMUX_FRESH_SMOKE_DAEMON_REREAD_SECONDS": "600"}  # a second read would end the run's bound
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10", "--arms",
                                                "empty,seeded", "--seeded-seconds", "0", "--daemon", env=env)
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report.get("daemon"), [self.CONNECTED], output)
        self.assertEqual(report["arms"]["seeded"]["daemon"], [self.CONNECTED])
        self.assertNotIn("the app's daemon", output)
        self.assertEqual(output.count("daemon: connected\n"), 2, output)  # each arm says what it read
        self.assert_cleaned_up(report)

    def test_a_daemon_failure_that_the_app_tells_fails_the_launch(self):
        status, output, report = self.run_smoke("healthy@failed", "--seconds", "0", "--startup-timeout", "10", "--daemon")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual(report["daemon"][-1], {"state": "failed", "failure": "cmux-tui did not start"})
        self.assertIn("cmux-tui did not start", report["daemon_down"])
        self.assertEqual(gate_verdicts().attempt_result(1, report, True), gate_verdicts().CRASH)
        self.assert_cleaned_up(report)

    def test_a_daemon_that_is_down_in_the_seeded_home_fails_the_run_as_that_arms_failure(self):
        verdicts = gate_verdicts()
        status, output, report = self.run_smoke("healthy@seeded-down", "--seconds", "0", "--startup-timeout", "10",
                                                "--arms", "empty,seeded", "--seeded-seconds", "0", "--daemon")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual(report["arm"], smoke.SEEDED)
        self.assertEqual(report["arms"]["empty"]["verdict"], "pass")
        self.assertEqual(report["arms"]["seeded"]["verdict"], "fail")
        self.assertEqual(report["pid"], report["arms"]["seeded"]["pid"])
        self.assertIsNone(report["exit"])
        self.assertEqual(report["daemon"], [self.DISCONNECTED, self.DISCONNECTED])
        self.assertRegex(report["daemon_down"], r"^the app's daemon .* not connected")
        self.assertEqual(report["failures"], [f"seeded home: {report['daemon_down']}"])
        self.assertEqual(report["arms"]["seeded"]["daemon_down"], report["daemon_down"])
        self.assertIn("FAIL: seeded home: the app's daemon", output)
        self.assertEqual(verdicts.attempt_result(1, report, True), verdicts.CRASH)
        self.assertEqual(verdicts.verdict([(1, report), (124, report)], daemon=True), verdicts.CRASH)
        self.assert_cleaned_up(report)

    def test_what_the_daemon_check_does_not_judge(self):
        verdicts = gate_verdicts()
        # A build whose snapshot has no word on the daemon (one from before the field): not judged.
        status, output, report = self.run_smoke("healthy@none", "--seconds", "0", "--startup-timeout", "10", "--daemon")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report.get("daemon"), [{"state": None, "failure": None}], output)
        self.assertIn("\ndaemon: not judged (no field)\n", output)  # said: a silence is not read as a pass
        # A launch that never showed Home fails as before and is no crash for the gate: the daemon is not read
        # (Home's render is the proof that it was connected one time).
        status, output, report = self.run_smoke("no-home@down", "--seconds", "0", "--startup-timeout", "3", "--daemon")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertIn("Home did not render", report["failures"][0])
        self.assertEqual(len(report["failures"]), 1)
        self.assertFalse(report.get("daemon") or report.get("daemon_down"), report)
        self.assertEqual(verdicts.attempt_result(1, report, True), verdicts.CANNOT_RUN)
        # A caller with its own ready state (scripts/cmux-next/idle_cpu.py: any visible window) has no such proof.
        visible = "lambda snap: smoke.visible_windows(snap) > 0"
        status, output, report = self.run_smoke("new-tab@down", "--seconds", "0", "--startup-timeout", "10", "--daemon",
                                                ready=visible)
        self.assertEqual(status, smoke.PASS, output)
        self.assertFalse(report.get("daemon") or report.get("daemon_down"), report)
        self.assert_cleaned_up(report)

    def test_without_daemon_the_app_is_not_asked_so_the_post_publish_smoke_says_what_it_said_before(self):
        # The post-publish smoke (nightly-next-launch-smoke.yml) and each other caller run the harness with no
        # --daemon. A rollback of a published build is not this check's to start: for them a build with a dead
        # daemon is what it was before the check, a pass, and the app gets no read more.
        verdicts = gate_verdicts()
        env = {**self.env, "CMUX_FRESH_SMOKE_DAEMON_REREAD_SECONDS": "600"}  # a second read would end the run's bound
        for mode in ("healthy@down", "healthy@failed"):
            with self.subTest(mode=mode):
                status, output, report = self.run_smoke(mode, "--seconds", "0", "--startup-timeout", "10", "--arms",
                                                        "empty,seeded", "--seeded-seconds", "0", env=env)
                self.assertEqual(status, smoke.PASS, output)
                self.assertEqual(report["verdict"], "pass")
                self.assertFalse(report.get("daemon") or report.get("daemon_down"), report)
                self.assertFalse(report["arms"]["seeded"].get("daemon") or report["arms"]["seeded"].get("daemon_down"))
                self.assertNotIn("daemon", output)
                self.assertEqual(verdicts.verdict([(status, report)]), verdicts.PASS)
                self.assert_cleaned_up(report)

    def test_a_launch_that_the_gate_cuts_while_the_daemon_is_read_again_is_never_a_crash_for_the_gate(self):
        # The app said "not connected" one time and the second read is still to come: that is no verdict. A cut
        # there (the gate's watchdog) leaves a report with no failure and no word that the daemon is down.
        verdicts = gate_verdicts()
        env = {**self.env, "CMUX_FRESH_SMOKE_DAEMON_REREAD_SECONDS": "600"}
        for name, mode in enumerate(("healthy@down", "healthy@seeded-down")):
            with self.subTest(mode=mode):
                app, out = make_app(self.dir / f"cut-daemon-{name}", mode), self.dir / f"out-cut-daemon-{name}"
                harness = subprocess.Popen([sys.executable, str(SCRIPT), "--app", str(app), "--out", str(out),
                                            "--startup-timeout", "10", "--arms", "empty,seeded", "--seconds", "0",
                                            "--seeded-seconds", "0", "--daemon"],
                                           env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, stdin=subprocess.DEVNULL)
                lines = []
                try:
                    for line in harness.stdout:
                        lines.append(line)
                        if line.startswith("daemon: disconnected"):
                            harness.terminate()
                    status = harness.wait(timeout=60)
                finally:
                    if harness.poll() is None:
                        harness.kill()
                    harness.stdout.close()
                output = "".join(lines)
                self.assertEqual(status, 128 + signal.SIGTERM, output)
                report = json.loads((out / "report.json").read_text())
                self.assertNotEqual(report.get("verdict"), "fail", output)
                self.assertFalse(report.get("daemon_down"), report)
                self.assertFalse(((report.get("arms") or {}).get("seeded") or {}).get("daemon_down"), report)
                self.assertEqual(verdicts.attempt_result(124, report, True), verdicts.CANNOT_RUN, report)
                self.assertEqual(verdicts.verdict([(124, report), (124, report)], daemon=True), verdicts.CANNOT_RUN, report)
                for pid in (report.get("pid"), ((report.get("arms") or {}).get("seeded") or {}).get("pid")):
                    self.assertFalse(pid and smoke.alive(pid), "an app outlived the stopped run")
                self.assert_cleaned_up(report)

    def test_an_app_that_never_reads_the_seeded_store_leaves_the_arm_not_run(self):
        status, output, report, _out = self.seeded("no-sync")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual((report["verdict"], report["arm"]), ("pass", "empty"))
        arm = report["arms"]["seeded"]
        self.assertEqual(arm["verdict"], "not-run")
        self.assertIn("did not read the seeded store", arm["reason"])
        self.assertIn("seeded-home arm NOT RUN", output)
        self.assert_cleaned_up(report)

    def test_an_app_whose_sync_kept_none_of_the_seeded_rows_leaves_the_arm_not_run(self):
        status, output, report, _out = self.seeded("empty-sync")
        self.assertEqual(status, smoke.PASS, output)
        arm = report["arms"]["seeded"]
        self.assertEqual((report["verdict"], report["arm"], arm["verdict"]), ("pass", "empty", "not-run"))
        self.assertEqual(arm["cookie_sync"]["scanned_hosts"], 0)
        self.assertIn("did not read the seeded store's rows", arm["reason"])
        self.assert_cleaned_up(report)

    def test_the_seeded_arm_is_not_run_after_a_first_arm_that_failed(self):
        status, output, report, _out = self.seeded("crash")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["arm"]), ("fail", "empty"))
        self.assertEqual(report["arms"]["seeded"], {"verdict": "not-run", "reason": "the first arm did not pass"})
        self.assertNotIn("seeded-home launch of", output)
        self.assert_cleaned_up(report)

    def test_the_arms_are_the_empty_home_alone_or_with_the_seeded_one(self):
        self.assertEqual(smoke.arms_asked("empty"), ("empty",))
        self.assertEqual(smoke.arms_asked("empty, seeded"), ("empty", "seeded"))
        for value in ("seeded", "seeded,empty", "empty,empty", "empty,real", ""):
            with self.assertRaises(Exception, msg=value):
                smoke.arms_asked(value)

    def test_a_stub_that_stays_up_without_home_fails(self):
        status, output, report = self.run_smoke("no-home", "--seconds", "0", "--startup-timeout", "3")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertIn("Home did not render", report["failures"][0])
        # The load at Home is of a Home that rendered: none here.
        self.assertIsInstance(report["host"]["load_at_launch"], float)
        self.assertIsNone(report["host"]["load_at_home"])
        self.assert_cleaned_up(report)

    def test_a_caller_ready_check_replaces_only_the_home_check(self):
        # scripts/cmux-next/idle_cpu.py: a fresh launch of feat opens a New Tab tab, not Home (cmux-ad m9, job
        # 857451d6: "Home did not render"). A caller's READY decides the window part; the nightly smoke keeps Home.
        status, output, report = self.run_smoke("new-tab", "--seconds", "0", "--startup-timeout", "3")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertIn("Home did not render", report["failures"][0])
        visible = "lambda snap: smoke.visible_windows(snap) > 0"
        status, output, report = self.run_smoke("new-tab", "--seconds", "0", "--startup-timeout", "10", ready=visible)
        self.assertEqual(status, smoke.PASS, output)
        self.assert_cleaned_up(report)
        # The frame mark still counts: a visible window with no first frame is not ready.
        status, output, report = self.run_smoke("no-home", "--seconds", "0", "--startup-timeout", "3", ready=visible)
        self.assertEqual(status, smoke.FAIL, output)
        self.assert_cleaned_up(report)

    def test_a_fresh_launch_with_the_first_run_page_over_home_passes(self):
        # Every NEXT Nightly since #33215 failed here as "Home did not render ... Home tab not selected" (cannot-run in
        # nightly_next_launch_smoke.py, so the job stayed green): the page covers Home and Home's pane has no selection.
        status, output, report = self.run_smoke("first-run", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["verdict"], "pass")
        self.assert_cleaned_up(report)
        # Without the app's mark the same parked pane is not a healthy launch.
        status, output, report = self.run_smoke("first-run-unmarked", "--seconds", "0", "--startup-timeout", "3")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertIn("Home did not render", report["failures"][0])
        self.assertIn("first_run.history_import_shown missing", report["failures"][0])
        self.assert_cleaned_up(report)

    def test_a_fresh_launch_with_the_first_agent_chat_passes(self):
        # Every fresh launch failed here as "Home did not render ... first_run.history_import_shown missing": it opens
        # the first agent chat (#48416), not Home or Bring your history.
        status, output, report = self.run_smoke("first-chat", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["verdict"], "pass")
        self.assert_cleaned_up(report)

    def test_the_detached_helper_is_stopped_by_the_runs_root(self):
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.PASS, output)
        until(lambda: smoke.pids_under(Path(report["root"])) == [])
        self.assertEqual(smoke.pids_under(Path(report["root"])), [])

    def test_the_apps_terminal_host_is_stopped_by_its_record(self):
        # cmux#36625: a host's command line never names the run's root, so only its record ties it to the run
        self.host_pid_path = self.dir / "host.pid"
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.PASS, output)
        host = int(self.host_pid_path.read_text())
        self.assertTrue(until(lambda: not smoke.alive(host)), "the app's terminal host outlived the run")
        self.assert_cleaned_up(report)

    def earlier_root(self, bundle_id: str, lock_path: str | None) -> tuple[Path, subprocess.Popen, subprocess.Popen]:
        """A /tmp/cmux-fresh-* root an earlier smoke was cut off in: its app copy of BUNDLE_ID, the lock it held
        (None: a root from before the note), a process naming the root and a terminal host only its record names."""
        root = Path(tempfile.mkdtemp(prefix="cmux-fresh-", dir="/tmp"))
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(root)], check=False))
        contents = root / "app" / "Stub.app" / "Contents"
        contents.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle_id,
                                                              "CFBundleExecutable": "stub"}))
        if lock_path is not None:
            (root / smoke.LOCK_NOTE).write_text(lock_path)
        daemon = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", f"{root}/h/.cmux/bin/cmux-tui"], stdin=subprocess.DEVNULL)
        host = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", "__terminal-host"], stdin=subprocess.DEVNULL)
        for process in (daemon, host):
            self.addCleanup(process.wait)
            self.addCleanup(lambda p=process: p.poll() is None and p.kill())
        records = root / "h/Library/Application Support/cmux-next/tags/x/tui/terminal-hosts-0"
        records.mkdir(parents=True)
        (records / "a.json").write_text(json.dumps({"host_pid": host.pid}))
        return root, daemon, host

    def test_what_an_earlier_cut_off_smoke_of_the_bundle_left_running_is_stopped(self):
        # cmux#48697: a smoke killed before its cleanup left its app's daemon holding the channel's session socket,
        # and every later fresh launch of the build on that Mac failed to render Home
        lock = os.path.join(str(self.dir), f"{smoke.lock_stem(BUNDLE)}.lock")
        stale, stale_daemon, stale_host = self.earlier_root(BUNDLE, lock)
        _, other_lock_daemon, other_lock_host = self.earlier_root(BUNDLE, lock + ".elsewhere")
        _, other_bundle_daemon, other_bundle_host = self.earlier_root("com.example.another-app", lock)
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(sorted(report["stale_pids_stopped"]), sorted([stale_daemon.pid, stale_host.pid]))
        self.assertIn(f"left under {stale}", output)
        for process in (stale_daemon, stale_host):
            process.wait(timeout=10)
        # A root another lock serialized may hold a live smoke, and another bundle's processes are not ours.
        for process in (other_lock_daemon, other_lock_host, other_bundle_daemon, other_bundle_host):
            self.assertIsNone(process.poll(), "a process of another smoke was stopped")

    def test_a_recorded_pid_that_is_not_a_terminal_host_is_left_alone(self):
        with tempfile.TemporaryDirectory() as d:
            records = Path(d) / "h/Library/Application Support/cmux-next/tags/x/tui/terminal-hosts-0"
            records.mkdir(parents=True)
            other = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"], stdin=subprocess.DEVNULL)
            self.addCleanup(other.wait)
            self.addCleanup(other.kill)
            (records / "a.json").write_text(json.dumps({"host_pid": other.pid}))
            (records / "b.json").write_text("not json")
            self.assertEqual(smoke.terminal_host_pids(Path(d)), [])
            # A live host elsewhere doesn't make the recorded non-host pid count.
            host = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", "__terminal-host"], stdin=subprocess.DEVNULL)
            self.addCleanup(host.wait)
            self.addCleanup(host.kill)
            (records / "c.json").write_text(json.dumps({"host_pid": host.pid}))
            self.assertEqual(smoke.terminal_host_pids(Path(d)), [host.pid])

    def test_a_build_from_before_the_next_folder_records_its_hosts_under_cmux_tags(self):
        with tempfile.TemporaryDirectory() as d:
            records = Path(d) / "h/Library/Application Support/cmux/tags/x/tui/terminal-hosts-0"
            records.mkdir(parents=True)
            host = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", "__terminal-host"], stdin=subprocess.DEVNULL)
            self.addCleanup(host.wait)
            self.addCleanup(host.kill)
            (records / "a.json").write_text(json.dumps({"host_pid": host.pid}))
            self.assertEqual(smoke.terminal_host_pids(Path(d)), [host.pid])

    def test_a_signing_keychain_in_the_job_means_it_cannot_run(self):
        state = self.dir / "keychain-state"
        state.mkdir()
        (state / "cmux-signing.password").write_text("x")
        status, output, report = self.run_smoke("healthy", "--seconds", "0",
                                                env={**self.env, "CMUX_SIGNING_KEYCHAIN_STATE_DIR": str(state)})
        self.assertEqual(status, smoke.CANNOT_RUN, output)
        self.assertEqual(report["verdict"], "cannot-run")
        self.assertNotIn("pid", report)
        self.assert_cleaned_up(report)

    def test_a_crash_report_written_during_the_run_fails_it(self):
        diagnostics = self.dir / "diagnostics"
        diagnostics.mkdir()
        found = smoke.crash_reports(diagnostics, "stub", time.time() - 5)
        self.assertEqual(found, [])
        (diagnostics / "stub-2026-10-28-000000.ips").write_text("{}")
        (diagnostics / "stubborn-2026-10-28-000000.ips").write_text("{}")
        self.assertEqual([p.name for p in smoke.crash_reports(diagnostics, "stub", time.time() - 5)],
                         ["stub-2026-10-28-000000.ips"])

    def test_the_watch_sees_home_when_the_apps_mark_arrives_not_a_tick_later(self):
        # The app's snapshot shows Home from the start; its first frame's mark comes 50 ms into the watch's wait.
        # The watch must see Home as that mark arrives: a fixed 0.25 s sleep saw it about 200 ms late, which the
        # launch's time to Home (app_launch_ms) then counted as the app's.
        tab = {"id": "tab_1", "kind": "page", "page": smoke.HOME_PAGE}
        snap = {"topology": {"windows": [{"visible": True, "workspace": "ws_1"}],
                             "workspaces": [{"id": "ws_1", "screens": [{"panes": [{"selected_tab": "tab_1", "tabs": [tab]}]}]}]}}
        process = mock.Mock(args=["/a/b/c/d/app"])
        process.poll.return_value = None
        marks_read, marks_write = os.pipe()
        written = []

        def write_mark_soon():
            time.sleep(0.05)  # sleep-ok: the mark arrives 50 ms into the watch's wait, the lag the test measures
            written.append(time.monotonic())
            os.write(marks_write, f"{smoke.RENDER_MARK} 812.0\n".encode())

        import threading
        writer = threading.Thread(target=write_mark_soon)
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(smoke, "snapshot", return_value=snap), \
                mock.patch.object(smoke, "log"):
            began = time.monotonic()
            writer.start()
            try:
                seen = smoke.watch(process, marks_read, Path(tmp) / "marks", Path(tmp) / "app.sock", 0, 5)
            finally:
                writer.join()
                os.close(marks_read)
                os.close(marks_write)
        self.assertIsNotNone(seen["rendered_at"])
        late = seen["rendered_at"] - (written[0] - began)
        self.assertLess(late, 0.1, f"Home seen {late * 1000:.0f} ms after the app's mark")

    def test_a_closed_marks_pipe_does_not_spin_the_watch(self):
        # Every writer of the marks pipe closed it (the app ended its marks): the watch waits a tick per look, not
        # zero (a select on a pipe at its end answers at once), and still ends at its startup timeout.
        process = mock.Mock(args=["/a/b/c/d/app"])
        process.poll.return_value = None
        marks_read, marks_write = os.pipe()
        os.close(marks_write)
        looks = []
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.object(smoke, "snapshot", side_effect=lambda *_a, **_k: looks.append(1)), \
                mock.patch.object(smoke, "log"):
            try:
                seen = smoke.watch(process, marks_read, Path(tmp) / "marks", Path(tmp) / "app.sock", 0, 0.6)
            finally:
                os.close(marks_read)
        self.assertIsNone(seen["rendered_at"])
        self.assertLessEqual(len(looks), 5)

    def test_home_must_be_selected_in_a_visible_window(self):
        tab = {"id": "tab_1", "kind": "page", "page": "home-dock"}
        snap = {"topology": {"windows": [{"visible": False, "workspace": "ws_1"}],
                             "workspaces": [{"id": "ws_1", "screens": [{"panes": [{"selected_tab": "tab_1", "tabs": [tab]}]}]}]}}
        self.assertIsNone(smoke.home_tab(snap))
        snap["topology"]["windows"][0]["visible"] = True
        self.assertEqual(smoke.home_tab(snap), tab)
        snap["topology"]["workspaces"][0]["screens"][0]["panes"][0]["selected_tab"] = "tab_2"
        self.assertIsNone(smoke.home_tab(snap))

    def test_the_first_agent_chat_counts_once_its_window_shows_it_selected(self):
        tab = {"id": "tab_2", "kind": "agent", "page": None}
        snap = {"topology": {"windows": [{"visible": True, "workspace": "ws_2"}],
                             "workspaces": [{"id": "ws_2", "screens": [{"panes": [{"selected_tab": "tab_2", "tabs": [tab]}]}]}]}}
        frame = {smoke.RENDER_MARK: 1.0}
        self.assertTrue(smoke.home_rendered(snap, frame))
        self.assertFalse(smoke.home_rendered(snap, {}))
        snap["topology"]["windows"][0]["visible"] = False
        self.assertFalse(smoke.home_rendered(snap, frame))
        snap["topology"]["windows"][0]["visible"] = True
        snap["topology"]["workspaces"][0]["screens"][0]["panes"][0]["selected_tab"] = None
        self.assertFalse(smoke.home_rendered(snap, frame))
        snap["topology"]["workspaces"][0]["screens"][0]["panes"][0]["selected_tab"] = "tab_2"
        snap["topology"]["workspaces"][0]["screens"][0]["panes"][0]["tabs"] = [{"id": "tab_2", "kind": "terminal"}]
        self.assertFalse(smoke.home_rendered(snap, frame))

    def test_the_first_run_page_over_home_counts_only_with_the_apps_mark(self):
        tab = {"id": "tab_1", "kind": "page", "page": "home-dock"}
        snap = {"topology": {"windows": [{"visible": True, "workspace": "ws_1"}],
                             "workspaces": [{"id": "ws_1", "screens": [{"panes": [{"selected_tab": None, "tabs": [tab]}]}]}]}}
        frame = {smoke.RENDER_MARK: 1.0}
        shown = {**frame, smoke.FIRST_RUN_MARK: 2.0}
        self.assertFalse(smoke.home_rendered(snap, frame))
        self.assertFalse(smoke.home_rendered(snap, {smoke.FIRST_RUN_MARK: 2.0}))
        self.assertTrue(smoke.home_rendered(snap, shown))
        snap["topology"]["windows"][0]["visible"] = False
        self.assertFalse(smoke.home_rendered(snap, shown))
        snap["topology"]["windows"][0]["visible"] = True
        snap["topology"]["workspaces"][0]["screens"][0]["panes"][0]["tabs"] = [{"id": "tab_2", "page": "terminal"}]
        self.assertFalse(smoke.home_rendered(snap, shown))

    # The daemon's request log (judge_request_log). The stub keeps the lines of `self.request_log` as the real
    # daemon keeps its log: in a session folder under the launch's HOME.

    def test_a_refused_request_of_the_plugin_fails_a_launch_that_passed_all_else(self):
        # One record is the whole rule: the daemon writes the first refusal at once and counts the repeats of the
        # next minute into a later line, and a short launch ends before that line.
        verdicts = gate_verdicts()
        self.request_log = {"empty": {"slow-requests.jsonl": [START_LINE, request_line()]}}
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["failures"]), ("fail", [REFUSED]))
        self.assertIn(f"\nFAIL: {REFUSED}\n", output)
        self.assertEqual(report["request_log"], {
            "counted": True, "refused": [REFUSED], "findings": [],
            "empty": {"files": 1, "records": 2, "errors": 1, "plugin_restarts": 0,
                      "plugin": {"session.journal.subscribe / validation.invalid": 1}}})
        # The app did not end. So this failure is no crash for the publish gate (it holds a build only for a crash
        # on both attempts) and none for the smoke after a publish (it rolls a build back only for a crash): for
        # both it is cannot-run, with and without the gate's --daemon.
        self.assertIsNone(report["exit"])
        self.assertEqual((report["crash_reports"], report["run_exceptions"]), ([], []))
        for daemon in (False, True):
            self.assertEqual(verdicts.attempt_result(1, report, daemon), verdicts.CANNOT_RUN)
            self.assertEqual(verdicts.verdict([(1, report), (1, report)], daemon=daemon), verdicts.CANNOT_RUN)
        self.assert_cleaned_up(report)

    def test_a_repeat_line_of_a_run_is_the_same_fault_and_no_count_is_read(self):
        # A daemon that ran for minutes: the first refusal in the file before this one, then 2 lines that each
        # stand for a minute of repeats. One failure, the same as for the single record of the test above. The
        # last line's client had gone before the reply: its outcome is `client_gone`, and it has the code.
        self.request_log = {"empty": {
            "slow-requests.jsonl.1": [START_LINE, request_line()],
            "slow-requests.jsonl": [request_line(repeats=41, client=9),
                                    request_line(repeats=57, client=12, outcome="client_gone", reply_ms=None)]}}
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual(report["failures"], [REFUSED])
        self.assertEqual(output.count("FAIL: "), 1, output)
        self.assertEqual(report["request_log"]["empty"], {
            "files": 2, "records": 4, "errors": 3, "plugin_restarts": 0,
            "plugin": {"session.journal.subscribe / validation.invalid": 3}})
        self.assert_cleaned_up(report)

    def test_a_client_that_declares_the_kind_plugin_is_judged_as_the_plugin_is(self):
        # `client_kind` is the daemon's word for the plugin that it started, and it is also what any client says
        # of itself (set-client-info): the file has the same word for both. In a home that the smoke made only the
        # app's own plugin declares it. So the rule's answer for a client that declares it there is the same
        # failure. The daemon writes a client's name only when it is one of its own fixed words (`script` is one):
        # that name is said with the failure, and a client with another name has none in the record.
        refused = "request log: the daemon refused a request of a client of kind plugin: "
        for name, what in (({"client_name": "script"}, "workspace.list / validation.invalid / script"),
                           ({}, "workspace.list / validation.invalid")):
            with self.subTest(what=what):
                self.request_log = {"empty": {"slow-requests.jsonl": [
                    START_LINE, request_line(name="workspace.list", **name)]}}
                status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10")
                self.assertEqual(status, smoke.FAIL, output)
                self.assertEqual(report["failures"], [refused + what])
                self.assertIn(f"\nFAIL: {refused}{what}\n", output)
                self.assertEqual(report["request_log"]["empty"]["plugin"], {what: 1})
                self.assert_cleaned_up(report)
        self.assert_cleaned_up(report)

    def test_each_other_record_is_a_finding_or_nothing_and_never_a_failure(self):
        self.request_log = {"empty": {"slow-requests.jsonl": [
            START_LINE,
            request_line(error="internal.failed"),            # the plugin, another error code: a finding
            request_line(error="validation.invalid_params"),  # the plugin, a code that starts the same: a finding
            request_line(kind=""),                            # the same refusal, of a client with no kind: nothing
            request_line(kind="mcp", client_name="mcp"),      # the same refusal, of a client of another kind: nothing
            request_line(kind="Plugin"),                      # a kind that is not the daemon's word: nothing
            request_line(error="", outcome="client_gone", reply_ms=None),  # the plugin, no error code: nothing
            request_line(error=""),                           # the plugin's request that ended well: nothing
            json.dumps({"kind": "plugin_restart", "side": "daemon", "at": "2026-11-14T19:30:01.000Z",
                        "at_ms": 1794684601000, "restarts": 1, "failures": 1, "delay_ms": 500}),  # a finding
            json.dumps({"kind": "lock", "side": "daemon", "at": "2026-11-14T19:30:02.000Z", "at_ms": 1794684602000,
                        "lock": "registry", "holder": "src/mux.rs:1", "held_ms": 120.0, "wait_ms": 0.0})]}}
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["verdict"], "pass")
        self.assertNotIn("failures", report)
        self.assertNotIn("FAIL", output)
        other = "request log: an error record of a client of kind plugin: session.journal.subscribe / "
        findings = [other + "internal.failed", other + "validation.invalid_params",
                    "request log: the plugin was started again"]
        self.assertEqual(report["request_log"], {
            "counted": False, "refused": [], "findings": findings,
            "empty": {"files": 1, "records": 10, "errors": 5, "plugin_restarts": 1,
                      "plugin": {"session.journal.subscribe / internal.failed": 1,
                                 "session.journal.subscribe / validation.invalid_params": 1}}})
        for finding in findings:
            self.assertIn(f"\nfinding, no failure: {finding}\n", output)
        self.assertEqual(gate_verdicts().attempt_result(0, report, True), gate_verdicts().PASS)
        self.assert_cleaned_up(report)

    def test_a_home_with_no_request_log_is_not_judged_and_is_never_a_failure(self):
        # A build from before the log, or a launch that used the daemon of another launch: the home has no file.
        # That is said for each home, with no word of a pass.
        status, output, report, _out = self.seeded("healthy")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["request_log"], {"counted": False, "refused": [], "findings": [],
                                                 "empty": smoke.NOT_JUDGED, "seeded": smoke.NOT_JUDGED})
        self.assertIn("\nrequest log: not judged (this home has none)\n", output)
        self.assertIn("\nrequest log: seeded home: not judged (this home has none)\n", output)
        # A run of the empty home alone says nothing of a seeded home.
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10")
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["request_log"], {"counted": False, "refused": [], "findings": [],
                                                 "empty": smoke.NOT_JUDGED})
        self.assertNotIn("seeded home", output)
        self.assert_cleaned_up(report)

    def test_a_launch_that_a_caller_prepares_or_drives_is_never_failed_by_its_request_log(self):
        # The callers that set a hook (the UI journey of the Stable smoke jobs is one) drive the app after Home or
        # make its home: the rule is for a home that only the smoke made. They get the same record as a finding.
        self.request_log = {"empty": {"slow-requests.jsonl": [START_LINE, request_line()]}}
        callers = ({"setup": "smoke.AFTER_RENDER = lambda *_a: []"},
                   {"setup": "smoke.PREPARE_HOME = lambda _env: None"},
                   {"ready": "lambda snap: smoke.visible_windows(snap) > 0"})
        for caller in callers:
            with self.subTest(caller=caller):
                status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10",
                                                        **caller)
                self.assertEqual(status, smoke.PASS, output)
                self.assertEqual(report["verdict"], "pass")
                self.assertNotIn("failures", report)
                self.assertNotIn("FAIL", output)
                said = report["request_log"]
                self.assertEqual((said["counted"], said["refused"], said["findings"]), (False, [REFUSED], []))
                self.assertIn(f"\nfinding, no failure: {REFUSED}\n", output)
                self.assert_cleaned_up(report)

    def test_a_run_that_failed_keeps_its_own_verdict_and_report_whatever_its_request_log_holds(self):
        # A crash stays a crash for the gate: the refusal is said and adds no failure to that report.
        verdicts = gate_verdicts()
        self.request_log = {"empty": {"slow-requests.jsonl": [START_LINE, request_line()]}}
        status, output, report = self.run_smoke("crash", "--seconds", "3", "--startup-timeout", "5")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertRegex(report["failures"][0], r"the app exited \(signal 6\)")
        self.assertNotIn(REFUSED, report["failures"])
        said = report["request_log"]
        self.assertEqual((said["counted"], said["refused"]), (False, [REFUSED]))
        self.assertIn(f"\nfinding, no failure: {REFUSED}\n", output)
        self.assertNotIn(f"FAIL: {REFUSED}", output)
        self.assertEqual(verdicts.attempt_result(1, report), verdicts.CRASH)
        self.assert_cleaned_up(report)
        # A run that could not run is not a run that passed: the judge leaves its exit code and its report as they
        # are. The same home fails a run that passed.
        home = self.dir / "root" / "h" / "Library" / "tui" / "s-0123456789abcdef"
        home.mkdir(parents=True)
        (home / "slow-requests.jsonl").write_text(START_LINE + "\n" + request_line() + "\n")
        args = argparse.Namespace(arms=("empty",))
        with contextlib.redirect_stdout(io.StringIO()):
            report = {"verdict": "cannot-run", "reason": "no display"}
            self.assertEqual(smoke.judge_request_log(args, self.dir / "root", report, smoke.CANNOT_RUN),
                             smoke.CANNOT_RUN)
            self.assertEqual((report["verdict"], report["reason"]), ("cannot-run", "no display"))
            self.assertNotIn("failures", report)
            self.assertEqual((report["request_log"]["counted"], report["request_log"]["refused"]), (False, [REFUSED]))
            report = {"verdict": "pass"}
            self.assertEqual(smoke.judge_request_log(args, self.dir / "root", report, smoke.PASS), smoke.FAIL)
            self.assertEqual((report["verdict"], report["failures"]), ("fail", [REFUSED]))

    def test_a_refused_request_in_the_seeded_home_fails_the_run_and_each_launch_keeps_its_pass(self):
        # The log is read after both launches, so a refusal never takes the seeded home's launch away: both homes
        # were launched and both launches passed. The run fails for the record, which says its home.
        verdicts = gate_verdicts()
        self.request_log = {"empty": {"slow-requests.jsonl": [START_LINE]},
                            "seeded": {"slow-requests.jsonl": [START_LINE, request_line()]}}
        status, output, report, _out = self.seeded("healthy")
        self.assertEqual(status, smoke.FAIL, output)
        self.assertEqual((report["verdict"], report["arm"]), ("fail", "empty"))
        self.assertEqual(report["failures"], [f"seeded home: {REFUSED}"])
        self.assertIn(f"\nFAIL: seeded home: {REFUSED}\n", output)
        self.assertEqual((report["arms"]["empty"]["verdict"], report["arms"]["seeded"]["verdict"]), ("pass", "pass"))
        said = report["request_log"]
        self.assertEqual(said["empty"], {"files": 1, "records": 1, "errors": 0, "plugin_restarts": 0, "plugin": {}})
        self.assertEqual(said["seeded"]["plugin"], {"session.journal.subscribe / validation.invalid": 1})
        self.assertEqual(verdicts.attempt_result(1, report, True), verdicts.CANNOT_RUN)
        self.assert_cleaned_up(report)

    def test_a_fault_of_the_request_log_read_is_never_the_launchs_verdict(self):
        self.request_log = {"empty": {"slow-requests.jsonl": [START_LINE, request_line()]}}
        # A fault of the read of a home: the report says that this home was not judged.
        boom = "def boom(_home):\n    raise RuntimeError('no read today')\nsmoke.request_log = boom"
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10", setup=boom)
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["verdict"], "pass")
        self.assertNotIn("failures", report)
        self.assertIn("\nwarning: the request log was not judged (RuntimeError)\n", output)
        self.assertEqual(report["request_log"], {"counted": False, "refused": [], "findings": [],
                                                 "empty": smoke.NOT_JUDGED})
        self.assert_cleaned_up(report)
        # A fault of the judge itself: the launch's verdict and its report stand as they are.
        boom = "def boom(*_):\n    raise RuntimeError('no judge today')\nsmoke.judge_request_log = boom"
        status, output, report = self.run_smoke("healthy", "--seconds", "0", "--startup-timeout", "10", setup=boom)
        self.assertEqual(status, smoke.PASS, output)
        self.assertEqual(report["verdict"], "pass")
        self.assertNotIn("failures", report)
        self.assertIn("\nwarning: the request log was not judged (RuntimeError)\n", output)
        self.assertNotIn("request_log", report)
        self.assert_cleaned_up(report)

    def test_a_fault_of_the_read_of_one_home_leaves_the_refusal_of_the_other_home_the_verdict(self):
        # Each home has its own guard. The home whose read faulted is not judged and the report says so; the
        # record of the other home is judged as it is, whichever of the two homes is read first.
        root = self.dir / "root"
        for home in (root / "h", root / "seeded" / "h"):
            session = home / "Library" / "tui" / "s-0123456789abcdef"
            session.mkdir(parents=True)
            (session / "slow-requests.jsonl").write_text(START_LINE + "\n" + request_line() + "\n")
        read = smoke.request_log
        self.addCleanup(setattr, smoke, "request_log", read)
        args = argparse.Namespace(arms=("empty", "seeded"))
        for faulted, judged in (("seeded", "empty"), ("empty", "seeded")):
            with self.subTest(faulted=faulted):
                def one_fault(home, faulted=faulted):
                    if (home.parent.name == "seeded") == (faulted == "seeded"):
                        raise OSError("no read of this home")
                    return read(home)

                smoke.request_log = one_fault
                refused = ("seeded home: " if judged == "seeded" else "") + REFUSED
                said, report = io.StringIO(), {"verdict": "pass"}
                with contextlib.redirect_stdout(said):
                    status = smoke.judge_request_log(args, root, report, smoke.PASS)
                self.assertEqual(status, smoke.FAIL, said.getvalue())
                self.assertEqual((report["verdict"], report["failures"]), ("fail", [refused]))
                self.assertEqual(report["request_log"][faulted], smoke.NOT_JUDGED)
                self.assertEqual(report["request_log"][judged]["plugin"],
                                 {"session.journal.subscribe / validation.invalid": 1})
                self.assertEqual((report["request_log"]["counted"], report["request_log"]["refused"]),
                                 (True, [refused]))
                where = "seeded home: " if faulted == "seeded" else ""
                self.assertIn(f"warning: {where}the request log was not judged (OSError)\n", said.getvalue())
                self.assertIn(f"FAIL: {refused}\n", said.getvalue())

    def test_a_fault_of_each_type_in_the_read_of_a_home_gets_the_same_guard(self):
        # The guard is for each fault of the read, not for some types of fault: the home is not judged, the
        # warning says the fault's type, and the refusal of the other home is the verdict.
        root = self.dir / "root"
        session = root / "seeded" / "h" / "Library" / "tui" / "s-0123456789abcdef"
        session.mkdir(parents=True)
        (session / "slow-requests.jsonl").write_text(START_LINE + "\n" + request_line() + "\n")
        read = smoke.request_log
        self.addCleanup(setattr, smoke, "request_log", read)

        class OwnFault(Exception):
            pass

        args = argparse.Namespace(arms=("empty", "seeded"))
        for fault in (ValueError, KeyError, MemoryError, ZeroDivisionError, OwnFault):
            with self.subTest(fault=fault.__name__):
                def one_fault(home, fault=fault):
                    if home.parent.name != "seeded":
                        raise fault("no read of this home")
                    return read(home)

                smoke.request_log = one_fault
                said, report = io.StringIO(), {"verdict": "pass"}
                with contextlib.redirect_stdout(said):
                    status = smoke.judge_request_log(args, root, report, smoke.PASS)
                self.assertEqual(status, smoke.FAIL, said.getvalue())
                self.assertEqual((report["verdict"], report["failures"]), ("fail", [f"seeded home: {REFUSED}"]))
                self.assertEqual(report["request_log"]["empty"], smoke.NOT_JUDGED)
                self.assertIn(f"warning: the request log was not judged ({fault.__name__})\n", said.getvalue())

    def test_a_fault_of_the_read_of_both_homes_leaves_the_launchs_verdict_and_says_each_home(self):
        # No home is judged: the run's status and the report's verdict stay what the launches gave, the report
        # says `not-judged` for each home, and each home has its own warning line and no other line.
        def both_fault(home):
            raise (KeyError if home.parent.name == "seeded" else ValueError)("no read of this home")

        self.addCleanup(setattr, smoke, "request_log", smoke.request_log)
        smoke.request_log = both_fault
        said, report = io.StringIO(), {"verdict": "pass"}
        with contextlib.redirect_stdout(said):
            status = smoke.judge_request_log(argparse.Namespace(arms=("empty", "seeded")), self.dir / "root",
                                             report, smoke.PASS)
        self.assertEqual(status, smoke.PASS, said.getvalue())
        self.assertEqual(report, {"verdict": "pass", "request_log": {
            "counted": False, "refused": [], "findings": [],
            "empty": smoke.NOT_JUDGED, "seeded": smoke.NOT_JUDGED}})
        self.assertEqual(said.getvalue(), "warning: the request log was not judged (ValueError)\n"
                                          "warning: seeded home: the request log was not judged (KeyError)\n")

    def test_the_logs_of_the_apps_daemon_and_of_the_chiefs_daemon_are_both_read(self):
        # A launch has 2 daemons, each with its own session folder and its own log: the app's is under Library/
        # and the chief's is under .cmux/. A refusal in either log is the same refusal.
        for refused_in in ("app", "chief"):
            with self.subTest(refused_in=refused_in):
                root = self.dir / f"root-{refused_in}"
                home = root / "h"
                folders = {
                    "app": (home / "Library" / "Application Support" / "cmux-next" / "tags" / "stub" / "tui"
                            / "cmux-app-stub-0123456789abcdef"),
                    "chief": (home / ".cmux" / "chief" / "isolated" / "stub" / "tui"
                              / "cmux-chief-01234567-fedcba9876543210")}
                for daemon, folder in folders.items():
                    folder.mkdir(parents=True)
                    second = request_line() if daemon == refused_in else request_line(error="")
                    (folder / "slow-requests.jsonl").write_text(START_LINE + "\n" + second + "\n")
                self.assertEqual(smoke.request_log(home), {
                    "files": 2, "records": 4, "errors": 1, "plugin_restarts": 0,
                    "plugin": {"session.journal.subscribe / validation.invalid": 1}})
                report = {"verdict": "pass"}
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(smoke.judge_request_log(argparse.Namespace(arms=("empty",)), root, report,
                                                             smoke.PASS), smoke.FAIL)
                self.assertEqual((report["verdict"], report["failures"]), ("fail", [REFUSED]))

    def test_the_request_log_read_takes_whole_records_of_regular_files_and_says_only_plain_names(self):
        self.assertIsNone(smoke.request_log(self.dir / "no-home"))
        # A build that is not a tagged one keeps its state under builds/, not tags/: the file is found by its name.
        home = self.dir / "home"
        session = home / "Library" / "Application Support" / "cmux-next" / "builds" / "k" / "tui" / "s-0123456789abcdef"
        session.mkdir(parents=True)
        self.assertIsNone(smoke.request_log(home))
        # The app under test wrote the home. A link in the file's place is not followed: no file was read.
        elsewhere = self.dir / "elsewhere.jsonl"
        elsewhere.write_text(request_line() + "\n")
        os.symlink(elsewhere, session / "slow-requests.jsonl")
        self.assertIsNone(smoke.request_log(home))
        os.remove(session / "slow-requests.jsonl")
        # Lines that are no record are skipped; a name that is not plain (it could be a command of the CI log) is
        # said as "other"; a `repeats` of any value changes nothing. The last line was cut while it was written.
        (session / "slow-requests.jsonl").write_text("\n".join([
            "not json", "[1, 2]", "[" * 100_000,
            request_line(name="x\n::error::held", client_name="a b: c"),
            request_line(name="workspace.list\n"),
            request_line(error="::warning::x"),
            request_line(repeats=True), request_line(repeats=-4), request_line(repeats="9"),
            request_line()[:-20]]))
        seen = smoke.request_log(home)
        self.assertEqual(seen, {"files": 1, "records": 6, "errors": 6, "plugin_restarts": 0, "plugin": {
            "other / validation.invalid / other": 1,
            "other / validation.invalid": 1,
            "session.journal.subscribe / other": 1,
            "session.journal.subscribe / validation.invalid": 3}})
        self.assertNotIn("::", json.dumps(seen))
        # A file that is longer than the daemon keeps one is read to the bound.
        (session / "slow-requests.jsonl.1").write_text((request_line() + "\n") * 8000)
        self.assertGreater((session / "slow-requests.jsonl.1").stat().st_size, 2 << 20)
        seen = smoke.request_log(home)
        self.assertEqual(seen["files"], 2)
        self.assertGreater(seen["records"], 6 + 4000)
        self.assertLess(seen["records"], 6 + 8000)
        # Names that are no regular file do not take the place of one: 9 links and a folder with the log's name,
        # in a folder that is read before the session's, and the 2 files of the session are still read.
        before = session.parent / "a"
        (before / "slow-requests.jsonl.d").mkdir(parents=True)
        for index in range(9):
            os.symlink(elsewhere, before / f"slow-requests.jsonl.{index}")
        self.assertEqual(smoke.request_log(home)["files"], 2)
        # A link to a folder is not walked: the log in that folder is not of this home.
        folder = self.dir / "elsewhere-folder"
        folder.mkdir()
        (folder / "slow-requests.jsonl").write_text(request_line() + "\n")
        os.symlink(folder, before / "linked")
        self.assertEqual(smoke.request_log(home)["files"], 2)
        os.remove(before / "linked")
        # At most 8 files are read: 9 regular files that are read before the session's.
        for index in range(9):
            (before / f"slow-requests.jsonl.r{index}").write_text(START_LINE + "\n")
        self.assertEqual(smoke.request_log(home), {"files": 8, "records": 8, "errors": 0, "plugin_restarts": 0,
                                                   "plugin": {}})
        # The names of 32 different records are kept. Each record after them is counted with no name, and a
        # refusal among them stays a refusal.
        many = self.dir / "many"
        many.mkdir()
        (many / "slow-requests.jsonl").write_text("\n".join(
            [request_line(name=f"op.n{index}", error="internal.failed") for index in range(32)]
            + [request_line(name=f"op.m{index}") for index in range(5)]
            + [request_line(name=f"op.k{index}", error="internal.failed") for index in range(3)]
            + [request_line(name="op.n0", error="internal.failed")]))
        seen = smoke.request_log(many)
        self.assertEqual(len(seen["plugin"]), 34)
        self.assertEqual((seen["plugin"]["other / validation.invalid"], seen["plugin"]["other / other"],
                          seen["plugin"]["op.n0 / internal.failed"]), (5, 3, 2))



class LiveCopyTest(unittest.TestCase):
    """A launch that a running copy of the bundle id stopped is cannot-run, not a crash (live_copies)."""

    def bundle(self, folder: Path, bundle_id: str = BUNDLE, executable: str = "cmux") -> Path:
        app = folder / "cmux NIGHTLY.app"
        (app / "Contents" / "MacOS").mkdir(parents=True)
        with open(app / "Contents" / "Info.plist", "wb") as handle:
            plistlib.dump({"CFBundleIdentifier": bundle_id, "CFBundleExecutable": executable,
                           "CFBundleShortVersionString": "0.64.22"}, handle)
        return app

    def test_a_running_copy_outside_the_smoke_roots_is_found_by_its_main_executable(self):
        with tempfile.TemporaryDirectory() as tmp:
            live = self.bundle(Path(tmp) / "Applications")
            other = self.bundle(Path(tmp) / "Other", bundle_id="com.example.other")
            smoke_copy = self.bundle(Path(tmp) / "cmux-fresh-abc" / "app")
            processes = [(11, f"{live}/Contents/MacOS/cmux"), (12, f"{live}/Contents/MacOS/cmux -psn_0_1"),
                         (13, f"{live}/Contents/MacOS/cmux-helper"), (14, f"{other}/Contents/MacOS/cmux"),
                         (15, f"{smoke_copy}/Contents/MacOS/cmux"), (16, "/bin/zsh")]
            with mock.patch.object(smoke, "user_processes", return_value=processes):
                found = smoke.live_copies(BUNDLE)
        self.assertEqual([copy["pid"] for copy in found], [11, 12])
        self.assertEqual(found[0]["version"], "0.64.22")

    def test_a_sigterm_with_no_crash_beside_a_live_copy_is_cannot_run(self):
        copies = [{"pid": 6982, "bundle": "/Applications/cmux NIGHTLY.app", "version": "0.64.22"}]
        with self.assertRaisesRegex(smoke.CannotRun, "pid 6982 /Applications/cmux NIGHTLY.app 0.64.22"):
            smoke.stopped_by_live_copy(BUNDLE, -signal.SIGTERM, 1.8, [], [], copies)
        with self.assertRaises(smoke.CannotRun):
            smoke.stopped_by_live_copy(BUNDLE, -signal.SIGKILL, 1.8, [], [], copies)

    def test_a_crash_is_a_crash_whatever_else_runs(self):
        copies = [{"pid": 6982, "bundle": "/Applications/cmux NIGHTLY.app", "version": "0.64.22"}]
        for status, crashes, exceptions, live in ((-signal.SIGABRT, [], [], copies), (-signal.SIGSEGV, [], [], copies),
                                                  (-signal.SIGTERM, ["a.ips"], [], copies),
                                                  (-signal.SIGTERM, [], ["run.exception"], copies),
                                                  (-signal.SIGTERM, [], [], []), (1, [], [], copies), (None, [], [], copies)):
            smoke.stopped_by_live_copy(BUNDLE, status, 1.8, crashes, exceptions, live)  # no CannotRun

class ScreenshotTest(unittest.TestCase):
    """The smoke's diagnostic screenshot never asks on a screen nobody watches. `screencapture` from a CI job is charged
    to the runner's bash, so macOS shows '"bash" is requesting to bypass the system private window picker' (Allow /
    Open System Settings only), and on a Mac nobody sits at it stays up for days (2026-11-30, 2026-12-01: two shared
    Macs, the alert first up during the nightly launch smoke's window). No Mac: screencapture is a stub that records
    it ran, and the gate reads the env and a managed-preferences file this test writes."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="smoke-shot-test-"))
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.dir)]))
        self.bin = self.dir / "bin"
        self.bin.mkdir()
        self.ran = self.dir / "ran"
        stub = self.bin / "screencapture"
        stub.write_text(f"#!/bin/sh\necho \"$@\" >>{self.ran}\nprintf png >\"$2\"\n")
        stub.chmod(0o755)
        self.managed = self.dir / "applicationaccess.plist"
        # By name (fresh state each test through reload): a path load made a second module object for the file.
        measure = str(ROOT / "scripts" / "measure")
        if measure not in sys.path:
            sys.path.insert(0, measure)
        self.gate = importlib.reload(importlib.import_module("unattended_capture"))

    def shoot(self, environ, refusal=None):
        env = {"PATH": f"{self.bin}:/usr/bin:/bin", **environ}
        refusal = refusal or (lambda: self.gate.capture_refusal(env, self.managed))
        with mock.patch.dict(os.environ, {"PATH": env["PATH"]}):
            return smoke.screenshot(self.dir, refusal)

    def test_an_unattended_run_takes_no_shot(self):
        for name in ("GITHUB_ACTIONS", "CI", "CMUX_CI_JOB_ID"):
            with self.subTest(name):
                self.assertIsNone(self.shoot({name: "true" if name != "CMUX_CI_JOB_ID" else "abc"}))
        self.assertFalse(self.ran.exists(), "screencapture ran on a screen nobody watches")

    def test_a_run_a_person_watches_shoots_as_before(self):
        self.assertEqual(self.shoot({}), str(self.dir / "fresh-home.png"))
        self.assertEqual(self.shoot({"GITHUB_ACTIONS": "true", "CMUX_CAPTURE_ATTENDED": "1"}),
                         str(self.dir / "fresh-home.png"))
        self.assertEqual(len(self.ran.read_text().splitlines()), 2)

    def test_a_mac_whose_alert_is_bypassed_shoots_unattended(self):
        with open(self.managed, "wb") as handle:
            plistlib.dump({"forceBypassScreenCaptureAlert": True}, handle)
        self.assertEqual(self.shoot({"GITHUB_ACTIONS": "true"}), str(self.dir / "fresh-home.png"))

    def test_the_default_refusal_reads_this_process_env(self):
        if self.gate.alert_bypassed():
            self.skipTest("this Mac's MDM bypasses the screen-capture alert, so no run is refused here")
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true"}):
            os.environ.pop("CMUX_CAPTURE_ATTENDED", None)
            self.assertIn("unattended", smoke.screenshot_refusal() or "")
        attended = {name: "" for name in ("GITHUB_ACTIONS", "CI", "CMUX_CI_JOB_ID")}
        with mock.patch.dict(os.environ, attended):
            self.assertIsNone(smoke.screenshot_refusal())

    def test_a_broken_gate_refuses_and_never_raises(self):
        broken = self.dir / "broken.py"
        for body in ("def capture_refusal(:\n", "def capture_refusal():\n    raise KeyError('x')\n"):
            with self.subTest(body.splitlines()[-1]):
                broken.write_text(body)
                why = smoke.screenshot_refusal(broken)
                self.assertTrue(why and "not shot" in why, why)

    def test_the_real_gate_is_found_and_a_missing_one_refuses(self):
        self.assertTrue(smoke.UNATTENDED_CAPTURE.is_file(), smoke.UNATTENDED_CAPTURE)
        why = smoke.screenshot_refusal(self.dir / "absent.py")
        self.assertIn("no capture gate", why)
        self.assertIsNone(self.shoot({}, refusal=lambda: smoke.screenshot_refusal(self.dir / "absent.py")))
        self.assertFalse(self.ran.exists())

if __name__ == "__main__":
    unittest.main()
