"""Tests for cmux-doctor --fix (fixes.py): the whole-store-subscribe rewrites, and the shapes left alone."""
from __future__ import annotations

import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

import fixes  # noqa: E402

IMPORT = 'import { useSettingsState } from "../context";\n'


class WholeStoreFixTests(unittest.TestCase):
    def test_member_read_becomes_a_selector(self) -> None:
        out, n = fixes.fix_whole_store(IMPORT + "  const accounts = useSettingsState().accounts;\n")
        self.assertEqual(n, 1)
        self.assertIn("const accounts = useSettingsSelector((s) => s.accounts);", out)
        self.assertIn('import { useSettingsSelector } from "../context";', out)

    def test_optional_chain_after_the_field_is_kept(self) -> None:
        out, _ = fixes.fix_whole_store(IMPORT + "const st = useSettingsState().host?.server;\n")
        self.assertIn("useSettingsSelector((s) => s.host)?.server", out)

    def test_destructured_fields_become_one_selector_each(self) -> None:
        out, n = fixes.fix_whole_store(IMPORT + "  const { devices, host } = useSettingsState();\n")
        self.assertEqual(n, 1)
        self.assertIn("  const devices = useSettingsSelector((s) => s.devices);\n"
                      "  const host = useSettingsSelector((s) => s.host);", out)

    def test_whole_object_and_renames_are_left_and_the_import_kept(self) -> None:
        src = IMPORT + "const state = useSettingsState();\nconst { host: h } = useSettingsState();\n"
        out, n = fixes.fix_whole_store(src)
        self.assertEqual((out, n), (src, 0))

    def test_mixed_file_keeps_useSettingsState_for_what_is_left(self) -> None:
        out, n = fixes.fix_whole_store(IMPORT + "const a = useSettingsState().a;\nconst state = useSettingsState();\n")
        self.assertEqual(n, 1)
        self.assertIn("import { useSettingsState, useSettingsSelector }", out)

    def test_no_import_no_rewrite(self) -> None:
        src = "const a = useSettingsState().a;\n"
        self.assertEqual(fixes.fix_whole_store(src), (src, 0))

    def test_only_whole_store_is_fixable(self) -> None:
        self.assertEqual(fixes.FIXABLE, frozenset({"whole-store-subscribe"}))


if __name__ == "__main__":
    unittest.main()
