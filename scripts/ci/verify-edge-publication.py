#!/usr/bin/env python3
"""Verify an immutable Cloudflare relay edge publication and its /version readback."""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import re
import sys
import urllib.error
import urllib.request
from urllib.parse import urljoin, urlsplit

import os  # noqa: E402

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
import deadline_http  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=8)


SHA_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")


def fetch(url: str, timeout: float) -> bytes:
    request = urllib.request.Request(url, headers={"Accept": "application/json"})
    try:
        if deadline_http.request is _ORIG_DEADLINE_REQUEST:
            _, body, _ = _HTTP_POOL.request(request, timeout, raise_errors=True)
        else:
            _, body, _ = deadline_http.request(request, timeout, raise_errors=True)
        return body
    except (urllib.error.URLError, TimeoutError) as error:
        raise SystemExit(f"edge publication readback failed for {url}: {error}") from error


def parse_checksums(raw: bytes) -> dict[str, str]:
    entries: dict[str, str] = {}
    for number, line in enumerate(raw.decode("utf-8").splitlines(), 1):
        if not line or "  " not in line:
            raise SystemExit(f"invalid SHA256SUMS line {number}")
        digest, path = line.split("  ", 1)
        if not SHA_RE.fullmatch(digest) or not path or path.startswith("/") or ".." in path.split("/"):
            raise SystemExit(f"invalid SHA256SUMS entry on line {number}: {line!r}")
        if path in entries:
            raise SystemExit(f"duplicate SHA256SUMS path: {path}")
        entries[path] = digest
    if not entries:
        raise SystemExit("SHA256SUMS is empty")
    return entries


def verify(args: argparse.Namespace) -> None:
    manifest_url = args.manifest_url
    parsed = urlsplit(manifest_url)
    if parsed.scheme != "https" or not parsed.netloc:
        raise SystemExit("manifest URL must be an HTTPS URL")
    manifest_raw = fetch(manifest_url, args.timeout)
    if args.expected_manifest_sha256:
        actual = hashlib.sha256(manifest_raw).hexdigest()
        if actual != args.expected_manifest_sha256:
            raise SystemExit(f"manifest SHA-256 mismatch: expected {args.expected_manifest_sha256}, found {actual}")
    try:
        manifest = json.loads(manifest_raw)
    except json.JSONDecodeError as error:
        raise SystemExit(f"manifest is not JSON: {error}") from error
    if not isinstance(manifest, dict) or manifest.get("schemaVersion") != 1:
        raise SystemExit("unsupported edge manifest schema")
    source = manifest.get("sourceRevision")
    if not isinstance(source, str) or not COMMIT_RE.fullmatch(source):
        raise SystemExit("manifest sourceRevision is not a commit SHA")
    if args.expected_source and source != args.expected_source:
        raise SystemExit(f"manifest sourceRevision mismatch: expected {args.expected_source}, found {source}")

    files = manifest.get("files")
    if not isinstance(files, list) or not files:
        raise SystemExit("manifest files is empty or not a list")
    manifest_digests: dict[str, str] = {}
    for item in files:
        if not isinstance(item, dict):
            raise SystemExit("manifest contains a non-object file entry")
        path, digest, url = item.get("path"), item.get("sha256"), item.get("url")
        if not isinstance(path, str) or not isinstance(digest, str) or not isinstance(url, str):
            raise SystemExit("manifest file entry is missing path, sha256 or url")
        if path in manifest_digests:
            raise SystemExit(f"manifest contains duplicate file: {path}")
        if not SHA_RE.fullmatch(digest) or path.startswith("/") or ".." in path.split("/"):
            raise SystemExit(f"invalid manifest file entry: {path}")
        expected_url = urljoin(manifest_url, path)
        if url != expected_url:
            raise SystemExit(f"manifest URL does not match path {path}: {url}")
        manifest_digests[path] = digest

    base = manifest_url.rsplit("/", 1)[0] + "/"
    meta_urls = [urljoin(base, "SHA256SUMS"), urljoin(base, "SOURCE_SHA")]
    if args.version_url:
        meta_urls.append(args.version_url)
    with ThreadPoolExecutor(max_workers=len(meta_urls)) as pool:
        meta_bodies = list(pool.map(lambda target: fetch(target, args.timeout), meta_urls))

    sums = parse_checksums(meta_bodies[0])
    if sums != manifest_digests:
        missing = sorted(set(manifest_digests) - set(sums))
        extra = sorted(set(sums) - set(manifest_digests))
        raise SystemExit(f"published edge file set mismatch: missing={missing} extra={extra}")

    source_sha = meta_bodies[1].decode("utf-8").strip()
    if source_sha != source:
        raise SystemExit(f"SOURCE_SHA mismatch: expected {source}, found {source_sha}")

    items = list(manifest_digests.items())
    if len(items) == 1:
        file_hashes = [hashlib.sha256(fetch(urljoin(base, items[0][0]), args.timeout)).hexdigest()]
    else:
        with ThreadPoolExecutor(max_workers=min(8, len(items))) as pool:
            file_hashes = list(pool.map(
                lambda item: hashlib.sha256(fetch(urljoin(base, item[0]), args.timeout)).hexdigest(),
                items,
            ))
    for (path, expected), actual in zip(items, file_hashes):
        if actual != expected:
            raise SystemExit(f"edge file SHA-256 mismatch for {path}: expected {expected}, found {actual}")

    if args.version_url:
        try:
            version = json.loads(meta_bodies[2])
        except json.JSONDecodeError as error:
            raise SystemExit(f"/version is not JSON: {error}") from error
        if not isinstance(version, dict):
            raise SystemExit("/version response is not an object")
        if version.get("source_revision") != source:
            raise SystemExit("/version source_revision does not match SOURCE_SHA")
        if version.get("edge_manifest_url") != manifest_url:
            raise SystemExit("/version edge_manifest_url does not match the publication")
        if args.expected_manifest_sha256 and version.get("edge_manifest_sha256") != args.expected_manifest_sha256:
            raise SystemExit("/version edge_manifest_sha256 does not match the publication")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest-url", required=True)
    parser.add_argument("--version-url")
    parser.add_argument("--expected-source")
    parser.add_argument("--expected-manifest-sha256")
    parser.add_argument("--timeout", type=float, default=30)
    args = parser.parse_args(argv)
    verify(args)
    print(f"verified immutable edge publication: {args.manifest_url}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
