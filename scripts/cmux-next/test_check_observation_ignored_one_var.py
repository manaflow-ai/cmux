#!/usr/bin/env python3
"""Tests for check-observation-ignored-one-var.py: a declaration list under @ObservationIgnored, never a tuple or closure type."""
import importlib.util
import os
import tempfile
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location("observation_ignored_one_var", Path(__file__).with_name("check-observation-ignored-one-var.py"))
mod = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(mod)


class DeclaresSeveral(unittest.TestCase):
    def test_a_declaration_list_is_found(self):
        self.assertTrue(mod.declares_several("    @ObservationIgnored var a: (@MainActor () -> Bool)?, b: (@MainActor () -> Int)?"))
        self.assertTrue(mod.declares_several("    @ObservationIgnored public var onA: (@MainActor (R) async -> [String: Any])?, onB: (@MainActor (S) -> Void)?"))

    def test_one_variable_of_any_type_is_not(self):
        for line in [
            "    @ObservationIgnored var nativeHistory = (back: false, forward: false)",
            "    @ObservationIgnored private var memo: (revision: Int, key: [String?], choice: Choice)?",
            "    @ObservationIgnored private let runCLI: @Sendable (URL, [String], Data?) async throws -> (Int32, Data, Data)",
            "    @ObservationIgnored var reshow: @MainActor (_ mac: AgentTabKey, _ cloud: AgentTabKey) -> Void = { _, _ in }",
            "    @ObservationIgnored private var names: [String: (machine: MachineID, name: String)] = [:]",
            "    @ObservationIgnored var a: Int? // a, b",
            "    var a: Int?, b: Int?",
        ]:
            self.assertFalse(mod.declares_several(line), line)

    def test_check_reads_sources_only(self):
        with tempfile.TemporaryDirectory() as root:
            for sub in ("P/Sources/M", "P/Tests/M"):
                os.makedirs(os.path.join(root, sub))
                Path(root, sub, "F.swift").write_text("@ObservationIgnored var a: Int?, b: Int?\n")
            found = mod.check([root])
            self.assertEqual(len(found), 1)
            self.assertIn("Sources", found[0])


if __name__ == "__main__":
    unittest.main()
