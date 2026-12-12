#!/usr/bin/env python3
"""Lifecycle audit part 5 (workspaces, tabs and chats) walked on one side instance of cmux NEXT, with a
screenshot after every step. wtc-walk.sh makes the copy, launches it, records the video and relaunches it;
this file walks one profile:

  fresh     create (palette workspace.new, `cmux workspace create`, palette tab.new, `cmux tab create
            terminal`, palette.newAgentChat), switch (workspace and tab focus), rename (workspace, tab, chat),
            move (workspace.move, palette workspace.moveAbove, tab.move within a pane and to another
            workspace), close (tab, chat, workspace); then writes the expected layout for the relaunch
  existing  restore: after the relaunch, the same workspaces in the same order with the same names and
            the same tabs in each, nothing closed back; then the same switch, rename, move and close
            steps on the restored profile

Each step prints `WTC step=NAME pass=0|1 ms=N {...}` and writes a row to results.jsonl next to its shot.
The CLI is the copy's bundled `cmux` (side-instance.sh cli NAME); app paths go through action.run on the
copy's control socket, the palette's own action ids.
"""
from __future__ import annotations

import argparse, json, socket, subprocess, sys, time
from pathlib import Path


def control(sock: str, method: str, params: dict | None = None, timeout: float = 60.0) -> dict:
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


def rows(value, *keys):
    """The list inside a CLI --json reply, whichever envelope it came in."""
    if isinstance(value, list):
        return value
    if isinstance(value, dict):
        for key in keys + ("value", "result", "items", "rows"):
            inner = value.get(key)
            if isinstance(inner, list):
                return inner
            if isinstance(inner, dict):
                found = rows(inner, *keys)
                if found:
                    return found
    return []


def pick(value, key):
    if isinstance(value, dict):
        if isinstance(value.get(key), str):
            return value[key]
        for inner in value.values():
            found = pick(inner, key)
            if found:
                return found
    return None


class Walk:
    def __init__(self, o):
        self.o = o
        self.out = Path(o.out)
        self.out.mkdir(parents=True, exist_ok=True)
        self.results = (self.out / "results.jsonl").open("a")
        self.status = 0
        self.n = 0

    def log(self, line):
        with (self.out / "walk.log").open("a") as f:
            f.write(f"{time.strftime('%H:%M:%S')} {line}\n")

    def cli(self, *args, timeout=60):
        cmd = [self.o.side, "cli", self.o.name, "--", "--json", *args]
        try:
            done = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            self.log(f"cli {' '.join(args)} -> timeout {timeout}s")
            return {"error": f"timeout {timeout}s"}
        text = done.stdout.strip()
        self.log(f"cli {' '.join(args)} -> exit {done.returncode} {text[:500]} {done.stderr.strip()[:300]}")
        if done.returncode != 0:
            return {"error": (done.stderr.strip() or text)[:400], "exit": done.returncode}
        try:
            return json.loads(text) if text else {}
        except ValueError:
            return {"text": text}

    def act(self, action, **args):
        params = {"action": action, "args": args, "focus": True, "origin": "script", "confirm": True}
        reply = control(self.o.socket, "action.run", params, timeout=60)
        self.log(f"action {action} {json.dumps(args)} -> {json.dumps(reply)[:500]}")
        return reply

    def workspaces(self):
        return [
            (w.get("id") or w.get("workspace_id"), w.get("name") or w.get("title") or "")
            for w in rows(self.cli("workspace", "list"), "workspaces")
        ]

    def tabs(self, workspace):
        listed = rows(self.cli("tab", "list"), "tabs")
        listed = [t for t in listed if (t.get("workspace") or t.get("workspace_id")) in (None, workspace)]
        return [
            {"id": t.get("id") or t.get("tab_id"), "name": t.get("name") or t.get("title") or "",
             "kind": t.get("kind") or t.get("type"), "focused": bool(t.get("focused")),
             "pane": t.get("pane") or t.get("pane_id"), "screen": t.get("screen") or t.get("screen_id")}
            for t in listed
        ]

    def layout(self):
        return [{"id": w, "name": n, "tabs": [t["id"] for t in self.tabs(w)]} for w, n in self.workspaces()]

    def shot(self, name):
        self.n += 1
        path = self.out / f"{self.n:02d}-{name}.png"
        subprocess.run(["screencapture", "-x", str(path)], check=False)
        return path.name

    def record(self, step, ok, ms, note="", extra=None):
        time.sleep(0.6)  # the frame the step drew
        shot = self.shot(step)
        self.status |= 0 if ok else 1
        entry = {"profile": self.o.profile, "step": step, "pass": int(bool(ok)), "ms": ms, "note": note,
                 "shot": shot, **(extra or {})}
        print(f"WTC profile={self.o.profile} step={step} pass={int(bool(ok))} ms={ms} "
              f"{json.dumps({'note': note, **(extra or {})})[:600]}", flush=True)
        self.results.write(json.dumps(entry) + "\n")
        self.results.flush()

    def timed(self, fn):
        start = time.monotonic()
        value = fn()
        return value, int((time.monotonic() - start) * 1000)

    def wait(self, predicate, seconds):
        start = time.monotonic()
        last = None
        while time.monotonic() - start < seconds:
            last = predicate()
            if last:
                return last, int((time.monotonic() - start) * 1000)
            time.sleep(0.25)
        return last, int((time.monotonic() - start) * 1000)


def create_steps(w: Walk, tag: str):
    before = w.workspaces()
    # Create a workspace the app's way (palette / sidebar +).
    w.act("workspace.new")
    got, ms = w.wait(lambda: len(w.workspaces()) > len(before) and w.workspaces(), 15)
    new_app = [x for x in (got or []) if x not in before]
    w.record(f"create-workspace-app", bool(new_app), ms, "palette workspace.new", {"new": new_app})

    made, ms = w.timed(lambda: w.cli("workspace", "create", "--name", f"{tag}-alpha", "--focus"))
    alpha = pick(made, "workspace_id") or pick(made, "id")
    w.record("create-workspace-cli", alpha and "error" not in made, ms, "cmux workspace create --focus",
             {"workspace": alpha, "reply": str(made)[:200]})
    made, ms = w.timed(lambda: w.cli("workspace", "create", "--name", f"{tag}-beta"))
    beta = pick(made, "workspace_id") or pick(made, "id")
    w.record("create-workspace-cli-2", beta and "error" not in made, ms, "second workspace, not focused")
    if not alpha:
        return None
    w.cli("workspace", alpha, "focus")
    before_tabs = w.tabs(alpha)
    w.act("tab.new")
    got, ms = w.wait(lambda: len(w.tabs(alpha)) > len(before_tabs), 15)
    w.record("create-tab-app", bool(got), ms, "palette tab.new in the focused workspace",
             {"tabs": [t["name"] for t in w.tabs(alpha)]})
    w.cli("workspace", alpha, "focus")
    made, ms = w.timed(lambda: w.cli("tab", "create", "terminal", "--name", f"{tag}-t2"))
    w.record("create-tab-cli", "error" not in made, ms, "cmux tab create terminal")
    before_tabs = w.tabs(alpha)
    w.act("palette.newAgentChat")
    got, ms = w.wait(lambda: len(w.tabs(alpha)) > len(before_tabs) and w.tabs(alpha), 30)
    chat = [t for t in (got or []) if t["id"] not in {b["id"] for b in before_tabs}]
    w.record("create-chat-app", bool(chat), ms, "palette.newAgentChat (a chat is a tab of the workspace)",
             {"chat": chat})
    return {"alpha": alpha, "beta": beta, "chat": chat[0]["id"] if chat else None}


def switch_steps(w: Walk, ids):
    for wid in [ids.get("beta"), ids.get("alpha")]:
        if not wid:
            continue
        reply, ms = w.timed(lambda: w.cli("workspace", wid, "focus"))
        w.record(f"switch-workspace", "error" not in reply, ms, f"focus {wid}")
    tabs = w.tabs(ids["alpha"])
    if len(tabs) >= 2:
        first = tabs[0]["id"]
        reply, ms = w.timed(lambda: w.cli("tab", first, "focus"))
        focused = [t["id"] for t in w.tabs(ids["alpha"]) if t["focused"]]
        w.record("switch-tab", focused == [first], ms, "tab focus; tab.list says which is focused",
                 {"focused": focused, "want": first})


def rename_steps(w: Walk, ids, tag):
    reply, ms = w.timed(lambda: w.cli("workspace", ids["alpha"], "rename", "--name", f"{tag}-renamed"))
    names = dict(w.workspaces())
    w.record("rename-workspace", names.get(ids["alpha"]) == f"{tag}-renamed", ms, "",
             {"name": names.get(ids["alpha"])})
    tabs = w.tabs(ids["alpha"])
    if tabs:
        t = tabs[0]["id"]
        reply, ms = w.timed(lambda: w.cli("tab", t, "rename", "--name", f"{tag}-tab-renamed"))
        got = {x["id"]: x["name"] for x in w.tabs(ids["alpha"])}
        w.record("rename-tab", got.get(t) == f"{tag}-tab-renamed", ms, "", {"name": got.get(t)})
    if ids.get("chat"):
        c = ids["chat"]
        reply, ms = w.timed(lambda: w.cli("tab", c, "rename", "--name", f"{tag}-chat-renamed"))
        got = {x["id"]: x["name"] for x in w.tabs(ids["alpha"])}
        w.record("rename-chat", got.get(c) == f"{tag}-chat-renamed", ms, "a chat tab renamed like any tab",
                 {"name": got.get(c), "reply": str(reply)[:200]})


def move_steps(w: Walk, ids):
    order = [x for x, _ in w.workspaces()]
    if ids["alpha"] in order:
        reply, ms = w.timed(lambda: w.cli("workspace", ids["alpha"], "move", "--index", "0"))
        after = [x for x, _ in w.workspaces()]
        w.record("move-workspace-top", after[:1] == [ids["alpha"]], ms, "workspace.move --index 0",
                 {"before": order, "after": after})
    if ids.get("beta"):
        w.cli("workspace", ids["beta"], "focus")
        before = [x for x, _ in w.workspaces()]
        w.act("workspace.moveAbove")
        after, ms = w.wait(lambda: (lambda a: a if a != before else None)([x for x, _ in w.workspaces()]), 10)
        w.record("move-workspace-app", bool(after), ms, "palette workspace.moveAbove on the focused workspace",
                 {"before": before, "after": after})
    tabs = w.tabs(ids["alpha"])
    if len(tabs) >= 2:
        last = tabs[-1]
        reply, ms = w.timed(lambda: w.cli("tab", last["id"], "move", "--workspace", ids["alpha"],
                                          "--screen", last["screen"] or "", "--pane", last["pane"] or "",
                                          "--index", "0"))
        after = [t["id"] for t in w.tabs(ids["alpha"])]
        w.record("move-tab-within", after[:1] == [last["id"]], ms, "tab.move to index 0 of its pane",
                 {"after": after, "reply": str(reply)[:200]})
    if ids.get("beta"):
        dest = w.tabs(ids["beta"])
        tabs = w.tabs(ids["alpha"])
        if dest and tabs:
            moving = tabs[0]
            reply, ms = w.timed(lambda: w.cli("tab", moving["id"], "move", "--workspace", ids["beta"],
                                              "--screen", dest[0]["screen"] or "", "--pane",
                                              dest[0]["pane"] or "", "--index", "0"))
            moved = moving["id"] in [t["id"] for t in w.tabs(ids["beta"])]
            w.record("move-tab-between", moved, ms, "tab.move to another workspace's pane",
                     {"reply": str(reply)[:200]})
    if ids.get("chat"):
        reply, ms = w.timed(lambda: w.cli("chat", "move", ids["chat"], "--on", "cloud", timeout=90))
        w.record("move-chat-cloud", "error" not in reply, ms,
                 "Local -> Cloud; a copy with no Cloud sign-in is expected to refuse with a clear reason",
                 {"reply": str(reply)[:300]})


def close_steps(w: Walk, ids):
    tabs = w.tabs(ids["alpha"])
    plain = [t for t in tabs if t["id"] != ids.get("chat")]
    if plain:
        t = plain[-1]["id"]
        reply, ms = w.timed(lambda: w.cli("tab", t, "close"))
        w.record("close-tab", t not in [x["id"] for x in w.tabs(ids["alpha"])], ms)
    if ids.get("chat"):
        c = ids["chat"]
        reply, ms = w.timed(lambda: w.cli("tab", c, "close"))
        w.record("close-chat", c not in [x["id"] for x in w.tabs(ids["alpha"])], ms, "",
                 {"reply": str(reply)[:200]})
    if ids.get("beta"):
        reply, ms = w.timed(lambda: w.cli("workspace", ids["beta"], "close"))
        w.record("close-workspace", ids["beta"] not in [x for x, _ in w.workspaces()], ms)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--profile", choices=["fresh", "existing"], required=True)
    p.add_argument("--side", required=True)
    p.add_argument("--name", required=True)
    p.add_argument("--socket", required=True)
    p.add_argument("--expect", required=True, help="the layout file fresh writes and existing reads")
    p.add_argument("--out", required=True)
    o = p.parse_args()
    w = Walk(o)
    w.shot("start")
    initial = w.layout()
    w.log(f"initial layout {json.dumps(initial)}")
    if o.profile == "existing":
        try:
            want = json.loads(Path(o.expect).read_text())
        except (OSError, ValueError):
            want = None
        got = w.layout()
        same = want is not None and [(x["name"], len(x["tabs"])) for x in got] == \
            [(x["name"], len(x["tabs"])) for x in want]
        w.record("restore-after-relaunch", same, 0, "names, order and tab counts equal the layout before quit",
                 {"want": [(x["name"], len(x["tabs"])) for x in (want or [])],
                  "got": [(x["name"], len(x["tabs"])) for x in got]})
    tag = "fr" if o.profile == "fresh" else "ex"
    ids = create_steps(w, tag)
    if ids:
        switch_steps(w, ids)
        rename_steps(w, ids, tag)
        move_steps(w, ids)
        close_steps(w, ids)
    if o.profile == "fresh":
        # Leave a second chat and tab for the relaunch to bring back.
        w.act("palette.newAgentChat")
        time.sleep(4)
        Path(o.expect).write_text(json.dumps(w.layout()))
        w.record("layout-before-quit", True, 0, "", {"layout": w.layout()})
    print(f"WTC exit profile={o.profile} status={w.status}", flush=True)
    return w.status


if __name__ == "__main__":
    sys.exit(main())
