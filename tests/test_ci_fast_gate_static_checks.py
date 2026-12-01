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
            script = next(a for a in argv if a.startswith(("scripts/", "tests/")))
            self.assertTrue((ROOT / script).is_file(), (name, script))

    def test_routing(self):
        names = lambda ch: [g[0] for g in mod.selected(ch)]
        self.assertEqual(names(["README.md", "cmux-tui/src/main.rs"]), [])
        app_guards = [g for g in mod.GUARDS if mod.PKG in g[2]]
        self.assertEqual(len(names(["Packages/macOS/CmuxNext/Sources/A.swift"])), len(app_guards))
        self.assertIn("Reduce Motion audit", names(["webviews/src/x.tsx"]))
        self.assertNotIn("Main-thread concurrency", names(["webviews/src/x.tsx"]))

    def test_70486_capability_declarations_route_the_runtime_only_check(self):
        # #70486 changed these and no pull request check ran the runtime-only test; three nightlies failed on it.
        guard = "Every runtime-added app capability is skipped by the static check"
        names = lambda ch: [g[0] for g in mod.selected(ch)]
        for path in ["cmux-tui/crates/cmux-tui-core/src/server/capabilities.rs",
                     "cmux-tui/crates/cmux-tui-core/src/server/agent_session_attach.rs",
                     "plans/cmux-next/daemon-capabilities.json",
                     "scripts/cmux-next/daemon_capability_needs.py"]:
            self.assertIn(guard, names([path]), path)
        self.assertNotIn(guard, names(["webviews/src/x.tsx"]))

    def test_only_a_new_red_fails(self):
        merge = {"a": (1, "", 0.0), "b": (1, "", 0.0), "c": (0, "", 0.0)}
        base = {"a": (0, "", 0.0), "b": (1, "", 0.0)}
        self.assertEqual(mod.judge(merge, base), ["a"])


if __name__ == "__main__":
    unittest.main()
