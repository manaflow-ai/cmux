#!/usr/bin/env python3
"""The swift-test job's layout reducer test reuses the host's stable Cargo target dir outside pull requests.

A fresh job directory compiled cmux-layout-reducer's test profile cold, 21m35s of a tip Swift suite that its
135-minute timeout then cancelled (job 141192989108, 2026-11-29)."""
from __future__ import annotations

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"


def step(text: str, name: str) -> str:
    start = text.index(f"- name: {name}\n")
    end = re.search(r"\n      - name: ", text[start + 1:])
    return text[start: start + 1 + end.start()] if end else text[start:]


class WarmTarget(unittest.TestCase):
    def test_the_step_uses_the_stable_target_dir_only_for_trusted_self_hosted_runs(self) -> None:
        body = step(WORKFLOW.read_text(), "Test sidebar layout reducer")
        self.assertIn("runner.environment == 'self-hosted' && github.event_name != 'pull_request'", body)
        self.assertIn("fleet_rust_target_dir layout-reducer-tip", body)
        self.assertIn('export CARGO_TARGET_DIR="$dir"', body)
        self.assertIn("cargo test -p cmux-layout-reducer --locked", body)

    def test_the_resolver_exists(self) -> None:
        self.assertIn("fleet_rust_target_dir()", (ROOT / "scripts/ci/fleet-rust-cache.sh").read_text())


if __name__ == "__main__":
    unittest.main()
