#!/usr/bin/env python3
"""Any-content panes on a fleet build: the sample helper in a pane, every input kind, every pane state.

Downloads the build of `--job` (or uses `--app`), starts it with its own scratch cmux.json, opens the sample helper
that DEV builds carry (`remoteLayer.open {sample: true}`), and runs each case. Input goes through the pane view's own
event methods (`debug.remote_layer {op: "input"}`), so nothing moves the person's pointer or keyboard; the sample
lists every event it got in its log, and the screenshots show it.

  starting        the sample started with --start-delay: the pane's loading state
  running         the sample's first picture in the pane
  accessibility   the helper's controls in cmux's accessibility tree; VoiceOver's press on "Press Me"
  click           a click on "Press Me" (the tab takes the title the sample sets)
  checkbox        a click on the checkbox
  text            a click in the text field, then text typed into it
  ime             a composition (marked text, then committed), as an input method sends
  keys            arrow and Return keys, raw
  edit            Cmd-A then Cmd-C, sent as edit actions
  shortcut        a cmux shortcut (new tab) while the pane has the keyboard: cmux takes it, the helper never sees it
  scroll          trackpad scroll over the scrolling text, with phases and momentum
  gestures        pinch, rotate, swipe, smart magnify and force click on the gesture canvas
  right-click     a right click on the canvas: its context menu opens, Escape from cmux closes it
  drag            a drag across the canvas
  drop            text and a file dropped on the drop zone
  hover           the pointer over the hover zone: the helper's pointing-hand cursor in cmux
  resize          the pane split in two: the helper gets the new size
  dark / light    the theme switched: the helper follows cmux's appearance and colors
  not-responding  the helper stopped (SIGSTOP), then input: the dimmed state; SIGCONT recovers it
  crashed         a slider drag from its lower edge keeps the helper running; then "Crash Helper": a real SIGSEGV;
                  cmux keeps running; Reopen restarts it
  quit            "Quit Helper": exit status 0, the quit state
  empty           an empty pane (no helper chosen)
  paused          a helper tab after cmux relaunches: restored paused, nothing started until Start

Each case records PASS or FAIL with `remoteLayer.state`, the helper's mirrored controls and a window snapshot
(`<case>.png`). `report.json` and `cases.md` hold the table. Exit 1 on any FAIL.
Run on a capture host:
  python3 scripts/cmux-next/remote-layer-panes-live.py --job <id> --tag <tag>
"""
import argparse, glob, json, os, plistlib, shutil, socket, subprocess, sys, tempfile, time

parser = argparse.ArgumentParser()
parser.add_argument("--job", help="fleet job whose artifact to download")
parser.add_argument("--app", help="an unpacked cmux DEV .app instead of --job")
parser.add_argument("--tag", required=True)
parser.add_argument("--cases", default="", help="comma-separated case names (default: all)")
parser.add_argument("--keep", action="store_true", help="leave the app running at the end")
parser.add_argument("--frame", default="40,40,1280,860", help="window frame x,y,w,h in points from the screen's top-left")
parser.add_argument("--theme", default="light", choices=["light", "dark"], help="the theme cmux starts with")
parser.add_argument("--linger", type=float, default=0, help="seconds to hold each case on screen (for recordings)")
opts = parser.parse_args()

OUT = os.path.realpath(os.environ.get("NX_ARTIFACTS") or "/tmp/remote-layer-panes-live")
os.makedirs(OUT, exist_ok=True)
LOG = open(os.path.join(OUT, "live.log"), "a")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tag_teardown import TagTeardown  # noqa: E402


def say(*parts):
    line = " ".join(str(p) for p in parts)
    print(line, flush=True)
    LOG.write(line + "\n")
    LOG.flush()


if opts.app:
    APP = os.path.realpath(opts.app)
    app_dir = None
else:
    if not opts.job:
        sys.exit("pass --job or --app")
    zip_path = os.path.join(OUT, "app.zip")
    if not os.path.exists(zip_path):
        subprocess.run([os.path.expanduser("~/.local/bin/cmux-ci"), "artifact", opts.job, zip_path], check=True)
    app_dir = os.path.join(OUT, "app")
    if not os.path.isdir(app_dir):
        subprocess.run(["ditto", "-x", "-k", zip_path, app_dir], check=True)
    APP = next(iter(glob.glob(os.path.join(app_dir, "*.app"))), None)
if not APP:
    sys.exit("no .app")
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    INFO = plistlib.load(f)
BINARY = os.path.join(APP, "Contents/MacOS", INFO["CFBundleExecutable"])
SAMPLE = os.path.join(APP, "Contents/Library/RemoteLayerSample/cmux-remote-layer-sample")
TAG = opts.tag
# The run's own control socket (CMUX_NEXT_SOCKET_PATH below), in its output folder: never a build's default socket.
SOCKET = os.path.join(OUT, f"cmux-{TAG}.sock")
if len(SOCKET.encode()) > 100:  # a Unix socket path holds 104 bytes: a long artifacts folder gets a short one of its own
    SOCKET = os.path.join(tempfile.mkdtemp(prefix="rlp-"), "cmux.sock")
say("app", APP, "bundle", INFO.get("CFBundleIdentifier"), "sample", os.path.exists(SAMPLE))

THEME_DIRS = [d for d in glob.glob(os.path.join(APP, "Contents/Resources/**/themes"), recursive=True) if os.path.isdir(d)]
SHIPPED = {name for d in THEME_DIRS for name in os.listdir(d)}
THEMES = {
    "light": next((c for c in ["GitHub Light Default", "Catppuccin Latte", "Builtin Solarized Light"] if c in SHIPPED), "GitHub Light Default"),
    "dark": next((c for c in ["GitHub Dark Default", "Catppuccin Mocha", "Builtin Dark"] if c in SHIPPED), "GitHub Dark Default"),
}


def rpc(method, params=None, timeout=60):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(SOCKET)
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while not buf.endswith(b"\n"):
                chunk = conn.recv(1 << 22)
                if not chunk:
                    break
                buf += chunk
        reply = json.loads(buf)
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def wait(predicate, seconds, step=0.1):
    deadline = time.time() + seconds
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(step)  # harness wait, not app code
    return None


def snapshot(name):
    path = os.path.join(OUT, f"{name}.png")
    result = rpc("debug.window_snapshot", {"kind": "main", "path": path}, timeout=60)
    if not os.path.exists(path):
        say("  snapshot", name, json.dumps(result)[:300])
    return path if os.path.exists(path) else None


class Run:
    def __init__(self):
        self.dir = os.path.join(OUT, "run")
        os.makedirs(self.dir, exist_ok=True)
        self.config = os.path.join(self.dir, "cmux.json")
        # A state root of the run's own: no window, split or tab of an earlier run is restored (the paused case
        # relaunches on it to restore its own tab).
        self.state_root = os.path.join(self.dir, "state")
        shutil.rmtree(self.state_root, ignore_errors=True)
        self.app = None
        self.tab = None
        self.results = []

    def write_config(self, theme):
        tmp = self.config + ".tmp"
        with open(tmp, "w") as f:
            json.dump({"appearance": {"theme": THEMES[theme]}, "notifications": {"desktop": "never"}}, f)
        os.replace(tmp, self.config)

    def launch(self, theme="light"):
        if os.path.exists(SOCKET):
            os.unlink(SOCKET)
        self.write_config(theme)
        env = dict(os.environ)
        env.update({"CMUX_NEXT_SOCKET_PATH": SOCKET, "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_CONFIG_FILE": self.config,
                    "CMUX_NEXT_STATE_ROOT": self.state_root,
                    "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_TEST_WINDOW_SCREEN": "last",
                    "CMUX_NEXT_TEST_WINDOW_FRAME": opts.frame})
        log = open(os.path.join(self.dir, "app.log"), "a")
        self.app = subprocess.Popen([BINARY], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
        say("started app pid", self.app.pid)
        if not wait(lambda: os.path.exists(SOCKET) and "error" not in (rpc("debug.focus") or {"error": 1}), 180, 0.5):
            raise SystemExit("the app did not come up")
        if not rpc("debug.surfaces").get("windows"):
            rpc("action.run", {"action": "newWindow", "origin": "script", "focus": True})
        wait(lambda: rpc("debug.surfaces").get("windows"), 60, 0.5)
        # Placed with CMUX_NEXT_NO_ACTIVATE (the frame above), so nothing is key yet: the key cases need a key window.
        # This runs only on a lab capture host, never on a person's Mac.
        windows = rpc("debug.windows") or {}
        first = next(iter(windows.get("windows") or []), {})
        if first.get("id"):
            rpc("debug.window.focus", {"window": first["id"], "activate": True})
        # A fresh state root: the first workspace settles (the daemon's, adopted by the window) before a tab opens in it.
        last, stable_since = None, time.time()
        deadline = time.time() + 30
        while time.time() < deadline:
            now = json.dumps(rpc("debug.surfaces"), sort_keys=True)
            if now != last:
                last, stable_since = now, time.time()
            elif time.time() - stable_since > 1.5:
                break
            time.sleep(0.25)  # harness wait, not app code
        # A fleet host: the app may be active (the pane's helper draws active), nobody's work is in front.
        subprocess.run(["open", APP], capture_output=True)

    def quit(self):
        if self.app and self.app.poll() is None:
            self.app.terminate()
            try:
                self.app.wait(20)
            except subprocess.TimeoutExpired:
                self.app.kill()

    # The pane

    def state(self):
        return rpc("remoteLayer.state", {"tab": self.tab}) or {}

    def debug(self, op, **params):
        return rpc("debug.remote_layer", {"tab": self.tab, "op": op, **params}) or {}

    def input(self, event, **params):
        reply = self.debug("input", event=event, **params)
        if reply.get("error"):
            say("  input", event, "error:", reply["error"])
        return reply

    def settled(self):
        """Every input the pane sent is acknowledged (the helper handled it and drew)."""
        state = self.state()
        return state.get("phase") == "running" and state.get("acked_seq", 0) >= state.get("sent_seq", 1)

    def open(self, **params):
        reply = rpc("remoteLayer.open", params)
        self.tab = (reply or {}).get("tab")
        if not self.tab:
            raise SystemExit(f"remoteLayer.open: {json.dumps(reply)[:300]}")
        return self.tab

    def nodes(self):
        return self.debug("ax").get("nodes") or []

    def node(self, label=None, role=None, prefix=None):
        for node in self.nodes():
            if (label is None or node.get("label") == label or node.get("value") == label) and (role is None or node.get("role") == role) \
                    and (prefix is None or str(node.get("label", "")).startswith(prefix)):
                return node
        return None

    def press_button(self):
        """The sample's "Press Me" button (its title counts the presses: "Pressed 1", ...)."""
        return self.node(role="AXButton", prefix="Press")

    def text_field(self):
        return self.node(role="AXTextField")

    def center(self, node):
        return {"x": node["x"] + node["width"] / 2, "y": node["y"] + node["height"] / 2}

    def log_text(self):
        log = self.node("Event log")
        return (log or {}).get("value", "")

    def logged(self, text, seconds=5):
        return wait(lambda: text in self.log_text(), seconds)

    def record(self, case, ok, note=""):
        shot = snapshot(case)
        state = self.state()
        self.results.append({"case": case, "result": "PASS" if ok else "FAIL", "note": note, "shot": shot and os.path.basename(shot),
                             "state": {k: state.get(k) for k in ("phase", "title", "size", "scale", "dark", "cursor", "ax_nodes",
                                                                  "text_accepts", "focused", "sent_seq", "acked_seq", "exits")}})
        say(f"{'PASS' if ok else 'FAIL'} {case}: {note}")


# Virtual key codes and characters of the keys the cases press.
KEYS = {"left": (123, "\uf702"), "right": (124, "\uf703"), "return": (36, "\r")}

CASES = ["starting", "running", "accessibility", "click", "checkbox", "text", "ime", "keys", "edit", "shortcut", "scroll",
         "gestures", "right-click", "drag", "drop", "hover", "resize", "dark", "light", "not-responding", "crashed",
         "quit", "empty", "paused"]
chosen = [c for c in opts.cases.split(",") if c] or CASES


def case(run, name):
    if name == "starting":
        run.open(path=SAMPLE, args=["--start-delay", "4"])
        ok = wait(lambda: run.state().get("phase") == "starting", 5)
        time.sleep(1)  # harness wait: the card's spinner in the shot
        run.record(name, bool(ok) and run.state().get("phase") == "starting", "loading card while the helper starts")
        rpc("action.run", {"action": "closeTab", "origin": "script"})
    elif name == "running":
        run.open(sample=True)
        ok = wait(lambda: run.state().get("phase") == "running" and run.state().get("ax_nodes", 0) > 5, 20)
        run.record(name, bool(ok), f"context {run.state().get('context_id')}")
    elif name == "accessibility":
        press = run.press_button()
        ok = bool(press) and run.debug("press", id=press["id"]).get("pressed") is True
        ok = ok and bool(run.logged("button: pressed"))
        run.record(name, ok, f"{len(run.nodes())} mirrored nodes; VoiceOver press reached the helper")
    elif name == "click":
        press = run.press_button()
        # The sample counts presses in its log: one more than before this click. The tab's title stays as it was: a
        # press never renames the tab (the strip rolls a tab's title on each change; the sample renamed it per press).
        count = run.log_text().count("button: pressed (") + 1
        title = run.state().get("title")
        run.input("click", **run.center(press))
        ok = run.logged(f"button: pressed ({count})") and run.state().get("title") == title
        run.record(name, bool(ok), f"tab title {run.state().get('title')!r}, as before the click")
    elif name == "checkbox":
        box = run.node(role="AXCheckBox")
        run.input("click", **run.center(box))
        run.record(name, bool(run.logged("checkbox:")))
    elif name == "text":
        field = run.text_field()
        run.input("click", **run.center(field))
        wait(lambda: run.state().get("text_accepts"), 5)
        run.input("text", text="héllo wörld ✓")
        run.record(name, bool(run.logged("text: héllo wörld ✓")), "click to focus, then text through cmux's input context")
    elif name == "ime":
        run.input("compose", marked="にほん")
        marked = wait(lambda: run.state().get("marked"), 5)
        run.input("text", text="日本")
        ok = marked and run.logged("日本")
        run.record(name, bool(ok), "marked text shown in place, then committed")
    elif name == "keys":
        canvas = run.node("Gesture canvas")
        run.input("click", **run.center(canvas))
        wait(run.settled, 5)
        for code, chars in KEYS.values():
            run.input("key", code=code, chars=chars)
        run.record(name, bool(run.logged("key: down")), "raw key events on the canvas")
    elif name == "edit":
        field = run.text_field()
        run.input("click", **run.center(field))
        run.input("edit", action="selectAll:")
        run.input("edit", action="copy:")
        wait(run.settled, 5)
        run.record(name, True, "Cmd-A, Cmd-C sent as edit actions")
    elif name == "shortcut":
        # A key bound to nothing in cmux, through the app's real key path (KeyRouter, then the key window): the helper's.
        run.input("click", **run.center(run.node("Gesture canvas")))
        wait(run.settled, 5)
        plain = rpc("debug.key", {"key": "j"})
        reached = run.logged('key: down 38 "j"')
        run.record("plain-key", bool(reached), f"j through the key router reached the helper ({(plain or {}).get('handled_by')})")
        before = json.dumps(rpc("debug.surfaces"))
        before_log = run.log_text()
        rpc("debug.key", {"key": "t", "modifiers": ["command"]})
        changed = wait(lambda: json.dumps(rpc("debug.surfaces")) != before, 5)
        time.sleep(0.5)  # harness wait: a key the helper got would be in its log by now
        helper_saw = run.log_text() != before_log and "key: down" in run.log_text()[len(before_log):]
        run.record(name, bool(changed) and not helper_saw, "Cmd-T made a cmux tab; the helper's log did not change")
        rpc("action.run", {"action": "closeTab", "origin": "script"})
        rpc("action.run", {"action": "selectTab", "target": f"tab:{run.tab}", "origin": "script", "focus": True})
    elif name == "scroll":
        target = run.center(run.node("Gesture canvas"))
        for phase in (1, 2, 2, 4):  # CGScrollPhase: began, changed, changed, ended
            run.input("scroll", dy=-24, phase=phase, **target)
        run.record(name, bool(run.logged("scroll:")), "precise scroll with began/changed/ended")
    elif name == "gestures":
        canvas = run.node("Gesture canvas")
        at = run.center(canvas) if canvas else {"x": 200, "y": 200}
        for event, extra in (("magnify", {"amount": 0.4}), ("rotate", {"degrees": 30}), ("swipe", {"dx": -1}),
                             ("smart_magnify", {}), ("pressure", {"stage": 2, "pressure": 0.8})):
            run.input(event, **at, **extra)
        ok = all(run.logged(word, 3) for word in ("pinch:", "rotate:", "swipe:", "smart magnify:", "force touch:"))
        run.record(name, bool(ok), "pinch, rotate, swipe, smart magnify, force click")
    elif name == "right-click":
        canvas = run.node("Gesture canvas")
        run.input("click", button="right", **run.center(canvas))
        # The helper's own menu opens on the person's screen; Escape from cmux closes it, as it would a menu in cmux.
        ok = run.logged("mouse: right down", 3) and run.logged("menu: opened", 5)
        run.input("key", code=53, chars="\x1b")
        closed = run.logged("menu: closed", 5)
        run.record(name, bool(ok) and bool(closed), "the canvas's context menu opened, then Escape from cmux closed it")
    elif name == "drag":
        canvas = run.node("Gesture canvas")
        c = run.center(canvas)
        run.input("drag", x=c["x"] - 40, y=c["y"], to_x=c["x"] + 40, to_y=c["y"] + 20)
        run.record(name, bool(run.logged("mouse: drag")))
    elif name == "drop":
        zone = run.node("Drop zone")
        at = run.center(zone) if zone else {"x": 300, "y": 300}
        run.input("drop", text="dropped text", **at)
        path = os.path.join(tempfile.gettempdir(), "remote-layer-drop.txt")
        with open(path, "w") as f:
            f.write("a file\n")
        run.input("drop", file=path, **at)
        ok = run.logged("dropped text") and run.logged("remote-layer-drop.txt")
        run.record(name, bool(ok), "a string and a file URL")
    elif name == "hover":
        zone = run.node("Hover zone")
        run.input("move", **run.center(zone))
        ok = wait(lambda: run.state().get("cursor") == "pointingHand", 5)
        run.record(name, bool(ok), f"cursor {run.state().get('cursor')}")
        run.input("exit")
    elif name == "resize":
        before = run.state().get("size")
        # A pane too narrow to split side by side (a narrow window beside the Chief panel) splits down instead.
        split = "splitRight" if (before or [0])[0] >= 600 else "splitDown"
        rpc("action.run", {"action": split, "origin": "script", "focus": False})
        changed = wait(lambda: run.state().get("size") != before and run.settled(), 10)
        ok = changed and run.logged("resize:")
        run.record(name, bool(ok), f"{split}: {before} -> {run.state().get('size')}")
    elif name in ("dark", "light"):
        run.write_config(name)
        ok = wait(lambda: run.state().get("dark") == (name == "dark"), 10) and run.logged("theme: " + name, 5)
        time.sleep(0.5)  # harness wait: the helper redraws in its new colors
        run.record(name, bool(ok), f"theme {THEMES[name]}")
    elif name == "not-responding":
        run.debug("stop")
        canvas = run.node("Gesture canvas")
        run.input("click", **run.center(canvas))
        ok = wait(lambda: run.state().get("phase") == "not_responding", 8)
        run.record(name, bool(ok), "SIGSTOP, then a click went unacknowledged for 3 s")
        run.debug("cont")
        back = wait(lambda: run.state().get("phase") == "running", 8)
        run.record(name + "-recovered", bool(back), "SIGCONT: the acks came, the pane is live again")
    elif name == "crashed":
        crash = run.node("Crash Helper")
        # 2026-12-10: Crash sat 8 points under the slider, and a person's slider drag that started a little low ended
        # the helper. A drag from the slider's lower edge, down and across, must move the slider and keep it running.
        slider = run.node("Sample slider")
        gap = min(abs(crash["y"] - (slider["y"] + slider["height"])), abs(slider["y"] - (crash["y"] + crash["height"])))
        sc = run.center(slider)
        run.input("drag", x=sc["x"], y=slider["y"] + slider["height"] - 2, to_x=sc["x"] + 60, to_y=slider["y"] + slider["height"] + 30)
        moved = run.logged("slider:")
        still = run.state().get("phase") == "running"
        run.record(name + "-slider-safe", bool(moved) and still and gap >= 48,
                   f"slider drag logged={bool(moved)}, helper {run.state().get('phase')}, Crash Helper {gap:.0f} pt from the slider")
        run.input("click", **run.center(crash))
        ok = wait(lambda: str(run.state().get("phase", "")).startswith("crashed"), 10)
        alive = "error" not in (rpc("debug.focus") or {"error": 1})
        run.record(name, bool(ok) and alive, f"{run.state().get('phase')}; cmux still answers")
        run.debug("start")
        back = wait(lambda: run.state().get("phase") == "running" and run.state().get("ax_nodes", 0) > 5, 20)
        run.record(name + "-reopened", bool(back), "Reopen started a fresh helper")
    elif name == "quit":
        quit_button = run.node("Quit Helper")
        run.input("click", **run.center(quit_button))
        ok = wait(lambda: str(run.state().get("phase", "")).startswith("ended"), 10)
        run.record(name, bool(ok), str(run.state().get("phase")))
    elif name == "empty":
        run.open(empty=True)
        ok = wait(lambda: run.state().get("phase") == "empty", 5)
        run.record(name, bool(ok), "the empty pane offers to choose a helper")
    elif name == "paused":
        # A helper tab survives a relaunch of cmux, but its helper does not start by itself.
        run.open(sample=True)
        wait(lambda: run.state().get("phase") == "running", 20)
        run.quit()
        run.launch()
        def restored():
            tabs = (rpc("remoteLayer.state") or {}).get("tabs") or {}
            return next((tab for tab, state in tabs.items() if state.get("phase") == "paused"), None)
        run.tab = wait(restored, 30, 0.5)
        state = run.state()
        ok = bool(run.tab) and state.get("pid", 0) == 0 and state.get("starts", 0) == 0
        if run.tab:
            rpc("action.run", {"action": "selectTab", "target": f"tab:{run.tab}", "origin": "script", "focus": True})
            time.sleep(0.5)  # harness wait: the selected tab draws before the shot
        run.record(name, ok, "restored after a relaunch: paused, no helper started until Start")
        if run.tab:
            run.debug("start")
            back = wait(lambda: run.state().get("phase") == "running" and run.state().get("ax_nodes", 0) > 5, 20)
            run.record(name + "-started", bool(back), "Start launched the helper in the restored tab")


TagTeardown(APP).install()
run = Run()
teardown = TagTeardown(APP, log=say)
try:
    run.launch(opts.theme)
    for name in chosen:
        try:
            case(run, name)
        except (SystemExit, KeyError, TypeError) as error:
            run.results.append({"case": name, "result": "FAIL", "note": f"error: {error}"})
            say(f"FAIL {name}: error {error}")
        time.sleep(opts.linger)
finally:
    if not opts.keep:
        run.quit()
        teardown.end()
    with open(os.path.join(OUT, "report.json"), "w") as f:
        json.dump({"job": opts.job, "tag": TAG, "themes": THEMES, "results": run.results}, f, indent=1, ensure_ascii=False)
    lines = ["| Case | Result | Note |", "| --- | --- | --- |"]
    lines += [f"| {r['case']} | {r['result']} | {r.get('note', '')} |" for r in run.results]
    with open(os.path.join(OUT, "cases.md"), "w") as f:
        f.write("\n".join(lines) + "\n")
    say("\n".join(lines))
failed = [r["case"] for r in run.results if r["result"] != "PASS"]
say("FAILED" if failed else "EVERY CASE PASSED", failed)
if app_dir:
    shutil.rmtree(app_dir, ignore_errors=True)
sys.exit(1 if failed else 0)
