#!/usr/bin/env python3
"""Deterministic raw RC handoff tests; no live fleet, signing or credentials."""
import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import rc_signed_app_lan as lan  # noqa: E402


class RCSignedAppLan(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.handoff = self.root / "source"
        self.handoff.mkdir()
        self.payload = b"fixture signed-app archive bytes"
        self.digest = hashlib.sha256(self.payload).hexdigest()
        (self.handoff / lan.ARCHIVE).write_bytes(self.payload)
        (self.handoff / lan.SIDECAR).write_text(self.digest + "  " + lan.ARCHIVE + "\n")
        self.receipt = self.root / "receipt.json"
        self.dest = self.root / "destination"
        self.source = "a" * 40
        self.store = lan.cache.Store(self.root / "store")
        self.env = {
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "GITHUB_REF": "refs/heads/rc-dry/fixture",
            "GITHUB_RUN_ID": "17", "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_JOB": "build-sign-notarize-nightly",
        }
        for target, value in (("lan_helper", Path("fixture-helper")),):
            patch = mock.patch.object(lan.peer, target, return_value=value)
            patch.start()
            self.addCleanup(patch.stop)
        for target in ("configured_store", "configured_existing_store"):
            patch = mock.patch.object(lan.cache, target, return_value=self.store)
            patch.start()
            self.addCleanup(patch.stop)

    def seed(self, **kwargs):
        return lan.seed(self.handoff, self.receipt, self.source, "arm64", env=self.env | kwargs)

    def restore(self, **kwargs):
        return lan.restore(self.receipt, self.dest, self.source, "arm64",
                           env=self.env | {"GITHUB_JOB": "verify-signed-nightly"} | kwargs)

    def test_producer_seeds_original_archive_and_same_attempt_uses_it_without_network(self):
        self.assertTrue(self.seed())
        receipt = json.loads(self.receipt.read_text())
        self.assertEqual(receipt["sha256"], self.digest)
        self.assertEqual(receipt["bytes"], len(self.payload))
        with mock.patch.object(lan.peer, "lan_fetch_exact") as fetch:
            self.assertTrue(self.restore())
            fetch.assert_not_called()
        self.assertEqual((self.dest / lan.ARCHIVE).read_bytes(), self.payload)
        self.assertEqual((self.dest / lan.SIDECAR).read_text(), self.digest + "  " + lan.ARCHIVE + "\n")
        self.assertNotEqual((self.dest / lan.ARCHIVE).stat().st_ino,
                            (self.handoff / lan.ARCHIVE).stat().st_ino)

    def test_previous_attempt_receipt_never_replaces_a_new_signed_artifact(self):
        # Attempt 1 seeded a receipt. A full rerun can sign and upload a
        # different archive for the same source while its optional LAN seed
        # fails. The old receipt must fail before any local or peer read.
        self.assertTrue(self.seed())
        with mock.patch.object(lan.cache, "configured_existing_store") as local, \
             mock.patch.object(lan.peer, "lan_fetch_exact") as fetch:
            self.assertFalse(self.restore(GITHUB_RUN_ATTEMPT="2"))
            local.assert_not_called()
            fetch.assert_not_called()
        self.assertFalse(self.dest.exists())

    def test_fresh_second_attempt_receipt_can_use_the_cache(self):
        self.assertTrue(self.seed(GITHUB_RUN_ATTEMPT="2"))
        self.assertTrue(self.restore(GITHUB_RUN_ATTEMPT="2"))
        self.assertEqual((self.dest / lan.ARCHIVE).read_bytes(), self.payload)

    def test_peer_hit_matches_exact_producer_identity_and_bytes(self):
        self.assertTrue(self.seed())
        receipt = json.loads(self.receipt.read_text())
        def transfer(exact, dest, helper, *, timeout):
            self.assertEqual(exact, lan.identity(receipt))
            self.assertLessEqual(timeout, 60)
            dest.mkdir()
            (dest / lan.cache.ARCHIVE_NAME).write_bytes(self.payload)
            return {"hit": True}
        with mock.patch.object(lan.cache, "configured_existing_store", return_value=None), \
             mock.patch.object(lan.peer, "lan_fetch_exact", side_effect=transfer):
            self.assertTrue(self.restore())
        self.assertEqual((self.dest / lan.ARCHIVE).read_bytes(), self.payload)

    def test_bad_peer_bytes_leave_fallback_destination_absent(self):
        self.assertTrue(self.seed())
        def corrupt(exact, dest, helper, *, timeout):
            dest.mkdir()
            (dest / lan.cache.ARCHIVE_NAME).write_bytes(b"x" * len(self.payload))
            return {"hit": True}
        with mock.patch.object(lan.cache, "configured_existing_store", return_value=None), \
             mock.patch.object(lan.peer, "lan_fetch_exact", side_effect=corrupt):
            self.assertFalse(self.restore())
        self.assertFalse(self.dest.exists())

    def test_wrong_receipt_identity_refuses_before_peer(self):
        self.assertTrue(self.seed())
        original = json.loads(self.receipt.read_text())
        for changes in (
            {"run_id": 18}, {"variant": "x86_64"}, {"source_sha": "b" * 40},
            {"repository": "other/repo"}, {"producer_attempt": 2}, {"bytes": True},
            {"sha256": "invalid"}, {"archive": "../escape"}, {"schema": True},
        ):
            with self.subTest(changes=changes):
                self.receipt.write_text(json.dumps(original | changes))
                with mock.patch.object(lan.peer, "lan_fetch_exact") as fetch:
                    self.assertFalse(self.restore())
                    fetch.assert_not_called()
                self.assertFalse(self.dest.exists())

    def test_bad_producer_sidecar_does_not_emit_receipt(self):
        (self.handoff / lan.SIDECAR).write_text("0" * 64 + "  " + lan.ARCHIVE + "\n")
        self.assertFalse(self.seed())
        self.assertFalse(self.receipt.exists())

    def test_existing_destination_is_never_overwritten(self):
        self.assertTrue(self.seed())
        self.dest.mkdir()
        (self.dest / "other").write_bytes(b"keep")
        self.assertFalse(self.restore())
        self.assertEqual((self.dest / "other").read_bytes(), b"keep")

    def test_no_helper_and_wrong_job_fail_closed(self):
        with mock.patch.object(lan.peer, "lan_helper", return_value=None):
            self.assertFalse(self.seed())
        self.assertFalse(self.seed(GITHUB_JOB="other"))
        self.assertFalse(self.receipt.exists())


if __name__ == "__main__":
    unittest.main()
