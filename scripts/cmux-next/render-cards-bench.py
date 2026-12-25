#!/usr/bin/env python3
"""A chat of many live render cards, in cmux NEXT builds side by side on one Mac: does auto-running every card slow
the app down? (Leo, 2026-12-17, of cmux#86407 "auto-run sandboxed HTML render cards": "this one i just want to make
sure that it doesnt slow down the app!!!")

The chat: --renders turns, each with a completed `cmux mcp` render call whose page is busy (a requestAnimationFrame
canvas animation and a setInterval clock, about 5-20 KB; chat_open_agent.py `render: K DIR`), every fifth one
file-backed (render({path})), every seventh reply with ```html and ```svg fences (inline artifact previews), and
--turns normal answered turns between them. It is written once by the first arm's acpmux on a seeding daemon
(idle_cost_load.PeerDaemon, as chat-open-bench.py seeds) and copied under a fresh id into a fresh store for every
open, so every open is cold.

Each round runs every arm in turn (A, B, C, A, B, C, ...), each on a fresh launch (bench_memory.launch, in-tree pages
off so keys reach the chat's page window, as chat-size-ratio.py), and reads, in order:

  open_ms            the chat opened in a new workspace (agent.openSessionWorkspace + goToWorkspace) to its first
                     content (debug.chat_open_trace), idle
  bottom             the chat settled at its bottom: live iframes in the pane (debug.agent_pane query `iframe`),
                     render cards mounted and running, footprint of every process of the bundle, Chromium renderer
                     processes, then CPU % and wakeups/s of every process of the bundle over --idle-s seconds
  typing             --keys keys into the composer (debug.key, the page's typing_stats): key to frame and to paint
  fling              --flings full bottom-to-top scrolls over --fling-seconds (debug.agent_pane fling): the page's frame
                     intervals p50/p95/max and dropped frames, then iframes and footprint after them
  middle             a scroll back up to the transcript's middle, then the same as bottom
  panel              the last render card's Open (its side panel, ArtifactPanel.tsx), then iframes and --idle-s / 2 CPU
  restore_ms         the app quit (state kept) and launched again: the restored chat's first content from the
                     process start (launch trace), then iframes and --idle-s CPU of the restored chat
  load_*             an agent-like CPU load on every core (chat-open-bench.py Load): a fresh copy of the chat opened
                     cold, typing, flings and --idle-s of the app's own CPU under it
  snapshot           the pane as its engine draws it at the middle (debug.agent_pane snapshot), first round only

  render-cards-bench.py --arm base=/path/A.app --arm pr=/path/B.app --arm fix=/path/C.app --rounds 3 \\
      --json artifacts/render-cards/report.json --shots artifacts/render-cards
The table (median over rounds per arm and metric) prints between RENDER-CARDS-TABLE-BEGIN and -END. A fleet Mac
only (scripts/measure/render-cards.sh builds each arm at its commit): it launches apps and loads every core.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import bench_memory as bm  # noqa: E402
import idle_cost_load as icl  # noqa: E402
import in_tree_mode  # noqa: E402
from bench_power import wipe_state  # noqa: E402
from state_wait import wait_stable, wait_until  # noqa: E402
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "ci"))
import fresh_home_launch_smoke as smoke  # noqa: E402

AGENT = os.path.join(HERE, "chat_open_agent.py")
NCPU = os.cpu_count() or 8
RENDER_KINDS = ("cef-renderer", "cef-gpu", "webkit-webcontent", "webkit-gpu")


def say(*parts):
    print("render-cards:", *parts, flush=True)


# ---------------------------------------------------------------------------------------------------------------------
# The load (chat-open-bench.py Load's shape: CPU spinners, disk writers, metadata walks, readers).

SPIN_C = r"""#include <pthread.h>
static void*t(void*a){volatile unsigned long x=0;for(;;)x++;return 0;}
int main(){pthread_t th;for(int i=0;i<3;i++)pthread_create(&th,0,t,0);t(0);return 0;}
"""


class Load:
    def __init__(self, root):
        self.root = os.path.join(root, "load")
        os.makedirs(os.path.join(self.root, "tree"), exist_ok=True)
        source = os.path.join(self.root, "spin.c")
        with open(source, "w") as handle:
            handle.write(SPIN_C)
        self.spin = os.path.join(self.root, "spin")
        subprocess.run(["cc", "-O2", "-o", self.spin, source], check=True)
        for i in range(200):
            with open(os.path.join(self.root, "tree", f"f{i}"), "wb") as handle:
                handle.write(os.urandom(65536))
        self.groups: list[subprocess.Popen] = []

    def start(self):
        work = [[self.spin]] * (NCPU // 4 + 1)
        work += [["/bin/sh", "-c", f"while :; do dd if=/dev/zero of={self.root}/w$$ bs=1m count=256 2>/dev/null; "
                  f"rm -f {self.root}/w$$; done"]] * 2
        work += [["/bin/sh", "-c", "while :; do find /System/Library /usr -type f -size +1k >/dev/null 2>&1; done"]] * 2
        work += [["/bin/sh", "-c", f"while :; do cat {self.root}/tree/f* | shasum >/dev/null; done"]] * 2
        for argv in work:
            self.groups.append(subprocess.Popen(argv, start_new_session=True, stdout=subprocess.DEVNULL,
                                                stderr=subprocess.DEVNULL))

    def stop(self):
        for child in self.groups:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        for child in self.groups:
            child.wait()
        self.groups = []
        for name in os.listdir(self.root):
            if name.startswith("w"):
                os.remove(os.path.join(self.root, name))


# ---------------------------------------------------------------------------------------------------------------------
# The chat.

def seed_template(app, root, renders, turns):
    """The render chat as acpmux stores it (icl.read_chat), written by `app`'s acpmux on a seeding daemon."""
    pages = os.path.join(root, "render-pages")  # file-backed renders' pages: they outlive the seed, read by each arm
    peer = icl.PeerDaemon(app, os.path.join(root, "seed"), AGENT)
    peer.start()
    try:
        session = peer.new_chat("turn: 0")
        if not session:
            raise SystemExit("render-cards: the seeding daemon made no chat")
        prompts = []
        for k in range(renders):
            prompts.append(f"render: {k} {pages}")
            if turns and k % max(1, renders // max(1, turns)) == 0:
                prompts.append(f"turn: {k + 1}")
        for text in prompts:
            sent = peer.acpmux("send", session, text, timeout=120)
            if sent.returncode != 0:
                raise SystemExit(f"render-cards: send {text!r}: {(sent.stdout + sent.stderr).strip()[-2000:]}")
        return peer.read_chat(session), len(prompts) + 1
    finally:
        peer.stop()


def copy_chat(home, template, title):
    """`template` under a fresh id in the store at `home` (chat-open-bench.py copy_chat); the new id."""
    session = str(uuid.uuid4())
    swap = lambda data: data.replace(template["id"].encode(), session.encode())  # noqa: E731
    meta = json.loads(swap(template["meta"]))
    meta.update({"id": session, "name": title, "title": title, "updatedAt": int(time.time() * 1000), "status": "idle"})
    folder = os.path.join(home, "sessions", session)
    icl.private_dir(folder)
    icl.private_dir(os.path.join(folder, "events"))
    icl.private_write(os.path.join(folder, "session.json"), json.dumps(meta, indent=2).encode())
    for name, data in template["events"].items():
        icl.private_write(os.path.join(folder, "events", name), swap(data))
    return session


# ---------------------------------------------------------------------------------------------------------------------
# The app.

def rpc(sock, method, params=None, timeout=40):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(sock)
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while not buf.endswith(b"\n"):
                chunk = conn.recv(1 << 20)
                if not chunk:
                    break
                buf += chunk
        answer = json.loads(buf or b"{}")
    except (OSError, ValueError) as error:
        return {"error": f"{method}: {error}"}
    return {"error": answer["error"]} if answer.get("error") else answer.get("result")


class Run:
    """One arm's launched app on a state that outlives its launches (scratch HOME, acpmux store)."""

    def __init__(self, app, home):
        self.app_path = app
        self.env = in_tree_mode.apply("off", {"ACPMUX_HOME": home})
        self.pid = self.sock = self.scratch = None

    def launch(self, trace_launch=False):
        if self.scratch is None:
            self.pid, self.sock, self.scratch = bm.launch(self.app_path, {}, dict(self.env))
            self.env["HOME"] = os.path.join(self.scratch, "home")
            self.env["TMPDIR"] = os.path.join(self.scratch, "tmp") + "/"
            self.env["CMUX_NEXT_CONFIG_FILE"] = os.path.join(self.scratch, "cmux.json")
            self.sock_dir = os.path.dirname(self.sock)
        else:
            self.pid, self.sock = self.relaunch(["--chat-open-trace-launch"] if trace_launch else [])
        self.app = bm.App(self.app_path, self.sock)
        wait_until(self.app.ping, "the app's socket", timeout=60, interval=0.5, raise_on_timeout=False)

    def relaunch(self, args):
        """bench_memory.launch's direct launch on the existing scratch state (chat-open-bench.py relaunch)."""
        import plistlib
        with open(os.path.join(self.app_path, "Contents", "Info.plist"), "rb") as handle:
            binary = os.path.join(self.app_path, "Contents/MacOS", plistlib.load(handle)["CFBundleExecutable"])
        full = {"USER": os.environ.get("USER", ""), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation",
                "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,900"}
        full.update(self.env)
        with open(os.path.join(self.scratch, "app.log"), "a") as log:
            subprocess.Popen([binary, *args], env=full, stdout=log, stderr=log, stdin=subprocess.DEVNULL,
                             start_new_session=True)
        deadline = time.monotonic() + 90
        while time.monotonic() < deadline:
            pid = next((p for p, _, cmd in bm.process_table() if bm.is_binary(cmd, binary)), None)
            # The first launch's socket folder (bench_memory.launch found it), then the temp folders.
            path = bm.control_socket(self.app_path, pid, [self.sock_dir, "/tmp", full["TMPDIR"]]) if pid else None
            if path:
                return pid, path
            time.sleep(0.5)  # test script: waiting for the relaunched app's socket
        raise RuntimeError("the relaunched app opened no socket in 90 s" + bm.tail(os.path.join(self.scratch, "app.log")))

    def rpc(self, method, params=None, timeout=40):
        return rpc(self.sock, method, params, timeout)

    def pane(self, action, timeout=40, **params):
        got = self.rpc("debug.agent_pane", {"action": action, **params}, timeout=timeout)
        return got if isinstance(got, dict) else {"error": f"{action}: {got!r}"}

    def quit(self):
        self.rpc("action.run", {"action": "quitKeepSessions", "origin": "script"})
        if self.pid and not bm.wait_gone(self.pid, 30):
            bm.end_bundle(self.app_path)
        bm.end_bundle(self.app_path)

    def end(self):
        bm.end_bundle(self.app_path)
        if self.scratch:
            shutil.rmtree(self.scratch, ignore_errors=True)


def open_workspace(run, session):
    key = str(uuid.uuid4())
    opened = run.app.action("agent.openSessionWorkspace", focus=True, wait=False, session=session, key=key)
    if opened.get("error"):
        return opened
    deadline = time.monotonic() + 15
    while True:
        reply = run.app.action("goToWorkspace", focus=True, workspace=key)
        if not reply.get("error") or "not_found" not in json.dumps(reply.get("error")) or time.monotonic() > deadline:
            return {**opened, "key": key, "shown": reply}
        time.sleep(0.005)  # test script: the workspace is not listed yet


def traced_open(run, session, timeout=60):
    """Cold open to first content (ms), by the app's own chat-open trace; (ms or None, trace)."""
    armed = run.rpc("debug.chat_open_trace", {"action": "arm"})
    if not isinstance(armed, dict) or armed.get("error"):
        return None, {"error": f"arm: {armed}"}
    opened = open_workspace(run, session)
    trace = run.rpc("debug.chat_open_trace", {"action": "wait", "timeout_ms": int(timeout * 1000), "settle_ms": 600},
                    timeout=timeout + 30) or {}
    trace["open_reply"] = opened
    ms = trace.get("first_content_ms")
    return (float(ms) if isinstance(ms, (int, float)) else None), trace


def quiet(run, what, timeout):
    """Bounded wait for the bundle's processes to go quiet (chat-size-ratio.py quiet): False when they never did,
    which a page that animates forever never does; the read goes on either way."""
    def totals():
        cpu = footprint = 0
        for proc in bm.owned(run.pid, run.app_path):
            got = bm.usage(proc)
            if got is not None:
                footprint += got[1]
                cpu += got[3]
        return cpu, footprint, time.monotonic()
    state = {"prev": totals(), "calm": 0}

    def calmer():
        time.sleep(0.5)  # sleep-ok: the 0.5 s window the CPU and footprint deltas are read over
        now = totals()
        prev = state["prev"]
        busy = (now[0] - prev[0]) / 1e9 / max(1e-3, now[2] - prev[2])
        grew = abs(now[1] - prev[1]) / (1 << 20)
        state["prev"] = now
        state["calm"] = state["calm"] + 1 if busy < 0.1 and grew < 2 else 0
        return state["calm"] >= 2
    return bool(wait_until(calmer, what, timeout=timeout, interval=0, raise_on_timeout=False))


def frames_in_pane(run):
    """Live iframes and render cards mounted in the pane (the transcript is virtualized: only mounted rows count)."""
    out = {}
    for name, selector in (("iframes", "iframe"), ("render_cards", ".acpmux-render-card"),
                           ("render_cards_running", '.acpmux-render-card[data-running="true"]'),
                           ("render_frames", ".acpmux-render-card iframe")):
        reply = run.pane("query", selector=selector)
        out[name] = count_of(reply)
        if out[name] is None:
            out.setdefault("raw", {})[name] = str(reply)[:600]
    return out


def count_of(reply):
    if not isinstance(reply, dict) or reply.get("error"):
        return None
    for key in ("count", "matches", "total"):
        if isinstance(reply.get(key), int):
            return reply[key]
    for key in ("elements", "nodes", "results", "items", "matches"):
        if isinstance(reply.get(key), list):
            return len(reply[key])
    result = reply.get("result")
    if isinstance(result, dict):
        return count_of(result)
    if isinstance(result, list):
        return len(result)
    return None


def memory(run, label, measure=0.0):
    """The bundle's footprint, renderer count and (with `measure`) CPU % and wakeups/s summed over every process."""
    got = bm.sample(run.pid, run.app_path, label, 1, measure=measure)
    kinds = got.get("kinds") or {}
    out = {"footprint_mb": got.get("total_footprint_mb"),
           "renderers": (kinds.get("cef-renderer") or {}).get("count", 0),
           "render_mb": round(sum((kinds.get(k) or {}).get("footprint_mb", 0.0) for k in RENDER_KINDS), 1),
           "processes": len(got.get("processes") or []),
           "kinds": {k: {f: v.get(f) for f in ("count", "footprint_mb", "cpu_pct", "wakeups_per_s") if f in v}
                     for k, v in kinds.items()}}
    if measure:
        rows = got.get("processes") or []
        out["cpu_pct"] = round(sum(r.get("cpu_pct", 0.0) for r in rows), 2)
        out["wakeups_per_s"] = round(sum(r.get("wakeups_per_s", 0.0) for r in rows), 1)
        out["app_main_cpu_pct"] = round(sum(r.get("cpu_pct", 0.0) for r in rows if r.get("pid") == run.pid), 2)
    return out


def typing(run, keys):
    run.pane("reset_typing")
    focused = run.pane("focus_composer").get("focused")
    engine = run.pane("engine")
    target = {"target": "page", "pane": engine.get("pane")} if engine.get("engine") == "cef" else {}
    errors = 0
    for index in range(keys):
        reply = run.rpc("debug.key", dict(target, key="abcdefghijklmnopqrstuvwxyz"[index % 26]))
        errors += bool(isinstance(reply, dict) and reply.get("error"))
        time.sleep(0.08)  # sleep-ok: a fast typist's pace between keys, the measured input
    wait_stable(lambda: run.pane("typing_stats").get("keys"), "the typing stats after the last key", timeout=10,
                interval=0.1, reads=4, raise_on_timeout=False)
    stats = run.pane("typing_stats")
    pick = lambda stage: {k: (stats.get(stage) or {}).get(k) for k in ("p50_ms", "p95_ms", "max_ms")}  # noqa: E731
    return {"engine": engine.get("engine"), "focused": focused, "key_errors": errors, "keys": stats.get("keys"),
            "to_frame": pick("to_frame"), "to_paint": pick("to_paint"), "dropped_frames": stats.get("dropped_frames")}


def flings(run, count, seconds):
    out = []
    for _ in range(count):
        got = run.pane("fling", seconds=seconds, wait=True, timeout=max(60, seconds + 30))
        out.append({k: got.get(k) for k in ("frames", "p50_ms", "p95_ms", "p99_ms", "max_ms", "dropped_frames",
                                            "distance_px", "viewport_px", "rows", "error", "running")})
    return out


def to_middle(run, distance):
    """Back up to the transcript's middle: a fling of half the transcript from its bottom."""
    if not distance:
        return {"error": "no transcript distance"}
    return run.pane("fling", seconds=0.5, wait=True, distance_px=max(1, int(distance / 2)), timeout=60)


def to_bottom(run):
    return run.pane("fling", seconds=0.1, wait=True, distance_px=1, timeout=60)


def one_round(arm, app, template, root, opts, shots, first):
    """One arm's round on a fresh launch and a fresh store; its readings."""
    out = {"arm": arm}
    home = os.path.join(root, f"store-{arm}-{uuid.uuid4().hex[:8]}")
    icl.private_dir(home)
    icl.private_dir(os.path.join(home, "sessions"))
    session = copy_chat(home, template, f"Render cards {arm}")
    loaded_session = copy_chat(home, template, f"Render cards under load {arm}")
    wipe_state(app)
    run = Run(app, home)
    load = Load(root) if opts.load else None
    try:
        run.launch()
        problem = in_tree_mode.mismatch("off", in_tree_mode.read(lambda method: run.rpc(method)))
        if problem:
            out["error"] = problem
            return out
        out["engine_check"] = run.rpc("debug.cef", timeout=40) if first else None
        quiet(run, "the launched app", 20)
        out["launched"] = memory(run, "launched")
        ms, trace = traced_open(run, session)
        out["open_ms"] = ms
        out["open_engine"] = trace.get("engine")
        if ms is None:
            out["error"] = f"open: no first content ({str(trace.get('error') or trace.get('timed_out'))[:300]})"
            return out
        out["settled_quiet"] = quiet(run, "the opened chat", opts.settle)
        time.sleep(2)  # test script: the open's own reads end before the read of the settled chat
        out["bottom"] = {**frames_in_pane(run), **memory(run, "bottom", opts.idle_s)}
        say(arm, "bottom", json.dumps({k: out["bottom"].get(k) for k in ("iframes", "render_cards", "render_cards_running",
                                                                          "cpu_pct", "wakeups_per_s", "footprint_mb",
                                                                          "renderers")}))
        out["typing"] = typing(run, opts.keys)
        out["flings"] = flings(run, opts.flings, opts.fling_seconds)
        distance = next((f.get("distance_px") for f in out["flings"] if f.get("distance_px")), None)
        out["after_fling"] = {**frames_in_pane(run), **memory(run, "after_fling")}
        to_middle(run, distance)
        time.sleep(2)  # test script: the cards near the new place mount and start
        out["middle"] = {**frames_in_pane(run), **memory(run, "middle", opts.idle_s)}
        if first and shots:
            path = os.path.join(shots, f"render-cards-{arm}.png")
            out["snapshot"] = run.pane("snapshot", path=path)
        say(arm, "middle", json.dumps({k: out["middle"].get(k) for k in ("iframes", "render_cards", "render_cards_running",
                                                                          "cpu_pct", "wakeups_per_s", "footprint_mb",
                                                                          "renderers")}))
        to_bottom(run)
        clicked = run.pane("click", selector=".acpmux-render-card .cv-iconbtn")
        out["panel_click"] = {k: clicked.get(k) for k in ("error", "clicked", "matched")} if isinstance(clicked, dict) else clicked
        time.sleep(3)  # test script: the side panel opens and draws its page
        out["panel"] = {**frames_in_pane(run), **memory(run, "panel", opts.idle_s / 2)}
        # Relaunch: the restored chat from the process start.
        run.quit()
        run.launch(trace_launch=True)
        trace = run.rpc("debug.chat_open_trace", {"action": "wait", "timeout_ms": 30000, "settle_ms": 600},
                        timeout=60) or {}
        out["restore_ms"] = trace.get("first_content_ms") if isinstance(trace.get("first_content_ms"), (int, float)) else None
        quiet(run, "the restored chat", opts.settle)
        time.sleep(2)  # test script: as after the cold open
        out["restored"] = {**frames_in_pane(run), **memory(run, "restored", opts.idle_s)}
        if load:
            load.start()
            time.sleep(opts.load_settle)  # test script: the load reaches steady state
            ms, trace = traced_open(run, loaded_session, timeout=120)
            out["load_open_ms"] = ms
            time.sleep(3)  # test script: the open's reads under load
            out["load_typing"] = typing(run, opts.keys)
            out["load_flings"] = flings(run, opts.flings, opts.fling_seconds)
            to_bottom(run)
            out["load_bottom"] = {**frames_in_pane(run), **memory(run, "load_bottom", opts.idle_s)}
            load.stop()
        return out
    except Exception as error:  # noqa: BLE001 - one arm's failure is that round's reading, not the run's end
        out["error"] = f"{type(error).__name__}: {error}"[:600]
        return out
    finally:
        if load:
            load.stop()
        run.end()
        shutil.rmtree(home, ignore_errors=True)


# ---------------------------------------------------------------------------------------------------------------------
# The table.

METRICS = (
    ("open_ms", "cold open, idle (ms)", lambda r: r.get("open_ms")),
    ("restore_ms", "restore after relaunch (ms)", lambda r: r.get("restore_ms")),
    ("load_open_ms", "cold open, under load (ms)", lambda r: r.get("load_open_ms")),
    ("fling_p50", "scroll frame p50, idle (ms)", lambda r: med([f.get("p50_ms") for f in r.get("flings") or []])),
    ("fling_p95", "scroll frame p95, idle (ms)", lambda r: med([f.get("p95_ms") for f in r.get("flings") or []])),
    ("fling_max", "scroll frame max, idle (ms)", lambda r: mx([f.get("max_ms") for f in r.get("flings") or []])),
    ("fling_dropped", "scroll dropped frames, idle", lambda r: med([f.get("dropped_frames") for f in r.get("flings") or []])),
    ("load_fling_p50", "scroll frame p50, load (ms)", lambda r: med([f.get("p50_ms") for f in r.get("load_flings") or []])),
    ("load_fling_p95", "scroll frame p95, load (ms)", lambda r: med([f.get("p95_ms") for f in r.get("load_flings") or []])),
    ("load_fling_max", "scroll frame max, load (ms)", lambda r: mx([f.get("max_ms") for f in r.get("load_flings") or []])),
    ("key_frame_p50", "key to frame p50, idle (ms)", lambda r: dig(r, "typing", "to_frame", "p50_ms")),
    ("key_frame_p95", "key to frame p95, idle (ms)", lambda r: dig(r, "typing", "to_frame", "p95_ms")),
    ("key_paint_p95", "key to paint p95, idle (ms)", lambda r: dig(r, "typing", "to_paint", "p95_ms")),
    ("load_key_frame_p95", "key to frame p95, load (ms)", lambda r: dig(r, "load_typing", "to_frame", "p95_ms")),
    ("load_key_paint_p95", "key to paint p95, load (ms)", lambda r: dig(r, "load_typing", "to_paint", "p95_ms")),
    ("bottom_cpu", "idle CPU %, at bottom (all processes)", lambda r: dig(r, "bottom", "cpu_pct")),
    ("bottom_wakeups", "idle wakeups/s, at bottom", lambda r: dig(r, "bottom", "wakeups_per_s")),
    ("middle_cpu", "idle CPU %, at middle", lambda r: dig(r, "middle", "cpu_pct")),
    ("middle_wakeups", "idle wakeups/s, at middle", lambda r: dig(r, "middle", "wakeups_per_s")),
    ("restored_cpu", "idle CPU %, restored chat", lambda r: dig(r, "restored", "cpu_pct")),
    ("panel_cpu", "idle CPU %, side panel open", lambda r: dig(r, "panel", "cpu_pct")),
    ("load_cpu", "app CPU % under load, at bottom", lambda r: dig(r, "load_bottom", "cpu_pct")),
    ("bottom_mb", "footprint MB, at bottom (all processes)", lambda r: dig(r, "bottom", "footprint_mb")),
    ("middle_mb", "footprint MB, at middle", lambda r: dig(r, "middle", "footprint_mb")),
    ("after_fling_mb", "footprint MB, after full scrolls", lambda r: dig(r, "after_fling", "footprint_mb")),
    ("bottom_renderers", "CEF renderer processes, at bottom", lambda r: dig(r, "bottom", "renderers")),
    ("after_fling_renderers", "CEF renderer processes, after scrolls", lambda r: dig(r, "after_fling", "renderers")),
    ("bottom_iframes", "live iframes in pane, at bottom", lambda r: dig(r, "bottom", "iframes")),
    ("middle_iframes", "live iframes in pane, at middle", lambda r: dig(r, "middle", "iframes")),
    ("after_fling_iframes", "live iframes in pane, after scrolls (at top)", lambda r: dig(r, "after_fling", "iframes")),
    ("restored_iframes", "live iframes in pane, restored", lambda r: dig(r, "restored", "iframes")),
    ("bottom_cards", "render cards mounted, at bottom", lambda r: dig(r, "bottom", "render_cards")),
    ("bottom_running", "render cards running, at bottom", lambda r: dig(r, "bottom", "render_cards_running")),
    ("middle_running", "render cards running, at middle", lambda r: dig(r, "middle", "render_cards_running")),
)


def num(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def med(values):
    got = [v for v in (num(x) for x in values) if v is not None]
    return round(statistics.median(got), 2) if got else None


def mx(values):
    got = [v for v in (num(x) for x in values) if v is not None]
    return max(got) if got else None


def dig(record, *keys):
    for key in keys:
        if not isinstance(record, dict):
            return None
        record = record.get(key)
    return num(record)


def table(results, arms):
    summary = {}
    for key, _label, read in METRICS:
        summary[key] = {}
        for arm in arms:
            values = [read(r) for r in results["rounds"] if r.get("arm") == arm and not r.get("error")]
            got = [v for v in values if v is not None]
            summary[key][arm] = {"median": round(statistics.median(got), 2) if got else None,
                                 "values": got}
    lines = ["| metric | " + " | ".join(arms) + " |", "|---|" + "---|" * len(arms)]
    for key, label, _read in METRICS:
        cells = []
        for arm in arms:
            cell = summary[key][arm]
            cells.append("-" if cell["median"] is None else f"{cell['median']:g} ({', '.join(f'{v:g}' for v in cell['values'])})")
        lines.append(f"| {label} | " + " | ".join(cells) + " |")
    failed = [f"{r['arm']}: {r['error']}" for r in results["rounds"] if r.get("error")]
    if failed:
        lines.append("")
        lines += [f"FAILED round {line}" for line in failed]
    return summary, "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--arm", action="append", required=True, help="LABEL=/path/App.app (repeat; the order is the round order)")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--renders", type=int, default=64)
    parser.add_argument("--turns", type=int, default=24, help="normal answered turns mixed between the render turns")
    parser.add_argument("--idle-s", type=float, default=30)
    parser.add_argument("--keys", type=int, default=40)
    parser.add_argument("--flings", type=int, default=2)
    parser.add_argument("--fling-seconds", type=float, default=4)
    parser.add_argument("--settle", type=float, default=20, help="the most seconds waited for the app to go quiet")
    parser.add_argument("--no-load", dest="load", action="store_false", help="skip the under-load phase")
    parser.add_argument("--load-settle", type=float, default=6)
    parser.add_argument("--json", required=True)
    parser.add_argument("--md")
    parser.add_argument("--shots", help="folder for the first round's pane snapshot per arm")
    opts = parser.parse_args()
    arms = {}
    for spec in opts.arm:
        label, _, path = spec.partition("=")
        if not label or not os.path.isdir(path):
            parser.error(f"--arm LABEL=/path/App.app: {spec!r}")
        arms[label] = os.path.realpath(path.rstrip("/"))
    if opts.shots:
        os.makedirs(opts.shots, exist_ok=True)
    root = tempfile.mkdtemp(prefix="render-cards-")
    results = {"host": socket.gethostname(), "ncpu": NCPU, "arms": arms, "rounds": [],
               "model": subprocess.run(["sysctl", "-n", "hw.model"], capture_output=True, text=True).stdout.strip(),
               "started": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
               "options": {k: v for k, v in vars(opts).items() if k != "arm"}}
    signal.signal(signal.SIGTERM, bm.interrupted)
    try:
        first_app = next(iter(arms.values()))
        say("seeding", opts.renders, "render turns and", opts.turns, "turns on", os.path.basename(first_app))
        started = time.monotonic()
        template, prompts = seed_template(first_app, root, opts.renders, opts.turns)
        results["seed"] = {"seconds": round(time.monotonic() - started, 1), "prompts": prompts,
                           "bytes": sum(len(v) for v in template["events"].values())}
        say("seeded", json.dumps(results["seed"]))
        for index in range(opts.rounds):
            for arm, app in arms.items():
                with smoke.DefaultsAside(bm_bundle_id(app), tempfile.gettempdir()):
                    record = one_round(arm, app, template, root, opts, opts.shots, first=index == 0)
                record["round"] = index
                results["rounds"].append(record)
                say(f"round {index} {arm}:", json.dumps({k: record.get(k) for k in
                    ("error", "open_ms", "restore_ms", "load_open_ms")}))
                with open(opts.json, "w") as handle:  # every round kept as it lands: a stalled teardown loses nothing
                    json.dump(results, handle, indent=1)
    finally:
        summary, text = table(results, list(arms))
        results["summary"] = summary
        with open(opts.json, "w") as handle:
            json.dump(results, handle, indent=1)
        if opts.md:
            with open(opts.md, "w") as handle:
                handle.write(text + "\n")
        print("RENDER-CARDS-TABLE-BEGIN\n" + text + "\nRENDER-CARDS-TABLE-END", flush=True)
        shutil.rmtree(root, ignore_errors=True)
    return 1 if any(r.get("error") for r in results["rounds"]) else 0


def bm_bundle_id(app):
    import plistlib
    with open(os.path.join(app, "Contents", "Info.plist"), "rb") as handle:
        return plistlib.load(handle)["CFBundleIdentifier"]


if __name__ == "__main__":
    raise SystemExit(main())
