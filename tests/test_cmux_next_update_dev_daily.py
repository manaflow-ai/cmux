#!/usr/bin/env python3
"""update-dev-daily.sh moves cmux NEXT DEV from build N to N+1 with no hand work.

The script runs against stand-ins for the network and the macOS tools (curl,
shasum, ditto, plutil, codesign, osascript, lsappinfo, open, and the app's
bundled cmux CLI), each recording its call. The stand-ins play a running app:
the bundled CLI's `app quit-keep-sessions` and osascript's quit stop it, `open`
starts it, and lsappinfo answers which app is in front.

- When the release asset's `updated_at` is the one already installed, the
  script says so and leaves the running app alone: no download, no quit.
- An update quits through the app's own Quit and Keep Sessions (terminals and
  agents keep running), swaps the bundle, and opens the app again: in front
  only when it was the front app at its quit, else behind the front app
  (`open -g` with the app's own background-reopen argument).
- An app that was not running is installed and stays closed.
- Run from another cmux's terminal (its CMUX_SOCKET_PATH, CMUX_BUNDLE_ID and
  CMUX_TAG set), the quit still goes to cmux NEXT DEV, not that app.
- A build caught half-published (the archive new, its checksum not yet) is
  not recorded as installed: the next run installs it.
- A first install quits nothing, even when System Events does not answer (an
  ssh session), and opens the new app.
"""

from __future__ import annotations

import concurrent.futures
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "cmux-next" / "update-dev-daily.sh"
APP = "cmux NEXT DEV.app"

STAND_IN = r'''#!/usr/bin/env python3
import json, os, shutil, sys
from pathlib import Path
state = Path(os.environ["FAKE_STATE"])
name = os.path.basename(sys.argv[0])
args = sys.argv[1:]
with open(state / "calls.log", "a") as log:
    log.write(json.dumps([name, *args]) + "\n")
def running(value=None):
    path = state / "running"
    if value is not None: path.write_text("true" if value else "false")
    return path.exists() and path.read_text() == "true"
if name == "curl":
    url = args[-3] if "-o" in args else args[-1]
    out = args[args.index("-o") + 1] if "-o" in args else None
    if "/releases/tags/" in url:
        body = (state / "release.json").read_text()
    elif url.endswith(".sha256"):
        body = (state / "sha256").read_text()
    else:
        body = "zip " + (state / "sha256").read_text()
    if out: Path(out).write_text(body)
    else: sys.stdout.write(body)
elif name == "shasum":
    pass
elif name == "ditto":
    if args[0] == "-x":
        app = Path(args[-1]) / "cmux NEXT DEV.app" / "Contents"
        (app / "Resources" / "bin").mkdir(parents=True)
        (app / "Info.plist").write_text("com.cmuxterm.app.debug.next")
        (app / "VERSION").write_text((state / "sha256").read_text())
        cli = app / "Resources" / "bin" / "cmux"
        shutil.copy(sys.argv[0], cli)
    else:
        shutil.copytree(args[0], args[1], symlinks=True)
elif name == "plutil":
    key, path = args[args.index("-extract") + 1], args[-1]
    if path.endswith("Info.plist"):
        print(Path(path).read_text())
    else:
        value = json.loads(Path(path).read_text())
        for part in key.split("."):
            try: value = value[int(part)] if isinstance(value, list) else value[part]
            except (KeyError, IndexError, ValueError): sys.exit(1)
        print(len(value) if isinstance(value, (list, dict)) else value)
elif name == "codesign":
    # The stand-in bundle's signer, unless a test says otherwise.
    requirement = next((arg[3:] for arg in args if arg.startswith("-R=")), None)
    if requirement is not None:
        with open(state / "requirement.log", "a") as log:
            log.write(requirement + "\n")
        signed_team = (state / "signed-team").read_text().strip() if (state / "signed-team").exists() else "7WLXT3NR37"
        signed_id = (state / "signed-identifier").read_text().strip() if (state / "signed-identifier").exists() else "com.cmuxterm.app.debug.next"
        if signed_team not in requirement or signed_id not in requirement:
            sys.exit(1)
elif name == "osascript":
    script = " ".join(args)
    if "exists process" in script:
        if (state / "running").read_text() == "unknown": sys.exit(1)
        print("true" if running() else "false")
    elif "to quit" in script: running(False)
elif name == "lsappinfo":
    # `front` names the front app; `info -only bundleid ASN` says the bundle id of that ASN, as macOS prints it.
    # A quit app is the front app no more (the app behind it is), and another ASN is not the front app's.
    front = (state / "front").read_text()
    if front == "com.cmuxterm.app.debug.next" and not running(): front = "com.apple.Terminal"
    if args[:1] == ["front"]: print("ASN:0x0-0x1001:")
    elif args == ["info", "-only", "bundleid", "ASN:0x0-0x1001:"]: print('"CFBundleIdentifier"="%s"' % front)
elif name == "open":
    running(True)
elif name == "cmux":
    # The bundled CLI addresses the app these name before its own bundle.
    if any(os.environ.get(k) for k in ("CMUX_SOCKET_PATH", "CMUX_BUNDLE_ID", "CMUX_TAG")):
        (state / "other-app-quit").write_text(" ".join(args))
    elif args[:2] == ["app", "quit-keep-sessions"]: running(False)
    elif args[:2] == ["app", "ping"]: sys.exit(0 if running() else 1)
'''


def release(updated_at: str) -> str:
    asset = lambda name, at: {"name": name, "updated_at": at}
    return json.dumps({"tag_name": "cmux-next-dev", "assets": [
        asset("cmux-NEXT-DEV.zip.sha256", updated_at), asset("cmux-NEXT-DEV.zip", updated_at)]})


_ACTIVE_TEST = threading.local()
_SHARED_BIN: Path | None = None
_PRECLONED_HOMES: dict[str, Path] = {}


def _make_stand_in_bin(bin_dir: Path) -> Path:
    bin_dir.mkdir(parents=True, exist_ok=True)
    tool = bin_dir / "stand-in"
    tool.write_text(STAND_IN)
    tool.chmod(tool.stat().st_mode | stat.S_IEXEC)
    for name in ("curl", "shasum", "ditto", "plutil", "codesign", "osascript", "lsappinfo", "open"):
        (bin_dir / name).symlink_to(tool)
    return bin_dir


class Mac:
    """A scratch home with the stand-ins on PATH and an installed build N."""

    def __init__(self, scratch: str, *, running: bool | str, installed: bool = True, front: bool = False) -> None:
        self.root = Path(scratch)
        self.state = self.root / "state"
        self.state.mkdir(parents=True, exist_ok=True)
        if _SHARED_BIN is not None:
            self.bin = _SHARED_BIN
        else:
            self.bin = _make_stand_in_bin(self.root / "bin")
        # The front app: cmux NEXT DEV itself, or another app's terminal.
        (self.state / "front").write_text("com.cmuxterm.app.debug.next" if front else "com.apple.Terminal")
        state = running if isinstance(running, str) else "true" if running else "false"
        (self.state / "running").write_text(state)
        self.publish("2026-10-11T17:25:52Z", "aaaa  cmux-NEXT-DEV.zip\n")
        pre_home = _PRECLONED_HOMES.get(getattr(_ACTIVE_TEST, "name", ""))
        if installed and pre_home is not None:
            self.home = pre_home
            self.app = self.home / "Applications" / APP
            return
        self.home = self.root / "home"
        (self.home / "Applications").mkdir(parents=True, exist_ok=True)
        self.app = self.home / "Applications" / APP
        if not installed:
            return
        # Build N, installed by the script.
        assert self.update().returncode == 0
        (self.state / "calls.log").unlink()
        (self.state / "running").write_text(state)

    def publish(self, updated_at: str, sha256: str) -> None:
        (self.state / "release.json").write_text(release(updated_at))
        (self.state / "sha256").write_text(sha256)

    def update(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = {"PATH": f"{self.bin}:/usr/bin:/bin", "HOME": str(self.home), "FAKE_STATE": str(self.state),
               "TMPDIR": str(self.root), **(env or {})}
        return subprocess.run(["bash", str(SCRIPT), *args], env=env, capture_output=True, text=True, timeout=60)

    def calls(self) -> list[list[str]]:
        log = self.state / "calls.log"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def running(self) -> bool:
        return (self.state / "running").read_text() == "true"

    def installed(self) -> str:
        return (self.app / "Contents" / "VERSION").read_text()


def test_nothing_new_leaves_the_running_app_alone() -> None:
    with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
        mac = Mac(scratch, running=True)
        result = mac.update()
        assert result.returncode == 0, result.stderr
        assert "up to date" in result.stdout, result.stdout
        calls = mac.calls()
        assert not [c for c in calls if c[0] in ("ditto", "osascript", "open") or c[:3] == ["cmux", "app", "quit-keep-sessions"]], calls
        assert not [c for c in calls if c[0] == "curl" and c[-3].endswith(".zip")], calls
        assert mac.running()


def test_an_update_keeps_sessions_and_reopens_the_app() -> None:
    # The app was the front app at its quit: the new build opens in front again.
    with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
        mac = Mac(scratch, running=True, front=True)
        mac.publish("2026-10-11T19:02:10Z", "bbbb  cmux-NEXT-DEV.zip\n")
        result = mac.update()
        assert result.returncode == 0, result.stderr
        calls = [c for c in mac.calls() if c[0] in ("cmux", "osascript", "open")
                 and "exists process" not in " ".join(c) and c[1:3] != ["app", "ping"]]
        # Quit and Keep Sessions, never a bare quit, then the new build opens.
        assert calls == [["cmux", "app", "quit-keep-sessions"], ["open", str(mac.app)]], calls
        assert mac.installed() == "bbbb  cmux-NEXT-DEV.zip\n"
        assert mac.running()
        # Installed now, so the same asset is nothing new.
        assert "up to date" in mac.update().stdout


def test_an_update_run_from_elsewhere_reopens_the_app_behind() -> None:
    # Another app was in front (a schedule, an agent, another app's terminal): the reopen takes no focus.
    with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
        mac = Mac(scratch, running=True)
        mac.publish("2026-10-11T19:02:10Z", "bbbb  cmux-NEXT-DEV.zip\n")
        result = mac.update()
        assert result.returncode == 0, result.stderr
        calls = [c for c in mac.calls() if c[0] in ("cmux", "osascript", "open")
                 and "exists process" not in " ".join(c) and c[1:3] != ["app", "ping"]]
        assert calls == [["cmux", "app", "quit-keep-sessions"],
                         ["open", "-g", str(mac.app), "--args", "--cmux-update-reopened-behind"]], calls
        assert mac.installed() == "bbbb  cmux-NEXT-DEV.zip\n"
        assert mac.running()
        assert "Reopened" in result.stdout, result.stdout


def test_a_closed_app_is_updated_and_stays_closed() -> None:
    with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
        mac = Mac(scratch, running=False)
        mac.publish("2026-10-11T19:02:10Z", "bbbb  cmux-NEXT-DEV.zip\n")
        result = mac.update()
        assert result.returncode == 0, result.stderr
        assert mac.installed() == "bbbb  cmux-NEXT-DEV.zip\n"
        assert not [c for c in mac.calls() if c[0] == "open"], mac.calls()
        assert not mac.running()


def test_a_republished_identical_archive_is_nothing_new() -> None:
    with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
        mac = Mac(scratch, running=True)
        # Re-uploaded (new updated_at) with the same bytes.
        mac.publish("2026-10-11T19:02:10Z", "aaaa  cmux-NEXT-DEV.zip\n")
        result = mac.update()
        assert result.returncode == 0, result.stderr
        assert "up to date" in result.stdout, result.stdout
        assert not [c for c in mac.calls() if c[0] in ("ditto", "osascript", "open")], mac.calls()


def test_an_update_from_another_cmux_terminal_quits_cmux_next_dev() -> None:
    with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
        mac = Mac(scratch, running=True)
        mac.publish("2026-10-11T19:02:10Z", "bbbb  cmux-NEXT-DEV.zip\n")
        result = mac.update(env={"CMUX_SOCKET_PATH": "/tmp/cmux.sock", "CMUX_BUNDLE_ID": "com.cmuxterm.app",
                                 "CMUX_TAG": "nightly"})
        assert result.returncode == 0, result.stderr
        assert not (mac.state / "other-app-quit").exists(), "the quit went to the terminal's own cmux"
        assert not [c for c in mac.calls() if c[0] == "osascript" and "to quit" in " ".join(c)], mac.calls()
        assert mac.installed() == "bbbb  cmux-NEXT-DEV.zip\n"
        assert mac.running()


def test_a_half_published_build_is_installed_once_published() -> None:
    with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
        mac = Mac(scratch, running=True)
        # The archive is uploaded first: its updated_at is new, its checksum still the old one.
        mac.publish("2026-10-11T19:02:10Z", "aaaa  cmux-NEXT-DEV.zip\n")
        assert "up to date" in mac.update().stdout
        # Then its checksum.
        mac.publish("2026-10-11T19:02:10Z", "bbbb  cmux-NEXT-DEV.zip\n")
        result = mac.update()
        assert result.returncode == 0, result.stderr
        assert mac.installed() == "bbbb  cmux-NEXT-DEV.zip\n", result.stdout


def test_a_first_install_quits_nothing_and_opens_the_app() -> None:
    for answer in ("false", "unknown"):
        with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
            mac = Mac(scratch, running=answer, installed=False)
            result = mac.update()
            assert result.returncode == 0, result.stderr
            assert mac.installed() == "aaaa  cmux-NEXT-DEV.zip\n"
            calls = mac.calls()
            assert not [c for c in calls if c[0] == "cmux" or (c[0] == "osascript" and "to quit" in " ".join(c))], calls
            assert [c for c in calls if c[0] == "open"] == [["open", str(mac.app)]], (answer, calls)
            assert "Reopened" not in result.stdout, result.stdout
            assert "Opened" in result.stdout, result.stdout


def test_the_requirement_pins_the_cmux_developer_id() -> None:
    with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
        mac = Mac(scratch, running=True)
        mac.publish("2026-10-11T19:02:10Z", "bbbb  cmux-NEXT-DEV.zip\n")
        assert mac.update().returncode == 0
        requirement = (mac.state / "requirement.log").read_text()
        # Anchored at Apple, signed by cmux's team, as cmux NEXT DEV's identifier.
        assert "anchor apple generic" in requirement
        assert "7WLXT3NR37" in requirement
        assert "com.cmuxterm.app.debug.next" in requirement


def test_a_bundle_from_another_team_is_not_installed() -> None:
    with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
        mac = Mac(scratch, running=True)
        before = mac.installed()
        (mac.state / "signed-team").write_text("OTHERTEAM")
        mac.publish("2026-10-11T19:02:10Z", "bbbb  cmux-NEXT-DEV.zip\n")
        result = mac.update()
        assert result.returncode != 0, result.stdout
        assert "Developer ID" in result.stderr, result.stderr
        # The bad build was refused before the running app was quit or replaced.
        assert mac.installed() == before, (before, mac.installed())
        assert not [c for c in mac.calls() if c[:3] == ["cmux", "app", "quit-keep-sessions"]], mac.calls()
        assert mac.running()


def test_the_signer_team_cannot_be_overridden_by_environment() -> None:
    with tempfile.TemporaryDirectory(prefix="dev-daily-") as scratch:
        mac = Mac(scratch, running=True)
        (mac.state / "signed-team").write_text("OTHERTEAM")
        mac.publish("2026-10-11T19:02:10Z", "bbbb  cmux-NEXT-DEV.zip\n")
        result = mac.update(env={"CMUX_NEXT_DEV_TEAM": "OTHERTEAM"})
        assert result.returncode != 0, result.stdout
        assert "Developer ID" in result.stderr, result.stderr
        assert mac.running()


def _run_named_test(item: tuple[str, object]) -> tuple[str, str | None]:
    name, test = item
    _ACTIVE_TEST.name = name
    try:
        test()
        return name, None
    except AssertionError as error:
        return name, str(error)
    finally:
        _ACTIVE_TEST.name = ""


def main() -> int:
    tests = [(name, test) for name, test in sorted(globals().items()) if name.startswith("test_") and callable(test)]
    global _SHARED_BIN, _PRECLONED_HOMES
    with tempfile.TemporaryDirectory(prefix="dev-daily-shared-") as shared_dir:
        shared = Path(shared_dir)
        # Pre-create shared read-only stand-in bin and pre-cloned installed homes on the main thread
        # before starting ThreadPoolExecutor so worker threads never write executable files (ETXTBSY-safe).
        _SHARED_BIN = _make_stand_in_bin(shared / "bin")
        template_root = shared / "template"
        template_mac = Mac(str(template_root), running=False, installed=True)
        precloned: dict[str, Path] = {}
        for name, _ in tests:
            dst_home = shared / "homes" / name
            shutil.copytree(template_mac.home, dst_home, symlinks=True)
            precloned[name] = dst_home
        _PRECLONED_HOMES = precloned
        try:
            try:
                cpus = len(os.sched_getaffinity(0))
            except (AttributeError, OSError):
                cpus = os.cpu_count() or 1
            workers = min(cpus, len(tests), 8)
            if workers >= 2:
                with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                    outcomes = list(pool.map(_run_named_test, tests))
            else:
                outcomes = [_run_named_test(item) for item in tests]
        finally:
            _PRECLONED_HOMES = {}
            _SHARED_BIN = None
    failures = 0
    for name, error in outcomes:
        if error is None:
            print(f"ok   {name}")
        else:
            failures += 1
            print(f"FAIL {name}: {error}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
