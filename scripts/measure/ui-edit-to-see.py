#!/usr/bin/env python3
"""The app half of scripts/measure/ui-edit-to-see.sh: save-to-see for a Swift UI edit, before and after
live code became the tagged DEV build's default, on one fleet Mac in one run.

Two views take each edit, both on screen in the main window: Home's AppKit host (HomeHostView, its
layer's background) and the Todo page's SwiftUI body (WorkspaceTodoPageView, a `.background(Color.x)`
the .sh puts on it before either build, so each save changes a value, not the view's type).

  before  a plain tagged DEV build (`reload.sh --no-live-code --launch`): each save is followed by the
          same reload, which rebuilds incrementally and relaunches; seconds from the save to the
          window showing the new color.
  after   a tagged DEV build as it is now built by default (`reload.sh --launch`: the live code build,
          adopted by live-mode.py): the save alone; seconds from the save to the window showing it,
          and whether the app is still the same process with the same tabs (state kept).

Every save is counted by pixels in the app's own window snapshot (debug.window_snapshot), so a number
is a color on screen, not a log line. result.json has every round; phases.jsonl the watcher's phases.

  ui-edit-to-see.py --out OUT [--rounds N] [--before-rounds N]
"""
import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import time

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
from bench_launch import account_home, rpc_at  # noqa: E402


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, os.path.join(ROOT, path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


LMS = load("live_mode_swift", "scripts/measure/live-mode-swift.py")  # socket, wait_socket, seed, ids_in
APP = load("live_code_app", "scripts/measure/live-code-app.py")  # pixels(png) -> (red, blue)

HOME = os.path.join(ROOT, "Packages/macOS/CmuxNext/Sources/CmuxNextApp/Home/HomeHostView.swift")
TODO = os.path.join(ROOT, "Packages/macOS/CmuxNext/Sources/CmuxNextApp/Checklist/WorkspaceTodoPageView.swift")
APPKIT = {"file": HOME, "show": ("home.show", {}), "none": "layer?.backgroundColor = nil",
          "red": "layer?.backgroundColor = NSColor.systemRed.cgColor",
          "blue": "layer?.backgroundColor = NSColor.systemBlue.cgColor"}
SWIFTUI = {"file": TODO, "show": ("checklistOpenAsPane", {}), "none": ".background(Color.clear)",
           "red": ".background(Color.red)", "blue": ".background(Color.blue)"}
SEE_TIMEOUT_S = 900  # a rebuild and relaunch can take minutes; a live save, seconds
MIN_PX = 20000  # a recolored view fills far more of the window than any red or blue chrome


def now():
    return time.time()


def reload_env():
    """Pass the CI account contract to reload.sh without writing or printing secrets.

    cmux-ci exposes the approved development account as CMUX_DOGFOOD_STACK_*;
    signed-in simulator jobs use the same values under CMUX_UITEST_STACK_*.
    Preserve an already complete UI-test pair, and only alias a complete dogfood
    pair so a partial source can never be assembled with a value from another source.
    """
    env = dict(os.environ, CMUX_DEV_BACKEND_MODE="local", CMUX_DEV_BUILD_SWEEP="0")
    uitest = (env.get("CMUX_UITEST_STACK_EMAIL"), env.get("CMUX_UITEST_STACK_PASSWORD"))
    dogfood = (env.get("CMUX_DOGFOOD_STACK_EMAIL"), env.get("CMUX_DOGFOOD_STACK_PASSWORD"))
    if not all(uitest) and all(dogfood):
        env["CMUX_UITEST_STACK_EMAIL"], env["CMUX_UITEST_STACK_PASSWORD"] = dogfood
    return env


def write(view, color, require_change=False):
    """Replace whichever of the view's colors the file has with `color`; returns the save's time."""
    with open(view["file"]) as f:
        text = f.read()
    for name in ("none", "red", "blue"):
        if view[name] in text:
            if require_change and name == color:
                raise RuntimeError(f"ui-edit-to-see: {view['file']} already has {color}")
            text = text.replace(view[name], view[color], 1)
            break
    else:
        sys.exit(f"ui-edit-to-see: none of {view['file']}'s fixture colors found")
    temp = view["file"] + ".ui-edit-to-see.tmp"
    with open(temp, "w") as f:
        f.write(text)
    os.replace(temp, view["file"])  # one event, as an editor's save
    return os.stat(view["file"]).st_mtime


def show(path, view):
    action, args = view["show"]
    reply = rpc_at(path, "action.run", {"action": action, "args": args, "focus": True}, timeout=30)
    if isinstance(reply, dict) and reply.get("error"):
        raise RuntimeError(f"ui-edit-to-see: {action} failed: {reply['error']}")


def shot(path, out, name):
    # Every request gets an empty path. A failed RPC or delayed reply cannot reuse an earlier frame.
    with tempfile.TemporaryDirectory(dir=out, prefix=".shot-") as scratch:
        png = os.path.join(scratch, "frame.png")
        reply = rpc_at(path, "debug.window_snapshot", {"kind": "main", "path": png}, timeout=60)
        if isinstance(reply, dict) and reply.get("error"):
            raise RuntimeError(f"ui-edit-to-see: snapshot failed: {reply['error']}")
        pixels = APP.pixels(png)
        os.replace(png, os.path.join(out, f"{name}.png"))
        return pixels


def save_edit(path, out, view, color, name):
    """The requested color must be absent in the displayed view before a measured save."""
    show(path, view)
    time.sleep(0.5)
    red, blue = shot(path, out, name + "-before")
    if (red if color == "red" else blue) >= MIN_PX:
        raise RuntimeError(f"ui-edit-to-see: {name} already shows {color} before the save")
    return write(view, color, require_change=True)


def wait_color(tag, out, view, color, since, name, passive=False):
    """Seconds from `since` until the main window shows `color` (red or blue) over MIN_PX pixels."""
    deadline = since + SEE_TIMEOUT_S
    while now() < deadline:
        path = LMS.socket(tag)
        if path:
            try:
                # The live arm must repaint on its own. The relaunch arm may need to select the view.
                if not passive:
                    show(path, view)
                red, blue = shot(path, out, name)
                if (red if color == "red" else blue) >= MIN_PX:
                    return round(now() - since, 3), {"red_px": red, "blue_px": blue}
            except Exception:  # noqa: BLE001 (relaunching: the socket comes and goes)
                pass
        time.sleep(0.05)
    return None, {}


def reload(tag, live, log):
    args = [os.path.join(ROOT, "scripts/reload.sh"), "--tag", tag, "--launch", "--auth-profile", "agent"] \
        + ([] if live else ["--no-live-code"])
    began = now()
    with open(log, "a") as f:
        done = subprocess.run(args, cwd=ROOT, stdout=f, stderr=subprocess.STDOUT, env=reload_env())
    return done.returncode, round(now() - began, 1)


def state_of(path):
    snapshot = rpc_at(path, "snapshot.get", timeout=10) or {}
    ident = rpc_at(path, "system.identify", timeout=10) or {}
    return {"pid": ident.get("pid"), "tabs": sorted(LMS.ids_in(snapshot, "tab_")),
            "workspaces": sorted(LMS.ids_in(snapshot, "ws_")),
            "loaded": bool((snapshot.get("topology") or {}).get("loaded"))}


def kept_state(before, after, shells_before, shells_after, live):
    checks = {
        "valid_pid": bool(before["pid"] and after["pid"]),
        "loaded": before["loaded"] and after["loaded"],
        "same_tabs": bool(before["tabs"]) and before["tabs"] == after["tabs"],
        "same_workspaces": bool(before["workspaces"]) and before["workspaces"] == after["workspaces"],
        "same_shells": len(shells_before) >= 2 and all(shell["alive"] for shell in shells_before.values())
                       and shells_before == shells_after,
    }
    if live:
        checks["same_pid"] = checks["valid_pid"] and before["pid"] == after["pid"]
    return checks


def arm_before(out, rounds, result):
    tag = "uets-plain"
    log = os.path.join(out, "before-build.log")
    # The live arm runs first and leaves its last color in the checkout. The plain arm starts neutral.
    for view in (APPKIT, SWIFTUI):
        write(view, "none")
    rc, built = reload(tag, False, log)
    result["before"] = {"tag": tag, "first_build_s": built, "build_exit": rc, "rounds": []}
    if rc:
        result["before"]["error"] = f"reload.sh exited {rc}: {log}"
        return
    path = LMS.wait_socket(tag, 120)
    files = LMS.seed(path, tempfile.mkdtemp(dir=out, prefix="plain-shells-"))
    show(path, SWIFTUI)
    before, shells_before = state_of(path), LMS.shells(files)
    color = "red"
    for index in range(rounds):
        for kind, view in (("appkit", APPKIT), ("swiftui", SWIFTUI)):
            name = f"before-{kind}-{index}"
            saved = save_edit(LMS.wait_socket(tag, 120), out, view, color, name)
            rc, rebuilt = reload(tag, False, log)
            seen, px = wait_color(tag, out, view, color, saved, name) if rc == 0 else (None, {})
            row = {"view": kind, "color": color, "save_to_see_s": seen, "reload_s": rebuilt, "reload_exit": rc, **px}
            result["before"]["rounds"].append(row)
            print(f"ui-edit-to-see: before {kind} {color}: {seen} s (reload {rebuilt} s)", flush=True)
        color = "blue" if color == "red" else "red"
    after = state_of(LMS.wait_socket(tag, 120))
    result["before"]["state_kept"] = kept_state(before, after, shells_before, LMS.shells(files), live=False)
    subprocess.run([sys.executable, os.path.join(ROOT, "scripts/dev-build.py"), "stop", tag], cwd=ROOT,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def arm_after(out, rounds, result):
    tag = "uets-live"
    log = os.path.join(out, "after-build.log")
    rc, built = reload(tag, True, log)
    result["after"] = {"tag": tag, "first_build_s": built, "build_exit": rc, "rounds": []}
    if rc:
        result["after"]["error"] = f"reload.sh exited {rc}: {log}"
        return
    path = LMS.wait_socket(tag, 120)
    files = LMS.seed(path, tempfile.mkdtemp(dir=out, prefix="live-shells-"))
    root = os.path.join(account_home(), "Library/Caches/cmux-next/live-mode", tag)
    deadline = now() + 60
    while now() < deadline:  # the watcher is up once it has read the modules' commands
        state = json.load(open(os.path.join(root, "state.json"))) if os.path.exists(os.path.join(root, "state.json")) else {}
        if state.get("mode") == "live" and os.path.exists(os.path.join(root, "watch.pid")):
            break
        time.sleep(0.2)
    result["after"]["watcher"] = state.get("mode") == "live" and os.path.exists(os.path.join(root, "watch.pid"))
    show(path, SWIFTUI)  # the Todo tab opens once; each later show brings the same tab back
    time.sleep(1)
    print("RECORD-START", flush=True)  # the .sh starts the video here
    time.sleep(2)
    before, shells_before = state_of(path), LMS.shells(files)
    color = "red"
    for index in range(rounds):
        for kind, view in (("appkit", APPKIT), ("swiftui", SWIFTUI)):
            name = f"after-{kind}-{index}"
            saved = save_edit(path, out, view, color, name)
            seen, px = wait_color(tag, out, view, color, saved, name, passive=True)
            row = {"view": kind, "color": color, "save_to_see_s": seen, **px}
            result["after"]["rounds"].append(row)
            print(f"ui-edit-to-see: after {kind} {color}: {seen} s", flush=True)
            time.sleep(1.0)
        color = "blue" if color == "red" else "red"
    after = state_of(path)
    result["after"]["state_kept"] = kept_state(before, after, shells_before, LMS.shells(files), live=True)
    print("RECORD-STOP", flush=True)
    try:
        with open(os.path.join(root, "phases.jsonl")) as f:
            result["after"]["phases"] = [json.loads(line) for line in f if line.strip()]
    except OSError:
        result["after"]["phases"] = []


def p(values, q):
    values = sorted(v for v in values if v is not None)
    if not values:
        return None
    return values[min(len(values) - 1, int(round(q * (len(values) - 1))))]


def summarize(result):
    for arm in ("before", "after"):
        rows = (result.get(arm) or {}).get("rounds") or []
        for kind in ("appkit", "swiftui"):
            seen = [r["save_to_see_s"] for r in rows if r["view"] == kind]
            result.setdefault("summary", {})[f"{arm}_{kind}"] = {
                "n": len(seen), "missed": sum(1 for s in seen if s is None), "p50_s": p(seen, 0.5), "p95_s": p(seen, 0.95)}


def benchmark_passed(result, live_rounds, before_rounds):
    """A receipt needs every requested edit and nonempty state evidence, in both measured arms."""
    for name, count in (("after", live_rounds), ("before", before_rounds)):
        if count == 0:
            continue
        arm = result.get(name) or {}
        state = arm.get("state_kept") or {}
        required = ["valid_pid", "loaded", "same_tabs", "same_workspaces", "same_shells"]
        if name == "after":
            required.append("same_pid")
            if arm.get("watcher") is not True:
                return False
        if arm.get("build_exit") != 0 or not all(state.get(key) is True for key in required):
            return False
        for kind in ("appkit", "swiftui"):
            rows = [row for row in arm.get("rounds", []) if row["view"] == kind]
            if len(rows) != count or any(row["save_to_see_s"] is None or row.get("reload_exit", 0) != 0 for row in rows):
                return False
    return live_rounds > 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", required=True)
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--before-rounds", type=int, default=2)
    args = parser.parse_args()
    if args.rounds < 1 or args.before_rounds < 0:
        parser.error("rounds must be positive and before-rounds nonnegative")
    result = {"host": os.uname().nodename, "commit": subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT,
                                                                    capture_output=True, text=True).stdout.strip()}
    try:
        arm_after(args.out, args.rounds, result)
        if args.before_rounds:  # 0: the live arm alone
            arm_before(args.out, args.before_rounds, result)
    finally:
        summarize(result)
        result["passed"] = benchmark_passed(result, args.rounds, args.before_rounds)
        result["live_target_s"] = 2.0
        result["live_target_met"] = all(
            (result["summary"][f"after_{kind}"]["n"] == args.rounds
             and not result["summary"][f"after_{kind}"]["missed"]
             and result["summary"][f"after_{kind}"]["p95_s"] <= result["live_target_s"])
            for kind in ("appkit", "swiftui")
        ) and result["passed"]
        with open(os.path.join(args.out, "result.json"), "w") as f:
            json.dump(result, f, indent=2)
        print(json.dumps(result.get("summary"), indent=2), flush=True)
        for view in (APPKIT, SWIFTUI):
            try:
                write(view, "none")
            except SystemExit:
                pass
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
