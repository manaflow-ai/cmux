#!/usr/bin/env python3
"""A source cache kept between runs (nightly-next's trusted worker) recovers from
an interrupted git checkout and never serves another revision with the same
seven-character prefix."""

import hashlib
import io
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import tomllib
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fetch_crates


def git(*args: str) -> str:
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
                          check=True, capture_output=True, text=True).stdout.strip()


class FetchGitKeptCache(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.repo = self.root / "dep"
        git("init", "-q", str(self.repo))
        (self.repo / "LICENSE").write_text("one\n")
        git("-C", str(self.repo), "add", "-A")
        git("-C", str(self.repo), "commit", "-q", "-m", "one")
        git("-C", str(self.repo), "config", "uploadpack.allowReachableSHA1InWant", "true")
        self.rev = git("-C", str(self.repo), "rev-parse", "HEAD")
        self.source = f"git+file://{self.repo}#{self.rev}"
        self.cache = self.root / "cache"
        env = mock.patch.dict(os.environ, {"CMUX_SOURCE_CACHE_URL": ""})
        env.start()
        self.addCleanup(env.stop)

    def test_interrupted_checkout_is_started_over(self):
        dest, _, _ = fetch_crates.git_dir(self.cache, self.source)
        partial = dest.with_name(dest.name + ".partial")
        (partial / ".git").mkdir(parents=True)
        (partial / ".git/index.lock").write_text("")
        fetch_crates.fetch_git(self.cache, self.source)
        self.assertEqual((dest / "LICENSE").read_text(), "one\n")
        self.assertFalse(partial.exists())

    def test_a_kept_checkout_of_another_revision_is_replaced(self):
        dest, _, _ = fetch_crates.git_dir(self.cache, self.source)
        dest.mkdir(parents=True)
        git("init", "-q", str(dest))
        (dest / "LICENSE").write_text("other\n")
        git("-C", str(dest), "add", "-A")
        git("-C", str(dest), "commit", "-q", "-m", "other")
        fetch_crates.fetch_git(self.cache, self.source)
        self.assertEqual(git("-C", str(dest), "rev-parse", "HEAD"), self.rev)
        self.assertEqual((dest / "LICENSE").read_text(), "one\n")


def crate_bytes(name: str, version: str, text: str) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        data = text.encode()
        info = tarfile.TarInfo(f"{name}-{version}/LICENSE")
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
    return buf.getvalue()


class CrateSources(unittest.TestCase):
    """A crates.io crate is read from the source cache by its lock checksum before crates.io; every source is counted."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.cache = self.root / "cache"
        self.store = self.root / "store"
        (self.store / "sha256").mkdir(parents=True)
        self.data = crate_bytes("dep", "1.0.0", "mit\n")
        self.sum = hashlib.sha256(self.data).hexdigest()
        self.package = {"name": "dep", "version": "1.0.0", "checksum": self.sum}
        for key in fetch_crates.SOURCES:
            fetch_crates.SOURCES[key] = 0
        env = mock.patch.dict(os.environ, {"CMUX_SOURCE_CACHE_URL": f"file://{self.store}"})
        env.start()
        self.addCleanup(env.stop)

    def put(self, data: bytes) -> None:
        (self.store / "sha256" / self.sum).write_bytes(data)

    def test_hit_reads_the_store_not_crates_io(self):
        self.put(self.data)
        with mock.patch.object(fetch_crates, "retry", side_effect=AssertionError("crates.io was read")), \
             mock.patch("builtins.print") as printed:
            fetch_crates.fetch_crate(self.cache, self.package)
        self.assertEqual((fetch_crates.crate_dir(self.cache, self.package) / "LICENSE").read_text(), "mit\n")
        self.assertEqual(fetch_crates.SOURCES["cas_read"], 1)
        reads = [call.args[0] for call in printed.call_args_list if call.args and str(call.args[0]).startswith("source cache read:")]
        self.assertEqual(reads, [f"source cache read: key=sha256:{self.sum} hit=true"])

    def test_miss_falls_back_to_crates_io_and_counts_it(self):
        with mock.patch.object(fetch_crates, "retry", lambda what, call: self.data):
            fetch_crates.fetch_crate(self.cache, self.package)
        self.assertEqual(fetch_crates.SOURCES["crates_io"], 1)
        self.assertEqual(fetch_crates.SOURCES["cas_read"], 0)

    def test_wrong_bytes_in_the_store_are_a_miss(self):
        self.put(crate_bytes("dep", "1.0.0", "evil\n"))
        with mock.patch.object(fetch_crates, "retry", lambda what, call: self.data):
            fetch_crates.fetch_crate(self.cache, self.package)
        self.assertEqual((fetch_crates.SOURCES["cas_read"], fetch_crates.SOURCES["crates_io"]), (0, 1))
        self.assertEqual((fetch_crates.crate_dir(self.cache, self.package) / "LICENSE").read_text(), "mit\n")

    def test_local_directory_counts_only_when_its_crate_verifies(self):
        self.put(self.data)
        fetch_crates.fetch_crate(self.cache, self.package)
        fetch_crates.fetch_crate(self.cache, self.package)
        self.assertEqual((fetch_crates.SOURCES["cas_read"], fetch_crates.SOURCES["local_verified"]), (1, 1))
        fetch_crates.kept_crate(self.cache, self.package).write_bytes(b"damaged")
        fetch_crates.fetch_crate(self.cache, self.package)  # fails the check: read again from the store
        self.assertEqual((fetch_crates.SOURCES["cas_read"], fetch_crates.SOURCES["local_verified"]), (2, 1))

    def test_pruned_directory_recovers_from_verified_local_archive(self):
        kept = fetch_crates.kept_crate(self.cache, self.package)
        kept.parent.mkdir(parents=True)
        kept.write_bytes(self.data)
        before = kept.stat()
        dest = fetch_crates.crate_dir(self.cache, self.package)
        partial = dest.with_name(dest.name + ".partial")
        partial.mkdir(parents=True)
        (partial / "stale").touch()
        with mock.patch.object(fetch_crates, "read_source_cache", side_effect=AssertionError("CAS was read")), \
             mock.patch.object(fetch_crates, "retry", side_effect=AssertionError("crates.io was read")):
            fetch_crates.fetch_crate(self.cache, self.package)
        self.assertEqual((dest / "LICENSE").read_text(), "mit\n")
        self.assertFalse(partial.exists())
        after = kept.stat()
        self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))
        self.assertEqual(fetch_crates.SOURCES["local_verified"], 1)
        self.assertEqual(fetch_crates.SOURCES["cas_read"], 0)

    def test_pruned_directory_rejects_corrupt_local_archive(self):
        kept = fetch_crates.kept_crate(self.cache, self.package)
        kept.parent.mkdir(parents=True)
        kept.write_bytes(crate_bytes("dep", "1.0.0", "wrong\n"))
        self.put(self.data)
        with mock.patch.object(fetch_crates, "retry", side_effect=AssertionError("crates.io was read")):
            fetch_crates.fetch_crate(self.cache, self.package)
        self.assertEqual(kept.read_bytes(), self.data)
        self.assertEqual((fetch_crates.crate_dir(self.cache, self.package) / "LICENSE").read_text(), "mit\n")
        self.assertEqual(fetch_crates.SOURCES["local_verified"], 0)
        self.assertEqual(fetch_crates.SOURCES["cas_read"], 1)

    def test_unreadable_archive_falls_back_to_source_cache(self):
        kept = fetch_crates.kept_crate(self.cache, self.package)
        kept.parent.mkdir(parents=True)
        kept.write_bytes(self.data)
        self.put(self.data)
        with mock.patch.object(Path, "read_bytes", side_effect=OSError("unreadable")), \
             mock.patch.object(fetch_crates, "retry", side_effect=AssertionError("crates.io was read")):
            fetch_crates.fetch_crate(self.cache, self.package)
        self.assertEqual((fetch_crates.crate_dir(self.cache, self.package) / "LICENSE").read_text(), "mit\n")
        self.assertEqual(fetch_crates.SOURCES["cas_read"], 1)

    def test_legacy_directory_without_a_store_is_not_counted(self):
        fetch_crates.crate_dir(self.cache, self.package).mkdir(parents=True)
        with mock.patch.dict(os.environ, {"CMUX_SOURCE_CACHE_URL": ""}):
            fetch_crates.fetch_crate(self.cache, self.package)
        self.assertEqual(fetch_crates.SOURCES["local_unverified"], 1)
        self.assertEqual(fetch_crates.SOURCES["local_verified"], 0)

    def test_cargo_registry_dir_can_use_cargo_home_layout(self):
        with mock.patch.dict(os.environ, {"CMUX_CARGO_REGISTRY_DIR": "index.crates.io-cargo"}):
            self.assertEqual(fetch_crates.crate_dir(self.cache, self.package).parent.name, "index.crates.io-cargo")
            self.assertEqual(fetch_crates.kept_crate(self.cache, self.package).parent.name, "index.crates.io-cargo")

    def test_cargo_zigbuild_lock_is_a_verified_crates_io_input(self):
        lock = Path(__file__).with_name("cargo-zigbuild-0.20.0.Cargo.lock")
        packages = tomllib.loads(lock.read_text(encoding="utf-8"))["package"]
        zigbuild = next(package for package in packages if package["name"] == "cargo-zigbuild")
        self.assertEqual(zigbuild["version"], "0.20.0")
        self.assertEqual(zigbuild["source"], fetch_crates.CRATES_IO)
        self.assertRegex(zigbuild["checksum"], r"^[0-9a-f]{64}$")


class GitSources(unittest.TestCase):
    """A git package is read from the source cache's whole-tree pack before the network; a kept checkout counts only
    when every file re-hashes to the revision."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.repo = self.root / "dep"
        git("init", "-q", str(self.repo))
        (self.repo / "src").mkdir()
        (self.repo / "LICENSE").write_text("one\n")
        (self.repo / "src/lib.rs").write_text("pub fn f() {}\n")
        git("-C", str(self.repo), "add", "-A")
        git("-C", str(self.repo), "commit", "-q", "-m", "one")
        git("-C", str(self.repo), "config", "uploadpack.allowReachableSHA1InWant", "true")
        self.rev = git("-C", str(self.repo), "rev-parse", "HEAD")
        self.source = f"git+file://{self.repo}#{self.rev}"
        self.cache = self.root / "cache"
        self.store = self.root / "store"
        for key in fetch_crates.SOURCES:
            fetch_crates.SOURCES[key] = 0
        env = mock.patch.dict(os.environ, {"CMUX_SOURCE_CACHE_URL": f"file://{self.store}"})
        env.start()
        self.addCleanup(env.stop)

    def put_pack(self, objects: str) -> None:
        pack = subprocess.run(["git", "-C", str(self.repo), "pack-objects", "--stdout", "-q"], input=objects.encode(),
                              check=True, capture_output=True).stdout
        path = self.store / "git" / self.rev / f"{fetch_crates.WHOLE_TREE_DIGEST}.pack"
        path.parent.mkdir(parents=True)
        path.write_bytes(pack)

    def all_objects(self) -> str:
        return git("-C", str(self.repo), "rev-list", "--objects", "--no-object-names", self.rev) + "\n"

    def test_whole_tree_digest_is_the_path_list_dot(self):
        self.assertEqual(fetch_crates.WHOLE_TREE_DIGEST, "eb4bd64f7014f7d4")

    def test_hit_checks_out_from_the_store_not_the_network(self):
        self.put_pack(self.all_objects())
        with mock.patch.object(fetch_crates, "retry", side_effect=AssertionError("the network was read")):
            fetch_crates.fetch_git(self.cache, self.source)
        dest, _, _ = fetch_crates.git_dir(self.cache, self.source)
        self.assertEqual((dest / "src/lib.rs").read_text(), "pub fn f() {}\n")
        self.assertEqual((fetch_crates.SOURCES["cas_read"], fetch_crates.SOURCES["git_fetch"]), (1, 0))

    def test_a_pack_missing_a_blob_is_a_miss(self):
        blob = git("-C", str(self.repo), "rev-parse", f"{self.rev}:src/lib.rs")
        self.put_pack("".join(o + "\n" for o in self.all_objects().split() if o != blob))
        fetch_crates.fetch_git(self.cache, self.source)
        dest, _, _ = fetch_crates.git_dir(self.cache, self.source)
        self.assertEqual((dest / "src/lib.rs").read_text(), "pub fn f() {}\n")
        self.assertEqual((fetch_crates.SOURCES["cas_read"], fetch_crates.SOURCES["git_fetch"]), (0, 1))

    def test_kept_checkout_counts_only_when_unchanged(self):
        fetch_crates.fetch_git(self.cache, self.source)
        fetch_crates.fetch_git(self.cache, self.source)
        self.assertEqual((fetch_crates.SOURCES["git_fetch"], fetch_crates.SOURCES["local_verified"]), (1, 1))
        dest, _, _ = fetch_crates.git_dir(self.cache, self.source)
        (dest / "LICENSE").write_text("two\n")  # same size, same second: only a re-hash sees it
        with mock.patch.object(fetch_crates, "read_git_source_cache", side_effect=AssertionError("CAS was read")), \
             mock.patch.object(fetch_crates, "retry", side_effect=AssertionError("upstream was read")):
            fetch_crates.fetch_git(self.cache, self.source)
        self.assertEqual((fetch_crates.SOURCES["git_fetch"], fetch_crates.SOURCES["local_verified"]), (1, 2))
        self.assertEqual((dest / "LICENSE").read_text(), "one\n")

    def test_pruned_checkout_recovers_from_cargo_bare_db(self):
        dest, _, _ = fetch_crates.git_dir(self.cache, self.source)
        db = self.cache / "git/db/dep-cargo-hash"
        db.parent.mkdir(parents=True)
        git("clone", "-q", "--bare", str(self.repo), str(db))
        with mock.patch.object(fetch_crates, "read_git_source_cache", side_effect=AssertionError("CAS was read")), \
             mock.patch.object(fetch_crates, "retry", side_effect=AssertionError("upstream was read")):
            fetch_crates.fetch_git(self.cache, self.source)
        self.assertEqual((dest / "LICENSE").read_text(), "one\n")
        self.assertTrue(fetch_crates.kept_checkout_verified(dest, self.rev))
        self.assertEqual((fetch_crates.SOURCES["local_verified"], fetch_crates.SOURCES["git_fetch"]), (1, 0))

    def test_interrupted_checkout_with_complete_objects_is_recovered(self):
        dest, _, _ = fetch_crates.git_dir(self.cache, self.source)
        partial = dest.with_name(dest.name + ".partial")
        partial.parent.mkdir(parents=True)
        git("clone", "-q", "--depth", "1", self.repo.as_uri(), str(partial))
        (partial / ".git/index.lock").touch()
        with mock.patch.object(fetch_crates, "read_git_source_cache", side_effect=AssertionError("CAS was read")), \
             mock.patch.object(fetch_crates, "retry", side_effect=AssertionError("upstream was read")):
            fetch_crates.fetch_git(self.cache, self.source)
        self.assertFalse(partial.exists())
        self.assertTrue(fetch_crates.kept_checkout_verified(dest, self.rev))
        self.assertEqual(fetch_crates.SOURCES["local_verified"], 1)

    def test_incomplete_local_db_falls_back_to_verified_pack(self):
        db = self.cache / "git/db/dep-cargo-hash"
        db.parent.mkdir(parents=True)
        git("clone", "-q", "--bare", str(self.repo), str(db))
        blob = git("-C", str(self.repo), "rev-parse", f"{self.rev}:LICENSE")
        (db / "objects" / blob[:2] / blob[2:]).unlink()
        self.put_pack(self.all_objects())
        with mock.patch.object(fetch_crates, "retry", side_effect=AssertionError("upstream was read")):
            fetch_crates.fetch_git(self.cache, self.source)
        dest, _, _ = fetch_crates.git_dir(self.cache, self.source)
        self.assertTrue(fetch_crates.kept_checkout_verified(dest, self.rev))
        self.assertEqual((fetch_crates.SOURCES["local_verified"], fetch_crates.SOURCES["cas_read"]), (0, 1))


if __name__ == "__main__":
    unittest.main()
