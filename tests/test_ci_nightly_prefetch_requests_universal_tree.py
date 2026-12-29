#!/usr/bin/env python3
"""An RC build asks for its universal cmux-tui tree when the prefetch starts, beside the compile.

RC Intel dry run 49240190172 (2026-12-14, tip d0396eed) failed "Bundle the cmux-tui client": no feat-cmux-next
push builds x86_64, so no tree had the universal client, and the bundle step asked for one only after the
42-minute compile, through a plain (arm64) artifacts dispatch. app-prefetch-pending-cmux-tui.sh start now runs
request-tree-publish.sh (which dispatches cmux-tui-artifacts.yml rc_dry=intel for such a build) at the job's start.
These tests run the real step with a stub background_build.py and a stub request-tree-publish.sh.
"""
from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STEP = ROOT / "scripts/ci/nightly-steps/app-prefetch-pending-cmux-tui.sh"
KEY = "c2c822aa5a41a88ee4090782fcd34ac3b9271a52"
OLD, TIP = "1" * 40, "d0396eed" + "2" * 32


def write_exec(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class PrefetchRequestsUniversalTreeTest(unittest.TestCase):
    def start(self, **extra: str) -> tuple[subprocess.CompletedProcess[str], str]:
        with tempfile.TemporaryDirectory(prefix="prefetch-rc-") as _td:
            tmp = Path(_td)
            work = tmp / "work"
            write_exec(work / "scripts/ci/background_build.py", "import sys\nsys.exit(0)\n")
            write_exec(
                work / "scripts/cmux-next/request-tree-publish.sh",
                '#!/usr/bin/env bash\necho "request $* token=${GH_TOKEN:-} spares=${GH_TOKEN_SPARES:-}" >> "$CALLS"\n',
            )
            (tmp / "runner").mkdir()
            env = {
                **{k: v for k, v in os.environ.items() if not k.startswith(("CMUX_TUI_", "GH_TOKEN"))},
                "CALLS": str(tmp / "calls"),
                "RUNNER_TEMP": str(tmp / "runner"),
                "PREFETCH_GH_TOKEN": "job",
                "GH_TOKEN_SPARES": "pool1 pool2",
                "CMUX_TUI_CLIENT_KEY": KEY,
                "TREE_CANDIDATES": f"{OLD} {TIP}",
                "CMUX_TUI_CLIENT_CACHE": str(tmp / "cache"),
                "NIGHTLY_COMPILE_ARCHS": "arm64 x86_64",
                **extra,
            }
            proc = subprocess.run(["bash", str(STEP), "start"], cwd=work, env=env, text=True, capture_output=True, timeout=60)
            calls = (tmp / "calls").read_text() if (tmp / "calls").exists() else ""
            return proc, calls

    def test_rc_build_requests_the_tip_tree_at_start(self) -> None:
        proc, calls = self.start(TRACK="rc")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(calls.strip(), f"request {KEY} {TIP} token=job spares=pool1 pool2", proc.stderr)

    def test_arm64_nightly_requests_nothing(self) -> None:
        proc, calls = self.start(TRACK="nightly-next", NIGHTLY_COMPILE_ARCHS="arm64")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(calls, "", "an arm64 build waits for the push's tree; it asks for nothing here")

    def test_rc_build_without_candidates_requests_nothing(self) -> None:
        proc, calls = self.start(TRACK="rc", TREE_CANDIDATES="")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(calls, "", "no build commit to name; the bundle step asks itself")


if __name__ == "__main__":
    unittest.main()
