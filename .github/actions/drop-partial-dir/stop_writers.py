"""Stop every process with its cwd or an open file in a directory: an extractor a step timeout orphaned.

Usage: stop_writers.py DIR. Linux only (reads /proc); elsewhere it does nothing. Never fails.
"""

import os
import signal
import sys
import time


def holders(roots: set[str], skip: set[int]) -> dict[int, str]:
    found: dict[int, str] = {}
    try:
        names = os.listdir("/proc")
    except OSError:
        return found
    for name in names:
        if not name.isdigit() or int(name) in skip:
            continue
        base = f"/proc/{name}"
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
                try:
                    with open(f"{base}/cmdline", "rb") as f:
                        cmd = f.read().replace(b"\0", b" ").decode(errors="replace").strip()
                except OSError:
                    cmd = "?"
                found[int(name)] = cmd
                break
    return found


def main() -> int:
    if len(sys.argv) != 2 or not os.path.isdir("/proc/self/fd"):
        return 0
    root = sys.argv[1].rstrip("/")
    roots = {root, os.path.realpath(root)}
    skip = {os.getpid(), os.getppid()}
    # tar holds no file under the directory between two entries, so one empty scan proves little: keep scanning
    # until several in a row come back empty, bounded well under the calling step's minute.
    deadline = time.monotonic() + 20
    quiet = 0
    stopped: set[int] = set()
    while quiet < 5 and time.monotonic() < deadline:
        found = holders(roots, skip)
        if not found:
            quiet += 1
            time.sleep(0.2)
            continue
        quiet = 0
        for pid, cmd in found.items():
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                continue
            if pid not in stopped:
                stopped.add(pid)
                print(f"stop_writers: killed pid {pid} still writing in {root}: {cmd[:200]}")
        time.sleep(0.1)
    if not stopped:
        print(f"stop_writers: nothing was writing in {root}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as error:  # never fail the job over cleanup
        print(f"stop_writers: {error}")
        sys.exit(0)
