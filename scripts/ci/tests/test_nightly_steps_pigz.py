#!/usr/bin/env python3
"""Hermetic tests verifying nightly-steps app/dSYM archive scripts use pigz -1 / pigz -dc with gzip fallback."""

import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[3]
STEPS = ROOT / "scripts/ci/nightly-steps"

PACK_SCRIPTS = (
    "app-archive-unsigned.sh",
    "dsyms-keep-on-r2.sh",
    "legacy-identity-sign-keep-pending.sh",
    "live-code-variant.sh",
    "prepare-package-app.sh",
)

UNPACK_SCRIPTS = (
    "inline-17-restore-signed-app.sh",
    "legacy-identity-prepare-dmg.sh",
    "legacy-identity-sign-download-pending.sh",
    "legacy-pool-prepare.sh",
    "live-code-variant.sh",
    "prepare-restore-unsigned-products.sh",
    "recover-continue-pending-notarization.sh",
    "sign-restore-prepared-app.sh",
    "signer-app-prepare.sh",
)


class NightlyStepsPigzTests(unittest.TestCase):
    def test_pack_scripts_prefer_pigz_level_1_with_fast_gzip_fallback(self) -> None:
        for name in PACK_SCRIPTS:
            src = (STEPS / name).read_text(encoding="utf-8")
            with self.subTest(script=name):
                self.assertIn("command -v pigz", src)
                self.assertIn("pigz -1", src)
                self.assertTrue("GZIP=-1 tar" in src or "gzip -1" in src, name)

    def test_unpack_scripts_prefer_pigz_decompress_with_tar_fallback(self) -> None:
        for name in UNPACK_SCRIPTS:
            src = (STEPS / name).read_text(encoding="utf-8")
            with self.subTest(script=name):
                self.assertIn("command -v pigz", src)
                self.assertIn("pigz -dc", src)
                self.assertIn("-xzf", src)

    def test_legacy_keep_pending_packs_with_pigz_and_falls_back_to_gzip(self) -> None:
        script = STEPS / "legacy-identity-sign-keep-pending.sh"
        for with_pigz in (True, False):
            with self.subTest(with_pigz=with_pigz), tempfile.TemporaryDirectory() as td:
                root = Path(td)
                app_dir = root / "legacy-app/cmux NIGHTLY.app/Contents"
                app_dir.mkdir(parents=True)
                (app_dir / "Info.plist").write_text("ok", encoding="utf-8")
                (root / "legacy-out").mkdir()
                (root / "legacy-out/release.dmg").write_bytes(b"dmg")
                runner_tmp = root / "runner-tmp"
                runner_tmp.mkdir()
                (runner_tmp / "legacy.notarization.state").write_text("submission_id=abc-123\n", encoding="utf-8")

                bindir = root / "bin"
                bindir.mkdir()
                pigz_log = root / "pigz.log"
                if with_pigz:
                    pigz = bindir / "pigz"
                    pigz.write_text(
                        f"#!/usr/bin/env bash\necho \"$*\" >> {str(pigz_log)!r}\nexec gzip \"$@\"\n",
                        encoding="utf-8",
                    )
                    pigz.chmod(0o755)
                    path_env = f"{bindir}:{os.environ.get('PATH', '/usr/bin:/bin')}"
                else:
                    for tool in ("bash", "mkdir", "tar", "gzip", "cp", "sed", "grep", "date", "mv"):
                        found = subprocess.run(["which", tool], capture_output=True, text=True).stdout.strip()
                        if found:
                            (bindir / tool).symlink_to(found)
                    path_env = str(bindir)

                res = subprocess.run(
                    ["bash", str(script)],
                    cwd=root,
                    env={
                        "PATH": path_env,
                        "HOME": str(root),
                        "RUNNER_TEMP": str(runner_tmp),
                        "NIGHTLY_BUILD": "42",
                    },
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                archive = root / "pending/app.tar.gz"
                self.assertTrue(archive.is_file())
                with tarfile.open(archive, "r:gz") as tf:
                    names = tf.getnames()
                self.assertIn("cmux NIGHTLY.app/Contents/Info.plist", names)
                if with_pigz:
                    self.assertIn("-1", pigz_log.read_text(encoding="utf-8"))
                else:
                    self.assertFalse(pigz_log.exists())


if __name__ == "__main__":
    unittest.main()
