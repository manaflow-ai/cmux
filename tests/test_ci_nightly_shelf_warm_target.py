#!/usr/bin/env python3
"""The nightly App Store shelf keeps its cargo build warm on the runner and is bounded.

The R2 seed's key hashes the workspace path, and every elastic runner slot has its own, so the nightly shelf
missed the seed and compiled about 690 crates cold, until its 45-minute limit cut it on a loaded runner
(nightly runs 48096817891 and 48114731212, 2026-12-08)."""
from __future__ import annotations

from pathlib import Path
import re
import unittest

from nightly_workflow_text import inline_scripts
ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"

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
    shelf = job(inline_scripts(WORKFLOW.read_text(encoding="utf-8")), "check-nightly-app-store-shelf")

    def test_stable_target_dir_comes_before_the_seed_restore(self) -> None:
        warm = "- name: Keep the shelf build in the runner's stable target dir"
        self.assertIn(warm, self.shelf)
        self.assertLess(self.shelf.index(warm), self.shelf.index("- name: Restore the seeded shelf cargo build from R2"))
        body = step(self.shelf, "Keep the shelf build in the runner's stable target dir")
        self.assertIn("runner.environment == 'self-hosted'", body)
        self.assertIn("continue-on-error: true", body)
        script = (ROOT / "scripts/ci/nightly-steps/inline-15-keep-the-shelf-build-in-the-ru.sh").read_text()
        self.assertIn("inline-15-keep-the-shelf-build-in-the-ru.sh", body)
        self.assertIn("source scripts/ci/fleet-rust-cache.sh", script)
        self.assertIn('fleet_rust_target_dir app-store-shelf "" "$PWD/cmux-tui"', script)
        # An empty target dir in the workspace would take the link inside it.
        self.assertLess(script.index("mv cmux-tui/target"), script.index('ln -sfn "$dir/target" cmux-tui/target'))
        # Registry crates are fingerprinted by their absolute source path: CARGO_HOME must be stable too. cmux-infra's
        # ci-stable copy (RFD 0284 overlay) moved it to one per-host <root>/app-store-shelf/cargo-home
        # (its detector: tests/test_shelf_cargo_home_canonical.py); either stable path passes here.
        self.assertTrue(
            'echo "CARGO_HOME=$dir/cargo-home" >> "$GITHUB_ENV"' in script
            or ('cargo_home="${dir%/*/*}/cargo-home"' in script
                and 'echo "CARGO_HOME=$cargo_home" >> "$GITHUB_ENV"' in script),
            "the shelf step must write a stable CARGO_HOME to GITHUB_ENV",
        )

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

    def test_nightly_shelf_uses_opt_level_zero_to_match_seed(self) -> None:
        self.assertIn('CARGO_PROFILE_DEV_OPT_LEVEL: "0"', self.shelf)
        self.assertIn('CARGO_PROFILE_TEST_OPT_LEVEL: "0"', self.shelf)
        seed = (ROOT / ".github/workflows/app-store-shelf-cargo-seed.yml").read_text(encoding="utf-8")
        self.assertIn('CARGO_PROFILE_DEV_OPT_LEVEL: "0"', seed)
        self.assertIn('CARGO_PROFILE_TEST_OPT_LEVEL: "0"', seed)

    def test_nightly_shelf_pins_non_shipping_build_stamps(self) -> None:
        self.assertIn("ACPMUX_BUILD_OVERRIDE: clippy-seed", self.shelf)
        self.assertIn("CMUX_TUI_BUILD_COMMIT: clippy-seed", self.shelf)
        self.assertIn('CMUX_TUI_BUILD_TIME: "0"', self.shelf)

    def test_nightly_shelf_skips_superseded_and_already_published_runs(self) -> None:
        self.assertIn("needs.resolve-nightly-cmux-tui-client.outputs.superseded != 'true'", self.shelf)
        self.assertIn("needs.resolve-nightly-cmux-tui-client.outputs.already_published != 'true'", self.shelf)


if __name__ == "__main__":
    unittest.main()
