#!/usr/bin/env python3
"""Where a published NEXT nightly's fresh-home launch spends its time (goal next-launch-instant, CMUX-571).

    nightly-fresh-launch.py --dmg DMG --out DIR [--rounds N] [--seconds S] [--arms relaunch]

The nightly dogfood's launch number (app_launch_ms) is a first install's launch: a fresh copy of the app out of the
DMG, an empty HOME (scripts/ci/fresh_home_launch_smoke.py). It mixes two kinds of first-time cost: the first exec
of a binary no process has run yet (the kernel's and dyld's first look at a new file, the signature checks), and the
app's own first-run work in an empty home. Each round here launches three times, with the smoke's own environment,
defaults set aside as it does, and its watch (Home rendered in a visible window):

  fresh-copy   a new copy of the app (ditto out of the DMG), a new HOME: the nightly dogfood's launch
  same-copy    the same copy again, another new HOME: the first-exec cost of the copy is gone, the home's is not
  warm         the same copy and the same-copy arm's HOME again: a person's next launch
  relaunch     a three-window persisted session (120 workspaces by default), quit with Keep Sessions, then relaunch

and prints, per launch, every launch mark the app streamed (ms since its process start) and the phases:
  pre_main   process start to main_start (exec, dyld, static initializers)
  to_frame   main_start to first_window_frame_committed
  to_page    first_window_frame_committed to home.first_page (Home's first page in)
  harness    the smoke's time to Home rendered (it reads snapshot.get as each launch mark arrives, at most
             0.25 s apart)
It also records the copy's facts once: its size, its main executable's size and load commands, its extended
attributes (quarantine, provenance) and its signature (codesign -dv).

Lines: NFL-FACT <json>, NFL-LAUNCH <round> <arm> <json>, NFL-MEDIAN <arm> <json>. report.json keeps it all.
Exit 0: every launch rendered Home. 1: one did not. 3: could not run.
"""
from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import datetime
import importlib.util
import json
import mmap
import select
import os
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SMOKE_PATH = HERE.parent / "ci" / "fresh_home_launch_smoke.py"
SEED_PATH = HERE / "launch-ready-seed.py"
ARMS = ("fresh-copy", "same-copy", "warm")
# --arms=extra: where a new copy's first-exec cost lives and whether a pre-warm of the copy keeps (each its own copy):
#   prewarm-main    the copy runs once until main_start (exec and dyld only, then killed), then the fresh-home launch
#   prewarm-moved   as prewarm-main, but in a staging folder, then renamed into another folder before the launch
#                   (Sparkle's installer moves its staged copy into place: a rename on one volume)
#   prewarm-home    the copy runs once to Home in a staging folder (every helper and the daemon), renamed, launched
#   spctl           `spctl --assess --type execute` on the copy (the system's own assessment), then the launch
#   gktool          `gktool scan` on the copy (what Sparkle 2 runs on a staged update when its Autoupdate has the
#                   update's team), then the launch
#   gktool-moved    as gktool, in a staging folder, then renamed into place (Sparkle's install of a scanned update)
#   prewarm-bins-moved  as prewarm-moved, and the bundled `cmux` and `cmux-tui` (Contents/Resources/bin) run once
#                   with --version: the launch's other first execs (the CLI's cloud env read, the daemon)
#   prewarm-helpers-moved  as prewarm-bins-moved, and each Chromium helper app's executable run once with --version
#   prewarm-chromium-moved as prewarm-helpers-moved, and the copy's executable once with --cmux-prewarm-chromium (Chromium
#                   starts for real in a throwaway profile, one hidden about:blank page, then shuts down; the update
#                   path's pre-warm, StagedUpdatePrewarm.chromiumArgument)
#   prewarm-pages-moved  as prewarm-helpers-moved, and every page of every file in Contents/Frameworks read once
#                   through a read-only mapping (touch_pages): is what is left after a helper's --version the
#                   framework's pages, which a helper with no --type never touches
EXTRA_ARMS = ("prewarm-main", "prewarm-moved", "prewarm-bins-moved", "prewarm-home", "spctl", "gktool", "gktool-moved")
# --arms=prewarm: the pre-warms only (the update path's pre-warm and what it could add), beside the base arms.
PREWARM_ARMS = ("prewarm-bins-moved", "prewarm-helpers-moved", "prewarm-pages-moved", "prewarm-chromium-moved", "prewarm-home", "gktool-moved")
# --arms=adhoc: whether an ad-hoc signed new copy (a tagged build's, dmg=build) pays the first-exec cost a Developer ID
# signed one does, so a dmg=build A/B's fresh-copy result transfers to the published DMG:
#   adhoc-copy      a new copy of the same DMG's app re-signed ad hoc from the inside out, as reload.sh signs a tagged
#                   build (adhoc_sign: no flags, no entitlements), then the fresh-home launch: the same code on the same
#                   Mac, only the signature differs
ADHOC_ARMS = ("adhoc-copy",)
# --arms=update: the update path's launch only, none of the base arms (the nightly dogfood measured its fresh install):
#   prewarm-update-moved  what a staged update does before the person's next launch, as prewarm-chromium-moved
#                   (StagedUpdatePrewarm: main, the bundled binaries, the helpers, Chromium for real, then main once
#                   more after Chromium's code-sign clone link is gone), then renamed into
#                   place and launched in a new home. cmuxterm-hq next-dogfood reads it as app_update_launch_ms
#                   (nightly_dogfood.update_launch_reading).
UPDATE_ARMS = ("prewarm-update-moved",)
# The arms that run the update path's whole pre-warm (prewarm_until_main, the binaries, the helpers, Chromium).
CHROMIUM_PREWARM = ("prewarm-chromium-moved", "prewarm-update-moved")
# The update arm's measured launch waits (up to SETTLE_MAX_S) for the 1-minute load to fall under SETTLE_LOAD after its
# prewarm: a staged update prewarms long before the person's next launch, not seconds before it, and the goal row
# (app_update_launch_idle_median_ms) only counts launches at load under 5. Every update reading on the fleet through
# 2026-11-28 launched at load 7-60, partly from the prewarm's own Chromium start, so the idle row never filled.
SETTLE_LOAD = 5.0
SETTLE_MAX_S = 90.0


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    import select
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


def settle_load(limit: float = SETTLE_LOAD, max_s: float = SETTLE_MAX_S, *, load1=lambda: os.getloadavg()[0],
                clock=time.monotonic, sleep=time.sleep) -> dict:
    """Wait (bounded) for the 1-minute load under LIMIT; the wait and the load it launched at go in the report.
    LOAD1, CLOCK and SLEEP are a test's to replace."""
    started = clock()
    load = load1()
    while load >= limit and clock() - started < max_s:
        sleep(2)  # bounded settle before a timed launch, not synchronization
        load = load1()
    return {"waited_s": round(clock() - started, 1), "load1": round(load, 2), "settled": load < limit}
# --arms=premain: what a new copy's pre-main is made of. Each arm is its own new copy and home, warmed in one way only,
# and every launch of the run (the base arms too) keeps a `log stream` of the first-exec subsystems (PREMAIN_LOG), each
# event timed from the spawn (NFL-PREMAIN lines):
#   read-all        every byte of the copy read once (the page cache warm): what is left is not disk or page-in
#   verify-each     `codesign --verify --strict` of each nested bundle and executable, deepest first, each timed
#                   (NFL-VERIFY): userland signature validation, and whether it warms the launch
#   helpers-only    each Chromium helper run once with --version (the CEF framework's first load), not the app
#   bins-only       the bundled `cmux` and `cmux-tui` run once with --version, not the app
#   gktool          `gktool scan` (Gatekeeper's own scan of the copy, syspolicyd)
#   adhoc-copy      re-signed ad hoc (ADHOC_ARMS): the same files, no Developer ID signature, no hardened runtime
#   prewarm-main    the app itself run once until main_start: every first-exec cost of the app's own exec
PREMAIN_ARMS = ("read-all", "verify-each", "helpers-only", "bins-only", "gktool", "adhoc-copy", "prewarm-main")
PREWARM_BINS = ("cmux", "cmux-tui")
# The unified log around a fresh copy's launch: who works on a new executable before main.
FIRST_EXEC_LOG = ('process == "syspolicyd" OR process == "amfid" OR process == "XProtect" OR process == "trustd" '
                  'OR process == "kernel" OR subsystem == "com.apple.dyld" OR subsystem BEGINSWITH "com.apple.syspolicy" '
                  'OR process == "lsd" OR process == "mds_stores"')
# The unified log during a launch (--arms=premain): Gatekeeper and its scans, signature checks (amfid, trustd, the
# kernel's AMFI), dyld and the app's own process, Spotlight's look at the new files. No sudo needed for `log stream`.
PREMAIN_LOG = ('process == "syspolicyd" OR process == "amfid" OR process BEGINSWITH[c] "xprotect" OR process == "trustd" '
               'OR process == "securityd" OR process == "secinitd" OR process == "mds_stores" OR process == "mdworker_shared" '
               'OR subsystem == "com.apple.dyld" OR subsystem BEGINSWITH "com.apple.syspolicy" '
               'OR subsystem BEGINSWITH "com.apple.xprotect" OR subsystem == "com.apple.securityd" '
               'OR (process == "kernel" AND (senderImagePath CONTAINS[c] "AppleMobileFileIntegrity" '
               'OR senderImagePath CONTAINS[c] "Sandbox" OR senderImagePath CONTAINS[c] "EndpointSecurity" '
               'OR eventMessage CONTAINS[c] "amfi" OR eventMessage CONTAINS[c] "code sign"))')
PHASE_KEYS = ("main_start", "first_window_frame_committed", "home.first_page", "reveal.home")
# The sample's span (start_sample): from the first window frame (about 2.2 s after spawn on a fleet Mac) through the
# wait for the Chief owner that Home's first page needs (home.chief_owner_ready about 4.1 s).
SAMPLE_AT, SAMPLE_SECONDS = 2.2, 2
# Home's page in, by the app's marks (nightly_dogfood_journey.launch_ms, LaunchTimesRecord.homeFirstPageMs), or the
# reveal deadline that showed Home with no page. The smoke's watch ends at Home's tab with a frame, which comes before
# the page: with --seconds 0 (the nightly dogfood's update arm) the app was stopped about 1 s in, before any page
# mark, and every update reading was unmeasured ("did not render Home with app marks"). A launch waits on to one of
# these, at most PAGE_WAIT_S after the watch ends.
PAGE_MARKS = ("home.saved_page_shown", "home.first_page", "reveal.home.by_deadline")
PAGE_WAIT_S = 30.0


def load_smoke():
    spec = importlib.util.spec_from_file_location("fresh_home_launch_smoke", SMOKE_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_seed():
    spec = importlib.util.spec_from_file_location("launch_ready_seed", SEED_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def run_text(args: list[str], timeout: float = 120) -> str:
    try:
        done = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError) as error:
        return f"error: {error}"
    return (done.stdout + done.stderr).strip()


def facts(app: Path, executable: str, copy_s: float) -> dict:
    exe = app / "Contents" / "MacOS" / executable
    loads = run_text(["otool", "-L", str(exe)]).splitlines()[1:]
    frameworks = app / "Contents" / "Frameworks"
    started = time.monotonic()
    verify = run_text(["codesign", "--verify", "--strict", str(exe)], timeout=600)
    verify_s = time.monotonic() - started
    # The whole bundle, as a first-launch Gatekeeper check of an app hashes it (every nested framework and resource).
    started = time.monotonic()
    deep = run_text(["codesign", "--verify", "--deep", "--strict", str(app)], timeout=900)
    deep_s = time.monotonic() - started
    return {
        "codesign_verify_deep_s": round(deep_s, 2), "codesign_verify_deep": deep or "ok",
        "frameworks_du": run_text(["du", "-sh", str(frameworks)]).split("\t")[0] if frameworks.is_dir() else None,
        "copy_s": round(copy_s, 2),
        "bundle_du": run_text(["du", "-sh", str(app)]).split("\t")[0],
        "frameworks": sorted(p.name for p in frameworks.iterdir()) if frameworks.is_dir() else [],
        "exe_bytes": exe.stat().st_size,
        "exe_loads": [line.strip().split(" (")[0] for line in loads],
        "xattr_app": run_text(["xattr", str(app)]).splitlines(),
        "xattr_exe": run_text(["xattr", str(exe)]).splitlines(),
        "codesign": [line for line in run_text(["codesign", "-dv", str(exe)]).splitlines()
                     if not line.startswith("Executable=")],
        "codesign_verify_exe_s": round(verify_s, 2), "codesign_verify": verify or "ok",
        # Sparkle runs `gktool scan` on a staged update only when its Autoupdate has the update's team (SUPlainInstaller).
        "autoupdate_codesign": [line for line in run_text(["codesign", "-dv", str(frameworks / "Sparkle.framework" / "Versions" / "B" / "Autoupdate")]).splitlines()
                                if line.startswith(("TeamIdentifier", "Authority", "Identifier"))],
        "bundled_bin": sorted(p.name for p in (app / "Contents" / "Resources" / "bin").iterdir())
                       if (app / "Contents" / "Resources" / "bin").is_dir() else [],
        "macos": run_text(["sw_vers", "-productVersion"]), "chip": run_text(["sysctl", "-n", "machdep.cpu.brand_string"]),
    }


def phases(marks: dict, rendered_at: float | None) -> dict:
    def get(key):
        return marks.get(key)
    start, frame, page = get("main_start"), get("first_window_frame_committed"), get("home.first_page")
    def gap(a, b):
        return None if a is None or b is None else round(b - a, 1)
    return {"pre_main": start, "to_frame": gap(start, frame), "to_page": gap(frame, page),
            "frame": frame, "page": page, "reveal_home": get("reveal.home"),
            "harness": None if rendered_at is None else round(rendered_at * 1000)}


def repeated_marks(path: Path) -> list[list]:
    """Every mark a launch wrote more than once, with each time (read_marks keeps only the first): a step that ran
    again, such as a Home ensure that a later connection restarted."""
    seen: dict[str, list[float]] = {}
    try:
        lines = path.read_text(errors="replace").splitlines()
    except OSError:
        return []
    for line in lines:
        name, _, ms = line.rpartition(" ")
        try:
            seen.setdefault(name, []).append(round(float(ms), 1))
        except ValueError:
            continue
    return sorted(([name, times] for name, times in seen.items() if len(times) > 1), key=lambda item: item[1][0])


def start_sample(pid: int, path: Path) -> threading.Thread:
    """`sample` of the app from SAMPLE_AT to SAMPLE_AT + SAMPLE_SECONDS after its spawn, through `sudo -n` (a hardened
    app takes no task port from its own user), on a thread so the watch goes on. No passwordless sudo: no sample."""
    spawned = time.monotonic()

    def run() -> None:
        time.sleep(max(0.0, SAMPLE_AT - (time.monotonic() - spawned)))  # sleep-ok: the sample starts SAMPLE_AT s after the spawn on purpose
        try:
            subprocess.run(["sudo", "-n", "/usr/bin/sample", str(pid), str(SAMPLE_SECONDS), "1", "-mayDie", "-file", str(path)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=SAMPLE_SECONDS + 25)
        except (OSError, subprocess.SubprocessError):
            pass

    thread = threading.Thread(target=run, daemon=True)
    thread.start()
    return thread


def main_thread_summary(path: Path, lines: int = 120) -> list[str]:
    """The main thread's call graph from a sample report, its first LINES lines (the heaviest frames first)."""
    try:
        text = path.read_text(errors="replace").splitlines()
    except OSError:
        return []
    start = next((i for i, line in enumerate(text) if "Thread_" in line and ("main-thread" in line or "DispatchQueue_1" in line)), None)
    return [] if start is None else [line.rstrip() for line in text[start:start + lines]]


# The launched app's own counters when Home's page is in (proc_pid_rusage, RUSAGE_INFO_V4): the cheap proxy for the
# update arm's launch time (cmuxterm-hq NOW row app_update_launch_proxy_instructions_m, goal update-launch-under-2s).
# Instructions retired and bytes read are the work the launch does, not how long a busy Mac took to do it, so they read
# the same on a loaded shared Mac as on an idle measure Mac; the idle-only ms median then only confirms a move.
# {name: index of the uint64 after ri_uuid} in struct rusage_info_v4 (<sys/resource.h>).
RUSAGE_FIELDS = {"user_time": 0, "system_time": 1, "pageins": 4, "phys_footprint": 7, "diskio_bytesread": 16,
                 "diskio_byteswritten": 17, "instructions": 29, "cycles": 30}
RUSAGE_INFO_V4 = 4


def pid_rusage(pid: int) -> dict | None:
    """PID's rusage counters (RUSAGE_FIELDS; the times in ms), or None where proc_pid_rusage is not there or fails."""
    try:
        lib = ctypes.CDLL(ctypes.util.find_library("proc") or "/usr/lib/libSystem.B.dylib", use_errno=True)
        buf = (ctypes.c_uint64 * 40)()  # ri_uuid (two uint64s) then room: rusage_info_v4 is 2 + 35
        if lib.proc_pid_rusage(ctypes.c_int(pid), ctypes.c_int(RUSAGE_INFO_V4), ctypes.byref(buf)) != 0:
            return None
        info = ctypes.c_uint32 * 2
        timebase = info()
        ctypes.CDLL("/usr/lib/libSystem.B.dylib").mach_timebase_info(ctypes.byref(timebase))
        to_ms = (timebase[0] / timebase[1]) / 1e6 if timebase[1] else 1e-6
    except (OSError, AttributeError):
        return None
    values = {name: int(buf[2 + index]) for name, index in RUSAGE_FIELDS.items()}
    for name in ("user_time", "system_time"):
        values[name] = round(values[name] * to_ms, 1)
    return values


def page_shown(marks: dict) -> bool:
    """Whether Home's page is in, or its reveal deadline passed without it (PAGE_MARKS) (pure)."""
    return any(name in marks for name in PAGE_MARKS)


def wait_for_page(smoke, process: subprocess.Popen, marks_fd: int, marks_path: Path, timeout: float = PAGE_WAIT_S) -> None:
    """Keep reading the app's marks into MARKS_PATH until page_shown, the app exits, or TIMEOUT: each read waits on
    the marks pipe itself (select), so it ends the moment the mark arrives."""
    end = time.monotonic() + timeout
    with open(marks_path, "ab") as marks:
        while not page_shown(smoke.read_marks(marks_path)) and process.poll() is None:
            left = end - time.monotonic()
            if left <= 0:
                return
            ready, _, _ = (_readable([marks_fd], min(left, 1.0)), [], [])
            if not ready:
                continue
            try:
                chunk = os.read(marks_fd, 1 << 16)
            except (BlockingIOError, OSError):
                continue
            if not chunk:
                return
            marks.write(chunk)
            marks.flush()


def launch(smoke, root: Path, app: Path, executable: str, home_root: Path, seconds: float, name: str,
           sample: bool = False, log_premain: bool = False) -> dict:
    """One launch of APP from HOME_ROOT/h (the smoke's fresh_env), watched until Home rendered and SECONDS passed.
    SAMPLE: also `sample` it over the span where Home waits (start_sample) and keep its main thread's call graph.
    LOG_PREMAIN: also a `log stream` of PREMAIN_LOG around the launch, its events timed from the spawn (premain_log)."""
    socket_path, marks_path = home_root / f"{name}.sock", home_root / f"marks-{name}"
    stream = LogStream(home_root / f"log-{name}.ndjson", executable) if log_premain else None
    spawned_at = None
    marks_read, marks_write = os.pipe()
    try:
        try:
            env = smoke.fresh_env(home_root, socket_path, marks_write)
            smoke.login_keychain(env)  # a person's home has one: no Safe Storage Keychain dialog (cmuxterm-hq#11994)
            with open(home_root / f"app-{name}.log", "wb") as app_log:
                spawned_at = time.time()
                process = subprocess.Popen([str(app / "Contents" / "MacOS" / executable),
                                            "-ApplePersistenceIgnoreState", "YES"],
                                           env=env, cwd=env["HOME"], stdin=subprocess.DEVNULL, stdout=app_log,
                                           stderr=subprocess.STDOUT, pass_fds=(marks_write,), start_new_session=True)
        finally:
            os.close(marks_write)
        sampler = start_sample(process.pid, home_root / f"sample-{name}.txt") if sample else None
        try:
            seen = smoke.watch(process, marks_read, marks_path, socket_path, seconds, max(seconds, 90.0))
            if seen["rendered_at"] is not None and seen["exit"] is None:
                wait_for_page(smoke, process, marks_read, marks_path)
            usage = pid_rusage(process.pid) if process.poll() is None else None
        finally:
            if sampler is not None:
                sampler.join(timeout=30)
            smoke.stop_child(process)
            smoke.stop(smoke.own_pids(root))
    finally:
        os.close(marks_read)
        if stream is not None:
            stream.stop()
    marks = dict(sorted(smoke.read_marks(marks_path).items(), key=lambda kv: kv[1]))
    row = {"exit": seen["exit"], "rendered_at": seen["rendered_at"], "host": seen["host"],
           "phases": phases(marks, seen["rendered_at"]), "marks": marks, "repeats": repeated_marks(marks_path),
           "sample_main": main_thread_summary(home_root / f"sample-{name}.txt", 200) if sample else None,
           "rusage": usage}
    if stream is not None and spawned_at is not None:
        row["premain_log"] = premain_log(stream.path, spawned_at, marks.get("main_start"), process.pid)
    return row


def relaunch_round(smoke, seed_module, mount_app: Path, bundle_id: str, executable: str, seconds: float,
                   index: int, report: dict, workspaces: int, windows: int) -> dict:
    """Seed a persisted multi-window session, quit it, and measure its relaunch from the same home."""
    root = Path(tempfile.mkdtemp(prefix="cmux-nfl-relaunch-", dir="/tmp"))
    app = smoke.copy_app(mount_app, root)
    home = root / "session"
    home.mkdir()
    marks_read, marks_write = os.pipe()
    socket_path, marks_path = home / "seed.sock", home / "marks-seed"
    process = None
    watch_result: dict = {}
    try:
        env = smoke.fresh_env(home, socket_path, marks_write)
        smoke.login_keychain(env)
        with open(home / "app-seed.log", "wb") as app_log:
            process = subprocess.Popen([str(app / "Contents" / "MacOS" / executable),
                                        "-ApplePersistenceIgnoreState", "YES"],
                                       env=env, cwd=env["HOME"], stdin=subprocess.DEVNULL,
                                       stdout=app_log, stderr=subprocess.STDOUT, pass_fds=(marks_write,),
                                       start_new_session=True)
        os.close(marks_write)
        watcher = threading.Thread(target=lambda: watch_result.update(
            smoke.watch(process, marks_read, marks_path, socket_path, 120.0, 180.0)), daemon=True)
        watcher.start()
        seed = seed_module.Seed(str(socket_path), windows, workspaces, "home")
        deadline = time.monotonic() + 120
        while time.monotonic() < deadline:
            if seed.topology().get("loaded") and seed.topology().get("windows"):
                break
            if process.poll() is not None:
                raise RuntimeError(f"seed app exited {process.returncode} before topology loaded")
            time.sleep(0.25)
        else:
            raise RuntimeError("seed topology did not load in 120 s")
        seed.build()
        time.sleep(1)
        reply = seed_module.rpc(str(socket_path), "action.run", {"action": "quitKeepSessions", "origin": "script"}, timeout=20)
        if isinstance(reply, dict) and reply.get("error"):
            raise RuntimeError(f"seed quitKeepSessions: {str(reply['error'])[:200]}")
        watcher.join(timeout=45)
        if process.poll() is None:
            smoke.stop_child(process)
        if watcher.is_alive():
            raise RuntimeError("seed app did not exit after quitKeepSessions")
        row = launch(smoke, root, app, executable, home, seconds, "relaunch", sample=True)
        row["arm"], row["seed"] = "relaunch", seed.row
        return row
    finally:
        try:
            os.close(marks_read)
        except OSError:
            pass
        try:
            os.close(marks_write)
        except OSError:
            pass
        if process is not None and process.poll() is None:
            smoke.stop_child(process)
        smoke.stop(smoke.own_pids(root))
        shutil.rmtree(root, ignore_errors=True)


def prewarm_until_main(smoke, root: Path, app: Path, executable: str, home_root: Path) -> dict:
    """Runs APP once with HOME_ROOT's fresh home until its main_start mark (exec, dyld and static initializers
    done), then kills it: the pre-warm a launcher would do. Returns its seconds and when main_start came."""
    started = time.monotonic()
    marks_read, marks_write = os.pipe()
    try:
        try:
            env = smoke.fresh_env(home_root, home_root / "prewarm.sock", marks_write)
            process = subprocess.Popen([str(app / "Contents" / "MacOS" / executable), "-ApplePersistenceIgnoreState", "YES"],
                                       env=env, cwd=env["HOME"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL, pass_fds=(marks_write,), start_new_session=True)
        finally:
            os.close(marks_write)
        seen, buf = None, b""
        try:
            while time.monotonic() - started < 60 and process.poll() is None:
                ready, _, _ = (_readable([marks_read], 0.25), [], [])
                if ready:
                    chunk = os.read(marks_read, 1 << 16)
                    if not chunk:
                        break
                    buf += chunk
                    if b"main_start" in buf:
                        seen = time.monotonic() - started
                        break
        finally:
            if process.poll() is None:
                process.kill()
            process.wait(timeout=10)
            smoke.stop(smoke.own_pids(root))
    finally:
        os.close(marks_read)
    return {"seconds": round(time.monotonic() - started, 3), "main_start_at": None if seen is None else round(seen, 3)}


def touch_pages(root: Path) -> dict:
    """Maps each regular file under ROOT read-only and reads one byte per 16 KiB page, so every page is resident (and,
    for a signed Mach-O whose signature a process already attached, validated) before the launch that maps it."""
    files = pages = 0
    started = time.monotonic()
    for path in sorted(root.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        size = path.stat().st_size
        if size == 0:
            continue
        with open(path, "rb") as handle, mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ) as mapped:
            for offset in range(0, size, 16384):
                mapped[offset]
                pages += 1
        files += 1
    return {"files": files, "pages": pages, "seconds": round(time.monotonic() - started, 3)}


class LogStream:
    """`log stream --style ndjson` of PREMAIN_LOG (and the app's own process, EXECUTABLE) into PATH, from before the
    launch until stop(). Best effort: no stream, no events."""

    MARK = "cmux-nfl-stream-mark"

    def __init__(self, path: Path, executable: str):
        self.path = path
        self.token = f"{self.MARK}-{os.getpid()}-{time.monotonic_ns()}"
        # Also this stream's own markers (logger lines with the token): one seen in the file means every event
        # logged before it has reached the stream.
        predicate = f'({PREMAIN_LOG}) OR process == "{executable}" OR eventMessage CONTAINS "{self.token}"'
        self.handle = open(path, "wb")
        try:
            self.process = subprocess.Popen(["/usr/bin/log", "stream", "--style", "ndjson", "--level", "debug",
                                             "--predicate", predicate], stdout=self.handle, stderr=subprocess.STDOUT,
                                            stdin=subprocess.DEVNULL, start_new_session=True)
        except OSError:
            self.process = None
        # The stream is live once a marker logged now shows up in it; the launch waits for that.
        self.mark("ready")

    def mark(self, what: str, seconds: float = 5.0) -> bool:
        """Logs a marker line and waits until the stream has written it. Best effort: False after SECONDS."""
        if self.process is None:
            return False
        line = f"{self.token}-{what}"
        try:
            subprocess.run(["/usr/bin/logger", line], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=5)
        except (OSError, subprocess.SubprocessError):
            return False
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline and self.process.poll() is None:
            try:
                if line.encode() in self.path.read_bytes():
                    return True
            except OSError:
                pass
            time.sleep(0.05)
        print(f"nightly-fresh-launch: log stream never showed its {what} marker in {seconds:g} s", file=sys.stderr)
        return False

    def stop(self) -> None:
        if self.process is not None and self.process.poll() is None:
            self.mark("stop")  # the last events of the launch have reached the stream once this marker has
            self.process.terminate()
            try:
                self.process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=10)
        self.handle.close()


def premain_log(path: Path, spawned_at: float, main_start: float | None, pid: int) -> dict:
    """The stream's events from 300 ms before the spawn to 300 ms after main_start, in ms from the spawn: per sender
    (process/subsystem/category; "app" for the launched process) its first and last event and count, and the lines."""
    end = (main_start if main_start is not None else 3000.0) + 300
    groups: dict[str, list] = {}
    lines: list[list] = []
    try:
        text = path.read_text(errors="replace").splitlines()
    except OSError:
        text = []
    for raw in text:
        try:
            event = json.loads(raw)
            at = datetime.datetime.strptime(event["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z").timestamp()
        except (ValueError, KeyError, TypeError):
            continue
        ms = round((at - spawned_at) * 1000, 1)
        if ms < -300 or ms > end or LogStream.MARK in (event.get("eventMessage") or ""):
            continue
        who = "app" if event.get("processID") == pid else Path(event.get("processImagePath") or "?").name
        key = f"{who}/{event.get('subsystem') or '-'}/{event.get('category') or '-'}"
        group = groups.setdefault(key, [ms, ms, 0])
        group[1], group[2] = ms, group[2] + 1
        lines.append([ms, key, (event.get("eventMessage") or "")[:240]])
    ordered = sorted(([k, *v] for k, v in groups.items()), key=lambda g: g[1])
    return {"groups": ordered, "count": len(lines), "lines": sorted(lines)[:600]}


_CODE_SUFFIXES = (".app", ".framework", ".dylib", ".xpc", ".appex")
_ORIG_RUN_TEXT = run_text


def _allocated_kb(path: Path) -> int | None:
    """Allocated disk usage in KiB (matching `du -sk`), single-pass iterative os.scandir."""
    try:
        st = os.lstat(path)
    except OSError:
        return None
    if not os.path.isdir(path) or os.path.islink(path):
        blocks = getattr(st, "st_blocks", 0)
        return (blocks + 1) // 2 if blocks else (st.st_size + 1023) // 1024
    seen_inodes = {(st.st_dev, st.st_ino)}
    total_blocks = getattr(st, "st_blocks", 0)
    stack = [str(path)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        est = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    key = (est.st_dev, est.st_ino)
                    if est.st_nlink > 1:
                        if key in seen_inodes:
                            continue
                        seen_inodes.add(key)
                    total_blocks += getattr(est, "st_blocks", 0)
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                    except OSError:
                        pass
        except OSError:
            pass
    return (total_blocks + 1) // 2


def read_all(app: Path) -> dict:
    """Reads every regular file of APP once, to the end (the page cache warm). Returns the bytes and seconds."""
    started, total = time.monotonic(), 0
    buf = bytearray(1 << 20)
    mv = memoryview(buf)
    stack = [str(app)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.is_file(follow_symlinks=False):
                            with open(entry.path, "rb", buffering=0) as handle:
                                while True:
                                    n = handle.readinto(mv)
                                    if not n:
                                        break
                                    total += n
                    except OSError:
                        continue
        except OSError:
            continue
    return {"bytes": total, "seconds": round(time.monotonic() - started, 3)}


def code_items(app: Path) -> list[Path]:
    """APP's nested bundles, dylibs and executables, deepest first (the order a signer and a deep verify take them)."""
    contents = app / "Contents"
    if not contents.is_dir():
        return []
    found: set[Path] = set()
    stack = [(str(contents), "", False)]
    while stack:
        cur_dir, rel_dir, in_fw = stack.pop()
        parent_name = os.path.basename(cur_dir)
        check_top_exec = rel_dir in ("MacOS", "Resources/bin")
        check_fw_exec = in_fw and parent_name in ("MacOS", "Helpers")
        try:
            with os.scandir(cur_dir) as it:
                for entry in it:
                    name = entry.name
                    epath = entry.path
                    _, ext = os.path.splitext(name)
                    if ext in _CODE_SUFFIXES:
                        found.add(Path(epath))
                    try:
                        is_d = entry.is_dir(follow_symlinks=False)
                    except OSError:
                        is_d = False
                    if is_d:
                        sub_rel = f"{rel_dir}/{name}" if rel_dir else name
                        stack.append((epath, sub_rel, in_fw or (rel_dir == "" and name == "Frameworks")))
                    elif check_top_exec or check_fw_exec:
                        try:
                            if entry.is_file(follow_symlinks=False) and os.access(epath, os.X_OK):
                                found.add(Path(epath))
                        except OSError:
                            pass
        except OSError:
            pass
    return sorted(found, key=lambda p: (-len(p.parts), str(p)))


def verify_each(app: Path) -> dict:
    """`codesign --verify --strict` of each code item of APP, then APP, each timed (ms), with its size (KB)."""
    rows, started = [], time.monotonic()
    fast_du = run_text is _ORIG_RUN_TEXT
    for item in code_items(app) + [app]:
        if fast_du:
            size_kb = _allocated_kb(item)
        else:
            size = run_text(["du", "-sk", str(item)]).split("\t")[0]
            size_kb = int(size) if size.isdigit() else None
        began = time.monotonic()
        out = run_text(["/usr/bin/codesign", "--verify", "--strict", str(item)], timeout=600)
        rows.append([str(item.relative_to(app.parent)), size_kb,
                     round((time.monotonic() - began) * 1000, 1), (out or "ok")[-120:]])
    return {"seconds": round(time.monotonic() - started, 3), "items": rows}


def prewarm_bins(app: Path, before: dict) -> None:
    """Runs the bundled PREWARM_BINS once with --version, timed into BEFORE."""
    for name in PREWARM_BINS:
        binary = app / "Contents" / "Resources" / "bin" / name
        if binary.exists():
            started = time.monotonic()
            run_text([str(binary), "--version"], timeout=60)
            before[f"{name}_s"] = round(time.monotonic() - started, 3)


def prewarm_helpers(app: Path, before: dict) -> None:
    """Each Chromium helper with no --type: it loads the CEF framework (LoadInHelper), then CefExecuteProcess returns
    at once for a process that is no subprocess (helper_main.mm). Timed into BEFORE."""
    for helper in sorted((app / "Contents" / "Frameworks").glob("* Helper*.app")):
        binary = helper / "Contents" / "MacOS" / helper.stem
        if binary.exists():
            started = time.monotonic()
            out = run_text([str(binary), "--version"], timeout=60)
            before[f"{helper.stem}_s"] = round(time.monotonic() - started, 3)
            before[f"{helper.stem}_out"] = out[-160:]


def adhoc_sign(app: Path) -> str:
    """Re-signs APP ad hoc from the inside out, as a tagged build is signed: each nested bundle, framework, dylib and
    executable, deepest first, then APP, with no flags and no entitlements, as scripts/reload.sh signs a tagged build
    (`codesign --force --sign - --timestamp=none`). The Developer ID build's team-restricted entitlements under an ad-hoc
    signature got the process killed at exec (SIGKILL), and its hardened runtime kept made library validation refuse the
    ad-hoc frameworks before `main` (SIGABRT). Returns the last lines of codesign's output."""
    out = []
    for item in code_items(app) + [app]:
        line = run_text(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", str(item)], timeout=300)
        if "error" in line.lower() or item == app:
            out.append(f"{item.relative_to(app.parent)}: {line.strip()[-200:]}")
    return "\n".join(out)[-800:]


def first_exec_log(since: float, until: float) -> dict:
    """The unified log's FIRST_EXEC_LOG lines between SINCE and UNTIL (epoch seconds): a count per process and the
    first lines, best effort."""
    fmt = "%Y-%m-%d %H:%M:%S"
    out = run_text(["/usr/bin/log", "show", "--style", "compact", "--info", "--debug",
                    "--start", time.strftime(fmt, time.localtime(since)),
                    "--end", time.strftime(fmt, time.localtime(until + 1)), "--predicate", FIRST_EXEC_LOG], timeout=180)
    lines = [line[:300] for line in out.splitlines() if line and not line.startswith(("Timestamp", "Filtering"))]
    counts: dict[str, int] = {}
    for line in lines:
        parts = line.split()
        who = parts[3].split("[")[0] if len(parts) > 3 else "?"
        counts[who] = counts.get(who, 0) + 1
    return {"count": len(lines), "by_process": counts, "lines": lines[:400]}


def link_count(path: Path) -> int:
    """PATH's hard-link count; 0 when it cannot be read (no file there: the exec after it records its own error, as
    every other pre-warm step does, instead of the round dying on the stat)."""
    try:
        return path.stat().st_nlink
    except OSError:
        return 0


def extra_arm(smoke, mount_app: Path, bundle_id: str, executable: str, seconds: float, arm: str,
              log_premain: bool = False) -> dict:
    """One EXTRA_ARMS, PREWARM_ARMS, ADHOC_ARMS or PREMAIN_ARMS launch, on its own new copy and a new home."""
    root = Path(tempfile.mkdtemp(prefix="cmux-nfl-", dir="/tmp"))
    try:
        stage = root / "stage"
        stage.mkdir()
        app = smoke.copy_app(mount_app, stage)
        before: dict = {}
        with smoke.DefaultsAside(bundle_id, root):
            if arm in ("prewarm-main", "prewarm-moved", "prewarm-bins-moved", "prewarm-helpers-moved",
                       "prewarm-pages-moved", *CHROMIUM_PREWARM):
                (root / "w").mkdir()
                before = prewarm_until_main(smoke, root, app, executable, root / "w")
                if arm in ("prewarm-bins-moved", "prewarm-helpers-moved", "prewarm-pages-moved", *CHROMIUM_PREWARM):
                    prewarm_bins(app, before)
                if arm in ("prewarm-helpers-moved", "prewarm-pages-moved", *CHROMIUM_PREWARM):
                    prewarm_helpers(app, before)
                if arm == "prewarm-pages-moved":
                    before["pages"] = touch_pages(app / "Contents" / "Frameworks")
                if arm in CHROMIUM_PREWARM:
                    # The update path's last run (StagedUpdatePrewarm.chromiumArgument): Chromium's first real start
                    # in this copy, in a throwaway profile; exit 0 when its hidden page loaded (CEFStagedPrewarm).
                    started = time.monotonic()
                    try:
                        done = subprocess.run([str(app / "Contents" / "MacOS" / executable), "--cmux-prewarm-chromium"],
                                              capture_output=True, text=True, timeout=60)
                        before["chromium_exit"] = done.returncode
                        before["chromium_out"] = (done.stdout + done.stderr).strip()[-300:]
                    except (OSError, subprocess.SubprocessError) as error:
                        before["chromium_exit"] = f"error: {error}"
                    before["chromium_s"] = round(time.monotonic() - started, 3)
                if arm == "prewarm-update-moved":
                    # The updater's last run: Chromium's code-sign clone hard-links the executable and its cleanup
                    # helper unlinks it about 1 s after quit; the next exec of that file waits ~1.4 s before dyld.
                    # The updater waits for the link to go (at most 10 s) and execs the app once more with
                    # --cmux-prewarm-launch, so that wait is paid here. prewarm-chromium-moved stays without it.
                    main = app / "Contents" / "MacOS" / executable
                    started = time.monotonic()
                    while link_count(main) > 1 and time.monotonic() - started < 10:
                        time.sleep(0.05)
                    before["clone_link_gone"] = link_count(main) <= 1
                    before["clone_link_wait_s"] = round(time.monotonic() - started, 3)
                    started = time.monotonic()
                    try:
                        before["last_exit"] = subprocess.run([str(main), "--cmux-prewarm-launch"],
                                                             capture_output=True, timeout=30).returncode
                    except (OSError, subprocess.SubprocessError) as error:
                        before["last_exit"] = f"error: {error}"
                    before["last_s"] = round(time.monotonic() - started, 3)
            elif arm == "read-all":
                before = read_all(app)
            elif arm == "verify-each":
                before = verify_each(app)
            elif arm == "helpers-only":
                started = time.monotonic()
                prewarm_helpers(app, before)
                before["seconds"] = round(time.monotonic() - started, 3)
            elif arm == "bins-only":
                started = time.monotonic()
                prewarm_bins(app, before)
                before["seconds"] = round(time.monotonic() - started, 3)
            elif arm == "prewarm-home":
                (root / "w").mkdir()
                started = time.monotonic()
                run = launch(smoke, root, app, executable, root / "w", 0.0, "prewarm")
                before = {"seconds": round(time.monotonic() - started, 3), "rendered_at": run["rendered_at"]}
            elif arm == "spctl":
                started = time.monotonic()
                before = {"spctl": run_text(["spctl", "--assess", "--type", "execute", "-vv", str(app)], timeout=600)[:400],
                          "seconds": round(time.monotonic() - started, 3)}
            elif arm == "adhoc-copy":
                started = time.monotonic()
                before = {"codesign": adhoc_sign(app), "seconds": round(time.monotonic() - started, 3)}
            elif arm in ("gktool", "gktool-moved"):
                started = time.monotonic()
                before = {"gktool": run_text(["/usr/bin/gktool", "scan", str(app)], timeout=900)[-400:],
                          "seconds": round(time.monotonic() - started, 3)}
            if arm in ("prewarm-moved", "prewarm-bins-moved", "prewarm-helpers-moved", "prewarm-pages-moved",
                       *CHROMIUM_PREWARM, "prewarm-home", "gktool-moved"):
                placed = root / "placed"
                placed.mkdir()
                os.rename(app.parent, placed / "app")
                app = placed / "app" / app.name
            (root / "m").mkdir()
            if arm in UPDATE_ARMS:
                before["settle"] = settle_load()
            row = launch(smoke, root, app, executable, root / "m", seconds, "measured", log_premain=log_premain)
        return {"arm": arm, "before": before, **row}
    finally:
        smoke.stop(smoke.own_pids(root))
        smoke.forget_apps(root)
        shutil.rmtree(root, ignore_errors=True)


def round_once(smoke, mount_app: Path, bundle_id: str, executable: str, seconds: float, index: int,
               report: dict, more: tuple = (), log_first_exec: bool = False, base: bool = True,
               log_premain: bool = False) -> list[dict]:
    """One round: the base ARMS on one new copy (unless BASE is false), then each of MORE on its own copy."""
    root = Path(tempfile.mkdtemp(prefix="cmux-nfl-", dir="/tmp"))
    rows: list[dict] = []
    try:
        if base:
            started = time.monotonic()
            app = smoke.copy_app(mount_app, root)
            copy_s = time.monotonic() - started
            if index == 1:
                report["facts"] = facts(app, executable, copy_s)
                print("NFL-FACT", json.dumps(report["facts"]), flush=True)
            first, second = root / "a", root / "b"
            first.mkdir()
            second.mkdir()
            with smoke.DefaultsAside(bundle_id, root):
                since = time.time()
                rows.append({"arm": "fresh-copy", **launch(smoke, root, app, executable, first, seconds, "fresh",
                                                           sample=index == 1, log_premain=log_premain)})
                if log_first_exec:
                    log = rows[-1]["first_exec_log"] = first_exec_log(since, since + 6)
                    print("NFL-FIRST-EXEC-LOG", index, json.dumps({k: log[k] for k in ("count", "by_process")}), flush=True)
                    for line in log["lines"][:150]:
                        print("NFL-LOG", index, line, flush=True)
            with smoke.DefaultsAside(bundle_id, root):
                rows.append({"arm": "same-copy", **launch(smoke, root, app, executable, second, seconds, "same",
                                                          sample=index == 1, log_premain=log_premain)})
                rows.append({"arm": "warm", **launch(smoke, root, app, executable, second, seconds, "warm",
                                                     log_premain=log_premain)})
        if more:
            for arm in more:
                rows.append(extra_arm(smoke, mount_app, bundle_id, executable, seconds, arm, log_premain=log_premain))
        for row in rows:
            row["round"] = index
            print("NFL-LAUNCH", index, row["arm"],
                  json.dumps({k: row[k] for k in ("exit", "rendered_at", "phases", "before", "rusage") if k in row}), flush=True)
            print("NFL-MARKS", index, row["arm"], json.dumps(row["marks"]), flush=True)
            print("NFL-REPEATS", index, row["arm"], json.dumps(row["repeats"]), flush=True)
            for line in row.get("sample_main") or []:
                print("NFL-SAMPLE", index, row["arm"], line, flush=True)
            if row.get("premain_log"):
                print("NFL-PREMAIN", index, row["arm"], json.dumps({"pre_main": row["phases"]["pre_main"],
                                                                   "count": row["premain_log"]["count"],
                                                                   "groups": row["premain_log"]["groups"]}), flush=True)
                # The first exec's own lines on round 1 (report.json keeps every round's).
                if index == 1 and row["arm"] in ("fresh-copy", "same-copy", "adhoc-copy"):
                    for line in row["premain_log"]["lines"][:200]:
                        print("NFL-PREMAIN-LOG", index, row["arm"], json.dumps(line), flush=True)
            if row["arm"] == "verify-each" and row.get("before"):
                for item in row["before"].get("items", []):
                    print("NFL-VERIFY", index, json.dumps(item), flush=True)
    finally:
        smoke.stop(smoke.own_pids(root))
        smoke.forget_apps(root)
        shutil.rmtree(root, ignore_errors=True)
    return rows



def exit_on_signals() -> None:
    """SIGTERM, SIGHUP and SIGINT end the run through its finally blocks: each round stops the app it launched and
    deletes its /tmp/cmux-nfl-* root. A caller's timeout or a closed ssh sends SIGTERM or SIGHUP, which by default
    end Python at once; the launched app (its parent is then launchd) kept running for days on a fleet mini and
    held its memory (2026-12-09..12-13: three NIGHTLY copies and 38 processes)."""
    def leave(signum: int, _frame) -> None:
        raise SystemExit(128 + signum)
    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, leave)

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dmg", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--rounds", type=int, default=2, choices=range(1, 6))
    parser.add_argument("--seconds", type=float, default=8.0)
    parser.add_argument("--workspaces", type=int, default=120, choices=range(1, 201))
    parser.add_argument("--windows", type=int, default=3, choices=range(1, 4))
    parser.add_argument("--arms", choices=("base", "extra", "prewarm", "adhoc", "update", "premain", "relaunch"), default="base",
                        help="extra: also the EXTRA_ARMS and the unified log around each fresh-copy launch; prewarm: also "
                             "the PREWARM_ARMS; update: the UPDATE_ARMS only, no base arm; premain: the PREMAIN_ARMS and a log "
                             "stream of every launch; relaunch: a seeded relaunch with --workspaces across --windows")
    args = parser.parse_args(argv)
    exit_on_signals()
    more = {"extra": EXTRA_ARMS, "prewarm": PREWARM_ARMS, "adhoc": ADHOC_ARMS, "update": UPDATE_ARMS,
            "premain": PREMAIN_ARMS}.get(args.arms, ())
    seed_module = load_seed() if args.arms == "relaunch" else None
    os.umask(0o022)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    smoke = load_smoke()
    report: dict = {"dmg": args.dmg, "launches": []}
    problem = smoke.gui_session_problem()
    if smoke.signing_keychains_present() or problem:
        print(f"NFL cannot run: {problem or 'a signing keychain is present'}", flush=True)
        return 3
    mount = Path(tempfile.mkdtemp(prefix="cmux-nfl-mnt-", dir="/tmp"))
    status = 0
    try:
        subprocess.run(["hdiutil", "attach", args.dmg, "-nobrowse", "-readonly", "-mountpoint", str(mount)],
                       check=True, stdout=subprocess.DEVNULL, timeout=300)
        apps = sorted(mount.glob("*.app"))
        if not apps:
            print("NFL cannot run: no app in the DMG", flush=True)
            return 3
        bundle_id, executable = smoke.bundle_info(apps[0])
        report["bundle_id"] = bundle_id
        for index in range(1, args.rounds + 1):
            if args.arms == "relaunch":
                rows = [relaunch_round(smoke, seed_module, apps[0], bundle_id, executable, args.seconds, index,
                                       report, args.workspaces, args.windows)]
            else:
                rows = round_once(smoke, apps[0], bundle_id, executable, args.seconds, index, report, more=more,
                                  log_first_exec=args.arms == "extra", base=args.arms != "update",
                                  log_premain=args.arms == "premain")
            report["launches"].extend(rows)
            # A diagnostic arm that cannot launch (ADHOC_ARMS) is reported in its own NFL-LAUNCH line, not as the step's failure.
            if any(row["rendered_at"] is None for row in rows if row["arm"] not in ADHOC_ARMS):
                status = 1
    except (smoke.CannotRun, OSError, subprocess.SubprocessError) as error:
        print(f"NFL cannot run: {error}", flush=True)
        status = 3
    finally:
        smoke.forget_apps(mount)
        smoke.detach(mount)
        shutil.rmtree(mount, ignore_errors=True)
    medians = {}
    report_arms = ("relaunch",) if args.arms == "relaunch" else ARMS + more
    for arm in report_arms:
        rows = [r for r in report["launches"] if r["arm"] == arm and r["rendered_at"] is not None]
        med = {}
        for key in ("pre_main", "to_frame", "to_page", "frame", "page", "harness"):
            vals = [r["phases"][key] for r in rows if r["phases"].get(key) is not None]
            med[key] = round(statistics.median(vals), 1) if vals else None
        medians[arm] = {"n": len(rows), **med}
        print("NFL-MEDIAN", arm, json.dumps(medians[arm]), flush=True)
    report["medians"] = medians
    (out / "report.json").write_text(json.dumps(report, indent=1), encoding="utf-8")
    print(f"NFL verdict exit {status}", flush=True)
    return status


if __name__ == "__main__":
    sys.exit(main())
