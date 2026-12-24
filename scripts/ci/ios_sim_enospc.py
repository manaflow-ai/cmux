#!/usr/bin/env python3
"""A full disk in a cmux-next-ios-sim.sh step is the host's fault, not the change's (2026-12-04).

On a fleet mini a UI test step's app install found no space ("This app can't be installed because there isn't
enough storage", "No space left on device"), and xcodebuild retried it for 3490 s and ran no test; the step then failed
as if the commit had. The step now stops at the first sign and exits 75, the script's no-verdict exit (as when the
SwiftPM packages never resolve): the build-fleet controller reads 75 as no verdict (the check run is neutral, and it does
not stop the ref's other simulator steps), and the "No space left on device" in the step's summary line as the host's
disk_full class, host evidence toward holding the host. `cmux ios verify` and scripts/ci/ios-sim-run send a slot run
that exits 75 to the fleet.

What counts (review of cmux#74521: a bare ENOSPC, or "App installation failed" with "Storage" anywhere after it, in any
log, also matched source lines a compiler quotes and test output):
  - a full-disk line (FULL_DISK: the errno's own text, Foundation's code 28, the simulator installer's "not enough
    storage") in the run's own logs, the *.log files directly in WORK, which the step wiped when it started, and only
    while one of the step's volumes is nearly full (under LOW_FREE_BYTES), then or earlier in the run;
  - or one of the step's volumes under MIN_FREE_BYTES at two reads in a row (a log on a full volume takes no more
    lines, so the tool's own message may never land in it).

  ios_sim_enospc.py watch --dir WORK --pid PID [--volume PATH]... [--interval S] [--grace S]
      Reads the new bytes of WORK's logs and the free space of WORK's volume and each --volume's every S seconds (5).
      At a full disk it stops PID's child processes and PID itself (SIGTERM; the step's EXIT trap then runs), sends
      SIGKILL to the children still there after --grace seconds (30), and only then says so on stderr. It writes no
      file: the disk is full. Its verdict is its exit status, which the step's cleanup reads with `kill; wait` before
      it frees anything (the simulator set it removes can be the very space that ran out, so a scan after cleanup
      finds a disk with room and no line): once it has stopped the step it ignores that SIGTERM and exits 28 (FULL);
      otherwise the SIGTERM ends it with 27 (LOW) when a volume was nearly full at some read, else 0. It exits 0
      when PID ends without asking.
  ios_sim_enospc.py scan [--low] [--volume PATH]... PATH...
      Prints the first full-disk line in PATHs and exits 0 when a volume was nearly full (--low: the watch saw one; or
      one of PATHs' and --volume's volumes is under LOW_FREE_BYTES now), else exits 1. A folder is its logs, as the
      watch reads them, and its volume (under MIN_FREE_BYTES is a full disk by itself); `-` is stdin (a command's
      captured stderr).
"""
from __future__ import annotations

import argparse
import os
import re
import signal
import subprocess
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

# A full disk as the step's tools say it: strerror(ENOSPC) (git, cp, rustc "(os error 28)", Python "[Errno 28]",
# xcodebuild's own writes, Foundation's description; the build-fleet controller's disk_full signature), Node's
# lower-case form, Foundation's NSPOSIXErrorDomain code 28, and the simulator installer refusing an app for storage
# (MIInstallerErrorDomain, a fleet mini 2026-12-04: "This app can't be installed because there isn't enough
# storage", either apostrophe).
FULL_DISK = re.compile(
    r"No space left on device"
    r"|\bENOSPC: no space left on device"
    r"|NSPOSIXErrorDomain,?\s+[Cc]ode=28\b"
    r"|can[’']t be installed because there isn[’']t enough storage"
)
# Free bytes under which a volume is full: its writes (a log line, an app install) fail with ENOSPC.
MIN_FREE_BYTES = 64 << 20
# Free bytes under which a volume is nearly full: a full-disk line counts only while (or after) one is. A compiler
# that quotes a source line saying "No space left on device", or a test that prints it, on a host with room is not a
# full disk. The simulator installer refused that mini's app with the Data volume at a few MiB; a cloud Mac was at 0.
LOW_FREE_BYTES = 1 << 30
# Bytes kept from the end of a log's last read, so a match split across two reads is still found.
OVERLAP = 4096
# The watch's exit statuses (scripts/ci/cmux-next-ios-sim.sh cleanup reads them).
FULL, LOW = 28, 27


def find(text: str) -> str | None:
    """The first full-disk line in TEXT, at most 300 characters, or None."""
    m = FULL_DISK.search(text)
    if not m:
        return None
    start = text.rfind("\n", 0, m.start()) + 1
    end = text.find("\n", m.end())
    return text[start:end if end >= 0 else len(text)].strip()[:300]


def logs(root: str):
    """The run's own logs: the *.log files directly in WORK (cmux-next-ios-sim.sh writes each tool's output there as
    $work/NAME.log, in a folder it wiped when it started). No subfolder: a result bundle, the simulator set, a nested
    checkout or the pair rig holds other programs' output."""
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return
    for f in names:
        p = os.path.join(root, f)
        if f.endswith(".log") and os.path.isfile(p):
            yield p


def read_new(path: str, seen: dict) -> str:
    """PATH's bytes since the last read (with OVERLAP before them); from the start when it was cut or replaced."""
    try:
        size = os.path.getsize(path)
        start = seen.get(path, 0)
        if size < start:
            start = 0
        if size == start:
            return ""
        with open(path, "rb") as f:
            f.seek(max(0, start - OVERLAP))
            data = f.read(size - max(0, start - OVERLAP))
        seen[path] = size
        return data.decode("utf-8", "replace")
    except OSError:
        return ""


def scan_paths(paths, seen: dict | None = None):
    """(path, line) of the first full-disk line in PATHS, or None."""
    seen = {} if seen is None else seen
    for p in paths:
        line = find(read_new(p, seen))
        if line:
            return p, line
    return None


def free_bytes(path: str) -> int | None:
    """Free bytes on PATH's volume for this user, or None when unread."""
    try:
        st = os.statvfs(path)
    except OSError:
        return None
    return st.f_bavail * st.f_frsize


def lowest(paths) -> tuple[str, int] | None:
    """(path, free bytes) of the PATH whose volume has the least free space, or None when none was read."""
    best = None
    for p in paths:
        free = free_bytes(p)
        if free is not None and (best is None or free < best[1]):
            best = (p, free)
    return best


def volume_line(path: str, free: int, under: int) -> str:
    return f"{free >> 20} MiB free on the volume that holds {path}, under {under >> 20} MiB"


def _proc_children_map() -> dict[int, list[int]] | None:
    """Build ppid -> [pid, ...] directly from /proc on Linux (zero ps forks); None if /proc unavailable."""
    if not os.path.isdir("/proc"):
        return None
    kids: dict[int, list[int]] = {}
    try:
        with os.scandir("/proc") as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                try:
                    with open(f"/proc/{name}/stat", "rb") as handle:
                        data = handle.read()
                except OSError:
                    continue
                rparen = data.rfind(b")")
                if rparen == -1:
                    continue
                rest = data[rparen + 2:].split(None, 3)
                if len(rest) >= 2 and rest[1].isdigit():
                    kids.setdefault(int(rest[1]), []).append(int(name))
    except OSError:
        return None
    return kids


def children(pid: int) -> list[int]:
    """Every process under PID (children, theirs, ...), from /proc on Linux else `ps` (asked up to three times:
    a host out of processes can refuse its fork once)."""
    kids = _proc_children_map()
    if kids is None:
        out = None
        for attempt in range(3):
            try:
                r = run_bounded(["ps", "-axo", "pid=,ppid="], capture_output=True, text=True, timeout=60)
                if r.returncode == 0:
                    out = r.stdout
                    break
            except (OSError, subprocess.SubprocessError):
                pass
            time.sleep(1)
        if out is None:
            return []
        kids = {}
        for line in out.splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                kids.setdefault(int(parts[1]), []).append(int(parts[0]))
    found: list[int] = []
    seen: set[int] = set()
    todo = [pid]
    while todo:
        for c in kids.get(todo.pop(), ()):
            if c not in seen:
                seen.add(c)
                found.append(c)
                todo.append(c)
    return found


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def signal_all(pids, sig) -> None:
    for p in pids:
        try:
            os.kill(p, sig)
        except (ProcessLookupError, PermissionError):
            pass


def stop(pid: int, grace: float) -> None:
    """SIGTERM to PID's processes and PID (whose EXIT trap cleans up), then SIGKILL to the processes left after GRACE.
    PID itself is never killed: its cleanup must run."""
    me = os.getpid()
    kids = [p for p in children(pid) if p != me]
    signal_all(kids, signal.SIGTERM)
    signal_all([pid], signal.SIGTERM)
    deadline = time.monotonic() + grace
    while time.monotonic() < deadline and any(alive(p) for p in kids):
        time.sleep(0.5)
    signal_all([p for p in kids if alive(p)], signal.SIGKILL)


def say(msg: str) -> None:
    """A line on stderr, which may be a log on the full disk: a write that fails is dropped, never the watch's end."""
    try:
        print(msg, file=sys.stderr, flush=True)
    except OSError:
        pass


class Asked(Exception):
    """The step's cleanup asked the watch for its verdict (SIGTERM)."""


def watch(a) -> int:
    seen: dict = {}
    volumes = [a.dir, *a.volume]
    under = 0  # reads in a row with a volume under MIN_FREE_BYTES: one is a moment's dip, two is a full volume
    low_seen = False  # a volume was under LOW_FREE_BYTES at some read
    hit = None  # the first full-disk line read: it counts once a volume is nearly full, as cleanup's scan counts it
    state = {"decided": False, "asked": False}

    def on_term(signum, frame):
        state["asked"] = True
        if not state["decided"]:
            raise Asked()

    signal.signal(signal.SIGTERM, on_term)
    try:
        while alive(a.pid):
            hit = hit or scan_paths(logs(a.dir), seen)
            low = lowest(volumes)
            nearly = low is not None and low[1] < LOW_FREE_BYTES
            low_seen = low_seen or nearly
            under = under + 1 if low is not None and low[1] < MIN_FREE_BYTES else 0
            why = None
            if hit and low_seen:
                where = volume_line(*low, LOW_FREE_BYTES) if nearly else "a volume was nearly full earlier in the run"
                why = f"{os.path.basename(hit[0])}: {hit[1]} ({where})"
            elif under >= 2:
                why = volume_line(*low, MIN_FREE_BYTES)
            if why:
                # Decided: from here the cleanup's ask (SIGTERM) only marks that it asked, and gets FULL. Stop first,
                # say it after (the line may go to a log on the full disk), and stay until the cleanup asks.
                state["decided"] = True
                stop(a.pid, a.grace)
                say(f"ios_sim_enospc: the disk is full ({why}): stopped the step. No space left on device: the "
                    "host's fault, no verdict")
                while alive(a.pid) and not state["asked"]:
                    time.sleep(0.2)
                return FULL
            time.sleep(a.interval)
    except Asked:
        # The cleanup's ask, before it frees anything: one last look at the volumes.
        low = lowest(volumes)
        return LOW if low_seen or (low is not None and low[1] < LOW_FREE_BYTES) else 0
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("watch")
    w.add_argument("--dir", required=True)
    w.add_argument("--pid", type=int, required=True)
    w.add_argument("--volume", action="append", default=[])
    w.add_argument("--interval", type=float, default=5.0)
    w.add_argument("--grace", type=float, default=30.0)
    s = sub.add_parser("scan")
    s.add_argument("--low", action="store_true", help="the watch saw a volume under LOW_FREE_BYTES (its exit 27)")
    s.add_argument("--volume", action="append", default=[])
    s.add_argument("paths", nargs="+")
    a = ap.parse_args(argv)
    if a.cmd == "watch":
        return watch(a)
    dirs = [p for p in a.paths if p != "-" and os.path.isdir(p)]
    low = lowest([*dirs, *a.volume])
    if low is not None and low[1] < MIN_FREE_BYTES:
        print(volume_line(*low, MIN_FREE_BYTES))
        return 0
    if not (a.low or (low is not None and low[1] < LOW_FREE_BYTES)):
        return 1
    for p in a.paths:
        if p == "-":
            line = find(sys.stdin.read())
        elif os.path.isdir(p):
            hit = scan_paths(logs(p))
            line = hit[1] if hit else None
        else:
            hit = scan_paths([p])
            line = hit[1] if hit else None
        if line:
            print(line)
            return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
