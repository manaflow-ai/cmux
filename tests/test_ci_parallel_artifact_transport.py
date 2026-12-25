#!/usr/bin/env python3
"""Contract checks for the parallel GitHub artifact transport.

The transport only changes how the pinned exact-ID ZIP is read. Identity,
provider digest, and the inner archive SHA-256 stay mandatory, and every miss
must leave the canonical actions/download-artifact step enabled.
"""

import hashlib
import importlib.util
import io
import lzma
import os
import sys
import tempfile
import unittest
import zipfile
import zlib

import yaml
from unittest import mock
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
spec = importlib.util.spec_from_file_location(
    "parallel_artifact_download", ROOT / "scripts/ci/parallel_artifact_download.py"
)
transport = importlib.util.module_from_spec(spec)
spec.loader.exec_module(transport)

WORKFLOW = (ROOT / ".github/workflows/ci-macos.yml").read_text(encoding="utf-8")
CONSUMERS = ("cli-product-tests",)
SOURCE_ORDER = (
    "Try node-local compiled product cache",
    "Try trusted fleet peer artifact source",
    "Try shared R2 artifact transport",
    "Try parallel GitHub artifact transport",
    "Download compiled test product",
)


def job_block(name: str) -> str:
    start = WORKFLOW.index(f"\n  {name}:\n")
    end = WORKFLOW.find("\n  ", WORKFLOW.index("\n    steps:", start))
    while end != -1 and WORKFLOW[end + 3:end + 4] in (" ", "\n", "#"):
        end = WORKFLOW.find("\n  ", end + 1)
    return WORKFLOW[start:end if end != -1 else len(WORKFLOW)]


def step_block(block: str, name: str) -> str:
    start = block.index(f"      - name: {name}\n")
    rest = block[start:]
    following = rest.find("\n      - name:", 1)
    return rest if following == -1 else rest[:following]


def make_zip(member: str, payload: bytes) -> bytes:
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_STORED) as zipped:
        zipped.writestr(member, payload)
    return buffer.getvalue()


class WorkflowWiringTests(unittest.TestCase):
    def test_parallel_transport_runs_after_every_cheaper_source(self):
        for job in CONSUMERS:
            block = job_block(job)
            positions = [block.index(f"- name: {name}") for name in SOURCE_ORDER]
            self.assertEqual(positions, sorted(positions), job)

    def test_parallel_transport_is_optional_and_run_scoped(self):
        for job in CONSUMERS:
            step = step_block(job_block(job), "Try parallel GitHub artifact transport")
            self.assertIn("id: parallel-products", step)
            self.assertIn("continue-on-error: true", step)
            self.assertIn("run: python3 scripts/ci/parallel_artifact_download.py", step)
            self.assertIn("ARTIFACT_ID: ${{ needs.macos-compile-admission.outputs.artifact_id }}", step)
            self.assertIn(
                "ARTIFACT_PROVIDER_DIGEST: ${{ needs.macos-compile-admission.outputs.artifact_digest }}", step
            )
            for guard in (
                "steps.node-products.outputs.hit != 'true'",
                "steps.peer-products.outputs.hit != 'true'",
                "steps.r2-products.outputs.hit != 'true'",
            ):
                self.assertIn(guard, step, job)

    def test_fallback_download_has_a_bounded_transfer_wait(self):
        # A failed ranged fast path falls back to one actions/download-artifact
        # stream. Mini telemetry saw that fallback hold an app-host runner for
        # 25–50 minutes while the tests themselves took minutes; bound the
        # action so a dead or crawling stream cannot consume the whole job.
        action = (ROOT / ".github/actions/download-test-product/action.yml").read_text(encoding="utf-8")
        step_start = action.index("    - name: Download artifact\n")
        step_end = action.find("\n    - name:", step_start + 1)
        step = action[step_start:step_end if step_end >= 0 else len(action)]
        self.assertIn("uses: actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131", step)
        self.assertNotIn("timeout-minutes: 15", step)
        for workflow_name in ("ci-macos.yml",):
            workflow = (ROOT / ".github/workflows" / workflow_name).read_text(encoding="utf-8")
            uses = "        uses: ./.github/actions/download-test-product\n"
            occurrences = workflow.count(uses)
            self.assertGreater(occurrences, 0, workflow_name)
            self.assertEqual(
                occurrences,
                workflow.count("        timeout-minutes: 15\n" + uses),
                workflow_name,
            )

    def test_restore_step_records_the_transport_it_used(self):
        for job in CONSUMERS:
            step = step_block(job_block(job), "Restore compiled test product")
            self.assertIn("CMUX_PARALLEL_PRODUCT_HIT: ${{ steps.parallel-products.outputs.hit }}", step)
        script = (ROOT / "scripts/ci/restore-app-host-test-product.sh").read_text(encoding="utf-8")
        self.assertIn('"github-parallel" if parallel_hit else', script)
        self.assertIn('echo "$EXPECTED_SHA256  $archive" | shasum -a 256 -c -', script)

    def test_restore_does_not_wait_on_a_busy_canonical_root(self):
        script = (ROOT / "scripts/ci/restore-app-host-test-product.sh").read_text(encoding="utf-8")
        self.assertIn("CMUX_CI_RUNTIME_SOURCE_ROOT=/private/tmp/cmux-test-source", script)
        self.assertIn('scripts/ci/canonical-build-root.sh --runtime-source "$PWD"', script)
        self.assertNotIn("glaeda-canonical-root", script)
        self.assertNotIn("--wait 0", script)

    def test_cli_product_lane_keeps_the_consumer_transport_chain(self):
        # cli-product-tests restores the compiled product without layers, so it
        # must keep the fast sources, route check and cache finalize.
        block = job_block("cli-product-tests")
        order = (
            "Verify GitHub-hosted route",
            "Checkout",
            "Try node-local compiled product cache",
            "Try trusted fleet peer artifact source",
            "Try shared R2 artifact transport",
            "Try parallel GitHub artifact transport",
            "Download compiled test product",
            "Restore compiled test product",
            "Finalize node-local compiled product cache",
        )
        positions = [block.index(f"- name: {name}\n") for name in order]
        self.assertEqual(positions, sorted(positions))
        parallel = step_block(block, "Try parallel GitHub artifact transport")
        self.assertIn("steps.r2-products.outputs.hit != 'true'", parallel)
        download = step_block(block, "Download compiled test product")
        self.assertIn("steps.parallel-products.outputs.hit != 'true'", download)
        restore = step_block(block, "Restore compiled test product")
        for key in ("CMUX_R2_PRODUCT_HIT", "CMUX_PARALLEL_PRODUCT_HIT", "CMUX_ARTIFACT_R2_RESULT"):
            self.assertIn(f"{key}: ", restore)
        finalize = step_block(block, "Finalize node-local compiled product cache")
        self.assertIn("if: always()", finalize)
        self.assertIn("CMUX_NODE_PRODUCT_CACHE_LEASE: ${{ steps.node-products.outputs.lease }}", finalize)
        self.assertIn("node_product_cache.py finalize", finalize)
        jobs = _safe_load_yaml(WORKFLOW)["jobs"]
        # The R2 transport needs id-token to mint its token.
        self.assertEqual(jobs["cli-product-tests"]["permissions"],
                         {"contents": "read", "actions": "read", "id-token": "write"})


class RangeAssemblyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="cmux-parallel-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_ranges_reassemble_the_exact_payload(self):
        payload = os.urandom(70_000)
        target = self.root / "out.bin"

        def fetch(url, start, end, fd, deadline):
            os.pwrite(fd, payload[start:end + 1], start)

        transport.download_ranges(lambda: "https://blob.example/x", target, len(payload),
                                  connections=4, chunk_bytes=4096, fetch=fetch)
        self.assertEqual(target.read_bytes(), payload)

    def test_a_failing_range_fails_the_transfer(self):
        target = self.root / "out.bin"

        def fetch(url, start, end, fd, deadline):
            if start:
                raise transport.TransportError("boom")
            os.pwrite(fd, b"\0" * (end + 1 - start), start)

        with self.assertRaises(transport.TransportError):
            transport.download_ranges(lambda: "https://blob.example/x", target, 8192,
                                      connections=2, chunk_bytes=4096, deadline_seconds=1, fetch=fetch)

    def test_oversized_artifacts_are_refused(self):
        with self.assertRaises(transport.TransportError):
            transport.download_ranges(lambda: "https://blob.example/x", self.root / "out.bin",
                                      transport.MAX_BYTES + 1, fetch=lambda *a: None)


class RangeDeadlineTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="cmux-parallel-deadline-")
        self.addCleanup(self.temp.cleanup)
        self.target = Path(self.temp.name) / "out.bin"
        self.clock = 0.0
        self.sleeps = []

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.clock += seconds

    def download(self, factory, fetch, *, deadline_seconds=1, size=1, connections=1):
        with mock.patch.object(transport.time, "monotonic", side_effect=lambda: self.clock), \
                mock.patch.object(transport.time, "sleep", side_effect=self.sleep):
            transport.download_ranges(factory, self.target, size, connections=connections,
                                      chunk_bytes=1, deadline_seconds=deadline_seconds, fetch=fetch)

    def test_expired_budget_does_not_resolve_initial_url(self):
        factory = mock.Mock(return_value="https://blob.example/initial")
        fetch = mock.Mock()
        with self.assertRaises(transport.TransportError):
            self.download(factory, fetch, deadline_seconds=0)
        factory.assert_not_called()
        fetch.assert_not_called()
        self.assertEqual(self.sleeps, [])

    def test_slow_initial_url_resolution_does_not_start_a_fetch(self):
        def factory():
            self.clock = 1.0
            return "https://blob.example/initial"

        fetch = mock.Mock(side_effect=lambda url, start, end, fd, deadline: os.pwrite(fd, b"x", start))
        with self.assertRaises(transport.TransportError):
            self.download(factory, fetch)
        fetch.assert_not_called()
        self.assertEqual(self.sleeps, [])

    def test_expired_403_does_not_renew_the_url(self):
        factory = mock.Mock(return_value="https://blob.example/initial")

        def forbidden(*args):
            self.clock = 1.0
            raise transport.urllib.error.HTTPError(args[0], 403, "expired", {}, None)

        fetch = mock.Mock(side_effect=forbidden)
        with self.assertRaises(transport.TransportError):
            self.download(factory, fetch)
        factory.assert_called_once()
        fetch.assert_called_once()
        self.assertEqual(self.sleeps, [])

    def test_slow_url_renewal_does_not_sleep_or_start_another_fetch(self):
        def renew():
            self.clock = 1.0
            return "https://blob.example/renewed"

        factory = mock.Mock()
        factory.side_effect = lambda: renew() if factory.call_count > 1 else "https://blob.example/initial"
        fetch = mock.Mock(side_effect=transport.urllib.error.HTTPError("url", 403, "expired", {}, None))
        with self.assertRaises(transport.TransportError):
            self.download(factory, fetch)
        self.assertEqual(factory.call_count, 2)
        fetch.assert_called_once()
        self.assertEqual(self.sleeps, [])

    def test_last_attempt_does_not_renew_or_sleep(self):
        factory = mock.Mock(return_value="https://blob.example/initial")
        def forbidden(url, *args):
            raise transport.urllib.error.HTTPError(url, 403, "expired", {}, None)

        fetch = mock.Mock(side_effect=forbidden)
        with self.assertRaises(transport.TransportError):
            self.download(factory, fetch, deadline_seconds=60)
        self.assertEqual(fetch.call_count, transport.ATTEMPTS)
        self.assertEqual(factory.call_count, transport.ATTEMPTS)
        self.assertEqual(self.sleeps, [1, 2, 4])

    def test_retry_backoff_uses_only_the_remaining_budget(self):
        factory = mock.Mock(return_value="https://blob.example/initial")
        fetch = mock.Mock(side_effect=OSError("unavailable"))
        with self.assertRaises(transport.TransportError):
            self.download(factory, fetch, deadline_seconds=0.5)
        self.assertEqual(self.sleeps, [0.5])
        fetch.assert_called_once()
        factory.assert_called_once()

    def test_a_transient_failure_can_retry_within_the_budget(self):
        factory = mock.Mock(return_value="https://blob.example/initial")

        def fetch(url, start, end, fd, deadline):
            if not self.sleeps:
                raise OSError("transient")
            os.pwrite(fd, b"x", start)

        self.download(factory, fetch, deadline_seconds=10)
        self.assertEqual(self.target.read_bytes(), b"x")
        self.assertEqual(self.sleeps, [1])
        factory.assert_called_once()

    def test_waiting_403_renewal_checks_the_budget_under_the_lock(self):
        import threading

        first_pair = threading.Barrier(2)
        factory = mock.Mock()

        def resolve():
            if factory.call_count == 1:
                return "https://blob.example/initial"
            self.clock = 1.0
            return "https://blob.example/renewed"

        factory.side_effect = resolve

        def request(url, start, end, fd, deadline):
            if url.endswith("initial"):
                first_pair.wait(timeout=5)
                raise transport.urllib.error.HTTPError(url, 403, "expired", {}, None)
            os.pwrite(fd, b"x", start)

        fetch = mock.Mock(side_effect=request)
        with self.assertRaises(transport.TransportError):
            self.download(factory, fetch, size=2, connections=2)
        self.assertEqual(factory.call_count, 2)
        self.assertEqual(fetch.call_count, 2)
        self.assertEqual(self.sleeps, [])

    def test_concurrent_403s_share_one_url_renewal(self):
        import threading

        first_pair = threading.Barrier(2)
        factory = mock.Mock(side_effect=["https://blob.example/initial", "https://blob.example/renewed"])

        def fetch(url, start, end, fd, deadline):
            if url.endswith("initial"):
                first_pair.wait(timeout=5)
                raise transport.urllib.error.HTTPError(url, 403, "expired", {}, None)
            os.pwrite(fd, b"x", start)

        # No time passes in this coalescing control; both callers must reuse the
        # refreshed URL rather than each requesting their own signed URL.
        with mock.patch.object(transport.time, "monotonic", return_value=0), \
                mock.patch.object(transport.time, "sleep"):
            transport.download_ranges(factory, self.target, 2, connections=2,
                                      chunk_bytes=1, deadline_seconds=10, fetch=fetch)
        self.assertEqual(self.target.read_bytes(), b"xx")
        self.assertEqual(factory.call_count, 2)


class AggregateRestoreTests(unittest.TestCase):
    ARCHIVE = b"compiled products" * 1000

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="cmux-parallel-restore-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.zip_bytes = make_zip("app-host-products.tar.gz", self.ARCHIVE)
        self.digest = hashlib.sha256(self.zip_bytes).hexdigest()

    def metadata(self, **overrides):
        item = {"id": 77, "expired": False, "digest": "sha256:" + self.digest,
                "size_in_bytes": len(self.zip_bytes), "workflow_run": {"id": 9}}
        item.update(overrides)
        return lambda repository, artifact_id, token: item

    def fetch(self, payload=None):
        body = self.zip_bytes if payload is None else payload

        def download(repository, artifact_id, target, size, token):
            Path(target).write_bytes(body)

        return download

    def restore(self, *, metadata=None, fetch=None, destination="app-host-products", **kwargs):
        return transport.restore_aggregate(
            "manaflow-ai/cmux", "77", "9", self.digest, self.root / destination,
            token="t", metadata=metadata or self.metadata(), fetch_zip=fetch or self.fetch(), **kwargs
        )

    def test_verified_product_is_published(self):
        record = self.restore()
        self.assertEqual((self.root / "app-host-products/app-host-products.tar.gz").read_bytes(), self.ARCHIVE)
        self.assertEqual(record["zip_bytes"], len(self.zip_bytes))

    def test_failed_transfer_preserves_existing_empty_destination(self):
        def fail(*args):
            raise transport.TransportError("transfer unavailable")

        for name, fetch in (("transfer", fail), ("digest", self.fetch(b"unverified bytes"))):
            with self.subTest(miss=name):
                destination = self.root / name
                destination.mkdir()
                with self.assertRaises(transport.TransportError):
                    self.restore(destination=name, fetch=fetch)
                self.assertTrue(destination.is_dir())
                self.assertEqual(list(destination.iterdir()), [])

    def test_verified_product_replaces_existing_empty_destination(self):
        destination = self.root / "app-host-products"
        destination.mkdir()
        self.restore()
        self.assertEqual((destination / "app-host-products.tar.gz").read_bytes(), self.ARCHIVE)

    def test_foreign_run_is_rejected(self):
        with self.assertRaises(transport.TransportError):
            self.restore(metadata=self.metadata(workflow_run={"id": 10}))
        self.assertFalse((self.root / "app-host-products").exists())

    def test_provider_digest_mismatch_in_metadata_is_rejected(self):
        with self.assertRaises(transport.TransportError):
            self.restore(metadata=self.metadata(digest="sha256:" + "0" * 64))

    def test_expired_artifact_is_rejected(self):
        with self.assertRaises(transport.TransportError):
            self.restore(metadata=self.metadata(expired=True))

    def test_bytes_that_do_not_match_the_pinned_digest_are_discarded(self):
        tampered = make_zip("app-host-products.tar.gz", self.ARCHIVE + b"x")
        with self.assertRaises(transport.TransportError):
            self.restore(fetch=self.fetch(tampered))
        self.assertFalse((self.root / "app-host-products").exists())

    def test_multi_member_archive_is_rejected(self):
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w", zipfile.ZIP_STORED) as zipped:
            zipped.writestr("app-host-products.tar.gz", self.ARCHIVE)
            zipped.writestr("extra", b"nope")
        payload = buffer.getvalue()
        digest = hashlib.sha256(payload).hexdigest()
        with self.assertRaises(transport.TransportError):
            transport.restore_aggregate(
                "manaflow-ai/cmux", "77", "9", digest, self.root / "app-host-products", token="t",
                metadata=lambda *a: {"id": 77, "expired": False, "digest": "sha256:" + digest,
                                     "size_in_bytes": len(payload), "workflow_run": {"id": 9}},
                fetch_zip=self.fetch(payload),
            )
        self.assertFalse((self.root / "app-host-products").exists())

    def test_missing_expected_digest_is_rejected(self):
        with self.assertRaises(transport.TransportError):
            transport.restore_aggregate("manaflow-ai/cmux", "77", "9", "", self.root / "app-host-products",
                                        token="t", metadata=self.metadata(), fetch_zip=self.fetch())


class EntryPointTests(unittest.TestCase):
    def test_archive_decoder_errors_are_clean_misses(self):
        for error in (EOFError("truncated member"), zlib.error("bad deflate"),
                      lzma.LZMAError("bad lzma"), NotImplementedError("unsupported codec")):
            with self.subTest(error=type(error).__name__), tempfile.TemporaryDirectory() as temp:
                output = Path(temp) / "github-output"
                with mock.patch.dict(os.environ, {"RUNNER_TEMP": temp, "GITHUB_OUTPUT": str(output)}), \
                        mock.patch.object(transport, "restore_aggregate", side_effect=error):
                    self.assertEqual(transport.main(), 0)
                self.assertEqual(output.read_text().strip(), "hit=false")
                self.assertFalse((Path(temp) / "app-host-products").exists())

    def test_a_miss_reports_no_hit_and_never_fails_the_job(self):
        with tempfile.TemporaryDirectory(prefix="cmux-parallel-main-") as temp:
            output = Path(temp) / "github-output"
            environment = {"GITHUB_OUTPUT": str(output), "RUNNER_TEMP": temp,
                           "GITHUB_REPOSITORY": "manaflow-ai/cmux", "ARTIFACT_ID": "77",
                           "GITHUB_RUN_ID": "9", "ARTIFACT_PROVIDER_DIGEST": "", "GH_TOKEN": ""}
            previous = {key: os.environ.get(key) for key in environment}
            os.environ.update(environment)
            try:
                self.assertEqual(transport.main(), 0)
            finally:
                for key, value in previous.items():
                    if value is None:
                        os.environ.pop(key, None)
                    else:
                        os.environ[key] = value
            self.assertEqual(output.read_text(encoding="utf-8").strip(), "hit=false")
            self.assertFalse((Path(temp) / "app-host-products").exists())


class RegistrationTests(unittest.TestCase):
    def test_transport_files_run_in_the_artifact_transport_step(self):
        step = (ROOT / "ci/steps.toml").read_text(encoding="utf-8").split("[step.ci-artifact-transport]", 1)[1]
        step = step.split("\n[step.", 1)[0]
        for path in ("scripts/ci/parallel_artifact_download.py", "tests/test_ci_parallel_artifact_transport.py"):
            self.assertIn(f'"{path}"', step)
        self.assertIn("python3 tests/test_ci_parallel_artifact_transport.py", step)

    def test_test_is_registered_in_the_execution_registry(self):
        registry = "".join(path.read_text(encoding="utf-8")
                           for path in sorted((ROOT / "tests/test-execution.d").glob("*.toml")))
        self.assertIn('path = "tests/test_ci_parallel_artifact_transport.py"', registry)


class IOSProductTransportTests(unittest.TestCase):
    """Exercise the same downloader against a real ranged HTTP response."""

    def setUp(self):
        import http.server
        import threading

        self.temp = tempfile.TemporaryDirectory(prefix="cmux-ios-transport-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.archive = os.urandom(70_000)
        self.payload = make_zip("ios-test-product.tar.gz", self.archive)
        self.ranges = []
        self.active = 0
        self.max_active = 0
        self.lock = threading.Lock()
        self.first_pair = threading.Barrier(2)
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                start, end = map(int, self.headers["Range"].removeprefix("bytes=").split("-"))
                with owner.lock:
                    owner.ranges.append((start, end, self.headers.get("Authorization")))
                    index = len(owner.ranges)
                    owner.active += 1
                    owner.max_active = max(owner.max_active, owner.active)
                try:
                    if index <= 2 and len(owner.payload) > 4096:
                        owner.first_pair.wait(timeout=5)
                    body = owner.payload[start:end + 1]
                    self.send_response(206)
                    self.send_header("Content-Range", f"bytes {start}-{end}/{len(owner.payload)}")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                finally:
                    with owner.lock:
                        owner.active -= 1

            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.005}, daemon=True)
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.url = f"http://127.0.0.1:{self.server.server_port}/artifact.zip"

    def metadata(self, **overrides):
        item = {"id": 77, "expired": False,
                "digest": "sha256:" + hashlib.sha256(self.payload).hexdigest(),
                "size_in_bytes": len(self.payload), "workflow_run": {"id": 9}}
        item.update(overrides)
        return lambda *args: item

    def fetch(self, repository, artifact_id, target, size, token):
        transport.download_ranges(lambda: self.url, target, size, connections=4, chunk_bytes=4096)

    def restore(self, *, kind="ios", digest=None, metadata=None):
        kwargs = {} if kind is None else {"product_kind": kind}
        return transport.restore_aggregate(
            "manaflow-ai/cmux", "77", "9",
            digest or hashlib.sha256(self.payload).hexdigest(), self.root / "product",
            token="must-not-reach-blob", metadata=metadata or self.metadata(),
            fetch_zip=self.fetch, **kwargs,
        )

    def test_ios_archive_is_downloaded_in_parallel_and_published_exactly(self):
        record = self.restore()
        self.assertEqual((self.root / "product/ios-test-product.tar.gz").read_bytes(), self.archive)
        self.assertEqual(record["zip_bytes"], len(self.payload))
        self.assertGreaterEqual(self.max_active, 2)
        self.assertTrue(all(auth is None for _, _, auth in self.ranges))

    def test_ios_member_is_rejected_by_unchanged_macos_default(self):
        with self.assertRaisesRegex(transport.TransportError, "unexpected artifact contents"):
            self.restore(kind=None)
        self.assertFalse((self.root / "product").exists())

    def test_ios_selector_rejects_macos_member_and_path_aliases(self):
        for member in ("app-host-products.tar.gz", "../ios-test-product.tar.gz",
                       "nested/ios-test-product.tar.gz"):
            with self.subTest(member=member):
                self.payload = make_zip(member, self.archive)
                with self.assertRaisesRegex(transport.TransportError, "unexpected artifact contents"):
                    self.restore()
                self.assertFalse((self.root / "product").exists())

    def test_ios_bad_digest_or_size_never_publishes(self):
        digest = hashlib.sha256(self.payload).hexdigest()
        metadata = self.metadata()
        self.payload = make_zip("ios-test-product.tar.gz", self.archive[:-1] + bytes([self.archive[-1] ^ 1]))
        with self.assertRaisesRegex(transport.TransportError, "provider ZIP digest mismatch"):
            self.restore(digest=digest, metadata=metadata)
        self.assertFalse((self.root / "product").exists())
        with self.assertRaisesRegex(transport.TransportError, "provider ZIP digest mismatch"):
            self.restore(metadata=self.metadata(size_in_bytes=len(self.payload) - 1))
        self.assertFalse((self.root / "product").exists())

    def test_ios_foreign_run_or_unpinned_digest_does_not_download(self):
        for override in ({"workflow_run": {"id": 10}}, {"digest": "sha256:" + "0" * 64}):
            with self.subTest(override=override):
                with self.assertRaises(transport.TransportError):
                    self.restore(metadata=self.metadata(**override))
                self.assertEqual(self.ranges, [])
                self.assertFalse((self.root / "product").exists())

    def test_ios_entrypoint_uses_fixed_destination_and_reports_hit_only_after_verification(self):
        output = self.root / "output"
        real_restore = transport.restore_aggregate

        def restore(*args, **kwargs):
            return real_restore(*args, **kwargs, metadata=self.metadata(), fetch_zip=self.fetch)

        env = {"RUNNER_TEMP": str(self.root), "GITHUB_OUTPUT": str(output),
               "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": "9",
               "ARTIFACT_ID": "77", "ARTIFACT_PROVIDER_DIGEST": hashlib.sha256(self.payload).hexdigest(),
               "ARTIFACT_PRODUCT_KIND": "ios", "GH_TOKEN": "must-not-reach-blob"}
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(transport, "restore_aggregate", side_effect=restore):
            self.assertEqual(transport.main(), 0)
        self.assertEqual((self.root / "ios-test-product/ios-test-product.tar.gz").read_bytes(), self.archive)
        self.assertFalse((self.root / "app-host-products").exists())
        self.assertIn("hit=true", output.read_text())

    def test_ios_entrypoint_integrity_miss_enables_canonical_fallback(self):
        output = self.root / "output"
        real_restore = transport.restore_aggregate

        def restore(*args, **kwargs):
            return real_restore(*args, **kwargs, metadata=self.metadata(), fetch_zip=self.fetch)

        env = {"RUNNER_TEMP": str(self.root), "GITHUB_OUTPUT": str(output),
               "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": "10",
               "ARTIFACT_ID": "77", "ARTIFACT_PROVIDER_DIGEST": hashlib.sha256(self.payload).hexdigest(),
               "ARTIFACT_PRODUCT_KIND": "ios", "GH_TOKEN": "must-not-reach-blob"}
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(transport, "restore_aggregate", side_effect=restore):
            self.assertEqual(transport.main(), 0)
        self.assertEqual(output.read_text().strip(), "hit=false")
        self.assertFalse((self.root / "ios-test-product").exists())
        self.assertEqual(self.ranges, [])

    def test_unknown_kind_cannot_choose_a_destination(self):
        output = self.root / "output"
        with mock.patch.dict(os.environ, {"RUNNER_TEMP": str(self.root),
                             "GITHUB_OUTPUT": str(output),
                             "ARTIFACT_PRODUCT_KIND": "../elsewhere"}, clear=True):
            self.assertEqual(transport.main(), 0)
        self.assertEqual(output.read_text().strip(), "hit=false")
        self.assertEqual(list(self.root.iterdir()), [output])


def make_multi_zip(members) -> bytes:
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_STORED) as zipped:
        for member, payload in members:
            zipped.writestr(member, payload)
    return buffer.getvalue()


class LiveCodeOverlayTransportTests(IOSProductTransportTests):
    """nightly.yml's live code overlay: two members, both required by name (run 46576744096 stalled 20 min)."""

    MODULES = "live-code-modules-" + "a" * 40 + ".tar.gz"

    def setUp(self):
        super().setUp()
        self.overlay = os.urandom(50_000)
        self.modules = os.urandom(30_000)
        self.payload = make_multi_zip([("overlay.tar.gz", self.overlay), (self.MODULES, self.modules)])

    def test_overlay_and_modules_are_published_exactly(self):
        self.restore(kind="live-code")
        self.assertEqual((self.root / "product/overlay.tar.gz").read_bytes(), self.overlay)
        self.assertEqual((self.root / f"product/{self.MODULES}").read_bytes(), self.modules)
        self.assertGreaterEqual(self.max_active, 2)

    def test_live_code_rejects_a_missing_extra_or_aliased_member(self):
        for members in ([("overlay.tar.gz", b"x")],
                        [("overlay.tar.gz", b"x"), (self.MODULES, b"y"), ("extra", b"z")],
                        [("overlay.tar.gz", b"x"), ("../" + self.MODULES, b"y")],
                        [("overlay.tar.gz", b"x"), ("overlay.tar.gz", b"y")],
                        [("overlay.tar.gz", b"x"), ("live-code-modules-main.tar.gz", b"y")]):
            with self.subTest(members=[m for m, _ in members]):
                self.payload = make_multi_zip(members)
                with self.assertRaisesRegex(transport.TransportError, "unexpected artifact contents"):
                    self.restore(kind="live-code")
                self.assertFalse((self.root / "product").exists())

    def test_live_code_entrypoint_lands_in_runner_temp_live_code(self):
        output = self.root / "output"
        real_restore = transport.restore_aggregate

        def restore(*args, **kwargs):
            return real_restore(*args, **kwargs, metadata=self.metadata(), fetch_zip=self.fetch)

        env = {"RUNNER_TEMP": str(self.root), "GITHUB_OUTPUT": str(output),
               "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": "9",
               "ARTIFACT_ID": "77", "ARTIFACT_PROVIDER_DIGEST": hashlib.sha256(self.payload).hexdigest(),
               "ARTIFACT_PRODUCT_KIND": "live-code", "GH_TOKEN": "must-not-reach-blob"}
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(transport, "restore_aggregate", side_effect=restore):
            self.assertEqual(transport.main(), 0)
        self.assertEqual((self.root / "live-code/overlay.tar.gz").read_bytes(), self.overlay)
        self.assertIn("hit=true", output.read_text())

    # The inherited iOS cases assume a single-member payload of a different kind.
    test_ios_archive_is_downloaded_in_parallel_and_published_exactly = None
    test_ios_member_is_rejected_by_unchanged_macos_default = None
    test_ios_selector_rejects_macos_member_and_path_aliases = None
    test_ios_bad_digest_or_size_never_publishes = None
    test_ios_foreign_run_or_unpinned_digest_does_not_download = None
    test_ios_entrypoint_uses_fixed_destination_and_reports_hit_only_after_verification = None
    test_ios_entrypoint_integrity_miss_enables_canonical_fallback = None
    test_unknown_kind_cannot_choose_a_destination = None


class RateLimitWaitTests(unittest.TestCase):
    """Run 47727630581: the job token's core quota read 0 of 5000, so the metadata call got a 403 and the step fell
    back to the single-stream download, which failed after 5 retries. A spent quota now reads as such, and a step
    with time to spare waits for the reset instead."""

    @staticmethod
    def refusal(code, remaining, reset="1796616115"):
        headers = {"x-ratelimit-remaining": remaining, "x-ratelimit-reset": reset}
        return transport.urllib.error.HTTPError("https://api.github.com/x", code, "Forbidden", headers, io.BytesIO())

    def test_only_a_spent_quota_is_a_rate_limit(self):
        self.assertEqual(transport._rate_limited(self.refusal(403, "0")), 1796616115)
        self.assertEqual(transport._rate_limited(self.refusal(429, "0")), 1796616115)
        self.assertIsNone(transport._rate_limited(self.refusal(403, "4999")))
        self.assertIsNone(transport._rate_limited(self.refusal(404, "0")))
        self.assertIsNone(transport._rate_limited(self.refusal(403, "0", reset="soon")))

    def test_metadata_403_on_a_spent_quota_raises_rate_limited(self):
        opener = mock.Mock()
        opener.open.side_effect = self.refusal(403, "0")
        with mock.patch.object(transport.urllib.request, "build_opener", return_value=opener), \
                self.assertRaises(transport.RateLimited) as caught:
            transport.artifact_metadata("manaflow-ai/cmux", 7, token="t")
        self.assertEqual(caught.exception.reset, 1796616115)
        self.assertIn("rate limit", str(caught.exception))

    def test_other_metadata_403s_still_raise_http_error(self):
        opener = mock.Mock()
        opener.open.side_effect = self.refusal(403, "12")
        with mock.patch.object(transport.urllib.request, "build_opener", return_value=opener), \
                self.assertRaises(transport.urllib.error.HTTPError):
            transport.artifact_metadata("manaflow-ai/cmux", 7, token="t")

    def test_redirect_403_on_a_spent_quota_raises_rate_limited(self):
        opener = mock.Mock()
        opener.open.side_effect = self.refusal(403, "0")
        with mock.patch.object(transport.urllib.request, "build_opener", return_value=opener), \
                self.assertRaises(transport.RateLimited):
            transport.blob_url("manaflow-ai/cmux", 7, token="t")

    def test_a_reset_within_the_budget_is_waited_out_once(self):
        calls, slept = [], []

        def restore():
            calls.append(1)
            if len(calls) == 1:
                raise transport.RateLimited(1000)
            return {"ok": True}

        record = transport.restore_with_rate_limit_wait(restore, 600, now=lambda: 700, sleep=slept.append)
        self.assertEqual(record, {"ok": True})
        self.assertEqual(slept, [305])
        self.assertEqual(len(calls), 2)

    def test_no_budget_or_a_late_reset_falls_back_at_once(self):
        for budget, reset in ((0, 701), (600, 2000)):
            with self.subTest(budget=budget, reset=reset):
                slept = []

                def restore():
                    raise transport.RateLimited(reset)

                with self.assertRaises(transport.RateLimited):
                    transport.restore_with_rate_limit_wait(restore, budget, now=lambda: 700, sleep=slept.append)
                self.assertEqual(slept, [])

    def test_a_second_refusal_after_the_wait_is_a_miss(self):
        def restore():
            raise transport.RateLimited(800)

        with self.assertRaises(transport.RateLimited):
            transport.restore_with_rate_limit_wait(restore, 600, now=lambda: 700, sleep=lambda _: None)

    def test_the_wait_budget_defaults_to_zero(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(transport.rate_limit_wait_seconds(), 0)
        with mock.patch.dict(os.environ, {"ARTIFACT_RATE_LIMIT_WAIT_SECONDS": "1500"}, clear=True):
            self.assertEqual(transport.rate_limit_wait_seconds(), 1500)
        with mock.patch.dict(os.environ, {"ARTIFACT_RATE_LIMIT_WAIT_SECONDS": "-1"}, clear=True):
            self.assertEqual(transport.rate_limit_wait_seconds(), 0)


class LiveCodeOverlayWiringTests(unittest.TestCase):
    def test_sign_job_tries_parallel_ranges_then_the_unchanged_download(self):
        jobs = _safe_load_yaml((ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8"))["jobs"]
        # The graft runs on the pool in prepare-live-code-variant; the signer only signs.
        build, sign = jobs["build-live-code-variant"], jobs["prepare-live-code-variant"]
        self.assertIn("upload-live-code-retry", build["outputs"]["overlay_id"])
        self.assertIn("artifact-digest", build["outputs"]["overlay_digest"])
        self.assertEqual(sign["permissions"], {"contents": "read", "actions": "read"})
        steps = {step.get("name"): step for step in sign["steps"] if isinstance(step, dict)}
        fast = steps["Download the live code overlay (parallel ranges)"]
        self.assertTrue(fast["continue-on-error"])
        self.assertEqual(fast["env"]["ARTIFACT_PRODUCT_KIND"], "live-code")
        self.assertIn("parallel_artifact_download.py", fast["run"])
        # A spent REST quota is waited out (up to 25 min) inside the step's own bound, plus the 6 min transfer.
        wait = int(fast["env"]["ARTIFACT_RATE_LIMIT_WAIT_SECONDS"])
        self.assertGreater(fast["timeout-minutes"] * 60, wait + transport.DEADLINE_SECONDS)
        slow = steps["Download the live code overlay"]
        self.assertEqual(slow["if"], "steps.live-code-parallel.outputs.hit != 'true'")
        self.assertEqual(slow["with"]["path"], "${{ runner.temp }}/live-code")
        self.assertIn('"$RUNNER_TEMP/live-code"', steps["Graft the overlay into the published nightly's app"]["run"])


if __name__ == "__main__":
    unittest.main(verbosity=2, buffer=True)
