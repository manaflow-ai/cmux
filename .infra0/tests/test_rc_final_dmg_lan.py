#!/usr/bin/env python3
"""Deterministic RC DMG handoff fixtures without signing or fleet credentials."""
import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import rc_final_dmg_lan as lan  # noqa: E402


class RCFinalDMGLan(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.source = "a" * 40
        self.variant, self.build = "universal", "1234"
        self.rolling = f"{lan.PREFIX}-{self.variant}.dmg"
        self.immutable = f"{lan.PREFIX}-{self.variant}-{self.build}.dmg"
        self.payload = b"fixture notarized dmg"
        self.digest = hashlib.sha256(self.payload).hexdigest()
        self.producer = self.root / "source"
        self.producer.mkdir()
        for name in (self.rolling, self.immutable):
            (self.producer / name).write_bytes(self.payload)
        self.receipt = self.root / "receipt.json"
        self.dest = self.root / "final-dmg"
        self.store = lan.cache.Store(self.root / "store")
        self.env = {
            "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_REF": "refs/heads/rc/v2.0.0",
            "GITHUB_RUN_ID": "17", "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_JOB": "build-sign-notarize-nightly",
        }
        for module, name, result in (
            (lan.peer, "lan_helper", Path("fixture-helper")),
            (lan.cache, "configured_store", self.store),
            (lan.cache, "configured_existing_store", self.store),
        ):
            patch = mock.patch.object(module, name, return_value=result)
            patch.start()
            self.addCleanup(patch.stop)

    def seed(self, **kwargs):
        return lan.seed(self.producer, self.receipt, self.source, self.variant, self.build,
                        env=self.env | kwargs)

    def restore(self, **kwargs):
        return lan.restore(self.receipt, self.dest, self.source, self.variant, self.build,
                           env=self.env | {"GITHUB_JOB": "verify-final-dmg-nightly"} | kwargs)

    def assert_images(self):
        self.assertEqual(sorted(p.name for p in self.dest.iterdir()),
                         sorted((self.rolling, self.immutable)))
        for name in (self.rolling, self.immutable):
            self.assertEqual((self.dest / name).read_bytes(), self.payload)
            self.assertEqual((self.dest / name).stat().st_nlink, 1)
        self.assertNotEqual((self.dest / self.rolling).stat().st_ino,
                            (self.dest / self.immutable).stat().st_ino)

    def test_single_seed_restores_two_independent_names_from_local_store(self):
        self.assertTrue(self.seed())
        receipt = json.loads(self.receipt.read_text())
        self.assertEqual(receipt["sha256"], self.digest)
        self.assertEqual(receipt["bytes"], len(self.payload))
        with mock.patch.object(lan.peer, "lan_fetch_exact") as fetch:
            self.assertTrue(self.restore())
            fetch.assert_not_called()
        self.assert_images()

    def test_peer_hit_only_transfers_one_image(self):
        self.assertTrue(self.seed())
        receipt = json.loads(self.receipt.read_text())

        def transfer(exact, dest, helper, *, timeout):
            self.assertEqual(exact, lan.identity(receipt))
            self.assertLessEqual(timeout, 60)
            dest.mkdir()
            (dest / lan.cache.ARCHIVE_NAME).write_bytes(self.payload)
            return {"hit": True}

        with mock.patch.object(lan.cache, "configured_existing_store", return_value=None), \
             mock.patch.object(lan.peer, "lan_fetch_exact", side_effect=transfer) as fetch:
            self.assertTrue(self.restore())
            fetch.assert_called_once()
        self.assert_images()

    def test_different_alias_and_extra_dmg_refuse_seed(self):
        rolling = self.producer / self.rolling
        rolling.write_bytes(b"!" * len(self.payload))
        self.assertFalse(self.seed())
        self.assertFalse(self.receipt.exists())
        rolling.write_bytes(self.payload)
        (self.producer / f"{lan.PREFIX}-unexpected.dmg").write_bytes(self.payload)
        self.assertFalse(self.seed())
        self.assertFalse(self.receipt.exists())

    def test_wrong_build_attempt_or_source_never_uses_peer(self):
        self.assertTrue(self.seed())
        original = json.loads(self.receipt.read_text())
        for change in ({"build": "99"}, {"producer_attempt": 2}, {"run_id": 18},
                       {"source_sha": "b" * 40}, {"variant": "arm64"},
                       {"rolling": "../escape"}, {"bytes": True}):
            self.receipt.write_text(json.dumps(original | change))
            with self.subTest(change=change), mock.patch.object(lan.peer, "lan_fetch_exact") as fetch:
                self.assertFalse(self.restore())
                fetch.assert_not_called()
        self.receipt.write_text(json.dumps(original))
        self.assertFalse(self.restore(GITHUB_RUN_ATTEMPT="2"))
        self.assertFalse(self.dest.exists())

    def test_corrupt_peer_leaves_fallback_directory_absent(self):
        self.assertTrue(self.seed())
        def corrupt(exact, dest, helper, *, timeout):
            dest.mkdir()
            (dest / lan.cache.ARCHIVE_NAME).write_bytes(b"!" * len(self.payload))
            return {"hit": True}
        with mock.patch.object(lan.cache, "configured_existing_store", return_value=None), \
             mock.patch.object(lan.peer, "lan_fetch_exact", side_effect=corrupt):
            self.assertFalse(self.restore())
        self.assertFalse(self.dest.exists())

    def test_clone_failure_uses_copy_and_existing_destination_is_preserved(self):
        self.assertTrue(self.seed())
        with mock.patch.object(lan.cache, "_clonefile", return_value=False):
            self.assertTrue(self.restore())
        self.assert_images()
        self.assertFalse(self.restore())
        self.assert_images()


if __name__ == "__main__":
    unittest.main()
