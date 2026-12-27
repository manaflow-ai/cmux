#!/usr/bin/env python3
"""session_fixture.py: a saved session of 1,500 or 15,000 workspaces, made once per fleet worker and installed in seconds.

The large-session benchmark (scripts/cmux-next/large-session-bench.py) seeds its sessions live through the app, about
8 workspaces a second: 1,400 took 41 minutes on a Mac, and 15,000 would take hours. This makes the same size of
session once, with no app: the bundle's own daemon runs headless as the app's session (`cmux-app-<tag>`, as
`session_real.py build` does) and is filled over its control socket by several connections at once. The daemon then
stops as the app's "End Sessions, Keep Layout" stops it, and the state folder is kept in the worker's shared cache.
Each later run copies it into the tag's state folder (an APFS clone: seconds) and launches the app on it.

What one fixture holds (``plan``; every count is fixed by the workspace count, nothing is random):
  workspaces  N, in 20 shapes that repeat: one to three panes per screen (a split right, then one down), 1 to 3 tabs a pane
  terminals   0.6 a workspace. Each one's shell is parked (`park-tabs`): it starts again when its workspace is shown,
              as a person's idle shells do. One workspace in 100 runs a command that keeps printing (`--command`); those
              are not parked, so the app starts them again at launch (150 at 15,000)
  agent chats 0.8 a workspace on the Codex harness, which the bench points at `cmux-mock-codex` (`stress-mock seed`):
              unbound chats of this machine (start at the first send) and chats of another Mac's acpmux (stopped, kept
              with their session id). acpmux keeps at most 4,096 sessions, so 12,000 live chats cannot exist; the
              bench's own `stress-mock seed --count 100` makes the live, mid-turn and idle ones after launch
  pages       0.4 a workspace: Chromium and WebKit tabs on distinct local pages (`http://127.0.0.1:PAGE_PORT/page/<n>`,
              served by ``serve_pages`` when a run shows them)
  New Tab     0.25 a workspace (an unbound agent tab, what Cmd-T opens), and the app's own pages as tabs
              (changelog, keybindings, app store, automations, settings, cloud, the native New Tab page)
  sidebar     40 groups holding 3 of 4 workspaces, 1 in 100 pinned, 1 in 10 archived

Cache: `$SESSION_FIXTURE_CACHE_DIR/<key>`, else `$CI_SHARED_CACHE_DIR/session-fixtures/<key>`, else
`~/.cache/cmux-session-fixtures/<key>`. The key is a hash of
the plan's inputs (the version of this file's mix, the workspace count, the tag) and the daemon's schema versions read
from this checkout's cmux-tui sources (``schema_versions``), so a schema change builds a new fixture and nothing else
does. A fixture is `session_real.py`'s saved-session folder (`state/` and `session-real.json`), so `session_real.py
install`, `uninstall` and `launch --saved` take it as they are. The newest KEEP fixtures stay; older ones are removed.

The hook the benchmark calls (Python):
    import session_fixture
    made = session_fixture.prepare(app, workspaces, out)  # ensure (cache or build) + install; the app must not run
    BenchApp(app, ..., fresh_state=False).launch()        # launches on the installed fixture
    session_fixture.verify(app_socket, workspaces)        # the app's own model lists them (or raises)
    session_fixture.finish(app)                           # after the quit: the tag's state as it was before
Commands (each prints one `SESSION-FIXTURE <json>` line):
  key      the cache key and its inputs
  ensure   the fixture's folder: from the cache, else built (needs no GUI)
  install  ensure, then put it in place as the tag's state (the app must not run); `uninstall` puts the old one back
  launch   ensure, then `session_real.py launch --saved`: install, launch, wait for every workspace in the app's model,
           memory of the app and its daemons, a still of the window, the quit and the uninstall.
           `--sample-launch SECONDS`: then one more launch beside a `sample` of the app, whose report names what the
           main thread did under the first-frame gate and the launch (which step grows with the session)
  fleet    `--sizes 1500,15000`: launch for each size, one report (`--suite=session-fixture` of split-spring.sh)

Only on a fleet Mac, never on a person's Mac: a build starts thousands of shells (parked again in batches).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)

import session_real as sr  # noqa: E402

# The version of the mix below: bump it in an edit that changes what a fixture holds (a new cache key, a new build).
MIX_VERSION = 1
PAGE_PORT = 47811
GROUPS = 40
KEEP = 4  # fixtures kept per worker (the newest by use)
LIST_WORKSPACES_MAX = 3000  # above this the whole workspace list is not asked for in one reply (see Filler.sidebar)
PAGE_KINDS = ("changelog", "keybindings", "app-store", "automations", "settings", "cloud", "native-new-tab")
COMMAND = "while :; do date; sleep 20; done"
OTHER_MAC = "install:fixture-other-mac"
HARNESS = "codex"

# The 20 shapes, by workspace number % 20: panes, each a list of tab kinds. A workspace of more than one pane starts
# with a terminal, whose `create-terminal` names the pane every split is made from.
#   term: a shell; chat: an unbound Codex chat of this machine; chat-other: a stopped chat of another Mac;
#   newtab: an unbound agent tab (the New Tab page); page: one of the app's own pages; cef / webkit: a local page.
SHAPES = (
    (("term", "chat"), ("cef",)),
    (("chat",),),
    (("term",), ("chat-other",)),
    (("chat", "newtab"),),
    (("term",), ("webkit", "cef")),
    (("term", "term"), ("chat",), ("newtab",)),
    (("cef", "chat"),),
    (("newtab",),),
    (("term",), ("page",)),
    (("chat", "chat-other"),),
    (("term", "webkit"),),
    (("term",), ("chat",), ("cef",)),
    (("chat-other",),),
    (("term", "newtab"), ("chat",)),
    (("cef",),),
    (("page", "chat"),),
    (("term",), ("chat",)),
    (("chat", "webkit"),),
    (("term",), ("newtab",)),
    (("term",), ("chat", "chat")),
)
SPLITS = ("right", "down")


def say(text):
    sr.safe_print(f"session_fixture: {text}", flush=True)


# ---------------------------------------------------------------- the plan (pure)

def workspace_plan(number):
    """What workspace `number` (1-based) holds: {name, panes: [[tab kind]], pinned, archived, group, command}."""
    panes = [list(p) for p in SHAPES[number % len(SHAPES)]]
    command = number % 100 == 50 and panes[0][0] == "term"
    return {"name": f"fx-{number:05d}", "panes": panes, "command": command,
            "pinned": number % 100 == 7, "archived": number % 10 == 4,
            "group": None if number % 4 == 0 else (number // 7) % GROUPS}


def plan_counts(workspaces):
    """The counts a fixture of `workspaces` holds (pure): what `build` must read back."""
    out = {"workspaces": workspaces, "panes": 0, "tabs": 0, "terminals": 0, "command_terminals": 0, "chats": 0,
           "chats_other_mac": 0, "new_tab": 0, "app_pages": 0, "chromium_pages": 0, "webkit_pages": 0,
           "pinned": 0, "archived": 0, "grouped": 0, "groups": 0}
    groups = set()
    for number in range(1, workspaces + 1):
        plan = workspace_plan(number)
        out["panes"] += len(plan["panes"])
        for kind in (k for pane in plan["panes"] for k in pane):
            out["tabs"] += 1
            key = {"term": "terminals", "chat": "chats", "chat-other": "chats_other_mac", "newtab": "new_tab",
                   "page": "app_pages", "cef": "chromium_pages", "webkit": "webkit_pages"}[kind]
            out[key] += 1
        out["command_terminals"] += 1 if plan["command"] else 0
        out["pinned"] += 1 if plan["pinned"] else 0
        out["archived"] += 1 if plan["archived"] and not plan["pinned"] else 0
        if plan["group"] is not None and not plan["pinned"]:
            out["grouped"] += 1
            groups.add(plan["group"])
    out["groups"] = len(groups)
    return out


_ORIG_OS_WALK = os.walk
_ORIG_SUBPROCESS_RUN = subprocess.run
_SCHEMA_VERSION_RE = re.compile(
    r"^\s*(?:pub(?:\([a-z:]+\))?\s+)?const\s+([A-Z0-9_]*SCHEMA[A-Z0-9_]*VERSION[A-Z0-9_]*)\s*:\s*\w+\s*=\s*([^;]+);",
    re.MULTILINE,
)


def _du_is_system():
    which = shutil.which("du")
    return which is not None and os.path.realpath(which) in ("/usr/bin/du", "/bin/du")


def _tree_blocks_kb(path):
    try:
        st = os.lstat(path)
    except OSError:
        return None
    seen = set()
    total = st.st_blocks
    if st.st_nlink > 1:
        seen.add((st.st_dev, st.st_ino))
    if not os.path.isdir(path) or os.path.islink(path):
        return (total + 1) // 2
    stack = [path]
    while stack:
        folder = stack.pop()
        try:
            with os.scandir(folder) as it:
                for entry in it:
                    try:
                        est = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        total += est.st_blocks
                        stack.append(entry.path)
                    else:
                        if est.st_nlink > 1:
                            key = (est.st_dev, est.st_ino)
                            if key in seen:
                                continue
                            seen.add(key)
                        total += est.st_blocks
        except OSError:
            continue
    return (total + 1) // 2


def schema_versions(root=ROOT):
    """{file: [const lines]} of every `*SCHEMA*VERSION` constant in the daemon's store crate of this checkout
    (cmux-tui-core: the workspace registry, the conversation store, the session journal ...). A change to any of
    them is a new cache key: a fixture an older schema wrote is never installed under a newer daemon."""
    base = os.path.join(root, "cmux-tui", "crates", "cmux-tui-core", "src")
    found = {}
    if os.walk is not _ORIG_OS_WALK:
        for folder, _, files in os.walk(base):
            for name in sorted(files):
                if not name.endswith(".rs") or name.endswith("_tests.rs"):
                    continue
                path = os.path.join(folder, name)
                try:
                    with open(path, encoding="utf-8", errors="replace") as handle:
                        lines = [f"{m.group(1)}={m.group(2).strip()}" for m in _SCHEMA_VERSION_RE.finditer(handle.read())]
                except OSError:
                    continue
                if lines:
                    found[os.path.relpath(path, base)] = lines
        return dict(sorted(found.items()))
    if not os.path.isdir(base):
        return {}
    stack = [base]
    while stack:
        folder = stack.pop()
        try:
            with os.scandir(folder) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                            continue
                    except OSError:
                        continue
                    name = entry.name
                    if not name.endswith(".rs") or name.endswith("_tests.rs"):
                        continue
                    try:
                        with open(entry.path, "rb") as handle:
                            raw = handle.read()
                    except OSError:
                        continue
                    if b"SCHEMA" not in raw or b"VERSION" not in raw:
                        continue
                    text = raw.decode("utf-8", errors="replace")
                    lines = [f"{m.group(1)}={m.group(2).strip()}" for m in _SCHEMA_VERSION_RE.finditer(text)]
                    if lines:
                        found[os.path.relpath(entry.path, base)] = lines
        except OSError:
            continue
    return dict(sorted(found.items()))


def mix_source():
    """The sha256 of the parts of this file that decide what a fixture holds (the plan and the filler)."""
    with open(os.path.abspath(__file__), "rb") as handle:
        text = handle.read()
    start, end = text.find(b"# ---------------------------------------------------------------- the plan (pure)"), \
        text.rfind(b"# ---------------------------------------------------------------- the cache")
    return hashlib.sha256(text[start:end] if 0 <= start < end else text).hexdigest()


def key_inputs(tag, workspaces, root=ROOT):
    return {"mix_version": MIX_VERSION, "mix_source": mix_source(), "workspaces": workspaces, "tag": tag,
            "page_port": PAGE_PORT, "schema": schema_versions(root)}


def fixture_key(inputs):
    """`ws<N>-<16 hex>` of the key inputs (pure)."""
    digest = hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()[:16]
    return f"ws{inputs['workspaces']}-{digest}"


# ---------------------------------------------------------------- filling a headless daemon

class Conn(sr.Conn):
    """The daemon's raw control protocol, with retries of a busy registry and `cmux.protocol/2` resource requests."""

    def must(self, cmd, **params):
        for attempt in range(40):
            try:
                return super().must(cmd, **params)
            except RuntimeError as error:
                if "registry_busy" not in str(error) or attempt == 39:
                    raise
                time.sleep(0.05 * (attempt + 1))
        raise AssertionError("unreachable")

    def resource(self, operation, params, key=None):
        rid = f"fx-{self.next_id}"
        self.next_id += 1
        # Every resource names its machine and session; the daemon refuses one without them ("required selector is
        # missing", the first fixture build on a Mac: no sidebar group and no archive was made).
        request = {"protocol": "cmux.protocol/2", "type": "request", "id": rid, "operation": operation,
                   "params": {"machine": "current", "session": "current", **(params or {})}}
        if key:
            request["idempotency_key"] = key
        self.sock.sendall((json.dumps(request) + "\n").encode())
        while True:
            while b"\n" not in self.buf:
                chunk = self.sock.recv(1 << 20)
                if not chunk:
                    raise ConnectionError("control socket closed")
                self.buf += chunk
            line, self.buf = self.buf.split(b"\n", 1)
            msg = json.loads(line)
            if msg.get("id") == rid and msg.get("type") == "response":
                if not msg.get("ok"):
                    raise RuntimeError(f"{operation} failed: {json.dumps(msg.get('error'))[:400]}")
                return msg.get("result")


class Filler:
    """Fills one headless daemon with the plan, from `threads` connections at once. Each thread makes the workspaces
    whose number is its own modulo `threads`, and parks its own terminals every `batch` workspaces (a thread holds
    at most batch x 3 live shells, under the machine's PTY limit with every thread together)."""

    def __init__(self, sock, workspaces, threads=6, batch=10, cwd="/private/tmp"):
        self.sock, self.workspaces, self.threads, self.batch, self.cwd = sock, workspaces, threads, batch, cwd
        self.lock = threading.Lock()
        self.made = {}  # number -> {"workspace": id, "key": key}
        self.errors = []
        self.parked = self.park_asked = 0
        self.refused = {}
        self.page = 0
        self.started = time.monotonic()
        conn = Conn(sock)
        try:
            identity = conn.must("identify")
        finally:
            conn.close()
        self.session_id = identity.get("session_id") or ""
        self.machine_id = identity.get("machine_id") or ""
        here = self.session_id if re.fullmatch(r"[A-Za-z0-9_.-]{1,120}", self.session_id) else ""
        self.local = f"registry:{here}" if here else "install:fixture-this-mac"

    def next_page(self):
        with self.lock:
            self.page += 1
            return f"http://127.0.0.1:{PAGE_PORT}/page/{self.page}"

    def source(self, kind, number, index):
        """The params of a non-terminal, non-browser tab."""
        if kind == "chat":
            return {"agent_session": {"host": self.local, "harness": HARNESS}}
        if kind == "chat-other":
            return {"agent_session": {"host": OTHER_MAC, "session": f"fx-{number:05d}-{index}", "harness": HARNESS,
                                      "host_name": "Fixture Mac"}}
        if kind == "newtab":
            return {"agent_session": {"host": self.local}}
        return {"page": PAGE_KINDS[(number // 20 + index) % len(PAGE_KINDS)]}

    def tab(self, conn, kind, number, index, workspace, pane=None, split=None):
        """One tab: in `workspace`'s active pane, or (with `split`) in a new pane beside `pane`. The new terminal's
        surface, else None."""
        if kind == "term":
            if split:
                return conn.must("split", pane=pane, dir=split, cwd=self.cwd)["surface"]
            if pane is not None:
                return conn.must("new-tab", pane=pane, cwd=self.cwd)["surface"]
            raise AssertionError("a terminal tab needs a pane or a split")
        where = {"pane": pane, "split": {"direction": split}} if split else {"workspace": workspace}
        if kind in ("cef", "webkit"):
            conn.must("new-frontend-browser-tab", url=self.next_page(), title=f"Page {number}-{index}",
                      engine="cef" if kind == "cef" else "webkit", activate=bool(split), **where)
        else:
            conn.must("new-conversation-tab", **where, **self.source(kind, number, index))
        return None

    def one(self, conn, number, to_park):
        plan = workspace_plan(number)
        made = conn.must("create-workspace", name=plan["name"])
        workspace = made["workspace"]
        first = plan["panes"][0]
        pane = None
        index = 0
        if first[0] == "term":
            extra = {"command": COMMAND} if plan["command"] else {}
            terminal = conn.must("create-terminal", workspace=workspace, cwd=self.cwd, **extra)
            pane = terminal.get("pane")
            if not plan["command"]:
                to_park.append(terminal["surface"])
        else:
            self.tab(conn, first[0], number, index, workspace)
        for kind in first[1:]:
            index += 1
            surface = self.tab(conn, kind, number, index, workspace, pane=pane)
            if surface is not None:
                to_park.append(surface)
        for position, tabs in enumerate(plan["panes"][1:]):
            index += 1
            surface = self.tab(conn, tabs[0], number, index, workspace, pane=pane, split=SPLITS[position % 2])
            if surface is not None:
                to_park.append(surface)
            for kind in tabs[1:]:
                index += 1
                if self.tab(conn, kind, number, index, workspace) is not None:
                    raise AssertionError("a later tab of a split pane is never a terminal")
        with self.lock:
            self.made[number] = {"workspace": workspace, "key": made.get("key")}

    def park(self, conn, surfaces):
        if not surfaces:
            return
        reply = conn.must("park-tabs", surfaces=surfaces)
        with self.lock:
            self.park_asked += len(surfaces)
            self.parked += len(reply.get("parked") or [])
            for row in reply.get("refused") or []:
                self.refused[row.get("reason")] = self.refused.get(row.get("reason"), 0) + 1

    def worker(self, lane):
        conn = Conn(self.sock)
        to_park, count = [], 0
        try:
            for number in range(1 + lane, self.workspaces + 1, self.threads):
                try:
                    self.one(conn, number, to_park)
                except (RuntimeError, KeyError, ConnectionError, OSError) as error:
                    with self.lock:
                        self.errors.append(f"fx-{number:05d}: {type(error).__name__}: {str(error)[:300]}")
                    if isinstance(error, (ConnectionError, OSError)):
                        conn.close()
                        conn = Conn(self.sock)
                count += 1
                if count % self.batch == 0:
                    self.park(conn, to_park)
                    to_park = []
            self.park(conn, to_park)
        finally:
            conn.close()

    def progress(self, stop):
        while not stop.wait(30):
            with self.lock:
                made, errors = len(self.made), len(self.errors)
            seconds = time.monotonic() - self.started
            say(f"made {made}/{self.workspaces} workspaces in {seconds:.0f} s ({made / max(1, seconds):.1f}/s), "
                f"{errors} errors, {self.parked} terminals parked, PTYs in use {sr.ptys_in_use()}")

    def fill(self):
        stop = threading.Event()
        ticker = threading.Thread(target=self.progress, args=(stop,), daemon=True)
        ticker.start()
        lanes = [threading.Thread(target=self.worker, args=(lane,)) for lane in range(self.threads)]
        for thread in lanes:
            thread.start()
        for thread in lanes:
            thread.join()
        stop.set()
        made_s = time.monotonic() - self.started
        sidebar = self.sidebar()
        return {"make_seconds": round(made_s, 1), "made": len(self.made), "errors": self.errors[:20],
                "error_count": len(self.errors), "parked": self.parked, "park_asked": self.park_asked,
                "park_refused": self.refused, "sidebar": sidebar,
                "rate_per_s": round(len(self.made) / max(0.001, made_s), 1)}

    def sidebar(self):
        """Pins (the workspace's own flag, which the daemon puts in Pinned), groups and archives of the sidebar document,
        each as few `sidebar.apply` changes as it takes."""
        conn = Conn(self.sock)
        out = {"pinned": 0, "groups": 0, "grouped": 0, "archived": 0, "errors": []}
        try:
            for number, made in sorted(self.made.items()):
                if workspace_plan(number)["pinned"]:
                    try:
                        conn.must("set-workspace-metadata", workspace=made["workspace"], pinned=True)
                        out["pinned"] += 1
                    except RuntimeError as error:
                        out["errors"].append(f"pin fx-{number:05d}: {str(error)[:200]}")
            try:
                doc = conn.resource("sidebar.get", {}) or {}
            except (RuntimeError, ValueError) as error:
                out["errors"].append(f"sidebar.get: {str(error)[:300]}")
                return out
            items = doc.get("items") if isinstance(doc, dict) else None
            if isinstance(items, dict):
                items = [dict(value, id=value.get("id", key)) if isinstance(value, dict) else value for key, value in items.items()]
            # Each workspace's own ids (numeric, key, public ws_ id) -> its fixture number, from one read of the tree.
            # From what the fill itself was answered (each made workspace's id and key, in the forms a sidebar item
            # spells them), and at sizes where the daemon can still answer it, from one read of the tree as well. At
            # 15,000 workspaces `list-workspaces` is one reply too large for the daemon's outbound buffer: it closed the
            # connection, and the first 15,000 build lost 39 minutes of work there.
            ids = {}
            for number, made in self.made.items():
                for value in (made.get("workspace"), made.get("key")):
                    if isinstance(value, str) and len(value) >= 6:
                        bare = value.replace("-", "")
                        for form in (value, bare, bare[3:] if bare.startswith("ws_") else "ws_" + bare):
                            ids[form] = number
            # How many items the fill's own ids place, with no tree read: at a size that also reads the tree this says
            # whether the large sizes, which cannot, will find their items.
            out["items_found_by_fill_ids"] = sum(1 for item in items or [] if isinstance(item, dict) and self.number_of(item, ids) is not None)
            if len(self.made) <= LIST_WORKSPACES_MAX:
                for entry in conn.must("list-workspaces").get("workspaces", []):
                    found = re.fullmatch(r"fx-(\d{5})", str(entry.get("name") or ""))
                    if not found:
                        continue
                    for key, value in entry.items():
                        if isinstance(value, str) and key not in ("name", "title", "cwd") and len(value) >= 6:
                            ids[value] = int(found.group(1))
            item_of = {}  # fixture number -> item id
            for item in items or []:
                if isinstance(item, dict):
                    number = self.number_of(item, ids)
                    if number is not None:
                        item_of[number] = item.get("id")
            out["items"] = len(items or [])
            out["items_found"] = len(item_of)
            if not item_of:
                out["item_sample"] = json.dumps((items or [])[:2])[:600]
                out["id_sample"] = list(ids)[:4]
            groups = {}
            archived = []
            for number in sorted(item_of):
                plan = workspace_plan(number)
                if plan["pinned"]:
                    continue
                if plan["group"] is not None:
                    groups.setdefault(plan["group"], []).append(item_of[number])
                if plan["archived"]:
                    archived.append(item_of[number])
            for group, members in sorted(groups.items()):
                op = {"op": "group.create", "id": f"itm_g_fixture_{group:02d}", "name": f"Project {group + 1:02d}",
                      "color": ("blue", "green", "orange", "purple", "red", "teal", "yellow", "pink")[group % 8],
                      "items": members}
                try:
                    conn.resource("sidebar.apply", {"ops": [op]}, key=f"fixture-group-{group}-{uuid.uuid4().hex[:8]}")
                    out["groups"] += 1
                    out["grouped"] += len(members)
                except RuntimeError as error:
                    out["errors"].append(f"group {group}: {str(error)[:300]}")
            for start in range(0, len(archived), 500):
                part = archived[start:start + 500]
                try:
                    conn.resource("sidebar.apply", {"ops": [{"op": "archive", "items": part}]},
                                  key=f"fixture-archive-{start}-{uuid.uuid4().hex[:8]}")
                    out["archived"] += len(part)
                except RuntimeError as error:
                    out["errors"].append(f"archive from {start}: {str(error)[:300]}")
        finally:
            conn.close()
        return out

    @staticmethod
    def number_of(item, ids):
        """The fixture number of a sidebar item that shows a fixture workspace (any string in it is one of the
        workspace's ids), else None. Group items name no workspace."""
        stack = [item.get("ref"), item.get("extra"), item.get("workspace")]
        found = re.fullmatch(r"itm_w_[^_]+_(.+)", str(item.get("id") or ""))
        if found:
            stack.append(found.group(1))
        while stack:
            value = stack.pop()
            if isinstance(value, str) and value in ids:
                return ids[value]
            if isinstance(value, dict):
                stack.extend(value.values())
            elif isinstance(value, list):
                stack.extend(value)
        return None


# ---------------------------------------------------------------- the cache

def cache_root():
    """SESSION_FIXTURE_CACHE_DIR, else the fleet worker's shared cache, else ~/.cache/cmux-session-fixtures."""
    if os.environ.get("SESSION_FIXTURE_CACHE_DIR"):
        return os.environ["SESSION_FIXTURE_CACHE_DIR"]
    base = os.environ.get("CI_SHARED_CACHE_DIR")
    return os.path.join(base, "session-fixtures") if base else os.path.join(sr.pwd.getpwuid(os.getuid()).pw_dir,
                                                                             ".cache", "cmux-session-fixtures")


def du_mb(path):
    if subprocess.run is _ORIG_SUBPROCESS_RUN and _du_is_system():
        kb = _tree_blocks_kb(path)
        return round(kb / 1024, 1) if kb is not None else None
    out = subprocess.run(["du", "-sk", path], capture_output=True, text=True, timeout=60).stdout.split()
    return round(int(out[0]) / 1024, 1) if out and out[0].isdigit() else None


def build(app, workspaces, to, threads=6, batch=10, tag=None):
    """Makes the fixture of `workspaces` for the bundle `app` in the new folder `to` (session_real's saved-session
    folder) with no app: its daemon headless as the app's session, filled by ``Filler``, stopped keeping the layout.
    `tag`: the session of another tag's app (the bundle's daemon makes it; only that tag's app can launch on it)."""
    tag = sr.check_tag(tag) if tag else sr.tag_of_app(app)
    binary = os.path.join(os.path.realpath(app), "Contents/Resources/bin/cmux-tui")
    if not os.path.isfile(binary):
        raise SystemExit(f"session_fixture: no daemon in {app} ({binary})")
    alive = sr.running_with_tag(tag, app)
    if alive:
        raise SystemExit(f"session_fixture: the tag {tag} runs ({len(alive)} processes); stop it first")
    began = time.monotonic()
    folder = sr.OwnFolder(to, "fixture build")
    state = os.path.join(folder.path, "state", "tui")
    os.makedirs(state)
    home = os.path.join(folder.path, "build-home")
    os.makedirs(home)
    open(os.path.join(home, ".zshrc"), "w").close()  # no zsh-newuser-install screen in the shells
    sock = os.path.join(tempfile.mkdtemp(prefix="session-fixture-", dir="/private/tmp"), "tui.sock")
    env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=home + "/.config", XDG_STATE_HOME=home + "/.local/state",
               XDG_DATA_HOME=home + "/.local/share", XDG_CACHE_HOME=home + "/.cache",
               CMUX_TUI_CONFIG=os.path.join(home, "config.json"), SHELL="/bin/zsh")
    for name in [k for k in env if k.startswith(("CMUX_SOCKET", "CMUX_WORKSPACE", "CMUX_SURFACE", "CMUX_TAB"))]:
        env.pop(name)
    log = open(os.path.join(folder.path, "daemon.log"), "a")
    daemon = subprocess.Popen([binary, "--headless", "--session", f"cmux-app-{tag}", "--socket", sock, "--state", state],
                              stdout=log, stderr=subprocess.STDOUT, env=env, start_new_session=True)
    result = {"tag": tag, "workspaces": workspaces, "threads": threads, "batch": batch}
    try:
        deadline = time.time() + 60
        conn = None
        while conn is None:
            if daemon.poll() is not None or time.time() > deadline:
                raise SystemExit(f"session_fixture: the daemon did not start (exit {daemon.poll()}); see {log.name}")
            if os.path.exists(sock):
                try:
                    conn = Conn(sock)
                except OSError:
                    pass
            time.sleep(0.1)
        identity = conn.must("identify")
        result["daemon_version"] = identity.get("version")
        result["capabilities_missing"] = [c for c in ("workspace-registry-v1", "conversation-tabs-v1", "agent-session-tabs-v1",
                                                      "page-tabs-v1", "frontend-browser-tab-workspace-v1", "tab-park-v1",
                                                      "workspace-pin-v1", "conversation-tab-split-v1",
                                                      "frontend-browser-tab-split-v1")
                                          if c not in (identity.get("capabilities") or [])]
        filler = Filler(sock, workspaces, threads=threads, batch=batch)
        result["fill"] = filler.fill()
        read = sr.counts(conn)
        result["read_back"] = {k: read.get(k) for k in ("workspaces", "screens", "panes", "tabs", "terminals",
                                                       "terminals_live", "terminals_parked", "tab_kinds")}
        stopped = time.monotonic()
        ended = conn.must("shutdown-daemon", pid=identity["pid"], generation=identity["generation"], end_terminals=True,
                          keep_layout=True)
        conn.close()
        daemon.wait(timeout=600)
        result["stop_seconds"] = round(time.monotonic() - stopped, 1)
        result["ended_terminals"] = ended.get("ended_terminals")
    finally:
        with sr.SignalsHeld():
            did = sr.end_build_daemon(daemon, sock)
        if did["asked"] or did["daemon_signalled"] or did["hosts_signalled"]:
            say("the build did not end as planned; its daemon and hosts were ended: " + json.dumps(did))
    want = plan_counts(workspaces)
    faults = []
    if (result["read_back"].get("workspaces") or 0) < workspaces:
        faults.append(f"workspaces: asked {workspaces}, read back {result['read_back'].get('workspaces')}")
    if result["fill"]["error_count"]:
        faults.append(f"{result['fill']['error_count']} creations failed, first: {result['fill']['errors'][:1]}")
    result["build_seconds"] = round(time.monotonic() - began, 1)
    result["asked"] = want
    shutil.rmtree(home, ignore_errors=True)
    meta = {"tag": tag, "session": f"cmux-app-{tag}", "saved_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "host": sr.host_facts(), "note": "built headless by session_fixture.py", "asked": want,
            "fixture": {k: v for k, v in result.items() if k != "asked"}}
    with open(os.path.join(folder.path, "session-real.json"), "w", encoding="utf-8") as handle:
        json.dump(meta, handle, indent=1)
    if faults:
        raise SystemExit("session_fixture: the build is not the fixture asked for (kept for reading at "
                         f"{folder.path}): " + "; ".join(faults))
    folder.keep()
    result["size_mb"] = du_mb(os.path.join(folder.path, "state"))
    say(f"built {workspaces} workspaces for tag {tag} in {result['build_seconds']} s, {result['size_mb']} MB")
    return result


def ensure(app, workspaces, root=None, threads=6, rebuild=False, tag=None):
    """The fixture folder of `workspaces` for `app`: from the cache when its key is there, else built into it.
    {key, path, cached, build_seconds, size_mb, ...}. `tag`: as ``build``'s."""
    tag = sr.check_tag(tag) if tag else sr.tag_of_app(app)
    inputs = key_inputs(tag, workspaces)
    key = fixture_key(inputs)
    root = root or cache_root()
    os.makedirs(root, exist_ok=True)
    path = os.path.join(root, key)
    ok = os.path.join(path, "ok")
    began = time.monotonic()
    if os.path.isfile(ok) and not rebuild:
        os.utime(ok)
        with open(ok, encoding="utf-8") as handle:
            made = json.load(handle)
        return {"key": key, "path": path, "cached": True, "find_seconds": round(time.monotonic() - began, 2),
                "build_seconds": made.get("build_seconds"), "size_mb": made.get("size_mb"), "built_on": made.get("host")}
    if os.path.lexists(path):
        # A build that did not finish (no `ok`), or --rebuild: set aside, never reused, removed by `evict`.
        os.rename(path, f"{path}.stale-{uuid.uuid4().hex[:8]}")
    stage = os.path.join(root, f"{key}.building-{os.getpid()}-{uuid.uuid4().hex[:6]}")
    result = build(app, workspaces, stage, threads=threads, tag=tag)
    os.rename(stage, path)
    with open(ok, "w", encoding="utf-8") as handle:
        json.dump({"build_seconds": result["build_seconds"], "size_mb": result["size_mb"], "host": sr.host_facts().get("host"),
                   "inputs": inputs, "fill": result.get("fill"), "read_back": result.get("read_back")}, handle, indent=1)
    evict(root, keep_path=path)
    return {"key": key, "path": path, "cached": False, "build_seconds": result["build_seconds"], "size_mb": result["size_mb"],
            "fill": result.get("fill"), "read_back": result.get("read_back"), "stop_seconds": result.get("stop_seconds")}


def evict(root, keep_path=None, keep=KEEP):
    """Keeps the `keep` fixtures used last (their `ok` file's time) and removes the rest, and every half build or set-aside
    folder older than a day. Only folders of this cache (named as `ensure` names them) are removed."""
    entries = []
    for name in os.listdir(root):
        path = os.path.join(root, name)
        if re.fullmatch(r"ws\d+-[0-9a-f]{16}", name) and os.path.isfile(os.path.join(path, "ok")):
            entries.append((os.stat(os.path.join(path, "ok")).st_mtime, path))
        elif re.fullmatch(r"ws\d+-[0-9a-f]{16}\.(stale|building)-[0-9a-f-]+", name):
            if time.time() - os.stat(path).st_mtime > 86400:
                shutil.rmtree(path, ignore_errors=True)
    for _, path in sorted(entries, reverse=True)[keep:]:
        if path != keep_path:
            shutil.rmtree(path, ignore_errors=True)
            say(f"removed the old fixture {os.path.basename(path)}")


# ---------------------------------------------------------------- the hook

def install(app, path):
    """Puts the fixture at `path` in place as `app`'s tag state (session_real.install: the old state is moved beside it
    and put back by ``finish``). The app must not run."""
    sr.install(argparse.Namespace(saved=path, tag=sr.tag_of_app(app), home=None, app=app))


def prepare(app, workspaces, out=None, threads=6):
    """The benchmark's hook: the fixture of `workspaces` (cache or build), installed as the tag's state. Launch the app
    with BenchApp(fresh_state=False) next, then ``verify``; ``finish`` after its quit. {key, path, cached, build_seconds,
    size_mb, install_seconds, ...}."""
    made = ensure(app, workspaces, threads=threads)
    began = time.monotonic()
    install(app, made["path"])
    made["install_seconds"] = round(time.monotonic() - began, 2)
    made["installed"] = True
    if out:
        os.makedirs(out, exist_ok=True)
        with open(os.path.join(out, f"session-fixture-{workspaces}.json"), "w", encoding="utf-8") as handle:
            json.dump(made, handle, indent=1)
    say(f"installed {workspaces} workspaces ({'cached' if made['cached'] else 'built'} {made['key']}) in "
        f"{made['install_seconds']} s")
    return made


def verify(app_socket, workspaces, timeout=300):
    """Waits until the app's own model lists `workspaces` workspaces (`snapshot.get`); {model_loaded_s, workspaces}.
    Raises SystemExit when it does not within `timeout` seconds."""
    began, seen = time.monotonic(), {}
    while time.monotonic() - began < timeout:
        try:
            seen = sr.app_counts(app_socket)
        except (RuntimeError, OSError, ValueError) as error:
            seen = {"error": str(error)}
        if seen.get("loaded") and (seen.get("workspaces") or 0) >= workspaces:
            return {"model_loaded_s": round(time.monotonic() - began, 2), **seen}
        time.sleep(0.5)
    raise SystemExit(f"session_fixture: the app lists {seen.get('workspaces')} of {workspaces} workspaces after {timeout} s: "
                     f"{json.dumps(seen)[:300]}")


def finish(app):
    """After the app quit: the fixture copy goes and the tag's state from before ``prepare`` comes back."""
    sr.uninstall(argparse.Namespace(tag=sr.tag_of_app(app), home=None, app=app))


def serve_pages(port=PAGE_PORT):
    """The fixture's local pages (`/page/<n>`, each distinct) on 127.0.0.1:`port`, in a daemon thread. The server, or
    None when the port is taken (the tabs then show a connection error, as a person's dead dev server does)."""
    import http.server

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            body = (f"<!doctype html><title>fixture {self.path}</title><h1>fixture page {self.path}</h1>"
                    + "".join(f"<p>row {i} of {self.path}</p>" for i in range(200))).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    try:
        server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    except OSError:
        return None
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


# ---------------------------------------------------------------- launch and the fleet report

def launch_times(app):
    """The last line of the app's launch-times.jsonl (first window frame and the rest), or {}."""
    sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
    import bench_launch  # noqa: PLC0415
    path = os.path.join(bench_launch.account_home(), "Library/Application Support", bench_launch.bundle_id(app) or "",
                        "launch-times.jsonl")
    try:
        with open(path, encoding="utf-8") as handle:
            return json.loads(handle.read().splitlines()[-1])
    except (OSError, ValueError, IndexError):
        return {}


def launch(app, workspaces, out, measure_seconds=20, timeout=600, socket_only=False, sample_launch=0):
    """ensure, then `session_real.py launch --saved`: the launch on the fixture, the app's model, memory, a still.
    `sample_launch` seconds: then a second launch beside a `sample` of the app (`<out>/sampled`), which names what the
    main thread did under the first-frame gate and the launch; the first launch's times stay the ones for a table."""
    made = ensure(app, workspaces)
    os.makedirs(out, exist_ok=True)
    before = launch_times(app)
    pages = serve_pages()
    cmd = [sys.executable, os.path.join(HERE, "session_real.py"), "launch", "--app", app, "--saved", made["path"],
           "--out", out, "--timeout", str(timeout), "--restore-timeout", "60", "--quit-timeout", "180",
           "--steps", f"counts,measure:--seconds {measure_seconds},still:ws{workspaces}"]
    if socket_only:
        cmd.append("--socket-only")
    began = time.monotonic()
    done = subprocess.run(cmd)
    result = {"workspaces": workspaces, "fixture": made, "launch_exit": done.returncode,
              "launch_wall_s": round(time.monotonic() - began, 1), "pages_served": pages is not None}
    if pages:
        pages.shutdown()
    try:
        with open(os.path.join(out, "launch.json"), encoding="utf-8") as handle:
            result["launch"] = json.load(handle)
    except (OSError, ValueError) as error:
        result["launch_error"] = str(error)
    try:
        with open(os.path.join(out, "measure.json"), encoding="utf-8") as handle:
            measured = json.load(handle)
        result["memory"] = {name: {k: g.get(k) for k in ("processes", "footprint_mb", "rss_mb", "cpu_percent")}
                            for name, g in (measured.get("groups") or {}).items()}
        result["counts"] = measured.get("counts")
    except (OSError, ValueError) as error:
        result["measure_error"] = str(error)
    after = launch_times(app)
    if after and after != before:
        result["launch_times"] = {k: after.get(k) for k in ("first_window_frame_ms", "window_usable_ms", "main_ms",
                                                            "pre_main_ms", "workspaces", "launch_kind")}
    shown = ((result.get("launch") or {}).get("app_counts_at_load") or {}).get("workspaces") or 0
    result["verified"] = shown >= workspaces
    if sample_launch and result["verified"]:
        result["sampled_launch"] = sampled_launch(app, made["path"], os.path.join(out, "sampled"), sample_launch, timeout, socket_only)
    return result


def sampled_launch(app, saved, out, seconds, timeout=600, socket_only=False):
    """One more launch on the fixture at `saved`, beside a `sample` of the app from its spawn for `seconds`
    (`session_real.py launch --sample-launch`): the sample's report, the launch marks of that launch and its exit."""
    cmd = [sys.executable, os.path.join(HERE, "session_real.py"), "launch", "--app", app, "--saved", saved, "--out", out,
           "--timeout", str(timeout), "--restore-timeout", "0", "--quit-timeout", "180", "--steps", "counts",
           "--sample-launch", str(seconds)]
    if socket_only:
        cmd.append("--socket-only")
    result = {"exit": subprocess.run(cmd).returncode}
    try:
        with open(os.path.join(out, "launch.json"), encoding="utf-8") as handle:
            launched = json.load(handle)
        result.update({k: launched.get(k) for k in ("launch_sample", "launch_marks_ms", "model_loaded_s", "failures")})
    except (OSError, ValueError) as error:
        result["error"] = str(error)
    return result


def run_fleet(app, sizes, out, socket_only=False, sample_launch=0):
    report = {"host": sr.host_facts(), "sizes": {}, "cache": cache_root()}
    for size in sizes:
        say(f"size {size}: ensure, install, launch")
        try:
            report["sizes"][str(size)] = launch(app, size, os.path.join(out, f"ws{size}"), socket_only=socket_only,
                                                sample_launch=sample_launch)
        except SystemExit as error:
            report["sizes"][str(size)] = {"error": str(error)}
        say(f"size {size}: " + json.dumps(summary_row(report["sizes"][str(size)])))
    report["summary"] = {size: summary_row(row) for size, row in report["sizes"].items()}
    report["verified"] = all(row.get("verified") for row in report["sizes"].values())
    return report


def summary_row(row):
    fixture, launched = row.get("fixture") or {}, row.get("launch") or {}
    memory = row.get("memory") or {}
    return {"verified": row.get("verified"), "error": row.get("error"), "cached": fixture.get("cached"),
            "build_s": fixture.get("build_seconds"), "size_mb": fixture.get("size_mb"),
            "first_window_frame_ms": (row.get("launch_times") or {}).get("first_window_frame_ms"),
            "window_and_socket_s": launched.get("window_and_socket_s"), "model_loaded_s": launched.get("model_loaded_s"),
            "workspaces_in_app": (launched.get("app_counts_at_load") or {}).get("workspaces"),
            "memory_footprint_mb": {name: g.get("footprint_mb") for name, g in memory.items()}}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("key", "ensure", "install", "uninstall", "launch", "fleet"):
        p = sub.add_parser(name)
        p.add_argument("--app", required=True, help="the bench app bundle (`.../cmux DEV <tag>.app`)")
        if name != "uninstall":
            p.add_argument("--workspaces", type=int, default=15000)
        if name in ("ensure", "install", "launch", "fleet"):
            p.add_argument("--threads", type=int, default=6)
        if name == "ensure":
            p.add_argument("--rebuild", action="store_true", help="build again even when the cache has the key")
            p.add_argument("--tag", help="build the session of another tag's app with this bundle's daemon")
        if name in ("launch", "fleet"):
            p.add_argument("--out", required=True)
            p.add_argument("--socket-only", action="store_true")
            p.add_argument("--sample-launch", type=int, default=0, metavar="SECONDS",
                           help="after each size's launch, launch once more beside a `sample` of the app for this long: "
                                "what the main thread did under the first-frame gate and the launch (<out>/sampled)")
        if name == "fleet":
            p.add_argument("--sizes", default="1500,15000")
            p.add_argument("--json", help="write the report here too")
    args, _ = parser.parse_known_args(argv)
    if sys.platform != "darwin":
        raise SystemExit("session_fixture: a fleet Mac only")
    sr.stop_on_signals()
    app = os.path.realpath(args.app)
    if args.command == "key":
        inputs = key_inputs(getattr(args, "tag", None) or sr.tag_of_app(app), args.workspaces)
        out = {"key": fixture_key(inputs), "inputs": inputs, "counts": plan_counts(args.workspaces)}
    elif args.command == "ensure":
        out = ensure(app, args.workspaces, threads=args.threads, rebuild=args.rebuild, tag=args.tag)
    elif args.command == "install":
        out = prepare(app, args.workspaces, threads=args.threads)
    elif args.command == "uninstall":
        finish(app)
        out = {"uninstalled": True}
    elif args.command == "launch":
        out = launch(app, args.workspaces, args.out, socket_only=args.socket_only, sample_launch=args.sample_launch)
    else:
        sizes = [int(s) for s in args.sizes.split(",") if s.strip()]
        out = run_fleet(app, sizes, args.out, socket_only=args.socket_only, sample_launch=args.sample_launch)
        if args.json:
            with open(args.json, "w", encoding="utf-8") as handle:
                json.dump(out, handle, indent=1)
    print("SESSION-FIXTURE " + json.dumps(out), flush=True)
    if args.command in ("launch", "fleet") and not out.get("verified"):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
