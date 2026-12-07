#!/usr/bin/env python3
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Fill a CARGO_HOME-shaped source cache for one or more Cargo.lock files,
without cargo (Python 3.11.4+ standard library and git).

  fetch_crates.py --lock A/Cargo.lock [--lock B/Cargo.lock ...] --cache DIR

crates.io packages: DIR/registry/src/index.crates.io-notices/<name>-<version>,
extracted from https://static.crates.io/crates/<name>/<name>-<version>.crate
after its SHA-256 equals the lock checksum. Git packages:
DIR/git/checkouts/<repo>-<url digest>/<rev[:7]>, a checkout of the exact
revision. Directories that already exist are kept. Run rust_notices.py with
CARGO_HOME=DIR so that it reads these sources and nothing else.

Where a crates.io crate comes from, in order: (1) the cache directory, counted
as local_verified only when the .crate kept beside it still hashes to the lock
checksum (a directory with no such file is not trusted: it is read again);
(2) the optional source cache, CMUX_SOURCE_CACHE_URL/sha256/<lock checksum>
(the checksum is the content address; the bytes are checked before use), counted
as cas_read; (3) static.crates.io, counted as crates_io and logged per crate.
The run ends with one line, `crate sources: cas_read=N local_verified=N
crates_io=N`.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.client
import io
import os
import shutil
import threading
from pathlib import Path
import subprocess
import sys
import tarfile
import time
import python_floor  # noqa: F401  first: one clear line under a python3 older than 3.11.4
import tomllib
import urllib.error
import urllib.parse
import urllib.request

CRATES_IO = "registry+https://github.com/rust-lang/crates.io-index"
REGISTRY_DIR = "index.crates.io-notices"
USER_AGENT = "cmux-fetch-crates/1"
SOURCES: dict[str, int] = {"cas_read": 0, "local_verified": 0, "local_unverified": 0, "crates_io": 0}
SOURCES_LOCK = threading.Lock()
ATTEMPTS = 4  # one network hiccup must not fail a nightly; waits 2, 4, 8 s
# A source cache read waits about 260 ms for its first byte (static.crates.io: about 45 ms), so the
# reads are latency-bound: 8 workers took 68.7 s for 951 crates against 29.3 s from crates.io.
WORKERS = 32
CONNECTIONS = threading.local()  # one kept-alive connection to the source cache per worker


def transient(error: BaseException) -> bool:
    if isinstance(error, urllib.error.HTTPError):
        return error.code == 429 or error.code >= 500
    if isinstance(error, subprocess.CalledProcessError):
        return True  # git fetch prints its own error to stderr
    # URLError, TimeoutError, ConnectionError and ssl errors are all OSError; IncompleteRead is an HTTPException.
    return isinstance(error, (OSError, http.client.HTTPException))


def retry(what: str, call):
    for attempt in range(1, ATTEMPTS + 1):
        try:
            return call()
        except Exception as error:
            if attempt == ATTEMPTS or not transient(error):
                raise
            print(f"fetch_crates: {what}: {error}; attempt {attempt + 1}/{ATTEMPTS} in {2 ** attempt} s", file=sys.stderr)
            time.sleep(2 ** attempt)  # bounded network backoff, not synchronization


def crate_dir(cache: Path, package: dict) -> Path:
    return cache / "registry" / "src" / REGISTRY_DIR / f"{package['name']}-{package['version']}"


def git_dir(cache: Path, source: str) -> tuple[Path, str, str]:
    url, _, rev = source[4:].partition("#")
    url = url.split("?")[0]
    repo = url.rstrip("/").removesuffix(".git").rsplit("/", 1)[-1]
    digest = hashlib.sha256(url.encode()).hexdigest()[:16]
    return cache / "git" / "checkouts" / f"{repo}-{digest}" / rev[:7], url, rev


def count(source: str) -> None:
    with SOURCES_LOCK:
        SOURCES[source] += 1


def kept_crate(cache: Path, package: dict) -> Path:
    return cache / "registry" / "cache" / REGISTRY_DIR / f"{package['name']}-{package['version']}.crate"


def source_cache_get(base: str, checksum: str) -> bytes | None:
    """GET base/sha256/<checksum> on this worker's kept-alive connection; None on a miss."""
    url = urllib.parse.urlsplit(f"{base}/sha256/{checksum}")
    key = (url.scheme, url.netloc)
    for attempt in (1, 2):  # a kept-alive connection the server closed fails once; the second try opens a new one
        connection = getattr(CONNECTIONS, "connection", None)
        if connection is None or getattr(CONNECTIONS, "key", None) != key:
            kind = http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection
            connection = kind(url.netloc, timeout=60)
            CONNECTIONS.connection, CONNECTIONS.key = connection, key
        try:
            # The cache's edge answers 403 to Python's default User-Agent (Python-urllib/3.x), so every read missed.
            connection.request("GET", url.path, headers={"User-Agent": USER_AGENT})
            response = connection.getresponse()
            data = response.read()
        except (OSError, http.client.HTTPException):
            connection.close()
            CONNECTIONS.connection = None
            if attempt == 2:
                return None
            continue
        if response.will_close:
            connection.close()
            CONNECTIONS.connection = None
        return data if response.status == 200 else None
    return None


def read_source_cache(package: dict) -> bytes | None:
    """The crate's bytes from the source cache, or None on a miss, an error or bytes that do not hash to the checksum."""
    base = os.environ.get("CMUX_SOURCE_CACHE_URL", "").rstrip("/")
    checksum = package.get("checksum") or ""
    if not base or len(checksum) != 64 or any(c not in "0123456789abcdef" for c in checksum):
        return None
    data = source_cache_get(base, checksum)
    if data is None:
        return None
    if hashlib.sha256(data).hexdigest() != checksum:
        print(f"fetch_crates: {package['name']} {package['version']}: the source cache's bytes do not hash to {checksum}; ignored", file=sys.stderr)
        return None
    return data


def extract_crate(cache: Path, package: dict, data: bytes) -> None:
    name, version = package["name"], package["version"]
    dest = crate_dir(cache, package)
    dest.parent.mkdir(parents=True, exist_ok=True)
    partial = dest.with_name(dest.name + ".partial")
    # A cache kept between runs (nightly-next's trusted worker) can hold the
    # leftover of an interrupted extract; start it over.
    shutil.rmtree(partial, ignore_errors=True)
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        archive.extractall(partial, filter="data")
    shutil.rmtree(dest, ignore_errors=True)
    (partial / f"{name}-{version}").rename(dest)
    partial.rmdir()
    kept = kept_crate(cache, package)
    kept.parent.mkdir(parents=True, exist_ok=True)
    tmp = kept.with_name(kept.name + f".{os.getpid()}.{threading.get_ident()}.tmp")
    tmp.write_bytes(data)
    tmp.replace(kept)  # the verified bytes stay, so the next run can check this directory against the checksum


def fetch_crate(cache: Path, package: dict) -> None:
    dest = crate_dir(cache, package)
    name, version = package["name"], package["version"]
    checksum = package.get("checksum")
    if dest.is_dir():
        kept = kept_crate(cache, package)
        if kept.is_file() and hashlib.sha256(kept.read_bytes()).hexdigest() == checksum:
            count("local_verified")
            return
        data = read_source_cache(package)
        if data is None:
            count("local_unverified")  # a directory made before the .crate was kept, no source cache to check it against
            return
        extract_crate(cache, package, data)
        count("cas_read")
        return
    data = read_source_cache(package)
    if data is not None:
        extract_crate(cache, package, data)
        count("cas_read")
        return
    url = f"https://static.crates.io/crates/{name}/{name}-{version}.crate"

    def download() -> bytes:
        with urllib.request.urlopen(url, timeout=120) as response:
            return response.read()

    print(f"fetch_crates: {name} {version}: not in the source cache; fetching from crates.io", flush=True)
    data = retry(f"{name} {version}", download)
    digest = hashlib.sha256(data).hexdigest()
    if digest != checksum:
        raise SystemExit(f"fetch_crates: {name} {version}: downloaded sha256 {digest} differs from Cargo.lock {checksum}")
    extract_crate(cache, package, data)
    count("crates_io")


def fetch_git(cache: Path, source: str) -> None:
    dest, url, rev = git_dir(cache, source)
    if dest.is_dir():
        # The directory is named by rev[:7]; a kept cache may hold another
        # revision with that prefix. Use it only when it is this one.
        kept = subprocess.run(["git", "-C", str(dest), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        if kept == rev:
            return
        shutil.rmtree(dest)
    partial = dest.with_name(dest.name + ".partial")
    # An interrupted fetch or checkout (a stale index.lock) must not fail every later run.
    shutil.rmtree(partial, ignore_errors=True)
    partial.mkdir(parents=True)
    git = ["git", "-C", str(partial)]
    subprocess.run([*git, "init", "-q"], check=True)
    retry(f"git fetch {url} {rev}", lambda: subprocess.run([*git, "fetch", "-q", "--depth", "1", url, rev], check=True))
    subprocess.run([*git, "checkout", "-q", "FETCH_HEAD"], check=True)
    head = subprocess.run(["git", "-C", str(partial), "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()
    if head != rev:
        raise SystemExit(f"fetch_crates: {url}: checked out {head}, Cargo.lock wants {rev}")
    partial.rename(dest)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--lock", type=Path, action="append", required=True)
    parser.add_argument("--cache", type=Path, required=True)
    args = parser.parse_args(argv)
    git_sources: set[str] = set()
    crates: dict[tuple[str, str], dict] = {}
    for lock in args.lock:
        for package in tomllib.loads(lock.read_text(encoding="utf-8")).get("package", []):
            source = package.get("source")
            if source == CRATES_IO:
                crates[(package["name"], package["version"])] = package
            elif source and source.startswith("git+"):
                git_sources.add(source)
    total = len(crates)
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        for future in [pool.submit(fetch_crate, args.cache, crates[key]) for key in sorted(crates)]:
            future.result()
    for source in sorted(git_sources):
        fetch_git(args.cache, source)
    print("crate sources: " + " ".join(f"{k}={v}" for k, v in SOURCES.items()))
    print(f"fetch_crates: {total} crates.io packages and {len(git_sources)} git revisions in {args.cache}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
