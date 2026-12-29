#!/usr/bin/env python3
"""Run a build in the background of a CI job, and join it in a later step.

  background_build.py start --state DIR NAME -- COMMAND...
  background_build.py join  --state DIR NAME [--timeout SECONDS] [--cancel-on-failure] [--if-started]
  background_build.py stop  --state DIR

build-nightly-app starts the OptChat Chief and iPhone host builds with `start`
and they compile beside the Release build; a step after xcodebuild runs `join`
before the phase scripts copy them into the app.

`start` returns at once. COMMAND runs in its own session (process group), its
output in DIR/NAME.log. Its supervisor holds an exclusive flock on DIR/NAME.lock
from before `start` returns until COMMAND has exited and DIR/NAME.status holds
its exit status. `join` blocks on that lock (nothing polls), prints the log and
exits 0 only for status 0: a failed or killed build, or one that never started,
fails the joining step. `stop` (an always() cleanup step) kills the process
group of every build that has not finished, and never one that has.
With `--cancel-on-failure`, a failed build (3) or timeout (124) is
reported only after the process group stops. Cancellation failure returns 125.
"""

from __future__ import annotations

import argparse
import fcntl
import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parent))
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass


def paths(state: Path, name: str) -> dict[str, Path]:
    return {kind: state / f"{name}.{kind}" for kind in ("lock", "log", "status", "pid")}


def start(state: Path, name: str, command: list[str]) -> int:
    state.mkdir(parents=True, exist_ok=True)
    files = paths(state, name)
    if files["pid"].exists():
        print(f"error: {name} was already started in {state}", file=sys.stderr)
        return 2
    for kind in ("status", "log"):
        files[kind].unlink(missing_ok=True)
    lock = os.open(files["lock"], os.O_RDWR | os.O_CREAT, 0o644)
    # Taken here, before the supervisor exists, so a join that runs right after
    # start always waits. The supervisor inherits this open file description,
    # and with it the lock, which ends when the supervisor exits.
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    with open(files["log"], "wb") as log:
        supervisor = subprocess.Popen(
            [sys.executable, os.path.abspath(__file__), "_supervise", "--state", str(state),
             "--lock-fd", str(lock), name, "--", *command],
            stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
            start_new_session=True, pass_fds=(lock,))
    os.close(lock)
    files["pid"].write_text(f"{supervisor.pid}\n")
    print(f"started {name} in the background (process group {supervisor.pid}, log {files['log']})")
    return 0


def supervise(state: Path, name: str, lock_fd: int, command: list[str]) -> int:
    files = paths(state, name)
    started = time.monotonic()
    try:
        # close_fds (the default) keeps the lock from COMMAND and anything it
        # leaves running, so the lock ends with this process.
        status = 0
        # Tagged releases run the generator from the immutable checkout. Resolve
        # its Rust pin once before parallel cargo tree calls race rustup on a
        # cold Mac. Keep this inside the supervisor so other builds can overlap.
        if (name == "notices" and command[0] == "./scripts/cmux-next/generate-third-party-notices.sh"
                and command[1:3] == ["--tui-source", "tree"] and "--write-cargo-trees" in command
                and Path("cmux-tui/rust-toolchain.toml").is_file()):
            status = subprocess.call(["cargo", "--version"], cwd="cmux-tui", stdin=subprocess.DEVNULL)
        if status == 0:
            status = subprocess.call(command, stdin=subprocess.DEVNULL)
    except OSError as error:
        print(f"error: {name} could not start: {error}", flush=True)
        status = 127
    if status < 0:
        status = 128 - status
    print(f"{name} exited with status {status} after {time.monotonic() - started:.0f} s", flush=True)
    partial = files["status"].with_suffix(".status.partial")
    partial.write_text(f"{status}\n")
    os.replace(partial, files["status"])
    os.close(lock_fd)
    return 0


class Timeout(Exception):
    pass


_DEFAULT_SUBPROCESS_RUN = subprocess.run
_DEFAULT_SHUTIL_WHICH = shutil.which


def _group_has_live_members_proc(group: int) -> bool | None:
    if (
        not sys.platform.startswith("linux")
        or subprocess.run is not _DEFAULT_SUBPROCESS_RUN
        or shutil.which is not _DEFAULT_SHUTIL_WHICH
        or shutil.which("ps") not in ("/bin/ps", "/usr/bin/ps")
    ):
        return None
    ci_tree = sys.modules.get("ci_process_tree")
    if ci_tree is not None:
        rb = getattr(ci_tree, "run_bounded", None)
        if getattr(rb, "__module__", "") != "ci_process_tree" or getattr(rb, "__name__", "") != "run_bounded":
            return None
        if getattr(getattr(ci_tree, "subprocess", None), "run", _DEFAULT_SUBPROCESS_RUN) is not _DEFAULT_SUBPROCESS_RUN:
            return None
    group_bytes = str(group).encode("ascii")

    def _is_live_in_group(stat_path: str) -> bool:
        try:
            with open(stat_path, "rb") as fh:
                raw = fh.read()
        except OSError:
            return False
        rparen = raw.rfind(b")")
        if rparen < 0:
            return False
        fields = raw[rparen + 2 :].split(None, 3)
        return len(fields) >= 3 and fields[2] == group_bytes and not fields[0].startswith(b"Z")

    # Fast O(1) probe: the process group leader's PID equals the PGID.
    if _is_live_in_group(f"/proc/{group}/stat"):
        return True
    try:
        with os.scandir("/proc") as entries:
            for entry in entries:
                if entry.name.isdigit() and _is_live_in_group(f"{entry.path}/stat"):
                    return True
    except OSError:
        return None
    return False


def group_has_live_members(group: int) -> bool:
    try:
        os.killpg(group, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        # Darwin can report EPERM while the last members are exiting.
        pass
    # An unreaped zombie can keep the group visible to killpg but cannot
    # write output. Inspect only process groups and status, never arguments.
    fast = _group_has_live_members_proc(group)
    if fast is not None:
        return fast
    # Older build steps copy just this script and never request cancellation.
    from ci_process_tree import run_bounded

    listing = run_bounded(
        ["ps", "-A", "-o", "pgid=", "-o", "stat="],
        capture_output=True, text=True, check=True, timeout=2,
    ).stdout
    for row in listing.splitlines():
        fields = row.split()
        if len(fields) == 2 and fields[0] == str(group) and not fields[1].startswith("Z"):
            return True
    return False


def stop_process_group(files: dict[str, Path], name: str) -> bool:
    try:
        group = int(files["pid"].read_text().strip())
        if group <= 1 or group == os.getpgrp():
            raise ValueError("invalid background process group")
        if not group_has_live_members(group):
            return True
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(group, sig)
            except ProcessLookupError:
                pass
            except PermissionError:
                if group_has_live_members(group):
                    raise
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                if not group_has_live_members(group):
                    return True
                time.sleep(0.05)
        raise Timeout("process group is still active")
    except (ImportError, OSError, ValueError, subprocess.SubprocessError, Timeout) as error:
        safe_print(f"::error::could not confirm {name} stopped: {error}")
        return False


def join(
    state: Path,
    name: str,
    timeout: int,
    cancel_on_failure: bool = False,
    if_started: bool = False,
) -> int:
    files = paths(state, name)
    if not files["pid"].exists():
        if if_started:
            print(f"{name} was never started in {state}; skipping join")
            return 0
        # Return 1 so required joins still fail, without emitting a workflow ::error::
        # annotation that leaks out of best-effort `join ... || stop ...` early-abort steps.
        print(f"{name} was never started in {state}")
        return 1
    lock = os.open(files["lock"], os.O_RDONLY)

    def expire(_signum, _frame):
        raise Timeout()

    previous = signal.signal(signal.SIGALRM, expire)
    signal.alarm(timeout)
    started = time.monotonic()
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
    except Timeout:
        if not cancel_on_failure:
            print(f"::error::{name} did not finish within {timeout} s")
            return 1
        # If it finished as the alarm fired, handle its real status instead.
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if not stop_process_group(files, name):
                return 125
            print(f"::warning::{name} timed out after {timeout} s and was stopped")
            return 124
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)
        os.close(lock)
    waited = time.monotonic() - started
    print(f"::group::{name} (waited {waited:.0f} s for it)")
    if files["log"].exists():
        sys.stdout.write(files["log"].read_text(errors="replace"))
    print("::endgroup::", flush=True)
    status = files["status"].read_text().strip() if files["status"].exists() else ""
    if status == "0":
        print(f"{name} finished (waited {waited:.0f} s)")
        return 0
    detail = f"status {status}" if status else "it ended without a status: killed?"
    if cancel_on_failure:
        if not stop_process_group(files, name):
            return 125
        print(f"::warning::{name} failed ({detail}) and was stopped")
        return 3
    print(f"::error::{name} failed ({detail})")
    return 1


def stop(state: Path, only: str | None = None) -> int:
    for pid_file in sorted(state.glob("*.pid")) if state.is_dir() else []:
        name = pid_file.name[: -len(".pid")]
        if only and name != only:
            continue
        if paths(state, name)["status"].exists():
            continue
        group = int(pid_file.read_text().strip())
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(group, sig)
            except (ProcessLookupError, PermissionError):
                break
            safe_print(f"sent {signal.Signals(sig).name} to {name} (process group {group})")
            if sig == signal.SIGTERM:
                time.sleep(2)
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("start", "join", "stop", "_supervise"):
        sub = commands.add_parser(command)
        sub.add_argument("--state", required=True, type=Path)
        if command != "stop":
            sub.add_argument("name")
        else:
            # Optional: stop only this helper; without it every unfinished helper stops.
            sub.add_argument("name", nargs="?")
        if command == "join":
            sub.add_argument("--timeout", type=int, default=1800)
            sub.add_argument("--cancel-on-failure", action="store_true")
            sub.add_argument(
                "--if-started",
                "--allow-missing",
                dest="if_started",
                action="store_true",
                help="exit 0 without error when NAME was never started",
            )
        if command == "_supervise":
            sub.add_argument("--lock-fd", required=True, type=int)
        if command in ("start", "_supervise"):
            sub.add_argument("build", nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    if args.command in ("start", "_supervise"):
        build = args.build[1:] if args.build[:1] == ["--"] else args.build
        if not build:
            parser.error("a command is required after --")
        if args.command == "start":
            return start(args.state, args.name, build)
        return supervise(args.state, args.name, args.lock_fd, build)
    if args.command == "join":
        return join(args.state, args.name, args.timeout, args.cancel_on_failure, args.if_started)
    return stop(args.state, args.name)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
