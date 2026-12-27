#!/usr/bin/env python3
"""Strict signed RPM repository pointer and offline cache checks."""

import hashlib
import importlib.util
import json
import pathlib
import shutil
import tempfile
import unittest
from unittest import mock


ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("cmux_repo_sync", ROOT / "scripts/ci/cmux-repo-sync.py")
sync = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sync)


def entry(path, data):
    return {"path": path, "sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}


class Fixture(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp(prefix="cmux-repo-sync-test-"))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.channel = "feat-cmux-next"
        self.base = f"https://files.cmux.com/linux/rpm/{self.channel}/"
        self.primary = b"primary metadata\n"
        self.filelists = b"filelists metadata\n"
        self.repomd = (
            b"<?xml version='1.0' encoding='UTF-8'?>"
            b"<repomd xmlns='http://linux.duke.edu/metadata/repo'>"
            b"<data type='primary'><checksum type='sha256'>" + hashlib.sha256(self.primary).hexdigest().encode() +
            b"</checksum><location href='repodata/primary.xml.gz'/></data>"
            b"<data type='filelists'><checksum type='sha256'>" + hashlib.sha256(self.filelists).hexdigest().encode() +
            b"</checksum><location href='repodata/filelists.xml.gz'/></data>"
            b"</repomd>"
        )
        self.payload = self.make_payload(12345678901234)
        self.objects = {
            self.base + "repodata/repomd.xml": self.repomd,
            self.base + "repodata/primary.xml.gz": self.primary,
            self.base + "repodata/filelists.xml.gz": self.filelists,
        }

    def make_payload(self, sequence, expires=2_000_000_000):
        return {
            "schema": 1,
            "purpose": sync.PURPOSE,
            "channel": self.channel,
            "sequence": sequence,
            "expires_at": expires,
            "repository": {
                "base_url": self.base,
                "repomd": {"path": "repodata/repomd.xml", **entry("repodata/repomd.xml", self.repomd)},
                "metadata": {
                    "primary": entry("repodata/primary.xml.gz", self.primary),
                    "filelists": entry("repodata/filelists.xml.gz", self.filelists),
                },
            },
        }

    def download(self, url, limit):
        self.assertIn(url, self.objects)
        data = self.objects[url]
        self.assertLessEqual(len(data), limit)
        return data

    def signed(self, path, keys, channel, allow_expired):
        return json.loads(pathlib.Path(path).read_text())

    def cache(self):
        return self.tmp / "cache"

    def write_pointer(self, value=None):
        path = self.tmp / "pointer.json"
        path.write_text(json.dumps(value or self.payload))
        return path


class Validation(Fixture):
    def test_channel_expiry_and_sequence_are_strict(self):
        for mutation, message in (
            (lambda p: p.update(channel="stable"), "channel"),
            (lambda p: p.update(expires_at=100), "expired"),
            (lambda p: p.update(sequence=123), "sequence"),
        ):
            payload = self.make_payload(12345678901234)
            mutation(payload)
            with self.assertRaises(sync.SyncError) as error:
                sync.validate_payload(payload, self.channel, now=200)
            self.assertIn(message, str(error.exception))

    def test_repository_paths_must_be_inside_the_channel_repodata(self):
        payload = self.make_payload(12345678901234)
        payload["repository"]["metadata"]["primary"]["path"] = "../evil"
        with self.assertRaises(sync.SyncError):
            sync.validate_payload(payload, self.channel, now=100)

    def test_repomd_and_metadata_hashes_must_agree(self):
        payload = self.make_payload(12345678901234)
        payload["repository"]["metadata"]["primary"]["sha256"] = "0" * 64
        parts = sync.validate_payload(payload, self.channel, now=100)
        with self.assertRaises(sync.SyncError) as error:
            sync._parse_repomd(self.repomd, self.base, parts["metadata"])
        self.assertIn("differs from repomd.xml", str(error.exception))


class SyncAndCheck(Fixture):
    def patch_signature(self):
        return mock.patch.object(sync, "_load_signed", side_effect=self.signed)

    def test_full_sync_downloads_every_metadata_file_and_installs_atomically(self):
        pointer_file = self.write_pointer()
        cache = self.tmp / "missing-parent" / "cache"
        with self.patch_signature():
            sync.sync_repo(self.channel, "unused", cache, pointer_file, now=100,
                           downloader=self.download)
        self.assertEqual((cache / "repodata/repomd.xml").read_bytes(), self.repomd)
        self.assertEqual((cache / "repodata/primary.xml.gz").read_bytes(), self.primary)
        self.assertEqual((cache / "repodata/filelists.xml.gz").read_bytes(), self.filelists)
        self.assertTrue((cache / "pointer.json").is_file())

    def test_offline_check_reads_the_cache_without_downloading(self):
        pointer_file = self.write_pointer()
        with self.patch_signature():
            sync.sync_repo(self.channel, "unused", self.cache(), pointer_file, now=100,
                           downloader=self.download)
            with mock.patch.object(sync, "_download", side_effect=AssertionError("network")):
                sync.check_repo(self.channel, "unused", self.cache(), now=100, offline=True,
                                downloader=self.download)

    def test_bad_metadata_removes_the_cache_and_reports_next(self):
        pointer_file = self.write_pointer()
        self.objects[self.base + "repodata/filelists.xml.gz"] = b"tampered"
        with self.patch_signature(), self.assertRaises(sync.SyncError):
            sync.sync_repo(self.channel, "unused", self.cache(), pointer_file, now=100,
                           downloader=self.download)
        self.assertFalse(self.cache().exists())
        with mock.patch.object(sync, "sync_repo", side_effect=sync.SyncError("expired")):
            result = sync.main(["--channel", self.channel, "--keys", "unused", "--cache", str(self.cache()),
                                "--pointer", str(pointer_file)])
        self.assertEqual(result, 1)

    def test_lower_sequence_is_rejected_and_cache_is_removed(self):
        pointer_file = self.write_pointer()
        with self.patch_signature():
            sync.sync_repo(self.channel, "unused", self.cache(), pointer_file, now=100,
                           downloader=self.download)
            older = self.make_payload(12345678901233)
            old_pointer = self.tmp / "old.json"
            old_pointer.write_text(json.dumps(older))
            with self.assertRaises(sync.SyncError) as error:
                sync.sync_repo(self.channel, "unused", self.cache(), old_pointer, now=100,
                               downloader=self.download)
        self.assertIn("older than cached", str(error.exception))
        self.assertFalse(self.cache().exists())


if __name__ == "__main__":
    unittest.main()
