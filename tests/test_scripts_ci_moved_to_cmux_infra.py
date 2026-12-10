#!/usr/bin/env python3
"""Retired by RFD 0284 step 3: cmux no longer keeps a pinned copy of cmux-infra's scripts/ci, so there is no manifest
or pin for this guard to judge. Each CI job lays scripts/ci from ci-stable (.github/workflows/ci-infra-overlay.yml).

This file stays only because cmux-infra's scripts/ci/fast_gate_static_checks.py (at ci-stable) still runs it by path;
delete it once that call leaves ci-stable."""
import unittest


class CopyGuardRetiredTest(unittest.TestCase):
    def test_no_pinned_copy_remains(self) -> None:
        from pathlib import Path
        root = Path(__file__).resolve().parents[1]
        for name in ("ci-infra.pin", "ci-infra.manifest"):
            self.assertFalse((root / ".github" / name).exists(), f".github/{name} is back: RFD 0284 removed it")


if __name__ == "__main__":
    unittest.main()
