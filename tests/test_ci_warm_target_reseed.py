#!/usr/bin/env python3
"""A missed persistent target must recover after a dependency-cache fallback restore."""

from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
TRIPLE = "x86_64-unknown-linux-musl"


class PoolReseed(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"
        self.script = self.repo / "scripts/ci/machine-channel-warm-target.sh"
        self.script.parent.mkdir(parents=True)
        shutil.copyfile(ROOT / "scripts/ci/machine-channel-warm-target.sh", self.script)
        (self.repo / "cmux-tui").mkdir()
        # The test exercises restore/record/probe; source scanning and pruning have their own tests.
        (self.repo / "scripts/blacksmith-testbox-source-mtimes.py").write_text("")
        (self.repo / "scripts/blacksmith-testbox-target-prune.sh").write_text("exit 0\n")
        (self.script.parent / "timeout.sh").write_text('shift; exec "$@"\n')
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for name, text in {"mountpoint": "exit 1\n", "git": "printf '%040d\\n' 1\n"}.items():
            command = bin_dir / name
            command.write_text("#!/bin/sh\n" + text)
            command.chmod(0o755)
        home = self.root / "home"
        self.env = {**os.environ, "HOME": str(home), "CARGO_HOME": str(home / ".cargo"),
                    "RUNNER_NAME": "cmux-runner-pool-reseed-1", "RUNNER_TEMP": str(self.root),
                    "MACHINE_CHANNEL_WARM_TOOLCHAIN": "new-stamp",
                    "MACHINE_CHANNEL_WARM_POOL_MIN_FREE_BYTES": "0",
                    "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"]}
        self.disk = Path(self.run_warm("pool-dir", TRIPLE).strip())
        self.target = self.disk / "target"
        self.checkout = self.repo / "cmux-tui/target"

    def run_warm(self, command, *args):
        return subprocess.check_output(["bash", str(self.script), command, *map(str, args)],
                                       env=self.env, text=True, stderr=subprocess.STDOUT,
                                       stdin=subprocess.DEVNULL, timeout=120)

    def warm(self, command):
        return self.run_warm(command, self.disk, TRIPLE)

    def seed(self, *, recorded, exact):
        self.target.mkdir(parents=True)
        (self.target / "old-object").write_text("old output")
        (self.target / ".machine-channel-warm-toolchain").write_text("old-stamp" if recorded else "new-stamp")
        if recorded:
            (self.target / ".machine-channel-warm-source").write_text("a" * 40)
        self.assertEqual(self.warm("probe").strip(), "miss")
        self.checkout.mkdir()
        dep = self.checkout / TRIPLE / "release/deps/restored-dependency"
        dep.parent.mkdir(parents=True)
        dep.write_text("fallback output")
        self.env["MACHINE_CHANNEL_WARM_SEED_EXACT"] = str(exact).lower()

    def test_exact_fallback_replaces_old_and_interrupted_trees_then_warms(self):
        self.seed(recorded=True, exact=True)
        self.assertIn("seeded", self.warm("restore"))
        self.assertTrue(self.checkout.is_symlink())
        self.assertFalse((self.target / "old-object").exists())
        self.assertEqual((self.target / TRIPLE / "release/deps/restored-dependency").read_text(), "fallback output")
        self.assertIn("recorded", self.warm("record"))
        self.assertEqual(self.warm("probe").strip(), "hit")

    def test_fallback_recovers_a_same_stamp_tree_that_never_recorded(self):
        self.seed(recorded=False, exact=True)
        self.warm("restore")
        self.assertTrue(self.checkout.is_symlink())
        self.assertFalse((self.target / "old-object").exists())
        self.assertTrue((self.target / TRIPLE / "release/deps/restored-dependency").is_file())
        self.warm("record")
        self.assertEqual(self.warm("probe").strip(), "hit")

    def test_prefix_fallback_drops_unknown_toolchain_output_and_still_records(self):
        self.seed(recorded=True, exact=False)
        self.assertIn("toolchain changed", self.warm("restore"))
        self.assertTrue(self.checkout.is_symlink())
        self.assertFalse((self.target / TRIPLE / "release/deps/restored-dependency").exists())
        self.assertFalse((self.target / "old-object").exists())
        output = self.target / TRIPLE / "release/new-build-output"
        output.parent.mkdir(parents=True)
        output.write_text("built now")
        self.warm("record")
        self.assertEqual(self.warm("probe").strip(), "hit")


if __name__ == "__main__":
    unittest.main()
