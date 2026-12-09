#!/usr/bin/env python3
"""Before/after bench of the workspace warm-up (plans/cmux-next/workspace-prewarm-DESIGN.md) on heavy workspaces.

Runs on a fleet capture Mac against a DEV or bench app launched there (`build-fleet/capture-host launch --activate`
prints its socket), never on a person's Mac. Run it once on the base build and once on the PR build, same host:

    bench_workspace_prewarm_heavy.py --socket SOCK --cli "<app>/Contents/Resources/bin/cmux" --tmpdir APP_TMP --out DIR

Setup (in the background, nothing shown): `--workspaces` workspaces, each with 4 terminal panes whose shells print
`--lines` colored lines, and a browser tab behind a terminal in one pane; one more workspace ("tabs") whose pane
holds `--tabs` terminal tabs, each with the same scrollback.

Phases, each switch recorded frame by frame (`debug.new_tab {frame_strip}`, the app's own window) and timed
(`debug.workspace_switch`):
- step: Next Workspace (Ctrl-Cmd-]) through the heavy rows, resting `--dwell-ms` on each. With the warm-up, a rest
  attaches the rows beside it and, once a step gave the direction, premounts the row one further (`stepAhead`);
  without it every step is cold.
- tabs: Next Tab (Ctrl-Tab) through the "tabs" workspace's strip, resting the same.
- sweep: Next Workspace held (key repeat, no rest) back up over the rows: nothing may attach until it stops.
- grace: 45 s idle, then the app's footprint and the attachments ahead again (the 30 s grace lets them go).
The app's footprint (`debug.wakeups`) and the warm-up's state (`debug.workspace_prewarm`, PR builds only) are sampled
after every switch. DIR gets report.json and frames-<phase>-<n>/. Prints BENCH-PREWARM lines.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from verify_workspace_prewarm import App, daemon_socket  # noqa: E402  (beside this script on the capture Mac)

KEEP = ("blank_pane_sum", "frame_count", "blank", "blank_pane_frames", "intermediate", "content_blank", "content_intermediate",
        "first_change_ms", "settled_ms", "pane_rects", "mean_interval_ms", "error")


def shell_script(label: str, lines: int) -> str:
    """Prints `lines` colored, distinct lines (a long scrollback to replay), then stays an interactive shell."""
    return ("export PS1='$ ' PROMPT='$ '; /usr/bin/awk 'BEGIN{for(i=1;i<=%d;i++){c=31+i%%7; "
            "printf \"\\033[1;%%dm%s\\033[0m %%06d \\033[%%dm the quick brown fox jumps over the lazy dog %%x\\033[0m\\n\", c, i, 30+(i*3)%%8, i*7919}}'; "
            "echo; echo '==== %s ===='; exec /bin/zsh -i") % (lines, label, label)


class Rig:
    def __init__(self, app: App, daemon: str | None):
        self.app, self.daemon = app, daemon

    def cli(self, *words: str) -> tuple[int, str]:
        reply = subprocess.run([self.app.cli, "--json", "--app-socket", self.app.sock, *(["--socket", self.daemon] if self.daemon else []), *words],
                               capture_output=True, text=True, timeout=90,
                               env={**os.environ, **({"TMPDIR": self.app.tmpdir} if self.app.tmpdir else {})})
        if reply.returncode:
            print(f"BENCH-PREWARM-SETUP {' '.join(words[:6])}: {reply.stderr.strip()[:300]}", flush=True)
        return reply.returncode, reply.stdout

    @staticmethod
    def ids(text: str, prefix: str) -> list[str]:
        return list(dict.fromkeys(re.findall(rf"\b{prefix}_[A-Za-z0-9_-]+", text)))

    def heavy_workspace(self, name: str, lines: int, url: str | None) -> str | None:
        code, out = self.cli("workspace", "create", "--name", name, "--shell", shell_script(f"{name} pane 1", lines))
        ws = (self.ids(out, "ws") or [None])[0]
        if code or not ws:
            return None
        base = ["workspace", ws, "screen", "current", "pane"]
        _, right = self.cli(*base, "current", "split", "--right", "--shell", shell_script(f"{name} pane 2", lines))
        self.cli(*base, "current", "split", "--down", "--shell", shell_script(f"{name} pane 3", lines))
        right_pane = (self.ids(right, "pane") or [None])[-1]
        if right_pane:
            self.cli(*base, right_pane, "split", "--down", "--shell", shell_script(f"{name} pane 4", lines))
            if url:  # a page behind a terminal: a strip of two tabs, the terminal selected
                self.cli("tab", "create", "browser", "--workspace", ws, "--pane", right_pane, "--url", url)
                self.cli(*base, right_pane, "run", "--name", "main", "--shell", shell_script(f"{name} pane 2b", lines))
        return ws

    def tabs_workspace(self, name: str, lines: int, tabs: int) -> str | None:
        code, out = self.cli("workspace", "create", "--name", name, "--shell", shell_script(f"{name} tab 1", lines))
        ws = (self.ids(out, "ws") or [None])[0]
        if code or not ws:
            return None
        for index in range(2, tabs + 1):
            self.cli("workspace", ws, "screen", "current", "pane", "current", "run", "--name", f"t{index}", "--shell", shell_script(f"{name} tab {index}", lines))
        return ws


def rows_by_title(app: App) -> list[dict]:
    windows = app.rpc("debug.sidebar_rows").get("windows") or [{}]
    rows = [r for r in (windows[0].get("rows") or []) if str(r.get("key", "")).startswith("workspace(") and r.get("in_list")]
    rows.sort(key=lambda r: float((r.get("window_frame") or {}).get("y", 1e9)))
    return [{"store": r["key"][len("workspace("):-1], "title": r.get("title")} for r in rows]


def sample(app: App) -> dict:
    warm = app.rpc("debug.workspace_prewarm")
    windows = warm.get("windows") or [{}]
    return {"t": time.monotonic(), "footprint_mb": app.footprint_mb(),
            "attached_ahead": None if "error" in warm else len(warm.get("attached_ahead") or []),
            "attached_keys": None if "error" in warm else warm.get("attached_ahead"),
            "prewarm": None if "error" in warm else {k: windows[0].get(k) for k in ("counts", "views", "budget", "misses_in_a_row", "mounts_on") if k in windows[0]}}


def switch(app: App, out: str, label: str, key: str, modifiers: list[str], duration_ms: int, repeat: int = 1, interval_ms: float | None = None) -> dict:
    app.rpc("debug.workspace_switch", {"action": "start"})
    params = {"action": "frame_strip", "key": key, "modifiers": modifiers, "duration_ms": duration_ms, "scale": 0.3, "above": True,
              "dir": os.path.join(out, f"frames-{label}")}
    if repeat > 1:
        params.update({"repeat": repeat, "repeat_interval_ms": interval_ms or 40})
    strip = app.rpc("debug.new_tab", params, timeout=60)
    time.sleep(1.5)  # sleep-ok: a cold switch reports once its content shows
    switches = app.rpc("debug.workspace_switch", {"action": "stop"}).get("switches") or []
    frames = [{"ms": f.get("ms"), "blank_panes": f.get("blank_panes"), "content_blank": f.get("content_blank"), "file": f.get("file")}
              for f in strip.get("frames") or [] if (f.get("ms") or 0) >= -50]
    kept = {k: strip.get(k) for k in KEEP if k in strip}
    kept["blank_pane_sum"] = sum(int(f["blank_panes"] or 0) for f in frames)  # panes x frames shown blank
    return {"strip": kept, "frames": frames, "switches": switches[-repeat:] if switches else []}


def brakes(app: App, rig: "Rig", heavy: list[dict], lines: int, rest_ms: float) -> dict:
    """The brakes live: a memory pressure warning lets every warm-up go and a rest under it premounts nothing; 6 rests
    that never lead to a show turn premounted views off until a rest's row is opened."""
    out: dict = {}
    state = lambda: {k: v for k, v in sample(app).items() if k != "attached_keys"}

    def rest(row):
        app.rpc("debug.pointer_hover", {"row": row["store"]})
        time.sleep(rest_ms / 1000)  # sleep-ok: the rest under test (dwell 100 ms, then the mount step)
        app.rpc("debug.pointer_hover", {})

    # Two workspaces never shown, so a rest premounts a view (a shown one is parked: it only gets content).
    fresh = [rig.heavy_workspace(f"fresh{i}", lines, None) for i in range(2)]
    time.sleep(3)  # sleep-ok: the shells print
    rows = {r["title"]: r for r in rows_by_title(app)}  # a row's store key is not its ws_ id: match by name
    targets = [rows[f"fresh{i}"] for i, ws in enumerate(fresh) if ws and f"fresh{i}" in rows]
    out["fresh"] = fresh
    rest(targets[0])
    out["rest_normal"] = state()
    out["pressure_warning"] = app.rpc("debug.hibernation.pressure", {"level": "warning"})
    time.sleep(0.5)  # sleep-ok: the pressure event reaches the window
    out["after_warning"] = state()
    rest(targets[1] if len(targets) > 1 else heavy[2])
    out["rest_under_warning"] = state()
    out["pressure_normal"] = app.rpc("debug.hibernation.pressure", {"level": "normal"})
    time.sleep(0.5)  # sleep-ok: the level is read again
    print(f"BENCH-PREWARM-BRAKE pressure views {out['rest_normal']['prewarm']['views']} -> {out['after_warning']['prewarm']['views']} "
          f"attached {out['rest_normal']['attached_ahead']} -> {out['after_warning']['attached_ahead']}; rest under warning views={out['rest_under_warning']['prewarm']['views']} "
          f"budget={out['rest_under_warning']['prewarm']['budget']}", flush=True)

    for row in heavy[3:9]:  # six rests, no click
        rest(row)
    time.sleep(33)  # sleep-ok: WorkspacePrewarmBudget.grace: each unopened rest is a miss
    out["after_misses"] = state()
    rest(heavy[-2])
    out["rest_after_misses"] = state()
    app.action("goToWorkspace", workspace=heavy[-2]["store"])  # the guess came true
    time.sleep(0.5)  # sleep-ok: the show
    out["after_hit"] = state()
    w = lambda key: out[key]["prewarm"]
    print(f"BENCH-PREWARM-BRAKE accuracy misses={w('after_misses').get('misses_in_a_row')} mounts_on={w('after_misses').get('mounts_on')} "
          f"rest_views={w('rest_after_misses').get('views')} after_hit mounts_on={w('after_hit').get('mounts_on')}", flush=True)
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--socket", required=True)
    parser.add_argument("--cli", required=True)
    parser.add_argument("--tmpdir")
    parser.add_argument("--out", required=True)
    parser.add_argument("--label", default="run")
    parser.add_argument("--workspaces", type=int, default=12)
    parser.add_argument("--lines", type=int, default=6000)
    parser.add_argument("--tabs", type=int, default=6)
    parser.add_argument("--dwell-ms", type=float, default=1200)
    parser.add_argument("--strip-ms", type=int, default=1400)  # longer strips' analysis passes the app's 15 s call deadline
    parser.add_argument("--url", default="https://example.com/")
    parser.add_argument("--brakes", action="store_true", help="PR builds: live memory pressure and accuracy brakes after the grace")
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)
    app = App(args.socket, args.cli, args.tmpdir)
    rig = Rig(app, daemon_socket(app))
    def save():  # after every phase: a run the app does not finish still leaves its numbers
        with open(os.path.join(args.out, "report.json"), "w") as handle:
            json.dump(report, handle, indent=1)

    report: dict = {"label": args.label, "args": vars(args), "samples": [], "step": [], "tabs": [], "sweep": None, "grace": None}
    print(f"BENCH-PREWARM-SETUP daemon={rig.daemon}", flush=True)

    names = [f"h{i:02d}" for i in range(args.workspaces)]
    made = {name: rig.heavy_workspace(name, args.lines, args.url) for name in names}
    made["tabs"] = rig.tabs_workspace("tabs", args.lines, args.tabs)
    report["setup"] = {"made": made}
    print(f"BENCH-PREWARM-SETUP made={sum(1 for v in made.values() if v)}/{len(made)}", flush=True)
    time.sleep(max(8, args.workspaces * 1.0))  # sleep-ok: every shell prints its scrollback in the daemon (nothing is shown)

    rows = rows_by_title(app)
    order = [r["title"] for r in rows]
    heavy = [r for r in rows if r["title"] in names]
    report["setup"]["order"] = order
    if len(heavy) < 3:
        print(f"BENCH-PREWARM-SETUP only {len(heavy)} heavy rows: {order}", flush=True)
        return 1
    ascending = order.index(heavy[0]["title"]) < order.index(heavy[-1]["title"])
    first = heavy[0]
    print(f"BENCH-PREWARM-SETUP order={order}", flush=True)
    app.rpc("debug.mouse", {"action": "leave"})
    report["samples"].append({"phase": "rest", **sample(app)})

    # step: show the first heavy row (unmeasured), then Next Workspace through the rest, resting on each.
    app.action("goToWorkspace", workspace=first["store"])
    time.sleep(args.dwell_ms / 1000)  # sleep-ok: the rest under test
    for index in range(1, len(heavy)):
        entry = {"index": index, **switch(app, args.out, f"step-{index:02d}", "]", ["control", "command"], args.strip_ms)}
        time.sleep(max(0, args.dwell_ms / 1000 - args.strip_ms / 1000 - 1.5))  # sleep-ok: the rest (the strip and its report already waited)
        entry["after"] = sample(app)
        report["step"].append(entry)
        save()
        report["samples"].append({"phase": f"step-{index}", **entry["after"]})
        s, w = entry["strip"], (entry["switches"] or [{}])[-1]
        print(f"BENCH-PREWARM-STEP {index} kind={w.get('kind')} commit_ms={w.get('commit_end_ms')} settled_ms={s.get('settled_ms')} "
              f"first_change_ms={s.get('first_change_ms')} blank={s.get('blank')} blank_pane_frames={s.get('blank_pane_frames')} blank_pane_sum={s.get('blank_pane_sum')} "
              f"content_intermediate={s.get('content_intermediate')} footprint_mb={entry['after']['footprint_mb']} attached_ahead={entry['after']['attached_ahead']}", flush=True)

    # tabs: Next Tab through the "tabs" workspace's strip.
    if made.get("tabs"):
        app.action("goToWorkspace", workspace=made["tabs"])
        time.sleep(args.dwell_ms / 1000)  # sleep-ok: the rest
        for index in range(1, args.tabs):
            entry = {"index": index, **switch(app, args.out, f"tab-{index:02d}", "tab", ["control"], args.strip_ms)}
            time.sleep(max(0, args.dwell_ms / 1000 - args.strip_ms / 1000 - 1.5))  # sleep-ok: the rest
            entry["after"] = sample(app)
            report["tabs"].append(entry)
            save()
            report["samples"].append({"phase": f"tab-{index}", **entry["after"]})
            s = entry["strip"]
            print(f"BENCH-PREWARM-TAB {index} settled_ms={s.get('settled_ms')} first_change_ms={s.get('first_change_ms')} blank={s.get('blank')} "
                  f"content_intermediate={s.get('content_intermediate')} footprint_mb={entry['after']['footprint_mb']} attached_ahead={entry['after']['attached_ahead']}", flush=True)

    # sweep: Previous Workspace held over the heavy rows from the last one (key repeat 40 ms): no rest, no attach.
    app.action("goToWorkspace", workspace=heavy[-1]["store"] if ascending else heavy[0]["store"])
    time.sleep(args.dwell_ms / 1000)  # sleep-ok: the rest
    before = sample(app)
    run = switch(app, args.out, "sweep", "[", ["control", "command"], args.strip_ms, repeat=min(8, len(heavy) - 1), interval_ms=40)
    during = sample(app)
    # The run of shows rests once, at its end: one `step` intent (its neighbors), none for the rows it passed.
    steps = [((s.get("prewarm") or {}).get("counts") or {}).get("step", 0) for s in (before, during)]
    report["sweep"] = {"before": before, "run": run, "after": during, "shows": len(run["switches"]), "step_intents": steps[1] - steps[0]}
    print(f"BENCH-PREWARM-SWEEP shows={len(run['switches'])} step_intents={steps[1] - steps[0]} attached_ahead {before['attached_ahead']} -> {during['attached_ahead']} "
          f"footprint_mb {before['footprint_mb']} -> {during['footprint_mb']}", flush=True)

    # grace: idle past the 30 s grace.
    idle_from = time.monotonic()
    for second in (5, 15, 25, 35, 45):
        time.sleep(max(0, idle_from + second - time.monotonic()))  # sleep-ok: samples at 5 to 45 s idle
        report["samples"].append({"phase": f"idle-{second}s", **sample(app)})
    report["grace"] = report["samples"][-1]
    print(f"BENCH-PREWARM-GRACE footprint_mb={report['grace']['footprint_mb']} attached_ahead={report['grace']['attached_ahead']}", flush=True)

    if args.brakes:
        report["brakes"] = brakes(app, rig, heavy, min(args.lines, 2000), 700)
        save()
    save()
    print("BENCH-PREWARM-DONE", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
