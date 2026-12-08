#!/usr/bin/env python3
"""Restart cmux UI, live: Command-Shift-P, "restart cmux ui", Return, and only the Swift app restarts.

Lawrence, 2026-12-03: "add cmd shift p restart cmux UI (which just restarts swift portion, but ensures acpmux and
cmux-tui dont die) this is useful for if i change a debug setting and need to change swift stuff".

  scripts/cmux-next/restart-ui-live.py --app APP --out DIR [--rounds 3] [--via palette|action]
      [--query "restart cmux ui" --title "Restart cmux UI"]

(`--query`/`--title`: what is typed and the row expected; an app on an FFI pin from before the retitle shows the row
as "Relaunch and Keep Sessions".)

GUI host only (cmux-lawrence-2, `nx-remote --needs gui --app-from-fleet cmux`); never on a laptop. Launches the tagged
app with a scratch settings file, an isolated Chief and the acpmux test agent, then:
  1. seeds workspace `ru-a` (a terminal running a ticker that prints `ru-tick-N` every 100 ms, split right) and
     workspace `ru-b` (an agent chat on the test agent, one turn answered), and puts `ru-a` in front;
  2. each round: starts a 15 s agent turn (`ticking:150:100`), records the acpmux daemon, the terminal owner
     (`cmux-tui`), every other detached helper of the bundle and the ticker's pid, the front window and the
     window's picture; then Command-Shift-P, types "restart cmux ui", checks the selected row is Restart cmux UI
     (a shot of the palette) and presses Return (`--via action`: `action.run relaunchKeepSessions` instead);
  3. waits for the old app process to end and a new one to answer, and checks: every helper pid is the same and
     alive, the ticker's pid is the same and its `ru-tick-N` lines run on with no gap, the turn started before the
     restart ends `end_turn` with all 150 words and is not cancelled, the same workspaces, tabs and front window are
     back, no other window (a sheet, a first-run or restore window) is open; and the window's picture after;
  4. times the restart: the Return to the old process gone (`quit_ms`), to the new process's first committed window
     frame (`first_frame_ms`, the new app's `first_window_frame_committed` launch mark on its own clock lined up by
     `process_start_epoch_ms`), and to the restored front (`usable_ms`).
Prints `RESTART-UI-ROUND {json}` per round and `RESTART-UI {json}` with the verdict; writes DIR/restart-ui.json and
the pictures. Exit 0 only when every round kept everything. Quits the app with End Sessions at the end (its own
scratch sessions), then leaves `$NX_APP_STOP` to the job.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "ci"))
import bench_memory as bm  # noqa: E402  (process_table, in_bundle)
import relaunch_restore_check as l5  # noqa: E402  (call, Instance, write_harness, chat_messages, front, tabs_of)
from state_wait import StateWaitTimeout, wait_stable  # noqa: E402

HARNESS = l5.HARNESS
TICKS, TICK_MS = 150, 100
TURN = f"ticking:{TICKS}:{TICK_MS}"
QUERY = "restart cmux ui"
TITLE = "Restart cmux UI"
ROUND_LIMIT_S = 60.0


def wait(probe, seconds: float, every: float = 0.05):
    """A bounded wait on the live app's own state: the probe's first truthy value, else None."""
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            value = probe()
        except Exception:  # noqa: BLE001  (the app may not answer yet)
            value = None
        if value:
            return value
        time.sleep(every)
    return None


class Run:
    def __init__(self, app: str, out: Path):
        self.app = os.path.abspath(app)
        self.out = out
        with open(os.path.join(self.app, "Contents", "Info.plist"), "rb") as handle:
            info = plistlib.load(handle)
        self.bundle_id = info["CFBundleIdentifier"]
        self.binary = os.path.join(self.app, "Contents", "MacOS", info["CFBundleExecutable"])
        tag = (info.get("LSEnvironment") or {}).get("CMUX_TAG") or self.bundle_id.rsplit(".", 1)[-1]
        self.scratch = Path(tempfile.mkdtemp(prefix=f"restart-ui-{tag}-"))
        self.socket = str(self.scratch / "control.sock")
        self.home = os.environ["HOME"]
        # The acpmux test agent as harness `l5fake`, in the launch's own settings file (cmux-next.json
        # `agents.harnesses`), read when acpmux starts: nothing goes in the host account's ~/.config.
        harness = {"schema": 1, "name": "Restart UI test agent", "protocol": "acp", "command": "/usr/bin/python3",
                   "args": [str(l5.DEFAULT_FAKE_AGENT)]}
        (self.scratch / "cmux.json").write_text(json.dumps({"agents": {"harnesses": {HARNESS: harness}}}))
        (self.scratch / "ghostty").write_text("")
        self.inst = l5.Instance(self.socket, self.app, self.home)
        self.inst.record = str(self.scratch / "seed.json")

    # ---- the app ------------------------------------------------------------------------------------------

    def knobs(self) -> dict:
        """The launch's knobs: its own socket, settings and Chief. Restart cmux UI must bring every one back
        (RelaunchHome): the relaunched app is found at the same socket only if it did."""
        return {"CMUX_NEXT_SOCKET_PATH": self.socket, "CMUX_NEXT_SOCKET_MODE": "automation",
                "CMUX_NEXT_CONFIG_FILE": str(self.scratch / "cmux.json"), "CMUX_NEXT_GHOSTTY_CONFIG": str(self.scratch / "ghostty"),
                "CMUX_NEXT_CHIEF_ISOLATED": "1", "CMUX_NEXT_CHIEF_HOME": str(self.scratch / "chief"),
                "CMUX_DISABLE_AUTO_UPDATE": "1", "NX_REMOTE": "1"}

    def launch(self) -> None:
        """As a person's launch: LaunchServices (`open -n`), so the session's environment (TMPDIR included) is the one
        the relaunch gets too; only the knobs ride along."""
        argv = ["/usr/bin/open", "-n"] + [f for k, v in self.knobs().items() for f in ("--env", f"{k}={v}")] + [self.app]
        subprocess.run(argv, check=True, timeout=60)
        if not wait(lambda: self.ready(), 180, 0.25):
            raise SystemExit("the tagged app did not come up")

    def ready(self) -> bool:
        return os.path.exists(self.socket) and not l5.call(self.socket, "system.ping", timeout=2).get("error") \
            and self.inst.topology() is not None

    def app_pids(self) -> list[int]:
        """Processes running the bundle's own app executable."""
        # Every spelling of the bundle path: the app runs from its real path (an nx host's DerivedData is a symlink).
        tail = self.binary[len(self.app):]
        exes = [root + tail for root in bm.bundle_roots(self.app)]
        return [pid for pid, _ppid, cmd in bm.process_table() if any(cmd == exe or cmd.startswith(exe + " ") for exe in exes)]

    # One-shot runs the app makes (`cmux-tui --session S --json server ensure|status`, CLI verbs): not daemons.
    ONE_SHOT = re.compile(r" --json(\s|$)| server (ensure|status)\b")
    HELPER = re.compile(r"/Contents/Resources/bin/(acpmux|cmux-tui|cmux-files-host|optchat-chief)(\s|$)")

    ACPMUX = re.compile(r"/bin/acpmux daemon run")

    @property
    def dev(self) -> bool:
        """An unsigned DEV build (`com.cmuxterm.app.debug.<tag>`)."""
        return ".debug." in self.bundle_id

    def chief_owner_left_idle(self) -> bool:
        """The Chief owner's own log says it stopped because its app left and nothing kept it."""
        log = self.scratch / "chief" / "client.log"
        return log.exists() and "its app left and nothing keeps it" in log.read_text(errors="replace")

    def helpers(self) -> dict[int, str]:
        """Every long-lived helper the bundle runs: the acpmux daemon, the terminal owner (`cmux-tui`), the Chief host,
        `cmux-files-host`. Not the app, Chromium's helpers, the DEV reaper or this script's own CLI runs."""
        rows = bm.process_table()
        return {pid: cmd for pid, ppid, cmd in rows if bm.in_bundle(cmd, self.app) is not None and self.HELPER.search(cmd)
                and " __dev-reaper" not in cmd and ppid != os.getpid() and not self.ONE_SHOT.search(cmd)}

    @staticmethod
    def acpmux_home(pid: int) -> str | None:
        """The acpmux daemon's home, from its environment (`ps -E`, this user's own processes)."""
        out = subprocess.run(["/bin/ps", "-E", "-ww", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout
        found = re.search(r"\bACPMUX_HOME=(\S+)", out)
        return found.group(1) if found else None

    def log_tails(self, homes: set[str], name: str) -> None:
        """Each acpmux home's daemon.log tail, beside the round's pictures: why a daemon stopped."""
        for i, home in enumerate(sorted(homes)):
            log = Path(home) / "daemon.log"
            if log.exists():
                lines = log.read_text(errors="replace").splitlines()[-400:]
                (self.out / f"{name}-acpmux{i}.log").write_text(f"# {log}\n" + "\n".join(lines) + "\n")

    def scratch_logs(self, name: str) -> None:
        """The run's own daemon logs (the Chief home's owner and host, under the scratch folder): why one stopped."""
        for i, log in enumerate(sorted(self.scratch.rglob("*.log"))[:20]):
            lines = log.read_text(errors="replace").splitlines()[-300:]
            (self.out / f"{name}-scratch{i}.log").write_text(f"# {log}\n" + "\n".join(lines) + "\n")

    @staticmethod
    def named(helpers: dict[int, str]) -> dict[str, list[int]]:
        return {"acpmux": sorted(p for p, c in helpers.items() if "/bin/acpmux daemon run" in c),
                "cmux-tui": sorted(p for p, c in helpers.items() if re.search(r"/bin/cmux-tui(\s|$)", c))}

    def shot(self, name: str) -> dict:
        return l5.call(self.socket, "debug.window_snapshot", {"path": str(self.out / name), "kind": "main", "webviews": True},
                       timeout=40)

    def windows(self) -> list[dict]:
        return [{k: w.get(k) for k in ("title", "kind", "visible", "sheet")}
                for w in (l5.call(self.socket, "debug.window_list").get("windows") or []) if w.get("visible", True)]

    def key(self, key: str, modifiers=(), target: str | None = None) -> dict:
        params = {"key": key, "modifiers": list(modifiers)}
        if target:
            params["target"] = target
        return l5.call(self.socket, "debug.key", params, timeout=10)

    # ---- the seeded state ---------------------------------------------------------------------------------

    def seed(self) -> dict:
        made: dict = {}
        self.made = made
        a = l5.unwrap(self.inst.cmux("workspace", "create", "--name", "ru-a"))
        term = a.get("terminal_id") if isinstance(a, dict) else None
        if not term:
            raise SystemExit(f"workspace ru-a made no terminal: {a}")
        pidfile = self.scratch / "ticker.pid"
        made.update(terminal=term, workspace_a=a.get("workspace_id"), terminal_tab=a.get("tab_id"), pidfile=str(pidfile))
        ticker = (f"sh -c 'echo $$ > {pidfile}; i=0; while :; do i=$((i+1)); echo ru-tick-$i; sleep 0.1; done'\n")
        self.inst.cmux("terminal", term, "write", "--text", ticker)
        if not wait(lambda: pidfile.exists() and pidfile.read_text().strip() and self.last_tick() >= 20, 30, 0.2):
            raise SystemExit("the ticker never ran in ru-a")
        made["ticker_pid"] = int(pidfile.read_text().strip())
        # A split beside the ticker: the layout the restart must bring back.
        self.inst.cmux("workspace", made["workspace_a"], "focus")
        split = l5.call(self.socket, "action.run", {"action": "splitRight"}, timeout=15)
        made["split"] = split.get("error") or "ok"
        b = l5.unwrap(self.inst.cmux("workspace", "create", "--name", "ru-b"))
        made["workspace_b"] = b.get("workspace_id") if isinstance(b, dict) else None
        self.inst.cmux("harness", "reload")
        work = self.scratch / "work"
        work.mkdir(exist_ok=True)
        self.inst.cmux("setup", "trust", str(work))
        chat = l5.unwrap(self.inst.cmux("agents", "chat", "new", "--workspace", made["workspace_b"], "--harness", HARNESS,
                                        "--cwd", str(work), "--name", f"ru-chat-{self.scratch.name}", "--", "ru hello", timeout=90))
        made["chat"] = str(chat.get("chat")) if isinstance(chat, dict) and chat.get("chat") else None
        if not made["chat"]:
            raise SystemExit(f"agents chat new made no chat: {json.dumps(chat)[:400]}")
        if not wait(lambda: l5.chat_messages(self.inst, made["chat"]) >= 2, 60, 0.25):
            raise SystemExit("the chat's first turn was never answered")
        self.inst.cmux("workspace", made["workspace_a"], "focus")
        return made

    def terminal_rows(self, term: str) -> list[str]:
        """The screen, then the scrollback: a line that scrolls off the screen between the two reads is in the second,
        so the union misses none (the other order lost the lines that scrolled in between)."""
        now = l5.unwrap(self.inst.cmux("terminal", term, "screen", "read"))
        screen = ((now or {}).get("text") or "").split("\n") if isinstance(now, dict) else []
        history = l5.unwrap(self.inst.cmux("terminal", term, "history", "read", "--limit", "1000"))
        rows = ["".join(r.get("text", "") for r in row.get("runs", [])) for row in (history or {}).get("rows", [])] \
            if isinstance(history, dict) else []
        return rows + screen

    def ticks(self) -> list[int]:
        return [int(n) for row in self.terminal_rows(self.made["terminal"]) for n in re.findall(r"^ru-tick-(\d+)\s*$", row)]

    def last_tick(self) -> int:
        made = getattr(self, "made", None)
        term = made["terminal"] if made else None
        if term is None:
            return 0
        found = self.ticks()
        return max(found) if found else 0

    def chat_items(self) -> list[dict]:
        read = l5.unwrap(self.inst.cmux("agents", "chat", "read", self.made["chat"], "--limit", "200"))
        items = read.get("items") if isinstance(read, dict) else read
        return [i for i in items or [] if isinstance(i, dict)]

    def turn_state(self) -> str:
        """`agents chat state`: "running" while a turn streams, "idle" once it ended, "unknown" when the app did not
        answer (a relaunched app that has not loaded the chat yet)."""
        state = l5.unwrap(self.inst.cmux("agents", "chat", "state", self.made["chat"]))
        if not isinstance(state, dict) or "running" not in state:
            return "unknown"
        return "running" if state.get("running") else "idle"

    def turn_ended(self) -> bool:
        """The chat holds the turn's end (`turn_end`), not only an idle state."""
        return any(i.get("role") == "turn_end" for i in self.chat_items())

    # ---- one restart ------------------------------------------------------------------------------------

    query, title = QUERY, TITLE

    def restart(self, n: int, via: str) -> dict:
        row: dict = {"round": n, "via": via, "failures": []}
        failures = row["failures"]
        # The round's turn is a new chat's first prompt: the test agent reads it as typed (a later `chat send` reaches
        # it wrapped as another agent's message, which it only echoes).
        made = l5.unwrap(self.inst.cmux("agents", "chat", "new", "--workspace", self.made["workspace_b"], "--harness", HARNESS,
                              "--cwd", str(self.scratch / "work"), "--name", f"ru-turn-{n}-{self.scratch.name}", "--",
                              f"ticking:{TICKS}:{TICK_MS}", timeout=90))
        if isinstance(made, dict) and made.get("chat"):
            self.made["chat"] = str(made["chat"])
        else:
            failures.append(f"the turn did not start: {json.dumps(made)[:300]}")
        # A new chat may come to the front: the terminal's workspace goes in front again, as seeded.
        self.inst.cmux("workspace", self.made["workspace_a"], "focus")
        wait(lambda: any(w.get("workspace") == "ru-a" for w in l5.front(self.inst.topology())), 10, 0.1)
        wait(lambda: self.turn_state() == "running", 10, 0.1)
        row["turn_running_at_restart"] = self.turn_state() == "running"
        topo = self.inst.topology()
        before = {"front": l5.front(topo), "workspaces": sorted((w.get("name"), w.get("id")) for w in topo.get("workspaces") or []),
                  "tabs": sorted(t.get("id") for w in topo.get("workspaces") or [] for t in l5.tabs_of(w)),
                  "windows": self.windows()}
        helpers = self.helpers()
        row["helpers_before"] = {"count": len(helpers), **self.named(helpers)}
        row["helpers_before_cmds"] = {p: c[:400] for p, c in helpers.items()}
        homes = {h for p in row["helpers_before"]["acpmux"] if (h := self.acpmux_home(p))}
        row["acpmux_homes"] = sorted(homes)
        tick_before = self.last_tick()
        old = (self.app_pids() or [None])[0]
        row["app_pid_before"] = old
        if old is None:
            failures.append(f"no running app process for {self.binary}: nothing to restart")
            return row
        row["shot_before"] = self.shot(f"round{n}-before.png")
        asked = None
        if via == "palette":
            self.key("p", ("cmd", "shift"))
            if not wait(lambda: l5.call(self.socket, "debug.key", {"key": "forwarddelete", "target": "palette"}).get("palette_open"), 10):
                failures.append("the palette did not open")
            for character in self.query:
                self.key("space" if character == " " else character, target="palette")
            try:
                wait_stable(lambda: json.dumps(l5.call(self.socket, "debug.palette.capture", {"path": str(self.out / f"round{n}-palette.png")})
                                               .get("rows")), "the palette's listing", timeout=8, interval=0.1)
            except StateWaitTimeout as error:
                print(error, flush=True)
            palette = l5.call(self.socket, "debug.palette.capture", {"path": str(self.out / f"round{n}-palette.png")})
            row["palette"] = {"selected": palette.get("selected"), "rows": (palette.get("rows") or [])[:5]}
            if palette.get("selected") != self.title:
                failures.append(f"Command-Shift-P {self.query!r} selects {palette.get('selected')!r}, not {self.title!r}")
                self.key("escape", target="palette")
                via = row["via"] = "action (the palette has no row)"
            else:
                asked = time.time()
                self.key("return", target="palette")
        if asked is None:
            asked = time.time()
            reply = l5.call(self.socket, "action.run", {"action": "relaunchKeepSessions"}, timeout=10)
            row["action_reply"] = reply.get("error") or "ok"
        # The kernel's exit event for the old pid (the relaunch helper's own wait), not a poll: quit_ms is exact.
        try:
            subprocess.run(["/usr/bin/caffeinate", "-w", str(old)], timeout=ROUND_LIMIT_S, check=False)
        except subprocess.TimeoutExpired:
            failures.append(f"the app did not quit within {ROUND_LIMIT_S:.0f} s")
        gone = time.time()
        row["quit_ms"] = round((gone - asked) * 1000)
        new = wait(lambda: [p for p in self.app_pids() if p != old], ROUND_LIMIT_S, 0.02)
        row["app_pid_after"] = new[0] if new else None
        if not new:
            failures.append(f"no new app process within {ROUND_LIMIT_S:.0f} s of the restart")
            return row
        if not wait(self.ready, 20, 0.05):
            failures.append(f"the relaunched app never answered at its launch's socket {self.socket}: the launch's knobs were lost")
            # The build's own socket (the tagged app's default), so the rest is still measured and seen.
            fallback = os.environ.get("NX_APP_SOCKET")
            if not fallback:
                return row
            self.socket = self.inst.sock = fallback
            if not wait(self.ready, ROUND_LIMIT_S, 0.05):
                failures.append(f"nor at the build's own socket {fallback}")
                return row
        timings = l5.call(self.socket, "debug.timings")
        start = timings.get("process_start_epoch_ms")
        marks = timings.get("launch_ms_since_process_start") or {}
        frame = marks.get("first_window_frame_committed")
        row["first_frame_ms"] = round(start + frame - asked * 1000) if start is not None and frame is not None else None
        row["process_start_ms"] = round(start - asked * 1000) if start is not None else None
        usable = wait(lambda: l5.front(self.inst.topology()) == before["front"], 30, 0.05)
        row["usable_ms"] = round((time.time() - asked) * 1000) if usable else None
        if not usable:
            failures.append(f"the front window is not back: {json.dumps(l5.front(self.inst.topology()))[:300]} "
                            f"(was {json.dumps(before['front'])[:300]})")
        topo = self.inst.topology() or {}
        after_ws = sorted((w.get("name"), w.get("id")) for w in topo.get("workspaces") or [])
        after_tabs = sorted(t.get("id") for w in topo.get("workspaces") or [] for t in l5.tabs_of(w))
        if after_ws != before["workspaces"]:
            failures.append(f"workspaces changed: {after_ws} (was {before['workspaces']})")
        if after_tabs != before["tabs"]:
            failures.append(f"tabs changed: {len(after_tabs)} (was {len(before['tabs'])})")
        windows = self.windows()
        row["windows_after"] = windows
        kept = lambda ws: [w for w in ws if w.get("kind") != "onboarding"]  # a first launch's; a relaunch shows none
        if len(kept(windows)) != len(kept(before["windows"])) or any(w.get("sheet") for w in windows) \
                or any(w.get("kind") == "onboarding" for w in windows):
            failures.append(f"windows changed (a sheet, a first-run or restore window?): {windows} (was {before['windows']})")
        try:
            os.kill(self.made["ticker_pid"], 0)
            row["ticker_alive"] = True
        except OSError:
            row["ticker_alive"] = False
            failures.append(f"the terminal's command (pid {self.made['ticker_pid']}) ended")
        if not wait(lambda: self.last_tick() > tick_before + 5, 10, 0.2):
            failures.append(f"the ticker's output stopped at {tick_before}")
        ticks = self.ticks()
        # History and screen are two reads that overlap: each tick once, in order.
        span = sorted({t for t in ticks if t >= max(1, tick_before - 50)})
        gaps = [b for a, b in zip(span, span[1:]) if b != a + 1]
        row["ticks"] = {"before": tick_before, "after": max(ticks) if ticks else None, "gaps": gaps[:5]}
        if gaps or not span:
            failures.append(f"the ticker's lines have a gap across the restart: {gaps[:5]}")
        # The turn started before the restart runs to its end in the same acpmux session, every word kept.
        limit = TICKS * TICK_MS / 1000 + 30
        # The chat's own state, not `agents wait` (it can answer at once for a chat the relaunched app has not loaded yet).
        done = wait(lambda: self.turn_ended() and self.turn_state() == "idle", limit, 0.25)
        items = self.chat_items()
        reply = next((i for i in reversed(items) if i.get("role") == "assistant"), {})
        text = json.dumps(reply)
        words = re.findall(r"tick(\d+)", text)
        row["turn"] = {"ended": bool(done), "words": len(words), "cancelled": "cancel" in text.lower(),
                       "state": json.dumps(l5.unwrap(self.inst.cmux("agents", "chat", "state", self.made["chat"])))[:600],
                       "last_items": json.dumps(items[-3:])[:1500]}
        if not done or [int(w) for w in words] != list(range(TICKS)):
            failures.append(f"the turn did not finish whole: {len(words)} of {TICKS} words, ended {bool(done)}")
        if row["turn"]["cancelled"]:
            failures.append("the turn was cancelled by the restart")
        # The helpers once the relaunched app has settled (the turn's end, 15 s on): a daemon it replaces is gone by now.
        helpers_after = self.helpers()
        row["helpers_after"] = {"count": len(helpers_after), **self.named(helpers_after)}
        lost = sorted(set(helpers) - set(helpers_after))
        row["helpers_lost"] = {p: helpers[p] for p in lost}
        row["helpers_new"] = {p: helpers_after[p] for p in sorted(set(helpers_after) - set(helpers))}
        self.scratch_logs(f"round{n}")
        self.log_tails(homes | {h for p in row["helpers_after"]["acpmux"] if (h := self.acpmux_home(p))}, f"round{n}")
        # Two stops are by design, not a restart's loss, and are listed rather than failed:
        # - an unsigned (DEV) acpmux: it takes a person key only when it starts (AcpmuxPersonKey; the key never leaves
        #   the app's memory), so the relaunched app hands it off and starts its own; its agents run on in their hosts.
        #   A signed build enrolls its key into the running daemon instead. The turn check below is what counts.
        # - the Chief home's conversation owner with nothing in it (no terminal, client or Chief brain): it stops when
        #   its app leaves, its state kept, and the next launch starts it again.
        handed = [p for p in lost if self.dev and self.ACPMUX.search(helpers[p])]
        idle_chief = [p for p in lost if " --session cmux-chief-" in helpers[p] and self.chief_owner_left_idle()]
        row["helpers_handed_off"] = handed
        row["helpers_idle_chief_owner"] = idle_chief
        lost = [p for p in lost if p not in handed and p not in idle_chief]
        if lost:
            failures.append(f"helpers ended with the app: {[(p, helpers[p][:160]) for p in lost]}")
        terminal_owner = [p for p in row["helpers_before"]["cmux-tui"] if " --session cmux-chief-" not in helpers[p]]
        if not terminal_owner:
            failures.append("no cmux-tui terminal owner was running before the restart")
        elif set(terminal_owner) - set(row["helpers_after"]["cmux-tui"]):
            failures.append(f"the cmux-tui terminal owner changed: {terminal_owner} -> {row['helpers_after']['cmux-tui']}")
        if not row["helpers_before"]["acpmux"]:
            failures.append("no acpmux daemon was running before the restart")
        elif not self.dev and set(row["helpers_before"]["acpmux"]) - set(row["helpers_after"]["acpmux"]):
            failures.append(f"acpmux pid changed: {row['helpers_before']['acpmux']} -> {row['helpers_after']['acpmux']}")
        row["shot_after"] = self.shot(f"round{n}-after.png")
        return row

    def finish(self) -> None:
        l5.call(self.socket, "action.run", {"action": "quitEndSessions"}, timeout=10)
        wait(lambda: not self.app_pids(), 30, 0.2)  # what is left is $NX_APP_STOP's
        try:
            os.kill(self.made["ticker_pid"], 15)  # the pid the seeded command wrote
        except (OSError, AttributeError, KeyError):
            pass
        shutil.rmtree(self.scratch, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--app", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--via", choices=("palette", "action"), default="palette")
    parser.add_argument("--query", default=QUERY)
    parser.add_argument("--title", default=TITLE)
    args = parser.parse_args(argv)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    run = Run(args.app, out)
    run.query, run.title = args.query, args.title
    result: dict = {"app": run.app, "bundle_id": run.bundle_id, "rounds": []}
    try:
        run.launch()
        run.made = run.seed()
        result["seed"] = {k: v for k, v in run.made.items() if k != "pidfile"}
        for n in range(1, args.rounds + 1):
            row = run.restart(n, args.via)
            print("RESTART-UI-ROUND " + json.dumps(row, default=str), flush=True)
            result["rounds"].append(row)
            if row.get("app_pid_after") is None or not run.ready():
                break
    finally:
        try:
            run.finish()
        except Exception as error:  # noqa: BLE001  (cleanup never hides the verdict)
            print(f"cleanup: {error}", flush=True)
    rounds = result["rounds"]
    for key in ("quit_ms", "first_frame_ms", "usable_ms"):
        values = [r[key] for r in rounds if isinstance(r.get(key), int)]
        result[f"{key}_median"] = statistics.median(values) if values else None
    passed = len(rounds) == args.rounds and all(not r["failures"] for r in rounds)
    result["verdict"] = "pass" if passed else "fail"
    (out / "restart-ui.json").write_text(json.dumps(result, indent=2, default=str))
    print("RESTART-UI " + json.dumps({k: result[k] for k in ("verdict", "quit_ms_median", "first_frame_ms_median", "usable_ms_median")}
                                      | {"failures": [f for r in rounds for f in r["failures"]][:12]}), flush=True)
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
