#!/usr/bin/env python3
"""acpmux_layers.py check: red only on references a change adds over its base, with no stored count.

Each case builds a toy acpmux crate in a throwaway git repo (base commit, then the change in the
working tree) and runs the real script from inside it, as CI does with `--base-rev HEAD^1`.
"""
from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-tui/crates/acpmux/scripts/acpmux_layers.py"
CUT = ROOT / "scripts/acpmux_cut.py"
CRATE = "cmux-tui/crates/acpmux"
LAYERS = 'hub = ["hub_mod"]\ncli = ["cli_mod"]\n'


class CheckAgainstBase(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="acpmux-layers-test-"))
        self.addCleanup(shutil.rmtree, self.root)
        (self.root / CRATE / "scripts").mkdir(parents=True)
        shutil.copy(SCRIPT, self.root / CRATE / "scripts" / SCRIPT.name)
        (self.root / "scripts").mkdir()
        shutil.copy(CUT, self.root / "scripts" / CUT.name)
        self.write("src/lib.rs", "mod base_mod;\nmod hub_mod;\nmod cli_mod;\n")
        self.write("src/hub_mod.rs", "pub struct Hub;\n")
        self.write("src/cli_mod.rs", "pub struct Cli;\n")
        self.write("src/base_mod.rs", "use crate::hub_mod::Hub;\n")
        self.write("layers.toml", LAYERS)
        self.git("init", "-q")
        self.git("add", "-A")
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")

    def write(self, rel: str, text: str) -> None:
        path = self.root / CRATE / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def git(self, *args: str) -> None:
        subprocess.run(["git", "-C", str(self.root), *args], check=True)

    def check(self) -> subprocess.CompletedProcess[str]:
        script = self.root / CRATE / "scripts" / SCRIPT.name
        return subprocess.run(
            [sys.executable, "-I", str(script), "check", "--base-rev", "HEAD"],
            capture_output=True,
            text=True,
        )

    def test_unchanged_tree_passes(self) -> None:
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 upward references (HEAD has 1)", result.stdout)

    def test_added_upward_reference_fails_and_is_named(self) -> None:
        self.write("src/base_mod.rs", "use crate::hub_mod::Hub;\nuse crate::cli_mod::Cli;\n")
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("2 references point up, 1 more than HEAD has (1)", result.stderr)
        self.assertIn("base->cli\tsrc/base_mod.rs\tcli_mod::Cli", result.stderr)
        self.assertNotIn("hub_mod::Hub", result.stderr)

    def test_removed_reference_passes_without_editing_layers_toml(self) -> None:
        self.write("src/base_mod.rs", "\n")
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("0 upward references (HEAD has 1)", result.stdout)
        self.assertEqual((self.root / CRATE / "layers.toml").read_text(), LAYERS)

    def test_base_with_the_old_stored_count_still_reads(self) -> None:
        self.write("layers.toml", LAYERS + "\n[ratchet]\nupward_refs = 0\n")
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam", "old format")
        self.write("layers.toml", LAYERS)
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_moving_a_module_up_counts_from_the_base_layers(self) -> None:
        # The base's layers.toml judges the base: making base_mod a cli module turns its reference to hub
        # downward, so the change has fewer, not a new set.
        self.write("layers.toml", 'hub = ["hub_mod"]\ncli = ["cli_mod", "base_mod"]\n')
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("0 upward references (HEAD has 1)", result.stdout)


    def cut(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, "-I", "-B", str(self.root / "scripts" / CUT.name),
             "base", "acpmux-base", *args],
            capture_output=True,
            text=True,
        )

    def test_cut_dry_run_accepts_disjoint_modules(self) -> None:
        result = self.cut("--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 modules, 1 files", result.stdout)
        self.assertFalse((self.root / "cmux-tui/crates/acpmux-base").exists())

    def assert_cut_rejected(self, reason: str) -> None:
        # The failure must happen before any source or manifest mutation.
        before = subprocess.check_output(["git", "-C", str(self.root), "status", "--porcelain=v1"])
        for args in (("--dry-run",), ()):
            result = self.cut(*args)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(reason, result.stderr)
            self.assertEqual(subprocess.check_output(
                ["git", "-C", str(self.root), "status", "--porcelain=v1"]), before)
            self.assertTrue((self.root / CRATE / "src/base_mod.rs").exists())

    def test_cut_rejects_one_source_with_two_destinations(self) -> None:
        self.write("src/lib.rs", 'mod base_mod;\n#[path = "base_mod.rs"]\nmod other;\nmod hub_mod;\n')
        self.assert_cut_rejected("conflicting destinations")

    def test_cut_rejects_two_sources_with_one_destination(self) -> None:
        self.write("src/lib.rs", '#[cfg(unix)]\nmod base_mod;\n'
                   '#[cfg(windows)]\n#[path = "alternate.rs"]\nmod base_mod;\n')
        self.write("src/alternate.rs", "pub struct Alternate;\n")
        self.assert_cut_rejected("conflicting sources")

    def test_cut_rejects_a_source_shared_with_a_retained_layer(self) -> None:
        self.write("src/lib.rs", 'mod base_mod;\n#[path = "base_mod.rs"]\nmod hub_mod;\n')
        self.assert_cut_rejected("also owned by retained module hub_mod")

    def test_a_module_file_kept_in_another_modules_folder_is_its_own(self) -> None:
        # `place` was promoted out of cli but its file stays in `cli/` (lib.rs names it), and a
        # hub module keeps a file in base's folder: each file belongs to the module naming it.
        self.write("src/lib.rs", 'mod base_mod;\n#[path = "cli_mod/place.rs"]\nmod place;\n'
                   'mod cli_mod;\nmod hub_mod;\n')
        self.write("src/cli_mod/mod.rs", "pub struct Cli;\n")
        self.write("src/cli_mod/place.rs", '#[path = "place_tests.rs"]\nmod tests;\n')
        self.write("src/cli_mod/place_tests.rs", "\n")
        self.write("src/hub_mod.rs", '#[path = "base_mod/served.rs"]\nmod served;\n')
        self.write("src/base_mod/served.rs", "\n")
        result = self.cut("--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("2 modules, 3 files", result.stdout)

    def test_cut_rejects_an_existing_destination(self) -> None:
        target = self.root / "cmux-tui/crates/acpmux-base"
        target.mkdir()
        (target / "Cargo.toml").write_text("existing manifest\n")
        self.assert_cut_rejected("destination crate already exists")
        self.assertEqual((target / "Cargo.toml").read_text(), "existing manifest\n")


if __name__ == "__main__":
    unittest.main()
