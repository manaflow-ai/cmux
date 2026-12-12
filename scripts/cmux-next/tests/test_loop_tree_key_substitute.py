#!/usr/bin/env python3
"""A slot build whose own cmux-tui tree is unpublished bundles a published tree with the same binaries, else cargo.

    python3 -m unittest scripts/cmux-next/tests/test_loop_tree_key_substitute.py

lane/wallpaper-finder-picker at 09cffa0094e7 (2026-12-10) changed Swift, webviews and three Settings strings, no
Rust. The Settings strings are a cmux-tui tree-key input (its tests read them), so the tree key 5e448ed0 was
unpublished; resolve-acpmux.sh still answered from the acpmux cache, the slot took daemons=artifact, and the app
build's cmux-tui fetch failed at once under CMUX_TUI_TREE_WAIT_SECONDS=0. The slot now asks pin-cmux-tui.sh
same-daemon-key: a substitute key goes to the build as CMUX_TUI_TREE_KEY, no match builds the daemons with cargo.
"""
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

KEY = "57af9b43e54c9df2ea93a452a52de92b704bf017"


class TreeKeySubstitute(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.env = mock.patch.dict(os.environ, {"HOME": str(self.home)})
        self.env.start()
        self.p = loop.slot_paths("a")
        (self.p["checkout"] / "scripts/cmux-next").mkdir(parents=True)
        (self.p["checkout"] / "scripts/cmux-next/pin-cmux-tui.sh").write_text("#!/bin/sh\n  same-daemon-key)\n")
        (self.p["checkout"] / "scripts/cmux-next/resolve-acpmux.sh").write_text("#!/bin/sh\n")
        (self.p["checkout"] / "scripts/cmux-next/cmux-tui-tree-inputs.txt").write_text(
            "# comment\ntree cmux-tui\ntree webviews\nblob .cargo/config.toml\n"
            "tree Packages/macOS/CmuxNext/Sources/CmuxNextSettingsWindow/Localizable.xcstrings.d\n")
        self.calls = []
        self.cargo = []
        self.fetchable = True
        self.fetched = self.home / "acpmux"
        self.fetched.write_text("#!/bin/sh\n")
        self.fetched.chmod(0o755)

    def tearDown(self):
        self.env.stop()
        self.tmp.cleanup()

    def resolve(self, same_rc, same_out="", acpmux_rc=0, state=None, git_out="f" * 40):
        def fake_run(argv, check=True, env=None, **_):
            self.calls.append((list(map(str, argv)), dict(env or {})))
            if str(argv[-1]) == "same-daemon-key":
                self.assertNotIn("CMUX_TUI_TREE_KEY", env)
                self.ran_pin = Path(argv[1])
                self.assertTrue(self.ran_pin.is_file())
                return subprocess.CompletedProcess(argv, same_rc, same_out, "same-daemon-key: why\n")
            if str(argv[-1]) in ("fetch-acpmux", "acpmux-path"):
                self.assertEqual(env["CMUX_TUI_TREE_KEY"], KEY)
                if argv[-1] == "fetch-acpmux":
                    return subprocess.CompletedProcess(argv, 0 if self.fetchable else 1, "", "")
                return subprocess.CompletedProcess(argv, 0, str(self.fetched) + "\n", "")
            if str(argv[0]).endswith("resolve-acpmux.sh"):
                return subprocess.CompletedProcess(argv, acpmux_rc, "/cache/acpmux\n" if acpmux_rc == 0 else "", "")
            raise AssertionError(f"unexpected run {argv}")

        state = state if state is not None else {"slot": "a"}
        with mock.patch.object(loop, "run", side_effect=fake_run), \
                mock.patch.object(loop, "git", return_value=git_out), \
                mock.patch.object(loop, "build_env", side_effect=lambda p, s: {"PATH": "/bin"}), \
                mock.patch.object(loop, "cargo_build", side_effect=lambda p, s: self.cargo.append(1)):
            return loop.resolve_daemons(self.p, state), state

    def acpmux_env(self):
        return [env for argv, env in self.calls if argv[0].endswith("resolve-acpmux.sh")]

    def test_unpublished_test_input_takes_the_same_daemon_key(self):
        daemons, state = self.resolve(0, KEY + "\n")
        self.assertEqual(daemons, "artifact")
        self.assertEqual(state["tui_key"], KEY)
        self.assertEqual(self.acpmux_env()[0]["CMUX_TUI_TREE_KEY"], KEY)
        self.assertEqual(self.cargo, [])

    def test_cold_acpmux_cache_takes_the_substitute_trees_acpmux(self):
        daemons, state = self.resolve(0, KEY + "\n", acpmux_rc=1)
        self.assertEqual(daemons, "artifact")
        self.assertEqual(state["acpmux_bin"], str(self.fetched))
        self.assertEqual(self.cargo, [])

    def test_substitute_without_its_acpmux_builds_cargo(self):
        self.fetchable = False
        daemons, state = self.resolve(0, KEY + "\n", acpmux_rc=1)
        self.assertEqual(daemons, "local")
        self.assertNotIn("tui_key", state)
        self.assertNotIn("acpmux_bin", state)
        self.assertEqual(self.cargo, [1])

    def test_a_lane_cut_before_the_command_borrows_the_bases_script(self):
        pin = self.p["checkout"] / "scripts/cmux-next/pin-cmux-tui.sh"
        pin.write_text("#!/bin/sh\n")
        daemons, state = self.resolve(0, KEY + "\n", git_out="#!/bin/sh\n  same-daemon-key)\n")
        self.assertEqual(state["tui_key"], KEY)
        self.assertEqual(self.ran_pin.parent, pin.parent)
        self.assertNotEqual(self.ran_pin, pin)
        self.assertFalse(self.ran_pin.exists(), "the borrowed script is removed after")

    def test_no_matching_tree_builds_cargo_without_asking_for_the_artifact(self):
        daemons, state = self.resolve(1)
        self.assertEqual(daemons, "local")
        self.assertNotIn("tui_key", state)
        self.assertEqual(self.acpmux_env(), [])
        self.assertEqual(self.cargo, [1])

    def test_own_published_tree_keeps_the_old_path(self):
        daemons, state = self.resolve(3)
        self.assertEqual(daemons, "artifact")
        self.assertNotIn("tui_key", state)
        self.assertNotIn("CMUX_TUI_TREE_KEY", self.acpmux_env()[0])

    def test_unknown_answer_asks_for_the_own_tree_as_before(self):
        daemons, state = self.resolve(4, acpmux_rc=1)
        self.assertEqual(daemons, "local")
        self.assertEqual(len(self.acpmux_env()), 1)
        self.assertEqual(self.cargo, [1])

    def test_stale_substitute_is_dropped_when_the_own_tree_publishes(self):
        daemons, state = self.resolve(3, state={"slot": "a", "tui_key": KEY})
        self.assertNotIn("tui_key", state)

    def test_build_env_passes_the_substitute_key_only_for_artifact(self):
        with mock.patch.object(loop, "ensure_shim"), mock.patch.object(loop, "slot_rustup_home", return_value=None), \
                mock.patch.object(loop, "jobs", return_value=4):
            env = loop.build_env(self.p, {"slot": "a", "daemons": "artifact", "tui_key": KEY, "acpmux_bin": "/x/acpmux"})
            self.assertEqual(env["CMUX_TUI_TREE_KEY"], KEY)
            self.assertEqual(env["CMUX_NEXT_ACPMUX_BIN"], "/x/acpmux")
            env = loop.build_env(self.p, {"slot": "a", "daemons": "local", "tui_key": KEY})
            self.assertNotIn("CMUX_TUI_TREE_KEY", {k: v for k, v in env.items() if v == KEY})

    def test_a_settings_string_edit_re_resolves_an_artifact_slot(self):
        self.assertTrue(loop.tree_inputs_touched(self.p, [
            "Packages/macOS/CmuxNext/Sources/CmuxNextSettingsWindow/Localizable.xcstrings.d/a.xcstrings"]))
        self.assertTrue(loop.tree_inputs_touched(self.p, ["cmux-tui/crates/x/src/lib.rs"]))
        self.assertTrue(loop.tree_inputs_touched(self.p, [".cargo/config.toml"]))
        self.assertFalse(loop.tree_inputs_touched(self.p, ["Packages/macOS/CmuxNext/Sources/CmuxNextPages/A.swift"]))


if __name__ == "__main__":
    unittest.main()
