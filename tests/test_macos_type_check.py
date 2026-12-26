#!/usr/bin/env python3
"""scripts/macos_type_check.py: which crates a change reaches, what a red names, and that nothing goes unsaid."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import pathlib
import subprocess
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("macos_type_check", ROOT / "scripts/macos_type_check.py")
mtc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mtc)

FOLDERS = {"base": "cmux-tui/crates/base", "app": "cmux-tui/crates/app", "app-part": "cmux-tui/crates/app/part",
           "alone": "cmux-tui/crates/alone"}
NEEDS = {"app": {"base", "zstd"}, "app-part": {"base"}, "alone": {"serde"}, "base": {"serde"}, "zstd": {"zstd-sys"}}
MACOS = {"app", "app-part", "alone"}


def reached(*paths: str, packages: tuple[str, ...] = ()) -> list[str]:
    return mtc.reached(MACOS, FOLDERS, NEEDS, list(paths), set(packages))


class ReachedTest(unittest.TestCase):
    def test_a_crate_and_what_is_built_from_it(self) -> None:
        self.assertEqual(reached("cmux-tui/crates/alone/src/lib.rs"), ["alone"])
        self.assertEqual(reached("cmux-tui/crates/base/src/lib.rs"), ["app", "app-part"])
        self.assertEqual(reached("cmux-tui/crates/app/part/src/lib.rs"), ["app-part"])
        self.assertEqual(reached("docs/x.md", "cmux-tui/crates/apps/x.rs"), [])

    def test_a_locked_package_reaches_what_uses_it(self) -> None:
        self.assertEqual(reached("cmux-tui/Cargo.lock", packages=("zstd-sys",)), ["app"])
        self.assertEqual(reached("cmux-tui/Cargo.lock", packages=("serde",)), ["alone", "app", "app-part"])

    def test_the_toolchain_and_the_workspace_reach_every_crate(self) -> None:
        for path in mtc.EVERY_CRATE:
            self.assertEqual(reached(path), sorted(MACOS), path)

    def test_lock_changes_names_the_packages_that_differ(self) -> None:
        entry = '[[package]]\nname = "{}"\nversion = "{}"\n'.format
        before = entry("a", "1.0.0") + entry("b", "1.0.0") + entry("b", "2.0.0")
        after = entry("a", "1.0.0") + entry("b", "1.0.0") + entry("c", "1.0.0")
        self.assertEqual(mtc.lock_changes(before, after), {"b", "c"})
        self.assertEqual(mtc.lock_changes(before, before), set())


class CheckTest(unittest.TestCase):
    def run_check(self, output: str, code: int, crates: list[str] | None = None, skipped: dict[str, str] | None = None,
                  ) -> tuple[int, str]:
        done = subprocess.CompletedProcess([], code, stdout=output)
        printed = io.StringIO()
        with mock.patch.object(mtc, "workspace", return_value=(MACOS, FOLDERS, NEEDS)), \
                mock.patch.object(mtc, "environment", return_value={}), \
                mock.patch.object(mtc, "NOT_REACHED", skipped or {}), \
                mock.patch.object(mtc.subprocess, "run", return_value=done), contextlib.redirect_stdout(printed):
            return mtc.check(crates or []), printed.getvalue()

    def test_a_compile_error_is_red_and_named(self) -> None:
        line = "crates/alone/src/port.rs:96:47: error[E0689]: can't call method `saturating_add` on ambiguous type"
        status, printed = self.run_check(f"{line}\nerror: could not compile `alone` (lib)\n", 101)
        self.assertEqual(status, 1)
        self.assertIn("red: crates/alone/src/port.rs: error[E0689]: can't call method", printed)

    def test_a_crate_that_cannot_be_reached_is_red_until_it_is_listed(self) -> None:
        broken = "error: failed to run custom build command for `zstd-sys v2.0.0`\n"
        status, printed = self.run_check(broken, 101)
        self.assertEqual(status, 1)
        self.assertIn("red: app: not checked, the build script of zstd-sys fails here", printed)
        self.assertNotIn("red: alone", printed)
        status, printed = self.run_check("", 0, skipped={"app": "needs zstd for real"})
        self.assertEqual(status, 0)
        self.assertIn("NOT checked for macOS: app (needs zstd for real)", printed)
        self.assertIn("2 of the 3 crates", printed)

    def test_a_listed_crate_without_macos_code_is_red(self) -> None:
        status, printed = self.run_check("", 0, skipped={"base": "old reason"})
        self.assertEqual(status, 1)
        self.assertIn("red: NOT_REACHED: base has no macOS code any more", printed)

    def test_a_failure_without_a_named_error_is_still_red(self) -> None:
        status, printed = self.run_check("error: the lock file needs to be updated but --locked was passed\n", 101)
        self.assertEqual(status, 1)
        self.assertIn("lock file needs to be updated", printed)

    def test_what_is_left_out_is_named(self) -> None:
        self.assertEqual(mtc.built_from("base", MACOS, NEEDS), {"app", "app-part"})
        done = subprocess.CompletedProcess([], 0, stdout="")
        printed = io.StringIO()
        with mock.patch.object(mtc, "workspace", return_value=(MACOS, FOLDERS, NEEDS)), \
                mock.patch.object(mtc, "environment", return_value={}), \
                mock.patch.object(mtc.subprocess, "run", return_value=done), contextlib.redirect_stdout(printed):
            self.assertEqual(mtc.check([], without="base"), 0)
        self.assertIn("1 of the 3 crates with macOS code: alone", printed.getvalue())
        self.assertIn("NOT checked here for macOS: app app-part (--without base)", printed.getvalue())

    def test_a_crate_the_base_lacks_is_left_out(self) -> None:
        status, printed = self.run_check("", 0, crates=["alone", "new-here"])
        self.assertEqual(status, 0)
        self.assertIn("1 of the 3 crates with macOS code: alone", printed)


class EnvironmentTest(unittest.TestCase):
    def test_no_stand_in_file_can_reach_a_real_build(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            env = mtc.environment(pathlib.Path(folder))
            self.assertEqual(env["CARGO_TARGET_DIR"], folder)
            self.assertEqual((env["CMUX_GHOSTTY_VT_CACHE"], env["CMUX_GHOSTTY_VT_SHARED"]), ("off", ""))
            for name in ("CC_aarch64_apple_darwin", "AR_aarch64_apple_darwin", "ZIG", "LIBTAILSCALE_A", "SDKROOT"):
                self.assertTrue(env[name].startswith(folder), name)


if __name__ == "__main__":
    unittest.main()
