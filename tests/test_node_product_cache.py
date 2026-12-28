#!/usr/bin/env python3
"""Exercise the node-local immutable compiled-product cache without network."""

import contextlib
import errno
import hashlib
import importlib.util
import io
import json
import os
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
MODULE = ROOT / "scripts/ci/node_product_cache.py"
sys.path.insert(0, str(MODULE.parent))
import node_product_cache as cache  # by name: one module object per file (tests/test_script_module_loads.py)

PEER_MODULE = ROOT / "scripts/ci/peer_product_source.py"
import peer_product_source as peer  # by name: one module object per file (tests/test_script_module_loads.py)
import multiprocessing


class ConfiguredRootTests(unittest.TestCase):
    def test_owned_runners_get_the_default_root(self):
        for name in ("cmux72s-glaeda", "cmux72s-glaeda-3", "cmux74-glaeda-1", "studio-cv2-261210063350-4050",
                     "mini.b-cv2-261209080504-a272"):
            self.assertEqual(cache.configured_root({"RUNNER_NAME": name}), cache.OWNED_DEFAULT_ROOT, name)

    def test_disposable_runners_keep_no_store(self):
        for name in ("", "blacksmith-6vcpu-macos-26-Runner-abc", "GitHub Actions 12", "glaeda", "x-glaeda-1b",
                     "cv2-261210063350-4050", "studio-cv2-2612-4050", "studio-cv2-261210063350-4050x"):
            self.assertIsNone(cache.configured_root({"RUNNER_NAME": name}), name)
            self.assertIsNone(cache.configured_store({"RUNNER_NAME": name}), name)

    def test_nightly_only_owned_runners_share_the_default_root(self):
        for name in (
            "ultra2-glaeda-nightly-only-xl-2",
            "ultra1-glaeda-nightly-only-m4pro",
            "ultra2-nightly-only-xl-2",
            "ultra1-nightly-only-1",
        ):
            self.assertEqual(cache.configured_root({"RUNNER_NAME": name}), cache.OWNED_DEFAULT_ROOT, name)

    def test_clean_self_hosted_owned_runners_get_the_default_root(self):
        for name in ("host74", "host74-1", "host72s-mac-mini-5-3"):
            self.assertEqual(
                cache.configured_root({"RUNNER_NAME": name, "RUNNER_ENVIRONMENT": "self-hosted"}),
                cache.OWNED_DEFAULT_ROOT,
                name,
            )
        for name in ("blacksmith-6vcpu-macos-26-abc", "GitHub Actions 12"):
            self.assertIsNone(
                cache.configured_root({"RUNNER_NAME": name, "RUNNER_ENVIRONMENT": "self-hosted"}),
                name,
            )

    def test_the_variable_wins_and_off_disables(self):
        self.assertEqual(cache.configured_root({"CMUX_NODE_PRODUCT_CACHE_ROOT": "/tmp/x",
                                                "RUNNER_NAME": "cmux74-glaeda"}), "/tmp/x")
        self.assertEqual(cache.configured_root({"CMUX_NODE_PRODUCT_CACHE_ROOT": "/tmp/x",
                                                "RUNNER_NAME": "blacksmith-1"}), "/tmp/x")
        for value in ("off", "OFF", " off "):
            self.assertIsNone(cache.configured_root({"CMUX_NODE_PRODUCT_CACHE_ROOT": value,
                                                     "RUNNER_NAME": "cmux74-glaeda"}))

    def test_ci_waiters_do_not_wait_for_another_fill_by_default(self):
        self.assertEqual(cache.wait_seconds({}), 0.0)
        self.assertEqual(cache.wait_seconds({"CMUX_NODE_PRODUCT_CACHE_WAIT_SECONDS": "bad"}), 0.0)
        self.assertEqual(cache.wait_seconds({"CMUX_NODE_PRODUCT_CACHE_WAIT_SECONDS": "90"}), 90.0)

    def test_an_owned_runner_opens_a_store_at_the_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(cache, "OWNED_DEFAULT_ROOT", str(Path(tmp) / "node-products")):
                store = cache.configured_store({"RUNNER_NAME": "cmux68s-glaeda-2"})
            self.assertIsNotNone(store)
            self.assertTrue((Path(tmp) / "node-products" / "objects").is_dir())


# Upper bound on a test's waiter threads registering or finishing. Event waits
# return as soon as the threads get there; the bound only decides when a stuck
# run fails, so it is generous for a loaded 2-core runner.
REGISTRATION_BOUND_SECONDS = 30


class NodeProductCacheTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)

        self.root = Path(self.temp.name) / "cache"
        self.store = cache.Store(self.root)
        self.contract = {"tree": "tree-a", "xcode": "Xcode 26", "environment": {"A": "B"}}
        self.product_key = cache._canonical_contract_key(self.contract)
        self.revision = "a" * 40
        self.archive = Path(self.temp.name) / "app-host-products.tar.gz"
        self._write_archive(self.archive, self.contract, self.revision)
        self.archive_digest = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        self.identity = cache.Identity(
            repository="manaflow-ai/cmux",
            artifact_id=123,
            provider_digest="b" * 64,
            archive_digest=self.archive_digest,
            product_contract=self.product_key,
            source_revision=self.revision,
            producer_run_id=456,
        )
        self.provider_created_at = "2026-09-21T09:00:00Z"

    def _join_before_teardown(self, threads):
        # Cleanups run last-in first-out: these joins run before the temp dir is
        # removed, so a failed assertion cannot leave waiters writing into a
        # deleted store (the FileNotFoundError noise on cmux#55833's red run).
        def join():
            for thread in threads:
                thread.join(REGISTRATION_BOUND_SECONDS)
        self.addCleanup(join)

    def _write_archive(self, path, contract, revision):
        reuse = {"contract": contract, "revision": revision, "run_id": "456", "run_attempt": "1"}
        product = {
            "revision": revision,
            "xcode": "Xcode 26",
            "architecture": "arm64",
            "developer": "/Xcode",
            "checkout": "/work",
            "derived": "/derived",
        }
        with tarfile.open(path, "w:gz") as tar:
            for name, value in [
                (cache.REUSE_RECEIPT, reuse),
                (cache.PRODUCT_RECEIPT, product),
            ]:
                raw = json.dumps(value).encode()
                info = tarfile.TarInfo(name)
                info.size = len(raw)
                tar.addfile(info, io.BytesIO(raw))
            payload = b"compiled bytes"
            info = tarfile.TarInfo("Build/Products/Debug/cmux")
            info.size = len(payload)
            tar.addfile(info, io.BytesIO(payload))

    def provider(self, identity=None, digest=None):
        identity = identity or self.identity
        return {
            "id": identity.artifact_id,
            "expired": False,
            "digest": "sha256:" + (digest or identity.provider_digest),
            "workflow_run": {"id": identity.producer_run_id},
            "created_at": self.provider_created_at,
        }

    def reserve(self, identity=None):
        identity = identity or self.identity
        destination = Path(self.temp.name) / f"dest-{time.time_ns()}"
        result = cache.acquire(self.store, identity, destination, wait=0)
        self.assertTrue(result["fill"])
        return result["token"], destination

    def publish(self, identity=None, archive=None, source="github", budget=10**9):
        identity = identity or self.identity
        archive = archive or self.archive
        token, _ = self.reserve(identity)
        result = cache.finalize(
            self.store,
            identity,
            archive,
            token=token,
            source_class=source,
            restore_succeeded=True,
            budget=budget,
            provider_metadata=lambda _: self.provider(identity),
        )
        self.assertEqual(result["status"], "published", result)
        return result

    def test_partial_download_never_publishes_and_releases_fill(self):
        token, _ = self.reserve()
        partial = Path(self.temp.name) / "partial.tar.gz"
        partial.write_bytes(self.archive.read_bytes()[:50])
        result = cache.finalize(
            self.store,
            self.identity,
            partial,
            token=token,
            source_class="github",
            restore_succeeded=True,
            provider_metadata=lambda _: self.provider(),
        )
        self.assertEqual(result["status"], "cache-error")
        self.assertFalse(self.store.entry(self.identity.key()).exists())
        self.assertFalse(self.store.fill(self.identity.key()).exists())

    def test_nightly_seed_step_annotates_actual_result_even_when_it_exits_zero(self):
        env = {
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "ARTIFACT_ID": "1",
            "ARTIFACT_PROVIDER_DIGEST": self.archive_digest,
            "EXPECTED_SHA256": self.archive_digest,
            "CMUX_PRODUCT_CONTRACT": self.product_key,
            "CMUX_PRODUCT_SOURCE_REVISION": self.revision,
            "CMUX_PRODUCT_PRODUCER_RUN_ID": "456",
            "CMUX_NODE_PRODUCT_CACHE_ROOT": str(self.root),
        }
        for change, expected in (
            ({"CMUX_PRODUCT_CONTRACT": ""}, "identity-unavailable"),
            ({"CMUX_NODE_PRODUCT_CACHE_ROOT": "off"}, "disabled"),
            ({"EXPECTED_SHA256": "0" * 64}, "cache-error"),
            ({}, f"seeded ({self.archive.stat().st_size} bytes, evictions=0)"),
            # Another contract: a seed keeps its own contract's recent objects as delta bases.
            ({"CMUX_PRODUCT_PRODUCER_RUN_ID": "457", "CMUX_PRODUCT_CONTRACT": "c" * 64,
              "CMUX_NODE_PRODUCT_CACHE_MAX_BYTES": "1"},
             f"seeded ({self.archive.stat().st_size} bytes, evictions=1)"),
        ):
            out = io.StringIO()
            with self.subTest(expected=expected), mock.patch.dict(os.environ, {**env, **change}, clear=True), \
                    mock.patch.object(sys, "argv", [str(MODULE), "seed-nightly", str(self.archive)]), \
                    contextlib.redirect_stdout(out):
                self.assertIsNone(cache.main())
                self.assertIn(f"::notice title=nightly prebuild::direct LAN cache {expected}", out.getvalue())

    def test_nightly_seed_accepts_the_signed_app_handoff_without_app_host_receipts(self):
        archive = Path(self.temp.name) / "nightly-prebuilt.tar.gz"
        archive.write_bytes(b"unsigned nightly app archive")
        identity = cache.Identity(
            repository="manaflow-ai/cmux",
            artifact_id=456,
            provider_digest="d" * 64,
            archive_digest=hashlib.sha256(archive.read_bytes()).hexdigest(),
            product_contract="e" * 64,
            source_revision="f" * 40,
            producer_run_id=789,
        )
        with mock.patch.object(cache, "_sha256", wraps=cache._sha256) as scan, \
             mock.patch.object(cache, "_copy_verified", wraps=cache._copy_verified) as copy:
            result = cache.seed_nightly(self.store, identity, archive)
        self.assertEqual(result["status"], "seeded", result)
        self.assertFalse(any(call.args[0] == archive for call in scan.call_args_list),
                         "raw seed must hash the source only as it copies")
        copy.assert_called_once()
        metadata = json.loads((self.store.entry(identity.key()) / cache.METADATA_NAME).read_text())
        self.assertEqual(metadata["source_class"], "producer-local")
        self.assertEqual((self.store.entry(identity.key()) / cache.OBJECT_NAME).read_bytes(), archive.read_bytes())

    def test_nightly_seed_under_pressure_keeps_the_recent_bases_of_its_contract(self):
        """2026-12-16 05:30Z: a nightly builder's seed of run 49723895131 evicted run 49719056966's full basis under owned-runner
        pressure, and the next cold signer fetched it from GitHub (276 s) instead of over the LAN."""
        def nightly(name: str, contract: str, run: int, created: float | None = None, pressure: bool = False):
            archive = Path(self.temp.name) / f"{name}.tar.gz"
            archive.write_bytes(name.encode() * 64)
            identity = cache.Identity(
                repository="manaflow-ai/cmux", artifact_id=1,
                provider_digest=hashlib.sha256(archive.read_bytes()).hexdigest(),
                archive_digest=hashlib.sha256(archive.read_bytes()).hexdigest(),
                product_contract=contract, source_revision="f" * 40, producer_run_id=run,
            )
            budget = (lambda store, budget, env=None: 0) if pressure else (lambda store, budget, env=None: budget)
            with mock.patch.object(cache.time, "time", return_value=created or time.time()), \
                    mock.patch.object(cache, "_pressure_budget", budget):
                self.assertEqual(cache.seed_nightly(self.store, identity, archive)["status"], "seeded")
            return identity

        basis = nightly("basis", "e" * 64, 1)
        stale = nightly("stale", "e" * 64, 2, created=time.time() - cache.NIGHTLY_BASIS_MAX_AGE_SECONDS - 60)
        other = nightly("other", "a" * 64, 3)
        delta = nightly("delta", "e" * 64, 4, pressure=True)
        for identity, kept in ((basis, True), (delta, True), (stale, False), (other, False)):
            with self.subTest(run=identity.producer_run_id):
                self.assertEqual(self.store.entry(identity.key()).exists(), kept)
        newest = cache._recent_nightly_bases(self.store, delta, keep=1)
        self.assertEqual(newest, frozenset({delta.key()}))

    def test_nightly_seed_rejects_bad_digest_or_empty_archive_without_publishing(self):
        archive = Path(self.temp.name) / "bad-nightly-prebuilt.tar.gz"
        expected = b"expected nightly archive"
        for payload, digest in ((b"x" * len(expected), hashlib.sha256(expected).hexdigest()),
                                (b"", hashlib.sha256(b"").hexdigest())):
            with self.subTest(payload=payload):
                archive.write_bytes(payload)
                identity = cache.Identity(
                    repository="manaflow-ai/cmux", artifact_id=456,
                    provider_digest="d" * 64, archive_digest=digest,
                    product_contract="e" * 64, source_revision="f" * 40,
                    producer_run_id=789,
                )
                result = cache.seed_nightly(self.store, identity, archive)
                self.assertEqual(result["status"], "cache-error", result)
                self.assertFalse(self.store.entry(identity.key()).exists())
                self.assertEqual(list((self.store.root / "staging").iterdir()), [])

    def test_corrupt_local_object_is_removed_and_becomes_a_fill(self):
        self.publish()
        obj = self.store.entry(self.identity.key()) / cache.OBJECT_NAME
        obj.chmod(0o644)
        obj.write_bytes(b"corrupt")
        destination = Path(self.temp.name) / "corrupt-destination"
        result = cache.acquire(self.store, self.identity, destination, wait=0)
        self.assertFalse(result["hit"])
        self.assertTrue(result["fill"])
        self.assertFalse(self.store.entry(self.identity.key()).exists())

    def test_mismatched_provider_digest_never_publishes(self):
        token, _ = self.reserve()
        result = cache.finalize(
            self.store,
            self.identity,
            self.archive,
            token=token,
            source_class="r2",
            restore_succeeded=True,
            provider_metadata=lambda _: self.provider(digest="c" * 64),
        )
        self.assertEqual(result["status"], "cache-error")
        self.assertFalse(self.store.entry(self.identity.key()).exists())
        self.assertFalse(self.store.fill(self.identity.key()).exists())

    def test_publication_keeps_staging_writable_until_atomic_rename(self):
        real_rename = os.rename
        saw_publish = []

        def checked_rename(source, destination):
            source = Path(source)
            destination = Path(destination)
            if source.parent == self.root / "staging":
                saw_publish.append(True)
                self.assertTrue(source.stat().st_mode & 0o200)
            return real_rename(source, destination)

        with mock.patch.object(cache.os, "rename", side_effect=checked_rename):
            self.publish()
        self.assertEqual(saw_publish, [True])

    def test_interrupted_publication_staging_is_ignored(self):
        junk = self.root / "staging" / f"{self.identity.key()}.interrupted"
        junk.mkdir()
        (junk / cache.OBJECT_NAME).write_bytes(b"partial")
        destination = Path(self.temp.name) / "interrupted-destination"
        result = cache.acquire(self.store, self.identity, destination, wait=0)
        self.assertTrue(result["fill"])
        self.assertFalse(result["hit"])
        self.assertTrue(junk.exists())
        reclaimed = cache.reclaim(self.store, 10**9)
        self.assertEqual(reclaimed["staging_reclaims"], 1)
        self.assertEqual(reclaimed["staging_reclaimed_bytes"], len(b"partial"))
        self.assertFalse(junk.exists())

    def test_departed_fifo_waiter_does_not_fail_completion_signal(self):
        key = self.identity.key()
        waiter = "a" * 32
        with (
            mock.patch.object(cache.os, "open", return_value=99),
            mock.patch.object(
                cache.os,
                "write",
                side_effect=BrokenPipeError(errno.EPIPE, "waiter departed"),
            ),
            mock.patch.object(cache.os, "close") as close,
        ):
            cache._signal_waiters(self.store, key, [waiter])
        close.assert_called_once_with(99)

    def test_concurrent_missing_consumers_coalesce_on_one_fill(self):
        first_dest = Path(self.temp.name) / "first"
        first = cache.acquire(self.store, self.identity, first_dest, wait=1)
        self.assertTrue(first["fill"])
        second_dest = Path(self.temp.name) / "second"
        observed = {}
        waiter_registered = threading.Event()
        real_wait = cache._wait_for_fill_signal

        def wait_for_signal(read_fd, timeout):
            waiter_registered.set()
            return real_wait(read_fd, timeout)

        def waiter():
            observed.update(cache.acquire(self.store, self.identity, second_dest, wait=2))

        with mock.patch.object(cache, "_wait_for_fill_signal", side_effect=wait_for_signal):
            thread = threading.Thread(target=waiter)
            thread.start()
            self.assertTrue(waiter_registered.wait(1), "waiter never registered its FIFO signal")
            fill = json.loads(self.store.fill(self.identity.key()).read_text())
            self.assertEqual(len(fill["waiters"]), 1)

            result = cache.finalize(
                self.store,
                self.identity,
                self.archive,
                token=first["token"],
                source_class="r2",
                restore_succeeded=True,
                provider_metadata=lambda _: self.provider(),
            )
            self.assertEqual(result["status"], "published")
            thread.join(3)

        self.assertFalse(thread.is_alive())
        self.assertTrue(observed["hit"], observed)
        self.assertFalse(observed["fill"])
        self.assertEqual((second_dest / cache.ARCHIVE_NAME).read_bytes(), self.archive.read_bytes())

    def test_seven_consumer_persistent_node_fanout_uses_one_transfer(self):
        owner_destination = Path(self.temp.name) / "fanout-owner"
        consumer_destinations = [
            Path(self.temp.name) / f"fanout-consumer-{index}"
            for index in range(6)
        ]
        results = [None] * len(consumer_destinations)

        with mock.patch.dict(
            os.environ,
            {"CMUX_NODE_PRODUCT_CACHE_FALLBACK_SOURCE": "r2"},
        ):
            owner = cache.acquire(
                self.store,
                self.identity,
                owner_destination,
                wait=1,
            )
            self.assertTrue(owner["fill"])

            def waiter(index):
                results[index] = cache.acquire(
                    self.store,
                    self.identity,
                    consumer_destinations[index],
                    wait=3,
                )

            threads = [
                threading.Thread(target=waiter, args=(index,))
                for index in range(len(consumer_destinations))
            ]
            waiters_registered = threading.Event()
            registration_lock = threading.Lock()
            registration_count = 0
            real_wait = cache._wait_for_fill_signal

            def wait_for_signal(read_fd, timeout):
                nonlocal registration_count
                with registration_lock:
                    registration_count += 1
                    if registration_count == len(consumer_destinations):
                        waiters_registered.set()
                return real_wait(read_fd, timeout)

            with mock.patch.object(cache, "_wait_for_fill_signal", side_effect=wait_for_signal):
                for thread in threads:
                    thread.start()
                self._join_before_teardown(threads)
                self.assertTrue(
                    waiters_registered.wait(REGISTRATION_BOUND_SECONDS),
                    "fan-out waiters never registered",
                )
                fill = json.loads(self.store.fill(self.identity.key()).read_text())
                self.assertEqual(len(fill["waiters"]), len(consumer_destinations))

                published = cache.finalize(
                    self.store,
                    self.identity,
                    self.archive,
                    token=owner["token"],
                    source_class="r2",
                    restore_succeeded=True,
                    provider_metadata=lambda _: self.provider(),
                )
                self.assertEqual(published["status"], "published")

                for thread in threads:
                    thread.join(REGISTRATION_BOUND_SECONDS)
                    self.assertFalse(thread.is_alive())

            for result, destination in zip(results, consumer_destinations):
                self.assertIsNotNone(result)
                self.assertTrue(result["hit"], result)
                completed = cache.finalize(
                    self.store,
                    self.identity,
                    destination / cache.ARCHIVE_NAME,
                    lease_token=result["lease"],
                    restore_succeeded=True,
                )
                self.assertEqual(completed["status"], "verified-hit")

        stats = json.loads((self.root / "state/stats.json").read_text())
        state = json.loads(self.store.state(self.identity.key()).read_text())
        archive_bytes = self.archive.stat().st_size
        snapshot = cache._snapshot(self.store, stats)

        self.assertEqual(stats["lookups"], 7)
        self.assertEqual(stats["fill_owners"], 1)
        self.assertEqual(stats["hits"], 6)
        self.assertEqual(stats["bytes_avoided_r2"], archive_bytes * 6)
        self.assertEqual(stats["bytes_avoided_github"], 0)
        self.assertEqual(snapshot["local_hit_rate"], round(6 / 7, 4))
        self.assertEqual(snapshot["disk_bytes"], archive_bytes)
        self.assertEqual(snapshot["eviction_rate"], 0)
        self.assertEqual(state["verified_restore_count"], 7)

    def test_consumer_crash_stale_fill_can_be_reclaimed(self):
        token, _ = self.reserve()
        fill_path = self.store.fill(self.identity.key())
        fill = json.loads(fill_path.read_text())
        self.assertEqual(fill["token"], token)
        fill["deadline_epoch"] = time.time() - 1
        fill_path.write_text(json.dumps(fill))
        destination = Path(self.temp.name) / "reclaim-destination"
        result = cache.acquire(self.store, self.identity, destination, wait=0)
        self.assertTrue(result["fill"])
        self.assertNotEqual(result["token"], token)

    def test_object_deleted_after_lookup_does_not_break_materialized_archive(self):
        self.publish()
        destination = Path(self.temp.name) / "materialized"
        result = cache.acquire(self.store, self.identity, destination, wait=0)
        self.assertTrue(result["hit"])
        with self.store.lock(self.identity.key()):
            cache._remove_entry_locked(self.store, self.identity.key())
        materialized = destination / cache.ARCHIVE_NAME
        self.assertTrue(materialized.exists())
        self.assertEqual(hashlib.sha256(materialized.read_bytes()).hexdigest(), self.identity.archive_digest)

    def test_verified_cache_seed_clones_and_hashes_the_independent_staged_bytes(self):
        source = Path(self.temp.name) / "seed-source"
        target = Path(self.temp.name) / "seed-target"
        source.write_bytes(b"exact bytes")
        digest = hashlib.sha256(source.read_bytes()).hexdigest()

        def clone(src, dst):
            dst.write_bytes(src.read_bytes())
            src.write_bytes(b"later producer mutation")
            return True

        with mock.patch.object(cache, "_clonefile", side_effect=clone) as clonefile:
            self.assertEqual(cache._copy_verified(source, target, digest), len(b"exact bytes"))
        clonefile.assert_called_once_with(source, target)
        self.assertEqual(target.read_bytes(), b"exact bytes")
        self.assertNotEqual(source.stat().st_ino, target.stat().st_ino)
        self.assertEqual(target.stat().st_nlink, 1)

    def test_verified_seed_rejects_bad_clone_instead_of_publishing_it(self):
        source = Path(self.temp.name) / "seed-source"
        target = Path(self.temp.name) / "seed-target"
        source.write_bytes(b"exact bytes")
        digest = hashlib.sha256(source.read_bytes()).hexdigest()

        def corrupt(_src, dst):
            dst.write_bytes(b"corrupt")
            return True

        with mock.patch.object(cache, "_clonefile", side_effect=corrupt):
            with self.assertRaisesRegex(ValueError, "changed while publishing"):
                cache._copy_verified(source, target, digest)

    def test_verified_seed_preserves_streamed_fallback_and_refuses_symlink_clone(self):
        source = Path(self.temp.name) / "seed-source"
        target = Path(self.temp.name) / "seed-target"
        link = Path(self.temp.name) / "seed-link"
        source.write_bytes(b"exact bytes")
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        with mock.patch.object(cache, "_clonefile", return_value=False) as clone:
            self.assertEqual(cache._copy_verified(source, target, digest), len(b"exact bytes"))
            clone.assert_called_once_with(source, target)
        target.unlink()
        link.symlink_to(source)
        with mock.patch.object(cache, "_clonefile") as clone:
            self.assertEqual(cache._copy_verified(link, target, digest), len(b"exact bytes"))
            clone.assert_not_called()
        self.assertFalse(target.is_symlink())
        self.assertEqual(target.read_bytes(), b"exact bytes")

    def test_materialized_archive_leaves_the_cached_object_single_linked(self):
        self.publish()
        destination = Path(self.temp.name) / "materialized"
        result = cache.acquire(self.store, self.identity, destination, wait=0)
        self.assertTrue(result["hit"])
        key = self.identity.key()
        obj = self.store.root / "objects" / key[:2] / key / cache.OBJECT_NAME
        self.assertEqual(obj.stat().st_nlink, 1)
        self.assertNotEqual(obj.stat().st_ino, (destination / cache.ARCHIVE_NAME).stat().st_ino)

    def test_disk_full_publication_is_acceleration_only(self):
        token, _ = self.reserve()
        with mock.patch.object(cache, "_copy_verified", side_effect=OSError(28, "disk full")):
            result = cache.finalize(
                self.store,
                self.identity,
                self.archive,
                token=token,
                source_class="github",
                restore_succeeded=True,
                provider_metadata=lambda _: self.provider(),
            )
        self.assertEqual(result["status"], "cache-error")
        self.assertFalse(self.store.entry(self.identity.key()).exists())
        self.assertFalse(self.store.fill(self.identity.key()).exists())

    def test_stale_schema_generation_is_invalidated(self):
        self.publish()
        metadata_path = self.store.entry(self.identity.key()) / cache.METADATA_NAME
        metadata_path.chmod(0o644)
        metadata = json.loads(metadata_path.read_text())
        metadata["schema_generation"] = 0
        metadata_path.write_text(json.dumps(metadata))
        destination = Path(self.temp.name) / "schema-destination"
        result = cache.acquire(self.store, self.identity, destination, wait=0)
        self.assertTrue(result["fill"])
        self.assertFalse(result["hit"])
        self.assertFalse(self.store.entry(self.identity.key()).exists())

    def test_incompatible_product_contract_is_rejected(self):
        bad = Path(self.temp.name) / "bad-contract.tar.gz"
        self._write_archive(bad, {"tree": "different"}, self.revision)
        bad_digest = hashlib.sha256(bad.read_bytes()).hexdigest()
        identity = cache.Identity(
            repository=self.identity.repository,
            artifact_id=self.identity.artifact_id,
            provider_digest=self.identity.provider_digest,
            archive_digest=bad_digest,
            product_contract=self.product_key,
            source_revision=self.revision,
            producer_run_id=self.identity.producer_run_id,
        )
        token, _ = self.reserve(identity)
        result = cache.finalize(
            self.store,
            identity,
            bad,
            token=token,
            source_class="github",
            restore_succeeded=True,
            provider_metadata=lambda _: self.provider(identity),
        )
        self.assertEqual(result["status"], "cache-error")
        self.assertFalse(self.store.entry(identity.key()).exists())

    def test_failed_canonical_restore_aborts_fill_without_publishing(self):
        token, _ = self.reserve()
        result = cache.finalize(
            self.store,
            self.identity,
            self.archive,
            token=token,
            source_class="r2",
            restore_succeeded=False,
            provider_metadata=lambda _: self.provider(),
        )
        self.assertEqual(result["status"], "aborted")
        self.assertFalse(self.store.fill(self.identity.key()).exists())
        self.assertFalse(self.store.entry(self.identity.key()).exists())

    def test_eviction_skips_an_object_while_restore_lease_is_active(self):
        self.publish()
        destination = Path(self.temp.name) / "leased"
        hit = cache.acquire(self.store, self.identity, destination, wait=0)
        self.assertTrue(hit["hit"])
        self.assertTrue(hit["lease"])
        result = cache.reclaim(self.store, 0)
        self.assertEqual(result["evicted_objects"], 0)
        self.assertTrue(self.store.entry(self.identity.key()).exists())
        cache.finalize(
            self.store,
            self.identity,
            destination / cache.ARCHIVE_NAME,
            lease_token=hit["lease"],
            restore_succeeded=True,
        )
        result = cache.reclaim(self.store, 0)
        self.assertEqual(result["evicted_objects"], 1)
        self.assertFalse(self.store.entry(self.identity.key()).exists())

    def test_reclaim_preserves_the_seed_key(self):
        self.publish()
        result = cache.reclaim(self.store, 0, protected_key=self.identity.key())
        self.assertEqual(result["evicted_objects"], 0)
        self.assertEqual(result["protected_objects"], 1)
        self.assertTrue(self.store.entry(self.identity.key()).exists())

    def test_reclaim_skips_a_contended_owner_lock(self):
        self.publish()
        real_lock = cache.Store.lock

        def contended(store, key, *, exclusive=True, blocking=True):
            if key == self.identity.key() and not blocking:
                raise BlockingIOError()
            return real_lock(store, key, exclusive=exclusive, blocking=blocking)

        with mock.patch.object(cache.Store, "lock", contended):
            result = cache.reclaim(self.store, 0)
        self.assertEqual(result["evicted_objects"], 0)
        self.assertEqual(result["locked_objects"], 1)
        self.assertTrue(self.store.entry(self.identity.key()).exists())

    def test_reclaim_preserves_entries_with_unknown_nested_state(self):
        self.publish()
        extra = self.store.entry(self.identity.key()) / ".git"
        self.store.entry(self.identity.key()).chmod(0o755)
        extra.mkdir()
        (extra / "HEAD").write_text("keep")
        result = cache.reclaim(self.store, 0, strict_state=True)
        self.assertEqual(result["evicted_objects"], 0)
        self.assertTrue(extra.exists())
        self.assertTrue(self.store.entry(self.identity.key()).exists())

    def test_strict_reclaim_fails_closed_on_malformed_lease_and_lock(self):
        self.publish()
        lease = self.store.lease(self.identity.key(), "b" * 32)
        lease.write_text("not-json")
        result = cache.reclaim(self.store, 0, strict_state=True)
        self.assertEqual(result["invalid_state"], 1)
        self.assertTrue(self.store.entry(self.identity.key()).exists())
        lease.unlink()
        lock = self.store.lock_path(self.identity.key())
        target = Path(self.temp.name) / "lock-target"
        target.write_text("preserve")
        lock.unlink()
        lock.symlink_to(target)
        result = cache.reclaim(self.store, 0, dry_run=True, strict_state=True)
        self.assertEqual(result["invalid_state"], 1)
        self.assertTrue(self.store.entry(self.identity.key()).exists())
        self.assertEqual(target.read_text(), "preserve")

    def test_plan_is_read_only_and_preserves_unknown_store_state(self):
        self.publish()
        unknown = self.store.root / "operator-note.txt"
        unknown.write_text("keep")
        staging = self.store.root / "staging" / f"{self.identity.key()}.leftover"
        staging.mkdir()
        (staging / cache.OBJECT_NAME).write_bytes(b"leftover")
        (staging / ".git").mkdir()
        (staging / ".git" / "HEAD").write_text("keep")
        lease = self.store.lease(self.identity.key(), "a" * 32)
        lease.write_text(json.dumps({"deadline_epoch": time.time() - 1}))
        before_locks = set((self.store.root / "locks").iterdir())
        result = cache.reclaim(self.store, 0, dry_run=True)
        self.assertTrue(result["dry_run"])
        self.assertEqual(result["evicted_objects"], 1)
        self.assertTrue(staging.exists())
        self.assertTrue((staging / ".git" / "HEAD").exists())
        self.assertTrue(lease.exists())
        self.assertEqual(set((self.store.root / "locks").iterdir()), before_locks)
        self.assertEqual(unknown.read_text(), "keep")
        self.assertEqual(json.loads((self.store.root / "state" / "stats.json").read_text())["evictions"], 0)

    def test_strict_apply_never_reclaims_staging(self):
        self.publish()
        staging = self.store.root / "staging" / f"{self.identity.key()}.leftover"
        staging.mkdir()
        (staging / cache.OBJECT_NAME).write_bytes(b"leftover")
        result = cache.reclaim(self.store, 10**9, strict_state=True)
        self.assertEqual(result["staging_reclaims"], 0)
        self.assertEqual(result["staging_pending"], 1)
        self.assertTrue(staging.exists())

    def test_open_existing_does_not_create_a_missing_store(self):
        missing = Path(self.temp.name) / "not-created"
        with self.assertRaises(ValueError):
            cache.Store.open_existing(missing)
        self.assertFalse(missing.exists())

    def test_reclaim_cli_defaults_to_read_only_plan(self):
        with mock.patch.dict(
            os.environ,
            {
                "CMUX_NODE_PRODUCT_CACHE_ROOT": str(self.root),
                "RUNNER_NAME": "cmux72s-glaeda",
            },
            clear=False,
        ), mock.patch.object(sys, "argv", ["node-product-cache.py", "reclaim", "--budget", "0"]):
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                cache.main()
        self.assertIn('"status": "planned"', output.getvalue())

    def test_pressure_need_only_lowers_the_hook_budget(self):
        self.publish()
        with mock.patch.object(cache.shutil, "disk_usage", return_value=mock.Mock(free=0)):
            self.assertEqual(
                cache._pressure_budget(
                    self.store,
                    10**9,
                    {"CMUX_NODE_PRODUCT_CACHE_RECLAIM_NEED_BYTES": "1GiB"},
                ),
                0,
            )
        self.assertEqual(
            cache._pressure_budget(
                self.store,
                10**9,
                {"CMUX_NODE_PRODUCT_CACHE_RECLAIM_NEED_BYTES": "bad"},
            ),
            10**9,
        )
        with mock.patch.object(cache.shutil, "disk_usage", return_value=mock.Mock(free=0)):
            self.assertEqual(
                cache._pressure_budget(
                    self.store,
                    10**9,
                    {"RUNNER_NAME": "cmux72s-glaeda"},
                ),
                0,
            )

    def test_consumer_crash_lease_expires_before_reclamation(self):
        self.publish()
        destination = Path(self.temp.name) / "crashed-consumer"
        hit = cache.acquire(self.store, self.identity, destination, wait=0)
        lease_path = self.store.lease(self.identity.key(), hit["lease"])
        lease = json.loads(lease_path.read_text())
        lease["deadline_epoch"] = time.time() - 1
        lease_path.write_text(json.dumps(lease))
        result = cache.reclaim(self.store, 0)
        self.assertEqual(result["evicted_objects"], 1)
        self.assertFalse(lease_path.exists())

    def test_hit_and_verified_restore_update_bounded_measurement(self):
        self.publish(source="r2")
        destination = Path(self.temp.name) / "measured"
        with mock.patch.dict(os.environ, {"CMUX_NODE_PRODUCT_CACHE_FALLBACK_SOURCE": "r2"}):
            hit = cache.acquire(self.store, self.identity, destination, wait=0)
        self.assertTrue(hit["hit"])
        complete = cache.finalize(
            self.store,
            self.identity,
            destination / cache.ARCHIVE_NAME,
            lease_token=hit["lease"],
            restore_succeeded=True,
        )
        self.assertEqual(complete["status"], "verified-hit")
        state = json.loads(self.store.state(self.identity.key()).read_text())
        self.assertEqual(state["consumer_hit_count"], 1)
        self.assertEqual(state["verified_restore_count"], 2)
        stats = json.loads((self.root / "state/stats.json").read_text())
        self.assertEqual(stats["hits"], 1)
        self.assertEqual(stats["bytes_avoided_r2"], self.archive.stat().st_size)
        self.assertEqual(hit["snapshot"]["local_hit_rate"], 0.5)


    def test_peer_transfer_uses_one_absolute_deadline_across_reads(self):
        destination = Path(self.temp.name) / "peer-deadline.tar.gz"
        clock = {"now": 0.0}
        timeouts = []

        class FakeSocket:
            def settimeout(self, value):
                timeouts.append(value)

        class FakeResponse:
            status = 200

            def __init__(self):
                self.chunks = [b"a", b"b"]

            def getheader(self, name, default=None):
                if name == "Content-Length":
                    return "2"
                return default

            def read(self, _size=-1):
                clock["now"] += 0.6
                if self.chunks:
                    return self.chunks.pop(0)
                return b""

            read1 = read

        class FakeConnection:
            def __init__(self):
                self.timeout = 1.0
                self.sock = FakeSocket()
                self.response = FakeResponse()

            def request(self, *_args, **_kwargs):
                return None

            def getresponse(self):
                return self.response

            def close(self):
                return None

        connection = FakeConnection()
        with mock.patch.object(
            peer.time,
            "monotonic",
            side_effect=lambda: clock["now"],
        ):
            with mock.patch.object(
                peer,
                "_connection",
                return_value=(connection, "peer.example"),
            ):
                with self.assertRaisesRegex(
                    peer.PeerUnavailable,
                    "deadline exceeded",
                ):
                    peer.transfer_http(
                        peer.PeerSource("https://peer.example"),
                        "a" * 64,
                        "read-token",
                        destination,
                        2,
                        timeout=1.0,
                    )

        self.assertEqual(destination.read_bytes(), b"ab")
        self.assertGreaterEqual(len(timeouts), 2)
        self.assertGreater(timeouts[0], timeouts[-1])

    def test_peer_transfer_rearms_deadline_before_each_underlying_receive(self):
        destination = Path(self.temp.name) / "peer-receive-deadline.tar.gz"
        clock = {"now": 0.0}
        timeouts = []

        class FakeSocket:
            def settimeout(self, value):
                timeouts.append(value)

        class FakeResponse:
            status = 200

            def __init__(self):
                self.chunks = [b"a", b"b"]

            def getheader(self, name, default=None):
                if name == "Content-Length":
                    return "2"
                return default

            def read(self, _size=-1):
                raise AssertionError("buffered response.read must not own the peer deadline")

            def read1(self, _size=-1):
                clock["now"] += 0.6
                if self.chunks:
                    return self.chunks.pop(0)
                return b""

        class FakeConnection:
            def __init__(self):
                self.timeout = 1.0
                self.sock = FakeSocket()
                self.response = FakeResponse()

            def request(self, *_args, **_kwargs):
                return None

            def getresponse(self):
                return self.response

            def close(self):
                return None

        connection = FakeConnection()
        with mock.patch.object(
            peer.time,
            "monotonic",
            side_effect=lambda: clock["now"],
        ):
            with mock.patch.object(
                peer,
                "_connection",
                return_value=(connection, "peer.example"),
            ):
                with self.assertRaisesRegex(
                    peer.PeerUnavailable,
                    "deadline exceeded",
                ):
                    peer.transfer_http(
                        peer.PeerSource("https://peer.example"),
                        "a" * 64,
                        "read-token",
                        destination,
                        2,
                        timeout=1.0,
                    )

        self.assertEqual(destination.read_bytes(), b"ab")
        self.assertGreaterEqual(len(timeouts), 2)
        self.assertGreater(timeouts[0], timeouts[-1])


    def test_peer_server_bounds_client_time_and_active_requests(self):
        server = peer.PeerHTTPServer(
            ("127.0.0.1", 0),
            peer.PeerRequestHandler,
            store=self.store,
            token="read-token",
            drain_marker=None,
            client_timeout_seconds=0.25,
            max_active_requests=1,
        )
        self.addCleanup(server.server_close)

        client = peer.socket.create_connection(server.server_address, timeout=1)
        accepted = None
        try:
            accepted, _ = server.get_request()
            self.assertAlmostEqual(accepted.gettimeout(), 0.25)
        finally:
            if accepted is not None:
                accepted.close()
            client.close()

        self.assertTrue(server._request_slots.acquire(blocking=False))
        try:
            request = mock.Mock()
            with mock.patch.object(server, "shutdown_request") as shutdown:
                server.process_request(request, ("127.0.0.1", 1))
                shutdown.assert_called_once_with(request)
        finally:
            server._request_slots.release()

    def test_peer_probe_and_fetch_use_only_exact_object_identity(self):
        self.publish()
        offer = peer.local_availability(self.store, self.identity.key())
        self.assertIsNotNone(offer)
        self.assertEqual(offer.object_key, self.identity.key())
        self.assertEqual(offer.content_digest, self.identity.archive_digest)
        self.assertEqual(offer.size_bytes, self.archive.stat().st_size)

        calls = []
        destination = Path(self.temp.name) / "peer-products"
        sources = [peer.PeerSource("https://peer-a.example")]

        def probe(source, object_key, token):
            calls.append(("probe", source.url, object_key, token))
            return offer

        def transfer(source, object_key, token, target, size):
            calls.append(("fetch", source.url, object_key, token, size))
            target.write_bytes(self.archive.read_bytes())

        result = peer.fetch_exact(
            self.identity,
            destination,
            sources,
            probe=probe,
            transfer=transfer,
            token_loader=lambda _: "read-token",
        )
        self.assertTrue(result["hit"], result)
        self.assertEqual(result["source"], "peer")
        self.assertEqual(result["bytes_transferred"], self.archive.stat().st_size)
        self.assertEqual(
            (destination / cache.ARCHIVE_NAME).read_bytes(),
            self.archive.read_bytes(),
        )
        self.assertEqual([call[0] for call in calls], ["probe", "fetch"])
        self.assertTrue(all(call[2] == self.identity.key() for call in calls))

    def test_corrupt_peer_object_becomes_a_miss_without_partial_destination(self):
        self.publish()
        offer = peer.local_availability(self.store, self.identity.key())
        destination = Path(self.temp.name) / "corrupt-peer-products"

        def transfer(_source, _key, _token, target, _size):
            target.write_bytes(b"corrupt")

        result = peer.fetch_exact(
            self.identity,
            destination,
            [peer.PeerSource("https://peer-a.example")],
            probe=lambda *_: offer,
            transfer=transfer,
            token_loader=lambda _: "read-token",
        )
        self.assertFalse(result["hit"], result)
        self.assertEqual(result["status"], "miss")
        self.assertFalse(destination.exists())

    def test_peer_death_mid_transfer_falls_through_to_later_peer(self):
        self.publish()
        offer = peer.local_availability(self.store, self.identity.key())
        destination = Path(self.temp.name) / "peer-failover"
        transfers = []

        def transfer(source, _key, _token, target, _size):
            transfers.append(source.url)
            if source.url.endswith("peer-a.example"):
                target.write_bytes(self.archive.read_bytes()[:64])
                raise TimeoutError("peer disappeared")
            target.write_bytes(self.archive.read_bytes())

        result = peer.fetch_exact(
            self.identity,
            destination,
            [
                peer.PeerSource("https://peer-a.example"),
                peer.PeerSource("https://peer-b.example"),
            ],
            probe=lambda *_: offer,
            transfer=transfer,
            token_loader=lambda _: "read-token",
        )
        self.assertTrue(result["hit"], result)
        self.assertEqual(result["source_index"], 1)
        self.assertEqual(
            transfers,
            ["https://peer-a.example", "https://peer-b.example"],
        )

    def test_peer_identity_mismatch_never_uses_filename_equivalence(self):
        self.publish()
        offer = peer.local_availability(self.store, self.identity.key())
        wrong = peer.PeerAvailability(
            object_key="f" * 64,
            schema_generation=offer.schema_generation,
            size_bytes=offer.size_bytes,
            content_digest=offer.content_digest,
        )
        destination = Path(self.temp.name) / "wrong-peer-products"
        result = peer.fetch_exact(
            self.identity,
            destination,
            [peer.PeerSource("https://peer-a.example")],
            probe=lambda *_: wrong,
            transfer=lambda *_: self.fail("identity mismatch must refuse before fetch"),
            token_loader=lambda _: "read-token",
        )
        self.assertFalse(result["hit"], result)
        self.assertFalse(destination.exists())

    def test_consumer_cancellation_cleans_partial_peer_transfer(self):
        self.publish()
        offer = peer.local_availability(self.store, self.identity.key())
        destination = Path(self.temp.name) / "cancelled-peer-products"

        def transfer(_source, _key, _token, target, _size):
            target.write_bytes(self.archive.read_bytes()[:64])
            raise KeyboardInterrupt()

        with self.assertRaises(KeyboardInterrupt):
            peer.fetch_exact(
                self.identity,
                destination,
                [peer.PeerSource("https://peer-a.example")],
                probe=lambda *_: offer,
                transfer=transfer,
                token_loader=lambda _: "read-token",
            )
        self.assertFalse(destination.exists())

    def test_source_drain_blocks_new_transfer_but_keeps_existing_lease_valid(self):
        self.publish()
        draining = {"value": False}
        with peer.open_local_object(
            self.store,
            self.identity.key(),
            draining=lambda: draining["value"],
        ) as opened:
            self.assertEqual(opened.path.read_bytes(), self.archive.read_bytes())
            draining["value"] = True
            self.assertTrue(opened.path.exists())
            with self.assertRaises(peer.PeerUnavailable):
                with peer.open_local_object(
                    self.store,
                    self.identity.key(),
                    draining=lambda: draining["value"],
                ):
                    pass
        result = cache.reclaim(self.store, 0)
        self.assertEqual(result["evicted_objects"], 1)

    def test_six_waiters_share_one_peer_fill_and_publish_one_object(self):
        owner_destination = Path(self.temp.name) / "peer-owner"
        owner = cache.acquire(self.store, self.identity, owner_destination, wait=1)
        self.assertTrue(owner["fill"])
        waiter_destinations = [
            Path(self.temp.name) / f"peer-waiter-{index}" for index in range(6)
        ]
        waiter_results = [None] * 6

        def waiter(index):
            waiter_results[index] = cache.acquire(
                self.store, self.identity, waiter_destinations[index], wait=3
            )

        registrations = 0
        registration_lock = threading.Lock()
        all_registered = threading.Event()
        register_waiter = cache._register_waiter_locked

        def tracked_register(*args, **kwargs):
            nonlocal registrations
            result = register_waiter(*args, **kwargs)
            if result is not None:
                with registration_lock:
                    registrations += 1
                    if registrations == len(waiter_destinations):
                        all_registered.set()
            return result

        threads = [threading.Thread(target=waiter, args=(index,)) for index in range(6)]
        with mock.patch.object(
            cache,
            "_register_waiter_locked",
            side_effect=tracked_register,
        ):
            for thread in threads:
                thread.start()
            self._join_before_teardown(threads)
            self.assertTrue(
                all_registered.wait(REGISTRATION_BOUND_SECONDS),
                "all waiter registrations must exist before peer publication",
            )

        peer_store = cache.Store(Path(self.temp.name) / "peer-source-store")
        token = cache.acquire(
            peer_store,
            self.identity,
            Path(self.temp.name) / "peer-source-owner",
            wait=0,
        )["token"]
        seeded = cache.finalize(
            peer_store,
            self.identity,
            self.archive,
            token=token,
            source_class="github",
            restore_succeeded=True,
            provider_metadata=lambda _: self.provider(),
        )
        self.assertEqual(seeded["status"], "published")
        offer = peer.local_availability(peer_store, self.identity.key())
        fetch_calls = []

        def transfer(_source, _key, _token, target, _size):
            fetch_calls.append(1)
            with peer.open_local_object(
                peer_store, self.identity.key(), draining=lambda: False
            ) as opened:
                target.write_bytes(opened.path.read_bytes())

        peer_result = peer.fetch_exact(
            self.identity,
            owner_destination,
            [peer.PeerSource("https://peer-a.example")],
            probe=lambda *_: offer,
            transfer=transfer,
            token_loader=lambda _: "read-token",
        )
        self.assertTrue(peer_result["hit"])
        with mock.patch.dict(
            os.environ,
            {
                "GITHUB_REPOSITORY": self.identity.repository,
                "GITHUB_RUN_ID": str(self.identity.producer_run_id),
                "GITHUB_RUN_ATTEMPT": str(self.identity.producer_run_attempt),
            },
            clear=False,
        ):
            published = cache.finalize(
                self.store,
                self.identity,
                owner_destination / cache.ARCHIVE_NAME,
                token=owner["token"],
                source_class="peer",
                restore_succeeded=True,
                provider_metadata=cache.same_run_provider_metadata,
            )
        self.assertEqual(published["status"], "published", published)

        for thread in threads:
            thread.join(REGISTRATION_BOUND_SECONDS)
            self.assertFalse(thread.is_alive())
        self.assertEqual(len(fetch_calls), 1)
        self.assertTrue(all(result["hit"] for result in waiter_results))
        self.assertEqual(
            len(list((self.root / "objects" / self.identity.key()[:2]).iterdir())),
            1,
        )

    def test_two_nodes_can_miss_and_install_the_same_peer_object_independently(self):
        source_store = cache.Store(Path(self.temp.name) / "peer-source-two-node")
        token = cache.acquire(
            source_store,
            self.identity,
            Path(self.temp.name) / "source-fill",
            wait=0,
        )["token"]
        cache.finalize(
            source_store,
            self.identity,
            self.archive,
            token=token,
            source_class="github",
            restore_succeeded=True,
            provider_metadata=lambda _: self.provider(),
        )
        offer = peer.local_availability(source_store, self.identity.key())
        roots = [
            cache.Store(Path(self.temp.name) / "node-a"),
            cache.Store(Path(self.temp.name) / "node-b"),
        ]
        results = []
        for index, store in enumerate(roots):
            destination = Path(self.temp.name) / f"node-{index}-product"
            owner = cache.acquire(store, self.identity, destination, wait=0)
            self.assertTrue(owner["fill"])
            fetched = peer.fetch_exact(
                self.identity,
                destination,
                [peer.PeerSource("https://peer-a.example")],
                probe=lambda *_: offer,
                transfer=lambda _source, _key, _token, target, _size: target.write_bytes(
                    self.archive.read_bytes()
                ),
                token_loader=lambda _: "read-token",
            )
            self.assertTrue(fetched["hit"])
            with mock.patch.dict(
                os.environ,
                {
                    "GITHUB_REPOSITORY": self.identity.repository,
                    "GITHUB_RUN_ID": str(self.identity.producer_run_id),
                    "GITHUB_RUN_ATTEMPT": str(self.identity.producer_run_attempt),
                },
                clear=False,
            ):
                results.append(
                    cache.finalize(
                        store,
                        self.identity,
                        destination / cache.ARCHIVE_NAME,
                        token=owner["token"],
                        source_class="peer",
                        restore_succeeded=True,
                        provider_metadata=cache.same_run_provider_metadata,
                    )
                )
        self.assertTrue(all(result["status"] == "published" for result in results))
        self.assertTrue(
            all(store.entry(self.identity.key()).exists() for store in roots)
        )



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_NODE_PRODUCT_CACHE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
