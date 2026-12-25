#!/usr/bin/env python3
"""Startup paths of the quit gamut (quit_gamut_check.py) that are not a quit (CMUX-629).

Leo, 2026-11-17: "ok but 1. the whole point is a fresh launch somebody installing and launching from scratch" and
"i mean across all startups we shoudl be fast ofc". Each path gives rows with the gamut's fields (first_window_ms,
settled_ms, prior_chat_front_ms, prior_chat_live_ms, warm_switch_ms; t0 = the process's start):

  fresh-install  a brand-new user's first launch. Per round: a new copy of the DMG file gets the quarantine a browser
                 writes (0083;<hex time>;Safari;<uuid>), is attached (checksum verified, as a Finder double-click
                 does), the app is copied out (ditto keeps the quarantine the image gives its files) and the image
                 detached; the disk cache is purged when `sudo -n purge` is allowed; then `open -n` the copy with a
                 new HOME (CFFIXED_USER_HOME, a login keychain, the bundle's defaults set aside), as a double-click.
                 `defaults_before` is the domain just before the `open` (its key names, and the value of each
                 cmuxNext.launchSnapshotPath.* key) and `launch_snapshot_applied` whether the launch marked it: the
                 row fails when the domain held any key or the mark is there. A new HOME is not enough: cfprefsd
                 keeps the bundle's defaults in the account's real preferences, so an earlier run's leak in.
                 The first-launch "downloaded from the Internet" prompt is answered Open through cua-driver; a host
                 whose cua-driver cannot answer it skips the round (`skipped`) rather than raise a prompt nobody
                 answers, and one never got past is put off with Cancel before the round ends. The time it waited
                 for a person is kept apart (prompt_wait_ms). Also from the `open`:
                 open_to_spawn_ms, open_to_first_window_ms, open_to_settled_ms; Home or the first-run page in a
                 visible window (home_ms); and from the unified log, syspolicyd's and XProtect's first and last event
                 after the `open` (gate.syspolicyd_span_ms, gate.xprotect_span_ms) with the lines naming an
                 assessment, scan, ticket, prompt or translocation. No new macOS user: that needs root and a login.
  cold-cache     the reopen after a quit with the disk cache purged (`sudo -n purge`). A fleet step cannot reboot,
                 so this approximates a first launch after a reboot; without passwordless sudo the bundle is replaced
                 by a fresh copy instead (its files are in no page cache, but a new copy also pays its first exec):
                 the row's `cold.how` says which.
  loaded         the reopen after a quit under a fixed synthetic load: half the CPUs busy (`yes`) and a writer of
                 256 MiB files with a sync between, until the reopen settled; the row's `load` records the level.

    startup_paths.py --self-test     the parts that need no Mac
"""
from __future__ import annotations

import datetime
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402
from ci_process_tree import terminate as terminate_tree  # noqa: E402

QUARANTINE_FLAGS = 0x0083  # what Safari writes: downloaded, by a browser, quarantined
GATE_LOG = ('process == "syspolicyd" OR process BEGINSWITH[c] "xprotect" OR process == "amfid" '
            'OR process == "trustd" OR process == "lsd" OR process == "CoreServicesUIAgent" '
            'OR subsystem BEGINSWITH "com.apple.syspolicy" OR subsystem BEGINSWITH "com.apple.xprotect" '
            'OR subsystem == "com.apple.launchservices" OR eventMessage CONTAINS[c] "translocat"')
GATE_WORDS = ("assess", "xprotect", "scan", "ticket", "notar", "prompt", "quarantine", "translocat", "gatekeeper",
              "malware", "yara", "evaluat")
SETTLE_MARKS = ("first_window_frame_committed", "reveal.sidebar", "reveal.tabs")
# The console's CuaDriver, which holds the Accessibility grant a measure step lacks. A fleet step's HOME is the step's
# own, so `~/.local/bin/cua-driver` is not there and the driver's daemon socket is under another home: the lookup
# found no driver, fell back to System Events (no Automation grant: each look hung 20 s) and no fresh-install round
# ever pressed Open (startup-matrix gamut, 2026-11-28). launch-fresh-install.sh's cua_pick does the same.
CUA_PATHS = (Path("/Applications/CuaDriver.app/Contents/MacOS/cua-driver"), Path("~/.local/bin/cua-driver").expanduser())
SYSTEM_EVENTS_S = 20
STARTUP_S = 150.0
SETTLE_GRACE_S = 10.0


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    import select
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


def run_text(args: list[str], timeout: float = 120) -> tuple[int, str]:
    try:
        done = run_bounded(args, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError) as error:
        return -1, f"error: {error}"
    return done.returncode, (done.stdout + done.stderr).strip()


def quarantine_value(now: float | None = None, ident: str | None = None) -> str:
    stamp = int(time.time() if now is None else now)
    return f"{QUARANTINE_FLAGS:04x};{stamp:x};Safari;{(ident or str(uuid.uuid4())).upper()}"


def xattr_quarantine(path: Path) -> str | None:
    code, out = run_text(["xattr", "-p", "com.apple.quarantine", str(path)], timeout=30)
    return out if code == 0 else None


def purge() -> str:
    code, out = run_text(["sudo", "-n", "/usr/sbin/purge"], timeout=300)
    return "purged" if code == 0 else f"not purged ({out[:120] or code})"


def settled(marks: dict) -> float | None:
    """The gamut's settled for a launch with no prior chat: the window, sidebar, tab strips and the front content
    (Home's reveal, or a pane's) all in, as ms since the process started."""
    needed = [marks.get(k) for k in SETTLE_MARKS] + [marks.get("reveal.home", marks.get("reveal.pane"))]
    return max(needed) if all(v is not None for v in needed) else None


# ---- fresh-install ---------------------------------------------------------------------------

_DEFAULT_RUN_TEXT = run_text
_DEFAULT_RUN_BOUNDED = run_bounded
_DEFAULT_SUBPROCESS_RUN = subprocess.run


def _own_executables_proc() -> list[tuple[int, str]] | None:
    if (not sys.platform.startswith("linux")
            or run_text is not _DEFAULT_RUN_TEXT
            or run_bounded is not _DEFAULT_RUN_BOUNDED
            or subprocess.run is not _DEFAULT_SUBPROCESS_RUN):
        return None
    uid = os.getuid()
    rows: list[tuple[int, str]] = []
    try:
        with os.scandir("/proc") as entries:
            for entry in entries:
                if not entry.name.isdigit():
                    continue
                try:
                    if entry.stat(follow_symlinks=False).st_uid != uid:
                        continue
                except OSError:
                    continue
                pid = int(entry.name)
                try:
                    exe = os.readlink(f"{entry.path}/exe")
                except OSError:
                    try:
                        with open(f"{entry.path}/comm", "rb") as fh:
                            exe = fh.read().decode("utf-8", errors="replace").strip()
                    except OSError:
                        continue
                rows.append((pid, exe))
    except OSError:
        return None
    return rows


def own_executables() -> list[tuple[int, str]]:
    """(pid, executable path) of this user's processes (macOS `ps -o comm` is the full path)."""
    fast = _own_executables_proc()
    if fast is not None:
        return fast
    code, out = run_text(["ps", "-ww", "-U", str(os.getuid()), "-o", "pid=", "-o", "comm="], timeout=30)
    rows = []
    for line in out.splitlines() if code == 0 else []:
        pid, _, path = line.strip().partition(" ")
        if pid.isdigit():
            rows.append((int(pid), path.strip()))
    return rows


def app_pid(executable: str, known: set[int]) -> tuple[int, str] | None:
    """The new process of the app's main executable, from any path (a translocated copy runs from another one)."""
    tail = f".app/Contents/MacOS/{executable}"
    fresh = [(pid, path) for pid, path in own_executables() if path.endswith(tail) and pid not in known]
    return max(fresh) if fresh else None


_CUA: list | None = None
_SYSTEM_EVENTS_DEAD: str | None = None


def cua_argv() -> list[str]:
    """The argv that runs CuaDriver with the HOME whose daemon socket exists (this HOME, this user's home, the console
    user's), or [] when no driver is installed. Looked up once per run."""
    global _CUA
    if _CUA is None:
        real = next((p for p in CUA_PATHS if os.access(p, os.X_OK)), None)
        _CUA = []
        if real is not None:
            import pwd
            homes = [os.environ.get("HOME", "")]
            for uid in (os.getuid(), _console_uid()):
                try:
                    if uid is not None:
                        homes.append(pwd.getpwuid(uid).pw_dir)
                except KeyError:
                    pass
            home = next((h for h in homes if h and (Path(h) / "Library/Caches/cua-driver/cua-driver.sock").is_socket()),
                        None)
            _CUA = ["/usr/bin/env", f"HOME={home}", str(real)] if home else [str(real)]
    return _CUA


def _console_uid() -> int | None:
    try:
        return os.stat("/dev/console").st_uid
    except OSError:
        return None


def prompt_driver_failure(prompt: dict) -> str | None:
    """The row's cause when the first-launch prompt could not be pressed at all: no CuaDriver and System Events
    refused or hung (the step's process lacks the Automation or Accessibility grant)."""
    if prompt.get("clicked_ms"):
        return None
    answer = prompt.get("answer") or {}
    if answer.get("by") == "cua-driver" and answer.get("windows"):
        return (f"first-launch prompt on screen from {prompt.get('shown_ms')} ms, Open never pressed: buttons seen "
                f"{answer.get('seen') or 'none'}{'; ' + answer['error'] if answer.get('error') else ''}")
    error = prompt.get("look_error")
    if error is None:
        return None
    return (f"first-launch prompt never pressed: no CuaDriver at {', '.join(str(p) for p in CUA_PATHS)} and System "
            f"Events failed ({str(error)[-120:]}); grant this host's step Automation (System Events) and "
            f"Accessibility, or install CuaDriver")


class CuaSession:
    """One `cua-driver mcp` stdio session for the whole run. cua-driver keeps a get_window_state snapshot only inside
    the process that read it, so a `cua-driver call click` in a new process refused the `<snapshot_id>:<index>` token
    from the read before it ("Call get_window_state, then pass <snapshot_id>:5"): startup-matrix fresh-install step
    d23d68c1 at 150dce56, all three rounds, Open never pressed. Reading and pressing in one process keeps the snapshot
    (leo-workspace tools/mac_prompt_sweep.py McpSession, the same cause on a fleet mini)."""

    def __init__(self, argv: list[str], timeout: float = 60.0):
        self.timeout, self.n = timeout, 0
        self.p = subprocess.Popen(argv + ["mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True, bufsize=1, start_new_session=True)
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                "clientInfo": {"name": "startup_paths", "version": "1"}})
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        self.p.stdin.flush()

    def rpc(self, method: str, params: dict) -> dict:
        import select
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
        """A tools/call answer in `cua call`'s shape: structuredContent's keys (snapshot_id among them) plus the text as
        `markdown`, or {"error": text} when the driver refused."""
        res = self.rpc("tools/call", {"name": tool, "arguments": args})
        text = "\n".join(c.get("text", "") for c in res.get("content") or [] if isinstance(c, dict) and c.get("type") == "text")
        if res.get("isError"):
            return {"error": text[-300:] or "refused"}
        out = dict(res["structuredContent"]) if isinstance(res.get("structuredContent"), dict) else {}
        if not out and text:
            try:
                parsed = json.loads(text)
                if isinstance(parsed, dict):
                    return parsed
            except ValueError:
                pass
        if text:
            out.setdefault("markdown", text)
        return out

    def close(self) -> None:
        try:
            self.p.stdin.close()
            self.p.wait(timeout=5)
        except (OSError, subprocess.SubprocessError):
            terminate_tree(self.p)


_SESSION: CuaSession | None = None
_SESSION_DEAD: str | None = None


def cua(tool: str, args: dict) -> dict:
    """One driver call, through the run's `cua-driver mcp` session; a process per call only when no session starts
    (an older driver without `mcp`), which cannot press a snapshot token."""
    global _SESSION, _SESSION_DEAD
    if _SESSION is None and _SESSION_DEAD is None:
        try:
            _SESSION = CuaSession(cua_argv())
            import atexit
            atexit.register(_SESSION.close)
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            _SESSION_DEAD = str(error)[-200:]
    if _SESSION is not None:
        try:
            return _SESSION.call(tool, args)
        except (OSError, RuntimeError, ValueError) as error:
            _SESSION.close()
            _SESSION, _SESSION_DEAD = None, str(error)[-200:]
            return {"error": f"cua-driver mcp: {_SESSION_DEAD}"}
    code, out = run_text(cua_argv() + ["call", tool, json.dumps(args)], timeout=60)
    try:
        return json.loads(out) if code == 0 else {"error": out[-300:]}
    except ValueError:
        return {"error": out[-300:]}


def walk(obj, pred, out=None) -> list:
    out = [] if out is None else out
    if pred(obj):
        out.append(obj)
    for value in obj.values() if isinstance(obj, dict) else obj if isinstance(obj, list) else ():
        walk(value, pred, out)
    return out


def open_button(state: dict, want: str = "Open") -> tuple[dict | None, list[str]]:
    """The button named WANT (Open) in a get_window_state reply, and every button's role and name seen. cua-driver's AX tree
    gives each element an element_token and not always a frame, so either one makes it pressable."""
    labels, hit = [], None
    for element in walk(state, lambda o: isinstance(o, dict) and "role" in o
                        and ("element_token" in o or "element_index" in o or "frame" in o)):
        if "button" not in str(element.get("role", "")).lower():
            continue
        name = next((str(element.get(k)).strip() for k in ("title", "label", "description", "value")
                     if str(element.get(k) or "").strip()), "")
        labels.append(f"{element.get('role')}:{name}"[:60])
        if hit is None and name == want:
            hit = element
    if hit is None:
        # Some cua-driver builds give the tree as text lines (`[12] AXButton "Open"`), not as element objects.
        for text in walk(state, lambda o: isinstance(o, str) and "button" in o.lower()):
            for line in text.splitlines():
                for index, role, name in TEXT_TREE_BUTTON.findall(line):
                    labels.append(f"{role}:{name}"[:60])
                    if hit is None and name.strip() == want:
                        hit = {"role": role, "element_index": int(index), "name": name.strip(), "line": line.strip()[:200]}
                        token = TEXT_TREE_TOKEN.search(line)
                        if token:
                            hit["element_token"] = token.group(1)
    if hit is not None and "element_index" in hit and "element_token" not in hit:
        # Text-tree drivers take an index only as `<snapshot_id>:<index>` from the same get_window_state reply
        # ("Call get_window_state, then pass \"<snapshot_id>:5\"": startup-matrix fresh-install 2026-11-29, step
        # d20b5883, both rounds refused, so Open was never pressed and the launch sat 150 s on the prompt).
        sid = snapshot_id(state)
        if sid:
            hit["element_token"] = f"{sid}:{hit['element_index']}"
    return hit, labels


def snapshot_id(state) -> str | None:
    """The snapshot id of a get_window_state reply: a snapshot_id key anywhere in it, or `snapshot_id: X` in its text."""
    for found in walk(state, lambda o: isinstance(o, dict) and o.get("snapshot_id")):
        return str(found["snapshot_id"])
    for text in walk(state, lambda o: isinstance(o, str) and "snapshot" in o):
        m = SNAPSHOT_ID.search(text)
        if m:
            return m.group(1)
    return None


SNAPSHOT_ID = re.compile(r'snapshot[_ ]id\W{0,3}([\w.-]+)')


TEXT_TREE_BUTTON = re.compile(r'\[(\d+)\]\s*(AX\w*Button)\b[^"\n]*"([^"\n]*)"')
# A token on a text-tree line (`token=ab12`, `token: ab12`, `element_token ab12`), the key newer drivers press by.
TEXT_TREE_TOKEN = re.compile(r'(?:element_token|token)\s*[:=]?\s*"?([\w.:-]+)')
# A driver's refusal of an unknown argument lists the ones it takes: `...; accepted: action, button, ..., y"`.
ACCEPTED_ARGS = re.compile(r'accepted:\s*([\w, ]+)')


def tree_shape(state) -> str:
    """What a get_window_state reply held when no button was found in it: its top keys, how many element objects
    and of which roles, and how long its text was, so the round names why Open was never pressed."""
    elements = walk(state, lambda o: isinstance(o, dict) and "role" in o)
    roles: dict[str, int] = {}
    for element in elements:
        roles[str(element.get("role"))] = roles.get(str(element.get("role")), 0) + 1
    texts = walk(state, lambda o: isinstance(o, str) and len(o) > 40)
    top = sorted(state)[:10] if isinstance(state, dict) else type(state).__name__
    return (f"tree: keys {top}, {len(elements)} elements {dict(sorted(roles.items(), key=lambda kv: -kv[1])[:6])}, "
            f"text {sum(len(t) for t in texts)} chars{': ' + texts[0][:160] if texts else ''}")


def press_candidates(element: dict) -> list[dict]:
    """The ways to name ELEMENT to the driver's click, best first: its token (an AX press, no pointer move), its
    text-tree index (older drivers), the index as a token, its name as the click target, then its frame's middle."""
    out = []
    if "element_token" in element:
        out.append({"element_token": element["element_token"]})
    if "element_index" in element:
        out += [{"element_index": element["element_index"]}, {"element_token": str(element["element_index"])}]
    if element.get("name"):
        out.append({"target": element["name"]})
    f = element.get("frame")
    if f:
        w, h = f.get("w", f.get("width", 0)), f.get("h", f.get("height", 0))
        out.append({"x": f["x"] + w / 2, "y": f["y"] + h / 2, "scope": "desktop"})
    return out


def press_element(pid: int, window_id: int, element: dict) -> dict:
    """Press ELEMENT by the first of its press_candidates the driver takes. A driver that refuses an argument names
    the ones it accepts, so a refused key skips every later candidate that uses one it does not take (CuaDriver
    builds that print the tree as text lines take element_token, not element_index: startup-matrix fresh-install,
    2026-11-28, both rounds refused and Open was never pressed). The reply keeps each refusal, so a round says why."""
    accepted: set[str] | None = None
    tried = []
    for args in press_candidates(element):
        if accepted is not None and not set(args) <= accepted:
            continue
        extra = {} if "scope" in args else {"pid": pid, "window_id": window_id}
        if "element_token" in args or "element_index" in args:
            extra["action"] = "press"
        reply = cua("click", {**extra, **args})
        if not reply.get("error"):
            return {**reply, "pressed_by": sorted(args)[0], **({"refused": tried} if tried else {})}
        tried.append(f"{sorted(args)[0]}: {str(reply['error'])[-120:]}")
        listed = ACCEPTED_ARGS.search(str(reply["error"]))
        if listed:
            accepted = {k.strip() for k in listed.group(1).split(",") if k.strip()}
    return {"error": " | ".join(tried)[-400:] or "no way to press it", "element": element.get("line") or element.get("role")}


def cannot_answer_prompt() -> str | None:
    """Why this host could not answer the first-launch prompt, or None when cua-driver can (or may).

    A fresh install raises Gatekeeper's "downloaded from the Internet" prompt, and nothing ends it but a press.
    On a fleet Mac whose cua-driver is missing or lacks Accessibility, the prompt stayed on the screen after the
    round, one per round (five on a fleet Mac on 2026-11-17, over every later capture, until a person came). So
    the quarantined launch runs only where cua-driver is installed and does not report Accessibility missing.
    System Events is no way: its first call from a step's shell asks for an Automation grant, a prompt of its own
    (and with no grant each look hung 20 s, CUA_PATHS above)."""
    if not cua_argv():
        return f"no CuaDriver at {', '.join(str(p) for p in CUA_PATHS)}"
    granted = cua("check_permissions", {})
    if granted.get("error"):
        return None  # a driver without the tool, or a refusal: the round runs, and an unpressed prompt is cancelled
    if walk(granted, lambda o: isinstance(o, dict) and o.get("accessibility") is False) or re.search(
            r"accessibility\W{0,4}(?:not granted|false|denied|missing)", str(granted.get("markdown", "")), re.I):
        return "cua-driver holds no Accessibility grant"
    return None


def answer_prompt(button: str = "Open") -> dict | None:
    """When the first-launch prompt is on screen, press BUTTON (Open) on it; None while there is none. cua-driver holds
    the Accessibility grant a measure step lacks (cannot_answer_prompt checks it before a round installs); System
    Events only without it (a first System Events call may ask for the Automation grant in a dialog of its own)."""
    code, out = run_text(["pgrep", "-x", "-U", str(os.getuid()), "CoreServicesUIAgent"], timeout=10)
    agents = [int(p) for p in out.split() if p.isdigit()] if code == 0 else []
    if not agents:
        return None
    global _SYSTEM_EVENTS_DEAD
    if cua_argv():
        wins = [w for w in walk(cua("list_windows", {"pid": agents[0]}), lambda o: isinstance(o, dict) and "window_id" in o)
                if w.get("is_on_screen")]
        seen: list[str] = []
        for win in wins:
            state = cua("get_window_state", {"pid": agents[0], "window_id": win["window_id"], "include_screenshot": False,
                                             "include_accessibility_tree": True, "max_depth": 30, "max_elements": 400})
            hit, labels = open_button(state, button)
            seen += labels
            if hit is not None:
                click = press_element(agents[0], win["window_id"], hit)
                return {"by": "cua-driver", "click": None if click.get("error") else click,
                        **({"error": str(click["error"])[-200:]} if click.get("error") else {})}
            if state.get("error"):
                seen.append(f"error: {str(state['error'])[-160:]}")
            elif not labels:
                seen.append(tree_shape(state))
        # On screen with no BUTTON found: name what the window held, so the round says why it never pressed.
        return {"by": "cua-driver", "click": None, "windows": len(wins), "seen": seen[:12]} if wins else None
    script = ('tell application "System Events" to tell process "CoreServicesUIAgent"\n'
              'if (count of windows) is 0 then return "none"\n'
              'click button "' + button + '" of window 1\nreturn "clicked"\nend tell')
    if _SYSTEM_EVENTS_DEAD is not None:  # it hung or refused once: every later look would block the round 20 s
        return {"by": "system-events", "shown": False, "error": _SYSTEM_EVENTS_DEAD}
    code, out = run_text(["osascript", "-e", script], timeout=SYSTEM_EVENTS_S)
    if code == 0 and out == "none":
        return None
    if code != 0:  # no grant: it cannot see a prompt, so none is counted
        _SYSTEM_EVENTS_DEAD = out[-200:]
        return {"by": "system-events", "shown": False, "error": out[-200:]}
    return {"by": "system-events", "click": out}


def parse_log_time(stamp: str) -> float | None:
    """A unified log ndjson timestamp (2026-11-17 00:40:01.123456-0800) as epoch seconds."""
    try:
        return datetime.datetime.strptime(stamp, "%Y-%m-%d %H:%M:%S.%f%z").timestamp()
    except (TypeError, ValueError):
        return None


def gate_summary(lines: list[str], opened_wall: float) -> dict:
    """Per process after the `open`: events and the first and last event's ms; the lines naming a gate word."""
    procs: dict[str, dict] = {}
    words: list[str] = []
    for line in lines:
        try:
            event = json.loads(line)
        except ValueError:
            continue
        at = parse_log_time(event.get("timestamp", "")) if isinstance(event, dict) else None
        if at is None or at < opened_wall:
            continue
        ms = round((at - opened_wall) * 1000)
        who = Path(event.get("processImagePath") or "?").name
        if who.lower().startswith("xprotect"):
            who = "XProtect"
        row = procs.setdefault(who, {"n": 0, "first_ms": ms, "last_ms": ms})
        row["n"] += 1
        row["first_ms"], row["last_ms"] = min(row["first_ms"], ms), max(row["last_ms"], ms)
        message = str(event.get("eventMessage") or "")
        if any(word in message.lower() for word in GATE_WORDS):
            words.append(f"+{ms}ms {who}: {message[:220]}")
    span = {who: r["last_ms"] - r["first_ms"] for who, r in procs.items()}
    return {"by_process": procs, "syspolicyd_span_ms": span.get("syspolicyd"), "xprotect_span_ms": span.get("XProtect"),
            "lines": words[:200]}


def gate_log(opened_wall: float, until_wall: float) -> dict:
    fmt = "%Y-%m-%d %H:%M:%S"
    code, out = run_text(["/usr/bin/log", "show", "--style", "ndjson", "--info", "--debug",
                          "--start", time.strftime(fmt, time.localtime(opened_wall - 1)),
                          "--end", time.strftime(fmt, time.localtime(until_wall + 1)), "--predicate", GATE_LOG],
                         timeout=300)
    return {**gate_summary(out.splitlines(), opened_wall), "log_exit": code}


def install(smoke, dmg: Path, root: Path) -> tuple[Path, dict]:
    """A new copy of the DMG file with a browser's quarantine, attached, its app copied out, detached."""
    image = root / dmg.name
    shutil.copyfile(dmg, image)
    value = quarantine_value()
    run_bounded(["xattr", "-w", "com.apple.quarantine", value, str(image)], check=True, timeout=30)
    info: dict = {"dmg_quarantine": xattr_quarantine(image)}
    mount = root / "mnt"
    mount.mkdir()
    try:
        started = time.monotonic()
        run_bounded(["hdiutil", "attach", str(image), "-nobrowse", "-readonly", "-noautofsck", "-mountpoint", str(mount)],
                       check=True, stdout=subprocess.DEVNULL, timeout=600)
        info["mount_ms"] = round((time.monotonic() - started) * 1000)
        apps = sorted(mount.glob("*.app"))
        if not apps:
            raise smoke.CannotRun("no app in the DMG")
        info["mounted_app_quarantine"] = xattr_quarantine(apps[0])
        dest = root / "Applications" / apps[0].name
        dest.parent.mkdir()
        started = time.monotonic()
        run_bounded(["ditto", str(apps[0]), str(dest)], check=True, timeout=900)
        info["copy_ms"] = round((time.monotonic() - started) * 1000)
    finally:
        smoke.detach(mount)
    image.unlink(missing_ok=True)
    info["app_quarantine"] = xattr_quarantine(dest)
    if info["app_quarantine"] is None:
        # The image did not hand its quarantine to the copy: put it on the bundle, as a browser download's copy has.
        run_bounded(["xattr", "-w", "com.apple.quarantine", value, str(dest)], check=True, timeout=30)
        info["app_quarantine"], info["quarantine_set_by_harness"] = xattr_quarantine(dest), True
    return dest, info


def fresh_install_round(smoke, dmg: Path, index: int, prepare_env=None, seconds: float = 6.0) -> dict:
    """One brand-new user's install and first launch (the module's fresh-install), as a gamut row."""
    root = Path(tempfile.mkdtemp(prefix="cmux-gfi-", dir="/tmp"))
    row: dict = {"path": "fresh-install", "state": "first-run", "fresh_round": index, "failures": [],
                 "prior_chat_front_ms": None, "prior_chat_live_ms": None, "warm_switch_ms": None}
    reason = cannot_answer_prompt()
    if reason:
        # Never raise a prompt nobody can answer: the round is a failure that says why, and no quarantined copy runs.
        shutil.rmtree(root, ignore_errors=True)
        row["skipped"] = reason
        row["failures"].append(f"skipped: Gatekeeper's first-launch prompt could not be answered here ({reason})")
        return row
    try:
        app, row["install"] = install(smoke, dmg, root)
        bundle_id, executable = smoke.bundle_info(app)
        with open(app / "Contents" / "Info.plist", "rb") as handle:
            import plistlib
            info = plistlib.load(handle)
        row["build"] = {"version": info.get("CFBundleShortVersionString"), "build": info.get("CFBundleVersion"),
                        "commit": info.get("CMUXCommit")}
        row["install"]["purge"] = purge()
        with smoke.DefaultsAside(bundle_id, root):
            row.update(open_launch(smoke, root, app, executable, bundle_id, seconds, prepare_env))
    except (smoke.CannotRun, OSError, subprocess.SubprocessError) as error:
        row["failures"].append(f"could not install: {error}")
    finally:
        shutil.rmtree(root, ignore_errors=True)
    if not row["failures"]:
        row["failures"] += defaults_leak_failures(row)
        cause = prompt_driver_failure(row.get("prompt") or {})
        if cause and row.get("first_window_ms") is None:
            row["failures"].append(cause)
        if row.get("first_window_ms") is None:
            row["failures"].append("no first window frame")
        if row.get("home_ms") is None:
            row["failures"].append(f"Home or the first-run page never showed within {STARTUP_S:.0f} s")
        if row.get("settled_ms") is None:
            row["failures"].append(f"not settled (marks {sorted(row.get('marks') or {})[:40]})")
    return row


def defaults_leak_failures(row: dict) -> list[str]:
    """A fresh install's first launch must start with an empty defaults domain and must not apply a launch snapshot:
    a key in `defaults_before` was left by an earlier launch of the same bundle id (cfprefsd keeps the domain in the
    account's real preferences, whatever HOME and CFFIXED_USER_HOME say), and `launch_snapshot_applied` means the
    launch opened a snapshot it did not write (an earlier run's `cmuxNext.launchSnapshotPath.<session>`)."""
    failures = []
    before = row.get("defaults_before") or {}
    if before.get("error"):
        failures.append(f"could not read the defaults domain before the launch: {before['error']}")
    elif before.get("keys"):
        paths = before.get("launch_snapshot_paths") or {}
        failures.append(f"the defaults domain held {len(before['keys'])} keys before a fresh install's launch "
                        f"({', '.join(before['keys'][:8])})" + (f"; snapshot paths {json.dumps(paths)}" if paths else ""))
    if row.get("launch_snapshot_applied"):
        failures.append("a fresh install's launch applied a launch snapshot (launch_snapshot_applied), one an earlier run wrote")
    return failures


def open_launch(smoke, root: Path, app: Path, executable: str, bundle_id: str, seconds: float, prepare_env) -> dict:
    """`open -n` APP with a new HOME under ROOT, as a double-click; its marks arrive on a FIFO
    (CMUX_NEXT_LAUNCH_MARKS_PATH), each with its arrival time, so the process's start is known on this clock."""
    env = smoke.fresh_env(root, root / "s.sock", 0)
    env.pop("CMUX_NEXT_LAUNCH_MARKS_FD", None)
    env.pop("CMUX_NEXT_NO_ACTIVATE", None)  # a double-click activates the app
    if prepare_env is not None:
        prepare_env(env)
    fifo = root / "marks.fifo"
    env["CMUX_NEXT_LAUNCH_MARKS_PATH"] = str(fifo)
    os.mkfifo(fifo, 0o600)
    read_fd = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
    hold_fd = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)  # no end of file before the app opens its end
    known = {pid for pid, _ in own_executables()}
    command = ["/usr/bin/open", "-n", "-a", str(app)] + [a for k, v in env.items() for a in ("--env", f"{k}={v}")]
    command += ["--args", "-ApplePersistenceIgnoreState", "YES"]
    marks: dict[str, float] = {}
    arrivals: dict[str, float] = {}
    prompt: dict = {}
    before = smoke.defaults_before(bundle_id)  # just before the `open`, inside the round's DefaultsAside
    found, home_at, snap, buffer, exited = None, None, None, b"", False
    looks = {"asked": 0, "answered": 0}  # snapshot.get calls while Home was awaited, and how many answered
    next_look = 0.5
    opened_wall, opened = time.time(), time.monotonic()
    opener = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True)
    try:
        while True:
            elapsed = time.monotonic() - opened
            try:
                buffer += os.read(read_fd, 1 << 16)
            except (BlockingIOError, OSError):
                pass
            while b"\n" in buffer:
                line, buffer = buffer.split(b"\n", 1)
                name, _, ms = line.decode(errors="replace").rpartition(" ")
                try:
                    marks.setdefault(name, round(float(ms)))
                    arrivals.setdefault(name, elapsed)
                except ValueError:
                    pass
            if found is None:
                found = app_pid(executable, known)
            elif not smoke.alive(found[0]):
                exited = True
                break
            if "main_start" not in marks and not prompt.get("clicked_ms") and elapsed >= next_look:
                answer = answer_prompt()
                next_look = elapsed + 0.5
                if answer is not None and answer.get("shown", True):
                    prompt.setdefault("shown_ms", round(elapsed * 1000))
                    prompt["answer"] = answer
                    if answer.get("click"):
                        prompt["clicked_ms"] = round((time.monotonic() - opened) * 1000)
                elif answer is not None:
                    prompt.setdefault("look_error", answer.get("error"))
            if home_at is None and "first_window_frame_committed" in marks:
                got = smoke.snapshot(root / "s.sock", timeout=2.0)
                looks["asked"] += 1
                looks["answered"] += got is not None
                snap = got or snap
                if smoke.home_rendered(snap, marks) or smoke.first_workspace_shown(snap, marks):
                    home_at = elapsed
            if home_at is not None and elapsed >= home_at + seconds and (
                    settled(marks) is not None or elapsed >= home_at + SETTLE_GRACE_S):
                break
            if home_at is None and elapsed >= STARTUP_S:
                break
            time.sleep(0.05 if "first_window_frame_committed" not in marks else 0.25)
    finally:
        until_wall = time.time()
        if prompt.get("shown_ms") is not None and not prompt.get("clicked_ms"):
            # A prompt this round raised and never got past is put off before the round ends, never left behind.
            prompt["cancel"] = answer_prompt("Cancel")
        pids = set(smoke.own_pids(root))
        if found is not None:
            bundle = found[1].split("/Contents/MacOS/")[0]
            pids |= {found[0]} | {pid for pid, args in smoke.user_processes() if f"{bundle}/" in args}
        smoke.stop(sorted(pids))
        for fd in (read_fd, hold_fd):
            os.close(fd)
        try:
            opener.wait(timeout=10)
        except subprocess.TimeoutExpired:
            terminate_tree(opener)
    record = root / "h" / "Library" / "Application Support" / bundle_id / "launch-times.jsonl"
    try:
        launch_times = json.loads(record.read_text().splitlines()[-1])
    except (OSError, ValueError, IndexError):
        launch_times = None
    out = timings(marks, arrivals, home_at, prompt)
    out.update(exited=exited, pid=found[0] if found else None,
               translocated=bool(found and "/AppTranslocation/" in found[1]), prompt=prompt, marks=marks,
               first_run=smoke.FIRST_RUN_MARK in marks, launch_times=launch_times, defaults_before=before,
               launch_snapshot_applied="launch_snapshot_applied" in marks,
               open_stderr=opener.stderr.read().decode(errors="replace")[-400:] if opener.stderr else "")
    out["gate"] = gate_log(opened_wall, until_wall)
    if home_at is None:
        out["home_probe"] = dict(looks, last=home_probe(snap, smoke.shown_workspaces))
    return out


def home_probe(snap: dict | None, shown_workspaces=None) -> dict | None:
    """What the last snapshot showed while Home was awaited: each window (visible, workspace) and each tab of a
    shown workspace (page, kind, selected in its pane). Kept on a row whose Home never showed, so the failure says
    which part of `home_tab` missed: startup-matrix fresh-install round 1, step ab09f657 at 6863a5ae, marked
    reveal.home at 8137 ms and painted Home's page, yet 150 s of snapshots never matched and none was kept."""
    if snap is None:
        return None
    topology = snap.get("topology") or {}
    windows = [{"visible": w.get("visible"), "workspace": w.get("workspace")}
               for w in topology.get("windows") or [] if isinstance(w, dict)]
    shown = {w["workspace"] for w in windows} | (shown_workspaces(snap) if shown_workspaces else set())
    tabs = []
    for workspace in topology.get("workspaces") or []:
        if not isinstance(workspace, dict) or not {workspace.get("id"), workspace.get("key")} & shown:
            continue
        for screen in workspace.get("screens") or []:
            for pane in (screen or {}).get("panes") or []:
                for tab in (pane or {}).get("tabs") or []:
                    if isinstance(tab, dict):
                        tabs.append({"workspace": workspace.get("id"), "kind": tab.get("kind"),
                                     "page": tab.get("page"), "selected": tab.get("id") == (pane or {}).get("selected_tab"),
                                     "pane_selection": (pane or {}).get("selected_tab") is not None})
    return {"windows": windows, "docks": snap.get("window_docks"), "tabs": tabs[:40]}


def timings(marks: dict, arrivals: dict, home_at: float | None, prompt: dict) -> dict:
    """The gamut's fields (ms since the process started) and the same from the `open` (open_to_*)."""
    spawn = round(arrivals["main_start"] * 1000 - marks["main_start"]) if "main_start" in marks and "main_start" in arrivals else None
    first, settle = marks.get("first_window_frame_committed"), settled(marks)
    home = round(home_at * 1000) - spawn if home_at is not None and spawn is not None else None
    wait = prompt["clicked_ms"] - prompt["shown_ms"] if prompt.get("clicked_ms") is not None else None
    def from_open(ms):
        return spawn + ms if spawn is not None and ms is not None else None
    return {"pre_main_ms": marks.get("main_start"), "first_window_ms": first, "settled_ms": settle, "home_ms": home,
            "open_to_spawn_ms": spawn, "open_to_first_window_ms": from_open(first),
            "open_to_settled_ms": from_open(settle), "open_to_home_ms": round(home_at * 1000) if home_at is not None else None,
            "prompt_shown_ms": prompt.get("shown_ms"), "prompt_wait_ms": wait}


# ---- cold-cache and loaded -------------------------------------------------------------------

def make_cold(bundle: Path, pristine: Path | None, swap_bundle) -> dict:
    """Before a reopen: purge the disk cache, or, without passwordless sudo, replace the bundle by a fresh copy."""
    done = purge()
    if done == "purged":
        return {"how": "sudo purge (a reboot's cold disk cache, approximated: a fleet step cannot reboot)"}
    if pristine is None:
        return {"how": f"none: {done}, and no copy to swap in", "approximation": True}
    swap_bundle(bundle, pristine)
    return {"how": f"fresh bundle copy ({done}): its files are in no page cache, but it also pays a new copy's first exec",
            "approximation": True}


class SyntheticLoad:
    """A fixed load while a reopen runs: CPU_SHARE of the CPUs spinning (`yes`) and one writer of 256 MiB files with
    a sync between. Every worker is this process's child in its own process group, stopped by that group."""

    running: list["SyntheticLoad"] = []

    def __init__(self, root: Path, cpu_share: float = 0.5):
        self.root, self.cpu_share = root, cpu_share
        self.procs: list[subprocess.Popen] = []

    def start(self) -> dict:
        cpus = os.cpu_count() or 1
        workers = max(1, int(cpus * self.cpu_share))
        for _ in range(workers):
            self.procs.append(subprocess.Popen(["/usr/bin/yes"], stdout=subprocess.DEVNULL, start_new_session=True))
        target = self.root / "load.bin"
        self.procs.append(subprocess.Popen(
            ["/bin/sh", "-c", 'while :; do dd if=/dev/zero of="$1" bs=1048576 count=256 2>/dev/null; sync; rm -f "$1"; done',
             "load", str(target)], stdout=subprocess.DEVNULL, start_new_session=True))
        SyntheticLoad.running.append(self)
        # The load is on before the reopen: the writer has its first file open and every worker is still running.
        on_by = time.monotonic() + 10
        while not (target.exists() and all(p.poll() is None for p in self.procs)):
            if time.monotonic() > on_by:
                raise RuntimeError(f"the synthetic load never started ({target} not written in 10 s, or a worker exited)")
            time.sleep(0.05)
        return {"cpu_workers": workers, "cpus": cpus, "io": "256 MiB dd writes and a sync, in a loop",
                "load1_at_reopen": round(os.getloadavg()[0], 2)}

    def stop(self) -> dict:
        load = round(os.getloadavg()[0], 2)
        for proc in self.procs:
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)  # its own group, made by start_new_session
                except OSError:
                    pass
                proc.wait(timeout=10)
        self.procs = []
        (self.root / "load.bin").unlink(missing_ok=True)
        if self in SyntheticLoad.running:
            SyntheticLoad.running.remove(self)
        return {"load1_at_settled": load}

    @classmethod
    def stop_all(cls) -> None:
        for load in list(cls.running):
            load.stop()


def self_test() -> int:
    probe = home_probe({"topology": {"windows": [{"visible": True, "workspace": "w", "key": "win"}, {"visible": False, "workspace": "x"}],
                                     "workspaces": [{"id": "w", "screens": [{"panes": [
                                         {"selected_tab": "t2", "tabs": [{"id": "t1", "kind": "page", "page": "home-dock"},
                                                                         {"id": "t2", "kind": "terminal"}]}]}]},
                                                    {"id": "ws_h", "key": "h", "screens": [{"panes": [
                                                        {"selected_tab": "t3", "tabs": [{"id": "t3", "kind": "page", "page": "home-dock"}]}]}]}]},
                        "window_docks": [{"window": "win", "edge": "left", "workspace": "h", "hidden": False}]},
                       lambda snap: {d["workspace"] for d in snap["window_docks"]})
    assert probe["tabs"] == [{"workspace": "w", "kind": "page", "page": "home-dock", "selected": False, "pane_selection": True},
                             {"workspace": "w", "kind": "terminal", "page": None, "selected": True, "pane_selection": True},
                             {"workspace": "ws_h", "kind": "page", "page": "home-dock", "selected": True, "pane_selection": True}], probe
    assert probe["docks"] == [{"window": "win", "edge": "left", "workspace": "h", "hidden": False}], probe
    assert home_probe(None) is None
    assert quarantine_value(now=0x6739A000, ident="ab") == "0083;6739a000;Safari;AB"
    opened = parse_log_time("2026-11-17 00:40:01.000000+0000")
    lines = [json.dumps({"timestamp": "2026-11-17 00:40:00.500000+0000", "processImagePath": "/usr/libexec/syspolicyd",
                         "eventMessage": "before open"}),
             json.dumps({"timestamp": "2026-11-17 00:40:01.100000+0000", "processImagePath": "/usr/libexec/syspolicyd",
                         "eventMessage": "GK process assessment"}),
             json.dumps({"timestamp": "2026-11-17 00:40:01.700000+0000", "processImagePath": "/usr/libexec/syspolicyd",
                         "eventMessage": "done"}),
             json.dumps({"timestamp": "2026-11-17 00:40:01.200000+0000",
                         "processImagePath": "/Library/Apple/System/Library/CoreServices/XProtect.app/XProtectPluginService",
                         "eventMessage": "XProtect scan"}),
             "not json", "[1]"]
    gate = gate_summary(lines, opened)
    assert gate["syspolicyd_span_ms"] == 600 and gate["by_process"]["syspolicyd"]["n"] == 2, gate
    assert gate["xprotect_span_ms"] == 0 and len(gate["lines"]) == 2, gate
    marks = {"main_start": 50, "first_window_frame_committed": 1050, "reveal.sidebar": 1100, "reveal.tabs": 1080,
             "reveal.home": 1400}
    got = timings(marks, {"main_start": 0.9}, 2.0, {"shown_ms": 300, "clicked_ms": 500})
    assert got["open_to_spawn_ms"] == 850 and got["first_window_ms"] == 1050 and got["settled_ms"] == 1400, got
    assert got["open_to_first_window_ms"] == 1900 and got["open_to_settled_ms"] == 2250, got
    assert got["home_ms"] == 1150 and got["prompt_wait_ms"] == 200, got
    assert settled({"first_window_frame_committed": 1, "reveal.sidebar": 2, "reveal.tabs": 3}) is None
    assert settled({"first_window_frame_committed": 1, "reveal.sidebar": 2, "reveal.tabs": 3, "reveal.pane": 9}) == 9
    assert timings({}, {}, None, {})["first_window_ms"] is None
    assert prompt_driver_failure({}) is None
    assert prompt_driver_failure({"look_error": "timed out", "clicked_ms": 900}) is None
    assert "Automation" in prompt_driver_failure({"look_error": "osascript timed out after 20 seconds"})
    assert isinstance(cua_argv(), list)
    hit, labels = open_button({"tree": '[3] AXStaticText "Open cmux?"\n[7] AXButton "Cancel"\n[8] AXButton "Open"'})
    assert hit == {"role": "AXButton", "element_index": 8, "name": "Open", "line": '[8] AXButton "Open"'} \
        and labels == ["AXButton:Cancel", "AXButton:Open"], (hit, labels)
    hit, _ = open_button({"tree_markdown": '[8] AXButton "Open" token=k9x'})
    assert hit["element_token"] == "k9x", hit
    assert [sorted(c)[0] for c in press_candidates({"element_index": 8, "name": "Open"})] == \
        ["element_index", "element_token", "target"]
    global cua
    calls, real = [], cua
    refusal = 'unknown argument element_index; accepted: action, element_token, pid, target, window_id, x, y"'
    def fake(tool, args):
        calls.append(args)
        return {"error": refusal} if "element_index" in args or args.get("element_token") == "8" else {"ok": True}
    cua = fake
    try:
        reply = press_element(1, 2, {"role": "AXButton", "element_index": 8, "name": "Open"})
    finally:
        cua = real
    assert reply.get("ok") and reply["pressed_by"] == "target" and len(reply["refused"]) == 2, (reply, calls)
    hit, _ = open_button({"snapshot_id": "s42", "tree": '[7] AXButton "Cancel"\n[8] AXButton "Open"'})
    assert hit["element_token"] == "s42:8" and press_candidates(hit)[0] == {"element_token": "s42:8"}, hit
    hit, _ = open_button({"tree": 'snapshot_id: s43\n[8] AXButton "Open"'})
    assert hit["element_token"] == "s43:8", hit
    hit, labels = open_button({"elements": [{"role": "AXButton", "title": "Open", "element_token": "t1"}]})
    assert hit and hit["element_token"] == "t1" and labels == ["AXButton:Open"], (hit, labels)
    # Read and press in one mcp process: the snapshot from get_window_state is still there for the click.
    d = tempfile.mkdtemp()
    fake_driver = Path(d) / "cua-driver"
    fake_driver.write_text("#!" + sys.executable + "\n" + "\n".join([
        "import json, sys",
        "snaps = set()",
        "for line in sys.stdin:",
        "    m = json.loads(line)",
        "    if 'id' not in m: continue",
        "    if m['method'] == 'initialize': r = {'capabilities': {}}",
        "    elif m['params']['name'] == 'get_window_state':",
        "        snaps.add('s9'); r = {'content': [{'type': 'text', 'text': '[8] AXButton \"Open\"'}], 'structuredContent': {'snapshot_id': 's9'}}",
        "    else:",
        "        ok = m['params']['arguments'].get('element_token', '').split(':')[0] in snaps",
        "        r = {'content': [{'type': 'text', 'text': 'pressed' if ok else 'stale'}], 'isError': not ok}",
        "    print(json.dumps({'jsonrpc': '2.0', 'id': m['id'], 'result': r}), flush=True)"]))
    fake_driver.chmod(0o755)
    session = CuaSession([str(fake_driver)], timeout=10)
    try:
        hit, _ = open_button(session.call("get_window_state", {"pid": 1, "window_id": 2}))
        assert hit and hit["element_token"] == "s9:8", hit
        assert session.call("click", {"pid": 1, "window_id": 2, "element_token": hit["element_token"]}) == \
            {"markdown": "pressed"}
        assert session.call("click", {"element_token": "s1:8"}) == {"error": "stale"}
    finally:
        session.close()
        fake_driver.unlink()
        os.rmdir(d)
    shape = tree_shape({"window": {"role": "AXWindow"}, "markdown": "x" * 50})
    assert "1 elements {'AXWindow': 1}" in shape and "text 50 chars" in shape, shape
    # No way to answer Gatekeeper's prompt: the round never installs or opens a quarantined copy.
    global _CUA
    saved_cua = _CUA
    try:
        _CUA = []
        assert cannot_answer_prompt().startswith("no CuaDriver at "), cannot_answer_prompt()

        class NoInstall:
            def __getattr__(self, name):
                raise AssertionError(f"a skipped round used smoke.{name}")
        row = fresh_install_round(NoInstall(), Path("/nonexistent.dmg"), 0)
        assert row["skipped"] and row["failures"][0].startswith("skipped: Gatekeeper"), row
    finally:
        _CUA = saved_cua
    print("startup_paths self-test: ok")
    return 0


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(self_test())
    print(__doc__)
    sys.exit(2)
