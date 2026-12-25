"""Executable local-only reload and compressed explicit-warmup contracts."""
import fcntl
from functools import partial
import hashlib
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
import multiprocessing
import os
import shutil
import subprocess
import sys
import threading
import time
import unittest
from unittest.mock import patch

import test_local_build_cache_preflight as fixtures
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class CachePolicyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is CachePolicyTests:
            _ensure_fork_pool()

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.fixture = fixtures.PreflightTests()
        self.fixture.setUp()
        self.addCleanup(self.fixture.tearDown)
        self.root = self.fixture.root
        self.repo = self.fixture.repo
        self.cache = self.fixture.cache
        self.destination = self.fixture.destination
        # Preserve a real workspace output: no Ghostty download is needed here.
        (self.repo / "GhosttyKit.xcframework").mkdir()
        (self.repo / "GhosttyKit.xcframework/Info.plist").write_text("existing")
        arch = {"arm64": "ARM64", "x86_64": "X64"}.get(fixtures.preflight.platform.machine(), "unsupported")
        self.namespace = "macOS-" + arch
        self.public = self.root / "public"
        objects = self.public / "v1" / self.namespace / "objects"
        objects.mkdir(parents=True)
        self.remote_archive = objects / (self.fixture.key + ".tar.gz")
        shutil.copyfile(self.fixture.archive, self.remote_archive)
        self.requests = []
        requests = self.requests

        class Handler(SimpleHTTPRequestHandler):
            def do_GET(self):
                requests.append(self.path)
                return super().do_GET()

            def address_string(self):
                return self.client_address[0]

            def log_message(self, *_args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), partial(Handler, directory=str(self.public)))
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self.thread.start()
        self.addCleanup(self.stop_server)
        self.url = "http://127.0.0.1:" + str(self.server.server_port)

    def stop_server(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def invoke(self, *, warm=False, timeout=10):
        receipt = self.root / ("warm.json" if warm else "local.json")
        command = [sys.executable, str(fixtures.ROOT / "scripts/local-build-cache-preflight.py"),
                   "--repo", str(self.repo), "--cache-root", str(self.cache),
                   "--receipt", str(receipt), "--timeout", "30"]
        if warm:
            command += ["--warm"]
        else:
            command += ["--source-packages-dir", str(self.destination)]
        try:
            result = subprocess.run(command, capture_output=True, text=True, timeout=timeout,
                                    env=dict(os.environ, CI_CACHE_R2_PUBLIC_URL=self.url))
        except subprocess.TimeoutExpired:
            self.fail("Local cache lookup blocked behind work it should skip")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(receipt.read_text())

    @_fork_case("CachePolicyTests")
    def test_default_miss_never_contacts_cache_server(self):
        receipt = self.invoke()
        self.assertEqual(self.requests, [])
        self.assertEqual(receipt["swiftpm"]["status"], "miss")
        self.assertFalse(self.destination.exists())

    @_fork_case("CachePolicyTests")
    def test_explicit_compressed_warmup_then_network_free_local_reuse(self):
        receipt = self.invoke(warm=True)
        self.assertEqual(receipt["swiftpm"]["status"], "warmed")
        self.assertFalse(self.destination.exists())
        object_requests = [path for path in self.requests if "/objects/" in path]
        self.assertTrue(object_requests)
        self.assertTrue(all(path.endswith((".tar.gz", ".tar.zst")) for path in object_requests))
        self.assertEqual((self.repo / "GhosttyKit.xcframework/Info.plist").read_text(), "existing")
        self.requests.clear()
        receipt = self.invoke()
        self.assertEqual(receipt["swiftpm"]["status"], "hit")
        self.assertEqual(self.requests, [])
        self.assertEqual((self.destination / "checkouts/package/file.swift").read_text(), "source")
        self.assertFalse((self.destination / "workspace-state.json").exists())

    @_fork_case("CachePolicyTests")
    def test_second_warmup_does_not_download_the_same_seed(self):
        self.invoke(warm=True)
        self.requests.clear()
        receipt = self.invoke(warm=True)
        self.assertEqual(receipt["swiftpm"]["status"], "warmed")
        self.assertEqual(self.requests, [])

    @_fork_case("CachePolicyTests")
    def test_changed_lockfile_can_reuse_a_local_prefix_seed_without_download(self):
        self.invoke(warm=True)
        (self.repo / fixtures.preflight.LOCKFILE).write_bytes(b"different resolved dependencies")
        self.requests.clear()
        receipt = self.invoke()
        self.assertEqual(receipt["swiftpm"]["status"], "hit")
        self.assertEqual(receipt["swiftpm"]["match"], "prefix")
        self.assertEqual(receipt["swiftpm"]["matched_key"], self.fixture.key)
        self.assertEqual(self.requests, [])

    @_fork_case("CachePolicyTests")
    def test_local_miss_does_not_wait_for_shared_download_lock(self):
        origin = hashlib.sha256(self.url.encode()).hexdigest()[:16]
        lock = self.cache / "spm" / origin / self.namespace / (self.fixture.key + ".lock")
        lock.parent.mkdir(parents=True)
        with lock.open("w") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            receipt = self.invoke(timeout=3)
        self.assertEqual(receipt["swiftpm"]["status"], "miss")
        self.assertEqual(self.requests, [])

    @_fork_case("CachePolicyTests")
    def test_uncompressed_response_is_not_published_as_a_seed(self):
        # A compressed suffix is insufficient: the payload must really decode.
        self.remote_archive.write_bytes(b"uncompressed cache payload")
        receipt = self.invoke(warm=True)
        self.assertEqual(receipt["swiftpm"]["status"], "miss")
        self.assertEqual(list(self.cache.rglob("SourcePackages")), [])
        self.assertFalse(self.destination.exists())

    def ghostty_fixture(self):
        shutil.rmtree(self.repo / "GhosttyKit.xcframework")
        revision, checksum = "a" * 40, "b" * 64
        (self.repo / "scripts").mkdir(exist_ok=True)
        (self.repo / "scripts/ghosttykit-checksums.txt").write_text(revision + " " + checksum + "\n")
        return revision, checksum

    @_fork_case("CachePolicyTests")
    def test_local_ghostty_miss_never_invokes_downloader(self):
        revision, _ = self.ghostty_fixture()
        with patch.object(fixtures.preflight.subprocess, "check_output", side_effect=[revision, ""]), \
                patch.object(fixtures.preflight, "run", side_effect=AssertionError("no remote helper")):
            result = fixtures.preflight.seed_ghostty(self.repo, self.cache, time.monotonic() + 10)
        self.assertEqual(result["status"], "miss")
        self.assertFalse((self.repo / "GhosttyKit.xcframework").exists())

    @_fork_case("CachePolicyTests")
    def test_warm_only_ghostty_does_not_install_workspace_output(self):
        revision, checksum = self.ghostty_fixture()
        key = checksum + "-" + fixtures.preflight.GHOSTTY_SEED_RECIPE
        entry = self.cache / "ghostty" / key
        framework = entry / "GhosttyKit.xcframework"
        framework.mkdir(parents=True)
        (framework / "Info.plist").write_text("prepared fixture")
        (entry / "receipt.json").write_text(json.dumps({
            "schema_version": 1, "revision": revision, "archive_sha256": checksum,
            "recipe": fixtures.preflight.GHOSTTY_SEED_RECIPE, "indexed_archives": ["macos/libghostty.a"],
        }))
        with patch.object(fixtures.preflight.subprocess, "check_output", side_effect=[revision, ""]), \
                patch.object(fixtures.preflight, "run", side_effect=AssertionError("seed already local")):
            result = fixtures.preflight.seed_ghostty(self.repo, self.cache, time.monotonic() + 10,
                                                     allow_network=True, warm_only=True)
        self.assertEqual(result["status"], "warmed")
        self.assertFalse(result["verified_install"])
        self.assertFalse((self.repo / "GhosttyKit.xcframework").exists())
        # A simultaneous warmer cannot stall a reader of the complete seed.
        with (entry.parent / (key + ".lock")).open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with patch.object(fixtures.preflight.subprocess, "check_output", side_effect=[revision, ""]):
                result = fixtures.preflight.seed_ghostty(self.repo, self.cache, time.monotonic() + 1)
        self.assertTrue(result["verified_install"])
        self.assertTrue((self.repo / "GhosttyKit.xcframework").is_symlink())


_FORK_CLASSES.update({"CachePolicyTests": CachePolicyTests})


if __name__ == "__main__":
    unittest.main(verbosity=2)
