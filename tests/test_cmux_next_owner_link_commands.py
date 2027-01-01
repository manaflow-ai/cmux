#!/usr/bin/env python3
"""check-owner-link-commands.py: on this tree, and on a scratch tree with a command nobody decided."""
from __future__ import annotations

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "check-owner-link-commands.py"
spec = importlib.util.spec_from_file_location("check_owner_link_commands", SCRIPT)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class OwnerLinkCommandsTests(unittest.TestCase):
    def scratch(self, taken: str, refused: str, swift: str, generated: tuple[str, ...] = ("made",)) -> list[str]:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        repo = Path(folder.name)
        for path, text in {
            check.TAKEN[0]: f"const COMMANDS: &[&str] = &[\n{taken}\n];\n",
            check.REFUSED[0]: f"const NOT_OVER_NATIVE_OWNER: &[&str] = &[\n{refused}\n];\n",
            check.SWIFT / "Connection/One.swift": swift,
            check.BINDINGS: json.dumps({"families": {"F": {"requests": {name: {} for name in generated}}, "G": {}}}),
        }.items():
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(text, encoding="utf-8")
        return check.problems(repo)

    def test_every_command_of_this_tree_is_decided(self):
        found = check.problems(ROOT)
        self.assertFalse(found, "\n" + "\n".join(found))
        self.assertGreater(len(check.app_commands(ROOT)), 200)

    def test_a_command_on_neither_list_is_named_with_its_place_and_the_list(self):
        swift = 'struct A {\n  static let command = "ping"\n}\nstruct B {\n  public static let command: String = "new-one"\n}\n'
        found = self.scratch('    "ping", // "new-one"', '    // "new-one"\n    "made",', swift)
        self.assertEqual(len(found), 1, found)
        for part in ("`new-one`", "One.swift:5", "NOT_OVER_NATIVE_OWNER", "remote_entry_native_dispatch_tests.rs"):
            self.assertIn(part, found[0])

    def test_a_generated_command_counts_and_fs_has_its_own_gate(self):
        swift = 'static let command = "fs.read"\n'
        found = self.scratch('    "ping",', '    "other",', swift, ("made",))
        self.assertEqual([line.split(" ")[0] for line in found], ["`made`"])

    def test_a_command_on_both_lists_is_named(self):
        found = self.scratch('    "ping",\n    "made",', '    "made",', 'static let command = "ping"\n')
        self.assertEqual(len(found), 1, found)
        self.assertIn("on both owner link lists", found[0])

    def test_a_list_in_another_form_is_an_error_not_a_pass(self):
        with self.assertRaises(SystemExit):
            check.rust_list(self.moved(), check.TAKEN)

    def moved(self) -> Path:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        path = Path(folder.name) / check.TAKEN[0]
        path.parent.mkdir(parents=True)
        path.write_text("static COMMANDS: [&str; 0] = [];\n", encoding="utf-8")
        return Path(folder.name)


if __name__ == "__main__":
    unittest.main()
