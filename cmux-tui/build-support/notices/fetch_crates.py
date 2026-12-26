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

Where a crates.io crate comes from, in order: (1) a local .crate whose bytes
hash to the lock checksum, counted as local_verified, extracting locally if
the source directory was pruned (a directory without verified archive bytes
is checked against the source cache again);
(2) the optional source cache, CMUX_SOURCE_CACHE_URL/sha256/<lock checksum>
(the checksum is the content address; the bytes are checked before use), counted
as cas_read; (3) static.crates.io, counted as crates_io and logged per crate.
A git package comes from, in order: (1) the cache directory, counted as
local_verified only when its HEAD is the lock's revision and every file
re-hashes to that commit's tree (git status after a fresh read-tree), or a fresh
verified checkout can be recovered from retained local Git objects; (2) the
source cache, CMUX_SOURCE_CACHE_URL/git/<rev>/<WHOLE_TREE_DIGEST>.pack, a pack
of the commit and its whole tree (git index-pack checks every object, the
checkout must reach the revision), counted as cas_read; (3) a --depth 1 fetch of
the repository, counted as git_fetch. The run ends with one line,
`crate sources: cas_read=N local_verified=N local_unverified=N crates_io=N
git_fetch=N`.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.client
import io
import os
import re
import shutil
import socket
import threading
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import time
import python_floor  # noqa: F401  first: one clear line under a python3 older than 3.11.4
import tomllib
import urllib.error
import urllib.parse
import urllib.request

CRATES_IO = "registry+https://github.com/rust-lang/crates.io-index"
REGISTRY_DIR = "index.crates.io-notices"
USER_AGENT = "cmux-fetch-crates/1"
SOURCES: dict[str, int] = {"cas_read": 0, "local_verified": 0, "local_unverified": 0, "crates_io": 0, "git_fetch": 0}
SOURCES_LOCK = threading.Lock()
# The source cache's name for a pack of a commit's whole tree: the first 16 hex of the sha256 of ".\n", the path
# list "." (git:<rev>:<16 hex of the sorted, newline-joined paths>, the same naming as every other git object there).
WHOLE_TREE_DIGEST = hashlib.sha256(b".\n").hexdigest()[:16]
ATTEMPTS = 4  # one network hiccup must not fail a nightly; waits 2, 4, 8 s
# A source cache read waits about 260 ms for its first byte (static.crates.io: about 45 ms), so the
# reads are latency-bound: 8 workers took 68.7 s for 951 crates against 29.3 s from crates.io.
WORKERS = 32
CONNECTIONS = threading.local()  # one kept-alive connection to the source cache per worker


def registry_dir() -> str:
    """The registry source directory, overridable for Cargo's own CARGO_HOME layout."""
    return os.environ.get("CMUX_CARGO_REGISTRY_DIR", REGISTRY_DIR)


def source_cache_read_log(key: str, hit: bool, detail: str = "") -> None:
    """Emit one stable, countable line for each source-cache read attempt."""
    suffix = f" detail={detail}" if detail else ""
    print(f"source cache read: key={key} hit={'true' if hit else 'false'}{suffix}", flush=True)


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
    return cache / "registry" / "src" / registry_dir() / f"{package['name']}-{package['version']}"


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
    return cache / "registry" / "cache" / registry_dir() / f"{package['name']}-{package['version']}.crate"


_TCP_QUICKACK = getattr(socket, "TCP_QUICKACK", None)


def _rearm_quickack(sock: socket.socket | None) -> None:
    if sock is not None and _TCP_QUICKACK is not None:
        try:
            sock.setsockopt(socket.IPPROTO_TCP, _TCP_QUICKACK, 1)
        except OSError:
            pass


def _tune_socket(sock: socket.socket | None) -> None:
    if sock is None:
        return
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass
    _rearm_quickack(sock)


def _file_sha256(path: Path) -> str | None:
    try:
        with path.open("rb") as handle:
            if hasattr(hashlib, "file_digest"):
                return hashlib.file_digest(handle, "sha256").hexdigest()
            return hashlib.sha256(handle.read()).hexdigest()
    except OSError:
        return None


def source_cache_get(base: str, path: str) -> bytes | None:
    """GET base/<path> (sha256/<checksum>, git/<rev>/<digest>.pack) on this thread's kept-alive connection; None on
    a miss."""
    url = urllib.parse.urlsplit(f"{base}/{path}")
    if url.scheme not in ("http", "https"):  # a file:// store (the tests, a local mirror) has no connection to keep
        try:
            with urllib.request.urlopen(f"{base}/{path}", timeout=120) as response:
                return response.read()
        except (OSError, http.client.HTTPException):
            return None
    key = (url.scheme, url.netloc)
    for attempt in (1, 2):  # a kept-alive connection the server closed fails once; the second try opens a new one
        connection = getattr(CONNECTIONS, "connection", None)
        if connection is None or getattr(CONNECTIONS, "key", None) != key:
            kind = http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection
            connection = kind(url.netloc, timeout=120)
            CONNECTIONS.connection, CONNECTIONS.key = connection, key
        try:
            if connection.sock is None:
                connection.connect()
            _tune_socket(connection.sock)
            # The cache's edge answers 403 to Python's default User-Agent (Python-urllib/3.x), so every read missed.
            connection.request("GET", url.path, headers={"User-Agent": USER_AGENT})
            _rearm_quickack(connection.sock)
            response = connection.getresponse()
            _rearm_quickack(connection.sock)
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
    key = f"sha256:{checksum}"
    data = source_cache_get(base, f"sha256/{checksum}")
    if data is None:
        source_cache_read_log(key, False)
        return None
    if hashlib.sha256(data).hexdigest() != checksum:
        source_cache_read_log(key, False, "digest-mismatch")
        print(f"fetch_crates: {package['name']} {package['version']}: the source cache's bytes do not hash to {checksum}; ignored", file=sys.stderr)
        return None
    source_cache_read_log(key, True)
    return data


def extract_crate(cache: Path, package: dict, data: bytes, *, persist_archive: bool = True) -> None:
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
    if not persist_archive:
        return  # the verified local archive already exists; keep its inode and mtime
    kept = kept_crate(cache, package)
    kept.parent.mkdir(parents=True, exist_ok=True)
    tmp = kept.with_name(kept.name + f".{os.getpid()}.{threading.get_ident()}.tmp")
    tmp.write_bytes(data)
    tmp.replace(kept)  # the verified bytes stay, so the next run can check this directory against the checksum


def fetch_crate(cache: Path, package: dict) -> None:
    dest = crate_dir(cache, package)
    name, version = package["name"], package["version"]
    checksum = package.get("checksum")
    kept = kept_crate(cache, package)
    if kept.is_file():
        if dest.is_dir():
            if _file_sha256(kept) == checksum:
                count("local_verified")
                return
        else:
            try:
                local_data = kept.read_bytes()
            except OSError:
                local_data = None
            if local_data is not None and hashlib.sha256(local_data).hexdigest() == checksum:
                # Cargo can prune extracted sources without deleting its .crate
                # archives. Recover the verified bytes without a CAS/registry GET.
                extract_crate(cache, package, local_data, persist_archive=False)
                count("local_verified")
                return
    if dest.is_dir():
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


def kept_checkout_verified(dest: Path, rev: str, *, env: dict[str, str] | None = None) -> bool:
    """Whether a kept checkout is REV with every file as REV has it. read-tree drops the index's stat data, so status
    re-hashes each file against the commit's tree instead of trusting timestamps."""
    git = ["git", "-C", str(dest)]
    head = subprocess.run([*git, "rev-parse", "HEAD"], env=env, capture_output=True, text=True).stdout.strip()
    if head != rev or subprocess.run([*git, "read-tree", "HEAD"], env=env, capture_output=True).returncode != 0:
        return False
    status = subprocess.run([*git, "status", "--porcelain", "--untracked-files=all"], env=env, capture_output=True, text=True)
    return status.returncode == 0 and status.stdout == ""


def read_git_source_cache(partial: Path, url: str, rev: str) -> bool:
    """Check REV out into the empty repository PARTIAL from the source cache's whole-tree pack. False on a miss, an
    error or a pack that does not hold the commit and every object of its tree (nothing is fetched then)."""
    base = os.environ.get("CMUX_SOURCE_CACHE_URL", "").rstrip("/")
    if not base or not re.fullmatch(r"[0-9a-f]{40}", rev):
        return False
    key = f"git:{rev}:{WHOLE_TREE_DIGEST}"
    data = source_cache_get(base, f"git/{rev}/{WHOLE_TREE_DIGEST}.pack")
    if data is None:
        source_cache_read_log(key, False)
        return False
    git = ["git", "-C", str(partial)]
    if subprocess.run([*git, "index-pack", "--stdin"], input=data, capture_output=True).returncode != 0:
        source_cache_read_log(key, False, "invalid-pack")
        print(f"fetch_crates: {url} {rev}: the source cache's pack does not read as git objects; ignored", file=sys.stderr)
        return False
    # The pack holds this commit and not its parents, as a --depth 1 fetch does.
    (partial / ".git" / "shallow").write_text(rev + "\n")
    # git 2.56 exits 0 from a checkout that could not read a blob (it prints an error and leaves the file out), so
    # the checkout counts only when every file re-hashes to the revision's tree.
    if subprocess.run([*git, "checkout", "-q", rev], capture_output=True).returncode != 0 or not kept_checkout_verified(partial, rev):
        source_cache_read_log(key, False, "missing-revision-objects")
        print(f"fetch_crates: {url} {rev}: the source cache's pack lacks objects of the revision; ignored", file=sys.stderr)
        return False
    source_cache_read_log(key, True)
    return True


def recover_git_from_local(cache: Path, dest: Path, url: str, rev: str) -> bool:
    """Recover an exact checkout from retained local Git objects before any remote read."""
    if not re.fullmatch(r"[0-9a-f]{40}", rev):
        return False
    partial = dest.with_name(dest.name + ".partial")
    candidates = [dest, partial]
    repo = url.rstrip("/").removesuffix(".git").rsplit("/", 1)[-1]
    db = cache / "git" / "db"
    try:
        if db.is_dir():
            candidates.extend(p for p in sorted(db.iterdir()) if p.name.startswith(repo + "-"))
    except OSError:
        pass
    # Never let a partial-clone object's lazy fetch or URL rewrite turn local recovery into remote I/O.
    env = {**os.environ, "GIT_ALLOW_PROTOCOL": "file", "GIT_NO_LAZY_FETCH": "1", "GIT_NO_REPLACE_OBJECTS": "1"}
    for candidate in candidates:
        try:
            usable = candidate.is_dir() and ((candidate / ".git").exists() or (candidate / "HEAD").is_file())
        except OSError:
            continue
        if not usable:
            continue
        if subprocess.run(["git", "-C", str(candidate), "cat-file", "-e", rev + "^{commit}"],
                          env=env, capture_output=True).returncode != 0:
            continue
        dest.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".git-local-", dir=dest.parent) as directory:
            stage = Path(directory)
            git = ["git", "-C", str(stage)]
            if subprocess.run([*git, "init", "-q"], env=env, capture_output=True).returncode != 0:
                continue
            if subprocess.run([*git, "fetch", "-q", "--depth", "1", "--no-tags", "--no-recurse-submodules",
                               "--", str(candidate.resolve()), rev], env=env, capture_output=True).returncode != 0:
                continue
            if subprocess.run([*git, "checkout", "-q", "FETCH_HEAD"], env=env, capture_output=True).returncode != 0:
                continue
            if not kept_checkout_verified(stage, rev, env=env):
                continue
            # Replace the old checkout only after verifying the newly materialized tree.
            shutil.rmtree(dest, ignore_errors=True)
            stage.rename(dest)
            shutil.rmtree(partial, ignore_errors=True)
            return True
    return False


def fetch_git(cache: Path, source: str) -> None:
    dest, url, rev = git_dir(cache, source)
    if dest.is_dir():
        # The directory is named by rev[:7]; a kept cache may hold another
        # revision with that prefix, or files changed since. Use it only when it is this one, unchanged.
        if kept_checkout_verified(dest, rev):
            count("local_verified")
            return
    if recover_git_from_local(cache, dest, url, rev):
        count("local_verified")
        return
    if dest.is_dir():
        shutil.rmtree(dest)
    partial = dest.with_name(dest.name + ".partial")

    def start_over() -> list[str]:
        # An interrupted fetch or checkout (a stale index.lock) must not fail every later run.
        shutil.rmtree(partial, ignore_errors=True)
        partial.mkdir(parents=True)
        subprocess.run(["git", "-C", str(partial), "init", "-q"], check=True)
        return ["git", "-C", str(partial)]

    git = start_over()
    if read_git_source_cache(partial, url, rev):
        source_name = "cas_read"
    else:
        git = start_over()
        print(f"fetch_crates: {url} {rev}: not in the source cache; fetching the revision", flush=True)
        retry(f"git fetch {url} {rev}", lambda: subprocess.run([*git, "fetch", "-q", "--depth", "1", url, rev], check=True))
        subprocess.run([*git, "checkout", "-q", "FETCH_HEAD"], check=True)
        source_name = "git_fetch"
    head = subprocess.run([*git, "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()
    if head != rev:
        raise SystemExit(f"fetch_crates: {url}: checked out {head}, Cargo.lock wants {rev}")
    partial.rename(dest)
    count(source_name)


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
