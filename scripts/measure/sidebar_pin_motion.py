#!/usr/bin/env python3
"""Films of a sidebar Pin and Unpin Workspace in a tagged cmux NEXT app, for a person to look at (judges nothing).

Lawrence 2026-12-01: "pin animation is bad, esp how it goes from right to left like the pin icon". The app (built by
sidebar-pin-motion.sh) is launched with the bench launcher (bench_launch.BenchApp); the CLI makes four workspaces;
then, inside one recording of the app's own recorder (`debug.motion` record_*: ScreenCaptureKit, every composited
frame, no Screen Recording grant needed for its own windows), the bottom workspace (the first made, under the three
newer ones; the second made is pinned first, so Pinned already holds a tile) is pinned with Pin/Unpin Workspace from the command palette (Cmd-Shift-P, the title typed, Return:
`debug.key`, a person's path, so the change is the user's and may move rows; a CLI or socket action shows in place),
held, then unpinned the same way.

Out: OUT/pin-unpin.mov, OUT/pin-unpin.mov.frames.json, OUT/events.json (the wall time of each action), OUT/result.json. Exit 3 when it cannot record.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "cmux-next"))
from bench_launch import BenchApp, LaunchError  # noqa: E402

HOLD_S = 1.2  # between the pin and the unpin, and after each, so each motion settles in the film


def say(*words):
    print("SPM", *words, flush=True)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--app", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--ref", default="")
    args = parser.parse_args(argv)
    os.makedirs(args.out, exist_ok=True)
    result: dict = {"ref": args.ref, "app": args.app}
    app = BenchApp(args.app, out=args.out, window=(40, 40, 1100, 760), screen="0")

    def write():
        with open(os.path.join(args.out, "result.json"), "w") as handle:
            json.dump(result, handle, indent=1)

    def cli(*words) -> str:
        env = {**os.environ, "CMUX_SOCKET_PATH": app.socket, "CMUX_QUIET": "1", "CMUX_TAG": app.tag}
        done = subprocess.run([app.cli, *words], capture_output=True, text=True, env=env, timeout=30)
        return done.stdout + done.stderr

    def rpc(method, params=None):
        reply = app.rpc(method, params or {}, timeout=30)
        return reply if isinstance(reply, dict) else {"value": reply}

    def until(check, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            value = check()
            if value:
                return value
            time.sleep(0.2)  # bench: polling a live app's socket, bounded
        return None

    try:
        try:
            app.launch(timeout=180)
        except LaunchError as error:
            result["error"] = f"launch: {error}"
            say("CANNOT launch", error)
            write()
            return 3
        workspaces = []
        for name in ["build logs", "review notes", "deploy staging", "t3"]:
            made = cli("workspace", "create", "--name", name)
            found = re.search(r"value\.workspace_id\s+(\S+)", made)
            if found:
                workspaces.append(found.group(1))
        result["workspaces"] = workspaces
        if not workspaces:
            result["error"] = "workspace create made no workspace"
            say("CANNOT", result["error"])
            write()
            return 3
        target = workspaces[0]
        # One workspace is pinned before the film, as in Lawrence's recording: the filmed pin adds a tile to a Pinned
        # block that is already there (the first pin opens the block itself, which never drew the grow).
        if len(workspaces) > 1:
            result["prepinned"] = rpc("action.run", {"action": "palette.toggleWorkspacePin", "target": f"workspace:{workspaces[1]}",
                                                     "args": {"pinned": True}})
        cli("workspace", target, "focus")  # the palette's Pin/Unpin Workspace runs on the selected workspace
        time.sleep(2.5)  # bench: the new rows' entrances end and the CLI's selection is no longer a recent intent
        movie = os.path.join(args.out, "pin-unpin.mov")
        started = rpc("debug.motion", {"action": "record_start", "path": movie, "seconds": 12, "filter": "display"})
        if "error" in started or not until(lambda: rpc("debug.motion", {"action": "record_read"}).get("capturing"), 10):
            result["error"] = f"record_start: {started}"
            say("CANNOT record", started)
            write()
            return 3
        events = []
        time.sleep(0.6)  # bench: frames before the pin
        for label, pinned in [("pin", True), ("unpin", False)]:
            keys = [rpc("debug.key", {"key": "p", "modifiers": ["command", "shift"]})]
            for ch in "Pin/Unpin Workspace":
                keys.append(rpc("debug.key", {"key": ch, "target": "palette"}))
            time.sleep(0.3)  # bench: the palette's results settle on the typed title
            wall = time.time()
            keys.append(rpc("debug.key", {"key": "return", "target": "palette"}))
            reply = {"keys_failed": [k for k in keys if "error" in k], "pinned_wanted": pinned}
            events.append({"label": label, "wall": wall, "reply": reply})
            say(label, json.dumps(reply)[:200])
            time.sleep(HOLD_S)  # bench: the motion settles in the film
        rpc("debug.motion", {"action": "record_stop"})
        state = until(lambda: (lambda s: s if s.get("written") else None)(rpc("debug.motion", {"action": "record_read"})), 30) or {}
        result.update({"events": events, "record": state, "movie": movie if os.path.exists(movie) else None})
        with open(os.path.join(args.out, "events.json"), "w") as handle:
            json.dump(events, handle, indent=1)
        say("DONE", json.dumps({k: result.get(k) for k in ("movie", "workspaces")}))
        write()
        return 0 if result.get("movie") else 3
    finally:
        app.stop()


if __name__ == "__main__":
    sys.exit(main())
