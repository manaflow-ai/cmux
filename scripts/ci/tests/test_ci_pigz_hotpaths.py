#!/usr/bin/env python3
"""Hermetic tests for pigz -1 / pigz -dc fast-path + fallback across CI archive hotpaths."""

from __future__ import annotations

import os
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]

PACK_SCRIPTS = (
    "scripts/ci/ios-sim-pool.sh",
    "scripts/ci/ios-sim-linux-test.sh",
    "scripts/ci/signed-app-checks.sh",
    "scripts/ci/archive-recovery-app.sh",
    "scripts/ci/cmux-next-steps/cmux-scheme-compile-crash-ends-the-app.sh",
    "scripts/ci/web-perf-bootstrap.sh",
)

UNPACK_SCRIPTS = (
    "scripts/ci/ios-sim-pool.sh",
    "scripts/ci/ios-sim-linux-test.sh",
    "scripts/ci/restore-app-host-test-product.sh",
    "scripts/ci/cmux-next-steps/cmux-scheme-compile-crash-ends-the-app.sh",
    "scripts/ci/ensure-swift.sh",
    "scripts/ci/toolchain-r2.sh",
    "scripts/ci/ensure-openssl-pq.sh",
)


class CiPigzHotpathsTests(unittest.TestCase):
    def test_pack_scripts_use_pigz_fast_level_with_gzip_fallback(self) -> None:
        for rel in PACK_SCRIPTS:
            src = (ROOT / rel).read_text(encoding="utf-8")
            self.assertIn("pigz -1", src, rel)
            self.assertIn("GZIP=-1", src, rel)

    def test_unpack_scripts_use_pigz_dc_with_tar_fallback(self) -> None:
        for rel in UNPACK_SCRIPTS:
            src = (ROOT / rel).read_text(encoding="utf-8")
            self.assertIn("pigz -dc", src, rel)
            self.assertIn("-xzf", src, rel)

    def test_archive_recovery_app_round_trips_with_and_without_pigz(self) -> None:
        script = ROOT / "scripts/ci/archive-recovery-app.sh"
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = root / "cmux NIGHTLY.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/MacOS/cmux").write_text("binary-payload\n", encoding="utf-8")

            # Case 1: stub pigz that invokes gzip -1 and records that pigz was selected.
            fake_bin = root / "bin-with-pigz"
            fake_bin.mkdir()
            marker = root / "pigz-used"
            pigz_stub = fake_bin / "pigz"
            pigz_stub.write_text(
                f"#!/usr/bin/env bash\necho \"$*\" > {marker}\nexec gzip \"$@\"\n",
                encoding="utf-8",
            )
            pigz_stub.chmod(0o755)
            env_with = os.environ.copy()
            env_with["PATH"] = f"{fake_bin}:{env_with.get('PATH', '')}"
            arch1 = root / "with-pigz.tar.gz"
            subprocess.run(["bash", str(script), str(app), str(arch1)], env=env_with, check=True)
            self.assertEqual(marker.read_text(encoding="utf-8").strip(), "-1")
            with tarfile.open(arch1, "r:gz") as tf:
                names = tf.getnames()
            self.assertIn("cmux NIGHTLY.app/Contents/MacOS/cmux", names)
            self.assertFalse([n for n in names if Path(n).name.startswith("._")], names)

            # Case 2: PATH without pigz falls back to GZIP=-1 tar -czf.
            no_pigz_bin = root / "bin-no-pigz"
            no_pigz_bin.mkdir()
            for tool in ("bash", "tar", "gzip", "dirname", "basename", "rm"):
                found = shutil.which(tool)
                if found:
                    os.symlink(found, no_pigz_bin / tool)
            env_without = {"PATH": str(no_pigz_bin), "HOME": str(root)}
            arch2 = root / "without-pigz.tar.gz"
            subprocess.run(["bash", str(script), str(app), str(arch2)], env=env_without, check=True)
            with tarfile.open(arch2, "r:gz") as tf:
                names2 = tf.getnames()
            self.assertIn("cmux NIGHTLY.app/Contents/MacOS/cmux", names2)


if __name__ == "__main__":
    unittest.main()
