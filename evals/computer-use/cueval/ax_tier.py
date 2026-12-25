# SPDX-License-Identifier: MIT
"""The helper-pane accessibility tier: no model. The same reminders app (fixtures/helper-reminders) in a cmux pane and
in a window of its own, driven by two outside clients through the same tasks in the same order.

A trial's judge is the app's own state file: how often each control acted. The client's reply is recorded beside it, so
an action that worked and answered with an error, one that ran twice, and one that said it worked and did not all show.
Criteria: prereg-helper-ax.md. Run on a leased test Mac only: it clicks and types.
"""

from __future__ import annotations

import json
import os
import plistlib
import re
import shutil
import signal
import socket
import subprocess
import time

from .mcp import McpClient

SAMPLES = ["Contents/Library/RemoteLayerSample/" + n for n in ("Eval Reminders", "cmux-remote-layer-sample")]
TEXT = {"draft", "search", "title", "kit-field"}          # one change per character is right for typed text
VALUES = TEXT | {"priority", "kit-slider"}                  # and one per step for a slider


def sample(app: str) -> str:
    """The reminders helper in an .app: under its own name in newer eval builds, under the bundled sample's before."""
    return next((p for p in (os.path.join(app, n) for n in SAMPLES) if os.path.exists(p)), os.path.join(app, SAMPLES[-1]))


def wait(fn, seconds: float, step: float = 0.05):
    end = time.monotonic() + seconds
    while True:
        value = fn()
        if value or time.monotonic() > end:
            return value
        time.sleep(step)


class Raw:
    """fixtures: ax/axclient.swift over stdio. AXUIElement and CGEvent, no fallbacks."""
    name = "ax"

    def __init__(self, binary: str):
        self.binary = binary
        self.p = subprocess.Popen([binary, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)

    def ask(self, op: str, **q) -> dict:
        self.p.stdin.write(json.dumps({"op": op, **q}) + "\n")
        self.p.stdin.flush()
        line = self.p.stdout.readline()
        if not line:
            raise RuntimeError("the accessibility client ended")
        return json.loads(line)

    def close(self):
        self.p.stdin.close()
        self.p.wait(5)


class Invalid(Exception):
    """A precondition failed before the action: the trial is recorded with the reason and not scored."""


class App:
    """The reminders app in one condition, with a recorder that has the keyboard beside it."""

    def __init__(self, condition: str, app: str, run: str, raw: Raw, cua_bin: str, helper_from: str | None = None, args=()):
        self.args = list(args)  # more flags for the reminders app (EvalExtras.swift)
        self.helper_from = helper_from  # another .app's sample: an older one makes a new cmux show its copy
        self.condition, self.app, self.run, self.raw, self.cua_bin = condition, app, os.path.abspath(run), raw, cua_bin
        self.base = os.path.join(self.run, "eval")
        self.pane = 1
        self.proc = self.recorder = None
        self.tab = None
        shutil.rmtree(self.run, ignore_errors=True)
        os.makedirs(self.run)
        self.sock = f"/tmp/axev-{os.getpid()}.sock"
        self.terminal = os.path.join(self.run, "terminal.txt")
        self.recorder_state = os.path.join(self.run, "recorder.json")
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX")}

    @property
    def in_pane(self) -> bool:
        return self.condition != "standalone"

    # ------------------------------------------------------------ cmux
    def rpc(self, method: str, params: dict | None = None, timeout: float = 30) -> dict:
        try:
            with socket.socket(socket.AF_UNIX) as c:
                c.settimeout(timeout)
                c.connect(self.sock)
                c.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
                data = b""
                while not data.endswith(b"\n"):
                    part = c.recv(1 << 22)
                    if not part:
                        break
                    data += part
            reply = json.loads(data)
            return (reply.get("result") or {}) if reply.get("ok") else {"error": reply.get("error")}
        except (OSError, ValueError) as error:
            return {"error": str(error)}

    def action(self, name: str) -> dict:
        return self.rpc("action.run", {"action": name, "origin": "script", "focus": True})

    def start(self) -> None:
        binary = sample(self.helper_from or self.app)
        if self.in_pane:
            self._start_cmux(binary)
        else:
            self.proc = subprocess.Popen([binary, "--eval-reminders", self.base, "--eval-size", "700x640",
                                          "--eval-origin", "60,60", *self.args], env=self.env, stdin=subprocess.DEVNULL,
                                         stdout=open(self.run + "/app.log", "w"), stderr=subprocess.STDOUT, start_new_session=True)
            self.pid = self.helper = self.proc.pid
        if not wait(lambda: self.state(), 20):
            raise RuntimeError(f"the app wrote no state: {self.tab and self.rpc('remoteLayer.state', {'tab': self.tab})}")
        self.recorder = subprocess.Popen([self.raw.binary, "window", "1190", "500", "220", "200", self.recorder_state],
                                         start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if not wait(lambda: os.path.exists(self.recorder_state), 10):
            raise RuntimeError("no recorder window")
        self.window = self.find_window()
        self.home = self.window["frame"]
        if self.in_pane:
            size = self.layer()["size"]
            if not (660 <= size[0] <= 780 and 600 <= size[1] <= 720):
                raise RuntimeError(f"the pane is {size}, not about 700 x 640")
        self.front()

    def _start_cmux(self, binary: str) -> None:
        with open(self.run + "/cmux.json", "w") as f:
            json.dump({"notifications": {"desktop": "never"}}, f)
        env = dict(self.env, CMUX_NEXT_SOCKET_PATH=self.sock, CMUX_NEXT_SOCKET_MODE="automation",
                   CMUX_NEXT_CONFIG_FILE=self.run + "/cmux.json", CMUX_NEXT_STATE_ROOT=self.run + "/state",
                   CMUX_NEXT_TEST_WINDOW_FRAME="20,60,1400,700")
        with open(os.path.join(self.app, "Contents/Info.plist"), "rb") as f:
            self.info = plistlib.load(f)
        self.proc = subprocess.Popen([os.path.join(self.app, "Contents/MacOS", self.info["CFBundleExecutable"])], env=env,
                                     stdout=open(self.run + "/app.log", "w"), stderr=subprocess.STDOUT,
                                     stdin=subprocess.DEVNULL, start_new_session=True)
        self.pid = self.proc.pid
        if not wait(lambda: os.path.exists(self.sock) and "error" not in self.rpc("debug.focus"), 120, 0.5):
            raise RuntimeError("cmux did not start")
        if not wait(lambda: self.rpc("debug.surfaces").get("windows"), 20, 0.5):
            self.action("newWindow")
        wait(lambda: self.rpc("debug.surfaces").get("windows"), 40, 0.5)
        time.sleep(5)
        self.raw.ask("activate", pid=self.pid)
        for _ in range(8):
            if "error" not in self.action("new.terminal.workspace"):
                break
            time.sleep(2)
        time.sleep(4)
        w = wait(lambda: next(iter(self.raw.ask("windows", pid=self.pid)["windows"]), None), 10)
        self.raw.ask("set", h=w["h"], name="AXPosition", point=[20, 60])
        time.sleep(0.5)
        self.raw.ask("set", h=w["h"], name="AXSize", size=[1400, 700])
        time.sleep(0.5)
        before = set(self.tabs())
        self.tab = self.open(binary)
        # Since #87826 the open answers with the page id (local-page:remote-layer:UUID) while the strip names tabs tab_HEX:
        # the helper's tab in the strip is the one the open added.
        self.strip_tab = self.tab
        if not any(self.tab in t for t in self.tabs()):
            new = sorted(set(self.tabs()) - before)
            if len(new) == 1:
                self.strip_tab = new[0]
        self.raw.ask("activate", pid=self.pid)
        split = self.action("new.terminal.right")
        for _ in range(4):
            if wait(lambda: self.keyboard()["terminal"], 5):
                break
            self.raw.ask("activate", pid=self.pid)
            if "error" in split:
                split = self.action("new.terminal.right")
            else:
                self.action("focusRight")
        else:
            raise RuntimeError(f"no terminal beside the helper: {split} {self.keyboard()}")
        self.action("focusLeft")
        for _ in range(12):  # the app is laid out for 700 x 640; narrower, it runs under the sidebar
            time.sleep(0.4)
            if self.layer()["size"][0] > 680:
                break
            self.action("resizePaneRight")
        self.action("focusRight")
        time.sleep(3)
        self.raw.ask("activate", pid=self.pid)
        time.sleep(0.5)
        # Every key is written at once, so one that leaks shows even without Return.
        self.raw.ask("type", text=f"stty -icanon -echo; cat > '{self.terminal}'")
        self.raw.ask("key", code=36)
        if not wait(lambda: os.path.exists(self.terminal), 8):
            raise RuntimeError("the terminal recorder did not start")
        self.raw.ask("type", text="CTRL")
        if not wait(lambda: "CTRL" in self.leaked_terminal(), 4):
            raise RuntimeError("the terminal recorder misses typed keys")

    def open(self, binary: str) -> str:
        for _ in range(6):
            reply = self.rpc("remoteLayer.open", {"path": binary, "args": ["--eval-reminders", self.base] + (["--eval-no-elements"] if self.condition == "copy-new" else []) + self.args, "focus": True})
            tab = reply.get("tab")
            if tab:
                break
            time.sleep(3)
        else:
            raise RuntimeError(f"the helper did not open: {reply}")
        if not wait(lambda: self.layer(tab).get("phase") == "running", 30):
            raise RuntimeError(f"the helper is not running: {self.layer(tab)}")
        self.own_elements = self.layer(tab).get("ax_own_elements")  # recorded: #88131's own-window helper is checked against it, not held to it
        if "--eval-own-window" in self.args:
            pass
        elif self.condition.startswith("direct") and not wait(lambda: self.layer(tab).get("ax_own_elements"), 10):
            raise RuntimeError("the pane shows the copy, not the helper's own elements")
        if self.condition.startswith("copy") and self.layer(tab).get("ax_own_elements"):
            raise RuntimeError("the pane shows the helper's own elements, not the copy")
        self.helper = self.layer(tab)["pid"]
        return tab

    def layer(self, tab: str | None = None) -> dict:
        return self.rpc("remoteLayer.state", {"tab": tab or self.tab})

    def keyboard(self) -> dict:
        d = self.rpc("debug.focus")
        return {"active": d.get("app_active"), "terminal": (d.get("context") or {}).get("terminal_focused"),
                "pane": self.layer().get("focused") if self.tab else None}

    def tabs(self) -> list[str]:
        """The tab each cmux pane shows: an action that lands on cmux's own controls changes this."""
        return sorted(p["selected_tab"] for w in self.rpc("debug.surfaces").get("windows") or [] for p in w["panes"]) if self.in_pane else []

    def show(self) -> None:
        """Brings the helper's tab back when a trial has switched it away."""
        tab = getattr(self, "strip_tab", None) or self.tab
        if self.in_pane and not any(tab in t for t in self.tabs()):
            e = next((e for e in self.raw.ask("find", pid=self.pid, role="AXRadioButton")["found"] if tab in str(e.get("AXIdentifier"))), None)
            if e is None:
                raise Invalid(f"the helper's tab is gone: {self.tabs()}")
            self.raw.ask("action", h=e["h"], name="AXPress")
            if not wait(lambda: any(tab in t for t in self.tabs()), 4):
                raise Invalid(f"the helper's tab did not come back: {self.tabs()}")
            time.sleep(1.0)

    # ------------------------------------------------------------ state
    def state(self, pane: int | None = None) -> dict:
        try:
            with open(f"{self.base}.{pane or self.pane}.json") as f:
                return json.load(f)
        except (OSError, ValueError):
            return {}

    def command(self, **ask) -> None:
        before = self.state().get("seq", 0)
        with open(self.base + ".cmd", "w") as f:
            json.dump({"pane": self.pane, **ask}, f)
        os.kill(self.helper, signal.SIGUSR1)
        if not wait(lambda: self.state().get("seq", 0) > before, 5, 0.02):
            raise Invalid(f"the app did not take the command {ask}")

    def leaked_terminal(self) -> str:
        try:
            with open(self.terminal, errors="replace") as f:
                return f.read()
        except OSError:
            return ""

    def recorded(self) -> list:
        try:
            with open(self.recorder_state) as f:
                return [e for e in json.load(f)["log"] if e["kind"] != "up"]
        except (OSError, ValueError):
            return []

    # ------------------------------------------------------------ windows
    def find_window(self) -> dict:
        windows = [w for w in self.raw.ask("windows", pid=self.pid)["windows"] if (w.get("frame") or [0] * 4)[3] > 300]
        if not windows:
            raise RuntimeError("the app has no window in accessibility")
        return windows[0]

    def window_number(self) -> int:
        """The window server's number for the app's big window."""
        if not getattr(self, "number", None):
            p = subprocess.run([self.cua_bin, "call", "list_windows", json.dumps({"pid": self.pid})], capture_output=True, text=True, timeout=20)
            big = [w for w in json.loads(p.stdout)["windows"] if w["bounds"]["height"] > 300 and w["bounds"]["width"] > 500 and w.get("layer", 0) == 0]
            if not big:
                raise Invalid(f"the window server lists no window: {p.stdout[:200]}")
            self.number = big[0]["window_id"]
        return self.number

    def front(self, pid: int | None = None) -> None:
        pid = pid or self.pid
        for _ in range(6):
            self.raw.ask("activate", pid=pid)
            if wait(lambda: self.raw.ask("front")["pid"] == pid, 1.5):
                return
        subprocess.run([self.cua_bin, "call", "bring_to_front", json.dumps({"pid": pid})], capture_output=True, timeout=20)
        if not wait(lambda: self.raw.ask("front")["pid"] == pid, 2):
            raise Invalid(f"{self.raw.ask('front')} is in front, not {pid}")

    def ready(self, place: str = "front") -> None:
        """The state every trial starts from: the app reset, the keyboard in the terminal (a pane) or in no field."""
        self.show()
        self.command(op="reset")
        if self.state().get("counts"):
            raise Invalid(f"reset not confirmed: {self.state()['counts']}")
        # In a window of its own, a value set through accessibility is shown and never reaches the app, so its reset leaves it.
        for id, want in () if self.in_pane or "title" not in self.state()["values"] else (("detail-title", self.state()["values"]["title"]), ("kit-field", self.state()["values"]["kit"]["field"])):
            e = self.raw.ask("find", pid=self.pid, id=id, first=True)["found"]
            if e and e[0].get("AXValue") != want:
                self.raw.ask("set", h=e[0]["h"], name="AXValue", value=want)
                self.command(op="reset")
        self.raw.ask("forget")
        self.window = self.find_window()  # the handle just went too
        self.front(self.recorder.pid if place == "background" else self.pid)
        if self.in_pane and self.keyboard()["terminal"] is not True:
            self.action("focusRight")
            if not wait(lambda: self.keyboard()["terminal"], 3):
                raise Invalid(f"the terminal does not have the keyboard: {self.keyboard()}")
        time.sleep(0.35)  # the copy refreshes at most every 250 ms

    def stop(self) -> None:
        for p in (self.recorder, self.proc):
            if p and p.poll() is None:
                p.terminate()
                try:
                    p.wait(15)
                except subprocess.TimeoutExpired:
                    p.kill()
        if os.path.exists(self.sock):
            os.unlink(self.sock)


# ---------------------------------------------------------------- clients: locate and act

def box(e: dict) -> tuple[float, float, float, float]:
    f = e["frame"]
    return tuple(f) if isinstance(f, list) else (f["x"], f["y"], f["w"], f["h"])


class Listing:
    """A client that reads the whole window at once: `snapshot()` lists its elements, and a target is picked from the list."""
    last: dict = {}
    scrolled: dict = {}

    def snapshot(self) -> list[dict]:
        raise NotImplementedError

    def role_is(self, e, role):
        return e.get("role") == role

    def label_is(self, e, label):
        return str(e.get("label") or "") == label

    def locate(self, id: str | None, role: str, label: str | None, value: str | None = None):
        """By identifier, else by role and label, else by role and what it shows. A fresh reading each time."""
        t = time.monotonic()
        els = self.snapshot()
        hit, by = None, "none"
        if id:
            hit, by = next((e for e in els if e.get("identifier") == id), None), "id"
        if hit is None and label:
            hit, by = next((e for e in els if self.role_is(e, role) and self.label_is(e, label)), None), "label"
        if hit is None and value:
            hit, by = next((e for e in els if self.role_is(e, role) and value == str(e.get("value") or "")), None), "value"
        return hit, by if hit else "none", (time.monotonic() - t) * 1000

    def feed(self) -> list[tuple[dict, str, float]]:
        return [(e, str(e.get("label")), box(e)[1]) for e in self.snapshot()
                if self.role_is(e, "AXButton") and str(e.get("label") or "").startswith("Open ") and e.get("frame")]

    def center(self, e: dict, check: bool = False) -> tuple[float, float]:
        x, y, w, h = box(e)
        return x + (9 if check else w / 2), y + h / 2

    def confirm(self, target) -> dict:
        """The popover's button, in the window's own tree."""
        e, _, _ = self.locate(*target)
        return self.press(e) if e else {"err": None, "said_ok": False, "note": "no popover button"}


class RawClient:
    name = "ax"
    last: dict = {}
    scrolled: dict = {}

    def __init__(self, app: App):
        self.app, self.r = app, app.raw

    def locate(self, id: str | None, role: str, label: str | None, value: str | None = None) -> tuple[dict | None, str, float]:
        """By identifier, else by role and label, else by role and what it shows, as a tool author would. Whole tree each time: nothing is cached."""
        ms = 0.0
        tries = [("id", {"id": id})] if id else []
        if label:
            tries.append(("label", {"role": role, "label": label}))
        if value:
            tries.append(("value", {"role": role, "value": value}))
        for by, q in tries:
            r = self.r.ask("find", pid=self.app.pid, first=True, **q)
            ms += r["ms"]
            if r["found"]:
                return r["found"][0], by, ms
        return None, "none", ms

    def press(self, e: dict, name: str = "AXPress") -> dict:
        r = self.r.ask("action", h=e["h"], name=name)
        return {"err": r["err"], "said_ok": r["err"] == 0, "ms": r["ms"]}

    def set(self, e: dict, value) -> dict:
        r = self.r.ask("set", h=e["h"], name="AXValue", value=value)
        return {"err": r["err"], "said_ok": r["err"] == 0, "ms": r["ms"]}

    def center(self, e: dict, check: bool = False) -> tuple[float, float]:
        x, y, w, h = e["frame"]
        return (x + (9 if check else w / 2), y + h / 2)

    def click(self, e: dict, check: bool = False) -> dict:
        x, y = self.center(e, check)
        t = time.monotonic()
        self.r.ask("click", x=x, y=y)
        return {"err": None, "said_ok": None, "ms": (time.monotonic() - t) * 1000, "at": [x, y]}

    def type(self, e: dict, text: str) -> dict:
        """Focus the field through accessibility, then real key events to whatever has the keyboard."""
        r = self.r.ask("set", h=e["h"], name="AXFocused", value=True)
        self.r.ask("key", code=0, flags=0x100000)  # Command-A
        t = time.monotonic()
        self.r.ask("type", text=text)
        return {"err": r["err"], "said_ok": r["err"] == 0, "ms": r["ms"] + (time.monotonic() - t) * 1000}

    def wheel(self, e: dict, dy: int) -> None:
        x, y = self.center(e)
        self.r.ask("wheel", x=x, y=y, dy=-dy)

    def feed(self) -> list[tuple[dict, str, float]]:
        rows = self.r.ask("find", pid=self.app.pid, role="AXButton")["found"]
        named = [(e, str(e.get("AXTitle") or e.get("AXDescription") or "")) for e in rows]  # the copy says it as a description
        return [(e, name, e["frame"][1]) for e, name in named if name.startswith("Open ") and e.get("frame")]

    def confirm(self, target) -> dict:
        for pid in dict.fromkeys([self.app.pid, self.app.helper]):
            hit = self.r.ask("find", pid=pid, role=target[1], label=target[2], first=True)["found"]
            if hit:
                return {**self.press(hit[0]), "note": f"popover in pid {'app' if pid == self.app.pid else 'helper'}"}
        return {"err": None, "said_ok": False, "note": "no popover button"}

    def choose(self, e: dict, item: str) -> dict:
        r = self.press(e)
        t = time.monotonic()
        entry = None
        while entry is None and time.monotonic() - t < 2.5:
            for pid in dict.fromkeys([e["pid"], self.app.pid]):
                q = {"under": e["h"]} if pid == e["pid"] else {"pid": pid}
                found = self.r.ask("find", role="AXMenuItem", label=item, first=True, **q)["found"]
                if found:
                    entry = found[0]
                    break
        if entry is None:
            return {**r, "said_ok": False, "note": "no menu item"}
        s = self.press(entry)
        return {"err": [r["err"], s["err"]], "said_ok": s["said_ok"], "ms": (time.monotonic() - t) * 1000,
                "note": f"menu item in {'helper' if entry['pid'] == self.app.helper else 'cmux'} process"}


class CuaClient(Listing):
    name = "cua-driver"
    looks: list[dict] = []  # every look since the last row, whichever client object made it: the driver gives up after about a second

    @classmethod
    def drain(cls) -> dict:
        """The looks a row is about to be written for, as the row's own field; none for a row the driver took no part in."""
        looks, cls.looks[:] = list(cls.looks), []
        return {"driver_looks": looks} if looks else {}

    def __init__(self, app: App, stderr: str):
        self.app = app
        self.c = McpClient([app.cua_bin, "mcp"], stderr_path=stderr)
        self.c.initialize()
        self.version = self.c.server_info.get("version")
        self.session = f"axev-{os.getpid()}-{time.time_ns()}"  # two clients in one second must not share a session
        self.window_id = None

    def call(self, tool: str, **args) -> tuple[dict, bool, str, float]:
        t = time.monotonic()
        try:
            r = self.c.call(tool, {"session": self.session, **args}, timeout=60)
            data, error, text = (r.data if isinstance(r.data, dict) else {}), r.is_error, r.text()
        except Exception as e:  # a protocol error is the client's answer too
            data, error, text = {}, True, f"{type(e).__name__}: {e}"
        ms = (time.monotonic() - t) * 1000
        if tool == "get_window_state":
            self.looks.append({"pid": args.get("pid"), "ms": round(ms), "error": error, **{k: data.get(k) for k in ("truncated", "walk_elapsed_ms", "nodes_visited", "element_count")}})
        return data, error, text, ms

    def window(self) -> int:
        data, _, text, _ = self.call("list_windows", pid=self.app.pid)
        big = [w for w in data.get("windows") or [] if w["bounds"]["height"] > 300 and w["bounds"]["width"] > 500 and w.get("layer", 0) == 0]
        if not big:
            raise Invalid(f"the driver lists no window: {text[:200]}")
        self.window_id = big[0]["window_id"]
        return self.window_id

    def snapshot(self, **more) -> list[dict]:
        data, error, text, _ = self.call("get_window_state", pid=self.app.pid, window_id=self.window_id or self.window(),
                                         tree_format="both", max_elements=2000, include_screenshot=False, verbose=True, **more)
        if error:
            self.window()
            data, error, text, _ = self.call("get_window_state", pid=self.app.pid, window_id=self.window_id, tree_format="both",
                                             max_elements=2000, include_screenshot=False, verbose=True, **more)
        self.last = {k: data.get(k) for k in ("elements_complete", "element_count", "nodes_visited", "walk_elapsed_ms", "truncated")} if data else {"text": text[:400]}
        return self.named(data)

    @staticmethod
    def named(data: dict) -> list[dict]:
        """The elements, each with its identifier: the driver gives those in the Markdown tree only (0.40.2)."""
        ids = {int(n): i for n, i in re.findall(r"- \[(\d+)\].*?\[id=(\S+?)[ \]]", data.get("tree_markdown") or "")}
        els = data.get("elements") or []
        for e in els:
            e["identifier"] = ids.get(e.get("element_index"))
        return els

    def _acted(self, tool: str, **args) -> dict:
        data, error, text, ms = self.call(tool, **args)
        code = re.search(r"-25\d{3}", text)
        return {"err": int(code.group()) if code else (1 if error else 0), "said_ok": not error, "ms": ms,
                "effect": data.get("effect"), "route": data.get("route"), "reply": text[:300]}

    def press(self, e: dict) -> dict:
        return self._acted("click", element_token=e["element_token"])

    def click(self, e: dict, check: bool = False) -> dict:
        # Window screenshot pixels: the driver gives an element's place in them when it takes the picture.
        data, _, text, _ = self.call("get_window_state", pid=self.app.pid, window_id=self.window_id, tree_format="both",
                                     max_elements=2000, include_screenshot=True, verbose=True)
        same = next((x for x in self.named(data) if (x.get("role"), x.get("label"), x.get("identifier"))
                     == (e.get("role"), e.get("label"), e.get("identifier"))), None)
        f = (same or {}).get("screenshot_frame")
        if not f:
            return {"err": 1, "said_ok": False, "ms": 0, "reply": f"no screenshot place for the element: {text[:120]}"}
        return self._acted("click", pid=self.app.pid, window_id=self.window_id, x=f["x"] + (9 if check else f["w"] / 2), y=f["y"] + f["h"] / 2)

    def set(self, e: dict, value) -> dict:
        return self._acted("set_value", element_token=e["element_token"], value=str(value))

    def type(self, e: dict, text: str) -> dict:
        """One key aimed at the field, then text with no target: it lands wherever the keyboard is."""
        first = self._acted("press_key", pid=self.app.pid, window_id=self.window_id, element_token=e["element_token"], key="end")
        r = self._acted("type_text", pid=self.app.pid, text=text)
        return {**r, "err": [first["err"], r["err"]], "said_ok": first["said_ok"] and r["said_ok"], "ms": first["ms"] + r["ms"],
                "reply": first["reply"][:150] + " | " + r["reply"][:150]}

    def before_scroll(self) -> None:
        """Where the list is in the window's picture: the driver scrolls at a pixel of it."""
        self.window()
        data, *_ = self.call("get_window_state", pid=self.app.pid, window_id=self.window_id, tree_format="both", max_elements=2000,
                             include_screenshot=True, verbose=True)
        f = next((x for x in data.get("elements") or [] if x.get("label") == "book dentist 4"), {}).get("screenshot_frame")
        self.spot = (f["x"] + f["w"] / 2, f["y"] + f["h"] / 2) if f else (0, 0)

    def wheel(self, e: dict, dy: int) -> None:
        self.scrolled = self._acted("scroll", pid=self.app.pid, window_id=self.window_id, x=self.spot[0], y=self.spot[1],
                                    direction="down" if dy > 0 else "up", amount=max(1, abs(dy) // 40))

    def confirm(self, target) -> dict:
        for pid in dict.fromkeys([self.app.pid, self.app.helper]):
            for w in self.call("list_windows", pid=pid)[0].get("windows") or []:
                data, *_ = self.call("get_window_state", pid=pid, window_id=w["window_id"], tree_format="both", max_elements=2000,
                                     include_screenshot=False, verbose=True)
                hit = next((x for x in data.get("elements") or [] if x.get("label") == target[2]), None)
                if hit:
                    return {**self._acted("click", element_token=hit["element_token"]),
                            "note": f"popover in {'app' if pid == self.app.pid else 'helper'} window"}
        return {"err": None, "said_ok": False, "note": "no popover button"}

    def choose(self, e: dict, item: str) -> dict:
        if e["role"] == "AXPopUpButton":
            return self._acted("set_value", element_token=e["element_token"], value=item)
        r = self.press(e)
        time.sleep(0.3)
        for pid, where in ((self.app.pid, "cmux window"), (self.app.helper, "helper process")):
            windows = [self.window_id] if pid == self.app.pid else [
                w["window_id"] for w in (self.call("list_windows", pid=pid)[0].get("windows") or [])]
            for window in windows:
                data, *_ = self.call("get_window_state", pid=pid, window_id=window, tree_format="both", max_elements=2000,
                                     include_screenshot=False, verbose=True)
                entry = next((x for x in data.get("elements") or [] if x.get("label") == item), None)
                if entry:
                    s = self._acted("click", element_token=entry["element_token"])
                    return {**s, "err": [r["err"], s["err"]], "ms": r["ms"] + s["ms"], "note": f"menu item found in the {where}"}
        return {**r, "said_ok": False, "note": "no menu item", "reply": r["reply"]}

    def close(self):
        self.call("end_session")
        self.c.close()


# ---------------------------------------------------------------- tasks

class Task:
    """`run(client, app)` acts and returns the client's reply. `expect` is {control: exact count}; `final` checks values."""

    def __init__(self, name, run, expect, final=None, place="front", not_for=(), before=None, after=None, panes_only=False):
        self.name, self.run, self.expect, self.final, self.place = name, run, expect, final, place
        self.not_for, self.before, self.after, self.panes_only = not_for, before, after, panes_only


SAVE = ("save", "AXButton", "Save")
FLAG = ("flag", "AXCheckBox", "Flagged")
DONE2 = ("done-2", "AXCheckBox", "call the bank 2")
PRIORITY = ("priority", "AXSlider", "Priority")
TITLE = ("detail-title", "AXTextField", "Title", "water plants 1")
KIT_PRESS = ("kit-press", "AXButton", "Kit Press")
KIT_PLAIN = ("kit-plain", "AXButton", "Kit Plain")
KIT_CHECK = ("kit-check", "AXCheckBox", "Kit Check")
KIT_FIELD = ("kit-field", "AXTextField", "Kit Field", "kit text")
KIT_SLIDER = ("kit-slider", "AXSlider", "Kit Slider")
KIT_POP = ("kit-pop", "AXPopUpButton", None, "Alpha")


class NotFound(Exception):
    pass


def found(client, target) -> dict:
    e, by, ms = client.locate(*target)
    client.by, client.locate_ms = by, ms
    if e is None:
        raise NotFound(f"no element for {target}")
    return e


def press(target):
    return lambda c, a: c.press(found(c, target))


def click(target):
    return lambda c, a: c.click(found(c, target), check=target[1] == "AXCheckBox")


def put(target, value):
    return lambda c, a: c.set(found(c, target), value)


def write(target):
    """Sets a text of its own each time: in a window of its own a field can go on showing the last one."""
    def run(c, a):
        a.text = f"buy milk {time.time_ns() % 100000}"
        return c.set(found(c, target), a.text)
    return run


def wrote(name):
    return lambda a, v: (v["kit"]["field"] if name == "kit-field" else v[name]) == a.text


def type_in(target, text):
    return lambda c, a: c.type(found(c, target), text)


def choose(target, item):
    return lambda c, a: c.choose(found(c, target), item)


def find_only(by, targets):
    def run(c, a):
        misses, total = [], 0.0
        for id, role, label in targets:
            e, how, ms = c.locate(id if by == "id" else None, role, label if by == "label" else None)
            total += ms
            if e is None or not (e["AXRole"] == role if "AXRole" in e else c.role_is(e, role)):
                misses.append(id)
        c.by, c.locate_ms = by, total
        return {"err": 0, "said_ok": True, "ms": total, "misses": misses, "ok": not misses}
    return run


def scroll_and_press(c, a):
    """Wheel over the list until the row is there and inside the list, then press it."""
    target = ("done-40", "AXCheckBox", "plan the picnic 40")
    t = time.monotonic()
    spot = found(c, ("done-4", "AXCheckBox", "book dentist 4"))
    x, y, _, h = box(spot)
    middle, top = y + h / 2, y + h / 2 - 90
    a.list_at = (x + 20, middle)
    refused = 0
    while time.monotonic() - t < 25:
        e, by, _ = c.locate(*target)
        if e and e.get("frame") and top - 5 < box(e)[1] + box(e)[3] / 2 < top + 220:
            c.by, c.locate_ms = by, (time.monotonic() - t) * 1000
            return c.press(e)
        c.wheel(spot, 200)
        gone = c.scrolled.get("said_ok") is False and c.scrolled.get("effect") in (None, "not_delivered", "refused")
        refused = refused + 1 if gone else 0
        if refused == 3:
            raise NotFound(f"scrolling refused: {c.scrolled.get('err')} {c.scrolled.get('reply')}")
        time.sleep(0.15)
    raise NotFound("the row never came into the list")


def before_scroll(c, a):
    if hasattr(c, "before_scroll"):
        c.before_scroll()


def visible_feed(c, a):
    """A row well inside the feed's box right now, by its frame."""
    rows = c.feed()
    if len(rows) < 3:
        raise NotFound(f"{len(rows)} feed rows")
    top = a.feed_top
    inside = [r for r in rows if top + 50 < r[2] < top + 95] or [min(rows, key=lambda r: abs(r[2] - top - 70))]
    return inside[0]


def moving(how):
    def run(c, a):
        t = time.monotonic()
        e, label, _ = visible_feed(c, a)
        c.by, c.locate_ms = "label", (time.monotonic() - t) * 1000
        a.want = {"feed-open-" + label.split()[-1]: 1}
        return c.press(e) if how == "press" else c.click(e)
    return run


def scroll_at(speed):
    def before(c, a):
        e = a.raw.ask("find", pid=a.pid, role="AXButton", label="Open 1", first=True)["found"]
        if not e:
            raise NotFound("no feed row 1")
        a.feed_top = e[0]["frame"][1]
        a.command(op="scroll", speed=speed)
        time.sleep(1.0)
    return before


def move_window(size: bool):
    """Another place or size than the window has now, and back the next time. It goes by where the window is, not by a count of
    calls: a count shared by the two tasks came out the same each time when a client ran alone, and nothing changed (2026-12-23)."""
    def before(c, a):
        w = a.find_window()
        home, was = a.home[2:] if size else a.home[:2], w["frame"][2:] if size else w["frame"][:2]
        away = max(abs(p - q) for p, q in zip(home, was)) > 3
        want = list(home) if away else [home[0] + (40 if size else 60), home[1] + (30 if size else 60)]
        r = a.raw.ask("set", h=w["h"], **({"name": "AXSize", "size": want} if size else {"name": "AXPosition", "point": want}))
        now = a.find_window()["frame"]
        a.window_change = [was, now[2:] if size else now[:2]]
        if r.get("err") != 0 or max(abs(p - q) for p, q in zip(*a.window_change)) < 10:
            raise Invalid(f"the window did not change: {r}, {a.window_change}")
    return before


def cover(c, a):
    f = a.find_window()["frame"]
    a.cover = subprocess.Popen([a.raw.binary, "window", str(f[0] - 10), str(f[1] - 10), str(f[2] + 20), str(f[3] + 20), a.run + "/cover.json"],
                               start_new_session=True)
    if not wait(lambda: os.path.exists(a.run + "/cover.json"), 8):
        raise Invalid("no covering window")
    # A new process may not bring itself forward: without this its window opens behind cmux and covers nothing (seen 2026-12-23).
    a.front(a.cover.pid)
    time.sleep(0.8)
    if a.raw.ask("front")["pid"] != a.cover.pid:
        raise Invalid("the covering window did not stay in front")


def uncover(c, a):
    a.cover.kill()
    a.cover.wait()
    if os.path.exists(a.run + "/cover.json"):
        os.unlink(a.run + "/cover.json")


def minimize(c, a):
    r = a.raw.ask("set", h=a.window["h"], name="AXMinimized", value=True)
    if not wait(lambda: a.raw.ask("get", h=a.window["h"], name="AXMinimized").get("value"), 4):
        raise Invalid(f"the window did not minimize: {r}")
    time.sleep(1.0)


def restore(c, a):
    a.raw.ask("set", h=a.window["h"], name="AXMinimized", value=False)
    if not wait(lambda: not a.raw.ask("get", h=a.window["h"], name="AXMinimized").get("value"), 4):
        raise RuntimeError("the window did not come back from the Dock")  # the row's `cleanup` says so
    time.sleep(1.0)


def list_home(c, a):
    if getattr(a, "list_at", None):
        for _ in range(4):
            a.raw.ask("wheel", x=a.list_at[0], y=a.list_at[1], dy=4000)
            time.sleep(0.1)
        time.sleep(0.3)


def close_menus(c, a):
    a.raw.ask("key", code=53)
    time.sleep(0.2)


def is_value(name, want):
    def check(a, values):
        v = values["kit"][name[4:]] if name.startswith("kit-") else values[name]
        return abs(v - want) < 0.51 if isinstance(want, (int, float)) else v == want
    return check


FIND = [SAVE, FLAG, PRIORITY, KIT_PLAIN, KIT_CHECK, KIT_SLIDER]


def tasks() -> list[Task]:
    T = Task
    return [
        T("find by identifier", find_only("id", FIND), {}),
        T("find by role and label", find_only("label", FIND), {}),
        T("press button (SwiftUI)", press(SAVE), {"save": 1}),
        T("press button (AppKit, title changes)", press(KIT_PRESS), {"kit-press": 1}),
        T("press button (AppKit)", press(KIT_PLAIN), {"kit-plain": 1}),
        T("press toggle (SwiftUI)", press(FLAG), {"flag": 1}),
        T("press checkbox (AppKit)", press(KIT_CHECK), {"kit-check": 1}),
        T("press toggle in a list", press(DONE2), {"done-2": 1}),
        T("click button (SwiftUI)", click(SAVE), {"save": 1}),
        T("click button (AppKit)", click(KIT_PLAIN), {"kit-plain": 1}),
        T("click toggle (SwiftUI)", click(FLAG), {"flag": 1}),
        T("click checkbox (AppKit)", click(KIT_CHECK), {"kit-check": 1}),
        T("click toggle in a list", click(DONE2), {"done-2": 1}),
        T("slider to 7 (SwiftUI)", put(PRIORITY, 7), {"priority": 1}, is_value("priority", 7)),
        T("slider to 7 (AppKit)", put(KIT_SLIDER, 7), {"kit-slider": 1}, is_value("kit-slider", 7)),
        T("set text (SwiftUI)", write(TITLE), {"title": 1}, wrote("title")),
        T("set text (AppKit)", write(KIT_FIELD), {"kit-field": 1}, wrote("kit-field")),
        T("type keys (SwiftUI)", type_in(TITLE, " typed"), {"title": 1}, lambda a, v: v["title"].endswith(" typed")),
        T("type keys (AppKit)", type_in(KIT_FIELD, " typed"), {"kit-field": 1}, lambda a, v: v["kit"]["field"].endswith(" typed")),
        T("scroll to a row and press", scroll_and_press, {"done-40": 1}, before=before_scroll, after=list_home),
        T("menu item", choose(("more", "AXMenuButton", "More"), "Archive"), {"archive": 1}, after=close_menus),
        T("pop-up (AppKit)", choose(KIT_POP, "Beta"), {"kit-pop": 1}, is_value("kit-pop", "Beta"), after=close_menus),
        T("picker (SwiftUI)", choose(("list-picker", "AXPopUpButton", "List", "Home"), "Work"), {"list": 1}, is_value("list", "Work"), after=close_menus),
        T("popover button", popover, {"info": 1, "info-confirm": 1}, after=close_menus),
        T("press while scrolling 120 pt/s", moving("press"), None, before=scroll_at(120)),
        T("click while scrolling 120 pt/s", moving("click"), None, before=scroll_at(120)),
        T("press while scrolling 600 pt/s", moving("press"), None, before=scroll_at(600)),
        T("click while scrolling 600 pt/s", moving("click"), None, before=scroll_at(600)),
        T("click right after a move", click(KIT_PLAIN), {"kit-plain": 1}, before=move_window(False)),
        T("click right after a resize", click(KIT_PLAIN), {"kit-plain": 1}, before=move_window(True)),
        T("background: press", press(KIT_PLAIN), {"kit-plain": 1}, place="background"),
        T("background: toggle", press(FLAG), {"flag": 1}, place="background"),
        T("background: set text", write(TITLE), {"title": 1}, wrote("title"), place="background"),
        T("background: type", type_in(KIT_FIELD, " typed"), {"kit-field": 1}, lambda a, v: v["kit"]["field"].endswith(" typed"),
          place="background", not_for=("ax",)),
        T("covered: press", press(KIT_PLAIN), {"kit-plain": 1}, before=cover, after=uncover),
        T("covered: set text", write(TITLE), {"title": 1}, wrote("title"), before=cover, after=uncover),
        T("minimized: press", press(KIT_PLAIN), {"kit-plain": 1}, before=minimize, after=restore),
        T("minimized: set text", write(TITLE), {"title": 1}, wrote("title"), before=minimize, after=restore),
    ]


def popover(c, a):
    r = c.press(found(c, ("info", "AXButton", "Info")))
    time.sleep(0.6)
    s = c.confirm(("info-confirm", "AXButton", "Got it"))
    return {**s, "err": [r["err"], s["err"]], "reply": s.get("reply") or r.get("reply")}


# ---------------------------------------------------------------- one trial

def judge(task: Task, app: "App", want: dict, state: dict, reply: dict, leaks: str) -> dict:
    counts = state.get("counts") or {}
    acted = {k: counts.get(k, 0) for k in want}
    # "draft" and "title" change when their buttons act; anything else that was not asked for is a wrong target.
    wrong = {k: v for k, v in counts.items() if k not in want}
    enough = all(n >= 1 for n in acted.values()) if want else reply.get("ok", True)
    double = {k: n for k, n in acted.items() if k not in VALUES and n > want[k]}
    value_ok = task.final is None or task.final(app, state["values"])
    did = bool(want) and enough and value_ok
    ok = (did or not want and enough) and not wrong and not double and not leaks
    said = reply.get("said_ok")
    return {"ok": ok, "acted": counts, "wrong": wrong, "double": double, "leaked": leaks,
            "value_ok": value_ok, "false_error": bool(did and said is False), "false_success": bool(want and not did and said is True)}


def trial(task: Task, client, app: App, round_: int, session: int) -> dict:
    row = {"tier": "ax-tool", "condition": app.condition, "client": client.name, "version": getattr(client, "version", None), "task": task.name, "session": session,
           "round": round_, "at": time.time()}
    client.by, client.locate_ms, client.last, client.scrolled, app.want = None, None, {}, {}, None
    started = False
    try:
        app.ready(task.place)
        terminal, recorded, tabs = app.leaked_terminal(), len(app.recorded()), app.tabs()
        if task.before:
            task.before(client, app)
        started = True
        t = time.monotonic()
        try:
            reply = task.run(client, app)
        except NotFound as e:
            reply = {"err": None, "said_ok": False, "not_found": str(e)}
        row["total_ms"] = round((time.monotonic() - t) * 1000, 1)
        want = task.expect if task.expect is not None else (app.want or {"feed-open": 1})

        def done():
            s = app.state()
            return all(s.get("counts", {}).get(k, 0) >= n for k, n in want.items()) and (task.final is None or task.final(app, s["values"]))
        if want:
            wait(done, 0.6 if reply.get("not_found") else 2.0)
        time.sleep(0.5)  # a second effect of one action comes within this (0.33 s was seen)
        leaks = app.leaked_terminal()[len(terminal):] + "".join(e["value"] for e in app.recorded()[recorded:] if e["kind"] == "key")
        app.command(op="touch")  # a control changed behind the app's back shows in the values too
        verdict = judge(task, app, want, app.state(), reply, leaks)
        if app.tabs() != tabs:
            verdict.update(ok=False, wrong={**verdict["wrong"], "cmux tab": 1})
        if "right after a" in task.name:
            row["window_change"] = app.window_change
        row.update(verdict, want=want, reply=reply, by=client.by, locate_ms=client.locate_ms,
                   look=client.last, scrolled=client.scrolled,
                   values=app.state()["values"])
    except Invalid as e:
        row.update(ok=False, invalid=str(e))
    except Exception as e:
        row.update(ok=False, error=f"{type(e).__name__}: {e}", **({} if started else {"invalid": f"{type(e).__name__}: {e}"}))
    finally:
        if task.after:
            try:
                task.after(client, app)
            except Exception as e:
                row["cleanup"] = f"{type(e).__name__}: {e}"
    return row


def run(condition: str, app_path: str, out: str, axclient: str, cua: str, rounds: int, session: int, only: str | None = None,
        clients: str | None = None, tools: list[str] = (), helper_from: str | None = None) -> None:
    raw = Raw(axclient)
    if not raw.ask("trusted")["trusted"]:
        raise SystemExit("this Mac gives the accessibility client no permission")
    os.makedirs(out, exist_ok=True)
    app = App(condition, app_path, os.path.join(out, f"run-{condition}-{session}"), raw, cua, helper_from)
    path = os.path.join(out, "ax-tool.jsonl")
    try:
        app.start()
        from .ax_clients import extra
        chosen = [RawClient(app), CuaClient(app, os.path.join(app.run, "cua.stderr")), *(extra(t, app, app.run) for t in tools)]
        chosen = [c for c in chosen if not clients or c.name in clients.split(",")]
        with open(path, "a") as f:
            for r in range(rounds):
                for c in chosen:
                    getattr(c, "new_round", lambda: None)()
                for task in tasks():
                    if only and not re.search(only, task.name):
                        continue
                    for client in chosen:
                        if client.name in task.not_for:
                            continue
                        row = trial(task, client, app, r, session)
                        f.write(json.dumps({**row, **CuaClient.drain()}) + "\n")
                        f.flush()
                        mark = "INVALID" if row.get("invalid") else "ok  " if row["ok"] else "FAIL"
                        extra = {k: row[k] for k in ("invalid", "error", "wrong", "double", "leaked", "false_error", "false_success") if row.get(k)}
                        if not row["ok"]:
                            extra["reply"] = str(row.get("reply"))[:260]
                        print(f"{mark} {condition:10} {client.name:10} {task.name:38} {row.get('total_ms')} {extra or ''}", flush=True)
                        if app.proc.poll() is not None:
                            raise SystemExit(f"{condition}: the app ended with {app.proc.returncode}")
        for c in chosen[1:] if chosen[0].name == "ax" else chosen:
            c.close()
    finally:
        app.stop()
        raw.close()


def serve(condition: str, app_path: str, out: str, axclient: str, cua: str, session: int) -> None:
    """The test Mac's side of the agent tier (ax_agent.py): starts the app, then answers `reset` and `state` on stdin."""
    import sys
    raw = Raw(axclient)
    os.makedirs(out, exist_ok=True)
    app = App(condition, app_path, os.path.join(out, f"run-agent-{condition}-{session}"), raw, cua)
    say = lambda **a: print(json.dumps(a), flush=True)
    try:
        app.start()
        name = app.info.get("CFBundleName", "cmux") if app.in_pane else os.path.basename(sample(app.app))
        say(ready=True, pid=app.pid, title=app.window.get("AXTitle"), app=name)
        terminal, recorded = "", 0
        for line in sys.stdin:
            op = json.loads(line)["op"]
            if op == "reset":
                try:
                    app.ready()
                    x, y, *_ = app.window["frame"]
                    e = raw.ask("find", pid=app.pid, role="AXCheckBox", label="water plants 1", first=True)["found"]
                    if e and e[0].get("frame"):
                        app.list_at = (e[0]["frame"][0] + 20, app.list_y) if hasattr(app, "list_y") else (e[0]["frame"][0] + 20, e[0]["frame"][1] + 60)
                        app.list_y = app.list_at[1]
                        list_home(None, app)
                    app.ready()
                    terminal, recorded = app.leaked_terminal(), len(app.recorded())
                    say(reset=True)
                except Exception as e:
                    say(invalid=f"{type(e).__name__}: {e}")
            else:
                app.command(op="touch")
                s = app.state()
                keys = "".join(e["value"] for e in app.recorded()[recorded:] if e["kind"] == "key")
                say(counts=s["counts"], values=s["values"], leaked=app.leaked_terminal()[len(terminal):] + keys)
    finally:
        app.stop()
        raw.close()
