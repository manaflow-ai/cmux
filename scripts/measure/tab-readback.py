#!/usr/bin/env python3
"""The app half of scripts/measure/tab-readback.sh: two merged fixes read back on a running NIGHTLY side instance.

  tab-readback.py --app APP --pid-file F --out DIR [--control-socket S] [--dmg URL] [--tabs N]

tabs (#52099, ask-3fda3b3a7e)
    One pane gets new tabs one at a time (`action.run newTab.default`, the strip's + and Cmd-T path) until it holds
    N (default 24), 0.8 s apart, then a burst of 4 with no pause, while the display is recorded (the .sh). Window
    shots at 4, 12, N tabs and after the burst; the tab titles as the accessibility tree reports them. The judge of
    "the end bit the text has a weird rewritten thing" is the recording and the shots, so this part passes when
    the tabs opened and the shots exist; the reader looks at them.
pin (#52050, ask c-b5d3e0efb6, task #134 "Mango")
    Through the copy's own daemon (its socket found as hot-apply.py does): a group Leads holding Kiwi, Mango and
    Plum; Mango then flagged pinned inside the group (`extra.pinned`, first among Leads' members), the pin an older
    daemon made. Its hover Unpin (AX "Unpin workspace", after the pointer rests on the row) is pressed, else its
    menu's Unpin Workspace. Pass: after it, Mango's sidebar item is still in Leads (same section and parent), no
    longer flagged, and no "Unpin" control shows for the row under the pointer. Shots before, hovered, after.
Writes OUT/result.json and prints `TAB_READBACK {json}`. Exit 0 when both parts pass.
"""
from __future__ import annotations

import argparse
import atexit
import importlib.util
import itertools
import json
import os
import plistlib
import re
import select
import socket
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    import select
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


lkr = load("lkr", HERE / "look-keys-readback.py")
hot = load("hot_apply", ROOT / "scripts/cmux-next/hot-apply.py")
PROTOCOL = "cmux.protocol/2"
_ids = itertools.count(1)


def mark(what: str) -> None:
    """A timestamp the reader matches against the recording (its READY epoch_ms)."""
    lkr.say(f"MARK epoch_ms={int(time.time() * 1000)} {what}")


# ---------------------------------------------------------------- daemon


def v2(sock: str, operation: str, params: dict | None = None, mutate: bool = False) -> dict:
    envelope = {"protocol": PROTOCOL, "type": "request", "id": f"r{next(_ids)}", "operation": operation,
                "params": {"machine": "current", "session": "current", **(params or {})}}
    if mutate:
        envelope["idempotency_key"] = f"tabrb-{os.getpid()}-{next(_ids)}"
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(20)
            conn.connect(sock)
            conn.sendall(json.dumps(envelope).encode() + b"\n")
            buf = b""
            while True:
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    reply = json.loads(line)
                    if reply.get("id") == envelope["id"] or reply.get("type") == "response":
                        return reply
                chunk = conn.recv(1 << 20)
                if not chunk:
                    return {"ok": False, "error": "socket closed"}
                buf += chunk
    except (OSError, ValueError) as error:
        return {"ok": False, "error": str(error)}


def ok(sock: str, operation: str, params: dict | None = None, mutate: bool = False):
    reply = v2(sock, operation, params, mutate)
    if not reply.get("ok"):
        raise RuntimeError(f"{operation}: {json.dumps(reply.get('error'))[:600]}")
    return reply.get("result")


def doc_item(doc: dict, workspace_id: str) -> dict | None:
    """The sidebar item that shows WORKSPACE_ID (its ref names it)."""
    for item in doc.get("items") or []:
        body = json.dumps(item.get("body") or item.get("ref") or {})
        if workspace_id in body:
            return item
    return None


def placement(item: dict | None) -> dict | None:
    if not item:
        return None
    return {"id": item.get("id"), "section": item.get("section"), "parent": item.get("parent"),
            "order": item.get("order"), "pinned_flag": (item.get("extra") or {}).get("pinned"),
            "unpin_to": (item.get("extra") or {}).get("unpin_to")}


def members(doc: dict, parent: str | None) -> list[str]:
    rows = [i for i in doc.get("items") or [] if parent and i.get("parent") == parent]
    return [i["id"] for i in sorted(rows, key=lambda i: (str(i.get("order") or ""), i["id"]))]


# ---------------------------------------------------------------- AX


# The raw cua-driver replies behind the last empty read, so a red can say whether the driver erred or the
# tree came back in a shape the walk does not know (cmuxs/cmux9s 11-28: empty only after the 28-tab burst).
AX_EMPTY_RAW: list = []


# CuaDriver stops a get_window_state walk after timeout_ms, 1000 ms unless told, and answers a partial tree
# (cmuxterm-hq docs/handbook/probe-reads-one-window.md); 8 s is the walk budget the other probes ask for.
WALK_TIMEOUT_MS = 8000
# A tree_markdown row: '- [12] AXRadioButton "Mango" (Mango, Leads) [id=... actions=[...]]', the [N] only on rows
# CuaDriver can click. cmuxs-3 and cmux9s (steps 893be863, c0f77ceb, 11-29) answered only tree_markdown, no element
# list, so a walk that read only structured elements found none and the run stopped as a rig failure.
MARKDOWN_ROW = re.compile(r'^\s*- (?:\[(\d+)\] )?(AX\w+)((?: "[^"]*")*)(?: = "([^"]*)")?(?: \(([^)]*)\))?')


def markdown_nodes(markdown: str, window_id, snapshot_id=None) -> list:
    """The rows of a tree_markdown answer: role, the quoted and parenthesised text as label, and the row's [N] as
    its element_index where CuaDriver gave one, plus "SNAPSHOT:N" as its element_token when the answer named its
    snapshot: drivers that answer only markdown take element_token and refuse element_index (step 0ad27be5,
    11-29: "click: unknown argument element_index", so the right-click on Mango never happened)."""
    found = []
    for line in markdown.splitlines():
        match = MARKDOWN_ROW.match(line)
        if not match:
            continue
        words = re.findall(r'"([^"]*)"', match.group(3)) + [match.group(4) or "", match.group(5) or ""]
        node = {"role": match.group(2), "label": " ".join(dict.fromkeys(w.strip() for w in words if w.strip())),
                "_window": window_id, "_markdown": True}
        if match.group(1) is not None:
            node["element_index"] = int(match.group(1))
            if snapshot_id:
                node["element_token"] = f"{snapshot_id}:{match.group(1)}"
        found.append(node)
    return found


def ax_elements(pid: int) -> list:
    found: list = []
    raw: list = []

    def visit(node, window_id):
        if isinstance(node, dict):
            if "role" in node and ("element_token" in node or "element_index" in node or "frame" in node):
                found.append(dict(node, _window=window_id))
            for value in node.values():
                visit(value, window_id)
        elif isinstance(node, list):
            for value in node:
                visit(value, window_id)

    windows = lkr.cua("list_windows", {"pid": pid})
    raw.append({"list_windows": str(windows)[:1500]})
    for window in windows.get("windows") or []:
        if isinstance(window, dict) and window.get("window_id") is not None:
            state = lkr.cua("get_window_state", {"pid": pid, "window_id": window["window_id"],
                                                 "include_screenshot": False, "include_accessibility_tree": True,
                                                 "timeout_ms": WALK_TIMEOUT_MS, "max_depth": 80,
                                                 "max_elements": 8000}, timeout=60)
            if isinstance(state, dict) and isinstance(state.get("structuredContent"), dict):
                state = state["structuredContent"]
            raw.append({"window_id": window["window_id"], "keys": sorted(state) if isinstance(state, dict) else
                        type(state).__name__, "head": str(state)[:1500]})
            before = len(found)
            visit({k: v for k, v in state.items() if k != "tree_markdown"} if isinstance(state, dict) else state,
                  window["window_id"])
            markdown = state.get("tree_markdown") if isinstance(state, dict) else None
            if isinstance(markdown, str):
                seen = {(str(e.get("role")), e.get("element_index")) for e in found[before:]}
                found += [n for n in markdown_nodes(markdown, window["window_id"], snapshot_of(state))
                          if "element_index" not in n or (n["role"], n["element_index"]) not in seen]
    if not found:
        AX_EMPTY_RAW[:] = raw
    return found


def label_of(element: dict) -> str:
    for key in ("label", "title", "value", "description", "name", "identifier"):
        if str(element.get(key) or "").strip():
            return str(element[key]).strip()
    return ""


def labels(element: dict) -> str:
    return " ".join(str(element.get(k) or "") for k in ("label", "title", "value", "description", "name",
                                                         "identifier")).lower()


ACCEPTED_ARGS = re.compile(r"accepted: ([\w, ]+)")


def refused(reply) -> str | None:
    """The driver's refusal text, whether it came as {"error": ...} or {"status": "refused", "refusal": {...}}."""
    if not isinstance(reply, dict):
        return None
    if reply.get("status") == "refused":
        return str((reply.get("refusal") or {}).get("message") or reply.get("refusal") or "refused")
    return str(reply["error"]) if reply.get("error") else None


class McpSession:
    """One `cua-driver mcp` stdio session. cua-driver keeps a get_window_state snapshot only inside the process that
    read it, so a `cua-driver call click` in a new process refused the token from the read just before it ("element_token
    is stale; call get_window_state again to refresh; pid ... has no current snapshot": cmuxs-Mac-mini-3, step
    7a5e152c, 11-29, after the re-read of #67801). The re-read and the click go through this one process, as
    scripts/ci/startup_paths.py CuaSession does."""

    def __init__(self, binary: str, timeout: float = 90.0):
        env = dict(os.environ, HOME=lkr.real_home())  # it proxies to the granted daemon under the real HOME
        env.pop("CFFIXED_USER_HOME", None)
        self.timeout, self.n = timeout, 0
        self.p = subprocess.Popen([binary, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True, bufsize=1, env=env)
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                "clientInfo": {"name": "tab-readback", "version": "1"}})
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        self.p.stdin.flush()

    def rpc(self, method: str, params: dict) -> dict:
        self.n += 1
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params}) + "\n")
        self.p.stdin.flush()
        end = time.monotonic() + self.timeout
        while time.monotonic() < end:
            ready, _, _ = (_readable([self.p.stdout], max(0.0, end - time.monotonic())), [], [])
            if not ready:
                break
            line = self.p.stdout.readline()
            if not line:
                raise RuntimeError(f"cua-driver mcp {method}: exited")
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            if msg.get("id") == self.n:
                if "error" in msg:
                    raise RuntimeError(f"cua-driver mcp {method}: {json.dumps(msg['error'])[:300]}")
                return msg.get("result") or {}
        raise RuntimeError(f"cua-driver mcp {method}: no answer in {self.timeout:.0f} s")

    def call(self, tool: str, args: dict) -> dict:
        res = self.rpc("tools/call", {"name": tool, "arguments": args})
        text = "\n".join(c.get("text", "") for c in res.get("content") or []
                         if isinstance(c, dict) and c.get("type") == "text")
        if res.get("isError"):
            return {"error": text[:400] or "refused"}
        out = dict(res["structuredContent"]) if isinstance(res.get("structuredContent"), dict) else {}
        if not out and text:
            try:
                parsed = json.loads(text)
                if isinstance(parsed, dict):
                    return parsed
            except ValueError:
                pass
        if text and "tree_markdown" not in out:
            out["markdown"] = text
        return out

    def close(self) -> None:
        try:
            self.p.stdin.close()
            self.p.wait(timeout=5)
        except (OSError, subprocess.SubprocessError):
            self.p.kill()


SESSION: list = []  # [McpSession] once started, [None] when it cannot start (then a process per call)
SESSION_NOTES: list = []


def drive(tool: str, args: dict, timeout: float = 60) -> dict:
    """A driver call that must share a snapshot with the one before it: through the run's `cua-driver mcp` session,
    or `cua-driver call` (lkr.cua) when no session starts."""
    if not SESSION:
        binary = lkr.cua_binary()
        try:
            SESSION.append(McpSession(binary) if binary else None)
            if SESSION[0]:
                atexit.register(SESSION[0].close)
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            SESSION[:] = [None]
            SESSION_NOTES.append(f"no mcp session: {str(error)[-200:]}")
    if SESSION[0] is not None:
        try:
            return SESSION[0].call(tool, args)
        except (OSError, RuntimeError, ValueError) as error:
            SESSION[0].close()
            SESSION[:] = [None]
            SESSION_NOTES.append(f"mcp session ended: {str(error)[-200:]}")
    return lkr.cua(tool, args, timeout=timeout)


def fresh_row(pid: int, element: dict) -> dict:
    """ELEMENT as the window's newest snapshot names it. A snapshot token lasts only until the next walk of that
    pid: ax_elements walks every window, so a row read from one window held a token the driver had already
    dropped (cmux-austin-mini-1, step 7772838f, 11-29: "call get_window_state again to refresh; pid ... has no
    current snapshot", so Mango was never right-clicked). The window is read again just before the click and the
    row matched by role and label in that same answer."""
    state = drive("get_window_state", {"pid": pid, "window_id": element["_window"], "include_screenshot": False,
                                         "include_accessibility_tree": True, "timeout_ms": WALK_TIMEOUT_MS,
                                         "max_depth": 80, "max_elements": 8000}, timeout=60)
    if isinstance(state, dict) and isinstance(state.get("structuredContent"), dict):
        state = dict(state["structuredContent"], **{k: v for k, v in state.items() if k != "structuredContent"})
    markdown = (state.get("tree_markdown") or state.get("markdown")) if isinstance(state, dict) else None
    if not isinstance(markdown, str):
        return element
    rows = markdown_nodes(markdown, element["_window"], snapshot_of(state))
    same = [r for r in rows if "element_index" in r and r["role"] == element.get("role")
            and r["label"] == element.get("label")]
    if not same:
        return element
    best = min(same, key=lambda r: abs(r["element_index"] - int(element.get("element_index") or 0)))
    return dict(element, **{k: best[k] for k in ("element_index", "element_token") if k in best})


SNAPSHOT_ID = re.compile(r'snapshot[_ ]id\W{0,3}([\w.-]+)')


def snapshot_of(state) -> str | None:
    """A get_window_state answer's snapshot id: a snapshot_id key at any depth, or "snapshot_id: X" in its text
    (the same read scripts/ci/startup_paths.py makes)."""
    stack = [state]
    while stack:
        node = stack.pop()
        if isinstance(node, dict):
            if node.get("snapshot_id"):
                return str(node["snapshot_id"])
            stack += list(node.values())
        elif isinstance(node, list):
            stack += node
    stack = [state]
    while stack:
        node = stack.pop()
        if isinstance(node, dict):
            stack += list(node.values())
        elif isinstance(node, list):
            stack += node
        elif isinstance(node, str) and "snapshot" in node:
            m = SNAPSHOT_ID.search(node)
            if m:
                return m.group(1)
    return None


def press(pid: int, element: dict, button: str = "left") -> dict:
    """Click ELEMENT by its token, then its index, then the index as a token; a refusal names the arguments the
    driver accepts, so a key it does not take is skipped. Falls back to the frame's middle (desktop scope)."""
    if element.get("_markdown") and element.get("_window") is not None:
        element = fresh_row(pid, element)
    candidates = []
    if "element_token" in element:
        candidates.append({"element_token": element["element_token"]})
    if "element_index" in element:
        candidates += [{"element_index": element["element_index"]}, {"element_token": str(element["element_index"])}]
    accepted, tried = None, []
    for token in candidates:
        if accepted is not None and not set(token) <= accepted:
            continue
        args = {"pid": pid, "window_id": element["_window"], **token}
        if button != "left":
            args["button"] = button
        reply = drive("click", args)
        why = refused(reply)
        if why and "AXShowMenu" in why and button != "left":
            # cmuxs-Mac-mini-3, step 65f3b1e6, 11-29: the sidebar's AXRow refuses AXShowMenu (-25206, action
            # unsupported), so the menu never opened. A foreground click posts a real right-click on the row instead.
            reply = drive("click", dict(args, delivery_mode="foreground"))
            why = refused(reply)
        if not why:
            return reply
        tried.append(f"{next(iter(token))}: {why[:200]}")
        listed = ACCEPTED_ARGS.search(why)
        if listed:
            accepted = {k.strip() for k in listed.group(1).split(",") if k.strip()}
    f = frame_of(element)
    if not f:
        if candidates:
            return {"error": "refused: " + " | ".join(tried)[:700], "role": element.get("role"),
                    "session": SESSION_NOTES[-2:] or ("mcp" if SESSION and SESSION[0] else "call")}
        return {"error": "not clickable: no index, token or frame", "role": element.get("role")}
    return lkr.cua("click", {"x": f["x"] + f["w"] / 2, "y": f["y"] + f["h"] / 2, "scope": "desktop",
                             **({"button": button} if button != "left" else {})})


def frame_of(element: dict) -> dict | None:
    f = element.get("frame") or element.get("bounds")
    if isinstance(f, dict) and {"x", "y"} <= f.keys():
        w = f.get("w", f.get("width"))
        h = f.get("h", f.get("height"))
        if w is not None and h is not None:
            return {"x": f["x"], "y": f["y"], "w": w, "h": h}
    return None


def hover(element: dict, scale: float) -> list:
    """Rest the pointer on ELEMENT's center (desktop scope), in points and, when that shows nothing, in pixels."""
    f = frame_of(element)
    if not f:
        return [{"error": "no frame", "element": {k: element.get(k) for k in ("role", "label", "title")}}]
    x, y = f["x"] + f["w"] * 0.4, f["y"] + f["h"] / 2
    return [lkr.cua("move_cursor", {"x": round(x * s), "y": round(y * s), "scope": "desktop"}) for s in (scale,)]


def is_unpin_control(element: dict) -> bool:
    """A row's Unpin control, not the Edit menu's "Undo Unpin Workspace" (or Redo) item, which
    appears right after a successful unpin and only names the action that can be undone."""
    if str(element.get("role") or "") in ("AXMenuItem", "AXMenuBarItem"):
        return False
    if label_of(element).lower().startswith(("undo ", "redo ")):
        return False
    return "unpin" in labels(element)


def unpin_controls(pid: int) -> list:
    return [e for e in ax_elements(pid) if is_unpin_control(e)]


def mango_row(pid: int) -> dict | None:
    """The Mango sidebar row: the largest framed element naming Mango, else (a markdown-only tree) the first
    clickable row naming it that is not the window or plain text."""
    named = [e for e in ax_elements(pid) if "mango" in labels(e)]
    framed = [e for e in named if frame_of(e)]
    if framed:
        return max(framed, key=lambda e: frame_of(e)["w"] * frame_of(e)["h"])
    return next((e for e in named if ("element_index" in e or "element_token" in e)
                 and e.get("role") not in ("AXWindow", "AXStaticText")), None)


# ---------------------------------------------------------------- parts


def tabs_part(sock: str, pid: int, out: Path, count: int) -> dict:
    folder = out / "tabs"
    steps: list = []
    first = lkr.rpc(sock, "action.run", {"action": "newTab", "focus": True}, timeout=30)  # its own workspace
    steps.append({"step": "new workspace", "reply": first})
    time.sleep(2)
    steps.append({"step": "start", "shots": lkr.shoot(pid, folder, "00-start")})
    mark("tabs: one at a time")
    opened = 0
    for n in range(1, count + 1):
        reply = lkr.rpc(sock, "action.run", {"action": "newTab.default", "focus": True}, timeout=30)
        opened += 0 if reply.get("error") else 1
        time.sleep(0.8)
        if n in (4, 12, count):
            time.sleep(1.2)  # at rest
            steps.append({"step": f"{n} tabs", "reply": reply, "shots": lkr.shoot(pid, folder, f"{n:02d}-tabs")})
    mark("tabs: burst of 4")
    for _ in range(4):
        reply = lkr.rpc(sock, "action.run", {"action": "newTab.default", "focus": True}, timeout=30)
        opened += 0 if reply.get("error") else 1
    time.sleep(0.25)
    steps.append({"step": "burst, mid-motion", "shots": lkr.shoot(pid, folder, "burst-1-mid")})
    time.sleep(2)
    steps.append({"step": "burst, at rest", "shots": lkr.shoot(pid, folder, "burst-2-rest")})
    mark("tabs: done")
    titles = [label_of(e) for e in ax_elements(pid) if "tab" in str(e.get("role", "")).lower()
              or "tab" in str(e.get("subrole", "")).lower()]
    shots_ok = all(s.get("shots", {}).get("window") or s.get("shots", {}).get("desktop")
                   for s in steps if "shots" in s)
    return {"part": "tabs", "pr": 52099, "asked": count + 4, "opened": opened, "tab_titles_ax": titles[:80],
            "ok": opened >= count and shots_ok, "steps": steps}


def pin_part(sock: str, daemon: str, pid: int, out: Path, scale: float) -> dict:
    folder = out / "pin"
    steps: list = []
    names = {}
    for name in ("Kiwi", "Mango", "Plum"):
        created = ok(daemon, "workspace.create", {"name": name, "initial_content": "empty"}, mutate=True)
        names[name] = (created.get("value") or created).get("workspace_id")
    group = ok(daemon, "workspace_group.create", {"name": "Leads"}, mutate=True)
    group_id = (group.get("value") or group).get("id")
    for name in ("Kiwi", "Mango", "Plum"):
        ok(daemon, "workspace.place", {"workspace": names[name], "group": group_id}, mutate=True)
    time.sleep(1.5)
    doc = ok(daemon, "sidebar.get")
    mango = doc_item(doc, names["Mango"])
    if not mango:
        return {"part": "pin", "ok": False, "error": "no sidebar item for Mango", "names": names}
    # The pin an older daemon made inside the group: the member flagged pinned, first among its members.
    item = dict(mango)
    item["extra"] = dict(item.get("extra") or {}, pinned=True)
    to = {"section": item["section"], "index": 0, **({"parent": item["parent"]} if item.get("parent") else {})}
    seeded = v2(daemon, "sidebar.apply", {"ops": [{"op": "item.put", "item": item},
                                                  {"op": "move", "items": [item["id"]], "to": to}]}, mutate=True)
    steps.append({"step": "seed legacy in-group pin", "ok": seeded.get("ok"), "error": seeded.get("error")})
    time.sleep(2)
    doc = ok(daemon, "sidebar.get")
    before = placement(doc_item(doc, names["Mango"]))
    before_members = members(doc, before and before["parent"])
    steps.append({"step": "before", "placement": before, "group_members": before_members,
                  "shots": lkr.shoot(pid, folder, "00-before")})
    mark("pin: before unpin")
    # cmuxs-Mac-mini, step 9fe04598, 11-29: the window stayed on Home with only Chief in its sidebar, so no AX row
    # named Mango existed. Focus Mango's workspace first, then read the tree until its row shows (10 s).
    # The app has no action "workspace.select" ("Unknown action": cmuxs-Mac-mini, step 78e44764, 11-29): focus it
    # through the daemon, the same socket that placed it.
    focused = v2(daemon, "workspace.focus", {"workspace": names["Mango"]}, mutate=True)
    steps.append({"step": "select Mango", "reply": focused})
    row = None
    for _ in range(10):
        row = mango_row(pid)
        if row:
            break
        time.sleep(1)
    via, reply = None, None
    if row and not frame_of(row):
        # A markdown-only tree has no frames, so the pointer cannot rest on the row: its menu's Unpin Workspace,
        # right-clicked by index, is the path (the hover Unpin is then not read back).
        steps.append({"step": "hover Mango", "skipped": "row has no frame (markdown tree)",
                      "row": {k: row.get(k) for k in ("role", "label", "element_index")}})
        menu = press(pid, row, button="right")
        time.sleep(1.0)
        item_ = next((e for e in ax_elements(pid) if "unpin workspace" in labels(e)
                      and ("element_index" in e or "element_token" in e or frame_of(e))), None)
        steps.append({"step": "right-click Mango", "reply": menu, "shots": lkr.shoot(pid, folder, "01b-menu"),
                      "menu_unpin": bool(item_)})
        if item_:
            via, reply = "menu Unpin Workspace", press(pid, item_)
        else:
            lkr.cua("press_key", {"pid": pid, "key": "escape"})
    elif row:
        steps.append({"step": "hover Mango", "row": {k: row.get(k) for k in ("role", "label", "title", "frame")},
                      "move": hover(row, 1.0)})
        time.sleep(1.0)
        controls = unpin_controls(pid)
        if not controls:  # a frame in pixels: try the scaled point
            steps.append({"step": "hover Mango (scaled)", "move": hover(row, scale)})
            time.sleep(1.0)
            controls = unpin_controls(pid)
        steps[-1]["shots"] = lkr.shoot(pid, folder, "01-hovered")
        steps[-1]["unpin_controls"] = [label_of(c) for c in controls]
        if controls:
            via, reply = "hover Unpin", press(pid, controls[0])
        else:
            menu = press(pid, row, button="right")
            time.sleep(1.0)
            item_ = next((e for e in ax_elements(pid) if "unpin workspace" in labels(e)), None)
            steps.append({"step": "right-click Mango", "reply": menu, "shots": lkr.shoot(pid, folder, "01b-menu"),
                          "menu_unpin": bool(item_)})
            if item_:
                via, reply = "menu Unpin Workspace", press(pid, item_)
            else:
                lkr.cua("press_key", {"pid": pid, "key": "escape"})
    else:
        sample = [{k: e.get(k) for k in ("role", "label", "title", "frame")} for e in ax_elements(pid)[:60]]
        steps.append({"step": "find Mango row", "error": "no AX element named Mango with a frame or index",
                      "sample": sample, "raw_if_empty": [] if sample else list(AX_EMPTY_RAW)})
        if not sample:
            # Nothing to judge the app by: the driver read no tree, so this is the rig, not a red.
            steps[-1]["rig"] = True
    steps.append({"step": "unpin", "via": via, "reply": reply})
    mark(f"pin: unpinned via {via}")
    time.sleep(1.5)
    doc = ok(daemon, "sidebar.get")
    after = placement(doc_item(doc, names["Mango"]))
    after_members = members(doc, after and after["parent"])
    steps.append({"step": "after", "placement": after, "group_members": after_members,
                  "shots": lkr.shoot(pid, folder, "02-after")})
    still_unpin = []
    if row and frame_of(row):
        row2 = mango_row(pid)
        row2 = row2 if row2 and frame_of(row2) else row
        hover(row2, 1.0)
        time.sleep(1.0)
        still_unpin = [label_of(c) for c in unpin_controls(pid)]
        steps.append({"step": "hover after", "unpin_controls": still_unpin,
                      "shots": lkr.shoot(pid, folder, "03-hover-after")})
    in_place = bool(before and after and after["section"] == before["section"]
                    and after["parent"] == before["parent"] and before["parent"])
    unflagged = bool(before and before["pinned_flag"] and after and not after["pinned_flag"])
    return {"part": "pin", "pr": 52050, "names": names, "group": group_id, "via": via, "in_place": in_place,
            "unflagged": unflagged, "unpin_gone": via is not None and not still_unpin,
            "ok": bool(via) and in_place and unflagged and not still_unpin, "steps": steps}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True)
    parser.add_argument("--pid-file", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--control-socket")
    parser.add_argument("--dmg", default="")
    parser.add_argument("--tabs", type=int, default=24)
    args = parser.parse_args()
    app, out = Path(args.app), Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    with open(app / "Contents/Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    pid = int(Path(args.pid_file).read_text().strip())
    receipt: dict = {"host": os.uname().nodename, "dmg": args.dmg, "app_version": info.get("CFBundleVersion"),
                     "app_short_version": info.get("CFBundleShortVersionString"),
                     "app_commit": info.get("CMUXCommit"), "parts": []}
    sock = lkr.wait_for(lambda: lkr.control_socket(pid, args.control_socket), 120, step=0.5)
    if not sock:
        receipt["error"] = "the copy's control socket never answered"
    else:
        # A loaded Mac can take longer than a few seconds to give the copy's first window a tree, so read
        # until one comes back (45 s) instead of once at 4 s; an empty tree after that is the rig, and the
        # receipt keeps the driver's raw replies so the red says whether it erred or saw no window.
        if not lkr.wait_for(lambda: ax_elements(pid), 45, step=3):
            # An empty tree is the rig (cua-driver grant, memory pressure), not the app: say so, exit 3.
            receipt["error"] = "rig: cua-driver read no accessibility elements from the copy's windows"
            receipt["raw_if_empty"] = list(AX_EMPTY_RAW)
            lkr.say("TRB FAIL rig: " + receipt["error"])
            (out / "result.json").write_text(json.dumps(receipt, indent=2))
            return 3
        scale = float(lkr.cua("get_screen_size", {}).get("scale_factor") or 2.0)
        receipt["scale"] = scale
        cli = (app / hot.BIN / "cmux").resolve()
        daemon = lkr.wait_for(lambda: hot.find_socket(app, cli), 120, step=1)
        receipt["daemon_socket"] = daemon
        try:
            if not daemon:
                raise RuntimeError("the copy's daemon socket was not found")
            receipt["parts"].append(pin_part(sock, daemon, pid, out, scale))
        except Exception as error:
            receipt["parts"].append({"part": "pin", "ok": False, "error": f"{type(error).__name__}: {error}"})
        # Tabs after pin: once 28 tabs are open the driver's tree read came back empty (11-28), and the
        # pin step needs that tree to hover the Mango row.
        try:
            receipt["parts"].append(tabs_part(sock, pid, out, args.tabs))
        except Exception as error:
            receipt["parts"].append({"part": "tabs", "ok": False, "error": f"{type(error).__name__}: {error}"})
    receipt["ok"] = len(receipt["parts"]) == 2 and all(p.get("ok") for p in receipt["parts"])
    rig = [p["part"] for p in receipt["parts"] if any(st.get("rig") for st in p.get("steps") or [])]
    reds = [p["part"] for p in receipt["parts"] if not p.get("ok") and p["part"] not in rig]
    (out / "result.json").write_text(json.dumps(receipt, indent=2))
    lkr.say("TAB_READBACK " + json.dumps(receipt)[:8000])
    if receipt["ok"]:
        return 0
    if rig and not reds:
        lkr.say("TRB FAIL rig: cua-driver read no accessibility tree mid-run in " + ", ".join(rig))
        return 3
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
