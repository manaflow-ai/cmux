#!/usr/bin/env python3
"""A slot on a Mac whose rust toolchain is read-only gets its own rustup home with the wasm target.

    python3 -m unittest scripts/cmux-next/tests/test_loop_rustup_home.py

A slot Mac (2026-12-10): ~/.rustup/toolchains/1.95.0-aarch64-apple-darwin links into the fleet's read-only toolchain
volume, which has no wasm32-unknown-unknown. webviews/scripts/gen-github-refs-wasm.mjs's adding of that target failed
with "Read-only file system", so every keep-warm and lease build at the tip failed there.
"""
import importlib.util
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

NAME = "1.95.0-aarch64-apple-darwin"


class SlotRustupHome(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.env = mock.patch.dict(os.environ, {"HOME": str(self.home)})
        self.env.start()
        os.environ.pop("RUSTUP_HOME", None)
        self.p = loop.slot_paths("a")
        (self.p["checkout"] / "cmux-tui").mkdir(parents=True)
        (self.p["checkout"] / "cmux-tui/rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.95.0"\n')
        self.p["cache"].mkdir(parents=True)
        self.rustlib = self.home / "volume" / NAME / "lib" / "rustlib"
        self.rustlib.mkdir(parents=True)
        (self.home / ".rustup/toolchains").mkdir(parents=True)
        (self.home / ".rustup/toolchains" / NAME).symlink_to(self.home / "volume" / NAME)

    def tearDown(self):
        os.chmod(self.rustlib, stat.S_IRWXU)
        self.env.stop()
        self.tmp.cleanup()

    def test_writable_toolchain_is_left_alone(self):
        with mock.patch.object(loop.subprocess, "run") as run:
            self.assertIsNone(loop.slot_rustup_home(self.p))
        run.assert_not_called()

    def test_toolchain_with_the_target_is_left_alone(self):
        (self.rustlib / loop.WASM_TARGET / "lib").mkdir(parents=True)
        os.chmod(self.rustlib, stat.S_IRUSR | stat.S_IXUSR)
        with mock.patch.object(loop.subprocess, "run") as run:
            self.assertIsNone(loop.slot_rustup_home(self.p))
        run.assert_not_called()

    def test_read_only_toolchain_gets_a_slot_home_once(self):
        os.chmod(self.rustlib, stat.S_IRUSR | stat.S_IXUSR)
        if os.access(self.rustlib, os.W_OK):
            self.skipTest("running as root: no read-only directory")
        want = self.p["cache"].parent / "rustup"

        def fake(argv, env=None, **_):
            if argv[1:3] == ["toolchain", "install"]:
                self.assertEqual(env["RUSTUP_HOME"], str(want))
                self.assertIn(loop.WASM_TARGET, argv)
                (want / "toolchains" / NAME / "lib/rustlib" / loop.WASM_TARGET / "lib").mkdir(parents=True)
            return subprocess.CompletedProcess(argv, 0, "", "")

        with mock.patch.object(loop.subprocess, "run", side_effect=fake) as run:
            self.assertEqual(loop.slot_rustup_home(self.p), str(want))
            installs = [c for c in run.call_args_list if c.args[0][1:3] == ["toolchain", "install"]]
            self.assertEqual(len(installs), 1)
            run.reset_mock()
            self.assertEqual(loop.slot_rustup_home(self.p), str(want))
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
