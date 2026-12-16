#!/usr/bin/env python3
"""The browser idle bench reads Chromium's log from the same account home as the app."""

from __future__ import annotations

import ast
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "browser-idle-cost-live.py"


class BrowserIdleCostLogPathTests(unittest.TestCase):
    def test_cef_log_uses_account_home_instead_of_shell_home(self):
        tree = ast.parse(SCRIPT.read_text(encoding="utf-8"), filename=str(SCRIPT))
        assignment = next(
            node for node in tree.body
            if isinstance(node, ast.Assign)
            and any(isinstance(target, ast.Name) and target.id == "CEF_LOG" for target in node.targets)
        )
        self.assertIsInstance(assignment.value, ast.Call)
        self.assertIsInstance(assignment.value.func, ast.Attribute)
        self.assertEqual(assignment.value.func.attr, "join")
        self.assertTrue(assignment.value.args)
        home = assignment.value.args[0]
        self.assertIsInstance(home, ast.Call)
        self.assertIsInstance(home.func, ast.Name)
        self.assertEqual(home.func.id, "account_home")

        # Keep this regression tied to the production failure mode. A shell HOME can be an isolated test home while
        # the app still resolves the login account's home through the password database.
        self.assertNotIn("expanduser", ast.unparse(assignment.value))


if __name__ == "__main__":
    unittest.main()
