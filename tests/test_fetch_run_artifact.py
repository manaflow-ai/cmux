#!/usr/bin/env python3
"""scripts/ci/fetch_run_artifact.py against a local fake GitHub API and blob host.

Run 41478567483: signer-dmg-image's two 5-minute download-artifact attempts both ran out on a
nightly Mac and that tip never published. The ranged fetch drops a range that stalls and asks
for the rest again, checks the zip digest, keeps the token off the blob host, and leaves the
destination untouched on failure so download-artifact can take over.
"""
from __future__ import annotations

import base64
from concurrent.futures import ThreadPoolExecutor
import contextlib
import hashlib
import importlib.util
import sys
import io
import json
import os
import shutil
import tempfile
import threading
import time
import unittest
from unittest import mock
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import fetch_run_artifact as fra  # noqa: E402


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4

CLAIMS = {"scp": "Actions.ExampleScope Actions.Results:run-backend:job-backend"}
TOKEN = "e30." + base64.urlsafe_b64encode(json.dumps(CLAIMS).encode()).decode().rstrip("=") + ".sig"
SERVICE = "/twirp/github.actions.results.api.v1.ArtifactService/"


def make_zip(files: dict[str, bytes]) -> bytes:
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_STORED) as zf:
        for name, data in files.items():
            zf.writestr(name, data)
    return buffer.getvalue()


class Fake:
    def __init__(self, blob: bytes, digest: str | None = None):
        self.blob = blob
        self.digest = digest if digest is not None else "sha256:" + hashlib.sha256(blob).hexdigest()
        self.stall_once: set[int] = set()  # range starts whose first request hangs mid-body
        self.stall_from: int | None = None  # every request starting at or past this byte hangs mid-body
        self.blob_auth: list[str] = []
        self.blob_requests: list[str] = []
        self.url_mints = 0
        self.service_calls: list = []
        self.lock = threading.Lock(); self._stop = threading.Event()
        fake = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def reply(self, code: int, body: dict | None = None):
                data = json.dumps(body).encode() if body is not None else b""
                self.send_response(code)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_POST(self):  # noqa: N802
                base = f"http://127.0.0.1:{self.server.server_address[1]}"
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
                with fake.lock:
                    fake.service_calls.append((self.path.removeprefix(SERVICE), body, self.headers.get("Authorization")))
                if self.path == SERVICE + "ListArtifacts":
                    assert (body["workflow_run_backend_id"], body["workflow_job_run_backend_id"]) == ("run-backend", "job-backend")
                    self.reply(200, {"artifacts": [
                        {"workflow_run_backend_id": "run-backend", "workflow_job_run_backend_id": "old-job",
                         "database_id": "4", "name": body["name_filter"], "size": "1"},
                        {"workflow_run_backend_id": "run-backend", "workflow_job_run_backend_id": "upload-job",
                         "database_id": "5", "name": body["name_filter"], "size": str(len(fake.blob)),
                         **({"digest": fake.digest} if fake.digest else {})},
                    ]})
                    return
                if self.path == SERVICE + "GetSignedArtifactURL":
                    assert body == {"workflow_run_backend_id": "run-backend",
                                    "workflow_job_run_backend_id": "upload-job", "name": "art"}, body
                    with fake.lock:
                        fake.url_mints += 1
                        mint = fake.url_mints
                    self.reply(200, {"signed_url": f"{base}/blob?sig={mint}"})
                    return
                self.reply(404)

            def do_GET(self):  # noqa: N802
                if self.path.startswith("/blob"):
                    with fake.lock:
                        fake.blob_auth.append(self.headers.get("Authorization") or "")
                        fake.blob_requests.append(self.headers.get("Range") or "")
                    spec = (self.headers.get("Range") or "").removeprefix("bytes=")
                    start, end = (int(x) for x in spec.split("-"))
                    end = min(end, len(fake.blob) - 1)
                    data = fake.blob[start:end + 1]
                    self.send_response(206)
                    self.send_header("Content-Range", f"bytes {start}-{end}/{len(fake.blob)}")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    with fake.lock:
                        hang = start in fake.stall_once or (fake.stall_from is not None and start >= fake.stall_from)
                        fake.stall_once.discard(start)
                    if hang:
                        self.wfile.write(data[: len(data) // 2])
                        self.wfile.flush()
                        fake._stop.wait(3)
                        self.close_connection = True
                        return
                    self.wfile.write(data)
                    return
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"

    def close(self):
        self._stop.set(); self.server.shutdown()
        self.server.server_close()


class FetchRunArtifact(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._shared_payload = os.urandom(3 * fra.MIN_PART + 12345)
        cls._shared_blob = make_zip({"signed-app.tar": cls._shared_payload, "appcast-arm64.xml": b"<rss/>"})
        cls._shared_digest = "sha256:" + hashlib.sha256(cls._shared_blob).hexdigest()
        cls._shared_chunks: list[tuple[str, bytes]] = []
        for offset in range(0, len(cls._shared_blob), 4 << 20):
            chunk = cls._shared_blob[offset:offset + (4 << 20)]
            cls._shared_chunks.append((hashlib.sha256(chunk).hexdigest(), chunk))

        # Prewarm the three stall-wait tests concurrently so their 1 s stall timeouts overlap.
        base_dir = Path(tempfile.mkdtemp(prefix="fetch-artifact-stall-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        size = -(-len(cls._shared_blob) // 4)

        def run_stall_case(name: str):
            work = base_dir / name
            work.mkdir()
            fake = Fake(cls._shared_blob, digest=cls._shared_digest)
            try:
                dest = work / "signer-app"
                if name == "never_finishes":
                    fake.stall_from = size
                    started = time.monotonic()
                    exc = None
                    try:
                        fra.fetch(fra.Api(fake.base + "/", TOKEN, https_only=False), "art", dest,
                                  parts=8, stall=0.4, attempts=1, budget=10.0)
                    except fra.Failed as err:
                        exc = err
                    return name, {"exc": exc, "elapsed": time.monotonic() - started}
                if name == "stops_short":
                    fake.stall_once.update({size, 2 * size, 3 * size})
                    fra.fetch(fra.Api(fake.base + "/", TOKEN, https_only=False), "art", dest,
                              parts=4, stall=0.4, attempts=1, budget=20.0)
                    return name, {
                        "signed_app": (dest / "signed-app.tar").read_bytes(),
                        "blob_requests": list(fake.blob_requests),
                    }
                if name == "stalled_range":
                    fake.stall_once.add(size)
                    fra.fetch(fra.Api(fake.base + "/", TOKEN, https_only=False), "art", dest,
                              parts=8, stall=0.4, attempts=3, budget=30.0)
                    return name, {
                        "signed_app": (dest / "signed-app.tar").read_bytes(),
                        "blob_requests": list(fake.blob_requests),
                        "url_mints": fake.url_mints,
                    }
                raise AssertionError(f"unknown stall case {name}")
            finally:
                fake.close()

        order = ("never_finishes", "stops_short", "stalled_range")
        workers = min(3, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            cls._stall_cases = dict(pool.map(run_stall_case, order))

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.payload = self._shared_payload
        self.blob = self._shared_blob

    def fake(self, **kwargs) -> Fake:
        if "digest" not in kwargs:
            kwargs["digest"] = self._shared_digest
        fake = Fake(self.blob, **kwargs)
        self.addCleanup(fake.close)
        return fake

    def run_fetch(self, fake: Fake, **kwargs) -> Path:
        dest = self.tmp / "signer-app"
        options = dict(parts=8, stall=1.0, attempts=3, budget=30.0) | kwargs
        fra.fetch(fra.Api(fake.base + "/", TOKEN, https_only=False), "art", dest, **options)
        return dest

    def test_reads_the_artifact_in_ranges_and_unpacks_it(self):
        fake = self.fake()
        dest = self.run_fetch(fake)
        self.assertEqual((dest / "signed-app.tar").read_bytes(), self.payload)
        self.assertEqual((dest / "appcast-arm64.xml").read_bytes(), b"<rss/>")
        self.assertEqual(sorted(p.name for p in dest.parent.iterdir()), ["signer-app"])  # the zip is gone
        # One probe for the size, then one request per range: 4 ranges of at least 16 MiB.
        self.assertEqual(len(fake.blob_requests), 1 + 4)
        self.assertEqual(fake.blob_auth, [""] * len(fake.blob_auth), "the token never goes to the blob host")
        self.assertEqual([call[0] for call in fake.service_calls], ["ListArtifacts", "GetSignedArtifactURL"])
        self.assertEqual({call[2] for call in fake.service_calls}, {f"Bearer {TOKEN}"})

    def prepared_store(self, repo="manaflow-ai/cmux-infra"):
        root = self.tmp / "prepared"
        scoped = root.joinpath(*repo.split("/"))
        chunks = scoped / "chunks"
        manifests = scoped / "archives"
        chunks.mkdir(parents=True)
        manifests.mkdir()
        entries = []
        for digest, payload in self._shared_chunks:
            (chunks / digest).write_bytes(payload)
            entries.append({"sha256": digest, "size": len(payload)})
        manifest = manifests / (self._shared_digest.removeprefix("sha256:") + ".json")
        manifest.write_text(json.dumps({"schema": 1, "chunks": entries}))
        return root, chunks / entries[0]["sha256"]

    def test_prepared_hit_still_authorizes_and_skips_blob_entirely(self):
        root, _ = self.prepared_store()
        fake = self.fake()
        dest = self.run_fetch(fake, prepared_dir=root, repo="manaflow-ai/cmux-infra")
        self.assertEqual((dest / "signed-app.tar").read_bytes(), self.payload)
        self.assertEqual(fake.blob_requests, [])
        self.assertEqual(fake.url_mints, 0)
        self.assertEqual([call[0] for call in fake.service_calls], ["ListArtifacts"])

    def test_corrupt_prepared_chunk_keeps_ranged_fallback(self):
        root, chunk = self.prepared_store()
        chunk.write_bytes(b"corrupted")
        fake = self.fake()
        dest = self.run_fetch(fake, prepared_dir=root, repo="manaflow-ai/cmux-infra")
        self.assertEqual((dest / "signed-app.tar").read_bytes(), self.payload)
        self.assertGreater(len(fake.blob_requests), 1)
        self.assertGreaterEqual(fake.url_mints, 1)

    def test_prepared_cache_cannot_supply_other_repository_or_missing_digest(self):
        root, _ = self.prepared_store()
        for index, (repo, digest) in enumerate((
            ("manaflow-ai/other", None), ("manaflow-ai/cmux-infra", "")
        )):
            with self.subTest(repo=repo, digest=digest):
                fake = self.fake(digest=digest)
                dest = self.tmp / f"fallback-{index}"
                fra.fetch(fra.Api(fake.base + "/", TOKEN, https_only=False), "art", dest,
                          parts=8, stall=1, attempts=3, budget=30,
                          prepared_dir=root, repo=repo)
                self.assertGreater(len(fake.blob_requests), 1)
                self.assertEqual((dest / "signed-app.tar").read_bytes(), self.payload)

    def test_denied_artifact_lookup_does_not_consult_prepared_store(self):
        api = mock.Mock()
        api.artifact.side_effect = fra.Failed("denied")
        with mock.patch.object(fra, "prepared_archive") as prepared:
            with self.assertRaisesRegex(fra.Failed, "denied"):
                fra.fetch(api, "art", self.tmp / "denied", parts=1, stall=1,
                          attempts=1, prepared_dir=self.tmp, repo="manaflow-ai/cmux-infra")
            prepared.assert_not_called()
            api.blob_url.assert_not_called()

    def test_a_stalled_range_resumes_where_it_stopped_with_a_fresh_url(self):
        size = -(-len(self.blob) // 4)
        case = self._stall_cases["stalled_range"]
        self.assertEqual(case["signed_app"], self.payload)
        resumed = [r for r in case["blob_requests"] if r.startswith("bytes=") and size < int(r[6:].split("-")[0]) < 2 * size]
        self.assertEqual(len(resumed), 1, case["blob_requests"])
        self.assertGreaterEqual(case["url_mints"], 2)

    def test_a_digest_mismatch_fails_and_preserves_other_producers_output(self):
        fake = self.fake(digest="sha256:" + "0" * 64)
        with self.assertRaises(fra.Failed):
            self.run_fetch(fake)
        self.assertFalse((self.tmp / "signer-app").exists())
        self.assertEqual(list(self.tmp.iterdir()), [])
        dest = self.tmp / "out"
        dest.mkdir()
        (dest / "partial").write_bytes(b"x")
        rc = fra.main(["--name", "art", "--dest", str(dest), "--stall", "1"])  # no runtime token here
        self.assertEqual(rc, 2)
        os.environ["ACTIONS_RUNTIME_TOKEN"], os.environ["ACTIONS_RESULTS_URL"] = TOKEN, fake.base + "/"
        self.addCleanup(os.environ.pop, "ACTIONS_RUNTIME_TOKEN", None)
        self.addCleanup(os.environ.pop, "ACTIONS_RESULTS_URL", None)
        rc = fra.main(["--name", "art", "--dest", str(dest), "--stall", "1"])  # an http signed URL is refused
        self.assertEqual(rc, 1)
        self.assertEqual((dest / "partial").read_bytes(), b"x")

    def test_a_range_that_never_finishes_fails_instead_of_hanging(self):
        # The failure names the stalled range (its tries ran out), not the join's
        # "still running past the deadline", so the fetch ended on its own bound.
        # A range that never finishes is one whose every request stalls, its resumes too: a stall once is
        # resumed by a later pass (the next test), so it no longer models "never finishes".
        case = self._stall_cases["never_finishes"]
        with self.assertRaisesRegex(fra.Failed, r"range \d+-\d+ stopped at byte"):
            if case["exc"] is not None:
                raise case["exc"]
        self.assertLess(case["elapsed"], 30)

    def test_a_pass_that_stops_short_resumes_only_the_unfinished_bytes(self):
        # run 48966466187, 2026-12-12: one range stopped 22 MB short and the whole blob restarted single-stream.
        size = -(-len(self.blob) // 4)
        case = self._stall_cases["stops_short"]
        self.assertEqual(case["signed_app"], self.payload)
        resumed = [r for r in case["blob_requests"] if r and int(r.removeprefix("bytes=").split("-")[0]) % size]
        self.assertTrue(resumed, case["blob_requests"])  # later passes asked from where each range stopped, not its start

    def test_backend_ids_come_from_the_runtime_token(self):
        self.assertEqual(fra.backend_ids(TOKEN), ("run-backend", "job-backend"))
        with self.assertRaises(fra.Failed):
            fra.backend_ids("not-a-jwt")

    def test_refuses_members_that_leave_the_destination(self):
        archive = self.tmp / "evil.zip"
        archive.write_bytes(make_zip({"../escape": b"x"}))
        with self.assertRaises(fra.Failed):
            fra.extract(archive, self.tmp / "dest")
        self.assertFalse((self.tmp / "escape").exists())

    def test_default_budget_scales_for_large_blobs_and_preserves_explicit_budget(self):
        # Single-arch artifacts (~355 MB) keep the 240 s floor; 1.3 GB universal RC DMGs scale up
        # instead of aborting at 240 s and handing off to single-stream download-artifact.
        self.assertEqual(fra.budget_for_size(0), fra.DEFAULT_BUDGET)
        self.assertEqual(fra.budget_for_size(355_000_000), fra.DEFAULT_BUDGET)
        universal = fra.budget_for_size(1_298_617_905)
        self.assertGreater(universal, 600.0)
        self.assertLessEqual(universal, fra.MAX_AUTO_BUDGET)
        self.assertEqual(fra.budget_for_size(5_000_000_000), fra.MAX_AUTO_BUDGET)
        self.assertEqual(fra.budget_for_size(1_298_617_905, 30.0), 30.0)
        self.assertEqual(fra.budget_for_size(355_000_000, 10.0), 10.0)

    def test_fetch_uses_size_scaled_budget_when_omitted_and_respects_explicit(self):
        fake = self.fake()
        api = fra.Api(fake.base + "/", TOKEN, https_only=False)
        captured: list[float] = []

        class StopRanged:
            def __init__(self, *_args, deadline: float, **_kwargs):
                captured.append(deadline)

            def run(self) -> None:
                raise fra.Failed("stop after capturing deadline")

        with mock.patch.object(fra, "blob_size", return_value=1_298_617_905), \
             mock.patch.object(fra, "Ranged", StopRanged):
            before = time.monotonic()
            with self.assertRaisesRegex(fra.Failed, "stop after capturing deadline"):
                fra.fetch(api, "art", self.tmp / "auto", parts=16, stall=20.0, attempts=5)
            auto_budget = captured[-1] - before
            self.assertGreater(auto_budget, 600.0)
            self.assertLessEqual(auto_budget, fra.MAX_AUTO_BUDGET + 5.0)

            before = time.monotonic()
            with self.assertRaisesRegex(fra.Failed, "stop after capturing deadline"):
                fra.fetch(api, "art", self.tmp / "explicit", parts=16, stall=20.0, attempts=5, budget=45.0)
            explicit_budget = captured[-1] - before
            self.assertGreater(explicit_budget, 40.0)
            self.assertLess(explicit_budget, 50.0)

        seen_budgets: list[float | None] = []

        def fake_fetch(_api, _name, _dest, *, budget, **_kwargs):
            seen_budgets.append(budget)

        os.environ["ACTIONS_RUNTIME_TOKEN"], os.environ["ACTIONS_RESULTS_URL"] = TOKEN, fake.base + "/"
        self.addCleanup(os.environ.pop, "ACTIONS_RUNTIME_TOKEN", None)
        self.addCleanup(os.environ.pop, "ACTIONS_RESULTS_URL", None)
        with mock.patch.object(fra, "fetch", side_effect=fake_fetch):
            self.assertEqual(fra.main(["--name", "art", "--dest", str(self.tmp / "cli-auto")]), 0)
            self.assertEqual(fra.main(["--name", "art", "--dest", str(self.tmp / "cli-exp"), "--budget", "45"]), 0)
        self.assertEqual(seen_budgets, [None, 45.0])


class RuntimeLanIntegration(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.blob = make_zip({"signed-app.tar": b"verified bytes"})
        self.digest = "sha256:" + hashlib.sha256(self.blob).hexdigest()
        self.api = mock.Mock()
        self.api.artifact.return_value = {
            "id": 42, "name": "cmux-rc-signed-app-arm64-abcdef0",
            "digest": self.digest, "size_in_bytes": len(self.blob),
        }

    def fetch(self, **kwargs):
        fra.fetch(self.api, "cmux-rc-signed-app-arm64-abcdef0", self.root / "dest",
                  parts=1, stall=1, attempts=1, budget=20, repo="manaflow-ai/cmux", **kwargs)

    def test_authorized_lan_hit_avoids_blob_and_retains_verified_peer_zip(self):
        lan = mock.Mock()
        def restore(archive, **kwargs):
            self.api.artifact.assert_called_once()
            self.assertLessEqual(kwargs["timeout"], 5)
            archive.write_bytes(self.blob)
            return "lan"
        lan.restore.side_effect = restore
        with mock.patch.object(fra.RuntimeLan, "configured", return_value=lan):
            self.fetch(lan_cache=True)
        self.api.blob_url.assert_not_called()
        self.assertEqual((self.root / "dest/signed-app.tar").read_bytes(), b"verified bytes")
        lan.seed.assert_called_once()

    def test_opt_in_miss_preserves_verified_remote_download_and_seeds_it(self):
        lan = mock.Mock()
        lan.restore.return_value = ""
        self.api.blob_url.return_value = "https://example.invalid/blob"
        with mock.patch.object(fra.RuntimeLan, "configured", return_value=lan), \
             mock.patch.object(fra, "blob_size", return_value=len(self.blob)), \
             mock.patch.object(fra, "Ranged") as ranged:
            ranged.return_value.total = len(self.blob)
            ranged.return_value.ranges = [(0, len(self.blob) - 1)]
            ranged.return_value.retries = 0
            ranged.return_value.run.side_effect = lambda: ranged.call_args.args[3].write_bytes(self.blob)
            self.fetch(lan_cache=True)
        self.api.blob_url.assert_called_once()
        self.assertEqual((self.root / "dest/signed-app.tar").read_bytes(), b"verified bytes")
        lan.seed.assert_called_once()

    def test_denied_lookup_never_configures_lan(self):
        self.api.artifact.side_effect = fra.Failed("denied")
        with mock.patch.object(fra.RuntimeLan, "configured") as config:
            with self.assertRaisesRegex(fra.Failed, "denied"):
                self.fetch(lan_cache=True)
            config.assert_not_called()
        self.api.blob_url.assert_not_called()

    def test_missing_digest_and_wrong_repo_refuse_lan_configuration(self):
        artifact = self.api.artifact.return_value
        env = {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": "17", "GITHUB_SHA": "a" * 40}
        self.assertIsNone(fra.RuntimeLan.configured({**artifact, "digest": ""}, "manaflow-ai/cmux", env))
        self.assertIsNone(fra.RuntimeLan.configured(artifact, "manaflow-ai/other", env))

    def test_corrupt_peer_bytes_are_rejected_without_destination(self):
        from runtime_artifact_lan import RuntimeLan
        cache, peer = mock.Mock(), mock.Mock()
        cache.ARCHIVE_NAME = "app-host-products.tar.gz"
        cache.configured_existing_store.return_value = None
        peer.PeerUnavailable = RuntimeError
        identity = mock.Mock(archive_digest=self.digest[7:])
        lan = RuntimeLan(cache, peer, Path("helper"), identity, len(self.blob))
        def corrupt(_identity, dest, _helper, **kwargs):
            dest.mkdir()
            (dest / cache.ARCHIVE_NAME).write_bytes(b"x" * len(self.blob))
            return {"hit": True}
        peer.lan_fetch_exact.side_effect = corrupt
        archive = self.root / "out.zip"
        self.assertEqual(lan.restore(archive, timeout=10, cancelled=lambda: False), "")
        self.assertFalse(archive.exists())


class RuntimeLocalRetry(unittest.TestCase):
    def setUp(self):
        self.env = {
            "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_REF": "refs/heads/rc/v2.0.0",
            "GITHUB_JOB": "verify-signed-nightly",
        }
        self.name = "cmux-rc-signed-app-arm64-abcdef0"

    def test_default_is_scoped_to_rc_verifier_and_has_rollback(self):
        self.assertTrue(fra.auto_local_cache(self.name, self.env))
        for change in ({"GITHUB_REF": "refs/heads/feat-cmux-next"},
                       {"GITHUB_JOB": "build-sign-notarize-nightly"},
                       {"GITHUB_REPOSITORY": "other/repo"},
                       {"CMUX_RC_RUNTIME_LOCAL_CACHE": "off"}):
            self.assertFalse(fra.auto_local_cache(self.name, self.env | change))
        self.assertFalse(fra.auto_local_cache("cmux-nightly-signed-app-arm64-abcdef0", self.env))
        self.assertFalse(fra.auto_local_cache("cmux-nightly-variant-arm64", self.env))
        self.assertTrue(fra.auto_local_cache(
            "cmux-nightly-variant-arm64", self.env | {"GITHUB_JOB": "verify-final-dmg-nightly"}))

    def test_local_only_miss_never_contacts_peer(self):
        from runtime_artifact_lan import RuntimeLan
        cache, peer = mock.Mock(), mock.Mock()
        cache.configured_existing_store.return_value = None
        peer.PeerUnavailable = RuntimeError
        lan = RuntimeLan(cache, peer, Path("helper"), mock.Mock(), 1)
        with tempfile.TemporaryDirectory() as folder:
            archive = Path(folder) / "out.zip"
            self.assertEqual(lan.restore(archive, timeout=5, cancelled=lambda: False,
                                         allow_peer=False), "")
            self.assertFalse(archive.exists())
        peer.lan_fetch_exact.assert_not_called()

    def test_local_retry_adopts_only_exact_artifact_from_prior_attempt(self):
        from dataclasses import replace
        from runtime_artifact_lan import RuntimeLan, CONTRACT
        import node_product_cache as cache
        import peer_product_source as peer

        payload = b"verified artifact ZIP bytes"
        digest = hashlib.sha256(payload).hexdigest()
        identity = cache.Identity(
            repository="manaflow-ai/cmux", artifact_id=42, provider_digest=digest,
            archive_digest=digest, product_contract=CONTRACT, source_revision="a" * 40,
            producer_run_id=17, producer_run_attempt=2,
        )
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            store = cache.Store(root / "store")
            source = root / "source.zip"
            source.write_bytes(payload)
            prior = replace(identity, producer_run_attempt=1)
            result = cache.seed_nightly(store, prior, source)
            self.assertEqual(result["status"], "seeded", result)
            lan = RuntimeLan(cache, peer, Path("helper"), identity, len(payload))
            with mock.patch.object(cache, "configured_existing_store", return_value=store), \
                 mock.patch.object(peer, "lan_fetch_exact") as fetch:
                out = root / "out.zip"
                self.assertEqual(lan.restore(out, timeout=5, cancelled=lambda: False,
                                             allow_peer=False), "local")
                self.assertEqual(out.read_bytes(), payload)
                # A different artifact ID never adopts these bytes, even
                # when the old source SHA and content digest are identical.
                other = RuntimeLan(cache, peer, Path("helper"),
                                   replace(identity, artifact_id=43), len(payload))
                wrong = root / "wrong.zip"
                self.assertEqual(other.restore(wrong, timeout=5, cancelled=lambda: False,
                                               allow_peer=False), "")
                self.assertFalse(wrong.exists())
                fetch.assert_not_called()


class PreparedIntegrity(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.repo = "manaflow-ai/cmux-infra"
        self.store = self.root / self.repo
        chunks = self.store / "chunks"
        manifests = self.store / "archives"
        chunks.mkdir(parents=True)
        manifests.mkdir()
        payloads = [b"first chunk", b"second chunk", b"third chunk"]
        self.payload = b"".join(payloads)
        digest = hashlib.sha256(self.payload).hexdigest()
        self.artifact = {"size_in_bytes": str(len(self.payload)), "digest": "sha256:" + digest}
        self.entries = []
        for payload in payloads:
            key = hashlib.sha256(payload).hexdigest()
            (chunks / key).write_bytes(payload)
            self.entries.append({"sha256": key, "size": len(payload)})
        self.manifest = manifests / (digest + ".json")
        self.manifest.write_text(json.dumps({"schema": 1, "chunks": self.entries}))
        self.dest = self.root / "out.zip"

    def assert_miss(self, artifact=None, repo=None, **kwargs):
        self.assertFalse(fra.prepared_archive(
            self.root, self.repo if repo is None else repo,
            self.artifact if artifact is None else artifact, self.dest, **kwargs))
        self.assertFalse(self.dest.exists())
        self.assertFalse(self.dest.with_suffix(".prepared").exists())

    def test_invalid_metadata_and_scope_are_misses(self):
        for size in (None, True, -1, "9" * 5000, len(self.payload) + 1):
            with self.subTest(size=repr(size)[:20]):
                self.assert_miss(artifact={**self.artifact, "size_in_bytes": size})
        self.assert_miss(artifact={**self.artifact, "digest": "wrong"})
        self.assert_miss(repo="../cmux-infra")

    def test_reordered_chunks_cannot_pass_whole_archive_verification(self):
        self.manifest.write_text(json.dumps({"schema": 1, "chunks": self.entries[::-1]}))
        self.assert_miss()

    def test_symlink_chunk_is_a_cache_miss(self):
        path = self.store / "chunks" / self.entries[0]["sha256"]
        target = self.root / "same-bytes"
        target.write_bytes(path.read_bytes())
        path.unlink()
        path.symlink_to(target)
        self.assert_miss()

    def test_cancellation_during_reconstruction_cleans_private_partial(self):
        checks = iter((False, False, True))
        self.assert_miss(cancelled=lambda: next(checks))


class SetupDeadline(unittest.TestCase):
    def test_initial_requests_share_the_explicit_budget(self):
        now = [100.0]
        api = mock.Mock()
        artifact = {"id": 1, "digest": ""}
        seen = []

        def lookup(name, *, timeout):
            seen.append(("lookup", timeout))
            now[0] += 3
            return artifact

        def signed(found, *, timeout):
            self.assertIs(found, artifact)
            seen.append(("signed", timeout))
            now[0] += 2
            return "https://example.invalid/blob"

        api.artifact.side_effect = lookup
        api.blob_url.side_effect = signed
        with tempfile.TemporaryDirectory() as folder, \
                mock.patch.object(fra, "setup_clock", lambda: now[0]), \
                mock.patch.object(fra, "blob_size") as probe:
            with self.assertRaisesRegex(fra.Failed, "budget exhausted before blob size probe"):
                fra.fetch(api, "art", Path(folder) / "dest", parts=1, stall=10, attempts=1, budget=5)
            probe.assert_not_called()
        self.assertEqual(seen, [("lookup", 5.0), ("signed", 2.0)])

    def test_expired_lookup_never_mints_a_url(self):
        now = [100.0]
        api = mock.Mock()

        def lookup(name, *, timeout):
            now[0] += timeout
            return {"id": 1}

        api.artifact.side_effect = lookup
        with tempfile.TemporaryDirectory() as folder, \
                mock.patch.object(fra, "setup_clock", lambda: now[0]):
            with self.assertRaisesRegex(fra.Failed, "budget exhausted before signed URL request"):
                fra.fetch(api, "art", Path(folder) / "dest", parts=1, stall=10, attempts=1, budget=1)
        api.blob_url.assert_not_called()

    def test_lookup_forwards_its_deadline_to_the_http_adapter(self):
        api = fra.Api("https://example.invalid/", TOKEN)
        with mock.patch.object(api, "_call", return_value={"artifacts": [{"name": "art", "database_id": 1}]}) as call:
            self.assertEqual(api.artifact("art", timeout=0.25)["id"], 1)
        self.assertEqual(call.call_args.kwargs["timeout"], 0.25)

    def test_invalid_budget_never_contacts_artifact_service(self):
        for budget in (0, -1, float("nan"), float("inf")):
            with self.subTest(budget=budget):
                api = mock.Mock()
                with self.assertRaisesRegex(fra.Failed, "positive and finite"):
                    fra.fetch(api, "art", Path("unused"), parts=1, stall=10, attempts=1, budget=budget)
                api.artifact.assert_not_called()


class RangeWorkers(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.archive = Path(tmp.name) / "archive.zip"

    def ranged(self, deadline):
        return fra.Ranged(mock.Mock(), {}, "https://example.invalid/blob", self.archive, 8,
                          parts=1, stall=1, attempts=1, deadline=deadline)

    def test_unexpected_worker_failure_reaches_the_caller(self):
        ranged = self.ranged(time.monotonic() + 10)
        with mock.patch.object(ranged, "part", side_effect=ValueError("malformed response")):
            with self.assertRaisesRegex(fra.Failed, "range 0-7 worker failed: ValueError"):
                ranged.run()

    def test_timed_out_worker_keeps_its_own_descriptor(self):
        # Force the join deadline into the past while the worker is held by a
        # barrier; no real HTTP call or arbitrary sleep is involved.
        ranged = self.ranged(time.monotonic() - 10)
        entered, release = threading.Event(), threading.Event()
        seen, errors = [], []

        def part(fd, start, end):
            seen.append((fd, threading.current_thread()))
            entered.set()
            if not release.wait(10):
                raise RuntimeError("fixture release missing")
            try:
                os.pwrite(fd, b"old", start)
            except OSError as error:
                errors.append(error)

        try:
            with mock.patch.object(ranged, "part", side_effect=part):
                with self.assertRaisesRegex(fra.Failed, "still running past the deadline"):
                    ranged.run()
                self.assertTrue(entered.wait(5))
                # A fallback may remove the failed archive and use its name
                # again. The old worker must retain only the original inode.
                fd, _ = seen[0]
                self.assertEqual(os.fstat(fd).st_size, 8)
                self.archive.unlink()
                self.archive.write_bytes(b"replacement")
        finally:
            release.set()
            if seen:
                seen[0][1].join(5)
                self.assertFalse(seen[0][1].is_alive())
        self.assertEqual(errors, [])
        self.assertEqual(self.archive.read_bytes(), b"replacement")
        with self.assertRaises(OSError):
            os.fstat(seen[0][0])

    def test_thread_start_failure_closes_its_duplicate_descriptor(self):
        ranged = self.ranged(time.monotonic() + 10)
        real_dup = os.dup
        duplicates = []

        def duplicate(fd):
            new_fd = real_dup(fd)
            duplicates.append(new_fd)
            return new_fd

        with mock.patch.object(os, "dup", side_effect=duplicate), \
                mock.patch.object(threading.Thread, "start", side_effect=RuntimeError("no threads")):
            with self.assertRaisesRegex(fra.Failed, "could not start range 0-7"):
                ranged.run()
        self.assertEqual(len(duplicates), 1)
        with self.assertRaises(OSError):
            os.fstat(duplicates[0])


class RangeIntegrity(unittest.TestCase):
    def setUp(self):
        self.file = tempfile.TemporaryFile()
        self.addCleanup(self.file.close)
        self.file.write(b"abcdefgh")
        self.file.flush()
        self.api = mock.Mock()
        self.api.blob_url.return_value = "https://example.invalid/renewed"
        clock = mock.Mock()
        clock.monotonic.return_value = 10.0
        patch = mock.patch.object(fra, "time", clock)
        patch.start()
        self.addCleanup(patch.stop)

    def ranged(self, attempts=1):
        return fra.Ranged(self.api, {}, "https://example.invalid/old", Path("unused"), 8,
                          parts=1, stall=1, attempts=attempts, deadline=20)

    def response(self, content_range, data):
        headers = {} if content_range is None else {"Content-Range": content_range}
        return mock.Mock(status=206, headers=headers, read=mock.Mock(side_effect=data))

    def contents(self):
        return os.pread(self.file.fileno(), 8, 0)

    def test_bad_content_range_is_rejected_before_writing(self):
        for value in (None, "bytes 4-7/8", "bytes 0-3/9", "bytes 0-4/8"):
            with self.subTest(value=value):
                answer = self.response(value, [b"WXYZ"])
                ranged = self.ranged()
                with mock.patch.object(fra.deadline_http, "stream", return_value=contextlib.nullcontext(answer)):
                    ranged.part(self.file.fileno(), 0, 3)
                self.assertEqual(ranged.errors, ["range 0-3 stopped at byte 0"])
                answer.read.assert_not_called()
                self.assertEqual(self.contents(), b"abcdefgh")

    def test_short_writes_are_completed(self):
        answer = self.response("bytes 0-3/8", [b"WXYZ"])
        write = os.pwrite
        with mock.patch.object(fra.deadline_http, "stream", return_value=contextlib.nullcontext(answer)), \
                mock.patch.object(os, "pwrite", side_effect=lambda fd, data, offset: write(fd, data[:2], offset)):
            ranged = self.ranged()
            ranged.part(self.file.fileno(), 0, 3)
        self.assertEqual(ranged.errors, [])
        self.assertEqual(self.contents(), b"WXYZefgh")

    def test_retry_resumes_from_written_prefix(self):
        write = os.pwrite
        requests = []
        calls = 0

        def interrupted(fd, data, offset):
            nonlocal calls
            calls += 1
            if calls == 1:
                return write(fd, data[:2], offset)
            if calls == 2:
                raise OSError("interrupted write")
            return write(fd, data, offset)

        def stream(req, *args, **kwargs):
            spec = req.get_header("Range")
            requests.append(spec)
            if spec == "bytes=0-3":
                return contextlib.nullcontext(self.response("bytes 0-3/8", [b"WXYZ"]))
            return contextlib.nullcontext(self.response("bytes 2-3/8", [b"YZ"]))

        with mock.patch.object(fra.deadline_http, "stream", side_effect=stream), \
                mock.patch.object(os, "pwrite", side_effect=interrupted):
            ranged = self.ranged(attempts=2)
            ranged.part(self.file.fileno(), 0, 3)
        self.assertEqual(requests, ["bytes=0-3", "bytes=2-3"])
        self.assertEqual(ranged.errors, [])
        self.assertEqual(self.contents(), b"WXYZefgh")

    def test_zero_write_is_an_error(self):
        answer = self.response("bytes 0-3/8", [b"WXYZ"])
        with mock.patch.object(fra.deadline_http, "stream", return_value=contextlib.nullcontext(answer)), \
                mock.patch.object(os, "pwrite", return_value=0):
            ranged = self.ranged()
            ranged.part(self.file.fileno(), 0, 3)
        self.assertEqual(ranged.errors, ["range 0-3 stopped at byte 0"])
        self.assertEqual(self.contents(), b"abcdefgh")

    def test_overlong_read_cannot_overwrite_neighbor(self):
        answer = self.response("bytes 0-3/8", [b"WXYZ!?"])
        with mock.patch.object(fra.deadline_http, "stream", return_value=contextlib.nullcontext(answer)):
            ranged = self.ranged()
            ranged.part(self.file.fileno(), 0, 3)
        self.assertEqual(ranged.errors, ["range 0-3 stopped at byte 0"])
        self.assertEqual(self.contents(), b"abcdefgh")

    def test_probe_requires_exact_interval_and_one_byte(self):
        for value, data in ((None, b"x"), ("bytes 1-1/8", b"x"), ("bytes 0-1/8", b"x"),
                            ("bytes 0-0/0", b"x"), ("bytes 0-0/8", b""), ("bytes 0-0/8", b"xx")):
            with self.subTest(value=value, data=data), mock.patch.object(
                    fra.deadline_http, "stream", return_value=contextlib.nullcontext(self.response(value, [data]))):
                with self.assertRaises(fra.Failed):
                    fra.blob_size("https://example.invalid/blob", 1, 20)
        with mock.patch.object(fra.deadline_http, "stream", return_value=contextlib.nullcontext(
                self.response("bytes 0-0/8", [b"x"]))):
            self.assertEqual(fra.blob_size("https://example.invalid/blob", 1, 20), 8)


class RangedRetryBudget(unittest.TestCase):
    def exercise(self, attempts, budget):
        now = [10.0]
        clock = mock.Mock()
        clock.monotonic.side_effect = lambda: now[0]

        def sleep(seconds):
            now[0] += seconds

        clock.sleep.side_effect = sleep
        api = mock.Mock()
        api.blob_url.return_value = "https://example.invalid/renewed"
        artifact = {"id": 7}
        ranged = fra.Ranged(api, artifact, "https://example.invalid/old", Path("unused"), 16,
                            parts=1, stall=1, attempts=attempts, deadline=10.0 + budget)
        with mock.patch.object(fra, "time", clock), mock.patch.object(
                fra.deadline_http, "stream", side_effect=fra.Failed("stall")) as stream:
            ranged.part(-1, 0, 15)
        self.assertEqual(ranged.errors, ["range 0-15 stopped at byte 0"])
        return clock, api, artifact, stream

    def test_last_attempt_does_not_sleep_or_mint_unused_url(self):
        clock, api, _, stream = self.exercise(attempts=1, budget=10)
        clock.sleep.assert_not_called()
        api.blob_url.assert_not_called()
        self.assertEqual(stream.call_count, 1)

    def test_backoff_cannot_outlive_the_remaining_budget(self):
        clock, api, _, stream = self.exercise(attempts=3, budget=1)
        clock.sleep.assert_called_once_with(1.0)
        api.blob_url.assert_not_called()
        self.assertEqual(stream.call_count, 1)

    def test_refresh_uses_only_time_left_in_shared_budget(self):
        clock, api, artifact, stream = self.exercise(attempts=2, budget=3)
        clock.sleep.assert_called_once_with(2)
        api.blob_url.assert_called_once_with(artifact, timeout=1.0)
        self.assertEqual(stream.call_count, 2)

    def test_blob_url_forwards_the_timeout_to_the_http_call(self):
        api = fra.Api("https://example.invalid/", TOKEN)
        artifact = {"run": "run", "job": "job", "name": "art"}
        with mock.patch.object(fra.deadline_http, "request",
                               return_value=(200, b'{"signed_url":"https://example.invalid/blob"}', {})) as request:
            self.assertEqual(api.blob_url(artifact, timeout=0.5), "https://example.invalid/blob")
        self.assertEqual(request.call_args.args[1], 0.5)


class OrphanSafety(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def test_orphaned_main_does_not_delete_fallback_destination(self):
        # Run 48783133945 attempt 2 (job 150086964868): actions/github-script timed out at 5 min,
        # leaving fetch_run_artifact.py running until its scaled budget expired; its error handler
        # then called shutil.rmtree(dest) and wiped final-dmg/ extracted by actions/download-artifact.
        dest = self.tmp / "final-dmg"
        dest.mkdir()
        dmg = dest / "cmux-rc-macos-x86_64.dmg"
        dmg.write_bytes(b"fallback-dmg")

        ppid = [4242]

        def orphaned_fetch(*_args, **_kwargs):
            ppid[0] = 1
            raise fra.Failed("deadline passed")

        os.environ["ACTIONS_RUNTIME_TOKEN"], os.environ["ACTIONS_RESULTS_URL"] = TOKEN, "https://example.invalid/"
        self.addCleanup(os.environ.pop, "ACTIONS_RUNTIME_TOKEN", None)
        self.addCleanup(os.environ.pop, "ACTIONS_RESULTS_URL", None)
        with mock.patch.object(fra.os, "getppid", side_effect=lambda: ppid[0]), \
             mock.patch.object(fra, "fetch", side_effect=orphaned_fetch):
            rc = fra.main(["--name", "art", "--dest", str(dest)])
        self.assertEqual(rc, 1)
        self.assertEqual(dmg.read_bytes(), b"fallback-dmg")

    def test_orphaned_fetch_never_overwrites_destination_and_cleans_staging(self):
        dest = self.tmp / "final-dmg"
        dmg = dest / "cmux-rc-macos-x86_64.dmg"

        blob = make_zip({"cmux-rc-macos-x86_64.dmg": b"stale-ranged"})
        api = mock.Mock()
        api.artifact.return_value = {"id": 99, "name": "art", "run": "r", "job": "j",
                                     "digest": "sha256:" + hashlib.sha256(blob).hexdigest()}
        api.blob_url.return_value = "https://example.invalid/blob"

        ppid = [4242]

        class WriteAndOrphan:
            def __init__(self, _api, _artifact, _url, out: Path, _total: int, **_kwargs):
                self.out = out
                self.total = len(blob)
                self.ranges = [(0, len(blob) - 1)]
                self.retries = 0

            def run(self) -> None:
                self.out.write_bytes(blob)
                dest.mkdir()
                dmg.write_bytes(b"fallback-dmg")
                ppid[0] = 1

        with mock.patch.object(fra.os, "getppid", side_effect=lambda: ppid[0]), \
             mock.patch.object(fra, "blob_size", return_value=len(blob)), \
             mock.patch.object(fra, "Ranged", WriteAndOrphan):
            with self.assertRaisesRegex(fra.Failed, "parent process exited"):
                fra.fetch(api, "art", dest, parts=1, stall=1.0, attempts=1, budget=30.0, parent_pid=4242)
        self.assertEqual(dmg.read_bytes(), b"fallback-dmg")
        self.assertEqual([p.name for p in self.tmp.iterdir()], ["final-dmg"])

    def test_orphaned_ranged_part_stops_immediately_without_retrying(self):
        api = mock.Mock()
        ranged = fra.Ranged(api, {"id": 7}, "https://example.invalid/blob", self.tmp / "out.zip", 16,
                            parts=1, stall=1.0, attempts=3, deadline=time.monotonic() + 60.0, parent_pid=4242)
        with mock.patch.object(fra.os, "getppid", return_value=1), \
             mock.patch.object(fra.deadline_http, "stream") as stream:
            ranged.part(-1, 0, 15)
        stream.assert_not_called()
        api.blob_url.assert_not_called()
        self.assertEqual(ranged.retries, 0)
        self.assertEqual(ranged.errors, ["range 0-15 stopped at byte 0"])


    def test_competing_destination_survives_even_when_parent_is_alive(self):
        dest = self.tmp / "final-dmg"
        blob = make_zip({"cmux-rc-macos-x86_64.dmg": b"ranged"})
        api = mock.Mock()
        api.artifact.return_value = {"id": 99, "digest": "sha256:" + hashlib.sha256(blob).hexdigest()}
        api.blob_url.return_value = "https://example.invalid/blob"

        class Writer:
            def __init__(self, _api, _artifact, _url, out, _total, **_kwargs):
                self.out = out

            def run(self):
                self.out.write_bytes(blob)

        real_extract = fra.extract

        def extract_with_competitor(archive, staging):
            names = real_extract(archive, staging)
            dest.mkdir()
            (dest / "fallback.dmg").write_bytes(b"fallback")
            return names

        with mock.patch.object(fra, "blob_size", return_value=len(blob)), \
             mock.patch.object(fra, "Ranged", Writer), \
             mock.patch.object(fra, "extract", side_effect=extract_with_competitor):
            with self.assertRaises(OSError):
                fra.fetch(api, "art", dest, parts=1, stall=1, attempts=1, budget=30)
        self.assertEqual((dest / "fallback.dmg").read_bytes(), b"fallback")
        self.assertEqual([p.name for p in self.tmp.iterdir()], ["final-dmg"])




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_FETCH_RUN_ARTIFACT_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    classes = []
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            methods = loader.getTestCaseNames(obj)
            if methods:
                classes.append(obj)
                for method in methods:
                    work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    setup_mod = globals().get("setUpModule")
    teardown_mod = globals().get("tearDownModule")
    setup_classes = []
    if callable(setup_mod):
        setup_mod()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        for cls in classes:
            cls.setUpClass()
            setup_classes.append(cls)
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        for cls in reversed(setup_classes):
            try:
                cls.tearDownClass()
            finally:
                cls.doClassCleanups()
        if callable(teardown_mod):
            teardown_mod()
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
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
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
