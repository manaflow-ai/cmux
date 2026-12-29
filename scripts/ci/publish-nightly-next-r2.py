#!/usr/bin/env python3
"""The cmux NEXT feed's critical path: this build's files to R2, then the feed.

Leo, 2026-10-26: "how are we even spending more than one minute on uploads?" The
GitHub release upload sat 13 to 18 minutes in secondary rate-limit backoff
(runs 40357982361, 40376320918) while the feed waited on it. The feed and its
downloads now live on R2 (files-next.cmux.com); the GitHub release copy is a
follow-up job that never holds the feed.

  upload --file F [--file ...]
      Writes each file to <prefix><name>, write-once, all at once (one thread
      per file), then reads each back from R2 and checks its size and SHA-256
      against the local file's, and checks the public base serves it at that size.
  download-batch --dmg F --signature F --feed F [--feed ...] [--delta F ...]
      After the DMG write and signature verification, overlaps optional delta
      uploads with DMG verification. Rewrites the feeds only once both required
      assets verify and only keeps this build's verified deltas.
  signature --feed F [--feed ...] --name N --out PATH
      Writes PATH: the EdDSA signature and length the enclosure named N carries
      in the feeds (every feed that names N must agree), as JSON. Uploaded beside the DMG as <N>.signature.json, it outlives
      the feed's two items, so an app that installs an older build by number
      (UpdaterService.switchToBuild) checks the same signature Sparkle would.
  rewrite --feed F --name N [--name ...]
      Points every enclosure <github-prefix><N> in F at <public-base>/<N>.
      --if-public rewrites only names the public base serves at the enclosure's
      length (the delta republish, which may carry older GitHub-only builds).
  write-feed --feed F (--pack-pins PINS [...] | --no-pack-pins) | --same-build [--expected-feed SNAPSHOT]
      A new build's feed is written only after every pack its app pins answers
      on the public base at the pinned size: --pack-pins names the build's
      language-packs.json and tools/tool-packs.json (the app downloads those
      packs on first use; 2026-12-10, build 4848082832201 went live with none
      of them published and no phone could reach a Mac on it). --no-pack-pins
      says the build pins none. One of the two is required for a new build.
      Replaces <prefix><basename F> only while the live feed's newest build is
      below this feed's newest build, with If-Match on the bytes it read, so two
      runs never move the feed back (a lost race re-reads and decides again).
      --same-build (the delta republish): only while the live feed's newest
      build is this feed's. With --expected-feed the revision must have been
      prepared from those exact live bytes. On conflict, writes the latest bytes
      to SNAPSHOT and exits 3 so the caller can prepare the revision again.
      Either way the feed written keeps the live feed's
      newest earlier builds until it holds KEEP_BUILDS (2) builds, so a pull
      (nightly-next-rollback.yml) always has a published build to fall back
      to: every build on the live feed passed the publish gate, and a pulled
      one is no longer on it.

Environment: AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY (the nightly-next scoped
token), R2_ENDPOINT, NIGHTLY_NEXT_R2_BUCKET, NIGHTLY_NEXT_R2_PREFIX,
NIGHTLY_NEXT_FEED_BASE. Every key passes nightly-next-guard.py r2-key first.
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import datetime as dt
import email.utils
import functools
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Callable
import time
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402
import deadline_http  # noqa: E402

HERE = Path(__file__).resolve().parent
UPLOADER = HERE / "upload-r2-object.py"
GUARD = HERE / "nightly-next-guard.py"
GITHUB_PREFIX = "https://github.com/manaflow-ai/cmux/releases/download/nightly-next/"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
CMUX_NS = "https://cmux.com/xml-namespaces/cmux"
FEED_PREFIXES = {b"sparkle": SPARKLE_NS.encode(), b"cmux": CMUX_NS.encode()}
RSS_OPEN = re.compile(rb"<rss\b[^>]*>")
IMMUTABLE_CACHE = "public, max-age=31536000, immutable"
FEED_CACHE = "no-cache, no-store, must-revalidate"
CONFLICT = 3
# The feed keeps this many builds: the new one and the newest earlier one, so a rollback can serve it.
KEEP_BUILDS = 2
KEEP_PUBLICATIONS = 3
PUBLICATION_HISTORY = re.compile(rb"<cmux:publicationHistory\b[^>]*(?:/>|>.*?</cmux:publicationHistory\s*>)", re.S)
ITEM = re.compile(rb"[ \t]*<item>.*?</item>[ \t]*\n?", re.S)
ITEM_VERSION = re.compile(rb"<sparkle:version>\s*(\d+)\s*</sparkle:version>")
ITEM_SOURCE = re.compile(rb"<cmux:sourceCommit(?:\s+[^>]*)?>\s*([0-9a-f]{7,40})\s*</cmux:sourceCommit>", re.I)
ITEM_CHANNEL = re.compile(rb"<sparkle:channel>\s*([^<]*?)\s*</sparkle:channel>")
NIGHTLY_CHANNELS = (None, b"cmux-next")  # what a Nightly-ring app is offered (untagged or cmux-next)
_sleep = time.sleep
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=16)
_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")
# Captured at import time so cross-repo unit tests (test_publish_nightly_next_r2.py) that patch
# urllib.request.urlopen in provenance_json continue to intercept it, while real traffic always uses
# _HTTP_POOL (HTTP/1.1 keep-alive + TCP_NODELAY + whole-call deadline) and never stdlib urlopen.
_STDLIB_URLOPEN = urllib.request.urlopen


def env(name: str) -> str:
    value = os.environ.get(name, "").strip()
    if not value:
        raise SystemExit(f"{name} is not set")
    return value


def public_base() -> str:
    return env("NIGHTLY_NEXT_FEED_BASE").rstrip("/") + "/"


def guard_key(key: str) -> None:
    subprocess.run([sys.executable, str(GUARD), "r2-key", env("NIGHTLY_NEXT_R2_BUCKET"), key], check=True)


def uploader_args(path: Path, key: str, cache: str, content_type: str) -> list[str]:
    return [sys.executable, str(UPLOADER), "--file", str(path), "--endpoint-url", env("R2_ENDPOINT"),
            "--bucket", env("NIGHTLY_NEXT_R2_BUCKET"), "--key", key,
            "--content-type", content_type, "--cache-control", cache]


def public_length(url: str, attempts: int = 5) -> int | None:
    """The Content-Length the public base serves for url, None on a 404 after retries."""
    for attempt in range(attempts):
        request = urllib.request.Request(url, method="HEAD", headers={"User-Agent": "cmux-nightly-next-r2/1"})
        try:
            _, _, headers = _HTTP_POOL.request(request, 30.0, raise_errors=True)
            return int(headers.get("Content-Length", "-1"))
        except (urllib.error.URLError, OSError, ValueError) as error:
            if attempt == attempts - 1:
                print(f"{url}: {error}", file=sys.stderr)
                return None
            _sleep(2 * (attempt + 1))
    return None


class PackPinsError(RuntimeError):
    """A pin file is unreadable, or a pinned pack is not public: the feed must not name the build."""


def pinned_packs(pins: list[Path]) -> list[tuple[str, int]]:
    """Every (url, size) a pin file names: language-packs.json "packs" and tool-packs.json "tools"."""
    found: dict[str, int] = {}

    def walk(node: object, where: str) -> None:
        if isinstance(node, dict):
            if "url" in node:
                url, size = node.get("url"), node.get("size")
                if not isinstance(url, str) or not url.startswith("https://") or type(size) is not int or size <= 0:
                    raise PackPinsError(f"{where}: a pinned pack needs an https url and a positive size, got {node!r}")
                if found.setdefault(url, size) != size:
                    raise PackPinsError(f"{where}: {url} is pinned at two sizes")
                return
            for value in node.values():
                walk(value, where)
        elif isinstance(node, list):
            for value in node:
                walk(value, where)

    for path in pins:
        try:
            walk(json.loads(path.read_text(encoding="utf-8")), str(path))
        except (OSError, ValueError) as error:
            raise PackPinsError(f"{path}: cannot read the pack pins: {error}") from error
    return sorted(found.items())


def require_published_packs(pins: list[Path]) -> None:
    """Refuses the feed write unless the public base serves every pinned pack at its pinned size.

    The app's bundle pins each pack by URL and downloads it on first use, so a feed that names a
    build whose packs are not public hands every updater a build that cannot start those parts.
    """
    packs = pinned_packs(pins)
    if not packs:
        print("pack pins: none pinned; nothing to check before the feed write")
        return
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(packs))) as pool:
        served = list(pool.map(lambda pack: public_length(pack[0]), packs))
    missing = [f"{url} (pinned {size} bytes, public base serves {'nothing' if got is None else got})"
               for (url, size), got in zip(packs, served) if got != size]
    if missing:
        raise PackPinsError(
            f"refusing the feed write: {len(missing)} of {len(packs)} pinned packs are not published. Publish them "
            "first (scripts/cmux-next/publish-language-packs.sh language-packs), then write the feed:\n  "
            + "\n  ".join(missing))
    print(f"pack pins: the public base serves all {len(packs)} pinned packs; the feed may name this build")


def file_sha256(path: Path) -> str:
    if _HAS_FILE_DIGEST:
        with path.open("rb") as handle:
            return hashlib.file_digest(handle, "sha256").hexdigest()
    digest = hashlib.sha256()
    buf = bytearray(1 << 20)
    view = memoryview(buf)
    with path.open("rb") as handle:
        while True:
            n = handle.readinto(buf)
            if not n:
                break
            digest.update(view[:n])
    return digest.hexdigest()


def stored_digest(key: str) -> tuple[int, str]:
    """(size, SHA-256) of the object's bytes as R2 stores them, read back through the S3 API.

    Straight from R2, not the public base: a CDN read can trickle (files.cmux.com served a binary at
    4-35 KB/s), and upload-r2-object.py --download-to bounds each attempt and retries. A transient
    read-back transport failure after the write is retried by upload_one."""
    with tempfile.TemporaryDirectory(prefix="nightly-next-r2-readback-") as scratch:
        copy = Path(scratch) / "object"
        subprocess.run([sys.executable, str(UPLOADER), "--endpoint-url", env("R2_ENDPOINT"),
                        "--bucket", env("NIGHTLY_NEXT_R2_BUCKET"), "--key", key, "--download-to", str(copy)],
                       check=True)
        return copy.stat().st_size, file_sha256(copy)


def verification_attempts() -> int:
    return max(1, int(os.environ.get("CMUX_R2_VERIFICATION_ATTEMPTS", "3")))


def verification_retry_delay() -> float:
    return float(os.environ.get("CMUX_R2_VERIFICATION_RETRY_DELAY", "5"))


# key -> the uploader's --proof-to receipt: R2 checked the written bytes, so verify_upload need not read them back.
WRITE_PROOFS: dict[str, dict] = {}


def write_proof(proof_file: Path) -> dict | None:
    try:
        proof = json.loads(proof_file.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return proof if isinstance(proof, dict) else None


def write_upload(path: Path) -> tuple[str, float, float]:
    key = env("NIGHTLY_NEXT_R2_PREFIX") + path.name
    guard_key(key)
    started = time.monotonic()
    content_type = "application/x-apple-diskimage" if path.suffix == ".dmg" else "application/octet-stream"
    if path.suffix in (".json",):
        content_type = "application/json"
    elif path.suffix == ".txt":
        content_type = "text/plain; charset=utf-8"
    with tempfile.TemporaryDirectory(prefix="nightly-next-r2-proof-") as scratch:
        proof_file = Path(scratch) / "proof.json"
        subprocess.run(uploader_args(path, key, IMMUTABLE_CACHE, content_type)
                       + ["--write-once", "--proof-to", str(proof_file)], check=True)
        proof = write_proof(proof_file)
    if proof is not None:
        WRITE_PROOFS[key] = proof
    return key, started, time.monotonic()


def verify_upload(path: Path, key: str, started: float, written_at: float, *,
                  precomputed: tuple[int, str] | None = None) -> str:
    if precomputed is not None:
        size, sha256 = precomputed
        hashed_at = written_at
    else:
        size, sha256 = path.stat().st_size, file_sha256(path)
        hashed_at = time.monotonic()
    url = public_base() + path.name
    attempts = verification_attempts()
    delay = verification_retry_delay()
    storage_verified_at = None
    how = "R2 read-back"
    proof = WRITE_PROOFS.get(key)
    if proof is not None and proof.get("sha256") == sha256 and proof.get("size") == size:
        # The write itself proved these bytes (upload-r2-object.py _proved); reading 288 MB back through the
        # runner's line only proves them again (run 49876653763: 39.5 s for the DMG, 41.5 s for one delta).
        storage_verified_at, how = hashed_at, f"R2 {proof.get('proof')} proof"
    for attempt in range(1, attempts + 1):
        if storage_verified_at is None:
            try:
                stored = stored_digest(key)
            except subprocess.CalledProcessError:
                if attempt == attempts:
                    raise
                print(f"{key}: R2 read-back attempt {attempt} of {attempts} failed; retrying in {delay * attempt:g}s",
                      file=sys.stderr, flush=True)
                _sleep(delay * attempt)
                continue
            if stored != (size, sha256):
                raise RuntimeError(f"s3://{env('NIGHTLY_NEXT_R2_BUCKET')}/{key} holds {stored[0]} bytes with SHA-256 "
                                   f"{stored[1]}, expected {size} bytes with SHA-256 {sha256}")
            # The object is write-once. Keep its verified digest across public length retries.
            storage_verified_at = time.monotonic()
        served = public_length(url)
        if served == size:
            finished = time.monotonic()
            return (f"{path.name}: {size} bytes, SHA-256 {sha256}, in {finished - started:.1f} s "
                    f"(write {written_at - started:.1f} s, local hash {hashed_at - written_at:.1f} s, "
                    f"{how} {storage_verified_at - hashed_at:.1f} s, "
                    f"public verification {finished - storage_verified_at:.1f} s), live at {url}")
        if attempt == attempts:
            raise RuntimeError(f"{url} serves {served} bytes, expected {size}")
        print(f"{url}: public verification attempt {attempt} of {attempts} served {served} bytes; "
              f"retrying in {delay * attempt:g}s", file=sys.stderr, flush=True)
        _sleep(delay * attempt)
    raise AssertionError("verification loop exhausted")


def upload_one(path: Path) -> str:
    return verify_upload(path, *write_upload(path))


def upload(files: list[Path]) -> int:
    missing = [str(f) for f in files if not f.is_file()]
    if missing:
        raise SystemExit(f"missing: {', '.join(missing)}")
    started = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(files)) as pool:
        futures = {pool.submit(upload_one, f): f for f in files}
        failed = []
        for future in concurrent.futures.as_completed(futures):
            try:
                print(future.result(), flush=True)
            except Exception as error:  # report every failure, not only the first
                failed.append(f"{futures[future].name}: {error}")
    if failed:
        print("\n".join(failed), file=sys.stderr)
        return 1
    print(f"{len(files)} files on R2 in {time.monotonic() - started:.1f} s")
    return 0


def report_upload(future: concurrent.futures.Future[str], path: Path, *, optional: bool = False) -> bool:
    try:
        print(future.result(), flush=True)
    except Exception as error:
        prefix = "::warning::" if optional else ""
        print(f"{prefix}{path.name}: {error}", file=sys.stderr)
        return False
    return True


def upload_download_batch(dmg: Path, signature_file: Path, deltas: list[Path], feeds: list[Path]) -> int:
    from nightly_next_delta_check import prune

    missing = [str(path) for path in (dmg, signature_file) if not path.is_file()]
    if missing:
        raise SystemExit(f"missing: {', '.join(missing)}")
    # Keep a read-back worker in addition to one per delta, plus a slot to overlap
    # the local DMG SHA-256 with the DMG upload so verification starts with 0s local hash wait.
    # The required DMG write still gets the upload link first: no delta is submitted until the
    # write and signature proof finish.
    workers = max(3, len(deltas) + 1)
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        signature = pool.submit(upload_one, signature_file)
        dmg_hash = pool.submit(lambda: (dmg.stat().st_size, file_sha256(dmg)))
        dmg_write = pool.submit(write_upload, dmg)
        try:
            written = dmg_write.result()
        except Exception as error:
            print(f"{dmg.name}: {error}", file=sys.stderr)
            report_upload(signature, signature_file)
            return 1
        dmg_proof = pool.submit(verify_upload, dmg, *written, precomputed=dmg_hash.result())
        if not report_upload(signature, signature_file):
            report_upload(dmg_proof, dmg)
            return 1
        pending = {pool.submit(upload_one, path): path for path in deltas}
        if not report_upload(dmg_proof, dmg):
            for future in pending:
                future.cancel()
            return 1
        verified_deltas = {pending[future].name for future in concurrent.futures.as_completed(pending)
                           if report_upload(future, pending[future], optional=True)}

    # HEAD alone cannot prove a same-size immutable object matches the local delta.
    # Keep carried deltas under their existing public-URL policy.
    delta_prefix = dmg.stem + "-"
    def verified_or_carried(name: str) -> bool:
        return not name.startswith(delta_prefix) or name in verified_deltas

    for feed in feeds:
        if rewrite(feed, {dmg.name}, False):
            return 1
        rewrite(feed, set(), True, keep=verified_or_carried)
        kept, dropped = prune(feed, public_base(), keep=verified_or_carried)
        print(f"{feed.name}: kept {len(kept)} deltas, dropped {len(dropped)}")
    return 0


ENCLOSURE_URL = re.compile(r'(url=")([^"]+)(")')
PQ_ALGORITHM = "ML-DSA-87"
MLDSA87_SIGNATURE_SIZE = 4627


def is_valid_archive_name(name: str) -> bool:
    return bool(name) and name not in (".", "..") and not any(c in name for c in ("/", "\\", "\n", "\r"))


def canonical_pq_message(name: str, length: int, sha256_hex: str, signed_at: int, ed_signature: str) -> bytes:
    """Domain-separated canonical message matching ArchiveSignaturePQ.canonicalMessage in Swift."""
    if not is_valid_archive_name(name):
        raise ValueError(f"invalid archive name: {name!r}")
    if "\n" in ed_signature or "\r" in ed_signature or not ed_signature:
        raise ValueError("ed_signature must be a non-empty single-line value")
    text = f"cmux-sparkle-archive-v1\n{name}\n{length}\n{sha256_hex.lower()}\n{signed_at}\n{ed_signature}"
    return text.encode("utf-8")


def _openssl_supports_mldsa87(binary: str) -> bool:
    try:
        probe = run_bounded(
            [binary, "list", "-signature-algorithms"],
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
            timeout=10,
        )
        return probe.returncode == 0 and "ML-DSA-87" in probe.stdout
    except (OSError, subprocess.TimeoutExpired):
        return False


def resolve_openssl_bin(explicit: str | None = None) -> str:
    if explicit and explicit.strip():
        return explicit.strip()
    env_bin = os.environ.get("CMUX_OPENSSL_BIN", "").strip()
    if env_bin:
        return env_bin
    fallback: str | None = None
    for candidate in ("/opt/homebrew/opt/openssl@4/bin/openssl", "/opt/homebrew/opt/openssl@3/bin/openssl", "openssl"):
        found = shutil.which(candidate) if "/" not in candidate else (candidate if os.access(candidate, os.X_OK) else None)
        if not found:
            continue
        if fallback is None:
            fallback = found
        if _openssl_supports_mldsa87(found):
            return found
    return fallback or "openssl"


def sign_mldsa87(message: bytes, key_pem: str, openssl_bin: str | None = None) -> str:
    """Signs `message` with a FIPS 204 ML-DSA-87 private key PEM via OpenSSL pkeyutl -rawin."""
    openssl = resolve_openssl_bin(openssl_bin)
    with tempfile.TemporaryDirectory(prefix="cmux-sparkle-pq-") as scratch:
        scratch_dir = Path(scratch)
        msg_path = scratch_dir / "message.bin"
        sig_path = scratch_dir / "signature.bin"
        msg_path.write_bytes(message)
        if key_pem.lstrip().startswith("-----BEGIN "):
            key_path = scratch_dir / "key.pem"
            pem_bytes = (key_pem if key_pem.endswith("\n") else key_pem + "\n").encode("utf-8")
            fd = os.open(key_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as handle:
                handle.write(pem_bytes)
        else:
            if "\n" in key_pem or "\r" in key_pem or len(key_pem) > 256:
                raise RuntimeError("ML-DSA-87 inline PEM is malformed (missing '-----BEGIN ' header)")
            key_path = Path(key_pem)
            if not key_path.is_file():
                raise RuntimeError("ML-DSA-87 signing key file not found (or inline PEM missing '-----BEGIN ' header)")
        proc = run_bounded(
            [openssl, "pkeyutl", "-sign", "-rawin", "-inkey", str(key_path), "-in", str(msg_path), "-out", str(sig_path)],
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
            timeout=30,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"openssl ML-DSA-87 sign failed ({openssl}): {proc.stderr.strip()}")
        raw_sig = sig_path.read_bytes()
        if len(raw_sig) != MLDSA87_SIGNATURE_SIZE:
            raise RuntimeError(f"unexpected ML-DSA-87 signature size {len(raw_sig)} (expected {MLDSA87_SIGNATURE_SIZE})")
        return base64.b64encode(raw_sig).decode("ascii")


def signature(
    feeds: list[Path],
    name: str,
    out: Path,
    *,
    archive: Path | None = None,
    pq_key_pem: str | None = None,
    pq_key_id: str | None = None,
    signed_at: int | None = None,
    openssl_bin: str | None = None,
) -> int:
    """Writes out from the item enclosures (not deltas) in feeds whose URL ends in /name.

    When `archive` is given, verifies its size against the enclosure length and records
    `sha256` and `signedAt` (CUP-style freshness timestamp). When `pq_key_pem` and
    `pq_key_id` (or env `CMUX_SPARKLE_PQ_SIGNING_KEY_PEM` + `CMUX_SPARKLE_PQ_KEY_ID`)
    are also supplied, adds a hybrid FIPS 204 ML-DSA-87 signature (CMUX-2531).
    """
    if not is_valid_archive_name(name):
        print(f"invalid archive name: {name!r}", file=sys.stderr)
        return 1
    found = set()
    for feed in feeds:
        if not feed.is_file():
            continue
        for item in ET.parse(feed).getroot().iter("item"):
            for element in item.findall("enclosure"):
                if (element.get("url") or "").rsplit("/", 1)[-1] == name:
                    found.add((element.get(f"{{{SPARKLE_NS}}}edSignature") or "", element.get("length") or ""))
    if len(found) != 1:
        print(f"{len(found)} different enclosures name {name}, expected 1: {sorted(found)}", file=sys.stderr)
        return 1
    signed, length = found.pop()
    if not signed or not length.isdigit() or "\n" in signed or "\r" in signed:
        print(f"the enclosure {name} has no valid sparkle:edSignature or length", file=sys.stderr)
        return 1
    length_int = int(length)
    payload: dict[str, object] = {"name": name, "edSignature": signed, "length": length_int}

    raw_key_pem = pq_key_pem if pq_key_pem is not None else os.environ.get("CMUX_SPARKLE_PQ_SIGNING_KEY_PEM", "")
    raw_key_id = pq_key_id if pq_key_id is not None else os.environ.get("CMUX_SPARKLE_PQ_KEY_ID", "")
    key_pem = raw_key_pem.strip() or None
    key_id = raw_key_id.strip() or None
    if bool(key_pem) != bool(key_id):
        print("both --pq-key-pem/CMUX_SPARKLE_PQ_SIGNING_KEY_PEM and --pq-key-id/CMUX_SPARKLE_PQ_KEY_ID are required together", file=sys.stderr)
        return 1
    if key_pem and archive is None:
        print("ML-DSA-87 signing requires --archive so sha256 can be bound into the signed envelope", file=sys.stderr)
        return 1

    if archive is not None:
        if not archive.is_file():
            print(f"archive not found: {archive}", file=sys.stderr)
            return 1
        actual_size = archive.stat().st_size
        if actual_size != length_int:
            print(f"archive {archive} is {actual_size} bytes, feed enclosure says {length_int}", file=sys.stderr)
            return 1
        archive_sha = file_sha256(archive)
        ts = int(time.time()) if signed_at is None else int(signed_at)
        payload["sha256"] = archive_sha
        payload["signedAt"] = ts
        if key_pem and key_id:
            try:
                msg = canonical_pq_message(name, length_int, archive_sha, ts, signed)
                pq_sig = sign_mldsa87(msg, key_pem, openssl_bin=openssl_bin)
            except Exception as error:
                print(f"ML-DSA-87 signing failed: {error}", file=sys.stderr)
                return 1
            payload["pqAlgorithm"] = PQ_ALGORITHM
            payload["pqKeyId"] = key_id
            payload["pqSignature"] = pq_sig

    out.write_text(json.dumps(payload) + "\n", encoding="utf-8")
    pq_note = f", PQ={payload['pqAlgorithm']}:{payload['pqKeyId']}" if "pqSignature" in payload else ""
    print(f"{out.name}: {name}, {length} bytes{pq_note}")
    return 0


def rewrite(feed: Path, names: set[str], if_public: bool, *,
            keep: Callable[[str], bool] | None = None) -> int:
    text = feed.read_text(encoding="utf-8")
    base = public_base()
    lengths = {}
    if if_public:
        # Each enclosure's declared length, to check the public copy against.
        root = ET.fromstring(text)
        for element in root.iter("enclosure"):
            url = element.get("url") or ""
            if url.startswith(GITHUB_PREFIX):
                lengths[url[len(GITHUB_PREFIX):]] = element.get("length")
    def eligible_name(match: re.Match) -> str | None:
        url = match.group(2)
        if not url.startswith(GITHUB_PREFIX):
            return None
        name = url[len(GITHUB_PREFIX):]
        if "/" in name or not name.startswith("cmux-nightly-next-macos-"):
            return None
        if (names and name not in names) or (keep is not None and not keep(name)):
            return None
        return name

    # Independent public HEAD checks need not serialize the feed rewrite. Probe
    # each eligible immutable URL once per feed, with the same bounded attempt
    # count and length comparison as before. Never probe rejected enclosures.
    eligible = {}
    served_lengths = {}
    if if_public:
        for match in ENCLOSURE_URL.finditer(text):
            name = eligible_name(match)
            if name is not None:
                eligible[match.start()] = name
        candidates = list(dict.fromkeys(eligible.values()))
        if len(candidates) == 1:
            name = candidates[0]
            served_lengths[name] = public_length(base + name, attempts=1)
        elif candidates:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(candidates))) as pool:
                served_lengths = dict(zip(candidates, pool.map(
                    lambda name: public_length(base + name, attempts=1), candidates)))

    changed = []

    def replace(match: re.Match) -> str:
        name = eligible.get(match.start()) if if_public else eligible_name(match)
        if name is None:
            return match.group(0)
        if if_public:
            served = served_lengths[name]
            if served is None or str(served) != str(lengths.get(name)):
                return match.group(0)
        changed.append(name)
        return f"{match.group(1)}{base}{name}{match.group(3)}"

    text = ENCLOSURE_URL.sub(replace, text)
    feed.write_text(text, encoding="utf-8")
    for name in changed:
        print(f"{feed.name}: {name} -> {base}{name}")
    if names and not if_public and not set(names) <= set(changed):
        print(f"{feed.name}: no GitHub enclosure for {sorted(set(names) - set(changed))}", file=sys.stderr)
        return 1
    return 0


def newest_build(xml: bytes) -> int:
    # The live feed may predate bind_feed_prefixes (11-01: an unbound cmux: prefix).
    root = ET.fromstring(bind_feed_prefixes(xml))
    builds = [0]
    for element in root.iter():
        if element.tag == f"{{{SPARKLE_NS}}}version" and (element.text or "").strip().isdigit():
            builds.append(int(element.text.strip()))
        value = element.get(f"{{{SPARKLE_NS}}}version")
        if value and value.isdigit():
            builds.append(int(value))
    return max(builds)


def item_builds(xml: bytes) -> list[tuple[re.Match, int]]:
    found = []
    for match in ITEM.finditer(xml):
        version = ITEM_VERSION.search(match.group(0))
        if version is not None:
            found.append((match, int(version.group(1))))
    return found


def item_source(xml: bytes, build: int) -> str | None:
    """The source commit attached to the item's build, if the feed has one."""
    for match, item_build in item_builds(xml):
        if item_build != build:
            continue
        source = ITEM_SOURCE.search(match.group(0))
        return source.group(1).decode("ascii").lower() if source else None
    return None


def add_source(xml: bytes, source_sha: str) -> bytes:
    """Attach the authenticated build source so later writers can order by source."""
    if not re.fullmatch(r"[0-9a-f]{40}", source_sha):
        raise ValueError(f"invalid source SHA {source_sha!r}")
    build = newest_build(xml)
    matches = [(match, value) for match, value in item_builds(xml) if value == build]
    if len(matches) != 1:
        raise ValueError(f"feed must have exactly one newest item for source {source_sha}")
    match, _ = matches[0]
    item = match.group(0)
    source_line = ('            <cmux:sourceCommit xmlns:cmux="https://cmux.com/xml-namespaces/cmux">'
                   f"{source_sha}</cmux:sourceCommit>\n").encode()
    if ITEM_SOURCE.search(item):
        item = ITEM_SOURCE.sub(source_line.strip(), item, count=1)
    else:
        item = item.replace(b"</item>", source_line + b"        </item>", 1)
    return bind_feed_prefixes(xml[:match.start()] + item + xml[match.end():])


FULL_SOURCE = re.compile(r"[0-9a-f]{40}")


def require_newest_source(xml: bytes, name: str) -> None:
    """Detector: refuse a feed whose newest item carries no full cmux:sourceCommit.

    Every reader that maps the nightly to a commit (install-static.sh nightly_commit,
    hot-verify, bench, the build bisect, the release notes, the ring) reads this tag
    off the newest item. A write without it would silently strand all of them, so the
    writer refuses it here rather than leaving each reader to notice later.
    """
    build = newest_build(xml)
    source = item_source(xml, build)
    if source is None or not FULL_SOURCE.fullmatch(source):
        raise RuntimeError(f"{name}: refusing to publish build {build} without a full cmux:sourceCommit "
                           f"(found {source!r}); pass --source-sha, or revise a live item that has one")


def bind_feed_prefixes(xml: bytes) -> bytes:
    """Declare on the <rss> root every feed prefix (sparkle:, cmux:) the feed uses.

    Items are copied between feeds as bytes. An item that relied on its old feed's
    root declaration (a bare <cmux:sourceCommit>) has an unbound prefix in a feed
    whose root lacks it, and no XML parser reads that feed. An inline declaration
    on some other item does not bind it, so the check is on the root tag alone.
    """
    root = RSS_OPEN.search(xml)
    if root is None:
        return xml
    opening = root.group(0)
    for prefix, uri in FEED_PREFIXES.items():
        used = re.search(rb"[<\s]" + prefix + rb":[A-Za-z_]", xml) is not None
        if used and re.search(rb"\sxmlns:" + prefix + rb"\s*=", opening) is None:
            opening = opening[:-1] + b" xmlns:" + prefix + b'="' + uri + b'">'
    return xml[:root.start()] + opening + xml[root.end():]


SHA_RE = re.compile(r"[0-9a-f]{40}")


def source_mirrors() -> list[str]:
    """The host's verified git mirrors, the same ones the publish job reads scripts/ci from."""
    named = os.environ.get("NIGHTLY_NEXT_SOURCE_MIRRORS")
    if named is not None:
        return [m for m in named.split(os.pathsep) if m]
    fleet = os.environ.get("GLAEDA_GIT_MIRROR_DIR", "/Users/Shared/cmux-build-fleet/git")
    return ["/var/lib/cmux-git/cmux.git", f"{fleet}/cmux.git"]


def mirror_ready(mirror: Path) -> bool:
    if (mirror / "cmux-ready").exists() and not Path("/var/lib/cmux-git/repair").exists():
        return True
    return (mirror / "glaeda-verified").is_file() and not (mirror / "glaeda-repair-pending").exists()


def mirror_source_order(live_source: str, candidate_source: str) -> bool | None:
    """Answer the source order from a local git mirror, with no GitHub call.

    Ancestry is content-addressed, so a mirror holding both commits gives the
    same answer as GitHub's compare (ahead or identical: True; behind or
    diverged: False). None when no ready mirror holds both commits.
    RFD 0265 (GitHub Zero): the feed write must not need api.github.com.
    """
    if not (SHA_RE.fullmatch(live_source) and SHA_RE.fullmatch(candidate_source)):
        return None
    for name in source_mirrors():
        mirror = Path(name)
        if not mirror.is_dir() or not mirror_ready(mirror):
            continue
        git = ["git", "--git-dir", str(mirror)]
        try:
            held = all(run_bounded(git + ["cat-file", "-e", f"{sha}^{{commit}}"], check=False,
                                      capture_output=True, timeout=30).returncode == 0
                       for sha in (live_source, candidate_source))
            if not held:
                continue
            ancestry = run_bounded(git + ["merge-base", "--is-ancestor", live_source, candidate_source],
                                      check=False, capture_output=True, timeout=60)
        except (OSError, subprocess.TimeoutExpired):
            continue
        if ancestry.returncode in (0, 1):
            print(f"source order read from the git mirror {mirror}, not GitHub")
            return ancestry.returncode == 0
    return None


def source_order(live_source: str, candidate_source: str) -> bool:
    """Whether candidate_source is live_source or a descendant of it.

    The feed's build number is a run id, not a source ordering. It is checked
    on every CAS read, so a late run of an older source cannot win by having a
    larger run id. A local git mirror answers first; GitHub's compare status,
    authenticated by the workflow token, is the fallback.
    """
    local = mirror_source_order(live_source.lower(), candidate_source.lower())
    if local is not None:
        return local
    repository = os.environ.get("GITHUB_REPOSITORY", "").strip()
    if not repository or not os.environ.get("GH_TOKEN") and not os.environ.get("GITHUB_TOKEN"):
        raise RuntimeError("cannot compare nightly-next source commits without an authenticated GitHub token")
    result = subprocess.run(
        ["gh", "api", f"repos/{repository}/compare/{live_source}...{candidate_source}", "--jq", ".status"],
        check=False, capture_output=True, text=True,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "GitHub compare failed").strip()
        raise RuntimeError(f"could not compare live source {live_source} with candidate {candidate_source}: {detail}")
    status = result.stdout.strip().lower()
    if status not in {"ahead", "identical", "behind", "diverged"}:
        raise RuntimeError(f"GitHub compare returned unknown status {status!r}")
    return status in {"ahead", "identical"}


def superseded(live_source: str | None, candidate_source: str | None) -> bool:
    """Whether the live feed already serves the candidate's source or a descendant of it.

    Such a refusal is not a failure: a newer publication won the feed and this run has nothing left to do, so the
    job ends with a notice, not red (Leo, 2026-12-10: "the same-or-older feed refusal should end neutral, not red").
    A diverged or unreadable order stays a refusal. Run 48542727643: the feed served 7543f5568d, 11 commits ahead of
    the candidate 6062c241e2, and nightly-next-one failed with "Nothing published".
    """
    if not live_source or not candidate_source:
        return False
    live_source, candidate_source = live_source.lower(), candidate_source.lower()
    if live_source == candidate_source:
        return True
    try:
        return source_order(candidate_source, live_source)
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        print(f"could not read whether live source {live_source} descends from {candidate_source}: {error}")
        return False


def refusal_lines(live_source: str | None) -> str:
    """A refusal's outputs. The live source rides along so the upload step can ask, once for every feed, whether
    the live feed already serves this source or a newer one (superseded): write_feed itself adds no read."""
    lines = "feed_written=false\npublication_refused=true\n"
    if live_source and re.fullmatch(r"[0-9a-f]{40}", live_source.lower()):
        lines += f"publication_live_source={live_source.lower()}\n"
    return lines


def signed_notes_source(build: int) -> str | None:
    """Read the exact live build's signed notes as a markerless-feed fallback."""
    base = os.environ.get("NIGHTLY_NEXT_FEED_BASE", "").strip().rstrip("/")
    public_key = os.environ.get("NIGHTLY_NEXT_CONTENT_PUBLIC_KEY", "").strip()
    if not base or not public_key:
        return None
    with tempfile.TemporaryDirectory(prefix="nightly-next-notes-") as scratch:
        notes = Path(scratch) / f"{build}.json"
        signature = Path(scratch) / f"{build}.json.sig"
        targets = ((notes, f"notes/{build}.json"), (signature, f"notes/{build}.json.sig"))

        def _fetch_note(suffix: str) -> bytes | None:
            request = urllib.request.Request(f"{base}/{suffix}", headers={"User-Agent": "cmux-nightly-next-r2/1"})
            try:
                _, body, _ = _HTTP_POOL.request(request, 30.0, raise_errors=True)
                return body
            except urllib.error.HTTPError as error:
                if error.code == 404:
                    return None
                raise RuntimeError(f"could not read signed notes for live build {build}: HTTP {error.code}") from error
            except (urllib.error.URLError, OSError) as error:
                raise RuntimeError(f"could not read signed notes for live build {build}: {error}") from error

        with concurrent.futures.ThreadPoolExecutor(max_workers=len(targets)) as pool:
            futs = [(path, pool.submit(_fetch_note, suffix)) for path, suffix in targets]
            fetched = [(path, fut.result()) for path, fut in futs]
        for path, body in fetched:
            if body is None:
                return None
            path.write_bytes(body)
        verifier = Path(os.environ.get("PUBLISH_TOOLING", "")) / "cmux-next/release-notes.py"
        if not verifier.is_file():
            verifier = HERE.parent / "cmux-next/release-notes.py"
        checked = subprocess.run(
            [sys.executable, str(verifier), "verify", "--public-key", public_key, str(notes)],
            check=False, capture_output=True, text=True,
        )
        if checked.returncode != 0:
            detail = (checked.stderr or checked.stdout or "signature verification failed").strip()
            raise RuntimeError(f"signed notes for live build {build} failed verification: {detail}")
        try:
            payload = json.loads(notes.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise RuntimeError(f"signed notes for live build {build} are not valid JSON: {error}") from error
        if str(payload.get("build", "")) != str(build):
            raise RuntimeError(f"signed notes identify build {payload.get('build')!r}, not live build {build}")
        source = str(payload.get("head", "")).strip().lower()
        if not re.fullmatch(r"[0-9a-f]{40}", source):
            raise RuntimeError(f"signed notes for live build {build} have no full source head")
        return source


def provenance_json(path: str, token: str) -> dict:
    """One bounded authenticated read; migration never waits on a quota reset."""
    request = urllib.request.Request("https://api.github.com/" + path, headers={
        "Authorization": "Bearer " + token, "Accept": "application/vnd.github+json",
        "User-Agent": "cmux-nightly-next-source/1",
    })
    patched = urllib.request.urlopen
    try:
        if patched is not _STDLIB_URLOPEN:
            with patched(request, timeout=15) as response:
                return json.load(response)
        _, body, _ = _HTTP_POOL.request(request, 15.0, raise_errors=True)
        return json.loads(body)
    except (urllib.error.URLError, OSError, ValueError) as error:
        raise RuntimeError(f"could not read compiled-source provenance: {type(error).__name__}") from error


def compiled_artifact_source(build: int) -> str | None:
    """Migrate markerless recovered feeds using their original compiler receipt.

    As in resume-unsigned-nightly.py, the dSYM artifact name records the resolved
    source; the workflow head may be ahead of it. Only authenticated metadata
    from that build's successful protected producer attempt is accepted.
    """
    repository = os.environ.get("GITHUB_REPOSITORY", "")
    token = os.environ.get("NIGHTLY_NEXT_PROVENANCE_TOKEN", "")
    encoded = str(build)
    if repository != "manaflow-ai/cmux" or not token or len(encoded) <= 2 or int(encoded[-2:]) < 1:
        return None
    run_id, attempt = int(encoded[:-2]), int(encoded[-2:])
    prefix = f"repos/{repository}/actions/runs/{run_id}"
    endpoints = (
        f"{prefix}/attempts/{attempt}",
        f"{prefix}/attempts/{attempt}/jobs?per_page=100",
        f"{prefix}/artifacts?per_page=100",
    )
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(endpoints)) as pool:
        futs = [pool.submit(provenance_json, endpoint, token) for endpoint in endpoints]
        run, job_list, artifact_list = (fut.result() for fut in futs)
    if job_list.get("total_count", 101) > 100 or artifact_list.get("total_count", 101) > 100:
        raise RuntimeError("compiled-source lookup exceeds its bounded metadata page")
    identity = run.get("repository", {})
    if not (run.get("id") == run_id and run.get("run_attempt") == attempt and
            identity.get("full_name") == repository and isinstance(identity.get("id"), int) and
            run.get("head_repository", {}).get("full_name") == repository and
            run.get("path") == ".github/workflows/nightly.yml" and
            run.get("head_branch") == "nightly-next" and run.get("event") in {"push", "workflow_dispatch"}):
        raise RuntimeError("compiled-source run is not the exact protected nightly producer")
    jobs = [job for job in job_list.get("jobs", []) if job.get("name") in ("build-nightly-app", "build-nightly-app / build-nightly-app") and
            job.get("run_attempt") == attempt and job.get("conclusion") == "success"]
    if len(jobs) != 1 or not jobs[0].get("started_at") or not jobs[0].get("completed_at"):
        raise RuntimeError("compiled-source build has no unique successful producer attempt")
    job = jobs[0]
    sources = []
    for artifact in artifact_list.get("artifacts", []):
        name = re.fullmatch(r"nightly-next-dsyms-([0-9a-f]{40})", artifact.get("name", ""))
        if not name or artifact.get("expired") is not False or not (
                job["started_at"] <= artifact.get("created_at", "") <= job["completed_at"]):
            continue
        origin = artifact.get("workflow_run", {})
        if not (origin.get("id") == run_id and origin.get("head_sha") == run.get("head_sha") and
                origin.get("head_branch") == "nightly-next" and
                origin.get("repository_id") == origin.get("head_repository_id") == identity["id"] and
                isinstance(artifact.get("id"), int) and artifact["id"] > 0 and
                re.fullmatch(r"sha256:[0-9a-f]{64}", artifact.get("digest", ""))):
            raise RuntimeError("compiled-source artifact identity does not match its producer")
        sources.append(name.group(1))
    if len(sources) != 1:
        raise RuntimeError("compiled-source build has no unique unexpired source receipt")
    return sources[0]


def nightly_item(item: bytes) -> bool:
    channel = ITEM_CHANNEL.search(item)
    return (channel.group(1) if channel else None) in NIGHTLY_CHANNELS


def keep_earlier_builds(ours: bytes, live: bytes, keep: int = KEEP_BUILDS) -> bytes:
    """OURS, holding a Nightly-ring item (untagged or cmux-next) for each of the KEEP - 1 newest builds
    below OURS' newest that either feed offers Nightly apps, taken from the live feed when OURS lacks it.

    Counting over both feeds means a feed combined from an older read (a lost race) still takes a
    build that landed meanwhile. A Dev-tagged (cmux-next-dev) item never counts: a Nightly app rejects
    it, so it could not serve a rollback. Where OURS has a wanted build only as Dev items (a promotion
    raced this write), those items give way to the live feed's Nightly item. Kept items are the live
    feed's bytes, after OURS' last item."""
    mine = item_builds(ours)
    if not mine:
        return ours
    newest = max(build for _, build in mine)
    nightly_mine = {build for match, build in mine if nightly_item(match.group(0))}
    theirs = [(match, build) for match, build in item_builds(live) if nightly_item(match.group(0))]
    earlier = {build for build in nightly_mine if build < newest} | {build for _, build in theirs if build < newest}
    wanted = set(sorted(earlier, reverse=True)[:keep - 1]) - nightly_mine
    added, taken = [], set()
    for match, build in sorted(theirs, key=lambda entry: entry[1], reverse=True):
        if build in wanted and build not in taken:
            item = match.group(0)
            added.append(item if item.endswith(b"\n") else item + b"\n")
            taken.add(build)
    if not added:
        return ours
    kept, cursor = [], 0
    for match, build in mine:
        kept.append(ours[cursor:match.start()])
        if build not in taken:  # a Dev item of a build whose Nightly item is added gives way to it
            kept.append(match.group(0))
        cursor = match.end()
    end = len(b"".join(kept))
    kept.append(ours[cursor:])
    body = b"".join(kept)
    return body[:end] + b"".join(added) + body[end:]


def publication_receipt_valid(receipt: dict[str, str]) -> bool:
    """Only complete published identities count toward the compatibility window."""
    if not receipt.get("build", "").isdigit() or int(receipt["build"]) <= 0:
        return False
    if not FULL_SOURCE.fullmatch(receipt.get("sourceCommit", "")):
        return False
    if not receipt.get("enclosure", "").startswith("https://"):
        return False
    try:
        published = email.utils.parsedate_to_datetime(receipt.get("pubDate", ""))
        return published.tzinfo is not None
    except (ValueError, TypeError, OverflowError):
        return False


def publication_receipts(xml: bytes, promoted_builds: set[int] | None = None) -> list[dict[str, str]]:
    """Read the live receipt window, bootstrapping only from actual live items.

    An incomplete release ends the provable window: skipping it would falsely
    describe three older releases as the last three. Embedded receipts retain
    the original publication fields across same-build metadata/delta revisions.
    """
    root = ET.fromstring(bind_feed_prefixes(xml))
    channel = root.find("channel")
    if channel is None:
        return []
    history = channel.find(f"{{{CMUX_NS}}}publicationHistory")
    embedded = []
    if history is not None and history.get("schemaVersion") == "1":
        embedded = [dict(entry.attrib) for entry in history.findall(f"{{{CMUX_NS}}}publication")]
    receipts = {entry.get("build"): entry for entry in reversed(embedded)}
    for item in channel.findall("item"):
        enclosure = item.find("enclosure")
        build = (item.findtext(f"{{{SPARKLE_NS}}}version") or "").strip()
        if not build.isdigit():
            continue
        if (item.findtext(f"{{{SPARKLE_NS}}}channel") not in (None, "cmux-next")
                and int(build) not in (promoted_builds or set())):
            continue
        receipts.setdefault(build, {
            "build": build,
            "sourceCommit": (item.findtext(f"{{{CMUX_NS}}}sourceCommit") or "").strip(),
            "pubDate": item.findtext("pubDate") or "",
            "enclosure": enclosure.get("url", "") if enclosure is not None else "",
        })
    result = []
    for build in sorted(receipts, key=lambda value: int(value) if value and value.isdigit() else 0, reverse=True):
        receipt = receipts[build]
        if not publication_receipt_valid(receipt):
            break
        result.append(receipt)
        if len(result) == KEEP_PUBLICATIONS:
            break
    return result


def add_publication_history(candidate: bytes, live: bytes | None, same_build: bool) -> bytes:
    """Write the bounded receipt window in the appcast's existing atomic CAS.

    Never trust candidate history/older items: a losing producer can carry
    unpublished builds. Every retry derives predecessors from its fresh live
    snapshot; only this write's newest item is a prospective publication.
    """
    nightly_builds = {build for item, build in item_builds(candidate) if nightly_item(item.group(0))}
    # A ring promotion joins the history using that build's actual live item,
    # not a revision's replacement source/date/URL. A Dev-only publication keeps
    # the proven Nightly window intact until its build is promoted.
    receipts = publication_receipts(live, promoted_builds=nightly_builds) if live is not None else []
    newest = newest_build(candidate)
    if not same_build and newest in nightly_builds:
        # Strip candidate history before reading the prospective item.
        clean = PUBLICATION_HISTORY.sub(b"", candidate)
        current = next((entry for entry in publication_receipts(clean)
                        if int(entry["build"]) == newest), None)
        receipts = ([current] + [entry for entry in receipts if entry["build"] != current["build"]]
                    if current is not None else [])
    clean = PUBLICATION_HISTORY.sub(b"", candidate)
    if not receipts:
        return clean
    history = ET.Element("cmux:publicationHistory", {"schemaVersion": "1"})
    for receipt in receipts[:KEEP_PUBLICATIONS]:
        ET.SubElement(history, "cmux:publication", receipt)
    return bind_feed_prefixes(clean.replace(b"</channel>", ET.tostring(history, encoding="utf-8") + b"</channel>", 1))


def previous_nightly_dmg(feed: Path, build: int, dmg_prefix: str) -> tuple[str, str] | None:
    """Read the predecessor from the appcast saved by the successful feed write."""
    try:
        root = ET.parse(feed).getroot()
    except (OSError, ET.ParseError):
        return None
    history = root.find(f"channel/{{{CMUX_NS}}}publicationHistory")
    if history is None or history.get("schemaVersion") != "1":
        return None
    entries = history.findall(f"{{{CMUX_NS}}}publication")
    if len(entries) < 2 or entries[0].get("build") != str(build):
        return None
    previous = entries[1].attrib
    if not publication_receipt_valid(previous) or int(previous["build"]) >= build:
        return None
    url = f'{public_base()}{dmg_prefix}-{previous["build"]}.dmg'
    if previous["enclosure"] != url:
        return None

    lengths = set()
    for item in root.findall("channel/item"):
        enclosure = item.find("enclosure")
        if (enclosure is None or enclosure.get("url") != url
                or item.findtext(f"{{{SPARKLE_NS}}}version", "").strip() != previous["build"]):
            continue
        length = enclosure.get("length", "")
        if re.fullmatch(r"[1-9][0-9]*", length):
            lengths.add(length)
    return url, next(iter(lengths)) if len(lengths) == 1 else ""


@functools.lru_cache(maxsize=1)
def _uploader_module():
    spec = importlib.util.spec_from_file_location("upload_r2_object", UPLOADER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read_live(key: str) -> bytes | None:
    """The feed object's bytes through the S3 API (not the cached public URL), None when absent."""
    module = _uploader_module()
    args = argparse.Namespace(endpoint_url=env("R2_ENDPOINT"), bucket=env("NIGHTLY_NEXT_R2_BUCKET"), key=key,
                              cache_control=FEED_CACHE, content_type="application/xml")
    amz_date = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    request = module._build_signed_request(args, b"", amz_date, method="GET")
    try:
        with module._open_signed_request(request, timeout=60) as response:
            return response.read()
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise


def write_feed(feed: Path, github_output: str | None, same_build: bool = False, attempts: int = 5,
               source_sha: str | None = None, expected_feed: Path | None = None,
               pack_pins: list[Path] | None = None) -> int:
    key = env("NIGHTLY_NEXT_R2_PREFIX") + feed.name
    guard_key(key)
    if pack_pins is not None and not same_build:
        # Before any read or write: the feed never names a build whose pinned packs are not public.
        require_published_packs(pack_pins)
    original = bind_feed_prefixes(feed.read_bytes())
    if source_sha:
        original = add_source(original, source_sha.lower())
    expected = expected_feed.read_bytes() if expected_feed is not None else None
    ours = newest_build(original)
    for _ in range(attempts):
        live = read_live(key)
        if live is None and same_build:
            print(f"{feed.name}: no live feed to revise; left as it is")
            return 0
        if live is not None:
            if expected_feed is not None and live != expected:
                # The prepared revision includes metadata, ring state and pruned
                # enclosures from a different read. Rebuild it from this one.
                expected_feed.write_bytes(live)
                return CONFLICT
            theirs = newest_build(live)
            if not same_build and theirs == ours and source_sha:
                live_source = item_source(live, theirs) or signed_notes_source(theirs) or compiled_artifact_source(theirs)
                if live_source == source_sha.lower():
                    # The CAS may have succeeded before a later handoff failed.
                    # Retry metadata publication from the bytes already accepted.
                    feed.write_bytes(live)
                    if github_output:
                        with open(github_output, "a", encoding="utf-8") as out:
                            out.write("feed_written=false\nfeed_current=true\n")
                    print(f"{feed.name}: this exact build and source are already live; reusing the live feed")
                    return 0
            if (theirs != ours) if same_build else (theirs >= ours):
                print(f"{feed.name}: the live feed serves build {theirs}, this feed's newest is {ours}; "
                      "left as it is")
                if github_output:
                    with open(github_output, "a", encoding="utf-8") as out:
                        out.write(refusal_lines(None if same_build else item_source(live, theirs)))
                return 0
            if source_sha and not same_build:
                live_source = item_source(live, theirs)
                if live_source is None:
                    live_source = signed_notes_source(theirs) or compiled_artifact_source(theirs)
                if live_source is None:
                    raise RuntimeError(
                        f"{feed.name}: live build {theirs} has no source metadata and no verified signed "
                        "notes head or compiled-source receipt; refusing an unsafe overwrite"
                    )
                if not source_order(live_source, source_sha.lower()):
                    print(f"{feed.name}: live source {live_source} does not precede candidate source {source_sha}; "
                          "left it as is")
                    if github_output:
                        with open(github_output, "a", encoding="utf-8") as out:
                            out.write(refusal_lines(live_source))
                    return 0
            mode = ["--replace-sha256", hashlib.sha256(live).hexdigest(), "--conflict-exit-code", str(CONFLICT)]
            merged = keep_earlier_builds(original, live)
            # Delta artifacts predate the source marker added by the initial CAS.
            # Keep the live item's provenance when revising that exact build.
            if same_build:
                live_source = item_source(live, ours) or item_source(merged, ours)
                if live_source:
                    merged = add_source(merged, live_source)
            merged = bind_feed_prefixes(merged)
            if merged != original:
                kept = sorted({b for _, b in item_builds(merged)} - {b for _, b in item_builds(original)}, reverse=True)
                print(f"{feed.name}: keeps the live feed's build {', '.join(map(str, kept))} beside {ours}, "
                      "for a rollback to serve")
            feed.write_bytes(merged)
        else:
            feed.write_bytes(original)
            mode = ["--write-once", "--conflict-exit-code", str(CONFLICT)]
        try:  # never publish a feed an XML reader refuses
            ET.fromstring(feed.read_bytes())
            feed.write_bytes(add_publication_history(feed.read_bytes(), live, same_build))
        except ET.ParseError as error:
            raise RuntimeError(f"{feed.name}: refusing to publish a feed that does not parse: {error}") from error
        if source_sha or same_build:  # the two paths the CLI allows
            require_newest_source(feed.read_bytes(), feed.name)
        result = subprocess.run(uploader_args(feed, key, FEED_CACHE, "application/xml") + mode)
        if result.returncode == 0:
            print(f"{feed.name}: build {ours} is live at {public_base()}{feed.name}")
            if github_output:
                with open(github_output, "a", encoding="utf-8") as out:
                    out.write("feed_written=true\nfeed_current=true\n")
            return 0
        if result.returncode != CONFLICT:
            return result.returncode
        print(f"{feed.name}: another run wrote the feed meanwhile; reading it again", flush=True)
    print(f"{feed.name}: the feed kept changing under {attempts} attempts", file=sys.stderr)
    return 1


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    up = sub.add_parser("upload")
    up.add_argument("--file", action="append", type=Path, required=True)
    batch = sub.add_parser("download-batch")
    batch.add_argument("--dmg", type=Path, required=True)
    batch.add_argument("--signature", type=Path, required=True)
    batch.add_argument("--delta", action="append", type=Path, default=[])
    batch.add_argument("--feed", action="append", type=Path, required=True)
    sg = sub.add_parser("signature")
    sg.add_argument("--feed", action="append", type=Path, required=True)
    sg.add_argument("--name", required=True)
    sg.add_argument("--out", type=Path, required=True)
    sg.add_argument("--archive", type=Path, help="local DMG path to hash (sha256 + signedAt + optional ML-DSA-87)")
    sg.add_argument("--pq-key-pem", help="ML-DSA-87 private key PEM path (or inline PEM); defaults to CMUX_SPARKLE_PQ_SIGNING_KEY_PEM")
    sg.add_argument("--pq-key-id", help="ML-DSA-87 key ID; defaults to CMUX_SPARKLE_PQ_KEY_ID")
    sg.add_argument("--signed-at", type=int, help="UTC Unix epoch seconds for signedAt (default: now)")
    sg.add_argument("--openssl-bin", help="explicit openssl binary path for ML-DSA-87 signing")
    rw = sub.add_parser("rewrite")
    rw.add_argument("--feed", type=Path, required=True)
    rw.add_argument("--name", action="append", default=[])
    rw.add_argument("--if-public", action="store_true")
    wf = sub.add_parser("write-feed")
    wf.add_argument("--feed", type=Path, required=True)
    wf.add_argument("--github-output")
    wf.add_argument("--same-build", action="store_true")
    wf.add_argument("--expected-feed", type=Path, help="snapshot used to prepare a same-build revision")
    wf.add_argument("--source-sha", help="full source commit for this feed's newest item")
    wf.add_argument("--pack-pins", action="append", type=Path, default=[],
                    help="the build's language-packs.json or tool-packs.json; every pack must be public first")
    wf.add_argument("--no-pack-pins", action="store_true", help="this build's app pins no downloadable pack")
    previous = sub.add_parser("previous-nightly-dmg")
    previous.add_argument("--feed", type=Path, required=True)
    previous.add_argument("--build", type=int, required=True)
    previous.add_argument("--dmg-prefix", required=True)
    ss = sub.add_parser("superseded", help="exit 0 when every live source is the candidate or a descendant of it")
    ss.add_argument("--live", action="append", required=True)
    ss.add_argument("--source-sha", required=True)
    args = parser.parse_args(argv)
    if args.command == "previous-nightly-dmg":
        baseline = previous_nightly_dmg(args.feed, args.build, args.dmg_prefix)
        if baseline is not None:
            print(*baseline)
        return 0
    if args.command == "superseded":
        stale = all(superseded(live, args.source_sha) for live in args.live)
        print("every refusal is this source or a newer one already live: nothing to publish" if stale
              else "a refusal is not a newer live source: the refusal stands")
        return 0 if stale else 1
    if args.command == "upload":
        return upload(args.file)
    if args.command == "download-batch":
        return upload_download_batch(args.dmg, args.signature, args.delta, args.feed)
    if args.command == "signature":
        return signature(
            args.feed,
            args.name,
            args.out,
            archive=args.archive,
            pq_key_pem=args.pq_key_pem,
            pq_key_id=args.pq_key_id,
            signed_at=args.signed_at,
            openssl_bin=args.openssl_bin,
        )
    if args.command == "rewrite":
        if not args.name and not args.if_public:
            parser.error("rewrite needs --name or --if-public")
        return rewrite(args.feed, set(args.name), args.if_public)
    if not args.source_sha and not args.same_build:
        parser.error("write-feed needs --source-sha (a new build) or --same-build (a revision that keeps the live "
                     "item's source); a feed item without cmux:sourceCommit strands every commit reader")
    if args.expected_feed is not None and not args.same_build:
        parser.error("--expected-feed requires --same-build")
    if args.pack_pins and args.no_pack_pins:
        parser.error("--pack-pins and --no-pack-pins contradict each other")
    if not args.same_build and not args.pack_pins and not args.no_pack_pins:
        parser.error("write-feed for a new build needs --pack-pins FILE (language-packs.json, tools/tool-packs.json: "
                     "each pinned pack must answer on the public base before the feed names the build) or "
                     "--no-pack-pins (the app pins none)")
    try:
        return write_feed(args.feed, args.github_output, args.same_build, source_sha=args.source_sha,
                          expected_feed=args.expected_feed,
                          pack_pins=None if args.same_build else list(args.pack_pins))
    except PackPinsError as error:
        print(f"::error title=nightly-next feed::{error}".replace("\n", "%0A"), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
