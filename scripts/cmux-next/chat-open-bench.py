#!/usr/bin/env python3
"""Click to first content for agent chats in cmux NEXT, idle and under load (Leo, 2026-10-29:
"i also like the way it just loads in the subagent stuff instantly :(" / "as in i want ours to load
fast too :(" / "but i also wonder how much of this is simply putting the desktop at higher priority?").

Four opens, each timed by the app's own chat-open trace (`debug.chat_open_trace`: from the action
to the first frame the pane shows the chat's content, with every surface the pane showed between):

  sidebar    a chat never opened in this app's life, opened in a new workspace and shown
             (`agent.openSessionWorkspace`, then `workspace.selectLast`: the action alone makes the
             workspace and never shows it, so a sidebar click's open is the two)
  reopen     a chat this app showed before, opened again in a new workspace
  subagent   a click on a subagent's line in its chat's transcript (`debug.agent_pane click`),
             which opens the subagent's pane (`chat.subagentPane`)
  subagent_column  the third subagent clicked open from one chat: the first two (unmeasured) fill the right
             column (a split right, then one below it), so this one opens as a tab in the column's lower pane,
             as most of a working chat's subagent clicks do (Leo, 2026-11-05: "things just don't open
             up fast enough on the right. links. subagents. all")
  big        a chat of --turns turns (thousands), never opened before
  bloated    a chat whose log is mostly repeated tool_call_update records (--bloat calls x
             updates x KiB, every update re-sending the whole output), as long Codex and Claude
             Code commands leave acpmux's log today (one 152 MB log on Leo's Mac: 27,564 updates
             for 223 calls)
  restore    the app quit and launched again on the same state: the restored chat's pane, timed
             from the process start (a launch trace, CMUX_CHAT_OPEN_TRACE_LAUNCH=1)
  relaunched a chat read and left before the app quit and launched again, opened again in a new
             workspace after the relaunch, as a sidebar or link open of another session's chat
             does (Leo, 2026-11-05: "There's no reason for them to have a delay, even under
             load."): the app's memory holds nothing of it, only what it kept on disk
  click      a mouse click on the sidebar row of a chat never shown in this app's life (its workspace made in
             the background, so the click makes its pane): judged from pixels, not the page's mark
  click_again  a click back onto the row of a chat shown before and left (its page kept)
  click_hover  a click on the row of a chat never shown, after the pointer rested on that row for --hover-ms
             (`debug.pointer_hover`, the sidebar's hover path), as a person's pointer does before a click
Each click case also samples the app's footprint (every process of the bundle) before its first round and
after its last: every round leaves its chat's page kept, so the difference over the rounds is the memory one
kept chat costs (`memory` in the JSON, and the table's last lines).

The click cases read the window as the window server composited it, frame after frame, from the click
(`debug.new_tab frame_strip` with gesture `mouse`, `above` so the Chromium page is in it: read through
ScreenCaptureKit when the process lacks the Screen Recording grant, as on a fleet step, since the window list
then leaves the page out; each record's `capture` says which) until the pane
stops changing, and report click to first content frame, click to final frame, whether those are the same
frame, and how far the transcript's rows moved after the page first drew them (`layout_watch`, started at the
click): chat_open_frames.py (Leo, 2026-11-03: the final view on the first frame, never "text first and the
real view a second later"; a cold local chat at its final frame in under 300 ms). They run first in each
condition, while the sidebar is short, so every row is on screen.

each under four conditions, so the share that is CPU priority separates from the share that is the
app's own path:

  idle           nothing else runs
  load           an agent-like load at default priority: CPU spinners on every core, disk writers,
                 metadata walks and readers (the load of the QoS lane's probe, bench.sh)
  load_utility   the same load at utility QoS, CPU and disk (`taskpolicy -c utility -d utility`:
                 the tier acpmux gives agent hosts)
  load_nice      the same load at nice 20: the app's UI raised relative to it by priority alone
                 (an unprivileged script cannot raise the app itself; this is the same gap)

The chats come from a seeding daemon (idle_cost_load.PeerDaemon) on chat_open_agent.py: one
template of each shape, written by acpmux itself, copied into the app's store under fresh ids, so
every cold open is a chat no page of this app has read. --sessions more short chats fill the
store's list, as a long-used daemon's does.
The templates are cached on the worker (chat_open_seed_cache.py: keyed by the seed inputs, the
template generator's sources and acpmux's store schema), so the arms of an A/B seed a 10,000-turn
chat once; every run still copies them into a fresh store under fresh ids. --no-seed-cache seeds again.

Every number is from this app's own clock; the per-open record keeps each trace's marks, the
surfaces it showed (`frames`: a flash is a return to an empty surface after content), the page's
own timing and the new page's acpmux wire log (`acp_log`: which requests the open waited on).

Runs on a fleet mini through scripts/measure/chat-open.sh, never on an interactive Mac:
  chat-open-bench.py --app BUNDLE [--runs 3] [--turns 3000] [--sessions 1500]
                     [--conditions idle,load,load_utility,load_nice] [--cases sidebar,reopen,subagent,big,restore]
                     [--json FILE] [--md FILE]
The table is also printed between CHAT-OPEN-TABLE-BEGIN and -END. A fleet step returns ONE file (`cmux-ci run
--artifact` takes a single path; a second one replaces the first), so ask for artifacts/chat-open.json: it has
every open's marks, frames, page timing and wire log, and the table can be rebuilt from it.
The bundle's defaults are set aside for the run and emptied at each condition's start (a new HOME is not enough:
cfprefsd keeps them in the account's real preferences, with the app's last launch snapshot path); each launch
records what it read (`defaults_before`: key names and cmuxNext.launchSnapshotPath.* values) per condition and on
each relaunched and restore open.
Kills only the processes it started (the app it launched through bench_memory, the seeding daemon,
and the load's own process groups).

`--fork-open` runs fork-open-bench.py instead (a chat forked to a split, a tab or a workspace) with the
other arguments, so scripts/measure/chat-open.sh measures a fork at any commit: a new scripts/measure
script runs only once it is on feat-cmux-next.
"""
import os as _os
import sys as _sys

if "--fork-open" in _sys.argv[1:]:
    _fork = _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "fork-open-bench.py")
    _os.execv(_sys.executable, [_sys.executable, _fork, *[a for a in _sys.argv[1:] if a != "--fork-open"]])
import argparse
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import bench_memory as bm  # noqa: E402
import idle_cost_load as icl  # noqa: E402
from bench_power import wipe_state  # noqa: E402  (the tagged app's saved state under the real ~/Library)
import chat_open_frames as cof  # noqa: E402
import bench_page_engine  # noqa: E402
from chat_open_summary import cell, engine_of, invalid_reason, judge_engine, page_engines, spare_pool, summarize  # noqa: E402
import chat_open_seed_cache as seed_cache  # noqa: E402
from state_wait import wait_stable, wait_until  # noqa: E402
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "ci"))
import fresh_home_launch_smoke as smoke  # noqa: E402  (DefaultsAside, defaults_before: the bundle's real defaults)

parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
parser.add_argument("--app", required=True)
parser.add_argument("--runs", type=int, default=3)
parser.add_argument("--turns", type=int, default=3000)
parser.add_argument("--storm-chats", type=int, default=6,
                    help="storm: the long chats (--turns each), one per workspace, that the storm switches between")
parser.add_argument("--storm-rounds", type=int, default=8, help="storm: passes over the storm's workspaces")
parser.add_argument("--storm-gap", type=float, default=0.08,
                    help="storm: seconds between switches (a person's fast clicking; shorter than a long chat's hide)")
parser.add_argument("--small-turns", type=int, default=30)
parser.add_argument("--subagents", type=int, default=0, help="subagents in the subagent chat (default: --runs + 1)")
parser.add_argument("--bloat", default="20 400 5", help="calls, updates per call, KiB per update")
parser.add_argument("--sessions", type=int, default=1500)
parser.add_argument("--conditions", default="idle,load,load_utility,load_nice")
parser.add_argument("--cases", default="click,click_again,sidebar,reopen,subagent,big,bloated,restore",
                    help="comma-separated cases, including opt-in scroll_restore (requires CEF)")
parser.add_argument("--hover-ms", type=float, default=300,
                    help="click_hover: how long the pointer rests on the row before the click")
parser.add_argument("--trace-clicks", action="store_true",
                    help="click cases: also arm the app's chat-open trace before each click (`trace` in the record: its marks, "
                         "from the arm, about 120 ms before the click, and the surfaces the pane showed)")
parser.add_argument("--strip-ms", type=float, default=2500, help="click cases: how long the frame strip records after the click")
parser.add_argument("--strip-tolerance", type=float, default=0.001,
                    help="click cases: the share of the content area's pixels that may differ for two frames to count as one "
                         "picture; under frame_strip's 0.002, since a near-empty terminal and a blank pane differ by about 0.0017")
parser.add_argument("--keep-frames", type=int, default=1,
                    help="click cases: the first N opens of each case keep their before, first-content and final frames in the JSON (base64 PNG)")
parser.add_argument("--settle-frames", type=int, default=10,
                    help="click cases: frames equal to the last that make the pane settled (the final frame starts them)")
parser.add_argument("--settle", type=float, default=6, help="seconds a load runs before the first open under it")
parser.add_argument("--config", default="{}", help="cmux.json for the app (JSON); workspaces.newPlacement stays bottom")
parser.add_argument("--record-launch", type=float, default=0,
                    help="restore: record each relaunch's windows for SECONDS from the first frame (the app's "
                         "--record-launch) into --launch-frames, and list the pictures the quit saved")
parser.add_argument("--launch-frames", default="artifacts/launch-frames.tar.gz",
                    help="with --record-launch: the archive of every relaunch's recorded frames (.tar.gz is added when missing)")
parser.add_argument("--backdrop", choices=["opaque", "frosted", "glass", "glass-clear"], default="opaque",
                    help="the window material (appearance.backgroundBlur at 85%% opacity; opaque leaves the default): "
                         "a page over a translucent window is clear, which a saved picture must keep")
parser.add_argument("--tag", default="chatopen", help="the tag the app was built with (its state folder)")
parser.add_argument("--no-seed-cache", action="store_true",
                    help="seed every template on the daemon again, neither reading nor writing the worker's seed cache")
parser.add_argument("--capture-check", action="store_true",
                    help="only say whether this process (and so the app it launches) may read the screen "
                         "(screen_capture_check.py) into --json, then exit: nothing is launched (scripts/measure/chat-open.sh "
                         "with --app=PATH builds nothing)")
parser.add_argument("--page-engine", choices=bench_page_engine.WANTED, default="any",
                    help="the engine that each open's page must run in (decision 2026-11-16). `cef` or `webkit`: an open in "
                         "another engine, or one that showed content with no engine said, is no number; its case reads "
                         "FAILED (reason other_engine), gives no median and no memory per kept page, and the bench exits 1. "
                         "`any` (the default) refuses no open: the table's `page engine` lines say what ran. With `cef` the "
                         "bench asks the app one time at its first launch and stops there when the app has no Chromium. "
                         "scripts/measure/chat-open.sh asks `cef` unless --allow-no-chromium")
parser.add_argument("--json")
parser.add_argument("--md")
opts = parser.parse_args()
if opts.capture_check:
    sys.exit(subprocess.run([sys.executable, os.path.join(HERE, "screen_capture_check.py"), "--embed-png",
                             *(["--json", opts.json] if opts.json else [])]).returncode)
APP = os.path.realpath(opts.app.rstrip("/"))
CONDITIONS = [c.strip() for c in opts.conditions.split(",") if c.strip()]
CASES = [c.strip() for c in opts.cases.split(",") if c.strip()]
CLICK_CASES = ("click", "click_again", "click_hover")
# The click cases go first in a condition: each makes a sidebar row, and a row below the sidebar's fold can't be clicked.
CASES = [c for c in CASES if c in CLICK_CASES] + [c for c in CASES if c not in CLICK_CASES]
# subagent_column clicks three of one chat's subagents.
SUBAGENTS = opts.subagents or max(opts.runs + 1, 3)
# The cases that open the subagent template; seed_templates makes it only for them.
SUBAGENT_CASES = {"subagent", "subagent_column"}
# A new workspace goes last, so `workspace.selectLast` shows the one an open just made (the default
# placement is the top of the list). Over --config: another placement would show the wrong workspace.
BACKDROP = {} if opts.backdrop == "opaque" else {"appearance": {"backgroundBlur": opts.backdrop, "backgroundOpacity": 0.85}}
CONFIG = bm.merged(bm.merged(json.loads(opts.config), BACKDROP), {"workspaces": {"newPlacement": "bottom"}})
AGENT = os.path.join(HERE, "chat_open_agent.py")
NCPU = os.cpu_count() or 8
# How often an open asks again to show its workspace before the app lists it (open_workspace).
SHOW_POLL_S = 0.005


def say(*parts):
    print(" ".join(str(p) for p in parts), flush=True)


# ---------------------------------------------------------------------------------------------
# The load. Same shape as the QoS lane's probe (bench.sh), so their numbers and these compare.

SPIN_C = r"""#include <pthread.h>
static void*t(void*a){volatile unsigned long x=0;for(;;)x++;return 0;}
int main(){pthread_t th;for(int i=0;i<3;i++)pthread_create(&th,0,t,0);t(0);return 0;}
"""


class Load:
    PREFIX = {"load": [], "load_utility": ["taskpolicy", "-c", "utility", "-d", "utility"],
              "load_nice": ["nice", "-n", "20"]}

    def __init__(self, root):
        self.root = os.path.join(root, "load")
        os.makedirs(os.path.join(self.root, "tree"), exist_ok=True)
        source = os.path.join(self.root, "spin.c")
        with open(source, "w") as handle:
            handle.write(SPIN_C)
        self.spin = os.path.join(self.root, "spin")
        subprocess.run(["cc", "-O2", "-o", self.spin, source], check=True)
        for i in range(400):
            with open(os.path.join(self.root, "tree", f"f{i}"), "wb") as handle:
                handle.write(os.urandom(65536))
        self.groups: list[subprocess.Popen] = []

    def start(self, condition):
        prefix = self.PREFIX[condition]
        work = [[self.spin]] * (NCPU // 4 + 1)
        work += [["/bin/sh", "-c", f"while :; do dd if=/dev/zero of={self.root}/w$$ bs=1m count=256 2>/dev/null; "
                  f"rm -f {self.root}/w$$; done"]] * 2
        work += [["/bin/sh", "-c", "while :; do find /System/Library /usr -type f -size +1k >/dev/null 2>&1; done"]] * 2
        work += [["/bin/sh", "-c", f"while :; do cat {self.root}/tree/f* | shasum >/dev/null; done"]] * 2
        for argv in work:
            # Each in a process group of its own, so stop() ends exactly what this started.
            self.groups.append(subprocess.Popen(prefix + argv, start_new_session=True,
                                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))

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


def load_average():
    return subprocess.run(["sysctl", "-n", "vm.loadavg"], capture_output=True, text=True).stdout.strip()


# ---------------------------------------------------------------------------------------------
# The chats.

def copy_chat(home, template, title):
    """`template` (icl.read_chat) under a fresh id in the store at `home`; the new id."""
    session = str(uuid.uuid4())
    swap = lambda data: data.replace(template["id"].encode(), session.encode())  # noqa: E731
    meta = json.loads(swap(template["meta"]))
    now = int(time.time() * 1000)
    meta.update({"id": session, "name": title, "title": title, "updatedAt": now, "status": "idle"})
    folder = os.path.join(home, "sessions", session)
    icl.private_dir(folder)
    icl.private_dir(os.path.join(folder, "events"))
    icl.private_write(os.path.join(folder, "session.json"), json.dumps(meta, indent=2).encode())
    for name, data in template["events"].items():
        icl.private_write(os.path.join(folder, "events", name), swap(data))
    return session


def subagent_template_fault(template, count):
    """Why the subagent template would not draw its subagents as their own lines, or None. The page folds a
    child's event into its subagent (subagentFold.ts ``ownerOf``) by its `acpmux.subagent` tag or by a session id
    a `subagent_spawned` named before it; any other child event draws as the chat's own. A template seeded so
    (2026-11-05: 328 KB instead of about 307 KB) drew every child's work inline with no subagent line to click,
    so all 20 opens of a pair failed "no visible element matches" on both arms."""
    lines = []
    for name in sorted(template["events"]):
        for raw in template["events"][name].splitlines():
            try:
                lines.append(json.loads(raw))
            except ValueError:
                continue
    lines.sort(key=lambda line: line.get("seq") or 0 if isinstance(line, dict) else 0)
    spawned, faults = [], []
    for line in lines:
        params = ((line.get("msg") or {}).get("params") or {}) if isinstance(line, dict) else {}
        update = params.get("update")
        if not isinstance(update, dict):
            continue
        session = params.get("sessionId")
        tag = ((params.get("_meta") or {}).get("acpmux") or {}).get("subagent")
        tag = tag.get("id") if isinstance(tag, dict) else tag
        kind = update.get("sessionUpdate")
        if kind == "subagent_spawned":
            spawned.append(update.get("subagentSessionId"))
            continue
        # A child is chat_open_agent.py's `<chat>-sub-<k>` session, or whatever the hub tagged; any other session
        # id is the chat's own, however acpmux named it.
        owner = tag or (session if "-sub-" in str(session or "") else None)
        if kind == "subagent_state_update":
            continue
        if owner is None:
            if "-sub-" in str(update.get("toolCallId") or ""):
                faults.append(f"a subagent's call {update.get('toolCallId')} is stored as the chat's own")
            continue
        if owner not in spawned:
            faults.append(f"{owner}'s {kind} comes before its spawn")
    if len(set(spawned)) != count:
        faults.insert(0, f"spawned {len(set(spawned))} of {count} subagents")
    return "; ".join(list(dict.fromkeys(faults))[:3]) or None


def seed_templates(root):
    """The template chats, from the worker's seed cache (chat_open_seed_cache.py) when it has them,
    else written by acpmux on a seeding daemon and cached. Each entry is keyed by its own inputs and
    the sources that shape it, so the arms of an A/B (different app builds, the same templates)
    seed once. The templates, how long getting them took and each entry's cache result."""
    started = time.monotonic()
    # Only the templates the asked cases open: a run of `relaunched` alone seeds no subagent chat, so a seed agent
    # that spawns no subagents can't stop it (2026-11-16: "spawned 0 of 5 subagents" ended a relaunched A/B).
    specs = {"small": {"turns": opts.small_turns}}
    if SUBAGENT_CASES & set(CASES):
        specs["subagent"] = {"subagents": SUBAGENTS}
    if {"big", "storm", "scroll_restore"}.intersection(CASES):
        specs["big"] = {"turns": opts.turns}
    if "bloated" in CASES:
        specs["bloated"] = {"bloat": opts.bloat}
    specs["store"] = {}  # the answered and closed chats seed_store copies, made last as before
    cache_root = None if opts.no_seed_cache else seed_cache.default_root()
    got, keys, result = {}, {}, {}
    check = "ok"
    if cache_root:
        digest = seed_cache.source_digest(icl.bundled_acpmux(APP))
        for name, inputs in specs.items():
            keys[name] = seed_cache.entry_key(name, inputs, digest)
            got[name] = seed_cache.get(cache_root, keys[name])
            result[name] = "hit" if got[name] else "miss"
        # A cached subagent template that would draw no subagent line is seeded again, never used.
        fault = got.get("subagent") and subagent_template_fault(got["subagent"]["subagent"], SUBAGENTS)
        if fault:
            say(f"chat-open: the cached subagent template is unusable ({fault}); seeding it again")
            got["subagent"], result["subagent"], check = None, "miss", f"cached one unusable: {fault}"
    else:
        result = {name: "off" for name in specs}
    missing = [name for name in specs if not got.get(name)]
    if missing:
        peer = icl.PeerDaemon(APP, root, AGENT)
        peer.start()
        try:
            def chat(first, more):
                session = peer.new_chat(first)
                if not session:
                    raise SystemExit("chat-open: the seeding daemon made no chat")
                for text in more:
                    sent = peer.acpmux("send", session, text, timeout=120)
                    if sent.returncode != 0:
                        raise SystemExit(f"chat-open: send {text!r}: {(sent.stdout + sent.stderr).strip()[-2000:]}")
                return peer.read_chat(session)

            makers = {
                "small": lambda: {"small": chat("turn: 0", [f"turn: {i}" for i in range(1, opts.small_turns)])},
                "subagent": lambda: {"subagent": chat("turn: 0", ["turn: 1", f"subagents: {SUBAGENTS}"])},
                "big": lambda: {"big": chat("turn: 0", [f"turn: {i}" for i in range(1, opts.turns)])},
                "bloated": lambda: {"bloated": chat("turn: 0", [f"bloat: {opts.bloat}", "turn: 1"])},
                "store": lambda: dict(zip(("answered", "closed"), peer.templates())),
            }
            for name in missing:
                made_at = time.monotonic()
                got[name] = makers[name]()
                # A seed whose subagents would draw inline is made once more, then stops the bench: its opens
                # would all fail "no visible element matches" and say nothing about the app.
                fault = name == "subagent" and subagent_template_fault(got[name]["subagent"], SUBAGENTS)
                if fault:
                    say(f"chat-open: the seeded subagent template is unusable ({fault}); seeding it again")
                    got[name] = makers[name]()
                    again = subagent_template_fault(got[name]["subagent"], SUBAGENTS)
                    if again:
                        raise SystemExit(f"chat-open: seed invalid: the subagent template would draw no subagent line, "
                                         f"twice ({fault}; then {again})")
                    check = f"seeded again: {fault}"
                if cache_root:
                    seed_cache.put(cache_root, keys[name], specs[name], got[name], time.monotonic() - made_at)
        finally:
            peer.stop()
    if cache_root:
        seed_cache.prune(cache_root, keep=tuple(keys.values()))
    templates = {}
    for entry in got.values():
        templates.update(entry)
    return templates, time.monotonic() - started, result, check


def seed(root):
    """Templates written by acpmux on the seeding daemon (or the worker's seed cache), then the
    app's store: --sessions short chats for the list and fresh copies of each shape for every cold
    open, under fresh ids in a fresh store every run."""
    templates, seeded_s, cache_result, subagent_check = seed_templates(root)
    small, sub = templates["small"], templates.get("subagent")
    big, bloated = templates.get("big"), templates.get("bloated")
    answered, closed = templates["answered"], templates["closed"]
    stored_at = time.monotonic()
    home = os.path.join(root, "acpmux")
    filler = icl.seed_store(home, opts.sessions, 0.6, answered, closed)
    per = {}
    for condition in CONDITIONS:
        per[condition] = {
            "sidebar": [copy_chat(home, small, f"Sidebar {condition} {i}") for i in range(opts.runs)],
            "reopen": [copy_chat(home, small, f"Reopen {condition} {i}") for i in range(opts.runs)],
            "relaunched": [copy_chat(home, small, f"Relaunched {condition} {i}") for i in range(opts.runs)]
            if "relaunched" in CASES else [],
            "click": [copy_chat(home, small, f"Click {condition} {i}") for i in range(opts.runs)],
            "click_again": [copy_chat(home, small, f"Click again {condition} {i}") for i in range(opts.runs)],
            "click_hover": [copy_chat(home, small, f"Click hover {condition} {i}") for i in range(opts.runs)],
            "subagent": [copy_chat(home, sub, f"Subagents {condition} {i}") for i in range(opts.runs)]
            if "subagent" in CASES else [],
            "subagent_column": [copy_chat(home, sub, f"Subagent column {condition} {i}") for i in range(opts.runs)]
            if "subagent_column" in CASES else [],
            "big": [copy_chat(home, big, f"Big {condition} {i}") for i in range(opts.runs)] if big else [],
            "bloated": [copy_chat(home, bloated, f"Bloated {condition} {i}") for i in range(opts.runs)] if bloated else [],
            "scroll_restore": [copy_chat(home, big, f"Scroll restore {condition} {i}") for i in range(opts.runs)]
            if "scroll_restore" in CASES else [],
            "storm": [copy_chat(home, big, f"Storm {condition} {i}") for i in range(opts.storm_chats)]
            if "storm" in CASES and big else [],
        }
    sizes = {name: sum(len(v) for v in t["events"].values()) for name, t in
             (("small", small), ("subagent", sub), ("big", big), ("bloated", bloated)) if t}
    return home, per, {"seed_s": round(seeded_s, 1), "store_s": round(time.monotonic() - stored_at, 1),
                       "seed_cache": cache_result, "subagent_template": subagent_check, "filler": filler,
                       "template_bytes": sizes,
                       "turns": opts.turns, "small_turns": opts.small_turns, "subagents": SUBAGENTS}


# ---------------------------------------------------------------------------------------------
# The app.

class Run:
    """One launched app on a state that outlives its launches (HOME, config, acpmux store)."""

    def __init__(self, root, acpmux_home):
        self.root = root
        self.env = {"ACPMUX_HOME": acpmux_home}
        self.pid = None
        self.sock = None
        self.scratch = None
        self.defaults_before = {}

    def launch(self, trace_launch=False, record=None):
        env = dict(self.env)
        # What this launch reads from the bundle's defaults (main sets the domain aside for the run and empties it
        # at each condition's start): a relaunch's keys are this run's own.
        self.defaults_before = smoke.defaults_before(BUNDLE_ID) if BUNDLE_ID else {}
        if self.scratch is None:
            self.pid, self.sock, self.scratch = bm.launch(APP, CONFIG, env)
            self.env["HOME"] = os.path.join(self.scratch, "home")
            self.env["TMPDIR"] = os.path.join(self.scratch, "tmp") + "/"
            self.env["CMUX_NEXT_CONFIG_FILE"] = os.path.join(self.scratch, "cmux.json")
        else:
            # The argument, not CMUX_CHAT_OPEN_TRACE_LAUNCH: the app unsets every inherited CMUX*
            # variable but the CMUX_NEXT_* knobs at launch (LaunchIdentity.inheritedKeys), before
            # the trace reads it, so a launch trace armed by the variable never ran.
            args = ["--chat-open-trace-launch"] if trace_launch else []
            if record:
                # The app's own launch recorder (DebugWindowRecord): every window from its first frame,
                # into a folder that must exist.
                os.makedirs(record, exist_ok=True)
                args += ["--record-launch", record, "--record-launch-seconds", str(opts.record_launch)]
            self.pid, self.sock = relaunch(self.scratch, env, args)
        self.app = bm.App(APP, self.sock)
        deadline = time.monotonic() + 60
        while not self.app.ping() and time.monotonic() < deadline:
            time.sleep(0.5)  # test script: the app's socket answers once it runs

    def rpc(self, method, params=None, timeout=40):
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
                conn.settimeout(timeout)
                conn.connect(self.sock)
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

    def quit(self):
        """Quits as a person does (state saved), then makes sure every process of the bundle ended."""
        self.rpc("action.run", {"action": "quitKeepSessions", "origin": "script"})
        if self.pid and not bm.wait_gone(self.pid, 30):
            bm.end_bundle(APP)
        bm.end_bundle(APP)  # the bundle's daemons and helpers: this run's only (bm.launch checked)

    def saved_pictures(self, since=0.0):
        """The agent pages' pictures the last quit saved for this launch's first frame (AgentPaneLaunchImages).

        In the build's folder under Application Support (SidebarSnapshotFile.buildDirectory), which
        Foundation resolves from the account's own home, not the scratch HOME; both are read."""
        import pwd
        return tag_pictures([os.path.join(self.scratch or "", "home"), pwd.getpwuid(os.getuid()).pw_dir], opts.tag, since)

    def end(self):
        bm.end_bundle(APP)
        if self.scratch:
            shutil.rmtree(self.scratch, ignore_errors=True)


def tag_pictures(homes, tag, since=0.0):
    """The launch pictures under each home's `tags/<tag>/.../agent-pane-images` written at or after `since` (wall
    seconds). The account's home outlives this run: its folder is this tag's only (another tag that starts with
    this one's name, `chatopen2` for `chatopen`, is not it), and a picture older than `since` (the condition's
    start, when wipe_state removed this tag's folder) is another run's."""
    found = []
    # NEXT's own folder, and classic's for a build from before it (its link there is not followed).
    for home in homes:
        for parent in ("cmux-next", "cmux"):
            top = os.path.join(home, "Library", "Application Support", parent)
            for folder, _dirs, files in os.walk(top):
                parts = os.path.relpath(folder, top).split(os.sep)
                ours = any(parts[i:i + 2] == ["tags", tag] for i in range(len(parts) - 1))
                if os.path.basename(folder) != "agent-pane-images" or not ours:
                    continue
                for name in sorted(files):
                    try:
                        if os.stat(os.path.join(folder, name)).st_mtime >= since:
                            found.append(name)
                    except OSError:
                        pass
    return found


def bundle_id_of(app):
    import plistlib
    with open(os.path.join(app, "Contents", "Info.plist"), "rb") as handle:
        return plistlib.load(handle)["CFBundleIdentifier"]


# The app's bundle id, read in main: Run.launch records the defaults domain each launch reads.
BUNDLE_ID = None


def recorded(folder):
    """Whether the app's launch recorder finished in `folder`: every window it recorded wrote frames.json."""
    windows = [os.path.join(folder, name) for name in os.listdir(folder) if name.startswith("window-")] if os.path.isdir(folder) else []
    return bool(windows) and all(os.path.exists(os.path.join(window, "frames.json")) for window in windows)


def relaunch(scratch, env, args=()):
    """bench_memory.launch's direct launch, on an existing scratch state."""
    import plistlib
    with open(os.path.join(APP, "Contents", "Info.plist"), "rb") as handle:
        binary = os.path.join(APP, "Contents/MacOS", plistlib.load(handle)["CFBundleExecutable"])
    full = {"USER": os.environ.get("USER", ""), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation",
            "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,900"}
    full.update(env)
    with open(os.path.join(scratch, "app.log"), "a") as log:
        subprocess.Popen([binary, *args], env=full, stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
    home = full["HOME"]
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        pid = next((p for p, _, cmd in bm.process_table() if bm.is_binary(cmd, binary)), None)
        path = bm.control_socket(APP, pid, [os.path.join(home, ".local", "state", "cmux"), "/tmp", full["TMPDIR"]]) if pid else None
        if path:
            return pid, path
        time.sleep(0.5)  # test script: waiting for the relaunched app's socket
    raise SystemExit("chat-open: the relaunched app opened no socket in 90 s" + bm.tail(os.path.join(scratch, "app.log")))


def flashes(frames):
    """Returns to an empty surface (cover, a page with nothing painted) after the chat showed."""
    shown, count = False, 0
    for _ms, surface in frames or []:
        if surface in ("page", "cover_leaving", "image"):
            shown = True
        elif surface in ("cover", "page_empty") and shown:
            count += 1
            shown = False
    return count


def first_of(frames, names):
    return next((ms for ms, surface in frames or [] if surface in names), None)


def traced(run, open_fn):
    """Arms a trace, opens, waits for the chat's content; the trace and what the new page waited on."""
    armed = run.rpc("debug.chat_open_trace", {"action": "arm"})
    if not armed or armed.get("error"):
        return {"error": f"arm: {armed}"}
    began = time.monotonic()
    opened = open_fn()
    trace = run.rpc("debug.chat_open_trace", {"action": "wait", "timeout_ms": 15000, "settle_ms": 600,
                                              "page_timing": True}, timeout=40) or {}
    trace["open_reply"] = opened
    # The script's own requests on the trace's clock (ms after arming; the app's wall clock at arming
    # is `armed_wall`): open_sent to open_replied is the open's handler, open_replied to show_replied
    # the wait for the app to list the workspace, show_replied to pane_made the show.
    armed_wall = trace.get("armed_wall")
    wall = opened.pop("wall", None) if isinstance(opened, dict) else None
    if isinstance(armed_wall, (int, float)) and wall:
        trace["wall_ms"] = {name: round((at - armed_wall) * 1000, 1) for name, at in wall.items()}
    trace["script_ms"] = round((time.monotonic() - began) * 1000, 1)
    trace["flashes"] = flashes(trace.get("frames"))
    trace["first_image_ms"] = first_of(trace.get("frames"), ("image",))
    log = run.rpc("debug.agent_pane", {"action": "acp_log", "limit": 40})
    trace["acp_log"] = log
    trace["readiness"] = run.rpc("debug.agent_pane", {"action": "readiness"})
    return trace


def open_workspace(run, session):
    """Opens `session` in a new workspace and shows it as soon as the app has that workspace, as a
    person's open does (Open Chat shows its workspace in the window; a Chief subagent's row reveals
    it once made). The action makes the workspace and selects its tab but never switches to it (it
    is the Chief's background spawn), so alone it left every open off screen: no agent pane was made
    and no trace bound.

    The open names its own workspace key and answers once its handler ran (`wait` False); the show
    (`goToWorkspace` on that key) is asked again every SHOW_POLL_S until the control layer knows the
    workspace (`not_found` before), so the show follows the app's create, not the open's reply,
    which waits for the daemon's creates. `wall` keeps the times; `show_tries` how often it asked."""
    key = str(uuid.uuid4())
    wall = {"open_sent": time.time()}
    opened = run.app.action("agent.openSessionWorkspace", focus=True, wait=False, session=session, key=key)
    wall["open_replied"] = time.time()
    if opened.get("error"):
        return {**opened, "wall": wall}
    deadline = time.monotonic() + 15
    tries = 0
    while True:
        tries += 1
        reply = run.app.action("goToWorkspace", focus=True, workspace=key)
        if not reply.get("error") or "not_found" not in json.dumps(reply.get("error")) or time.monotonic() > deadline:
            break
        time.sleep(SHOW_POLL_S)  # test script: the workspace is not listed yet
    wall["show_replied"] = time.time()
    return {**opened, "key": key, "shown": {"via": "goToWorkspace", "reply": reply, "show_tries": tries}, "wall": wall}


def settle_open(run, session):
    """Opens `session` (unmeasured) and waits for it to show: a parent chat, or a chat read once."""
    opened = open_workspace(run, session)
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        ready = run.rpc("debug.agent_pane", {"action": "readiness"}) or {}
        if (ready.get("body_text_length") or 0) > 0 and (ready.get("transcript_rows") or ready.get("rows") or 1):
            break
        time.sleep(0.3)  # test script: waiting for the chat to show
    chat_reads_settled(run, "the opened chat's own reads")
    return opened


def why(record):
    """What an open's log line says beyond its times, so a run with no artifact (a failed step returns
    none) still shows why an open had no first content."""
    parts = []
    for key in ("error", "timed_out", "invalid_reason", "engine_fault"):
        if record.get(key):
            parts.append(f"{key}={str(record[key])[:200]}")
    if not record.get("first_content_ms"):
        reply = record.get("open_reply")
        shown = reply.pop("shown", None) if isinstance(reply, dict) else None
        probe = reply.pop("probe", None) if isinstance(reply, dict) else None
        parts.append(f"open_reply={json.dumps(reply, default=str)[:200]}")
        if shown:
            parts.append(f"shown={json.dumps(shown, default=str)[:200]}")
            reply["shown"] = shown
        if probe:  # a subagent click that matched nothing: what the page shows (click_subagent)
            parts.append(f"probe={json.dumps(probe, default=str)[:2000]}")
            reply["probe"] = probe
        # Frames are [ms, surface] pairs (flashes, first_of).
        surfaces = sorted({str(f[1]) for f in record.get("frames") or [] if isinstance(f, (list, tuple)) and len(f) > 1})
        # `order` lists the marks that ran; `marks_ms` names every mark, null for one that did not.
        parts.append(f"surfaces={surfaces} frame_count={record.get('frame_count')} marks={record.get('order')}")
        ready = record.get("readiness") or {}
        if isinstance(ready, dict):
            parts.append("readiness=" + json.dumps({k: ready.get(k) for k in ("error", "pane", "body_text_length",
                                                                                "transcript_rows")},
                                                   default=str)[:200])
    return (" " + " ".join(parts)) if parts else ""


# A subagent's line, by what opens it: its finished transcript line (SubagentDoneLine.tsx), then its running-tray
# line (AgentLine.tsx). A finished line opens from its name chip alone; a line with nothing to open has no chip button.
SUBAGENT_LINES = (".cv-subagent-done button.cv-agent-tag.is-open", "button.acpmux-agent-line__button:not([disabled])")
NO_MATCH = "no visible element matches"


def subagent_task(k):
    """What chat_open_agent.py asks subagent `k` to do; a line that names a subagent by its task first shows this."""
    return f"Audit area {k}: crashes, edge cases, slow paths"


def click_subagent(run, pane=None, skip=()):
    """Clicks a subagent line the chat shows, newest first. The click needs the line in the page,
    and which of the chat's subagent lines it renders depends on the build: a fixed name per open
    failed with "no visible element matches" for "Auditor 0" at one base and "Auditor 1" at
    another (2026-10-31). A click that matches nothing returns that error at once and does
    nothing, so the next candidate is tried. The reply is the app's (its `clicked` and any `error` as
    they came), with what it clicked under `subagent`. Each open is its own copy of the chat with its own
    subagents, so the same name in two opens opens two subagents.

    By text, each subagent's name, then its task: a build that names a line by its task (the tray and a
    finished line read "Audit area 3: ..." since 2026-11-04) shows no element whose text is the name alone.
    Then by structure (`SUBAGENT_LINES`). When nothing matches, `probe` lists which of those selectors match
    anything, so a failed run says what the page shows.

    `pane`: the chat's pane (a click's reply names it), once a subagent's pane has taken the focus. `skip`: the
    subagents already clicked open, by index, so each click opens another one."""
    reply = None
    target = {"pane": pane} if pane else {}
    texts = [(k, text) for k in range(SUBAGENTS - 1, -1, -1) if k not in skip for text in (f"Auditor {k}", subagent_task(k))]
    for k, text in texts:
        reply = run.rpc("debug.agent_pane", {"action": "click", "text": text, **target}) or {}
        if reply.get("error") != NO_MATCH:
            return {**reply, "subagent": text, "index": k}
    for selector in () if skip else SUBAGENT_LINES:
        reply = run.rpc("debug.agent_pane", {"action": "click", "selector": selector, **target}) or {}
        if reply.get("error") != NO_MATCH:
            return {**reply, "subagent": selector}
    return {**reply, "probe": subagent_probe(run)}


# A finished turn's subagents fold into their group (SubagentGroup.tsx), which starts open only while its agents
# run: in the seeded chat, whose subagents all ended, their lines are not in the page until the group opens.
GROUP_TOGGLE = 'button.cv-subagents[aria-expanded="false"]'


def open_subagent_groups(run, limit=8, pane=None):
    """Opens each closed subagent group the chat shows (in `pane`, else the focused one), before the trace is armed
    (unmeasured), so the click finds a subagent's line. Returns how many it opened."""
    opened = 0
    for _ in range(limit):
        reply = run.rpc("debug.agent_pane", {"action": "click", "selector": GROUP_TOGGLE, **({"pane": pane} if pane else {})}) or {}
        if reply.get("error"):
            break
        opened += 1
        time.sleep(0.3)  # test script: the opened group's lines render
    return opened


def subagent_probe(run):
    """What the page says it shows, for a subagent click that matched nothing (`probe` in the open's reply). No
    selector test: `debug.agent_pane hover` takes a point, not a selector, so asking it by selector answered
    "pass x and y" whatever the page showed."""
    state = run.rpc("debug.agent_pane", {"action": "chat_state"}) or {}
    return {"chat_state": json.dumps(state, default=str)[:1500]}  # the summary card and what the page says it shows


def workspace_id(row):
    """The workspace id of a `debug.sidebar_rows` row: its key reads `workspace(<id>)` (SidebarRowKey's description);
    None for a row that is not a workspace (a section, a group, an item)."""
    key = str((row or {}).get("key") or "")
    return key[len("workspace("):-1] if key.startswith("workspace(") and key.endswith(")") else None


def sidebar_rows(run):
    return [row for window in (run.rpc("debug.sidebar_rows") or {}).get("windows") or [] for row in window.get("rows") or []]


def selected_workspace(run):
    """The id of the workspace whose sidebar row is selected, or None."""
    return next((workspace_id(row) for row in sidebar_rows(run) if row.get("selected") and workspace_id(row)), None)


def chat_reads_settled(run, what):
    """Waits, bounded, until the shown page's readiness (its text length and rows) reads the same for about a
    second: the page's own reads (its tail hand-off) are done. Best effort: a page still changing is logged."""
    def read():
        ready = run.rpc("debug.agent_pane", {"action": "readiness"}) or {}
        return json.dumps({k: ready.get(k) for k in ("error", "pane", "body_text_length", "transcript_rows", "rows")},
                          sort_keys=True, default=str)
    if wait_stable(read, what, timeout=15, interval=0.25, reads=4, raise_on_timeout=False) is None:
        say(f"chat-open: {what} never settled in 15 s")


def left_chat(run, chat_key, what):
    """Waits, bounded, until the window shows another workspace than the chat's (`chat_key`, part of its row id)
    and that page's readiness settled: the left page handed its tail over."""
    if not wait_until(lambda: chat_key not in (selected_workspace(run) or chat_key),
                      f"{what}: another workspace shown", timeout=15, raise_on_timeout=False):
        say(f"chat-open: {what}: the chat's workspace was still shown after 15 s")
    chat_reads_settled(run, what)


def shown_workspace(run):
    """The id of the workspace the window shows (its selected sidebar row). A launch can show Home or another layout
    item, with no workspace row selected: then a new workspace (a terminal, no chat) is made and shown, bounded."""
    def selected():
        return next((workspace_id(row) for row in sidebar_rows(run) if row.get("selected") and workspace_id(row)), None)

    found = selected()
    if found:
        return found
    run.app.action("workspace.newAtBottom", focus=True)
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        found = selected()
        if found:
            return found
        time.sleep(0.1)  # test script: the new workspace is not shown yet
    say("chat-open: no workspace row is selected, even after a new workspace; rows:",
        json.dumps([[row.get("key"), row.get("selected")] for row in sidebar_rows(run)][:20]))
    return None


def background_row(run, session):
    """Opens `session` in a new workspace without showing it (no focus: its pane is made when it shows) and
    waits, bounded, for the workspace's sidebar row; (its workspace id, row, error). The id is the row's (`row` of
    debug.mouse and goToWorkspace take it), which holds the open's key and may qualify it by machine."""
    key = str(uuid.uuid4())
    opened = run.app.action("agent.openSessionWorkspace", wait=False, session=session, key=key)
    if opened.get("error"):
        return None, None, f"open: {opened}"
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        row = next((r for r in sidebar_rows(run) if key in (workspace_id(r) or "") and r.get("in_list")), None)
        if row and row.get("selected"):
            return workspace_id(row), row, "the background open showed its workspace: the click would measure nothing"
        if row:
            return workspace_id(row), row, None
        time.sleep(0.05)  # test script: the workspace is not listed yet
    return key, None, "the workspace's sidebar row never appeared"


def watch_layout(run, out, stop_at):
    """From the click until `stop_at` (monotonic): asks the shown chat's page for its `layout_watch` once a page
    shows one (before the click the shown workspace has none, so the ask fails at once and is asked again).
    One watch runs; the thread ends with it or at `stop_at`."""
    started = time.monotonic()
    while time.monotonic() < stop_at:
        asked = time.monotonic()
        asked_wall = time.time()
        reply = run.rpc("debug.agent_pane", {"action": "layout_watch", "ms": max(100, opts.strip_ms - 200)}, timeout=20)
        if isinstance(reply, dict) and not reply.get("error") and "frames" in reply:
            out["watch"], out["watch_asked"], out["watch_asked_wall"] = reply, asked, asked_wall
            return
        out["watch_error"] = reply
        errors = out.setdefault("watch_errors", [])
        text = json.dumps(reply, default=str)[:300]
        if not errors or errors[-1]["error"] != text:  # each distinct answer once, with when it was asked and how long it took
            errors.append({"asked_ms": round((asked - started) * 1000), "took_ms": round((time.monotonic() - asked) * 1000), "error": text})
        time.sleep(0.033)  # test script: no page shows the chat yet (a few asks a frame would load the main actor)


def frame_pictures(folder, frames, record, width=640, names=None):
    """The frame before the click, the first-content frame, the final frame and the last frame of a strip, each as
    a PNG at most `width` px wide in base64 (sips; macOS), keyed by name: pixel evidence of what the click drew, in
    the one file a fleet step returns. A frame that could not be read is left out."""
    import base64
    rows = [f for f in frames or [] if f.get("file")]
    picks = {name: next((f for f in rows if f["ms"] == ms), None) for name, ms in names.items()} if names else {
             "before": next((f for f in reversed(rows) if isinstance(f["ms"], (int, float)) and f["ms"] <= 0), None),
             "first_content": next((f for f in rows if f["ms"] == record.get("first_content_ms")), None),
             "final": next((f for f in rows if f["ms"] == record.get("final_frame_ms")), None),
             "last": rows[-1] if rows else None}
    out = {}
    for name, row in picks.items():
        source = os.path.join(folder, row["file"]) if row else None
        if not source or not os.path.exists(source):
            continue
        small = os.path.join(folder, f"small-{name}.png")
        done = subprocess.run(["sips", "-Z", str(width), source, "--out", small], capture_output=True, timeout=30)
        path = small if done.returncode == 0 and os.path.exists(small) else source
        with open(path, "rb") as handle:
            out[name] = {"ms": row["ms"], "png_base64": base64.b64encode(handle.read()).decode()}
    return out


def frame_click(run, key, label, keep=False):
    """Clicks the sidebar row of workspace `key` inside a frame strip and judges the frames (chat_open_frames)."""
    import threading
    out = {}
    # The page's debug hook may take up to 5 s to come (DebugAgentPane.script): the watch may ask that long past the strip.
    stop_at = time.monotonic() + opts.strip_ms / 1000 + 6
    watcher = threading.Thread(target=watch_layout, args=(run, out, stop_at), daemon=True)
    folder = os.path.join(tempfile.gettempdir(), f"chat-open-click-{os.getpid()}", label)
    params = {"action": "frame_strip", "gesture": "mouse", "mouse": {"row": key, "action": "click"}, "above": True,
              "duration_ms": opts.strip_ms, "dir": folder, "tolerance": opts.strip_tolerance}
    watcher.start()
    # frame_strip clicks 120 ms after it starts recording (DebugFrameStrip's lead), or once ScreenCaptureKit's first
    # frame is in when that is later: the click's monotonic time, corrected from the reply's lead_ms.
    asked = time.monotonic()
    asked_wall = time.time()
    clicked = asked + 0.12
    strip = run.rpc("debug.new_tab", params, timeout=opts.strip_ms / 1000 + 60) or {}
    if isinstance(strip.get("lead_ms"), (int, float)):
        clicked = asked + strip["lead_ms"] / 1000
    watcher.join(timeout=max(0.0, stop_at - time.monotonic()) + 20)
    if strip.get("error"):
        shutil.rmtree(folder, ignore_errors=True)
        return {"error": f"frame_strip: {strip.get('error')}", "click": strip.get("key")}
    record = cof.final_frame(strip.get("frames"), settle_frames=opts.settle_frames, tolerance=opts.strip_tolerance)
    if keep:
        record["pictures"] = frame_pictures(folder, strip.get("frames"), record)
        # The same moment through the screen (screencapture, this script's own capture), to check the app's frames
        # show the chat's page pixels: a capture without them shows the pane empty.
        screen = os.path.join(folder, "screen.png")
        shot = subprocess.run(["screencapture", "-x", "-t", "png", screen], capture_output=True, text=True, timeout=30)
        if shot.returncode == 0 and os.path.exists(screen):
            record["pictures"].update(frame_pictures(folder, [{"ms": "screen", "file": "screen.png"}], {}, names={"screen": "screen"}))
        else:
            record["screen_error"] = f"screencapture exited {shot.returncode}: {(shot.stderr or shot.stdout).strip()[:300]}"
    shutil.rmtree(folder, ignore_errors=True)  # the PNGs: the numbers per frame, and the kept pictures, are the evidence
    # How the frames were read: screencapturekit has the Chromium page's pixels without the Screen Recording grant;
    # window_list without the grant shows the pane empty (cmuxterm-hq#6338).
    record.update({"capture": strip.get("capture"), "capture_error": strip.get("capture_error")})
    record.update({"click": strip.get("key"), "frame_count": strip.get("frame_count"),
                   "mean_interval_ms": strip.get("mean_interval_ms"), "strip_settled_ms": strip.get("settled_ms"),
                   "strip_first_change_ms": strip.get("first_change_ms"), "spans": strip.get("spans"),
                   "frames": [[f.get("ms"), round(f.get("content_vs_before") or 0, 4), round(f.get("content_vs_final") or 0, 4),
                               round(f.get("flatness") or 0, 4), bool(f.get("blank"))] for f in strip.get("frames") or []],
                   "frames_columns": ["ms", "content_vs_before", "content_vs_final", "flatness", "blank"],
                   "layout_watch": out.get("watch"), "drift": cof.row_drift(out.get("watch")),
                   "watch_asked_ms": round((out["watch_asked"] - clicked) * 1000) if out.get("watch_asked") else None,
                   "watch_started_ms": cof.watch_started_ms(out.get("watch"), out.get("watch_asked"), clicked,
                                                            asked_wall + (clicked - asked))})
    record["transcript_ms"] = cof.transcript_ms(out.get("watch"), record["watch_started_ms"], opts.strip_ms)
    record["layout_watch_errors"] = out.get("watch_errors")  # the asks before one answered too: why the watch started late
    if not out.get("watch"):
        record["layout_watch_error"] = out.get("watch_error")
    # Rows the page added after its first paint are a second view: the first frame was not the final one.
    if (record.get("drift") or {}).get("rows_appeared_later"):
        record["first_is_final"] = False
    return record


# What a click's record keeps of its trace. `engine`: the engine of the chat's page (decision 2026-11-16: a
# measure says its engine).
CLICK_TRACE_KEYS = ("marks_ms", "order", "frames", "first_content_ms", "longest_empty_ms", "timed_out", "page_timing",
                    "engine")


def judged(record):
    """`record` under the asked engine (--page-engine; chat_open_summary.judge_engine)."""
    return judge_engine(record, opts.page_engine)


def click_engine(run, record):
    """A click's record with its page's engine. A traced click (--trace-clicks) has it. For the others the app
    says it for the shown chat, asked after the click's frames are in, so the read is in no time of the click.
    A click that failed showed no page and asks nothing."""
    if engine_of(record) is None and not record.get("error"):
        # 40 s, the bench's own limit for a call: a slow answer under load is not an engine that was not read.
        record["engine"] = bench_page_engine.page_engine(run.rpc("debug.agent_pane", {"action": "engine"}, timeout=40))
    return record


def kept_page_memory(before_mb, after_mb, records):
    """What one kept chat page costs: the app's footprint after a click case less the one before it, over the
    opens that kept a page. With an open in another engine than asked it is no number for the asked engine:
    `refused_for_engine` says how many, and `per_kept_page_mb` is None."""
    kept = sum(1 for r in records if not r.get("error"))
    refused = sum(1 for r in records if r.get("engine_fault"))
    out = {"before_footprint_mb": before_mb, "after_footprint_mb": after_mb, "kept_pages": kept,
           "per_kept_page_mb": round((after_mb - before_mb) / kept, 1) if kept and not refused else None}
    if refused:
        out["refused_for_engine"] = refused
    return out


def memory_cell(case, memory, opens):
    """One case's part of the table's memory line."""
    if memory.get("refused_for_engine"):
        return f"{case} no number ({memory['refused_for_engine']} of its {opens} opens in another engine than asked)"
    return f"{case} {memory['per_kept_page_mb']} MB over {memory['kept_pages']} pages"


def measure_click(run, case, session, base, label, index=0):
    """One click case: the chat's workspace made in the background (`click`), or shown once and left
    (`click_again`), or made in the background and its row hovered for --hover-ms (`click_hover`), then a click on
    its row from the workspace `base`, which shows no chat."""
    key, row, error = background_row(run, session)
    if error:
        return {"error": error, "row": row}
    if case == "click_again":
        run.app.action("goToWorkspace", focus=True, workspace=key)
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            ready = run.rpc("debug.agent_pane", {"action": "readiness"}) or {}
            if (ready.get("body_text_length") or 0) > 0:
                break
            time.sleep(0.3)  # test script: waiting for the chat to show
        chat_reads_settled(run, "the shown chat's own reads")
        run.app.action("goToWorkspace", focus=True, workspace=base)
        left_chat(run, key, "the switch back before the click")
    else:
        # The new row settles (its own motion is not the chat's): the sidebar's rows read the same three times.
        if wait_stable(lambda: json.dumps(sidebar_rows(run), sort_keys=True, default=str), "the sidebar rows after the background open",
                       timeout=10, interval=0.1, raise_on_timeout=False) is None:
            say("chat-open: the sidebar rows never settled in 10 s after the background open")
        # Still not selected right before the click, after the settle (a late auto-select would leave the click
        # nothing to change; cmux#33845).
        if next((r.get("selected") for r in sidebar_rows(run) if workspace_id(r) == key), False):
            return {"error": "the chat's workspace was shown before the click: the click would measure nothing", "row": row}
        if case == "click_hover":
            # The pointer comes onto the row and rests there, as before a person's click (`debug.pointer_hover`: real
            # tracking-area events, so the sidebar's own hover path runs). The strip starts recording about 120 ms
            # before its click (DebugFrameStrip's lead), so the rest before the click is --hover-ms.
            hovered = run.rpc("debug.pointer_hover", {"row": key}) or {}
            if not str(hovered.get("row_hovered") or "").endswith(key):
                return {"error": f"the hover did not land on the row: {json.dumps(hovered)[:300]}", "row": row}
            time.sleep(max(0.0, opts.hover_ms / 1000 - 0.12))  # sleep-ok: the rest on the row is --hover-ms, the case's input
    armed = run.rpc("debug.chat_open_trace", {"action": "arm"}) if opts.trace_clicks else None
    record = frame_click(run, key, label, keep=index < opts.keep_frames)
    record["workspace"] = key
    if armed is not None:
        trace = run.rpc("debug.chat_open_trace", {"action": "wait", "timeout_ms": 5000, "settle_ms": 100,
                                                  "page_timing": True}, timeout=30) or {}
        record["trace"] = {k: trace.get(k) for k in CLICK_TRACE_KEYS}
        record["trace"]["armed"] = armed if armed.get("error") else None
    judged(click_engine(run, record))
    # Back to the workspace with no chat, so the next click starts from the same picture.
    run.app.action("goToWorkspace", focus=True, workspace=base)
    left_chat(run, key, "the switch back to the workspace with no chat")
    return record


def _pct(values, q):
    values = sorted(v for v in values if v is not None)
    return round(values[min(len(values) - 1, int(q * len(values)))], 1) if values else None


def measure_storm(run, sessions):
    """A switch storm over workspaces of long chats (Leo, 2026-11-30: "when i click around on different workspaces
    there's just a massive queue of lag"). Each chat is opened and read once, then the storm goes to each workspace
    in turn, --storm-gap apart, for --storm-rounds passes, as fast clicking does. The app's own switch clock
    (`debug.workspace_switch`) gives each switch's intent to its Core Animation commit; the CPU every process of the
    app spent over the storm, by kind (the chat pages' renderers among them), is its work. A switch cost that
    queues shows as commit times that grow over the storm (`commit_ms_last_pass_p50` over the first pass's)."""
    keys = [settle_open(run, s).get("key") for s in sessions]
    keys = [k for k in keys if k]
    if len(keys) < 2:
        return {"error": f"storm: {len(keys)} of {len(sessions)} chats opened"}
    time.sleep(3)  # test script: the opens' own work ends before the storm
    procs = bm.owned(run.pid, APP)
    before = {pid: bm.usage(pid) for pid in procs}
    run.rpc("debug.hangs", {"clear": True})
    run.rpc("debug.workspace_switch", {"action": "start"})
    replies, started = [], time.monotonic()
    for _ in range(opts.storm_rounds):
        for key in keys:
            sent = time.monotonic()
            run.app.action("goToWorkspace", focus=True, workspace=key)
            replies.append((time.monotonic() - sent) * 1000)
            time.sleep(max(0.0, opts.storm_gap - (time.monotonic() - sent)))  # test script: the click cadence
    storm_s = time.monotonic() - started
    time.sleep(2)  # test script: the last switch's commit and the hidden pages' work end
    timed = run.rpc("debug.workspace_switch", {"action": "stop"}) or {}
    hangs = run.rpc("debug.hangs") or {}
    cpu = {}
    for pid, (kind, _cmd) in procs.items():
        a, b = before.get(pid), bm.usage(pid)
        if a and b:
            cpu[kind] = round(cpu.get(kind, 0) + (b[3] - a[3]) / 1e6, 1)
    rows = [r for r in timed.get("switches") or [] if isinstance(r, dict)]
    commits = [r.get("commit_ms") for r in rows]
    first, last = commits[:len(keys)], commits[-len(keys):]
    return {
        "chats": len(keys), "switches_sent": len(replies), "switches_timed": len(rows), "storm_s": round(storm_s, 2),
        "commit_ms_p50": _pct(commits, 0.5), "commit_ms_p95": _pct(commits, 0.95), "commit_ms_max": _pct(commits, 1.0),
        "commit_ms_first_pass_p50": _pct(first, 0.5), "commit_ms_last_pass_p50": _pct(last, 0.5),
        "late_vsyncs_p95": _pct([r.get("late_vsyncs") for r in rows], 0.95),
        "reply_ms_p50": _pct(replies, 0.5), "reply_ms_p95": _pct(replies, 0.95),
        "main_max_gap_ms": hangs.get("max_gap_ms"), "main_stalls": hangs.get("count"),
        "cpu_ms_by_kind": cpu, "cpu_ms_total": round(sum(cpu.values()), 1),
    }


def measure_scroll_restore(run, session, base):
    """Reopen an evicted CEF chat at the row the reader left on screen."""
    from diff_tab_cells import devtools, evaluate

    marker = uuid.uuid4().hex
    record = {"complete": False}

    def pages():
        reply = run.rpc("debug.cef_pages", timeout=5) or {}
        if not isinstance(reply.get("pages"), list):
            raise RuntimeError(f"no CEF page census: {reply}")
        return {page["browser"]: page for page in reply["pages"]}

    def visible_chat():
        shown = [page for page in pages().values()
                 if page["origin"] == "cmux-page://cmux.agent" and not page["hidden"] and page["on_screen"]]
        return shown[0] if len(shown) == 1 else None

    def read(browser, row_id=None):
        # The shadow-root snapshot can paint before the live transcript has restored.
        script = """(() => {
            const scroller = document.querySelector('.acpmux-scroll');
            if (!scroller?.clientHeight || document.querySelector('cmux-chat-snapshot')) return '{}';
            const view = scroller.getBoundingClientRect();
            const rows = [...scroller.querySelectorAll('.acpmux-row[data-row-id]')];
            const target = %s;
            const row = rows.find(node => {
                const bounds = node.getBoundingClientRect();
                return bounds.bottom > view.top && bounds.top < view.bottom
                    && (target == null || node.dataset.rowId === target);
            });
            return JSON.stringify({
                row: row?.dataset.rowId,
                offset: row ? Math.round(row.getBoundingClientRect().top - view.top) : null,
                gap: Math.round(scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop),
                height: scroller.clientHeight,
                x: view.left + view.width / 2,
                y: view.top + view.height / 2,
                marker: window.__cmuxBenchScrollRestore ?? null,
            });
        })()""" % json.dumps(row_id)
        state = evaluate(run.app, browser, script)
        record["last_read"] = state
        if state.get("error"):
            raise RuntimeError(state["error"])
        return state

    def at_tail():
        state = read(browser)
        if not state.get("row") or state["gap"] > 2:
            raise RuntimeError("waiting for the initial transcript tail")
        return state

    def away_from_tail():
        state = read(browser)
        if not state.get("row") or state["gap"] < state["height"] or state["marker"] != marker:
            raise RuntimeError("waiting for the off-tail transcript")
        return state

    def restored():
        page = visible_chat()
        if not page or page["browser"] == browser or page.get("path") != page_before.get("path"):
            raise RuntimeError("waiting for a new visible chat browser")
        record["reopened_page"] = page
        state = read(page["browser"], anchor["row"])
        if (not state.get("row") or state["marker"] is not None
                or abs(state["offset"] - anchor["offset"]) > 2):
            raise RuntimeError("waiting for the original row at its viewport offset")
        return state

    try:
        record["stage"] = "open at tail"
        opened = settle_open(run, session)
        workspace = opened.get("key")
        if not workspace or not base or workspace == base:
            raise RuntimeError(f"need two workspaces to hide this chat: {opened}")
        record["workspace"] = workspace
        page_before = wait_until(visible_chat, "a visible CEF chat", timeout=30)
        record["page_before"] = page_before
        browser = page_before["browser"]
        tail = wait_stable(at_tail, "the live transcript at the tail", timeout=30, interval=0.25)
        record["tail"] = tail

        record["stage"] = "scroll away from tail"
        marked = evaluate(run.app, browser, f"JSON.stringify(window.__cmuxBenchScrollRestore = '{marker}')")
        if marked != marker:
            raise RuntimeError(f"could not mark the original document: {marked}")
        reply = devtools(run.app, browser, "Input.dispatchMouseEvent", {
            "type": "mouseWheel", "x": tail["x"], "y": tail["y"], "deltaX": 0, "deltaY": -4 * tail["height"],
        }, timeout=10)
        if reply.get("error"):
            raise RuntimeError(reply["error"])
        anchor = wait_stable(away_from_tail, "the visible row after scrolling", timeout=20, interval=0.25)
        record["anchor"] = anchor

        record["stage"] = "hide existing browser"
        run.app.action("goToWorkspace", focus=True, workspace=base)
        record["hidden_page"] = wait_until(
            lambda: (page if (page := pages().get(browser)) and page["hidden"] else None),
            "the original browser to become hidden", timeout=20, interval=0.25,
        )

        record["stage"] = "release hidden browser"
        record["hibernate_reply"] = run.app.run("workspace.hibernate", target=workspace)
        if record["hibernate_reply"].get("error"):
            raise RuntimeError(record["hibernate_reply"]["error"])
        wait_until(lambda: browser not in pages(), "the original CEF browser to be released",
                   timeout=30, interval=0.25)
        record["released_browser"] = browser

        record["stage"] = "restore live viewport"
        run.app.action("goToWorkspace", focus=True, workspace=workspace)
        record["restored"] = wait_stable(restored, "the restored live transcript row",
                                         timeout=45, interval=0.25, reads=5)
        record["complete"] = True
        record["stage"] = "complete"
    except (TimeoutError, RuntimeError) as error:
        record["error"] = str(error)
    return record


def measure_case(run, case, sessions, index):
    session = sessions[case][index] if case != "reopen" else sessions["reopen"][index]
    if case in ("sidebar", "big", "bloated"):
        return traced(run, lambda: open_workspace(run, session))
    if case == "reopen":
        opened = settle_open(run, session)
        run.app.action("workspace.newAtBottom", focus=True)  # leave it: a chat this app read, not shown now
        left_chat(run, opened.get("key") or session, "the reopen's leave")
        return traced(run, lambda: open_workspace(run, session))
    if case == "subagent":
        settle_open(run, session)
        groups = open_subagent_groups(run)
        record = traced(run, lambda: click_subagent(run))
        record["opened_groups"] = groups
        return record
    if case == "subagent_column":
        # Through `debug.agent_pane open_subagent`, the hook a tray line's `chat.subagentPane` calls: a click on the
        # chat's lines found none after the first split (the narrower pane drew them again, 2026-11-09).
        settle_open(run, session)
        chat = (run.rpc("debug.agent_pane", {"action": "chat_state"}) or {}).get("pane")
        target = {"pane": chat} if chat else {}
        before = []
        for index in (1, 2):
            before.append(run.rpc("debug.agent_pane", {"action": "open_subagent", "index": index, "focus": True, **target}) or {})
            time.sleep(2)  # test script: its split (right, then below) lands
        record = traced(run, lambda: run.rpc("debug.agent_pane", {"action": "open_subagent", "index": 3, "focus": True, **target}) or {})
        record["before"] = before
        marks = (record.get("trace") or {}).get("marks_ms") or record.get("marks_ms") or {}
        # Its pane shows on the right at `pane_made`, and draws at `pane_painted` (the trace's marks, from the action).
        record["pane_made_ms"], record["pane_painted_ms"] = marks.get("pane_made"), marks.get("pane_painted")
        return record
    raise ValueError(case)


def write_results(results):
    """Prints the table and writes --json and --md; the table. main calls it before teardown."""
    table = markdown(results)
    print("CHAT-OPEN-TABLE-BEGIN\n" + table + "\nCHAT-OPEN-TABLE-END", flush=True)
    if opts.json:
        os.makedirs(os.path.dirname(os.path.abspath(opts.json)), exist_ok=True)
        with open(opts.json, "w") as handle:
            json.dump(results, handle, indent=1)
    if opts.md:
        with open(opts.md, "w") as handle:
            handle.write(table + "\n")
    return table


def main():
    """The run inside the bundle's defaults set aside (fresh_home_launch_smoke.DefaultsAside): an A/B is one run per
    arm, and both arms share one bundle id, whose defaults cfprefsd keeps in the account's real preferences whatever
    HOME says. The app stores its last launch snapshot's path there (cmuxNext.launchSnapshotPath.<session>), so a
    launch would open the snapshot an earlier run or arm left. The account's own defaults come back after the run."""
    global BUNDLE_ID
    BUNDLE_ID = bundle_id_of(APP)
    try:
        with smoke.DefaultsAside(BUNDLE_ID, tempfile.gettempdir()) as aside:
            measure(aside)
    except smoke.CannotRun as error:
        raise SystemExit(f"chat-open: {error}")


def measure(aside):
    root = tempfile.mkdtemp(prefix="chat-open-")
    results = {"host": socket.gethostname(), "ncpu": NCPU, "app": APP,
               "model": subprocess.run(["sysctl", "-n", "hw.model"], capture_output=True, text=True).stdout.strip(),
               "started": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "cases": {}, "raw": {},
               "page_engine_asked": opts.page_engine}
    signal.signal(signal.SIGTERM, bm.interrupted)
    load = Load(root)
    run = None
    frames_root = os.path.join(root, "launch-frames")
    try:
        say("chat-open: seeding")
        home, sessions, seeded = seed(root)
        results["seed"] = seeded
        say("chat-open: seeded", json.dumps(seeded))
        for condition in CONDITIONS:
            # Every condition starts from the same state: a fresh app with no saved workspaces, so
            # a later condition's opens (and its restore) don't carry the earlier ones' workspaces.
            # The wipe also keeps a worker's earlier run of this tag from restoring into this one.
            if run:
                run.end()
            condition_start = time.time()
            wipe_state(APP)
            if aside.tool:
                aside.clear()  # the defaults an earlier condition's launches wrote; fails when a key stays
            run = Run(root, home)
            run.launch()
            results.setdefault("defaults_before", {})[condition] = run.defaults_before
            if opts.page_engine == "cef" and "chromium" not in results:
                # One read, at the first launch: an app with no Chromium can give no open in the asked engine, so
                # the bench stops here and not after each case ran to its end.
                results["chromium"] = bench_page_engine.chromium_word(run.rpc("debug.cef", timeout=40))
                say(bench_page_engine.chromium_line("chat-open", results["chromium"]))
                stop = bench_page_engine.no_chromium(results["chromium"])
                if stop:
                    raise SystemExit(f"chat-open: {stop}")
            time.sleep(5)  # test script: let launch work end before the first measured open
            if condition != "idle":
                load.start(condition)
                time.sleep(opts.settle)  # test script: the load reaches steady state
            results.setdefault("load_avg", {})[condition] = load_average()
            base = shown_workspace(run)
            for case in [c for c in CASES if c not in ("restore", "relaunched")]:
                if case in ("big", "bloated", "storm") and not sessions[condition][case]:
                    continue
                if case == "scroll_restore":
                    records = []
                    for session in sessions[condition][case]:
                        record = measure_scroll_restore(run, session, base)
                        records.append(record)
                        say(f"chat-open: {condition} {case}: {json.dumps(record)}")
                    results["raw"].setdefault(condition, {})[case] = records
                    results["cases"].setdefault(condition, {})[case] = {
                        "complete": bool(records) and all(record["complete"] for record in records),
                        "restored": sum(record["complete"] for record in records),
                        "runs": len(records),
                    }
                    continue
                if case == "storm":
                    record = measure_storm(run, sessions[condition]["storm"])
                    say(f"chat-open: {condition} storm: {json.dumps(record)}")
                    results["raw"].setdefault(condition, {})["storm"] = [record]
                    results.setdefault("storm", {})[condition] = record
                    continue
                records = []
                # Each click round leaves its chat's page kept (hidden, mounted): the app's footprint before
                # and after the case, over the rounds, is the memory one kept chat costs.
                memory_before = bm.sample(run.pid, APP, f"{condition}-{case}-before", 0) if case in CLICK_CASES and run.pid else None
                for index in range(opts.runs):
                    if case in CLICK_CASES:
                        record = measure_click(run, case, sessions[condition][case][index], base, f"{condition}-{case}-{index}", index) \
                            if base else {"error": "no shown workspace to click from"}
                        records.append(record)
                        say(f"chat-open: {condition} {case} {index}: first_content_frame_ms={record.get('first_content_ms')} "
                            f"final_frame_ms={record.get('final_frame_ms')} first_is_final={record.get('first_is_final')} "
                            f"between={record.get('between_frames')} blank={record.get('blank_frames')} "
                            f"transcript_ms={record.get('transcript_ms')} watch_started_ms={record.get('watch_started_ms')} "
                            f"drift={json.dumps(record.get('drift'))} engine={engine_of(record)}"
                            + (f" error={str(record['error'])[:300]}" if record.get("error") else "")
                            + (f" engine_fault={record['engine_fault']}" if record.get("engine_fault") else ""))
                        continue
                    record = judged(measure_case(run, case, sessions[condition], index))
                    record["invalid_reason"] = invalid_reason(record)
                    records.append(record)
                    say(f"chat-open: {condition} {case} {index}: first_content_ms={record.get('first_content_ms')} "
                        f"empty={record.get('longest_empty_ms')} flashes={record.get('flashes')}{why(record)}")
                if memory_before:
                    time.sleep(2)  # test script: the last round's page and the spare's refill settle
                    after = bm.sample(run.pid, APP, f"{condition}-{case}-after", 0)
                    kinds = {k: round(v["footprint_mb"] - memory_before["kinds"].get(k, {}).get("footprint_mb", 0.0), 1)
                             for k, v in after["kinds"].items()}
                    results.setdefault("memory", {}).setdefault(condition, {})[case] = {
                        **kept_page_memory(memory_before["total_footprint_mb"], after["total_footprint_mb"], records),
                        "delta_by_kind_mb": kinds}
                    say(f"chat-open: {condition} {case} memory: {json.dumps(results['memory'][condition][case])}")
                results["raw"].setdefault(condition, {})[case] = records
                results["cases"].setdefault(condition, {})[case] = (cof.summarize if case in CLICK_CASES else summarize)(records)
            if "relaunched" in CASES:
                records = []
                for index in range(opts.runs):
                    session = sessions[condition]["relaunched"][index]
                    settle_open(run, session)
                    run.app.action("workspace.newAtBottom", focus=True)  # leave it: read, not shown at the quit
                    time.sleep(1)  # test script: the page hands its tail over as it leaves
                    run.quit()
                    run.launch()
                    time.sleep(5)  # test script: let launch work end before the measured open, as at the start
                    record = judged(traced(run, lambda: open_workspace(run, session)))
                    record["defaults_before"] = run.defaults_before
                    record["invalid_reason"] = invalid_reason(record)
                    records.append(record)
                    say(f"chat-open: {condition} relaunched {index}: first_content_ms={record.get('first_content_ms')} "
                        f"empty={record.get('longest_empty_ms')} flashes={record.get('flashes')}{why(record)}")
                results["raw"].setdefault(condition, {})["relaunched"] = records
                results["cases"].setdefault(condition, {})["relaunched"] = summarize(records)
            if "restore" in CASES:
                records = []
                for index in range(opts.runs):
                    # The shown workspace is the last chat opened (a big one when it ran): it restores.
                    run.quit()
                    record_dir = os.path.join(frames_root, f"{condition}-restore-{index}") if opts.record_launch else None
                    pictures = run.saved_pictures(condition_start)
                    run.launch(trace_launch=True, record=record_dir)
                    record = run.rpc("debug.chat_open_trace", {"action": "wait", "timeout_ms": 15000,
                                                               "settle_ms": 600, "page_timing": True}, timeout=40) or {}
                    record["flashes"] = flashes(record.get("frames"))
                    record["first_image_ms"] = first_of(record.get("frames"), ("image",))
                    record["acp_log"] = run.rpc("debug.agent_pane", {"action": "acp_log", "limit": 40})
                    record["saved_pictures"] = pictures
                    record["defaults_before"] = run.defaults_before
                    if record_dir:
                        # The recording runs on the app's clock from its first window frame and writes
                        # frames.json when it ends: the next quit waits for that (bounded), not a guess.
                        done = time.monotonic() + opts.record_launch + 30
                        while time.monotonic() < done and not recorded(record_dir):
                            time.sleep(0.5)  # test script: waiting for the app's recorder to finish
                        if not recorded(record_dir):
                            say(f"chat-open: {condition} restore {index}: the launch recording wrote no frames.json")
                    record["invalid_reason"] = invalid_reason(judged(record))
                    records.append(record)
                    say(f"chat-open: {condition} restore {index}: first_content_ms={record.get('first_content_ms')} "
                        f"first_image_ms={record.get('first_image_ms')} saved_pictures={pictures}{why(record)}")
                results["raw"].setdefault(condition, {})["restore"] = records
                results["cases"].setdefault(condition, {})["restore"] = summarize(records)
            load.stop()
            time.sleep(3)  # test script: the machine settles between conditions
    finally:
        load.stop()
        try:
            table = write_results(results)  # before teardown: a teardown that stalls never loses the run
        except Exception as error:  # noqa: BLE001 - a report that fails must not hide the run's own error
            say(f"chat-open: writing the results failed: {error!r}")
            table = None
        teardown = time.monotonic()
        if run:
            run.end()
        if opts.record_launch and os.path.isdir(frames_root):
            os.makedirs(os.path.dirname(os.path.abspath(opts.launch_frames)), exist_ok=True)
            # make_archive adds the suffix itself: the path it returns is the one written.
            archive = shutil.make_archive(os.path.abspath(opts.launch_frames).removesuffix(".tar.gz"), "gztar", frames_root)
            say(f"chat-open: launch frames in {archive}")
        shutil.rmtree(root, ignore_errors=True)
        say(f"chat-open: teardown {time.monotonic() - teardown:.1f} s")
    if table is None:
        raise SystemExit("chat-open: no results written")
    failed = [f"{condition} {case}" for condition, cases in results["cases"].items()
              for case, summary in cases.items() if not summary.get("complete")]
    if failed:
        raise SystemExit("chat-open: incomplete measurements (an open with no first content or no empty time, or "
                         f"in another engine than the asked one, --page-engine {opts.page_engine}): "
                         + ", ".join(failed))


def markdown(results):
    lines = [f"chat-open-bench on {results['host']} ({results['model']}, {results['ncpu']} CPUs); "
             f"median of {opts.runs} opens, milliseconds from the action to the first frame of chat content; "
             f"a cell reads FAILED when an open of its case timed out, errored, showed no content or no empty time, "
             f"or ran in another page engine than the asked one "
             f"(no median over the rest); click rows are from pixels: click to first content frame and to final frame "
             f"(the first of {opts.settle_frames}+ frames equal to the last), how many clicks drew the final frame first, "
             f"frames between, blank frames, and the most px a transcript row moved after first paint",
             "", "| case | " + " | ".join(CONDITIONS) + " |", "|---|" + "---|" * len(CONDITIONS)]
    for case in CASES:
        cells = []
        for condition in CONDITIONS:
            s = results["cases"].get(condition, {}).get(case)
            if not s:
                cells.append("–")
                continue
            if case == "scroll_restore":
                status = "PASS" if s["complete"] else "FAILED"
                cells.append(f"{status} ({s['restored']}/{s['runs']} restored)")
            else:
                cells.append(cof.cell(s) if case in CLICK_CASES else cell(s, case))
        lines.append(f"| {case} | " + " | ".join(cells) + " |")
    lines += ["", "load average per condition: " + ", ".join(f"{c} {v}" for c, v in results.get("load_avg", {}).items())]
    # The prewarmed page each open found (adopted, or a cold page and why), so a spare every open refuses shows.
    for condition, cases in (results.get("raw") or {}).items():
        for case, records in (cases or {}).items():
            pool = spare_pool(records) if isinstance(records, list) else None
            if pool:
                lines.append(f"spare pool, {case} {condition}: {pool}")
            engines = page_engines(records) if isinstance(records, list) else None
            if engines:
                asked = results.get("page_engine_asked") or "any"
                lines.append(f"page engine, {case} {condition}: {engines}" + (f" (asked: {asked})" if asked != "any" else ""))
    for condition, cases in results.get("memory", {}).items():
        lines.append(f"memory per kept chat page ({condition}): " + ", ".join(
            memory_cell(case, m, len(((results.get("raw") or {}).get(condition) or {}).get(case) or []))
            for case, m in cases.items()))
    return "\n".join(lines)


if __name__ == "__main__":
    main()
