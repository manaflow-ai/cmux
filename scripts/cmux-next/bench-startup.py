#!/usr/bin/env python3
"""Startup phase bench for cmux-next: app launch to the first live terminal frame.

Launches a tagged build with a clean environment (no activation, windows on
the last screen, a scratch cmux.json) and reads every launch mark as an
event: the app writes one `<name> <ms-since-process-start>` line per mark to
the pipe named by CMUX_NEXT_LAUNCH_MARKS_FD (Control/LaunchMarkSink.swift).
Nothing here polls: it blocks on the pipe (select with the run deadline),
on waitpid for the app, and on kqueue NOTE_EXIT for the tag's daemon.

  cold  no daemon for the tag runs: the app starts it (`server ensure`);
        its terminal hosts were stopped too (a reboot or logout)
  restart  only the daemon was stopped; its terminal hosts live on and the
        new daemon adopts them (a crash or a version handoff)
  warm  a priming launch leaves the daemon running (keep sessions); only
        the app quits before the measured launch
  daemon  the daemon side alone, with the tag's bundled cmux-tui: `--version`
        (process spawn), `server ensure` after only the owner was stopped
        (state kept, terminal hosts adopted), `server ensure` on an empty
        state root, then one connection's identify and snapshot round trips

  scripts/cmux-next/bench-startup.py --tag nxboot [--tag other] [--runs 5]
      [--mode cold --mode warm] [--profile empty|realistic|stress] [--json out.json]
  scripts/cmux-next/bench-startup.py --app "/path/cmux DEV launch-1.app" ...

--app runs a fleet artifact staged anywhere (its tag comes from the
`cmux DEV <tag>.app` name, as the app's own LaunchIdentity reads it).
--profile empty deletes the tag's daemon, agent and sidebar state before
each run (a first launch on a new Mac; cold mode only). --profile realistic
seeds one priming launch with REALISTIC_WORKSPACES workspaces of three
terminal tabs and a split, then splits the selected pane and opens an agent
chat in it (a session on the acpmux test agent with an answered turn), so the measured launch restores a full sidebar, a terminal and
an agent pane. Its runs wait for the agent chat's first frame (agent_pane.painted,
which both agent page hosts send) as well as the first terminal frame.
--profile stress seeds one priming launch with the standard
STRESS session (scripts/cmux-next/perf-stress-session.py: 60 workspaces, the shown
one 14 panes of 6 tabs with a terminal selected in each, 10 of them printing), so
the measured launch restores 14 visible terminals; its runs wait for the first
terminal frame. Its pages' local server is closed once the session is built, so
every run restores the same pages with no server (like for like across runs). Per-pane launch marks (launch.visible_terminals_drawn, the LAST
visible terminal's saved frame) are reported when the build has them: a run that
showed a saved frame waits up to VISIBLE_GRACE_S more for it.

--fresh-copy (cold mode, --app only) deletes the staged bundle before each measured
launch and copies it again (ditto) from a copy kept at the start: every measured launch is
the first exec of new files at the same path with the same signature, as an update in place
or a first launch after a build leaves it, so the system's check of a new copy before main
is in every run (launch-ready.sh copy=fresh). --ready-mark MARK also waits, within the
launch's --timeout, for MARK after the first content (reveal.home: Home on screen, the mark
the 600 ms launch goal reads), so a mark that lands after the first content is in the run.

--time-profile records each measured launch with Instruments' Time Profiler
(launch_time_profile.py) and prints, per run and as the median over runs, the
main thread's time up to the first window frame by frame of ours, by leaf
frame and binary, and by gap between marks (LAUNCH-PROFILE lines; the run's
`time_profile` in --json). The profiler costs those runs some time: compare
their marks only with other profiled runs.

Several tags run interleaved (A run 1, B run 1, A run 2, ...), so machine
load affects them alike. Prints the load average and, per tag and mode, one
row per mark: median and max ms since process start, and the median gap from
the previous row. Kills only processes started from the tag's DerivedData.
"""
from __future__ import annotations
import argparse
import glob
import json
import os
import plistlib
import re
import shutil
import select
import signal
import statistics
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
# The shared launch helper's socket paths and session check (bench_launch.py). Not its bench env: this bench times
# the launch itself, with the agent pane's real handshake and the account's Chief, as a person's launch runs.
from bench_launch import account_home, finder_limits, limits_line, require_gui_session, socket_candidates  # noqa: E402
import launch_time_profile  # noqa: E402

DERIVED = os.path.expanduser("~/Library/Developer/Xcode/DerivedData")
FINAL_MARK = "first_terminal_frame"
# The reopen number (#31621): every visible terminal's saved frame shown, the last pane's time.
VISIBLE_MARK = "launch.visible_terminals_drawn"
VISIBLE_GRACE_S = 1.5
# The agent chat drew its first frame after its handshake (`pane.painted`, AgentPaneModel.respond): sent on both agent
# page hosts. Not agent_pane.handshake_end: only the pane's own WebKit host (AgentPaneBridge) marks that, and every new
# agent tab is on the shared page host (AgentPageProvider) since AgentPaneTunables.chromium went on (69a51bf63bed), so
# the seeded chat "never loaded" and --profile realistic measured terminals only.
AGENT_MARK = "agent_pane.painted"
# A seeding launch may build its state once the daemon's first tree is in: a fresh profile (after reset_state) shows
# the first-run page, which draws no terminal and no agent page, so neither content mark ever comes there.
SEED_READY = [FINAL_MARK, AGENT_MARK, "daemon.first_tree_applied"]

# Rows in launch order; a mark a build does not emit is left out.
MARKS = [
    ("main_start", "process start -> main()"),
    ("main.warmup_started", "main: launch warm-up started"),
    ("main.prestart", "main: daemon prestart"),
    ("main.nsapp", "main: NSApp and delegate"),
    ("main.run", "main: run()"),
    ("did_finish_launching_start", "AppKit ready (applicationDidFinishLaunching)"),
    ("dfl.settings_read", "dfl: settings read"),
    ("dfl.theme", "dfl: Ghostty runtime and theme"),
    ("services.crash_reporting", "services: crash reporting"),
    ("services.cache", "services: cloud, feed, ssh, tab cache"),
    ("services.windows", "services: window manager"),
    ("services.palette_updater", "services: palette, update sheet"),
    ("dfl.services", "dfl: services"),
    ("dfl.app_actions", "dfl: AppActions.bind"),
    ("dfl.bind", "dfl: actions bound"),
    ("dfl.settings", "dfl: settings and control"),
    ("dfl.menu", "dfl: main menu"),
    ("daemon.binary_resolved", "daemon binary resolved"),
    ("launch_snapshot_applied", "cached layout applied (launch snapshot)"),
    ("dfl.daemon_cloud_updater", "dfl: daemon, cloud, updater"),
    ("dfl.first_window_hooks", "dfl: first window hooks"),
    ("dfl.home_history", "dfl: home, bookmarks, history"),
    ("launch_snapshot_shown", "cached layout window made"),
    ("workspace_content_shown", "workspace content shown (its panes mounted)"),
    ("dfl.windows", "dfl: windows restored"),
    ("did_finish_launching_end", "applicationDidFinishLaunching end"),
    ("first_window_frame_committed", "first window frame committed"),
    ("launch.non_paint_services", "non-paint services started (updater, ssh, reach)"),
    ("launch.post_frame_feeds", "acpmux-backed feeds started"),
    ("launch.post_window_warmups", "warm-ups started (Chromium, agent tab import)"),
    ("launch.background_released", "background work released: the open workspace is live"),
    ("launch.background_released_by_backstop", "background work released by its backstop"),
    ("launch.background_released_by_input", "background work released by a key or click"),
    ("launch.agent_page_warmup", "agent page WebKit warm-up started"),
    ("daemon.connect_start", "first connect attempt"),
    ("daemon.status_start", "server status spawn"),
    ("daemon.status_end", "server status exit"),
    ("daemon.login_env_start", "login env wait (cold)"),
    ("daemon.login_env_end", "login env ready (cold)"),
    ("daemon.ensure_start", "server ensure spawn (cold)"),
    ("daemon.ensure_end", "daemon ready (cold)"),
    ("daemon.endpoint_resolved", "endpoint resolved"),
    ("daemon.socket_connected", "control socket connected"),
    ("daemon.identify_end", "identify answered"),
    ("daemon.handshake_end", "handshake done (client info, subscribe)"),
    ("daemon_connected", "connection published"),
    ("daemon.snapshot_start", "snapshot requested"),
    ("daemon.snapshot_end", "snapshot received"),
    ("daemon.first_tree_applied", "first live tree applied"),
    ("daemon_snapshot_loaded", "windows restored from live tree"),
    ("first_terminal_surface_created", "first Ghostty surface"),
    ("terminal.attach_start", "first terminal attach started"),
    ("terminal.attach_end", "first terminal attached (replay)"),
    ("first_terminal_content", "first terminal content decoded"),
    ("first_terminal_content_applied", "first content in a surface"),
    (FINAL_MARK, "first live terminal frame"),
    ("sidebar_rows_shown", "sidebar rows shown"),
    ("reveal.sidebar", "sidebar revealed"),
    ("reveal.tabs", "tab strips revealed"),
    ("reveal.pane", "pane content revealed"),
    ("reveal.home", "Home revealed"),
    ("agent_pane.view_created", "first agent pane view made"),
    ("agent_pane.page_loaded", "agent page loaded (didFinish)"),
    ("agent_pane.handshake_start", "agent page asked for its handshake"),
    ("agent_pane.handshake_end", "agent pane handshake answered (pane's own host only)"),
    (AGENT_MARK, "agent chat drew its first frame"),
    # The last quit's pane images, read off the main thread from main() (slice c): a `missed` row means a pane
    # asked before its read ended and showed its placeholder.
    ("agent_pane.launch_images_read", "saved agent pages read and decoded"),
    ("agent_pane.launch_image_missed", "an agent pane asked before its read ended"),
    ("agent_pane.launch_image_shown", "an agent pane's saved page shown"),
    ("terminal.launch_frames_read", "saved terminal frames read and decoded"),
    ("terminal.launch_frame_missed", "a terminal asked before its read ended"),
    ("terminal.launch_frame_shown", "the FIRST terminal's saved frame shown (not the launch number)"),
    # The launch number: the LAST terminal of the first window frame to show its saved frame (max over panes).
    ("launch.visible_terminals_drawn", "every visible terminal's saved frame shown (the last pane)"),
]
REALISTIC_WORKSPACES = 24
# Launch work that must start only after the first window frame (perf-launch-memory): checked
# with --order, and always in budget mode (any --budget, as the CI launch gate runs).
LAUNCH_ORDER = [
    "first_window_frame_committed<launch.non_paint_services",
    "first_window_frame_committed<launch.post_frame_feeds",
    "first_window_frame_committed<launch.post_window_warmups",
    "first_window_frame_committed<launch.agent_page_warmup",
]

# Apps given with --app, by tag; other tags are DerivedData builds.
APPS = {}


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    import select
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


def app_tag(path):
    """The tag of a staged `cmux DEV <tag>.app` (LaunchIdentity.taggedAppName)."""
    name = os.path.basename(os.path.normpath(path))
    match = re.fullmatch(r"cmux DEV (.+)\.app", name)
    if not match:
        raise SystemExit(f"{path}: expected a `cmux DEV <tag>.app` bundle")
    return re.sub(r"[^a-z0-9-]", "-", match.group(1).lower())


def bundle_root(tag):
    """The path every process of the tag starts from, as a pgrep pattern."""
    if tag in APPS:
        # /tmp is /private/tmp: a process may show either spelling.
        path = re.sub(r"([.^$*+?()\[\]{}|\\])", r"\\\1", APPS[tag].removeprefix("/private"))
        return f"(/private)?{path}" if path.startswith("/tmp/") else path
    return f"DerivedData/cmux-{tag}/Build/Products/Debug/cmux DEV"


def app_binary(tag):
    if tag in APPS:
        # A Release build names its executable differently; the bundle says which.
        with open(os.path.join(APPS[tag], "Contents/Info.plist"), "rb") as info:
            return os.path.join(APPS[tag], "Contents/MacOS", plistlib.load(info)["CFBundleExecutable"])
    matches = glob.glob(f"{DERIVED}/cmux-{tag}/Build/Products/Debug/cmux DEV*.app/Contents/MacOS/cmux DEV")
    if not matches:
        raise SystemExit(f"no tagged app for {tag} under {DERIVED}/cmux-{tag}")
    return matches[0]


def bundle_path(tag):
    """The tag's .app bundle (the folder three levels above its binary)."""
    return os.path.dirname(os.path.dirname(os.path.dirname(app_binary(tag))))


def front_app(launch):
    """Whether the launched app is the frontmost app now: LaunchServices' front app (`lsappinfo front`, its pid) and
    the app's own `NSApp.isActive` (`debug.focus` app_active). The raw lsappinfo output is kept for a failed parse."""
    row = {"app_pid": launch.pid}
    try:
        asn = subprocess.run(["/usr/bin/lsappinfo", "front"], capture_output=True, text=True, timeout=5)
        info = subprocess.run(["/usr/bin/lsappinfo", "info", "-only", "pid", asn.stdout.strip()],
                              capture_output=True, text=True, timeout=5)
        match = re.search(r'"?pid"?\s*=\s*(\d+)', info.stdout)
        row["front_pid"] = int(match.group(1)) if match else None
        if row["front_pid"] is None:
            row["lsappinfo"] = {"front": (asn.stdout + asn.stderr)[:200], "info": (info.stdout + info.stderr)[:200]}
    except (OSError, subprocess.SubprocessError) as error:
        row["front_pid"] = None
        row["lsappinfo"] = {"error": str(error)[:200]}
    try:
        focus = app_client(launch.tag, timeout=5).call("debug.focus").get("result") or {}
        row["app_active"] = focus.get("app_active")
    except (OSError, ValueError, SystemExit) as error:
        row["app_active"] = None
        row["focus_error"] = str(error)[:200]
    row["front"] = row["front_pid"] is not None and row["front_pid"] == launch.pid
    return row


_DEFAULT_SUBPROCESS_RUN = subprocess.run
_CLK_TCK = float(os.sysconf("SC_CLK_TCK")) if hasattr(os, "sysconf") else 100.0


def _linux_user_commands(uid: int | None = None, proc: str = "/proc") -> list[tuple[int, str]]:
    want_uid = os.getuid() if uid is None else uid
    rows: list[tuple[int, str]] = []
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                try:
                    if entry.stat(follow_symlinks=False).st_uid != want_uid:
                        continue
                    with open(f"{proc}/{name}/cmdline", "rb") as fh:
                        raw = fh.read()
                except OSError:
                    continue
                if raw:
                    cmd = raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", "replace")
                    if cmd:
                        rows.append((int(name), cmd))
    except OSError:
        return []
    return rows


def _linux_process_start_wall(pid: int, now: float, proc: str = "/proc") -> float | None:
    try:
        with open(f"{proc}/uptime", "r", encoding="ascii") as fh:
            uptime = float(fh.read().split()[0])
        with open(f"{proc}/{pid}/stat", "rb") as fh:
            raw = fh.read()
    except (OSError, ValueError, IndexError):
        return None
    rparen = raw.rfind(b")")
    if rparen < 0:
        return None
    fields = raw[rparen + 2:].split()
    if len(fields) < 20:
        return None
    try:
        start_ticks = int(fields[19])
    except ValueError:
        return None
    elapsed = max(0.0, uptime - (start_ticks / _CLK_TCK))
    return now - int(elapsed)


def pgrep(pattern):
    """Pids of THIS user's processes whose command matches (pgrep -U: another account's process of the same tag on a
    shared mini is never selected, signalled or counted)."""
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        me = os.getpid()
        rx = re.compile(pattern)
        return [pid for pid, cmd in _linux_user_commands() if pid != me and rx.search(cmd)]
    out = subprocess.run(["pgrep", "-U", str(os.getuid()), "-f", pattern], capture_output=True, text=True, timeout=10).stdout
    return [int(p) for p in out.split() if int(p) != os.getpid()]


def tag_pids(tag):
    """The tag's app, daemon and terminal hosts (started from its bundle)."""
    return pgrep(bundle_root(tag))


def tag_daemon_pids(tag):
    """The tag's daemons and helpers from ANY copy of its app (lead 2026-11-01): a fleet step runs a fresh copy at a
    new path, and the cmux-tui and acpmux daemons of an earlier copy, step or commit of the same tag outlive their app.
    Matches `cmux DEV <tag>.app/Contents/Resources/bin/` in any folder ("cmux DEV " and ".app/" anchor the tag, so
    "split" never selects "split-spring"), this user's processes only. An app (Contents/MacOS) of another copy is never
    selected: other_copy_apps() reports it and the run refuses."""
    name = re.escape(f"cmux DEV {tag}.app/Contents/Resources/bin/")
    return sorted(set(pgrep(name)) | {p for p in tag_pids(tag) if p not in app_pids(tag)})


def other_copy_apps(tag):
    """Pids of a running app of ANOTHER copy of the tag (another step's or owner's): stopping it would end someone's
    measurement, so the run refuses and names it instead."""
    mine = set(app_pids(tag))
    return sorted(set(pgrep(re.escape(f"cmux DEV {tag}.app/Contents/MacOS/"))) - mine)


def stop_for_arm(tag):
    """Rule (c): before an arm, no owner, daemon or host of the tag from any copy is left (any mode). Refuses when
    another copy's app runs."""
    others = other_copy_apps(tag)
    if others:
        raise SystemExit(f"tag {tag}: another copy's app runs (pids {others}); refusing to measure beside it")
    stop(tag_daemon_pids(tag))
    end_tag_hosts(tag)


def end_tag_hosts(tag):
    """Ends the tag's terminal hosts and holders, which run from host-exe copies outside the bundle so no bundle path
    matches them: tag_teardown's own matching (--owner bundle id, the tag's host roots), with the tag's daemon state root
    added so hosts whose daemon is already gone are still found. A cold arm then starts with no host of another build."""
    try:
        from tag_teardown import TagTeardown  # noqa: E402
        td = TagTeardown(os.path.dirname(os.path.dirname(os.path.dirname(app_binary(tag)))), log=lambda line: None)
        td.state_roots.add(os.path.join(app_support_tag(tag), "tui"))
        hosts = [pid for pid, command in td.processes() if is_host_command(command)]
        stop(hosts)
    except (ImportError, OSError, AttributeError, TypeError, ValueError, SystemExit) as error:
        print(f"  {tag}: could not end the terminal hosts ({error})", file=sys.stderr)


def is_host_command(command):
    """A terminal host, holder or agent host command line."""
    padded = f" {command} "
    first = os.path.basename(command.split()[0]) if command.split() else ""
    return any(word in padded for word in (" __terminal-host", " __holder ", " __agent-host")) or first == "cmux-holder"


def app_pids(tag):
    return pgrep(f"{bundle_root(tag)}.*/Contents/MacOS/")


# A process of the tag that is still alive LINGER_LIMIT_S after the app's own quit is a finding, not harness noise
# (coordinator 2026-10-31: the same class as the orphan-daemon P0). The bench reports every such process, then waits
# for it, and never ends it itself: a run that has to wait says so in the report (`linger`), so it cannot be hidden.
LINGER_LIMIT_S = 10.0
LINGER_WAIT_S = 60.0


def process_rows(pids):
    """[{pid, ppid, cpu, etime, command}] of the live pids (ps); a pid that exited is left out."""
    if not pids:
        return []
    out = subprocess.run(["ps", "-o", "pid=,ppid=,%cpu=,etime=,command=", "-p", ",".join(map(str, pids))],
                         capture_output=True, text=True).stdout
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 4)
        if len(parts) == 5 and parts[0].isdigit():
            rows.append({"pid": int(parts[0]), "ppid": int(parts[1]), "cpu": float(parts[2]), "etime": parts[3],
                         "command": parts[4][:240]})
    return rows


def helper_pids(tag):
    """This copy's helpers under Contents/Resources/bin/ (acpmux, cmux-browser-host, the cmux-tui daemon, the Chief)."""
    return pgrep(f"{bundle_root(tag)}.*/Contents/Resources/bin/")


def helper_name(command):
    """The executable under Contents/Resources/bin/ that `command` runs ("acpmux", "cmux-tui"), or ""."""
    match = re.search(r"/Contents/Resources/bin/([^/\s]+)", command)
    return match.group(1) if match else ""


def helper_args(command):
    """The words after the helper's executable in `command` (["--headless", ...]), or []."""
    match = re.search(r"/Contents/Resources/bin/[^/\s]+(.*)$", command)
    return match.group(1).split() if match else []


def kept_role(row, parent, grandparent):
    """Why a helper may outlive the app's quit (plans/cmux-next/quit-persistence.md, a quit that keeps sessions), or
    None when it must end soon after the app: the cmux-tui daemon keeps the terminals, its screen-detection plugin ends
    with it, and the Chief's brain host with its own acpmux outlives the app by design (HomeBrainHost.swift). The app's
    own acpmux and browser host are not here: idle, they end after the quit (#30090); a turn the bench never starts
    would keep acpmux."""
    name, args = helper_name(row["command"]), helper_args(row["command"])
    up = helper_name(parent["command"]) if parent else ""
    upper = helper_name(grandparent["command"]) if grandparent else ""
    # The session owner starts `cmux-tui --headless ...` (cmux-tui local_owner.rs). An SSH or Cloud link
    # (`cmux-tui remote connect ... --headless --exit-with-parent`) must end with the app: it is not kept.
    if name == "cmux-tui" and args[:1] == ["--headless"] and "--exit-with-parent" not in args:
        return "cmux-tui daemon (kept terminals)"
    if name == "cmux-agent-screen-detection" and up == "cmux-tui":
        return "screen-detection plugin of the kept cmux-tui daemon"
    # The brain host is `optchat-chief host ...` (HomeBrainHost.swift); a one-shot command ends by itself.
    if name == "optchat-chief" and args[:1] == ["host"]:
        return "Chief brain host"
    if name == "acpmux" and (up == "optchat-chief" or (up == "acpmux" and upper == "optchat-chief")):
        return "the Chief's acpmux"
    return None


def watched_pids(tag):
    """What the linger probe follows: the app and its CEF helpers (Contents/MacOS/) and the bundle's helpers."""
    return sorted(set(app_pids(tag)) | set(helper_pids(tag)))


def watch_linger(tag, quit_at):
    """After the app's quit: every process of the bundle with /Contents/MacOS/ (the app, its CEF helpers) or under
    Contents/Resources/bin/ (acpmux, cmux-browser-host and the other helpers), each one's exit time after the quit, and
    the ones alive past LINGER_LIMIT_S. A documented survivor (``kept_role``) is listed under `kept` and not waited
    for. Waits up to LINGER_WAIT_S; ends nothing. Returns the report (also printed as one BENCH-LINGER line)."""
    rows = process_rows(watched_pids(tag))
    by_pid = {r["pid"]: r for r in rows}
    missing = sorted({r["ppid"] for r in rows if r["ppid"] not in by_pid})
    by_pid.update({r["pid"]: r for r in process_rows(missing)})
    missing = sorted({by_pid[r["ppid"]]["ppid"] for r in rows if r["ppid"] in by_pid} - set(by_pid))
    by_pid.update({r["pid"]: r for r in process_rows(missing)})
    first, kept = [], []
    for row in rows:
        parent = by_pid.get(row["ppid"])
        role = kept_role(row, parent, by_pid.get(parent["ppid"]) if parent else None)
        if role:
            kept.append({**row, "role": role})
        else:
            first.append(row)
    exits, start = {}, {r["pid"]: r for r in first}
    deadline = quit_at + LINGER_WAIT_S
    while True:
        live = set(watched_pids(tag))
        now = time.monotonic()
        for pid in start:
            if pid not in live and pid not in exits:
                exits[pid] = round(now - quit_at, 2)
        if not (live & set(start)) or now >= deadline:
            break
        time.sleep(0.25)  # bench: a process list read, bounded by the deadline
    still = process_rows(sorted(set(watched_pids(tag)) & set(start)))
    report = {"at_quit": first, "exit_s": exits, "past_limit": [p for p, s in exits.items() if s > LINGER_LIMIT_S],
              "still_running_after_s": LINGER_WAIT_S if still else None, "still": still, "kept": kept}
    print("BENCH-LINGER " + json.dumps(report), flush=True)
    for row in still:
        print(f"  LINGER: {row['pid']} ppid {row['ppid']} cpu {row['cpu']} % up {row['etime']}: {row['command']}",
              flush=True)
    for row in kept:
        print(f"  KEPT: {row['pid']} ({row['role']}): {row['command']}", flush=True)
    return report


def wait_exit(pids, timeout):
    """Blocks until every pid exited (kqueue NOTE_EXIT) or the timeout passes."""
    queue = select.kqueue()
    live = set()
    for pid in pids:
        try:
            queue.control([select.kevent(pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                                         select.KQ_NOTE_EXIT)], 0, 0)
            live.add(pid)
        except (ProcessLookupError, OSError):
            pass  # already gone
    deadline = time.monotonic() + timeout
    while live:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        for event in queue.control(None, len(live), remaining):
            live.discard(event.ident)
    queue.close()
    return not live


def stop(pids, timeout=10):
    """TERM, then KILL, each pid; a pid that exited or belongs to another user is skipped, never fatal."""
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except (ProcessLookupError, PermissionError):
            pass
    if not wait_exit(pids, timeout):
        for pid in pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        wait_exit(pids, 5)


class Launch:
    """One app process whose launch marks arrive on a pipe."""

    def __init__(self, tag, scratch, extra_env=None, active=False):
        """`active`: launch through LaunchServices (`open`), as a Dock click does, so the app is the active app with
        its window in front (#32552 follow-up); the marks come on a FIFO (`CMUX_NEXT_LAUNCH_MARKS_PATH`). Otherwise the
        bench spawns the binary with no activation (`CMUX_NEXT_NO_ACTIVATE`) and passes a pipe."""
        self.tag = tag
        self.active = active
        self.hold_fd = None
        env = {
            "HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            **({} if active else {"CMUX_NEXT_NO_ACTIVATE": "1"}), "CMUX_NEXT_SOCKET_MODE": "automation",
            # "test" placement puts every window at the agent test size on the last screen, in front, and ignores the
            # saved frame; "restore" lets the app reopen each window at its saved frame (#32493). With no activation
            # the restored window is ordered behind, never key (WindowActivation); it still draws (automation launch).
            **({"CMUX_NEXT_TEST_WINDOW_SCREEN": "last"} if WINDOW_PLACEMENT == "test" and not active else {}),
            "CMUX_NEXT_CONFIG_FILE": os.path.join(scratch, "cmux.json"),
            **({"CMUX_NEXT_HANG_THRESHOLD_MS": str(HANG_THRESHOLD_MS)} if HANG_THRESHOLD_MS else {}),
            **(extra_env or {}),
        }
        if active:
            fifo = os.path.join(scratch, f"launch-marks-{time.monotonic_ns()}.fifo")
            os.mkfifo(fifo, 0o600)
            read_fd = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
            # The bench holds a writer too, so the reader sees no end of file before the app opens its end, nor
            # between the app's exit and the drain in quit().
            self.hold_fd = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
            env["CMUX_NEXT_LAUNCH_MARKS_PATH"] = fifo
            # -n: always a new instance, so the environment applies (an `open` of a running one only activates it).
            command = ["/usr/bin/open", "-n", "-a", bundle_path(tag)] + [arg for key, value in env.items()
                                                                        for arg in ("--env", f"{key}={value}")]
            self.known_pids = set(app_pids(tag))
            try:
                # LaunchServices gives the app launchd's limits, as a Finder or Dock launch. Popen, not run: the
                # marks get their arrival times while `open` is still returning.
                self.spawned_at = time.monotonic()
                self.opener = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                self.popen_returned_at = time.monotonic()
            except OSError:
                os.close(read_fd)
                os.close(self.hold_fd)
                raise
            self.process = None
            print("bench-startup: app launched through LaunchServices (active)", file=sys.stderr, flush=True)
        else:
            read_fd, write_fd = os.pipe()
            env["CMUX_NEXT_LAUNCH_MARKS_FD"] = str(write_fd)
            with finder_limits() as changed:  # the limits a Finder launch gets (bench_launch.py, Resource limits)
                # The bench's own clock (pre-main gap owner, STATUS 1800): the app's marks count from the kernel's
                # p_starttime, so the time before Popen and the arrival of each mark are kept too. main_start's
                # arrival minus spawned_at is the spawn-to-main time this process saw, independent of p_starttime.
                self.spawned_at = time.monotonic()
                self.process = subprocess.Popen([app_binary(tag)], env=env, stdout=subprocess.DEVNULL,
                                                stderr=subprocess.DEVNULL, start_new_session=True, pass_fds=(write_fd,))
                self.popen_returned_at = time.monotonic()
            print(f"bench-startup: app limits {limits_line(changed)}", file=sys.stderr, flush=True)
            os.close(write_fd)
        self.read_fd = read_fd
        self.buffer = b""
        self.marks = {}
        self.arrived = {}  # mark -> ms after spawned_at when its line arrived on the pipe (the bench's clock)
        self._pid = self.process.pid if self.process else None
        if self.process is not None:
            self.known_pids = set()
            self.opener = None

    @property
    def pid(self):
        """The app's pid: the spawned child, or (active) the new process of the app's own executable that
        LaunchServices started (never a CEF helper, nor one that ran before this launch)."""
        if self._pid is None:
            binary = app_binary(self.tag)
            # /tmp is /private/tmp: the process may show either spelling (as bundle_root).
            path = re.escape(binary.removeprefix("/private"))
            pattern = f"^(/private)?{path}$" if binary.removeprefix("/private").startswith("/tmp/") else f"^{path}$"
            fresh = [pid for pid in pgrep(pattern) if pid not in self.known_pids]
            self._pid = max(fresh) if fresh else None
        return self._pid

    def alive(self):
        """Whether the launched app still runs (an active launch has no child to wait on)."""
        if self.process is not None:
            return self.process.poll() is None
        pid = self.pid
        if pid is None:
            return not (self.opener.poll() not in (None, 0))
        try:
            os.kill(pid, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True

    def wait_for(self, mark, timeout, any_of=False):
        """Reads marks until `mark` (or every mark of a list; with `any_of`,
        one of them) arrived, the app exits (EOF) or the timeout."""
        wanted = [mark] if isinstance(mark, str) else list(mark)
        landed = any if any_of else all
        deadline = time.monotonic() + timeout
        while not landed(name in self.marks for name in wanted):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return False
            # An active launch's FIFO has the bench's own writer: no end of file at a crash, so its pid is checked.
            watching = getattr(self, "hold_fd", None) is not None  # a Launch built without __init__ (tests) has none
            ready = _readable([self.read_fd], min(remaining, 0.5) if watching else remaining)
            if not ready:
                if watching and time.monotonic() < deadline and self.alive():
                    continue
                return False
            chunk = os.read(self.read_fd, 65536)
            if not chunk:
                return False
            self.buffer += chunk
            *lines, self.buffer = self.buffer.split(b"\n")
            for line in lines:
                name, _, ms = line.decode().partition(" ")
                if name and ms:
                    if name not in self.marks:
                        self.arrived.setdefault(name, round((time.monotonic() - self.spawned_at) * 1000, 1))
                    self.marks.setdefault(name, float(ms))
        return True

    def quit(self):
        """Quits the app only; the daemon keeps running (keep sessions). The marks the quit writes (`quit.*`, each
        terminal's frame save) are read until the app closes the pipe, into `quit_marks`, never into `marks`."""
        launched = set(self.marks)
        deadline = time.monotonic() + 20  # one limit for the quit, as stop(timeout=20) had
        pid = self.pid
        if pid:
            try:
                os.kill(pid, signal.SIGTERM)
            except (ProcessLookupError, PermissionError):
                pass
        if self.hold_fd is not None:
            # Active launch: the bench's own writer keeps the FIFO open, so the app's exit is the process's.
            if pid:
                wait_exit([pid], 20)
            os.close(self.hold_fd)
            self.hold_fd = None
            self.wait_for("bench.never", 2)  # bench: drains the quit's marks to end of file
        else:
            self.wait_for("bench.never", 20)  # bench: reads the quit's marks until the app exits (EOF) or 20 s
        os.close(self.read_fd)
        if pid and not wait_exit([pid], max(0.0, deadline - time.monotonic())):
            try:
                os.kill(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            wait_exit([pid], 5)
        if self.process:
            self.process.wait()
        if self.opener is not None:
            try:
                self.opener.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.opener.kill()
        self.quit_marks = {name: self.marks.pop(name) for name in set(self.marks) - launched}
        for name in self.quit_marks:
            self.arrived.pop(name, None)


RUN_TAGS = []
NOT_RUN_EXIT = 3  # every run of some tag and mode was served by processes of another build
# tag -> wall time of the step's first measured launch of the tag (the warm and restart modes' daemon floor).
STEP_STARTED_WALL = {}
# --focus: the realistic profile's focused pane at quit ("agent" or "terminal").
SEED_FOCUS = "agent"
# --chat-pane: with --focus terminal, the chat's pane (first or last).
SEED_CHAT_PANE = "last"
# The realistic profile's chat: a session on the acpmux test agent (idle_cost_agent.py, as bench_memory's FakeChats
# make one) with its first turn answered, opened as a tab of the focused pane. A New Agent Chat chat has no session
# until a person sends in it: it is a New Tab page, which marks agent_pane.newtab_painted, so the seeding launch
# waited for AGENT_MARK in vain, wrote "terminals" and every measured relaunch had no chat row (launch-chat, 10 of 10
# runs on the measure Macs, 2026-11-19). SEED_CHAT_KIND goes in the seeded marker: a tag seeded the old way seeds again.
SEED_CHAT_ACTION = "agent.openSessionTab"
SEED_CHAT_KIND = "session"
SEED_CHAT_TEXT = "launch bench chat: what restores after a relaunch"
# --hidden-screens: the realistic profile's shown workspace gets this many more screens, each a split of two
# terminals, that are hidden at quit (its first screen shows). 0, the default, seeds the profile as before.
HIDDEN_SCREENS = 0
# --hangs: main-thread stalls over this many ms are recorded with stacks (debug.hangs).
HANG_THRESHOLD_MS = None
# --time-profile: each measured launch runs under Instruments' Time Profiler (launch_time_profile.py); its main thread
# by frame and by gap between marks goes in the run's `time_profile`, the median over runs is printed at the end.
TIME_PROFILE = False
# --window-placement: "test" (the agent test window, the saved frame ignored) or "restore" (the app's own restore).
WINDOW_PLACEMENT = "test"
# --new-session-each-run: STRESS builds a new session before every measured launch (the first relaunch after it).
NEW_SESSION_EACH_RUN = False
# --fresh-copy: before each measured cold launch, the --app bundle is deleted and copied again from PRISTINE[tag].
FRESH_COPY = False
PRISTINE = {}
# --ready-mark: marks waited for (up to the launch's timeout) after the first content mark.
READY_MARKS = []
# --activation: "active" launches the measured app through LaunchServices, frontmost and active as a person's launch;
# "inactive" spawns it with no activation (behind, not key).
ACTIVATION = "inactive"


def app_support_tag(tag):
    """The tag's folder under Application Support, where the app keeps its saved session and its daemon's state
    (BuildIdentity: CMUX_TUI_STATE_DIR = <this>/tui). The app resolves it from the password database's home
    (FileManager.homeDirectoryForCurrentUser), not from $HOME, which a fleet step points at its own folder; the same
    root as bench_launch.BenchApp.state_root (BENCH_LAUNCH_STATE_BASE overrides both): NEXT's own cmux-next/tags/<tag>,
    or cmux/tags/<tag> while only a build from before that folder has run."""
    roots = app_support_tags(tag)
    return next((root for root in roots if os.path.lexists(root)), roots[0])


def app_support_tags(tag):
    """Both places of the tag's folder, NEXT's own first (bench_launch.tag_state_roots, from this module's
    account_home)."""
    base = os.environ.get("BENCH_LAUNCH_STATE_BASE")
    if base:
        return [os.path.join(base, "tags", tag)]
    support = os.path.join(account_home(), "Library/Application Support")
    return [os.path.join(support, "cmux-next/tags", tag), os.path.join(support, "cmux/tags", tag)]


def state_directories(tag):
    """Where a tagged build keeps its sessions: daemon state and the sidebar
    snapshot, agent sessions (acpmux), Home's memory."""
    # The app resolves every one of these from the password database's home (FileManager.homeDirectoryForCurrentUser:
    # AcpmuxEnvironment+Resolve.swift for ~/.acpmux, HomeService+ChiefMigration.swift for ~/.cmux/mux), not from $HOME,
    # which a fleet step points at its own folder.
    home = account_home()
    return [app_support_tag(tag),
            os.path.join(home, ".acpmux/builds", "com.cmuxterm.app.debug." + re.sub(r"[^a-z0-9]+", ".", tag.lower()).strip(".")),
            # a copy of an untagged build named "cmux DEV <tag>.app" (its tag comes from the name)
            os.path.join(home, ".acpmux/builds", "com.cmuxterm.app.debug--" + re.sub(r"[^a-z0-9]+", "-", tag.lower()).strip("-")), os.path.join(home, ".cmux/mux/tags", tag)]


def daemon_verdict(app_bundle, daemons, spawned_wall, bundle_builds=None):
    """Whether the daemons that served one measured launch are the build under test (measurement validity, lead
    2026-11-01: the cmux-tui and acpmux daemons outlive the app, so a launch can attach to the daemon of an earlier
    step, another copy or another commit). `daemons`: [{"name", "pid", "exe", "build_id", "started_wall"}] as read by
    read_daemons(). A round is "run" only when each daemon it found runs a binary inside `app_bundle` and started at or
    after this launch's spawn, and (bundle_builds: {"cmux-tui": id, "acpmux": id} of the bundle's own binaries) reports
    that build; else "not_run" with the reasons. A launch that found no daemon is "not_run" too: the
    build of the daemon that served it is unknown. Returns {"verdict", "reasons", "daemons"}."""
    bundle = os.path.realpath(app_bundle).rstrip("/") + "/"
    hashes = bundle_binary_hashes(app_bundle)
    reasons = []
    for d in daemons:
        exe = os.path.realpath(d["exe"]) if d.get("exe") else ""
        if not exe:
            reasons.append(f"{d['name']} pid {d.get('pid')}: binary unknown")
        elif not (exe.startswith(bundle) or host_exe_hash(exe) in hashes):
            reasons.append(f"{d['name']} pid {d.get('pid')} runs {exe}, not a binary of the app under test {bundle}")
        # Hosts are judged by binary only: restart adopts hosts on purpose and warm keeps the prime's (review of
        # #29878); a host of another build still fails on its binary above.
        if d["name"] in ("cmux-tui", "acpmux") and d.get("started_wall") is not None and spawned_wall is not None \
                and d["started_wall"] < spawned_wall - 1.0:
            reasons.append(f"{d['name']} pid {d.get('pid')} started {spawned_wall - d['started_wall']:.1f} s before "
                           "this launch: a daemon left from an earlier launch")
    builds = bundle_builds or {}
    for d in daemons:
        want = builds.get(d["name"])
        if want and d.get("build_id") and d["build_id"] != want:
            reasons.append(f"{d['name']} pid {d.get('pid')} reports build {d['build_id']}, the app under test has {want}")
    if not any(d["name"] == "cmux-tui" for d in daemons):
        reasons.append("no cmux-tui owner answered identify: the daemon's build is unknown")
    return {"verdict": "not_run" if reasons else "run", "reasons": reasons, "daemons": daemons}


# The bundle's binaries a terminal host, holder or agent host may run (host_exe.rs: a host runs from
# <host-exe root>/<sha256 of the bundle's file>/<name>, outside the bundle; acpmux agent hosts run the bundle's acpmux).
HOST_BINARIES = ("cmux-tui", "cmux-tui-host", "cmux-holder", "acpmux")
HOST_EXE_RE = re.compile(r"/host-exe/([0-9a-f]{64})/[^/]+$")


def host_exe_hash(exe):
    """The <sha256> of a content-addressed host copy's path, or None for any other path."""
    found = HOST_EXE_RE.search(exe or "")
    return found.group(1) if found else None


def bundle_binary_hashes(app_bundle):
    """SHA-256 of each host binary of the app under test (the names host_exe.rs copies), as hex."""
    import hashlib
    out = set()
    for name in HOST_BINARIES:
        path = os.path.join(app_bundle, "Contents/Resources/bin", name)
        try:
            digest = hashlib.sha256()
            with open(path, "rb") as f:
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    digest.update(chunk)
            out.add(digest.hexdigest())
        except OSError:
            continue
    return out


def process_start_wall(pid):
    """A process's start time (seconds since the epoch): now minus its elapsed time (`ps -o etime`: [[dd-]hh:]mm:ss,
    no time zone, so a daylight-saving change cannot shift it), or None."""
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        return _linux_process_start_wall(int(pid), time.time())
    out = subprocess.run(["ps", "-o", "etime=", "-p", str(pid)], capture_output=True, text=True, timeout=10).stdout.strip()
    return wall_from_etime(out, time.time())


def wall_from_etime(etime, now):
    """Wall time a process started from its `ps -o etime` text; None when it is not that form."""
    days, _, rest = etime.strip().rpartition("-")
    parts = rest.split(":")
    try:
        if not 2 <= len(parts) <= 3:
            return None
        nums = [int(x) for x in parts]
        seconds = nums[-1] + 60 * nums[-2] + (3600 * nums[0] if len(nums) == 3 else 0) + 86400 * (int(days) if days else 0)
    except ValueError:
        return None
    return now - seconds


def process_exe(pid):
    """A process's real exec path (sysctl KERN_PROCARGS2's first word; argv[0], which `ps -o comm` shows, can be
    anything), or "" when it cannot be read."""
    try:
        import ctypes
        libc = ctypes.CDLL(None, use_errno=True)
        size = ctypes.c_int(0)
        length = ctypes.c_size_t(ctypes.sizeof(size))
        if libc.sysctl((ctypes.c_int * 2)(1, 8), 2, ctypes.byref(size), ctypes.byref(length), None, 0) != 0:
            return ""
        buffer = ctypes.create_string_buffer(size.value)
        length = ctypes.c_size_t(size.value)
        if libc.sysctl((ctypes.c_int * 3)(1, 49, int(pid)), 3, buffer, ctypes.byref(length), None, 0) != 0:
            return ""
        return os.fsdecode(buffer.raw[4:length.value].split(b"\0", 1)[0])
    except (OSError, AttributeError, ValueError):
        return ""


def bundle_daemon_builds(app_bundle):
    """The build ids the bundle's own binaries report, with no daemon: cmux-tui `--version --json` "build_identity" (its
    daemon's identify "build_id") and acpmux `--version` "acpmux <ver> (<build>)" (its daemon's status "build",
    hub::BUILD). {} entries are missing when a binary cannot be asked."""
    out = {}
    bin_dir = os.path.join(app_bundle, "Contents/Resources/bin")
    try:
        text = subprocess.run([os.path.join(bin_dir, "cmux-tui"), "--version", "--json"], capture_output=True,
                              text=True, timeout=10).stdout
        found = (json.loads(text) or {}).get("build_identity")
        if found:
            out["cmux-tui"] = found
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
    try:
        text = subprocess.run([os.path.join(bin_dir, "acpmux"), "--version"], capture_output=True, text=True,
                              timeout=10).stdout
        found = re.search(r"\(([^()]+)\)\s*$", text.strip())
        if found:
            out["acpmux"] = found.group(1)
    except (OSError, subprocess.TimeoutExpired):
        pass
    return out


def app_build(app_bundle):
    """The app's build: Info.plist CMUXCommit (or CMUXGitSHA), else None."""
    try:
        with open(os.path.join(app_bundle, "Contents/Info.plist"), "rb") as f:
            info = plistlib.load(f)
        return info.get("CMUXCommit") or info.get("CMUXGitSHA")
    except (OSError, ValueError):
        return None


def read_daemons(tag):
    """The daemons that serve the tag now: the cmux-tui owner (identify on its socket: build_id, pid, cli_path) and
    every acpmux daemon of the tag's acpmux homes. Never raises: a daemon it cannot read is listed with what it knows."""
    found = []
    try:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        from bench_cli_storm import Client  # noqa: E402
        client = Client(daemon_socket(tag, timeout=5), timeout=5)
        reply = client.call("identify", {}, cmd_key="cmd")
        client.close()
        info = reply.get("data") or reply.get("result") or reply
        pid = info.get("pid")
        found.append({"name": "cmux-tui", "pid": pid, "build_id": info.get("build_id"),
                      "exe": info.get("cli_path") or (process_exe(pid) if pid else ""),
                      "started_wall": process_start_wall(pid) if pid else None})
    except (OSError, SystemExit, ValueError, AttributeError, ImportError, KeyError, TypeError) as error:
        print(f"  {tag}: could not read the cmux-tui owner ({error})", file=sys.stderr)
    found += read_hosts(tag)
    homes = {os.path.realpath(d) for d in state_directories(tag)[1:3]}
    bundle_name = f"cmux DEV {tag}.app/"
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        _acpmux_rows = _linux_user_commands()
    else:
        _acpmux_rows = []
        for line in subprocess.run(["ps", "-U", str(os.getuid()), "-o", "pid=,command="], capture_output=True,
                                   text=True, timeout=10).stdout.splitlines():
            parts = line.strip().split(None, 1)
            if len(parts) == 2 and parts[0].isdigit():
                _acpmux_rows.append((int(parts[0]), parts[1]))
    for pid, cmd in _acpmux_rows:
        if "acpmux daemon run" not in cmd:
            continue
        home = procargs_env(pid).get("ACPMUX_HOME")
        # Fail closed: an acpmux of any copy of this tag's app counts (it is judged by its binary), and so does one with
        # this tag's home, so a daemon in a home the bench does not know about is still found.
        if bundle_name in cmd or (home and os.path.realpath(home) in homes):
            found.append({"name": "acpmux", "pid": pid, "build_id": acpmux_build(pid), "exe": process_exe(pid),
                          "started_wall": process_start_wall(pid)})
    return found


def acpmux_build(pid):
    """The acpmux daemon's own build (its `_acpmux/status` "build"), read with the daemon's own binary
    (`acpmux daemon status --json`, ACPMUX_HOME/ACPMUX_SOCKET from its environment); None when it cannot be read."""
    env = procargs_env(pid)
    exe = process_exe(pid)
    if not exe or not env.get("ACPMUX_HOME"):
        return None
    run_env = {"HOME": os.environ.get("HOME", ""), "PATH": "/usr/bin:/bin", "ACPMUX_HOME": env["ACPMUX_HOME"]}
    if env.get("ACPMUX_SOCKET"):
        run_env["ACPMUX_SOCKET"] = env["ACPMUX_SOCKET"]
    try:
        out = subprocess.run([exe, "daemon", "status", "--json"], capture_output=True, text=True, timeout=10,
                             env=run_env).stdout
        return (json.loads(out) or {}).get("build")
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


def read_hosts(tag):
    """The tag's terminal hosts and holders (tag_teardown's own matching: a host's --owner <bundle id>:<tag>@<daemon
    pid>, the tag's host roots and their holder sockets) and its acpmux agent hosts (`acpmux __agent-host` run from any copy of this tag's app: acpmux gives
    them an allowlisted environment with no ACPMUX_HOME). Hosts keep their binary until their terminal or agent ends
    (DAEMON SKEW 2703), so each is judged by its binary."""
    out = []
    try:
        from tag_teardown import TagTeardown  # noqa: E402
        td = TagTeardown(os.path.dirname(os.path.dirname(os.path.dirname(app_binary(tag)))), log=lambda line: None)
        td.state_roots.add(os.path.join(app_support_tag(tag), "tui"))
        for pid, command in td.processes():  # one process list; each command from that same list
            if is_host_command(command) and " __agent-host" not in f" {command}":
                out.append({"name": "terminal-host", "pid": pid, "build_id": None, "exe": process_exe(pid),
                            "started_wall": process_start_wall(pid)})
    except (ImportError, OSError, AttributeError, TypeError, ValueError, SystemExit) as error:
        print(f"  {tag}: could not read the terminal hosts ({error})", file=sys.stderr)
    bundle_name = f"cmux DEV {tag}.app/"
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        _host_rows = _linux_user_commands()
    else:
        _host_rows = []
        for line in subprocess.run(["ps", "-U", str(os.getuid()), "-o", "pid=,command="], capture_output=True,
                                   text=True, timeout=10).stdout.splitlines():
            parts = line.strip().split(None, 1)
            if len(parts) == 2 and parts[0].isdigit():
                _host_rows.append((int(parts[0]), parts[1]))
    for pid, cmd in _host_rows:
        if " __agent-host" in f" {cmd}":
            exe = process_exe(pid)
            if bundle_name in exe or bundle_name in cmd:
                out.append({"name": "agent-host", "pid": pid, "build_id": None, "exe": exe,
                            "started_wall": process_start_wall(pid)})
    return out


def procargs_env(pid):
    """A process's environment (same user), through tag_teardown's procargs; {} when it cannot be read."""
    try:
        from tag_teardown import procargs  # noqa: E402
        found = procargs(pid)
        return found[1] if found else {}
    except (ImportError, OSError):
        return {}


def reset_state(tag):
    """A first launch: no daemon, no host, no saved workspaces, sidebar or agent sessions."""
    stop(tag_daemon_pids(tag))
    end_tag_hosts(tag)  # before the state roots go: the hosts are found through them
    # Both the tag's folders (NEXT's own and an older build's in cmux/tags, or its link to NEXT's): a new build adopts
    # the old one at launch.
    for directory in app_support_tags(tag) + state_directories(tag)[1:]:
        if os.path.islink(directory):
            os.remove(directory)
        else:
            shutil.rmtree(directory, ignore_errors=True)


def user_temp_dir():
    """The user temp folder the app starts its daemon in (`TMPDIR`, DaemonLauncher.userTemporaryDirectory: confstr
    _CS_DARWIN_USER_TEMP_DIR, else /tmp), never this process's $TMPDIR, which an SSH or fleet step leaves unset."""
    out = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip()
    return out or "/tmp"


def app_session(tag):
    """The tag's app daemon session, from its bundle (BuildIdentity.appSession, mirrored by build_names.py):
    `cmux-app-<tag>` for a kept name (reload.sh and fleet builds, `com.cmuxterm.app.debug.<a.b>`), else
    `cmux-app--<key hash>` (a copy whose bundle id does not end in its tag)."""
    try:
        from build_names import of_app  # noqa: E402
        return of_app(bundle_path(tag))["session"]
    except (ImportError, OSError, ValueError, SystemExit):
        return f"cmux-app-{tag}"


# cmux_unix_socket::MAX_PATH_BYTES on macOS: sun_path is 104 bytes with its NUL.
SOCKET_PATH_MAX = 103


def session_socket_path(session, base, uid=None):
    """The socket cmux-tui listens on for `session` when its owner runs with TMPDIR=`base` and no XDG_RUNTIME_DIR
    (how the app starts it): cmux-tui-core server/socket_path.rs default_socket_path_in_runtime_dir.
    <base>/cmux-tui-<uid>/<session>.sock when it fits sun_path, else /tmp/cmux-tui-<uid>/<session>.sock, else the
    session's sha256 under <base>/cmux-tui-hashed-<uid>/, else under /tmp/cmux-tui-hashed-<uid>/. A chrome-parity-*
    tag is long enough that its owner listens in /tmp (cmux22: 105 bytes in /var/folders/.../T/)."""
    import hashlib
    uid = os.getuid() if uid is None else uid

    def fits(path):
        return len(os.fsencode(path)) <= SOCKET_PATH_MAX

    name = f"{session}.sock"
    for path in (os.path.join(base, f"cmux-tui-{uid}", name), os.path.join("/tmp", f"cmux-tui-{uid}", name)):
        if fits(path):
            return path
    digest = hashlib.sha256(session.encode()).hexdigest() + ".sock"
    hashed = os.path.join(base, f"cmux-tui-hashed-{uid}", digest)
    return hashed if fits(hashed) else os.path.join("/tmp", f"cmux-tui-hashed-{uid}", digest)


def daemon_socket(tag, timeout=20):
    """The tag's app daemon socket, once it exists: the one path cmux-tui gives the bundle's session."""
    path = session_socket_path(app_session(tag), user_temp_dir())
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if os.path.exists(path):
            return path
        time.sleep(0.2)  # bench: waits for the owner to bind, bounded by the deadline
    raise SystemExit(f"tag {tag}: no daemon socket at {path}")


def app_client(tag, timeout=30):
    from bench_cli_storm import Client  # noqa: E402
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        for path in socket_candidates(tag):  # the state folder first, then the /tmp link
            try:
                return Client(path, timeout=10)
            except OSError:
                pass
        time.sleep(0.2)
    raise SystemExit(f"tag {tag}: control socket did not answer at {', '.join(socket_candidates(tag))}")


def app_tab_id(app, workspace_name, timeout, wanted=lambda tab: True):
    """The app's id for the first wanted tab of a workspace; the daemon's listing names tabs differently."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        topology = (app.call("snapshot.get").get("result") or {}).get("topology") or {}
        for workspace in topology.get("workspaces", []):
            if workspace.get("name") != workspace_name:
                continue
            for screen in workspace.get("screens", []):
                for pane in screen.get("panes", []):
                    for tab in pane.get("tabs", []):
                        if wanted(tab):
                            return str(tab.get("id") or "")
        time.sleep(0.2)
    return ""


def project_panes(app, name="project-01"):
    """The panes of a seeded workspace, in the app's screen order."""
    topology = (app.call("snapshot.get").get("result") or {}).get("topology") or {}
    return [pane for workspace in topology.get("workspaces", []) if workspace.get("name") == name
            for screen in workspace.get("screens", []) for pane in screen.get("panes", [])]


def seed_realistic(tag, scratch, timeout):
    """Fills the tag's state with a day's work (see --profile realistic) and
    leaves the daemon running."""
    from bench_cli_storm import Client  # noqa: E402
    reset_state(tag)
    prime = Launch(tag, scratch)
    try:
        if not prime.wait_for(SEED_READY, timeout, any_of=True):
            raise SystemExit(f"tag {tag}: the seeding launch never connected to its daemon "
                             f"(marks: {', '.join(sorted(prime.marks)) or 'none'})")
        daemon = Client(daemon_socket(tag), timeout=10)

        def workspaces():
            return {w["id"]: w for w in daemon.call("list-workspaces", cmd_key="cmd")["data"]["workspaces"]}

        for index in range(REALISTIC_WORKSPACES):
            before = workspaces()
            created = daemon.call("new-workspace", {"name": f"project-{index + 1:02d}"}, cmd_key="cmd")
            if not created.get("ok"):
                raise SystemExit(f"tag {tag}: new-workspace failed: {created.get('error')}")
            workspace = next(w for key, w in workspaces().items() if key not in before)
            pane = workspace["screens"][0]["panes"][0]
            for _ in range(2):
                daemon.call("new-tab", {"pane": pane["id"]}, cmd_key="cmd")
            daemon.call("split", {"pane": pane["id"], "dir": "right"}, cmd_key="cmd")
        daemon.close()
        # The agent chat goes beside a terminal of the first seeded workspace.
        app = app_client(tag)
        focus_tab = app_tab_id(app, "project-01", timeout)
        if not focus_tab:
            print(f"  {tag}: the app never listed a tab in project-01", file=sys.stderr)
        steps = [("palette.goToTab", {"kind": "tab", "id": focus_tab}), ("splitRight", None)]
        if SEED_FOCUS == "terminal":
            # The chat goes in the last pane, or with "first" in the first
            # one, which a launch that ignores the saved focus would pick.
            index = 0 if SEED_CHAT_PANE == "first" else -1
            steps.append(("palette.goToTab", lambda: {"kind": "tab", "id": project_panes(app)[index]["tabs"][0]["id"]}))
        # A chat with a session and an answered turn (SEED_CHAT_ACTION): New Agent Chat's empty chat restores as a New
        # Tab page, which marks agent_pane.newtab_painted and never AGENT_MARK.
        session = seed_chat_session(tag)
        if session:
            steps.append((SEED_CHAT_ACTION, {"session": session}))
        agent = True
        for action, target in steps:
            target = target() if callable(target) else target
            if action == SEED_CHAT_ACTION:
                # Shown in the focused pane, as a person's open does (focus): a script's run opens it unshown.
                params = {"action": action, "args": target, "focus": True, "wait": True}
            else:
                params = {"action": action, **({"target": target} if target else {})}
            reply = app.call("action.run", params)
            if not reply.get("ok"):
                print(f"  {tag}: seeding without an agent chat ({action}: {reply.get('error')})", file=sys.stderr)
                agent = False
                break
        app.close()
        if agent and not session:
            print(f"  {tag}: seeding without an agent chat (no session on the test agent)", file=sys.stderr)
            agent = False
        if agent and not prime.wait_for(AGENT_MARK, timeout):
            print(f"  {tag}: the seeded agent chat never loaded", file=sys.stderr)
            agent = False
        if agent:
            # A chat made through the control socket opens unselected; select
            # it so it is the visible tab at quit and a restore shows it.
            app = app_client(tag)
            chat = app_tab_id(app, "project-01", timeout, lambda tab: tab.get("kind") == "conversation" and not str(tab.get("id")).startswith("pending_"))
            reply = app.call("action.run", {"action": "palette.goToTab", "target": {"kind": "tab", "id": chat}}) if chat else {}
            app.close()
            if not reply.get("ok"):
                print(f"  {tag}: the seeded agent chat could not be selected ({reply.get('error')})", file=sys.stderr)
                agent = False
        if HIDDEN_SCREENS:
            seed_hidden_screens(tag, timeout)
        if agent and SEED_FOCUS == "terminal":
            # The chat stays visible in its pane; a terminal beside it has focus.
            app = app_client(tag)
            other = next((pane["tabs"][0]["id"] for pane in project_panes(app)
                          if pane.get("tabs") and not any(tab.get("kind") == "conversation" for tab in pane["tabs"])), "")
            reply = app.call("action.run", {"action": "palette.goToTab", "target": {"kind": "tab", "id": other}}) if other else {}
            app.close()
            if not reply.get("ok"):
                print(f"  {tag}: no terminal beside the chat could be focused ({reply.get('error')})", file=sys.stderr)
                agent = False
    finally:
        prime.quit()
    with open(seeded_marker(tag), "w") as out:
        out.write(f"agent focus={seed_layout()}\n" if agent else f"terminals focus={seed_layout()}\n")


def seed_chat_session(tag):
    """The realistic profile's chat (SEED_CHAT_ACTION): a session on the acpmux test agent in the tag's own acpmux,
    its first turn answered; its id, or None (said on stderr)."""
    import bench_memory as bm  # noqa: E402  (App, FakeChats: the test agent as a harness of the app)
    import idle_cost_load as load  # noqa: E402  (new_session)
    sock = next((path for path in socket_candidates(tag) if os.path.exists(path)), None)
    if not sock:
        print(f"  {tag}: no app socket for the seeded chat", file=sys.stderr)
        return None
    bundle = os.path.dirname(os.path.dirname(os.path.dirname(app_binary(tag))))
    app = bm.App(bundle, sock)
    try:
        chats = bm.FakeChats(app, bundle, os.path.join(os.path.dirname(os.path.abspath(__file__)), "idle_cost_agent.py"))
    except SystemExit as error:  # FakeChats says what failed (no harness, no acpmux socket)
        print(f"  {tag}: no test agent for the seeded chat ({error})", file=sys.stderr)
        return None
    return load.new_session(app.cli_path, chats.env, SEED_CHAT_TEXT)


def seed_hidden_screens(tag, timeout):
    """Adds HIDDEN_SCREENS screens to project-01, each a split of two terminals, then shows its first screen again
    (its first tab, or the chat when the profile has one), so the added screens are hidden at quit."""
    from bench_cli_storm import Client  # noqa: E402
    daemon = Client(daemon_socket(tag), timeout=10)

    def project():
        listed = daemon.call("list-workspaces", cmd_key="cmd")["data"]["workspaces"]
        return next(w for w in listed if w.get("name") == "project-01")

    for _ in range(HIDDEN_SCREENS):
        before = {screen["id"] for screen in project()["screens"]}
        created = daemon.call("new-screen", {"workspace": project()["id"]}, cmd_key="cmd")
        if not created.get("ok"):
            raise SystemExit(f"tag {tag}: new-screen failed: {created.get('error')}")
        screen = next(screen for screen in project()["screens"] if screen["id"] not in before)
        daemon.call("split", {"pane": screen["panes"][0]["id"], "dir": "right"}, cmd_key="cmd")
    daemon.close()
    app = app_client(tag)
    back = app_tab_id(app, "project-01", timeout, lambda tab: tab.get("kind") == "conversation") or app_tab_id(app, "project-01", timeout)
    reply = app.call("action.run", {"action": "palette.goToTab", "target": {"kind": "tab", "id": back}}) if back else {}
    app.close()
    if not reply.get("ok"):
        raise SystemExit(f"tag {tag}: project-01's first screen could not be shown again ({reply.get('error')})")


def seed_stress(tag, scratch, timeout):
    """Fills the tag's state with the standard STRESS session (see --profile stress) and leaves the daemon running."""
    import importlib.util  # noqa: E402
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "perf-stress-session.py")
    spec = importlib.util.spec_from_file_location("perf_stress_session", path)
    stress = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(stress)
    reset_state(tag)
    prime = Launch(tag, scratch)
    try:
        if not prime.wait_for(SEED_READY, timeout, any_of=True):
            raise SystemExit(f"tag {tag}: the seeding launch never connected to its daemon "
                             f"(marks: {', '.join(sorted(prime.marks)) or 'none'})")
        app_client(tag).close()  # the control socket answers
        socket_path = next(path for path in socket_candidates(tag) if os.path.exists(path))
        session = stress.Stress(stress.socket_rpc(socket_path))
        try:
            summary = session.build()
        finally:
            # The page server lives only in this process: close it now, so every measured run (this invocation's
            # and a later one's, which finds the marker) restores the same pages with no server behind them.
            session.close()
        print("BENCH-STRESS " + json.dumps(summary), flush=True)
    finally:
        prime.quit()
    with open(seeded_marker(tag), "w") as out:
        out.write(f"stress placement={WINDOW_PLACEMENT}\n")


def seeded_stress(tag):
    """A STRESS session seeded under this run's window placement: one saved under the other placement restores
    another window size, so it is seeded again."""
    try:
        with open(seeded_marker(tag)) as marker:
            text = marker.read()
    except OSError:
        return False
    return text.startswith("stress") and f"placement={WINDOW_PLACEMENT}" in text


def seeded_agent(tag):
    try:
        with open(seeded_marker(tag)) as marker:
            return marker.read().startswith("agent")
    except OSError:
        return False


def seed_layout():
    layout = SEED_FOCUS if SEED_FOCUS == "agent" or SEED_CHAT_PANE == "last" else f"{SEED_FOCUS}-chat-{SEED_CHAT_PANE}"
    layout = f"{layout}-hidden{HIDDEN_SCREENS}" if HIDDEN_SCREENS else layout
    return f"{layout}+{SEED_CHAT_KIND}"


def seeded_focus(tag):
    try:
        with open(seeded_marker(tag)) as marker:
            return marker.read().strip().partition("focus=")[2]
    except OSError:
        return None


def seeded_marker(tag):
    return os.path.join(state_directories(tag)[0], "bench-startup-realistic")


def one_run(tag, mode, timeout, profile=None):
    scratch = tempfile.mkdtemp(prefix=f"bench-startup-{tag}-")
    with open(os.path.join(scratch, "cmux.json"), "w") as out:
        out.write("{}\n")
    if app_pids(tag):
        raise SystemExit(f"tag {tag} has an app running; quit it first (this bench only stops what it starts)")
    # Rule (c) and the daemon floor, before anything starts a daemon (reset, seed, stop, prime): the step's first run of
    # the tag ends every owner, daemon and host of the tag from any copy, in every mode, and takes the floor. Warm and
    # restart then keep THIS step's daemons on purpose: they started after the floor.
    if tag not in STEP_STARTED_WALL:
        stop_for_arm(tag)
        STEP_STARTED_WALL[tag] = time.time()
    # A first launch shows the agent New Tab page, not a terminal: other
    # profiles end at whichever content draws first.
    final = [FINAL_MARK, AGENT_MARK]
    any_of = profile not in ("realistic", "stress")
    if profile == "empty":
        reset_state(tag)
    elif profile == "stress":
        if NEW_SESSION_EACH_RUN or not seeded_stress(tag):
            seed_stress(tag, scratch, timeout)
        final = [FINAL_MARK]
    elif profile == "realistic" and seeded_focus(tag) != seed_layout():
        seed_realistic(tag, scratch, timeout)
    if profile == "realistic" and not seeded_agent(tag):
        final = [FINAL_MARK]
    if mode == "cold":
        # Builds of one tag (a before and an after copy) share its daemon.
        for other in RUN_TAGS or [tag]:
            stop_for_arm(other)
        if tag_daemon_pids(tag):
            raise SystemExit(f"tag {tag}: daemon processes did not exit")
        if FRESH_COPY:
            fresh_copy(tag)
    elif mode == "restart":
        if not owner_pids(app_session(tag)):
            prime = Launch(tag, scratch)
            prime.wait_for([FINAL_MARK, AGENT_MARK], timeout, any_of=True)
            prime.quit()
        stop(owner_pids(app_session(tag)))
    elif not [p for p in tag_pids(tag) if p not in app_pids(tag)]:
        prime = Launch(tag, scratch)
        prime.wait_for([FINAL_MARK, AGENT_MARK], timeout, any_of=True)
        prime.quit()
    # Cold allows no daemon older than this launch; warm and restart allow this step's (the floor taken above).
    floor = time.time() if mode == "cold" else STEP_STARTED_WALL[tag]
    recorder = None
    if TIME_PROFILE:
        # Started before the spawn, so the trace holds the process from its first instruction.
        recorder = launch_time_profile.Recorder(scratch, cap_s=timeout + 30)
        recorder.start()
    launch = Launch(tag, scratch, active=ACTIVATION == "active")
    daemons = None
    try:
        reached = launch.wait_for(final, timeout, any_of=any_of)
        if recorder is not None:
            recorder.interrupt()  # the window ends at the first window frame, long before this mark
        if reached and READY_MARKS:
            # Kept whatever else lands meanwhile: the rows read only their own marks. A ready mark that never comes is
            # missing from the run (the cron's missing_runs row), not a failed run.
            launch.wait_for(READY_MARKS, timeout)
        if reached and "terminal.launch_frame_shown" in launch.marks:
            # The last visible terminal's saved frame can land after the first live frame: wait briefly for it, so a
            # run never drops the reopen number (a build without the per-pane mark waits this long and has none).
            # Only that mark is kept from the grace: other marks landing in it would count for a build without the
            # mark (it waits the whole grace) and not for one with it (it ends at once), so the rows would differ.
            before = set(launch.marks)
            launch.wait_for(VISIBLE_MARK, VISIBLE_GRACE_S)
            for late in set(launch.marks) - before - {VISIBLE_MARK}:
                launch.marks.pop(late, None)
                launch.arrived.pop(late, None)
        daemons = read_daemons(tag)  # while the app runs: the daemons that served this launch
        if profile == "stress":  # the per-pane reopen rows (#32274); other profiles keep their run time
            launch.terminals = launch_terminals(tag)
            launch.frames_before_quit = frame_files(tag)  # the keeper's files while the app runs (#31967)
        if HANG_THRESHOLD_MS:
            launch.stalls = launch_stalls(tag)
        # The measured point: is the app the active, frontmost app? After the stalls are read: its debug.focus runs
        # on the app's main thread and would show as a stall itself.
        launch.front = front_app(launch)
    finally:
        if recorder is not None:
            recorder.interrupt()
        launch.quit()
        launch.linger = watch_linger(tag, time.monotonic())
    profile_summary = None
    if recorder is not None:
        profile_summary = time_profile(recorder, launch.pid, dict(launch.marks), scratch)
    if not reached:
        missing = [mark for mark in final if mark not in launch.marks]
        print(f"  {tag} {mode}: {', '.join(missing)} not reached within {timeout} s", file=sys.stderr)
    marks = dict(launch.marks)
    marks["launch_terminals"] = getattr(launch, "terminals", None)
    marks["front_at_measure"] = getattr(launch, "front", None)
    marks["activation"] = "active" if launch.active else "inactive"
    marks["quit_marks"] = getattr(launch, "quit_marks", {})
    marks["frames_before_quit"] = getattr(launch, "frames_before_quit", None)
    marks["frames_after_quit"] = frame_files(tag)
    if getattr(launch, "stalls", None) is not None:
        marks["stalls"] = launch.stalls
    if profile_summary is not None:
        marks["time_profile"] = profile_summary
    marks["linger"] = launch.linger
    app_bundle = os.path.dirname(os.path.dirname(os.path.dirname(app_binary(tag))))
    marks["daemons"] = daemon_verdict(app_bundle, daemons or [], floor, bundle_daemon_builds(app_bundle))
    marks["app_bundle"] = app_bundle
    marks["app_build"] = app_build(app_bundle)
    print("BENCH-DAEMONS " + json.dumps({"mode": mode, **marks["daemons"]}), flush=True)
    if marks["daemons"]["verdict"] != "run":
        print(f"  {tag} {mode}: NOT RUN: " + "; ".join(marks["daemons"]["reasons"]), file=sys.stderr, flush=True)
    marks["bench_clock"] = {"popen_ms": round((launch.popen_returned_at - launch.spawned_at) * 1000, 1),
                            "arrived_ms": {k: launch.arrived[k] for k in ("main_start", "first_window_frame_committed",
                                                                          FINAL_MARK, AGENT_MARK) if k in launch.arrived}}
    # An active launch's popen_ms is the time to start `open`, not the app: its spawn-to-main is LaunchServices'.
    marks["bench_clock"]["activation"] = marks["activation"]
    print("BENCH-CLOCK " + json.dumps({"mode": mode, **marks["bench_clock"],
                                       "app_main_start_ms": launch.marks.get("main_start")}), flush=True)
    return marks


def fresh_copy(tag):
    """--fresh-copy: the tag's bundle deleted and copied again (ditto) from the copy kept at the first run, so the
    launch is the first exec of new files at the same path, with the same signature (launch-ready.sh copy=fresh). The
    kept copy is made once, before any launch of this step, from the bundle as staged."""
    app = APPS[tag]
    if tag not in PRISTINE:
        PRISTINE[tag] = os.path.join(tempfile.mkdtemp(prefix=f"bench-startup-pristine-{tag}-"), "pristine.app")
        subprocess.run(["ditto", app, PRISTINE[tag]], check=True)
    started = time.monotonic()
    shutil.rmtree(app)
    subprocess.run(["ditto", PRISTINE[tag], app], check=True)
    print(f"  {tag}: fresh copy in {time.monotonic() - started:.1f} s", flush=True)


def time_profile(recorder, pid, marks, scratch):
    """The launch's main thread from its time profile (launch_time_profile.summarize); the trace itself is removed
    (hundreds of MB for every process of the host)."""
    try:
        if not recorder.stop():
            return {"error": "xctrace saved no trace: " + recorder.log()[-400:]}
        xml = os.path.join(scratch, "time-profile.xml")
        if not recorder.export(xml):
            return {"error": "xctrace export of the time-profile table failed"}
        summary = launch_time_profile.summarize(launch_time_profile.main_thread_samples(xml, pid), marks)
        os.unlink(xml)
        return summary
    except (OSError, RuntimeError) as error:
        return {"error": str(error)[:400]}
    finally:
        shutil.rmtree(recorder.path, ignore_errors=True)


def launch_terminals(tag):
    """The launch's visible terminals (debug.timings `launch_terminals`): by tab key, when each asked for its saved
    frame, when it showed (`frame_shown_ms`) or why it did not (`missed`: no_frame, size, scale, live), and the max."""
    errors = []
    for _ in range(3):
        try:
            reply = app_client(tag, timeout=2).call("debug.timings")
            result = reply.get("result")
            if isinstance(result, dict) and "launch_terminals" in result:
                return {"panes": result["launch_terminals"], "max_ms": result.get("launch_terminals_frame_shown_max_ms")}
            errors.append(json.dumps(reply.get("error") or reply)[:300])
        except (OSError, ValueError, SystemExit) as error:
            errors.append(str(error)[:300])
        time.sleep(0.2)  # bench: the control socket answers again
    return {"panes": None, "errors": errors}


def frame_files(tag):
    """The saved terminal frames on disk after the quit: {file: bytes} (TerminalLaunchFrames' folder)."""
    directory = os.path.join(app_support_tag(tag), "terminal-launch-frames")
    try:
        return {name: os.path.getsize(os.path.join(directory, name)) for name in sorted(os.listdir(directory))}
    except OSError:
        return None


def launch_stalls(tag):
    """The launch's main-thread stalls, longest first, with their top frames."""
    client = app_client(tag)
    try:
        hangs = client.call("debug.hangs").get("result") or {}
    finally:
        client.close()
    stalls = [{"ms": round(record.get("duration_ms", 0), 1), "cpu_ms": round(record.get("cpu_ms", 0), 1),
               "frames": [f for f in record.get("frames", []) if "cmux" in f or "CmuxNext" in f][:8]
               or record.get("frames", [])[:8]}
              for record in hangs.get("records", [])]
    return sorted(stalls, key=lambda stall: -stall["ms"])


def owner_pids(session):
    """The session's daemon (owner) process, not its terminal hosts."""
    return pgrep(f"cmux-tui.*--session {session}( |$)")


def daemon_side(tag, runs):
    """Times the daemon's own start and first answers (no app)."""
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from bench_cli_storm import Client  # noqa: E402
    binary = os.path.join(os.path.dirname(os.path.dirname(app_binary(tag))), "Resources/bin/cmux-tui")
    if app_pids(tag):
        raise SystemExit(f"tag {tag} has an app running; quit it first")
    tmp = user_temp_dir()
    state = os.path.join(app_support_tag(tag), "tui")

    def env(state_dir):
        return {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "TMPDIR": tmp, "CMUX_TUI_STATE_DIR": state_dir}

    def timed(args, state_dir):
        started = time.monotonic()
        out = subprocess.run([binary, *args], env=env(state_dir), capture_output=True, text=True)
        return (time.monotonic() - started) * 1000, out.stdout

    rows = {}
    for _ in range(runs):
        rows.setdefault("spawn cmux-tui --version", []).append(timed(["--version"], state)[0])
        session = app_session(tag)
        stop(owner_pids(session))
        ms, out = timed(["--session", session, "--json", "server", "ensure"], state)
        rows.setdefault("server ensure, state kept (adopt hosts)", []).append(ms)
        socket = json.loads([line for line in out.splitlines() if line.startswith("{")][-1])["socket"]
        client = Client(socket, timeout=10)
        for cmd in ("identify", "list-workspaces", "list-personal"):
            started = time.monotonic()
            client.call(cmd, cmd_key="cmd")
            rows.setdefault(f"{cmd} round trip (first connection)", []).append((time.monotonic() - started) * 1000)
        client.close()
        ms, _ = timed(["--session", session, "--json", "server", "status"], state)
        rows.setdefault("server status (running owner)", []).append(ms)
        fresh = tempfile.mkdtemp(prefix=f"bench-startup-daemon-{tag}-")
        fresh_session = f"bench-{os.getpid()}"
        ms, _ = timed(["--session", fresh_session, "--json", "server", "ensure"], fresh)
        rows.setdefault("server ensure, empty state root", []).append(ms)
        stop(owner_pids(fresh_session))
        subprocess.run(["rm", "-rf", fresh])
    print(f"\n{tag} daemon side ({runs} runs), ms")
    print(f"  {'phase':<46} {'median':>8} {'max':>8}")
    for label, values in rows.items():
        print(f"  {label:<46} {statistics.median(values):>8.0f} {max(values):>8.0f}")


def stall_site(stall):
    """The first app frame of a stall, without its module and offset."""
    frames = stall["frames"]
    for frame in [f for f in frames if "CmuxNext" in f] + [f for f in frames if "cmux DEV" in f]:
        if "cmux DEV" in frame:
            return frame.split(" + ")[0].replace("cmux DEV.debug.dylib ", "").replace("cmux DEV ", "")[:100]
    return (stall["frames"] or ["?"])[0].split(" + ")[0][:100]


def print_stalls(runs):
    """Main-thread stall time per run, and the sites that stalled in most runs."""
    totals = [sum(s["ms"] for s in run.get("stalls", [])) for run in runs]
    print(f"  main-thread stalls: median total {statistics.median(totals):.0f} ms per launch (max {max(totals):.0f})")
    sites = {}
    for run in runs:
        for stall in run.get("stalls", []):
            sites.setdefault(stall_site(stall), []).append(stall["ms"])
    for site, values in sorted(sites.items(), key=lambda item: -sum(item[1]))[:8]:
        print(f"    {len(values)}/{len(runs)} runs, median {statistics.median(values):>4.0f} ms  {site}")


def table(runs):
    """Rows in the order the marks landed (by median), each with its gap
    from the row before."""
    medians = []
    for mark, label in MARKS:
        values = [run[mark] for run in runs if mark in run]
        if values:
            medians.append((statistics.median(values), label, mark, max(values), len(values)))
    rows = []
    previous = 0.0
    for median, label, mark, worst, count in sorted(medians, key=lambda row: row[0]):
        rows.append((label, mark, median, worst, median - previous, count))
        previous = median
    return rows


def main():
    require_gui_session("bench-startup")
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--tag", action="append", default=[])
    parser.add_argument("--app", action="append", default=[], help="a staged `cmux DEV <tag>.app` (fleet artifact)")
    parser.add_argument("--profile", choices=["empty", "realistic", "stress"],
                        help="empty: no saved state before each run; realistic: a seeded day's work; stress: the "
                             "standard STRESS session (default: whatever state the tag has)")
    parser.add_argument("--focus", choices=["agent", "terminal"], default="agent",
                        help="realistic: the focused pane at quit, the agent chat or a terminal beside it")
    parser.add_argument("--hidden-screens", type=int, default=0,
                        help="realistic profile: this many more screens in the shown workspace, hidden at quit")
    parser.add_argument("--chat-pane", choices=["first", "last"], default="last",
                        help="realistic with --focus terminal: the chat's pane; first puts the focused terminal after it")
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--mode", action="append", choices=["cold", "restart", "warm", "daemon"])
    parser.add_argument("--timeout", type=float, default=30.0, help="seconds per launch to reach the first frame")
    parser.add_argument("--json", help="write every run's marks here")
    parser.add_argument("--budget", action="append", default=[], metavar="MARK=MS",
                        help="exit 1 when a mark's median (any tag, mode) is over MS or never arrives")
    parser.add_argument("--order", action="append", default=[], metavar="FIRST<SECOND",
                        help="exit 1 when, in any run, mark SECOND is missing or comes before mark FIRST "
                             "(for example first_window_frame_committed<launch.non_paint_services)")
    parser.add_argument("--window-placement", choices=["test", "restore"],
                        help="test: every window at the agent test size (1100 x 720) on the last screen, in front, the "
                             "saved frame ignored; restore: the app reopens each window at its saved frame, ordered "
                             "behind and not key (default: restore for --profile stress, else test). STRESS numbers "
                             "from before restore was its default had a smaller window and are not comparable")
    parser.add_argument("--new-session-each-run", action="store_true",
                        help="--profile stress: build a new STRESS session before every measured launch, so each run "
                             "is the first relaunch after a new session")
    parser.add_argument("--activation", choices=["active", "inactive"],
                        help="active: the measured launch goes through LaunchServices (open), so the app is the "
                             "frontmost, active app as after a Dock click, checked with lsappinfo front at the measured "
                             "point (front_at_measure); inactive: spawned with no activation, behind and not key "
                             "(default: active for --profile stress with restore placement, else inactive)")
    parser.add_argument("--fresh-copy", action="store_true",
                        help="cold mode with --app: before each measured launch, delete the bundle and copy it again "
                             "from a copy kept at the start (the first exec of new files, as after an update or a build)")
    parser.add_argument("--ready-mark", action="append", default=[], metavar="MARK",
                        help="after the first content mark, also wait (within --timeout) for MARK, e.g. reveal.home")
    parser.add_argument("--hangs", type=int, metavar="MS",
                        help="record main-thread stalls over MS during each launch (debug.hangs) and print the worst")
    parser.add_argument("--time-profile", action="store_true",
                        help="record each measured launch with Instruments' Time Profiler and print the main thread's "
                             "time by frame and by gap between marks, up to the first window frame "
                             "(launch_time_profile.py; the profiler's own cost is in these runs' marks)")
    args = parser.parse_args()
    global TIME_PROFILE
    TIME_PROFILE = args.time_profile
    global HANG_THRESHOLD_MS, SEED_FOCUS, SEED_CHAT_PANE, HIDDEN_SCREENS, WINDOW_PLACEMENT, NEW_SESSION_EACH_RUN, ACTIVATION
    HANG_THRESHOLD_MS = args.hangs
    # STRESS measures the reopen a person gets: its windows restore where they were (#32493). The STRESS seed sizes
    # its window to 1600 x 1000; under the test placement every relaunch opened at 1100 x 720 instead, so the first
    # relaunch after a seed refused every saved frame for its size.
    WINDOW_PLACEMENT = args.window_placement or ("restore" if args.profile == "stress" else "test")
    NEW_SESSION_EACH_RUN = args.new_session_each_run
    if NEW_SESSION_EACH_RUN and args.profile != "stress":
        parser.error("--new-session-each-run needs --profile stress")
    # STRESS with the app's own restore is the reopen a person gets: the app frontmost and active (Lead 2026-11-02:
    # an inactive app's main thread runs on E cores, so its launch numbers come out too high).
    ACTIVATION = args.activation or ("active" if args.profile == "stress" and WINDOW_PLACEMENT == "restore" else "inactive")
    if ACTIVATION == "active" and WINDOW_PLACEMENT == "test":
        parser.error("--activation active needs --window-placement restore (the test placement is an agent launch)")
    SEED_FOCUS = args.focus
    SEED_CHAT_PANE = args.chat_pane
    HIDDEN_SCREENS = max(0, args.hidden_screens)
    for path in args.app:
        APPS[app_tag(path)] = os.path.abspath(path)
        args.tag.append(app_tag(path))
    if not args.tag:
        parser.error("give at least one --tag or --app")
    RUN_TAGS.extend(args.tag)
    modes = args.mode or ["cold", "warm"]
    global FRESH_COPY
    FRESH_COPY = args.fresh_copy
    READY_MARKS.extend(args.ready_mark)
    if FRESH_COPY and (modes != ["cold"] or len(args.app) != len(args.tag)):
        parser.error("--fresh-copy takes --mode cold alone and only --app bundles (it replaces the bundle it launches)")
    if "daemon" in modes:
        modes.remove("daemon")
        for tag in args.tag:
            daemon_side(tag, args.runs)
        if not modes:
            return
    results = {tag: {mode: [] for mode in modes} for tag in args.tag}
    print(f"load average: {' '.join(f'{x:.0f}' for x in os.getloadavg())}")
    try:
        for mode in modes:
            for index in range(args.runs):
                for tag in args.tag:
                    marks = one_run(tag, mode, args.timeout, args.profile)
                    results[tag][mode].append(marks)

                    def shown(mark):
                        return "%.0f ms" % marks[mark] if mark in marks else "missing"
                    print(f"  {tag} {mode} run {index + 1}: first live terminal frame {shown(FINAL_MARK)}, "
                          f"agent pane {shown(AGENT_MARK)}", flush=True)
                    for stall in marks.get("stalls", [])[:3]:
                        print(f"    stall {stall['ms']:.0f} ms (cpu {stall['cpu_ms']:.0f}): "
                              + " < ".join(stall["frames"][:4]), flush=True)
    finally:
        for tag in args.tag:
            stop(tag_pids(tag))
        for kept in PRISTINE.values():
            shutil.rmtree(os.path.dirname(kept), ignore_errors=True)
    print(f"load average: {' '.join(f'{x:.0f}' for x in os.getloadavg())}")
    counted = {tag: {mode: [r for r in runs if counts(r)] for mode, runs in modes_.items()}
               for tag, modes_ in results.items()}
    for tag in args.tag:
        for mode in modes:
            not_run = len(results[tag][mode]) - len(counted[tag][mode])
            if not_run:
                print(f"\n{tag} {mode}: {not_run} of {len(results[tag][mode])} runs NOT RUN (their daemons or hosts are "
                      "not the build under test); they are left out below", flush=True)
            runs = counted[tag][mode]
            if not runs:
                # Every run of this tag and mode was served by processes of another build: no number, no pass, no fail.
                print(f"\n{tag} {mode}: NOT RUN (no run counts)", flush=True)
                continue
            print(f"\n{tag} {mode} {args.profile or 'kept'} profile ({len(runs)} runs), ms since process start")
            print(f"  {'phase':<46} {'median':>8} {'max':>8} {'gap':>8}  n")
            for label, mark, median, worst, gap, count in table(runs):
                print(f"  {label:<46} {median:>8.0f} {worst:>8.0f} {gap:>+8.0f}  {count}")
            if args.hangs:
                print_stalls(runs)
            if args.time_profile:
                profiles = [r.get("time_profile") for r in runs]
                for index, summary in enumerate(profiles):
                    if summary:
                        launch_time_profile.print_summary(f"{tag} {mode} run {index + 1}", summary)
                launch_time_profile.print_summary(f"{tag} {mode} median", launch_time_profile.merge(profiles))
    not_run_sets = [f"{tag} {mode}" for tag, modes_ in counted.items() for mode, runs in modes_.items()
                    if results[tag][mode] and not runs]
    if args.json:
        with open(args.json, "w") as out:
            json.dump({**results, "not_run": not_run_sets} if not_run_sets else results, out, indent=1)
    orders = args.order + (LAUNCH_ORDER if args.budget else [])
    over = check_budgets(counted, args.budget) + check_orders(counted, orders)
    for line in over:
        print(f"over budget: {line}", file=sys.stderr)
    if over:
        sys.exit(1)
    if not_run_sets:
        # A not-run set is never a pass (exit 0) or a fail (exit 1): its own status.
        print(f"NOT RUN: {', '.join(not_run_sets)}", file=sys.stderr)
        sys.exit(NOT_RUN_EXIT)


def counts(run):
    """A run counts toward a table, budget or order only when its daemons and hosts were the build under test (a run
    with no verdict, from an older bench, counts as before)."""
    verdict = (run.get("daemons") or {}).get("verdict") if isinstance(run, dict) else None
    return verdict in (None, "run")


def check_budgets(results, budgets):
    """Every `MARK=MS` whose median is over MS (or missing) in some tag and mode."""
    over = []
    for budget in budgets:
        mark, _, limit = budget.partition("=")
        for tag, modes in results.items():
            for mode, runs in modes.items():
                values = [run[mark] for run in runs if mark in run]
                if len(values) < len(runs):
                    over.append(f"{tag} {mode}: {mark} missing in {len(runs) - len(values)} of {len(runs)} runs")
                elif values and statistics.median(values) > float(limit):
                    over.append(f"{tag} {mode}: {mark} median {statistics.median(values):.0f} ms > {limit} ms")
    return over


def check_orders(results, orders):
    """Every `FIRST<SECOND` where some run lacks SECOND or has it before FIRST."""
    out = []
    for order in orders:
        first, _, second = order.partition("<")
        for tag, modes in results.items():
            for mode, runs in modes.items():
                for index, run in enumerate(runs):
                    if second not in run:
                        out.append(f"{tag} {mode} run {index + 1}: {second} missing")
                    elif first in run and run[second] < run[first]:
                        out.append(f"{tag} {mode} run {index + 1}: {second} at {run[second]:.0f} ms, before {first} at {run[first]:.0f} ms")
    return out


if __name__ == "__main__":
    main()
