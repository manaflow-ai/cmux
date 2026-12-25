#!/usr/bin/env python3
"""Force quit with agents at work: quit_gamut_check.py with one more quit path, `forcequit`.

`forcequit` is NSRunningApplication forceTerminate on the app. `forcequit-dock` is the Dock's Force Quit as it
was seen on 2026-12-15: the same, plus SIGTERM to every process macOS attributes to the app. Before the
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

FORCE_PATHS = ("forcequit", "forcequit-dock")
q.PATHS = q.PATHS + FORCE_PATHS
_libc = ctypes.CDLL(None)


def responsible_for(pid: int) -> int | None:
    """The pid macOS attributes PID to; None where the lookup is missing or fails (not the same as "not the app")."""
    try:
        got = int(_libc.responsibility_get_pid_responsible_for_pid(ctypes.c_int(pid)))
    except AttributeError:
        return None
    return got if got > 0 else None


_ORIG_SUBPROCESS_RUN = subprocess.run


def _ps_is_system() -> bool:
    ps_bin = shutil.which("ps")
    return ps_bin in ("/bin/ps", "/usr/bin/ps")


def _proc_command_of(pid: int, proc: str = "/proc") -> str:
    try:
        fd = os.open(f"{proc}/{pid}/comm", os.O_RDONLY)
        try:
            raw = os.read(fd, 1024)
        finally:
            os.close(fd)
        return os.path.basename(raw.decode("utf-8", "replace").strip())
    except OSError:
        return ""


def command_of(pid: int) -> str:
    if sys.platform == "linux" and subprocess.run is _ORIG_SUBPROCESS_RUN and _ps_is_system():
        return _proc_command_of(pid)
    done = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True, timeout=10)
    return os.path.basename(done.stdout.strip())


def launch(app: Path, env: dict, out_log: Path):
    """l5.launch, the app its own responsible process (the launch marks pipe kept: the exec is in place)."""
    marks_read, marks_write = os.pipe()
    # CMUX_DEV_KEEP_HELPERS=1: a tagged DEV build starts `cmux-tui __dev-reaper` (DevBuildReaper.swift), which SIGTERMs
    # every host the build started once the app exits. A shipped app has no reaper, and the proof measures a shipped
    # app's force quit: with it on, every forcequit round of fleet step 377aa3af (2026-12-16) lost its agent to the
    # reaper 40 ms after the app, on base and head alike.
    env = {**env, "CMUX_NEXT_LAUNCH_MARKS_FD": str(marks_write), "CMUX_DEV_KEEP_HELPERS": "1"}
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
_before_quit: dict[int, str] = {}  # pid -> "ppid pgid command" of the run's processes just before the force quit
LOG_FILE_MAX = 20 * 1024 * 1024
LOG_TOTAL_MAX = 120 * 1024 * 1024


def _proc_process_rows(pids, proc: str = "/proc") -> dict[int, str]:
    rows: dict[int, str] = {}
    for pid in pids:
        try:
            fd = os.open(f"{proc}/{pid}/stat", os.O_RDONLY)
            try:
                raw = os.read(fd, 4096)
            finally:
                os.close(fd)
        except OSError:
            continue
        lparen = raw.find(b"(")
        rparen = raw.rfind(b")")
        if lparen < 0 or rparen <= lparen:
            continue
        fields = raw[rparen + 2:].split()
        if len(fields) < 3:
            continue
        comm = os.path.basename(raw[lparen + 1:rparen].decode("utf-8", "replace"))
        ppid = fields[1].decode("ascii", "replace")
        pgid = fields[2].decode("ascii", "replace")
        rows[int(pid)] = f"{ppid} {pgid} {comm}"
    return rows


def process_rows(pids) -> dict[int, str]:
    """pid -> "ppid pgid command" of each of PIDS still running (one ps call)."""
    if not pids:
        return {}
    if sys.platform == "linux" and subprocess.run is _ORIG_SUBPROCESS_RUN and _ps_is_system():
        return _proc_process_rows(pids)
    done = subprocess.run(["ps", "-o", "pid=,ppid=,pgid=,comm=", "-p", ",".join(map(str, pids))],
                          capture_output=True, text=True, timeout=10)
    rows = {}
    for line in done.stdout.splitlines():
        parts = line.split(None, 3)
        if len(parts) == 4 and parts[0].isdigit():
            rows[int(parts[0])] = f"{parts[1]} {parts[2]} {os.path.basename(parts[3])}"
    return rows


def sigterm_attributed(owners: dict[int, int | None], app_pid: int) -> list[int]:
    """`forcequit-dock`: SIGTERM to each process OWNERS attributes to APP_PID, as the Dock's Force Quit sent on
    2026-12-15 (nine SIGTERMs in 1.7 s to the app's responsible processes, the agent hosts among them). The pids
    sent to, in order."""
    sent = []
    for p, owner in sorted(owners.items()):
        # Asked again now: a pid that ended since `owners` was read and was reused is no longer attributed to the app.
        if owner != app_pid or p == app_pid or responsible_for(p) != app_pid:
            continue
        try:
            os.kill(p, signal.SIGTERM)
        except OSError:
            continue
        sent.append(p)
    return sent


def quit_app(app, path: str):
    if path not in FORCE_PATHS:
        return _quit_app(app, path)
    pid = app.process.pid
    pids = [p for p in smoke.own_pids(app.root) if p != pid]
    _before_quit.clear()
    _before_quit.update(process_rows(pids))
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
    if path == "forcequit-dock":
        # forceTerminate alone was measured not to reach the app's responsible processes (run 4: the agent alive
        # after the app ended, base and head); the Dock's own Force Quit of 12-15 did. Send what it sent.
        _attribution["dock_sigterm"] = [f"{p} {command_of(p)}" for p in sigterm_attributed(owners, pid)]
    why, _ = _quit_app(app, path)  # an unknown path only waits for the app's end (QuitFailed past 20 s)
    quit_ms = round((time.monotonic() - asked) * 1000)
    # Which of the run's processes the force quit itself ended: gone 1 s after the app was.
    if not why:
        time.sleep(1)  # sleep-ok: macOS signals the app's responsible processes as the app ends
    alive_now = process_rows(list(_before_quit))
    _attribution["ended_by_quit"] = [f"{p} {row}" for p, row in _before_quit.items() if p not in alive_now]
    return why, quit_ms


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
    # This round's quit fills these; a round that never quit (not run, another path) reports none, not the last one's.
    _attribution.clear()
    _before_quit.clear()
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
    # The run's processes of before the quit that ended later, by the round's end: the reopen's doing. A ps or
    # copy failure is this round's note, never the end of the run's other rounds.
    try:
        still = process_rows(list(_before_quit))
        by_quit = {r.split(" ", 1)[0] for r in row.get("ended_by_quit") or []}
        row["ended_after_quit"] = [f"{p} {r}" for p, r in _before_quit.items()
                                   if p not in still and str(p) not in by_quit]
    except (OSError, subprocess.SubprocessError) as error:
        row["ended_after_quit"] = f"unread: {error}"
    try:
        row["logs"] = keep_logs(Path(self.root), self.out / f"logs-{path}-{state}-{row.get('round')}")
    except OSError as error:
        row["logs"] = f"not kept: {error}"
    print("FQH-PROCS " + q.json.dumps({k: row.get(k) for k in (
        "path", "state", "round", "agent_pid_before", "ended_by_quit", "ended_after_quit", "logs")}, default=str), flush=True)
    print("FQH-ROUND " + q.json.dumps({k: row.get(k) for k in (
        "path", "state", "not_run", "quit_ms", "app_responsible_for_itself", "responsible_to_app", "dock_sigterm",
        "responsible_unknown", "agent_pid_before", "agent_alive_while_quit", "agent_alive_after", "video", "failures")}, default=str), flush=True)
    return row


def keep_logs(root: Path, dest: Path) -> int:
    """Copies of the round home's log files (acpmux's daemon and host logs among them) into DEST; how many."""
    candidates: list[tuple[Path, int]] = []
    stack = [os.fspath(root)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                            continue
                        if ".log" not in name or not entry.is_file(follow_symlinks=False):
                            continue
                        size = entry.stat(follow_symlinks=False).st_size
                    except OSError:
                        continue
                    candidates.append((Path(entry.path), size))
        except OSError:
            continue
    candidates.sort(key=lambda item: item[0])
    kept = total = 0
    for path, size in candidates:
        if size > LOG_FILE_MAX or total + size > LOG_TOTAL_MAX:
            continue
        target = dest / path.relative_to(root)
        target.parent.mkdir(parents=True, exist_ok=True)
        try:
            shutil.copyfile(path, target)
        except OSError:
            continue
        kept, total = kept + 1, total + size
    return kept


q.Gamut.record_start = record_start
q.Gamut.round = round_

if __name__ == "__main__":
    sys.exit(q.main())
