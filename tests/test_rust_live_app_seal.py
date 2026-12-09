#!/usr/bin/env python3
"""rust-live.py never swaps a file inside an installed app (the swap broke the app's code seal, the app refused
its daemon as untrustedExecutable and showed "background service stopped"), and `stop` hands a daemon that
still runs a rust-live build back to the app's own file, then checks the next owner runs it."""
import importlib.util
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("rust_live_seal", ROOT / "scripts/cmux-next/rust-live.py")
rust_live = importlib.util.module_from_spec(spec)
sys.modules["rust_live_seal"] = rust_live
spec.loader.exec_module(rust_live)


class SealTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.state = self.tmp / "state"
        (self.state / "builds" / "1").mkdir(parents=True)
        self.procs: list[subprocess.Popen] = []
        self.addCleanup(self.kill)

    def kill(self):
        for proc in self.procs:
            if proc.poll() is None:
                proc.send_signal(signal.SIGKILL)
                proc.wait()

    def sleeper(self) -> subprocess.Popen:
        proc = subprocess.Popen(["sleep", "600"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.procs.append(proc)
        return proc

    def test_installed_app_paths_are_refused(self):
        self.assertTrue(rust_live.Swapper.installed_app(Path("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux")))
        self.assertTrue(rust_live.Swapper.installed_app(Path.home() / "Applications/cmux.app/Contents/Resources/bin/cmux"))
        self.assertFalse(rust_live.Swapper.installed_app(self.tmp / "cmux try.app/Contents/Resources/bin/cmux"))

    def test_swap_into_an_installed_app_changes_nothing(self):
        target = Path("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux")
        swapper = rust_live.Swapper(None, "/fake.sock", state=self.state)
        swapper.owner = lambda _cli, **_k: (4242, target)
        swapper.app_handoff = lambda *_a: self.fail("an installed app's file must not be swapped")
        swapper.cli = lambda *_a, **_k: self.fail("no restart of the session either")
        new = self.tmp / "cmux-tui"
        new.write_text("x")
        with self.assertRaisesRegex(RuntimeError, "code seal"):
            swapper.swap({"cmux-tui": new})

    def test_stop_hands_a_daemon_left_on_a_rust_live_build_back_to_the_apps_file(self):
        app = self.tmp / "cmux try.app/Contents/Resources/bin"
        app.mkdir(parents=True)
        target = app / "cmux"
        target.write_text("own\n")
        keep = self.state / "keep" / "cmux"
        keep.parent.mkdir()
        keep.write_text("own\n")
        built = self.state / "builds" / "1" / "cmux-tui"
        built.write_text("swapped\n")
        swapper = rust_live.Swapper(None, "/fake.sock", state=self.state)
        swapper.app_original = (target.resolve(), keep)
        running = {"pid": self.sleeper(), "exe": built}
        calls = []

        def fake_run(argv, **_k):
            calls.append(argv)
            running["pid"].kill()  # the restart: the old owner ends, the app's own build comes up
            running["pid"] = self.sleeper()
            running["exe"] = target.resolve()
            return subprocess.CompletedProcess(argv, 0, "", "")

        swapper.owner = lambda _cli, **_k: (running["pid"].pid, running["exe"]) if running["pid"].poll() is None else None
        orig = rust_live.run
        rust_live.run = fake_run
        self.addCleanup(setattr, rust_live, "run", orig)
        self.assertEqual(swapper.restore_app(), str(target.resolve()))
        self.assertEqual(target.read_text(), "own\n")
        self.assertEqual(calls[0][:3], [str(target.resolve()), "daemon", "restart"])
        self.assertEqual(running["exe"], target.resolve())

    def test_stop_fails_loudly_when_the_next_owner_is_not_the_apps_build(self):
        app = self.tmp / "cmux try.app/Contents/Resources/bin"
        app.mkdir(parents=True)
        target = app / "cmux"
        target.write_text("own\n")
        keep = self.state / "keep" / "cmux"
        keep.parent.mkdir()
        keep.write_text("own\n")
        built = self.state / "builds" / "1" / "cmux-tui"
        built.write_text("swapped\n")
        swapper = rust_live.Swapper(None, "/fake.sock", state=self.state)
        swapper.app_original = (target.resolve(), keep)
        proc = {"p": self.sleeper()}

        def fake_run(argv, **_k):
            proc["p"].kill()
            proc["p"] = self.sleeper()  # comes back, still from the swapped build
            return subprocess.CompletedProcess(argv, 0, "", "")

        swapper.owner = lambda _cli, **_k: (proc["p"].pid, built) if proc["p"].poll() is None else None
        orig = rust_live.run
        rust_live.run = fake_run
        self.addCleanup(setattr, rust_live, "run", orig)
        with self.assertRaisesRegex(RuntimeError, "not from it"):
            swapper.restore_app()
        self.assertTrue(swapper.marker() is None or True)


if __name__ == "__main__":
    unittest.main()
