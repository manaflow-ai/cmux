#!/usr/bin/env python3
"""Tests for `scripts/ci/cmux-tui-rust-check.sh channel` jobserver, target guard, and pruning."""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-tui-rust-check.sh"


class ChannelModeTests(unittest.TestCase):
    def test_channel_mode_guards_musl_target_without_duplicate_guard(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        channel_section = src[
            src.index('if [[ "$mode" == channel ]]; then'):src.index('if [[ "$mode" == screen ]]; then')
        ]
        self.assertNotIn("\n  warm_target_guard\n", channel_section)
        self.assertIn('(export CARGO_TARGET_DIR="$channel_musl_target"; warm_target_guard)', channel_section)
        self.assertIn('channel_jobserver_flag="--jobserver-auth=fifo:$channel_jobserver_fifo"', channel_section)
        self.assertIn('step "channel prune targets" channel_prune_targets', channel_section)

    def test_channel_prune_deps_dir_prefix_only_and_exact(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        start = src.index("channel_prune_deps_dir() {")
        end = src.index("\nchannel_prune_targets() {", start)
        func_src = src[start:end]

        with tempfile.TemporaryDirectory() as td:
            deps = Path(td) / "deps"
            deps.mkdir()
            listing = Path(td) / "list.json"

            # Create 12 current units (passes the len(keep) >= 10 safety floor),
            # 2 superseded hashes of active prefixes, and 1 unrelated crate file.
            lines = []
            for i in range(12):
                h = f"{i:016x}"
                f = deps / f"libactive_{i}-{h}.rlib"
                f.write_text("cur")
                lines.append(json.dumps({"reason": "compiler-artifact", "filenames": [str(f)]}))
            listing.write_text("\n".join(lines) + "\n")

            stale_active_1 = deps / "libactive_0-ffffffffffffffff.rlib"
            stale_active_2 = deps / "active_1-eeeeeeeeeeeeeeee.d"
            other_crate = deps / "libunrelated_crate-1111111111111111.rlib"
            stale_active_1.write_text("old")
            stale_active_2.write_text("old")
            other_crate.write_text("other")

            # prefix-only mode: removes stale active_0 / active_1 hashes, preserves unrelated_crate.
            res = subprocess.run(
                ["bash", "-c", func_src + '\nchannel_prune_deps_dir "$1" "$2" prefix-only\n', "x", str(deps), str(listing)],
                capture_output=True, text=True, check=True,
            )
            self.assertIn("deleted 2 stale files", res.stdout)
            self.assertFalse(stale_active_1.exists())
            self.assertFalse(stale_active_2.exists())
            self.assertTrue(other_crate.exists())
            self.assertTrue((deps / f"libactive_0-{0:016x}.rlib").exists())

            # exact mode: also removes unrelated_crate (for exclusive musl target).
            res2 = subprocess.run(
                ["bash", "-c", func_src + '\nchannel_prune_deps_dir "$1" "$2" exact\n', "x", str(deps), str(listing)],
                capture_output=True, text=True, check=True,
            )
            self.assertIn("deleted 1 stale files", res2.stdout)
            self.assertFalse(other_crate.exists())
            self.assertTrue((deps / f"libactive_0-{0:016x}.rlib").exists())

    def test_fifo_jobserver_populates_exact_token_count(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            fifo = Path(td) / "js.fifo"
            os.mkfifo(fifo)
            bash_code = """
set -euo pipefail
fifo="$1"
exec 9<>"$fifo"
python3 -c 'import os, sys; os.write(9, b"+" * int(sys.argv[1]))' 7
got="$(python3 -c 'import os, sys; fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NONBLOCK); data = os.read(fd, 64); os.close(fd); print(len(data))' "$fifo")"
exec 9>&-
printf '%s' "$got"
"""
            out = subprocess.run(
                ["bash", "-c", bash_code, "x", str(fifo)],
                capture_output=True, text=True, check=True,
            ).stdout
            self.assertEqual(out, "7")


if __name__ == "__main__":
    unittest.main()
