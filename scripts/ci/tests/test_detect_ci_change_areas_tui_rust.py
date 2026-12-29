#!/usr/bin/env python3
"""A cmux-tui Rust source that names a helper places it in cmux-tui's own areas, not every area.

cmux-tui/crates/cmux-tui-core/src/live_auto/tests.rs names scripts/cmux-next/live_apply.py in a classify
test's strings. The helper walk (ci_helper_areas in detect_ci_change_areas.py) could not place a .rs file
outside scripts/ and tests/, so it answered every area for live_apply.py and every helper it reaches
(cmux#81253, 2026-12-12).
"""
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
import detect_ci_change_areas as module  # noqa: E402

CI_YML = "name: CI\non: pull_request\njobs:\n  noop:\n    runs-on: ubuntu-latest\n    steps:\n      - run: true\n"
HELPER = "scripts/cmux-next/live_apply.py"
TUI_TEST = (
    "#[test]\nfn classifies_live_apply() {\n"
    '    assert_eq!(kind("scripts/cmux-next/live_apply.py"), Kind::Script);\n}\n'
)


class TuiRustReferrer(unittest.TestCase):
    def setUp(self):
        # is_web_bundle_input reads the web bundle's inputs from the checkout at this root (else the cwd); in CI
        # that is the real cmux tree, whose bundle builds from cmux-tui-core. Point it at an empty tree so the
        # answer is the detector's own rule, the same in any checkout (run 49004504863).
        empty = tempfile.TemporaryDirectory()
        self.addCleanup(empty.cleanup)
        patch = mock.patch.dict(os.environ, {
            module.HEAD_TEST_REFERENCE_ROOT_ENV: empty.name,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        })
        patch.start()
        self.addCleanup(patch.stop)

    def walk(self, files: dict[str, str]):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            for path, text in {".github/workflows/ci.yml": CI_YML, HELPER: "print('apply')\n", **files}.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text(text, encoding="utf-8")
            for args in (["init", "-q"], ["add", "-A"]):
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", tmp, *args], check=True, env=module._git_env())
            why: list[str] = []
            with module._helper_walk_scope():
                areas = module.ci_helper_areas(HELPER, root, None, why=why)
            return areas, why

    def test_a_tui_test_string_does_not_widen_live_apply_81253(self):
        areas, why = self.walk({"cmux-tui/crates/cmux-tui-core/src/live_auto/tests.rs": TUI_TEST})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_tui_crate_ci_web_tests_keeps_web(self):
        areas, why = self.walk({"cmux-tui/crates/cmux-git/src/lib.rs": TUI_TEST})
        self.assertIsNotNone(areas, why)
        self.assertTrue(areas.web)
        self.assertFalse(areas.macos)

    def test_rust_outside_cmux_tui_still_fails_open(self):
        areas, why = self.walk({"daemon/src/main.rs": TUI_TEST})
        self.assertIsNone(areas)
        self.assertTrue(any("daemon/src/main.rs" in reason for reason in why), why)

    def test_the_mapping_matches_a_change_to_the_file(self):
        self.assertEqual(module.cmux_tui_source_areas("cmux-tui/crates/cmux-tui-core/src/lib.rs"), module.NO_AREAS)
        self.assertIsNone(module.cmux_tui_source_areas("cmux-tui/Cargo.toml"))
        # A JSON table compiled into a crate (ui_goto/routes.json) routes like the crate's sources; one outside src/ does not.
        self.assertEqual(module.cmux_tui_source_areas("cmux-tui/crates/cmux-tui-core/src/table.json"), module.NO_AREAS)
        self.assertIsNone(module.cmux_tui_source_areas("cmux-tui/crates/cmux-tui-core/fixtures/table.json"))
        self.assertIsNone(module.cmux_tui_source_areas("Sources/App.rs"))


if __name__ == "__main__":
    unittest.main()
