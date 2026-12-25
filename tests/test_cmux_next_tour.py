#!/usr/bin/env python3
"""scripts/cmux-next/media/tour.py, run as the CLI against a fake app: the step shots
and the video frames come from the app's own window (`debug.window_snapshot` on its
control socket) without touching the desktop, and a snapshot error lands on the step."""

from __future__ import annotations

import json
import multiprocessing
import os
import plistlib
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/media/tour.py"
PNG = b"\x89PNG\r\n\x1a\n" + b"0" * 32

# The app: serves CMUX_NEXT_SOCKET_PATH, one request per connection, and logs
# each method. FAKE_SNAPSHOT_ERROR makes every snapshot answer with an error.
FAKE_APP = r'''#!/usr/bin/env python3
import json, os, socket, threading
path = os.environ["CMUX_NEXT_SOCKET_PATH"]
log = os.environ["FAKE_LOG"]
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path)
server.listen(8)
lock = threading.Lock()
with open(log, "a") as out:
    out.write(json.dumps({"method": "_launch", "params": {"no_activate": os.environ.get("CMUX_NEXT_NO_ACTIVATE"),
                                                         "skip_onboarding": os.environ.get("CMUX_NEXT_SKIP_ONBOARDING")}}) + "\n")
    markers = {key: os.environ[key] for key in ("CMUX_SOCKET_PATH", "CMUX_BUNDLE_ID", "CMUX_TAG", "MUX_AGENT_TOKEN_FILE")
               if key in os.environ}
    out.write(json.dumps({"method": "_markers", "params": markers}) + "\n")
    customize_dir = os.environ.get("CMUX_CUSTOMIZE_DIR")
    out.write(json.dumps({"method": "_customize", "params": {"dir": customize_dir,
                                                             "made": bool(customize_dir) and os.path.isdir(customize_dir)}}) + "\n")
    home = os.environ.get("CMUX_CAPTURE_SHELL_HOME") or ""
    zshrc = os.path.join(home, ".zshrc")
    out.write(json.dumps({"method": "_fixture", "params": {"shell_home": home,
        "zshrc": open(zshrc).read() if home and os.path.isfile(zshrc) else None}}) + "\n")
def answer(connection):
    with connection:
        data = b""
        while not data.endswith(b"\n"):
            chunk = connection.recv(65536)
            if not chunk:
                return
            data += chunk
        request = json.loads(data)
        method, params = request["method"], request.get("params") or {}
        with lock, open(log, "a") as out:
            out.write(json.dumps({"method": method, "params": params}) + "\n")
        if method == "debug.layers":
            result = {"windows": [{"frame": [100, 100, 800, 600]}]}
        elif method == "debug.fixture":
            result = {"rows": params.get("count", 0)}
        elif method == "debug.fixture_error":
            result = {"error": "no Home page in the active window"}
        elif method == "debug.window_snapshot" and os.environ.get("FAKE_SNAPSHOT_ERROR"):
            result = {"error": os.environ["FAKE_SNAPSHOT_ERROR"]}
        elif method == "debug.fixture_page":
            result = {"ok": params.get("set") != "missing", "set": params.get("set")}
        elif method == "debug.palette.capture" and params.get("path", "").endswith("-collect-blank.png"):
            result = {"query": "api"}
        elif method == "debug.palette.capture":
            with open(params["path"], "wb") as image:
                image.write(b"\x89PNG\r\n\x1a\n" + b"1" * 32)
            result = {"path": params["path"], "query": "api"}
        elif method == "debug.window_snapshot":
            with open(params["path"], "wb") as image:
                image.write(b"\x89PNG\r\n\x1a\n" + b"0" * 32)
            result = {"path": params["path"], "width": 1600, "height": 1200, "method": "composited"}
        else:
            connection.sendall(json.dumps({"id": 1, "ok": False, "error": "unknown method"}).encode() + b"\n")
            return
        connection.sendall(json.dumps({"id": 1, "ok": True, "result": result}).encode() + b"\n")
while True:
    connection, _ = server.accept()
    threading.Thread(target=answer, args=(connection,), daemon=True).start()
'''

# The bundled CLI: answers ping and identify, and accepts every step.
FAKE_CLI = r'''#!/usr/bin/env python3
import json, sys
if "identify" in sys.argv:
    print(json.dumps({"app": "cmux-next", "version": "0.0.0", "build": "1", "bundle_id": "dev.cmux.test"}))
if __import__("os").environ.get("FAKE_CLI_FAIL") and any(
    word in {"unsupported", "required"} for word in sys.argv
):
    raise SystemExit(1)
'''

# macOS tools the tour runs: the console user is root (no `launchctl asuser`),
# pkill finds nothing, and sips "converts" by copying.
FAKE_TOOLS = {
    "stat": "#!/bin/sh\necho root\n",
    "pkill": "#!/bin/sh\nexit 1\n",
    "osascript": "#!/bin/sh\necho \"$*\" >> \"$FAKE_LOG.osascript\"\n",
    "sips": "#!/bin/sh\n# sips -s format jpeg IN --out OUT\ncp \"$4\" \"$6\"\n",
}


# A screen route through a prefix, the way `launchctl asuser` runs commands:
# osascript finds the app's window as id 4242 and screencapture writes an
# image, logging its arguments to FAKE_CAPTURES.
FAKE_ROUTE = r'''#!/bin/sh
case "$1" in
  osascript) echo 4242 ;;
  /usr/sbin/screencapture) shift; echo "$*" >> "$FAKE_CAPTURES"; for last; do :; done; printf 'SCREEN' > "$last" ;;
  *) exec "$@" ;;
esac
'''

# tour.py's CLI with the probe answering that the route works; on macOS the
# probe would find it by writing a display image.
ROUTE_LAUNCHER = r'''import runpy, sys
sys.path.insert(0, sys.argv[1])
import tour
route = sys.argv[2]
def probe(self, scratch):
    self.capture_prefix, self.capture_mode = [route], "direct"
tour.Session.probe_capture = probe
sys.argv = [tour.__file__] + sys.argv[3:]
sys.exit(tour.main())
'''


# tour.py's CLI on a runner whose screen no route can capture: no screencapture route, no capture helper and no
# window video, as on the Linux CI runners. Without it the probe on a Mac with a Screen Recording grant (an agent's
# laptop) captured that Mac's real display, found the "direct" route, and the snapshot-error tests got a display
# capture mode instead of the app window's (2 reds in AppWindowCaptureTests and EveryWindowCaptureTests).
NO_ROUTE_LAUNCHER = r'''import sys
sys.path.insert(0, sys.argv[1])
import tour
tour.HELPER_CANDIDATES = ()
_init = tour.Session.__init__
def no_routes(self):
    _init(self)
    self.capture_routes = []
tour.Session.__init__ = no_routes
def no_video(self):
    self.reason = "no screen in this test"
    return False
tour.WindowVideo.start = no_video
sys.argv = [tour.__file__] + sys.argv[2:]
sys.exit(tour.main())
'''


def executable(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}
_FORK_METHODS: list[tuple[str, str]] = []
_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_STARTED = False


def _usable_cpus() -> int:
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(fn):
    def wrapper(self):
        if not getattr(self, "_running_in_pool", False):
            key = (type(self).__name__, fn.__name__)
            if key in _FORK_RESULTS:
                outcome = _FORK_RESULTS[key]
                if outcome is None:
                    return
                kind, detail = outcome
                if kind == "skip":
                    self.skipTest(detail)
                self.fail(detail)
        return fn(self)

    wrapper.__name__ = fn.__name__
    wrapper.__qualname__ = fn.__qualname__
    wrapper.__doc__ = fn.__doc__
    wrapper._is_fork_case = True
    return wrapper


def _register_fork_classes(*classes: type[unittest.TestCase]) -> None:
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name in unittest.defaultTestLoader.getTestCaseNames(cls):
            if getattr(getattr(cls, name, None), "_is_fork_case", False):
                _FORK_METHODS.append((cls.__name__, name))


def _run_fork_case(item: tuple[str, str]):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool() -> None:
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class AppWindowCaptureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is AppWindowCaptureTests:
            _ensure_fork_pool()

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.temp = tempfile.TemporaryDirectory(prefix="tour-test.")
        self.root = Path(self.temp.name)
        self.app = self.root / "cmux DEV test.app"
        (self.app / "Contents").mkdir(parents=True)
        with (self.app / "Contents/Info.plist").open("wb") as plist:
            plistlib.dump({"CFBundleExecutable": "fakeapp"}, plist)
        executable(self.app / "Contents/MacOS/fakeapp", FAKE_APP)
        executable(self.app / "Contents/Resources/bin/cmux", FAKE_CLI)
        for name, text in FAKE_TOOLS.items():
            executable(self.root / "bin" / name, text)
        self.log = self.root / "requests.jsonl"
        self.tour = self.root / "demo.json"
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 1.2},
            {"title": "Split right", "cmux": ["action", "run", "splitRight"], "wait": 1.2},
        ]}), encoding="utf-8")

    def tearDown(self) -> None:
        if hasattr(self, "temp"):
            self.temp.cleanup()

    def run_tour(self, screen_route: bool = False, **extra: str) -> tuple[subprocess.CompletedProcess, dict]:
        env = {key: value for key, value in os.environ.items() if not key.startswith("CMUX_")}
        env.update(PATH=f"{self.root / 'bin'}{os.pathsep}{env.get('PATH', '')}", FAKE_LOG=str(self.log), **extra)
        out = self.root / "out"
        launcher = self.root / "no-route.py"
        launcher.write_text(NO_ROUTE_LAUNCHER, encoding="utf-8")
        argv = [sys.executable, str(launcher), str(SCRIPT.parent)]
        if screen_route:
            route, launcher = self.root / "route", self.root / "launch.py"
            executable(route, FAKE_ROUTE)
            launcher.write_text(ROUTE_LAUNCHER, encoding="utf-8")
            argv = [sys.executable, str(launcher), str(SCRIPT.parent), str(route)]
        done = subprocess.run(argv + ["--app", str(self.app), "--out", str(out), str(self.tour)],
                              capture_output=True, text=True, timeout=120, env=env)
        manifest = json.loads((out / "demo/manifest.json").read_text(encoding="utf-8"))
        return done, manifest

    @_fork_case
    def test_shots_and_frames_come_from_the_app_window(self) -> None:
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(manifest["result"], "pass")
        self.assertEqual(manifest["capture_mode"], "app window (debug.window_snapshot)")
        out = self.root / "out/demo"
        for step in manifest["steps"]:
            self.assertNotIn("shot_error", step)
            self.assertEqual((out / step["shot"]).read_bytes(), PNG)
        self.assertNotIn("frames_error", manifest)
        self.assertGreaterEqual(len(manifest["frames"]), 2)
        for frame in manifest["frames"]:
            self.assertRegex(frame["file"], r"^frames/frame-\d{5}\.jpg$")
            self.assertTrue((out / frame["file"]).is_file())
        requests = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        snapshots = [request["params"] for request in requests if request["method"] == "debug.window_snapshot"]
        self.assertTrue(snapshots)
        self.assertTrue(all(params.get("kind") == "main" for params in snapshots))
        # No raw window image is left behind outside the published folders.
        self.assertEqual(sorted(path.name for path in out.iterdir()), ["app.log", "frames", "manifest.json", "shots"])

    @_fork_case
    def test_the_tour_never_activates_the_app(self) -> None:
        # Tours on one Mac run side by side and drive their apps through the
        # socket, so none takes focus or the key window from another.
        done, _ = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertFalse(Path(f"{self.log}.osascript").exists())
        launches = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        launches = [entry["params"] for entry in launches if entry["method"] == "_launch"]
        self.assertEqual([entry["no_activate"] for entry in launches], ["1"], "the app refuses activation itself")

    @_fork_case
    def test_the_tour_skips_first_run_onboarding(self) -> None:
        # A fresh profile's onboarding sheet covered the window, so every shot showed it, not the tour.
        done, _ = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        launches = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        launches = [entry["params"] for entry in launches if entry["method"] == "_launch"]
        self.assertEqual([entry["skip_onboarding"] for entry in launches], ["1"])

    @_fork_case
    def test_the_app_runs_as_under_capture_with_a_fixture_prompt(self) -> None:
        # pr-media's privacy check refused every core-tour shot for the CI Mac's name in the
        # composer's machine picker and in the zsh prompt (`cmux@<host> ~ %`). Under capture
        # (CMUX_CAPTURE_SHELL_HOME) the app names the showcase Mac and its zsh reads this home.
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        try:
            import pr_media_privacy
        finally:
            sys.path.pop(0)
        done, _ = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        entries = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        [fixture] = [entry["params"] for entry in entries if entry["method"] == "_fixture"]
        self.assertTrue(Path(fixture["shell_home"]).is_absolute())
        self.assertFalse(Path(fixture["shell_home"]).is_relative_to(self.root / "out"), "never published as media")
        # What a shot shows: the machine label, and the prompt zsh draws in the tour's home (`%1~` is `~`).
        match = re.search(r"(?m)^PROMPT='([^']*)'$", fixture["zshrc"])
        self.assertIsNotNone(match, fixture["zshrc"])
        prompt = match.group(1).replace("%1~", "~").replace("%#", "%")
        self.assertNotRegex(prompt, r"%[^ ]", "no other prompt escape (%m, %n) names the host or account")
        prompt += " echo hello from the cmux-next tour"
        # "Studio Mac": AgentTabStore.showcaseMachineName, the name the app shows under capture.
        found = pr_media_privacy.findings(["Studio Mac", prompt], list(pr_media_privacy.GENERIC_PATTERNS))
        self.assertEqual(found, [])

    @_fork_case
    def test_no_other_cmux_marker_reaches_the_app(self) -> None:
        # Any of LaunchIdentity.otherCmuxMarkers makes the app drop the tour's socket and capture home
        # as another cmux's, so a tour run from an agent's terminal would show the runner's prompt again.
        done, _ = self.run_tour(MUX_AGENT_TOKEN_FILE=str(self.root / "token"))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        entries = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        self.assertEqual([entry["params"] for entry in entries if entry["method"] == "_markers"], [{}])

    @_fork_case
    def test_a_working_window_snapshot_never_probes_the_desktop(self) -> None:
        # A desktop capture shows whatever covers the window (permission
        # prompts, other jobs' windows), so it is only the fallback.
        done, _ = self.run_tour()
        self.assertIn("screen capture: app window (debug.window_snapshot)", done.stdout)
        self.assertNotIn("no screen capture route", done.stdout)

    @_fork_case
    def test_without_a_window_snapshot_the_tour_uses_a_screen_route(self) -> None:
        done, manifest = self.run_tour(screen_route=True, FAKE_SNAPSHOT_ERROR="unknown method",
                                       FAKE_CAPTURES=str(self.root / "captures.log"))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(manifest["capture_mode"], "direct")
        self.assertGreater(manifest["capture_fps"], 2)
        self.assertIn("video_fallback", manifest)
        out = self.root / "out/demo"
        for step in manifest["steps"]:
            self.assertEqual(step["status"], "ok")
            self.assertEqual((out / step["shot"]).read_bytes(), b"SCREEN")
        self.assertTrue(manifest["frames"])
        # That window alone, by its window server id, never a rectangle of the
        # display: another tour's window over it on the same Mac stays out.
        self.assertEqual(manifest["capture_window"], 4242)
        captures = (self.root / "captures.log").read_text(encoding="utf-8").splitlines()
        self.assertTrue(captures)
        for argv in captures:
            self.assertIn("-l4242", argv.split())
            self.assertFalse(any(word.startswith("-R") for word in argv.split()), argv)

    @_fork_case
    def test_a_snapshot_error_is_recorded_on_each_step(self) -> None:
        _, manifest = self.run_tour(FAKE_SNAPSHOT_ERROR="no such window")
        self.assertEqual(manifest["capture_mode"], "app window (debug.window_snapshot)")
        self.assertEqual(manifest["result"], "degraded")
        for step in manifest["steps"]:
            self.assertNotIn("shot", step)
            self.assertIn("no such window", step["shot_error"])
        self.assertEqual(manifest["frames"], [])
        self.assertIn("no such window", manifest["frames_error"])

    @_fork_case
    def test_matching_rendered_state_postcondition_passes(self) -> None:
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Split right", "cmux": ["action", "run", "splitRight"], "wait": 0,
             "expect": {"method": "debug.layers", "fields": {"windows.0.frame": [100, 100, 800, 600]}}},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(manifest["result"], "pass")
        step = manifest["steps"][0]
        self.assertEqual(step["status"], "ok")
        self.assertEqual(step["postcondition"]["status"], "passed")
        self.assertIn("matched windows.0.frame", step["postcondition"]["detail"])

    @_fork_case
    def test_a_shot_no_expect_checked_is_reported_unchecked(self) -> None:
        # "ok" on a shot step only says the step ran: without an `expect` nothing read the screen it
        # shows (a palette still with an empty field passed as "the command is selected", #28323).
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 0, "shot": False},
            {"title": "Unchecked shot", "cmux": ["action", "run", "splitRight"], "wait": 0},
            {"title": "Checked shot", "wait": 0,
             "expect": {"method": "debug.layers", "fields": {"windows.0.frame": [100, 100, 800, 600]}}},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(manifest["result"], "pass")
        launch, unchecked, checked = manifest["steps"]
        self.assertEqual([step["status"] for step in manifest["steps"]], ["ok", "ok", "ok"])
        self.assertEqual([step["checked"] for step in manifest["steps"]], [False, False, True])
        self.assertNotIn("shot", launch)
        self.assertIn("shot", unchecked)
        self.assertRegex(done.stdout, r"02 unchecked +Unchecked shot")
        self.assertRegex(done.stdout, r"03 ok +Checked shot")
        self.assertRegex(done.stdout, r"01 ok +Launch")

    @_fork_case
    def test_required_rendered_state_mismatch_fails(self) -> None:
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Split right", "cmux": ["action", "run", "splitRight"], "wait": 0,
             "expect": {"method": "debug.layers", "fields": {"windows.0.frame": [1, 2, 3, 4]}}},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 1)
        self.assertEqual(manifest["result"], "failed")
        step = manifest["steps"][0]
        self.assertEqual(step["status"], "failed")
        self.assertEqual(step["postcondition"]["status"], "failed")
        self.assertIn("expected [1, 2, 3, 4]", step["postcondition"]["detail"])

    @_fork_case
    def test_optional_rendered_state_mismatch_degrades(self) -> None:
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Optional layout", "wait": 0, "optional": "layout is not ported",
             "expect": {"method": "debug.layers", "fields": {"windows.0.frame": [1, 2, 3, 4]}}},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(manifest["result"], "degraded")
        step = manifest["steps"][0]
        self.assertEqual(step["status"], "unavailable")
        self.assertEqual(step["postcondition"]["status"], "unavailable")
        self.assertIn("layout is not ported", step["detail"])

    @_fork_case
    def test_optional_failure_is_degraded_but_required_failure_is_failed(self) -> None:
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 0},
            {"title": "Unavailable feature", "cmux": ["unsupported"], "optional": "not ported", "wait": 0},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour(FAKE_CLI_FAIL="1")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(manifest["result"], "degraded")
        self.assertEqual(manifest["steps"][1]["status"], "unavailable")

        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 0},
            {"title": "Required feature", "cmux": ["required"], "wait": 0},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour(FAKE_CLI_FAIL="1")
        self.assertEqual(done.returncode, 1)
        self.assertEqual(manifest["result"], "failed")
        self.assertEqual(manifest["steps"][1]["status"], "failed")

    @_fork_case
    def test_a_display_step_shoots_the_screen_so_menus_show(self) -> None:
        # A menu is its own window, so the main window's snapshot leaves it
        # out; a `display` step's shot comes from the screen, cropped to the window.
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 0},
            {"title": "Profile menu", "cmux": ["action", "run", "sidebar.profileMenu"], "wait": 0,
             "display": True},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour(screen_route=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(manifest["capture_mode"], "app window (debug.window_snapshot)")
        out = self.root / "out/demo"
        launch, menu = manifest["steps"]
        self.assertEqual((out / launch["shot"]).read_bytes(), PNG)
        self.assertNotIn("shot_error", menu)
        self.assertEqual((out / menu["shot"]).read_bytes(), b"SCREEN")

    @_fork_case
    def test_an_rpc_step_sends_its_request_before_the_shot(self) -> None:
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Fixture rows", "rpc": {"method": "debug.fixture", "params": {"count": 3}}, "wait": 0},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(manifest["result"], "pass")
        step = manifest["steps"][0]
        self.assertEqual(step["status"], "ok")
        self.assertEqual(step["rpc"], "debug.fixture")
        self.assertIn('"rows": 3', step["output"])
        methods = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        sent = [m for m in methods if m["method"] == "debug.fixture"]
        self.assertEqual(sent, [{"method": "debug.fixture", "params": {"count": 3}}])
        self.assertLess(methods.index(sent[0]),
                        max(i for i, m in enumerate(methods) if m["method"] == "debug.window_snapshot"))

    @_fork_case
    def test_an_rpc_error_fails_a_required_step_and_degrades_an_optional_one(self) -> None:
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Required", "rpc": {"method": "debug.fixture_error"}, "wait": 0},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 1)
        self.assertEqual(manifest["steps"][0]["status"], "failed")
        self.assertIn("no Home page", manifest["steps"][0]["detail"])

        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Optional", "rpc": {"method": "debug.unknown"}, "optional": "not in this build", "wait": 0},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(manifest["result"], "degraded")
        self.assertEqual(manifest["steps"][0]["status"], "unavailable")
        self.assertIn("not in this build", manifest["steps"][0]["detail"])

    @_fork_case
    def test_rpc_needs_a_method_and_object_params(self) -> None:
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        for rpc in ({"params": {}}, {"method": "debug.x", "params": []}, {"method": "debug.x", "extra": 1}, "debug.x"):
            with self.subTest(rpc=rpc):
                self.tour.write_text(json.dumps({"title": "Demo", "steps": [{"title": "Bad", "rpc": rpc}]}), encoding="utf-8")
                with self.assertRaisesRegex(tour.TourError, "`rpc` must be"):
                    tour.load_tour(self.tour)

    @_fork_case
    def test_goto_runs_cmux_ui_goto_and_is_never_optional(self) -> None:
        # Leo, 2026-12-08: "you guys need to be able to directly go form one place to the other."
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [{"title": "Rows", "goto": "sidebar/sessions-12"}]}),
                             encoding="utf-8")
        self.assertEqual(tour.load_tour(self.tour)["steps"][0]["cmux"], ["ui", "goto", "sidebar/sessions-12"])
        for bad, why in (({"goto": "sidebar", "optional": "not yet"}, "never optional"),
                         ({"goto": "sidebar", "cmux": ["action", "run", "x"]}, "one route name"),
                         ({"goto": ""}, "one route name")):
            with self.subTest(bad=bad):
                self.tour.write_text(json.dumps({"title": "Demo", "steps": [{"title": "Bad", **bad}]}), encoding="utf-8")
                with self.assertRaisesRegex(tour.TourError, why):
                    tour.load_tour(self.tour)

    @_fork_case
    def test_env_sets_cmux_next_launch_variables_with_the_checkout_path(self) -> None:
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        self.tour.write_text(json.dumps({"title": "Demo", "env": {"CMUX_NEXT_BROWSER_IMPORT_HOME": "{repo}/fixtures/home"},
                                         "steps": [{"title": "Launch"}]}), encoding="utf-8")
        self.assertEqual(tour.load_tour(self.tour)["env"], {"CMUX_NEXT_BROWSER_IMPORT_HOME": f"{ROOT}/fixtures/home"})
        # A fixture store the app's terminals see too; {workdir} is filled in at run time.
        self.tour.write_text(json.dumps({"title": "Demo", "env": {"CMUX_AUTOMATIONS_DIR": "{workdir}/automations"},
                                         "steps": [{"title": "Launch"}]}), encoding="utf-8")
        self.assertEqual(tour.load_tour(self.tour)["env"], {"CMUX_AUTOMATIONS_DIR": "{workdir}/automations"})
        for env in ({"PATH": "/x"}, {"CMUX_NEXT_X": 1}, ["CMUX_NEXT_X"], {"CMUX_SOCKET_PATH": "/x"}):
            with self.subTest(env=env):
                self.tour.write_text(json.dumps({"title": "Demo", "env": env, "steps": [{"title": "Launch"}]}), encoding="utf-8")
                with self.assertRaisesRegex(tour.TourError, "`env` maps"):
                    tour.load_tour(self.tour)

    @_fork_case
    def test_every_tour_gets_its_own_customize_folder_and_customize_makes_it(self) -> None:
        # With no CMUX_CUSTOMIZE_DIR the daemon falls back to the runner's own
        # ~/.config/cmux/customize, so a personal extension there would draw itself into every
        # tour's shots. Each tour therefore names its own folder, whether or not it writes an app
        # there; `customize: true` is what makes the folder before the launch.
        done, _ = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        entries = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        [plain] = [e["params"]["dir"] for e in entries if e["method"] == "_customize"]
        self.assertTrue(plain and plain.endswith("/customize"), plain)
        self.assertFalse(Path(plain).is_relative_to(Path.home() / ".config"), "never the runner's own")
        [made] = [e["params"]["made"] for e in entries if e["method"] == "_customize"]
        self.assertFalse(made, "no folder until a tour says it writes an app there")
        self.log.unlink()
        data = json.loads(self.tour.read_text(encoding="utf-8"))
        self.tour.write_text(json.dumps({**data, "customize": True}), encoding="utf-8")
        done, _ = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        entries = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        [folder] = [e["params"]["dir"] for e in entries if e["method"] == "_customize"]
        self.assertTrue(folder and folder.endswith("/customize"), folder)
        self.assertNotEqual(folder, plain, "each run gets its own work directory")
        self.assertTrue([e["params"]["made"] for e in entries if e["method"] == "_customize"] == [True],
                        "customize: true makes the folder before the launch")
        self.assertFalse(Path(folder).is_relative_to(self.root / "out"), "never published as media")

    @_fork_case
    def test_customize_must_be_true_or_false_and_repo_fills_step_words(self) -> None:
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        self.tour.write_text(json.dumps({"title": "Demo", "customize": "yes", "steps": [{"title": "Launch"}]}),
                             encoding="utf-8")
        with self.assertRaisesRegex(tour.TourError, "`customize` must be true or false"):
            tour.load_tour(self.tour)
        self.tour.write_text(json.dumps({"title": "Demo", "customize": True, "steps": [
            {"title": "Copy", "cmux": ["terminal", "write", "--text", "cp {repo}/a ."]},
            {"title": "Import", "cmux": ["browser", "import", "--from", "{repo}/fixture"]}]}), encoding="utf-8")
        loaded = tour.load_tour(self.tour)
        self.assertTrue(loaded["customize"])
        # Typed into a shell: quoted, so a checkout path with a space stays one word.
        self.assertEqual(loaded["steps"][0]["cmux"],
                         ["terminal", "write", "--text", f"cp {shlex.quote(str(ROOT))}/a ."])
        # An argv word is handed over as it is; the shell never sees it.
        self.assertEqual(loaded["steps"][1]["cmux"], ["browser", "import", "--from", f"{ROOT}/fixture"])

    @_fork_case
    def test_repo_in_typed_text_is_quoted_and_the_tour_must_not_quote_it(self) -> None:
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        quoted = tour.fill_repo(["terminal", "write", "--text", "cp {repo}/a ."], "/tmp/my checkout", "t")
        self.assertEqual(quoted, ["terminal", "write", "--text", "cp '/tmp/my checkout'/a ."])
        for text in ("cp \"{repo}\"/a .", "cp '{repo}'/a ."):
            with self.assertRaisesRegex(tour.TourError, "drop the quotes"):
                tour.fill_repo(["terminal", "write", "--text", text], "/tmp/checkout", "t")

    @_fork_case
    def test_a_capture_shot_object_is_a_named_shot(self) -> None:
        # new-tab-resume.json carries `cmux-ci capture` shot objects; tour.py rejected them, so every nightly tour
        # failed its --check and no What's New clip recorded (2026-11-21).
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 1.2, "shot": {"name": "light-resume-id", "with_popups": True, "dismiss": False}},
            {"title": "Split right", "cmux": ["action", "run", "splitRight"], "wait": 1.2},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual([step["shot"] for step in manifest["steps"]],
                         ["shots/01-light-resume-id.png", "shots/02-split-right.png"])

    @_fork_case
    def test_a_shot_object_needs_a_slug_name_and_known_keys(self) -> None:
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        for shot in ({"name": "../x"}, {"name": "ok", "zoom": 2}, {"dismiss": False}, {"name": "ok", "dismiss": "no"},
                     "yes"):
            with self.subTest(shot=shot):
                self.tour.write_text(json.dumps({"title": "Demo", "steps": [{"title": "Launch", "shot": shot}]}),
                                     encoding="utf-8")
                with self.assertRaisesRegex(tour.TourError, "`shot` is true, false or a capture shot object"):
                    tour.load_tour(self.tour)

    @_fork_case
    def test_display_must_be_true_or_false(self) -> None:
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "display": "yes"},
        ]}), encoding="utf-8")
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        with self.assertRaisesRegex(tour.TourError, "`display` must be true or false"):
            tour.load_tour(self.tour)

    @_fork_case
    def test_an_rpc_step_sends_its_method_and_params_to_the_app(self) -> None:
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 1.2},
            {"title": "Fixture page", "rpc": {"method": "debug.fixture_page", "params": {"set": "tabs"}}, "wait": 0.5},
        ]}), encoding="utf-8")
        _, manifest = self.run_tour()
        step = manifest["steps"][1]
        self.assertEqual(step["status"], "ok", step)
        requests = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        self.assertIn({"method": "debug.fixture_page", "params": {"set": "tabs"}}, requests)

    @_fork_case
    def test_an_rpc_step_that_answers_ok_false_fails(self) -> None:
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 1.2},
            {"title": "Fixture page", "rpc": {"method": "debug.fixture_page", "params": {"set": "missing"}}, "wait": 0.5},
        ]}), encoding="utf-8")
        _, manifest = self.run_tour()
        step = manifest["steps"][1]
        self.assertEqual(step["status"], "failed", step)
        self.assertIn("ok: false", step["detail"])

    @_fork_case
    def test_a_collect_step_keeps_the_image_its_rpc_writes(self) -> None:
        capture = {"method": "debug.palette.capture", "params": {"path": "{collect}"}}
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 1.2},
            {"title": "Palette", "rpc": capture, "collect": "sidebar-order.png", "wait": 0},
        ]}), encoding="utf-8")
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        step = manifest["steps"][1]
        self.assertEqual(step["status"], "ok", step)
        self.assertIn({"kind": "collected", "shot": "shots/02-collect-sidebar-order.png"}, step["windows"])
        self.assertTrue((self.root / "out/demo/shots/02-collect-sidebar-order.png").is_file())
        requests = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        sent = [r["params"]["path"] for r in requests if r["method"] == "debug.palette.capture"]
        self.assertEqual(sent, [str(self.root / "out/demo/shots/02-collect-sidebar-order.png")])

    @_fork_case
    def test_a_collect_step_whose_rpc_writes_nothing_fails(self) -> None:
        capture = {"method": "debug.palette.capture", "params": {"path": "{collect}"}}
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 1.2},
            {"title": "Palette", "rpc": capture, "collect": "blank.png", "wait": 0},
        ]}), encoding="utf-8")
        _, manifest = self.run_tour()
        step = manifest["steps"][1]
        self.assertEqual(step["status"], "failed", step)
        self.assertIn("wrote no image", step["detail"])

    @_fork_case
    def test_collect_needs_a_file_name_and_an_rpc_that_names_it(self) -> None:
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        capture = {"method": "debug.palette.capture", "params": {"path": "{collect}"}}
        for step, message in (
            ({"collect": "../x.png", "rpc": capture}, "lowercase file name"),
            ({"collect": "Shot.PNG", "rpc": capture}, "lowercase file name"),
            ({"collect": "x.png"}, "needs an `rpc`"),
            ({"collect": "x.png", "rpc": {"method": "debug.palette.capture", "params": {"path": "/tmp/x.png"}}},
             "needs an `rpc`"),
        ):
            with self.subTest(step=step):
                self.tour.write_text(json.dumps({"title": "Demo", "steps": [{"title": "Bad", **step}]}),
                                     encoding="utf-8")
                with self.assertRaisesRegex(tour.TourError, message):
                    tour.load_tour(self.tour)


# The app with a floating panel open: `debug.window_list` names its windows,
# and window_snapshot takes any window's number (popovers, panels, sheets).
WINDOWS = [
    {"id": 1, "kind": "main", "visible": True, "alpha": 1, "frame": {"x": 0, "y": 0, "width": 800, "height": 600}},
    {"id": 7, "kind": "notificationsPanel", "class": "NSPanel", "visible": True, "alpha": 1,
     "frame": {"x": 900, "y": 40, "width": 220, "height": 90}},
    {"id": 8, "kind": "panel", "visible": False, "alpha": 1, "frame": {"x": 0, "y": 0, "width": 300, "height": 200}},
    {"id": 9, "kind": "popover", "visible": True, "alpha": 1, "frame": {"x": 0, "y": 0, "width": 4, "height": 4}},
    {"id": 10, "kind": "sheet", "visible": True, "alpha": 0, "frame": {"x": 0, "y": 0, "width": 300, "height": 200}},
    {"id": 11, "kind": "quickReply", "visible": True, "alpha": 1, "frame": {"x": 10, "y": 10, "width": 360, "height": 120}},
    # Child windows the main shot already composites: the overlay panel and a Chromium page.
    {"id": 12, "kind": "panel", "class": "OverlayHostPanel", "parent": 1, "visible": True, "alpha": 1,
     "frame": {"x": 0, "y": 0, "width": 800, "height": 600}},
    {"id": 14, "kind": "NSWindow", "parent": 1, "visible": True, "alpha": 1,
     "frame": {"x": 0, "y": 0, "width": 600, "height": 400}},
    # A sheet is not composited into its parent's shot.
    {"id": 13, "kind": "sheet", "parent": 1, "visible": True, "alpha": 1,
     "frame": {"x": 200, "y": 100, "width": 400, "height": 300}},
]
WINDOW_LIST = (
    '        if method == "debug.window_list":\n'
    '            result = {"windows": json.loads(os.environ["FAKE_WINDOWS"])}\n'
    '        elif method == "debug.layers":\n'
)


class EveryWindowCaptureTests(AppWindowCaptureTests):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is EveryWindowCaptureTests:
            _ensure_fork_pool()

    """A step shoots the main window and every other visible window of the app (floating
    panels, popovers, sheets), so a panel outside the main window is in the media."""

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        super().setUp()
        executable(self.app / "Contents/MacOS/fakeapp",
                   FAKE_APP.replace('        if method == "debug.layers":\n', WINDOW_LIST, 1))

    def run_tour(self, screen_route: bool = False, **extra: str):
        extra.setdefault("FAKE_WINDOWS", json.dumps(WINDOWS))
        return super().run_tour(screen_route, **extra)

    @_fork_case
    def test_shots_and_frames_come_from_the_app_window(self) -> None:
        # The main window's frames and shots are unchanged; the panels add images beside them.
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        out = self.root / "out/demo"
        for step in manifest["steps"]:
            self.assertRegex(step["shot"], r"^shots/\d{2}-[a-z0-9-]+\.png$")
            stem = step["shot"][: -len(".png")]
            self.assertEqual(step["windows"], [
                {"id": 7, "kind": "notificationsPanel", "shot": f"{stem}--w7.png"},
                {"id": 11, "kind": "quickReply", "shot": f"{stem}--w11.png"},
                {"id": 13, "kind": "sheet", "shot": f"{stem}--w13.png"},
            ])
            for window in step["windows"]:
                self.assertEqual((out / window["shot"]).read_bytes(), PNG)
        requests = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        numbered = {request["params"].get("window") for request in requests
                    if request["method"] == "debug.window_snapshot" and "window" in request["params"]}
        self.assertEqual(numbered, {7, 11, 13})

    @_fork_case
    def test_an_app_without_a_window_list_shoots_the_main_window_only(self) -> None:
        executable(self.app / "Contents/MacOS/fakeapp", FAKE_APP)
        done, manifest = self.run_tour()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(manifest["result"], "pass")
        for step in manifest["steps"]:
            self.assertNotIn("windows", step)
            self.assertNotIn("windows_error", step)

    @_fork_case
    def test_a_step_can_skip_the_other_windows(self) -> None:
        self.tour.write_text(json.dumps({"title": "Demo", "steps": [
            {"title": "Launch", "wait": 0, "windows": False}]}), encoding="utf-8")
        _, manifest = self.run_tour()
        self.assertNotIn("windows", manifest["steps"][0])



# The bundled CLI for --stop: logs its argv, one line per call.
LOGGING_CLI = r'''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["FAKE_LOG"], "a") as out:
    out.write(json.dumps(sys.argv[1:]) + "\n")
'''

# tour.py's CLI with a short SIGKILL grace, so a process that ignores SIGTERM costs a second.
STOP_LAUNCHER = r'''import sys
sys.path.insert(0, sys.argv[1])
import tour
tour.STOP_GRACE = 1.0
sys.exit(tour.main(sys.argv[2:]))
'''


class StopTests(unittest.TestCase):
    """--stop ends what a built app left running: its tagged daemon through the CLI, then every process whose
    executable is in the bundle (run 39199091515's chief host and acpmux daemon held cmux10s's DerivedData
    open for days), and nothing that only names the bundle in its arguments."""

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="tour-stop-test.")
        self.root = Path(self.temp.name)
        self.log = self.root / "cli.jsonl"
        executable(self.root / "bin/stat", FAKE_TOOLS["stat"])
        self.launcher = self.root / "stop.py"
        self.launcher.write_text(STOP_LAUNCHER, encoding="utf-8")
        self.processes: list[subprocess.Popen] = []

    def tearDown(self) -> None:
        for process in self.processes:
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                if process.poll() is None:
                    process.kill()
            process.wait()
        self.temp.cleanup()

    def bundle(self, path: Path, tag: str) -> Path:
        (path / "Contents").mkdir(parents=True)
        with (path / "Contents/Info.plist").open("wb") as plist:
            plistlib.dump({"CFBundleExecutable": "fakeapp", "LSEnvironment": {"CMUX_TAG": tag}}, plist)
        executable(path / "Contents/MacOS/fakeapp", "#!/bin/sh\nexit 0\n")
        executable(path / "Contents/Resources/bin/cmux", LOGGING_CLI)
        return path

    def start(self, argv: list[str], ignore_term: bool = False) -> subprocess.Popen:
        # An ignored SIGTERM survives exec, so `sleep` then needs SIGKILL.
        ignore = (lambda: signal.signal(signal.SIGTERM, signal.SIG_IGN)) if ignore_term else None
        process = subprocess.Popen(argv, start_new_session=True, preexec_fn=ignore,
                                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.processes.append(process)
        return process

    def run_from(self, bundle: Path, name: str, ignore_term: bool = False) -> subprocess.Popen:
        """`sleep` started from inside the bundle, as the app starts the chief host: the command starts with
        the bundle's path. (A link, since macOS kills a copied system binary.)"""
        link = bundle / "Contents/Resources/bin" / name
        link.symlink_to(shutil.which("sleep"))
        return self.start([str(link), "600"], ignore_term)

    def leftovers(self, bundle: Path) -> tuple[subprocess.Popen, subprocess.Popen, subprocess.Popen]:
        chief = self.run_from(bundle, "optchat-chief")
        stubborn = self.run_from(bundle, "acpmux", ignore_term=True)
        bystander = self.start(["/bin/sh", "-c", f"sleep 600; : '{bundle}/Contents/Resources/bin/optchat-chief'"])
        # Until each has settled into its sleep (ps state S: exec'd and waiting) or exited, 10 s at most.
        def settled(process: subprocess.Popen) -> bool:
            if process.poll() is not None:
                return True
            state = subprocess.run(["ps", "-o", "stat=", "-p", str(process.pid)], capture_output=True, text=True)
            return state.stdout.strip().startswith("S")

        deadline = time.monotonic() + 10
        while not all(settled(p) for p in (chief, stubborn, bystander)) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertTrue(all(process.poll() is None for process in (chief, stubborn, bystander)))
        return chief, stubborn, bystander

    def environment(self) -> dict[str, str]:
        env = {key: value for key, value in os.environ.items() if not key.startswith("CMUX_")}
        env.update(PATH=f"{self.root / 'bin'}{os.pathsep}{env.get('PATH', '')}", FAKE_LOG=str(self.log))
        return env

    def stop(self, *bundles: Path) -> subprocess.CompletedProcess:
        argv = [sys.executable, str(self.launcher), str(SCRIPT.parent)]
        for bundle in bundles:
            argv += ["--stop", str(bundle)]
        return subprocess.run(argv, capture_output=True, text=True, timeout=120, env=self.environment())

    def calls(self) -> list[list[str]]:
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]

    def test_it_ends_the_daemon_and_everything_run_from_the_bundle(self) -> None:
        bundle = self.bundle(self.root / "cmux DEV ci-media-slot0-head.app", "ci-media-slot0-head")
        chief, stubborn, bystander = self.leftovers(bundle)
        done = self.stop(bundle)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(["--session", "cmux-app-ci-media-slot0-head", "server", "stop", "--end-terminals"],
                      self.calls())
        self.assertIsNotNone(chief.poll(), "the chief host is still running")
        self.assertIsNotNone(stubborn.poll(), "a process that ignores SIGTERM is still running")
        self.assertIsNone(bystander.poll(), "a process that only names the bundle was ended")
        self.assertIn("nothing left running", done.stdout)

    def test_it_stops_every_bundle_it_is_given(self) -> None:
        base = self.bundle(self.root / "base/cmux DEV ci-media-slot0-base.app", "ci-media-slot0-base")
        head = self.bundle(self.root / "head/cmux DEV ci-media-slot0-head.app", "ci-media-slot0-head")
        left = [self.run_from(base, "optchat-chief"),
                self.run_from(head, "optchat-chief")]
        done = self.stop(base, head)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertTrue(all(process.poll() is not None for process in left), done.stdout)
        sessions = [call[1] for call in self.calls() if call[:1] == ["--session"]]
        self.assertEqual(sessions, ["cmux-app-ci-media-slot0-base", "cmux-app-ci-media-slot0-head"])

    def test_a_bundle_without_its_cli_still_has_its_processes_ended(self) -> None:
        bundle = self.bundle(self.root / "cmux DEV ci-media-slot1-head.app", "ci-media-slot1-head")
        chief = self.run_from(bundle, "optchat-chief")
        (bundle / "Contents/Resources/bin/cmux").unlink()
        done = self.stop(bundle)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIsNotNone(chief.poll())

    def test_a_missing_app_is_nothing_to_stop(self) -> None:
        done = self.stop(self.root / "never built.app")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("nothing to stop", done.stdout)

    def test_tours_or_stop_are_required(self) -> None:
        done = subprocess.run([sys.executable, str(SCRIPT)], capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 2)

    def test_the_tour_job_stops_both_apps_whatever_happened(self) -> None:
        import yaml

        workflow = yaml.safe_load((ROOT / ".github/workflows/cmux-next-media.yml").read_text(encoding="utf-8"))
        steps = workflow["jobs"]["tour"]["steps"]
        names = [step.get("name") for step in steps]
        self.assertIn("Stop this tour's apps and daemons", names)
        index = names.index("Stop this tour's apps and daemons")
        step = steps[index]
        self.assertGreater(index, names.index("Capture before and after interactions"))
        self.assertLess(index, names.index("Keep the media for the publish job"))
        self.assertIn("always()", step["if"])
        self.assertTrue(step.get("continue-on-error"))
        home = self.root / "home"
        apps = home / "Library/Developer/Xcode/DerivedData"
        base = self.bundle(apps / "cmux-ci-media-slot0-base/Build/Products/Debug/cmux DEV ci-media-slot0-base.app",
                           "ci-media-slot0-base")
        head = self.bundle(apps / "cmux-ci-media-slot0-head/Build/Products/Debug/cmux DEV ci-media-slot0-head.app",
                           "ci-media-slot0-head")
        other = self.bundle(apps / "cmux-ci-media-slot1-head/Build/Products/Debug/cmux DEV ci-media-slot1-head.app",
                            "ci-media-slot1-head")
        mine = [self.run_from(base, "optchat-chief"),
                self.run_from(head, "optchat-chief")]
        theirs = self.run_from(other, "optchat-chief")
        env = dict(self.environment(), HOME=str(home), TOUR_TAG="ci-media-slot0", RUNNER_TEMP=str(self.root),
                   GITHUB_SHA="0" * 40)
        done = subprocess.run(["bash", "-c", step["run"]], cwd=ROOT, env=env, capture_output=True, text=True,
                              timeout=120)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertTrue(all(process.poll() is not None for process in mine), done.stdout + done.stderr)
        self.assertIsNone(theirs.poll(), "another slot's app was ended")


class FixtureCropTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is FixtureCropTests:
            _ensure_fork_pool()

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        self.tour = tour
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / "row.png"
        self.geometry = {"capture": {"x": 10, "y": 20, "width": 120, "height": 40},
                         "window": {"width": 800, "height": 600}, "scale": 2, "menuVisible": True}
        self.snapshot = {"method": "composited", "floating_windows": 1}
        self.size = (1600, 1200)
        self.config = {"method": "debug.native_row_tools_fixture", "params": {"inspect": True},
                       "scale": 2, "menu": True}
        self.app = mock.Mock()
        self.app.request.side_effect = self.request

    @staticmethod
    def write_png_header(path: Path, width: int, height: int) -> None:
        path.write_bytes(b"\x89PNG\r\n\x1a\n" + b"\x00\x00\x00\x0dIHDR"
                         + width.to_bytes(4, "big") + height.to_bytes(4, "big"))

    def request(self, method: str, params: dict, **kwargs) -> dict:
        if method == "debug.window_snapshot":
            self.write_png_header(Path(params["path"]), *self.size)
            return self.snapshot
        self.assertEqual(params, {"inspect": True})
        return self.geometry

    def crop(self, argv: list[str], **kwargs) -> subprocess.CompletedProcess:
        self.assertEqual(argv[:7], ["sips", "--cropToHeightWidth", "80", "240", "--cropOffset", "40", "20"])
        self.write_png_header(Path(argv[-1]), 240, 80)
        return subprocess.CompletedProcess(argv, 0, "", "")

    @_fork_case
    def test_crops_the_composited_menu_at_true_2x(self) -> None:
        with mock.patch.object(self.tour.subprocess, "run", side_effect=self.crop) as crop:
            self.assertIsNone(self.tour.capture_fixture(self.app, self.path, self.config))
        crop.assert_called_once()
        self.assertEqual(self.tour.png_size(self.path), (240, 80))
        self.assertFalse(self.path.with_name("row-raw.png").exists())

    @_fork_case
    def test_rejects_1x_without_upscaling(self) -> None:
        self.size = (800, 600)
        with mock.patch.object(self.tour.subprocess, "run") as crop:
            self.assertIn("no upscaling", self.tour.capture_fixture(self.app, self.path, self.config))
        crop.assert_not_called()
        self.assertFalse(self.path.exists())

    @_fork_case
    def test_rejects_missing_menu_or_appkit_fallback(self) -> None:
        for fields in ({"floating_windows": 0}, {"method": "appkit"}):
            with self.subTest(fields=fields):
                self.snapshot = {"method": "composited", "floating_windows": 1, **fields}
                self.assertIn("native menu overlay", self.tour.capture_fixture(self.app, self.path, self.config))
                self.assertFalse(self.path.exists())

    @_fork_case
    def test_rejects_fixture_that_did_not_open_its_menu(self) -> None:
        self.geometry["menuVisible"] = False
        self.assertIn("not visible", self.tour.capture_fixture(self.app, self.path, self.config))
        self.assertFalse(self.path.exists())

    @_fork_case
    def test_a_failed_command_step_names_its_reason(self) -> None:
        # The job log prints `detail`; "exited 1" alone hid "no terminal is \"focused\"" (run 45880649238).
        self.app.cli.return_value = subprocess.CompletedProcess([], 1, "", 'no terminal is "focused"\n')
        result = self.tour.run_step(self.app, mock.Mock(), {"title": "Send", "cmux": ["terminal", "focused", "send"], "wait": 0},
                                    1, self.path.parent)
        self.assertEqual(result["status"], "failed")
        self.assertEqual(result["detail"], 'exited 1 (no terminal is "focused")')

    @_fork_case
    def test_capture_failure_cannot_leave_a_passing_step(self) -> None:
        step = {"title": "menu", "capture": self.config, "wait": 0}
        with mock.patch.object(self.tour, "capture_fixture", return_value="no native menu overlay"):
            result = self.tour.run_step(self.app, mock.Mock(), step, 1, self.path.parent)
        self.assertEqual(result["status"], "failed")
        self.assertNotIn("shot", result)

    @_fork_case
    def test_rejects_geometry_outside_window_or_nonfinite(self) -> None:
        for value in (790, -1, float("inf"), float("nan")):
            with self.subTest(value=value):
                self.geometry["capture"]["x"] = value
                self.assertIsNotNone(self.tour.capture_fixture(self.app, self.path, self.config))
                self.assertFalse(self.path.exists())

    @_fork_case
    def test_verifies_cropped_pixel_dimensions(self) -> None:
        def wrong_crop(argv, **kwargs):
            self.write_png_header(Path(argv[-1]), 120, 40)
            return subprocess.CompletedProcess(argv, 0, "", "")
        with mock.patch.object(self.tour.subprocess, "run", side_effect=wrong_crop):
            self.assertIn("dimensions", self.tour.capture_fixture(self.app, self.path, self.config))
        self.assertFalse(self.path.exists())


class CheckedInToursTests(unittest.TestCase):
    """Every tour under scripts/cmux-next/media/tours loads: one bad file (a step key tour.py does not
    know, as #26274's "record" was) stops every pull request's tour before it starts, since the
    runner checks them all."""

    def test_every_checked_in_tour_loads(self) -> None:
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        tours = sorted((SCRIPT.parent / "tours").glob("*.json"))
        self.assertTrue(tours)
        for path in tours:
            with self.subTest(tour=path.name):
                tour.load_tour(path)


class FocusAfterCloseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is FocusAfterCloseTests:
            _ensure_fork_pool()

    """A directional focus right after a pane close is refused at load: the close already focused a
    neighbour, and with one pane left the move fails ("no pane left of the focused pane") and fails
    the whole capture, as the main-pane tour's "Focus the chat" did on #27839."""

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        self.tour_module = tour
        self.scratch = Path(tempfile.mkdtemp(prefix="tour-focus-close-"))
        self.addCleanup(shutil.rmtree, self.scratch, ignore_errors=True)

    def load(self, steps: list[dict]) -> dict:
        path = self.scratch / "demo.json"
        path.write_text(json.dumps({"title": "Demo", "steps": steps}), encoding="utf-8")
        return self.tour_module.load_tour(path)

    @staticmethod
    def run_action(action: str) -> dict:
        return {"title": action, "cmux": ["action", "run", action], "shot": False}

    @_fork_case
    def test_a_directional_focus_right_after_a_close_is_refused(self) -> None:
        for focus in ("focusLeft", "focusRight", "focusUp", "focusDown"):
            with self.subTest(focus=focus), self.assertRaisesRegex(self.tour_module.TourError, "step 3 runs " + focus):
                self.load([{"title": "Launch"}, self.run_action("closePane"), self.run_action(focus)])

    @_fork_case
    def test_steps_that_open_no_pane_do_not_hide_the_close(self) -> None:
        tunable = {"title": "Tunable", "rpc": {"method": "debug.tunables", "params": {"key": "x", "value": "off"}}}
        setting = {"title": "Setting", "cmux": ["settings", "set", "sidebar.density", "compact"]}
        with self.assertRaisesRegex(self.tour_module.TourError, "step 5 runs focusLeft after closePane"):
            self.load([self.run_action("closePane"), tunable, setting, {"title": "Wait", "wait": 1},
                       self.run_action("focusLeft")])

    @_fork_case
    def test_other_focus_moves_do_not_hide_the_close(self) -> None:
        for move in ("focusPaneByNumber", "focusNextPane", "focusPreviousPane", "pane.focus",
                     "column.focusLeft", "focusHistoryBack"):
            with self.subTest(move=move), self.assertRaisesRegex(
                    self.tour_module.TourError, "step 3 runs focusLeft after closePane"):
                self.load([self.run_action("closePane"), self.run_action(move), self.run_action("focusLeft")])

    @_fork_case
    def test_a_pane_opened_after_the_close_allows_the_focus(self) -> None:
        link = {"title": "Link", "rpc": {"method": "debug.terminal.links", "params": {"agentLink": "https://example.com"}}}
        self.load([self.run_action("closePane"), link, self.run_action("focusLeft")])
        self.load([self.run_action("closePane"), self.run_action("splitRight"), self.run_action("focusLeft")])
        self.load([self.run_action("focusRight"), self.run_action("closePane"), self.run_action("focusPaneByNumber")])



class WindowVideoTests(unittest.TestCase):
    def test_compiler_failure_selects_the_still_fallback(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        with tempfile.TemporaryDirectory() as root:
            recording = tour.WindowVideo(mock.Mock(), 123, Path(root), Path(root))
            with mock.patch.object(tour.sys, "platform", "darwin"), \
                    mock.patch.object(tour.subprocess, "run", return_value=mock.Mock(returncode=1, stderr="SDK unavailable")):
                self.assertFalse(recording.start())
            self.assertIn("SDK unavailable", recording.reason)
            self.assertIsNone(recording.process)

    def test_failed_native_start_records_stills_with_measured_timing(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        with tempfile.TemporaryDirectory() as root:
            session = mock.Mock(prefix=[], capture_prefix=[], user="test")
            session.shareable.side_effect = lambda path: (path.mkdir(parents=True, exist_ok=True) or path)
            app = mock.Mock(identity={}, log_path=Path(root) / "absent")
            app.main_window_frame.return_value = [0, 0, 800, 600]
            native = mock.Mock(reason="SDK unavailable")
            native.start.return_value = False
            native.stop.return_value = False
            def step(*args):
                time.sleep(0.1)  # sleep-ok: a step that takes 0.1 s, the timing the stills must measure
                return {"status": "ok"}
            with mock.patch.object(tour, "App", return_value=app), \
                    mock.patch.object(tour, "WindowVideo", return_value=native), \
                    mock.patch.object(tour.Screen, "capture", return_value=None), \
                    mock.patch.object(tour, "run_step", side_effect=step), \
                    mock.patch.object(tour.signal, "signal"):
                manifest = tour.run_tour(Path(root), {"name": "demo", "title": "Demo", "steps": [{"title": "Animate"}]},
                                         Path(root), session)
            self.assertNotIn("video", manifest)
            self.assertEqual(manifest["video_fallback"], "SDK unavailable")
            self.assertGreaterEqual(len(manifest["frames"]), 2)
            self.assertGreater(manifest["capture_fps"], 2)
            self.assertAlmostEqual(manifest["frame_interval"], 1 / manifest["capture_fps"])

    def test_native_capture_stops_and_finalizes_before_the_app(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        events = []
        with tempfile.TemporaryDirectory() as root:
            session = mock.Mock(prefix=[], capture_prefix=[], user="test")
            session.shareable.side_effect = lambda path: (path.mkdir(parents=True, exist_ok=True) or path)
            app = mock.Mock(identity={}, log_path=Path(root) / "absent")
            app.main_window_frame.return_value = [0, 0, 800, 600]
            app.stop.side_effect = lambda: events.append("app-stop")
            native = mock.Mock(reason="")
            native.start.return_value = True
            native.stop.side_effect = lambda: (events.append("video-stop") or True)
            with mock.patch.object(tour, "App", return_value=app), \
                    mock.patch.object(tour, "WindowVideo", return_value=native), \
                    mock.patch.object(tour.Screen, "capture", return_value=None), \
                    mock.patch.object(tour, "run_step", return_value={"status": "ok"}), \
                    mock.patch.object(tour.signal, "signal"), \
                    mock.patch.object(tour.Recorder, "start") as stills:
                manifest = tour.run_tour(Path(root), {"name": "demo", "title": "Demo", "steps": [{"title": "Animate"}]},
                                         Path(root), session)
            self.assertEqual(manifest["video"], "capture.mov")
            self.assertEqual(events, ["video-stop", "app-stop"])
            stills.assert_not_called()

    def test_menus_asks_the_recorder_for_the_apps_menus_and_only_then(self):
        # A native menu is its own window, which a recording of the main window alone leaves out
        # (What's New customizations-menu); a tour's `menus` asks record-window for every app window.
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        for menus, flagged in ((False, False), (True, True)):
            with tempfile.TemporaryDirectory() as root:
                session = mock.Mock(capture_routes=[("console", [])])
                recording = tour.WindowVideo(session, 123, Path(root), Path(root), menus=menus)
                with mock.patch.object(tour.sys, "platform", "darwin"), \
                        mock.patch.object(tour.subprocess, "run", return_value=mock.Mock(returncode=0)), \
                        mock.patch.object(tour.subprocess, "Popen", side_effect=OSError("stop here")) as popen:
                    self.assertFalse(recording.start())
                argv = popen.call_args.args[0]
                self.assertEqual(argv[1:3], ["123", str(Path(root) / "capture.mov")])
                self.assertEqual("--menus" in argv, flagged)

    def test_a_tours_menus_reaches_its_window_video(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        with tempfile.TemporaryDirectory() as root:
            path = Path(root, "t.json")
            path.write_text(json.dumps({"title": "T", "menus": True, "steps": [{"title": "Open"}]}))
            self.assertIs(tour.load_tour(path)["menus"], True)
            path.write_text(json.dumps({"title": "T", "steps": [{"title": "Open"}]}))
            self.assertIs(tour.load_tour(path)["menus"], False)
            path.write_text(json.dumps({"title": "T", "menus": "yes", "steps": [{"title": "Open"}]}))
            with self.assertRaises(tour.TourError):
                tour.load_tour(path)
            session = mock.Mock(prefix=[], capture_prefix=[], user="test")
            session.shareable.side_effect = lambda path: (path.mkdir(parents=True, exist_ok=True) or path)
            app = mock.Mock(identity={}, log_path=Path(root) / "absent")
            app.main_window_frame.return_value = [0, 0, 800, 600]
            native = mock.Mock(reason="", menus=True)
            native.start.return_value = True
            native.stop.return_value = True
            with mock.patch.object(tour, "App", return_value=app), \
                    mock.patch.object(tour, "WindowVideo", return_value=native) as video, \
                    mock.patch.object(tour.Screen, "capture", return_value=None), \
                    mock.patch.object(tour, "run_step", return_value={"status": "ok"}), \
                    mock.patch.object(tour.signal, "signal"):
                manifest = tour.run_tour(Path(root), {"name": "demo", "title": "Demo", "menus": True,
                                                      "steps": [{"title": "Open"}]}, Path(root), session)
            self.assertIs(video.call_args.kwargs["menus"], True)
            self.assertIn("menus", manifest["video_mode"])

    def test_stop_times_out_and_kills_only_the_owned_recorder(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import tour as video
        with tempfile.TemporaryDirectory() as root:
            recording = video.WindowVideo(mock.Mock(), 123, Path(root), Path(root))
            process = mock.Mock(returncode=-9)
            process.communicate.side_effect = [subprocess.TimeoutExpired("recorder", 20), ("", "")]
            recording.process = process
            self.assertFalse(recording.stop())
            process.kill.assert_called_once_with()
            self.assertIsNone(recording.process)


class RecorderEndTests(unittest.TestCase):
    """A window whose frames stop for good is named in the manifest (frames_ended): warn-before-quit-shortcut's
    before quits on the first ⌘Q, and whats-new-clips.py ends its clip on the window going away."""

    def record(self, answers):
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        screen = mock.Mock(mode="direct")
        queue = list(answers)

        def capture(path, kind):
            answer = queue.pop(0) if queue else answers[-1]
            if answer is None:
                path.write_bytes(b"jpg")
            return answer
        screen.capture.side_effect = capture
        with tempfile.TemporaryDirectory() as root, mock.patch.object(tour, "frame_interval", return_value=0.01):
            recorder = tour.Recorder(screen, Path(root))
            recorder.step = 2
            recorder.start()
            deadline = time.monotonic() + 5
            while (queue or screen.capture.call_count < len(answers) + 2) and time.monotonic() < deadline:
                time.sleep(0.01)
            frames = recorder.stop()
        return frames, recorder.ended

    def test_frames_that_stop_for_good_name_the_step_and_reason(self):
        frames, ended = self.record([None, None, "no window server id for the app's window"])
        self.assertEqual(len(frames), 2)
        self.assertEqual((ended["step"], ended["reason"]), (2, "no window server id for the app's window"))

    def test_a_capture_that_fails_once_then_recovers_ends_nothing(self):
        _, ended = self.record([None, "busy", None])
        self.assertIsNone(ended)

    def test_a_window_never_captured_is_frames_error_not_an_end(self):
        frames, ended = self.record(["no such window"])
        self.assertEqual((frames, ended), ([], None))


class StepEnvironmentTests(unittest.TestCase):
    """A step's own CLI writes the files the launch's app reads: media run 45937441993's theme-flourishes ran
    `cmux theme install` into the runner's ~/.config/cmux-next while its tagged app read its own, so every frame
    of the clip was one unthemed window."""

    def app(self, root: Path, **kwargs):
        sys.path.insert(0, str(SCRIPT.parent))
        import tour
        bundle = root / "cmux DEV ci-media-slot0-head.app"
        (bundle / "Contents").mkdir(parents=True)
        with (bundle / "Contents/Info.plist").open("wb") as plist:
            plistlib.dump({"CFBundleExecutable": "fakeapp", "LSEnvironment": {"CMUX_TAG": "ci-media-slot0-head"}}, plist)
        session = mock.Mock(prefix=[], capture_prefix=[], shareable=lambda path: (path.mkdir(parents=True, exist_ok=True), path)[1])
        return tour.App(bundle, session, root / "work", **kwargs)

    def test_the_cli_writes_the_tours_settings_file_and_customize_folder(self) -> None:
        with tempfile.TemporaryDirectory() as temp, mock.patch.dict(os.environ, {"CMUX_NEXT_CONFIG_FILE": "/runner/own.json"}):
            root = Path(temp)
            customize, automations = str(root / "work/customize"), str(root / "work/env/automations")
            app = self.app(root, settings={}, launch_env={"CMUX_CUSTOMIZE_DIR": customize,
                                                          "CMUX_AUTOMATIONS_DIR": automations,
                                                          "ACPMUX_HARNESS_FIXTURE": "/fixture.json"})
            env = app.environment()
            self.assertEqual(env["CMUX_NEXT_CONFIG_FILE"], str(root / "work/cmux-next.json"))
            self.assertEqual(env["CMUX_CUSTOMIZE_DIR"], customize)
            self.assertEqual(env["CMUX_AUTOMATIONS_DIR"], automations)
            self.assertNotIn("ACPMUX_HARNESS_FIXTURE", env, "only the app's files, not every launch knob")

    def test_with_no_tour_settings_each_run_starts_from_an_empty_settings_file(self) -> None:
        """A tagged DEV app keeps its settings file between launches, so a tour with no `settings` used to inherit
        what the last tour on that tag wrote: a1422's omnibar tour ended on `cmux settings set appearance.density
        spacious`, its next run on the same tag started at Spacious, and its Default shots looked like Spacious, which
        read as "the density setting does nothing" (2026-12-03). Every run gets its own empty file instead."""
        with tempfile.TemporaryDirectory() as temp, mock.patch.dict(os.environ, {"CMUX_NEXT_CONFIG_FILE": "/runner/own.json"}):
            root = Path(temp)
            first = self.app(root / "first")
            first_file = Path(first.environment()["CMUX_NEXT_CONFIG_FILE"])
            self.assertEqual(first_file, root / "first/work/cmux-next.json")
            self.assertEqual(json.loads(first_file.read_text(encoding="utf-8")), {})
            first_file.write_text(json.dumps({"appearance": {"density": "spacious"}}), encoding="utf-8")
            second_file = Path(self.app(root / "second").environment()["CMUX_NEXT_CONFIG_FILE"])
            self.assertEqual(json.loads(second_file.read_text(encoding="utf-8")), {},
                             "the last run's `settings set` must not reach the next run of the same tag")

    def test_a_clip_that_installs_a_theme_has_its_own_settings_file(self) -> None:
        """`theme install` writes the settings file and the themes beside it; without the tour's own file that is
        the runner's, never the tagged app's."""
        for path in sorted((ROOT / "release-notes/next/clips").glob("*.json")):
            spec = json.loads(path.read_text(encoding="utf-8"))
            writes = [step["title"] for step in spec.get("steps", [])
                      if (step.get("cmux") or [])[:2] in (["theme", "install"], ["theme", "use"])]
            if writes and spec.get("app", "mac") == "mac":
                self.assertIn("settings", spec, f"{path.name}: {writes} write the settings file; give the spec "
                                                "\"settings\": {} so they write the tour's own")


class CustomizeTemplatesTourTests(unittest.TestCase):
    """The customize-templates tour types each template into the app's terminal (base64, so
    no shell expansion touches it, and no checkout is needed on the capture Mac); what it
    types must be the files in skills/cmux-customization/templates as they are now."""

    def test_the_tour_writes_the_checked_in_templates_and_probe(self) -> None:
        import base64
        tour = json.loads((ROOT / "scripts/cmux-next/media/tours/customize-templates.json").read_text(encoding="utf-8"))
        texts = [step["cmux"][step["cmux"].index("--text") + 1] for step in tour["steps"]
                 if "--text" in step.get("cmux", [])]
        written = {}
        for text in texts:
            for payload, target in re.findall(r'echo ([A-Za-z0-9+/=]+) \| base64 -d > "([^"]+)"', text):
                name = re.search(r"saved (\S+)", text)
                key = f"{name.group(1)}/{Path(target).name}" if name else Path(target).name
                written[key] = base64.b64decode(payload).decode("utf-8")
        templates = ROOT / "skills/cmux-customization/templates"
        expected = {f"{folder.name}/{file}": (folder / file).read_text(encoding="utf-8")
                    for folder in templates.iterdir() if folder.is_dir() for file in ("cmux-app.json", "main.js")}
        probe = ROOT / "scripts/cmux-next/media/fixtures/customize-reload-latency.py"
        expected[probe.name] = probe.read_text(encoding="utf-8")
        sync = "run scripts/cmux-next/media/tours/sync_customize_templates.py"
        self.assertEqual(sorted(written), sorted(expected), f"the tour and the template folders differ: {sync}")
        for key, text in expected.items():
            self.assertEqual(written[key], text, f"{key}: the tour types a stale copy: {sync}")
        self.assertTrue(all(text.endswith("\r") for text in texts if "echo saved " in text),
                        f"every template step presses Return after typing: {sync}")


class ConsoleUser(unittest.TestCase):
    """The session hops only to the user on the display (IOConsoleUsers kCGSSessionOnConsoleKey), never to
    /dev/console's owner, which names the last Screen Sharing login (cmuxci-gui-03 on the GUI minis since
    2026-11-18): that hop needed sudo and failed every What's New clip at launch."""

    def setUp(self) -> None:
        import importlib.util
        spec = importlib.util.spec_from_file_location("tour_console_test", SCRIPT)
        self.tour = importlib.util.module_from_spec(spec)
        sys.path.insert(0, str(SCRIPT.parent))
        self.addCleanup(sys.path.remove, str(SCRIPT.parent))
        spec.loader.exec_module(self.tour)

    def session(self, console_users: list[dict] | None) -> object:
        def run(argv, **kwargs):
            if argv[0] == "ioreg":
                if console_users is None:
                    raise FileNotFoundError("ioreg")
                return subprocess.CompletedProcess(argv, 0, plistlib.dumps({"IOConsoleUsers": console_users}), b"")
            if argv[0] == "stat":
                return subprocess.CompletedProcess(argv, 0, "cmuxci-gui-03\n", "")
            if argv[0] == "id":
                return subprocess.CompletedProcess(argv, 0, "5103\n", "")
            raise AssertionError(f"unexpected command {argv}")
        with mock.patch.object(self.tour.subprocess, "run", side_effect=run), \
                mock.patch.object(self.tour.getpass, "getuser", return_value="cmux"):
            return self.tour.Session()

    def test_the_runner_on_the_display_needs_no_hop(self) -> None:
        session = self.session([
            {"kCGSSessionUserNameKey": "cmuxci-gui-01", "kCGSSessionUserIDKey": 5101, "kCGSSessionOnConsoleKey": False},
            {"kCGSSessionUserNameKey": "cmux", "kCGSSessionUserIDKey": 501, "kCGSSessionOnConsoleKey": True},
            {"kCGSSessionUserNameKey": "cmuxci-gui-03", "kCGSSessionUserIDKey": 5103, "kCGSSessionOnConsoleKey": False},
        ])
        self.assertEqual(session.prefix, [])
        self.assertEqual(session.user, "cmux")

    def test_another_user_on_the_display_is_reached_by_its_uid(self) -> None:
        session = self.session([
            {"kCGSSessionUserNameKey": "cmux", "kCGSSessionUserIDKey": 501, "kCGSSessionOnConsoleKey": False},
            {"kCGSSessionUserNameKey": "desk", "kCGSSessionUserIDKey": 502, "kCGSSessionOnConsoleKey": True},
        ])
        self.assertEqual(session.prefix, ["sudo", "-n", "launchctl", "asuser", "502", "sudo", "-n", "-H", "-u", "desk"])
        self.assertEqual(session.user, "desk")

    def test_without_the_registry_it_reads_dev_console_as_before(self) -> None:
        session = self.session(None)
        self.assertEqual(session.prefix[:5], ["sudo", "-n", "launchctl", "asuser", "5103"])
        self.assertEqual(session.user, "cmuxci-gui-03")


_register_fork_classes(AppWindowCaptureTests, EveryWindowCaptureTests, FixtureCropTests, FocusAfterCloseTests)


if __name__ == "__main__":
    unittest.main()
