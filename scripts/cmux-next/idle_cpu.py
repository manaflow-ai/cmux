#!/usr/bin/env python3
"""Idle CPU and wakeups of a cmux NEXT build: the app, its acpmux and its cmux-tui, after N minutes idle.

    idle_cpu.py (--artifact sha256:HEX | --app APP) [--minutes 10] [--window 60] [--windows 3]
                [--chats 0] [--fake-agent SCRIPT] [--no-sample] [--budget-cpu 1.0] [--budget-wakeups 1.0]
                [--peer-rows N --restart-at M [--restart-cycles 3]] [--out DIR]

The app is ready when a window is visible and its first frame is committed (not when Home is selected).
A dogfood build must rest when nobody uses it: on 2026-11-04 Lawrence's idle Mac had acpmux daemons at
20-52 % CPU each (cmux-ad m9). This launches the build as a first install would (an empty HOME, no
defaults: scripts/ci/fresh_home_launch_smoke.py), waits for Home in its first window, optionally makes
CHATS agent chats whose first turn has ended (the acpmux test agent, as bench_memory.py --fake-agent),
then leaves the app alone for MINUTES with no call into it. It then measures every process of the
bundle over WINDOWS windows of WINDOW seconds each, from proc_pid_rusage at both ends of each window (no
call into the measured processes): CPU % of one core, package-idle plus interrupt wakeups per second
and context switches per second. A process is judged by its median window. Last, `sample PID 5` of each
acpmux and cmux-tui daemon process and of any process above the CPU budget: the heaviest stacks name the
loop that runs while idle.

Output: IDLE-CPU lines, one per process and window summary, then IDLE-CPU-VERDICT pass|fail with the
processes over budget (acpmux and cmux-tui daemon processes only: CPU % median > --budget-cpu or wakeups/s
median > --budget-wakeups). --out keeps report.json and the samples (sample-<kind>-<pid>.txt).
Exit 0: within budget. 1: over budget. 3: could not run (no app, no GUI session, Home never rendered).

--peer-rows N --restart-at M: a second acpmux daemon (a peer, as an ssh host is) with N chats, linked to the
app's daemon, which then restarts M minutes into the idle period while a batch of the peer's rows is owed to every
agent page (owed_restart): the run that shows a page reading the list again and again after a restart (#254).

Run it on a quiet fleet Mac only, through the mini scheduler (scripts/measure/idle-cpu.sh); never on a
person's Mac. It never touches another app: every process it starts runs under its own /tmp root and is
stopped by exact pid.
"""
from __future__ import annotations

import argparse
import contextlib
import signal
import hashlib
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "ci"))

import bench_memory  # noqa: E402  (scripts/cmux-next: process table, rusage, the app's CLI, test chats)
import fresh_home_launch_smoke as smoke  # noqa: E402  (scripts/ci: the first-install launch)

CONTROLLER = os.environ.get("CMUX_CI_CONTROLLER") or "http://100.89.225.106:18765"
# The processes the verdict judges: the daemons that must rest. The app and its helpers are reported too.
# optchat-chief is the Chief host, a daemon that runs while the app does (row 9 of perf-lead.md, 2026-11-21:
# 3.49 wakeups/s at idle passed unjudged because no pattern named it).
DAEMON_KINDS = re.compile(r"^(acpmux-.*|tui-daemon.*|terminal-host|optchat-chief)$")
SAMPLE_KINDS = re.compile(r"^(acpmux-.*|tui-daemon.*|optchat-chief)$")


# The bench's Chromium runs without its component updater. A fresh home (every run's) downloads and unpacks every
# Chromium component in its first minutes; on one build on cmux20-bench, 2 runs with it and 2 without, it was about
# half the app's idle CPU (0.47-0.54 % against 0.24-0.28 %) and of the renderer's (0.37-0.45 % against 0.13-0.18 %),
# and runs of one build varied with it. 'none' turns it back on.
BENCH_CEF_SWITCHES = "disable-component-update"


# --cef-trace: Chromium's startup trace as a ring buffer (the idle tail stays, the startup goes) of at most this size;
# the JSON file is a few times that, in a temporary folder removed once read.
CEF_TRACE_BUFFER_KB = 65536
# loading and blink.resource: each request's URL (a page that polls or streams at idle, 8571eee5's 2.7/s
# RunReadCallback on the I/O thread).
CEF_TRACE_CATEGORIES = "toplevel,toplevel.flow,ipc,mojom,loading,blink.resource"

# Argument keys that name what an event serves: a mojo interface or method, a URL, a posting place.
_NAMING_ARG = re.compile(r"(interface|method|tag|url|func|file|name)", re.I)


def _flat_args(args, prefix: str = ""):
    """`key=value` for each scalar of a trace event's arguments (nested keys joined by dots) whose key names what the
    event serves (_NAMING_ARG)."""
    if not isinstance(args, dict):
        return
    for key, value in args.items():
        path = f"{prefix}{key}"
        if isinstance(value, dict):
            yield from _flat_args(value, path + ".")
        elif isinstance(value, (str, int)) and not isinstance(value, bool) and _NAMING_ARG.search(key):
            yield f"{path}={value}"


def _urls(args) -> list:
    """Every URL among an event's arguments, without its query or fragment."""
    found = []
    for pair in _flat_args(args):
        key, _, value = pair.partition("=")
        if key.lower().endswith("url") and "://" in value:
            found.append(value.split("?", 1)[0].split("#", 1)[0])
    return found


BROWSER_THREADS = ("CrBrowserMain", "Chrome_IOThread")


def show_chat_page(client, workspace: str | None, settle_s: float = 5.0) -> dict:
    """--show-chat: brings `workspace` (a chat made by --chats) to the front, as a person leaves the app on a chat,
    and waits `settle_s` for its page to draw and its prompt to take focus. Returns what was shown, or why not."""
    if not workspace:
        return {"error": "no chat workspace to show"}
    shown = client.action("goToWorkspace", workspace=workspace)
    if isinstance(shown, dict) and (shown.get("error") or shown.get("code")):
        return {"workspace": workspace, "error": str(shown)}
    time.sleep(settle_s)  # test script: the shown chat page draws and its prompt takes focus before the idle
    return {"workspace": workspace}


@contextlib.contextmanager
def host_load(count: int):
    """`count` busy-loop processes (children of this bench) while the block runs, each ended after it: a busy Mac,
    where every timer wakes late, for a daemon's wakeups under load."""
    loops = [subprocess.Popen([sys.executable, "-I", "-c", "while True: pass"], stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for _ in range(count)]
    try:
        yield loops
    finally:
        for loop in loops:
            loop.kill()
        for loop in loops:
            loop.wait()


def _renderers(events, processes: dict, threads: dict, start: float, end: float, seconds: float) -> list:
    """Each renderer process on its own, busiest first: its pid, its page (Chromium's `process_labels`), the URLs any
    event of the whole trace named for it (its page loaded before the window), its tasks per second in the window and
    its three busiest threads and posting places. The task rows merge every renderer under one name."""
    pids = [pid for pid, name in processes.items() if str(name).endswith("Renderer")]
    labels = {e.get("pid"): str((e.get("args") or {}).get("labels", "")) for e in events
              if e.get("ph") == "M" and e.get("name") == "process_labels"}
    rows = []
    for pid in pids:
        urls: dict = {}
        counts: dict = {}
        for e in events:
            if e.get("pid") != pid:
                continue
            for url in _urls(e.get("args")):
                urls[url] = urls.get(url, 0) + 1
            if e.get("name") == "ThreadControllerImpl::RunTask" and start <= e.get("ts", -1) <= end:
                key = (threads.get((pid, e.get("tid")), str(e.get("tid"))), _posted_from(e.get("args") or {}))
                counts[key] = counts.get(key, 0) + 1
        top = sorted(counts.items(), key=lambda i: (-i[1], i[0]))[:3]
        rows.append({"pid": pid, "name": processes[pid], "labels": [labels[pid]] if labels.get(pid) else [],
                     "urls": [u for u, _ in sorted(urls.items(), key=lambda i: (-i[1], i[0]))[:5]],
                     "per_s": round(sum(counts.values()) / seconds, 2),
                     "top": [{"thread": t, "posted_from": f, "per_s": round(n / seconds, 2)} for (t, f), n in top]})
    rows.sort(key=lambda r: (-r["per_s"], str(r["pid"])))
    return rows


def cef_trace_switches(path: str, seconds: int) -> str:
    """The Chromium switches (colon-separated, as CMUX_NEXT_CEF_EXTRA_SWITCHES takes them) for a startup trace of
    `seconds` into `path`."""
    if ":" in path:
        raise ValueError(f"a trace path with ':' cannot pass as a switch: {path}")
    return ":".join([f"trace-startup={CEF_TRACE_CATEGORIES}", f"trace-startup-duration={int(seconds)}",
                     "trace-startup-record-mode=record-continuously", f"trace-buffer-size-in-kb={CEF_TRACE_BUFFER_KB}",
                     "trace-startup-format=json", f"trace-startup-file={path}"])


def join_switches(base: str, extra: str) -> str:
    """The bench's switches (`none`: none) and `extra`, colon-separated."""
    return ":".join(part for part in ((base if base != "none" else ""), extra) if part)


def _posted_from(args: dict) -> str:
    """`function (file)` of a RunTask event's posting place, in the old (`src_func`) or the typed (`task.posted_from`)
    argument shape."""
    func, file = args.get("src_func"), args.get("src_file")
    if func is None:
        posted = (args.get("task") or {}).get("posted_from") or {}
        func, file = posted.get("function_name"), posted.get("file_name")
    return f"{func or '?'} ({file or '?'})"


def cef_trace_seconds(minutes: float, windows: int, window: float) -> int:
    """How long the trace runs from the launch: through the idle period and every measured window, 30 s to spare (the
    launch), at most 600 s (a longer run's later windows go untraced, and the window says so)."""
    return int(min(600, minutes * 60 + windows * window + 30))


def cef_trace_tasks(trace, skip_s: float = 30.0, top: int = 40, window=None) -> dict:
    """Tasks per second of a Chromium JSON trace for each process, thread and posting place, busiest first: between
    `window`'s monotonic seconds (the measured windows; Chromium stamps with the same clock) when the trace reaches
    them, else after its first `skip_s` seconds (the startup). `window` in the answer says which."""
    events = trace.get("traceEvents", []) if isinstance(trace, dict) else trace
    processes = {e.get("pid"): (e.get("args") or {}).get("name", "?") for e in events
                 if e.get("ph") == "M" and e.get("name") == "process_name"}
    threads = {(e.get("pid"), e.get("tid")): (e.get("args") or {}).get("name", "?") for e in events
               if e.get("ph") == "M" and e.get("name") == "thread_name"}
    stamps = [e["ts"] for e in events if e.get("ph") != "M" and isinstance(e.get("ts"), (int, float))]
    if not stamps:
        return {"seconds": 0.0, "tasks": [], "window": "unmatched" if window is not None else None}
    start, end = min(stamps) + skip_s * 1e6, max(stamps)
    which = None
    if window is not None:
        which = "unmatched"
        low, high = max(window[0] * 1e6, min(stamps)), min(window[1] * 1e6, max(stamps))
        if high - low >= 1e6:
            start, end, which = low, high, "measured"
    seconds = max((end - start) / 1e6, 1e-3)
    counts: dict = {}
    for e in events:
        if e.get("name") != "ThreadControllerImpl::RunTask" or not start <= e.get("ts", -1) <= end:
            continue
        key = (processes.get(e.get("pid"), str(e.get("pid"))), threads.get((e.get("pid"), e.get("tid")), str(e.get("tid"))),
               _posted_from(e.get("args") or {}))
        counts[key] = counts.get(key, 0) + 1
    rows = [{"process": p, "thread": t, "posted_from": f, "count": n, "per_s": round(n / seconds, 2)}
            for (p, t, f), n in counts.items()]
    rows.sort(key=lambda r: (-r["count"], r["process"], r["thread"], r["posted_from"]))
    # The browser process (the one with a CrBrowserMain thread; Chromium names it by pid) on its own: the GPU
    # process's display-link tasks fill the shared rows, and the browser's delayed tasks are what wake the app.
    browser = {processes.get(pid, str(pid)) for (pid, _), name in threads.items() if name == "CrBrowserMain"}
    browser_rows = [r for r in rows if r["process"] in browser]
    # The browser process's main and I/O threads (only it names them so: a renderer's is Chrome_ChildIOThread): every
    # other event there by name, the mojom category's IPC messages among them, which RunTask rows do not name.
    # Each with the arguments that name what it served (a mojo interface, a URL), busiest first.
    named, named_args, urls = {}, {}, {}
    for e in events:
        if e.get("ph") not in ("X", "B", "i", "I", "n") or not start <= e.get("ts", -1) <= end:
            continue
        for url in _urls(e.get("args")):
            ukey = (processes.get(e.get("pid"), str(e.get("pid"))), url)
            urls[ukey] = urls.get(ukey, 0) + 1
        thread = threads.get((e.get("pid"), e.get("tid")))
        if thread not in BROWSER_THREADS or e.get("name") == "ThreadControllerImpl::RunTask":
            continue
        key = (thread, e.get("name", "?"))
        named[key] = named.get(key, 0) + 1
        per = named_args.setdefault(key, {})
        for pair in _flat_args(e.get("args")):
            per[pair] = per.get(pair, 0) + 1
    event_rows = [{"thread": t, "name": n, "count": c, "per_s": round(c / seconds, 2),
                   "args": [{"arg": a, "per_s": round(k / seconds, 2)}
                            for a, k in sorted(named_args[(t, n)].items(), key=lambda i: (-i[1], i[0]))[:6]]}
                  for (t, n), c in named.items()]
    event_rows.sort(key=lambda r: (-r["count"], r["thread"], r["name"]))
    url_rows = [{"process": p, "url": u, "count": c, "per_s": round(c / seconds, 2)} for (p, u), c in urls.items()]
    url_rows.sort(key=lambda r: (-r["count"], r["process"], r["url"]))
    got = {"seconds": round(seconds, 1), "tasks": rows[:top], "browser_tasks": browser_rows[:top],
           "events": event_rows[:top], "urls": url_rows[:top], "renderers": _renderers(events, processes, threads, start, end, seconds)}
    if which:
        got["window"] = which
        got["trace_span_s"] = [round(min(stamps) / 1e6, 1), round(max(stamps) / 1e6, 1)]
    return got


def _settled(path: str, wait_s: float = 3.0) -> bool:
    """True when `path` stopped growing over `wait_s` (Chromium finished writing it)."""
    size = os.path.getsize(path)
    time.sleep(wait_s)
    return os.path.getsize(path) == size and size > 0


def read_cef_trace(folder: str, skip_s: float = 30.0, window=None) -> dict:
    """cef_trace_tasks of `folder`/cef-trace.json, or {"error"}; the folder is removed either way."""
    path = os.path.join(folder, "cef-trace.json")
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            trace = json.load(handle)
        got = cef_trace_tasks(trace, skip_s, window=window)
        got["bytes"] = os.path.getsize(path)
        return got
    except (OSError, ValueError) as error:
        return {"error": str(error)[:300]}
    finally:
        shutil.rmtree(folder, ignore_errors=True)


def with_cef_switches(prepare, switches: str):
    """`prepare` (the launch smoke's PREPARE_HOME), then the extra Chromium switches into the launch env."""
    def run(env: dict) -> None:
        prepare(env)
        if switches and switches != "none":
            env["CMUX_NEXT_CEF_EXTRA_SWITCHES"] = switches
            log(f"idle-cpu: CMUX_NEXT_CEF_EXTRA_SWITCHES={switches}")
    return run


def chromium_dirs(home: Path) -> list[dict]:
    """Each top-level entry of the app's Chromium root cache (`<Application Support>/<bundle id>/Chromium`, its
    components among them) with its size in bytes, biggest first: what the component updater put on disk."""
    rows: dict = {}
    for root in (home / "Library/Application Support").glob("*/Chromium"):
        for entry in root.iterdir():
            size = 0
            if entry.is_symlink() or not entry.is_dir():
                size = entry.lstat().st_size
            else:
                for folder, _, files in os.walk(entry):
                    for name in files:
                        try:
                            size += os.lstat(os.path.join(folder, name)).st_size
                        except OSError:
                            pass
            rows[entry.name] = rows.get(entry.name, 0) + size
    return [{"name": name, "bytes": size} for name, size in sorted(rows.items(), key=lambda item: (-item[1], item[0]))]


# A peer's rows reach a page as one `_acpmux/peer_rows_changed` batch only above this many (acpmux hub/peers.rs
# PEER_ROW_BATCH_MIN); fewer come one notice each, and no batch is ever owed.
PEER_ROW_BATCH_MIN = 32


def owed_restart(ops, cycles: int) -> dict:
    """The app's acpmux restarts while a batch of a peer's rows is owed to every agent page.

    A page owes a batch until a read reaches the batch's last list position (webviews sessionPages.ts `owed`); a
    page that reads it at once owes nothing when a restart comes, so the pages (every Chromium renderer of the app)
    are stopped first: the batch, then the daemon's end, wait unread in order, and the pages read them after it is
    gone. The positions are the daemon run's: the new run starts from the bottom, so the old run's are pushed up
    first (`cycles` more batches: the peer removed and linked again) past any the new run reaches at idle. A build
    without the #254 fix then follows the old batch forever; one with it drops it at the new run's first list.
    A hidden page drops list notices and reads the list anew when shown (sessionPages.ts `invalidate`), so it never
    owes a batch: an agent page is shown first. `ops` does each step (LiveOwedOps on a fleet Mac); returns what was
    done."""
    ops.show_chat()
    ops.add_peer()
    rows = ops.listed_rows()
    if rows <= PEER_ROW_BATCH_MIN:
        raise RuntimeError(f"the app's daemon lists {rows} of the peer's rows: a batch needs more than "
                           f"{PEER_ROW_BATCH_MIN}")
    for _ in range(cycles):
        ops.remove_peer()
        ops.add_peer()
    pages = ops.renderers()
    old = ops.daemon_pid()
    ops.signal(pages, signal.SIGSTOP)
    try:
        ops.remove_peer()
        ops.add_peer()
        ops.settle(3)   # the batch and its rows reach the pages' connections (sent; the pages read nothing)
        ops.kill(old)
    finally:
        ops.signal(pages, signal.SIGCONT)
    new = ops.wait_new_daemon(old, 120)
    if not new:
        raise RuntimeError(f"no new acpmux daemon of the app came after pid {old} was ended")
    return {"old_pid": old, "new_pid": new, "peer_rows": rows, "batches": cycles + 1, "frozen": len(pages)}


class LiveOwedOps:
    """owed_restart's steps on the launched app: its acpmux daemon (`socket`), a peer daemon of the bench's own
    (idle_cost_load.PeerDaemon) and the app's renderers. Every process it signals is the bench's: the launched
    app's renderers and acpmux daemon (the app starts a new one after a crash, AgentPaneHost.swift)."""

    def __init__(self, app_pid: int, bundle: str, socket: str, peer, want_rows: int, client=None,
                 workspace: str | None = None):
        self.app_pid, self.bundle, self.socket, self.peer, self.want = app_pid, bundle, socket, peer, want_rows
        self.client, self.workspace = client, workspace

    def show_chat(self):
        if not self.workspace:
            raise RuntimeError("no chat workspace to show: --peer-rows needs --chats 1 or more")
        shown = self.client.action("goToWorkspace", workspace=self.workspace)
        if isinstance(shown, dict) and (shown.get("error") or shown.get("code")):
            raise RuntimeError(f"goToWorkspace {self.workspace}: {shown}")
        time.sleep(5)  # test script: the shown chat page loads its list before the batches

    def _rpc(self, method, params, timeout=120):
        import idle_cost_load
        return idle_cost_load.rpc(self.socket, method, params, timeout=timeout)

    def add_peer(self):
        self._rpc("_acpmux/peer_add", self.peer.entry)

    def remove_peer(self):
        self._rpc("_acpmux/peer_remove", {"name": self.peer.entry["name"]})

    def listed_rows(self) -> int:
        deadline, rows = time.monotonic() + 90, 0
        while time.monotonic() < deadline:
            listed = (self._rpc("_acpmux/sessions", {"peer": self.peer.entry["name"], "limit": 1000}) or {})
            rows = sum(1 for row in listed.get("sessions") or [] if row.get("peer") == self.peer.entry["name"])
            if rows >= self.want:
                break
            time.sleep(2)  # test script: waiting for the peer's chats to reach the app's daemon
        return rows

    def _owned(self) -> dict:
        return bench_memory.owned(self.app_pid, self.bundle)

    def renderers(self) -> list[int]:
        return renderer_pids(self._owned())

    def daemon_pid(self) -> int:
        """The daemon that serves the app's socket (its own `_acpmux/status` pid): the app also runs Chief's
        acpmux and others (3 on cmux20-bench, 2026-11-24), so a process name alone does not tell which."""
        pid = (self._rpc("_acpmux/status", {}, timeout=10) or {}).get("pid")
        kind = self._owned().get(pid, ("", ""))
        if not isinstance(pid, int) or not kind[0].startswith("acpmux-daemon") or " acp daemon run" in kind[1]:
            raise RuntimeError(f"the app's acpmux socket is served by pid {pid!r} ({kind[0] or 'not the app'}'s), "
                               "not an acpmux daemon of the app's own")
        return pid

    def signal(self, pids, number):
        for pid in pids:
            try:
                os.kill(pid, number)
            except ProcessLookupError:
                pass

    def settle(self, seconds):
        time.sleep(seconds)  # test script: the batch reaches the stopped pages' connections

    def kill(self, pid):
        os.kill(pid, signal.SIGKILL)

    def wait_new_daemon(self, old: int, seconds: float) -> int | None:
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            try:
                pid = self.daemon_pid()
            except (OSError, RuntimeError):
                pid = None
            if pid and pid != old:
                return pid
            time.sleep(1)  # test script: the app starts its daemon again when a page reconnects
        return None


TIMER_RE = re.compile(r"<CFRunLoopTimer [^>]*>\{valid = (\w+), firing = \w+, interval = ([0-9.e+-]+),[^}]*?"
                      r"callout = ([^,}\n]+)")


def wake_report(before: dict, after: dict) -> dict:
    """The app's own wakeup sources over the measured windows, from two `debug.wakeups` answers: each ledger
    (owner, reason) count's rate between them (one born between them counts from 0), busiest first, and the main
    run loop's valid repeating timers at the end (each wakes the main thread 1/interval times a second, outside
    the ledger)."""
    if not isinstance(before, dict) or not isinstance(after, dict) or before.get("error") or after.get("error"):
        return {"error": (after or {}).get("error") or (before or {}).get("error") or "no debug.wakeups answer"}
    seconds = max(float(after.get("uptime_s") or 0) - float(before.get("uptime_s") or 0), 1e-3)
    was = {(e.get("owner"), e.get("reason")): e.get("count") or 0 for e in before.get("ledger") or []}
    ledger = []
    for entry in after.get("ledger") or []:
        key = (entry.get("owner"), entry.get("reason"))
        delta = (entry.get("count") or 0) - was.get(key, 0)
        if delta > 0:
            ledger.append({"owner": key[0], "reason": key[1], "count": delta, "per_s": round(delta / seconds, 3)})
    ledger.sort(key=lambda e: -e["count"])
    timers = []
    seen = set()
    for valid, interval, callout in TIMER_RE.findall(after.get("main_run_loop") or ""):
        if valid != "Yes" or float(interval) <= 0 or (callout.strip(), interval) in seen:
            continue
        seen.add((callout.strip(), interval))
        timers.append({"callout": callout.strip()[:160], "interval_s": float(interval),
                       "per_s": round(1 / float(interval), 3)})
    timers.sort(key=lambda t: -t["per_s"])
    return {"seconds": round(seconds, 1), "ledger": ledger,
            "ledger_per_s": round(sum(e["per_s"] for e in ledger), 3), "timers": timers}


def executable_name(bundle: str) -> str:
    """The app's executable name (CFBundleExecutable): what a trace shows for a thread with no pthread name."""
    import plistlib
    try:
        with open(Path(bundle) / "Contents" / "Info.plist", "rb") as handle:
            return str(plistlib.load(handle).get("CFBundleExecutable") or "")
    except (OSError, plistlib.InvalidFileException):
        return ""


WAKE_TRACE_TARGETS = ("app", "acpmux-daemon", "tui-daemon", "tui-daemon-chief", "optchat-chief")


def wake_trace_pid(target: str, app_pid: int, rows: list[dict]) -> tuple[int, str]:
    """The pid the wake trace attaches to, and its kind: the app, or the measured process of kind `target` with the
    most wakeups (the app when there is none)."""
    if target != "app":
        of_kind = [r for r in rows if r.get("kind") == target and isinstance(r.get("pid"), int)]
        if of_kind:
            return max(of_kind, key=lambda r: r.get("wakeups_per_s") or 0)["pid"], target
    return app_pid, "app"


def thread_wake_rows(traced: dict, sampled: dict | None = None, process_name: str = "") -> list[dict]:
    """thread_wakes.record's threads, busiest first: wakeups and CPU ms per second, with the thread's name. A thread
    with no pthread name (the trace shows the process name) is named by `sampled` (thread_wakes.sample_threads of a
    `sample` of the same process): its dispatch queue, else its heaviest stack's first frames."""
    import thread_wakes
    seconds = max(float(traced.get("seconds") or 0), 1e-3)
    rows = []
    for tid, t in (traced.get("threads") or {}).items():
        name = (t.get("name") or "").strip()
        got = (sampled or {}).get(tid)
        row = {"tid": tid, "name": thread_wakes.label("" if name == process_name else name, got) if got else (name or "?"),
               "wakes_per_s": round(t.get("wakes", 0) / seconds, 2), "cpu_ms_per_s": round(t.get("running_ns", 0) / 1e6 / seconds, 3)}
        if got and got.get("frames"):
            row["frames"] = got["frames"][:6]
        rows.append(row)
    return sorted(rows, key=lambda r: -r["wakes_per_s"])


def log(message: str) -> None:
    print(message, flush=True)


def fetch_app(digest: str, cache_root: Path) -> Path:
    """The build's app from the controller store by sha256 (checked), cached per digest."""
    hexd = digest.removeprefix("sha256:")
    if not re.fullmatch(r"[0-9a-f]{64}", hexd):
        raise SystemExit("idle-cpu: --artifact must be sha256:<64 hex>")
    folder = cache_root / hexd
    apps = sorted(folder.glob("x/*.app")) if (folder / "ok").exists() else []
    if apps:
        log(f"idle-cpu: app of {hexd[:12]} from the cache")
        return apps[0]
    shutil.rmtree(folder, ignore_errors=True)
    (folder / "x").mkdir(parents=True)
    archive = folder / "app.zip"
    url = ""
    try:
        with urllib.request.urlopen(f"{CONTROLLER}/v1/artifacts/sha256:{hexd}/url", timeout=60) as reply:
            url = json.load(reply).get("url") or ""
    except (OSError, ValueError):
        url = ""
    # The signed URL is a short-lived read capability: never printed. Without one, the controller serves it.
    fetched = bool(re.fullmatch(r"https://[^\s\"']+", url)) and subprocess.run(
        ["curl", "-fsS", "--retry", "3", "-o", str(archive), url], timeout=1800).returncode == 0
    if not fetched:
        subprocess.run(["curl", "-fsS", "--retry", "3", "-o", str(archive),
                        f"{CONTROLLER}/v1/artifacts/sha256:{hexd}"], check=True, timeout=1800)
    digest_now = hashlib.sha256()
    with open(archive, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest_now.update(chunk)
    if digest_now.hexdigest() != hexd:
        raise SystemExit(f"idle-cpu: the download of {hexd[:12]} has sha256 {digest_now.hexdigest()[:12]}")
    subprocess.run(["ditto", "-x", "-k", str(archive), str(folder / "x")], check=True, timeout=600)
    archive.unlink()
    apps = sorted((folder / "x").glob("*.app"))
    if not apps:
        raise SystemExit(f"idle-cpu: the artifact {hexd[:12]} holds no .app")
    (folder / "ok").touch()
    # Keep the newest four builds.
    for old in sorted((p for p in cache_root.iterdir() if p.is_dir() and p != folder),
                      key=lambda p: p.stat().st_mtime)[:-3]:
        shutil.rmtree(old, ignore_errors=True)
    return apps[0]


def switches(pid: int) -> int | None:
    """Context switches of all threads (proc_pidinfo PROC_PIDTASKINFO pti_csw), or None once the pid is gone."""
    import ctypes
    buf = (ctypes.c_int32 * 32)()
    size = ctypes.sizeof(buf)
    got = bench_memory._libproc.proc_pidinfo(ctypes.c_int(pid), ctypes.c_int(4), ctypes.c_uint64(0),
                                             ctypes.byref(buf), ctypes.c_int(size))
    if got < 96:
        return None
    # proc_taskinfo: 6 u64 (12 i32 words), then policy, faults, pageins, cow_faults, messages_sent,
    # messages_received, syscalls_mach, syscalls_unix, csw (word 20), threadnum, numrunning, priority.
    return int(buf[20])


def app_threads(before: dict, after: dict, seconds: float) -> list[dict]:
    """The app's threads that ran in one window, grouped by name, busiest first: how many threads, CPU ms per second.
    The kernel counts wakeups per process only; a thread's CPU time names which threads woke (a thread that never runs
    never wakes). Unnamed threads (dispatch workers) group as "?"."""
    groups: dict = {}
    for row in bench_memory.thread_deltas(before, after, seconds, top=4096):
        entry = groups.setdefault(row["name"], {"name": row["name"], "threads": 0, "cpu_ms_per_s": 0.0})
        entry["threads"] += 1
        entry["cpu_ms_per_s"] = round(entry["cpu_ms_per_s"] + row["cpu_ms_per_s"], 4)
    return sorted(groups.values(), key=lambda entry: -entry["cpu_ms_per_s"])


# What a shown cmux page does while nobody touches it: its running animations (an infinite CSS animation or a
# blinking caret keeps Chromium drawing frames), what holds focus, and the page's own work per second.
PAGE_PROBE = """(() => {
  const anims = document.getAnimations().filter(a => a.playState === "running").map(a => {
    const t = a.effect && a.effect.target, timing = a.effect && a.effect.getTiming ? a.effect.getTiming() : {};
    const name = a.animationName || a.transitionProperty || a.constructor.name;
    const where = t ? (t.tagName || "") + (t.id ? "#" + t.id : "") + (typeof t.className === "string" && t.className ? "." + t.className.trim().split(/\\s+/).slice(0, 3).join(".") : "") : "";
    return {name, where, iterations: String(timing.iterations), duration: timing.duration};
  });
  const el = document.activeElement;
  return JSON.stringify({visibility: document.visibilityState, focus: document.hasFocus(), ready: document.readyState,
    active: el ? el.tagName + (el.isContentEditable ? "[contenteditable]" : "") : null, animations: anims.slice(0, 20),
    animation_count: anims.length});
})()"""
IDLE_PROBE = """(async () => {
  const debug = window.cmuxAcpmuxDebug;
  if (!debug || typeof debug.idleProbe !== "function") return JSON.stringify({error: "no cmuxAcpmuxDebug.idleProbe"});
  return JSON.stringify(await debug.idleProbe({ms: 3500}));
})()"""
PAGE_METRICS = ("TaskDuration", "ScriptDuration", "LayoutDuration", "RecalcStyleDuration", "LayoutCount",
                "RecalcStyleCount")


def page_activity(call, seconds: float = 10.0) -> list[dict]:
    """After the measured windows (its DevTools calls wake the pages): per cmux page, shown or hidden (`debug.cef_pages`), the
    PAGE_PROBE reply and Chromium's page metrics per second over `seconds`. `call(method, params)` is the app's
    control socket. A page whose DevTools call fails keeps its error."""
    def devtools(browser, method, params=None):
        reply = call("debug.cef_page_devtools", {"browser": browser, "method": method, "params": params or {}})
        if not isinstance(reply, dict) or reply.get("error") or not isinstance(reply.get("result"), str):
            return {"error": (reply or {}).get("error") if isinstance(reply, dict) else "no reply"}
        try:
            return json.loads(reply["result"])
        except ValueError as error:
            return {"error": str(error)}

    def metrics(browser):
        reply = devtools(browser, "Performance.getMetrics")
        return {m["name"]: m["value"] for m in reply.get("metrics", [])} if "metrics" in reply else None

    every = (call("debug.cef_pages") or {}).get("pages") or []
    # Every page's load state, browser tabs and blank pages too: a page whose load never ends keeps Chrome's tab icon
    # spinning (a compositor animation in the app at idle: "CompositorAnimationObserver is active for too long ...
    # TabIcon" in the app log).
    log("IDLE-CPU-LOADING " + json.dumps([{"browser": p.get("browser"), "origin": p.get("origin"), "path": p.get("path"),
                                           "hidden": p.get("hidden"), "loading": p.get("loading")} for p in every]))
    # Hidden pages too: a hidden page's script runs on its renderer's main thread as a shown one's does.
    pages = [page for page in every if str(page.get("origin", "")).startswith("cmux-page://")]
    out = []
    for page in pages:
        devtools(page["browser"], "Performance.enable")
        entry = {"browser": page["browser"], "origin": page.get("origin"), "path": page.get("path"),
                 "hidden": bool(page.get("hidden")), "loading": page.get("loading"),
                 "renderer_clients": page.get("renderer_clients")}
        probe = devtools(page["browser"], "Runtime.evaluate", {"expression": PAGE_PROBE, "returnByValue": True})
        try:
            entry.update(json.loads(probe["result"]["value"]))
        except (KeyError, TypeError, ValueError):
            entry["probe_error"] = probe
        out.append(entry)
    # An agent page's own probe (idleProbe.ts): every timer, frame and mutation it asks for in 3.5 s, by call site.
    for entry in out:
        if "cmux.agent" not in str(entry.get("origin")):
            continue
        reply = devtools(entry["browser"], "Runtime.evaluate", {
            "expression": IDLE_PROBE, "awaitPromise": True, "returnByValue": True, "timeout": 4500})
        try:
            entry["idle_probe"] = json.loads(reply["result"]["value"])
        except (KeyError, TypeError, ValueError):
            entry["idle_probe"] = {"error": reply}
    before = {entry["browser"]: metrics(entry["browser"]) for entry in out}
    time.sleep(seconds)  # sleep-ok: the measured window: the pages run with no call into them
    for entry in out:
        first, last = before[entry["browser"]], metrics(entry["browser"])
        if first and last:
            entry["metrics_per_s"] = {key: round((last.get(key, 0) - first.get(key, 0)) / seconds, 4)
                                      for key in PAGE_METRICS if key in last}
        devtools(entry["browser"], "Performance.disable")
    return out


def renderer_pids(procs: dict) -> list[int]:
    """The Chromium renderers among the app's processes (by the kind `bench_memory.owned` gives them)."""
    return [pid for pid, (kind, _cmd) in procs.items() if kind.startswith("cef-renderer")]


def measure(app_pid: int, bundle: str, windows: int, window: float, each=None, threads=None,
            renderer_threads=None) -> list[dict]:
    """Per process: kind, command and each window's CPU %, wakeups/s, switches/s, then the medians. `each(rows, index)`,
    if given, runs after each window with that window's rows (busiest first); a new window starts after it returns, so
    its own work (a `sample`) is never inside a measured window. `threads`, if given, gets one `app_threads` list per
    window (proc_pidinfo reads from outside the app: no call into it); `renderer_threads` gets one {pid: groups} per
    window for every Chromium renderer (a renderer's CPU with no page script names its compositor or IO threads)."""
    procs = bench_memory.owned(app_pid, bundle)

    def mark():
        return time.monotonic(), {pid: (bench_memory.usage(pid), switches(pid)) for pid in procs}

    spans = []
    for index in range(windows):
        before_threads = bench_memory.thread_times(app_pid) if threads is not None else None
        before_renderers = {pid: bench_memory.thread_times(pid) for pid in renderer_pids(procs)} \
            if renderer_threads is not None else None
        start = mark()
        time.sleep(window)  # the measured idle window: no call into the app or its processes
        spans.append((start, mark()))
        seconds = spans[-1][1][0] - start[0]
        if threads is not None:
            threads.append(app_threads(before_threads, bench_memory.thread_times(app_pid), seconds))
        if renderer_threads is not None:
            renderer_threads.append({pid: app_threads(before, bench_memory.thread_times(pid), seconds)
                                     for pid, before in before_renderers.items()})
        if each is not None:
            each(rows_of(procs, spans[-1:]), index)
    return rows_of(procs, spans)


def rows_of(procs: dict, spans: list) -> list[dict]:
    rows = []
    for pid, (kind, cmd) in procs.items():
        per = []
        for (t0, before), (t1, after) in spans:
            (u0, c0), (u1, c1) = before.get(pid, (None, None)), after.get(pid, (None, None))
            if u0 is None or u1 is None:
                continue
            span = max(t1 - t0, 1e-3)
            # Package-idle and interrupt wakeups apart (bench_memory.usage): on a busy Mac the first reads near 0.
            idle = (u1[5] - u0[5]) if len(u0) > 5 and len(u1) > 5 else None
            per.append({"cpu_pct": round(100 * (u1[3] - u0[3]) / 1e9 / span, 3),
                        "wakeups_per_s": round((u1[4] - u0[4]) / span, 2),
                        "idle_wakeups_per_s": round(idle / span, 2) if idle is not None else None,
                        "interrupt_wakeups_per_s": round((u1[4] - u0[4] - idle) / span, 2) if idle is not None else None,
                        "switches_per_s": round((c1 - c0) / span, 2) if c0 is not None and c1 is not None else None})
        if not per:
            continue

        def mid(key):
            values = sorted(w[key] for w in per if w[key] is not None)
            return values[len(values) // 2] if values else None
        rows.append({"pid": pid, "kind": kind, "command": cmd[:200], "windows": per,
                     "cpu_pct": mid("cpu_pct"), "wakeups_per_s": mid("wakeups_per_s"),
                     "idle_wakeups_per_s": mid("idle_wakeups_per_s"),
                     "interrupt_wakeups_per_s": mid("interrupt_wakeups_per_s"),
                     "switches_per_s": mid("switches_per_s")})
    rows.sort(key=lambda row: -(row["cpu_pct"] or 0))
    return rows


def listening_sockets(lsof_out: str) -> list[str]:
    """The unix socket paths in `lsof -F n` output (a connected end shows as `->0x...`, not a path)."""
    return [line[1:] for line in lsof_out.splitlines() if line.startswith("n/")]


def lsof_sockets(pid: int) -> list[str]:
    try:
        out = subprocess.run(["lsof", "-a", "-p", str(pid), "-U", "-F", "n"], capture_output=True, text=True,
                             timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    return listening_sockets(out)


def ask_socket(path: str, method: str, params: dict, timeout: float = 30) -> dict:
    """One JSON-RPC request on a daemon's unix socket, its reply's `result` (or {"error": ...})."""
    import socket as socketlib
    try:
        with socketlib.socket(socketlib.AF_UNIX, socketlib.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(path)
            conn.sendall((json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}) + "\n").encode())
            data = b""
            while True:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
                for line in data.split(b"\n")[:-1]:
                    try:
                        reply = json.loads(line)
                    except ValueError:
                        continue
                    if reply.get("id") == 1:
                        return reply["result"] if "result" in reply else {"error": reply.get("error")}
    except OSError as error:
        return {"error": f"{path}: {error}"}
    return {"error": f"{path}: closed with no reply"}


def socket_candidates(named: list[str]) -> list[str]:
    """Where a daemon's listening socket may be, from the names lsof gives its unix sockets: once each, the
    home's `acpmux.sock` first. A daemon binds at a short temporary name and renames it into place (lsof keeps
    the bound name: `<home>/.bea0e0/s`, gone by the time anyone reads it, cmux20-bench 2026-12-01), so the
    socket's own folder and the one above are asked for `acpmux.sock` too."""
    out: list[str] = []
    for path in named:
        folder = os.path.dirname(path)
        for candidate in (os.path.join(os.path.dirname(folder), "acpmux.sock"), os.path.join(folder, "acpmux.sock"), path):
            if candidate not in out:
                out.append(candidate)
    return out


def daemon_callers(rows: list[dict], minutes: float, ask=ask_socket) -> list[dict]:
    """Who asked each acpmux daemon that woke for what over the measured time (`_acpmux/callers` on that daemon's
    own socket): an idle daemon that wakes because a client asks (both of an idle app's daemons woke in a burst
    every 30 s, cmux20-bench 2026-12-01) is named by its callers, which no thread trace of the daemon shows."""
    since = int(math.ceil(minutes * 60)) + 60
    out = []
    for row in rows:
        if row.get("kind") != "acpmux-daemon" or not (row.get("wakeups_per_s") or 0) > 0:
            continue
        entry: dict = {"pid": row["pid"]}
        sockets = socket_candidates(lsof_sockets(row["pid"]))
        errors = []
        for path in sockets:
            got = ask(path, "_acpmux/callers", {"sinceSecs": since, "top": 30, "by": "requests"})
            if "error" in got:
                errors.append(str(got["error"])[:200])
                continue
            entry["callers"] = got
            entry["socket"] = path
            # What reached its chat watch thread (`_acpmux/chat_roots` "watch": messages, root-entry events, index
            # passes and the paths named most often): an idle daemon's chat watch woke about 90 times a second on
            # fleet Macs with one writer at 1 Hz (cmux23, 2026-12-06).
            roots = ask(path, "_acpmux/chat_roots", {})
            if "error" not in roots:
                entry["chat_watch"] = {"watch": roots.get("watch"), "watchErrors": roots.get("watchErrors"),
                                       "roots": [{"path": r.get("realPath") or r.get("path"), "harness": r.get("harness")}
                                                 for r in roots.get("roots") or [] if isinstance(r, dict)]}
            break
        if "callers" not in entry:
            entry["error"] = {"sockets": sockets, "errors": errors}
        out.append(entry)
    return out


# An idle app's clients reconnect to or reread from its daemon at most this often (per minute, per client and method).
# Leo, 2026-12-01: "but the rendering shouldn't affect them". Hidden chat pages whose link dropped asked again
# every few seconds, each time a full host lookup, a person-key enroll and a reread of their chat: 12 to 34 asks a
# minute per method, hundreds of MB of answers per 10 minutes, while every chat waited on capacity.
IDLE_REASK_PER_MIN = 1.0
IDLE_REASK_METHODS = frozenset({"initialize", "_acpmux/status", "_acpmux/person_enroll", "_acpmux/connections",
                                "_acpmux/events", "_acpmux/watch", "_acpmux/sessions"})


def idle_reasks(entries: list[dict], budget: float = IDLE_REASK_PER_MIN) -> list[dict]:
    """The (client, method) pairs of `daemon_callers` that asked an idle daemon more than `budget` times a minute:
    reconnects (`initialize`), host lookups, enrolls and rereads. An idle app asks none of them on a timer."""
    over = []
    for entry in entries:
        for caller in (entry.get("callers") or {}).get("callers") or []:
            for method in caller.get("methods") or []:
                rate = method.get("perMinute") or 0
                if method.get("method") in IDLE_REASK_METHODS and rate > budget:
                    over.append({"pid": entry.get("pid"), "client": caller.get("client"), "origin": caller.get("origin"),
                                 "method": method["method"], "per_minute": rate})
    return sorted(over, key=lambda row: -row["per_minute"])


def top_lines(pids: list[int]) -> str:
    """`top` idle wakeups (idlew) and CPU of PIDS over one 5 s sample, as a cross-check."""
    if not pids:
        return ""
    argv = ["top", "-l", "2", "-s", "5", "-stats", "pid,command,cpu,idlew,csw,threads"]
    for pid in pids[:20]:
        argv += ["-pid", str(pid)]
    try:
        out = subprocess.run(argv, capture_output=True, text=True, timeout=60).stdout
    except (OSError, subprocess.SubprocessError) as error:
        return f"(top failed: {error})"
    # The second sample is the one with rates.
    parts = out.split("PID ")
    return ("PID " + parts[-1]).rstrip() if len(parts) > 1 else out[-2000:]


def heaviest(text: str, lines: int = 45) -> str:
    """The call graph's first LINES lines and the 'Sort by top of stack' list of a `sample` report."""
    graph = text.split("Call graph:", 1)
    head = "\n".join(graph[1].splitlines()[:lines]) if len(graph) > 1 else ""
    tops = text.split("Sort by top of stack, same collapsed", 1)
    tail = "\n".join(tops[1].splitlines()[:20]) if len(tops) > 1 else ""
    return f"Call graph (first {lines} lines):\n{head}\nTop of stack:\n{tail}"


# Frames where an idle thread waits: never "the" busy frame.
WAIT_FRAMES = ("__psynch_cvwait", "semaphore_wait_trap", "semaphore_timedwait_trap", "kevent", "kevent64", "kevent_id",
               "mach_msg2_trap", "mach_msg_trap", "__workq_kernreturn", "__select", "__semwait_signal", "poll",
               "__ulock_wait", "__ulock_wait2", "read", "__read_nocancel", "accept", "__accept", "nanosleep",
               "__wait4", "waitid", "__sigsuspend", "__pselect", "__recvfrom")


def top_frame(text: str) -> str:
    """The busiest non-waiting frame of a `sample` report ('Sort by top of stack'), else its first frame."""
    tops = text.split("Sort by top of stack, same collapsed", 1)
    rows = []
    for line in (tops[1].splitlines()[1:] if len(tops) > 1 else []):
        m = re.match(r"^\s+(.+?)\s+(\d+)\s*$", line)
        if not m:
            if rows:
                break
            continue
        rows.append((m.group(1).strip(), int(m.group(2))))
    busy = [row for row in rows if row[0].split("  (in ")[0].strip() not in WAIT_FRAMES]
    pick = (busy or rows or [("", 0)])[0]
    return f"{pick[0]} x{pick[1]}" if pick[0] else ""


def sample(pid: int, kind: str, out: Path | None) -> str:
    target = (out or Path("/tmp")) / f"sample-{kind}-{pid}.txt"
    try:
        subprocess.run(["sample", str(pid), "5", "-mayDie", "-file", str(target)],
                       capture_output=True, text=True, timeout=90)
        text = target.read_text(errors="replace")
    except (OSError, subprocess.SubprocessError) as error:
        log(f"IDLE-CPU-SAMPLE {kind} pid={pid} failed: {error}")
        return ""
    log(f"IDLE-CPU-SAMPLE {kind} pid={pid} ({target.name})\n{heaviest(text)}\nIDLE-CPU-SAMPLE-END {kind} pid={pid}")
    return text


def seed_history(home: Path, chats: int, prompt_kb: int = 0) -> dict:
    """A person's agent history in HOME, as on a used Mac (a fresh home did not show the idle loop, cmux-ad m9):
    CHATS Claude Code transcripts over 40 projects, the same number of Codex rollouts, and a Codex state database in
    WAL mode whose writer was killed (its -wal and -shm stay, as after a hibernated Codex was stopped). Text only, no
    credential. Returns the counts."""
    import uuid as uuidlib
    day = time.strftime("%Y/%m/%d").split("/")
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime())
    ms = int(time.time() * 1000)
    codex = home / ".codex"
    (codex / "sessions" / day[0] / day[1] / day[2]).mkdir(parents=True, exist_ok=True)
    rows = []
    for i in range(chats):
        project = f"/Users/dev/work/p{i % 40}"
        sid = str(uuidlib.UUID(int=(0x1A << 120) + i))
        folder = home / ".claude" / "projects" / project.replace("/", "-")
        folder.mkdir(parents=True, exist_ok=True)
        lines = []
        for turn in range(6):
            lines.append({"type": "user", "isSidechain": False, "cwd": project, "sessionId": sid, "timestamp": stamp,
                          "message": {"role": "user", "content": f"chat {i} turn {turn}: fix the build"}})
            lines.append({"type": "assistant", "isSidechain": False, "cwd": project, "sessionId": sid,
                          "timestamp": stamp, "message": {"role": "assistant",
                                                          "content": [{"type": "text", "text": "done " * 40}]}})
        (folder / f"{sid}.jsonl").write_text("".join(json.dumps(line) + "\n" for line in lines))
        cid = str(uuidlib.UUID(int=(0x2B << 120) + i))
        rollout = codex / "sessions" / day[0] / day[1] / day[2] / f"rollout-{time.strftime('%Y-%m-%dT%H-%M-%S')}-{cid}.jsonl"
        rollout.write_text(json.dumps({"timestamp": stamp, "type": "session_meta", "payload": {
            "id": cid, "timestamp": stamp, "cwd": project, "originator": "codex_cli_rs"}}) + "\n"
            + json.dumps({"timestamp": stamp, "type": "event_msg", "payload": {
                "type": "user_message", "message": f"codex chat {i}: add a test"}}) + "\n")
        # A real Codex row keeps its first prompt three times (title, preview, first_user_message), ~29 KB each on a
        # busy Mac (#28771): --history-prompt-kb gives each Codex row a prompt of that size.
        prompt = f"codex chat {i}" + ("\ncontext line" * (prompt_kb * 80) if prompt_kb else "")
        rows.append((cid, str(rollout), ms // 1000, project, prompt, ms))
    # A child process writes the database and is killed with SIGKILL: its -wal and -shm stay with no writer.
    script = (
        "import sqlite3,sys,os,json\n"
        "c=sqlite3.connect(sys.argv[1]); c.execute('pragma journal_mode=wal')\n"
        "c.execute('create table threads (id text primary key, rollout_path text not null, created_at integer not null,"
        " updated_at integer not null, source text, cwd text not null, title text not null, has_user_event integer not"
        " null default 0, archived integer not null default 0, first_user_message text not null default \\'\\',"
        " created_at_ms integer, updated_at_ms integer, preview text not null default \\'\\', name text,"
        " originator text)')\n"
        "c.execute('create table thread_spawn_edges (parent_thread_id text not null, child_thread_id text not null"
        " primary key, status text not null)')\n"
        "for r in json.loads(sys.stdin.read()):\n"
        "  c.execute('insert into threads (id, rollout_path, created_at, updated_at, source, cwd, title, has_user_event,"
        " first_user_message, created_at_ms, updated_at_ms, preview, originator) values (?,?,?,?,\\'cli\\',?,?,1,?,?,?,?,"
        "\\'codex_cli_rs\\')', (r[0], r[1], r[2], r[2], r[3], r[4], r[4], r[5], r[5], r[4]))\n"
        "c.commit(); os.kill(os.getpid(), 9)\n")
    subprocess.run([sys.executable, "-I", "-c", script, str(codex / "state_5.sqlite")], input=json.dumps(rows),
                   text=True, timeout=600)
    left = sorted(p.name for p in codex.glob("state_5.sqlite*"))
    return {"claude_chats": chats, "codex_chats": chats, "codex_store_files": left}


WRITER = r"""
import json, os, random, sqlite3, sys, time
home, every, count_file = sys.argv[1], float(sys.argv[2]), sys.argv[3]
parent = os.getppid()
db = os.path.join(home, ".codex", "state_5.sqlite")
claude = sorted(os.path.join(r, f) for r, _, fs in os.walk(os.path.join(home, ".claude", "projects")) for f in fs
                if f.endswith(".jsonl"))
# A running Codex holds its state database open in WAL mode and writes it about once a second (#28771); a running
# Claude Code appends its transcript as it works. Both from outside cmux: no user action in the app.
conn = sqlite3.connect(db)
ids = [row[0] for row in conn.execute("select id from threads")]
n = 0
while os.getppid() == parent:   # the run that started it ended (also a SIGKILLed step): stop
    n += 1
    now = int(time.time() * 1000)
    conn.execute("update threads set updated_at = ?, updated_at_ms = ? where id = ?",
                 (now // 1000, now, random.choice(ids)))
    conn.commit()
    if claude:
        with open(random.choice(claude), "a") as f:
            f.write(json.dumps({"type": "assistant", "isSidechain": False, "timestamp": "2026-11-04T00:00:00.000Z",
                                "message": {"role": "assistant", "content": [{"type": "text", "text": f"step {n}"}]}})
                    + "\n")
    with open(count_file, "w") as f:
        f.write(str(n))
    time.sleep(every)
"""


def start_writers(home: Path, every: float, log_dir: Path) -> subprocess.Popen:
    """Agents at work outside cmux: one Codex state database write and one Claude Code transcript line every EVERY
    seconds (a stand-in for the Claude Code and Codex sessions in a person's terminals). It runs under HOME, so the
    launch smoke stops it with the app (by the run's root)."""
    log_dir.mkdir(parents=True, exist_ok=True)
    errors = open(log_dir / "writers.log", "ab")
    # Not a new session: the writer stays in the step's process group, so a step that is killed takes it along;
    # it also stops when its parent (this run) is gone.
    return subprocess.Popen([sys.executable, "-I", "-c", WRITER, str(home), str(every), str(log_dir / "writers.count")],
                            stdin=subprocess.DEVNULL, stdout=errors, stderr=errors)


def writer_writes(log_dir: Path) -> int:
    try:
        return int((log_dir / "writers.count").read_text() or 0)
    except (OSError, ValueError):
        return 0


def group_of(row: dict) -> str | None:
    """The bench's three groups: the app process, every acpmux process (also `cmux acp ...` inside cmux-tui), and
    every other cmux-tui process (daemons and terminal hosts). CEF helpers and the rest are in none."""
    if row["kind"] == "app":
        return "app"
    if row["kind"].startswith("acpmux") or " acp " in row["command"]:
        return "acpmux"
    if row["kind"].startswith("tui-daemon") or row["kind"] == "terminal-host":
        return "cmux_tui"
    return None


def bench_line(rows: list[dict], samples: dict) -> dict:
    """The DOGFOOD BENCH line (dogfood-bench/bench.py): per group, CPU % and wakeups/s summed over its processes, the
    mean over the LAST measured window; each process; and the busiest process with its top non-waiting stack frame."""
    line: dict = {}
    for name in ("app", "acpmux", "cmux_tui"):
        members = [row for row in rows if group_of(row) == name]
        last = [row["windows"][-1] for row in members]
        # A group with no process gets no numbers (never 0 %: the bench would read that as a rest).
        line[name] = {"n": 0} if not members else {
            "n": len(members), "cpu_pct": round(sum(w["cpu_pct"] for w in last), 3),
            "wakeups_per_s": round(sum(w["wakeups_per_s"] for w in last), 2)}
    line["processes"] = [{"kind": row["kind"], "pid": row["pid"], "group": group_of(row),
                          "cpu_pct": row["windows"][-1]["cpu_pct"], "wakeups_per_s": row["windows"][-1]["wakeups_per_s"]}
                         for row in rows if group_of(row)]
    if rows:
        top = rows[0]   # the process measure() ranks first and main() always samples
        line["busiest"] = {"kind": top["kind"], "pid": top["pid"], "cpu_pct": top["windows"][-1]["cpu_pct"],
                           "top_frame": top_frame(samples.get(top["pid"], ""))}
    return line


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--artifact", help="sha256:HEX of a fleet build's app zip (cmux-ci status JOB: artifact)")
    source.add_argument("--app", help="an app bundle on this Mac")
    parser.add_argument("--minutes", type=float, default=10.0, help="idle time before the measure")
    parser.add_argument("--window", type=float, default=60.0, help="seconds per measured window")
    parser.add_argument("--windows", type=int, default=3, help="measured windows (median judged)")
    parser.add_argument("--chats", type=int, default=0, help="agent chats with a finished turn, made before the idle")
    parser.add_argument("--fake-agent", default=str(HERE.parent.parent / "cmux-tui/crates/acpmux/tests/fake_agent.py"))
    parser.add_argument("--history-prompt-kb", type=int, default=0,
                        help="with --history: each Codex row's prompt size in KB (a busy Mac's rows: ~29)")
    parser.add_argument("--writers", type=float, default=0.0,
                        help="with --history: agents at work outside cmux, one Codex DB write and one Claude transcript "
                             "line every this many seconds during the idle period (0: none)")
    parser.add_argument("--history", type=int, default=0,
                        help="seed the fresh home with this many Claude Code and Codex chats (a used Mac's history)")
    parser.add_argument("--no-sample", action="store_true")
    parser.add_argument("--sample-each-window", action="store_true",
                        help="after each window: one IDLE-CPU-WINDOW line per daemon and `sample` of the busiest process")
    parser.add_argument("--budget-cpu", type=float, default=1.0, help="CPU %% of one core per daemon process")
    parser.add_argument("--budget-wakeups", type=float, default=1.0, help="wakeups per second per daemon process")
    parser.add_argument("--budget-reasks", type=float, default=IDLE_REASK_PER_MIN,
                        help="reconnects, host lookups, enrolls and rereads per minute per client and method "
                             "(idle_reasks)")
    parser.add_argument("--cef-switches", default=BENCH_CEF_SWITCHES,
                        help="extra Chromium switches, colon-separated (CMUX_NEXT_CEF_EXTRA_SWITCHES; development "
                             f"bundles of DEBUG builds); default {BENCH_CEF_SWITCHES} (see BENCH_CEF_SWITCHES), "
                             "'none' for none (the component updater on, as a person's app runs)")
    parser.add_argument("--peer-rows", type=int, default=0,
                        help=f"a peer acpmux with this many chats (more than {PEER_ROW_BATCH_MIN}: one batch) linked "
                             "to the app's daemon; needs --restart-at")
    parser.add_argument("--restart-at", type=float, default=None,
                        help="with --peer-rows: minutes into the idle period at which the app's acpmux restarts "
                             "with a batch of the peer's rows owed to every page (owed_restart)")
    parser.add_argument("--restart-cycles", type=int, default=3,
                        help="with --peer-rows: batches before the owed one, so the old run's positions pass the "
                             "new run's")
    parser.add_argument("--wake-trace", type=int, default=0,
                        help="after the windows: the app's own wakeup ledger over them (debug.wakeups), its main run "
                             "loop timers, and a System Trace of this many seconds (1-40; capped in size and "
                             "refused below 30 GiB free, thread_wakes.record) naming each app thread's wakeups")
    parser.add_argument("--wake-trace-target", default="app", choices=WAKE_TRACE_TARGETS,
                        help="with --wake-trace: whose threads the System Trace names: the app (default) or the "
                             "busiest process of a daemon kind (an idle acpmux daemon woke 11.4/s, cmux20-bench "
                             "2026-11-28, and only the app could be traced)")
    parser.add_argument("--cef-trace", type=int, default=0,
                        help="Chromium's own startup trace for this many seconds (30-600; a ring buffer of "
                             f"{CEF_TRACE_BUFFER_KB >> 10} MiB in a temporary folder removed after): tasks per second for "
                             "each thread and the place that posted them, the first 30 s (startup) left out")
    parser.add_argument("--show-chat", action="store_true",
                        help="with --chats: show the last chat's page before the idle (goToWorkspace), so the idle "
                             "is measured with an agent page shown and its prompt focused, as a person leaves it; "
                             "without it a fresh launch ends on whichever page it restored, shown on some runs only")
    parser.add_argument("--host-load", type=int, default=0,
                        help="busy-loop processes run through the measured windows (0-64): the daemons' wakeups on "
                             "a busy Mac, where every timer wakes late")
    parser.add_argument("--out")
    args = parser.parse_args(argv)
    args.parser = parser
    return args


def check_args(args: argparse.Namespace) -> None:
    parser = args.parser
    if args.show_chat and args.chats < 1:
        parser.error("--show-chat needs --chats 1 or more (a chat page to show)")
    if not 0 <= args.host_load <= 64:
        parser.error("--host-load must be 0 to 64 loops")
    if args.cef_trace != 0 and not 30 <= args.cef_trace <= 600:
        parser.error("--cef-trace must be 0 (off) or 30 to 600 seconds")
    import thread_wakes
    if not 0 <= args.wake_trace <= thread_wakes.MAX_SECONDS:
        parser.error(f"--wake-trace must be 0 (off) to {thread_wakes.MAX_SECONDS} seconds")
    if (args.windows < 1 or args.window <= 0 or args.minutes < 0 or args.chats < 0 or args.history < 0
            or not math.isfinite(args.writers) or not math.isfinite(args.window) or not math.isfinite(args.minutes)
            or args.writers < 0 or args.history_prompt_kb < 0 or (args.writers > 0 and args.history <= 0)):
        parser.error("--windows must be >= 1, --window > 0, --minutes, --chats, --history, --history-prompt-kb and "
                     "--writers >= 0, and --writers needs --history")
    if (args.peer_rows or args.restart_at is not None) and not (
            args.chats >= 1 and args.peer_rows > PEER_ROW_BATCH_MIN and args.restart_at is not None
            and math.isfinite(args.restart_at) and 0 <= args.restart_at <= args.minutes and args.restart_cycles >= 0):
        parser.error(f"--peer-rows must be > {PEER_ROW_BATCH_MIN} with --restart-at between 0 and --minutes, "
                     "--chats >= 1 (a shown agent page) and --restart-cycles >= 0")


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    check_args(args)
    out = Path(args.out) if args.out else None
    if out:
        out.mkdir(parents=True, exist_ok=True)
    cache = Path(os.environ.get("CI_SHARED_CACHE_DIR") or "/tmp") / "idle-cpu-apps"
    cache.mkdir(parents=True, exist_ok=True)
    try:
        app_source = fetch_app(args.artifact, cache) if args.artifact else Path(args.app)
    except (SystemExit, OSError, ValueError, subprocess.SubprocessError) as error:
        log(f"IDLE-CPU-VERDICT cannot-run the build could not be fetched: {error}")
        return 3
    result: dict = {"minutes": args.minutes, "window_s": args.window, "windows": args.windows, "chats": args.chats,
                    "host": os.uname().nodename, "artifact": args.artifact}
    verdict = {"status": 3, "why": "the launch did not reach the idle period"}

    def after_render(process, socket_path, env, app, out_dir, report):
        bundle = str(app)
        client = bench_memory.App(bundle, str(socket_path))
        made = 0
        if args.chats > 0:
            chats = bench_memory.FakeChats(client, bundle, args.fake_agent)
            for index in range(args.chats):
                workspace = chats.open(index)
                made += workspace is not None
                state["chat_workspace"] = workspace or state.get("chat_workspace")
            log(f"idle-cpu: {made} of {args.chats} chats made, their first turn answered")
            if made < args.chats:
                verdict.update(status=3, why=f"only {made} of {args.chats} chats were made")
                return []
        result["chats_made"] = made
        if args.show_chat:
            result["shown_chat"] = show_chat_page(client, state.get("chat_workspace"))
        if args.peer_rows:
            return idle_with_owed_restart(process, bundle, client, env)
        log(f"idle-cpu: idle {args.minutes:g} min from now, no call into the app")
        time.sleep(args.minutes * 60)  # sleep-ok: the idle period itself (--minutes, no call into the app)
        return measured(process, bundle, client, env)

    def idle_with_owed_restart(process, bundle, client, env):
        import idle_cost_load
        root = Path(tempfile.mkdtemp(prefix="idle-owed-"))
        peer = idle_cost_load.PeerDaemon(bundle, str(root), args.fake_agent)
        try:
            peer.start()
            made = sum(peer.new_chat(f"idle bench peer chat {i}") is not None for i in range(args.peer_rows))
            log(f"idle-cpu: the peer daemon has {made} of {args.peer_rows} chats")
            socket_path = bench_memory.FakeChats.acpmux_socket(bundle)
            ops = LiveOwedOps(process.pid, bundle, socket_path, peer, made, client, state.get("chat_workspace"))
            log(f"idle-cpu: idle {args.minutes:g} min from now; the app's acpmux restarts at {args.restart_at:g} min "
                "with a batch of the peer's rows owed")
            time.sleep(args.restart_at * 60)  # sleep-ok: the idle period before the restart
            started = time.monotonic()
            try:
                report = owed_restart(ops, args.restart_cycles)
            except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                verdict.update(status=3, why=f"the owed restart failed: {error}")
                return [verdict["why"]]
            result["owed_restart"] = report
            log("IDLE-CPU-RESTART " + json.dumps(report, sort_keys=True))
            rest = args.minutes * 60 - args.restart_at * 60 - (time.monotonic() - started)
            time.sleep(max(0.0, rest))  # sleep-ok: the rest of the idle period, no call into the app
            return measured(process, bundle, client, env)
        finally:
            peer.stop()
            shutil.rmtree(root, ignore_errors=True)

    def measured(process, bundle, client, env):
        if process.poll() is not None:
            verdict.update(status=1, why=f"the app exited during the idle period (status {process.returncode})")
            return [verdict["why"]]
        def each(window_rows, index):
            for row in window_rows:
                if group_of(row) in ("acpmux", "cmux_tui") or row["kind"] == "app":
                    log(f"IDLE-CPU-WINDOW {index + 1}/{args.windows} {row['kind']} pid={row['pid']} "
                        f"cpu_pct={row['cpu_pct']} wakeups_per_s={row['wakeups_per_s']}")
            if window_rows and index + 1 < args.windows:
                top = window_rows[0]
                text = sample(top["pid"], f"{top['kind']}-w{index + 1}", out)
                log(f"IDLE-CPU-WINDOW {index + 1}/{args.windows} busiest {top['kind']} pid={top['pid']} "
                    f"cpu_pct={top['cpu_pct']} top_frame={top_frame(text)!r}")

        threads: list = []
        renderer_threads: list = []
        wake_call = lambda: client.call("debug.wakeups", {"run_loop": True}, timeout=30)  # noqa: E731
        wakes_before = wake_call() if args.wake_trace else None
        with host_load(args.host_load) as loops:
            if loops:
                log(f"idle-cpu: {len(loops)} busy loops run through the windows (--host-load)")
            measured_from = time.monotonic()
            rows = measure(process.pid, bundle, args.windows, args.window,
                           each if args.sample_each_window and not args.no_sample else None, threads, renderer_threads)
            measured_to = time.monotonic()
        result["processes"] = rows
        if args.wake_trace:
            import thread_wakes
            result["wakeups"] = wake_report(wakes_before, wake_call())
            log("IDLE-CPU-WAKE-LEDGER " + json.dumps(result["wakeups"], sort_keys=True)[:4000])
            traced_pid, traced_kind = wake_trace_pid(args.wake_trace_target, process.pid, rows)
            result["thread_wakes_of"] = {"kind": traced_kind, "pid": traced_pid}
            traced = thread_wakes.record(traced_pid, args.wake_trace)
            # A sample right after names the threads the trace cannot (no pthread name): same tids.
            sampled = thread_wakes.sample_threads(sample(traced_pid, f"{traced_kind}-wake", out))
            name = executable_name(bundle) if traced_kind == "app" else traced_kind.split("-")[0]
            result["thread_wakes"] = traced.get("error") or thread_wake_rows(traced, sampled, name)
            log("IDLE-CPU-WAKE-THREADS " + json.dumps(result["thread_wakes"])[:4000])
        if cef_trace_dir:
            # Chromium writes the file when the trace's duration from its start has passed.
            deadline = time.monotonic() + args.cef_trace + 120
            target = os.path.join(cef_trace_dir, "cef-trace.json")
            while time.monotonic() < deadline and not (os.path.exists(target) and _settled(target)):
                time.sleep(2)
            result["cef_trace"] = read_cef_trace(cef_trace_dir, window=(measured_from, measured_to))
            result["cef_trace"]["measured_s"] = [round(measured_from, 1), round(measured_to, 1)]
            log("IDLE-CPU-CEF-TRACE " + json.dumps({k: v for k, v in result["cef_trace"].items()
                                                    if k not in ("events", "urls", "browser_tasks", "renderers")})[:6000])
            for row in result["cef_trace"].get("browser_tasks", [])[:25]:
                log("IDLE-CPU-CEF-BROWSER-TASK " + json.dumps(row)[:600])
            # One line per event: its naming arguments make a row long, and a cut line hides the rest.
            for row in result["cef_trace"].get("events", [])[:25]:
                log("IDLE-CPU-CEF-EVENT " + json.dumps(row)[:1500])
            for row in result["cef_trace"].get("urls", [])[:25]:
                log("IDLE-CPU-CEF-URL " + json.dumps(row)[:600])
            for row in result["cef_trace"].get("renderers", [])[:12]:
                log("IDLE-CPU-CEF-RENDERER " + json.dumps(row)[:800])
        result["app_threads"] = threads
        result["renderer_threads"] = [{str(pid): groups for pid, groups in window.items()} for window in renderer_threads]
        result["pages"] = page_activity(lambda method, params=None: client.call(method, params, timeout=30))
        for entry in result["pages"]:
            log("IDLE-CPU-PAGE " + json.dumps(entry, sort_keys=True))
        # The health model's parts that are not healthy and whether its one timer is armed: a part left slow or
        # failed re-arms the timer every few seconds at idle (app.health.tick in the wake ledger).
        try:
            result["health"] = client.call("debug.health", {}, timeout=30)
        except Exception as error:  # noqa: BLE001 - an older app or a closed socket: the run goes on
            result["health"] = {"error": str(error)}
        log("IDLE-CPU-HEALTH " + json.dumps(result["health"], sort_keys=True)[:4000])
        result["daemon_callers"] = daemon_callers(rows, args.minutes)
        for entry in result["daemon_callers"]:
            log("IDLE-CPU-DAEMON-CALLERS " + json.dumps(entry, sort_keys=True)[:6000])
        result["idle_reasks"] = idle_reasks(result["daemon_callers"], args.budget_reasks)
        for row in result["idle_reasks"]:
            log("IDLE-CPU-REASK " + json.dumps(row, sort_keys=True))
        result["chromium_dirs"] = chromium_dirs(Path(env["HOME"]))
        log("IDLE-CPU-CHROMIUM-DIRS " + json.dumps(result["chromium_dirs"][:24]))
        for index, groups in enumerate(threads):
            log(f"IDLE-CPU-THREADS {index + 1}/{args.windows} app " + " ".join(
                f"{entry['name']!r}x{entry['threads']}={entry['cpu_ms_per_s']}" for entry in groups[:16]))
        for index, window in enumerate(renderer_threads):
            for pid, groups in window.items():
                if groups and sum(entry["cpu_ms_per_s"] for entry in groups) >= 0.5:  # quiet renderers: no line
                    log(f"IDLE-CPU-THREADS {index + 1}/{args.windows} cef-renderer pid={pid} " + " ".join(
                        f"{entry['name']!r}x{entry['threads']}={entry['cpu_ms_per_s']}" for entry in groups[:16]))
        for row in rows:
            log(f"IDLE-CPU {row['kind']} pid={row['pid']} cpu_pct={row['cpu_pct']} wakeups_per_s={row['wakeups_per_s']} "
                f"idle_wakeups_per_s={row['idle_wakeups_per_s']} interrupt_wakeups_per_s={row['interrupt_wakeups_per_s']} "
                f"switches_per_s={row['switches_per_s']} windows={json.dumps([[w['cpu_pct'], w['wakeups_per_s']] for w in row['windows']])}")
        kinds: dict = {}
        for row in rows:
            entry = kinds.setdefault(row["kind"], {"n": 0, "cpu_pct": 0.0, "wakeups_per_s": 0.0})
            entry["n"] += 1
            entry["cpu_pct"] = round(entry["cpu_pct"] + row["cpu_pct"], 3)
            entry["wakeups_per_s"] = round(entry["wakeups_per_s"] + row["wakeups_per_s"], 2)
        result["kinds"] = kinds
        for kind, entry in sorted(kinds.items(), key=lambda item: -item[1]["cpu_pct"]):
            log(f"IDLE-CPU-KIND {kind} n={entry['n']} cpu_pct={entry['cpu_pct']} wakeups_per_s={entry['wakeups_per_s']}")
        top = top_lines([row["pid"] for row in rows if SAMPLE_KINDS.match(row["kind"]) or row["kind"] == "app"])
        log("IDLE-CPU-TOP\n" + top)
        samples: dict = {}
        if not args.no_sample:
            for index, row in enumerate(rows):   # rows are busiest first: the first one is always sampled
                if index == 0 or SAMPLE_KINDS.match(row["kind"]) or row["cpu_pct"] > args.budget_cpu:
                    samples[row["pid"]] = sample(row["pid"], row["kind"], out)
        result["bench"] = dict(bench_line(rows, samples), history=args.history, prompt_kb=args.history_prompt_kb,
                               writers=args.writers, writes=writer_writes(writer_dir))
        log("IDLE-CPU-JSON " + json.dumps(result["bench"], sort_keys=True))
        # The bundle's acpmux daemon: `acpmux daemon run`, or the same daemon inside cmux-tui (`cmux acp daemon run`).
        acp = [row for row in rows if row["kind"].startswith("acpmux-daemon") or " acp daemon run" in row["command"]]
        tui = [row for row in rows if row["kind"].startswith("tui-daemon") and " acp " not in row["command"]]
        if not acp or not tui:
            verdict.update(status=3, why="no " + " and no ".join(
                name for name, found in (("acpmux daemon", acp), ("cmux-tui daemon", tui)) if not found)
                + " of the bundle was measured")
            return []
        over = [row for row in rows if DAEMON_KINDS.match(row["kind"])
                and (row["cpu_pct"] > args.budget_cpu or row["wakeups_per_s"] > args.budget_wakeups)]
        result["over_budget"] = [{k: row[k] for k in ("kind", "pid", "cpu_pct", "wakeups_per_s")} for row in over]
        # A client that keeps reconnecting or rereading fails too, whatever the CPU it cost on this Mac.
        result["over_budget"] += [dict(row, kind="reask") for row in result.get("idle_reasks") or []]
        verdict["status"] = 1 if result["over_budget"] else 0
        writers = state.get("writers")
        if writers is not None:
            result["writers"]["writes"] = writer_writes(writer_dir)
            if writers.poll() is not None:
                verdict.update(status=3, why=f"the outside writers stopped (status {writers.returncode}; "
                                            f"{writer_dir / 'writers.log'})")
            elif result["writers"]["writes"] < 2:
                verdict.update(status=3, why="the outside writers wrote nothing")
        return []

    smoke.AFTER_RENDER = after_render
    # Idle CPU needs a launched app with a visible window and its first frame, not Home selected: a fresh launch of
    # feat opens a New Tab tab with Home in the sidebar (tip-watcher smoke check-01.png, 2026-11-04 11:35Z).
    smoke.READY = lambda snap: smoke.visible_windows(snap) > 0
    state: dict = {}
    writer_dir = (out or Path(tempfile.mkdtemp(prefix="idle-cpu-"))) / "writers"
    cef_trace_dir = None
    if args.cef_trace:
        import thread_wakes
        free = thread_wakes.free_bytes(tempfile.gettempdir())
        if free < thread_wakes.MIN_FREE:
            raise SystemExit(f"idle-cpu: only {free >> 30} GiB free; --cef-trace needs {thread_wakes.MIN_FREE >> 30} GiB")
        cef_trace_dir = tempfile.mkdtemp(prefix="cef-trace-")
        # Through the measured windows, not only the settle before them (557acd48).
        args.cef_trace = max(args.cef_trace, cef_trace_seconds(args.minutes, args.windows, args.window))
        args.cef_switches = join_switches(args.cef_switches, cef_trace_switches(
            os.path.join(cef_trace_dir, "cef-trace.json"), args.cef_trace))
    # A person's home has a login keychain: without one Chromium's Safe Storage dialog sits there (cmuxterm-hq#11994).
    smoke.PREPARE_HOME = with_cef_switches(smoke.login_keychain, args.cef_switches)
    if args.history > 0:
        def prepare(env):
            with_cef_switches(smoke.login_keychain, args.cef_switches)(env)
            result["history"] = seed_history(Path(env["HOME"]), args.history, args.history_prompt_kb)
            log(f"idle-cpu: home seeded: {json.dumps(result['history'])}")
            if args.writers > 0:
                writers = start_writers(Path(env["HOME"]), args.writers, writer_dir)
                state["writers"] = writers
                result["writers"] = {"every_s": args.writers, "pid": writers.pid}
                log(f"idle-cpu: outside agents write every {args.writers:g} s (pid {writers.pid})")
        smoke.PREPARE_HOME = prepare
    try:
        status = smoke.main(["--app", str(app_source), "--seconds", "5", "--startup-timeout", "180",
                             *(["--out", str(out / "launch")] if out else [])])
    except (SystemExit, OSError, ValueError, subprocess.SubprocessError) as error:
        verdict.update(status=3, why=f"{type(error).__name__}: {error}")
        status = 3
    if status != 0 and verdict["status"] == 0:
        verdict.update(status=3, why=f"the launch smoke exited {status}")
    over = result.get("over_budget") or []
    word = {0: "pass", 1: "fail"}.get(verdict["status"], "cannot-run")
    detail = "; ".join(f"{r['kind']} pid {r['pid']} cpu {r['cpu_pct']}% wakeups {r['wakeups_per_s']}/s" for r in over)
    if verdict["status"] != 0 and not detail:
        detail = verdict.get("why", "")
    context = (f"history={args.history} prompt_kb={args.history_prompt_kb} writers={args.writers:g}"
               f"/{(result.get('writers') or {}).get('writes', 0)}writes")
    log(f"IDLE-CPU-VERDICT {word} minutes={args.minutes:g} chats={result.get('chats_made', 0)} {context} "
        f"budget cpu<={args.budget_cpu}% wakeups<={args.budget_wakeups}/s per daemon process"
        + (f": {detail}" if detail else ""))
    if out:
        (out / "report.json").write_text(json.dumps(result, indent=2, sort_keys=True))
    return verdict["status"]


if __name__ == "__main__":
    sys.exit(main())
