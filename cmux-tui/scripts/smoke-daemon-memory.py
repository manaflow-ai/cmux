#!/usr/bin/env python3
"""Does a daemon that only opens and closes terminals keep its memory? Linux, a release binary, under a minute.

    smoke-daemon-memory.py /path/to/cmux-tui [--days 10] [--max-growth-mb N]

A day is what a person does in one, times four at once: 200 workspace switches, 60 terminals opened and closed. The
open ones stay the same, so memory after the last day is memory after the second, plus what the daemon failed to give
back. Measured over five runs each: +2 to +3 MB, and +30 to +113 MB while C code had an allocator of its own
(cmux#47754, crates/cmux-tui/src/one_allocator.rs).
"""
import argparse
import concurrent.futures
import json
import os
import random
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

WORKSPACES, SWITCHES, TERMINALS = 10, 200, 60


class Client:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.settimeout(60)
        self.socket.connect(path)
        self.lines, self.next = self.socket.makefile("r"), 0

    def call(self, command, **fields):
        self.next += 1
        self.socket.sendall((json.dumps({"id": self.next, "cmd": command, **fields}) + "\n").encode())
        for line in self.lines:
            answer = json.loads(line)
            if answer.get("id") == self.next and "ok" in answer:
                if not answer["ok"]:
                    raise RuntimeError(f"{command}: {answer.get('error')}")
                return answer.get("data") or {}
        raise RuntimeError(f"{command}: the daemon hung up")


class Daemon:
    def __init__(self, binary, root):
        env = {**os.environ, "HOME": os.path.join(root, "home"), "SHELL": "/bin/sh"}
        env.update({name: os.path.join(root, name.lower()) for name in
                    ("XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR")})
        for name in ("HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR"):
            os.makedirs(env[name], mode=0o700)
        path = os.path.join(root, "mux.sock")
        self.log = open(os.path.join(root, "daemon.log"), "w")
        self.process = subprocess.Popen(
            [binary, "--headless", "--session", "memory-smoke", "--socket", path, "--state", os.path.join(root, "state"),
             "--terminal-reap-grace-seconds", "0"],
            stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT, env=env, start_new_session=True)
        deadline = time.monotonic() + 90
        while True:
            try:
                Client(path).socket.close()
                break
            except OSError:
                if self.process.poll() is not None or time.monotonic() > deadline:
                    raise SystemExit("the daemon did not start: " + open(self.log.name).read()[-2000:])
                time.sleep(0.05)  # the daemon says it is up by its socket only
        self.path = path

    def private_mb(self):
        with open(f"/proc/{self.process.pid}/smaps_rollup") as rollup:
            return sum(int(line.split()[1]) for line in rollup if line.startswith("Anonymous:")) / 1024

    def settled_mb(self):
        """The lowest of a few readings: closed terminals are let go of on other threads."""
        lowest = self.private_mb()
        for _ in range(8):
            time.sleep(0.1)  # bench: the closing threads end on their own
            lowest = min(lowest, self.private_mb())
        return lowest

    def stop(self):
        try:
            os.killpg(self.process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        self.process.wait()


def main():
    options = argparse.ArgumentParser()
    options.add_argument("binary")
    options.add_argument("--days", type=int, default=10)
    options.add_argument("--switches", type=int, default=SWITCHES)
    options.add_argument("--terminals", type=int, default=TERMINALS)
    options.add_argument("--clients", type=int, default=4)
    options.add_argument("--max-growth-mb", type=float, default=15)
    options = options.parse_args()
    root = tempfile.mkdtemp(prefix="cmux-mem.")
    started = time.monotonic()
    daemon = Daemon(os.path.abspath(options.binary), root)
    try:
        clients = [Client(daemon.path) for _ in range(options.clients)]
        for index in range(WORKSPACES):
            clients[0].call("new-workspace", name=f"w{index}", cols=80, rows=24)
        listed = clients[0].call("list-workspaces")["workspaces"]
        panes = [space["screens"][0]["panes"][0]["id"] for space in listed]

        def work(number, day):
            client, chance = clients[number], random.Random(1000 * day + number)
            for step in range(max(options.switches, options.terminals)):
                if step < options.switches:
                    client.call("select-workspace", index=chance.randrange(len(listed)))
                if step < options.terminals:
                    opened = client.call("new-tab", pane=chance.choice(panes), cols=80, rows=24)
                    client.call("close-surface", surface=opened["surface"])
        days = []
        with concurrent.futures.ThreadPoolExecutor(options.clients) as pool:
            for day in range(options.days):
                list(pool.map(work, range(options.clients), [day] * options.clients))
                days.append(daemon.settled_mb())
    finally:
        daemon.stop()
        shutil.rmtree(root, ignore_errors=True)
    growth = days[-1] - days[1]
    print(f"daemon memory by day, MB: {' '.join(f'{mb:.0f}' for mb in days)}; day 2 to {len(days)}: {growth:+.1f} MB, "
          f"at most {options.max_growth_mb:g}; {time.monotonic() - started:.0f} s")
    return 0 if growth <= options.max_growth_mb else 1


if __name__ == "__main__":
    sys.exit(main())
