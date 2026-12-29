#!/usr/bin/env python3
"""Upload content-addressed packs and verify the bytes on their public URLs."""

from __future__ import annotations

import argparse
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
import datetime as dt
import hashlib
import http.client
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse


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
_REAL_SUBPROCESS_RUN = subprocess.run
_UPLOADER_LOCK = threading.Lock()
_UPLOADER_MOD = None
_CONN_LOCAL = threading.local()
_ALL_CONNS_LOCK = threading.Lock()
_ALL_CONNS: list[http.client.HTTPConnection] = []
_UPLOAD_ATTEMPTS = 4
_UPLOAD_RETRY_DELAY = 1.0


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


def _load_uploader_module():
    global _UPLOADER_MOD
    with _UPLOADER_LOCK:
        if _UPLOADER_MOD is not None:
            return _UPLOADER_MOD
        spec = importlib.util.spec_from_file_location("_cmux_upload_r2_object", str(UPLOADER))
        if spec is None or spec.loader is None:
            raise RuntimeError(f"cannot load uploader module from {UPLOADER}")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _UPLOADER_MOD = mod
        return mod


def _get_connection(scheme: str, host: str, port: int | None, timeout: float) -> http.client.HTTPConnection:
    conns: dict[tuple[str, str, int | None], http.client.HTTPConnection] = getattr(_CONN_LOCAL, "conns", None)
    if conns is None:
        conns = {}
        _CONN_LOCAL.conns = conns
    key = (scheme, host, port)
    conn = conns.get(key)
    if conn is not None:
        if conn.sock is not None:
            conn.sock.settimeout(timeout)
        conn.timeout = timeout
        return conn
    if scheme == "https":
        conn = http.client.HTTPSConnection(host, port, timeout=timeout)
    elif scheme == "http":
        conn = http.client.HTTPConnection(host, port, timeout=timeout)
    else:
        raise ValueError(f"unsupported R2 endpoint scheme: {scheme!r}")
    conns[key] = conn
    with _ALL_CONNS_LOCK:
        _ALL_CONNS.append(conn)
    return conn


def _drop_connection(scheme: str, host: str, port: int | None) -> None:
    conns: dict[tuple[str, str, int | None], http.client.HTTPConnection] | None = getattr(_CONN_LOCAL, "conns", None)
    if not conns:
        return
    conn = conns.pop((scheme, host, port), None)
    if conn is not None:
        try:
            conn.close()
        except OSError:
            pass


def _close_all_connections() -> None:
    with _ALL_CONNS_LOCK:
        conns = list(_ALL_CONNS)
        _ALL_CONNS.clear()
    for conn in conns:
        try:
            conn.close()
        except OSError:
            pass
    local_conns = getattr(_CONN_LOCAL, "conns", None)
    if isinstance(local_conns, dict):
        local_conns.clear()


def _send_keepalive_request(
    request,
    *,
    body: bytes | None,
    timeout: float,
    chunk_size: int = 1 << 20,
) -> tuple[int, str, bytes]:
    parsed = urllib.parse.urlsplit(request.full_url)
    target = parsed.path or "/"
    if parsed.query:
        target = f"{target}?{parsed.query}"
    headers = dict(request.header_items())
    headers.setdefault("Connection", "keep-alive")
    if body is not None:
        headers["Content-Length"] = str(len(body))
    method = request.get_method()

    for reused_try in range(2):
        conn = _get_connection(parsed.scheme, parsed.hostname or "", parsed.port, timeout)
        was_open = conn.sock is not None
        try:
            conn.putrequest(method, target, skip_host="Host" in headers or "host" in headers)
            for k, v in headers.items():
                conn.putheader(k, v)
            conn.endheaders()
            if body:
                view = memoryview(body)
                for offset in range(0, len(view), chunk_size):
                    conn.send(view[offset:offset + chunk_size])
            response = conn.getresponse()
            data = response.read()
            status, reason = response.status, response.reason
            if response.will_close:
                _drop_connection(parsed.scheme, parsed.hostname or "", parsed.port)
            return status, reason, data
        except (http.client.RemoteDisconnected, http.client.BadStatusLine, BrokenPipeError, ConnectionResetError):
            _drop_connection(parsed.scheme, parsed.hostname or "", parsed.port)
            if was_open and reused_try == 0:
                continue
            raise
        except Exception:
            _drop_connection(parsed.scheme, parsed.hostname or "", parsed.port)
            raise
    raise RuntimeError("unreachable keep-alive retry state")


def _read_existing_object_keepalive(mod, args: argparse.Namespace, *, amz_date: str, expected_digest: str) -> bool:
    head = mod._build_signed_request(args, b"", amz_date, method="HEAD")
    status, reason, _ = _send_keepalive_request(head, body=None, timeout=30.0)
    if status == 404:
        return False
    if status >= 400:
        raise _R2HttpError(status, reason, b"")

    get = mod._build_signed_request(args, b"", amz_date, method="GET")
    status, reason, existing = _send_keepalive_request(get, body=None, timeout=120.0)
    if status >= 400:
        raise _R2HttpError(status, reason, existing)
    actual_digest = hashlib.sha256(existing).hexdigest()
    if actual_digest != expected_digest:
        raise mod.ImmutableConflict(
            f"immutable R2 object already exists with a different SHA-256: "
            f"{args.key} expected={expected_digest} actual={actual_digest}"
        )
    return True


class _R2HttpError(RuntimeError):
    def __init__(self, code: int, reason: str, body: bytes):
        super().__init__(f"HTTP {code} {reason}")
        self.code = code
        self.reason = reason
        self.body = body


def _is_transient_r2_error(error: BaseException) -> bool:
    if isinstance(error, _R2HttpError):
        return error.code >= 500 or error.code == 429
    return isinstance(error, (OSError, http.client.HTTPException))


def _upload_in_process(pack: Pack, bucket: str, endpoint: str) -> None:
    mod = _load_uploader_module()
    body = pack.asset.read_bytes()
    body_digest = hashlib.sha256(body).hexdigest()
    if (body_digest, len(body)) != (pack.sha256, pack.size):
        raise ValueError(
            f"{pack.asset} has sha256 {body_digest} ({len(body)} bytes), "
            f"the pin says {pack.sha256} ({pack.size} bytes)"
        )
    args = argparse.Namespace(
        file=str(pack.asset),
        endpoint_url=endpoint,
        bucket=bucket,
        key=pack.object_key,
        content_type="application/zstd",
        cache_control="public, max-age=31536000, immutable",
        write_once=True,
        conflict_exit_code=None,
    )
    idle_timeout = mod._upload_idle_seconds()
    chunk_size = getattr(mod, "_UPLOAD_CHUNK", 1 << 20)

    for attempt in range(1, _UPLOAD_ATTEMPTS + 1):
        amz_date = os.environ.get("CMUX_R2_UPLOAD_AMZ_DATE") or dt.datetime.now(dt.timezone.utc).strftime(
            "%Y%m%dT%H%M%SZ"
        )
        try:
            if _read_existing_object_keepalive(mod, args, amz_date=amz_date, expected_digest=body_digest):
                print(f"Already present with matching digest: s3://{bucket}/{pack.object_key}", flush=True)
                return
            request = mod._build_signed_request(
                args,
                body,
                amz_date,
                extra_headers={"if-none-match": "*"},
            )
            status, reason, resp_body = _send_keepalive_request(
                request,
                body=body,
                timeout=idle_timeout,
                chunk_size=chunk_size,
            )
            if 200 <= status < 300:
                print(f"Uploaded {pack.asset} to s3://{bucket}/{pack.object_key} ({status})", flush=True)
                return
            if status == 412:
                if _read_existing_object_keepalive(mod, args, amz_date=amz_date, expected_digest=body_digest):
                    print(f"Already present with matching digest: s3://{bucket}/{pack.object_key}", flush=True)
                    return
            raise _R2HttpError(status, reason, resp_body)
        except mod.ImmutableConflict as error:
            mod._report_immutable_conflict(error)
            raise RuntimeError(f"upload failed for {pack.object_key}: {error}") from error
        except (_R2HttpError, OSError, http.client.HTTPException) as error:
            if attempt == _UPLOAD_ATTEMPTS or not _is_transient_r2_error(error):
                raise RuntimeError(f"upload failed for {pack.object_key}: {error}") from error
            time.sleep(_UPLOAD_RETRY_DELAY * attempt)


def upload(pack: Pack, bucket: str, endpoint: str) -> None:
    check_bytes(pack.asset, pack, str(pack.asset))
    if (
        subprocess.run is _REAL_SUBPROCESS_RUN
        and os.environ.get("CMUX_PACK_UPLOAD_INPROCESS", "1") != "0"
        and UPLOADER.is_file()
    ):
        _upload_in_process(pack, bucket, endpoint)
        return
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
    # Schedule largest packs first (LPT) so multi-MB tool packs start uploading at t=0 and get
    # maximum R2/edge propagation time before the public readback phase; Python sort is stable.
    ordered = sorted(packs, key=lambda pack: -pack.size)
    try:
        with ThreadPoolExecutor(max_workers=WORKERS) as pool:
            complete_phase(pool, lambda pack: upload(pack, bucket, endpoint), ordered)
            deadline = time.monotonic() + READBACK_SECONDS
            complete_phase(pool, lambda pack: verify(pack, deadline=deadline), ordered)
    finally:
        _close_all_connections()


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
