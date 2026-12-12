#!/usr/bin/env python3
"""Unit and small local benchmark harness for verify-edge-publication.py.

The benchmark compares the pre-publication checksum walk with the complete
manifest/readback verifier over the same in-memory fixture.  It is deliberately
network-free so the p50 is stable enough to catch accidental verifier growth.
"""
from __future__ import annotations

import hashlib
import importlib.util
import json
import statistics
import time
import unittest
from argparse import Namespace


SPEC = importlib.util.spec_from_file_location(
    "verify_edge_publication",
    __file__.replace("test_verify_edge_publication.py", "verify-edge-publication.py"),
)
assert SPEC and SPEC.loader
verify_edge = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(verify_edge)


SOURCE = "0123456789abcdef0123456789abcdef01234567"
MANIFEST_URL = f"https://files.cmux.com/cmux-relay/{SOURCE}/cloudflare/manifest.json"
BASE_URL = MANIFEST_URL.rsplit("/", 1)[0] + "/"


def fixture() -> tuple[dict[str, bytes], dict[str, str]]:
    files = {
        "./worker.js.mjs": b"export default { fetch() { return new Response('ok') } };\n",
        "./worker.wasm": b"wasm fixture bytes\n",
    }
    sums = {path: hashlib.sha256(data).hexdigest() for path, data in files.items()}
    manifest = {
        "schemaVersion": 1,
        "sourceRevision": SOURCE,
        "files": [
            {"path": path, "sha256": digest, "url": f"{BASE_URL}{path[2:]}"}
            for path, digest in sums.items()
        ],
    }
    raw_sums = "".join(f"{digest}  {path}\n" for path, digest in sums.items()).encode()
    raw_manifest = (json.dumps(manifest, indent=2) + "\n").encode()
    objects = {
        MANIFEST_URL: raw_manifest,
        f"{BASE_URL}SHA256SUMS": raw_sums,
        f"{BASE_URL}SOURCE_SHA": f"{SOURCE}\n".encode(),
        **{f"{BASE_URL}{path[2:]}": data for path, data in files.items()},
        f"https://relay.example/version": json.dumps(
            {
                "service": "cmux-remote-relay",
                "source_revision": SOURCE,
                "edge_manifest_url": MANIFEST_URL,
                "edge_manifest_sha256": hashlib.sha256(raw_manifest).hexdigest(),
            }
        ).encode(),
    }
    return objects, sums


def args() -> Namespace:
    objects, _ = fixture()
    return Namespace(
        manifest_url=MANIFEST_URL,
        version_url="https://relay.example/version",
        expected_source=SOURCE,
        expected_manifest_sha256=hashlib.sha256(objects[MANIFEST_URL]).hexdigest(),
        timeout=1.0,
    )


class VerifyEdgePublicationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.objects, self.sums = fixture()
        self.original_fetch = verify_edge.fetch
        verify_edge.fetch = lambda url, _timeout: self.objects[url]

    def tearDown(self) -> None:
        verify_edge.fetch = self.original_fetch

    def test_valid_publication_and_version_readback(self) -> None:
        verify_edge.verify(args())

    def test_missing_file_is_rejected(self) -> None:
        self.objects[f"{BASE_URL}SHA256SUMS"] = (
            f"{self.sums['./worker.js.mjs']}  ./worker.js.mjs\n"
        ).encode()
        with self.assertRaisesRegex(SystemExit, "file set mismatch"):
            verify_edge.verify(args())

    def test_extra_file_is_rejected(self) -> None:
        extra = hashlib.sha256(b"extra").hexdigest()
        self.objects[f"{BASE_URL}SHA256SUMS"] += f"{extra}  ./extra.js\n".encode()
        with self.assertRaisesRegex(SystemExit, "file set mismatch"):
            verify_edge.verify(args())


def benchmark(rounds: int = 21) -> None:
    objects, sums = fixture()
    raw_sums = objects[f"{BASE_URL}SHA256SUMS"]

    def before() -> None:
        # Existing publication check: parse SHA256SUMS and hash each worker.
        for path, digest in verify_edge.parse_checksums(raw_sums).items():
            actual = hashlib.sha256(objects[f"{BASE_URL}{path[2:]}"]).hexdigest()
            if actual != digest:
                raise AssertionError(path)

    old_fetch = verify_edge.fetch
    verify_edge.fetch = lambda url, _timeout: objects[url]
    try:
        config = args()
        before_times: list[float] = []
        after_times: list[float] = []
        for _ in range(rounds):
            start = time.perf_counter()
            before()
            before_times.append(time.perf_counter() - start)
            start = time.perf_counter()
            verify_edge.verify(config)
            after_times.append(time.perf_counter() - start)
    finally:
        verify_edge.fetch = old_fetch
    print(
        "benchmark p50_ms: "
        f"checksum-only={statistics.median(before_times) * 1000:.3f} "
        f"publication-readback={statistics.median(after_times) * 1000:.3f} "
        f"rounds={rounds}"
    )


if __name__ == "__main__":
    result = unittest.main(exit=False)
    if not result.result.wasSuccessful():
        raise SystemExit(1)
    benchmark()
