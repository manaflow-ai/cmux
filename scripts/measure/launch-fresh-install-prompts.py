#!/usr/bin/env python3
"""Answer only the new download prompt for the measured app, in the console session.

usage: launch-fresh-install-prompts.py CUA ids
       launch-fresh-install-prompts.py CUA open PID WINDOW BASELINE_IDS APP
       launch-fresh-install-prompts.py CUA press Open|Cancel BASELINE_IDS WHEN APP

The measured Open follows a particular visible window. Sweeps also report password
panels, without reading their controls. A snapshot token belongs to the driver
process that read it, so read and press in one MCP session.
"""
import json
from pathlib import Path
import re
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci"))
from startup_paths import CuaSession, open_button, walk

AGENT = "CoreServicesUIAgent"
PROMPT_OWNERS = (AGENT, "DiskImageMounter")
NEVER_TOUCH = ("SecurityAgent", "coreautha")


def pids(name):
    result = subprocess.run(["pgrep", "-x", name], capture_output=True, text=True, timeout=5)
    if result.returncode not in (0, 1):
        raise RuntimeError(f"cannot list {name}")
    return [int(p) for p in result.stdout.split() if p.isdigit()]


def call(driver, tool, pid, **args):
    reply = driver.call(tool, {"pid": pid, **args})
    if "error" in reply or reply.get("success") is False or reply.get("isError"):
        raise RuntimeError(f"{tool} refused: {str(reply.get('error', 'failed'))[:120]}")
    if reply.get("pid", pid) != pid or reply.get("window_id", args.get("window_id")) != args.get("window_id"):
        raise RuntimeError(f"{tool} returned a different target")
    return reply


def windows(driver, pid):
    listed = call(driver, "list_windows", pid).get("windows")
    if not isinstance(listed, list):
        raise RuntimeError("missing window list")
    return [w for w in listed if isinstance(w, dict) and w.get("window_id") and w.get("pid", pid) == pid]


def inside(inner, outer):
    try:
        return all(0 < inner[size] <= outer[size] and
                   outer[axis] <= inner[axis] <= outer[axis] + outer[size] - inner[size]
                   for axis, size in (("x", "width"), ("y", "height")))
    except (KeyError, TypeError):
        return False


def read_dialog(driver, pid, wid, title):
    state = call(driver, "get_window_state", pid, window_id=wid, include_screenshot=False,
                 include_accessibility_tree=True, tree_format="both", timeout_ms=4000, max_depth=40, max_elements=4000)
    # Some drivers put only actionable elements in the structured list. Static
    # text (including the app's name) can be present only in tree_markdown.
    elements = walk(state, lambda x: isinstance(x, dict) and x.get("role") == "AXStaticText")
    words = [str(e[key]) for e in elements for key in ("title", "value", "label", "description") if e.get(key)]
    for key in ("tree_markdown", "markdown"):
        words.extend(line.replace(r'\"', '"') for line in (state.get(key) or "").splitlines() if "AXStaticText" in line)
    button, labels = open_button(state, title)
    return " ".join(words), labels, button


def answer(driver, pid, window, listed, baseline, title, app):
    """Use the visible window or its sole new, enclosed AX window. Never guess a button or coordinates."""
    wid = window["window_id"]
    if not app or wid in baseline or not window.get("is_on_screen") or window.get("pid", pid) != pid:
        return "ineligible window: left"
    text, labels, button = read_dialog(driver, pid, wid, title)
    if not text and not labels:
        # The visible layer can be the shadow around a smaller AX window of
        # this same process. Its own tree and token must identify the prompt.
        inner = [w for w in listed if w.get("is_on_screen") is False and w["window_id"] != wid
                 and w["window_id"] not in baseline and w.get("pid", pid) == pid
                 and inside(w.get("bounds"), window.get("bounds"))]
        if len(inner) != 1:
            return f"empty tree, {len(inner)} enclosed windows: left"
        wid = inner[0]["window_id"]
        text, labels, button = read_dialog(driver, pid, wid, title)
    name = re.escape(Path(app).stem)
    if not re.search(r'["“]' + name + r'(?:\.app)?["”]\s+is an (?:app|application) downloaded from the Internet\b',
                     text, re.IGNORECASE):
        return "not a download prompt: left"
    if not button or button["role"] != "AXButton" or not button.get("element_token") or button.get("enabled") is False:
        return f"no {title} button: left"
    call(driver, "click", pid, window_id=wid, element_token=button["element_token"], action="press")
    return f"pressed {title} on {wid}"


def measured_open(driver, pid, wid, baseline, app):
    if pid not in pids(AGENT) or wid in baseline:
        return "wrong owner or baseline window: left"
    # The layer can appear before its controls. Retry reads only, never a refused press.
    deadline = time.monotonic() + 5
    for attempt in range(3):
        listed = windows(driver, pid)
        window = next((w for w in listed if w["window_id"] == wid and w.get("is_on_screen")), None)
        status = answer(driver, pid, window, listed, baseline, "Open", app) if window else "window missing: left"
        if status.startswith("pressed "):
            return status
        if time.monotonic() >= deadline or attempt == 2:
            # Only window IDs and visibility go into the probe log, never dialog text.
            ids = [w["window_id"] for w in listed if w.get("is_on_screen")]
            return f"{status} (pid={pid} listed={len(listed)} visible={ids[:8]})"
        time.sleep(0.25)


def sweep(driver, title, baseline, when, app):
    for owner in PROMPT_OWNERS + NEVER_TOUCH:
        for pid in pids(owner):
            listed = windows(driver, pid)
            for window in listed:
                wid = window["window_id"]
                if not window.get("is_on_screen") or wid in baseline:
                    continue
                if owner in NEVER_TOUCH:
                    action = "left: a keychain or password panel is never pressed or typed into"
                else:
                    action = answer(driver, pid, window, listed, baseline, title, app)
                    if action.startswith("pressed "):
                        time.sleep(0.5)
                        up = any(w["window_id"] == wid and w.get("is_on_screen") for w in windows(driver, pid))
                        action = f"pressed {title}, prompt " + ("still up" if up else "gone")
                print("LF-PROMPT", json.dumps(dict(when=when, owner=owner, pid=pid, window_id=wid, action=action),
                                              sort_keys=True), flush=True)
                if title == "Open" and action.startswith("pressed "):
                    return True
    return False


def main(argv):
    if len(argv) < 3:
        return 2
    driver = CuaSession([argv[1]], timeout=5)
    try:
        if len(argv) == 3 and argv[2] == "ids":
            print(" ".join(str(w["window_id"]) for owner in PROMPT_OWNERS
                           for pid in pids(owner) for w in windows(driver, pid)))
            return 0
        if len(argv) == 7 and argv[2] == "open":
            status = measured_open(driver, int(argv[3]), int(argv[4]), set(map(int, argv[5].split())), argv[6])
            print(status, flush=True)
            # Only a clean read without a click allows the observer to follow a later window.
            if status.startswith("pressed Open on "):
                return 0
            return 1 if status.startswith("wrong owner") else 3
        if len(argv) == 7 and argv[2] == "press" and argv[3] in ("Open", "Cancel"):
            # Stop the matrix watcher after the first Open, even if dismissal is asynchronous.
            opened = sweep(driver, argv[3], set(map(int, argv[4].split())), argv[5], argv[6])
            return 4 if opened else 0
        return 2
    finally:
        driver.close()


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except (OSError, RuntimeError, subprocess.TimeoutExpired, ValueError) as error:
        sys.exit(str(error)[:240])
