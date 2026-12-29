#!/usr/bin/env python3
"""Upload content-addressed packs and verify the bytes on their public URLs."""

from __future__ import annotations

import argparse
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


WORKERS = 16
# A pack can read 404 for a while after its write-once upload succeeded: the edge keeps a 404 it served for the same
# URL earlier (nightly-next run 49234911759, 2026-12-14 08:17Z: tool-packs/.../cmux-cloud-v2-bridge.tar.zst read 404
# through curl's five 5-second retries, and the whole nightly failed to publish). Keep reading the public URL for
# READBACK_SECONDS before calling it missing (240 s across the public readback phase); wrong bytes fail on the
# first read.
READBACK_SECONDS = float(os.environ.get("CMUX_PACK_READBACK_SECONDS", "240"))
if not 0 < READBACK_SECONDS < float("inf"):
    raise ValueError("CMUX_PACK_READBACK_SECONDS must be positive and finite")
READBACK_PAUSE_SECONDS = 15.0
READBACK_CONNECT_SECONDS = 15
READBACK_STALL_SECONDS = 30
UPLOADER = Path(__file__).resolve().parents[1] / "ci" / "upload-r2-object.py"


@dataclass(frozen=True)
class Pack:
    asset: Path
    object_key: str
    url: str
    sha256: str
    size: int


def read_pin(directory: Path, pin_name: str, key: str, prefix: str) -> list[Pack]:
    path = directory / pin_name
    pin = json.loads(path.read_text())
    if not isinstance(pin, dict) or pin.get("version") != 1:
        raise ValueError(f"{path}: pin version is not 1")
    name_pattern = r"[A-Za-z]{2,3}([-_][A-Za-z0-9]{2,8})*" if key == "packs" else r"[a-z][a-z0-9-]{1,63}"
    packs = []
    for name, entry in sorted(pin[key].items()):
        sha256 = entry["sha256"]
        if not re.fullmatch(name_pattern, name) or not re.fullmatch(r"[0-9a-f]{64}", sha256):
            raise ValueError(f"{path}: invalid name or digest for {name!r}")
        filename = f"{name}.tar.zst"
        object_key = f"{prefix}/{sha256}/{filename}"
        url = f"https://files-next.cmux.com/{object_key}"
        if entry["url"] != url:
            raise ValueError(f"{path}: wrong public URL for {name!r}")
        packs.append(Pack(directory / filename, object_key, url, sha256, int(entry["size"])))
    return packs


def check_bytes(path: Path, pack: Pack, source: str) -> None:
    digest = hashlib.sha256()
    size = 0
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            digest.update(chunk)
            size += len(chunk)
    sha256 = digest.hexdigest()
    if (sha256, size) != (pack.sha256, pack.size):
        raise ValueError(f"{source} has sha256 {sha256} ({size} bytes), the pin says {pack.sha256} ({pack.size} bytes)")


def upload(pack: Pack, bucket: str, endpoint: str) -> None:
    check_bytes(pack.asset, pack, str(pack.asset))
    result = subprocess.run([
        sys.executable, str(UPLOADER), "--file", str(pack.asset), "--endpoint-url", endpoint,
        "--bucket", bucket, "--key", pack.object_key, "--content-type", "application/zstd",
        "--cache-control", "public, max-age=31536000, immutable", "--write-once",
    ])
    if result.returncode:
        raise RuntimeError(f"upload failed for {pack.object_key} (exit {result.returncode})")


def verify(pack: Pack, *, deadline: float | None = None) -> None:
    if deadline is None:
        deadline = time.monotonic() + READBACK_SECONDS
    last_error = "readback deadline expired before curl started"
    with tempfile.TemporaryDirectory(prefix="language-pack-check.") as temporary:
        downloaded = Path(temporary) / pack.asset.name
        while (remaining := deadline - time.monotonic()) > 0:
            try:
                # Let curl report a stalled connection or transfer early enough to retry
                # within the shared phase deadline. A moving download can use the full remainder.
                result = subprocess.run(
                    [
                        "curl", "-fsSL", "--connect-timeout", str(READBACK_CONNECT_SECONDS),
                        "--speed-limit", "1", "--speed-time", str(READBACK_STALL_SECONDS),
                        "-o", str(downloaded), pack.url,
                    ],
                    timeout=remaining,
                )
            except subprocess.TimeoutExpired:
                last_error = "curl exceeded the remaining readback time"
                break
            if not result.returncode:
                check_bytes(downloaded, pack, pack.url)
                print(f"==> {pack.object_key} is live: {pack.url}", flush=True)
                return
            last_error = f"curl exit {result.returncode}"
            if time.monotonic() + READBACK_PAUSE_SECONDS >= deadline:
                break
            print(f"publish-language-packs: {pack.url} not readable yet ({last_error}); "
                  f"reading again in {READBACK_PAUSE_SECONDS:.0f} s", file=sys.stderr, flush=True)
            time.sleep(READBACK_PAUSE_SECONDS)
    raise RuntimeError(f"readback failed for {pack.url} ({last_error}) within the {READBACK_SECONDS:.0f} s budget")


def complete_phase(pool: ThreadPoolExecutor, work: Callable[[Pack], None], packs: list[Pack]) -> None:
    pending = [pool.submit(work, pack) for pack in packs]
    try:
        for task in as_completed(pending):
            task.result()
    except Exception:
        for task in pending:
            task.cancel()
        raise


def publish(packs: list[Pack], bucket: str, endpoint: str) -> None:
    if not packs:
        return
    if not endpoint:
        raise ValueError("set R2_ENDPOINT")
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        complete_phase(pool, lambda pack: upload(pack, bucket, endpoint), packs)
        deadline = time.monotonic() + READBACK_SECONDS
        complete_phase(pool, lambda pack: verify(pack, deadline=deadline), packs)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    directory = parser.parse_args().directory
    try:
        packs = read_pin(directory, "language-packs.json", "packs", "language-packs")
        bucket = os.environ.get("CMUX_LANGUAGE_PACKS_BUCKET") or os.environ.get("NIGHTLY_NEXT_R2_BUCKET")
        if not bucket:
            raise ValueError("set NIGHTLY_NEXT_R2_BUCKET")
        endpoint = os.environ.get("R2_ENDPOINT", "")
        tools = directory / "tools"
        if (tools / "tool-packs.json").is_file():
            packs.extend(read_pin(tools, "tool-packs.json", "tools", "tool-packs"))
        publish(packs, bucket, endpoint)
    except (OSError, ValueError, TypeError, KeyError, RuntimeError) as error:
        print(f"publish-language-packs: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
