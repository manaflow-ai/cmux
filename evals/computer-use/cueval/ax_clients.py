# SPDX-License-Identifier: MIT
"""Public accessibility tools as clients of the helper-pane tier (ax_tier.py), each driven the way its own docs say.

A client turns the tool's reading of the window into a list of {role, label, identifier, value, frame}, then acts through
the tool. Nothing here works around a tool: what it refuses, misses or gets wrong is the result. Versions tried:
agent-desktop 1.4.1, Peekaboo 4.11.0, mcp-server-macos-use 205c8880 with MacosUseSDK a2d78663.
"""

from __future__ import annotations

import json
import re
import subprocess
import time

from .ax_tier import Invalid, Listing, box
from .mcp import McpClient


class McpTool:
    """One MCP server over stdio. A protocol error is the tool's answer too."""

    def __init__(self, argv: list[str], stderr: str):
        self.c = McpClient(argv, stderr_path=stderr)
        self.c.initialize()
        self.version = self.c.server_info.get("version")

    def call(self, tool: str, **args) -> tuple[dict, bool, str, float]:
        t = time.monotonic()
        try:
            r = self.c.call(tool, args, timeout=60)
            data, error, text = (r.data if isinstance(r.data, dict) else {}), r.is_error, r.text()
        except Exception as e:
            data, error, text = {}, True, f"{type(e).__name__}: {e}"
        return data, error, text, (time.monotonic() - t) * 1000

    def close(self):
        self.c.close()


def around(e, areas) -> dict | None:
    """The smallest of these that has the element's corner in it."""
    x, y, *_ = box(e)
    hold = [a for a in areas if a["frame"] and a["frame"]["x"] <= x <= a["frame"]["x"] + a["frame"]["w"]
            and a["frame"]["y"] <= y <= a["frame"]["y"] + a["frame"]["h"]]
    return min(hold, key=lambda a: a["frame"]["w"] * a["frame"]["h"]) if hold else None


class AgentDesktop(Listing):
    """Refs from `snapshot`, actions by ref. Headless as shipped; `--headed` only where its docs ask for it (menus, keys)."""
    name = "agent-desktop"
    ROLES = {"AXButton": {"button"}, "AXCheckBox": {"checkbox"}, "AXSlider": {"slider"}, "AXTextField": {"textfield"},
             "AXPopUpButton": {"combobox", "popupbutton"}, "AXMenuButton": {"menubutton"}, "AXMenuItem": {"menuitem"}}

    def __init__(self, app, binary: str, stderr: str):
        self.app = app
        self.quiet, self.headed = McpTool([binary, "mcp"], stderr), McpTool([binary, "--headed", "mcp"], stderr)
        self.version = self.quiet.version

    @property
    def window(self) -> str:
        return f"w-{self.app.window_number()}"

    def snapshot(self, **more) -> list[dict]:
        args = more or {"window_id": self.window}
        data, error, text, _ = self.quiet.call("desktop_snapshot", max_depth=60, include_bounds=True, **args)
        body = data.get("data") or {}
        self.last = {"complete": body.get("complete"), "refs": body.get("ref_count"), "text": text[:300] if error else ""}
        out = []

        def walk(n):
            b = n.get("bounds")
            out.append({"role": n.get("role"), "label": n.get("name"), "identifier": (n.get("native_id") or {}).get("value"),
                        "value": n.get("value"), "frame": b and {"x": b["x"], "y": b["y"], "w": b["width"], "h": b["height"]},
                        "ref": n.get("ref_id"), "actions": n.get("available_actions") or []})
            for c in n.get("children") or []:
                walk(c)
        if body.get("tree"):
            walk(body["tree"])
        return out

    def role_is(self, e, role):
        return e["role"] in self.ROLES.get(role, {role})

    def _act(self, server, tool: str, **args) -> dict:
        data, error, text, ms = server.call(tool, **args)
        fault = data.get("error") or {}
        body = data.get("data") or {}
        ok = bool(data.get("ok")) and not error
        return {"err": 0 if ok else fault.get("code") or text[:80], "said_ok": ok, "ms": ms,
                "effect": (body.get("disposition") or fault.get("disposition") or {}).get("delivery"),
                "route": "+".join(s.get("label", "") for s in body.get("steps") or []), "reply": (fault.get("message") or text)[:300]}

    def press(self, e):
        return self._act(self.quiet, "desktop_click", ref_id=e["ref"]) if e.get("ref") else self.no_ref(e)

    @staticmethod
    def no_ref(e):
        return {"err": "no ref", "said_ok": False, "ms": 0, "reply": f"the snapshot gives {e['label']!r} no ref"}

    def click(self, e, check=False):
        w = self.app.find_window()["frame"]
        x, y = self.center(e, check)
        return self._act(self.quiet, "desktop_mouse_click", window_id=self.window, window_xy=f"{x - w[0]:.0f},{y - w[1]:.0f}")

    def set(self, e, value):
        return self._act(self.quiet, "desktop_set_value", ref_id=e["ref"], value=str(value))

    def type(self, e, text):
        return self._act(self.headed, "desktop_type", ref_id=e["ref"], text=text)

    def wheel(self, e, dy):
        area = around(e, [a for a in self.snapshot() if "Scroll" in a["actions"]])  # a unit is a tenth of the way, about five rows
        self.scrolled = self._act(self.quiet, "desktop_scroll", ref_id=area["ref"], direction="down" if dy > 0 else "up",
                                  amount=1) if area else {"said_ok": False, "reply": "no scroll area with a ref"}

    def choose(self, e, item):
        return self._act(self.headed, "desktop_select", ref_id=e["ref"], value=item)

    def close(self):
        self.quiet.close()
        self.headed.close()


class Peekaboo(Listing):
    """The command line, as its quick start has it: `see` for ids, then one command per action, in the background.

    `--tree --no-screenshot`, because the test Mac gives it no Screen Recording. Clicks at a point go through its
    foreground delivery, since a background one needs a screenshot.
    """
    name = "peekaboo"

    def __init__(self, app, binary: str):
        self.app, self.binary = app, binary
        self.version = subprocess.run([binary, "--version"], capture_output=True, text=True).stdout.split(" (")[0].split()[-1]

    heard: list | None = None  # a list: keep every reply whole, with the tool's own debug log

    def cli(self, *args: str) -> tuple[dict, str, float]:
        if self.heard is not None:
            args = (*args, "--verbose")
        t = time.monotonic()
        try:
            p = subprocess.run([self.binary, *args, "--json"], capture_output=True, text=True, timeout=60, env=self.app.env)
            text = p.stdout or p.stderr
        except subprocess.TimeoutExpired:
            text = '{"success": false, "error": {"code": "timeout after 60 s"}}'
        try:
            data = json.loads(text)
        except ValueError:
            data = {"success": False, "error": {"message": text[:300]}}
        if self.heard is not None:
            self.heard.append({"args": args, "reply": text[:12000]})
        if "registry is at capacity" in text:  # its daemon refuses everything from then on; the trial never began
            raise Invalid("Peekaboo's daemon holds too many sessions: " + text[:200])
        return data, text, (time.monotonic() - t) * 1000

    def new_round(self) -> None:
        """Its daemon takes no new session after some hundred commands (not even `daemon stop`), so each round starts a new one."""
        subprocess.run(["pkill", "-f", re.escape(self.binary) + " daemon run"])
        time.sleep(1)

    def target(self) -> list[str]:
        return ["--pid", str(self.app.pid), "--window-id", str(self.app.window_number())]

    def snapshot(self, *target) -> list[dict]:
        data, text, _ = self.cli("see", *(target or self.target()), "--tree", "--no-screenshot", "--fresh", "--max-elements", "2000")
        body = data.get("data") or {}
        self.last = {k: body.get(k) for k in ("snapshot_reusable", "mutation_targeting_available", "element_count", "warning", "warnings")}
        if not data.get("success"):
            self.last["error"] = str(data.get("error"))[:400]
        self.id = body.get("snapshot_id")
        out = []
        for e in body.get("ui_elements") or []:
            b = e.get("bounds")
            out.append({"role": e.get("ax_role"), "label": e.get("label") or e.get("title"), "identifier": e.get("identifier"),
                        "value": e.get("value"), "frame": b and {"x": b["x"], "y": b["y"], "w": b["width"], "h": b["height"]},
                        "on": e["id"], "actionable": e.get("is_actionable")})
        return out

    def _act(self, *args) -> dict:
        data, text, ms = self.cli(*args)
        fault, outcome = data.get("error") or {}, data.get("outcome") or {}
        code = re.search(r"-25\d{3}", text)
        ok = bool(data.get("success"))
        return {"err": 0 if ok else (int(code.group()) if code else fault.get("code") or "error"), "said_ok": ok, "ms": ms,
                "effect": outcome.get("state"), "route": outcome.get("delivery_mechanism"),
                "reply": " ".join(str(fault.get(k) or "") for k in ("message", "details"))[:400]}

    def _on(self, e) -> list[str]:
        return ["--on", e["on"], *(["--snapshot", self.id] if self.id else [])]

    def press(self, e):
        return self._act("click", *self._on(e))

    def click(self, e, check=False):
        x, y = self.center(e, check)
        return self._act("click", "--foreground", "--global", "--at", f"{x:.0f},{y:.0f}", "--pid", str(self.app.pid))

    def set(self, e, value):
        return self._act("set-value", str(value), *self._on(e))

    def type(self, e, text):
        """Focus the field with a click on its element, then text aimed at the app's window: its background delivery."""
        first = self.press(e)
        r = self._act("type", text, *self.target())
        return {**r, "err": [first["err"], r["err"]], "ms": first["ms"] + r["ms"], "said_ok": r["said_ok"],
                "reply": (first["reply"] + " | " + r["reply"])[:400]}

    def wheel(self, e, dy):
        area = around(e, [a for a in self.snapshot() if a["role"] == "AXScrollArea"])
        self.scrolled = self._act("scroll", "--direction", "down" if dy > 0 else "up", "--amount", "1", *self._on(area)) if area else {
            "said_ok": False, "reply": "no scroll area"}

    def choose(self, e, item):
        first = self.press(e)
        time.sleep(0.4)
        for where, target in (("window", self.target()), ("app", ["--pid", str(self.app.pid)]), ("helper", ["--pid", str(self.app.helper)])):
            entry = next((x for x in self.snapshot(*target) if item in (x["label"], x["value"]) and "Menu" in str(x["role"])), None)
            if entry:
                r = self.press(entry)
                return {**r, "err": [first["err"], r["err"]], "ms": first["ms"] + r["ms"], "note": f"menu item in the {where}"}
        return {**first, "said_ok": False, "note": "no menu item"}

    def close(self):
        self.cli("daemon", "stop")


class MacosUse(Listing):
    """Everything by one process id and a place on the screen. It reads no identifiers, and brings the app forward itself."""
    name = "macos-use"
    LINE = re.compile(r'^\s*\[(\w+)[^\]]*\](?: "(.*)")? x:(-?\d+) y:(-?\d+) w:(\d+) h:(\d+)')
    LINE_NO_PLACE = re.compile(r'^\s*\[(\w+)[^\]]*\](?: "(.*)")?')

    def __init__(self, app, binary: str, stderr: str):
        self.app = app
        self.s = McpTool([binary], stderr)
        self.version = f"205c8880 ({self.s.version})"

    def snapshot(self, pid=None) -> list[dict]:
        _, error, text, _ = self.s.call("macos-use_refresh_traversal", pid=pid or self.app.pid)
        file = re.search(r"^file: (\S+)", text, re.M)
        self.last = {"text": text[:300] if error or not file else "", "elements": text.count("\n")}
        out = []
        if file and not error:
            with open(file.group(1)) as f:
                for line in f:
                    m = self.LINE.match(line)
                    if m:
                        role, label, *b = m.groups()
                        out.append({"role": role, "label": label, "identifier": None, "value": label,
                                    "frame": dict(zip("xywh", map(float, b)))})
        return out

    def label_is(self, e, label):
        return bool(e["label"]) and (e["label"] == label or e["label"].endswith(" " + label))

    def _act(self, tool, e=None, **args):
        if e:
            args.update(x=e["frame"]["x"], y=e["frame"]["y"], width=e["frame"]["w"], height=e["frame"]["h"])
        _, error, text, ms = self.s.call(tool, pid=self.app.pid, **args)
        ok = not error and "status: success" in text
        code = re.search(r"-25\d{3}", text)
        return {"err": 0 if ok else (int(code.group()) if code else "error"), "said_ok": ok, "ms": ms,
                "reply": text[:300] if not ok else (re.search(r"summary: (.*)", text) or [text, text])[1][:300]}

    def press(self, e):
        return self._act("macos-use_press_ax_and_traverse", e)

    def click(self, e, check=False):
        x, y = self.center(e, check)
        return self._act("macos-use_click_and_traverse", x=x, y=y)

    def set(self, e, value):
        return self._act("macos-use_set_value_and_traverse", e, value=str(value))

    def type(self, e, text):
        first = self._act("macos-use_click_and_traverse", e)
        self._act("macos-use_press_key_and_traverse", keyName="End")
        r = self._act("macos-use_type_and_traverse", text=text)
        return {**r, "err": [first["err"], r["err"]], "ms": first["ms"] + r["ms"]}

    def wheel(self, e, dy):
        x, y = self.center(e)  # its docs say positive is down; it scrolled up on macOS 27.2
        self.scrolled = self._act("macos-use_scroll_and_traverse", x=x, y=y, deltaY=-max(1, abs(dy) // 40) * (1 if dy > 0 else -1))

    def choose(self, e, item):
        first = self.click(e)
        time.sleep(0.3)
        for where, pid in (("app", self.app.pid), ("helper", self.app.helper)):
            entry = next((x for x in self.snapshot(pid) if x["role"] == "AXMenuItem" and x["label"] == item and x["frame"]), None)
            if entry:
                r = self.click(entry)
                return {**r, "err": [first["err"], r["err"]], "ms": first["ms"] + r["ms"], "note": f"menu item under the {where}'s pid"}
        return {**first, "said_ok": False, "note": "no menu item"}

    def close(self):
        self.s.close()


def extra(spec: str, app, run: str):
    """`name=path` from the command line."""
    name, _, path = spec.partition("=")
    if name == "agent-desktop":
        return AgentDesktop(app, path, run + "/agent-desktop.stderr")
    if name == "peekaboo":
        return Peekaboo(app, path)
    if name == "macos-use":
        return MacosUse(app, path, run + "/macos-use.stderr")
    raise Invalid(f"no client called {name}")
