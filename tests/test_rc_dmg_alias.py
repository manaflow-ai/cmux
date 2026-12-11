"""Synthetic RC handoff; publication still verifies the exact bytes and names."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/nightly/rc-dmg-alias.sh"
VERIFY = ROOT / "scripts/ci/nightly-steps/publish-require-tested-digest.sh"


class RcDMGAliasTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.dest = self.root / "nightly-out"
        self.dest.mkdir()
        self.alias = self.dest / "cmux-rc-macos-universal.dmg"
        self.canonical = self.dest / "cmux-rc-macos-universal-123.dmg"
        self.data = b"synthetic signed disk image"
        self.canonical.write_bytes(self.data)
        self.out = self.root / "outputs"

    def call(self, mode, build="123"):
        return subprocess.run(
            ["bash", str(SCRIPT), mode, "nightly-out", "cmux-rc-macos", "universal", build],
            env={**os.environ, "GITHUB_OUTPUT": str(self.out)},
            cwd=self.root, capture_output=True, text=True, timeout=10,
        )

    def test_producer_requires_byte_equality_before_exclusion(self):
        self.alias.write_bytes(b"wrong")
        self.assertNotEqual(self.call("check").returncode, 0)
        self.assertFalse(self.out.exists())
        self.alias.write_bytes(self.data)
        self.assertEqual(self.call("check").returncode, 0)
        self.assertEqual(self.out.read_text(), f"exclude=!nightly-out/{self.alias.name}\n")

    def test_canonical_only_transport_preserves_both_names_and_digest_gate(self):
        archive = self.root / "handoff.zip"
        with zipfile.ZipFile(archive, "w") as z:
            z.write(self.canonical, self.canonical.name)
        self.canonical.unlink()
        with zipfile.ZipFile(archive) as z:
            z.extractall(self.dest)
        self.assertEqual(self.call("restore").returncode, 0)
        self.assertEqual(self.alias.stat().st_ino, self.canonical.stat().st_ino)
        receipt = self.root / "tested"
        receipt.mkdir()
        digest = hashlib.sha256(self.data).hexdigest()
        (receipt / "tested-universal.sha256").write_text(
            "".join(f"{digest}  {p.name}\n" for p in (self.alias, self.canonical))
        )
        def verify():
            return subprocess.run(["bash", str(VERIFY)], cwd=self.root,
                                  env={**os.environ, "RUNNER_TEMP": str(self.root)},
                                  capture_output=True, timeout=10).returncode
        self.assertEqual(verify(), 0)
        self.canonical.write_bytes(b"tampered")
        self.assertNotEqual(verify(), 0)

    def test_legacy_alias_is_preserved_for_digest_gate(self):
        self.alias.write_bytes(b"legacy")
        self.assertEqual(self.call("restore").returncode, 0)
        self.assertEqual(self.alias.read_bytes(), b"legacy")

    def test_wrong_build_and_symlinks_are_rejected(self):
        self.assertNotEqual(self.call("restore", "124").returncode, 0)
        self.assertNotEqual(self.call("restore", "../123").returncode, 0)
        self.canonical.rename(self.dest / "other.dmg")
        self.canonical.symlink_to("other.dmg")
        self.assertNotEqual(self.call("restore").returncode, 0)
        self.assertFalse(self.alias.exists())


if __name__ == "__main__":
    unittest.main()
