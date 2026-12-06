#!/usr/bin/env python3
"""scripts/ci/check_pq_libraries.py: pinned PQ libraries stay above their floors,
rustls across workspaces enables aws-lc-rs + prefer-post-quantum, and iroh/noq do
not regress to classical ring."""

from __future__ import annotations

import importlib.util
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/ci/check_pq_libraries.py"
spec = importlib.util.spec_from_file_location("check_pq_libraries", SCRIPT)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class PqLibrariesTest(unittest.TestCase):
    def test_the_tree_passes_without_stale_classical_ring_warning(self) -> None:
        result = subprocess.run([sys.executable, str(SCRIPT)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(
            "classical-only until it moves to the aws-lc-rs provider",
            result.stdout + result.stderr,
        )

    def test_detects_iroh_tls_ring_and_missing_prefer_post_quantum(self) -> None:
        self.assertTrue(hasattr(check, "manifest_tls_problems"), "check_pq_libraries must audit manifests")
        bad_iroh = (
            'rustls = { version = "0.23", features = ["aws_lc_rs", "prefer-post-quantum"] }\n'
            'iroh = { version = "1.0.3", features = ["tls-ring", "platform-verifier"] }\n'
        )
        self.assertTrue(check.manifest_tls_problems("cmux-tui/Cargo.toml", bad_iroh))
        missing_pq = 'rustls = { version = "0.23", features = ["aws_lc_rs", "std"] }\n'
        self.assertTrue(check.manifest_tls_problems("cmux-tui/Cargo.toml", missing_pq))
        good = (
            'rustls = { version = "0.23", features = ["aws_lc_rs", "prefer-post-quantum", "std"] }\n'
            'iroh = { version = "1.0.3", features = ["tls-aws-lc-rs", "platform-verifier"] }\n'
        )
        self.assertEqual(check.manifest_tls_problems("cmux-tui/Cargo.toml", good), [])


if __name__ == "__main__":
    unittest.main()
