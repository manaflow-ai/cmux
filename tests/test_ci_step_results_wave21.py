#!/usr/bin/env python3
"""Guards for Step-Results Wave 21 fail-closed ignore closures on high-write ratchet steps."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ci_steps  # noqa: E402


class StepResultsWave21Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci/steps.toml")

    def _kept(self, step_name: str, path: str) -> bool:
        step = self.table.steps[step_name]
        return ci_steps.ignore_filter(step)(path)

    def test_next_state_roots_ignores_pruned_tests_and_keeps_product_code(self) -> None:
        self.assertFalse(self._kept("next-state-roots", "Packages/macOS/CmuxNext/Tests/FooTests.swift"))
        self.assertFalse(self._kept("next-state-roots", "cmux-tui/crates/acpmux/src/hub/peers_tests.rs"))
        self.assertFalse(self._kept("next-state-roots", "cmux-tui/crates/acpmux/benches/icount.rs"))
        self.assertFalse(self._kept("next-state-roots", "scripts/cmux-next/tests/test_foo.py"))
        self.assertFalse(self._kept("next-state-roots", "scripts/cmux-next/test_foo.py"))
        # Product files & baselines MUST remain kept (fail-closed)
        self.assertTrue(self._kept("next-state-roots", "Packages/macOS/CmuxNext/Sources/App/Main.swift"))
        self.assertTrue(self._kept("next-state-roots", "cmux-tui/crates/acpmux/src/hub/mod.rs"))
        self.assertTrue(self._kept("next-state-roots", "cmux-tui/crates/acpmux/src/foo_test.rs"))
        self.assertTrue(self._kept("next-state-roots", "scripts/cmux-next/check-state-roots.sh"))
        self.assertTrue(self._kept("next-state-roots", "scripts/cmux-next/state-roots-baseline.tsv"))

    def test_persisted_formats_ignores_source_tests_and_keeps_registries_and_guard_tests(self) -> None:
        self.assertFalse(self._kept("persisted-formats", "cmux-tui/crates/acpmux/src/store/foo_tests.rs"))
        self.assertFalse(self._kept("persisted-formats", "cmux-tui/crates/acpmux/src/store/tests.rs"))
        self.assertFalse(self._kept("persisted-formats", "webviews/src/app/foo.test.ts"))
        self.assertFalse(self._kept("persisted-formats", "webviews/src/__tests__/bar.tsx"))
        # Registries, fixtures, schemas, and guard tests MUST remain kept
        self.assertTrue(self._kept("persisted-formats", "cmux-tui/crates/acpmux/src/store/mod.rs"))
        self.assertTrue(self._kept("persisted-formats", "persisted-formats/formats.toml"))
        self.assertTrue(self._kept("persisted-formats", "cmux-tui/persisted-formats/fixtures/v1.json"))
        self.assertTrue(self._kept("persisted-formats", "tests/test_ci_persisted_formats.py"))
        self.assertTrue(self._kept("persisted-formats", "tests/git_fixture_env.py"))

    def test_next_crash_safety_keeps_swift_tests_and_rust_test_files(self) -> None:
        self.assertFalse(self._kept("next-crash-safety", "cmux-tui/crates/acpmux/src/fixtures/sample.rs"))
        self.assertFalse(self._kept("next-crash-safety", "README.md"))
        # Fail-closed: Swift Tests/ (env_write) and Rust *_tests.rs (cfg(test) mod decls) stay kept!
        self.assertTrue(self._kept("next-crash-safety", "Packages/macOS/CmuxNext/Tests/EnvTests.swift"))
        self.assertTrue(self._kept("next-crash-safety", "cmux-tui/crates/acpmux/src/hub/peers_tests.rs"))

    def test_next_ffi_caller_ratchet_ignores_swift_tests_and_keeps_sources(self) -> None:
        self.assertFalse(self._kept("next-ffi-caller-ratchet", "Packages/macOS/CmuxNext/Tests/BridgeTests.swift"))
        self.assertFalse(self._kept("next-ffi-caller-ratchet", "Packages/macOS/CmuxNext/UnitTests/Foo.swift"))
        self.assertTrue(self._kept("next-ffi-caller-ratchet", "Packages/macOS/CmuxNext/Sources/Bridge/Ffi.swift"))
        self.assertTrue(self._kept("next-ffi-caller-ratchet", "cmux-tui/crates/cmux-app-ffi/include/cmux.h"))

    def test_next_spawn_owner_ratchet_ignores_skip_dirs_and_keeps_src(self) -> None:
        self.assertFalse(self._kept("next-spawn-owner-ratchet", "cmux-tui/crates/acpmux/tests/it.rs"))
        self.assertFalse(self._kept("next-spawn-owner-ratchet", "cmux-tui/crates/acpmux/benches/icount.rs"))
        self.assertFalse(self._kept("next-spawn-owner-ratchet", "cmux-tui/crates/acpmux/examples/demo.rs"))
        self.assertTrue(self._kept("next-spawn-owner-ratchet", "cmux-tui/crates/acpmux/src/hub/spawn.rs"))


if __name__ == "__main__":
    unittest.main()
