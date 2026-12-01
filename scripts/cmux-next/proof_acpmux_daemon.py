#!/usr/bin/env python3
"""The Cloud chat proof's own acpmux daemon, and which daemon answers on a run's acpmux home.

The published NEXT DEV app is signed, and a signed app passes its acpmux only a fixed list of variables
(AcpmuxDaemonLauncher.signedInheritedKeys, AcpmuxEnvironment.childEnvironment). The proof's
`--env ACPMUX_CI_ANTHROPIC_CHECK_BASE=...` on the app launch therefore never reached the daemon that checks
the made-up Claude login, and that daemon asked Anthropic, which refused it ("Anthropic refused this Claude
token", nightly 46680357562, job 142760227829, with the check stub up). So for `--model-stub` the proof
adds the Claude connection on a daemon it starts itself, on the run's fresh home with the switch in its own
environment, before the app launches, the way codex_chatgpt_import.py imports the Codex login; it then
stops that daemon and the app's own daemon takes the home over and reads the stored connection.

`owner` and `describe` say which process holds a home's socket, its executable and build, so a run's
evidence shows whether the daemon that answered was the one this run started (or the bundle's own), and
the proof fails fast, naming it, when another daemon holds the socket.
"""
from __future__ import annotations

import os
import signal
import subprocess
from pathlib import Path

SOCKET_WAIT_S = 30
STOP_WAIT_S = 20
VERSION_TIMEOUT_S = 10
SOCKET_NAME = "acpmux.sock"  # the app's own choice for a short custom home (AcpmuxEnvironment.defaultSocketPath)


def socket_path(home: Path) -> Path:
    return Path(home) / SOCKET_NAME


def daemon_env(acp_home: Path, user_home: Path, extra: dict[str, str]) -> dict[str, str]:
    """The user's basics, the run's home and socket, and `extra` (the CI switches). No other inherited
    CMUX_ or ACPMUX_ variable reaches it."""
    env = {k: v for k, v in os.environ.items() if k in ("PATH", "LANG", "USER", "LOGNAME", "SHELL", "TMPDIR")}
    env.update(HOME=str(user_home), ACPMUX_HOME=str(acp_home), ACPMUX_SOCKET=str(socket_path(acp_home)))
    env.update(extra)
    return env


def start(exe: Path, home: Path, extra: dict[str, str], user_home: Path | None = None,
          popen=subprocess.Popen, clock=None, sleep=None, wait_s: float = SOCKET_WAIT_S):
    """(process, why it did not start). The daemon runs in its own session; its log is `own-daemon.log` in
    the home."""
    import time
    clock = clock or time.monotonic
    sleep = sleep or time.sleep
    if not os.access(exe, os.X_OK):
        return None, f"no executable acpmux at {exe}"
    sock = socket_path(home)
    if os.path.lexists(sock):
        return None, f"{sock} exists before this run started a daemon on it"
    log_path = Path(home) / "own-daemon.log"
    try:
        with log_path.open("wb") as log:  # the child keeps its own copy of the fd
            proc = popen([str(exe), "daemon", "run"], env=daemon_env(home, user_home or Path.home(), extra),
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)
    except OSError as err:
        return None, f"starting acpmux failed: {err}"
    deadline = clock() + wait_s
    while not sock.exists():
        if proc.poll() is not None:
            return None, f"acpmux exited {proc.returncode} before its socket: {last_line(log_path)}"
        if clock() >= deadline:
            stop(proc)
            return None, f"acpmux made no socket within {wait_s:.0f} s: {last_line(log_path)}"
        sleep(0.5)
    return proc, ""


def last_line(path: Path) -> str:
    try:
        lines = [line for line in path.read_text(errors="replace").splitlines() if line.strip()]
    except OSError:
        return "(no log)"
    return (lines[-1] if lines else "(empty log)")[-300:]


def stop(proc) -> None:
    """Stops the daemon's own session (start_new_session made its pid the group's id); a pid of 0 or less is
    never signalled as a group (os.killpg(0) is the caller's own group)."""
    if proc is None or proc.poll() is not None:
        return
    own_group = isinstance(proc.pid, int) and proc.pid > 0
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            if not own_group:
                raise ProcessLookupError
            os.killpg(proc.pid, sig)
        except OSError:
            proc.terminate() if sig == signal.SIGTERM else proc.kill()
        try:
            proc.wait(timeout=STOP_WAIT_S)
            return
        except subprocess.TimeoutExpired:
            continue


def owners(sock: Path, run=subprocess.run) -> list[int]:
    """The pids holding the unix socket at `sock` (lsof's field output: `p<pid>` then `n<name>` lines)."""
    try:
        done = run(["/usr/sbin/lsof", "-nP", "-U", "-F", "pn"], capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        return []
    found, pid, want = [], None, str(sock)
    for line in (done.stdout or "").splitlines():
        if line.startswith("p") and line[1:].isdigit():
            pid = int(line[1:])
        elif line.startswith("n") and pid is not None and line[1:].strip() == want and pid not in found:
            found.append(pid)
    return found


def describe(pid: int, run=subprocess.run) -> dict:
    """{pid, exe, started, version} of one process; a field it could not read is None."""
    out: dict = {"pid": pid, "exe": None, "started": None, "version": None}
    for field, key in (("comm=", "exe"), ("lstart=", "started")):
        try:
            done = run(["/bin/ps", "-o", field, "-p", str(pid)], capture_output=True, text=True, timeout=10)
            out[key] = done.stdout.strip() or None if done.returncode == 0 else None
        except (OSError, subprocess.TimeoutExpired):
            pass
    if out["exe"] and out["exe"].startswith("/"):
        try:
            done = run([out["exe"], "--version"], capture_output=True, text=True, timeout=VERSION_TIMEOUT_S)
            out["version"] = (done.stdout or done.stderr).strip().splitlines()[0][:200] if done.returncode == 0 else None
        except (OSError, subprocess.TimeoutExpired, IndexError):
            pass
    return out


def answering(home: Path, expected_exe: Path, own_pid: int | None = None, run=subprocess.run) -> dict:
    """Which daemon holds the run's home socket: {"socket", "daemons": [describe...], "foreign": why or None}.
    Foreign: a holder that is not `own_pid` (when given) or whose executable is not `expected_exe`. A holder
    whose executable could not be read is not called foreign."""
    sock = socket_path(home)
    daemons = [describe(pid, run=run) for pid in owners(sock, run=run)]
    foreign = None
    for d in daemons:
        if own_pid is not None and d["pid"] != own_pid:
            foreign = f"pid {d['pid']} ({d['exe']}) holds {sock}, not the daemon this run started (pid {own_pid})"
        elif own_pid is None and d["exe"] and os.path.realpath(d["exe"]) != os.path.realpath(expected_exe):
            foreign = f"pid {d['pid']} runs {d['exe']}, not the launched app's acpmux {expected_exe}"
        if foreign:
            break
    return {"socket": str(sock), "daemons": daemons, "foreign": foreign}
