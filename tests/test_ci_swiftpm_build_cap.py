"""swiftpm-build-cap.sh bounds a job workspace's .build by size and by the disk's free space (a 228 GB fleet mini, 2026-12-11)."""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CAP = ROOT / "scripts/ci/swiftpm-build-cap.sh"
STEPS = ROOT / "scripts/ci/cmux-next-steps"


class SwiftpmBuildCapTest(unittest.TestCase):
    def run_cap(self, pkg: Path, cap: str, min_free: str) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ, SWIFTPM_BUILD_MIN_FREE_GIB=min_free)
        return subprocess.run(["bash", str(CAP), str(pkg), cap], env=env, text=True, capture_output=True, check=False, stdin=subprocess.DEVNULL)

    def make_pkg(self, root: Path) -> Path:
        pkg = root / "pkg"
        (pkg / ".build" / "debug").mkdir(parents=True)
        (pkg / ".build" / "debug" / "obj.o").write_bytes(b"x" * 4096)
        return pkg

    def test_a_small_build_on_a_roomy_disk_is_kept(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pkg = self.make_pkg(Path(tmp))
            out = self.run_cap(pkg, "18", "0")
            self.assertEqual(out.returncode, 0)
            self.assertTrue((pkg / ".build").is_dir(), out.stdout)
            self.assertIn("under the 18 GiB cap", out.stdout)

    def test_a_build_under_the_cap_goes_when_the_disk_is_under_its_floor(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pkg = self.make_pkg(Path(tmp))
            out = self.run_cap(pkg, "18", "100000000")
            self.assertEqual(out.returncode, 0)
            self.assertFalse((pkg / ".build").exists(), out.stdout)
            self.assertIn("under the 100000000 GiB floor", out.stdout)

    def test_a_build_over_the_size_cap_goes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pkg = self.make_pkg(Path(tmp))
            out = self.run_cap(pkg, "0", "0")
            self.assertEqual(out.returncode, 0)
            self.assertFalse((pkg / ".build").exists(), out.stdout)

    def test_a_symlinked_build_is_never_followed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            real = Path(tmp) / "shared"
            real.mkdir()
            (real / "keep").write_text("x")
            pkg = Path(tmp) / "pkg"
            pkg.mkdir()
            (pkg / ".build").symlink_to(real)
            out = self.run_cap(pkg, "0", "100000000")
            self.assertEqual(out.returncode, 0)
            self.assertTrue((real / "keep").exists())

    def test_every_fleet_step_bounds_its_build_on_exit(self) -> None:
        for name in ("swift-test-fleet-step.sh", "daemon-test-fleet-step.sh"):
            text = (STEPS / name).read_text()
            self.assertRegex(text, r"trap [^\n]*EXIT", name)
            self.assertIn("swiftpm-build-cap.sh", text, name)


if __name__ == "__main__":
    unittest.main()
