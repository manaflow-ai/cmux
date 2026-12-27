#!/usr/bin/env python3
"""remote-session-walk.sh's app half: one RSW line per step, a screenshot after each, all replies in walk.log."""
import argparse
import json
import socket
import subprocess
import sys
import time
from pathlib import Path


def call(path, method, params=None, timeout=60.0):
    try:
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(timeout)
            s.connect(path)
            s.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                more = s.recv(1 << 20)
                if not more:
                    break
                buf += more
        reply = json.loads(buf.split(b"\n", 1)[0])
    except (OSError, ValueError) as error:
        return {"error": str(error)}
    if reply.get("error"):
        return {"error": reply["error"]}
    result = reply.get("result")
    return result if isinstance(result, dict) else {"value": result}


class Walk:
    def __init__(self, o):
        self.o, self.out, self.failed, self.machine = o, Path(o.out), [], None

    def log(self, *words):
        with (self.out / "walk.log").open("a") as f:
            f.write(time.strftime("%H:%M:%S ", time.gmtime()) + " ".join(w if isinstance(w, str) else json.dumps(w) for w in words)[:20000] + "\n")

    def act(self, action, target=None, focus=False, **args):
        params = {"action": action, "args": args, "focus": focus, "origin": "script"}
        if target:
            params["target"] = target
        reply = call(self.o.socket, "action.run", params, timeout=120)
        self.log("action", action, args, target or "", "->", reply)
        return reply

    def remote(self, *words):
        """walk-ctl on the test machine."""
        done = subprocess.run(["ssh", "-T", "-oBatchMode=yes", self.o.destination, "walk-ctl", *words],
                              capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
        return done.stdout

    def row(self):
        rows = call(self.o.socket, "remote.machines").get("machines") or []
        return next((r for r in rows if self.o.destination in json.dumps(r)), None)

    def names(self):
        return {w.get("title") or w.get("name"): w for w in (self.row() or {}).get("workspaces") or []}

    def panes(self, workspace):
        reply = call(self.o.socket, "snapshot.get")
        for w in (reply.get("topology") or reply).get("workspaces") or []:
            if workspace in (w.get("name"), w.get("title")):
                return [p for s in w.get("screens") or [] for p in s.get("panes") or []]
        return []

    def wait(self, check, seconds):
        start = time.monotonic()
        while True:
            got = check()
            spent = int((time.monotonic() - start) * 1000)
            if got or time.monotonic() - start > seconds:
                return got, spent
            time.sleep(0.05)

    def step(self, name, ok, ms, **facts):
        call(self.o.socket, "action.run", {"action": "window.screenshot", "args": {"out": str(self.out / f"{name}.png")},
                                           "focus": False, "origin": "script"}, timeout=30)
        print(f"RSW step={name} pass={int(bool(ok))} ms={ms} {json.dumps(facts)[:1500]}", flush=True)
        if not ok:
            self.failed.append(name)
        return ok

    def heard(self, name):
        text = self.remote("heard")
        (self.out / f"heard-{name}.txt").write_text(text)
        return text.splitlines()


def walk(w, o):
    w.act("remote.connect", destination=o.destination, name="walk machine", binary="~/bin/cmux-tui")
    ok, ms = w.wait(lambda: len(w.names()) >= 2, 90)
    row = w.row() or {}
    w.log("row", row)
    if not w.step("1-machine", ok, ms, status=row.get("status"), link=row.get("link"), detail=row.get("detail"),
                  compatibility=row.get("compatibility"), missing=row.get("missingFeatures"), workspaces=sorted(map(str, w.names()))):
        w.act("remote.copyError", target=f"machine:{row.get('id')}")
        return
    # Nobody touched it yet: what did the app do there by itself?
    time.sleep(15)
    before = w.heard("before-open")
    asked = sorted({line.split(" ")[2] for line in before if len(line.split(" ")) > 2})
    print("RSW before a person opens anything, the session got:", json.dumps(asked), flush=True)
    row = w.row() or {}
    w.log("row", row)
    shared = next((v for k, v in w.names().items() if "plan" in str(k)), None)
    if not w.step("1b-still-there", shared, 15000, asks=len(before), status=row.get("status"), link=row.get("link"),
                  detail=row.get("detail"), workspaces=sorted(map(str, w.names()))):
        return
    ident = "plan"
    w.log("snapshot", call(o.socket, "snapshot.get"))

    w.act("goToWorkspace", focus=True, workspace=shared["id"])
    panes, ms = w.wait(lambda: w.panes(ident), 30)
    time.sleep(3)
    if not w.step("2-open", panes, ms, panes=len(panes)):
        w.log("snapshot", call(o.socket, "snapshot.get"))
        return

    def types(step, word, tab):
        reply = w.act("terminal.sendText", target=f"tab:{tab}", text=f"echo {word}-$((40+2)) | tee /tmp/walk-{word}\r")
        there, ms = w.wait(lambda: f"{word}-42" in w.remote("has"), 40)
        time.sleep(1)  # The screenshot of this step shows the output.
        return w.step(step, there, ms, arrived=there, reply=reply.get("error"))

    types("3-type", "one", panes[0]["tabs"][0]["id"])
    reply = w.act("splitRight", target=f"pane:{panes[0]['id']}", focus=True)
    ok, ms = w.wait(lambda: len(w.panes(ident)) == 2 and all(p.get("tabs") for p in w.panes(ident)), 30)
    after = w.panes(ident)
    if w.step("4-split", ok, ms, panes=len(after), reply=reply.get("error")):
        new = next(p for p in after if p["id"] != panes[0]["id"])
        w.act("tab.focus", target=f"tab:{new['tabs'][0]['id']}", focus=True)
        types("5-type-in-split", "two", new["tabs"][0]["id"])

    w.links = sum(" remote-link " in f" {line} " for line in w.remote("asked").splitlines())
    time.sleep(30)  # A link that its machine ends would redial in this time.
    row = w.row() or {}
    links = sum(" remote-link " in f" {line} " for line in w.remote("asked").splitlines())
    w.step("6-link-stays", links == w.links and len(w.names()) >= 2, 30000, links=links, link=row.get("link"), status=row.get("status"))

    w.remote("unshare")
    ok, ms = w.wait(lambda: not any("plan" in str(k) for k in w.names()), 30)
    time.sleep(2)
    w.step("7-unshare", ok, ms, workspaces=sorted(map(str, w.names())))
    w.heard("end")
    (w.out / "asked.txt").write_text(w.remote("asked"))
    w.act("remote.forget", target=f"machine:{row.get('id')}", confirm=True)
    ok, ms = w.wait(lambda: w.row() is None, 30)
    w.step("8-forget", ok, ms)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--socket", required=True)
    p.add_argument("--destination", required=True)
    p.add_argument("--out", required=True)
    o = p.parse_args()
    w = Walk(o)
    ready, _ = w.wait(lambda: call(o.socket, "remote.machines").get("machines") is not None, 60)
    if not ready:
        print("RSW FAIL rig: the app does not answer", call(o.socket, "remote.machines"))
        return 3
    time.sleep(5)
    w.step("0-start", True, 0)
    walk(w, o)
    print("RSW failed:", w.failed or "none")
    return 1 if w.failed else 0


if __name__ == "__main__":
    sys.exit(main())
