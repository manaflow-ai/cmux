#!/usr/bin/env python3
"""rust-workspaces.py run with `test_jobs`: build the test binaries once, then run several at once.

cmux-next-ios/rust's ~90 test binaries ran one after another for ~17 of a ~26 min job, most of it a few binaries
waiting on timers (job 141220796362). Leo, 2026-11-23: "de facto, im asking for 99% fewer minutes of ci time, period."
"""
from __future__ import annotations

import importlib.util
import io
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("rust_workspaces", ROOT / ".github/scripts/rust-workspaces.py")
rw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rw)


def binary(directory: Path, name: str, body: str) -> dict:
    path = directory / name
    path.write_text(f"#!{sys.executable}\n{body}\n")
    path.chmod(0o755)
    return {"path": str(path), "cwd": str(directory), "package": name}


class ParallelTests(unittest.TestCase):
    def test_binaries_run_at_once_and_a_red_one_is_named(self) -> None:
        with tempfile.TemporaryDirectory() as d, mock.patch("sys.stdout", io.StringIO()) as out:
            directory = Path(d)
            binaries = [binary(directory, f"slow{i}", "import time; time.sleep(1); print('test result: ok.')")
                        for i in range(4)]
            binaries.append(binary(directory, "red", "import os, sys; print(os.environ['CARGO_MANIFEST_DIR']); "
                                   "sys.exit(101)"))
            start = time.monotonic()
            failed = rw.run_binaries(binaries, {"PATH": "/usr/bin:/bin"}, 5)
            took = time.monotonic() - start
        self.assertEqual(failed, ["red"])
        self.assertLess(took, 3.5, "four 1 s binaries at once took as long as one after another")
        self.assertIn(d, out.getvalue())
        self.assertIn("::error title=rust-workspaces test::red failed (exit 101)", out.getvalue())

    def test_a_hung_binary_ends_red_after_the_stall(self) -> None:
        with tempfile.TemporaryDirectory() as d, mock.patch("sys.stdout", io.StringIO()) as out:
            hung = binary(Path(d), "hung", "import time; time.sleep(30)")
            failed = rw.run_binaries([hung], {"PATH": "/usr/bin:/bin", "RUST_WORKSPACES_TEST_STALL_S": "1"}, 2)
        self.assertEqual(failed, ["hung"])
        self.assertIn("test hang", out.getvalue())

    def test_the_kill_switch_and_entries_without_test_jobs_keep_plain_cargo_test(self) -> None:
        self.assertEqual(rw.parallel_test_jobs({"test_jobs": 4}, {}), 4)
        self.assertEqual(rw.parallel_test_jobs({"test_jobs": 4}, {"RUST_WORKSPACES_PARALLEL_TESTS": "0"}), 0)
        self.assertEqual(rw.parallel_test_jobs({}, {}), 0)
        self.assertEqual(rw.parallel_test_jobs({"test_jobs": "x"}, {}), 0)

    def test_cmux_next_ios_rust_runs_four_at_once(self) -> None:
        entry = next(e for e in rw.load_list(ROOT) if e["root"] == "cmux-next-ios/rust")
        self.assertEqual(entry.get("test_jobs"), 4)

    def test_nextest_keeps_its_own_parallel_run(self) -> None:
        nextest = rw.test_commands(["--locked"], [], nextest=True, doctests=True)
        self.assertFalse(rw.binaries_at_once(*nextest[0], 4))
        self.assertFalse(rw.binaries_at_once(*nextest[1], 4))
        plain = rw.test_commands(["--locked"], [], nextest=False, doctests=True)
        self.assertTrue(rw.binaries_at_once(*plain[0], 4))
        self.assertFalse(rw.binaries_at_once(*plain[0], 1))

    def test_test_binaries_reads_cargos_executables(self) -> None:
        lines = ('{"reason":"compiler-artifact","executable":"/t/deps/a-1","profile":{"test":true},'
                 '"manifest_path":"/w/a/Cargo.toml","package_id":"a"}\n'
                 '{"reason":"compiler-artifact","executable":"/t/debug/bin","profile":{"test":false},'
                 '"manifest_path":"/w/b/Cargo.toml","package_id":"b"}\n'
                 '   Compiling a v0.1.0\n')
        script = f"import sys; sys.stdout.write({lines!r})"
        with mock.patch("sys.stderr", io.StringIO()):
            rc, _, found = rw.test_binaries([sys.executable, "-c", script, "--"], Path("."), {"PATH": "/usr/bin:/bin"})
        self.assertEqual(rc, 0)
        self.assertEqual(found, [{"path": "/t/deps/a-1", "cwd": "/w/a", "package": "a"}])


if __name__ == "__main__":
    unittest.main()
