#!/usr/bin/env python3
"""Does the published NIGHTLY still offer a crash report after a crash? (goal feedback-to-fix-hours)

Downloads the newest signed NIGHTLY from the feed (as accounts-nightly-launch.py), launches it in a
private state root, ends it with SIGSEGV, launches it again, and reads what the second launch did:
- `report`: a new `<bundle>-app-*.json` in ~/Library/Logs/cmux-next naming signal 11 (the restart
  was recognized and recorded, CrashRecoveryService.appReport);
- `log`: the "previous run ended unexpectedly signal=11" line in the unified log;
- `notice`: the restart notice ("cmux restarted after a problem.") and its Report button on screen,
  read through Accessibility (best effort: a host without Accessibility for the step reads null).
It never presses Report and never opens a browser: Report only opens a prefilled issues/new page that
the person sends themselves, so a probe that stops at the notice files nothing. Sentry is off (fresh
defaults are opt-in), so the deliberate crash is sent nowhere.

dialog_files is true when the report and log both show the restart and the notice was not read as
missing. Last line: CRASH_NOTICE {json}. Exit 0 notice offered, 1 not offered, 2 the rig could not tell.
Run: cmux-ci run --class exclusive --label gui-session-v1 --script scripts/measure/crash-notice-nightly.py --ref SHA
"""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
BUNDLE = "com.cmuxterm.app.nightly"
LOGS = Path.home() / "Library/Logs/cmux-next"
NOTICE = "restarted after a problem"
# How long one launch may take to answer `app identify` with its own private app path. 90 s failed on the shared
# Mac pool (run 46595079959, 2026-12-01 07:02Z: "did not identify its private app path within 90 seconds", the
# first launch of a freshly copied app on a loaded host); the Gatekeeper assessment
# now runs before it (fetch), and each launch records how long it took (launch_seconds) so the bound follows data.
LAUNCH_SECONDS = 180
# A freshly copied NIGHTLY can exit before its private socket appears when the Mac's GUI session is busy. Give that
# infrastructure-only failure one fresh state root before reporting that the rig could not tell.
FIRST_LAUNCH_RETRIES = 1
FIRST_LAUNCH_RETRY_DELAY = 3
# How long the relaunch may take to write its own report of the crash (written off the main thread).
REPORT_SECONDS = 60


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


def short_dir(prefix: str) -> Path:
    """A fresh directory at a short /tmp path for everything a launched app gets: its socket, its state root
    and its TMPDIR. A fleet job's TMPDIR (/Users/Shared/cmux-build-fleet/job-scratch/HOST-RUNNER/job-RUN-N/tmp)
    is ~80 bytes, so a socket under it passes the 104-byte sun_path limit; /tmp keeps paths near 30 bytes."""
    return Path(tempfile.mkdtemp(prefix=prefix, dir="/tmp"))


def fresh_work() -> Path:
    work = short_dir("cn-")
    (work / "state").mkdir()
    (work / "cmux-next.json").write_text("{}\n")
    return work


_ORIG_SUBPROCESS_RUN = subprocess.run


def _pgrep_is_system() -> bool:
    pgrep_bin = shutil.which("pgrep")
    return pgrep_bin in ("/bin/pgrep", "/usr/bin/pgrep")


def _proc_pgrep_exact_full(binary: str, proc: str = "/proc") -> list[str]:
    my_pid = os.getpid()
    target_b = binary.encode("utf-8")
    needle = os.path.basename(binary).encode("utf-8")
    found: list[int] = []
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                pid = int(name)
                if pid == my_pid:
                    continue
                try:
                    fd = os.open(f"{proc}/{name}/cmdline", os.O_RDONLY)
                    try:
                        raw = os.read(fd, 65536)
                    finally:
                        os.close(fd)
                except OSError:
                    continue
                if not raw or (needle and needle not in raw):
                    continue
                if raw.rstrip(b"\x00").replace(b"\x00", b" ") == target_b:
                    found.append(pid)
    except OSError:
        return []
    found.sort()
    return [str(p) for p in found]


def _pgrep_exact_full(binary: str) -> list[str]:
    if sys.platform == "linux" and subprocess.run is _ORIG_SUBPROCESS_RUN and _pgrep_is_system():
        return _proc_pgrep_exact_full(binary)
    found = subprocess.run(["pgrep", "-f", "-x", binary], capture_output=True, text=True, timeout=10)
    return found.stdout.split()


def run(argv, timeout=120, **kwargs):
    return subprocess.run(argv, check=True, timeout=timeout, **kwargs)


def fetch(work: Path) -> tuple[Path, dict]:
    launch = module("accounts_nightly_launch", ROOT / "scripts/measure/accounts-nightly-launch.py")
    run(["curl", "-fsSL", "--max-time", "60", "-o", str(work / "feed.xml"), launch.FEED])
    selected = launch.pick_feed((work / "feed.xml").read_bytes())
    launch.download(selected["url"], work / "nightly.dmg")
    artifact = module("nightly_artifact", ROOT / "scripts/ci/nightly_next_artifact_check.py")
    selected["sha256"] = artifact.check_dmg(work / "nightly.dmg", selected["length"], selected["signature"])
    mount = work / "mount"
    mount.mkdir()
    run(["hdiutil", "attach", str(work / "nightly.dmg"), "-nobrowse", "-readonly", "-mountpoint", str(mount)],
        stdout=subprocess.DEVNULL)
    try:
        apps = list(mount.glob("*.app"))
        if len(apps) != 1:
            raise RuntimeError("expected exactly one app in the NIGHTLY DMG")
        app = (work / "cmux NIGHTLY.app").resolve()
        run(["ditto", str(apps[0]), str(app)], timeout=300)
    finally:
        subprocess.run(["hdiutil", "detach", str(mount)], capture_output=True, timeout=30)
    (work / "nightly.dmg").unlink()
    with (app / "Contents/Info.plist").open("rb") as handle:
        meta = plistlib.load(handle)
    if meta.get("CFBundleIdentifier") != BUNDLE or str(meta.get("CFBundleVersion")) != selected["build"]:
        raise RuntimeError("app identity/build does not match the feed")
    selected["commit"] = meta.get("CMUXCommit")
    selected["version"] = meta.get("CFBundleShortVersionString")
    run(["codesign", "--verify", "--deep", "--strict", str(app)])
    # The first exec of a freshly copied app waits on syspolicyd's Gatekeeper assessment (and its malware scan);
    # done here, as accounts-nightly-launch.py does, that wait is cached and stays out of the launch bound.
    run(["spctl", "-a", "--type", "execute", str(app)], timeout=300)
    return app, selected


class Launch:
    """One launch of `app` in the shared private state root; `pid` once its socket answers.

    `work` (the state root's parent) should come from short_dir. The app also gets TMPDIR=work/t: `open`
    hands it the caller's environment, NSTemporaryDirectory follows TMPDIR, and the app binds sockets
    there too, so a job's long TMPDIR made every first launch on the fleet time out with "its socket never
    answered" (each scheduled run from 2026-12-02 07:01Z to 12-06, after #72068 moved control.sock alone).
    `sockets` defaults to `work`."""

    SELF_UPDATE_OFF_ARGS = ("-SUEnableAutomaticChecks", "NO", "-SUAutomaticallyUpdate", "NO")

    @staticmethod
    def launch_command(app: Path, values: dict[str, str]) -> list[str]:
        """`/usr/bin/open` command for the private NIGHTLY instance with Sparkle/auto-update suppressed."""
        command = ["/usr/bin/open", "-W", "-g", "-n"]
        for key, value in values.items():
            command += ["--env", f"{key}={value}"]
        return command + [str(app), "--args", *Launch.SELF_UPDATE_OFF_ARGS]

    @staticmethod
    def launch_values(socket: str, work: Path) -> dict[str, str]:
        """Private-instance launch env; CMUX_DISABLE_AUTO_UPDATE keeps Sparkle from updating/quitting mid-run."""
        return {"CMUX_NEXT_SOCKET_PATH": socket, "CMUX_NEXT_STATE_ROOT": str(work / "state"),
                "CMUX_NEXT_CONFIG_FILE": str(work / "cmux-next.json"), "CMUX_NEXT_ALLOW_SECOND_INSTANCE": "1",
                "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_DISABLE_AUTO_UPDATE": "1"}

    def __init__(self, app: Path, work: Path, env: dict, phase: str = "launch", sockets: Path | None = None):
        self.app, self.cli = app, str(app / "Contents/Resources/bin/cmux")
        socket = str((sockets or work) / "control.sock")
        (work / "t").mkdir(exist_ok=True)
        env = {**env, "TMPDIR": f"{work / 't'}/"}
        self.values = self.launch_values(socket, work)
        self.env = {**env, **self.values, "CMUX_SOCKET_PATH": socket}
        self.launcher = subprocess.Popen(self.launch_command(app, self.values), env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.started = dt.datetime.now(dt.timezone.utc)
        self.pid = None
        began = time.monotonic()
        deadline = began + LAUNCH_SECONDS
        identity: dict = {}
        while time.monotonic() < deadline and self.pid is None:
            if self.launcher.poll() is not None:
                raise RuntimeError(f"{phase}: NIGHTLY exited before its private socket was ready")
            identity = self.identify()
            if identity.get("app_bundle_path") == str(app) and isinstance(identity.get("pid"), int):
                self.pid = identity["pid"]
            else:
                time.sleep(1)
        self.seconds = round(time.monotonic() - began, 1)
        if self.pid is None:
            # Name what answered: nothing (still starting) or another path (not our copy), so a red says which.
            seen = identity.get("app_bundle_path") if identity else None
            answered = f"it answered with {seen!r}" if seen else "its socket never answered"
            self.end_unanswered()
            raise RuntimeError(f"{phase}: NIGHTLY did not identify its private app path within {LAUNCH_SECONDS} seconds; {answered}")

    def end_unanswered(self) -> None:
        """A launch that never answered has no pid, so end() cannot reach it: the copy under this run's
        own temp tree (no other process runs from it) gets SIGTERM, else it outlives the job on the host
        (2026-12-03: one such copy was still running on cmux34 after its probe ended)."""
        binary = str(self.app / "Contents/MacOS/cmux")
        pids = _pgrep_exact_full(binary)
        DIAGNOSIS.update(diagnose(self, pids))  # Launch.__init__ raises, so no instance is kept
        for pid in pids:
            try:
                os.kill(int(pid), signal.SIGTERM)
            except (ProcessLookupError, ValueError):
                pass
        try:
            self.launcher.wait(timeout=60)
        except subprocess.TimeoutExpired:
            pass

    def identify(self) -> dict:
        try:
            reply = subprocess.run([self.cli, "app", "identify", "--json"], env=self.env,
                                   capture_output=True, text=True, timeout=10)
            return json.loads(reply.stdout)
        except (OSError, subprocess.TimeoutExpired, ValueError):
            return {}

    def owned(self) -> bool:
        identity = self.identify()
        return identity.get("pid") == self.pid and identity.get("app_bundle_path") == str(self.app)

    def end(self, how: int) -> bool:
        """Sends `how` to our own launch only, then waits for its open -W helper."""
        if self.pid and self.owned():
            try:
                os.kill(self.pid, how)
            except ProcessLookupError:
                pass
        try:
            self.launcher.wait(timeout=60)
            return True
        except subprocess.TimeoutExpired:
            return False


DIAGNOSIS: dict = {}


def tail_of(path: Path, lines: int = 25) -> list[str]:
    try:
        return path.read_text(errors="replace").splitlines()[-lines:]
    except OSError:
        return []


def diagnose(launch: "Launch", pids: list[str]) -> dict:
    """What a launch that never answered looked like, so the next red names its cause: the app process or none,
    the launcher's state, the socket file, the console user (an `open` from a job outside the GUI session starts
    nothing), and the tails of the app's own logs written since the launch."""
    work = launch.app.parent
    socket = Path(launch.values["CMUX_NEXT_SOCKET_PATH"])

    def sh(*argv: str) -> str:
        try:
            return subprocess.run(argv, capture_output=True, text=True, timeout=20).stdout.strip()[-600:]
        except (OSError, subprocess.TimeoutExpired):
            return ""

    started = launch.started.timestamp()
    logs = {p.name: tail_of(p) for p in sorted(LOGS.glob("*")) if p.is_file() and p.stat().st_mtime >= started}
    return {
        "app_pids": pids,
        "launcher_returncode": launch.launcher.poll(),
        "socket_exists": socket.exists(),
        "work_listing": sorted(p.name for p in work.iterdir())[:40],
        "state_listing": sorted(p.name for p in (work / "state").glob("*"))[:40],
        "console_user": sh("stat", "-f", "%Su", "/dev/console"),
        "whoami": sh("id", "-un"),
        "gui_domain": sh("launchctl", "print", f"gui/{os.getuid()}")[:200],
        "ps": sh("ps", "-o", "pid,stat,etime,command", "-p", ",".join(pids)) if pids else "",
        "log_tails": dict(list(logs.items())[:4]),
    }


def new_reports(after: float) -> list[dict]:
    rows = []
    for path in sorted(LOGS.glob(f"{BUNDLE}-app-*.json")):
        if path.stat().st_mtime < after:
            continue
        try:
            body = json.loads(path.read_text())
        except ValueError:
            continue
        rows.append({"file": path.name, "signal": body.get("signal"), "version": body.get("version")})
    return rows


def log_line(since: dt.datetime) -> str | None:
    start = since.astimezone().strftime("%Y-%m-%d %H:%M:%S")
    reply = subprocess.run(["log", "show", "--style", "compact", "--start", start, "--predicate",
                            'subsystem == "com.cmuxterm.app.next" AND category == "crash"'],
                           capture_output=True, text=True, timeout=120)
    hits = [line for line in reply.stdout.splitlines() if "previous run ended unexpectedly" in line]
    return hits[-1].strip()[-240:] if hits else None


TOAST = "cmux.toast.app.restartNotice"  # CrashRecoveryService.presentRestartNotice's CmuxToast id


def notice(pid: int) -> dict | None:
    """The restart notice's text and buttons through Accessibility; None when AX is not allowed here.

    The notice is a CmuxToast: an AXGroup whose AXDescription is the message and whose AXIdentifier is
    `cmux.toast.app.restartNotice`, with buttons that carry their title as AXDescription
    (CmuxToastView, CmuxToastButton). So every element is read by role, identifier, description, title
    and value, not only AXStaticText values and AXButton names."""
    script = f'''
on attr(e, n)
  try
    set v to value of attribute n of e
    if v is missing value then return ""
    return v as text
  on error
    return ""
  end try
end attr
tell application "System Events"
  set p to first process whose unix id is {pid}
  set out to {{}}
  repeat with w in windows of p
    try
      repeat with e in (entire contents of w)
        try
          set end of out to (my attr(e, "AXRole") & tab & my attr(e, "AXIdentifier") & tab & my attr(e, "AXDescription") & tab & my attr(e, "AXTitle") & tab & my attr(e, "AXValue"))
        end try
      end repeat
    end try
  end repeat
  set AppleScript's text item delimiters to linefeed
  return out as text
end tell'''
    try:
        reply = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        return None
    if reply.returncode != 0:
        return None
    return read_notice(reply.stdout)


def read_notice(listing: str) -> dict:
    """The notice from `notice`'s listing: one element per line, role, identifier, description, title
    and value separated by tabs."""
    rows = [(line.split("\t") + [""] * 5)[:5] for line in listing.splitlines() if "\t" in line]
    text = None
    report = False
    for role, ident, *labels in rows:
        if text is None and (ident == TOAST or role != "AXButton"):
            text = next((v for v in labels if NOTICE in v), None)
        if role == "AXButton" and (ident == TOAST + ".action" or any(v.strip() == "Report" for v in labels)):
            report = True
    return {"text": text[:200] if text else None, "report_button": report}


def main() -> int:
    out = ROOT / ".build/crash-notice-nightly"
    out.mkdir(parents=True, exist_ok=True)
    work = fresh_work()  # socket, state root and the app's TMPDIR all stay short (short_dir, Launch)
    work_dirs = [work]
    result: dict = {"synthetic": True, "at": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
    first = second = None
    clean = True
    try:
        app, selected = fetch(work)
        result.update(build=selected["build"], version=selected.get("version"), commit=selected.get("commit"))
        env = module("app_launch_env", ROOT / "scripts/cmux-next/app_launch_env.py").launch_env(os.environ)
        env = {k: v for k, v in env.items() if not k.startswith(("CMUX_UITEST_", "CMUX_DOGFOOD_", "CMUX_GITHUB_TEST_", "CMUX_AUTH_"))}
        for attempt in range(FIRST_LAUNCH_RETRIES + 1):
            try:
                first = Launch(app, work, env, "first launch")
                break
            except RuntimeError as error:
                retryable = str(error).startswith("first launch: NIGHTLY exited before its private socket was ready")
                if not retryable or attempt == FIRST_LAUNCH_RETRIES:
                    raise
                result["first_launch_retry"] = {"attempt": attempt + 1, "error": str(error)}
                time.sleep(FIRST_LAUNCH_RETRY_DELAY)
                work = fresh_work()
                work_dirs.append(work)
        result["launch_seconds"] = {"first": first.seconds}
        time.sleep(8)  # past the quick-exit window, so the crash reads as a crash and not a launch failure
        crashed_at = time.time()
        if not first.end(signal.SIGSEGV):
            raise RuntimeError("the crashed NIGHTLY did not end within 60 s")
        second = Launch(app, work, env, "relaunch")
        result["launch_seconds"]["relaunch"] = second.seconds
        deadline = time.monotonic() + 45
        seen = None
        while time.monotonic() < deadline:
            seen = notice(second.pid)
            if seen is None or seen["text"]:
                break
            time.sleep(3)
        result["notice"] = seen
        # The relaunch writes its report from a background task after listing DiagnosticReports
        # (CrashRecoveryService.init), so it can land seconds after the socket answers: a probe that read
        # once, right away, saw no report while the log line was there (cmux-ci step 0f0f7c647baac47e8fe237c9,
        # 2026-12-06: relaunch in 1.2 s, "reports": []). Wait for it, within REPORT_SECONDS.
        report_deadline = time.monotonic() + REPORT_SECONDS
        while True:
            result["reports"] = new_reports(crashed_at)
            if any(row.get("signal") == 11 for row in result["reports"]) or time.monotonic() >= report_deadline:
                break
            time.sleep(1)
        result["log"] = log_line(first.started)
        recorded = any(row.get("signal") == 11 for row in result["reports"])
        result["dialog_files"] = bool(recorded and result["log"] and (seen is None or (seen["text"] and seen["report_button"])))
        if seen is None:
            result["notice_read"] = "no Accessibility for this step: the notice is inferred from the report and log"
        subprocess.run(["screencapture", "-x", str(out / "after-restart.png")], capture_output=True, timeout=30)
    except Exception as error:  # noqa: BLE001 — every failure is the probe's answer, as JSON
        result["dialog_files"] = None
        if DIAGNOSIS:
            result["diagnosis"] = DIAGNOSIS
        result["error"] = str(error) if type(error) is RuntimeError else f"{type(error).__name__}: {error}"[:300]
    finally:
        for launch in (second, first):
            if launch and launch.launcher.poll() is None:
                clean &= launch.end(signal.SIGTERM)
        if clean:
            for path in work_dirs:
                shutil.rmtree(path, ignore_errors=True)  # this run alone made the temp trees
        result["cleanup_ok"] = clean
    (out / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    print("CRASH_NOTICE " + json.dumps(result, sort_keys=True), flush=True)
    # 0: the notice is there; 1: it is not (the finding); 2: the rig could not tell
    return {True: 0, False: 1}.get(result.get("dialog_files"), 2)


if __name__ == "__main__":
    raise SystemExit(main())
