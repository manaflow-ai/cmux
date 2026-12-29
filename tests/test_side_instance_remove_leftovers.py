#!/usr/bin/env python3
"""side-instance.sh remove leaves nothing of the copy, and stop keeps the copy while macOS asks to sign in for it.

`remove` left the copy's terminal holder running for good: it runs under launchd, names no path of the copy and ignores
TERM. It left small files too, some named only by a hash of the copy's build key, and said "removed" all the same. And a
copy that ended while macOS asked to sign in for it left that question on the screen, with no app behind it.

The holders here are real processes with a holder's command line; the log, the window list and the copy's app are
stand-ins, so this runs anywhere with bash, perl and python3.
"""

import hashlib
import os
import signal
import subprocess
import sys
import textwrap
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_side_instance_remake_clears_old_identity as remake  # noqa: E402

SCRIPT = remake.SCRIPT
UID = os.getuid()
AGENT = 987654321  # no such pid: only the stand-in ps names it
HOLDER = 'BEGIN { $0 = shift } $SIG{TERM} = "IGNORE"; $| = 1; print "up\\n"; sleep 1 while 1;'

# ps as it is, plus the sign-in agent, and the copy's executable for the pid of its stand-in app.
PS = textwrap.dedent('''\
    #!/bin/sh
    real=/bin/ps; [ -x "$real" ] || real=/usr/bin/ps
    if [ "$1 $2 $3" = "-o comm= -p" ] && [ "$4" = "$FAKE_APP_PID" ]; then
      kill -0 "$4" 2>/dev/null && echo "$FAKE_APP_EXE"; exit 0
    fi
    if [ "$*" = "-axo pid=,comm=" ] && [ -n "$FAKE_AGENT" ]; then echo "$FAKE_AGENT /System/x/SafariLaunchAgent"; fi
    exec "$real" "$@"
''')


def fnv(text: str) -> str:
    value = 0x811C9DC5
    for byte in text.encode():
        value = ((value ^ byte) * 0x01000193) & 0xFFFFFFFF
    return f"{value:08x}"


class App:
    """A process that is not this test's child, as the copy's app is not: an ended child would still answer kill -0."""

    def __init__(self):
        self.pid = int(subprocess.run(["sh", "-c", "sleep 300 >/dev/null 2>&1 & echo $!"], stdout=subprocess.PIPE,
                                      start_new_session=True, check=True).stdout)

    def runs(self) -> bool:
        for _ in range(50):
            try:
                os.kill(self.pid, 0)
            except ProcessLookupError:
                return False
            if not self.ending:
                return True
            time.sleep(0.1)
        return True

    ending = False

    def kill(self) -> None:
        self.ending = True
        try:
            os.kill(self.pid, signal.SIGKILL)
        except ProcessLookupError:
            return
        self.runs()


class SideInstanceRemoveLeftoversTests(remake.SideInstanceRemakeTests):
    def setUp(self):
        self._running_in_pool = True  # no fork pool: each case has its own processes
        super().setUp()
        self.runtime = self.tmp / "tmp" / f"cmux-tui-{UID}"
        self.holder_dir = self.tmp / "hd"
        for folder in (self.runtime, self.holder_dir):
            folder.mkdir(parents=True)
        self.tool("ps", PS)
        self.tool("log", f"#!/bin/sh\necho \"$*\" >>'{self.tmp}/log.args'\n[ -f '{self.tmp}/log.txt' ] || exit 1\ncat '{self.tmp}/log.txt'\n")
        self.tool("osascript", f"#!/bin/sh\ncat '{self.tmp}/prompts'\n")
        self.env.update(SIDE_INSTANCE_RUNTIME_PARENTS=str(self.runtime.parent), SIDE_INSTANCE_HOLDER_DIR=str(self.holder_dir),
                        SIDE_INSTANCE_LOG=str(self.tmp / "bin/log"), SIDE_INSTANCE_OSASCRIPT=str(self.tmp / "bin/osascript"),
                        CMUX_SIDE_SPARE="0", FAKE_AGENT="")
        self.env.pop("CMUX_CI_STEP_KEY", None)
        self.ident = self.make(self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next"))

    def tool(self, name: str, body: str) -> None:
        path = self.tmp / "bin" / name
        path.write_text(body)
        path.chmod(0o755)

    def holder(self, owner: str, number: int) -> tuple[subprocess.Popen, Path]:
        sock = self.holder_dir / f"{number:016x}.sock"
        sock.touch()
        proc = subprocess.Popen(["perl", "-e", HOLDER, f"cmux-holder --socket {sock} --owner {owner}"],
                                stdout=subprocess.PIPE, start_new_session=True)
        self.addCleanup(proc.stdout.close)
        self.addCleanup(proc.wait)
        self.addCleanup(proc.kill)
        self.assertEqual(proc.stdout.readline(), b"up\n")
        return proc, sock

    def side(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(SCRIPT), *args], env=self.env, capture_output=True, text=True, timeout=60)

    def small_files(self) -> list[Path]:
        bundle, key, lib = self.ident["bundle"], self.ident["key"], self.home / "Library"
        chief = self.home / ".cmux/chief" / key
        chief.mkdir(parents=True)
        (self.home / ".cmux/chief" / f"{key}@acct").mkdir()
        sessions = [f"cmux-app--{fnv(key)}", f"cmux-chief-{fnv(str(chief))}", f"cmux-chief-{fnv(str(chief) + '@acct')}"]
        files = [lib / f"Application Support/cmux-next/managed-status.{bundle}.json", lib / f"Logs/cmux-next/{bundle}-updater.log",
                 lib / f"Logs/{bundle}/trace.log", lib / f"Caches/com.apple.nsurlsessiond/Downloads/{bundle}/part"]
        for session in sessions:
            sock = self.runtime / f"{session}.sock"
            host = "bh-" + hashlib.sha256(str(sock).encode()).hexdigest()[:12]
            files += [lib / f"Application Support/cmux-next/launch-snapshot-registry.{session}", lib / f"Caches/cmux-home/{session}/x",
                      Path(f"{sock}.spawn-lock"), self.runtime / host / "browser-host.sock"]
        return self.touch(files)

    def touch(self, files: list[Path]) -> list[Path]:
        for path in files:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        return files

    def test_remove_ends_only_the_copys_own_holder(self):
        bundle = self.ident["bundle"]
        ours, ours_sock = self.holder(f"{bundle}:cmux-next", 1)
        others = [self.holder(owner, n) for n, owner in enumerate(
            ("com.cmuxterm.app.nightly:-@15405", f"{bundle}0:cmux-next", f"{bundle}-b-0a1b2c:cmux-next", "cmux-app:x",
             f"x{bundle}:cmux-next", f"other:{bundle}"), 2)]
        done = self.side("remove", "pr-1")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(ours.wait(timeout=5), -signal.SIGKILL)
        self.assertFalse(ours_sock.exists())
        self.assertIn(f"ending the terminal holder {ours.pid} of {bundle}", done.stdout)
        self.assertEqual([p.poll() for p, _ in others], [None] * len(others))
        self.assertEqual([s.exists() for _, s in others], [True] * len(others))
        self.assertIn("pr-1 removed, nothing left", done.stdout)

    def test_stop_keeps_the_holder(self):
        ours, _ = self.holder(f"{self.ident['bundle']}:cmux-next", 1)
        self.assertEqual(self.side("stop", "pr-1").returncode, 0)
        self.assertIsNone(ours.poll())

    def test_remove_deletes_the_small_files_and_no_other_builds(self):
        files, bundle = self.small_files(), self.ident["bundle"]
        lib = self.home / "Library"
        others = self.touch([lib / "Application Support/cmux-next/managed-status.com.cmuxterm.app.nightly.json",
                             lib / "Application Support/cmux-next/launch-snapshot-registry.cmux-app",
                             lib / f"Application Support/cmux-next/managed-status.{bundle}0.json",
                             lib / f"Logs/{bundle}-b-0a1b2c/trace.log", self.runtime / "cmux-app.sock",
                             self.runtime / "bh-000000000000/browser-host.sock"])
        done = self.side("remove", "pr-1")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual([p for p in files if p.exists()], [])
        self.assertEqual([p for p in others if not p.exists()], [])
        self.assertIn("pr-1 removed, nothing left", done.stdout)

    def test_the_count_names_what_is_left(self):
        bundle = self.ident["bundle"]
        unknown = self.touch([self.home / f"Library/Caches/{bundle}.new-kind/x"])[0].parent
        done = self.side("remove", "pr-1")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"pr-1 removed, 1 left:\n  file {unknown}\n", done.stdout)

    def test_a_process_left_is_an_error(self):
        host = subprocess.Popen(["perl", "-e", HOLDER, f"cmux-tui __terminal-host --owner {self.ident['bundle']}:cmux-next@1"],
                                stdout=subprocess.PIPE, start_new_session=True)
        self.addCleanup(host.stdout.close)
        self.addCleanup(host.wait)
        self.addCleanup(host.kill)
        host.stdout.readline()
        done = self.side("remove", "pr-1")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(f"1 left:\n  process {host.pid} (cmux-tui)", done.stdout)

    # The copy's app as a process, and macOS's log of the connection it holds while macOS asks.
    def start_app(self, *log: str, prompts: str = "1") -> "App":
        app = App()
        self.addCleanup(app.kill)
        (self.tmp / "side/pr-1/pid").write_text(f"{app.pid}\n")
        self.env.update(FAKE_APP_PID=str(app.pid), FAKE_APP_EXE=f"{self.ident['app']}/Contents/MacOS/cmux", FAKE_AGENT=str(AGENT))
        lines = {"open": "activating connection: mach=false listener=false peer=true name=com.apple.SafariLaunchAgent.peer[{}].0x77",
                 "end": "invalidated because the client process (pid {}) either cancelled the connection or exited"}
        text = "Timestamp               Ty Process[PID:TID]\n"
        for what in log:
            text += (f"2026-12-26 17:59:25.164 Df SafariLaunchAgent[{AGENT}:61137fb] [com.apple.xpc:connection] [0x77] "
                     f"{lines[what].format(app.pid)}\n")
        (self.tmp / "log.txt").write_text(text)
        (self.tmp / "prompts").write_text(prompts + "\n")
        return app

    def test_stop_and_remove_refuse_while_macos_asks_for_the_copy(self):
        app = self.start_app("open")
        files = self.small_files()
        for command in ("stop", "remove"):
            done = self.side(command, "pr-1")
            self.assertEqual(done.returncode, 1, done.stdout)
            self.assertIn("macOS still asks to sign in for pr-1", done.stderr)
        self.assertTrue(app.runs(), "the copy still runs")
        self.assertEqual([p for p in files if not p.exists()], [])
        self.assertIn(f"peer[{app.pid}]", (self.tmp / "log.args").read_text())
        done = self.side("remove", "pr-1", "--force")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertFalse(app.runs())

    def test_a_question_that_outlived_the_app_is_still_found(self):
        app = self.start_app("open")
        app.kill()
        done = self.side("stop", "pr-1")
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("macOS still asks to sign in for pr-1", done.stderr)

    def test_stop_goes_on_when_macos_asks_nothing_for_the_copy(self):
        for name, log, prompts in (("answered", ("open", "end"), "1"), ("no prompt on screen", ("open",), "0"),
                                   ("nothing asked", (), "0")):
            with self.subTest(name):
                app = self.start_app(*log, prompts=prompts)
                done = self.side("stop", "pr-1")
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertFalse(app.runs())
                self.assertNotIn("could not tell", done.stderr)

    def test_a_log_that_does_not_say_is_said_and_stops_nothing(self):
        log = self.tmp / "log.txt"
        for name, change in (("unreadable", log.unlink), ("empty", lambda: log.write_text("")),
                             ("a question on screen that no entry explains", lambda: None)):
            with self.subTest(name):
                app = self.start_app()
                change()
                done = self.side("stop", "pr-1")
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertIn("could not tell whether macOS still asks", done.stderr)
                self.assertFalse(app.runs())

    def test_a_forced_or_fleet_stop_says_the_question_can_stay(self):
        for args, env in ((("--force",), {}), ((), {"CMUX_CI_STEP_KEY": "step"})):
            with self.subTest(args=args, env=env):
                app = self.start_app("open")
                self.env.update(env)
                done = self.side("stop", "pr-1", *args)
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertIn("that question can stay on the screen", done.stderr)
                self.assertFalse(app.runs())

    def test_a_rollback_goes_on_while_macos_asks(self):
        self.make(self.app("nightly2", "com.cmuxterm.app.nightly", "cmux-next"))
        app = self.start_app("open")
        self.tool("open", "#!/bin/sh\nexit 1\n")  # the relaunch is not under test
        before = os.stat(self.ident["app"]).st_ino
        done = self.side("rollback", "pr-1")
        self.assertIn("that question can stay on the screen", done.stderr)
        self.assertNotIn("run this again", done.stderr)
        self.assertFalse(app.runs())
        self.assertNotEqual(os.stat(self.ident["app"]).st_ino, before, "the build before is in place")

    def test_what_the_spare_leaves_counts(self):
        done = self.side("spare", "pr-1")
        spare = self.tmp / "side/pr-1-f1/.side-instance"
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        bundle = dict(line.split("=", 1) for line in spare.read_text().splitlines())["bundle"]
        unknown = self.touch([self.home / f"Library/Caches/{bundle}.new-kind/x"])[0].parent
        host = subprocess.Popen(["perl", "-e", HOLDER, f"cmux-tui __terminal-host --owner {bundle}:cmux-next@1"],
                                stdout=subprocess.PIPE, start_new_session=True)
        self.addCleanup(host.stdout.close)
        self.addCleanup(host.wait)
        self.addCleanup(host.kill)
        host.stdout.readline()
        done = self.side("remove", "pr-1")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("pr-1 removed, 2 left:\n", done.stdout)
        self.assertIn(f"  process {host.pid} (cmux-tui)\n", done.stdout)
        self.assertIn(f"  file {unknown}\n", done.stdout)


# Only this file's cases: the base class is run by its own file.
for _name in dir(remake.SideInstanceRemakeTests):
    if _name.startswith("test_"):
        setattr(SideInstanceRemoveLeftoversTests, _name, None)


if __name__ == "__main__":
    unittest.main()
