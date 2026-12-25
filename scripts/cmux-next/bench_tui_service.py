#!/usr/bin/env python3
"""Cost of the cmux-tui service (`cmux-tui --headless`) per terminal (perf100 tui lane).

Starts one isolated headless daemon (private socket, state and config) and runs
the perf100 scenarios that need no app and no browser:

  S0  idle:  --terminals idle `cat` terminals (default 10), --attach of them
             attached the way the app attaches a visible terminal, plus one
             event subscription. Measures threads, RSS, CPU and context
             switches of the daemon and of every terminal host over --idle
             seconds.
  S1  flood: one terminal, then --flood-many at once, each writing
             --flood-bytes (default 200 MB) with `yes | head -c N`, one
             attach per flooding terminal draining its stream. Measures
             wall time, CPU seconds of the daemon and the hosts, and bytes the
             daemon wrote to the attach sockets.
  S3  scale: --scale-terminals terminals in --scale-workspaces workspaces;
             threads and RSS per terminal.
  S4  agents: --agents terminals each drawing like a streaming Claude Code
             TUI (agent_tui_emit.py: a redrawn status region at --agent-fps,
             a committed line every fourth frame), --attach of them attached,
             one event subscription. Measures daemon CPU (user and system),
             page faults and the top threads over --agent-window seconds
             (Linux: per thread from /proc). Leo, 2026-11-29: "why is cmux
             still loading so high. we benched vs claude code."

Thread and memory numbers come from /proc on Linux and from ps/proc_pidinfo
(through `ps -M` and `ps -o rss`) on macOS. Run it on rbx or a fleet host,
never on a laptop.

Usage:
  bench_tui_service.py --binary target/release/cmux-tui [--label NAME]
      [--scenarios S0,S1,S3,S4] [--out FILE.json]
"""
import argparse
import json
import os
import platform
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from state_wait import wait_stable  # noqa: E402

LINUX = platform.system() == "Linux"
HZ = os.sysconf("SC_CLK_TCK") if LINUX else 100
PAGE_KB = (os.sysconf("SC_PAGESIZE") // 1024) if LINUX else 4


def _read_proc_bytes(path: str, limit: int = 4096) -> bytes:
    fd = os.open(path, os.O_RDONLY)
    try:
        return os.read(fd, limit)
    finally:
        os.close(fd)


class Connection:
    def __init__(self, path, timeout=600.0):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(timeout)
        self.sock.connect(path)
        self.buffer = b""

    def send(self, body):
        self.sock.sendall((json.dumps(body) + "\n").encode())

    def read(self):
        while b"\n" not in self.buffer:
            chunk = self.sock.recv(1 << 20)
            if not chunk:
                raise ConnectionError("daemon closed the connection")
            self.buffer += chunk
        line, self.buffer = self.buffer.split(b"\n", 1)
        return json.loads(line)

    def call(self, body):
        self.send(body)
        while True:
            message = self.read()
            if message.get("id") == body["id"]:
                if not message.get("ok"):
                    raise SystemExit(f"bench: {body['cmd']} failed: {message.get('error')}")
                return message.get("data")

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


class Drain:
    """A long-lived stream (attach or subscribe): the reply, then a thread
    that counts every byte the daemon sends until the socket closes."""

    def __init__(self, path, body):
        self.conn = Connection(path)
        self.conn.call(body)
        self.bytes = len(self.conn.buffer)
        self.lines = []
        self.keep_lines = body["cmd"] == "subscribe"
        self.cond = threading.Condition()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def run(self):
        pending = self.conn.buffer
        while True:
            try:
                chunk = self.conn.sock.recv(1 << 20)
            except OSError:
                return
            if not chunk:
                return
            with self.cond:
                self.bytes += len(chunk)
                if self.keep_lines:
                    pending += chunk
                    *lines, pending = pending.split(b"\n")
                    for line in lines:
                        try:
                            self.lines.append(json.loads(line))
                        except ValueError:
                            pass
                    self.cond.notify_all()

    def wait_for(self, predicate, timeout):
        deadline = time.monotonic() + timeout
        with self.cond:
            while True:
                found = [event for event in self.lines if predicate(event)]
                if found:
                    return found
                left = deadline - time.monotonic()
                if left <= 0:
                    return []
                self.cond.wait(left)

    def close(self):
        self.conn.close()


def ps_threads(pid):
    if LINUX:
        try:
            return len(os.listdir(f"/proc/{pid}/task"))
        except OSError:
            return 0
    out = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True, text=True, timeout=15).stdout
    return max(0, len(out.strip().splitlines()) - 1)


def ps_rss_kb(pid, proc="/proc"):
    if LINUX:
        try:
            parts = _read_proc_bytes(f"{proc}/{pid}/statm", 256).split()
            if len(parts) >= 2:
                return int(parts[1]) * PAGE_KB
        except (OSError, ValueError):
            pass
        try:
            raw = _read_proc_bytes(f"{proc}/{pid}/status", 8192)
            idx = raw.find(b"\nVmRSS:")
            if idx >= 0:
                end = raw.find(b"\n", idx + 7)
                return int(raw[idx + 7:end if end >= 0 else None].split()[0])
        except (OSError, ValueError, IndexError):
            return 0
        return 0
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True, timeout=15).stdout.strip()
    return int(out or 0)


def ps_pss_kb(pid):
    """Proportional set size (shared pages split among sharers); Linux only."""
    if not LINUX:
        return None
    try:
        raw = _read_proc_bytes(f"/proc/{pid}/smaps_rollup", 8192)
    except OSError:
        return None
    idx = raw.find(b"\nPss:")
    if idx < 0 and raw.startswith(b"Pss:"):
        idx = -1
    if idx >= 0:
        end = raw.find(b"\n", idx + 5)
        try:
            return int(raw[idx + 5:end if end >= 0 else None].split()[0])
        except (ValueError, IndexError):
            return None
    return None


def reaped_children_cpu(pid, proc="/proc"):
    """CPU seconds of a process's children it has waited for (Linux):
    terminal hosts that exited during a scenario count here."""
    if not LINUX:
        return 0.0
    try:
        raw = _read_proc_bytes(f"{proc}/{pid}/stat", 4096)
    except OSError:
        return 0.0
    rparen = raw.rfind(b")")
    if rparen < 0:
        return 0.0
    fields = raw[rparen + 2:].split()
    if len(fields) < 15:
        return 0.0
    return (int(fields[13]) + int(fields[14])) / HZ


def cpu_and_switches(pid, proc="/proc"):
    """(cpu seconds, context switches) of a process, all threads."""
    if LINUX:
        try:
            raw = _read_proc_bytes(f"{proc}/{pid}/stat", 4096)
        except OSError:
            return 0.0, 0
        rparen = raw.rfind(b")")
        if rparen < 0:
            return 0.0, 0
        fields = raw[rparen + 2:].split()
        if len(fields) < 13:
            return 0.0, 0
        cpu = (int(fields[11]) + int(fields[12])) / HZ
        switches = 0
        try:
            with os.scandir(f"{proc}/{pid}/task") as it:
                for entry in it:
                    try:
                        sraw = _read_proc_bytes(f"{entry.path}/status", 8192)
                    except OSError:
                        continue
                    pos = 0
                    while True:
                        idx = sraw.find(b"ctxt_switches:", pos)
                        if idx < 0:
                            break
                        end = sraw.find(b"\n", idx + 14)
                        toks = sraw[idx + 14:end if end >= 0 else None].split()
                        if toks:
                            try:
                                switches += int(toks[0])
                            except ValueError:
                                pass
                        if end < 0:
                            break
                        pos = end + 1
        except OSError:
            pass
        return cpu, switches
    out = subprocess.run(["ps", "-o", "cputime=", "-p", str(pid)], capture_output=True, text=True, timeout=15).stdout.strip()
    cpu = 0.0
    if out:
        parts = out.replace("-", ":").split(":")
        for part in parts:
            cpu = cpu * 60 + float(part)
    return cpu, 0


def children(pid, proc="/proc"):
    if LINUX:
        found = []
        seen = set()
        used_children_file = False
        try:
            with os.scandir(f"{proc}/{pid}/task") as it:
                for entry in it:
                    try:
                        raw = _read_proc_bytes(f"{entry.path}/children", 65536)
                        used_children_file = True
                    except OSError:
                        continue
                    for tok in raw.split():
                        try:
                            cpid = int(tok)
                        except ValueError:
                            continue
                        if cpid not in seen:
                            seen.add(cpid)
                            found.append(cpid)
        except OSError:
            pass
        if used_children_file:
            return found
        try:
            with os.scandir(proc) as it:
                for entry in it:
                    name = entry.name
                    if not name.isdigit():
                        continue
                    try:
                        raw = _read_proc_bytes(f"{proc}/{name}/stat", 4096)
                    except OSError:
                        continue
                    rparen = raw.rfind(b")")
                    if rparen < 0:
                        continue
                    fields = raw[rparen + 2:].split()
                    if len(fields) >= 2 and int(fields[1]) == pid:
                        found.append(int(name))
        except OSError:
            return []
        return found
    out = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True, timeout=15).stdout.split()
    return [int(value) for value in out]


class Daemon:
    def __init__(self, binary):
        self.binary = os.path.abspath(binary)
        self.dir = tempfile.mkdtemp(prefix="cmux-tui-bench-", dir="/tmp")
        self.socket = os.path.join(self.dir, "mux.sock")
        self.state = os.path.join(self.dir, "state")
        settings = os.path.join(self.dir, "cmux-next.json")
        with open(settings, "w") as handle:
            handle.write("{}\n")
        env = {"HOME": os.environ.get("HOME", "/tmp"), "PATH": "/usr/bin:/bin", "TMPDIR": "/tmp",
               "CMUX_TUI_CONFIG": os.path.join(self.dir, "config.json"), "CMUX_NEXT_CONFIG_FILE": settings,
               "SHELL": "/bin/sh", "TERM": "xterm-256color"}
        started = time.monotonic()
        self.process = subprocess.Popen(
            [self.binary, "--headless", "--socket", self.socket, "--state", self.state],
            env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = started + 30
        while True:
            try:
                Connection(self.socket).close()
                break
            except OSError:
                if time.monotonic() > deadline:
                    raise SystemExit("bench: the daemon did not open its socket")
                time.sleep(0.01)
        self.startup_s = time.monotonic() - started
        self.pid = self.process.pid
        self.control = Connection(self.socket)
        self.next_id = 100

    def call(self, cmd, **fields):
        self.next_id += 1
        return self.control.call({"id": self.next_id, "cmd": cmd, **fields})

    def run_terminal(self, argv, name, workspace=None):
        fields = {"argv": argv, "name": name}
        if workspace is None:
            fields["new_workspace"] = True
        else:
            fields["workspace"] = workspace
        return self.call("run", **fields)

    def surfaces(self):
        tree = self.call("list-workspaces")
        found = []
        for workspace in tree.get("workspaces", []):
            for screen in workspace.get("screens", []):
                for pane in screen.get("panes", []):
                    for tab in pane.get("tabs", []):
                        if tab.get("surface") is not None:
                            found.append((workspace.get("key"), tab["surface"], tab.get("name")))
        return found

    def hosts(self):
        return children(self.pid)

    def settled(self, what, extra=lambda: None):
        """Until the daemon's hosts and thread counts (and `extra`) read the same for about a second."""
        def read():
            hosts = sorted(self.hosts())
            return hosts, ps_threads(self.pid), [ps_threads(pid) for pid in hosts], extra()
        wait_stable(read, what, timeout=30, interval=0.2, reads=5)

    def snapshot(self):
        hosts = self.hosts()
        return {
            "daemon_threads": ps_threads(self.pid),
            "daemon_rss_kb": ps_rss_kb(self.pid),
            "daemon_pss_kb": ps_pss_kb(self.pid),
            "hosts": len(hosts),
            "host_threads": sum(ps_threads(pid) for pid in hosts),
            "host_rss_kb": sum(ps_rss_kb(pid) for pid in hosts),
            "host_pss_kb": sum((ps_pss_kb(pid) or 0) for pid in hosts) if LINUX else None,
        }

    def usage(self):
        hosts = self.hosts()
        daemon = cpu_and_switches(self.pid)
        host = [cpu_and_switches(pid) for pid in hosts]
        # Live hosts plus hosts that exited and were reaped by the daemon.
        return {"daemon_cpu": daemon[0], "daemon_switches": daemon[1],
                "host_cpu": sum(value[0] for value in host) + reaped_children_cpu(self.pid),
                "host_switches": sum(value[1] for value in host)}

    def stop(self):
        try:
            for key in {key for key, _, _ in self.surfaces()}:
                try:
                    self.call("close-workspace", key=key, end_terminals=True)
                except (SystemExit, OSError):
                    pass
        except (SystemExit, OSError):
            pass
        hosts = self.hosts()
        deadline = time.monotonic() + 20
        while any(os.path.exists(f"/proc/{pid}") if LINUX else subprocess.run(
                ["kill", "-0", str(pid)], capture_output=True).returncode == 0 for pid in hosts):
            if time.monotonic() > deadline:
                break
            time.sleep(0.05)
        for pid in hosts:
            try:
                os.kill(pid, 9)
            except OSError:
                pass
        self.control.close()
        self.process.kill()
        self.process.wait()
        shutil.rmtree(self.dir, ignore_errors=True)


def delta(before, after):
    return {key: round(after[key] - before[key], 3) for key in before}


def scenario_s0(binary, terminals, attach, idle):
    daemon = Daemon(binary)
    try:
        empty = daemon.snapshot()
        for index in range(terminals):
            daemon.run_terminal(["/bin/cat"], f"idle-{index}")
        surfaces = [surface for _, surface, _ in daemon.surfaces()]
        events = Drain(daemon.socket, {"id": 1, "cmd": "subscribe"})
        streams = [Drain(daemon.socket, {"id": 2, "cmd": "attach-surface", "surface": surface,
                                         "cols": 120, "rows": 40}) for surface in surfaces[:attach]]
        daemon.settled(f"{terminals} idle terminals and {attach} attaches", lambda: [stream.bytes for stream in streams])
        loaded = daemon.snapshot()
        before = daemon.usage()
        time.sleep(idle)  # sleep-ok: the measured idle window (--idle s of CPU between two usage reads)
        after = daemon.usage()
        result = {"startup_s": round(daemon.startup_s, 3), "empty": empty, "loaded": loaded,
                  "idle_window_s": idle, "idle": delta(before, after),
                  "per_terminal": {
                      "daemon_threads": (loaded["daemon_threads"] - empty["daemon_threads"]) / max(1, terminals),
                      "daemon_rss_kb": (loaded["daemon_rss_kb"] - empty["daemon_rss_kb"]) / max(1, terminals),
                      "host_threads": loaded["host_threads"] / max(1, loaded["hosts"]),
                      "host_rss_kb": loaded["host_rss_kb"] / max(1, loaded["hosts"]),
                  }}
        for stream in streams:
            stream.close()
        events.close()
        return result
    finally:
        daemon.stop()


def flood(daemon, count, flood_bytes, timeout):
    events = Drain(daemon.socket, {"id": 1, "cmd": "subscribe"})
    # Start each flood gated on a fifo so every attach is in place first.
    gates = []
    surfaces = []
    for index in range(count):
        gate = os.path.join(daemon.dir, f"gate-{index}")
        os.mkfifo(gate)
        gates.append(gate)
        daemon.run_terminal(["/bin/sh", "-c", f"read _ < {gate}; yes | head -c {flood_bytes}"], f"flood-{index}")
    for _, surface, name in daemon.surfaces():
        if name and name.startswith("flood-"):
            surfaces.append(surface)
    streams = [Drain(daemon.socket, {"id": 2, "cmd": "attach-surface", "surface": surface, "cols": 120,
                                     "rows": 40}) for surface in surfaces]
    # Until the attaches are in place: hosts, threads and each stream's first bytes stop changing.
    daemon.settled(f"{count} gated flood terminals", lambda: [stream.bytes for stream in streams])
    before = daemon.usage()
    sent_before = sum(stream.bytes for stream in streams)
    started = time.monotonic()
    for gate in gates:
        with open(gate, "w") as handle:
            handle.write("go\n")
    ended = events.wait_for(lambda event: event.get("event") == "surface-exited" and event.get("surface") in surfaces,
                            timeout)
    deadline = time.monotonic() + timeout
    while len({event["surface"] for event in ended}) < len(surfaces) and time.monotonic() < deadline:
        ended = events.wait_for(
            lambda event: event.get("event") == "surface-exited" and event.get("surface") in surfaces, 1)
        if len({event["surface"] for event in ended}) >= len(surfaces):
            break
    wall = time.monotonic() - started
    after = daemon.usage()
    attach_bytes = sum(stream.bytes for stream in streams) - sent_before
    peak = daemon.snapshot()
    for stream in streams:
        stream.close()
    events.close()
    used = delta(before, after)
    total = flood_bytes * count
    return {"terminals": count, "bytes": total, "wall_s": round(wall, 3),
            "exited": len({event["surface"] for event in ended}), "usage": used,
            "daemon_cpu_ns_per_byte": round(used["daemon_cpu"] * 1e9 / total, 3),
            "host_cpu_ns_per_byte": round(used["host_cpu"] * 1e9 / total, 3),
            "attach_bytes": attach_bytes, "after": peak}


def scenario_s1(binary, flood_bytes, many, timeout):
    results = {}
    for label, count in (("one", 1), ("many", many)):
        daemon = Daemon(binary)
        try:
            results[label] = flood(daemon, count, flood_bytes, timeout)
        finally:
            daemon.stop()
    return results


def scenario_s3(binary, terminals, workspaces):
    daemon = Daemon(binary)
    try:
        empty = daemon.snapshot()
        started = time.monotonic()
        keys = []
        for index in range(terminals):
            if index < workspaces:
                created = daemon.run_terminal(["/bin/cat"], f"scale-{index}")
                keys.append(created.get("workspace_key") or created.get("workspace"))
            else:
                target = keys[index % workspaces]
                if target is None:
                    daemon.run_terminal(["/bin/cat"], f"scale-{index}")
                else:
                    daemon.run_terminal(["/bin/cat"], f"scale-{index}", workspace=target)
        create_s = time.monotonic() - started
        daemon.settled(f"{terminals} terminals in {workspaces} workspaces")
        loaded = daemon.snapshot()
        before = daemon.usage()
        time.sleep(10)  # sleep-ok: the measured 10 s idle window (reported as idle_10s)
        after = daemon.usage()
        return {"terminals": terminals, "workspaces": workspaces, "create_s": round(create_s, 3),
                "empty": empty, "loaded": loaded, "idle_10s": delta(before, after),
                "per_terminal": {
                    "daemon_threads": (loaded["daemon_threads"] - empty["daemon_threads"]) / terminals,
                    "daemon_rss_kb": (loaded["daemon_rss_kb"] - empty["daemon_rss_kb"]) / terminals,
                    "host_threads": loaded["host_threads"] / max(1, loaded["hosts"]),
                    "host_rss_kb": loaded["host_rss_kb"] / max(1, loaded["hosts"]),
                }}
    finally:
        daemon.stop()


def thread_times(pid, proc="/proc"):
    """Per thread name (surface hosts folded): user, system ticks and minor faults (Linux)."""
    found = {}
    if not LINUX:
        return found
    try:
        with os.scandir(f"{proc}/{pid}/task") as it:
            for entry in it:
                tid = entry.name
                try:
                    raw = _read_proc_bytes(f"{entry.path}/stat", 4096)
                except OSError:
                    continue
                lparen = raw.find(b"(")
                rparen = raw.rfind(b")")
                if lparen < 0 or rparen <= lparen:
                    continue
                fields = raw[rparen + 2:].split()
                if len(fields) < 13:
                    continue
                name = raw[lparen + 1:rparen].decode("utf-8", "replace").strip()
                if name.startswith("surface-") and name.endswith("-host"):
                    name = "surface-*-host"
                found[(tid, name)] = (int(fields[11]), int(fields[12]), int(fields[7]))
    except OSError:
        return found
    return found


def scenario_s4(binary, agents, attach, fps, window):
    emit = os.path.join(os.path.dirname(os.path.abspath(__file__)), "agent_tui_emit.py")
    daemon = Daemon(binary)
    try:
        for index in range(agents):
            daemon.run_terminal([sys.executable, "-I", emit, str(fps)], f"agent-{index}")
        surfaces = [surface for _, surface, _ in daemon.surfaces()]
        events = Drain(daemon.socket, {"id": 1, "cmd": "subscribe"})
        streams = [Drain(daemon.socket, {"id": 2, "cmd": "attach-surface", "surface": surface,
                                         "cols": 120, "rows": 40}) for surface in surfaces[:attach]]
        time.sleep(5)  # sleep-ok: every agent terminal drawing before the window
        threads_before = thread_times(daemon.pid)
        before = daemon.usage()
        started = time.monotonic()
        time.sleep(window)  # sleep-ok: the measured window (--agent-window s between two reads)
        wall = time.monotonic() - started
        after = daemon.usage()
        threads_after = thread_times(daemon.pid)
        user = system = faults = 0
        by_name = {}
        for key, (u1, s1, f1) in threads_after.items():
            u0, s0, f0 = threads_before.get(key, (u1, s1, f1))
            user, system, faults = user + u1 - u0, system + s1 - s0, faults + f1 - f0
            by_name[key[1]] = by_name.get(key[1], 0) + (u1 - u0) + (s1 - s0)
        used = delta(before, after)
        top = sorted(by_name.items(), key=lambda item: -item[1])[:6]
        result = {"agents": len(surfaces), "attached": len(streams), "fps": fps, "window_s": round(wall, 1),
                  "daemon_cpu_pct": round(used["daemon_cpu"] * 100 / wall, 1),
                  "host_cpu_pct": round(used["host_cpu"] * 100 / wall, 1),
                  "attach_bytes": sum(stream.bytes for stream in streams)}
        if LINUX:
            result.update({"daemon_user_pct": round(user * 100 / HZ / wall, 1),
                           "daemon_system_pct": round(system * 100 / HZ / wall, 1),
                           "daemon_minor_faults_per_s": round(faults / wall),
                           "top_threads_pct": {name: round(ticks * 100 / HZ / wall, 1) for name, ticks in top}})
        for stream in streams:
            stream.close()
        events.close()
        return result
    finally:
        daemon.stop()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--label", default="run")
    parser.add_argument("--scenarios", default="S0,S1,S3")
    parser.add_argument("--terminals", type=int, default=10)
    parser.add_argument("--attach", type=int, default=10)
    parser.add_argument("--idle", type=float, default=60)
    parser.add_argument("--flood-bytes", type=int, default=200_000_000)
    parser.add_argument("--flood-many", type=int, default=10)
    parser.add_argument("--flood-timeout", type=float, default=600)
    parser.add_argument("--scale-terminals", type=int, default=1000)
    parser.add_argument("--scale-workspaces", type=int, default=200)
    parser.add_argument("--agents", type=int, default=25)
    parser.add_argument("--agent-attach", type=int, default=3)
    parser.add_argument("--agent-fps", type=float, default=20)
    parser.add_argument("--agent-window", type=float, default=60)
    parser.add_argument("--out")
    args = parser.parse_args()
    wanted = {name.strip().upper() for name in args.scenarios.split(",")}
    report = {"label": args.label, "binary": args.binary, "host": platform.node(), "os": platform.platform()}
    if "S0" in wanted:
        report["S0"] = scenario_s0(args.binary, args.terminals, args.attach, args.idle)
        print(json.dumps({"S0": report["S0"]}), flush=True)
    if "S1" in wanted:
        report["S1"] = scenario_s1(args.binary, args.flood_bytes, args.flood_many, args.flood_timeout)
        print(json.dumps({"S1": report["S1"]}), flush=True)
    if "S3" in wanted:
        report["S3"] = scenario_s3(args.binary, args.scale_terminals, args.scale_workspaces)
        print(json.dumps({"S3": report["S3"]}), flush=True)
    if "S4" in wanted:
        report["S4"] = scenario_s4(args.binary, args.agents, args.agent_attach, args.agent_fps, args.agent_window)
        print(json.dumps({"S4": report["S4"]}), flush=True)
    text = json.dumps(report, indent=2)
    if args.out:
        with open(args.out, "w") as handle:
            handle.write(text + "\n")
    print(text)


if __name__ == "__main__":
    sys.exit(main())
