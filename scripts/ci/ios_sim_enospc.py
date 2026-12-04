#!/usr/bin/env python3
"""A full disk in a cmux-next-ios-sim.sh step is the host's fault, not the change's (2026-12-04).

On cmux10s-mac-mini a UI test step's app install found no space ("App installation failed" for storage, "No space left
on device"), and xcodebuild retried it for 3490 s and ran no test; the step then failed as if the commit had. I29 hit
the same ENOSPC. The step now stops at the first such line and exits 75, the script's no-verdict exit (as when the
SwiftPM packages never resolve): the build-fleet controller reads 75 as no verdict (the check run is neutral, and it does
not stop the ref's other simulator steps), and the "No space left on device" in the step's summary line as the host's
disk_full class, the evidence that holds a host and runs its failed steps on another. `cmux ios verify` sends a slot
run that exits 75 to the fleet.

  ios_sim_enospc.py watch --dir WORK --pid PID [--interval S] [--grace S]
      Reads the new bytes of WORK's logs (*.log, at most three folders down; no result bundle, app or simulator set)
      every S seconds (5), and WORK's volume's free space. At the first full-disk line, or at two reads in a row under
      MIN_FREE_BYTES free (a log on a full volume takes no more lines, so the tool's own message may never land in it),
      it says so on stderr, stops PID's child processes and PID itself (SIGTERM; the step's EXIT trap then runs), sends
      SIGKILL to the children still there after --grace seconds (30), and exits 28. It writes no file: the disk is
      full. It exits 0 once PID is gone.
  ios_sim_enospc.py scan PATH...
      Prints the first full-disk line in PATHs and exits 0, else exits 1. A folder is its logs and its volume's free
      space (under MIN_FREE_BYTES is a full disk); `-` is stdin (a command's captured stderr).
"""
from __future__ import annotations

import argparse
import os
import re
import signal
import subprocess
import sys
import time

# A full disk as the step's tools say it: the errno's text (git, cp, rustc, xcodebuild's own writes; node says it in
# lower case), its name, Foundation's NSPOSIXErrorDomain code 28, and the simulator's app install refused for
# storage or space (xcodebuild test and simctl install: "App installation failed" then the reason, on a later line too).
FULL_DISK = re.compile(
    r"(?i:no space left on device)"
    r"|\bENOSPC\b"
    r"|NSPOSIXErrorDomain,?\s+[Cc]ode=28\b"
    r"|App installation failed[\s\S]{0,600}?\b(?:[Ss]torage|[Ss]pace)\b"
)
# Folders the watch never enters: result bundles, built products and the simulator device sets hold no step log.
SKIP_DIRS = (".xcresult", ".app", ".appex", ".xctest", ".framework", ".xcframework", ".dSYM")
SKIP_NAMES = {"sims", "ui-products", "home", "DerivedData"}
MAX_DEPTH = 3
# Free bytes under which WORK's volume is full: its writes (a log line, an app install) fail with ENOSPC.
MIN_FREE_BYTES = 64 << 20
# Bytes kept from the end of a log's last read, so a match split across two reads (or across lines) is still found.
OVERLAP = 4096


def find(text: str) -> str | None:
    """The first full-disk line in TEXT (the lines it spans, joined), at most 300 characters, or None."""
    m = FULL_DISK.search(text)
    if not m:
        return None
    start = text.rfind("\n", 0, m.start()) + 1
    end = text.find("\n", m.end())
    lines = [ln.strip() for ln in text[start:end if end >= 0 else len(text)].splitlines() if ln.strip()]
    line = lines[0] if len(lines) < 2 else f"{lines[0]} ... {lines[-1]}"
    return line[:300]


def logs(root: str):
    """WORK's step logs: *.log files, at most MAX_DEPTH folders down, outside SKIP_DIRS and SKIP_NAMES."""
    base = root.rstrip(os.sep).count(os.sep)
    for d, dirs, files in os.walk(root):
        if d.count(os.sep) - base >= MAX_DEPTH:
            dirs[:] = []
        dirs[:] = sorted(x for x in dirs if x not in SKIP_NAMES and not x.endswith(SKIP_DIRS))
        for f in sorted(files):
            if f.endswith(".log"):
                yield os.path.join(d, f)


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


def full_volume(path: str) -> str | None:
    """A full-disk line when PATH's volume has under MIN_FREE_BYTES free, else None."""
    free = free_bytes(path)
    if free is None or free >= MIN_FREE_BYTES:
        return None
    return f"{free >> 20} MiB free on the volume that holds {path}, under {MIN_FREE_BYTES >> 20} MiB"


def children(pid: int) -> list[int]:
    """Every process under PID (children, theirs, ...), from one `ps`."""
    try:
        out = subprocess.run(["ps", "-axo", "pid=,ppid="], capture_output=True, text=True, timeout=60).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    kids: dict[int, list[int]] = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
            kids.setdefault(int(parts[1]), []).append(int(parts[0]))
    found, todo = [], [pid]
    while todo:
        for c in kids.get(todo.pop(), []):
            if c not in found:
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


def watch(a) -> int:
    seen: dict = {}
    low = 0  # reads in a row under MIN_FREE_BYTES: one is a moment's dip, two is a full volume
    while alive(a.pid):
        hit = scan_paths(logs(a.dir), seen)
        where = os.path.relpath(hit[0], a.dir) if hit else "free space"
        volume = full_volume(a.dir)
        low = low + 1 if volume else 0
        line = hit[1] if hit else (volume if low >= 2 else None)
        if line:
            print(f"ios_sim_enospc: the disk is full, {where}: {line}; stopping the step "
                  "(No space left on device: the host's fault, no verdict)", file=sys.stderr, flush=True)
            stop(a.pid, a.grace)
            return 28
        time.sleep(a.interval)
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("watch")
    w.add_argument("--dir", required=True)
    w.add_argument("--pid", type=int, required=True)
    w.add_argument("--interval", type=float, default=5.0)
    w.add_argument("--grace", type=float, default=30.0)
    s = sub.add_parser("scan")
    s.add_argument("paths", nargs="+")
    a = ap.parse_args(argv)
    if a.cmd == "watch":
        return watch(a)
    for p in a.paths:
        if p == "-":
            line = find(sys.stdin.read())
        elif os.path.isdir(p):
            hit = scan_paths(logs(p))
            line = hit[1] if hit else full_volume(p)
        else:
            hit = scan_paths([p])
            line = hit[1] if hit else None
        if line:
            print(line)
            return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
