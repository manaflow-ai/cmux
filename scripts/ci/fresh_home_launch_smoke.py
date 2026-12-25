#!/usr/bin/env python3
"""Fresh-home launch smoke of a signed cmux NEXT app, the nightly-next publish gate.

A NEXT nightly shipped an app that crashed on a first launch (Home's first-run
panel, 4b5c86ed, fixed by 1daea603) while every static check passed. This
launches the exact app the feed would offer as a first install would: an empty
HOME (CFFIXED_USER_HOME too, so Application Support, caches and logs start
empty), no defaults, an empty TMPDIR and none of the runner's environment. It
passes when

  1. the app stays up SECONDS (default 30) after launch, with no crash report
     and no recorded uncaught exception (run.exception), and
  2. within --startup-timeout the app shows what cmux#86725 gives a fresh
     profile ("open setup over a workspace on a fresh install"; "A fresh
     profile opens one workspace in its saved work style"): a visible window on
     a workspace that is not Home, whose focused pane has a new chat tab (kind
     `conversation`) selected, with the launch marks (the app streams them to
     CMUX_NEXT_LAUNCH_MARKS_FD, LaunchMarkSink) first_window_frame_committed
     and agent_pane.newtab_painted (the tab's page drew its New Tab screen), and
  3. that chat's composer works, in the same time: Insert Photo puts a picture
     into it and chat.composer.get reads the picture back from the page. The
     tab's kind alone would pass an empty or broken page. And
  4. Home opens from there: home.show selects Home's page tab (`home-dock`) and
     the app marks home.first_page (Home's first page is drawn), in at most
     HOME_OPEN_SECONDS. The run goes on from Home.
  The seeded arm (below) checks 1 and 2.

The app keeps its defaults in the account's preferences whatever HOME says
(cfprefsd), so the run holds a per-bundle lock, sets the domain aside
(defaults export, then delete) and puts it back afterwards: the app starts with
no defaults and the account's are as before once the run ends.

A NEXT nightly (2616865988e1, build 4294166855401) also crashed at launch only
for a person whose imported cookies were kept in sync: no check launched with
such a home. `--arms empty,seeded` adds a second launch of the same app copy
from a home this tool makes (seed_cookie_sync_home: made-up data, no person's):
`browser.import.cookieSync` on, the import store's sources.json naming one
Chromium profile whose cookies are kept in sync, and that profile's `Cookies`
database with rows. It passes when the app stays up SEEDED-SECONDS (default 10)
with Home rendered and no crash, and the app's cookie sync saved its baseline
of the seeded store with at least one site (the proof that it opened and read
it). A build whose sync never reads the store (it has none, or its format
moved on) is "not-run" for this arm, and a seed that could not be made is
"cannot-run", said in the log and in report.json's `arms`: never a pass of it,
never a failure, and the first arm's exit code stands. A crash of the seeded
arm fails the run as a crash of the first does. In each arm a crash report
counts only when it is of that launch (not_of_launch); another is kept under
--out's not-counted/. Without --arms only the empty home is launched.

--daemon (the publish gate only): a build with a dead daemon (cmux-tui) shows Home and takes no key. So each
arm asks the app when its watch ends: a daemon failure, or a daemon that is not connected then and
DAEMON_REREAD_SECONDS later, fails the launch (report.json's `daemon_down`). The daemon's socket is the account's,
by session, not the home's (DaemonLauncher.swift runtimeBase): "connected" counts only with a daemon of this
launch's app copy (app_daemons), else the read is not judged and is no pass. With its own daemon connected,
the bundled CLI reads Computer Use status. An off mode or a reason that points to cmux Remote fails that arm.
A worker that lacks a macOS permission can answer from a fresh home.
With both arms the empty home also reports whether the bundled CLI creates a new tab ID after sync.
This observation has no vote in the verdict. The existing crash checks and the seeded arm still run.

--dmg copies the app out of the DMG (mounted read-only, detached at once);
--app copies it too. Every process the run starts runs from its private root
(/tmp/cmux-fresh-*): cleanup stops the app, then each process of this user
whose command line names that root, and each terminal host whose record under
it names its pid (a host's command line never names the root), by exact PID,
and deletes the root. --out
keeps the evidence: report.json (verdict, launch marks, snapshot), the app's
output, its crash files (run.exception, the .ips) and a screenshot when the
runner may take one (evidence only, never the verdict).

Exit 0: passed. 1: the app crashed, exited or never showed what 2 to 4 ask (in either
arm; report.json's `arm` names the one the report describes). 2: usage.
3: the smoke could not run (no app, no GUI session, a signing keychain still
present). A publish gate treats anything but 0 as a failure: a build that was
never launched is never published.
"""
from __future__ import annotations

import argparse
import fcntl
import hashlib
import importlib.util
import json
import os
import plistlib
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from collections.abc import Callable
from datetime import datetime, timezone
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
try:
    from ci_process_tree import run_bounded  # noqa: E402
except ModuleNotFoundError:  # a fleet capture can stage just this validator (copy_app): then subprocess.run's bound
    run_bounded = subprocess.run

PASS, FAIL, USAGE, CANNOT_RUN = 0, 1, 2, 3
# A caller that drives the rendered app further (scripts/ci/stable_next_ui_journey.py) sets this to
# journey(process, socket_path, env, app, out, report) -> list of failures. It runs once Home has
# rendered and the app is still up, before the app is stopped; it may quit the app itself.
AFTER_RENDER = None
# A caller's preparation of the fresh home before the app starts: prepare(env) (None for the nightly smoke).
PREPARE_HOME = None
# A caller's extra launch arguments for the first arm's app (scripts/ci/stable_next_ui_journey.py passes
# -CMUXPageProfiler YES: a launch argument reaches UserDefaults' argument domain, so nothing is written).
LAUNCH_ARGS: list = []
# The app starts as its own macOS responsible process, as a Finder, Dock or `open` launch does. A runner's job tree is
# attributed to the launcher it runs under (the Developer Tools launcher, devtools-responsible), and a plain spawn hands
# the app that attribution. On a Mac whose system policy state went stale for that launcher (only a reboot clears it),
# NSApplication's first read of a bundle property then waits in the kernel for seconds on every launch, inside the
# window this smoke times, and a person's launch never pays it. So each launch goes through this exec-in-place step:
# posix_spawn with POSIX_SPAWN_SETEXEC and responsibility disclaimed, so the pid the run watches is the app's own and
# its descriptors (the launch marks pipe) stay as they were. Where the call is missing it execs plainly, as before.
SELF_RESPONSIBLE_EXEC = """
import ctypes, os, sys
argv = sys.argv[1:]
try:
    c = ctypes.CDLL(None, use_errno=True)
    a = ctypes.c_void_p()
    c.posix_spawnattr_init(ctypes.byref(a))
    c.posix_spawnattr_setflags(ctypes.byref(a), ctypes.c_short(0x40))
    if c.responsibility_spawnattrs_setdisclaim(ctypes.byref(a), 1) == 0:
        v = (ctypes.c_char_p * (len(argv) + 1))(*[os.fsencode(x) for x in argv], None)
        e = [os.fsencode(k) + b"=" + os.fsencode(x) for k, x in os.environ.items()]
        n = (ctypes.c_char_p * (len(e) + 1))(*e, None)
        rc = c.posix_spawn(ctypes.byref(ctypes.c_int()), os.fsencode(argv[0]), None, ctypes.byref(a), v, n)
        print(f"self-responsible launch failed ({os.strerror(rc)}); starting it plainly", file=sys.stderr)
except (AttributeError, OSError) as error:
    print(f"self-responsible launch unavailable ({error}); starting it plainly", file=sys.stderr)
os.execv(argv[0], argv)
"""


def self_responsible(argv: list) -> list:
    """ARGV as a launch that makes the app its own responsible process on macOS (SELF_RESPONSIBLE_EXEC); unchanged
    elsewhere."""
    if sys.platform != "darwin":
        return list(argv)
    return [sys.executable, "-I", "-S", "-c", SELF_RESPONSIBLE_EXEC, *argv]
# A caller whose ready state is not Home (scripts/cmux-next/idle_cpu.py: any visible window) sets this to
# ready(snapshot) -> bool; it replaces only the Home-tab check, never the first_window_frame_committed mark.
# None (the nightly smoke): FirstSession, the first workspace with a working composer, then Home.
READY = None
RENDER_MARK = "first_window_frame_committed"
HOME_PAGE = "home-dock"
# The app marks this when it opens the first-run Bring your history page over Home. That page is not
# in the topology, so Home's tab has no selection while it shows.
FIRST_RUN_MARK = "first_run.history_import_shown"
# What a fresh launch opens since cmux#86725: a workspace with a new chat tab of this kind. The page reports the
# mark once its New Tab screen is drawn, and also when it can only say an error, so FirstSession uses the composer too.
CHAT_KIND = "conversation"
CHAT_MARK = "agent_pane.newtab_painted"
# Home's first page is drawn (HomeHostView). Home's tab can be selected before that.
HOME_MARK = "home.first_page"
HOME_OPEN_SECONDS = 45.0


# The arms: EMPTY is a first install (the module doc's launch). SEEDED is a home where a person imported a
# Chromium profile's cookies and keeps them in sync (seed_cookie_sync_home), launched from ROOT/SEEDED.
EMPTY, SEEDED = "empty", "seeded"
ARMS = (EMPTY, SEEDED)
# Both arms match a crash report to their launch by the process that it names (not_of_launch), so a caller can
# give the account's real DiagnosticReports folder, which has the reports of every launch on the host.
CRASH_FILTER = "pid"
# The seeded arm's verdict when it launched nothing or the app never read the seeded store.
NOT_RUN = "not-run"
# Where --out keeps the crash reports that an arm found and did not count (the log says why).
NOT_COUNTED = "not-counted"
# The seeded arm's bounds, so both arms fit in one attempt of the publish gate (launch-smoke-gate.sh, 240 s):
# how long Home may take to render in it, and how long after launch the sync may take to read the store.
SEEDED_STARTUP_LIMIT = 45.0
DAEMON_REREAD_SECONDS = 5.0
SEEDED_SCAN_WAIT = 30.0
# The seeded source (ImportSourceRecord.sourceKey is BROWSER/PROFILE). The browser is made up, in no row of the
# app's browser table (browser-sources.json): the app has a Keychain item name ("Chrome Safe Storage") only for a
# browser of that table, so it has none to ask for here, whatever a build does with the seeded cookies.
SEED_BROWSER, SEED_PROFILE = "cmuxLaunchSmoke", "Default"
# Made-up sites (RFC 2606 names) and how many cookies each has.
SEED_HOSTS = tuple(f"{sub}example.{tld}" for tld in ("com", "org", "net") for sub in (".", "www.", "app.", "login."))
SEED_COOKIES_PER_HOST = 20
# Seconds from 1601 to 1970: Chromium's cookie times are microseconds since 1601.
CHROMIUM_EPOCH_OFFSET = 11_644_473_600
# Chromium's `Cookies` schema (version 24), the one the app's cookie sync and importer read.
SEED_SCHEMA = """
CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR);
INSERT INTO meta VALUES('version', '24');
INSERT INTO meta VALUES('last_compatible_version', '24');
CREATE TABLE cookies(creation_utc INTEGER NOT NULL, host_key TEXT NOT NULL, top_frame_site_key TEXT NOT NULL,
  name TEXT NOT NULL, value TEXT NOT NULL, encrypted_value BLOB NOT NULL, path TEXT NOT NULL,
  expires_utc INTEGER NOT NULL, is_secure INTEGER NOT NULL, is_httponly INTEGER NOT NULL,
  last_access_utc INTEGER NOT NULL, has_expires INTEGER NOT NULL, is_persistent INTEGER NOT NULL,
  priority INTEGER NOT NULL, samesite INTEGER NOT NULL, source_scheme INTEGER NOT NULL,
  source_port INTEGER NOT NULL, last_update_utc INTEGER NOT NULL, source_type INTEGER NOT NULL,
  has_cross_site_ancestor INTEGER NOT NULL);
CREATE UNIQUE INDEX cookies_unique_index ON cookies(host_key, top_frame_site_key, has_cross_site_ancestor,
  name, path, source_scheme, source_port);
"""


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    import select
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


class CannotRun(Exception):
    pass


def seed_cookie_sync_home(home: Path, bundle_id: str, now: float | None = None) -> dict:
    """Makes HOME the home of a person who imported a Chromium profile's cookies into the app BUNDLE_ID and keeps
    them in sync, from nothing: every value is made up here, and no browser, profile or keychain is read.

    What the app reads at launch (Packages/macOS/CmuxNext: BrowserImportGate.follow, ImportCookieSync.reconcile,
    then the Rust sync's thread `cmux-cookie-sync`, which copies the database and opens the copy with its SQLite):

      .config/cmux/cmux-next.json                                browser.import.enabled and .cookieSync, both true
      Library/Application Support/BUNDLE_ID/BrowserImport/sources.json
                                                                 one ImportSourceRecord with syncedCookieFile
      Library/Application Support/cmux-launch-smoke/Chromium/Default/Network/Cookies
                                                                 that file: a Chromium cookie store with rows

    The store is not in a browser's own folder, so the app's browser detection finds no browser in this home. No
    baseline is written (BrowserImport/cookie-sync/ stays empty): the sync's first scan then saves its own and
    reports nothing changed, so the app imports nothing and never asks the Keychain for a browser's key. That is
    the app's code of today. SEED_BROWSER holds it for a build that imports at its first scan: with no Keychain
    item name and no cookie reader (CookieImporter.read) it reads no key and saves no baseline, so the arm is
    not-run, never a Keychain dialog on the host. Returns what the run checks afterwards: the source's key, the
    baseline folder, and the hosts and rows written.
    """
    import sqlite3  # here, so a Python without it is this arm's cannot-run only

    settings = home / ".config" / "cmux" / "cmux-next.json"
    settings.parent.mkdir(parents=True, exist_ok=True)
    settings.write_text(json.dumps({"browser": {"import": {"enabled": True, "cookieSync": True}}}, indent=2) + "\n")
    database = (home / "Library" / "Application Support" / "cmux-launch-smoke" / "Chromium" / SEED_PROFILE
                / "Network" / "Cookies")
    database.parent.mkdir(parents=True, exist_ok=True)
    stamp = int(((time.time() if now is None else now) + CHROMIUM_EPOCH_OFFSET) * 1_000_000)
    rows = []
    for host in SEED_HOSTS:
        for index in range(SEED_COOKIES_PER_HOST):
            # As Chrome stores a cookie on macOS: an empty value and a "v10" blob. These bytes are a digest of a
            # made-up label, not a cookie encrypted with any key.
            blob = b"v10" + hashlib.sha256(f"cmux launch smoke {host} {index}".encode()).digest()
            rows.append((stamp + len(rows), host, "", f"smoke_{index}", "", blob, "/", stamp + 30 * 86400 * 1_000_000,
                         1, index % 2, stamp, 1, 1, 1, index % 3 - 1, 2, 443, stamp, 0, 0))
    conn = sqlite3.connect(str(database))
    try:
        conn.executescript(SEED_SCHEMA)
        conn.executemany("INSERT INTO cookies VALUES(" + ",".join("?" * 20) + ")", rows)
        conn.commit()
    finally:
        conn.close()
    store = home / "Library" / "Application Support" / bundle_id / "BrowserImport"
    store.mkdir(parents=True, exist_ok=True)
    profile_id = "5eed0000-0000-4000-8000-00000c00c1e5"  # made up: the cmux browser profile the cookies went to
    record = {"browser": SEED_BROWSER, "profileDirectory": SEED_PROFILE, "displayName": "Launch smoke profile",
              "profileName": "Launch smoke", "proposedProfileID": profile_id, "targetProfileID": profile_id,
              "syncedCookieFile": database.as_uri()}
    (store / "sources.json").write_text(json.dumps([record], sort_keys=True))
    return {"source": f"{SEED_BROWSER}/{SEED_PROFILE}", "state_dir": str(store / "cookie-sync"),
            "hosts": len(SEED_HOSTS), "rows": len(rows)}


def cookie_sync_scanned(seed: dict) -> dict | None:
    """The baseline the app's cookie sync saved of the seeded store (cmux-cookie-sync baseline.rs: one
    `*.fingerprint` JSON per source, written after its first read), as {"hosts": N}; None until it is there.
    It exists only after the sync's thread opened the store's copy with its SQLite and read every row."""
    try:
        files = sorted(Path(seed["state_dir"]).glob("*.fingerprint"))
    except OSError:
        return None
    for path in files:
        try:
            saved = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        if isinstance(saved, dict) and saved.get("source") == seed["source"] and isinstance(saved.get("hosts"), dict):
            return {"hosts": len(saved["hosts"])}
    return None


def log(message: str) -> None:
    print(message, flush=True)


def signing_keychains_present() -> list[str]:
    """scripts/ci/lib/signing-runtime-guard.sh: bundle code never runs while this job holds a signing keychain."""
    state = os.environ.get("CMUX_SIGNING_KEYCHAIN_STATE_DIR") or (
        os.path.join(os.environ["RUNNER_TEMP"], "cmux-signing-keychain") if os.environ.get("RUNNER_TEMP") else "")
    if not state or not os.path.isdir(state):
        return []
    return sorted(name[:-len(".password")] for name in os.listdir(state) if name.endswith(".password"))


def gui_session_problem() -> str | None:
    """A Mac process outside an Aqua session gets no working window server (CEF hangs the main thread)."""
    if sys.platform != "darwin" or os.environ.get("CMUX_FRESH_SMOKE_SKIP_SESSION_CHECK") == "1":
        return None
    try:
        name = run_bounded(["launchctl", "managername"], capture_output=True, text=True, timeout=10).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return "launchctl managername did not answer"
    return None if name == "Aqua" else f"this process is in a {name or 'unknown'} session, not Aqua (no GUI)"


def bundle_info(app: Path) -> tuple[str, str]:
    with open(app / "Contents" / "Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    return info["CFBundleIdentifier"], info["CFBundleExecutable"]


LIVE_COPY_SIGNALS = (signal.SIGTERM, signal.SIGKILL)


def live_copies(bundle_id: str) -> list[dict]:
    """The apps of BUNDLE_ID that run on this host outside every smoke's cmux-fresh-* root: pid and bundle, by the
    main executable each command line names (`<bundle>.app/Contents/MacOS/<CFBundleExecutable>`). A classic cmux
    of the bundle id terminates every other copy of it that launches (Sources/AppDelegate.swift
    observeDuplicateLaunches: terminate, then forceTerminate), so a launch beside one ends by a signal 2 s in with no
    crash report (2026-11-27: a classic NIGHTLY left running in one CI Mac's console session failed builds
    4591789366301 and 4593744440101 there, while another Mac passed 4592220755201 and 4594117542401)."""
    found = []
    for pid, args in user_processes():
        head, sep, rest = args.partition(".app/Contents/MacOS/")
        if not sep:
            continue
        bundle = head + ".app"
        if os.path.basename(os.path.dirname(os.path.dirname(bundle))).startswith("cmux-fresh-") or "/cmux-fresh-" in bundle:
            continue
        try:
            with open(os.path.join(bundle, "Contents", "Info.plist"), "rb") as handle:
                info = plistlib.load(handle)
        except (OSError, ValueError, plistlib.InvalidFileException):
            continue
        executable = str(info.get("CFBundleExecutable") or "")
        if info.get("CFBundleIdentifier") != bundle_id or not executable:
            continue
        if rest != executable and not rest.startswith(executable + " "):
            continue
        found.append({"pid": pid, "bundle": bundle, "version": str(info.get("CFBundleShortVersionString") or "")})
    return found


def stopped_by_live_copy(bundle_id: str, status: int | None, elapsed: float, crashes: list, exceptions: list,
                         copies: list[dict]) -> None:
    """CannotRun when the launch ended by SIGTERM or SIGKILL, with no crash report and no uncaught exception, while
    another copy of BUNDLE_ID ran on the host (COPIES, read at launch): that copy stopped it (live_copies), and the
    host cannot smoke this bundle until it quits. A crash is a crash whatever else runs: its signal is another, or
    it leaves a report."""
    if status is None or -status not in LIVE_COPY_SIGNALS or crashes or exceptions or not copies:
        return
    named = ", ".join(f"pid {copy['pid']} {copy['bundle']} {copy['version']}".rstrip() for copy in copies[:5])
    raise CannotRun(f"the app was stopped by signal {-status} {elapsed:.1f}s after launch, with no crash report, while "
                    f"another copy of {bundle_id} ran on this host ({named}); a classic cmux of this bundle id "
                    f"terminates every other copy that launches, so this host cannot smoke it until that copy quits")


def copy_app(source: Path, root: Path) -> Path:
    dest = root / "app" / source.name
    dest.parent.mkdir(exist_ok=True)
    # Fleet captures can stage just this validator. Use the clone fast path
    # when its sibling ships with it and the regular copy in either layout.
    script_dir = Path(__file__).resolve().parent
    if (script_dir / "apfs_clone.py").is_file():
        sys.path.insert(0, str(script_dir))
        import apfs_clone

        if apfs_clone.clone_directory(source, dest):
            return dest
    if shutil.which("ditto"):
        run_bounded(["ditto", str(source), str(dest)], check=True, timeout=600)
    else:
        shutil.copytree(source, dest, symlinks=True)
    return dest


def copy_app_from_dmg(dmg: Path, root: Path) -> Path:
    mount = root / "mnt"
    mount.mkdir()
    try:
        run_bounded(["hdiutil", "attach", str(dmg), "-nobrowse", "-readonly", "-mountpoint", str(mount)],
                       check=True, stdout=subprocess.DEVNULL, timeout=300)
        apps = sorted(mount.glob("*.app"))
        if not apps:
            raise CannotRun(f"no app in {dmg}")
        return copy_app(apps[0], root)
    finally:
        forget_apps(mount)  # the mounted app's record, too, before the image goes
        detach(mount)


LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"


def forget_apps(root: Path) -> list[str]:
    """Unregister every app bundle under ROOT (nested apps too) from LaunchServices, by path; never raises.

    LaunchServices keeps the record of a copy the run launched after the run deletes it, and a later
    `open -a "cmux NIGHTLY"` or bundle-id lookup on the Mac could pick the dead copy ("The application
    can't be opened": cmux12s, 2026-11-16, 22 dead cmux-fresh-* NIGHTLY records). Returns the paths
    lsregister accepted."""
    if not os.path.exists(LSREGISTER) or not root.is_dir():
        return []
    forgotten = []
    for dirpath, dirnames, _ in os.walk(root, followlinks=False):
        for name in dirnames:
            if not name.endswith(".app"):
                continue
            bundle = os.path.join(dirpath, name)
            if os.path.islink(bundle):  # never take back, through a link, an app the run did not make
                continue
            try:
                if run_bounded([LSREGISTER, "-u", bundle], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                  timeout=60).returncode == 0:
                    forgotten.append(bundle)
            except (OSError, subprocess.SubprocessError):
                pass
    return forgotten


def detach(mount: Path) -> None:
    """Detach the image if it is attached (a timed-out attach may still finish), forcing it if needed; never raises."""
    if not os.path.ismount(mount):
        return
    for args in (["hdiutil", "detach", str(mount)], ["hdiutil", "detach", "-force", str(mount)]):
        try:
            if run_bounded(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120).returncode == 0:
                return
        except (OSError, subprocess.SubprocessError):
            pass
    log(f"warning: could not detach {mount}")


# The app's updater stays off in every copy a harness starts (ManagedUpdatePolicy.environmentKey, a forced
# DisableAutoUpdate for that one process). A copy of an older build otherwise sees a newer one, downloads it, and
# Sparkle's installer asks the unattended Mac for an administrator password (launch_tti_check's cold_install round,
# 2026-11-22). A harness that measures a real Sparkle update passes updater=True.
UPDATER_OFF_VARIABLE = "CMUX_DISABLE_AUTO_UPDATE"

# Stage 0 (LaunchShell) in a no-activate launch (AppEnvironment.launchShellKey). The warm launches set it, so each
# writes launch_shell.* and the board's saved-image row (app_warm_launch_stub_visible_idle_median_ms) fills beside the
# relaunch-to-Home row, which then times the launch a person gets, stage 0 included.
LAUNCH_SHELL_VARIABLE = "CMUX_NEXT_LAUNCH_SHELL"


# A bench arm's own app variables (scripts/measure/beachball-long-chat.sh arm-env=): CMUX_FRESH_HOME_ARM_ENV="K=V+K=V"
# names them, and only the names here may reach the app; every other runner variable stays out, as below.
ARM_ENV_VARIABLE = "CMUX_FRESH_HOME_ARM_ENV"
ARM_ENV_ALLOWED = frozenset({"CMUX_NEXT_LARGE_CHAT_RENDERERS"})


def arm_env(text: str | None) -> dict[str, str]:
    """TEXT's K=V+K=V pairs; ValueError for a name outside ARM_ENV_ALLOWED or an item with no '='."""
    pairs: dict[str, str] = {}
    for item in filter(None, (text or "").split("+")):
        name, sep, value = item.partition("=")
        if not sep or name not in ARM_ENV_ALLOWED:
            raise ValueError(f"arm env {item!r}: only {sorted(ARM_ENV_ALLOWED)} may reach the app, as NAME=VALUE")
        pairs[name] = value
    return pairs


def fresh_env(root: Path, socket_path: Path, marks_fd: int, updater: bool = False,
              launch_shell: bool = False) -> dict[str, str]:
    """No runner variable reaches the app (no token, no key, no CMUX_* routing): only these. The app's updater is
    off (UPDATER_OFF_VARIABLE) unless UPDATER. LAUNCH_SHELL: stage 0 (LaunchShell, the saved image of the last
    window) runs as in a person's launch (LAUNCH_SHELL_VARIABLE); a no-activate launch skips it otherwise."""
    home = root / "h"
    for sub in ("Library/Preferences", "Library/Application Support", "Library/Caches", "Library/Logs"):
        (home / sub).mkdir(parents=True, exist_ok=True)
    (root / "t").mkdir(exist_ok=True)
    user = os.environ.get("USER") or os.environ.get("LOGNAME") or ""
    env = {
        "HOME": str(home),
        "CFFIXED_USER_HOME": str(home),
        "TMPDIR": str(root / "t") + "/",
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "USER": user,
        "LOGNAME": user,
        "LANG": "en_US.UTF-8",
        "SHELL": "/bin/zsh",
        "CMUX_NEXT_SOCKET_PATH": str(socket_path),
        "CMUX_NEXT_SOCKET_MODE": "allowAll",
        "CMUX_NEXT_NO_ACTIVATE": "1",
        "CMUX_NEXT_LAUNCH_MARKS_FD": str(marks_fd),
    }
    if not updater:
        env[UPDATER_OFF_VARIABLE] = "1"
    if launch_shell:
        env[LAUNCH_SHELL_VARIABLE] = "1"
    env.update(arm_env(os.environ.get(ARM_ENV_VARIABLE)))
    return env


def login_keychain(env: dict) -> None:
    """A login keychain in ENV's fresh home, as a real install has.

    Without one, a Release or nightly bundle's Chromium creates "cmux Safe Storage" through a Keychain dialog
    nobody answers: "Keychain Not Found" over the window (runs 41419773317, 41582798853), and every quit of
    post-update-hitches.py held in CefShutdown behind a worker in SecItemAdd -> AuthorizationCopyRights (12 of
    12 hang files, cmuxterm-hq#11994). CMUX_MOCK_KEYCHAIN=1 is no way out here: the app drops an inherited
    CMUX_MOCK_KEYCHAIN at launch (LaunchIdentity.inheritedKeys strips every inherited CMUX* variable but the
    CMUX_NEXT_* knobs), so only a copy's own LSEnvironment can set it. Every `security` call runs with the
    home's own HOME and CFFIXED_USER_HOME, so the keychain, its search list and the default are the fresh
    home's: the runner account's own keychain settings are untouched (checked on cmux11s: default and search
    list unchanged). A home that already has the keychain keeps it."""
    home = Path(env["HOME"])
    keychain = home / "Library" / "Keychains" / "login.keychain-db"
    keychain.parent.mkdir(parents=True, exist_ok=True)
    scoped = {"HOME": env["HOME"], "CFFIXED_USER_HOME": env["CFFIXED_USER_HOME"], "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
              "USER": env.get("USER", "")}
    steps = [] if keychain.exists() else [["create-keychain", "-p", "", str(keychain)]]
    steps += [["list-keychains", "-d", "user", "-s", str(keychain)],
              ["default-keychain", "-d", "user", "-s", str(keychain)],
              ["set-keychain-settings", str(keychain)]]
    for args in steps:
        done = subprocess.run(["security", *args], env=scoped, capture_output=True, text=True, timeout=30,
                              start_new_session=True)
        if done.returncode != 0:
            raise CannotRun(f"security {args[0]} in the fresh home failed: {done.stderr.strip()[:300]}")
    log(f"fresh home login keychain: {keychain}")


def lock_stem(bundle_id: str) -> str:
    """The lock's name, per account: the defaults domain it guards is the account's own, and a lock another account
    made in the shared /tmp cannot be opened (EACCES; startup-matrix fresh-install on a shared Mac, 2026-11-29)."""
    return f"cmux-fresh-smoke-{os.getuid()}-{bundle_id}"


class DefaultsAside:
    """The bundle's defaults domain, set aside for the run under a per-bundle lock and put back after it.

    `defaults export` of a domain that does not exist writes an empty dictionary, so the copy always
    exists and putting it back also removes whatever the app wrote. The copy lives beside the lock,
    outside the run's temp root, so a harness that is killed mid-run (a step timeout) leaves it for the
    next run to put back before it sets anything aside. Any export, delete or import that fails is
    CannotRun: the gate fails closed and the copy stays for the next run."""

    def __init__(self, bundle_id: str, root: Path):
        self.bundle_id = bundle_id
        self.tool = os.environ.get("CMUX_FRESH_SMOKE_DEFAULTS_TOOL") or shutil.which("defaults")
        lock_dir = os.environ.get("CMUX_FRESH_SMOKE_LOCK_DIR") or "/tmp"
        stem = os.path.join(lock_dir, lock_stem(bundle_id))
        self.lock_path = stem + ".lock"
        self.backup = Path(stem + ".aside.plist")
        self.lock = None

    def defaults(self, *args: str) -> int:
        return run_bounded([self.tool, *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              timeout=60).returncode

    def holds_keys(self) -> bool:
        """Whether the domain still has any key (cfprefsd answers an emptied domain as {}, exit 0)."""
        probe = self.backup.with_name(self.backup.name + ".probe")
        try:
            if self.defaults("export", self.bundle_id, str(probe)) != 0 or not probe.exists():
                return True  # cannot tell: treat it as not cleared
            try:
                with open(probe, "rb") as handle:
                    return bool(plistlib.load(handle))
            except Exception:
                return True
        finally:
            probe.unlink(missing_ok=True)

    def clear(self) -> None:
        """Delete the domain (it fails when there is nothing to delete) and confirm it holds no key."""
        self.defaults("delete", self.bundle_id)
        if self.holds_keys():
            raise CannotRun(f"could not delete the {self.bundle_id} defaults; the copy stays in {self.backup}")

    def put_back(self) -> None:
        """Restore the copy set aside (this run's, or one a killed run left), then forget it."""
        if not self.backup.exists():
            return
        self.clear()
        if self.defaults("import", self.bundle_id, str(self.backup)) != 0:
            raise CannotRun(f"could not put back the {self.bundle_id} defaults; they stay set aside in {self.backup}")
        self.backup.unlink()

    def __enter__(self):
        if not self.tool:
            log("note: no defaults tool here; the app's defaults are not set aside")
            return self
        self.lock = open(self.lock_path, "a")
        wait = float(os.environ.get("CMUX_FRESH_SMOKE_LOCK_WAIT_SECONDS", 900))
        deadline = time.monotonic() + wait
        while True:
            try:
                fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    self.lock.close()
                    raise CannotRun(f"another fresh-home smoke of {self.bundle_id} held {self.lock_path} for {wait:.0f}s")
                time.sleep(1)
        try:
            if self.backup.exists():
                log(f"note: putting back the {self.bundle_id} defaults an earlier smoke left set aside")
                self.put_back()
            partial = self.backup.with_name(self.backup.name + ".partial")
            partial.unlink(missing_ok=True)
            if self.defaults("export", self.bundle_id, str(partial)) != 0 or not partial.exists():
                partial.unlink(missing_ok=True)
                raise CannotRun(f"could not export the {self.bundle_id} defaults; nothing was set aside")
            os.replace(partial, self.backup)
            self.clear()  # on failure the copy stays: the delete may have half-run
        except BaseException:
            self.release()
            raise
        return self

    def release(self) -> None:
        if self.lock is not None:
            fcntl.flock(self.lock, fcntl.LOCK_UN)
            self.lock.close()
            self.lock = None

    def __exit__(self, *_exc):
        if not self.tool:
            return False
        try:
            self.put_back()
        finally:
            self.release()
        return False


# The default the app keeps its last launch snapshot's path in, per session (LaunchSnapshotLocation.key).
LAUNCH_SNAPSHOT_KEY_PREFIX = "cmuxNext.launchSnapshotPath."


def defaults_before(bundle_id: str) -> dict:
    """What the bundle's defaults domain holds just before a launch: its key names, sorted, and the value of
    every `cmuxNext.launchSnapshotPath.*` key (no other key's value). A HOME of its own does not give a launch
    its own defaults: cfprefsd keeps the domain in the account's real preferences, so a key here was written by
    an earlier launch of the bundle. `error` (and no keys) when the domain could not be read; {} with no tool."""
    tool = os.environ.get("CMUX_FRESH_SMOKE_DEFAULTS_TOOL") or shutil.which("defaults")
    if not tool:
        return {}
    try:
        done = run_bounded([tool, "export", bundle_id, "-"], capture_output=True, timeout=60)
    except (OSError, subprocess.SubprocessError) as error:
        return {"error": f"defaults export: {error}"}
    if done.returncode != 0:
        return {"error": f"defaults export exited {done.returncode}: {done.stderr.decode(errors='replace')[:200]}"}
    try:
        domain = plistlib.loads(done.stdout)
    except Exception as error:  # noqa: BLE001 - any unreadable export is "cannot tell"
        return {"error": f"defaults export unreadable: {error}"}
    if not isinstance(domain, dict):
        return {"error": f"defaults export is a {type(domain).__name__}, not a dictionary"}
    keys = sorted(str(key) for key in domain)
    return {"keys": keys,
            "launch_snapshot_paths": {key: domain[key] for key in keys if key.startswith(LAUNCH_SNAPSHOT_KEY_PREFIX)}}


def snapshot(socket_path: Path, timeout: float = 5.0, request: int = 1) -> dict | None:
    """snapshot.get over the release control socket (newline-delimited JSON), None while it does not answer."""
    if not socket_path.exists():
        return None
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            sock.connect(str(socket_path))
            sock.sendall(b'{"id": %d, "method": "snapshot.get", "params": {}}\n' % request)
            buffer = b""
            while b"\n" not in buffer:
                chunk = sock.recv(1 << 20)
                if not chunk:
                    return None
                buffer += chunk
        reply = json.loads(buffer.split(b"\n", 1)[0])
    except (OSError, ValueError):
        return None
    result = reply.get("result")
    if not isinstance(result, dict):
        return None
    docks = control_call(socket_path, "docks.state", timeout, request + 1)
    if isinstance(docks, dict):
        result["window_docks"] = docks.get("window_docks") or []
    return result


def control_reply(socket_path: Path, method: str, params: dict, timeout: float, request: int) -> dict:
    """One control-socket call's whole reply; {"error": why} when it does not answer."""
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            sock.connect(str(socket_path))
            sock.sendall(json.dumps({"id": request, "method": method, "params": params}).encode() + b"\n")
            buffer = b""
            while b"\n" not in buffer:
                chunk = sock.recv(1 << 20)
                if not chunk:
                    return {"error": "the app closed the connection"}
                buffer += chunk
        reply = json.loads(buffer.split(b"\n", 1)[0])
    except (OSError, ValueError) as error:
        return {"error": f"{type(error).__name__}: {error}"}
    return reply if isinstance(reply, dict) else {"error": "the reply is no object"}


def control_call(socket_path: Path, method: str, timeout: float, request: int) -> object:
    """One control-socket call's result, None while it does not answer or answers an error."""
    return control_reply(socket_path, method, {}, timeout, request).get("result")


def app_daemons(app: Path) -> tuple[list[str], list[str]]:
    """This user's app daemons (cmux-tui --headless --session cmux-app...; a Chief's is cmux-chief-...): the
    sessions of those whose program is below APP (this launch's), and the others of such a session (of each app
    session when this launch has none) as "pid N PROGRAM (SESSION)"."""
    own, others = [], []
    for pid, args in user_processes():
        session = re.search(r" --session (cmux-app\S*)", args)
        if session and " --headless" in args:
            if args.startswith((f"{app}/", f"{os.path.realpath(app)}/")):
                own.append(session[1])
            else:
                others.append((session[1], f"pid {pid} {args.partition(' --')[0]} ({session[1]})"))
    return own, [text for session, text in others if not own or session in own]


def daemon_at_end(socket_path: Path, app: Path) -> list[dict]:
    """The app's daemon_state and daemon_failure (snapshot.get topology): one read, and when it is not clean one
    more DAEMON_REREAD_SECONDS later (a reconnect in work). None (no answer, no field) is not judged, as is
    "connected" with no daemon of this launch (`of_launch` False: no pass). Each read is said in the log."""
    reads: list[dict] = []
    for request in (2, 3):
        snap = snapshot(socket_path, request=request)
        topology = (snap or {}).get("topology") or {}
        state = topology.get("daemon_state")
        reads.append({"state": state if isinstance(state, str) else None,
                      "failure": str(topology.get("daemon_failure") or "")[:300] or None})
        if state == "connected" and not app_daemons(app)[0]:
            reads[-1]["of_launch"] = False
        log("daemon: " + ("not judged (not of this launch)" if "of_launch" in reads[-1] else reads[-1]["state"]
                          or f"not judged ({'no field' if snap else 'no answer'})"))
        if request == 3 or (reads[0]["state"] in (None, "connected") and not reads[0]["failure"]):
            break
        time.sleep(float(os.environ.get("CMUX_FRESH_SMOKE_DAEMON_REREAD_SECONDS", DAEMON_REREAD_SECONDS)))
    return reads


def new_tab_sync(socket_path: Path, deadline: float) -> tuple[str, dict | None]:
    """Probe the read barrier that refused New Tab on build 4905109572501 (ControlRouter+Barrier.swift).
    One read only. Never log the snapshot or the error's cause. A slow or lost reply is inconclusive."""
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(max(0, deadline - time.monotonic()))
            sock.connect(str(socket_path))
            sock.settimeout(max(0, deadline - time.monotonic()))
            sock.sendall(b'{"id":5,"method":"snapshot.get","params":{"after":"sync"}}\n')
            line = bytearray()
            while len(line) < 1 << 20:
                left = deadline - time.monotonic()
                if left <= 0:
                    return "unknown", None
                sock.settimeout(left)
                chunk = sock.recv(65536)
                if not chunk:
                    return "unknown", None
                line.extend(chunk)
                if b"\n" in chunk:
                    break
            else:
                return "unknown", None
        reply = json.loads(line.partition(b"\n")[0])
    except (OSError, ValueError, RecursionError):
        return "unknown", None
    if time.monotonic() >= deadline or not isinstance(reply, dict) or reply.get("id") != 5:
        return "unknown", None
    result, error = reply.get("result"), reply.get("error")
    if reply.get("ok") is True and isinstance(result, dict) and result.get("sequence") is not None:
        return "ready", result
    if isinstance(error, dict) and error.get("code") == "unavailable":
        data = error.get("data")
        if isinstance(data, dict) and data.get("not_run") is True:
            return "not_run", None
    return "unknown", None


def tab_ids(result: dict | None) -> set[str] | None:
    """Compare complete tab lists only. A missing baseline could make an existing tab look new."""
    if result is None:
        return None
    try:
        topology = result["topology"]
        if topology["daemon_state"] != "connected" or topology.get("daemon_failure"):
            return None
        nodes = [topology]
        for field in ("workspaces", "screens", "panes", "tabs"):
            if any(not isinstance(node[field], list) for node in nodes):
                return None
            nodes = [child for node in nodes for child in node[field]]
        ids = {tab["id"] for tab in nodes}
    except (KeyError, TypeError):
        return None
    if ids and len(ids) == len(nodes) and all(isinstance(key, str) and key.strip() for key in ids):
        return ids
    return None


def new_tab_action(app: Path, socket_path: Path, env: dict[str, str], baseline: dict | None) -> str:
    """One signed canary action in this launch's private home. No new launch or retry.
    The command and confirming barrier share three seconds, plus process cleanup on timeout.
    Neither CLI output nor tab IDs leave this probe. Only a fresh ID proves creation."""
    before = tab_ids(baseline)
    if not before or run_bounded is subprocess.run:  # standalone captures lack process-tree cleanup
        return "unknown"
    cli = app / "Contents" / "Resources" / "bin" / "cmux"
    budget = 3
    deadline = time.monotonic() + budget
    try:
        done = run_bounded([str(cli), "--app-socket", str(socket_path), "--json", "tab", "new-page"],
                           cwd=env["HOME"], env={**env, "CMUX_SOCKET_PATH": str(socket_path)},
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=budget)
    except subprocess.TimeoutExpired:
        # The app might already have taken the action. Never retry it or judge the build on a slow host.
        log("New Tab CLI timed out, creation unknown")
        return "unknown"
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    if time.monotonic() >= deadline:
        log("New Tab CLI exceeded the probe budget, creation unknown")
        return "unknown"
    if done.returncode:
        return "action_failed" if done.returncode > 0 else "unknown"
    _, result = new_tab_sync(socket_path, deadline)
    after = tab_ids(result)
    if time.monotonic() >= deadline:
        log("New Tab confirmation timed out, creation unknown")
        return "unknown"
    if not after:
        return "unknown"
    return "created" if after - before else "no_new_id"


def computer_use_at_end(app: Path, env: dict[str, str], gate: Path | None = None) -> dict:
    """The bundled CLI reaches its own daemon by bundle identity. Keep only its status fields in the report."""
    if why := screenshot_refusal(gate or UNATTENDED_CAPTURE):
        # `status` starts the worker, the app's Screen Sharing helper, from this fresh HOME: a new executable path
        # every run, so macOS asks for Screen Recording again on a screen nobody answers. Not started there.
        return {"state": "skipped", "reason": f"the worker is not started: {why}"}
    cli = app / "Contents" / "Resources" / "bin" / "cmux"
    try:
        # Its caller retries for 30 s and a final worker endpoint request can take another 10 s.
        done = run_bounded([str(cli), "computer-use", "status", "--json"], env=env, cwd=env["HOME"],
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=45)
        reply = json.loads(done.stderr if done.returncode else done.stdout)
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        return {"state": "error", "reason": str(error)}
    if done.returncode and isinstance(reply, dict):
        reason = reply.get("message")
        code = reply.get("code")
        if isinstance(reason, str) and reason:
            if code == "computer_use_off":
                return {"state": "off", "reason": reason}
            # The worker reports permission_missing directly. An unavailable endpoint wraps the grant in its reason.
            grant = reason.lower().replace("_", " ").replace("-", " ")
            if code == "permission_missing" or (code == "computer_use_unavailable" and
                    any(name in grant for name in ("accessibility", "screen recording", "permission missing", "tcc"))):
                return {"state": "unavailable", "reason": reason}
            return {"state": "error", "reason": reason}
    elif isinstance(reply, dict):
        mode, reason = reply.get("mode"), reply.get("reason")
        if isinstance(mode, str) and mode and (reason is None or isinstance(reason, str)):
            return {"state": "off" if mode == "off" else "ready", "mode": mode, "reason": reason}
    return {"state": "error", "reason": "unrecognized Computer Use status reply"}


def computer_use_failure(status: dict | None) -> str | None:
    if status:
        reason = status.get("reason") or ""
        if status["state"] in ("off", "error") or "cmux remote" in reason.lower():
            return f"Computer Use: {reason or status['state']}"
    return None


def daemon_down(reads: list[dict] | None, app: Path) -> str | None:
    """Why READS fail the launch: the last tells a daemon failure, or both are not connected; with the live app
    daemons of other launches, a possible cause."""
    if reads and reads[-1]["failure"]:
        why = f"the app's daemon (cmux-tui) failed: {reads[-1]['failure']}"
    elif reads and len(reads) == 2 and all(read["state"] not in (None, "connected") for read in reads):
        why = (f"the app's daemon (cmux-tui) was not connected when the watch ended ({reads[0]['state']}) "
               f"and at the next read ({reads[1]['state']})")
    else:
        return None
    own, others = app_daemons(app)
    return (f"{why}; daemons of {' or '.join(sorted(set(own))) or 'an app session'} that are not of this launch: "
            f"{', '.join(others[:3]) or 'none'}")


def visible_windows(snap: dict | None) -> int:
    windows = ((snap or {}).get("topology") or {}).get("windows") or []
    return sum(1 for window in windows if isinstance(window, dict) and window.get("visible"))


def shown_workspaces(snap: dict | None) -> set:
    """Workspaces a visible window shows: its stage's, and each of its unhidden edge docks' (`docks.state`
    `window_docks`, which `snapshot()` folds in). Home is the store's home workspace docked at the window's
    left edge (HomeService.ensureHomeWorkspace, then windowHomes.ensureDocks), so it is never a window's
    `workspace`: a fresh install revealed Home in about 4 s while a stage-only check missed it for 150 s."""
    topology = (snap or {}).get("topology") or {}
    visible = [window for window in topology.get("windows") or [] if isinstance(window, dict) and window.get("visible")]
    shown = {window.get("workspace") for window in visible}
    windows = {window.get(field) for window in visible for field in ("id", "key")} - {None}
    for dock in (snap or {}).get("window_docks") or []:
        if isinstance(dock, dict) and not dock.get("hidden") and dock.get("window") in windows:
            shown.add(dock.get("workspace"))
    return shown - {None}


def home_tab(snap: dict | None) -> dict | None:
    """Home's page tab, selected in a pane of a workspace a visible window shows (stage or dock); None otherwise."""
    topology = (snap or {}).get("topology") or {}
    shown = shown_workspaces(snap)
    for workspace in topology.get("workspaces") or []:
        if not isinstance(workspace, dict) or not {workspace.get("id"), workspace.get("key")} & shown:
            continue
        for screen in workspace.get("screens") or []:
            for pane in (screen or {}).get("panes") or []:
                for tab in (pane or {}).get("tabs") or []:
                    if isinstance(tab, dict) and tab.get("page") == HOME_PAGE and tab.get("id") == pane.get("selected_tab"):
                        return tab
    return None


def first_run_home_tab(snap: dict | None) -> dict | None:
    """Home's page tab with nothing selected in its pane, in a workspace a visible window shows; None otherwise.

    This alone does not prove a healthy launch. It counts only with FIRST_RUN_MARK, the app's word that
    its first-run page is what covers Home.
    """
    topology = (snap or {}).get("topology") or {}
    shown = shown_workspaces(snap)
    for workspace in topology.get("workspaces") or []:
        if not isinstance(workspace, dict) or not {workspace.get("id"), workspace.get("key")} & shown:
            continue
        for screen in workspace.get("screens") or []:
            for pane in (screen or {}).get("panes") or []:
                if (pane or {}).get("selected_tab") is not None:
                    continue
                for tab in (pane or {}).get("tabs") or []:
                    if isinstance(tab, dict) and tab.get("page") == HOME_PAGE:
                        return tab
    return None


def first_chat_tab(snap: dict | None) -> dict | None:
    """An agent chat tab selected on a visible window's stage; None otherwise.

    A fresh launch opens the first agent chat in its own workspace (OnboardingService.openFirstChat, #48416), so
    the window shows that chat, not Home, and the app writes no first-run mark: every such launch failed as
    "Home did not render ... first_run.history_import_shown missing" with the chat up.
    """
    topology = (snap or {}).get("topology") or {}
    staged = {window.get("workspace") for window in topology.get("windows") or []
              if isinstance(window, dict) and window.get("visible")} - {None}
    for workspace in topology.get("workspaces") or []:
        if not isinstance(workspace, dict) or not {workspace.get("id"), workspace.get("key")} & staged:
            continue
        for screen in workspace.get("screens") or []:
            for pane in (screen or {}).get("panes") or []:
                for tab in (pane or {}).get("tabs") or []:
                    if isinstance(tab, dict) and tab.get("kind") == "agent" and tab.get("id") == pane.get("selected_tab"):
                        return tab
    return None


def home_rendered(snap: dict | None, marks: dict[str, float]) -> bool:
    """A visible window committed a frame showing Home, the first-run page the app opened over Home, or the first
    agent chat the app opens on a fresh launch."""
    if RENDER_MARK not in marks:
        return False
    return (bool(home_tab(snap)) or (FIRST_RUN_MARK in marks and bool(first_run_home_tab(snap)))
            or bool(first_chat_tab(snap)))


def first_workspace_chat(snap: dict | None) -> dict | None:
    """The new chat tab a fresh launch opens (cmux#86725), or None: a visible window shows a workspace that is not
    Home, and the window's focused pane, in that workspace, has a tab of CHAT_KIND selected."""
    topology = (snap or {}).get("topology") or {}
    for window in topology.get("windows") or []:
        if not isinstance(window, dict) or not window.get("visible") or not window.get("workspace"):
            continue
        for workspace in topology.get("workspaces") or []:
            if not isinstance(workspace, dict) or window["workspace"] not in (workspace.get("id"), workspace.get("key")):
                continue
            panes = [pane for screen in workspace.get("screens") or [] for pane in (screen or {}).get("panes") or []
                     if isinstance(pane, dict)]
            tabs = [(pane, tab) for pane in panes for tab in pane.get("tabs") or [] if isinstance(tab, dict)]
            if any(tab.get("page") == HOME_PAGE for _, tab in tabs):
                continue
            for pane, tab in tabs:
                if (pane.get("id") == window.get("focused_pane") and tab.get("id") == pane.get("selected_tab")
                        and tab.get("kind") == CHAT_KIND):
                    return tab
    return None


def first_workspace_shown(snap: dict | None, marks: dict[str, float]) -> bool:
    """The first window committed a frame, it shows the first workspace's chat tab, and that tab's page is drawn."""
    return RENDER_MARK in marks and CHAT_MARK in marks and first_workspace_chat(snap) is not None


def made_up_picture(size: int = 32) -> bytes:
    """A one-colour PNG, SIZE pixels wide and high."""
    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    rows = b"".join(b"\0" + b"\x40\x80\xc0" * size for _ in range(size))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


class FirstSession:
    """What the first arm asks of a fresh launch, in this order: the first workspace (first_workspace_shown), its
    composer, then Home. Each `look` goes as far as the app lets it and never waits."""

    PICTURE = "cmux-smoke-picture.png"

    def __init__(self, socket_path: Path):
        self.socket_path = socket_path
        self.picture = socket_path.parent / self.PICTURE
        self.chat: dict | None = None       # the first workspace's chat tab
        self.composer: dict | None = None   # what the composer held once the picture was in it
        self.inserted = False
        self.home_asked: float | None = None
        self.home_at: float | None = None
        self.problem: str | None = None     # why the last step did not go on

    def ready(self, snap: dict | None, marks: dict[str, float]) -> bool:
        """The first workspace is shown and its composer took the picture."""
        if not self.inserted:
            if not first_workspace_shown(snap, marks):
                return False
            self.chat = first_workspace_chat(snap)
            if not self.picture.exists():
                self.picture.write_bytes(made_up_picture())
            if not self.act("insertPhoto", {"path": str(self.picture)}):
                return False
            self.inserted = True
        reply = control_reply(self.socket_path, "chat.composer.get", {}, 5.0, 11)
        held = reply.get("result") if isinstance(reply.get("result"), dict) else {}
        chips = [chip for chip in held.get("attachments") or [] if isinstance(chip, dict)]
        if any(chip.get("name") == self.PICTURE and (chip.get("bytes") or 0) > 0 for chip in chips):
            self.composer, self.problem = held, None
            return True
        self.problem = f"its composer does not hold the picture: {json.dumps(reply)[:300]}"
        return False

    def open_home(self, elapsed: float) -> None:
        if self.act("home.show", {}):
            self.home_asked = elapsed

    def home_shown(self, snap: dict | None, marks: dict[str, float]) -> bool:
        return home_tab(snap) is not None and HOME_MARK in marks

    def act(self, action: str, args: dict) -> bool:
        reply = control_reply(self.socket_path, "action.run", {"action": action, "focus": True, "args": args}, 10.0, 10)
        result = reply.get("result")
        done = not reply.get("error") and reply.get("ok") is not False and not (
            isinstance(result, dict) and result.get("ran") is False)
        self.problem = None if done else f"{action} did not run: {json.dumps(reply)[:300]}"
        return done


def host_load() -> float | None:
    """The host's 1-minute load average now (the first number of `uptime`); None where it cannot be read."""
    try:
        return round(os.getloadavg()[0], 2)
    except (AttributeError, OSError):
        return None


def read_marks(path: Path) -> dict[str, float]:
    marks: dict[str, float] = {}
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return marks
    for line in text.splitlines():
        name, _, ms = line.rpartition(" ")
        try:
            marks.setdefault(name, float(ms))
        except ValueError:
            continue
    return marks


def read_launch_time(path: Path, wait: float = 5.0) -> dict | None:
    """Read this launch's app-owned Home mark from ``launch-times.jsonl``.

    The recorder writes on a files lane after the awaited marks arrive, so a short bounded
    wait is necessary after the socket watch observes Home.  The fresh smoke HOME has no older
    records; the newest valid line is therefore this process's launch.  Malformed or partial
    lines are ignored while the recorder's atomic rewrite completes.
    """
    deadline = time.monotonic() + max(0.0, wait)
    while True:
        records: list[dict] = []
        try:
            for line in path.read_text(errors="replace").splitlines():
                try:
                    value = json.loads(line)
                except (TypeError, ValueError):
                    continue
                if isinstance(value, dict):
                    records.append(value)
        except OSError:
            pass
        if records:
            record = records[-1]
            ms = record.get("reveal_home_ms")
            if not isinstance(ms, (int, float)) or isinstance(ms, bool):
                # Records written before reveal_home_ms was added still have the page mark.
                ms = record.get("home_first_page_ms") if record.get("home_revealed_by") == "mark" else None
            if isinstance(ms, (int, float)) and not isinstance(ms, bool):
                return {"ms": round(float(ms), 1), "revealed_by": record.get("home_revealed_by"),
                        "record": record}
            if "home_revealed_by" in record:
                return {"ms": None, "revealed_by": record.get("home_revealed_by"), "record": record}
        if time.monotonic() >= deadline:
            return None
        time.sleep(0.05)


def app_launch_reading(home: Path, bundle_id: str, rendered_at: float | None, wait: float = 5.0) -> dict | None:
    """Return the persisted app mark and the old wall-clock reading for one launch."""
    record = read_launch_time(home / "Library" / "Application Support" / bundle_id / "launch-times.jsonl", wait)
    if record is None:
        return None
    return {"ms": record["ms"], "source": "launch-times.jsonl", "revealed_by": record["revealed_by"],
            "harness_ms": None if rendered_at is None else round(rendered_at * 1000), "record": record["record"]}


def crash_reports(directory: Path, executable: str, since: float) -> list[Path]:
    if not directory.is_dir():
        return []
    found = []
    for path in directory.iterdir():
        if path.suffix not in (".ips", ".crash") or not path.name.startswith(f"{executable}-"):
            continue
        try:
            if path.stat().st_mtime >= since:
                found.append(path)
        except OSError:
            continue
    return sorted(found)


def crash_report_process(path: Path) -> dict | None:
    """The process a crash report is about: its pid, its parent's pid and its executable's path (each None when
    the report does not say). None when the report names no pid. An .ips is a header line, then a JSON body with
    `pid`, `parentPid` and `procPath`; a .crash has `Process: NAME [PID]`, `Parent Process:` and `Path:` lines."""
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return None
    try:
        body = json.loads(text.partition("\n")[2])
    except ValueError:
        body = None
    if isinstance(body, dict) and isinstance(body.get("pid"), int):
        parent, where = body.get("parentPid"), body.get("procPath")
        return {"pid": body["pid"], "parent": parent if isinstance(parent, int) else None,
                "path": where if isinstance(where, str) and where else None}
    head = text[:8000]
    process = re.search(r"^Process:.*\[(\d+)\]\s*$", head, re.MULTILINE)
    if process is None:
        return None
    parent = re.search(r"^Parent Process:.*\[(\d+)\]\s*$", head, re.MULTILINE)
    where = re.search(r"^Path:\s+(\S.*?)\s*$", head, re.MULTILINE)
    return {"pid": int(process.group(1)), "parent": int(parent.group(1)) if parent else None,
            "path": where.group(1) if where else None}


REPORT_TIME = re.compile(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)(\.\d+)? ([+-]\d{4})")


def report_stamps(path: Path, body_key: str, header_key: str | None, line: str) -> tuple[float, float] | None:
    """A time a crash report gives, as (epoch seconds, how many seconds later it can have been), or None when the
    report does not say: the .ips body's BODY_KEY, else its header's HEADER_KEY (macOS writes that one to the
    whole second, `12:34:56.00`, and it is all there is while the body is not written in full), else a .crash
    file's LINE."""
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return None
    head, _, rest = text.partition("\n")
    stamps: list[tuple[object, float]] = []
    try:
        stamps.append((json.loads(rest).get(body_key), 0.0))
    except (ValueError, AttributeError):
        pass
    if header_key is not None:
        try:
            stamps.append((json.loads(head).get(header_key), 1.0))
        except (ValueError, AttributeError):
            pass
    found = re.search(rf"^{re.escape(line)}\s+(\S.*?)\s*$", text[:8000], re.MULTILINE)
    if found:
        stamps.append((found.group(1), 0.0))
    for stamp, slack in stamps:
        found = REPORT_TIME.fullmatch(stamp) if isinstance(stamp, str) else None
        if found is None:
            continue
        try:
            when = datetime.strptime(f"{found.group(1)} {found.group(3)}", "%Y-%m-%d %H:%M:%S %z").timestamp()
        except ValueError:
            continue
        return when + float(found.group(2) or 0), slack
    return None


def crash_report_time(path: Path) -> tuple[float, float] | None:
    """When the process of a crash report died (report_stamps' form): the .ips body's `captureTime`, else its
    header's `timestamp`, else a .crash file's `Date/Time:` line."""
    return report_stamps(path, "captureTime", "timestamp", "Date/Time:")


def crash_report_launch_time(path: Path) -> float | None:
    """When the process of a crash report was started (epoch seconds), or None when the report does not say: the
    .ips body's `procLaunch`, else a .crash file's `Launch Time:` line."""
    stamp = report_stamps(path, "procLaunch", None, "Launch Time:")
    return None if stamp is None else stamp[0]


NO_PROCESS = "it names no process"
NO_PROCESS_REREAD_SECONDS = 3.0
# How long after a launch's app ENDED its crash report is looked for as evidence, the verdict's wait included. A
# build's first report took macOS more than the verdict's 10 s in 4 of 5 crashes on fleet hosts (2026-11-11).
EVIDENCE_REPORT_WAIT = 30.0


def hidden_path_in(where: str, app: Path) -> bool:
    """WHERE is a path as macOS writes it in a crash report for a program under /tmp (where each run's root is),
    with the folders above the app copy as one `*` (`/tmp/*/NAME.app/Contents/MacOS/NAME`: the real report in
    tests/fixtures/launch-smoke), and what follows the `*` is a file of the app copy APP: the copy's own name,
    then a path inside it. The hidden folders can be those of another run's copy with the same name."""
    for head in ("/tmp/*/", "/private/tmp/*/"):
        if where.startswith(head):
            rest = where[len(head):].split("/")
            return len(rest) > 1 and rest[0] == app.name and ".." not in rest and app.joinpath(*rest[1:]).is_file()
    return False


def not_of_launch(path: Path, pid: int, app: Path, earlier: frozenset[int], started: float | None = None,
                  own: Path | None = None, *, ended: bool = False) -> str | None:
    """Why the crash report at PATH is not of the launch with PID of the app copy APP, or None when it is or can
    be. crash_reports matches by the executable's name and the file's time alone, and ReportCrash writes a report
    some seconds after its process died: so a report of an EARLIER launch of this run (its app crashed while it
    quit, or a helper of it did when its app went away), or of another copy of the app on this host, can land
    while this launch is watched. STARTED is the wall time by which every earlier launch of this run was stopped,
    and before which this launch had no process: a report of a process that died before it is never this
    launch's. That time is the only thing that tells an earlier launch's orphaned helper (its parent is pid 1,
    its path is in the same app copy) from this launch's. After it, a report counts when it names this launch or
    a child of it, or another process of this run's app copy that is not of an earlier launch. macOS hides the
    folders of a path under /tmp (hidden_path_in), so for such a process the full path never matches a real
    report: what is left of the path must be a file of this run's copy, and the report must say that its process
    was started after STARTED (the same name of another run's copy on this host is then the one thing that this
    cannot tell apart; a copy of another build has another name). One that names no
    process (a format this tool does not know, or a report read while macOS writes it) says nothing of whose it
    is: it counts only when this launch's app ENDED in the watched time, as evidence beside that end, and is no
    crash alone. OWN is a folder that only this launch writes
    (its part of the run's private root, with its HOME): a process whose program is there is of this launch too,
    as a detached daemon that the app put in its home is."""
    died = crash_report_time(path) if started is not None else None
    if died is not None and died[0] + died[1] < started:
        return (f"its process died at {datetime.fromtimestamp(died[0], timezone.utc):%H:%M:%S}Z, "
                f"{started - died[0]:.1f}s before this launch started")
    # Nor is one of a process that was started before it: every process of this launch starts after STARTED. This
    # does not depend on when macOS takes the time of death, and it also covers a process of an earlier launch
    # that the run did not find and stop.
    born = crash_report_launch_time(path) if started is not None else None
    if born is not None and born < started:
        return (f"its process was started at {datetime.fromtimestamp(born, timezone.utc):%H:%M:%S}Z, "
                f"{started - born:.1f}s before this launch started")
    who = crash_report_process(path)
    if who is None:
        return None if ended else f"{NO_PROCESS}, and this launch's app did not end"
    if pid in (who["pid"], who["parent"]):
        return None
    if who["pid"] in earlier or who["parent"] in earlier:
        return f"it is of pid {who['pid']}, this run's earlier launch"
    if who["path"] is None:
        return f"it is of pid {who['pid']}, not this launch (pid {pid}), and names no path"
    try:
        real = os.path.realpath(who["path"])
        if any(real.startswith(os.path.realpath(tree) + os.sep) for tree in (app, own) if tree is not None):
            return None
        hidden = hidden_path_in(who["path"], app)
    except (OSError, ValueError) as error:  # a name too long for a file, a NUL
        return f"it is of pid {who['pid']}, and its path cannot be read ({type(error).__name__})"
    if hidden:
        if born is not None:  # and not before STARTED: that report was refused above
            return None
        return (f"it is of pid {who['pid']} at {who['path']}: the folder of that path is hidden, and "
                + ("the report does not say when its process was started" if started is not None
                   else "no start time of this launch was given"))
    return (f"it is of pid {who['pid']} at {who['path']}, not this run's copy of the app"
            + ("" if own is None else " and not this launch's files"))


_TERMINAL_HOST_RE = re.compile(r"(?:^|\s)__terminal-host(?:\s|$)")
_DEFAULT_RUN_BOUNDED = run_bounded
_DEFAULT_SUBPROCESS_RUN = subprocess.run


def _read_proc_cmdline(proc_entry_path: str) -> str:
    try:
        with open(f"{proc_entry_path}/cmdline", "rb") as fh:
            raw = fh.read()
    except OSError:
        return ""
    if raw:
        return raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", errors="replace").strip()
    try:
        with open(f"{proc_entry_path}/comm", "rb") as fh:
            comm = fh.read().strip()
        if comm:
            return "[" + comm.decode("utf-8", errors="replace") + "]"
    except OSError:
        pass
    return ""


def _user_processes_proc() -> list[tuple[int, str]] | None:
    if (not sys.platform.startswith("linux")
            or run_bounded is not _DEFAULT_RUN_BOUNDED
            or subprocess.run is not _DEFAULT_SUBPROCESS_RUN):
        return None
    uid = os.getuid()
    me = os.getpid()
    found: list[tuple[int, str]] = []
    try:
        with os.scandir("/proc") as entries:
            for entry in entries:
                name = entry.name
                if not name.isdigit():
                    continue
                pid = int(name)
                if pid == me:
                    continue
                try:
                    if entry.stat(follow_symlinks=False).st_uid != uid:
                        continue
                except OSError:
                    continue
                args = _read_proc_cmdline(entry.path)
                found.append((pid, args))
    except OSError:
        return None
    return found


def user_processes() -> list[tuple[int, str]]:
    """(pid, command line) of this user's other processes."""
    proc_list = _user_processes_proc()
    if proc_list is not None:
        return proc_list
    try:
        out = run_bounded(["ps", "-ww", "-o", "pid=", "-o", "args=", "-U", str(os.getuid())],
                             capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    pairs = [line.strip().partition(" ") for line in out.splitlines()]
    return [(int(pid), args.strip()) for pid, _, args in pairs if pid.isdigit() and int(pid) != os.getpid()]


def pids_under(root: Path) -> list[int]:
    """This user's processes whose command line names the run's private root, never by name."""
    real = os.path.realpath(root)
    return [pid for pid, args in user_processes() if f"{root}/" in args or f"{real}/" in args]


# Where a cmux NEXT terminal host records itself under the run's HOME: <id>.json names its host_pid. A build from
# before NEXT's own folder (cmux-next/) kept its tag state under classic's cmux/tags/.
HOST_RECORDS = ("h/Library/Application Support/cmux-next/tags/*/tui/terminal-hosts-*/*.json",
                "h/Library/Application Support/cmux/tags/*/tui/terminal-hosts-*/*.json")


def _terminal_host_pids_proc(candidates: list[int], uid: int) -> list[int] | None:
    if (not sys.platform.startswith("linux")
            or run_bounded is not _DEFAULT_RUN_BOUNDED
            or subprocess.run is not _DEFAULT_SUBPROCESS_RUN
            or not os.path.isdir("/proc")):
        return None
    pids: list[int] = []
    for pid in candidates:
        pdir = f"/proc/{pid}"
        try:
            if os.stat(pdir).st_uid != uid:
                continue
        except OSError:
            continue
        args = _read_proc_cmdline(pdir)
        if _TERMINAL_HOST_RE.search(args):
            pids.append(pid)
    return pids


def terminal_host_pids(root: Path) -> list[int]:
    """The terminal hosts this run's app started, by the host_pid their records under ROOT name. A host's command
    line is `cmux-tui __terminal-host ...`, which never names the root, so pids_under misses it, and it outlives
    the app on purpose (cmux#36625: 17 of them ran for days on a CI Mac). A recorded pid counts only while it
    still runs as a __terminal-host of this user, so a reused pid is never stopped."""
    candidates: list[int] = []
    seen: set[int] = set()
    me = os.getpid()
    for record in sorted(r for pattern in HOST_RECORDS for r in root.glob(pattern)):
        try:
            pid = json.loads(record.read_text()).get("host_pid")
        except (OSError, ValueError, AttributeError):
            continue
        if not isinstance(pid, int) or pid <= 1 or pid == me or pid in seen:
            continue
        seen.add(pid)
        candidates.append(pid)
    if not candidates:
        return []
    uid = os.getuid()
    proc_hits = _terminal_host_pids_proc(candidates, uid)
    if proc_hits is not None:
        return proc_hits
    uid_str = str(uid)
    live: dict[int, tuple[str, str]] = {}
    try:
        # Only these pids: BSD ps adds selections together, so `-p PID -U UID` would list every process of the user.
        lines = run_bounded(["ps", "-ww", "-o", "pid=,uid=,args=", "-p", ",".join(str(p) for p in candidates)],
                            capture_output=True, text=True, timeout=30).stdout.splitlines()
    except (OSError, subprocess.SubprocessError):
        return []
    for line in lines:
        fields = line.split(None, 2)
        if len(fields) == 3 and fields[0].isdigit():
            live[int(fields[0])] = (fields[1], fields[2])
    return [pid for pid in candidates
            if (info := live.get(pid)) is not None and info[0] == uid_str and _TERMINAL_HOST_RE.search(info[1])]


def executable_path(pid: int) -> str | None:
    """The executable a process of this Mac runs (libproc's proc_pidpath), or None when it cannot be read."""
    try:
        import ctypes
        import ctypes.util
        libproc = ctypes.CDLL(ctypes.util.find_library("proc") or "/usr/lib/libproc.dylib", use_errno=True)
        buf = ctypes.create_string_buffer(4096)
        size = libproc.proc_pidpath(ctypes.c_int(pid), buf, ctypes.c_uint32(len(buf)))
    except (OSError, AttributeError):
        return None
    return buf.value.decode(errors="replace") if size > 0 else None


def holder_pids(root: Path) -> list[int]:
    """The terminal holders this run's app started: this user's `cmux-holder` processes whose executable sits under
    ROOT (the daemon copies it to <home>/Library/Application Support/cmux-tui/host-exe/<hash>/cmux-holder). A holder's
    command line is `cmux-holder --socket /tmp/cmux-hd-<uid>/... --owner ...`, which never names the root, so
    pids_under and terminal_host_pids miss it, and a NIGHTLY holder keeps its terminals for a week once its daemon is
    gone (cmux_holder::ABANDONED_GRACE). On a CI Mac, 2026-11-26, five holders left by earlier runs held 510 shells and
    every PTY of the Mac (kern.tty.ptmx_max 511), so the next launch's workspace.create failed "Device not configured
    (os error 6)" and launch-tti measured nothing. Matched by the executable's real path, so /tmp vs /private/tmp
    cannot hide one (cmux#59530)."""
    real = os.path.realpath(root) + os.sep
    pids = []
    for pid, args in user_processes():
        if os.path.basename(args.split(None, 1)[0] if args else "") != "cmux-holder":
            continue
        path = executable_path(pid)
        if path and os.path.realpath(path).startswith(real):
            pids.append(pid)
    return pids


def own_pids(root: Path) -> list[int]:
    """Everything this run started that may still run: processes naming its root, its terminal hosts (those of the
    seeded arm too, whose home is under ROOT/SEEDED) and its terminal holders (the seeded arm's are under ROOT too)."""
    return sorted(set(pids_under(root)) | set(terminal_host_pids(root)) | set(terminal_host_pids(root / SEEDED))
                  | set(holder_pids(root)))


LOCK_NOTE = "smoke.lock"  # under a run's root: the lock path the run held, so a later run reaps only its own kind


def reap_stale_roots(bundle_id: str, root: Path, lock_path: str) -> list[int]:
    """Stop what an earlier smoke of BUNDLE_ID left running under another cmux-fresh-* root beside ROOT. A smoke cut
    off before its cleanup (a SIGKILL, a job timeout) leaves its app's daemon and terminal hosts running, and the
    daemon keeps the channel's session socket in the account's temp dir, which every later launch of the bundle
    shares: the next fresh launch gets server.different_state and never renders Home (cmux#48697). Called only
    while this run holds LOCK_PATH, so no other root that held the same lock belongs to a live smoke; a root from
    before the note existed counts as holding the default lock. Stops by exact pid, logged; leaves the folders."""
    stopped = []
    default_lock = os.path.join("/tmp", lock_stem(bundle_id) + ".lock")
    for other in sorted(root.parent.glob("cmux-fresh-*")):
        if other == root or not other.is_dir():
            continue
        try:
            held = (other / LOCK_NOTE).read_text().strip()
        except OSError:
            held = default_lock
        if held != lock_path:
            continue
        same = False
        for plist in other.glob("app/*.app/Contents/Info.plist"):
            try:
                with open(plist, "rb") as handle:
                    same = plistlib.load(handle).get("CFBundleIdentifier") == bundle_id
            except (OSError, ValueError, plistlib.InvalidFileException):
                continue
            if same:
                break
        if not same:
            continue
        pids = own_pids(other)
        if pids:
            log(f"FRESH-HOME stale: stopping {len(pids)} processes an earlier smoke of {bundle_id} left under {other}: "
                f"{' '.join(map(str, pids))}")
            stop(pids)
            stopped += pids
    return stopped


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def stop_child(process: subprocess.Popen, grace: float = 5.0) -> None:
    """The app this run started: SIGTERM, reaped within GRACE, else SIGKILL."""
    if process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=grace)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=grace)


def stop(pids: list[int], grace: float = 5.0) -> None:
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.monotonic() + grace
    while time.monotonic() < deadline and any(alive(pid) for pid in pids):
        time.sleep(0.1)
    for pid in pids:
        if alive(pid):
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass


def system_log_errors(pid: int, since: float, limit: int = 40) -> list[str]:
    """The app's error and fault lines in the unified log (where AppKit reports an assertion), best effort."""
    if sys.platform != "darwin" or not os.path.exists("/usr/bin/log"):
        return []
    start = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since))
    try:
        out = run_bounded(["/usr/bin/log", "show", "--style", "compact", "--start", start, "--predicate",
                              f"processID == {int(pid)} AND (messageType == error OR messageType == fault)"],
                             capture_output=True, text=True, timeout=90).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    lines = [line[:400] for line in out.splitlines() if f"[{pid}:" in line and "com.apple.network" not in line]
    keyed = [line for line in lines if "Assertion failure" in line or "xception" in line]
    return (keyed or lines)[:limit]


# The capture gate the measure scripts share (scripts/measure/unattended_capture.py). A checkout without it is treated
# as unattended: the smoke's CI jobs check out only the scripts they name (a scheduled run uses main's workflow and
# its list), and none of them is watched; the shot is only a diagnostic, and a prompt left on a screen nobody answers
# costs more than its loss.
UNATTENDED_CAPTURE = Path(__file__).resolve().parents[1] / "measure" / "unattended_capture.py"


def screenshot_refusal(gate: Path = UNATTENDED_CAPTURE) -> str | None:
    """Why this run takes no screenshot, or None when it may. `screencapture` here runs as a child of the job (the
    runner's bash is its responsible process), so on a screen nobody watches macOS shows '"bash" is requesting to
    bypass the system private window picker' (Allow / Open System Settings only) and leaves it up for days: on
    2026-11-30 and 2026-12-01 the nightly launch smoke's shot left one on two shared Macs, and every later run there
    met it. A person's run (no CI or fleet env, or CMUX_CAPTURE_ATTENDED=1) shoots as before."""
    try:
        spec = importlib.util.spec_from_file_location("unattended_capture", gate)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    except (OSError, ImportError, AttributeError):
        return f"no capture gate at {gate} (a sparse checkout): not shot, as on any screen nobody watches"
    except Exception as error:  # a broken gate never fails a good launch, and never shoots
        return f"the capture gate at {gate} did not load ({type(error).__name__}): not shot"
    try:
        return module.capture_refusal()
    except Exception as error:
        return f"the capture gate failed ({type(error).__name__}): not shot"


def screenshot(out: Path, refusal: Callable[[], str | None] = screenshot_refusal) -> str | None:
    if shutil.which("screencapture") is None:
        return None
    refused = refusal()
    if refused:
        print(f"fresh-home smoke: no screenshot: {refused}", file=sys.stderr)
        return None
    path = out / "fresh-home.png"
    try:
        ok = run_bounded(["screencapture", "-x", str(path)], stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, timeout=20).returncode == 0
    except (OSError, subprocess.SubprocessError):
        ok = False
    return str(path) if ok and path.exists() else None


# The longest the watch waits between its looks at the app (its socket, the cookie sync, the app's exit).
WATCH_TICK = 0.25


def wait_for_marks(marks_fd: int | None, seconds: float) -> None:
    """Until the app writes a launch mark to MARKS_FD, at most SECONDS. Each step of the launch writes a mark (the
    first frame, Home's first page), so the watch looks for Home as a step ends instead of up to a tick later:
    a fixed 0.25 s sleep put up to 250 ms of the harness's own wait into each launch's time to Home. With no
    pipe (None: it reached its end, or Home is already in) it is a plain wait."""
    if marks_fd is None:
        time.sleep(seconds)  # sleep-ok: the caller's poll tick when there is no mark pipe to wait on
        return
    try:
        (_readable([marks_fd], seconds), [], [])
    except (OSError, ValueError):
        time.sleep(seconds)  # sleep-ok: the caller's poll tick when the pipe cannot be selected


def watch(process: subprocess.Popen, marks_fd: int, marks_path: Path, socket_path: Path,
          seconds: float, startup_timeout: float, seed: dict | None = None, scan_wait: float = 0.0,
          daemon_app: Path | None = None, env: dict[str, str] | None = None,
          session: FirstSession | None = None) -> dict:
    """Until SECONDS have passed with the launch ready (or STARTUP_TIMEOUT without it), or the app exits.

    Ready, "Home rendered" below: a caller's READY; else the first arm's SESSION (the first workspace and its
    composer, after which it opens Home and the watch waits for that, HOME_OPEN_SECONDS at most); else, with SEED,
    the first workspace alone; else (a warm launch, which shows what the last one left) Home or the first workspace.

    SEED (the seeded arm): the callers' READY does not apply, and once Home rendered the watch also goes on until
    the app's cookie sync saved its baseline of the seeded store, at most SCAN_WAIT seconds after launch.

    DAEMON_APP is the exact app copy to check once Home renders and the app is up, without a caller's READY.
    Popen.args[0] still names Python after self_responsible execs the app on macOS.

    `host` in what it returns: the count of CPUs and the host's load at the launch and when Home rendered, so that
    a reader can tell a slow launch on a loaded host from a slow app. It changes no verdict."""
    os.set_blocking(marks_fd, False)
    started = time.monotonic()
    host = {"cpus": os.cpu_count(), "load_at_launch": host_load(), "load_at_home": None}
    snap, rendered_at, status, scan, scanned_at = None, None, None, None, None
    ready = READY if seed is None else None
    if ready is not None:
        session = None
    opening = False  # the session asked for Home and its page is not up yet
    marks_ended = False
    with open(marks_path, "ab") as marks:
        while True:
            if not marks_ended:
                try:
                    chunk = os.read(marks_fd, 1 << 16)
                    if chunk:
                        marks.write(chunk)
                        marks.flush()
                    else:
                        marks_ended = True  # every writer closed it: a select on it would answer at once
                except BlockingIOError:
                    pass
                except OSError:
                    marks_ended = True
            elapsed = time.monotonic() - started
            status = process.poll()
            if status is not None:
                break
            if rendered_at is None:
                snap = snapshot(socket_path) or snap
                seen = read_marks(marks_path)
                if ready is not None:
                    shown = ready(snap) and RENDER_MARK in seen
                elif session is not None:
                    shown = session.ready(snap, seen)
                else:
                    shown = first_workspace_shown(snap, seen) or (seed is None and home_rendered(snap, seen))
                if shown:
                    rendered_at = elapsed
                    host["load_at_home"] = host_load()
                    if session is None:
                        log(f"ok: Home rendered in a visible window {elapsed:.1f}s after launch")
                    else:
                        log(f"ok: the first workspace's composer took a picture {elapsed:.1f}s after launch")
                        opening = True
            elif opening:
                if session.home_asked is None:
                    session.open_home(elapsed)
                snap = snapshot(socket_path) or snap
                if session.home_asked is not None and session.home_shown(snap, read_marks(marks_path)):
                    session.home_at, opening = elapsed, False
                    log(f"ok: Home opened from the first workspace, drawn {elapsed - rendered_at:.1f}s later")
                elif elapsed >= rendered_at + HOME_OPEN_SECONDS:
                    opening = False
            if seed is not None and scan is None:
                scan = cookie_sync_scanned(seed)
                if scan is not None:
                    scanned_at = elapsed
                    log(f"ok: the cookie sync read the seeded store ({scan['hosts']} sites) {elapsed:.1f}s after launch")
            if elapsed >= seconds and not opening and (rendered_at is not None or elapsed >= startup_timeout):
                # A seeded arm with Home up waits for the scan; without Home it ends as the first arm does.
                if seed is None or scan is not None or rendered_at is None or elapsed >= scan_wait:
                    break
            # Until Home: a new mark ends the wait at once. After it the marks are only kept.
            wait_for_marks(None if marks_ended or (rendered_at is not None and not opening) else marks_fd, WATCH_TICK)
    reads = computer_use = down = None
    if daemon_app is not None and status is None and rendered_at is not None and ready is None:
        reads = daemon_at_end(socket_path, daemon_app)
        if env is not None and reads[-1]["state"] == "connected" and reads[-1].get("of_launch", True):
            computer_use = computer_use_at_end(daemon_app, env)
        status = process.poll()
        down = daemon_down(reads, daemon_app)
    seen = {"snapshot": snap, "rendered_at": rendered_at, "exit": status, "daemon": reads,
            "daemon_down": down, "computer_use": computer_use,
            "seconds_up": round(time.monotonic() - started, 1), "host": host}
    if seed is not None:
        seen["cookie_sync"] = {**seed, "scanned_at": scanned_at, "scanned_hosts": (scan or {}).get("hosts")}
    return seen


def explain(pid: int, launched_wall: float, app_log: Path, crashes: list[Path], exceptions: list[Path],
            failures: list[str], report: dict) -> None:
    """A failed launch's evidence in the log: the app's errors in the system log, its exception and crash reports,
    the end of its output, then each failure."""
    errors = system_log_errors(pid, launched_wall)
    if errors:
        report["system_log_errors"] = errors
        log("--- the app's errors in the system log (an uncaught exception or assertion names itself here)\n"
            + "\n".join(errors))
    for path in exceptions:
        log(f"--- {path.name}\n{path.read_text(errors='replace')[:4000]}")
    for path in crashes:
        log(f"--- {path.name} (first 6000 bytes)\n{path.read_text(errors='replace')[:6000]}")
    tail = [line for line in app_log.read_text(errors="replace").splitlines() if not line.startswith("objc[")]
    log("--- app output (last 60 lines)\n" + "\n".join(tail[-60:]))
    for failure in failures:
        log(f"FAIL: {failure}")


def awaited_crash_reports(diagnostics: Path, executable: str, since: float, exited: bool,
                          skip: Callable[[Path], str | None] | None = None) -> list[Path]:
    """The app's crash reports since SINCE. ReportCrash writes the .ips a few seconds after the process died, so
    an app that EXITED is given that long. SKIP, when given, says why a report does not count (None: it does)."""
    def look() -> list[Path]:
        found = crash_reports(diagnostics, executable, since)
        return found if skip is None else [path for path in found if skip(path) is None]

    wait = float(os.environ.get("CMUX_FRESH_SMOKE_CRASH_REPORT_WAIT_SECONDS", 10))
    deadline = time.monotonic() + (wait if exited else 0)
    crashes = look()
    while not crashes and time.monotonic() < deadline:
        time.sleep(1)
        crashes = look()
    return crashes


def launch_crash_reports(diagnostics: Path, executable: str, since: float, exited: bool, pid: int, app: Path,
                         earlier: frozenset[int], started: float, own: Path) -> tuple[list[Path], dict[Path, str]]:
    """The crash reports of the launch with PID of the app copy APP, whose own files are under OWN
    (awaited_crash_reports), and the reports that the name and the file's time matched but that are not its, each
    with why (not_of_launch)."""
    try:
        return reports_of_launch(diagnostics, executable, since, exited, pid, app, earlier, started, own)
    except Exception as error:  # noqa: BLE001
        if not exited:
            raise
        # The app ENDED: that is the verdict, with no report. A cannot-run here would let a crashed build pass.
        log(f"warning: this launch's crash reports could not be read: {type(error).__name__}: {error}")
        return [], {}


def reports_of_launch(diagnostics: Path, executable: str, since: float, exited: bool, pid: int, app: Path,
                      earlier: frozenset[int], started: float, own: Path) -> tuple[list[Path], dict[Path, str]]:
    not_counted: dict[Path, str] = {}

    def skip(found: Path) -> str | None:
        why = not_of_launch(found, pid, app, earlier, started, own, ended=exited)
        if why is None:
            not_counted.pop(found, None)
        else:
            not_counted[found] = why
        return why

    crashes = awaited_crash_reports(diagnostics, executable, since, exited, skip)
    # A report that was read while macOS wrote it names its process a moment later: read again until each
    # report names one (or counts), for NO_PROCESS_REREAD_SECONDS at most (one of a format without a pid never does).
    deadline = time.monotonic() + NO_PROCESS_REREAD_SECONDS
    while (not crashes and time.monotonic() < deadline
           and any(why.startswith(NO_PROCESS) for why in not_counted.values())):
        time.sleep(0.5)
        crashes = awaited_crash_reports(diagnostics, executable, since, False, skip)
    return crashes, {found: not_counted[found] for found in sorted(not_counted) if found not in crashes}


def late_crash_reports(diagnostics: Path, executable: str, since: float, pid: int, app: Path, earlier: frozenset[int],
                       started: float, own: Path, asked: float, out: Path | None) -> list[str]:
    """EVIDENCE ONLY, for a launch that failed because its app ENDED and that had no crash report in the verdict's
    wait: the reports that name this launch (not_of_launch; one that names no process yet is read again), looked
    for once, then until EVIDENCE_REPORT_WAIT seconds after ASKED (the monotonic time at which the verdict's wait
    began), kept in OUT and shown. A caller runs this LAST, after the verdict is in the report and the failure is
    in the log (a watchdog can cut the run here), so the time the log read took is not added. What is found is in
    no field that a caller reads for a verdict."""
    deadline = asked + float(os.environ.get("CMUX_FRESH_SMOKE_CRASH_EVIDENCE_WAIT_SECONDS", EVIDENCE_REPORT_WAIT))
    while True:
        found = [path for path in crash_reports(diagnostics, executable, since)
                 if not_of_launch(path, pid, app, earlier, started, own) is None]
        if found or time.monotonic() >= deadline:
            break
        time.sleep(1)
    for path in found:
        if out is not None:
            shutil.copyfile(path, out / path.name)
        log(f"--- {path.name} (first 6000 bytes)\n{path.read_text(errors='replace')[:6000]}")
    return [str(path) for path in found]


def keep_not_counted(out: Path, others: list[Path]) -> None:
    """Reports that were found and not counted, kept under OUT/not-counted: not beside the counted ones, where a
    caller shows each report as this run's crash. The folder gets OUT's mode, so the account that made OUT (a CI
    runner, when the launch runs as the console user) can remove it."""
    for found in others:
        folder = out / NOT_COUNTED
        if not folder.is_dir():
            folder.mkdir()
            folder.chmod(out.stat().st_mode & 0o777)
        shutil.copyfile(found, folder / found.name)


def launch_seeded(args: argparse.Namespace, root: Path, launch: dict, arm: dict, seen: dict,
                  failed: Callable[[], None]) -> None:
    """Launches the app copy once more, from the home seed_cookie_sync_home makes under ROOT/SEEDED, and puts
    the arm's verdict in ARM (what report.json's `arms` keeps) and what the watch saw in SEEN. FAILED is called
    when the arm's verdict is a failure, before its evidence is waited for."""
    app, bundle_id, executable = launch["app"], launch["bundle_id"], launch["executable"]
    sub = root / SEEDED
    sub.mkdir()
    socket_path, marks_path = sub / "s.sock", sub / "marks"
    with DefaultsAside(bundle_id, sub):
        marks_read, marks_write = os.pipe()
        try:
            try:
                env = fresh_env(sub, socket_path, marks_write)
                seed = seed_cookie_sync_home(Path(env["HOME"]), bundle_id)
                log(f"==> seeded-home launch of {bundle_id}: cookie sync on, {seed['rows']} made-up cookies of "
                    f"{seed['hosts']} sites, HOME={env['HOME']}, {args.seeded_seconds:.0f}s")
                arm["live_copies"] = live_copies(bundle_id)
                launched_wall = time.time() - 1
                with open(sub / "app.log", "wb") as app_log:
                    process = subprocess.Popen(self_responsible([str(app / "Contents" / "MacOS" / executable),
                                                                 "-ApplePersistenceIgnoreState", "YES"]),
                                               env=env, cwd=env["HOME"], stdin=subprocess.DEVNULL, stdout=app_log,
                                               stderr=subprocess.STDOUT, pass_fds=(marks_write,),
                                               start_new_session=True)
            finally:
                os.close(marks_write)
            arm["pid"] = process.pid
            try:
                startup = min(max(args.seeded_seconds, args.startup_timeout), SEEDED_STARTUP_LIMIT)
                scan_wait = float(os.environ.get("CMUX_FRESH_SMOKE_SEEDED_SCAN_WAIT_SECONDS", SEEDED_SCAN_WAIT))
                seen.update(watch(process, marks_read, marks_path, socket_path, args.seeded_seconds, startup,
                                  seed=seed, scan_wait=max(args.seeded_seconds, scan_wait),
                                  daemon_app=app if args.daemon else None, env=env))
            finally:
                stop_child(process)
                stop(own_pids(root))
        finally:
            os.close(marks_read)
    seen["marks"] = read_marks(marks_path)
    seen["home_tab"] = home_tab(seen["snapshot"])
    status, elapsed = seen["exit"], seen["seconds_up"]

    # Only this launch's crash reports count here: the first arm's processes were stopped a moment ago, and a
    # report of one (a crash while it quit) would otherwise make this arm a crash of a healthy app. The first arm
    # gave the defaults lock back, so another run of a copy with this name can have launched since: this launch
    # had no process before LAUNCHED_WALL either.
    asked, began = time.monotonic(), max(launch["earlier_stopped"], launched_wall)
    crashes, not_counted = launch_crash_reports(launch["diagnostics"], executable, launched_wall, status is not None,
                                                process.pid, app, launch["earlier"], began, sub)
    others = list(not_counted)
    for found in others:
        log(f"note: crash report {found.name} is not counted for the seeded launch: {not_counted[found]}")
    exceptions = sorted((sub / "h").rglob("run.exception"))
    stopped_by_live_copy(bundle_id, status, elapsed, crashes, exceptions, arm.get("live_copies") or [])
    seen["crash_reports"] = [str(path) for path in crashes]
    seen["run_exceptions"] = [str(path) for path in exceptions]
    arm["crash_reports_not_counted"] = [str(path) for path in others]
    failures = []
    if status is not None:
        how = f"signal {-status}" if status < 0 else f"status {status}"
        failures.append(f"the app exited ({how}) {elapsed:.1f}s after launch")
    if crashes:
        failures.append(f"crash report: {', '.join(found.name for found in crashes)}")
    if exceptions:
        failures.append("the app recorded an uncaught exception (run.exception)")
    if seen["rendered_at"] is None and status is None:
        failures.append(f"the first workspace did not show within {elapsed:.0f}s "
                        f"(visible windows {visible_windows(seen['snapshot'])}, "
                        f"its chat tab {'selected' if first_workspace_chat(seen['snapshot']) else 'not selected'}, "
                        f"{RENDER_MARK} {'seen' if RENDER_MARK in seen['marks'] else 'missing'}, "
                        f"{CHAT_MARK} {'seen' if CHAT_MARK in seen['marks'] else 'missing'})")
    if seen["daemon_down"]:
        failures.append(seen["daemon_down"])
    if problem := computer_use_failure(seen["computer_use"]):
        failures.append(problem)
    arm.update({key: seen[key] for key in ("exit", "seconds_up", "rendered_at", "crash_reports", "run_exceptions",
                                           "cookie_sync", "daemon", "daemon_down", "computer_use", "host", "marks")})
    arm["crash_reports_late"] = seen["crash_reports_late"] = []
    if failures:
        seen["failures"] = [f"seeded home: {failure}" for failure in failures]
        arm.update(verdict="fail", failures=seen["failures"])
        failed()
    elif seen["cookie_sync"]["scanned_at"] is None:
        arm.update(verdict=NOT_RUN, reason=f"the app stayed up {elapsed:.0f}s with Home rendered, but its cookie sync "
                   "did not read the seeded store (a build with no cookie sync, one whose import store this tool "
                   "does not make, or one that imports cookies at its first scan: the seed's browser cannot be "
                   "imported)")
    elif not seen["cookie_sync"]["scanned_hosts"]:
        # A baseline of no site: the sync opened the store and kept none of its rows, so this was not a launch
        # with "a cookie store with rows".
        arm.update(verdict=NOT_RUN, reason=f"the app stayed up {elapsed:.0f}s with Home rendered, but its cookie sync "
                   "did not read the seeded store's rows (it saved a baseline of no site: the seed's format moved on)")
    else:
        arm["verdict"] = "pass"
    # The verdict stands before the evidence is kept: a copy or a log read that fails must not undo a crash.
    try:
        if launch["out"] is not None:
            for found in [*crashes, *exceptions]:
                shutil.copyfile(found, launch["out"] / found.name)
            keep_not_counted(launch["out"], others)
        if failures:
            explain(process.pid, launched_wall, sub / "app.log", crashes, exceptions, seen["failures"], seen)
        if status is not None and not crashes:
            arm["crash_reports_late"] = seen["crash_reports_late"] = late_crash_reports(
                launch["diagnostics"], executable, launched_wall, process.pid, app, launch["earlier"], began, sub,
                asked, launch["out"])
    except Exception as error:  # noqa: BLE001 - evidence only
        log(f"warning: the seeded launch's evidence is not complete: {type(error).__name__}: {error}")
        for failure in seen.get("failures", []):
            log(f"FAIL: {failure}")


def run_seeded(args: argparse.Namespace, root: Path, report: dict, launch: dict, status: int) -> int:
    """The second arm, after the first ended with STATUS. Returns the run's exit code: 1 when the app crashed,
    exited or never rendered Home from the seeded home (the report then describes that launch, `arm` says so, and
    the first arm's stays in `arms`); otherwise STATUS, whatever this arm could or could not do."""
    arm: dict = {"verdict": NOT_RUN}
    first = {key: report[key] for key in ("verdict", "exit", "seconds_up", "rendered_at", "failures", "computer_use", "host")
             if key in report}
    report["arm"], report["arms"] = EMPTY, {EMPTY: first, SEEDED: arm}
    if status != PASS:
        arm["reason"] = "the first arm did not pass"
        log(f"==> seeded-home arm NOT RUN: {arm['reason']}")
        return status
    started, seen = time.monotonic(), {}
    # The first arm stopped its app and every process of its run before it returned, so none of them died later
    # than now, and the seeded launch has no process yet.
    launch["earlier"], launch["earlier_stopped"] = frozenset({report["pid"]}), time.time()

    def failed() -> None:
        """The report describes the seeded launch: at its verdict, so that a run cut in the evidence has it."""
        for key in ("exit", "seconds_up", "rendered_at", "snapshot", "marks", "home_tab", "crash_reports",
                    "crash_reports_late", "run_exceptions", "failures", "system_log_errors", "cookie_sync",
                    "daemon", "daemon_down", "computer_use", "host"):
            report.pop(key, None)
            if key in seen:
                report[key] = seen[key]
        report.update(pid=arm["pid"], verdict="fail", arm=SEEDED,
                      crash_reports_not_counted=arm.get("crash_reports_not_counted", []))

    try:
        launch_seeded(args, root, launch, arm, seen, failed)
    except Exception as error:  # noqa: BLE001 - whatever stops this arm short of a verdict never fails the run
        if arm["verdict"] != "fail":  # a failure that the arm found stands, whatever its evidence then did
            arm.update(verdict="cannot-run", reason=f"{type(error).__name__}: {error}"[:500])
    arm["wall_seconds"] = round(time.monotonic() - started, 1)
    if arm["verdict"] == "pass":
        log(f"==> seeded-home arm OK: up {arm['seconds_up']:.0f}s, Home at {arm['rendered_at']:.1f}s, the cookie sync "
            f"read the store at {arm['cookie_sync']['scanned_at']:.1f}s, no crash ({arm['wall_seconds']:.0f}s in all)")
        return status
    if arm["verdict"] != "fail":
        log(f"==> seeded-home arm {'NOT RUN' if arm['verdict'] == NOT_RUN else 'CANNOT RUN'}: {arm['reason']}; "
            "the first arm's verdict stands")
        return status
    failed()  # again: with what the evidence added
    return FAIL


CEF_CRASH_LOOP_RESTARTS = 5
CEF_CRASH_LOG_TAIL = 256 * 1024
CEF_CRASH_LOG_ANCHOR = 256


def cef_log_path(home: Path, bundle_id: str) -> Path:
    return home / "Library" / "Application Support" / bundle_id / "Chromium" / "cef.log"


def cef_log_boundary(home: Path, bundle_id: str) -> tuple[int, int, int, bytes] | None:
    """Snapshot the existing log before spawn, including an anchor to detect truncation and regrowth."""
    try:
        with cef_log_path(home, bundle_id).open("rb") as stream:
            previous = os.fstat(stream.fileno())
            stream.seek(max(0, previous.st_size - CEF_CRASH_LOG_ANCHOR))
            anchor = stream.read(min(previous.st_size, CEF_CRASH_LOG_ANCHOR))
            return previous.st_dev, previous.st_ino, previous.st_size, anchor
    except OSError:
        return None


def cef_network_service_restarts(home: Path, bundle_id: str, launched_ns: int,
                                 boundary: tuple[int, int, int, bytes] | None) -> int | None:
    """Count only this launch's bounded log tail, without emitting log contents.

    A reused log contributes only bytes appended after the boundary. A replaced
    or truncated log starts at zero. No new log is no observation.
    """
    try:
        with cef_log_path(home, bundle_id).open("rb") as stream:
            current = os.fstat(stream.fileno())
            start = 0
            if boundary is not None:
                dev, ino, size, anchor = boundary
                if (current.st_dev, current.st_ino) == (dev, ino) and current.st_size >= size:
                    stream.seek(size - len(anchor))
                    if stream.read(len(anchor)) == anchor:
                        start = size
            if start == 0 and current.st_mtime_ns < launched_ns:
                return None
            if current.st_size <= start:
                return None
            offset = max(start, current.st_size - CEF_CRASH_LOG_TAIL)
            # Do not count a partial line at the old boundary or bounded tail.
            if offset:
                stream.seek(offset - 1)
                partial = stream.read(1) != b"\n"
            else:
                partial = False
                stream.seek(0)
            tail = stream.read(min(current.st_size - offset, CEF_CRASH_LOG_TAIL))
    except OSError:
        return None
    if partial:
        tail = tail.partition(b"\n")[2]
    return sum(
        b"network_service_instance_impl.cc" in line
        and b"] Network service crashed or was terminated, restarting service." in line
        for line in tail.splitlines()
    )


def cef_crash_loop_failure(restarts: int | None) -> str | None:
    if restarts is not None and restarts >= CEF_CRASH_LOOP_RESTARTS:
        return f"embedded Chromium network service restarted repeatedly ({restarts} in cef.log tail)"
    return None


def warm_launches(args: argparse.Namespace, root: Path, app: Path, executable: str) -> list[dict]:
    """--warm N: once the first launch filled the home (and stopped), launches the same app copy N times more from
    that same HOME and TMPDIR, inside the same set-aside defaults: the next launches of a person's app, whose
    caches (Home's among them) are there from the first frame. Each runs WARM-SECONDS and is stopped as the first
    was; its marks, its time to Home and its exit go in report.json's `warm`. A warm launch that exits or never
    renders Home ends the series (and fails the run)."""
    runs: list[dict] = []
    bundle_id, _ = bundle_info(app)
    for i in range(1, args.warm + 1):
        socket_path, marks_path = root / f"w{i}.sock", root / f"marks-warm{i}"
        marks_read, marks_write = os.pipe()
        try:
            try:
                env = fresh_env(root, socket_path, marks_write, launch_shell=True)
                log(f"==> warm launch {i} of {args.warm}: the same HOME={env['HOME']}, {args.warm_seconds:.0f}s")
                boundary = cef_log_boundary(Path(env["HOME"]), bundle_id)
                launched_ns = time.time_ns()
                with open(root / f"app-warm{i}.log", "wb") as app_log:
                    process = subprocess.Popen(self_responsible([str(app / "Contents" / "MacOS" / executable),
                                                                 "-ApplePersistenceIgnoreState", "YES"]),
                                               env=env, cwd=env["HOME"], stdin=subprocess.DEVNULL, stdout=app_log,
                                               stderr=subprocess.STDOUT, pass_fds=(marks_write,),
                                               start_new_session=True)
            finally:
                os.close(marks_write)
            try:
                seen = watch(process, marks_read, marks_path, socket_path, args.warm_seconds,
                             max(args.warm_seconds, args.startup_timeout))
            finally:
                stop_child(process)
                stop(own_pids(root))
        finally:
            os.close(marks_read)
        restarts = cef_network_service_restarts(Path(env["HOME"]), bundle_id, launched_ns, boundary)
        runs.append({"pid": process.pid, "exit": seen["exit"], "seconds_up": seen["seconds_up"],
                     "cef_network_service_restarts": restarts,
                     "rendered_at": seen["rendered_at"], "host": seen["host"], "marks": read_marks(marks_path),
                     "home_tab": home_tab(seen["snapshot"])})
        if seen["exit"] is not None or seen["rendered_at"] is None or cef_crash_loop_failure(restarts):
            break
        log(f"ok: warm launch {i}: Home at {seen['rendered_at']:.1f}s")
    return runs


def tmpdir_left(root: Path) -> list[str]:
    """What the app's own TMPDIR (ROOT/t) holds once every launch of the run has stopped: files the app made there
    and did not remove, which a person's per-user TMPDIR keeps. Logged and kept in report.json's `tmpdir_left`
    (the first 50 names); the run's root, and so this folder, is removed afterwards either way."""
    try:
        names = sorted(path.name for path in (root / "t").iterdir())
    except OSError:
        return []
    if names:
        log(f"FRESH-HOME app-tmp: the app left {len(names)} entries in its TMPDIR: {' '.join(names[:50])}")
    return names[:50]


def run(args: argparse.Namespace, root: Path, report: dict, launch: dict | None = None) -> int:
    """The first arm. LAUNCH, when given, receives what a second arm needs to launch the same app copy."""
    present = signing_keychains_present()
    if present:
        raise CannotRun(f"a CI signing keychain is still present ({' '.join(present)}); bundle code never runs beside it")
    problem = gui_session_problem()
    if problem:
        raise CannotRun(problem)
    source = Path(args.dmg or args.app)
    if not source.exists():
        raise CannotRun(f"{source} does not exist")
    app = copy_app_from_dmg(source, root) if args.dmg else copy_app(source, root)
    if not (app / "Contents" / "Info.plist").is_file():
        raise CannotRun(f"no app bundle at {app}")
    bundle_id, executable = bundle_info(app)
    report.update(bundle_id=bundle_id, executable=executable)
    out = Path(args.out) if args.out else None
    socket_path, marks_path = root / "s.sock", root / "marks"
    diagnostics = Path(os.environ.get("CMUX_FRESH_SMOKE_DIAGNOSTIC_DIR")
                       or os.path.expanduser("~/Library/Logs/DiagnosticReports"))
    if launch is not None:
        launch.update(app=app, bundle_id=bundle_id, executable=executable, diagnostics=diagnostics, out=out)
    with DefaultsAside(bundle_id, root) as aside:
        if aside.lock is not None:
            (root / LOCK_NOTE).write_text(aside.lock_path)
            report["stale_pids_stopped"] = reap_stale_roots(bundle_id, root, aside.lock_path)
        marks_read, marks_write = os.pipe()
        env = fresh_env(root, socket_path, marks_write)
        if PREPARE_HOME is not None:
            PREPARE_HOME(env)
        log(f"==> fresh-home launch of {bundle_id} ({app}), HOME={env['HOME']}, {args.seconds:.0f}s")
        report["live_copies"] = live_copies(bundle_id)
        boundary = cef_log_boundary(Path(env["HOME"]), bundle_id)
        launched_ns = time.time_ns()
        launched_wall = time.time() - 1
        with open(root / "app.log", "wb") as app_log:
            process = subprocess.Popen(self_responsible([str(app / "Contents" / "MacOS" / executable),
                                                         "-ApplePersistenceIgnoreState", "YES", *LAUNCH_ARGS]),
                                       env=env, cwd=env["HOME"], stdin=subprocess.DEVNULL, stdout=app_log,
                                       stderr=subprocess.STDOUT, pass_fds=(marks_write,), start_new_session=True)
        report["pid"] = process.pid
        os.close(marks_write)
        session = FirstSession(socket_path) if READY is None else None
        try:
            seen = watch(process, marks_read, marks_path, socket_path, args.seconds,
                         max(args.seconds, args.startup_timeout), daemon_app=app if args.daemon else None, env=env,
                         session=session)
        finally:
            os.close(marks_read)
        report.update(seen)
        report["marks"] = read_marks(marks_path)
        app_launch = app_launch_reading(
            Path(env["HOME"]), bundle_id, seen["rendered_at"],
            wait=float(os.environ.get("CMUX_FRESH_SMOKE_LAUNCH_TIMES_WAIT", "1.0")))
        if app_launch is not None:
            report["app_launch"] = app_launch
            report["harness_launch_ms"] = app_launch["harness_ms"]
        report["home_tab"] = home_tab(seen["snapshot"])
        if session is not None:
            report["first_session"] = {"chat_tab": session.chat, "composer": session.composer,
                                       "home_at": session.home_at, "problem": session.problem}
        if out is not None and seen["exit"] is None:
            report["screenshot"] = screenshot(out)
        journey_failures = []
        if AFTER_RENDER is not None and seen["exit"] is None and seen["rendered_at"] is not None:
            journey_failures = list(AFTER_RENDER(process, socket_path, env, app, out, report) or [])
        # The pre-publication smoke owns a fresh home and checks whose daemon connected. A socket
        # from another launch tells us nothing about this DMG. Keep this observation out of the verdict.
        reads = seen.get("daemon")
        if (args.daemon and SEEDED in args.arms and seen["exit"] is None and not seen["daemon_down"]
                and reads and reads[-1]["state"] == "connected" and reads[-1].get("of_launch", True)):
            report["empty_home_sync"], baseline = new_tab_sync(socket_path, time.monotonic() + 1)
            log(f"New Tab sync: {report['empty_home_sync']}")
            if report["empty_home_sync"] == "ready" and not args.warm and AFTER_RENDER is None and PREPARE_HOME is None:
                started = time.monotonic()
                report["empty_home_new_tab"] = new_tab_action(app, socket_path, env, baseline)
                log(f"New Tab action: {report['empty_home_new_tab']} ({time.monotonic() - started:.3f}s, report only)")
        stop_child(process)
        stop(own_pids(root))
        report["cef_network_service_restarts"] = cef_network_service_restarts(Path(env["HOME"]), bundle_id, launched_ns, boundary)
        if problem := cef_crash_loop_failure(report["cef_network_service_restarts"]):
            journey_failures.append(problem)
        if args.warm and seen["exit"] is None and seen["rendered_at"] is not None and not journey_failures:
            report["warm"] = warm_launches(args, root, app, executable)
        report["tmpdir_left"] = tmpdir_left(root)
    # Only this launch's crash reports count. The name and the file's time also match a crash of ANOTHER launch
    # on this host in the same seconds: every fleet build's executable has one name, so another tagged build that
    # crashed there made a healthy launch a crash. The report says whose it is (not_of_launch).
    # ROOT: while this arm runs, all that is under the run's private root is this launch's.
    asked = time.monotonic()
    crashes, not_counted = launch_crash_reports(diagnostics, executable, launched_wall, seen["exit"] is not None,
                                                process.pid, app, frozenset(), launched_wall, root)
    for found, why in not_counted.items():
        log(f"note: crash report {found.name} is not counted for this launch: {why}")
    exceptions = sorted((root / "h").rglob("run.exception"))
    report["crash_reports"] = [str(path) for path in crashes]
    report["crash_reports_not_counted"] = [str(path) for path in not_counted]
    report["run_exceptions"] = [str(path) for path in exceptions]
    if out is not None:
        for path in [*crashes, *exceptions]:
            shutil.copyfile(path, out / path.name)
        try:
            keep_not_counted(out, list(not_counted))
        except OSError as error:  # evidence only: never the verdict
            log(f"warning: a crash report that was not counted could not be kept: {error}")
    failures = list(journey_failures)
    status, elapsed = seen["exit"], seen["seconds_up"]
    stopped_by_live_copy(bundle_id, status, elapsed, crashes, exceptions, report.get("live_copies") or [])
    if status is not None:
        how = f"signal {-status}" if status < 0 else f"status {status}"
        failures.append(f"the app exited ({how}) {elapsed:.1f}s after launch")
    if crashes:
        failures.append(f"crash report: {', '.join(path.name for path in crashes)}")
    if exceptions:
        failures.append("the app recorded an uncaught exception (run.exception)")
    if seen["rendered_at"] is None and status is None:
        windows = f"visible windows {visible_windows(seen['snapshot'])}"
        frame = f"{RENDER_MARK} {'seen' if RENDER_MARK in report['marks'] else 'missing'}"
        if session is None:
            failures.append(f"the caller's ready state did not come within {elapsed:.0f}s ({windows}, {frame})")
        else:
            failures.append(
                f"the first workspace was not ready to type in within {elapsed:.0f}s ({windows}, "
                f"its chat tab {'selected' if first_workspace_chat(seen['snapshot']) else 'not selected'}, "
                f"Home tab {'selected' if report['home_tab'] else 'not selected'}, {frame}, "
                f"{CHAT_MARK} {'seen' if CHAT_MARK in report['marks'] else 'missing'}"
                f"{', ' + session.problem if session.problem else ''})")
    elif session is not None and session.home_at is None and status is None:
        failures.append(f"Home did not open from the first workspace within {HOME_OPEN_SECONDS:.0f}s "
                        f"(Home tab {'selected' if report['home_tab'] else 'not selected'}, "
                        f"{HOME_MARK} {'seen' if HOME_MARK in report['marks'] else 'missing'}"
                        f"{', ' + session.problem if session.problem else ''})")
    if seen["daemon_down"]:
        failures.append(seen["daemon_down"])
    if problem := computer_use_failure(seen["computer_use"]):
        failures.append(problem)
    for i, warm in enumerate(report.get("warm") or [], 1):
        if problem := cef_crash_loop_failure(warm.get("cef_network_service_restarts")):
            failures.append(f"warm launch {i}: {problem}")
        if warm["exit"] is not None:
            failures.append(f"warm launch {i}: the app exited (status {warm['exit']}) {warm['seconds_up']:.1f}s after launch")
        elif warm["rendered_at"] is None:
            failures.append(f"warm launch {i}: Home did not render within {warm['seconds_up']:.0f}s")
    if not failures:
        report["verdict"] = "pass"
        log(f"==> fresh-home launch smoke OK: up {elapsed:.0f}s, ready at {seen['rendered_at']:.1f}s, no crash")
        return PASS
    # The verdict stands before the evidence is kept: a run that is cut in the log read or the wait below keeps it.
    report.update(verdict="fail", failures=failures, crash_reports_late=[])
    try:
        explain(report["pid"], launched_wall, root / "app.log", crashes, exceptions, failures, report)
        if status is not None and not crashes:
            report["crash_reports_late"] = late_crash_reports(diagnostics, executable, launched_wall, process.pid, app,
                                                              frozenset(), launched_wall, root, asked, out)
    except Exception as error:  # noqa: BLE001 - evidence only: never the verdict
        log(f"warning: this launch's evidence is not complete: {type(error).__name__}: {error}")
        for failure in failures:
            log(f"FAIL: {failure}")
    return FAIL


def arms_asked(value: str) -> tuple[str, ...]:
    names = tuple(name.strip() for name in value.split(",") if name.strip())
    if not names or names[0] != EMPTY or len(set(names)) != len(names) or any(name not in ARMS for name in names):
        raise argparse.ArgumentTypeError(f"--arms is {EMPTY} or {EMPTY},{SEEDED}")
    return names


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--app")
    source.add_argument("--dmg")
    parser.add_argument("--seconds", type=float, default=30.0, help="how long the app must stay up")
    parser.add_argument("--startup-timeout", type=float, default=90.0, help="how long Home may take to render")
    parser.add_argument("--out")
    parser.add_argument("--arms", type=arms_asked, default=(EMPTY,),
                        help=f"{EMPTY} (the default), or {EMPTY},{SEEDED}: then also a launch from a home whose "
                             "imported cookies are kept in sync")
    parser.add_argument("--seeded-seconds", type=float, default=10.0,
                        help="how long the app must stay up in the seeded arm")
    parser.add_argument("--daemon", action="store_true",
                        help="also fail a launch whose daemon is not connected when the watch ends")
    parser.add_argument("--warm", type=int, default=0, choices=range(0, 11), metavar="N",
                        help="after the first launch, launch the app N more times from the same HOME (warm launches)")
    parser.add_argument("--warm-seconds", type=float, default=15.0, help="how long each warm launch stays up")
    args = parser.parse_args(argv)
    # Evidence stays readable by the runner account when this runs as the console user (a sudo hop).
    os.umask(0o022)
    if args.out:
        os.makedirs(args.out, exist_ok=True)
    # A short root: the socket path must fit sun_path (104 bytes).
    root_parent = os.environ.get("CMUX_FRESH_SMOKE_ROOT_DIR") or "/tmp"
    root = Path(tempfile.mkdtemp(prefix="cmux-fresh-", dir=root_parent))
    report: dict = {"root": str(root)}

    def interrupted(signum, _frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    status = CANNOT_RUN
    launch: dict = {}
    try:
        try:
            status = run(args, root, report, launch)
        except (CannotRun, OSError, subprocess.SubprocessError) as error:
            log(f"CANNOT RUN: {error}")
            report.update(verdict="cannot-run", failures=[str(error)])
            status = CANNOT_RUN
        if SEEDED in args.arms:
            status = run_seeded(args, root, report, launch, status)
    finally:
        seeded_pid = ((report.get("arms") or {}).get(SEEDED) or {}).get("pid")
        for pid in (report.get("pid"), seeded_pid):
            if pid:
                stop([pid])
        stop(own_pids(root))
        if args.out:
            # app.log is the launch the report describes; the other arm's is beside it under its arm's name.
            logs = {EMPTY: root / "app.log", SEEDED: root / SEEDED / "app.log"}
            told = report.get("arm", EMPTY)
            for name, app_log in logs.items():
                if app_log.exists():
                    shutil.copyfile(app_log, Path(args.out) / ("app.log" if name == told else f"app-{name}.log"))
            with open(Path(args.out) / "report.json", "w", encoding="utf-8") as handle:
                json.dump(report, handle, indent=2, sort_keys=True)
        left = own_pids(root)
        if left:
            log(f"warning: processes still under {root}: {left}")
        forget_apps(root)
        shutil.rmtree(root, ignore_errors=True)
    return status


if __name__ == "__main__":
    sys.exit(main())
