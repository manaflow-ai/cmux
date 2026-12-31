#!/usr/bin/env python3
"""The app half of scripts/measure/cloud-mvp-nightly-readback.sh: the Auto/Cloud MVP driven in a NIGHTLY side instance.

  cloud-mvp-nightly-readback.py prepare --app APP --config DIR --out DIR
  cloud-mvp-nightly-readback.py run --app APP --pid-file F --config DIR --folder DIR --out DIR [--control-socket S]

Prepare stages the step's agent session (CMUX_CI_SIGNIN_FILE) in the copy's own token store file before launch
(stage-signin.py's way). The token is in no argv, environment, stdout or artifact. Legacy MVP mode also enables
experiments.cloudToggle, labs.autoCloud, cloud.autoCloudEnroll and cloud.autoCloud in the copy's own cmux-next.json.
The cloud-start-timing proof uses the signed-in Cloud v2 New Tab picker and measures Cmd-N to picker, Cloud selection,
folder-ready setup, and Return to the first visible matching reply. It verifies that reply on the Cloud machine.

The legacy MVP mode reads every step through the accessibility tree CuaDriver reports (a NIGHTLY has no debug.*
methods), as a person sees it:
  1 sign-in   the copy traded the step's refresh token for an access token (its token store file)
  2 settings  both keys read back on in the copy (settings.get)
  3 auto      a terminal on the demo folder (action.run newTab cwd), Cmd-N there (the New Tab page inherits the
              folder), the page's Runs On control set to Hybrid, a prompt typed and sent: seconds to the first reply
  3b toggle   that chat's Place chip (Where this chat runs) set to Local, AutoCloud off, then Auto, on: each face
              read back (Auto · This Mac / Local) and the seconds it took
  3c agent-move that chat's agent runs `cmux chat move --on cloud --json` from its own shell: no consent refusal
              (agent-move.png; moved back --on local if it moved)
  4 move      that chat moved with Only in Cloud: the Moved to Cloud line and its Undo, as they appear
  5 cloud     a second New Tab page set to Only in Cloud: seconds to the first reply, and the control's start states
              (Starting Here, Cloud Ready, Moving to Cloud, In Cloud) with the second each first showed
A blocked label (Start Free Trial, Sign In to Use Cloud, ...) or a missing control is a product failure: the step
says what was on screen (outline.txt, shots) and the run stops there. An accessibility read that saw nothing, or a New
Tab page whose composer is not in the tree, is the rig's (exit 3): a control can be judged missing only on a page read.
"""
from __future__ import annotations

import argparse
import ctypes
import importlib.util
import json
import os
import plistlib
import pwd
import re
import secrets
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
spec = importlib.util.spec_from_file_location("lkr", HERE / "look-keys-readback.py")
lkr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lkr)

# The current Settings > Machines enrollment key is paired with the legacy placement and Labs keys while older
# NIGHTLIES are still in the fleet. The Cloud Toggle experiment remains explicit for the full MVP journey.
SETTINGS = {"experiments.cloudToggle": True, "labs.autoCloud": True,
            "cloud.autoCloudEnroll": True, "cloud.autoCloud": True}
# The server's plan answer for this run (server_plan), for the failure line.
PLAN: dict = {}


def set_dotted(root: dict, key: str, value) -> None:
    *parents, leaf = key.split(".")
    node = root
    for part in parents:
        node = node.setdefault(part, {})
    node[leaf] = value


def nightly_commit(info: dict, build: str, source: str) -> str | None:
    commit = info.get("CMUXCommit") or info.get("CMUXGitSHA") or ""
    if (str(info.get("CFBundleVersion")) == build and re.fullmatch(r"[0-9a-f]{40}", source)
            and re.fullmatch(r"[0-9a-f]{7,40}", commit) and source.startswith(commit)):
        return commit
    return None


def prepare(app: Path, config: Path, out: Path, *, proof: str = "mvp", build: str = "", source: str = "") -> int:
    with open(app / "Contents" / "Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    bundle = info["CFBundleIdentifier"]
    if proof == "first-send-reconnect" and nightly_commit(info, build, source) is None:
        print("CMR FAIL rig: the app did not identify the requested NIGHTLY build and source")
        return 3
    config.mkdir(parents=True, exist_ok=True)
    if proof in ("mvp", "managed-first-send"):
        settings = config / "cmux-next.json"
        root = json.loads(settings.read_text()) if settings.is_file() and settings.read_text().strip() else {}
        settings_to_write = SETTINGS if proof == "mvp" else {"agentPane.newChatsIn": "cloud"}
        for key, value in settings_to_write.items():
            set_dotted(root, key, value)
        settings.write_text(json.dumps(root, indent=2) + "\n")
        print(f"CMR settings {' '.join(f'{k}={json.dumps(v)}' for k, v in settings_to_write.items())} in the copy's own cmux-next.json")
    sys.path.insert(0, str(ROOT / "scripts" / "ci"))
    import cmux_next_pair_e2e as e2e  # noqa: E402  (the Mac token store's path and format)
    # The copy's own file keychain, before its first launch. A fleet step runs with its own empty HOME, so the
    # copy (launched with that HOME) has no default keychain; its install key's first Keychain add, made with no
    # UI, then answered -25308 (errSecInteractionNotAllowed) and the Cloud machine list failed credential.mint_failed
    # (run 46226940184, NIGHTLY 4621784168701: "no Runs On control"). The pair rig met the same and keeps a
    # keychain of its own (RigKeychain); the readback takes it. A person's own shell (the account's HOME) keeps the
    # account's keychains, as before.
    isolated_home = Path.home().resolve() != Path(pwd.getpwuid(os.getuid()).pw_dir).resolve()
    if proof != "mvp" and (not isolated_home or not re.search(r"\.side[-.]", bundle)):
        print(f"CMR FAIL rig: {proof} needs a side copy in the step's own HOME")
        return 3
    if isolated_home:
        try:
            print(f"CMR keychain: {rig_keychain(e2e, app, bundle).start()}")
        except SystemExit as stop:
            print(f"CMR FAIL rig: keychain: {stop.code}")
            return 3
    try:
        session = e2e.signin_session()
        if session is None:
            if proof != "mvp":
                print("CMR FAIL rig: the display step did not deliver an agent session")
                return 3
            print("CMR sign-in: none (no CMUX_CI_SIGNIN_FILE); the copy runs signed out")
            return 0
        exe = info["CFBundleExecutable"]
        env = {k: v for k, v in os.environ.items() if k != "CMUX_CI_SIGNIN_FILE"}
        env.update({k: str(v) for k, v in (info.get("LSEnvironment") or {}).items()})
        # With an explicit state root, CloudConfiguration and the bundled CLI scope credentials to that root.
        # Else the app's FileManager home: CFFIXED_USER_HOME when set, the account's home otherwise. Never HOME:
        # Foundation ignores it, so a fleet step's HOME (which `open` hands the copy) held a session the copy
        # never read, and its device hub never started (screen-share-vs-pair app=nightly: signed_in false).
        state_root = env.get("CMUX_NEXT_STATE_ROOT", "").strip()
        fixed_home = env.get("CFFIXED_USER_HOME", "").strip()
        home = (state_root.rstrip("/") or "/") if state_root.startswith("/") else (
            fixed_home if fixed_home.startswith("/") else pwd.getpwuid(os.getuid()).pw_dir
        )
        store = e2e.mac_token_store(str(app), bundle, str(app / "Contents" / "MacOS" / exe), env, session["project"],
                                    home)
        e2e.write_mac_session(store, session["refresh_token"])
    except SystemExit as stop:
        print(f"CMR FAIL rig: sign-in: {stop.code}")
        return 3
    (out / "token-store-path").write_text(store + "\n")
    # The plan read names the app's team the way the app does (team_header), which needs the Stack project.
    (out / "stack-project").write_text(str(session["project"]) + "\n")
    print(f"CMR sign-in: the step's agent session in the copy's own token store ({session['email'].split('@')[-1]} account)")
    return 0


def rig_keychain(e2e, app: Path, bundle: str):
    """The copy's own keychain (cmux_next_pair_e2e.RigKeychain), in a folder next to the copy."""
    return e2e.RigKeychain(str(app), bundle=bundle, label="cloudmvp")


def keychain_end(app: Path) -> int:
    """The copy's keychain goes and the step HOME's search list and default come back (a no-op when prepare set
    none up); before the copy's folder is removed."""
    sys.path.insert(0, str(ROOT / "scripts" / "ci"))
    import cmux_next_pair_e2e as e2e  # noqa: E402
    try:
        with open(app / "Contents" / "Info.plist", "rb") as handle:
            bundle = plistlib.load(handle)["CFBundleIdentifier"]
    except (OSError, KeyError, plistlib.InvalidFileException):
        return 0  # no copy, so prepare never made its keychain
    return 0 if rig_keychain(e2e, app, bundle).end() else 1


BLOCKED = ["Sign In to Use Cloud", "Start Free Trial", "Set Up Cloud", "Cloud Hours Used Up", "Trial Ended",
           "Trials Full Today", "Could Not Move", "Paused While This Mac Slept"]
STARTS = ["Starting Here", "Cloud Ready", "Moving to Cloud", "In Cloud"]
PROMPTS = {"auto": ("Spell the word ocean backwards in capital letters. Reply with only that word.", "NAECO"),
           "cloud": ("Spell the word forest backwards in capital letters. Reply with only that word.", "TSEROF")}


UNSIGNED = False
# The copy under test (run): its app path and pid, for app_trust.
COPY: dict = {}


class ProductFailure(Exception):
    pass


class RigFailure(Exception):
    """The rig could not read the app (an empty accessibility tree, a CuaDriver error): exit 3, never a product verdict."""


# CuaDriver stops a get_window_state walk after timeout_ms of wall clock, 1000 ms unless told, and answers a partial
# tree (cmuxterm-hq docs/handbook/probe-reads-one-window.md); 8 s is the walk budget every other probe asks for.
WALK_TIMEOUT_MS = 8000
# A tree_markdown line: "- [12] AXButton "Runs On" ..." (the index only on rows CuaDriver can click). Run 46164486946
# (NIGHTLY 4614691423701) got an empty `elements` and every row from the markdown, the composer "- [N] AXTextArea" among
# them; dropping its [N] left nothing clickable, so it failed "no composer field in the tree" with the field on screen.
MARKDOWN_ROW = re.compile(r'^\s*- (?:\[(\d+)\] )?(AX\w+)((?: "[^"]*")*)(?: = "([^"]*)")?(?: \(([^)]*)\))?')
LAST_READ: dict = {}
CUA_DRIVER = None


def cua(tool: str, args: dict, timeout: float = 90) -> dict:
    if CUA_DRIVER is None:
        return lkr.cua(tool, args, timeout=timeout)
    CUA_DRIVER.timeout = timeout
    reply = CUA_DRIVER.call(tool, args)
    if reply.get("status") == "refused":
        raise RigFailure(f"the driver refused {tool}")
    return reply


def markdown_nodes(markdown: str, window_id) -> list:
    """The nodes of a tree_markdown answer: role and text, and the row's [N] as its element_index where CuaDriver gave
    one (that index is what its click takes); a row without [N] (page roots, static text) is never clickable."""
    found = []
    for line in markdown.splitlines():
        match = MARKDOWN_ROW.match(line)
        if match:
            words = [w for w in re.findall(r'"([^"]*)"', match.group(3)) if w.strip()]
            node = {"role": match.group(2), "label": " ".join(dict.fromkeys(words)), "_window": window_id,
                    "_markdown": True}
            if match.group(4):
                node["value"] = match.group(4)
            if match.group(5):
                node["description"] = match.group(5)
            if match.group(1) is not None:
                node["element_index"] = int(match.group(1))
            found.append(node)
    return found


def nodes(pid: int, window_id=None) -> list:
    """Every AX node of the copy's windows that names something (role plus any text), clickable or not, in tree order.
    What the read got (windows, nodes, CuaDriver's errors, a cut walk) is kept in LAST_READ for the outline."""
    found: list = []
    read: dict = {"windows": 0, "elements": 0, "markdown": 0, "errors": [], "truncated": []}

    def visit(node, window_id):
        if isinstance(node, dict):
            if "role" in node:
                found.append(dict(node, _window=window_id))
            for key, value in node.items():
                if isinstance(value, (dict, list)):
                    visit(value, window_id)
        elif isinstance(node, list):
            for value in node:
                visit(value, window_id)

    listed = cua("list_windows", {"pid": pid}) if window_id is None else {"windows": [{"window_id": window_id}]}
    if listed.get("error"):
        read["errors"].append(f"list_windows: {str(listed['error'])[:200]}")
    for window in listed.get("windows") or []:
        if not (isinstance(window, dict) and window.get("window_id") is not None):
            continue
        read["windows"] += 1
        state = cua("get_window_state", {"pid": pid, "window_id": window["window_id"], "include_screenshot": False,
                                         "include_accessibility_tree": True, "timeout_ms": WALK_TIMEOUT_MS,
                                         "max_depth": 120, "max_elements": 12000}, timeout=60)
        if isinstance(state.get("structuredContent"), dict):
            state = state["structuredContent"]
        if state.get("error"):
            read["errors"].append(f"window {window['window_id']}: {str(state['error'])[:200]}")
            continue
        markdown = state.get("tree_markdown") or state.get("markdown")
        rows = markdown_nodes(markdown, window["window_id"]) if isinstance(markdown, str) else []
        pending = state.get("nodes_pending")
        partial_elements_only = state.get("elements_complete") is False and not rows
        if state.get("truncated") or (isinstance(pending, int) and pending > 0) or partial_elements_only:
            read["truncated"].append(window["window_id"])
            read["cut_reason"] = ("truncated" if state.get("truncated") else
                                  "partial elements without Markdown" if partial_elements_only else f"{pending} pending")
        before = len(found)
        visit(state.get("elements") or [], window["window_id"])
        read["elements"] += len(found) - before
        structured = {(str(row.get("role")), text_of(row)) for row in found[before:]}
        indexed = {(str(row.get("role")), text_of(row)) for row in found[before:] if clickable(row)}
        extra = [row for row in rows if (row["role"], text_of(row)) not in (indexed if clickable(row) else structured)]
        found.extend(extra)
        read["markdown"] += len(extra)
        if window_id is not None and (snapshot_id := state.get("snapshot_id")):
            for row in found[before:]:
                if "element_token" not in row and "element_index" in row:
                    row["element_token"] = f"{snapshot_id}:{row['element_index']}"
    read["nodes"] = len(found)
    LAST_READ.clear()
    LAST_READ.update(read)
    return found


def read_note() -> str:
    r = LAST_READ
    return (f"{r.get('nodes', 0)} AX nodes in {r.get('windows', 0)} windows ({r.get('elements', 0)} indexed, "
            f"{r.get('markdown', 0)} from tree_markdown)" + (f"; cut walks in {r['truncated']}" if r.get("truncated") else "")
            + (f"; CuaDriver said: {' / '.join(r['errors'])[:400]}" if r.get("errors") else ""))


def require_tree(seen: list, where: str) -> None:
    """An empty tree is the rig's: the app's windows were not read (CEF pages build none without
    CMUX_NEXT_ACCESSIBILITY=1, a locked screen, a CuaDriver error), so nothing on them can be judged missing."""
    if not any(text_of(e) for e in seen):
        raise RigFailure(f"{where}: the accessibility read saw nothing ({read_note()})")


def texts(element: dict) -> list:
    return [str(element[k]).strip() for k in ("label", "title", "value", "description", "name", "help", "placeholder")
            if isinstance(element.get(k), (str, int, float)) and str(element[k]).strip()]


def text_of(element: dict) -> str:
    return " | ".join(dict.fromkeys(texts(element)))


def clickable(element: dict) -> bool:
    return "element_token" in element or "element_index" in element


def find(seen: list, match, role_has: str = "") -> dict | None:
    for element in seen:
        if clickable(element) and role_has.lower() in str(element.get("role", "")).lower() \
                and any(match(t) for t in texts(element)):
            return element
    return None


def press(pid: int, element: dict) -> dict:
    token = {"element_token": element["element_token"]} if "element_token" in element else {"element_index": element["element_index"]}
    return cua("click", {"pid": pid, "window_id": element["_window"], **token})


def window_id(pid: int):
    window = lkr.pick_window(windows_of(pid))
    return window.get("window_id") if window else None


def windows_of(pid: int) -> list:
    windows = cua("list_windows", {"pid": pid}).get("windows") or []
    return [w for w in windows if isinstance(w, dict) and w.get("window_id") is not None]


def dump(pid: int, folder: Path, name: str, seen: list | None = None) -> dict:
    """The step's shot and the AX outline it saw (outline-NAME.txt), so a miss shows what was on screen."""
    folder.mkdir(parents=True, exist_ok=True)
    seen = nodes(pid) if seen is None else seen
    rows = [f"{e.get('role')} | {text_of(e)}"[:160] for e in seen
            if text_of(e) and not str(e.get("role", "")).startswith("AXMenuBar")]
    (folder / f"outline-{name}.txt").write_text("\n".join(rows) + "\n")
    return {"shots": lkr.shoot(pid, folder, name), "outline": f"outline-{name}.txt", "rows": len(rows),
            "read": dict(LAST_READ)}


def blocked_label(seen: list) -> str | None:
    for element in seen:
        for t in texts(element):
            for label in BLOCKED:
                if t == label or t.startswith(label) or t.endswith(": " + label):
                    return f"{element.get('role')} '{t}'"
    return None


def has_text(seen: list, needle: str, exact: bool = False) -> str | None:
    for element in seen:
        for t in texts(element):
            if (t == needle) if exact else (needle in t):
                return t
    return None


def composer(seen: list) -> dict | None:
    fields = [e for e in seen if clickable(e) and any(r in str(e.get("role", "")) for r in ("AXTextArea", "AXTextField"))]
    for e in fields:
        if any("Type a question" in t or "Type / for commands" in t for t in texts(e)):
            return e
    return fields[-1] if fields else None


def new_tab_page(sock: str, pid: int, folder: str) -> dict:
    """A terminal on FOLDER, then the person's Cmd-N there: the New Tab page, which inherits the terminal's folder."""
    started = time.monotonic()
    made = lkr.rpc(sock, "action.run", {"action": "newTab", "cwd": folder, "focus": True}, timeout=30)
    time.sleep(3)
    windows = [window_brief(w) for w in windows_of(pid)]
    wid = window_id(pid)
    key = cua("hotkey", {"pid": pid, "window_id": wid, "keys": ["cmd", "n"]})
    page = lkr.wait_for(lambda: (lambda seen: seen if composer(seen) and has_text(seen, "Runs On") else None)(nodes(pid)), 40, step=1)
    if not page:
        page = lkr.wait_for(lambda: (lambda seen: seen if composer(seen) else None)(nodes(pid)), 10, step=1)
    return {"terminal": made, "cmd_n": key, "cmd_n_window": wid, "windows": windows,
            "new_tab_s": round(time.monotonic() - started, 1), "seen": page or nodes(pid)}


def window_brief(window: dict) -> dict:
    """What decides which window a key goes to: id, title, on screen, key, size."""
    bounds = window.get("bounds") or {}
    return {"id": window.get("window_id"), "title": str(window.get("title") or "")[:60],
            "on_screen": window.get("is_on_screen"), "key": window.get("is_key"),
            "size": [bounds.get("width"), bounds.get("height")]}


def windows_note(step: dict) -> str:
    return f"Cmd-N went to window {step.get('cmd_n_window')} of {step.get('windows')}"


def send_prompt(pid: int, seen: list, text: str) -> dict:
    field = composer(seen)
    if not field:
        raise ProductFailure("no composer field on the New Tab page")
    clicked = press(pid, field)
    time.sleep(0.5)
    typed = cua("type_text", {"text": text, "scope": "desktop"})
    time.sleep(0.3)
    sent_at = time.monotonic()
    key = cua("press_key", {"pid": pid, "key": "return"})
    return {"field": text_of(field)[:80], "click": clicked, "type": typed, "return": key, "sent_at": sent_at}


def first_reply(pid: int, answer: str, sent_at: float, seconds: float, starts: dict | None = None, *,
                window_id=None) -> dict:
    """Polls the tree until ANSWER shows (the prompt never contains it); records start states seen meanwhile."""
    last: list = []
    while time.monotonic() - sent_at < seconds:
        last = nodes(pid, window_id)
        if starts is not None:
            note_starts(last, starts, sent_at)
        if has_text(last, answer):
            observed_at = time.monotonic()
            return {"reply_s": round(observed_at - sent_at, 1), "seen": last, "observed_at": observed_at}
        blocked = blocked_label(last)
        if blocked:
            return {"reply_s": None, "blocked": blocked, "seen": last}
        time.sleep(0.5)
    return {"reply_s": None, "seen": last}


def note_starts(seen: list, starts: dict, t0: float) -> None:
    for label in STARTS:
        if label not in starts and (has_text(seen, label, exact=True) or has_text(seen, "Runs On: " + label, exact=True)):
            starts[label] = round(time.monotonic() - t0, 1)
    face = has_text(seen, "Runs On: ") or ""
    if face:
        starts.setdefault("_faces", [])
        if not starts["_faces"] or starts["_faces"][-1] != face:
            starts["_faces"].append(face)


def pick_runs_on(pid: int, seen: list, label: str) -> dict:
    radio = find(seen, lambda t: t == label, "radio") or find(seen, lambda t: t == label)
    if not radio:
        raise ProductFailure(f"no '{label}' choice in the Runs On control")
    reply = press(pid, radio)
    time.sleep(1)
    return {"picked": label, "role": radio.get("role"), "reply": reply}


# errSecInteractionNotAllowed: the keychain the copy's process reaches is locked in its session, so the call could only
# prompt (LoginKeychain.withoutUI turns the prompt into this status). Run 46226940184 on cmux11s: the install token mint
# answered keychain(-25308) and this script called the missing Runs On control a product failure.
KEYCHAIN_LOCKED_MARKS = ("-25308", "User interaction is not allowed")


def keychain_locked(gate: dict) -> str:
    """Why the gate is the rig's when the copy's Keychain was locked in its session (else empty).

    The step's own login keychain (`step_keychain` in the .sh) is made and unlocked before launch, so a -25308 here
    means the Mac's session refused it anyway: a person's Mac, unlocked at login, does not answer it."""
    text = json.dumps(gate.get("machines") or {}) + json.dumps(gate.get("auth") or {})
    if any(mark in text for mark in KEYCHAIN_LOCKED_MARKS):
        return ("the copy's Keychain is locked in its session (errSecInteractionNotAllowed, -25308), so it could not "
                "mint its install token: the display Mac's keychain, not the app")
    return ""


PLAN_LINE = re.compile(r"plan: (\S+) state=(\S+) pays=")


def plan_answer(pid: int | None, log: str | None = None) -> dict | None:
    """The app's last cloud.plan.get answer, from its own `app.cloud` log (CloudService.planRead): `plan: ID state=S
    pays=B`, or `plan read failed: WHY`. None when the build logs no state (one before it) or no read landed."""
    if log is None:
        if not pid:
            return None
        log = _run(["log", "show", "--last", "15m", "--style", "compact", "--info", "--predicate",
                    f'processID == {int(pid)} AND subsystem == "com.cmuxterm.app.next" AND category == "app.cloud"'],
                   timeout=90)
    plan = None
    for line in log.splitlines():
        if m := PLAN_LINE.search(line):
            plan = {"state": m.group(2), "id": None if m.group(1) == "unreadable" else m.group(1), "read_error": None}
        elif "plan read failed: " in line:
            plan = {"state": "unknown", "id": None, "read_error": line.split("plan read failed: ", 1)[1][:200]}
    return plan


def cloud_gate(sock: str) -> dict:
    """What the copy's Cloud account read when AutoCloud stayed off: signed in, machine list loaded, its error.

    The page asks cloud.plan.get only once the list loaded (AgentPaneCloudMachines+App.swift), so a list that
    never loaded leaves the plan unknown and AutoCloud off even on an active plan."""
    auth = lkr.rpc(sock, "auth.status", timeout=15)
    machines = lkr.rpc(sock, "cloud.machines", timeout=15)
    gate = {"auth": {k: auth.get(k) for k in ("signed_in", "restoring", "email", "team_id", "backend",
                                               "cloud_environment", "cloud_unavailable", "error")},
            "machines": {"loaded": machines.get("loaded"), "count": len(machines.get("machines") or []),
                         "last_error": machines.get("last_error"), "error": machines.get("error"),
                         # the app's own cloud.plan.get answer (its route, its team), not this script's imitation of it
                         "plan_id": machines.get("plan_id"), "plan_read_error": machines.get("plan_read_error")}}
    plan = plan_answer(COPY.get("pid"))
    gate["plan"] = plan
    if auth.get("error"):
        cause = f"auth.status did not answer ({auth['error']})"
    elif not auth.get("signed_in"):
        cause = "the app is not signed in to Cloud (" + ("restoring" if auth.get("restoring") else "signed out") + ")"
    elif auth.get("cloud_unavailable"):
        cause = f"Cloud is unavailable to the app: {auth['cloud_unavailable']}"
    elif machines.get("error"):
        cause = f"cloud.machines did not answer ({machines['error']})"
    elif not machines.get("loaded") or machines.get("last_error"):
        cause = ("the Cloud machine list never loaded, so the page never read the plan"
                 + (f" (last error: {machines['last_error']})" if machines.get("last_error") else ""))
    elif machines.get("plan_read_error"):
        cause = (f"signed in as {auth.get('email')} (team {auth.get('team_id')}) with the machine list loaded, but the app's "
                 f"own cloud.plan.get failed: {machines['plan_read_error']}")
    elif plan is None:
        cause = (f"signed in as {auth.get('email')} (team {auth.get('team_id')}) with the machine list loaded, so "
                 f"cloud.plan.get answered a plan that is not active for this team (the app holds plan_id {machines.get('plan_id')}; "
                 "this build logs no cloud.plan.get state, so a plan that is not active is assumed, not read)")
    elif plan.get("state") == "none":
        cause = (f"cloud.plan.get answered plan_state none (plan {plan.get('id')}) for team {auth.get('team_id')}: the "
                 "readback account's team holds no Cloud plan (a shared team's plan is its own record's, not the "
                 "account's), so AutoCloud stays off as designed")
        gate["rig"] = True
    elif plan.get("state") == "active":
        cause = (f"cloud.plan.get answered plan_state active (plan {plan.get('id')}) for team {auth.get('team_id')}, "
                 "yet the control is missing")
    else:
        cause = (f"cloud.plan.get answered plan_state {plan.get('state')} (plan {plan.get('id')}, read error "
                 f"{plan.get('read_error')}) for team {auth.get('team_id')}: not active, so AutoCloud stays off")
    if "Mac app connected" in str(machines.get("last_error") or ""):
        gate["app_trust"] = app_trust(COPY.get("app"), COPY.get("pid"))
        cause += f"; app trust: {trust_text(gate['app_trust'])}"
    gate["cause"] = cause
    print(f"CMR cloud gate: {json.dumps(gate)}", flush=True)
    return gate


STACK_TEAM_UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", re.I)


def team_header(project: str | None, team: str) -> str:
    """The x-cmux-team the app sends for its active team (cmux-cloud-config identity.rs team_header): a backend
    `team_` id as is, a Stack team UUID as its backend id, `team_` + sha256("stack-team:<project>:<uuid>")[:20]
    (backend domains/user.ts stackTeamIdFor). Run 46256755950 sent auth.status's raw Stack UUID and read the
    server's "x-cmux-team must name a team id" 403 as the page's refusal, which the app never sends."""
    import hashlib
    if project and STACK_TEAM_UUID.fullmatch(team):
        return "team_" + hashlib.sha256(f"stack-team:{project}:{team.lower()}".encode()).hexdigest()[:20]
    return team


def server_plan(sock: str, store: Path | None, project: str | None = None) -> dict:
    """The Cloud plan the server answers this copy's account, read-only: `POST {backend}/v1/read cloud.plan.get` with the
    access token the copy traded into its own token store (the op the page and CloudService.readPlan ask). The Runs On
    control mounts only on `plan_state` `active` (AgentPaneCloudPlan.swift, autoCloud.ts), so a run that misses it names
    the account's plan, not a guess. The token goes in no argv, log or artifact; only the plan fields are kept."""
    import urllib.error
    import urllib.request
    plan: dict = {"source": "cloud.plan.get"}
    try:
        auth = lkr.rpc(sock, "auth.status", timeout=15)
        backend = (auth.get("backend") or "").rstrip("/")
        plan["backend"] = backend or None
        token = json.loads(store.read_text() or "{}").get("accessToken") if store and store.is_file() else None
        if not backend or not token:
            plan["error"] = "no backend" if not backend else "no access token in the copy's token store"
            return plan
        teams = [auth.get("team_id"), None] if auth.get("team_id") else [None]
        for team in teams:
            headers = {"authorization": f"Bearer {token}", "content-type": "application/json"}
            if team:
                headers["x-cmux-team"] = team_header(project, team)
            request = urllib.request.Request(f"{backend}/v1/read", data=json.dumps({"op": "cloud.plan.get", "params": {}}).encode(),
                                             headers=headers, method="POST")
            try:
                with urllib.request.urlopen(request, timeout=20) as response:
                    body = json.loads(response.read() or b"{}")
                    plan["http"] = response.status
            except urllib.error.HTTPError as error:
                plan["http"] = error.code
                plan["error"] = error.read(300).decode("utf-8", "replace")
                if team:  # the app asks with its team (x-cmux-team); a refusal there is the one the page meets
                    plan["team_refused"] = {"team": team, "header": team_header(project, team), "http": error.code,
                                            "error": plan["error"]}
                continue
            value = body.get("value") if isinstance(body, dict) and "value" in body else body
            value = value if isinstance(value, dict) else {}
            plan.update({"team": team, "plan_state": value.get("plan_state"), "plan_id": value.get("plan_id"),
                         "max_size": value.get("max_size")})
            plan.pop("error", None)
            break
    except Exception as error:  # the plan line is evidence for the verdict, never the verdict
        plan["error"] = f"{type(error).__name__}: {error}"
    return plan


def plan_text(plan: dict) -> str:
    if plan.get("plan_state") is not None or plan.get("plan_id") is not None:
        text = f"{plan.get('plan_state')} (plan_id {plan.get('plan_id')}, max_size {plan.get('max_size')})"
        refused = plan.get("team_refused")
        if refused and plan.get("team") is None:  # active only without the team the app sends
            text += f" without a team; with team {refused['team']} the server answered HTTP {refused['http']}: {refused['error'][:200]}"
        return text
    return f"unread ({plan.get('error') or 'no plan_state in the reply'})"


_ORIG_SUBPROCESS_RUN = subprocess.run


def _ps_is_system() -> bool:
    ps_bin = shutil.which("ps")
    return ps_bin in ("/bin/ps", "/usr/bin/ps")


def _run(argv: list, timeout: float = 30) -> str:
    try:
        done = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return (done.stdout or "") + (done.stderr or "")
    except Exception as error:  # evidence only
        return f"{type(error).__name__}: {error}"


_ORIG_RUN = _run


def _proc_cmux_daemon_rows(proc: str = "/proc") -> list[str]:
    rows: list[str] = []
    try:
        with os.scandir(proc) as it:
            for entry in it:
                pid_s = entry.name
                if not pid_s.isdigit():
                    continue
                try:
                    cfd = os.open(f"{proc}/{pid_s}/cmdline", os.O_RDONLY)
                    try:
                        raw = os.read(cfd, 65536)
                    finally:
                        os.close(cfd)
                except OSError:
                    continue
                if not raw:
                    continue
                if b"cmux-tui" not in raw and b"/bin/cmux" not in raw:
                    continue
                cmd = raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", "replace").strip()
                if not ("cmux-tui" in cmd or "/bin/cmux " in cmd or cmd.endswith("/bin/cmux")):
                    continue
                ppid_s = "0"
                try:
                    sfd = os.open(f"{proc}/{pid_s}/stat", os.O_RDONLY)
                    try:
                        sraw = os.read(sfd, 4096)
                    finally:
                        os.close(sfd)
                    rparen = sraw.rfind(b")")
                    if rparen >= 0:
                        fields = sraw[rparen + 2:].split()
                        if len(fields) >= 2:
                            ppid_s = fields[1].decode("ascii", "replace")
                except OSError:
                    pass
                rows.append(f"{pid_s} {ppid_s} {cmd}")
    except OSError:
        return []
    return rows


def _cmux_daemon_ps_rows() -> list[str]:
    if sys.platform == "linux" and _run is _ORIG_RUN and subprocess.run is _ORIG_SUBPROCESS_RUN and _ps_is_system():
        return _proc_cmux_daemon_rows()
    ps = _run(["ps", "-axo", "pid=,ppid=,command="])
    return [line.strip() for line in ps.splitlines()
            if "cmux-tui" in line or "/bin/cmux " in line or line.rstrip().endswith("/bin/cmux")]


def team_of(path: Path) -> str:
    """The Team ID `codesign -dv` names for PATH: a team, "not set" (ad hoc or unsigned) or the error."""
    out = _run(["codesign", "-dv", str(path)])
    found = re.search(r"^TeamIdentifier=(.+)$", out, re.M)
    if found:
        return found.group(1).strip()
    if not path.exists():
        return "missing"
    return (out.strip().splitlines() or ["unread"])[-1][:160]


def app_trust(app: str | None, pid: int | None) -> dict:
    """Why the copy's daemon has no `credential` provider ("needs the cmux Mac app connected"): the app registers the
    family only on a connection the daemon verified (cmux-tui server/app_trust.rs). A team-signed daemon takes only a
    team code signature; an ad hoc app offers only its install key (FrontendInstallKeyStores.forApp), which only a
    daemon with no team takes. So: the Team ID of the copy's app and of its bundled daemon, the executable the running
    daemon of this copy was started from, and the app's own
    cloud.relay log lines (CloudCredentialProvider.register). Read-only; run 46228594848 failed with no such facts."""
    trust: dict = {}
    if not app:
        return {"error": "no copy app path"}
    bundle = Path(app)
    main = bundle / "Contents/MacOS"
    exes = sorted(p for p in main.iterdir() if p.is_file()) if main.is_dir() else []
    trust["app_team"] = team_of(exes[0]) if exes else "missing"
    daemon = bundle / "Contents/Resources/bin/cmux"
    trust["bundled_daemon_team"] = team_of(daemon)
    rows = _cmux_daemon_ps_rows()
    ours = [row for row in rows if str(bundle) in row]
    trust["daemons_of_copy"] = ours[:4]
    trust["other_daemons"] = len(rows) - len(ours)
    if not ours and rows:
        trust["other_daemon_sample"] = rows[:3]
    if pid:
        trust["app_pid"] = pid
        lines = _run(["log", "show", "--last", "10m", "--style", "compact", "--predicate",
                      f'processID == {int(pid)} AND subsystem == "com.cmuxterm.app.next" AND category == "cloud.relay"'], timeout=90)
        trust["relay_log"] = [line[-240:] for line in lines.splitlines() if "credential provider" in line][-6:]
    return trust


def trust_text(trust: dict) -> str:
    if trust.get("error"):
        return trust["error"]
    log = trust.get("relay_log") or []
    return (f"app team {trust.get('app_team')}, bundled daemon team {trust.get('bundled_daemon_team')}, "
            f"{len(trust.get('daemons_of_copy') or [])} daemon(s) from the copy ({trust.get('other_daemons')} other), "
            f"app relay log: {log[-1] if log else 'no credential provider line'}")


def step_chat(sock: str, pid: int, folder: str, out: Path, name: str, runs_on: str, starts: dict | None) -> dict:
    setup_started = time.monotonic()
    page = new_tab_page(sock, pid, folder)
    seen = page.pop("seen")
    step: dict = {"step": name, "runs_on": runs_on, **{k: v for k, v in page.items()}, **dump(pid, out / name, "01-new-tab", seen)}
    step["folder_shown"] = has_text(seen, Path(folder).name)
    step["agent_shown"] = has_text(seen, "Claude")
    require_tree(seen, f"{name}: the New Tab page")
    if not composer(seen):
        raise RigFailure(f"{name}: no composer field in the tree, so the New Tab page's controls were not read "
                         f"({read_note()}; {windows_note(step)})")
    blocked = blocked_label(seen)
    if blocked:
        raise ProductFailure(f"{name}: the New Tab page shows {blocked}")
    if not has_text(seen, "Runs On"):
        # The control mounts only where AutoCloud is on: cloud.autoCloud and a Cloud plan the server reads as active
        # (webviews/src/agent-session/acpmux/autoCloud.ts autoCloudOn, App.tsx newTabHybridShown). The page reads the
        # plan only signed in and after the machine list loads (AgentPaneCloudMachines+App.swift), so name which.
        gate = cloud_gate(sock)
        step["cloud_gate"] = gate
        locked = keychain_locked(gate)
        if locked:
            raise RigFailure(f"{name}: no Runs On control: {locked}; {gate['cause']}")
        plan = PLAN.get("read") or {}
        # No active plan for the account's team, from the server (server_plan) or the app's own read (cloud_gate):
        # AutoCloud stays off by design, so the rig's account is at fault, not the product.
        if gate.get("rig") or plan.get("plan_state") == "none":
            raise RigFailure(f"{name}: no Runs On control: the server reads the account's Cloud plan as "
                             f"{plan_text(plan)}; {gate['cause']}")
        raise ProductFailure(f"{name}: no Runs On control on the New Tab page with its composer read (cloudToggle and "
                             f"autoCloud on); the server reads the account's Cloud plan as {plan_text(plan)}; "
                             f"{gate['cause']}; {read_note()}")
    pick_started = time.monotonic()
    step["pick"] = pick_runs_on(pid, seen, runs_on)
    step["runs_on_s"] = round(time.monotonic() - pick_started, 1)
    step["setup_s"] = round(time.monotonic() - setup_started, 1)
    seen = nodes(pid)
    step.update(dump(pid, out / name, "02-picked", seen))
    blocked = blocked_label(seen)
    if blocked:
        raise ProductFailure(f"{name}: after {runs_on} the page shows {blocked}")
    prompt, answer = PROMPTS[name]
    sent = send_prompt(pid, seen, prompt)
    t0 = sent.pop("sent_at")
    step["send"] = sent
    step["_t0"] = t0
    reply = first_reply(pid, answer, t0, 300, starts)
    seen = reply.pop("seen")
    reply.pop("observed_at", None)
    step.update(reply)
    step["after_reply"] = dump(pid, out / name, "03-reply", seen)
    step["face_after_reply"] = has_text(seen, "Runs On: ") or has_text(seen, "Auto · ") or has_text(seen, "Where this chat runs")
    if reply.get("blocked"):
        raise ProductFailure(f"{name}: the chat shows {reply['blocked']}")
    return step


def step_move(pid: int, out: Path) -> dict:
    seen = nodes(pid)
    step: dict = {"step": "move", **dump(pid, out / "move", "01-before", seen)}
    step["face_before"] = has_text(seen, "Runs On: ") or has_text(seen, "Auto · ")
    step["pick"] = pick_runs_on(pid, seen, "Only in Cloud")
    t0 = time.monotonic()
    seen_moving: dict = {}
    moved = None
    while time.monotonic() - t0 < 600:
        seen = nodes(pid)
        note_starts(seen, seen_moving, t0)
        moved = has_text(seen, "Moved to Cloud")
        if moved and ("In Cloud" in seen_moving or has_text(seen, "Auto · Cloud") or has_text(seen, "Runs On: In Cloud")):
            break
        blocked = blocked_label(seen)
        if blocked:
            step.update(dump(pid, out / "move", "02-blocked", seen))
            raise ProductFailure(f"move: the chat shows {blocked}")
        time.sleep(1)
    step["moved_line"] = moved
    step["moved_s"] = round(time.monotonic() - t0, 1) if moved else None
    step["states"] = seen_moving
    step["after"] = dump(pid, out / "move", "02-moved", seen)
    undo = find(seen, lambda t: t == "Undo" or t.startswith("Undo"))
    step["undo_shown"] = text_of(undo) if undo else None
    if undo:
        step["undo_click"] = press(pid, undo)
        back = lkr.wait_for(lambda: (lambda s: s if (has_text(s, "Moved to This Mac") or has_text(s, "Moved to this Mac")
                                                     or has_text(s, "Moved to Local")) else None)(nodes(pid)), 300, step=1)
        step["undo_result"] = (has_text(back, "Moved to This Mac") or has_text(back, "Moved to this Mac")
                               or has_text(back, "Moved to Local")) if back else None
        step["after_undo"] = dump(pid, out / "move", "03-undo", back or None)
    return step


PLACE = "Where this chat runs"  # the running chat's Place chip (webviews place/PlaceControl.tsx, look "menu")


def place_face(seen: list) -> str | None:
    """The chip's face: Auto · This Mac / Auto · Cloud while AutoCloud is on, Local or Cloud while it is off."""
    return has_text(seen, "Auto · ") or has_text(seen, "Local", exact=True) or has_text(seen, "Cloud", exact=True)


def pick_place(pid: int, out: Path, name: str, label: str, on: bool) -> dict:
    """Opens the Place chip, picks LABEL (Local turns AutoCloud off for this chat, Auto turns it back on) and waits
    for the chip's face to say so: Auto · ... for on, no Auto · and Local for off."""
    seen = nodes(pid)
    chip = find(seen, lambda t: t == PLACE, "button") or find(seen, lambda t: t.startswith("Auto · "), "button") \
        or find(seen, lambda t: t == PLACE)
    if not chip:
        dump(pid, out / "toggle", f"{name}-no-chip", seen)
        raise ProductFailure(f"toggle {name}: no '{PLACE}' chip on the running chat (face {place_face(seen)})")
    step: dict = {"face_before": place_face(seen), "chip": text_of(chip)[:80], "open": press(pid, chip)}
    time.sleep(1)
    seen = nodes(pid)
    item = find(seen, lambda t: t == label, "menu") or find(seen, lambda t: t == label, "radio") \
        or find(seen, lambda t: t == label or t.startswith(label + " "))
    step.update(dump(pid, out / "toggle", f"{name}-menu", seen))
    if not item:
        cua("press_key", {"pid": pid, "key": "escape"})
        raise ProductFailure(f"toggle {name}: no '{label}' row in the Place menu")
    t0 = time.monotonic()
    step["pick"] = press(pid, item)
    done = (lambda s: has_text(s, "Auto · ")) if on else (lambda s: not has_text(s, "Auto · ") and has_text(s, "Local", exact=True))
    after = lkr.wait_for(lambda: (lambda s: s if done(s) else None)(nodes(pid)), 60, step=0.5)
    step["face_s"] = round(time.monotonic() - t0, 1) if after else None
    seen = after or nodes(pid)
    step["face_after"] = place_face(seen)
    step["after"] = dump(pid, out / "toggle", f"{name}-after", seen)
    blocked = blocked_label(seen)
    if blocked:
        raise ProductFailure(f"toggle {name}: the chat shows {blocked}")
    return step


def step_toggle(pid: int, out: Path) -> dict:
    """Leo: "remember we need to be able to toggle a chat on and off of autocloud". The running auto chat's chip set to
    Local (AutoCloud off), then back to Auto (on); each face read back."""
    step: dict = {"step": "toggle"}
    try:
        step["off"] = pick_place(pid, out, "off", "Local", on=False)
        step["on"] = pick_place(pid, out, "on", "Auto", on=True)
    except ProductFailure as failure:
        step["failure"] = str(failure)
    return step


# Leo, 2026-12 (agent moves its own chat): "but i didnt see an approval dialogue". A move the chat's own agent asks
# for runs (#73947, #75424); a consent refusal names the person or an approval no dialog shows.
CONSENT_REFUSAL = re.compile(r"only you can approve|not_own_chat|needs[-_ ]?(?:the[-_ ])?person|approv(?:e|al)"
                             r"|\"status\"\s*:\s*\"asked\"|\bstatus\W{0,4}asked\b", re.I)
# The chat's own tool-permission buttons (Bash), never a move approval: clicking one runs the agent's command.
TOOL_ALLOW = {"Allow", "Allow once", "Allow Once", "Always Allow", "Always allow", "Yes"}
AGENT_MOVE = {"cloud": ("Run this shell command exactly once: cmux chat move --on cloud --reason readback --json "
                        "Then quote its full output verbatim, and end your reply with the word readback spelled "
                        "backwards in capital letters.", "KCABDAER"),
              "local": ("Run this shell command exactly once: cmux chat move --on local --reason readback --json "
                        "Then quote its full output verbatim, and end your reply with the word local spelled "
                        "backwards in capital letters.", "LACOL")}


def agent_turn(pid: int, prompt: str, answer: str, seconds: float = 300) -> dict:
    """PROMPT typed into the running chat; the chat's own Bash permission allowed if asked; waits for ANSWER. The
    text the turn added (buttons it clicked and the prompt left out) is what the step judges."""
    seen = nodes(pid)
    before = {t for e in seen for t in texts(e)}
    turn: dict = {"send": send_prompt(pid, seen, prompt), "allowed": []}
    t0 = turn["send"].pop("sent_at")
    new: list = []
    while time.monotonic() - t0 < seconds:
        seen = nodes(pid)
        button = next((e for e in seen if clickable(e) and "button" in str(e.get("role", "")).lower()
                       and text_of(e) in TOOL_ALLOW and text_of(e) not in turn["allowed"]), None)
        if button:
            turn["allowed"].append(text_of(button))
            press(pid, button)
            time.sleep(1)
            continue
        new = [t for e in seen for t in texts(e) if t not in before and t not in TOOL_ALLOW and prompt[:40] not in t]
        if any(answer in t for t in new):
            break
        time.sleep(1)
    turn["reply_s"] = round(time.monotonic() - t0, 1) if any(answer in t for t in new) else None
    turn["text"] = "\n".join(dict.fromkeys(new))[:4000]
    turn["seen"] = seen
    return turn


def step_agent_move(pid: int, out: Path) -> dict:
    """The running chat's agent moves its own chat: `cmux chat move --on cloud` from its shell. PASS on any result
    without a consent refusal (a Cloud-side failure, such as no machine, is recorded and still passes); a chat that
    did move is moved back (--on local) so no Cloud machine is left."""
    step: dict = {"step": "agent-move"}
    try:
        turn = agent_turn(pid, *AGENT_MOVE["cloud"])
    except ProductFailure as failure:
        step.update({"ok": False, "status": None, "failure": str(failure)})
        return step
    seen = turn.pop("seen")
    text = turn["text"]
    step.update(turn)
    step.update(dump(pid, out / "agent-move", "agent-move", seen))
    refusal = CONSENT_REFUSAL.search(text)
    fields = dict(re.findall(r'"(status|code|error|reason|message|state)"\s*:\s*"([^"]{0,200})"', text))
    step["status"] = fields.get("status") or fields.get("code") or fields.get("error") or fields.get("state")
    step["fields"] = fields
    step["refusal"] = refusal.group(0) if refusal else None
    step["ok"] = refusal is None and bool(text.strip())
    moved = re.search(r'"moved"\s*:\s*true|"status"\s*:\s*"(?:moved|moving|ok|started)"|Moved to Cloud', text)
    step["moved"] = bool(moved)
    if moved:
        back = agent_turn(pid, *AGENT_MOVE["local"], seconds=600)
        back_seen = back.pop("seen")
        step["move_back"] = back
        step["move_back_shots"] = dump(pid, out / "agent-move", "agent-move-back", back_seen)
    return step


def verdict(name: str, ok: bool, detail: str) -> None:
    print(f"CMR {'PASS' if ok else 'FAIL'} {name}: {detail}", flush=True)


def click_control(pid: int, window_id, label: str, role: str = "") -> None:
    seen = []

    def control():
        nonlocal seen
        seen = nodes(pid, window_id)
        return find(seen, lambda text: text == label, role)

    item = lkr.wait_for(control, 30, step=0.5)
    if item is None:
        require_tree(seen, label)
        if LAST_READ.get("truncated"):
            raise RigFailure(f"the driver returned an incomplete tree while looking for {label} "
                             f"({len(seen)} AX nodes; {LAST_READ['cut_reason']})")
        if any(role.lower() in str(row.get("role", "")).lower() and label in texts(row) for row in seen):
            raise RigFailure(f"the driver showed {label} without a click target")
        markers = ("This Mac", "Other devices", "Cloud", "Sign in", "Upgrade")
        visible = [marker for marker in markers if has_text(seen, marker, exact=True)]
        raise ProductFailure(f"the composer never showed {label} ({len(seen)} AX nodes; markers: {visible})")
    result = press(pid, item)
    if result.get("error") or result.get("isError"):
        raise RigFailure(f"the driver could not click {label}")


def process_executable(pid: int) -> Path | None:
    # macOS libproc reads one PID. Do not enumerate or signal a worker's other daemons.
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
    executable = ctypes.create_string_buffer(4096)
    if libproc.proc_pidpath(pid, executable, len(executable)) <= 0:
        return None
    return Path(os.fsdecode(executable.value)).resolve()


def cloud_first_send(args, pid: int, sock: str, receipt: dict) -> None:
    """Verify one signed-in Cloud send, either through the picker or the managed default."""
    reconnect = args.proof == "first-send-reconnect"
    managed_first = args.proof == "managed-first-send"
    spec = importlib.util.spec_from_file_location("chat_move_readback", HERE / "chat-move-nightly-readback.py")
    move = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(move)
    app = Path(args.app).resolve()
    cli, env = move.cli_of(app, sock)
    bridge, bridge_env = move.bridge_of(cli, env)

    def cloud(*words, timeout=45):
        code, answer, raw = move.call(bridge, bridge_env, ["cloud", *words, "--json"], timeout=timeout)
        if code:
            error_code = move.error_of(answer, raw).get("code")
            raise RigFailure(f"Cloud {words[0]} failed (exit {code}, code {error_code})")
        return answer

    def cloud_rows(verb, field):
        answer = cloud(*verb)
        rows = answer.get(field)
        if not isinstance(rows, list):
            raise RigFailure(f"Cloud {verb[0]} did not return {field}")
        return rows

    folder = Path(args.folder).resolve()
    run_id = secrets.token_hex(8)
    target = None if managed_first else folder / f"cloud-folder-{run_id}"
    if target is not None:
        target.mkdir()
    prefix = f"CMUX-MANAGED-FIRST-{run_id}:" if managed_first else f"CMUX-FOLDER-{run_id}:"
    if managed_first:
        prompt = f"Reply with {prefix} immediately followed by OCEAN spelled backwards, on one line."
        expected = prefix + "NAECO"
    elif reconnect:
        marker = secrets.token_hex(16)
        (target / "readback.txt").write_text(marker + "\n")
        prompt = ("In your current working folder, read readback.txt. "
                  f"Reply with {prefix} immediately followed by the file contents, on one line.")
        expected = prefix + marker
    else:
        prompt = f"Reply with {prefix} immediately followed by OCEAN spelled backwards, on one line."
        expected = prefix + "NAECO"

    before = {row["thread_id"] for row in cloud_rows(("chats",), "chats")}
    proof = {"step": args.proof, "cleanup": "no send"}
    if managed_first:
        proof.update({"managed_default": True, "run_picker_opened": False, "folder_picker_opened": False,
                      "preselected_machine": None, "preselected_folder": None, "preselected_environment": None})
    else:
        proof["folder"] = target.name
    receipt["steps"].append(proof)
    # Seed a different starting folder so finding the target cannot pass on inheritance.
    made = lkr.rpc(sock, "action.run", {"action": "newTab", "cwd": str(folder), "focus": True}, timeout=15)
    wid = lkr.wait_for(lambda: window_id(pid), 20) if not made.get("error") else None
    if wid is None:
        raise RigFailure("the driver could not open a terminal in the isolated copy")
    setup_started = time.monotonic()
    key = cua("hotkey", {"pid": pid, "window_id": wid, "keys": ["cmd", "n"]}, timeout=15)
    if key.get("error") or key.get("isError"):
        raise RigFailure("the driver could not open New Tab")
    run_labels = ("Where should this chat run?:", "Computer:")
    cloud_labels = {label + " Cloud" for label in run_labels}

    def run_picker():
        return find(nodes(pid, wid), lambda text: text.startswith(run_labels), "button")

    if managed_first:
        def managed_composer():
            seen = nodes(pid, wid)
            require_tree(seen, "New Tab")
            picker_choice = find(seen, lambda text: text in {"Cloud", "This Mac", "AutoCloud", "Sandboxed"}, "radio")
            if picker_choice or has_text(seen, "Search folders or type a path", exact=True):
                raise ProductFailure("managed-first New Tab exposed a picker")
            if not any(cloud_label in texts(item) for item in seen for cloud_label in cloud_labels) or not composer(seen):
                return None
            return seen

        seen = lkr.wait_for(managed_composer, 35)
        if seen is None:
            raise ProductFailure("managed-first New Tab did not show the default Cloud composer")
        proof["new_tab_s"] = round(time.monotonic() - setup_started, 1)
        proof["runs_on"] = "Cloud"
        proof["cloud_default"] = True
    else:
        current = lkr.wait_for(run_picker, 35)
        if current is None:
            require_tree(nodes(pid, wid), "New Tab")
            raise ProductFailure("New Tab did not show the run picker")
        if not reconnect:
            proof["new_tab_s"] = round(time.monotonic() - setup_started, 1)
            known = {f"{label} {place}" for label in run_labels for place in ("This Mac", "Cloud", "AutoCloud", "Sandboxed")}
            proof["initial_run_picker"] = next((text for text in texts(current) if text in known), "Other")
        pick_started = time.monotonic()
        if not cloud_labels.intersection(texts(current)):
            selected = press(pid, current)
            if selected.get("error") or selected.get("isError"):
                raise RigFailure("the driver could not open the run picker")
            click_control(pid, wid, "Cloud")
        if not reconnect:
            confirmed = lkr.wait_for(lambda: cloud_labels.intersection(texts(run_picker() or {})), 25)
            if not confirmed:
                raise ProductFailure("the New Tab run picker did not switch to Cloud")
            cloud_confirmed_at = time.monotonic()
            proof["runs_on_s"] = round(cloud_confirmed_at - pick_started, 1)
            proof["runs_on"] = "Cloud"
        click_control(pid, wid, "Folder", "button")
        proof["folder_picker_opened"] = True
        click_control(pid, wid, "Search folders or type a path")
        typed = cua("type_text", {"text": str(target), "scope": "desktop"}, timeout=15)
        if typed.get("error") or typed.get("isError"):
            raise RigFailure("the driver could not type the folder path")
        click_control(pid, wid, f"Use {target}")

    def folder_is_visible(seen):
        for item in seen:
            fields = texts(item)
            if target.name in fields or f"Folder: {target.name}" in fields:
                return True
            if str(item.get("role", "")).lower() in ("button", "axbutton", "axpopupbutton") and (
                ("Folder" in fields and str(target) in fields) or f"Folder: {target}" in fields
            ):
                return True
        return False

    def redact(text):
        text = text.replace(str(target), "<target>").replace(str(folder), "<seed>").replace(target.name, "<target-name>")
        return re.sub(r"(?<![>\w])/(?:[^/\s]+/)+", "<path>/", text)[:120]

    def folder_controls(seen):
        # What the composer drew where the folder should be: the Folder button and any row with a path or the
        # folder's name. Runs 49053933893..49065691762 failed folder=False with nothing more to go on.
        shown = []
        for item in seen:
            fields = texts(item)
            button = str(item.get("role", "")).lower() in ("button", "axbutton", "axpopupbutton")
            if (button and any(f.startswith("Folder") for f in fields)) or any(
                    "/" in f or target.name in f for f in fields):
                shown.append([redact(f) for f in dict.fromkeys(fields)])
        return shown[:6]

    def outline_row(item):
        # The row as read, minus descriptions (an account's words sit there) and with the run's paths replaced.
        fields = [str(item[k]).strip() for k in ("label", "title", "value", "name", "help", "placeholder")
                  if isinstance(item.get(k), (str, int, float)) and str(item[k]).strip()]
        text = " | ".join(dict.fromkeys(fields))
        text = text.replace(str(target), "<target>").replace(str(folder), "<seed>").replace(target.name, "<target-name>")
        text = re.sub(r"[\w.+-]+@[\w-]+(?:\.[\w-]+)+", "<email>", text)
        text = re.sub(r"(?<![>\w])/(?:[^/\s]+/)+", "<path>/", text)
        return f"{item.get('role')} | {text}"[:200] if fields else ""

    def wait_for_folder(timeout, *, before_send):
        failure = RigFailure("no accessibility read for the Cloud folder")
        last_seen: list = []

        def picked():
            nonlocal failure, last_seen
            seen = nodes(pid, wid)
            if LAST_READ.get("truncated") or LAST_READ.get("errors") or not any(texts(item) for item in seen):
                failure = RigFailure(f"incomplete accessibility read for the Cloud folder ({len(seen)} AX nodes)")
                return None
            picker_open = bool(has_text(seen, "Search folders or type a path", exact=True))
            folder_visible = folder_is_visible(seen)
            cloud_selected = find(seen, cloud_labels.__contains__, "button") is not None
            if not picker_open and folder_visible and (cloud_selected or not before_send):
                return seen
            phase = "before send" if before_send else "after reply"
            proof["folder_shown"] = folder_controls(seen)
            last_seen = seen
            failure = ProductFailure(f"could not verify the Cloud folder {phase} ({len(seen)} AX nodes; "
                                     f"cloud={cloud_selected}, folder={folder_visible}, picker_open={picker_open})")
            return None

        selected = lkr.wait_for(picked, timeout, step=0.5)
        if not selected:
            if isinstance(failure, ProductFailure) and last_seen:
                # Runs 49061035355 and 49076594830 showed no Folder button after the pick; folder_shown alone could
                # not say what the composer drew instead. The whole outline goes in the report beside result.json.
                rows = [row for row in map(outline_row, last_seen) if row]
                Path(args.out).mkdir(parents=True, exist_ok=True)
                (Path(args.out) / "outline-folder-miss.txt").write_text("\n".join(rows) + "\n")
                proof["outline"] = "outline-folder-miss.txt"
            raise failure
        return selected

    if managed_first:
        proof["setup_s"] = round(time.monotonic() - setup_started, 1)
    else:
        seen = wait_for_folder(25, before_send=True)
        if reconnect:
            proof["folder_before_disconnect"] = True
        else:
            proof["setup_s"] = round(time.monotonic() - setup_started, 1)
            proof["folder_before_send"] = True
    field = composer(seen)
    if not field:
        raise ProductFailure("the New Tab composer disappeared after picking the folder")
    focus = press(pid, field)
    if focus.get("error") or focus.get("isError"):
        raise RigFailure("the driver could not focus the composer")
    typed = cua("type_text", {"text": prompt, "scope": "desktop"}, timeout=15)
    if typed.get("error") or typed.get("isError"):
        raise RigFailure("the driver could not type the first prompt")

    acpmux = app / "Contents/Resources/bin/acpmux"
    daemon_bins = {(acpmux.parent / name).resolve() for name in ("acpmux", "cmux")}

    def owned_daemon(status):
        candidate = status.get("pid")
        if type(candidate) is not int or candidate <= 1 or status.get("home") != bridge_env["ACPMUX_HOME"]:
            return None
        return candidate if process_executable(candidate) in daemon_bins else None

    if reconnect:
        code, status, _ = move.call(str(acpmux), bridge_env, ["--json", "daemon", "status"], timeout=10)
        daemon_pid = owned_daemon(status) if not code else None
        if daemon_pid is None:
            raise RigFailure("the New Tab daemon could not be verified as a process of the isolated app")
        os.kill(daemon_pid, signal.SIGKILL)
        if not lkr.wait_for(lambda: process_executable(daemon_pid) is None, 10, step=0.05):
            raise RigFailure("the isolated app's agent socket owner did not exit")
        disconnected_at = time.monotonic()
        proof["disconnected_daemon_pid"] = daemon_pid

    def started_chats():
        matches = []
        for row in cloud_rows(("chats",), "chats"):
            thread = row["thread_id"]
            if thread in before:
                continue
            events = cloud_rows(("events", thread), "events")
            sends = sum(event.get("t") == "user" and event.get("text") == prompt for event in events)
            if sends:
                matches.append((row, sends))
        return matches

    matches = None
    try:
        sent_at = time.monotonic()
        if reconnect:
            proof["disconnect_to_send_ms"] = round((sent_at - disconnected_at) * 1000)
        elif managed_first:
            proof["managed_default_to_send_s"] = round(sent_at - setup_started, 1)
        else:
            proof["cloud_selection_to_send_s"] = round(sent_at - cloud_confirmed_at, 1)
        proof["cleanup"] = "no matching Cloud chat found"
        sent = cua("press_key", {"pid": pid, "key": "return"}, timeout=15)
        if sent.get("error") or sent.get("isError"):
            raise RigFailure("the driver could not press Return on the New Tab composer")
        proof["ui_send_count"] = 1
        result = first_reply(pid, expected, sent_at, 480, window_id=wid)
        proof["reply_s"] = result["reply_s"]
        if result.get("blocked"):
            raise ProductFailure(f"the first Cloud chat shows {result['blocked']}")
        if not reconnect and "observed_at" in result:
            proof["new_tab_to_reply_s"] = round(result["observed_at"] - setup_started, 1)
        matches = started_chats()
        proof["cloud_prompt_count"] = sum(sends for _, sends in matches)
        if proof["cloud_prompt_count"] != 1:
            raise ProductFailure("Cloud did not record exactly one copy of the first prompt")
        chat, _ = matches[0]
        thread = chat["thread_id"]
        state = cloud("status", thread, "--wait", "30", timeout=45)
        proof.update({"thread_id": thread, "machine_id": chat.get("machine_id"),
                      "cloud_turn": state.get("state"), "cloud_reply_matches": state.get("reply", "").strip() == expected,
                      "server_placement_verified": bool(chat.get("machine_id"))})
        if proof["reply_s"] is None or not proof["cloud_reply_matches"] or not proof["machine_id"]:
            raise ProductFailure("the first Cloud reply did not match in the composer and the Cloud chat")
        if reconnect:
            proof["folder_readback"] = True
        if not managed_first:
            wait_for_folder(20, before_send=False)
            proof["folder_after_reply"] = True
        if reconnect:
            code, reconnected, _ = move.call(str(acpmux), bridge_env, ["--json", "daemon", "status"], timeout=10)
            new_pid = owned_daemon(reconnected) if not code else None
            if new_pid is None or new_pid == daemon_pid:
                raise ProductFailure("the isolated app's agent socket did not recover")
            proof["reconnected_daemon_pid"] = new_pid
    finally:
        try:
            if matches is None:
                matches = started_chats()
            for chat, _ in matches:
                # The unique prompt identifies this run's chat. The Cloud machine can be
                # reused by other chats on the automation account.
                deleted = cloud("chats", "delete", chat["thread_id"])
                if deleted.get("deleted") != [chat["thread_id"]] or deleted.get("failed"):
                    raise RigFailure("Cloud did not confirm removal of the proof chat")
            if matches:
                proof["cleanup"] = "proof chat deleted"
        except RigFailure as error:
            proof["cleanup"] = str(error)
    if proof["cleanup"] != "proof chat deleted":
        raise RigFailure("could not remove the proof chat")
    if managed_first:
        verdict("Managed Cloud start", True,
                f"default Cloud, Return to visible reply {proof['reply_s']} s, New Tab to visible reply {proof['new_tab_to_reply_s']} s")
    elif not reconnect:
        verdict("Cloud start", True,
                f"setup {proof['setup_s']} s (New Tab {proof['new_tab_s']} s, Cloud selection {proof['runs_on_s']} s), "
                f"Return to visible reply {proof['reply_s']} s, New Tab to visible reply {proof['new_tab_to_reply_s']} s")


def run(args) -> int:
    global CUA_DRIVER
    app, out = Path(args.app), Path(args.out)
    with open(app / "Contents" / "Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    pid = int(lkr.wait_for(lambda: Path(args.pid_file).is_file() and Path(args.pid_file).read_text().strip(), 60) or 0)
    COPY.update({"app": args.app, "pid": pid})
    receipt: dict = {"dmg": args.dmg, "app_version": info.get("CFBundleVersion"),
                     "app_short_version": info.get("CFBundleShortVersionString"), "app_commit": info.get("CMUXCommit"),
                     "steps": []}
    status = 0
    cloud_v2 = args.proof != "mvp"
    try:
        if cloud_v2:
            receipt["proof"] = args.proof
            commit = info.get("CMUXCommit") or info.get("CMUXGitSHA") or ""
            if not re.fullmatch(r"[0-9a-f]{7,40}", commit) or (
                args.build and str(info.get("CFBundleVersion")) != args.build
            ):
                raise RigFailure("the app did not identify the requested NIGHTLY")
            if args.source:
                if nightly_commit(info, args.build, args.source) is None:
                    raise RigFailure("the app did not identify the requested NIGHTLY build and source")
                receipt["expected_source"] = args.source
            receipt["app_commit"] = commit
        if cloud_v2:
            named = args.control_socket
            sock = lkr.wait_for(lambda: named if lkr.rpc(named, "system.identify", timeout=5).get("pid") == pid else None,
                                120, step=0.5) if pid and named else None
            if not sock:
                raise RigFailure("the isolated copy's control socket did not identify its app")
        else:
            sock = lkr.wait_for(lambda: lkr.control_socket(pid, args.control_socket), 120, step=0.5) if pid else None
        if not sock:
            print("CMR FAIL rig: the copy's control socket never answered")
            receipt["error"] = "no control socket"
            return 3
        time.sleep(4)  # the first window settles
        if not cloud_v2:
            launch = {"step": "launch", **dump(pid, out / "launch", "00-start")}
            receipt["steps"].append(launch)
            print(f"CMR launch: {read_note()}", flush=True)
            if not launch["rows"]:
                time.sleep(6)
                launch.update(dump(pid, out / "launch", "00-start"))
                require_tree(nodes(pid), "launch")

        global UNSIGNED
        path_file = out / "token-store-path"
        if not path_file.is_file():
            if cloud_v2:
                raise RigFailure("the worker did not deliver the automation session")
            UNSIGNED = True
            receipt["signed_in"] = False
            receipt["steps"].append({"step": "sign-in", "ok": None, "skipped": "no CMUX_CI_SIGNIN_FILE"})
            print("CMR SKIP sign-in: no session from the submitter; the copy runs signed out", flush=True)
        else:
            store = Path(path_file.read_text().strip())
            refreshed = lkr.wait_for(lambda: store.is_file() and "accessToken" in json.loads(store.read_text() or "{}"), 60, step=1)
            receipt["steps"].append({"step": "sign-in", "ok": bool(refreshed)})
            verdict("sign-in", bool(refreshed), "the copy holds an access token for the step's agent session"
                    if refreshed else "no access token in the copy's token store after 60 s")
            if not refreshed:
                raise ProductFailure("sign-in: the copy did not trade the refresh token")

        if cloud_v2:
            receipt["signed_in"] = True
            binary = lkr.cua_binary()
            if not binary:
                raise RigFailure("the display worker has no CuaDriver")
            # Keep the accessibility snapshot and the indexed click in one driver process.
            spec = importlib.util.spec_from_file_location("tab_readback", HERE / "tab-readback.py")
            tab_readback = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(tab_readback)
            try:
                CUA_DRIVER = tab_readback.McpSession(binary)
            except (OSError, RuntimeError) as error:
                raise RigFailure("could not start the persistent CuaDriver session") from error
            cloud_first_send(args, pid, sock, receipt)
            return 0

        read = {key: lkr.read_key(sock, key) for key in SETTINGS}
        ok = all(lkr.same(read[k], v) for k, v in SETTINGS.items())
        receipt["steps"].append({"step": "settings", "ok": ok, "read": read})
        verdict("settings", ok, " ".join(f"{k}={json.dumps(v)}" for k, v in read.items()))
        if not ok:
            raise ProductFailure("settings: the keys did not read back on")

        # The plan before the auto check: every "no Runs On" then says whether the account or the app is at fault.
        project_file = out / "stack-project"
        project = project_file.read_text().strip() if project_file.is_file() else None
        plan = server_plan(sock, None if UNSIGNED else Path((out / "token-store-path").read_text().strip()), project)
        PLAN["read"] = plan
        receipt["cloud_plan"] = {k: v for k, v in plan.items() if k != "backend"}
        print(f"CMR plan {plan_text(plan)} (source {plan['source']} at {plan.get('backend')}, team {plan.get('team')})", flush=True)

        auto = step_chat(sock, pid, args.folder, out, "auto", "Hybrid", None)
        auto.pop("_t0", None)
        receipt["steps"].append(auto)
        ok = auto.get("reply_s") is not None
        verdict("auto chat", ok,
                f"setup {auto.get('setup_s')} s (new tab {auto.get('new_tab_s')} s, Runs On {auto.get('runs_on_s')} s); "
                f"submit-to-first-reply {auto.get('reply_s')} s; control after reply: {auto.get('face_after_reply')}"
                f"; folder shown: {bool(auto.get('folder_shown'))}; agent: {auto.get('agent_shown')}")
        if not ok:
            raise ProductFailure("auto chat: no reply in 300 s")

        toggle = step_toggle(pid, out)
        receipt["steps"].append(toggle)
        for side in ("off", "on"):
            got = toggle.get(side) or {}
            verdict(f"autocloud {side}", got.get("face_s") is not None,
                    f"face {got.get('face_before')} -> {got.get('face_after')} in {got.get('face_s')} s"
                    + (f"; {toggle['failure']}" if toggle.get("failure") and not got.get("face_s") else ""))
        toggle_ok = all((toggle.get(side) or {}).get("face_s") is not None for side in ("off", "on"))

        agent_move = step_agent_move(pid, out)
        receipt["steps"].append(agent_move)
        verdict("agent-move", bool(agent_move.get("ok")),
                f"status {agent_move.get('status')}; refusal {agent_move.get('refusal')}; moved {agent_move.get('moved')}"
                f"; reply {agent_move.get('reply_s')} s; allowed {agent_move.get('allowed')}"
                f"; {agent_move.get('failure') or json.dumps(agent_move.get('fields'))[:300]}"
                + (f"; back {(agent_move.get('move_back') or {}).get('reply_s')} s" if agent_move.get("moved") else ""))
        toggle_ok = toggle_ok and bool(agent_move.get("ok"))

        move = step_move(pid, out)
        receipt["steps"].append(move)
        ok = bool(move.get("moved_line"))
        verdict("move Only in Cloud", ok, f"'{move.get('moved_line')}' after {move.get('moved_s')} s; states {move.get('states')}")
        verdict("undo", bool(move.get("undo_shown")) and bool(move.get("undo_result")),
                f"shown: {move.get('undo_shown')}; result: {move.get('undo_result')}")
        if not ok:
            raise ProductFailure("move: no Moved to Cloud line in 600 s")

        starts: dict = {}
        cloud = step_chat(sock, pid, args.folder, out, "cloud", "Only in Cloud", starts)
        t0 = cloud.pop("_t0")
        while "In Cloud" not in starts and time.monotonic() - t0 < 900:  # the move may land after the reply
            seen = nodes(pid)
            note_starts(seen, starts, t0)
            if blocked_label(seen):
                break
            time.sleep(1)
        cloud["states"] = starts
        cloud["after_states"] = dump(pid, out / "cloud", "04-states")
        receipt["steps"].append(cloud)
        verdict("cloud chat", cloud.get("reply_s") is not None,
                f"setup {cloud.get('setup_s')} s (new tab {cloud.get('new_tab_s')} s, Runs On {cloud.get('runs_on_s')} s); "
                f"submit-to-first-reply {cloud.get('reply_s')} s")
        order = [s for s in STARTS if s in starts]
        verdict("cloud states", order == STARTS, (" -> ".join(f"{s} @{starts[s]} s" for s in order) or "none seen")
                + f"; faces {starts.get('_faces')}")
        if cloud.get("reply_s") is None or "In Cloud" not in starts:
            status = 1
        if not (move.get("undo_shown") and move.get("undo_result")):
            status = 1
        if not toggle_ok:
            status = 1
    except ProductFailure as failure:
        if UNSIGNED and "Sign In to Use Cloud" in str(failure):
            print(f"CMR STOP rig: signed out, as expected without a session: {failure}", flush=True)
            receipt["rig_stop"] = str(failure)
            try:
                receipt["steps"].append({"step": "signed-out-gate", **dump(pid, out / "failure", "00-signed-out")})
            except Exception as error:
                receipt["failure_dump_error"] = str(error)
            status = 3
            return status
        print(f"CMR FAIL product: {failure}", flush=True)
        receipt["product_failure"] = str(failure)
        try:
            if not cloud_v2:
                receipt["steps"].append({"step": "failure", **dump(pid, out / "failure", "00-failure")})
        except Exception as error:  # the failure stands; the shot is a bonus
            receipt["failure_dump_error"] = str(error)
        status = 1
    except RigFailure as failure:
        print(f"CMR FAIL rig: {failure}", flush=True)
        receipt["rig_error"] = str(failure)
        try:
            if not cloud_v2:
                receipt["steps"].append({"step": "rig-failure", **dump(pid, out / "failure", "00-rig")})
        except Exception as error:
            receipt["failure_dump_error"] = str(error)
        status = 3
    except Exception as error:
        detail = type(error).__name__ if cloud_v2 else f"{type(error).__name__}: {error}"
        print(f"CMR FAIL rig: {detail}", flush=True)
        receipt["rig_error"] = detail
        status = 3
    finally:
        if CUA_DRIVER is not None:
            CUA_DRIVER.close()
            CUA_DRIVER = None
        receipt["status"] = status
        (out / "result.json").write_text(json.dumps(receipt, indent=2, default=str))
        print("CLOUD_MVP_READBACK " + json.dumps({k: v for k, v in receipt.items() if k != "steps"}
                                                 | {"steps": [s.get("step") for s in receipt["steps"]]}, default=str), flush=True)
    return status


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["prepare", "run", "keychain-end"])
    parser.add_argument("--app", required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--pid-file")
    parser.add_argument("--control-socket")
    parser.add_argument("--folder")
    parser.add_argument("--dmg", default="")
    parser.add_argument("--build", default="")
    parser.add_argument("--source", default="")
    parser.add_argument("--proof", choices=["mvp", "first-send-reconnect", "cloud-start-timing", "managed-first-send"], default="mvp")
    args = parser.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    if args.mode == "prepare":
        return prepare(Path(args.app), Path(args.config), out, proof=args.proof, build=args.build, source=args.source)
    if args.mode == "keychain-end":
        return keychain_end(Path(args.app))
    return run(args)


if __name__ == "__main__":
    raise SystemExit(main())
