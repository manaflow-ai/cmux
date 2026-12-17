#!/usr/bin/env python3
"""Fetch an exact-run GitHub artifact ZIP over parallel HTTP range requests.

actions/download-artifact reads the provider blob over one connection. On the
Blacksmith macOS fleet that connection sustains about 2 MB/s, so every app-host
consumer spent 7-10 minutes pulling the ~860 MB product while compile admission
uploaded the same bytes (in parallel blocks) in about 10 seconds. This helper
reads the same GitHub artifact, from the same signed blob URL, over several
concurrent range requests instead.

Only the transport changes. The artifact must belong to this workflow run, the
whole ZIP must match the provider SHA-256 pinned by compile admission, and the
restore step still checks the inner archive SHA-256 before anything is used.
Any miss leaves the destination untouched and the canonical
actions/download-artifact step enabled.

The signed URL comes from the Actions runtime artifact service (the
ACTIONS_RUNTIME_TOKEN that actions/download-artifact itself uses) when the step
runs as a JavaScript action and so has that token. The REST artifact endpoints
spend the repository's shared installation quota: when other workflows had
spent it, every consumer's metadata read got HTTP 403 ("API rate limit
exceeded for installation") and fell back to the single stream (cmux run
45890106663). REST stays as the path for callers without a runtime token.
"""
from __future__ import annotations

import base64
import concurrent.futures
import hashlib
import json
import lzma
import os
import re
import stat
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import zipfile
import zlib
from pathlib import Path
from urllib.parse import urlsplit

API = "https://api.github.com"
RUNTIME_SERVICE = "twirp/github.actions.results.api.v1.ArtifactService"
MAX_BYTES = 8 * 1024**3
CHUNK_BYTES = 16 * 1024 * 1024
CONNECTIONS = 16
ATTEMPTS = 4
REQUEST_TIMEOUT_SECONDS = 60
# A transfer that is still landing bytes keeps going up to DEADLINE_SECONDS; one
# that lands nothing across every connection for STALL_SECONDS gives up early.
# A fixed 360 s cut threw away a nearly complete transfer on a ~1.5 MB/s Mac
# and restarted from zero on the slower single stream, which then hit its own
# bounds (cmux run 45999336721, 3 of 5 runs of cmux#59805 on 3 different Macs).
DEADLINE_SECONDS = 720
STALL_SECONDS = 90
# One receive at most, so the budget is checked between receives, not mebibytes.
READ_BYTES = 256 * 1024
# A connection under 32 KiB/s after its first 20 s is redialled with its bytes
# kept; redials are bounded by the deadline, not counted as failed attempts.
# 32 KiB/s is a fifth of a fair share on the slowest line measured (2.5 MB/s
# over 16 connections), so only a held flow trips it.
MIN_RANGE_BPS = 32 * 1024
SLOW_RANGE_GRACE_SECONDS = 20
AGGREGATE_MEMBERS = {"app-host-products.tar.gz"}
PRODUCTS = {
    "app-host": ("app-host-products.tar.gz", "app-host-products"),
    "ios": ("ios-test-product.tar.gz", "ios-test-product"),
}


class TransportError(RuntimeError):
    """The fast path cannot deliver verified bytes; use the canonical download."""


def _product(kind):
    try:
        return PRODUCTS[kind]
    except (KeyError, TypeError):
        raise TransportError("unknown artifact product kind") from None


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: D401
        return None


def _positive(value, name):
    if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
        raise TransportError(f"invalid {name}")
    return value


def _repository(value):
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", value or ""):
        raise TransportError("invalid repository")
    return value


def _token(token=None):
    token = token if token is not None else os.environ.get("GH_TOKEN", "")
    if not token:
        raise TransportError("GH_TOKEN is not set")
    return token


def _api_request(path, token):
    request = urllib.request.Request(f"{API}/{path}")
    # Unredirected: the token must never follow a redirect to the blob host.
    request.add_unredirected_header("Authorization", f"Bearer {token}")
    request.add_unredirected_header("Accept", "application/vnd.github+json")
    request.add_unredirected_header("X-GitHub-Api-Version", "2022-11-28")
    return request


def _refusal(error):
    """Name a REST refusal: a spent quota and a missing permission read the same as a bare 403."""
    remaining = error.headers.get("x-ratelimit-remaining") if error.headers else None
    reset = error.headers.get("x-ratelimit-reset") if error.headers else None
    try:
        body = error.read(4096).decode("utf-8", "replace")
        message = json.loads(body).get("message", "") if body.startswith("{") else body[:200]
    except (OSError, ValueError, AttributeError):
        message = ""
    detail = f"REST HTTP {error.code}"
    if remaining == "0" or "rate limit" in message.lower():
        detail += f" rate limit (remaining {remaining}, reset {reset})"
    if message:
        detail += f": {message.splitlines()[0][:160]}"
    return TransportError(detail)


def artifact_metadata(repository, artifact_id, token=None):
    opener = urllib.request.build_opener(_NoRedirect)
    path = f"repos/{_repository(repository)}/actions/artifacts/{_positive(artifact_id, 'artifact id')}"
    try:
        response = opener.open(_api_request(path, _token(token)), timeout=30)
    except urllib.error.HTTPError as error:
        refusal = _refusal(error)
        error.close()
        raise refusal from None
    with response:
        raw = response.read(1024 * 1024 + 1)
    if len(raw) > 1024 * 1024:
        raise TransportError("artifact metadata exceeds limit")
    return json.loads(raw)


def blob_url(repository, artifact_id, token=None):
    """Resolve the signed blob URL the canonical download would also read."""
    opener = urllib.request.build_opener(_NoRedirect)
    path = f"repos/{_repository(repository)}/actions/artifacts/{_positive(artifact_id, 'artifact id')}/zip"
    try:
        with opener.open(_api_request(path, _token(token)), timeout=30):
            raise TransportError("artifact download did not redirect")
    except urllib.error.HTTPError as error:
        location = error.headers.get("Location", "") if error.code in (301, 302, 303, 307, 308) else ""
        error.close()
        if not location:
            raise TransportError(f"artifact redirect unavailable (HTTP {error.code})") from None
    parsed = urlsplit(location)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
        raise TransportError("artifact redirect is not a plain https URL")
    return location


class RuntimeUnavailable(TransportError):
    """The runtime artifact service could not resolve the artifact; REST may still."""


class RuntimeArtifacts:
    """Exact-ID artifact reads over the Actions runtime service, not REST.

    The runtime token's scope names this run's backend IDs, so the service only
    lists this run's artifacts: the run check holds by construction.
    """

    def __init__(self, token, results_url, *, post=None):
        if not token or not results_url:
            raise RuntimeUnavailable("no Actions runtime token")
        parsed = urlsplit(results_url)
        if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
            raise RuntimeUnavailable("Actions results URL is not a plain https URL")
        self.token = token
        self.base = results_url.rstrip("/") + "/"
        self.run_backend, self.job_backend = self.backend_ids(token)
        self.post = post or self._post

    @staticmethod
    def backend_ids(token):
        try:
            payload = token.split(".")[1]
            claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        except (IndexError, ValueError, TypeError):
            raise RuntimeUnavailable("Actions runtime token is not a JWT") from None
        for scope in str(claims.get("scp", "")).split():
            parts = scope.split(":")
            if len(parts) == 3 and parts[0] == "Actions.Results" and all(parts[1:]):
                return parts[1], parts[2]
        raise RuntimeUnavailable("Actions runtime token names no results scope")

    def _post(self, method, body):
        request = urllib.request.Request(
            f"{self.base}{RUNTIME_SERVICE}/{method}", data=json.dumps(body).encode(), method="POST",
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"})
        opener = urllib.request.build_opener(_NoRedirect)
        try:
            with opener.open(request, timeout=30) as response:
                raw = response.read(1024 * 1024 + 1)
        except urllib.error.HTTPError as error:
            error.close()
            raise RuntimeUnavailable(f"runtime {method} returned HTTP {error.code}") from None
        except (OSError, urllib.error.URLError) as error:
            raise RuntimeUnavailable(f"runtime {method} failed: {error}") from None
        if len(raw) > 1024 * 1024:
            raise RuntimeUnavailable(f"runtime {method} reply exceeds limit")
        try:
            return json.loads(raw)
        except ValueError:
            raise RuntimeUnavailable(f"runtime {method} reply is not JSON") from None

    @staticmethod
    def _field(record, camel, snake):
        return record.get(camel, record.get(snake))

    def artifact(self, artifact_id):
        artifact_id = _positive(artifact_id, "artifact id")
        reply = self.post("ListArtifacts", {
            "workflowRunBackendId": self.run_backend,
            "workflowJobRunBackendId": self.job_backend,
            "idFilter": str(artifact_id),
        })
        found = [item for item in (reply.get("artifacts") or []) if isinstance(item, dict)
                 and str(self._field(item, "databaseId", "database_id")) == str(artifact_id)]
        if len(found) != 1:
            raise RuntimeUnavailable("runtime service does not list this run's artifact")
        item = found[0]
        size = self._field(item, "size", "size")
        size = int(size) if str(size).isdecimal() else 0
        return {
            "name": item.get("name"),
            "run_backend": self._field(item, "workflowRunBackendId", "workflow_run_backend_id"),
            "job_backend": self._field(item, "workflowJobRunBackendId", "workflow_job_run_backend_id"),
            "size": size,
            "digest": item.get("digest"),
        }

    def signed_url(self, artifact):
        reply = self.post("GetSignedArtifactURL", {
            "workflowRunBackendId": artifact["run_backend"],
            "workflowJobRunBackendId": artifact["job_backend"],
            "name": artifact["name"],
        })
        location = self._field(reply, "signedUrl", "signed_url") or ""
        parsed = urlsplit(location)
        if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
            raise TransportError("runtime signed URL is not a plain https URL")
        return location

    def metadata(self, run_id):
        """restore_aggregate's metadata hook, shaped like the REST record it checks."""
        def read(_repository, artifact_id, _token=None):
            artifact = self.artifact(artifact_id)
            if not artifact["name"] or not artifact["run_backend"] or not artifact["job_backend"]:
                raise RuntimeUnavailable("runtime artifact record is incomplete")
            self.resolved = artifact
            return {"id": artifact_id, "expired": False, "digest": artifact["digest"],
                    "size_in_bytes": artifact["size"], "workflow_run": {"id": run_id}}
        return read

    def fetch_zip(self, _repository, _artifact_id, target, size, _token=None, **options):
        download_ranges(lambda: self.signed_url(self.resolved), Path(target), size, **options)


def runtime_artifacts(environ=os.environ):
    return RuntimeArtifacts(environ.get("ACTIONS_RUNTIME_TOKEN", ""), environ.get("ACTIONS_RESULTS_URL", ""))


class _Budget:
    """The transfer's time bound: a hard ceiling plus a whole-transfer stall bound.

    `progress` is called for every block written by any connection, so a slow
    but moving transfer is never cut by the stall bound, only by the ceiling.
    """

    def __init__(self, deadline_seconds, stall_seconds):
        now = time.monotonic()
        self.deadline = now + deadline_seconds
        self.stall_seconds = stall_seconds
        self.last_progress = now
        self.received = 0
        self._lock = threading.Lock()

    def remaining(self):
        return min(self.deadline, self.last_progress + self.stall_seconds) - time.monotonic()

    def check(self):
        now = time.monotonic()
        if now >= self.deadline:
            raise TransportError(f"parallel download deadline exceeded ({self.received} bytes landed)")
        if now - self.last_progress >= self.stall_seconds:
            raise TransportError(f"parallel download stalled: no bytes for {self.stall_seconds:g} s "
                                 f"({self.received} bytes landed)")

    def progress(self, count):
        with self._lock:
            self.received += count
            self.last_progress = time.monotonic()


class SlowRange(TransportError):
    """One connection is far slower than the floor: drop it and redial, keeping its bytes."""


def _fetch_range(url, start, end, fd, budget, floor_bps=None, grace_seconds=None):
    """Fill bytes start..end of fd from one range request; returns the next offset to fetch.

    Reads take what the socket has (read1), so the deadline is checked per receive.
    A 1 MiB read() only returns once it has the whole mebibyte, and the socket
    timeout bounds each receive, not the read, so a flow that trickles a byte a
    minute holds the worker, and the executor's shutdown with it, past the 720 s
    deadline: the iPhone consumer of cmux run 49806990680 sat in this step 13
    minutes with no output on an office Mac whose route to the blob host holds
    flows (one 64 MB read there ran at 0.1 MB/s, the next at 12 MB/s). A
    connection under floor_bps after grace_seconds raises SlowRange with the
    offset it reached, so the caller redials the rest on a fresh connection.
    """
    floor_bps = MIN_RANGE_BPS if floor_bps is None else floor_bps
    grace_seconds = SLOW_RANGE_GRACE_SECONDS if grace_seconds is None else grace_seconds
    request = urllib.request.Request(url, headers={"Range": f"bytes={start}-{end}"})
    timeout = max(1.0, min(REQUEST_TIMEOUT_SECONDS, budget.remaining()))
    offset = start
    with urllib.request.urlopen(request, timeout=timeout) as response:
        if response.status != 206:
            raise TransportError(f"range request returned HTTP {response.status}")
        content_range = response.headers.get("Content-Range", "")
        if not content_range.startswith(f"bytes {start}-{end}/"):
            raise TransportError("range response does not match the request")
        opened = time.monotonic()
        try:
            while offset <= end:
                budget.check()
                block = response.read1(min(READ_BYTES, end + 1 - offset))
                if not block:
                    break
                written = os.pwrite(fd, block, offset)
                if written != len(block):
                    raise TransportError("short write")
                budget.progress(written)
                offset += written
                elapsed = time.monotonic() - opened
                if offset <= end and elapsed >= grace_seconds and (offset - start) / elapsed < floor_bps:
                    raise SlowRange(f"{(offset - start) / elapsed / 1024:.0f} KiB/s under the floor")
        except (OSError, TransportError) as error:
            error.resume_at = offset
            raise
        if offset != end + 1 or response.read(1):
            raise TransportError("range body length mismatch")
    return offset


def download_ranges(url_factory, target, size, *, connections=CONNECTIONS,
                    chunk_bytes=CHUNK_BYTES, deadline_seconds=DEADLINE_SECONDS,
                    stall_seconds=STALL_SECONDS, fetch=_fetch_range):
    """Write exactly `size` bytes into target from concurrent range requests.

    url_factory() returns a signed URL; it is called again after an HTTP 403 so
    an expired signature re-resolves instead of failing the transfer.
    The budget (deadline_seconds ceiling, stall_seconds with no byte landing on
    any connection) prevents new requests and retries and ends a fetch between
    blocks; it does not interrupt an in-flight URL resolver.
    """
    size = _positive(size, "size")
    if size > MAX_BYTES:
        raise TransportError("artifact exceeds size limit")
    budget = _Budget(deadline_seconds, stall_seconds)
    lock = threading.Lock()
    check_deadline = budget.check

    check_deadline()
    state = {"url": url_factory()}

    def current_url(stale=None):
        with lock:
            check_deadline()
            if stale is not None and state["url"] == stale:
                state["url"] = url_factory()
            return state["url"]

    fd = os.open(target, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.ftruncate(fd, size)
        ranges = [(start, min(start + chunk_bytes, size) - 1) for start in range(0, size, chunk_bytes)]

        def worker(span):
            last_error = None
            start, end = span
            attempt = 0
            while attempt < ATTEMPTS:
                url = current_url()
                try:
                    check_deadline()
                    fetch(url, start, end, fd, budget)
                    return
                except urllib.error.HTTPError as error:
                    error.close()
                    last_error = error
                    if error.code == 403:
                        if attempt + 1 < ATTEMPTS:
                            current_url(stale=url)
                    elif error.code < 500 and error.code != 429:
                        break
                except (OSError, TransportError) as error:
                    last_error = error
                    start = max(start, getattr(error, "resume_at", start))
                    if isinstance(error, SlowRange):
                        continue  # a held flow is not a failure: redial at once
                attempt += 1
                remaining = budget.remaining()
                if attempt == ATTEMPTS or remaining <= 0:
                    break
                time.sleep(min(2 ** (attempt - 1), 8, remaining))
            raise TransportError(f"range {span[0]}-{span[1]} failed: {last_error}")

        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, connections)) as pool:
            futures = [pool.submit(worker, span) for span in ranges]
            try:
                for future in concurrent.futures.as_completed(futures):
                    future.result()
            except BaseException:
                for future in futures:
                    future.cancel()
                raise
    finally:
        os.close(fd)
    if os.path.getsize(target) != size:
        raise TransportError("downloaded size mismatch")


def download_zip(repository, artifact_id, target, size, token=None, **options):
    """Download one GitHub artifact ZIP; callers verify its provider digest."""
    token = _token(token)
    download_ranges(lambda: blob_url(repository, artifact_id, token), Path(target), size, **options)


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as source:
        for block in iter(lambda: source.read(4 * 1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def unpack_single_member(archive, destination, allowed=AGGREGATE_MEMBERS):
    with zipfile.ZipFile(archive) as zipped:
        entries = zipped.infolist()
        if len(entries) != 1 or entries[0].filename not in allowed:
            raise TransportError("unexpected artifact contents")
        entry = entries[0]
        mode = entry.external_attr >> 16
        if (entry.is_dir() or stat.S_IFMT(mode) not in (0, stat.S_IFREG)
                or entry.flag_bits & 1 or not 0 < entry.file_size <= MAX_BYTES):
            raise TransportError("invalid archive entry")
        destination.mkdir()
        with zipped.open(entry) as source, (destination / entry.filename).open("wb") as output:
            copied = 0
            while block := source.read(4 * 1024 * 1024):
                copied += len(block)
                if copied > entry.file_size:
                    raise TransportError("archive expansion exceeded declared size")
                output.write(block)
        if copied != entry.file_size:
            raise TransportError("truncated archive")


def restore_aggregate(repository, artifact_id, run_id, expected_digest, destination, *,
                      token=None, metadata=artifact_metadata, fetch_zip=download_zip, product_kind="app-host"):
    """Restore one exact product kind; existing callers default to app-host."""
    member, _ = _product(product_kind)
    artifact_id = int(artifact_id) if str(artifact_id).isdecimal() else 0
    _positive(artifact_id, "artifact id")
    run_id = int(run_id) if str(run_id).isdecimal() else 0
    _positive(run_id, "run id")
    expected = str(expected_digest).removeprefix("sha256:").lower()
    if not re.fullmatch(r"[a-f0-9]{64}", expected):
        raise TransportError("expected provider digest is missing")
    info = metadata(repository, artifact_id, token)
    size = info.get("size_in_bytes")
    producer = info.get("workflow_run") or {}
    if (info.get("id") != artifact_id or info.get("expired") is not False
            or info.get("digest") != "sha256:" + expected
            or not isinstance(size, int) or not 0 < size <= MAX_BYTES
            or not isinstance(producer, dict) or producer.get("id") != run_id):
        raise TransportError("artifact does not match this run's pinned product")
    destination.parent.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="cmux-parallel-artifact-", dir=destination.parent) as work:
        staging = Path(work)
        zip_path = staging / "artifact.zip"
        fetch_zip(repository, artifact_id, zip_path, size, token)
        transfer_seconds = time.monotonic() - started
        if zip_path.stat().st_size != size or sha256_file(zip_path) != expected:
            raise TransportError("provider ZIP digest mismatch")
        unpack_single_member(zip_path, staging / "products", allowed={member})
        zip_path.unlink()
        if destination.exists():
            destination.rmdir()  # Only an empty placeholder; never merge into stale products.
        (staging / "products").rename(destination)
    elapsed = time.monotonic() - started
    return {
        "artifact_id": artifact_id,
        "zip_bytes": size,
        "transfer_seconds": round(transfer_seconds, 3),
        "elapsed_seconds": round(elapsed, 3),
        "effective_mib_per_second": round(size / (1024 * 1024) / transfer_seconds, 3) if transfer_seconds > 0 else None,
    }


def main() -> int:
    output_path = os.environ.get("GITHUB_OUTPUT")

    def emit(**values):
        if output_path:
            with open(output_path, "a") as output:
                for key, value in values.items():
                    output.write(f"{key}={value}\n")

    emit(hit="false")
    try:
        kind = os.environ.get("ARTIFACT_PRODUCT_KIND", "app-host")
        _, directory = _product(kind)
        destination = Path(os.environ["RUNNER_TEMP"]) / directory
        arguments = (
            os.environ.get("GITHUB_REPOSITORY", ""), os.environ.get("ARTIFACT_ID", ""),
            os.environ.get("GITHUB_RUN_ID", ""), os.environ.get("ARTIFACT_PROVIDER_DIGEST", ""),
            destination,
        )
        try:
            # The runtime service first: it does not spend the installation REST quota.
            runtime = runtime_artifacts()
            run_id = int(arguments[2]) if str(arguments[2]).isdecimal() else 0
            record = restore_aggregate(*arguments, product_kind=kind, metadata=runtime.metadata(run_id),
                                       fetch_zip=runtime.fetch_zip)
            record["source"] = "runtime"
        except RuntimeUnavailable as error:
            # Only a failed resolution retries over REST; a failed transfer is a miss.
            print(f"Runtime artifact service unavailable ({error}); resolving over REST.")
            record = restore_aggregate(*arguments, product_kind=kind)
            record["source"] = "rest"
    except (TransportError, OSError, ValueError, TypeError, urllib.error.URLError,
            zipfile.BadZipFile, EOFError, zlib.error, lzma.LZMAError,
            NotImplementedError, concurrent.futures.CancelledError) as error:
        print(f"::warning::Parallel artifact download missed ({type(error).__name__}: {error}); "
              "using actions/download-artifact.")
        return 0
    record.update({"run_id": os.environ.get("GITHUB_RUN_ID"), "job": os.environ.get("GITHUB_JOB"),
                   "shard": os.environ.get("CMUX_APP_HOST_SHARD"), "runner_name": os.environ.get("RUNNER_NAME")})
    print("CMUX_TEST_PRODUCT_PARALLEL_TRANSFER " + json.dumps(record, sort_keys=True))
    emit(hit="true", transfer_seconds=record["transfer_seconds"])
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as handle:
            handle.write("### Parallel compiled test product transfer\n\n```json\n")
            handle.write(json.dumps(record, indent=2, sort_keys=True))
            handle.write("\n```\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
