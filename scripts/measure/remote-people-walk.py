#!/usr/bin/env python3
"""remote-people-walk.sh's app half: two people, one RPW line per step, a screenshot of both apps after each."""
import argparse
import importlib.util
import json
import subprocess
import sys
import threading
import time
from pathlib import Path

spec = importlib.util.spec_from_file_location("walk", Path(__file__).with_name("remote-session-walk.py"))
walk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(walk)


class Person(walk.Walk):
    """One app, and the machine as that person reaches it."""

    def __init__(self, who, socket, destination, control, out):
        super().__init__(argparse.Namespace(socket=socket, destination=destination, out=out))
        self.who, self.control = who, control

    def log(self, *words):
        super().log(self.who, *words)

    def remote(self, *words):
        done = subprocess.run(["ssh", "-T", "-oBatchMode=yes", f"-oControlPath={self.control}", "--", self.o.destination, "walk-ctl", *words],
                              capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
        return done.stdout

    def machine_target(self):
        return f"machine:{(self.row() or {}).get('id')}"

    def id(self, name):
        return (self.names().get(name) or {}).get("id")

    def tab(self, name, index=0):
        return self.panes(name)[index]["tabs"][0]["id"]

    def shot(self, name):
        walk.call(self.o.socket, "action.run", {"action": "window.screenshot", "args": {"out": str(self.out / f"{name}-{self.who}.png")},
                                                "focus": False, "origin": "script"}, timeout=30)

    def open(self, name):
        reply = self.act("goToWorkspace", focus=True, workspace=self.id(name))
        self.wait(lambda: self.panes(name) and self.panes(name)[0].get("tabs"), 30)
        time.sleep(2)
        return reply.get("error")

    def types(self, name, text):
        return self.act("terminal.sendText", target=f"tab:{self.tab(name)}", text=text + "\r").get("error")

    def says(self, name, word, seconds=40):
        """Types a command. Is its result on the machine?"""
        try:
            error = self.types(name, f"echo {word}-$((40+2)) | tee /tmp/walk-{word}")
        except (IndexError, KeyError) as e:
            error = repr(e)
        ok, ms = self.wait(lambda: f"{word}-42" in self.remote("has"), seconds)
        return bool(ok), ms, error


failed = []
part = ""  # before the names of the steps


def step(people, name, ok, ms, **facts):
    name = part + name
    time.sleep(1)
    for p in people:
        p.shot(name)
    print(f"RPW step={name} pass={int(bool(ok))} ms={ms} {json.dumps(facts, default=str)[:1500]}", flush=True)
    if not ok:
        failed.append(name)
    return ok


def together(*calls):
    out = [None] * len(calls)
    gate = threading.Barrier(len(calls))

    def run(i):
        gate.wait()
        out[i] = calls[i]()
    threads = [threading.Thread(target=run, args=(i,)) for i in range(len(calls))]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    return out


def run(a, b):
    both = [a, b]

    def shows(p, *names):
        return sorted(p.names()) == sorted(names)

    for p in both:
        p.act("remote.connect", destination=p.o.destination, name=f"machine {p.who}", binary="~/bin/cmux-tui")
    ok, ms = a.wait(lambda: shows(a, "plan") and shows(b, "notes", "plan"), 90)
    if not step(both, "01-machine", ok, ms, one=sorted(a.names()), two=sorted(b.names())):
        return
    links = [p.remote("asked").count(" remote-link ") for p in both]

    errors = [p.open("plan") for p in both]
    ok, ms, error = a.says("plan", "one")
    step(both, "02-same-terminal", ok, ms, errors=errors + [error])  # The pictures show the output for both.

    old = set(a.names())
    reply = a.act("remote.newWorkspace", target=a.machine_target())
    new, ms = a.wait(lambda: next(iter(set(a.names()) - old), None), 60)
    time.sleep(3)
    if not step(both, "03-new", new and shows(b, "notes", "plan"), ms, made=new, two=sorted(b.names()), error=reply.get("error")):
        return
    a.open(new)
    ok, ms, error = a.says(new, "two")
    step(both, "04-type-in-new", ok, ms, error=error)

    reply = a.act("renameWorkspace", target=f"workspace:{a.id(new)}", name="alpha")
    ok, ms = a.wait(lambda: shows(a, "alpha", "plan"), 30)
    if not step(both, "05-rename", ok, ms, one=sorted(a.names()), error=reply.get("error")):
        return

    replies = together(lambda: a.act("renameWorkspace", target=f"workspace:{a.id('plan')}", name="from-one"),
                       lambda: b.act("renameWorkspace", target=f"workspace:{b.id('plan')}", name="from-two"))

    def agreed():
        x, y = set(a.names()) - {"alpha"}, set(b.names()) - {"notes"}
        return next(iter(x)) if x == y and len(x) == 1 and x < {"from-one", "from-two"} else None
    a.wait(agreed, 20)
    time.sleep(4)  # It must also stay so.
    plan = agreed()
    if not step(both, "06-rename-by-both", plan, 0, one=sorted(a.names()), two=sorted(b.names()), errors=[r.get("error") for r in replies]):
        return

    error = a.types("alpha", "sleep 4123")
    ok, ms = a.wait(lambda: a.remote("runs", "4123").strip() == "1", 20)
    step(both, "07-program-runs", ok, ms, error=error)

    reply = b.act("closeWorkspace", target=f"workspace:{b.id(plan)}", confirm=True)
    time.sleep(6)
    ok, ms, error = a.says(plan, "three")
    step(both, "08-close-by-the-other-is-refused", ok and shows(a, "alpha", plan) and shows(b, "notes", plan), ms,
         one=sorted(a.names()), two=sorted(b.names()), refusal=reply.get("error"), error=error, state=a.remote("state").split("\n"))

    reply = a.act("closeWorkspace", target=f"workspace:{a.id('alpha')}", confirm=True)
    ok, ms = a.wait(lambda: shows(a, plan), 30)
    gone, ended = a.wait(lambda: a.remote("runs", "4123").strip() == "0", 40)
    step(both, "09-close-with-a-program", ok and gone, ms, program_ended_ms=ended, one=sorted(a.names()), error=reply.get("error"),
         state=a.remote("state").split("\n"))

    for p in both:
        p.open(plan)
    ids = [p.names()[plan].get("id") for p in both]
    lists = [p.remote("heard").count(" list-workspaces ") for p in both]
    a.remote("restart")  # The service is away for three seconds.
    start = time.monotonic()
    lost = [(p.row() or {}).get("link") for p in both]
    a.wait(lambda: all(p.remote("heard").count(" list-workspaces ") > n for p, n in zip(both, lists)), 90)
    ok, _ = a.wait(lambda: all((p.row() or {}).get("link") == "connected" for p in both) and shows(a, plan) and shows(b, "notes", plan), 90)
    ms = int((time.monotonic() - start) * 1000)
    same = ok and ids == [p.names()[plan].get("id") for p in both]
    step(both, "10-restart", same, ms, right_after=lost, now=[(p.row() or {}).get("link") for p in both],
         new_links=[p.remote("asked").count(" remote-link ") - n for p, n in zip(both, links)], same_ids=same)
    said = [a.says(plan, "four"), b.says(plan, "five")]
    step(both, "11-type-after-restart", said[0][0] and said[1][0], said[0][1], two_ms=said[1][1], errors=[s[2] for s in said])

    a.remote("unshare")
    ok, ms = b.wait(lambda: shows(b, "notes"), 30)
    said = a.says(plan, "six")
    step(both, "12-unshare-with-an-open-terminal", ok and said[0], ms, one=sorted(a.names()), two=sorted(b.names()), one_types=said[0], error=said[2])

    a.remote("signout")
    said = a.says(plan, "seven", 8)
    b.open("notes")
    other = b.says("notes", "eight")
    row = a.row() or {}
    step(both, "13-sign-out-with-an-open-terminal", not said[0] and other[0], other[1], typed_after=said[0], error=said[2],
         link=row.get("link"), status=row.get("status"), detail=row.get("detail"), lists=sorted(a.names()), two_types=other[0])
    time.sleep(15)
    asks = len(a.remote("heard").splitlines())
    time.sleep(10)
    row = a.row() or {}
    more = len(a.remote("heard").splitlines()) - asks
    step(both, "14-signed-out-app-is-calm", more < 40, 10000, asked_in_10_s=more, link=row.get("link"), status=row.get("status"),
         detail=row.get("detail"), lists=sorted(a.names()))

    lists = a.remote("heard").count(" list-workspaces ")
    a.remote("signin")
    came, ms = a.wait(lambda: a.remote("heard").count(" list-workspaces ") > lists, 90)
    if not came:
        a.act("remote.reconnect", target=a.machine_target())
        a.wait(lambda: a.remote("heard").count(" list-workspaces ") > lists, 60)
    a.wait(lambda: shows(a, plan), 10)
    a.open(plan)
    said = a.says(plan, "nine")
    row = a.row() or {}
    step(both, "15-sign-in-again", said[0], ms, by_itself=bool(came), typed_ms=said[1], error=said[2], link=row.get("link"), status=row.get("status"))

    for p in both:
        (p.out / f"heard-{p.who}.txt").write_text(p.remote("heard"))
        (p.out / f"asked-{p.who}.txt").write_text(p.remote("asked"))
        p.act("remote.forget", target=p.machine_target(), confirm=True)
    ok, ms = a.wait(lambda: a.row() is None and b.row() is None, 30)
    step(both, "16-forget", ok, ms)


def ask(a, b):
    """Does the app ask before a person closes a workspace in which a program runs? Needs a debug build: only that
    has debug.key, debug.toast (an action as a person runs it) and debug.dialog (the question on the screen)."""
    both = [a, b]

    def shows(p, *names):
        return sorted(p.names()) == sorted(names)

    def said(p):
        return [d for d in walk.call(p.o.socket, "debug.dialog").get("dialogs") or [] if d.get("visible")]

    def words(dialogs):
        return [[d.get("title"), *(d.get("lines") or [])] for d in dialogs]

    def close(p, name):
        reply = walk.call(p.o.socket, "debug.toast", {"perform": "closeWorkspace", "target_kind": "workspace", "target_id": p.id(name)})
        p.log("close", name, reply)
        return reply

    def new(p, name):
        old = set(p.names())
        p.act("remote.newWorkspace", target=p.machine_target())
        made, _ = p.wait(lambda: next(iter(set(p.names()) - old), None), 60)
        time.sleep(3)
        p.act("renameWorkspace", target=f"workspace:{p.id(made)}", name=name)
        p.wait(lambda: p.id(name), 30)
        p.open(name)

    for p in both:
        p.act("remote.connect", destination=p.o.destination, name=f"machine {p.who}", binary="~/bin/cmux-tui")
    ok, ms = a.wait(lambda: shows(a, "plan") and shows(b, "notes", "plan"), 90)
    if not step(both, "01-machine", ok, ms, one=sorted(a.names()), two=sorted(b.names())):
        return

    new(a, "alpha")
    error = a.types("alpha", "sleep 4123")
    ok, ms = a.wait(lambda: a.remote("runs", "4123").strip() == "1", 20)
    if not step(both, "02-program-runs", ok, ms, error=error, names=sorted(a.names())):
        return

    keys = [(55, True), (56, True), (13, True), (13, False), (56, False), (55, False)]
    sent = walk.call(a.o.socket, "debug.key", {"key_window": "shell", "address_when_inactive": True,
                                               "sequence": [{"key_code": k, "down": d, "after_ms": 20} for k, d in keys]})
    a.log("key", sent)
    dialogs, ms = a.wait(lambda: said(a), 10)
    by = "Command-Shift-W"
    if not dialogs:
        by = "the action"
        close(a, "alpha")
        dialogs, ms = a.wait(lambda: said(a), 10)
    text = words(dialogs or [])
    step(both, "03-the-app-asks", dialogs and "sleep" in str(text), ms, by=by, question=text, key=sent)

    pressed = walk.call(a.o.socket, "debug.dialog", {"press": "cancel"}).get("pressed")
    time.sleep(6)
    step(both, "04-cancel", not said(a) and a.id("alpha") and a.remote("runs", "4123").strip() == "1", 0, pressed=pressed,
         one=sorted(a.names()), state=a.remote("state").split("\n"))

    close(a, "alpha")
    dialogs, ms = a.wait(lambda: said(a), 10)
    text = words(dialogs or [])
    pressed = walk.call(a.o.socket, "debug.dialog", {"press": "confirm"}).get("pressed")
    gone, _ = a.wait(lambda: shows(a, "plan"), 30)
    ended, after = a.wait(lambda: a.remote("runs", "4123").strip() == "0", 40)
    step(both, "05-close-after-the-question", dialogs and gone and ended, ms, question=text, pressed=pressed, program_ended_ms=after,
         one=sorted(a.names()), state=a.remote("state").split("\n"))

    new(a, "beta")
    a.says("beta", "idle")
    time.sleep(2)
    close(a, "beta")
    seen, _ = a.wait(lambda: said(a), 5)
    gone, ms = a.wait(lambda: shows(a, "plan"), 30)
    step(both, "06-idle-one-closes-without-a-question", gone and not seen, ms, question=words(seen or []), one=sorted(a.names()))
    if seen:
        walk.call(a.o.socket, "debug.dialog", {"press": "cancel"})

    for p in both:
        p.open("plan")
    a.types("plan", "sleep 4124")
    a.wait(lambda: a.remote("runs", "4124").strip() == "1", 20)
    reply = close(b, "plan")
    seen, _ = b.wait(lambda: said(b), 5)
    time.sleep(4)
    later = walk.call(b.o.socket, "debug.toast", {})
    text = words(seen or [])
    step(both, "07-not-the-closer", "sleep" not in str([text, reply, later]) and a.remote("runs", "4124").strip() == "1" and shows(a, "plan") and shows(b, "notes", "plan"),
         0, question=text, refusals=later.get("refusals"), one=sorted(a.names()), two=sorted(b.names()))

    a.types("plan", "\x03")
    a.wait(lambda: a.remote("runs", "4124").strip() == "0", 20)
    for p in both:
        p.act("remote.forget", target=p.machine_target(), confirm=True)
    ok, ms = a.wait(lambda: a.row() is None and b.row() is None, 30)
    step(both, "08-forget", ok, ms)


def main():
    global part
    p = argparse.ArgumentParser()
    p.add_argument("--out", required=True)
    for n in ("one", "two"):
        p.add_argument(f"--{n}", nargs=3, required=True, metavar=("SOCKET", "DESTINATION", "CONTROL"))
    p.add_argument("--ask", action="store_true", help="only the question before a close; needs a debug build")
    p.add_argument("--then-all", action="store_true", help="after --ask, also all other steps")
    o = p.parse_args()
    a, b = Person("one", *o.one, o.out), Person("two", *o.two, o.out)
    for person in (a, b):
        ready, _ = person.wait(lambda: walk.call(person.o.socket, "remote.machines").get("machines") is not None, 60)
        if not ready:
            print("RPW FAIL rig: the app does not answer", person.who)
            return 3
    time.sleep(5)
    try:
        if o.ask:
            part = "ask-"
            ask(a, b)
            part = ""
        if not o.ask or o.then_all:
            run(a, b)
    except Exception as e:  # The report must still come back.
        print("RPW FAIL script:", repr(e), flush=True)
        failed.append("script")
        for person in (a, b):
            person.log("snapshot", walk.call(person.o.socket, "snapshot.get"))
    print("RPW failed:", failed or "none")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
