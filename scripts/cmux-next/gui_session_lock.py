#!/usr/bin/env python3
"""Hold this macOS user's GUI session for one CI job, so two proof jobs never share it.

Two runner slots on one Mac run as one user (cmuxs-mac-mini-6: glaeda-9 and glaeda-12, both
mac-gui, both /Users/cmux). Their proof jobs then share that user's app session and its owner
socket, ~/.secrets/cmuxterm-dev.env and the dev auth profile: each launch stops "leftover proof
copies" (the other job's live app) and the session's owner, and each job's last step deletes the
other's sign-in. Run 46680357562's Claude prod leg launched NIGHTLY while the Codex staging leg's
app ran on the same user: `cmux daemon stop` timed out after 30 s and the launched app never
answered `app identify` (8 of 9 probes timed out in 240 s); the Codex prod leg on the other slot
then launched the same NIGHTLY in 5 s.

    python3 -I scripts/cmux-next/gui_session_lock.py acquire [--wait SECONDS] [--label TEXT]
    python3 -I scripts/cmux-next/gui_session_lock.py release

`acquire` starts a holder process that takes an exclusive flock on a file under the user's home
and keeps it until `release` stops it or the runner ends the job (the runner stops a job's
leftover processes; a dead holder's flock is gone with it, so no lock outlives its job). It
returns once the holder has the lock, or exits 1 after --wait seconds naming who holds it.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import select
import signal
import sys
import time
from pathlib import Path

LOCK_ENV = "CMUX_GUI_SESSION_LOCK"


def lock_path() -> Path:
    return Path(os.environ.get(LOCK_ENV) or Path.home() / "Library/Caches/cmux-ci/gui-session.lock")


def pid_path(lock: Path) -> Path:
    # Per runner slot: the holder this job started, for `release`.
    temp = os.environ.get("RUNNER_TEMP")
    return Path(temp) / "gui-session-lock.pid" if temp else lock.with_suffix(".pid")


def holder_text(lock: Path) -> str:
    try:
        return lock.read_text().strip() or "unknown"
    except OSError:
        return "unknown"


def hold(lock: Path, write_fd: int, label: str) -> None:
    """In the holder: take the flock, say so on WRITE_FD, then wait to be stopped."""
    fd = os.open(lock, os.O_RDWR | os.O_CREAT, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX)
    os.ftruncate(fd, 0)
    os.write(fd, json.dumps({"label": label, "pid": os.getpid(), "since": int(time.time())}).encode())
    os.write(write_fd, b"held\n")
    os.close(write_fd)
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    while True:
        signal.pause()


def acquire(wait: float, label: str) -> int:
    lock = lock_path()
    lock.parent.mkdir(parents=True, exist_ok=True)
    read_fd, write_fd = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(read_fd)
        os.setsid()  # outlives this step's shell; the runner still stops it at the job's end
        devnull = os.open(os.devnull, os.O_RDWR)
        for each in (0, 1, 2):
            os.dup2(devnull, each)
        try:
            hold(lock, write_fd, label)
        finally:
            os._exit(1)
    os.close(write_fd)
    started = time.monotonic()
    ready, _, _ = select.select([read_fd], [], [], wait)
    said = os.read(read_fd, 16) if ready else b""
    os.close(read_fd)
    if said.startswith(b"held"):
        pid_path(lock).write_text(str(pid))
        print(f"gui session lock: held by pid {pid} after {round(time.monotonic() - started)} s ({lock})")
        return 0
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
    print(f"::error title=GUI session busy::infra: another CI job holds this Mac user's GUI session "
          f"for over {round(wait)} s: {holder_text(lock)} ({lock})")
    return 1


def release() -> int:
    path = pid_path(lock_path())
    try:
        pid = int(path.read_text().strip())
    except (OSError, ValueError):
        print("gui session lock: none held by this job")
        return 0
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    path.unlink(missing_ok=True)
    print(f"gui session lock: released (pid {pid})")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="verb", required=True)
    take = sub.add_parser("acquire")
    take.add_argument("--wait", type=float, default=2700)
    take.add_argument("--label", default=" ".join(filter(None, (
        os.environ.get("GITHUB_REPOSITORY"), "run", os.environ.get("GITHUB_RUN_ID"),
        "job", os.environ.get("GITHUB_JOB"), "runner", os.environ.get("RUNNER_NAME")))) or "unknown")
    sub.add_parser("release")
    args = parser.parse_args()
    return acquire(args.wait, args.label) if args.verb == "acquire" else release()


if __name__ == "__main__":
    sys.exit(main())
