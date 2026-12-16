#!/usr/bin/env python3
"""Force quit with agents at work: quit_gamut_check.py with one more quit path, `forcequit`.

`forcequit` is the force quit a person gives from the Dock or the Force Quit window: NSRunningApplication
forceTerminate on the app, which macOS also carries to every process the app is responsible for. Before the
quit, each round records which of the run's processes macOS attributes to the app (`responsible_to_app`), so a
base whose agent hosts are attributed to it and a head whose hosts are their own show apart.

Differences from quit_gamut_check.py:
- every launch makes the app its own responsible process (fresh_home_launch_smoke.self_responsible), as a
  Finder, Dock or `open` launch does; a plain spawn leaves the app attributed to the runner's job tree, and then
  a force quit reaches nothing but the app;
- the recording goes through CuaDriver (launch_reveal_record.py: the fleet's granted recorder), from just before
  the quit until the in-flight turn has finished after the reopen.

  force_quit_hosts.py --dmg APP.dmg --out DIR [--paths forcequit] [--states midturn,tool] [--video midturn,tool]
"""
from __future__ import annotations

import ctypes
import os
import select
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "ci"))
import fresh_home_launch_smoke as smoke  # noqa: E402
import quit_gamut_check as q  # noqa: E402
import relaunch_restore_check as l5  # noqa: E402

RECORD_MAX_S = 300  # the recorder's own bound; a round stops it once its checks are done
RECORD_READY_S = 60

q.PATHS = q.PATHS + ("forcequit",)
_libc = ctypes.CDLL(None)


def responsible_for(pid: int) -> int | None:
    """The pid macOS attributes PID to; None where the lookup is missing or fails (not the same as "not the app")."""
    try:
        got = int(_libc.responsibility_get_pid_responsible_for_pid(ctypes.c_int(pid)))
    except AttributeError:
        return None
    return got if got > 0 else None


def command_of(pid: int) -> str:
    done = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True, timeout=10)
    return os.path.basename(done.stdout.strip())


def launch(app: Path, env: dict, out_log: Path):
    """l5.launch, the app its own responsible process (the launch marks pipe kept: the exec is in place)."""
    marks_read, marks_write = os.pipe()
    env = {**env, "CMUX_NEXT_LAUNCH_MARKS_FD": str(marks_write)}
    _, executable = smoke.bundle_info(app)
    argv = smoke.self_responsible([str(app / "Contents" / "MacOS" / executable), "-ApplePersistenceIgnoreState", "YES"])
    with open(out_log, "ab") as handle:
        process = subprocess.Popen(argv, env=env, cwd=env["HOME"], stdin=subprocess.DEVNULL, stdout=handle,
                                   stderr=subprocess.STDOUT, pass_fds=(marks_write,), start_new_session=True)
    os.close(marks_write)
    os.set_blocking(marks_read, False)
    return process, marks_read, marks_write


l5.launch = launch

_quit_app = q.quit_app
_attribution: dict = {}


def quit_app(app, path: str):
    if path != "forcequit":
        return _quit_app(app, path)
    pid = app.process.pid
    pids = [p for p in smoke.own_pids(app.root) if p != pid]
    owners = {p: responsible_for(p) for p in pids}
    own = responsible_for(pid)
    _attribution.clear()
    _attribution.update(app_responsible_for_itself=None if own is None else own == pid,
                        responsible_to_app=[f"{p} {command_of(p)}" for p, o in owners.items() if o == pid],
                        responsible_unknown=[p for p, o in owners.items() if o is None],
                        own_processes=len(pids))
    asked = time.monotonic()
    script = (f'ObjC.import("AppKit"); var a = $.NSRunningApplication.runningApplicationWithProcessIdentifier({pid}); '
              'if (a.isNil()) { "gone" } else { var sent = a.forceTerminate; sent ? "sent" : "refused" }')
    done = subprocess.run(["osascript", "-l", "JavaScript", "-e", script], capture_output=True, text=True, timeout=20)
    if "sent" not in done.stdout:
        return f"the force quit was not sent: {(done.stdout + done.stderr).strip()[:200]}", None
    why, _ = _quit_app(app, path)  # an unknown path only waits for the app's end (QuitFailed past 20 s)
    return why, round((time.monotonic() - asked) * 1000)


q.quit_app = quit_app


class Recorder:
    """launch_reveal_record.py record: the round, not quit_gamut_check, ends it (after the checks)."""

    def __init__(self, process: subprocess.Popen, folder: Path):
        self.process, self.folder, self.note = process, folder, ""

    def terminate(self) -> None:  # quit_gamut_check ends its recorder before the checks; this one runs on
        pass

    def communicate(self, timeout=None):
        return b"", b""

    def kill(self) -> None:
        pass

    def finish(self) -> str | None:
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGTERM)
        try:
            out, err = self.process.communicate(timeout=120)
        except subprocess.TimeoutExpired:
            self.process.kill()
            out, err = self.process.communicate(timeout=10)
        text = out.decode(errors="replace")
        for line in text.splitlines():
            if line.startswith("VIDEO "):
                return line[len("VIDEO "):].strip()
        self.note = (text + err.decode(errors="replace")).strip()[-300:]
        return None


def record_start(self, name: str):
    if not self.args.video or not any(name.endswith(s) for s in self.args.video):
        return None
    folder = self.out / f"video-{name}"
    folder.mkdir(parents=True, exist_ok=True)
    process = subprocess.Popen([sys.executable, str(HERE / "launch_reveal_record.py"), "record", str(folder),
                                str(RECORD_MAX_S)], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE)
    recorder = Recorder(process, folder)
    deadline = time.monotonic() + RECORD_READY_S
    line = b""
    while time.monotonic() < deadline and process.poll() is None:
        ready, _, _ = select.select([process.stdout], [], [], 0.5)
        if ready:
            line = process.stdout.readline()
            if line.startswith(b"READY") or line.startswith(b"CANNOT") or not line:
                break
    if not line.startswith(b"READY"):
        q.log(f"video {name}: no recording ({line.decode(errors='replace').strip() or 'not ready'})")
        Recorder(process, folder).finish()  # stopped and reaped: never left to overlap the next round's recording
        self._recorder = None
        return None
    self._recorder = recorder
    return recorder


_round = q.Gamut.round


def round_(self, path: str, state: str, update_bundle, staged=None) -> dict:
    self._recorder = None
    _attribution.clear()
    row: dict = {}
    try:
        row = _round(self, path, state, update_bundle, staged)
    finally:
        # Also when the round raised: the recording is stopped and kept, never left running into the next run.
        recorder, self._recorder = getattr(self, "_recorder", None), None
        if recorder is not None:
            video = recorder.finish()
            if video and Path(video).exists():
                kept = self.out / f"{path}-{state}{Path(video).suffix or '.mov'}"
                shutil.move(video, kept)
                shutil.rmtree(recorder.folder, ignore_errors=True)
                row["video"] = kept.name
            else:
                row["video"] = f"none: {recorder.note}"
    row.update(_attribution)
    print("FQH-ROUND " + q.json.dumps({k: row.get(k) for k in (
        "path", "state", "not_run", "quit_ms", "app_responsible_for_itself", "responsible_to_app",
        "responsible_unknown", "agent_pid_before", "agent_alive_while_quit", "agent_alive_after", "video", "failures")}, default=str), flush=True)
    return row


q.Gamut.record_start = record_start
q.Gamut.round = round_

if __name__ == "__main__":
    sys.exit(q.main())
