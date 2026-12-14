#!/usr/bin/env python3
"""Exercise acpmux-incremental-rebuild.sh against real Git and stub compilers."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "acpmux-incremental-rebuild.sh"
ORIGINAL = "cmux-tui/crates/acpmux/src/config.rs"
MOVED = "cmux-tui/crates/acpmux-base/src/config.rs"
OTHER = "cmux-tui/crates/acpmux-hub/src/config.rs"


class BenchmarkPreflight(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "checkout"
        self.root.mkdir()
        home = Path(self.temp.name) / "home"
        stub = home / ".cargo/bin"
        stub.mkdir(parents=True)
        self.log = Path(self.temp.name) / "cargo.log"
        self.env = {
            **os.environ,
            "HOME": str(home),
            "PATH": str(stub) + os.pathsep + os.environ["PATH"],
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "BENCH_CARGO_LOG": str(self.log),
        }
        for name, body in (
            ("cargo", '#!/bin/sh\nprintf "%s\\n" "$*" >> "$BENCH_CARGO_LOG"\nprintf "   Compiling fixture v0.1.0\\n"\n'),
            ("rustc", "#!/bin/sh\nprintf 'rustc fixture\\n'\n"),
        ):
            exe = stub / name
            exe.write_text(body)
            exe.chmod(0o755)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.com")
        self.git("config", "commit.gpgsign", "false")
        for crate in ("acpmux", "acpmux-base", "acpmux-hub"):
            self.put(f"cmux-tui/crates/{crate}/Cargo.toml", f'[package]\nname = "{crate}"\n')
        self.put("cmux-tui/Cargo.toml", "[workspace]\n")
        for file in ("hub/mod.rs", "server/mod.rs", "daemon.rs", "cli/mod.rs"):
            self.put(f"cmux-tui/crates/acpmux/src/{file}")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, env=self.env, text=True)

    def put(self, name, content="const _: u8 = 0;\n"):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        return path

    def commit(self):
        self.git("add", ".")
        self.git("commit", "-qm", "fixture")

    def run_benchmark(self, *args):
        before = self.git("status", "--porcelain")
        result = subprocess.run(
            ["bash", str(SCRIPT), "rounds=1", *args],
            cwd=self.root, env=self.env, text=True, capture_output=True, timeout=30,
        )
        self.assertEqual(self.git("status", "--porcelain"), before)
        return result

    def assert_selected(self, path, crate, *args):
        result = self.run_benchmark(*args)
        self.assertEqual(result.returncode, 0, result.stderr)
        row = next(line for line in result.stdout.splitlines() if line.startswith("ACPMUX-REBUILD "))
        report = json.loads(row.split(" ", 1)[1])
        self.assertEqual(report["areas"]["base"]["file"], path)
        self.assertEqual(report["areas"]["base"]["test_pkg"], crate)
        self.assertTrue(self.log.exists())

    def assert_refused(self, message, *args):
        result = self.run_benchmark(*args)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn(message, result.stderr)
        self.assertFalse(self.log.exists(), "benchmark invoked Cargo before rejecting inputs")

    def test_original_wins_even_if_other_crate_contains_same_name(self):
        self.put(ORIGINAL)
        self.put(OTHER)
        self.commit()
        self.assert_selected(ORIGINAL, "acpmux")

    def test_resolves_unique_move_and_measures_owning_crate(self):
        self.put(MOVED)
        self.commit()
        self.assert_selected(MOVED, "acpmux-base")

    def test_ambiguous_move_requires_explicit_path(self):
        self.put(MOVED)
        self.put(OTHER)
        self.commit()
        self.assert_refused("ambiguous moved file")
        self.assert_selected(MOVED, "acpmux-base", f"base={MOVED}")

    def test_only_measures_named_area(self):
        self.put(MOVED)
        # Remove the default probe files to prove the other areas are not validated or built.
        for file in ("hub/mod.rs", "server/mod.rs", "daemon.rs", "cli/mod.rs"):
            (self.root / "cmux-tui/crates/acpmux/src" / file).unlink()
        self.commit()
        result = self.run_benchmark(f"base={MOVED}", "only=1")
        self.assertEqual(result.returncode, 0, result.stderr)
        row = next(line for line in result.stdout.splitlines() if line.startswith("ACPMUX-REBUILD "))
        report = json.loads(row.split(" ", 1)[1])
        self.assertEqual(list(report["areas"]), ["base"])
        self.assertEqual(report["areas"]["base"]["test_pkg"], "acpmux-base")

    def test_only_requires_named_area(self):
        self.commit()
        self.assert_refused("only=1 requires at least one named area", "only=1")

    def test_only_rejects_invalid_value(self):
        self.commit()
        self.assert_refused("only must be 0 or 1", "only=invalid")

    def test_missing_file_refuses(self):
        self.commit()
        self.assert_refused("no file")

    def test_staged_changes_refuse(self):
        self.put(ORIGINAL)
        self.commit()
        self.put(ORIGINAL, "const _: u8 = 1;\n")
        self.git("add", ORIGINAL)
        self.assert_refused("has local changes")

    def test_unstaged_changes_refuse(self):
        self.put(ORIGINAL)
        self.commit()
        self.put(ORIGINAL, "const _: u8 = 1;\n")
        self.assert_refused("has local changes")

    def test_untracked_file_refuses(self):
        self.commit()
        self.put(ORIGINAL)
        self.assert_refused("is not tracked")


if __name__ == "__main__":
    unittest.main()
