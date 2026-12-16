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
    def pool_dir(self, home: Path, namespace: str, job: str = "") -> Path:
        env = {
            **os.environ,
            "HOME": str(home),
            "RUNNER_NAME": RUNNER,
            "MACHINE_CHANNEL_WARM_POOL_NAMESPACE": namespace,
            "MACHINE_CHANNEL_WARM_POOL_JOB": job,
        }
        result = subprocess.run(
            ["bash", str(SCRIPT), "pool-dir", TRIPLE],
            env=env,
            check=True,
            capture_output=True,
            text=True, stdin=subprocess.DEVNULL, timeout=300)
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

    def test_concurrent_jobs_get_private_targets_and_reuse_their_seed_slot(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            first = self.pool_dir(home, "fat", "run-1")
            second = self.pool_dir(home, "fat", "run-2")
            self.assertNotEqual(first, second)
            self.assertEqual(first.parent, second.parent)
            self.assertEqual(self.pool_dir(home, "fat", "run-1"), first)

    def test_private_job_probes_the_shared_seed(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            disk = self.pool_dir(home, "fat", "run-1")
            seed = disk.parent.parent / "target"
            seed.mkdir(parents=True)
            (seed / ".machine-channel-warm-source").write_text("a" * 40)
            (seed / ".machine-channel-warm-toolchain").write_text("stamp")
            env = {
                **os.environ,
                "HOME": str(home),
                "RUNNER_NAME": RUNNER,
                "MACHINE_CHANNEL_WARM_POOL_NAMESPACE": "fat",
                "MACHINE_CHANNEL_WARM_POOL_JOB": "run-1",
                "MACHINE_CHANNEL_WARM_TOOLCHAIN": "stamp",
            }
            result = subprocess.run(
                ["bash", str(SCRIPT), "probe", str(disk), TRIPLE],
                env=env,
                check=True,
                capture_output=True,
                text=True, stdin=subprocess.DEVNULL, timeout=300)
            self.assertEqual(result.stdout.strip(), "hit")


if __name__ == "__main__":
    unittest.main()
