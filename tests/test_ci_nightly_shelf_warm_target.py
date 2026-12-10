#!/usr/bin/env python3
"""The nightly App Store shelf keeps its cargo build warm on the runner and is bounded.

The R2 seed's key hashes the workspace path, and every elastic runner slot has its own, so the nightly shelf
missed the seed and compiled about 690 crates cold, until its 45-minute limit cut it on a loaded runner
(nightly runs 48096817891 and 48114731212, 2026-12-08)."""
from __future__ import annotations

from pathlib import Path
import re
import unittest

from nightly_workflow_text import nightly_text

ROOT = Path(__file__).resolve().parents[1]


def job(text: str, name: str) -> str:
    start = text.index(f"\n  {name}:\n")
    end = re.search(r"\n  [a-z0-9-]+:\n", text[start + 1:])
    return text[start: start + 1 + end.start()] if end else text[start:]


def step(text: str, name: str) -> str:
    """The step's YAML, and the script its run: calls when nightly.yml moved the body into scripts/ci/nightly-steps
    (#79079 moved 37 inline bodies there verbatim)."""
    start = text.index(f"- name: {name}\n")
    end = re.search(r"\n      (- name: |# )", text[start + 1:])
    body = text[start: start + 1 + end.start()] if end else text[start:]
    moved = re.search(r"run: bash (scripts/ci/nightly-steps/[\w.-]+\.sh)\s*$", body, re.M)
    return body + "\n" + (ROOT / moved.group(1)).read_text() if moved else body


class NightlyShelfWarmTarget(unittest.TestCase):
    shelf = job(nightly_text(), "check-nightly-app-store-shelf")

    def test_stable_target_dir_comes_before_the_seed_restore(self) -> None:
        warm = "- name: Keep the shelf build in the runner's stable target dir"
        self.assertIn(warm, self.shelf)
        self.assertLess(self.shelf.index(warm), self.shelf.index("- name: Restore the seeded shelf cargo build from R2"))
        body = step(self.shelf, "Keep the shelf build in the runner's stable target dir")
        self.assertIn("runner.environment == 'self-hosted'", body)
        self.assertIn("continue-on-error: true", body)
        # #79079 moved the run body verbatim into scripts/ci/nightly-steps/inline-NN-*.sh: read it there.
        moved = re.search(r"run: bash (scripts/ci/nightly-steps/[\w.-]+\.sh)\s*$", body)
        if moved:
            body = (ROOT / moved.group(1)).read_text(encoding="utf-8")
        self.assertIn("source scripts/ci/fleet-rust-cache.sh", body)
        self.assertIn('fleet_rust_target_dir app-store-shelf "" "$PWD/cmux-tui"', body)
        # An empty target dir in the workspace would take the link inside it.
        self.assertLess(body.index("mv cmux-tui/target"), body.index('ln -sfn "$dir/target" cmux-tui/target'))
        # Registry crates are fingerprinted by their absolute source path: CARGO_HOME must be stable too.
        self.assertIn('echo "CARGO_HOME=$dir/cargo-home" >> "$GITHUB_ENV"', body)

    def test_the_check_reads_target_debug_and_the_key_skips_a_warm_target(self) -> None:
        self.assertIn("-d target/debug", (ROOT / "scripts/ci/app-store-shelf-check.sh").read_text())
        key = (ROOT / "scripts/ci/app-store-shelf-cargo-key.sh").read_text()
        self.assertIn("-d cmux-tui/target/debug/deps", key)
        self.assertIn('registry=${CARGO_HOME:-$HOME/.cargo}/registry', key)

    def test_the_check_step_is_bounded_below_the_job(self) -> None:
        body = step(self.shelf, "Every Discover listing installs and shows something, on the build commit")
        step_limit = int(re.search(r"timeout-minutes: (\d+)", body).group(1))
        job_limit = int(re.search(r"\n    timeout-minutes: (\d+)", self.shelf).group(1))
        self.assertLess(step_limit, job_limit)


if __name__ == "__main__":
    unittest.main()
