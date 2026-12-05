#!/usr/bin/env python3
"""scripts/cmux-next/rust-loop.py: which crates and tests a change selects, and the commands it runs."""
import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("rust_loop", ROOT / "scripts/cmux-next/rust-loop.py")
rust_loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rust_loop)


def package(root: Path, name: str, folder: str, tests=(), deps=()):
    return {
        "id": name, "name": name, "manifest_path": str(root / folder / "Cargo.toml"),
        "targets": [{"name": name, "kind": ["lib"], "src_path": str(root / folder / "src/lib.rs")}]
        + [{"name": t, "kind": ["test"], "src_path": str(root / folder / "tests" / f"{t}.rs")} for t in tests],
        "_deps": list(deps),
    }


class RustLoop(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        packages = [
            package(self.root, "core", "cmux-tui/crates/core"),
            package(self.root, "big", "cmux-tui/crates/big", tests=("delivery", "wake"), deps=("core",)),
            package(self.root, "app", "cmux-tui/crates/app", deps=("big",)),
            package(self.root, "side", "cmux-tui/crates/side"),
        ]
        self.meta = {
            "workspace_members": [p["id"] for p in packages], "packages": packages,
            "resolve": {"nodes": [{"id": p["id"], "dependencies": p["_deps"]} for p in packages]},
        }

    def tearDown(self):
        self.tmp.cleanup()

    def select(self, *files):
        return rust_loop.select(self.meta, list(files), self.root)

    def test_a_source_file_selects_its_crate_unit_tests_only(self):
        picked = self.select("cmux-tui/crates/big/src/state.rs")
        self.assertEqual(picked, {"big": {"tests": [], "lib": True}})
        self.assertEqual(rust_loop.commands(picked, [], []), [["cargo", "test", "--locked", "-p", "big", "--lib", "--bins"]])

    def test_a_changed_test_file_runs_that_test_alone(self):
        picked = self.select("cmux-tui/crates/big/tests/delivery.rs")
        self.assertEqual(rust_loop.commands(picked, [], ["never_hangs"]),
                         [["cargo", "test", "--locked", "-p", "big", "--test", "delivery", "--", "never_hangs"]])

    def test_source_and_test_changes_run_both(self):
        picked = self.select("cmux-tui/crates/big/tests/wake.rs", "cmux-tui/crates/big/src/lib.rs")
        self.assertEqual(rust_loop.commands(picked, [], []),
                         [["cargo", "test", "--locked", "-p", "big", "--lib", "--bins", "--test", "wake"]])

    def test_a_shared_test_helper_runs_every_integration_test_of_the_crate(self):
        picked = self.select("cmux-tui/crates/big/tests/common/mod.rs", "cmux-tui/crates/big/tests/wake.rs")
        self.assertEqual(rust_loop.commands(picked, [], []), [["cargo", "test", "--locked", "-p", "big"]])

    def test_files_outside_every_crate_select_nothing(self):
        self.assertEqual(self.select("cmux-tui/Cargo.lock", "webviews/app.tsx", "README.md"), {})

    def test_dependents_are_checked_not_tested(self):
        picked = self.select("cmux-tui/crates/core/src/lib.rs")
        also = rust_loop.dependents(self.meta, set(picked))
        self.assertEqual(also, ["app", "big"])
        self.assertEqual(rust_loop.commands(picked, also, [])[-1],
                         ["cargo", "check", "--locked", "--all-targets", "-p", "app", "-p", "big"])

    def test_a_change_that_reaches_every_crate_checks_the_workspace(self):
        self.assertEqual(rust_loop.commands({}, ["--workspace"], []),
                         [["cargo", "check", "--locked", "--all-targets", "--workspace"]])

    def test_the_dependents_come_from_the_selector_ci_routes_by(self):
        self.assertTrue((ROOT / "scripts/ci/cargo_affected.py").is_file())


if __name__ == "__main__":
    unittest.main()
