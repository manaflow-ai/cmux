#!/usr/bin/env python3
"""Contract checks for the parallel GitHub artifact transport.

The transport only changes how the pinned exact-ID ZIP is read. Identity,
provider digest, and the inner archive SHA-256 stay mandatory, and every miss
must leave the canonical actions/download-artifact step enabled.
"""

import hashlib
import importlib.util
import io
import json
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

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
spec = importlib.util.spec_from_file_location(
    "parallel_artifact_download", ROOT / "scripts/ci/parallel_artifact_download.py"
)
transport = importlib.util.module_from_spec(spec)
spec.loader.exec_module(transport)

WORKFLOW = (ROOT / ".github/workflows/ci-macos.yml").read_text(encoding="utf-8")
CONSUMERS = ("app-host-unit-tests", "tests-build-and-lag")
SOURCE_ORDER = (
    "Try node-local compiled product cache",
    "Try trusted fleet peer artifact source",
    "Restore selective app-host product layers",
    "Try shared R2 artifact transport",
    "Try parallel GitHub artifact transport",
    "Download compiled app-host test product",
)


# The transport runs inside a JavaScript action so it gets ACTIONS_RUNTIME_TOKEN
# and resolves the artifact without the installation REST quota (run 45890106663).
SHIM = "execFileSync('python3', ['scripts/ci/parallel_artifact_download.py']"
WORKFLOWS = ("ci-macos.yml", "test-e2e.yml", "test-ios.yml")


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
            self.assertIn("uses: actions/github-script@", step)
            self.assertIn(SHIM, step)
            self.assertIn("ARTIFACT_ID: ${{ needs.macos-compile-admission.outputs.artifact_id }}", step)
            self.assertIn(
                "ARTIFACT_PROVIDER_DIGEST: ${{ needs.macos-compile-admission.outputs.artifact_digest }}", step
            )
            for guard in (
                "steps.node-products.outputs.hit != 'true'",
                "steps.peer-products.outputs.hit != 'true'",
                "steps.restore-layers.outputs.hit != 'true'",
                "steps.r2-products.outputs.hit != 'true'",
            ):
                self.assertIn(guard, step, job)

    def test_fallback_download_has_a_bounded_transfer_wait(self):
        # A failed ranged fast path falls back to one actions/download-artifact
        # stream. A dead stream once held a CLI regressions shard for the whole
        # 15 minutes (run 45890106663) while the other shard's fallback took 5.
        # Every fallback is a bounded attempt plus one retry on a fresh stream,
        # together within the old 15-minute budget.
        action = (ROOT / ".github/actions/download-test-product/action.yml").read_text(encoding="utf-8")
        step_start = action.index("    - name: Download artifact\n")
        step_end = action.find("\n    - name:", step_start + 1)
        step = action[step_start:step_end if step_end >= 0 else len(action)]
        self.assertIn("uses: actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131", step)
        self.assertNotIn("timeout-minutes:", step)
        seen = 0
        for workflow_name in WORKFLOWS:
            jobs = yaml.safe_load((ROOT / ".github/workflows" / workflow_name).read_text(encoding="utf-8"))["jobs"]
            for job_name, job in jobs.items():
                steps = job.get("steps") or []
                for index, item in enumerate(steps):
                    uses = item.get("uses", "")
                    if not (uses == "./.github/actions/download-test-product"
                            or (uses.startswith("actions/download-artifact@") and "test product" in item.get("name", "").lower())):
                        continue
                    if item.get("if", "").startswith("steps.download-product.outcome"):
                        continue
                    seen += 1
                    where = f"{workflow_name}:{job_name}:{item.get('name')}"
                    self.assertEqual(item.get("id"), "download-product", where)
                    self.assertIs(item.get("continue-on-error"), True, where)
                    retry = steps[index + 1]
                    self.assertEqual(retry.get("uses"), uses, where)
                    self.assertEqual(retry.get("with"), item.get("with"), where)
                    self.assertEqual(retry.get("if"), "steps.download-product.outcome == 'failure'", where)
                    self.assertNotIn("continue-on-error", retry, where)
                    self.assertLessEqual(item["timeout-minutes"] + retry["timeout-minutes"], 15, where)
        self.assertEqual(seen, 6)

    def test_no_workflow_runs_the_transport_without_the_runtime_token(self):
        # Detector: a bare `run:` step has no ACTIONS_RUNTIME_TOKEN, so it would
        # spend the shared REST quota again and 403 with every other consumer.
        for workflow_name in WORKFLOWS:
            text = (ROOT / ".github/workflows" / workflow_name).read_text(encoding="utf-8")
            self.assertNotIn("run: python3 scripts/ci/parallel_artifact_download.py", text, workflow_name)
        shims = sum((ROOT / ".github/workflows" / name).read_text(encoding="utf-8").count(SHIM) for name in WORKFLOWS)
        self.assertEqual(shims, 6)

    def test_restore_step_records_the_transport_it_used(self):
        for job in CONSUMERS:
            step = step_block(job_block(job), "Restore compiled app-host test product")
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
        # cli-product-tests restores the same compiled product without layers,
        # so it must keep the same fast sources, route check and cache finalize.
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
        jobs = yaml.safe_load(WORKFLOW)["jobs"]
        # Same permissions: the R2 transport needs id-token to mint its token.
        self.assertEqual(jobs["cli-product-tests"]["permissions"], jobs["app-host-unit-tests"]["permissions"])
        # The two routes differ only by the job's owned_jobs key (#14318) and
        # the shards' pr_shard_runner branch (pr_runner_pool.spread_shards).
        # Both take pr_gui_runner: both hold the mini's gui token
        # (pr_runner_pool.gui_token_job()).
        shard_route = step_block(job_block("app-host-unit-tests"), "Verify GitHub-hosted route")
        self.assertIn("inputs.pr_shard_runner || ", shard_route)
        self.assertEqual(
            step_block(block, "Verify GitHub-hosted route").replace("' cli-product '", "KEY").replace("'cli-product'", "LATE"),
            shard_route.replace("format(' shard-{0} ', matrix.shard)", "KEY").replace("format('shard-{0}', matrix.shard)", "LATE")
            .replace("inputs.pr_shard_runner || ", ""),
        )

    def test_layer_transport_prefers_parallel_reads_and_keeps_the_stream_fallback(self):
        source = (ROOT / "scripts/ci/app_host_layer_transport.py").read_text(encoding="utf-8")
        self.assertIn("import parallel_artifact_download", source)
        self.assertIn("parallel_artifact_download.download_zip(", source)
        self.assertIn("self.download_stream(artifact_id, target, limit)", source)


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

    def test_a_slow_transfer_that_keeps_landing_bytes_runs_past_the_stall_window(self):
        # cmux run 45999336721: a fixed cut discarded a ~1.5 MB/s transfer that
        # was still moving; only a transfer with no bytes landing may stop early.
        factory = mock.Mock(return_value="https://blob.example/initial")

        def fetch(url, start, end, fd, budget):
            self.clock += 50
            os.pwrite(fd, b"x", start)
            budget.progress(1)

        with mock.patch.object(transport.time, "monotonic", side_effect=lambda: self.clock), \
                mock.patch.object(transport.time, "sleep", side_effect=self.sleep):
            transport.download_ranges(factory, self.target, 4, connections=1, chunk_bytes=1,
                                      deadline_seconds=600, stall_seconds=90, fetch=fetch)
        self.assertEqual(self.target.read_bytes(), b"xxxx")
        self.assertEqual(self.clock, 200)
        self.assertEqual(self.sleeps, [])

    def test_a_transfer_that_lands_nothing_stops_at_the_stall_bound(self):
        factory = mock.Mock(return_value="https://blob.example/initial")

        def fetch(url, start, end, fd, budget):
            self.clock += 100
            budget.check()

        with self.assertRaisesRegex(transport.TransportError, "stalled: no bytes for 90 s"):
            with mock.patch.object(transport.time, "monotonic", side_effect=lambda: self.clock), \
                    mock.patch.object(transport.time, "sleep", side_effect=self.sleep):
                transport.download_ranges(factory, self.target, 1, connections=1, chunk_bytes=1,
                                          deadline_seconds=600, stall_seconds=90, fetch=fetch)
        self.assertLess(self.clock, 600)

    def test_the_ceiling_still_ends_a_moving_transfer_and_says_how_far_it_got(self):
        factory = mock.Mock(return_value="https://blob.example/initial")

        def fetch(url, start, end, fd, budget):
            self.clock += 60
            budget.progress(1)
            budget.check()

        with self.assertRaisesRegex(transport.TransportError, r"deadline exceeded \(\d+ bytes landed\)"):
            with mock.patch.object(transport.time, "monotonic", side_effect=lambda: self.clock), \
                    mock.patch.object(transport.time, "sleep", side_effect=self.sleep):
                transport.download_ranges(factory, self.target, 100, connections=1, chunk_bytes=1,
                                          deadline_seconds=300, stall_seconds=90, fetch=fetch)

    def test_the_default_ceiling_leaves_room_for_the_slowest_observed_mac(self):
        # The iOS product is ~645 MB; ~1.5 MB/s Macs need ~7 minutes.
        self.assertGreaterEqual(transport.DEADLINE_SECONDS, 645 / 1.0)
        self.assertLess(transport.STALL_SECONDS, transport.DEADLINE_SECONDS)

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


class RuntimeServiceTests(unittest.TestCase):
    """The runtime artifact service resolves the artifact without the REST quota."""

    @staticmethod
    def token(scope="Actions.GenericRead:1 Actions.Results:run-backend:job-backend"):
        def part(value):
            return transport.base64.urlsafe_b64encode(json.dumps(value).encode()).decode().rstrip("=")
        return f"{part({'alg': 'none'})}.{part({'scp': scope})}.sig"

    def service(self, replies):
        calls = []

        def post(method, body):
            calls.append((method, body))
            reply = replies[method]
            if isinstance(reply, Exception):
                raise reply
            return reply
        return transport.RuntimeArtifacts(self.token(), "https://results.example/", post=post), calls

    def test_backend_ids_come_from_the_results_scope(self):
        self.assertEqual(transport.RuntimeArtifacts.backend_ids(self.token()), ("run-backend", "job-backend"))
        for bad in ("not-a-jwt", self.token("Actions.GenericRead:1")):
            with self.subTest(token=bad), self.assertRaises(transport.RuntimeUnavailable):
                transport.RuntimeArtifacts.backend_ids(bad)

    def test_missing_token_or_unsafe_results_url_is_unavailable(self):
        for token, url in (("", "https://results.example/"), (self.token(), ""),
                           (self.token(), "http://results.example/"), (self.token(), "https://u:p@results.example/")):
            with self.subTest(url=url), self.assertRaises(transport.RuntimeUnavailable):
                transport.RuntimeArtifacts(token, url, post=lambda *_: {})

    def test_metadata_and_signed_url_are_resolved_by_exact_id(self):
        runtime, calls = self.service({
            "ListArtifacts": {"artifacts": [
                {"databaseId": "77", "name": "product", "workflowRunBackendId": "run-backend",
                 "workflowJobRunBackendId": "build-job", "size": "1234", "digest": "sha256:" + "a" * 64},
                {"databaseId": "78", "name": "other"},
            ]},
            "GetSignedArtifactURL": {"signedUrl": "https://blob.example/product.zip?sig=1"},
        })
        info = runtime.metadata(9)("manaflow-ai/cmux", 77, None)
        self.assertEqual(info, {"id": 77, "expired": False, "digest": "sha256:" + "a" * 64,
                                "size_in_bytes": 1234, "workflow_run": {"id": 9}})
        self.assertEqual(calls[0], ("ListArtifacts", {"workflowRunBackendId": "run-backend",
                                                      "workflowJobRunBackendId": "job-backend", "idFilter": "77"}))
        self.assertEqual(runtime.signed_url(runtime.resolved), "https://blob.example/product.zip?sig=1")
        self.assertEqual(calls[1], ("GetSignedArtifactURL", {"workflowRunBackendId": "run-backend",
                                                             "workflowJobRunBackendId": "build-job", "name": "product"}))

    def test_an_unlisted_artifact_is_unavailable_not_a_foreign_read(self):
        runtime, _ = self.service({"ListArtifacts": {"artifacts": [{"databaseId": "78", "name": "other"}]}})
        with self.assertRaises(transport.RuntimeUnavailable):
            runtime.metadata(9)("manaflow-ai/cmux", 77, None)

    def test_a_non_https_signed_url_is_refused(self):
        runtime, _ = self.service({"GetSignedArtifactURL": {"signedUrl": "http://blob.example/x"}})
        with self.assertRaises(transport.TransportError):
            runtime.signed_url({"run_backend": "r", "job_backend": "j", "name": "n"})

    def run_main(self, environment, restore):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "github-output"
            environ = {"RUNNER_TEMP": temp, "GITHUB_OUTPUT": str(output), "GITHUB_RUN_ID": "9",
                       "ARTIFACT_ID": "77", "ARTIFACT_PROVIDER_DIGEST": "sha256:" + "a" * 64, **environment}
            with mock.patch.dict(os.environ, environ), \
                    mock.patch.object(transport, "restore_aggregate", side_effect=restore) as restored:
                self.assertEqual(transport.main(), 0)
            return output.read_text(encoding="utf-8"), restored

    def test_runtime_resolution_is_used_first_and_rest_only_when_it_is_unavailable(self):
        def restore(*_arguments, **options):
            if "metadata" in options:
                options["metadata"]("repo", 77, None)
            return {"zip_bytes": 1, "transfer_seconds": 1.0}
        runtime = {"ACTIONS_RUNTIME_TOKEN": self.token(), "ACTIONS_RESULTS_URL": "https://results.example/"}
        with mock.patch.object(transport.RuntimeArtifacts, "_post",
                               side_effect=transport.RuntimeUnavailable("HTTP 500")):
            text, restored = self.run_main(runtime, restore)
        self.assertEqual(restored.call_count, 2)
        self.assertNotIn("metadata", restored.call_args_list[1].kwargs)
        self.assertIn("hit=true", text)

        with mock.patch.object(transport.RuntimeArtifacts, "_post", return_value={}):
            def transfer_fails(*_arguments, **options):
                raise transport.TransportError("range failed")
            text, restored = self.run_main(runtime, transfer_fails)
        # A failed transfer is a miss: no second REST read of the same bytes.
        self.assertEqual(restored.call_count, 1)
        self.assertIn("hit=false", text)

    def test_rest_refusal_names_a_spent_quota(self):
        error = transport.urllib.error.HTTPError(
            "https://api.github.com/x", 403, "Forbidden",
            {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "1795640000"},
            io.BytesIO(b'{"message": "API rate limit exceeded for installation ID 1."}'))
        self.assertEqual(str(transport._refusal(error)),
                         "REST HTTP 403 rate limit (remaining 0, reset 1795640000): "
                         "API rate limit exceeded for installation ID 1.")


class RegistrationTests(unittest.TestCase):
    def test_transport_files_run_in_the_artifact_transport_workflow(self):
        workflow = (ROOT / ".github/workflows/ci-artifact-transport.yml").read_text(encoding="utf-8")
        for path in ("scripts/ci/parallel_artifact_download.py", "tests/test_ci_parallel_artifact_transport.py"):
            self.assertIn(f"- {path}\n", workflow)
        self.assertIn("python3 tests/test_ci_parallel_artifact_transport.py", workflow)

    def test_test_is_registered_in_the_execution_registry(self):
        registry = (ROOT / "tests/test-execution.toml").read_text(encoding="utf-8")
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
                    if index <= 2:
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
        thread = threading.Thread(target=self.server.serve_forever, daemon=True)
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


class SlowFlowTests(unittest.TestCase):
    """A shaped flow is redialled with its bytes kept, and never outlives the budget in one read."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="cmux-parallel-slow-")
        self.addCleanup(self.temp.cleanup)
        self.target = Path(self.temp.name) / "out.bin"

    def test_slow_range_is_redialled_from_where_it_stopped(self):
        payload = os.urandom(8192)
        starts = []

        def fetch(url, start, end, fd, budget):
            starts.append(start)
            if len(starts) == 1:
                os.pwrite(fd, payload[start:start + 1000], start)
                error = transport.SlowRange("slow")
                error.resume_at = start + 1000
                raise error
            os.pwrite(fd, payload[start:end + 1], start)

        with mock.patch.object(transport.time, "sleep") as sleep:
            transport.download_ranges(lambda: "https://blob.example/x", self.target, len(payload),
                                      connections=1, chunk_bytes=len(payload), fetch=fetch)
        self.assertEqual(starts, [0, 1000])
        sleep.assert_not_called()
        self.assertEqual(self.target.read_bytes(), payload)

    def test_fetch_reads_per_receive_and_drops_a_trickling_flow(self):
        clock = [0.0]

        class Trickle:
            status = 206
            headers = {"Content-Range": "bytes 0-1048575/1048576"}

            def read1(self, n):
                clock[0] += 10.0  # one small receive every ten seconds
                return b"x" * min(n, 1024)

            def read(self, n=-1):
                raise AssertionError("a blocking read() would outlive the budget")

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        class Budget:
            def check(self):
                pass

            def remaining(self):
                return 600.0

            def progress(self, count):
                pass

        fd = os.open(self.target, os.O_RDWR | os.O_CREAT, 0o600)
        self.addCleanup(os.close, fd)
        with mock.patch.object(transport.urllib.request, "urlopen", return_value=Trickle()), \
                mock.patch.object(transport.time, "monotonic", side_effect=lambda: clock[0]):
            with self.assertRaises(transport.SlowRange) as raised:
                transport._fetch_range("https://blob.example/x", 0, 1048575, fd, Budget())
        self.assertEqual(raised.exception.resume_at, 2048)


if __name__ == "__main__":
    unittest.main(verbosity=2, buffer=True)
