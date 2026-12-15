"""Stop every process still writing in a directory: an extractor a step timeout orphaned.

Usage: stop_writers.py DIR. Linux only (reads /proc); elsewhere it does nothing. Never fails.
"""

import os
import signal
import sys
import time


def holders(roots: set[str], skip: set[int]) -> dict[int, str]:
    """Processes with the directory as cwd, an open file in it, or its path on their command line."""
    found: dict[int, str] = {}
    try:
        names = os.listdir("/proc")
    except OSError:
        return found
    for name in names:
        if not name.isdigit() or int(name) in skip:
            continue
        base = f"/proc/{name}"
        try:
            with open(f"{base}/cmdline", "rb") as f:
                cmd = f.read().replace(b"\0", b" ").decode(errors="replace").strip()
        except OSError:
            continue
        if any(f" {root} " in f" {cmd} " or f" {root}/" in f" {cmd}" for root in roots):
            found[int(name)] = cmd
            continue
        links = ["cwd"]
        try:
            links += [f"fd/{fd}" for fd in os.listdir(f"{base}/fd")]
        except OSError:
            pass
        for link in links:
            try:
                target = os.readlink(f"{base}/{link}")
            except OSError:
                continue
            if any(target == root or target.startswith(root + "/") for root in roots):
                found[int(name)] = cmd
                break
    return found


def main() -> int:
    if len(sys.argv) != 2 or not os.path.isdir("/proc/self/fd"):
        return 0
    root = sys.argv[1].rstrip("/")
    roots = {root, os.path.realpath(root)}
    skip = {os.getpid(), os.getppid()}
    # A writer holds a file in the directory only while it writes one (tar between two entries holds none), so
    # one empty scan proves little: scan back to back until none has turned up for 3 s, bounded well under the
    # calling step's minute.
    deadline = time.monotonic() + 30
    last_seen = time.monotonic()
    stopped: set[int] = set()
    while time.monotonic() - last_seen < 3 and time.monotonic() < deadline:
        found = holders(roots, skip)
        if not found:
            time.sleep(0.005)
            continue
        last_seen = time.monotonic()
        for pid, cmd in found.items():
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                continue
            if pid not in stopped:
                stopped.add(pid)
                print(f"stop_writers: killed pid {pid} still writing in {root}: {cmd[:200]}")
    if not stopped:
        print(f"stop_writers: nothing was writing in {root}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as error:  # never fail the job over cleanup
        print(f"stop_writers: {error}")
        sys.exit(0)
