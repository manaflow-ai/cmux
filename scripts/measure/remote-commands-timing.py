#!/usr/bin/env python3
"""Seconds from viewing a machine to a command's output, through Screen Sharing's More menu (cmux#67638).

Leo, 2026-11-29: "oh and we should be able to just send commands to the remote machine by default, mac or
linux or windows". Run by .github/workflows/screen-share-remote-commands-timing.yml's viewer job on an
ephemeral macOS VM, against a tagged DEV app of the commit under test that `reload.sh --auth-profile agent
--credentials-file FILE` built (the staging agent account, read by the app at launch, never here).

  remote-commands-timing.py --app APP --tag TAG --target NAME --ssax DRIVER --runs 5 --out DIR
                            [--wait-online-s 900] [--done-command]

1. Launch the app on its own socket, signed in (cloud-chat-proof.py's launch: `open -W -g -n` with
   CMUX_NEXT_SOCKET_PATH, CMUX_AUTH_CREDENTIALS_FILE and CMUX_DEV_AUTH_PROFILE=agent through --env).
2. Wait for TARGET (a machine joined to the same account by the workflow's other job) to be listed online.
3. Open it in Full Control (`cmux tab new-mac-screen --device TARGET --scope full --autoconnect`) and wait
   for the viewer's More button (`macScreen.more`): viewing.
4. Run Command, RUNS times: t0 is the click on More; then More › Run Command on TARGET… (an AX press),
   the command typed into the cmux dialog and Run pressed (`debug.dialog`, the same center path a click
   takes); t1 is the moment the new terminal on TARGET shows the command's output
   (`cmux terminal ID screen wait --pattern`). The command prints a marker only its output can contain.
5. Open Terminal, RUNS times: t0 the click on More; t1 the new terminal's first prompt.
6. With --done-command, one last Run Command touches the target's done marker, so its hold ends at once.
Each opened workspace is closed after its sample. Writes DIR/results.json and DIR/summary.md (p50/p95 per
action, every sample's seconds and what stopped a failed one). Prints nothing secret: no address, no token.
Exit 0 when every sample passed, 1 when any failed, 2 for a refused invocation, 3 when setup failed.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "cmux-next"))
from app_launch_env import launch_env  # noqa: E402  (cloud-chat-proof.py's launch environment)

NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$")
RUN_DIALOG = "cmux.dialog.macScreen.runCommand"
REFUSED_DIALOG = "cmux.dialog.viewedTerminal.refused"


def parse() -> argparse.Namespace:
    p = argparse.ArgumentParser()
    p.add_argument("--app", required=True)
    p.add_argument("--tag", required=True)
    p.add_argument("--target", required=True, help="the joined machine's name, as `cmux device list` shows it")
    p.add_argument("--ssax", required=True, help="scripts/measure/screen-share-ax-walk.swift, compiled")
    p.add_argument("--runs", type=int, default=5)
    p.add_argument("--out", required=True)
    p.add_argument("--wait-online-s", type=int, default=900)
    p.add_argument("--done-command", action="store_true")
    a = p.parse_args()
    if not NAME.match(a.target) or not NAME.match(a.tag) or not 1 <= a.runs <= 20:
        print("refused: --target and --tag are plain names, --runs 1..20", file=sys.stderr)
        sys.exit(2)
    return a


ARGS = parse()
OUT = Path(ARGS.out)
OUT.mkdir(parents=True, exist_ok=True)
APP = str(Path(ARGS.app).resolve())
CLI = str(Path(APP, "Contents", "Resources", "bin", "cmux"))
SOCKET = f"/tmp/cmux-debug-{ARGS.tag}.sock"
ENV = {**os.environ, "CMUX_SOCKET_PATH": SOCKET, "CMUX_NEXT_SOCKET_PATH": SOCKET}
with open(Path(APP, "Contents", "Info.plist"), "rb") as handle:
    _plist = plistlib.load(handle)
    BUNDLE = _plist["CFBundleIdentifier"]
    BUNDLE_EXE = _plist.get("CFBundleExecutable")
LOG = open(OUT / "driver.log", "a", encoding="utf-8")
RESULTS: dict = {"target": ARGS.target, "runs": ARGS.runs, "bundle": BUNDLE, "steps": [], "samples": []}


def say(line: str) -> None:
    stamp = time.strftime("%H:%M:%S", time.gmtime())
    print(f"RCT {line}", flush=True)
    LOG.write(f"{stamp} {line}\n")
    LOG.flush()


def run(argv: list[str], timeout: float = 60) -> tuple[int, str, str]:
    try:
        done = subprocess.run(argv, env=ENV, capture_output=True, text=True, timeout=timeout)
        LOG.write(f"$ {' '.join(argv[:6])} -> {done.returncode}\n{done.stdout[-2000:]}{done.stderr[-1000:]}\n")
        return done.returncode, done.stdout, done.stderr
    except subprocess.TimeoutExpired:
        return 124, "", f"timed out after {timeout}s"


def cmux(*words: str, timeout: float = 60) -> tuple[int, str, str]:
    return run([CLI, *words], timeout)


def ssax(*words: str, timeout: float = 30) -> tuple[int, str, str]:
    return run([ARGS.ssax, BUNDLE, *words], timeout)


def as_json(text: str):
    for line in reversed(text.strip().splitlines()):
        try:
            return json.loads(line)
        except ValueError:
            continue
    try:
        return json.loads(text)
    except ValueError:
        return None


def as_table(text: str) -> dict:
    """A `key  value` table (`cmux app call debug.device_hub '{"action":"state"}'` prints one; its devices
    and tabs values are JSON), as a dict; a JSON object answer as is. Run 46546421017 read this table as
    JSON and kept nothing of the hub's devices or its last error."""
    whole = as_json(text)
    if isinstance(whole, dict):
        return whole
    table: dict = {}
    for line in text.splitlines():
        parts = line.strip().split(None, 1)
        if not parts or not re.fullmatch(r"[a-z_][a-z0-9_]*", parts[0]):
            continue
        value = parts[1].strip() if len(parts) > 1 else ""
        try:
            table[parts[0]] = json.loads(value)
        except ValueError:
            table[parts[0]] = value
    return table


def call(method: str, params: dict, timeout: float = 30):
    # --json: without it `app call` prints a table, so every parsed answer here was None (run 46546421017's
    # debug.device_hub read came back empty, and debug.dialog's list would have too).
    code, out, _ = cmux("--json", "app", "call", method, json.dumps(params), timeout=timeout)
    return as_json(out) if code == 0 else None


def step(name: str, ok: bool, **extra) -> None:
    RESULTS["steps"].append({"step": name, "ok": ok, **extra})
    say(f"step {name} {'ok' if ok else 'FAIL'} {json.dumps(extra, sort_keys=True)[:300]}")


def finish(code: int) -> None:
    RESULTS["summary"] = summarize()
    (OUT / "results.json").write_text(json.dumps(RESULTS, indent=2, sort_keys=True))
    (OUT / "summary.md").write_text(markdown())
    # Sign the staging account out of this app before it quits (the workflow's cleanup asks for it).
    code_out, _, _ = cmux("app", "call", "action.run",
                          json.dumps({"action": "palette.auth.signOut", "args": {}, "origin": "script"}), timeout=60)
    say(f"sign out: {'ok' if code_out == 0 else f'exit {code_out}'}")
    cmux("app", "call", "debug.quit", "{}", timeout=20)
    sys.exit(code)


def terminals() -> set[str]:
    code, out, _ = cmux("terminal", "list", "--json", timeout=30)
    rows = as_json(out) if code == 0 else None
    return {row["id"] for row in rows or [] if isinstance(row, dict) and isinstance(row.get("id"), str)}


def new_terminal(before: set[str], deadline: float) -> str | None:
    while time.monotonic() < deadline:
        fresh = sorted(terminals() - before)
        if fresh:
            return fresh[0]
        time.sleep(0.1)
    return None


def dialogs() -> list[dict]:
    value = call("debug.dialog", {})
    rows = value.get("dialogs") if isinstance(value, dict) else value
    return [row for row in rows or [] if isinstance(row, dict)]


def wait_dialog(identifier: str, deadline: float) -> dict | None:
    while time.monotonic() < deadline:
        for row in dialogs():
            if identifier in (row.get("identifier"), row.get("id")):
                return row
        time.sleep(0.05)
    return None


def refused() -> str | None:
    for row in dialogs():
        if REFUSED_DIALOG in (row.get("identifier"), row.get("id")):
            lines = row.get("lines") or []
            call("debug.dialog", {"id": row.get("id"), "press": "ok"})
            return " ".join(str(x) for x in lines)[:240]
    return None


def reveal_bar() -> bool:
    """Click the viewer's Show Toolbar handle (`macScreen.toolbarHandle`), which a hidden top bar leaves at the pane's
    top center (cmux#67606), so More is on screen again. False when there is no handle (the bar is already shown)."""
    code, _, _ = ssax("click", "macScreen.toolbarHandle", timeout=10)
    if code == 0:
        time.sleep(0.4)  # the bar's fade-in, before More can be pressed
    return code == 0


def wait_for_more(seconds: float) -> tuple[int, str]:
    """Wait for More, revealing a hidden bar between short waits: a live viewer may hide its bar before the first
    wait reads it (the handle is the only control left on screen then)."""
    deadline = time.monotonic() + seconds
    code, waited = 1, ""
    while time.monotonic() < deadline:
        code, waited, _ = ssax("wait", "macScreen.more", "10", timeout=30)
        if code == 0:
            break
        reveal_bar()
    return code, waited


def open_menu_item(label: str) -> str | None:
    """Click More, then press LABEL in its menu. None when done, else what stopped it."""
    code, _, err = ssax("click", "macScreen.more")
    if code != 0:
        # The live viewer's bar hides behind its handle after a few idle seconds (cmux#67606): bring it back the
        # way a person does, then click More.
        reveal_bar()
        code, _, err = ssax("click", "macScreen.more")
    if code != 0:
        return f"click More: {err.strip()[:160]}"
    for _ in range(40):
        code, _, err = ssax("menuitem", label, timeout=10)
        if code == 0:
            return None
        time.sleep(0.05)
    ssax("key", "escape")
    return f"menu item {label!r}: {err.strip()[:160]}"


def close_workspace_of(terminal: str) -> None:
    # The opened workspace's one tab (`terminal show` names the tab, not the workspace); closing it ends the
    # remote terminal, so the next sample starts from the viewer alone.
    code, out, _ = cmux("terminal", terminal, "show", "--json", timeout=20)
    tab = (as_json(out) or {}).get("tab_id") if code == 0 else None
    if isinstance(tab, str) and tab:
        cmux("tab", tab, "close", timeout=20)
    else:
        cmux("terminal", terminal, "close", timeout=20)


def sample_run(i: int) -> dict:
    marker = f"RCT-{i}-done"
    # printf's format and argument hold the marker in two parts, so only the output line matches the pattern.
    line = f"printf 'RCT%s\\n' '-{i}-done'; echo {i} >> \"$HOME/.remote-commands-timing-marks\""
    before = terminals()
    t0 = time.monotonic()
    stop = open_menu_item("macScreen.runCommand")
    if stop:
        return {"action": "run_command", "i": i, "ok": False, "stop": stop}
    dialog = wait_dialog(RUN_DIALOG, t0 + 15)
    if not dialog:
        return {"action": "run_command", "i": i, "ok": False, "stop": "no Run Command dialog"}
    t_dialog = time.monotonic()
    call("debug.dialog", {"id": dialog.get("id"), "set": {"command": line}})
    call("debug.dialog", {"id": dialog.get("id"), "press": "run"})
    t_typed = time.monotonic()
    terminal = new_terminal(before, t0 + 90)
    if not terminal:
        why = refused() or "no new terminal within 90 s"
        return {"action": "run_command", "i": i, "ok": False, "stop": why}
    t_terminal = time.monotonic()
    code, _, err = cmux("terminal", terminal, "screen", "wait", "--pattern", re.escape(marker), "--timeout-ms", "60000",
                        timeout=75)
    t1 = time.monotonic()
    close_workspace_of(terminal)
    if code != 0:
        return {"action": "run_command", "i": i, "ok": False, "stop": f"no output: {err.strip()[:160]}"}
    return {"action": "run_command", "i": i, "ok": True, "seconds": round(t1 - t0, 3),
            "menu_to_dialog_s": round(t_dialog - t0, 3), "typed_to_terminal_s": round(t_terminal - t_typed, 3),
            "terminal_to_output_s": round(t1 - t_terminal, 3)}


def sample_open(i: int) -> dict:
    before = terminals()
    t0 = time.monotonic()
    stop = open_menu_item("macScreen.openTerminal")
    if stop:
        return {"action": "open_terminal", "i": i, "ok": False, "stop": stop}
    terminal = new_terminal(before, t0 + 90)
    if not terminal:
        return {"action": "open_terminal", "i": i, "ok": False, "stop": refused() or "no new terminal within 90 s"}
    t_terminal = time.monotonic()
    code, _, err = cmux("terminal", terminal, "wait", "--until", "prompt", "--timeout", "60s", timeout=75)
    t1 = time.monotonic()
    close_workspace_of(terminal)
    if code != 0:
        return {"action": "open_terminal", "i": i, "ok": False, "stop": f"no prompt: {err.strip()[:160]}"}
    return {"action": "open_terminal", "i": i, "ok": True, "seconds": round(t1 - t0, 3),
            "menu_to_terminal_s": round(t_terminal - t0, 3), "terminal_to_prompt_s": round(t1 - t_terminal, 3)}


def pct(values: list[float], q: float) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    # Nearest rank: p95 of 5 samples is the slowest one.
    return ordered[min(len(ordered) - 1, max(0, int(-(-q * len(ordered) // 1)) - 1))]


def summarize() -> dict:
    out = {}
    for action in ("run_command", "open_terminal"):
        rows = [s for s in RESULTS["samples"] if s["action"] == action]
        ok = [s["seconds"] for s in rows if s.get("ok")]
        out[action] = {"samples": len(rows), "passed": len(ok), "p50_s": round(statistics.median(ok), 3) if ok else None,
                       "p95_s": pct(ok, 0.95), "min_s": min(ok) if ok else None, "max_s": max(ok) if ok else None}
    return out


def markdown() -> str:
    s = summarize()
    lines = [f"### Viewing {ARGS.target} to command output (More menu, Full Control, cmux#67638)", "",
             "| Action | Passed | p50 s | p95 s | min s | max s |", "|---|---|---|---|---|---|"]
    for action, label in (("run_command", "Run Command → output"), ("open_terminal", "Open Terminal → prompt")):
        r = s[action]
        lines.append(f"| {label} | {r['passed']}/{r['samples']} | {r['p50_s']} | {r['p95_s']} | {r['min_s']} | {r['max_s']} |")
    lines += ["", "Each sample starts at the click on More and stops when the new terminal on that machine shows the "
              "command's output (Run Command) or its first prompt (Open Terminal)."]
    stops = [f"- {x['action']} #{x['i']}: {x['stop']}" for x in RESULTS["samples"] if not x.get("ok")]
    if stops:
        lines += ["", "Failed samples:", *stops]
    if RESULTS.get("viewing_s") is not None:
        lines += ["", f"Open in Full Control to the viewer's toolbar: {RESULTS['viewing_s']} s."]
    return "\n".join(lines) + "\n"


# 1. Launch, signed in.
creds = os.environ.get("RCT_CREDENTIALS_FILE", "")
launch = ["/usr/bin/open", "-W", "-g", "-n", "--env", f"CMUX_NEXT_SOCKET_PATH={SOCKET}",
          "--env", "CMUX_NEXT_ALLOW_SECOND_INSTANCE=1"]
if creds:
    launch += ["--env", f"CMUX_AUTH_CREDENTIALS_FILE={creds}", "--env", "CMUX_DEV_AUTH_PROFILE=agent",
               "--env", "CMUX_DEV_AUTH_REPLACE_SESSION=1"]
launch += ["--stdout", str(OUT / "app.stdout"), "--stderr", str(OUT / "app.stderr"), APP, "--args", "--skip-onboarding"]
subprocess.Popen(launch, env=launch_env(ENV), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
deadline = time.monotonic() + 240
while time.monotonic() < deadline:
    code, out, _ = cmux("app", "identify", "--json", timeout=15)
    if code == 0 and (as_json(out) or {}).get("pid"):
        break
    time.sleep(2)
else:
    step("launch", False, why="the app never answered on its socket in 240 s")
    finish(3)
step("launch", True)
code, out, err = ssax("trusted")
if code != 0:
    step("accessibility", False, why="the driver has no Accessibility grant; the More menu cannot be pressed")
    finish(3)

# 2. The target online in this account's device list.
deadline = time.monotonic() + ARGS.wait_online_s
online = False
while time.monotonic() < deadline:
    code, out, _ = cmux("device", "list", "--json", "--no-probe", timeout=60)
    listed = as_json(out) if code == 0 else None
    rows = []
    if isinstance(listed, dict):
        for value in listed.values():
            if isinstance(value, list):
                rows += [r for r in value if isinstance(r, dict)]
    match = [r for r in rows if r.get("name") == ARGS.target]
    # `devices` rows carry state "connected" (run 46318785749 listed the target so for 30 min while an
    # "online" key the rows never have read as missing); older shapes had online or found.
    if any(r.get("state") == "connected" or r.get("online") is True or r.get("found") is not None for r in match):
        online = True
        # The hub's device id: the app's Screen Sharing matches the hub's own name for a machine, which need not
        # be the join's --name (run 46348892602: 7 min of "Screen Sharing does not list it yet" while the hub
        # had it shared), and `tab new-mac-screen --device` takes the id as is.
        hub_ids = [r.get("hub_device") for r in match if isinstance(r.get("hub_device"), str) and r.get("hub_device")]
        RESULTS["hub_device"] = hub_ids[0] if hub_ids else None
        break
    time.sleep(10)
step("target online", online, **({} if online else {"why": f"{ARGS.target} not listed connected in {ARGS.wait_online_s} s",
                                                    "last_rows": [{k: r.get(k) for k in ("name", "state", "os")} for r in match]}))
if not online:
    finish(3)

# 2b. The app's own device hub connected and listing the target. Run 46546421017: the hub status was ready but its
# connection stayed "connecting", its list held only this Mac (offline), and the open got the hub's 404 not_found
# while `device list` (the daemon's peers) showed the target connected. A hub that never connects or never lists
# the target fails here, named, instead of as a silent refused tab.
hub_deadline = time.monotonic() + 300
hub = {}
while True:
    hub = call("debug.device_hub", {"action": "state"}) or {}
    ids = {d.get("id") for d in (hub.get("devices") or []) if isinstance(d, dict)}
    hub_ok = hub.get("connection") == "connected" and (not RESULTS.get("hub_device") or RESULTS["hub_device"] in ids)
    if hub_ok or time.monotonic() > hub_deadline:
        break
    time.sleep(5)
hub_seen = {"connection": hub.get("connection"), "status": hub.get("status"), "signed_in": hub.get("signed_in"),
            "last_error": hub.get("last_error"), "sharing_state": hub.get("sharing_state"),
            "devices": [{k: d.get(k) for k in ("id", "name", "platform", "online", "shared", "this")}
                        for d in (hub.get("devices") or []) if isinstance(d, dict)]}
if not hub_ok:
    why = ("hub.not_connected" if hub.get("connection") != "connected" else "hub.target_missing")
    # Run 46678213816's probe: from this same VM the hub's WebSocket upgrade answers 401 in 10 ms over IPv4 and
    # IPv6, with no proxy, so the network is not it. The app's connect bounds more than the upgrade (the signed
    # handshake: a device key read, the account token exchange; then the first pong), so its own log says which
    # part never finished. Only the hub, socket, keychain and egress lines, and never a token (none is logged).
    exe = BUNDLE_EXE or ""
    if exe:
        _, app_log, _ = run(["/usr/bin/log", "show", "--last", "8m", "--style", "compact", "--info", "--debug",
                             "--predicate", f'process == "{exe}"'], timeout=120)
        keep = [ln for ln in app_log.splitlines()
                if re.search(r"(?i)device.?hub|socket|keychain|SecItem|egress|websocket|handshake|auth/stack|pong", ln)]
        (OUT / "app-hub.log").write_text("\n".join(keep[-400:]) + "\n")
        hub_seen["log_lines"] = len(keep)
        # Run 46730551317's log: TLS to the hub finished in 40 ms on every attempt, then nothing for 15 s, while a
        # plain URLSessionWebSocketTask on the same VM got its 401 in 0.08 s (run 46753563267). CFNetwork's own
        # task lines (sent request, received response with its status, the task summary) say whether the upgrade
        # was answered (101, 401) or never was. Not the TLS state machine, which only repeats.
        net = [ln for ln in app_log.splitlines()
               if "com.apple.CFNetwork" in ln or ("com.apple.network:connection" in ln and "debussy" in ln)]
        (OUT / "app-cfnetwork.log").write_text("\n".join(net[-600:]) + "\n")
        hub_seen["cfnetwork_lines"] = len(net)
    step("hub lists target", False, why=f"{why}: the app's device hub {'never connected' if why == 'hub.not_connected' else 'does not list ' + str(RESULTS.get('hub_device'))} in 300 s", hub=hub_seen)
    finish(3)
step("hub lists target", True, connection=hub_seen["connection"])

# 3. Viewing in Full Control.
t_view = time.monotonic()
# Run 46332943024 opened 2 s before the target's share host was set up ("offers no screen: Screen Sharing
# does not list it yet"): listed connected is not yet shared, so the open is retried until it is (5 min).
# The app came up with `open -g` (behind). Since #67587 a covered or minimized window hides its Mac Screen tab and
# the hidden grace ends the stream, so bring this instance to the front first (`open` on the running bundle
# activates it, no new instance).
run(["/usr/bin/open", APP], timeout=30)
time.sleep(2)
open_deadline = time.monotonic() + 300
while True:
    code, said, err = cmux("tab", "new-mac-screen", "--device", RESULTS.get("hub_device") or ARGS.target, "--scope", "full", "--autoconnect", timeout=60)
    if code == 0 or "offers no screen" not in said + err or time.monotonic() > open_deadline:
        break
    time.sleep(5)
t_view = time.monotonic()
code2, waited = wait_for_more(60)
if code2 != 0 and RESULTS.get("hub_device"):
    # Run 46490250259: the CLI open's tab ended at hubRefused(notFound, requested: view). Ask the hub for Full
    # Control in a fresh tab, as a person's Connect › Full Control click does (debug.device_hub connect).
    call("debug.device_hub", {"action": "connect", "device": RESULTS["hub_device"], "scope": "full"}, timeout=60)
    RESULTS["viewing_retry"] = "debug.device_hub connect full"
    code2, waited = wait_for_more(90)
RESULTS["viewing_s"] = round(time.monotonic() - t_view, 3) if code2 == 0 else None
viewing_extra = {"open_exit": code, "toolbar": as_json(waited)}
if code2 != 0:
    # Run 46408066004: the open answered success, then no More button in 120 s, with nothing saying why. The tab's
    # own state (gate, card, phase, path, stats) and what the window held say whether it waited at a card, never
    # streamed, or streamed with its toolbar out of the tree.
    _, mac_state, _ = cmux("app", "call", "debug.mac_screen", json.dumps({"action": "state"}), timeout=30)
    viewing_extra["mac_screen"] = as_json(mac_state) or mac_state[-1500:]
    # Run 46490250259: the tab ended at hubRefused(notFound) for a device the hub had shared on this team; the
    # app's own hub list (ids, names, online, shared; no secret) says whether this app's hub knows it at all.
    _, hub_state, _ = cmux("app", "call", "debug.device_hub", json.dumps({"action": "state"}), timeout=30)
    hub = as_table(hub_state)
    viewing_extra["hub_devices"] = [{k: d.get(k) for k in ("id", "name", "platform", "online", "shared")}
                                    for d in (hub.get("devices") or []) if isinstance(d, dict)]
    viewing_extra["hub_status"] = {k: hub.get(k) for k in ("status", "connection", "last_error") if k in hub}
    _, card, _ = ssax("wait", "macScreen.card", "1", timeout=20)
    viewing_extra["card"] = as_json(card)
    run(["/usr/sbin/screencapture", "-x", str(OUT / "viewing-failed.png")], timeout=30)
step("viewing", code == 0 and code2 == 0, **viewing_extra)
if code2 != 0:
    finish(3)

# 4-5. The samples.
for i in range(1, ARGS.runs + 1):
    RESULTS["samples"].append(sample_run(i))
    say(f"sample {json.dumps(RESULTS['samples'][-1], sort_keys=True)}")
for i in range(1, ARGS.runs + 1):
    RESULTS["samples"].append(sample_open(i))
    say(f"sample {json.dumps(RESULTS['samples'][-1], sort_keys=True)}")

# 6. End the target's hold now rather than at its time bound.
if ARGS.done_command:
    before = terminals()
    if open_menu_item("macScreen.runCommand") is None:
        dialog = wait_dialog(RUN_DIALOG, time.monotonic() + 15)
        if dialog:
            call("debug.dialog", {"id": dialog.get("id"), "set": {"command": 'touch "$HOME/.remote-commands-timing-done"'}})
            call("debug.dialog", {"id": dialog.get("id"), "press": "run"})
            terminal = new_terminal(before, time.monotonic() + 60)
            if terminal:
                time.sleep(3)
                close_workspace_of(terminal)
finish(0 if RESULTS["samples"] and all(s.get("ok") for s in RESULTS["samples"]) else 1)
