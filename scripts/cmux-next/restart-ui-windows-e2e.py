#!/usr/bin/env python3
"""Restart cmux UI keeps every window where it was: frame, order, the key window, the Dock.

Lawrence, 2026-12-05 (mega-1205): "restart cmux UI is slightly buggy, it goes to wrong window after restart??"

  scripts/cmux-next/restart-ui-windows-e2e.py --app APP --out DIR [--via palette|action] [--rounds 2]

GUI host only (cmux-lawrence-2, `nx-remote --needs gui --app-from-fleet cmux`); never on a laptop. Launches the tagged
app as a person does (`open -n`, active, with its own socket, settings and Chief: restart-ui-live.py's launch), then:
  1. makes four windows, each with its own workspace (`win-1` .. `win-4`) and its own frame, minimizes `win-4`, and
     makes `win-2` key: not the newest window and not the first, so no default order can pass by chance;
  2. each round: records every window's frame, the window server's order of the shown windows, the key window and
     the minimized one, then Restart cmux UI (Command-Shift-P "restart cmux ui" Return, or `--via action`), waits for
     the old process to end and the new one to answer and restore every window;
  3. checks after the restart: the same windows; the same order (front first) and the registry's order equal to it;
     each frame within 2 points; the same window key, and only it; `win-4` still in the Dock, not key.
Pictures: `round<N>-before.png` / `round<N>-after.png`, every window of the app composed at its screen place
(`$NX_CAPTURE shot --with-popups`), when the job has the capture helper.
Prints `RESTART-UI-WINDOWS {json}`; writes DIR/restart-ui-windows.json. Exit 0 only when every round kept everything.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("restart_ui_live", HERE / "restart-ui-live.py")
live = importlib.util.module_from_spec(_spec)
sys.modules["restart_ui_live"] = live
_spec.loader.exec_module(live)
l5, wait, wait_stable = live.l5, live.wait, live.wait_stable

NAMES = ("win-1", "win-2", "win-3", "win-4")
KEY, DOCKED = "win-2", "win-4"
FRAME_SLACK = 2.0


class Run(live.Run):
    def rpc(self, method: str, params: dict | None = None, timeout: float = 15) -> dict:
        return l5.call(self.socket, method, params or {}, timeout=timeout)

    def report(self) -> dict:
        """The app's windows by registry id (`debug.windows`): open ones only, with frame, key, Dock and workspace."""
        report = self.rpc("debug.windows") or {}
        rows = {w["id"]: w for w in report.get("windows") or [] if w.get("open")}
        # The topology's windows: `key` is the registry id `debug.windows` uses; `workspace` the public id the CLI takes.
        topo = self.inst.topology() or {}
        names = {w.get("id"): w.get("name") for w in topo.get("workspaces") or []}
        public = {w.get("key"): w.get("workspace") for w in topo.get("windows") or [] if isinstance(w, dict)}
        shown = {w.get("id"): w for w in (self.rpc("debug.window_list") or {}).get("windows") or []}
        for row in rows.values():
            row["workspace"] = public.get(row.get("id"))
            row["name"] = names.get(row["workspace"])
            window = shown.get(row.get("window_number")) or {}
            frame = window.get("frame") or {}
            row["frame"] = [frame.get(k) for k in ("x", "y", "width", "height")] if frame else None
            row["key"], row["miniaturized"] = bool(window.get("key")), bool(window.get("miniaturized"))
        return {"rows": rows, "z": [i for i in report.get("z_order") or [] if i in rows],
                "recency": [i for i in report.get("recency") or [] if i in rows]}

    def workspace_names(self) -> dict:
        topo = self.inst.topology() or {}
        return {w.get("id"): w.get("name") for w in topo.get("workspaces") or []}

    def by_name(self, state: dict) -> dict:
        return {row["name"]: wid for wid, row in state["rows"].items() if row.get("name")}

    def picture(self, name: str) -> str | None:
        capture = os.environ.get("NX_CAPTURE")
        pid = (self.app_pids() or [None])[0]
        if not capture or pid is None:
            return None
        path = self.out / name
        done = subprocess.run(["bash", capture, "shot", "--pid", str(pid), "--with-popups", "--out", str(path)],
                              capture_output=True, text=True, timeout=60)
        return str(path) if done.returncode == 0 and path.exists() else f"capture failed: {(done.stdout + done.stderr)[-300:]}"

    def frame(self, label: str) -> None:
        """One frame of the round's clip: every app window composed at its place, and what the app says then (the key
        window, the order). `DIR/frames/` in order; `frames.jsonl` lists them for a slideshow clip."""
        self.frames = getattr(self, "frames", 0) + 1
        try:
            state = self.snapshot()
        except Exception:  # noqa: BLE001  (between the two processes nothing answers)
            state = {"key": None, "z": None}
        (self.out / "frames").mkdir(exist_ok=True)
        shot = self.picture(f"frames/{self.frames:03d}-{label}.png")
        with open(self.out / "frames.jsonl", "a") as log:
            log.write(json.dumps({"n": self.frames, "label": label, "t": time.time(), "shot": shot,
                                  "key": state.get("key"), "order": state.get("z")}) + "\n")

    # ---- the four windows -------------------------------------------------------------------------------

    def seed_windows(self) -> dict:
        """Four windows (the launch's, a restored session's, more made with New Window), each showing a workspace named
        `win-N` (renamed in place), so the pictures and the checks tell them apart."""
        # The launch's windows register once the daemon's first tree is in: an answering socket comes before them.
        wait_stable(lambda: sorted(self.report()["rows"]), "the launch's windows", timeout=60, interval=0.2, reads=10,
                    raise_on_timeout=False)
        ids = list(self.report()["rows"])
        while len(ids) < len(NAMES):
            self.rpc("action.run", {"action": "newWindow"}, timeout=30)
            if not wait(lambda: len(self.report()["rows"]) > len(ids), 30, 0.1):
                raise SystemExit(f"newWindow made no window: {list(self.report()['rows'])}")
            ids = ids + [i for i in self.report()["rows"] if i not in ids]
        # A restored session may bring a window back in the Dock (an earlier run's win-4): it stays the docked one.
        rows = self.report()["rows"]
        ids = sorted(ids, key=lambda i: bool(rows.get(i, {}).get("miniaturized")))
        for extra in ids[len(NAMES):]:  # a restored session with more windows: only four take part
            self.focus(extra)
            self.rpc("action.run", {"action": "closeWindow"})
            wait(lambda: extra not in self.report()["rows"], 10, 0.1)
        ids = ids[:len(NAMES)]
        for wid, name in zip(ids, NAMES):
            workspace = wait(lambda: self.report()["rows"].get(wid, {}).get("workspace"), 15, 0.1)
            if not workspace:
                raise SystemExit(f"window {wid} shows no workspace: {json.dumps(self.report()['rows'].get(wid))[:400]}")
            # The session's socket can still be coming up right after launch: rename once it answers.
            renamed = wait(lambda: (r := self.inst.cmux("workspace", workspace, "rename", name)) if not (isinstance(r, dict) and r.get("error")) else None,
                           30, 0.2) or self.inst.cmux("workspace", workspace, "rename", name)
            self.renames = getattr(self, "renames", []) + [renamed]
            wait(lambda: self.report()["rows"].get(wid, {}).get("name") == name, 15, 0.1)
        if not wait(lambda: set(self.by_name(self.report())) >= set(NAMES), 20, 0.1):
            rows = {w: {k: r.get(k) for k in ("selected", "name", "key", "visible")} for w, r in self.report()["rows"].items()}
            topo = self.inst.topology() or {}
            raise SystemExit(f"the windows' workspaces are not named: {json.dumps(rows)[:1500]}\n  renames {json.dumps(getattr(self, 'renames', []))[:900]}"
                             f"\n  topology keys {sorted(topo)} workspaces {[(w.get('id'), w.get('name')) for w in topo.get('workspaces') or []][:12]}")
        named = self.by_name(self.report())
        # Each window its own frame on the window's screen, overlapping, so the order shows in the picture.
        placed = self.rpc("debug.window_frame", {"window": named["win-1"]})
        vx, vy, vw, vh = placed.get("visible_frame") or [0, 0, 1440, 900]
        width, height = round(vw * 0.55), round(vh * 0.6)
        for n, name in enumerate(NAMES):
            if self.report()["rows"][named[name]].get("miniaturized"):
                continue  # in the Dock: its frame is the one it had there
            frame = [vx + 40 + n * round(vw * 0.1), vy + vh - height - 40 - n * round(vh * 0.08), width - n * 20, height - n * 16]
            self.rpc("debug.window_frame", {"window": named[name], "frame": frame})
        self.minimized = None
        if not self.report()["rows"].get(named[DOCKED], {}).get("miniaturized"):
            self.focus(named[DOCKED])  # minimizeWindow acts on the active window (it takes no target)
            self.minimized = self.rpc("action.run", {"action": "minimizeWindow"})
        if not wait(lambda: self.report()["rows"].get(named[DOCKED], {}).get("miniaturized"), 10, 0.1):  # the Dock case must run
            raise SystemExit(f"{DOCKED} did not go to the Dock: minimizeWindow answered {json.dumps(getattr(self, 'minimized', None))[:400]}; "
                             f"its row {json.dumps(self.report()['rows'].get(named[DOCKED]))[:400]}")
        self.focus(named[KEY])
        return named

    def focus(self, wid: str) -> None:
        self.rpc("debug.window.focus", {"window": wid, "activate": True})
        wait(lambda: self.report()["rows"].get(wid, {}).get("key"), 10, 0.05)

    # ---- one round --------------------------------------------------------------------------------------

    def snapshot(self) -> dict:
        state = self.report()
        rows = state["rows"]
        return {"by_name": {row["name"]: {"frame": row.get("frame"), "key": row.get("key"),
                                          "miniaturized": row.get("miniaturized"), "visible": row.get("visible")}
                            for row in rows.values() if row.get("name")},
                "z": [rows[i].get("name") for i in state["z"]], "recency": [rows[i].get("name") for i in state["recency"]],
                "key": [rows[i].get("name") for i in rows if rows[i].get("key")]}

    def settled(self, want: int) -> dict | None:
        """The relaunched app's windows once every one is back: `want` open, each restored window made (the deferred
        ones come one per turn), the registry's order equal to the window server's."""
        state = self.report()
        rows = state["rows"]
        if len(rows) != want or not all(r.get("has_controller") for r in rows.values()):
            return None
        shown = [i for i in state["z"] if not rows[i].get("miniaturized")]
        if not shown or any(rows[i].get("awaiting_content") for i in rows):
            return None
        return self.snapshot()

    def timeline(self, names: dict, label: str, limit: float = 20.0) -> list:
        """Each distinct window state of the restore, read as fast as the socket answers from the new process's first
        reply: the window server's order, the registry's, the key window, and which windows are made and on screen.
        Shows the path a window took (ordered in front, or at its place) without a picture."""
        seen: list = []
        start = time.monotonic()
        last, same = None, 0
        while time.monotonic() - start < limit:
            try:
                report = self.rpc("debug.windows", timeout=2) or {}
            except Exception:  # noqa: BLE001  (the socket is not up yet)
                report = {}
            rows = [w for w in (report.get("windows") or [] if isinstance(report, dict) else []) if w.get("open") and w.get("id") in names]
            if rows:
                listed = {w.get("id"): w for w in (self.rpc("debug.window_list", timeout=2) or {}).get("windows") or []}
                key = [names.get(w["id"], w["id"]) for w in rows if (listed.get(w.get("window_number")) or {}).get("key")]
                state = {"z": [names.get(i, i) for i in report.get("z_order") or []],
                         "recency": [names.get(i, i) for i in report.get("recency") or []], "key": key,
                         "made": sorted(names.get(w["id"], w["id"]) for w in rows if w.get("has_controller")),
                         "awaiting": sorted(names.get(w["id"], w["id"]) for w in rows if w.get("awaiting_content"))}
                if state != last:
                    seen.append({"ms": round((time.monotonic() - start) * 1000), **state})
                    last, same = state, 0
                    self.frame(label)  # the clip's frame of this step of the restore
                else:
                    same += 1
                    if same >= 10 and len(state["made"]) == len(names) and not state["awaiting"]:
                        break
            time.sleep(0.05)  # not faster: each read is a main-actor turn, and the deferred windows come one per turn
        return seen

    def restart_round(self, n: int, via: str, named: dict) -> dict:
        row: dict = {"round": n, "via": via, "failures": []}
        failures = row["failures"]
        self.focus(named[KEY])
        before = row["before"] = self.snapshot()
        row["picture_before"] = self.picture(f"round{n}-before.png")
        self.frame(f"r{n}-before")
        if before["key"] != [KEY] or before["z"][:1] != [KEY]:
            failures.append(f"setup: {KEY} is not the one key, front window: key {before['key']}, order {before['z']}")
        # The focus log with call stacks (a DEV build's tunable, kept across the relaunch): who made each window key.
        # Reset at the round's end (`value: null`), so the tag's app keeps no stacks on after the test.
        self.rpc("debug.tunables", {"action": "set", "key": "diagnostics.focusLog", "value": True}, timeout=10)
        tag = Path(self.app).stem.removeprefix("cmux DEV ").strip()  # the app writes ~/Library/Logs/cmux-next/<tag>/
        focus_log = Path(self.home) / "Library/Logs/cmux-next" / tag / "focus-log.jsonl"
        focus_from = focus_log.stat().st_size if focus_log.exists() else 0
        old = (self.app_pids() or [None])[0]
        if old is None:
            failures.append(f"no running app process for {self.binary}: nothing to restart")
            return row
        if via == "palette":
            self.key("p", ("cmd", "shift"))
            wait(lambda: l5.call(self.socket, "debug.key", {"key": "forwarddelete", "target": "palette"}).get("palette_open"), 10)
            for character in self.query:
                self.key("space" if character == " " else character, target="palette")
            if wait(lambda: l5.call(self.socket, "debug.palette.capture", {"path": str(self.out / f"round{n}-palette.png")})
                    .get("selected") == self.title, 8, 0.1):
                self.frame(f"r{n}-palette")
                self.key("return", target="palette")
            else:  # never Return on another row: it would run that command in the test app
                failures.append(f"Command-Shift-P {self.query!r} does not select {self.title!r}; restarted by the action")
                self.key("escape", target="palette")
                via = row["via"] = "action"
        if via == "action":
            self.rpc("action.run", {"action": "relaunchKeepSessions"}, timeout=10)
        # The old process's exit (the kernel's event, through caffeinate -w); frames of the leave while it runs.
        gone = subprocess.Popen(["/usr/bin/caffeinate", "-w", str(old)])
        for _ in range(3):
            if gone.poll() is not None:
                break
            self.frame(f"r{n}-leaving")
        try:
            gone.wait(live.ROUND_LIMIT_S)
        except subprocess.TimeoutExpired:
            gone.kill()
            failures.append("the app did not quit")
            return row
        if not wait(lambda: [p for p in self.app_pids() if p != old], live.ROUND_LIMIT_S, 0.05):
            failures.append("the relaunched app did not start")
            return row
        row["restore_timeline"] = self.timeline({wid: name for name, wid in named.items()}, f"r{n}-restoring")
        if not wait(self.ready, 60, 0.05):
            failures.append("the relaunched app did not answer at its socket")
            return row
        for _ in range(8):  # frames of the restore, until every window is back
            self.frame(f"r{n}-restoring")
            if self.settled(len(NAMES)):
                break
        wait(lambda: self.settled(len(NAMES)), 30, 0.1)
        # The restore's last moves (a restacked window, the landing) come a few turns later: the state once it settled.
        after = wait_stable(lambda: self.settled(len(NAMES)), "the restored windows", timeout=10, interval=0.1,
                            reads=5, raise_on_timeout=False) or self.snapshot()
        row["after"] = after
        # Who moved the keys during the restore (FocusRoute's reasons; an unattributed AppKit move says so).
        row["focus_log"] = self.rpc("debug.focus_log", {}, timeout=10)
        self.rpc("debug.tunables", {"action": "set", "key": "diagnostics.focusLog", "value": None}, timeout=10)
        if focus_log.exists():  # this round's lines only (the log is append-only)
            with focus_log.open("rb") as log:
                log.seek(focus_from)
                (self.out / f"round{n}-focus-log.jsonl").write_bytes(log.read())
        else:
            row["focus_log_missing"] = str(focus_log)
        row["picture_after"] = self.picture(f"round{n}-after.png")
        self.frame(f"r{n}-after")
        if sorted(after["by_name"]) != sorted(before["by_name"]):
            failures.append(f"windows: {sorted(after['by_name'])} (was {sorted(before['by_name'])})")
        if after["z"] != before["z"]:
            failures.append(f"order (front first): {after['z']} (was {before['z']})")
        # The registry keeps a window in the Dock at its place; the window server's order lists only those on screen.
        docked = {name for name, w in after["by_name"].items() if w.get("miniaturized")}
        shown = [name for name in after["z"] if name not in docked]
        if [name for name in after["recency"] if name not in docked] != shown:
            failures.append(f"the registry's order {after['recency']} is not the window server's {after['z']} (Dock: {sorted(docked)})")
        if after["key"] != before["key"]:
            failures.append(f"key window: {after['key']} (was {before['key']})")
        for name, was in before["by_name"].items():
            now = after["by_name"].get(name) or {}
            if bool(now.get("miniaturized")) != bool(was.get("miniaturized")):
                failures.append(f"{name}: in the Dock {now.get('miniaturized')} (was {was.get('miniaturized')})")
            if was.get("frame") and now.get("frame") and any(abs(a - b) > FRAME_SLACK for a, b in zip(was["frame"], now["frame"])):
                failures.append(f"{name}: frame {now['frame']} (was {was['frame']})")
        return row


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--app", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--rounds", type=int, default=2)
    parser.add_argument("--via", choices=("palette", "action"), default="palette")
    parser.add_argument("--query", default=live.QUERY)
    parser.add_argument("--title", default=live.TITLE)
    args = parser.parse_args(argv)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    run = Run(args.app, out)
    run.query, run.title = args.query, args.title
    result: dict = {"app": run.app, "bundle_id": run.bundle_id, "rounds": []}
    try:
        run.launch()
        named = result["windows"] = run.seed_windows()
        for n in range(1, args.rounds + 1):
            row = run.restart_round(n, args.via, {**named, **run.by_name(run.report())})
            print("RESTART-UI-WINDOWS-ROUND " + json.dumps(row, default=str), flush=True)
            result["rounds"].append(row)
            if not run.ready():
                break
    finally:
        try:
            run.finish()
        except Exception as error:  # noqa: BLE001  (cleanup never hides the verdict)
            print(f"cleanup: {error}", flush=True)
    rounds = result["rounds"]
    passed = len(rounds) == args.rounds and all(not r["failures"] for r in rounds)
    result["verdict"] = "pass" if passed else "fail"
    (out / "restart-ui-windows.json").write_text(json.dumps(result, indent=2, default=str))
    print("RESTART-UI-WINDOWS " + json.dumps({"verdict": result["verdict"],
                                              "failures": [f for r in rounds for f in r["failures"]][:12]}), flush=True)
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
