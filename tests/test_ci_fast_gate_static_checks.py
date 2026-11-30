#!/usr/bin/env python3
"""scripts/ci/fast_gate_static_checks.py: routing by changed inputs, and only a red the base lacks fails."""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("fgsc", ROOT / "scripts/ci/fast_gate_static_checks.py")
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)


class Test(unittest.TestCase):
    def test_every_guard_script_exists(self):
        for name, argv, _ in mod.GUARDS:
            script = next(a for a in argv if a.startswith("scripts/"))
            self.assertTrue((ROOT / script).is_file(), (name, script))

    def test_routing(self):
        names = lambda ch: [g[0] for g in mod.selected(ch)]
        self.assertEqual(names(["README.md", "cmux-tui/src/main.rs"]), [])
        self.assertEqual(len(names(["Packages/macOS/CmuxNext/Sources/A.swift"])), len(mod.GUARDS))
        self.assertIn("Reduce Motion audit", names(["webviews/src/x.tsx"]))
        self.assertNotIn("Main-thread concurrency", names(["webviews/src/x.tsx"]))
        # The retry-prompts check reads Rust and Shared sources too; their prompts landed unjudged on 11-30.
        for path in ("cmux-tui/crates/acpmux/src/a.rs", "Packages/Shared/A.swift", "scripts/cmux-next/retry-prompts-baseline.tsv"):
            self.assertIn("Retry prompts", names([path]))

    def test_only_a_new_red_fails(self):
        merge = {"a": (1, "", 0.0), "b": (1, "", 0.0), "c": (0, "", 0.0)}
        base = {"a": (0, "", 0.0), "b": (1, "", 0.0)}
        self.assertEqual(mod.judge(merge, base), ["a"])


if __name__ == "__main__":
    unittest.main()
