"""clippy (changed cmux-tui packages) lints every member that builds a changed source, not only the nearest Cargo.toml.

cmux-tui-lib's targets are `path = "../cmux-tui/src/main.rs"` (#60340): a file under crates/cmux-tui/src is its
source, and its `#[cfg(test)]` modules compile only there. The selector mapped cmux#67177's fresh.rs and
fresh_tests.rs to cmux-tui alone, so the required clippy check never compiled the changed test module. Detector:
every target path a cmux-tui member points outside its own directory selects that member when a file there changes.
"""

from __future__ import annotations

import importlib.util
import pathlib
import tomllib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / ".github/scripts/cmux-tui-clippy-changed.py"
TARGET_TABLES = ("lib", "bin", "test", "bench", "example")


def load():
    spec = importlib.util.spec_from_file_location("cmux_tui_clippy_changed", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def packages_from_manifests() -> list[dict]:
    """cargo metadata's packages[].targets[].src_path, read from the members' explicit target paths."""
    found = []
    for manifest in sorted((ROOT / "cmux-tui/crates").glob("*/Cargo.toml")):
        doc = tomllib.loads(manifest.read_text(encoding="utf-8"))
        name = doc.get("package", {}).get("name")
        if not name:
            continue
        targets = []
        for table in TARGET_TABLES:
            entries = doc.get(table, [])
            for entry in [entries] if isinstance(entries, dict) else entries:
                if "path" in entry:
                    targets.append({"kind": [table], "src_path": str((manifest.parent / entry["path"]).resolve())})
        found.append({"name": name, "manifest_path": str(manifest), "targets": targets})
    return found


class BorrowedSourcesTest(unittest.TestCase):
    def setUp(self) -> None:
        self.mod = load()

    def test_a_target_outside_the_members_directory_selects_it(self) -> None:
        top = pathlib.Path("/r")
        packages = [
            {"name": "app", "manifest_path": "/r/ws/crates/app/Cargo.toml",
             "targets": [{"kind": ["bin"], "src_path": "/r/ws/crates/app/src/bin/app.rs"}]},
            {"name": "app-lib", "manifest_path": "/r/ws/crates/app-lib/Cargo.toml",
             "targets": [{"kind": ["lib"], "src_path": "/r/ws/crates/app/src/main.rs"},
                         {"kind": ["custom-build"], "src_path": "/r/ws/crates/app/build.rs"}]},
        ]
        borrowed = self.mod.borrowed_sources(packages, top)
        self.assertEqual(borrowed, {"ws/crates/app/src": {"app-lib"}})
        self.assertEqual(self.mod.borrowers(["ws/crates/app/src/cli/x_tests.rs"], borrowed), {"app-lib"})
        self.assertEqual(self.mod.borrowers(["ws/crates/app/README.md"], borrowed), set())
        self.assertEqual(self.mod.borrowers(["ws/crates/app/srcx/y.rs"], borrowed), set())

    def test_cmux_67177s_files_select_cmux_tui_lib(self) -> None:
        borrowed = self.mod.borrowed_sources(packages_from_manifests(), ROOT.resolve())
        changed = ["cmux-tui/crates/cmux-tui/src/cli/cloud_start_chat/fresh.rs",
                   "cmux-tui/crates/cmux-tui/src/cli/cloud_start_chat/fresh_tests.rs"]
        self.assertIn("cmux-tui-lib", self.mod.borrowers(changed, borrowed))

    def test_every_member_target_outside_its_directory_is_selected(self) -> None:
        packages = packages_from_manifests()
        borrowed = self.mod.borrowed_sources(packages, ROOT.resolve())
        for package in packages:
            home = pathlib.Path(package["manifest_path"]).resolve().parent
            for target in package["targets"]:
                where = pathlib.Path(target["src_path"]).parent
                if where.is_relative_to(home):
                    continue
                probe = (where / "probe.rs").relative_to(ROOT.resolve()).as_posix()
                with self.subTest(package=package["name"], target=probe):
                    self.assertIn(package["name"], self.mod.borrowers([probe], borrowed))

    def test_main_adds_the_borrowers_to_the_changed_members(self) -> None:
        text = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("borrowed = workspace_of(repo)", text)
        self.assertIn("changed |= set(via_sources)", text)


if __name__ == "__main__":
    unittest.main()
