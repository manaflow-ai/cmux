#!/usr/bin/env python3
"""scripts/ci/check_pq_libraries.py: pinned PQ libraries stay above their floors in every lockfile,
version comparisons pad short tuples, and --online fails closed if every registry lookup fails."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/ci/check_pq_libraries.py"
spec = importlib.util.spec_from_file_location("check_pq_libraries", SCRIPT)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class PqLibrariesTest(unittest.TestCase):
    def test_version_tuple_pads_short_versions(self) -> None:
        self.assertEqual(check.version_tuple("1.18"), (1, 18, 0))
        self.assertEqual(check.version_tuple("1.18.0"), (1, 18, 0))
        self.assertFalse(check.version_tuple("1.18") < check.version_tuple("1.18.0"))
        self.assertEqual(check.version_tuple("4"), (4, 0, 0))

    def test_each_cargo_lock_is_checked_independently(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "cmux-tui/crates/cmux-app-ffi").mkdir(parents=True)
            (root / "Packages/macOS/CmuxNext").mkdir(parents=True)
            (root / "cmux-tui/Cargo.toml").write_text("")
            # cmux-tui pins aws-lc-rs and rustls above floor, but cmux-app-ffi dropped aws-lc-rs.
            (root / "cmux-tui/Cargo.lock").write_text(
                '[[package]]\nname = "aws-lc-rs"\nversion = "1.18.0"\n'
                '[[package]]\nname = "rustls"\nversion = "0.23.27"\n'
            )
            (root / "cmux-tui/crates/cmux-app-ffi/Cargo.lock").write_text(
                '[[package]]\nname = "serde"\nversion = "1.0.0"\n'
            )
            buf = io.StringIO()
            with mock.patch.object(check, "ROOT", root), contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
                rc = check.main([])
            self.assertEqual(rc, 1, "dropping aws-lc-rs from cmux-app-ffi/Cargo.lock must fail")
            self.assertIn("cmux-app-ffi", buf.getvalue())

    def test_online_fails_closed_when_registries_do_not_answer(self) -> None:
        buf = io.StringIO()
        with mock.patch.object(check, "latest", return_value=None), contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
            rc = check.main(["--online"])
        self.assertEqual(rc, 1, "--online must fail closed if no registry answered")
        self.assertIn("did not answer", buf.getvalue())

    def test_the_tree_passes_offline(self) -> None:
        result = subprocess.run([sys.executable, str(SCRIPT)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
