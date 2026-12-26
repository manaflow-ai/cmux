#!/usr/bin/env python3
"""End every terminal of a tagged cmux-next build's daemon and check that no
PTY outlives it (cmux-tui `terminal-reap-v1`).

Test and bench scripts call `end_terminals()` as their last step. It finds
the tag's daemon (`server status`, never starting one), records its
terminal hosts (`cmux-tui __terminal-host`, one PTY each), sends
`shutdown-daemon {end_terminals:true}` on a fresh unsubscribed socket, and
waits for those hosts to exit. The app reconnects and starts a new daemon
afterwards; kill the tagged instance when done.

Usage:
  scripts/cmux-next/daemon_teardown.py --tag <tag> [--binary <cmux-tui>]
Exit 1 when a host outlived the shutdown.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import socket
import subprocess
import sys
import time


_DEFAULT_SUBPROCESS_RUN = subprocess.run


def _linux_read_cmdline(pid: int, proc: str = "/proc") -> list[str]:
    try:
        with open(f"{proc}/{pid}/cmdline", "rb") as fh:
            raw = fh.read()
    except OSError:
        return []
    if not raw:
        return []
    return [part.decode("utf-8", "replace") for part in raw.rstrip(b"\x00").split(b"\x00")]


def _linux_stat_ppid_state(pid: int, proc: str = "/proc") -> tuple[int, str] | None:
    try:
        with open(f"{proc}/{pid}/stat", "r", encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError:
        return None
    rp = text.rfind(")")
    if rp < 0:
        return None
    fields = text[rp + 2:].split()
    if len(fields) < 2:
        return None
    try:
        return int(fields[1]), fields[0]
    except ValueError:
        return None


def _linux_app_binary_for_tag(tag: str, proc: str = "/proc") -> str | None:
    needle = f"cmux DEV {tag}.app/Contents/"
    marker = ".app/"
    try:
        with os.scandir(proc) as it:
            pids = sorted(int(e.name) for e in it if e.name.isdigit())
    except OSError:
        return None
    me = {os.getpid(), os.getppid()}
    for pid in pids:
        if pid in me:
            continue
        argv = _linux_read_cmdline(pid, proc)
        if not argv:
            continue
        joined = " ".join(argv)
        if needle in joined:
            comm = argv[0]
            if marker in comm:
                return comm[: comm.index(marker) + 4] + "/Contents/Resources/bin/cmux-tui"
            return None
    return None


def _linux_terminal_hosts(daemon_pid: int, proc: str = "/proc") -> set[int]:
    pids: set[int] = set()
    try:
        with os.scandir(proc) as it:
            for entry in it:
                if not entry.name.isdigit():
                    continue
                pid = int(entry.name)
                st = _linux_stat_ppid_state(pid, proc)
                if st is None or st[0] != daemon_pid:
                    continue
                argv = _linux_read_cmdline(pid, proc)
                if argv and "__terminal-host" in " ".join(argv):
                    pids.add(pid)
    except OSError:
        return set()
    return pids


def _linux_alive(pids: set[int], proc: str = "/proc") -> set[int]:
    live: set[int] = set()
    for pid in pids:
        st = _linux_stat_ppid_state(pid, proc)
        if st is not None and not st[1].startswith("Z"):
            live.add(pid)
    return live


def app_binary_for_tag(tag: str) -> str | None:
    """The tagged app's bundled cmux-tui, from a running process of its bundle (any of them: the first `.app/` of its
    path is the bundle, and a bench build's executable is not `cmux DEV`)."""
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        return _linux_app_binary_for_tag(tag)
    out = subprocess.run(["pgrep", "-f", f"cmux DEV {tag}.app/Contents/"], capture_output=True, text=True, timeout=10).stdout.split()
    if not out:
        return None
    comm = subprocess.run(["ps", "-o", "comm=", "-p", out[0]], capture_output=True, text=True, timeout=10).stdout.strip()
    marker = ".app/"
    if marker not in comm:
        return None
    return comm[: comm.index(marker) + 4] + "/Contents/Resources/bin/cmux-tui"


def daemon_env(tag: str) -> dict:
    """The tag daemon's lookup environment. Its socket lives under the
    per-user TMPDIR the app hands it, so pass the same one."""
    tmpdir = os.environ.get("TMPDIR") or subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True,
                                                         text=True).stdout.strip()
    return {"HOME": os.environ["HOME"], "PATH": "/usr/bin:/bin", "TMPDIR": tmpdir, "CMUX_TUI_STATE_DIR": tag_state_dir(tag)}


def tag_state_dir(tag: str) -> str:
    """The tag daemon's state: NEXT's own folder, or classic's cmux/tags of a build from before it while only that one
    exists (a newer build moves it at launch and leaves a symlink)."""
    new = os.path.expanduser(f"~/Library/Application Support/cmux-next/tags/{tag}/tui")
    old = os.path.expanduser(f"~/Library/Application Support/cmux/tags/{tag}/tui")
    return old if not os.path.exists(new) and os.path.exists(old) else new


def daemon_status(binary: str, tag: str) -> dict | None:
    env = daemon_env(tag)
    out = subprocess.run([binary, "--session", f"cmux-app-{tag}", "--json", "server", "status"],
                         capture_output=True, text=True, env=env, timeout=10).stdout.strip()
    if not out:
        return None
    data = json.loads(out.splitlines()[-1])
    return data if data.get("status") == "running" else None


def terminal_hosts(daemon_pid: int, tag: str | None = None) -> set[int]:
    """The daemon's terminal hosts: its children, plus (with `tag`) every host
    whose discovery record is in the tag's state directory. Hosts outlive a
    daemon restart and the next daemon adopts them without becoming their
    parent. A host's command line names neither the tag nor the bundle
    (cx-0tgl LF), so records, not process patterns, find adopted hosts."""
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        pids = _linux_terminal_hosts(daemon_pid)
    else:
        out = subprocess.run(["pgrep", "-P", str(daemon_pid), "-f", "__terminal-host"], capture_output=True, text=True, timeout=10).stdout
        pids = {int(pid) for pid in out.split()}
    if tag:
        pids |= recorded_hosts(daemon_env(tag)["CMUX_TUI_STATE_DIR"])
    return pids


def recorded_hosts(state_dir: str) -> set[int]:
    """Host PIDs named by the discovery records under a cmux-tui state dir."""
    pids = set()
    for record in glob.glob(os.path.join(state_dir, "terminal-hosts-*", "*.json")):
        try:
            with open(record) as handle:
                pid = json.load(handle).get("host_pid")
        except (OSError, ValueError):
            continue
        if isinstance(pid, int) and pid > 0:
            pids.add(pid)
    return pids


def alive(pids: set[int]) -> set[int]:
    if not pids:
        return set()
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        return _linux_alive(pids)
    out = subprocess.run(["ps", "-o", "pid=,stat=", "-p", ",".join(map(str, pids))], capture_output=True, text=True, timeout=10).stdout
    return {int(line.split()[0]) for line in out.splitlines() if line.split() and not line.split()[1].startswith("Z")}


def request(path: str, body: dict, timeout: float) -> dict:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    sock.connect(path)
    try:
        sock.sendall((json.dumps(body) + "\n").encode())
        buffer = b""
        while True:
            while b"\n" not in buffer:
                chunk = sock.recv(1 << 20)
                if not chunk:
                    raise ConnectionError(f"{body.get('cmd')}: socket closed before the reply")
                buffer += chunk
            line, buffer = buffer.split(b"\n", 1)
            message = json.loads(line)
            if message.get("id") == body["id"]:
                return message
    finally:
        sock.close()


def end_terminals(binary: str, tag: str, exit_timeout: float = 10.0) -> dict:
    """Returns {daemon_pid, hosts_before, ended_terminals, hosts_leaked, error}."""
    status = daemon_status(binary, tag)
    if status is None:
        return {"daemon_pid": None, "hosts_before": 0, "ended_terminals": 0, "hosts_leaked": [], "error": "no running daemon"}
    identity = request(status["socket"], {"id": 1, "cmd": "identify"}, 10).get("data", {})
    if "terminal-reap-v1" not in identity.get("capabilities", []):
        return {"daemon_pid": identity.get("pid"), "hosts_before": 0, "ended_terminals": 0, "hosts_leaked": [],
                "error": "daemon lacks terminal-reap-v1 (shutdown-daemon end_terminals)"}
    pid = int(identity["pid"])
    hosts = terminal_hosts(pid, tag)
    reply = request(status["socket"], {"id": 2, "cmd": "shutdown-daemon", "pid": pid, "generation": identity["generation"],
                                       "end_terminals": True}, 90)
    if not reply.get("ok"):
        return {"daemon_pid": pid, "hosts_before": len(hosts), "ended_terminals": 0, "hosts_leaked": sorted(alive(hosts)),
                "error": f"shutdown-daemon failed: {reply.get('error')}"}
    deadline = time.monotonic() + exit_timeout
    remaining = alive(hosts)
    while remaining and time.monotonic() < deadline:
        time.sleep(0.05)
        remaining = alive(remaining)
    return {"daemon_pid": pid, "hosts_before": len(hosts), "ended_terminals": reply["data"].get("ended_terminals", 0),
            "hosts_leaked": sorted(remaining), "error": None}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", required=True)
    parser.add_argument("--binary", help="cmux-tui of the tagged app (default: from its running process)")
    args = parser.parse_args()
    binary = args.binary or app_binary_for_tag(args.tag)
    if not binary:
        print(f"teardown: no running cmux DEV {args.tag}.app; pass --binary", file=sys.stderr)
        return 2
    result = end_terminals(binary, args.tag)
    print(json.dumps(result))
    return 1 if result["error"] or result["hosts_leaked"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
