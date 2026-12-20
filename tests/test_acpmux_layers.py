#!/usr/bin/env python3
"""acpmux_layers.py check: red only on references a change adds over its base, with no stored count.

Each case builds a toy acpmux crate in a throwaway git repo (base commit, then the change in the
working tree) and runs the real script from inside it, as CI does with `--base-rev HEAD^1`.
"""
from __future__ import annotations

import concurrent.futures
import os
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


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


class CheckAgainstBase(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._base_tmp = Path(tempfile.mkdtemp(prefix="acpmux-layers-base-"))
        tmpl = cls._base_tmp / "tmpl"
        (tmpl / CRATE / "scripts").mkdir(parents=True)
        shutil.copy(SCRIPT, tmpl / CRATE / "scripts" / SCRIPT.name)
        (tmpl / "scripts").mkdir()
        shutil.copy(CUT, tmpl / "scripts" / CUT.name)
        cls._write_in(tmpl, "src/lib.rs", "mod base_mod;\nmod hub_mod;\nmod cli_mod;\n")
        cls._write_in(tmpl, "src/hub_mod.rs", "pub struct Hub;\n")
        cls._write_in(tmpl, "src/cli_mod.rs", "pub struct Cli;\n")
        cls._write_in(tmpl, "src/base_mod.rs", "use crate::hub_mod::Hub;\n")
        cls._write_in(tmpl, "layers.toml", LAYERS)
        cls._git_in(tmpl, "init", "-q")
        cls._git_in(tmpl, "add", "-A")
        cls._git_in(tmpl, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")
        shutil.rmtree(tmpl / ".git" / "hooks", ignore_errors=True)

        scenarios = (
            "unchanged",
            "added_upward",
            "removed_ref",
            "old_stored_count",
            "moving_module_up",
            "cut_dry_run_disjoint",
            "cut_two_destinations",
            "cut_two_sources",
            "cut_shared_retained",
            "module_in_other_folder",
            "cut_existing_dest",
        )
        # Pre-clone all per-scenario working trees on the main thread before ThreadPoolExecutor (ETXTBSY-safe).
        cls._case_roots: dict[str, Path] = {}
        for name in scenarios:
            case_root = cls._base_tmp / f"case-{name}"
            shutil.copytree(tmpl, case_root, symlinks=True)
            cls._case_roots[name] = case_root

        workers = min(_usable_cpus(), len(scenarios), 8)
        if workers >= 2:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                cls._results = dict(pool.map(cls._run_scenario, scenarios))
        else:
            cls._results = dict(cls._run_scenario(name) for name in scenarios)

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls._base_tmp, ignore_errors=True)

    @staticmethod
    def _write_in(root: Path, rel: str, text: str) -> None:
        path = root / CRATE / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    @staticmethod
    def _git_in(root: Path, *args: str) -> None:
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        subprocess.run(["git", "-C", str(root), *args], check=True, env=env, timeout=60)

    @staticmethod
    def _check_in(root: Path) -> subprocess.CompletedProcess[str]:
        script = root / CRATE / "scripts" / SCRIPT.name
        return subprocess.run(
            [sys.executable, "-I", str(script), "check", "--base-rev", "HEAD"],
            capture_output=True,
            text=True,
            timeout=60,
        )

    @staticmethod
    def _cut_in(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, "-I", "-B", str(root / "scripts" / CUT.name),
             "base", "acpmux-base", *args],
            capture_output=True,
            text=True,
            timeout=60,
        )

    @classmethod
    def _run_cut_rejected(cls, root: Path):
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        before = subprocess.check_output(["git", "-C", str(root), "status", "--porcelain=v1"], env=env, timeout=60)
        attempts = []
        for args in (("--dry-run",), ()):
            result = cls._cut_in(root, *args)
            after = subprocess.check_output(["git", "-C", str(root), "status", "--porcelain=v1"], env=env, timeout=60)
            attempts.append((result, after, (root / CRATE / "src/base_mod.rs").exists()))
        return {"before": before, "attempts": attempts}

    @classmethod
    def _run_scenario(cls, name: str):
        root = cls._case_roots[name]
        if name == "unchanged":
            return name, cls._check_in(root)
        if name == "added_upward":
            cls._write_in(root, "src/base_mod.rs", "use crate::hub_mod::Hub;\nuse crate::cli_mod::Cli;\n")
            return name, cls._check_in(root)
        if name == "removed_ref":
            cls._write_in(root, "src/base_mod.rs", "\n")
            return name, (cls._check_in(root), (root / CRATE / "layers.toml").read_text())
        if name == "old_stored_count":
            cls._write_in(root, "layers.toml", LAYERS + "\n[ratchet]\nupward_refs = 0\n")
            cls._git_in(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam", "old format")
            cls._write_in(root, "layers.toml", LAYERS)
            return name, cls._check_in(root)
        if name == "moving_module_up":
            cls._write_in(root, "layers.toml", 'hub = ["hub_mod"]\ncli = ["cli_mod", "base_mod"]\n')
            return name, cls._check_in(root)
        if name == "cut_dry_run_disjoint":
            return name, (cls._cut_in(root, "--dry-run"), (root / "cmux-tui/crates/acpmux-base").exists())
        if name == "cut_two_destinations":
            cls._write_in(root, "src/lib.rs", 'mod base_mod;\n#[path = "base_mod.rs"]\nmod other;\nmod hub_mod;\n')
            return name, cls._run_cut_rejected(root)
        if name == "cut_two_sources":
            cls._write_in(root, "src/lib.rs", '#[cfg(unix)]\nmod base_mod;\n'
                          '#[cfg(windows)]\n#[path = "alternate.rs"]\nmod base_mod;\n')
            cls._write_in(root, "src/alternate.rs", "pub struct Alternate;\n")
            return name, cls._run_cut_rejected(root)
        if name == "cut_shared_retained":
            cls._write_in(root, "src/lib.rs", 'mod base_mod;\n#[path = "base_mod.rs"]\nmod hub_mod;\n')
            return name, cls._run_cut_rejected(root)
        if name == "module_in_other_folder":
            cls._write_in(root, "src/lib.rs", 'mod base_mod;\n#[path = "cli_mod/place.rs"]\nmod place;\n'
                          'mod cli_mod;\nmod hub_mod;\n')
            cls._write_in(root, "src/cli_mod/mod.rs", "pub struct Cli;\n")
            cls._write_in(root, "src/cli_mod/place.rs", '#[path = "place_tests.rs"]\nmod tests;\n')
            cls._write_in(root, "src/cli_mod/place_tests.rs", "\n")
            cls._write_in(root, "src/hub_mod.rs", '#[path = "base_mod/served.rs"]\nmod served;\n')
            cls._write_in(root, "src/base_mod/served.rs", "\n")
            return name, cls._cut_in(root, "--dry-run")
        if name == "cut_existing_dest":
            target = root / "cmux-tui/crates/acpmux-base"
            target.mkdir()
            (target / "Cargo.toml").write_text("existing manifest\n")
            data = cls._run_cut_rejected(root)
            data["cargo_text"] = (target / "Cargo.toml").read_text()
            return name, data
        raise AssertionError(f"unknown scenario: {name}")

    def test_unchanged_tree_passes(self) -> None:
        result = self._results["unchanged"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 upward references (HEAD has 1)", result.stdout)

    def test_added_upward_reference_fails_and_is_named(self) -> None:
        result = self._results["added_upward"]
        self.assertEqual(result.returncode, 1)
        self.assertIn("2 references point up, 1 more than HEAD has (1)", result.stderr)
        self.assertIn("base->cli\tsrc/base_mod.rs\tcli_mod::Cli", result.stderr)
        self.assertNotIn("hub_mod::Hub", result.stderr)

    def test_removed_reference_passes_without_editing_layers_toml(self) -> None:
        result, layers_text = self._results["removed_ref"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("0 upward references (HEAD has 1)", result.stdout)
        self.assertEqual(layers_text, LAYERS)

    def test_base_with_the_old_stored_count_still_reads(self) -> None:
        result = self._results["old_stored_count"]
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_moving_a_module_up_counts_from_the_base_layers(self) -> None:
        # The base's layers.toml judges the base: making base_mod a cli module turns its reference to hub
        # downward, so the change has fewer, not a new set.
        result = self._results["moving_module_up"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("0 upward references (HEAD has 1)", result.stdout)

    def test_cut_dry_run_accepts_disjoint_modules(self) -> None:
        result, dest_exists = self._results["cut_dry_run_disjoint"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 modules, 1 files", result.stdout)
        self.assertFalse(dest_exists)

    def assert_cut_rejected_data(self, data: dict, reason: str) -> None:
        # The failure must happen before any source or manifest mutation.
        before = data["before"]
        for result, after, base_exists in data["attempts"]:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(reason, result.stderr)
            self.assertEqual(after, before)
            self.assertTrue(base_exists)

    def test_cut_rejects_one_source_with_two_destinations(self) -> None:
        self.assert_cut_rejected_data(self._results["cut_two_destinations"], "conflicting destinations")

    def test_cut_rejects_two_sources_with_one_destination(self) -> None:
        self.assert_cut_rejected_data(self._results["cut_two_sources"], "conflicting sources")

    def test_cut_rejects_a_source_shared_with_a_retained_layer(self) -> None:
        self.assert_cut_rejected_data(self._results["cut_shared_retained"], "also owned by retained module hub_mod")

    def test_a_module_file_kept_in_another_modules_folder_is_its_own(self) -> None:
        # `place` was promoted out of cli but its file stays in `cli/` (lib.rs names it), and a
        # hub module keeps a file in base's folder: each file belongs to the module naming it.
        result = self._results["module_in_other_folder"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("2 modules, 3 files", result.stdout)

    def test_cut_rejects_an_existing_destination(self) -> None:
        data = self._results["cut_existing_dest"]
        self.assert_cut_rejected_data(data, "destination crate already exists")
        self.assertEqual(data["cargo_text"], "existing manifest\n")


if __name__ == "__main__":
    unittest.main()
