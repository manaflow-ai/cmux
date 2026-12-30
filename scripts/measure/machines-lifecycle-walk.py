#!/usr/bin/env python3
"""The machines lifecycle (lifecycle-flows-audit part 3) walked on one side instance of cmux NEXT, through its
control socket, with a screenshot after every step and a frame every 2 s (frames/, for the video). Both come
from the app's own window.screenshot, so a fleet step needs no Screen Recording grant. machines-lifecycle-walk.sh sets up the app, the "remote" (an
sshd of this run's own on 127.0.0.1, its sessions under a HOME of their own) and the ssh alias; this file walks:

  1 add       remote.connect to the alias, then remote.install (the confirmed install the Add Machine card runs)
  2 connect   the row goes online; remote.newWorkspace opens a workspace on it
  3 drop      the remote's sshd tree is killed: how long until the row says offline
  4 back      the sshd starts again: how long until the row is online with no person's action
  5 return    drop, restore while cmux is in the background, then activate it: how long until online
              (system wake cannot be posted from outside the app on CI; activation is the same ReturnSignal path)
  6 freeze    the remote's link processes stopped 45 s (SIGSTOP), then continued: how long until online
  7 remove    remote.forget: the row is gone and the saved host with it

Prints one `MLW step=NAME pass=0|1 ms=N {...}` line per step and writes results.jsonl next to the shots.
"""
from __future__ import annotations
import argparse, json, os, signal, socket, subprocess, sys, threading, time
from pathlib import Path


def call(sock: str, method: str, params: dict | None = None, timeout: float = 60.0) -> dict:
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(sock)
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                chunk = conn.recv(1 << 20)
                if not chunk:
                    break
                buf += chunk
        reply = json.loads(buf.split(b"\n", 1)[0])
    except (OSError, ValueError) as error:
        return {"error": str(error)}
    if reply.get("error"):
        return {"error": reply.get("error")}
    result = reply.get("result")
    return result if isinstance(result, dict) else {"value": result}


class Walk:
    def __init__(self, opts):
        self.o = opts
        self.out = Path(opts.out)
        self.results = (self.out / "results.jsonl").open("a")
        self.status = 0
        self.machine = None

    def act(self, action, target=None, focus=True, **args):
        # A destructive action (remote.forget) reads confirm from its arguments, as the CLI's --confirm sends it.
        params = {"action": action, "args": args, "focus": focus, "origin": "script"}
        if target:
            params["target"] = target
        reply = call(self.o.socket, "action.run", params, timeout=120)
        self.log(f"action {action} {json.dumps(args)} -> {json.dumps(reply)[:600]}")
        return reply

    def log(self, line):
        with (self.out / "walk.log").open("a") as f:
            f.write(f"{time.strftime('%H:%M:%S')} {line}\n")

    def row(self):
        rows = call(self.o.socket, "machine.list", {"refresh": False}, timeout=30).get("machines") or []
        for row in rows:
            if row.get("name") == self.o.name or (self.machine and row.get("id") == self.machine):
                return row
        return None

    def wait(self, predicate, seconds):
        start = time.monotonic()
        last = None
        while time.monotonic() - start < seconds:
            last = self.row()
            if predicate(last):
                return True, int((time.monotonic() - start) * 1000), last
            time.sleep(0.25)
        return False, int((time.monotonic() - start) * 1000), last

    def grab(self, path):
        """The front window, captured by the app itself (no Screen Recording grant needed)."""
        reply = call(self.o.socket, "action.run", {"action": "window.screenshot", "args": {"out": str(path)},
                                                    "focus": False, "origin": "script"}, timeout=30)
        return path.is_file(), reply

    def shot(self, name):
        path = self.out / f"{name}.png"
        ok, reply = self.grab(path)
        if not ok:
            self.log(f"shot {name} failed: {json.dumps(reply)[:300]}")
        return path.name

    def film(self, every=2.0):
        """A frame every `every` s into frames/ until stop_film; the .sh turns them into walk.mp4."""
        frames = self.out / "frames"
        frames.mkdir(exist_ok=True)
        self.filming = threading.Event()

        def run():
            n = 0
            while not self.filming.is_set():
                started = time.monotonic()
                if self.grab(frames / f"{n:05d}.png")[0]:
                    n += 1
                self.filming.wait(max(0.0, every - (time.monotonic() - started)))
        self.filmer = threading.Thread(target=run, daemon=True)
        self.filmer.start()

    def stop_film(self):
        if getattr(self, "filmer", None):
            self.filming.set()
            self.filmer.join(timeout=35)

    def record(self, step, ok, ms, row, note=""):
        shot = self.shot(step)
        self.status |= 0 if ok else 1
        entry = {"step": step, "pass": int(ok), "ms": ms, "row": row, "note": note, "shot": shot}
        print(f"MLW step={step} pass={int(ok)} ms={ms} {json.dumps({'row': row, 'note': note})}", flush=True)
        self.results.write(json.dumps(entry) + "\n")
        self.results.flush()

    def helper(self, verb):
        """machines-lifecycle-walk.sh's remote control: drop, restore, freeze, thaw."""
        done = subprocess.run([self.o.remote_ctl, verb], capture_output=True, text=True)
        self.log(f"remote {verb}: exit {done.returncode} {done.stdout.strip()} {done.stderr.strip()}")

    def target(self):
        return f"machine:{self.machine}" if self.machine else None


def online(row):
    return bool(row and row.get("online"))


def offline(row):
    return bool(row) and not row.get("online")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--socket", required=True)
    parser.add_argument("--destination", required=True)
    parser.add_argument("--name", default="walk-remote")
    parser.add_argument("--remote-ctl", required=True)
    parser.add_argument("--activate", required=True, help="a command that brings the side instance to the front")
    parser.add_argument("--background", required=True, help="a command that puts another app in front")
    parser.add_argument("--out", required=True)
    o = parser.parse_args()
    w = Walk(o)
    w.shot("0-start")
    w.film()
    try:
        return walk(w, o)
    finally:
        w.stop_film()


def walk(w, o):

    # 1 add: what Add Machine's Connect runs, then its install (the card confirms it; the socket passes confirm).
    start = time.monotonic()
    w.act("remote.connect", destination=o.destination, name=o.name)
    ok, _, row = w.wait(lambda r: r is not None, 30)
    if row:
        w.machine = row.get("id")
    w.shot("1a-added")
    if ok and not online(row):
        w.act("remote.install", target=w.target())
    ok, _, row = w.wait(online, 240)
    w.record("1-add", ok, int((time.monotonic() - start) * 1000), row)
    if not ok:
        w.act("remote.copyError", target=w.target())
        print("MLW exit=1 (add never came online)")
        return 1

    # 2 connect: a workspace on the machine.
    start = time.monotonic()
    reply = w.act("remote.newWorkspace", target=w.target())
    time.sleep(3)
    w.record("2-connect", "error" not in reply, int((time.monotonic() - start) * 1000), w.row())

    # 3 drop.
    w.helper("drop")
    ok, ms, row = w.wait(offline, 120)
    w.record("3-drop", ok, ms, row, "time until the row says offline")

    # 4 back, no person's action.
    w.helper("restore")
    ok, ms, row = w.wait(online, 180)
    w.record("4-back", ok, ms, row, "reconnect with the app in front, nobody acting")

    # 5 return: drop and restore while in the background, then activate.
    subprocess.run(o.background, shell=True, check=False)
    w.helper("drop")
    w.wait(offline, 120)
    w.helper("restore")
    time.sleep(2)
    subprocess.run(o.activate, shell=True, check=False)
    ok, ms, row = w.wait(online, 120)
    w.record("5-return", ok, ms, row, "after activation; system wake itself is not postable on CI")

    # 6 remote freeze and thaw (a remote that slept).
    w.helper("freeze")
    time.sleep(45)
    mid = w.row()
    w.shot("6a-frozen")
    w.helper("thaw")
    ok, ms, row = w.wait(online, 180)
    w.record("6-freeze", ok, ms, row, f"while frozen: online={bool(mid and mid.get('online'))}")

    # 7 remove.
    start = time.monotonic()
    w.act("remote.forget", target=w.target(), confirm=True)
    ok, _, row = w.wait(lambda r: r is None, 30)
    w.record("7-remove", ok, int((time.monotonic() - start) * 1000), row)
    print(f"MLW exit={w.status}")
    return w.status


if __name__ == "__main__":
    sys.exit(main())
