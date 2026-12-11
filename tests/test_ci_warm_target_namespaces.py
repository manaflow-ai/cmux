"""Persistent Cargo warm targets stay isolated across concurrent build namespaces.

The workflow can reuse an incremental target only after assigning a build namespace. Two
concurrent runs on the same pool slot and target triple must never point Cargo at the
same directory, while a later run in the same namespace must recover that directory.
"""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/machine-channel-warm-target.sh"
TRIPLE = "x86_64-unknown-linux-musl"
RUNNER = "cmux-runner-pool-namespace-test"


class WarmTargetNamespaces(unittest.TestCase):
    def pool_dir(self, home: Path, namespace: str) -> Path:
        env = {
            **os.environ,
            "HOME": str(home),
            "RUNNER_NAME": RUNNER,
            "MACHINE_CHANNEL_WARM_POOL_NAMESPACE": namespace,
        }
        result = subprocess.run(
            ["bash", str(SCRIPT), "pool-dir", TRIPLE],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        )
        return Path(result.stdout.strip())

    def test_concurrent_namespaces_get_distinct_incremental_targets(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            first = self.pool_dir(home, "run-a")
            second = self.pool_dir(home, "run-b")
            self.assertNotEqual(first, second)
            self.assertEqual(first.name, second.name)
            self.assertNotEqual(first.parent.parent, second.parent.parent)
            self.assertEqual(self.pool_dir(home, "run-a"), first)


if __name__ == "__main__":
    unittest.main()
