#!/usr/bin/env python3
"""Copy every pinned file in images/cmux-vm/inputs.lock.json to the edge bucket by sha256.

RFD 0056 part 3: a VM image bake fetches each pinned release file from
https://ci-cache-next.cmux.com/v1/any/pinned/<sha256> first and its origin URL after
(web/scripts/cmux-vm-image/lock.ts pinnedFetchCommand). GitHub release downloads ran at
about 100 KB/s into the builder on 2026-11-23 and hit the guest's 5-minute exec cap
(rolls 45109809346, 45113664312, 45126299464).

A pinned file is any JSON object in the lock with a `url` and a 64-hex `sha256`, and
every locked Ubuntu .deb in apt.ubuntu.debs (its `path` on the dated snapshot `apt.ubuntu.uri`):
the bake asks the edge for each .deb by sha256 before Ubuntu's mirrors (lock.ts
aptDebFetchCommand), since archive.ubuntu.com stopped answering the builder on 2026-11-29
(rolls 46240902473, 46242423982). For
each one the edge lacks, this downloads the origin, checks size and sha256, and uploads
it with curl's SigV4 (the same writer git-mirror-bundle.yml uses). The key is the
content hash, so a copy never changes, and r2_cache_prune.py prunes only
v1/*/objects/, so nothing removes it. Prints one JSON summary line.

  pinned_files_mirror.py [--lock PATH] [--dry-run]

Upload needs AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, CI_CACHE_R2_ENDPOINT,
CI_CACHE_R2_BUCKET; CI_CACHE_R2_PUBLIC_URL and CI_CACHE_R2_NAMESPACE default to the
NEXT bucket's.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LOCK = ROOT / "images" / "cmux-vm" / "inputs.lock.json"
SHA256 = re.compile(r"^[0-9a-f]{64}$")
PUBLIC_URL = "https://ci-cache-next.cmux.com"
NAMESPACE = "any"
USER_AGENT = "cmux-pinned-files-mirror"


def pinned_files(node: object) -> list[dict]:
    """Every {url, sha256[, size]} in the lock, once per sha256, in lock order."""
    found: dict[str, dict] = {}

    def walk(value: object) -> None:
        if isinstance(value, dict):
            url, sha = value.get("url"), value.get("sha256")
            if isinstance(url, str) and url.startswith("https://") and isinstance(sha, str) and SHA256.match(sha):
                size = value.get("size")
                found.setdefault(sha, {"sha256": sha, "url": url, "size": size if isinstance(size, int) else None})
            for child in value.values():
                walk(child)
        elif isinstance(value, list):
            for child in value:
                walk(child)

    walk(node)
    ubuntu = node.get("apt", {}).get("ubuntu", {}) if isinstance(node, dict) else {}
    uri, debs = ubuntu.get("uri"), ubuntu.get("debs")
    if isinstance(uri, str) and uri.startswith("https://") and isinstance(debs, dict):
        base = uri if uri.endswith("/") else uri + "/"
        for deb in debs.values():
            if isinstance(deb, dict) and isinstance(deb.get("path"), str) and isinstance(deb.get("sha256"), str) and SHA256.match(deb["sha256"]):
                size = deb.get("size")
                found.setdefault(deb["sha256"], {"sha256": deb["sha256"], "url": base + deb["path"], "size": size if isinstance(size, int) else None})
    return list(found.values())


def edge_url(public_url: str, namespace: str, sha: str) -> str:
    return f"{public_url.rstrip('/')}/v1/{namespace}/pinned/{sha}"


def object_path(bucket: str, namespace: str, sha: str) -> str:
    return f"{bucket}/v1/{namespace}/pinned/{sha}"


EDGE_TRIES = 4
_STDLIB_URLOPEN = urllib.request.urlopen
_HTTP_POOL = None


def _http_pool():
    global _HTTP_POOL
    if _HTTP_POOL is None:
        here = os.path.dirname(os.path.abspath(__file__))
        if here not in sys.path:
            sys.path.insert(0, here)
        import deadline_http  # noqa: PLC0415
        _HTTP_POOL = deadline_http.ConnectionPool(max_per_host=12)
    return _HTTP_POOL


def edge_has(url: str, size: int | None, *, tries: int = EDGE_TRIES, sleep=time.sleep) -> bool:
    """One dropped connect is not a missing file: run 49210463586 (owned runner, 2026-12-14 04:16Z) died on a single
    `[Errno 101] Network is unreachable` after five minutes of good HEADs, and the rerun passed. A connection error is
    retried with backoff; an HTTP answer (404 or another status) is final."""
    request = urllib.request.Request(url, method="HEAD", headers={"User-Agent": USER_AGENT})
    for attempt in range(tries):
        try:
            opener = urllib.request.urlopen
            if opener is not _STDLIB_URLOPEN:
                with opener(request, timeout=30) as response:
                    status = response.status
                    length = response.headers.get("content-length")
            else:
                try:
                    pool = _http_pool()
                except ImportError:
                    with opener(request, timeout=30) as response:
                        status = response.status
                        length = response.headers.get("content-length")
                else:
                    status, _, headers = pool.request(request, 30, raise_errors=True)
                    length = headers.get("content-length") or headers.get("Content-Length")
            return status == 200 and (size is None or length is None or int(length) == size)
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return False
            raise
        except (urllib.error.URLError, OSError):
            if attempt + 1 >= tries:
                raise
            sleep(2 ** attempt)
    raise AssertionError("unreachable")


def download(entry: dict, dest: Path) -> None:
    subprocess.run(
        ["curl", "-fsSL", "--retry", "3", "--connect-timeout", "15", "--max-time", "1800",
         "-A", USER_AGENT, "-o", str(dest), entry["url"]],
        check=True,
    )
    if entry["size"] is not None and dest.stat().st_size != entry["size"]:
        raise ValueError(f"{entry['url']}: size {dest.stat().st_size}, lock says {entry['size']}")
    with dest.open("rb") as handle:
        if hasattr(hashlib, "file_digest"):
            actual = hashlib.file_digest(handle, "sha256").hexdigest()
        else:
            digest = hashlib.sha256()
            buf = bytearray(262144)
            view = memoryview(buf)
            while True:
                n = handle.readinto(buf)
                if not n:
                    break
                digest.update(view[:n])
            actual = digest.hexdigest()
    if actual != entry["sha256"]:
        raise ValueError(f"{entry['url']}: sha256 {actual}, lock says {entry['sha256']}")


def upload(path: Path, sha: str) -> None:
    endpoint = os.environ["CI_CACHE_R2_ENDPOINT"].rstrip("/")
    bucket = os.environ["CI_CACHE_R2_BUCKET"]
    namespace = os.environ.get("CI_CACHE_R2_NAMESPACE", NAMESPACE)
    # The key pair goes to curl on stdin, never on its command line.
    config = 'user = "{}:{}"\n'.format(os.environ["AWS_ACCESS_KEY_ID"], os.environ["AWS_SECRET_ACCESS_KEY"])
    result = subprocess.run(
        ["curl", "--config", "-", "--silent", "--show-error", "--retry", "3", "--retry-delay", "2",
         "--connect-timeout", "15", "--max-time", "1800", "--aws-sigv4", "aws:amz:auto:s3",
         "-H", "x-amz-content-sha256: UNSIGNED-PAYLOAD",
         "-H", "content-type: application/octet-stream",
         "-H", "cache-control: public, max-age=31536000, immutable",
         "-o", "/dev/null", "-w", "%{http_code}", "-T", str(path),
         f"{endpoint}/{object_path(bucket, namespace, sha)}"],
        input=config, capture_output=True, text=True, check=False,
    )
    if result.returncode != 0 or result.stdout.strip() != "200":
        raise RuntimeError(f"upload {sha}: curl {result.returncode} http {result.stdout.strip()} {result.stderr.strip()}")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--lock", type=Path, default=LOCK)
    parser.add_argument("--dry-run", action="store_true", help="report what is missing, upload nothing")
    args = parser.parse_args(argv)
    public_url = os.environ.get("CI_CACHE_R2_PUBLIC_URL", PUBLIC_URL)
    namespace = os.environ.get("CI_CACHE_R2_NAMESPACE", NAMESPACE)
    entries = pinned_files(json.loads(args.lock.read_text()))

    def _check_one(entry: dict) -> bool:
        return edge_has(edge_url(public_url, namespace, entry["sha256"]), entry["size"])

    if len(entries) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(12, len(entries))) as pool:
            has_flags = list(pool.map(_check_one, entries))
    else:
        has_flags = [_check_one(entry) for entry in entries]

    present, to_mirror = [], []
    for entry, is_present in zip(entries, has_flags):
        if is_present:
            present.append(entry["sha256"])
        else:
            to_mirror.append(entry)

    uploaded, missing, failed = [], [], []
    if args.dry_run:
        missing = [entry["sha256"] for entry in to_mirror]
    elif to_mirror:
        def _mirror_one(entry: dict) -> tuple[str, str | None]:
            sha = entry["sha256"]
            with tempfile.TemporaryDirectory(prefix="pinned-") as tmp:
                path = Path(tmp) / sha
                try:
                    download(entry, path)
                    upload(path, sha)
                    return sha, None
                except (subprocess.CalledProcessError, ValueError, RuntimeError) as error:
                    return sha, f"pinned-files-mirror: {entry['url']}: {error}"

        if len(to_mirror) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(to_mirror))) as pool:
                results = list(pool.map(_mirror_one, to_mirror))
        else:
            results = [_mirror_one(to_mirror[0])]

        for sha, err in results:
            if err is None:
                uploaded.append(sha)
            else:
                print(err, file=sys.stderr)
                failed.append(sha)
    print(json.dumps({"files": len(entries), "present": len(present), "uploaded": len(uploaded),
                      "missing": len(missing), "failed": failed}))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
