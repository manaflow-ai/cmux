#!/usr/bin/env python3
from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import datetime as dt
import hashlib
import hmac
import http.client
import io
import json
import mimetypes
import mmap
import os
import re
import signal
import socket
import ssl
import stat
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape as _xml_escape


class _RejectRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # A SigV4 signature is bound to its original host and path. Never
        # forward it or a session token to a redirect destination.
        return None


_R2_STALE_CONN_ERRORS = (
    http.client.RemoteDisconnected,
    http.client.BadStatusLine,
    BrokenPipeError,
    ConnectionResetError,
    EOFError,
)


class _NoDelayHTTPSConnection(http.client.HTTPSConnection):
    def connect(self) -> None:
        http.client.HTTPConnection.connect(self)
        if self.sock is not None:
            with contextlib.suppress(OSError):
                self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        server_hostname = self._tunnel_host or self.host
        self.sock = self._context.wrap_socket(self.sock, server_hostname=server_hostname)


class _PooledR2Response:
    """Context-managed HTTPResponse wrapper that returns reusable keep-alive sockets to the pool."""

    def __init__(self, pool: "_R2ConnectionPool", key: tuple[str, int, str, str],
                 conn: http.client.HTTPSConnection, response: http.client.HTTPResponse) -> None:
        self._pool = pool
        self._key = key
        self._conn = conn
        self._response = response
        self._closed = False
        self.status = response.status
        self.reason = response.reason
        self.headers = response.headers

    def read(self, amt: int | None = None) -> bytes:
        return self._response.read() if amt is None else self._response.read(amt)

    def read1(self, amt: int = -1) -> bytes:
        reader = getattr(self._response, "read1", None)
        if reader is not None:
            return reader() if amt < 0 else reader(amt)
        return self._response.read() if amt < 0 else self._response.read(amt)

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        reusable = (
            (not self._response.will_close)
            and self._response.isclosed()
            and self._conn.sock is not None
        )
        if reusable:
            self._pool._checkin(self._key, self._conn)
        else:
            with contextlib.suppress(OSError):
                self._conn.close()

    def __enter__(self) -> "_PooledR2Response":
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        if exc_type is not None:
            # Never return a socket whose caller aborted mid-stream.
            self._closed = True
            with contextlib.suppress(OSError):
                self._conn.close()
            return
        self.close()


class _R2ConnectionPool:
    """Self-contained thread-safe HTTP/1.1 keep-alive pool for signed R2 HTTPS calls."""

    def __init__(self, *, max_per_host: int = 16, idle_ttl: float = 30.0) -> None:
        self.max_per_host = max(1, int(max_per_host))
        self.idle_ttl = max(0.0, float(idle_ttl))
        self._lock = threading.Lock()
        self._idle: dict[tuple[str, int, str, str], list[tuple[http.client.HTTPSConnection, float]]] = {}
        self._contexts: dict[tuple[str, str], ssl.SSLContext] = {}
        self._opened = 0
        self._reused = 0

    def stats(self) -> dict[str, int]:
        with self._lock:
            return {"opened": self._opened, "reused": self._reused}

    def close(self) -> None:
        with self._lock:
            buckets = list(self._idle.values())
            self._idle.clear()
        for entries in buckets:
            for conn, _ in entries:
                with contextlib.suppress(OSError):
                    conn.close()

    def _ssl_context(self, cert_file: str, cert_dir: str) -> ssl.SSLContext:
        ckey = (cert_file, cert_dir)
        ctx = self._contexts.get(ckey)
        if ctx is None:
            with self._lock:
                ctx = self._contexts.get(ckey)
                if ctx is None:
                    ctx = ssl.create_default_context()
                    self._contexts[ckey] = ctx
        return ctx

    def _checkout(
        self,
        key: tuple[str, int, str, str],
        timeout: float,
    ) -> tuple[http.client.HTTPSConnection, bool]:
        now = time.monotonic()
        stale: list[http.client.HTTPSConnection] = []
        picked: http.client.HTTPSConnection | None = None
        with self._lock:
            bucket = self._idle.get(key)
            while bucket:
                conn, ts = bucket.pop()
                if conn.sock is not None and (now - ts) <= self.idle_ttl:
                    picked = conn
                    self._reused += 1
                    break
                stale.append(conn)
            if picked is None:
                self._opened += 1
        for conn in stale:
            with contextlib.suppress(OSError):
                conn.close()
        if picked is not None:
            picked.timeout = timeout
            if picked.sock is not None:
                picked.sock.settimeout(timeout)
            return picked, True
        host, port, cert_file, cert_dir = key
        return (
            _NoDelayHTTPSConnection(
                host,
                port=port,
                timeout=timeout,
                context=self._ssl_context(cert_file, cert_dir),
            ),
            False,
        )

    def _checkin(self, key: tuple[str, int, str, str], conn: http.client.HTTPSConnection) -> None:
        if conn.sock is None:
            return
        now = time.monotonic()
        drop = False
        with self._lock:
            bucket = self._idle.setdefault(key, [])
            if len(bucket) < self.max_per_host:
                bucket.append((conn, now))
            else:
                drop = True
        if drop:
            with contextlib.suppress(OSError):
                conn.close()

    def open(self, request: urllib.request.Request, *, timeout: float):
        parsed = urllib.parse.urlsplit(request.full_url)
        scheme = parsed.scheme.lower()
        host = parsed.hostname or ""
        proxies = urllib.request.getproxies()
        if scheme != "https" or not host or (proxies.get("https") and not urllib.request.proxy_bypass(host)):
            return urllib.request.build_opener(_RejectRedirects()).open(request, timeout=timeout)

        port = parsed.port or 443
        cert_file = os.environ.get("SSL_CERT_FILE", "")
        cert_dir = os.environ.get("SSL_CERT_DIR", "")
        key = (host, port, cert_file, cert_dir)
        target = parsed.path or "/"
        if parsed.query:
            target = f"{target}?{parsed.query}"
        method = request.get_method()
        body = request.data
        hdrs: dict[str, str] = {}
        has_conn = False
        has_host = False
        for k, v in request.header_items():
            lk = k.lower()
            if lk == "connection":
                has_conn = True
            elif lk == "host":
                has_host = True
            hdrs[k] = v
        if not has_conn:
            hdrs["Connection"] = "keep-alive"
        if not has_host and parsed.netloc:
            hdrs["Host"] = parsed.netloc
        if body is None and method in ("POST", "PUT"):
            body = b""
        replayable = body is None or isinstance(body, (bytes, bytearray, memoryview, _ChunkedView))

        while True:
            conn, reused = self._checkout(key, timeout)
            try:
                conn.request(method, target, body=body, headers=hdrs)
                response = conn.getresponse()
            except _R2_STALE_CONN_ERRORS:
                with contextlib.suppress(OSError):
                    conn.close()
                if reused and replayable:
                    continue
                raise
            except BaseException:
                with contextlib.suppress(OSError):
                    conn.close()
                raise

            if response.status >= 300:
                err_body = b""
                try:
                    err_body = response.read()
                finally:
                    reusable = (
                        (not response.will_close)
                        and response.isclosed()
                        and conn.sock is not None
                    )
                    if reusable:
                        self._checkin(key, conn)
                    else:
                        with contextlib.suppress(OSError):
                            conn.close()
                raise urllib.error.HTTPError(
                    request.full_url,
                    response.status,
                    response.reason or "",
                    response.headers,
                    io.BytesIO(err_body),
                )
            return _PooledR2Response(self, key, conn, response)


_R2_POOL = _R2ConnectionPool(max_per_host=16)


def _open_signed_request(request: urllib.request.Request, *, timeout: float):
    return _R2_POOL.open(request, timeout=timeout)


_UPLOAD_CHUNK = 1 << 20
_DEFAULT_MULTIPART_MIN_BYTES = 48 * 1024 * 1024
_DEFAULT_MULTIPART_PART_BYTES = 16 * 1024 * 1024
_DEFAULT_MULTIPART_WORKERS = 6
_DEFAULT_DOWNLOAD_MIN_BYTES = 48 * 1024 * 1024
_DEFAULT_DOWNLOAD_PART_BYTES = 16 * 1024 * 1024
_DEFAULT_DOWNLOAD_WORKERS = 6


def _upload_idle_seconds() -> float:
    return float(os.environ.get("CMUX_R2_UPLOAD_IDLE_SECONDS", "30"))


def _env_disabled(name: str) -> bool:
    return os.environ.get(name, "").strip().lower() in {"1", "true", "yes", "on"}


def _multipart_config(total_bytes: int) -> tuple[int, int] | None:
    """Return (part_bytes, workers) when multipart upload should be used, else None."""
    if _env_disabled("CMUX_R2_MULTIPART_DISABLE"):
        return None
    min_bytes = int(os.environ.get("CMUX_R2_MULTIPART_MIN_BYTES", str(_DEFAULT_MULTIPART_MIN_BYTES)))
    if total_bytes < max(2, min_bytes):
        return None
    part_bytes = max(1, int(os.environ.get("CMUX_R2_MULTIPART_PART_BYTES", str(_DEFAULT_MULTIPART_PART_BYTES))))
    # S3/R2 caps multipart uploads at 10,000 parts.
    if (total_bytes + part_bytes - 1) // part_bytes > 10000:
        part_bytes = (total_bytes + 9999) // 10000
    if total_bytes <= part_bytes:
        return None
    workers = max(1, min(16, int(os.environ.get("CMUX_R2_MULTIPART_WORKERS", str(_DEFAULT_MULTIPART_WORKERS)))))
    return part_bytes, workers


def _parallel_download_config(total_bytes: int) -> tuple[int, int] | None:
    """Return (part_bytes, workers) when parallel range download should be used, else None."""
    if _env_disabled("CMUX_R2_PARALLEL_DOWNLOAD_DISABLE"):
        return None
    min_bytes = int(os.environ.get("CMUX_R2_DOWNLOAD_MIN_BYTES", str(_DEFAULT_DOWNLOAD_MIN_BYTES)))
    if total_bytes < max(2, min_bytes):
        return None
    part_bytes = max(1, int(os.environ.get("CMUX_R2_DOWNLOAD_PART_BYTES", str(_DEFAULT_DOWNLOAD_PART_BYTES))))
    if total_bytes <= part_bytes:
        return None
    workers = max(1, min(16, int(os.environ.get("CMUX_R2_DOWNLOAD_WORKERS", str(_DEFAULT_DOWNLOAD_WORKERS)))))
    if workers <= 1:
        return None
    return part_bytes, workers


class _DmgPutTiming:
    """Measure client phases of a conditional DMG upload, including failed attempts."""

    def __init__(self):
        self.phases = [("preflight", time.monotonic())]
        self.sent = 0
        self.slowest = 0.0

    def sending(self, chunks):
        # http.client pulls each chunk after the preceding sendall returns.
        # This measures local socket handoff. Buffered bytes may still be in
        # flight when the client starts waiting for the response.
        previous = time.monotonic()
        self.phases.append(("send", previous))
        for chunk in chunks:
            yield chunk
            now = time.monotonic()
            self.sent += len(chunk)
            self.slowest = max(self.slowest, now - previous)
            previous = now
        self.phases.append(("response", previous))

    def report(self, key: str, attempt: int, size: int) -> None:
        ends = [start for _, start in self.phases[1:]] + [time.monotonic()]
        elapsed = " ".join(f"{name}={end - start:.3f}s" for (name, start), end in zip(self.phases, ends))
        # A broken log pipe must never cause a second PUT or mask the upload error.
        with contextlib.suppress(OSError, ValueError):
            print(f"R2 DMG {key} attempt={attempt} {elapsed} sent={self.sent}/{size} "
                  f"slowest_completed_chunk={self.slowest:.3f}s", file=sys.stderr, flush=True)


class _ChunkedView:
    """Re-iterable zero-copy memoryview slicer for streaming PUT bodies over pooled keep-alive sockets."""

    def __init__(self, view: memoryview, chunk_size: int) -> None:
        self._view = view
        self._chunk_size = chunk_size

    def __iter__(self):
        view = self._view
        step = self._chunk_size
        for offset in range(0, len(view), step):
            yield view[offset:offset + step]


def _sha256_and_md5(data: memoryview | bytes) -> tuple[str, str]:
    """Compute SHA-256 and MD5 in a single L2/L3 cache-resident pass (256 KiB stripes)."""
    sha = hashlib.sha256()
    md5 = hashlib.md5()
    view = memoryview(data)
    step = 256 * 1024
    for offset in range(0, len(view), step):
        stripe = view[offset:offset + step]
        sha.update(stripe)
        md5.update(stripe)
    return sha.hexdigest(), md5.hexdigest()


def _stream_body(request: urllib.request.Request, body: bytes | memoryview,
                 timing: _DmgPutTiming | None = None) -> urllib.request.Request:
    """Send a PUT body in 1 MiB pieces, so the socket timeout bounds each idle
    gap, not the whole transfer. Since Python 3.5 a socket timeout bounds one
    whole sendall(), and http.client sends a bytes body in one sendall: with
    timeout=30 a nightly DMG that took longer than 30 s to send failed every
    attempt with "The write operation timed out" (run 41814490749), while small
    appcasts passed. The signature covers the body's SHA-256, not its framing."""
    view = memoryview(body)
    chunks = _ChunkedView(view, _UPLOAD_CHUNK)
    request.data = timing.sending(chunks) if timing else chunks
    # Set after data: assigning data drops a Content-Length header. Without it
    # urllib would send an iterable body chunked, which R2's PUT refuses.
    request.add_unredirected_header("Content-Length", str(len(view)))
    return request


def _sign(key: bytes, message: str) -> bytes:
    return hmac.new(key, message.encode("utf-8"), hashlib.sha256).digest()


def _canonical_path(bucket: str, key: str) -> str:
    parts = [bucket] + [part for part in key.split("/") if part]
    return "/" + "/".join(urllib.parse.quote(part, safe="~") for part in parts)


def _canonical_query(query_params: dict[str, str] | None) -> str:
    if not query_params:
        return ""
    encoded = [
        (urllib.parse.quote(str(k), safe="-_.~"), urllib.parse.quote(str(v), safe="-_.~"))
        for k, v in query_params.items()
    ]
    encoded.sort()
    return "&".join(f"{k}={v}" for k, v in encoded)


def _get_signing_key(secret_key: str, date_stamp: str, region: str) -> bytes:
    date_key = _sign(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    region_key = _sign(date_key, region)
    service_key = _sign(region_key, "s3")
    return _sign(service_key, "aws4_request")


def _build_signed_request(
    args: argparse.Namespace,
    body: bytes | memoryview,
    amz_date: str,
    *,
    method: str = "PUT",
    extra_headers: dict[str, str] | None = None,
    body_digest: str | None = None,
    query_params: dict[str, str] | None = None,
    include_object_metadata: bool = True,
) -> urllib.request.Request:
    access_key = os.environ.get("AWS_ACCESS_KEY_ID", "")
    secret_key = os.environ.get("AWS_SECRET_ACCESS_KEY", "")
    region = os.environ.get("AWS_DEFAULT_REGION", "auto")
    if not access_key or not secret_key:
        raise SystemExit("AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY are required")

    parsed = urllib.parse.urlsplit(args.endpoint_url.rstrip("/"))
    if parsed.scheme != "https" or not parsed.netloc:
        raise SystemExit("R2 endpoint URL must use HTTPS and include a host")

    date_stamp = amz_date[:8]
    canonical_uri = _canonical_path(args.bucket, args.key)
    canonical_query = _canonical_query(query_params)
    url = urllib.parse.urlunsplit((parsed.scheme, parsed.netloc, canonical_uri, canonical_query, ""))
    # The CLI holds one immutable bytes object throughout its retries.
    # Reuse its digest instead of rehashing the same large DMG for every PUT.
    payload_hash = body_digest if body_digest is not None else hashlib.sha256(body).hexdigest()

    headers = {
        "host": parsed.netloc,
        "x-amz-content-sha256": payload_hash,
        "x-amz-date": amz_date,
    }
    if method == "PUT" and include_object_metadata:
        headers["cache-control"] = args.cache_control
        headers["content-type"] = args.content_type
    if extra_headers:
        headers.update({name.lower(): value for name, value in extra_headers.items()})
    session_token = os.environ.get("AWS_SESSION_TOKEN")
    if session_token:
        headers["x-amz-security-token"] = session_token

    signed_headers = ";".join(sorted(headers))
    canonical_headers = "".join(f"{name}:{headers[name].strip()}\n" for name in sorted(headers))
    canonical_request = "\n".join(
        [
            method,
            canonical_uri,
            canonical_query,
            canonical_headers,
            signed_headers,
            payload_hash,
        ]
    )
    credential_scope = f"{date_stamp}/{region}/s3/aws4_request"
    string_to_sign = "\n".join(
        [
            "AWS4-HMAC-SHA256",
            amz_date,
            credential_scope,
            hashlib.sha256(canonical_request.encode("utf-8")).hexdigest(),
        ]
    )
    signature = hmac.new(
        _get_signing_key(secret_key, date_stamp, region),
        string_to_sign.encode("utf-8"),
        hashlib.sha256,
    ).hexdigest()
    authorization = (
        "AWS4-HMAC-SHA256 "
        f"Credential={access_key}/{credential_scope}, "
        f"SignedHeaders={signed_headers}, "
        f"Signature={signature}"
    )

    request_headers = {name.title(): value for name, value in headers.items() if name != "host"}
    request_headers["Authorization"] = authorization
    request_body = body if method not in {"GET", "HEAD", "DELETE"} else None
    # user-agent: R2's signed S3 API, no CDN
    return urllib.request.Request(url, data=request_body, headers=request_headers, method=method)


class ImmutableConflict(RuntimeError):
    """An immutable object exists with other bytes. Never retry: report it."""


class ReplaceConflict(RuntimeError):
    """--replace-sha256: the object no longer has the bytes the caller planned from."""


def _response_digest(response, *, budget: tuple[float, float] | None = None) -> str:
    """Hash bounded chunks; count actual progress when a read deadline is active."""
    digest = hashlib.sha256()
    size = 0
    expected = response.headers.get("Content-Length")
    if budget is not None:
        _size_deadline(*budget, expected)
    # HTTPResponse.read1 reports received bytes without waiting for an entire
    # chunk to fill, so the deadline sees progress even on a slower link.
    read = response.read1 if budget is not None else response.read
    while chunk := read(_UPLOAD_CHUNK):
        digest.update(chunk)
        size += len(chunk)
        if budget is not None:
            _PROGRESS["size"] = size
    if expected is not None and (not expected.isdigit() or size != int(expected)):
        raise ConnectionError(f"read {size} of {expected} bytes")
    return digest.hexdigest()


def _etag_of_planned_object(
    args: argparse.Namespace,
    *,
    amz_date: str,
) -> str:
    """The ETag of the current object when its bytes are the ones the caller
    planned from (--replace-sha256), for an If-Match write."""

    get = _build_signed_request(args, b"", amz_date, method="GET")
    with _read_back_deadline() as budget, _open_signed_request(get, timeout=120) as response:
        actual_digest = _response_digest(response, budget=budget)
        etag = response.headers.get("ETag")
    if actual_digest != args.replace_sha256.lower():
        raise ReplaceConflict(
            f"{args.key} changed since it was read: expected SHA-256 {args.replace_sha256.lower()}, "
            f"found {actual_digest}"
        )
    if not etag:
        raise RuntimeError(f"R2 returned no ETag for {args.key}")
    return etag


def _report_immutable_conflict(error: ImmutableConflict) -> None:
    # The GitHub annotation title is the contract with the cmux-tui artifacts
    # retry workflow (scripts/ci/cmux_tui_artifacts_retry.py): it never reruns
    # a run that has it, because a rebuild is not byte-identical.
    print(f"::error title=immutable-r2-conflict::{error} (a retry cannot fix this; "
          "publish from a new commit, or repair the object deliberately)", flush=True)


def _read_existing_object(
    args: argparse.Namespace,
    *,
    amz_date: str,
    expected_digest: str,
) -> bool:
    """Return true when an existing immutable object has the same bytes."""

    with _read_back_deadline() as budget:
        head = _build_signed_request(args, b"", amz_date, method="HEAD")
        try:
            with _open_signed_request(head, timeout=30) as response:
                response.read()
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return False
            raise

        get = _build_signed_request(args, b"", amz_date, method="GET")
        with _open_signed_request(get, timeout=120) as response:
            actual_digest = _response_digest(response, budget=budget)
    if actual_digest != expected_digest:
        raise ImmutableConflict(
            f"immutable R2 object already exists with a different SHA-256: "
            f"{args.key} expected={expected_digest} actual={actual_digest}"
        )
    return True


def _preflight_only(args: argparse.Namespace, amz_date: str) -> int:
    """Read-only verification uses the same bounded retry policy as uploads."""
    attempts = max(1, int(os.environ.get("CMUX_R2_UPLOAD_ATTEMPTS", "4")))
    retry_delay = float(os.environ.get("CMUX_R2_UPLOAD_RETRY_DELAY", "5"))
    for attempt in range(1, attempts + 1):
        if attempt > 1 and not os.environ.get("CMUX_R2_UPLOAD_AMZ_DATE"):
            amz_date = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        try:
            present = _read_existing_object(args, amz_date=amz_date,
                                            expected_digest=args.expected_sha256)
        except ImmutableConflict as error:
            _report_immutable_conflict(error)
            return 1
        except (urllib.error.HTTPError, OSError, http.client.HTTPException, DownloadDeadline) as error:
            if attempt == attempts or not _transient(error):
                sys.stderr.write(f"R2 preflight of s3://{args.bucket}/{args.key} failed: {error}\n")
                return 1
            sys.stderr.write(
                f"R2 preflight of s3://{args.bucket}/{args.key} attempt {attempt} of {attempts} failed "
                f"({error}); retrying in {retry_delay * attempt:g}s\n"
            )
            time.sleep(retry_delay * attempt)
        else:
            print(json.dumps({"key": args.key, "expected_sha256": args.expected_sha256,
                              "present": present, "preflight_only": True}, sort_keys=True))
            return 0
    return 1


def main() -> int:
    parser = argparse.ArgumentParser(description="Upload one object to Cloudflare R2 using AWS SigV4.")
    parser.add_argument("--file", help="Local file to upload (required for an upload)")
    parser.add_argument("--endpoint-url", required=True, help="R2 S3 endpoint URL")
    parser.add_argument("--bucket", required=True, help="R2 bucket name")
    parser.add_argument("--key", required=True, help="Object key inside the bucket")
    parser.add_argument("--cache-control", help="Cache-Control metadata (required for an upload)")
    parser.add_argument(
        "--content-type",
        help="Content-Type metadata (default: infer from file extension, otherwise application/octet-stream)",
    )
    parser.add_argument(
        "--write-once",
        action="store_true",
        help="Refuse to overwrite an immutable object; accept an identical existing object",
    )
    parser.add_argument(
        "--preflight-only",
        action="store_true",
        help="Read an immutable object and exit without writing. Requires --expected-sha256.",
    )
    parser.add_argument(
        "--expected-sha256",
        metavar="HEX",
        help="Expected SHA-256 for --preflight-only",
    )
    parser.add_argument(
        "--conflict-exit-code",
        type=int,
        help="With --write-once: exit with this code, with no immutable-r2-conflict annotation, when the "
             "object exists with other bytes. For a caller that then waits for the other publisher's "
             "upload and keeps it (two runs of one commit or tree key at once).",
    )
    parser.add_argument(
        "--replace-sha256",
        metavar="HEX",
        help="Overwrite the object only while its bytes have this SHA-256 (the copy the caller planned "
             "from), with If-Match on its ETag. A changed object is not written: exit "
             "--conflict-exit-code (default 1).",
    )
    parser.add_argument("--dry-run-json", action="store_true", help="Print the signed request instead of uploading")
    parser.add_argument(
        "--download-to",
        metavar="PATH",
        help="Read the object into PATH (written whole or not at all) instead of uploading. Straight "
             "from R2: files.cmux.com served a 31 MB binary at 4-35 KB/s to a publish job that keeps an "
             "earlier publication (run 40637082673).",
    )
    parser.add_argument(
        "--proof-to",
        help="After a write that R2 checked byte for byte, write {sha256, size, proof} JSON to PATH. Nothing is "
             "written when the write has no such proof, so the caller reads the object back as before.",
    )
    args = parser.parse_args()
    args.proof = None
    if args.download_to:
        return _download(args)
    if args.replace_sha256 and args.write_once:
        parser.error("--replace-sha256 and --write-once are exclusive")
    if args.preflight_only and (not args.expected_sha256 or not re.fullmatch(r"[0-9a-f]{64}", args.expected_sha256)):
        parser.error("--preflight-only requires a 64-character lowercase --expected-sha256")
    if args.preflight_only and args.replace_sha256:
        parser.error("--preflight-only and --replace-sha256 are exclusive")
    amz_date = os.environ.get("CMUX_R2_UPLOAD_AMZ_DATE")
    if not amz_date:
        amz_date = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")

    # Read-only verification needs only the independently supplied digest.
    # It can run on a separate machine without the original artifact.
    if args.preflight_only:
        return _preflight_only(args, amz_date)
    if not args.file or not args.cache_control:
        parser.error("--file and --cache-control are required for an upload")
    if not args.content_type:
        content_type, encoding = mimetypes.guess_type(args.file)
        # Keep compressed bytes opaque unless the caller supplies the archive type.
        args.content_type = content_type if content_type and not encoding else "application/octet-stream"
    with contextlib.ExitStack() as stack:
        file = stack.enter_context(open(args.file, "rb"))
        st = os.fstat(file.fileno())
        mm: mmap.mmap | None = None
        if stat.S_ISREG(st.st_mode) and st.st_size > 0:
            try:
                mm = mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ)
            except (OSError, ValueError):
                mm = None
        if mm is not None:
            def _close_mm(m: mmap.mmap) -> None:
                with contextlib.suppress(BufferError):
                    m.close()

            stack.callback(_close_mm, mm)
            body: bytes | memoryview = memoryview(mm)
            stack.callback(lambda v=body: v.release())
        else:
            body = file.read()
        body_digest = hashlib.sha256(body).hexdigest()

        if args.dry_run_json:
            request = _build_signed_request(
                args,
                body,
                amz_date,
                extra_headers={"if-none-match": "*"} if args.write_once else None,
                body_digest=body_digest,
            )
            print(
                json.dumps(
                    {
                        "method": request.get_method(),
                        "url": request.full_url,
                        "headers": dict(request.header_items()),
                        "body_sha256": body_digest,
                        "write_once": args.write_once,
                    },
                    sort_keys=True,
                )
            )
            return 0

        if args.replace_sha256:
            conflict_code = args.conflict_exit_code if args.conflict_exit_code is not None else 1
            try:
                etag = _etag_of_planned_object(args, amz_date=amz_date)
                request = _stream_body(
                    _build_signed_request(args, body, amz_date, extra_headers={"if-match": etag},
                                          body_digest=body_digest), body
                )
                with _open_signed_request(request, timeout=_upload_idle_seconds()) as response:
                    response.read()
                    print(f"Replaced s3://{args.bucket}/{args.key} (ETag {etag}, {response.status})")
                    return 0
            except ReplaceConflict as error:
                sys.stderr.write(f"not written: {error}\n")
                return conflict_code
            except urllib.error.HTTPError as error:
                if error.code == 412:
                    sys.stderr.write(f"not written: s3://{args.bucket}/{args.key} changed before the write (HTTP 412)\n")
                    return conflict_code
                sys.stderr.write(f"R2 upload failed: HTTP {error.code} {error.reason}\n")
                return 1
            except (OSError, RuntimeError, DownloadDeadline) as error:
                sys.stderr.write(f"R2 upload failed: {error}\n")
                return 1

        name = os.path.basename(args.key)
        trace = args.write_once and name.startswith("cmux-nightly-next-macos-") and name.endswith(".dmg")
        # A transfer that stalls or drops (a write timeout, a reset, a 5xx) is
        # retried: one stalled PUT failed the whole cmux-tui tree publication
        # (run 40629788539, "The write operation timed out"). Each attempt signs
        # afresh. A write-once retry first reads the object back, so a PUT that
        # landed before its response was lost reads as already present.
        attempts = max(1, int(os.environ.get("CMUX_R2_UPLOAD_ATTEMPTS", "4")))
        retry_delay = float(os.environ.get("CMUX_R2_UPLOAD_RETRY_DELAY", "5"))
        for attempt in range(1, attempts + 1):
            if attempt > 1 and not os.environ.get("CMUX_R2_UPLOAD_AMZ_DATE"):
                amz_date = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
            try:
                timing = _DmgPutTiming() if trace else None
                try:
                    return _proved(args, _upload_once(args, body, amz_date, body_digest, timing), body_digest, len(body))
                finally:
                    if timing:
                        timing.report(args.key, attempt, len(body))
            except (urllib.error.HTTPError, OSError, http.client.HTTPException, DownloadDeadline) as error:
                if attempt == attempts or not _transient(error):
                    return _proved(args, _report_upload_error(args, error, amz_date, body_digest), body_digest, len(body))
                sys.stderr.write(
                    f"R2 upload of s3://{args.bucket}/{args.key} attempt {attempt} of {attempts} failed "
                    f"({error}); retrying in {retry_delay * attempt:g}s\n"
                )
                time.sleep(retry_delay * attempt)
            except RuntimeError as error:
                return _report_upload_error(args, error, amz_date, body_digest)
        return 1


def _proved(args: argparse.Namespace, code: int, body_digest: str, size: int) -> int:
    """Write --proof-to when the write that returned 0 was checked against every byte.

    A signed PUT carries x-amz-content-sha256 of its body, and R2 refuses a body that does not hash to it
    (XAmzContentSHA256Mismatch). A multipart write signs each part the same way; its parts tile the body
    1..N and each part's ETag equals its MD5. An object already present was read back whole and hashed.
    """
    if code == 0 and args.proof and getattr(args, "proof_to", None):
        with open(args.proof_to, "w", encoding="utf-8") as handle:
            json.dump({"sha256": body_digest, "size": size, "proof": args.proof}, handle)
    return code


class DownloadDeadline(Exception):
    """A download attempt ran past its deadline. Not an OSError: the socket
    layer (create_connection over several addresses, urllib's open) catches
    OSError and would go on past an expired one-shot alarm."""


@contextlib.contextmanager
def _read_back_deadline():
    """The download deadline, for the reads an upload makes: the write-once
    read-back of an object that is already there, and the --replace-sha256
    read. Their socket timeout bounds only an idle gap, so a read that trickles
    never ended: the cmux-tui publish of e133d1c5234d sat 73 min in the
    read-back of a 30 MB binary until the job was cancelled, and the nightly
    that waited for its tree failed (runs 42637934072, 42638931588). Expiry is
    transient: the attempt is retried, then fails."""
    seconds = float(os.environ.get("CMUX_R2_DOWNLOAD_ATTEMPT_SECONDS", "300"))

    started = time.monotonic()
    _size_deadline(started, seconds, None)

    def expire(_signum, _frame):
        _extend_read_deadline(seconds, "read-back")

    previous = signal.signal(signal.SIGALRM, expire)
    signal.setitimer(signal.ITIMER_REAL, seconds)
    try:
        yield started, seconds
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


def _download(args: argparse.Namespace) -> int:
    attempts = max(1, int(os.environ.get("CMUX_R2_UPLOAD_ATTEMPTS", "4")))
    retry_delay = float(os.environ.get("CMUX_R2_UPLOAD_RETRY_DELAY", "5"))
    partial = f"{args.download_to}.partial"
    # A read that trickles (files.cmux.com at 4-35 KB/s) never trips the idle
    # socket timeout: each attempt also has a whole-attempt deadline, from
    # before the request opens to the last byte, enforced by SIGALRM so no
    # blocking connect, header wait or read outlives it.
    deadline = float(os.environ.get("CMUX_R2_DOWNLOAD_ATTEMPT_SECONDS", "300"))

    def expire(_signum, _frame):
        # Past the flat deadline a large object goes on only while it keeps the
        # floor rate; a trickle is cut here, not after size/floor seconds.
        _extend_read_deadline(deadline, "download")

    previous = signal.signal(signal.SIGALRM, expire)
    try:
        return _download_attempts(args, attempts, retry_delay, partial, deadline)
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


# What the SIGALRM handler reads to tell a large, steady read from a trickle.
_PROGRESS = {"started": 0.0, "size": 0, "needed": 0.0, "floor_rate": 0.0}


def _extend_read_deadline(deadline: float, operation: str) -> None:
    elapsed = time.monotonic() - _PROGRESS["started"]
    floor_rate = _PROGRESS["floor_rate"]
    if (elapsed < _PROGRESS["needed"] and floor_rate > 0
            and _PROGRESS["size"] >= floor_rate * elapsed):
        signal.setitimer(signal.ITIMER_REAL, max(0.05, min(deadline, _PROGRESS["needed"] - elapsed)))
        return
    raise DownloadDeadline(f"the {operation} did not finish within {deadline:g}s, too slow")


def _size_deadline(started: float, deadline: float, expected: str | None) -> None:
    """Stretch this attempt's alarm to what the object's size needs at the slowest
    rate that is not a trickle. A flat 300 s was sized for a 30 MB binary; the
    305 MB nightly-next DMG read back at about 1 MB/s ran past it on
    all four attempts and the build never reached the feed (run 47636171499,
    2026-12-06). A trickle (4-35 KB/s) still trips it: the alarm stays at the flat
    deadline and re-arms only while the bytes read keep the floor rate, so a
    trickle that claims 1 GiB is cut at the deadline, not after 4096 s."""
    _PROGRESS.update(started=started, size=0, needed=deadline, floor_rate=0.0)
    if expected is None or not expected.isdigit():
        return
    floor_rate = float(os.environ.get("CMUX_R2_DOWNLOAD_MIN_BYTES_PER_SECOND", str(256 * 1024)))
    if floor_rate <= 0:
        return
    _PROGRESS.update(needed=max(deadline, int(expected) / floor_rate), floor_rate=floor_rate)


def _download_attempts(args: argparse.Namespace, attempts: int, retry_delay: float, partial: str,
                       deadline: float) -> int:
    for attempt in range(1, attempts + 1):
        amz_date = os.environ.get("CMUX_R2_UPLOAD_AMZ_DATE") or dt.datetime.now(dt.timezone.utc).strftime(
            "%Y%m%dT%H%M%SZ"
        )
        try:
            started = time.monotonic()
            _PROGRESS.update(started=started, size=0, needed=deadline, floor_rate=0.0)
            signal.setitimer(signal.ITIMER_REAL, deadline)
            try:
                get = _build_signed_request(args, b"", amz_date, method="GET")
                with _open_signed_request(get, timeout=60) as response:
                    expected = response.headers.get("Content-Length")
                    _size_deadline(started, deadline, expected)
                    accept_ranges = (response.headers.get("Accept-Ranges") or "").strip().lower()
                    dl_cfg = (
                        _parallel_download_config(int(expected))
                        if expected is not None and expected.isdigit() and accept_ranges == "bytes"
                        else None
                    )
                    if dl_cfg is not None:
                        part_bytes, workers = dl_cfg
                        size = _download_parallel_ranges(
                            args,
                            response,
                            partial,
                            total_size=int(expected),
                            part_bytes=part_bytes,
                            workers=workers,
                            etag=response.headers.get("ETag"),
                            retry_delay=retry_delay,
                        )
                    else:
                        with open(partial, "wb") as out:
                            size = 0
                            while chunk := response.read1(1 << 16):
                                out.write(chunk)
                                size += len(chunk)
                                _PROGRESS["size"] = size
            finally:
                signal.setitimer(signal.ITIMER_REAL, 0)
            if expected is not None and size != int(expected):
                raise ConnectionError(f"read {size} of {expected} bytes")
            os.replace(partial, args.download_to)
            print(f"Downloaded s3://{args.bucket}/{args.key} to {args.download_to} ({size} bytes)")
            return 0
        except (urllib.error.HTTPError, OSError, http.client.HTTPException, DownloadDeadline) as error:
            try:
                os.remove(partial)
            except FileNotFoundError:
                pass
            if attempt == attempts or not _transient(error):
                detail = f"HTTP {error.code} {error.reason}" if isinstance(error, urllib.error.HTTPError) else error
                sys.stderr.write(f"R2 download of s3://{args.bucket}/{args.key} failed: {detail}\n")
                return 22 if isinstance(error, urllib.error.HTTPError) and error.code == 404 else 1
            sys.stderr.write(
                f"R2 download of s3://{args.bucket}/{args.key} attempt {attempt} of {attempts} failed "
                f"({error}); retrying in {retry_delay * attempt:g}s\n"
            )
            time.sleep(retry_delay * attempt)
    return 1


def _transient(error: BaseException) -> bool:
    """A failure a later attempt can get past: no answer, or a 5xx or 429."""
    if isinstance(error, urllib.error.HTTPError):
        return error.code >= 500 or error.code == 429
    return isinstance(error, (OSError, http.client.HTTPException, DownloadDeadline))


def _pwrite_all(fd: int, data: bytes, offset: int) -> None:
    view = memoryview(data)
    written = 0
    while written < len(view):
        n = os.pwrite(fd, view[written:], offset + written)
        if n <= 0:
            raise OSError("short pwrite")
        written += n


def _download_parallel_ranges(
    args: argparse.Namespace,
    initial_response,
    partial: str,
    *,
    total_size: int,
    part_bytes: int,
    workers: int,
    etag: str | None,
    retry_delay: float,
) -> int:
    """Download a large R2 object using concurrent signed HTTP Range GETs.

    Part 0 streams directly from the already-open initial GET (zero wasted round trip),
    while parts 1..N-1 fetch concurrently via Range requests into preallocated offsets.
    """
    ranges = [
        (start, min(start + part_bytes, total_size))
        for start in range(0, total_size, part_bytes)
    ]
    progress_lock = threading.Lock()
    total_written = 0
    cancel_event = threading.Event()
    part_attempts = max(1, int(os.environ.get("CMUX_R2_PART_ATTEMPTS", "3")))

    def add_progress(n: int) -> None:
        nonlocal total_written
        with progress_lock:
            total_written += n
            _PROGRESS["size"] = total_written

    fd = os.open(partial, os.O_CREAT | os.O_TRUNC | os.O_RDWR, 0o600)
    try:
        os.ftruncate(fd, total_size)

        def fetch_range(start: int, end: int) -> int:
            expected_len = end - start
            extra = {"range": f"bytes={start}-{end - 1}"}
            if etag:
                extra["if-match"] = etag
            for p_attempt in range(1, part_attempts + 1):
                if cancel_event.is_set():
                    return 0
                req_date = os.environ.get("CMUX_R2_UPLOAD_AMZ_DATE") or dt.datetime.now(
                    dt.timezone.utc
                ).strftime("%Y%m%dT%H%M%SZ")
                req = _build_signed_request(args, b"", req_date, method="GET", extra_headers=extra)
                written_this = 0
                try:
                    with _open_signed_request(req, timeout=60) as resp:
                        if resp.status != 206:
                            raise ConnectionError(f"expected HTTP 206 for range {start}-{end - 1}, got {resp.status}")
                        pos = start
                        while written_this < expected_len:
                            if cancel_event.is_set():
                                return written_this
                            want = min(1 << 16, expected_len - written_this)
                            chunk = resp.read1(want)
                            if not chunk:
                                break
                            _pwrite_all(fd, chunk, pos)
                            pos += len(chunk)
                            written_this += len(chunk)
                            add_progress(len(chunk))
                    if written_this != expected_len:
                        raise ConnectionError(
                            f"range {start}-{end - 1} read {written_this} of {expected_len} bytes"
                        )
                    return written_this
                except (urllib.error.HTTPError, OSError, http.client.HTTPException) as error:
                    if written_this:
                        add_progress(-written_this)
                    if p_attempt == part_attempts or not _transient(error) or cancel_event.is_set():
                        raise
                    time.sleep(min(retry_delay, 2.0) * p_attempt)
            raise ConnectionError(f"range {start}-{end - 1} exhausted retries")

        pool_workers = min(workers, max(1, len(ranges) - 1))
        with concurrent.futures.ThreadPoolExecutor(max_workers=pool_workers) as pool:
            futures = [pool.submit(fetch_range, start, end) for start, end in ranges[1:]]
            try:
                # Stream part 0 from the initial GET while workers fetch parts 1..N-1.
                first_end = ranges[0][1]
                pos = 0
                while pos < first_end:
                    want = min(1 << 16, first_end - pos)
                    chunk = initial_response.read1(want)
                    if not chunk:
                        break
                    _pwrite_all(fd, chunk, pos)
                    pos += len(chunk)
                    add_progress(len(chunk))
                if pos != first_end:
                    raise ConnectionError(f"initial range 0-{first_end - 1} read {pos} of {first_end} bytes")
                with contextlib.suppress(Exception):
                    initial_response.close()
                for fut in concurrent.futures.as_completed(futures):
                    fut.result()
            except BaseException:
                cancel_event.set()
                for fut in futures:
                    fut.cancel()
                raise
        return total_written
    finally:
        os.close(fd)


def _xml_find_local(root: ET.Element, local_name: str) -> str | None:
    for elem in root.iter():
        tag = elem.tag.rsplit("}", 1)[-1]
        if tag == local_name and elem.text:
            return elem.text.strip()
    return None


def _abort_multipart(args: argparse.Namespace, upload_id: str) -> None:
    with contextlib.suppress(Exception):
        amz_date = os.environ.get("CMUX_R2_UPLOAD_AMZ_DATE") or dt.datetime.now(
            dt.timezone.utc
        ).strftime("%Y%m%dT%H%M%SZ")
        req = _build_signed_request(
            args,
            b"",
            amz_date,
            method="DELETE",
            query_params={"uploadId": upload_id},
            include_object_metadata=False,
        )
        with _open_signed_request(req, timeout=15) as resp:
            resp.read()


def _upload_multipart(
    args: argparse.Namespace,
    body: bytes,
    amz_date: str,
    part_bytes: int,
    workers: int,
    timing: _DmgPutTiming | None = None,
) -> int:
    idle_timeout = _upload_idle_seconds()
    retry_delay = float(os.environ.get("CMUX_R2_UPLOAD_RETRY_DELAY", "5"))
    part_attempts = max(1, int(os.environ.get("CMUX_R2_PART_ATTEMPTS", "3")))
    if timing:
        timing.phases.append(("setup", time.monotonic()))

    create_headers = {
        "cache-control": args.cache_control,
        "content-type": args.content_type,
    }
    if args.write_once:
        create_headers["if-none-match"] = "*"
    create_req = _build_signed_request(
        args,
        b"",
        amz_date,
        method="POST",
        extra_headers=create_headers,
        query_params={"uploads": ""},
        include_object_metadata=False,
    )
    try:
        with _open_signed_request(create_req, timeout=idle_timeout) as resp:
            create_xml = resp.read()
    except urllib.error.HTTPError as error:
        if error.code == 501:
            return None
        raise
    upload_id = _xml_find_local(ET.fromstring(create_xml), "UploadId")
    if not upload_id:
        raise RuntimeError(f"R2 CreateMultipartUpload returned no UploadId for {args.key}")

    ranges = [
        (idx + 1, start, min(start + part_bytes, len(body)))
        for idx, start in enumerate(range(0, len(body), part_bytes))
    ]
    view = memoryview(body)
    sent_lock = threading.Lock()
    cancel_event = threading.Event()
    unmatched: set[int] = set()
    if timing:
        timing.phases.append(("send", time.monotonic()))

    def upload_part(part_number: int, start: int, end: int) -> tuple[int, str]:
        part_slice = view[start:end]
        part_digest, part_md5 = _sha256_and_md5(part_slice)
        for p_attempt in range(1, part_attempts + 1):
            if cancel_event.is_set():
                raise RuntimeError("multipart upload cancelled")
            part_date = os.environ.get("CMUX_R2_UPLOAD_AMZ_DATE") or dt.datetime.now(
                dt.timezone.utc
            ).strftime("%Y%m%dT%H%M%SZ")
            req = _stream_body(
                _build_signed_request(
                    args,
                    part_slice,
                    part_date,
                    method="PUT",
                    query_params={"partNumber": str(part_number), "uploadId": upload_id},
                    body_digest=part_digest,
                    include_object_metadata=False,
                ),
                part_slice,
            )
            part_started = time.monotonic()
            try:
                with _open_signed_request(req, timeout=idle_timeout) as resp:
                    resp.read()
                    etag = resp.headers.get("ETag")
                if not etag:
                    raise RuntimeError(f"R2 UploadPart {part_number} returned no ETag for {args.key}")
                if etag.strip('"').lower() != part_md5:
                    unmatched.add(part_number)
                if timing:
                    elapsed = time.monotonic() - part_started
                    with sent_lock:
                        timing.sent += end - start
                        timing.slowest = max(timing.slowest, elapsed)
                return part_number, etag
            except (urllib.error.HTTPError, OSError, http.client.HTTPException) as error:
                if p_attempt == part_attempts or not _transient(error) or cancel_event.is_set():
                    raise
                time.sleep(min(retry_delay, 2.0) * p_attempt)
        raise RuntimeError(f"R2 UploadPart {part_number} exhausted retries")

    completed = False
    try:
        pool_workers = min(workers, len(ranges))
        with concurrent.futures.ThreadPoolExecutor(max_workers=pool_workers) as pool:
            futures = [pool.submit(upload_part, num, s, e) for num, s, e in ranges]
            parts: list[tuple[int, str]] = []
            try:
                for fut in concurrent.futures.as_completed(futures):
                    parts.append(fut.result())
            except BaseException:
                cancel_event.set()
                for fut in futures:
                    fut.cancel()
                raise

        if timing:
            timing.phases.append(("response", time.monotonic()))
        parts.sort(key=lambda item: item[0])
        complete_xml = (
            "<CompleteMultipartUpload>"
            + "".join(
                f"<Part><PartNumber>{num}</PartNumber><ETag>{_xml_escape(etag)}</ETag></Part>"
                for num, etag in parts
            )
            + "</CompleteMultipartUpload>"
        ).encode("utf-8")
        complete_headers = {"content-type": "application/xml"}
        if args.write_once:
            # Cloudflare R2 enforces If-None-Match: * atomically at commit and auto-aborts on 412.
            complete_headers["if-none-match"] = "*"
        complete_date = os.environ.get("CMUX_R2_UPLOAD_AMZ_DATE") or dt.datetime.now(
            dt.timezone.utc
        ).strftime("%Y%m%dT%H%M%SZ")
        complete_req = _build_signed_request(
            args,
            complete_xml,
            complete_date,
            method="POST",
            extra_headers=complete_headers,
            query_params={"uploadId": upload_id},
            include_object_metadata=False,
        )
        with _open_signed_request(complete_req, timeout=max(60.0, idle_timeout)) as resp:
            resp_body = resp.read()
            status = resp.status
        if resp_body:
            with contextlib.suppress(ET.ParseError):
                root = ET.fromstring(resp_body)
                if root.tag.rsplit("}", 1)[-1] == "Error":
                    code = _xml_find_local(root, "Code") or "Unknown"
                    msg = _xml_find_local(root, "Message") or ""
                    raise OSError(f"R2 CompleteMultipartUpload error: {code} {msg}".strip())
        completed = True
        print(f"Uploaded {args.file} to s3://{args.bucket}/{args.key} ({status})")
        if not unmatched and [num for num, _ in parts] == list(range(1, len(ranges) + 1)):
            args.proof = "signed-parts"
        return 0
    finally:
        if not completed:
            _abort_multipart(args, upload_id)


def _upload_once(args: argparse.Namespace, body: bytes, amz_date: str, body_digest: str,
                 timing: _DmgPutTiming | None = None) -> int:
    if args.write_once and _read_existing_object(
        args,
        amz_date=amz_date,
        expected_digest=body_digest,
    ):
        print(f"Already present with matching digest: s3://{args.bucket}/{args.key}")
        args.proof = "read-back"
        return 0

    mp_cfg = _multipart_config(len(body))
    if mp_cfg is not None:
        part_bytes, workers = mp_cfg
        mp_result = _upload_multipart(args, body, amz_date, part_bytes, workers, timing)
        if mp_result is not None:
            return mp_result

    if timing:
        timing.phases.append(("setup", time.monotonic()))
    request = _stream_body(
        _build_signed_request(
            args,
            body,
            amz_date,
            extra_headers={"if-none-match": "*"} if args.write_once else None,
            body_digest=body_digest,
        ),
        body,
        timing,
    )
    with _open_signed_request(request, timeout=_upload_idle_seconds()) as response:
        response.read()
        print(f"Uploaded {args.file} to s3://{args.bucket}/{args.key} ({response.status})")
        args.proof = "signed-put"
        return 0


def _report_upload_error(args: argparse.Namespace, error: BaseException, amz_date: str, body_digest: str) -> int:
    try:
        raise error
    except urllib.error.HTTPError as error:
        if args.write_once and error.code == 412:
            try:
                if _read_existing_object(
                    args,
                    amz_date=amz_date,
                    expected_digest=body_digest,
                ):
                    print(f"Already present with matching digest: s3://{args.bucket}/{args.key}")
                    args.proof = "read-back"
                    return 0
            except (urllib.error.HTTPError, RuntimeError, OSError, http.client.HTTPException,
                    DownloadDeadline) as retry_error:
                if isinstance(retry_error, ImmutableConflict):
                    if args.conflict_exit_code is not None:
                        sys.stderr.write(f"another publisher wrote it first: {retry_error}\n")
                        return args.conflict_exit_code
                    _report_immutable_conflict(retry_error)
                sys.stderr.write(f"R2 immutable-object check failed: {retry_error}\n")
                return 1
        sys.stderr.write(f"R2 upload failed: HTTP {error.code} {error.reason}\n")
        sys.stderr.write(error.read().decode("utf-8", errors="replace"))
        return 1
    except (OSError, RuntimeError, http.client.HTTPException, DownloadDeadline) as error:
        if isinstance(error, ImmutableConflict):
            if args.conflict_exit_code is not None:
                sys.stderr.write(f"another publisher wrote it first: {error}\n")
                return args.conflict_exit_code
            _report_immutable_conflict(error)
        sys.stderr.write(f"R2 upload failed: {error}\n")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
