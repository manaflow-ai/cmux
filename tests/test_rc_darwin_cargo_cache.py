#!/usr/bin/env python3
"""Guard tests ensuring rc/* macOS-on-Linux cargo builds hit branch-agnostic R2 cache and seed rc/* rust-cache.

Run: python3 -m unittest tests/test_rc_darwin_cargo_cache.py
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-build-package.yml"


class TestRcDarwinCargoCache(unittest.TestCase):
    def setUp(self) -> None:
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        self.steps = doc["jobs"]["build"]["steps"]
        self.by_name = {s.get("name"): s for s in self.steps}

    def test_r2_cargo_key_runs_on_rc_and_x86_64_darwin_on_linux_blacksmith_legs(self) -> None:
        step = self.by_name["Key the cargo build in R2"]
        cond = str(step.get("if", ""))
        self.assertIn("startsWith(github.ref, 'refs/heads/rc/')", cond)
        self.assertIn("startsWith(github.ref, 'refs/heads/rc-dry/')", cond)
        self.assertIn("matrix.target == 'x86_64-apple-darwin'", cond)
        self.assertIn("matrix.darwin_on_linux", cond)
        self.assertIn("steps.stored.outputs.hit != 'true'", cond)

    def test_macos_on_linux_rust_cache_skips_after_r2_hit_and_saves_on_rc(self) -> None:
        step = self.by_name["Restore the macOS-on-Linux cargo cache"]
        cond = str(step.get("if", ""))
        self.assertIn("steps.r2-cargo-target.outputs.cache-matched-key == ''", cond)
        self.assertIn("steps.stored.outputs.hit != 'true'", cond)

        save_if = str(step["with"]["save-if"])
        self.assertIn("refs/heads/feat-cmux-next", save_if)
        self.assertIn("startsWith(github.ref, 'refs/heads/rc/')", save_if)
        self.assertIn("github.event_name != 'pull_request'", save_if)

    def test_linux_rust_cache_saves_on_rc_too(self) -> None:
        step = self.by_name["Restore the Linux cargo cache"]
        save_if = str(step["with"]["save-if"])
        self.assertIn("refs/heads/feat-cmux-next", save_if)
        self.assertIn("startsWith(github.ref, 'refs/heads/rc/')", save_if)
        self.assertIn("github.event_name != 'pull_request'", save_if)


if __name__ == "__main__":
    unittest.main(verbosity=2)
