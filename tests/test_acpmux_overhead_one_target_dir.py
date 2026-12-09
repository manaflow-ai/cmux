#!/usr/bin/env python3
"""acpmux-overhead.sh builds cmux and acpmux in one Cargo target dir and triple.

With no published cmux-tui tree for the ref, the script built cmux-tui into its own fresh target dir and
build-acpmux.sh built acpmux into another: two cold release builds (50 and 30 minutes on a loaded worker)
ran the acpmux harness parity nightly past its 90-minute step before any harness ran (run 48285313168,
exit 124). Both builds now share one dir and one target triple, so the second reuses the first's crates."""
from __future__ import annotations

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
OVERHEAD = ROOT / "scripts/measure/acpmux-overhead.sh"
BUILD_ACPMUX = ROOT / "scripts/cmux-next/build-acpmux.sh"


def fallback_block(text: str) -> str:
    start = text.index('need_tools "the cmux build (no published cmux-tui tree for $key)" cargo')
    end = text.index("\nfi\n", start)
    return text[start:end]


class AcpmuxOverheadOneTargetDir(unittest.TestCase):
    text = OVERHEAD.read_text()
    block = fallback_block(text)

    def test_cmux_builds_in_the_shared_dir_for_acpmux_triple(self) -> None:
        build = re.search(r'CARGO_TARGET_DIR="\$shared_target" cargo build [^\n]*', self.block)
        self.assertIsNotNone(build, "the cmux-tui fallback build names the shared target dir")
        self.assertIn("-p cmux-tui", build.group(0))
        # build-acpmux.sh always passes --target, so cmux-tui must too, or the dependencies land in
        # another subtree and compile twice.
        self.assertIn("--target aarch64-apple-darwin", build.group(0))
        self.assertIn('cp "$shared_target/aarch64-apple-darwin/release/cmux-tui" "$work/cmux"', self.block)

    def test_acpmux_build_is_pointed_at_the_same_dir(self) -> None:
        self.assertIn('export CMUX_NEXT_ACPMUX_TARGET_DIR="$shared_target"', self.block)
        # The fleet resolver picks a free slot per call: a second pick could land in another dir.
        self.assertIn("export CMUX_FLEET_WORKER_TRUSTED=0", self.block)
        self.assertLess(self.text.index(self.block), self.text.index('build-acpmux.sh --output "$work/after/acpmux"'))

    def test_a_managed_worker_keeps_its_warm_fleet_dir(self) -> None:
        self.assertIn("fleet_rust_target_dir acpmux aarch64-apple-darwin", self.block)
        self.assertIn('|| shared_target="$work/target"', self.block)

    def test_build_acpmux_honors_the_dir_only_off_the_fleet_resolver(self) -> None:
        text = BUILD_ACPMUX.read_text()
        self.assertIn('build_root="${CMUX_NEXT_ACPMUX_TARGET_DIR:-', text)
        self.assertIn('if [[ "${CMUX_FLEET_WORKER_TRUSTED:-0}" == 1 ]]; then', text)
        self.assertIn('--target "$target"', text)


if __name__ == "__main__":
    unittest.main()
