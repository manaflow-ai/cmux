#!/usr/bin/env python3
"""Download a workflow run's artifact over parallel HTTP ranges.

    download-run-artifact.py (--name <artifact> | --pattern <glob> | --artifact-id <id>) --out <dir>
                             [--run-id <run>] [--connections 16]

actions/download-artifact fetches the artifact's blob over one connection. On
Blacksmith macOS runners one connection to the Azure blob store sustains about
1.8 MB/s, so the 242 MB unsigned nightly app took 130-150 s in every signing
job, while 16 ranged connections to the same URL finish in about 10 s
(run 35801338411). The archive is checked against the artifact's recorded
SHA-256 digest before it is extracted, exactly as download-artifact does.

--run-id reads another run's artifacts (download-artifact's run-id), as the sign, deltas and dSYMs jobs do; it
defaults to GITHUB_RUN_ID. --pattern downloads every artifact whose name matches the glob into the one --out
(download-artifact's pattern with merge-multiple), and --artifact-id one artifact by id (its artifact-ids),
refused unless it belongs to the run. On the signing Mac download-artifact's one stream took 7m06s for the
prepared app, 8m20s for publish-nightly's variants and 5m57s for the deltas job's DMG (runs 43300596948,
43318988406), all while the job held the whole Mac.

Needs GH_TOKEN with actions:read and GITHUB_REPOSITORY, and GITHUB_RUN_ID without --run-id.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import email.utils
import errno
import fnmatch
import hashlib
import http.client
import json
import os
import shutil
import stat
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

# resume-unsigned-nightly.py and nightly_ghostty_helper_reuse.py load this file by path, so its folder may
# not be on sys.path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402

API = os.environ.get("GITHUB_API_URL", "https://api.github.com")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: D102
        return None


# GitHub refuses a call over the installation's rate limit with 403 or 429, and its
# secondary limit sends a 403 with no rate-limit headers. A refused lookup made the
# prepare job fall back to download-artifact's single connection: 611 s for the
# unsigned app on run 40378565252 instead of about 2 min. Wait and retry instead,
# within a bound far below what that fallback costs.
def retryable(code: int) -> bool:
    """A refusal over a limit (403, 429) or a server error (any 5xx)."""
    return code in (403, 429) or 500 <= code < 600


RETRY_BUDGET_SECONDS = float(os.environ.get("CMUX_ARTIFACT_RETRY_BUDGET_SECONDS", "240"))
# At most this many attempts per call, whatever the waits, so the calls' own time
# (60 s timeouts) stays bounded too: 8 attempts of a call are at most 8 minutes. A longer budget
# (the sign stage's restore sets 1800 s) gets one more attempt per 120 s backoff step in it, so the
# cap never ends the retries before the budget does (8 attempts gave up at 510 s of 1800).
MAX_ATTEMPTS = max(8, int(RETRY_BUDGET_SECONDS // 120) + 5)
sleep = time.sleep
clock = time.monotonic
# One wall-clock deadline for the whole download (lookup, redirect and its
# refreshes), set by the first retry: no retry starts after it.
retry_deadline: float | None = None
# A range read waits at most RANGE_STALL_SECONDS for each byte, as urlopen(timeout=120) did, and ends as a whole
# by RANGE_DEADLINE_SECONDS. Before, nothing bounded the whole range: a server trickling bytes under the stall
# held it forever. 30 minutes is far past any range that is moving (the whole 242 MB app takes about 10 s over
# 16 ranges, and 611 s over download-artifact's one connection) and no tighter than the steps that run this,
# which have no step timeout of their own.
# The stall bound is 30 s, not 120: a range that is moving sends bytes every few milliseconds, and a stalled one
# held its whole attempt for the full bound. RC run 48262788994 (2026-12-09, build-sign-notarize-nightly):
# all 32 ranges of the prepared app stalled for 120 s, twice, so the parallel step hit its 10 minute
# timeout and the download-artifact fallback then fetched the same app in 30 s. At 30 s three stalled attempts
# end in about 100 s and the fallback starts by then. CMUX_ARTIFACT_RANGE_STALL_SECONDS overrides it.
RANGE_STALL_SECONDS = float(os.environ.get("CMUX_ARTIFACT_RANGE_STALL_SECONDS") or "30")
RANGE_DEADLINE_SECONDS = 30 * 60
PARENT_PID: int | None = None
_RANGE_POOL = deadline_http.ConnectionPool(max_per_host=32)
_ORIG_DEADLINE_STREAM = deadline_http.stream
_ORIG_DEADLINE_REQUEST = deadline_http.request


def _parent_gone(parent_pid: int | None = None) -> bool:
    """Whether the step that spawned this process has exited."""
    pid = PARENT_PID if parent_pid is None else parent_pid
    return pid is not None and os.getppid() != pid


def _abort_if_orphaned(phase: str, parent_pid: int | None = None) -> None:
    if _parent_gone(parent_pid):
        raise SystemExit(f"parent process exited {phase}; aborting")


def retry_wait(error: urllib.error.HTTPError, attempt: int, now: float | None = None) -> float:
    """Seconds to wait before retrying a refused call: Retry-After, the limit's reset, else backoff.

    Never less than one second, so retries never spin.
    """
    now = time.time() if now is None else now
    headers = error.headers or {}
    retry_after = (headers.get("Retry-After") or "").strip()
    if retry_after.isdigit():
        return max(1.0, float(retry_after))
    if retry_after:
        try:
            return max(1.0, email.utils.parsedate_to_datetime(retry_after).timestamp() - now)
        except (TypeError, ValueError):
            pass
    if headers.get("X-RateLimit-Remaining") == "0" and (headers.get("X-RateLimit-Reset") or "").isdigit():
        return max(1.0, float(headers["X-RateLimit-Reset"]) - now + 1)
    return min(120.0, 10.0 * 2 ** (attempt - 1))


def explain(error: urllib.error.HTTPError, what: str) -> None:
    """Name why GitHub refused before giving up: a bare "403 Forbidden" hid whether two nightly-next sign
    stages (runs 43129190893, 43139032769 on 2026-11-12) lost their finished build to a spent token
    quota or to a permission."""
    headers = error.headers or {}
    limits = " ".join(f"{k}={headers.get(k)}" for k in
                      ("X-RateLimit-Limit", "X-RateLimit-Remaining", "X-RateLimit-Reset", "X-RateLimit-Resource",
                       "Retry-After") if headers.get(k) is not None)
    try:
        body = (error.read() or b"")[:300].decode("utf-8", "replace").replace("\n", " ")
    except Exception:  # noqa: BLE001 - a diagnostic never replaces the error it explains
        body = ""
    print(f"{what}: gave up on HTTP {error.code} {limits or '(no rate-limit headers)'} {body}".rstrip(),
          file=sys.stderr)


# Spare tokens, each another App installation's hourly pool (GH_TOKEN_SPARES, whitespace-separated, as
# gh_budget_wait.sh reads them). A call refused for a spent hour moves to the next spare at once, with no wait:
# run 45823496118's generate-nightly-deltas and run 45825165164's keep-published-dsyms gave up on github.token's
# spent hour ("the next try (1098s away) is past this download's 240s retry budget", 2026-11-26).
_STATE_LOCK = threading.Lock()
_token_generation = 0
spares: list[str] = []
# The token the calls use now: the job's own until a spare takes over.
active: str | None = None


def token_for(token: str) -> str:
    with _STATE_LOCK:
        return active or token


def _snapshot_token() -> tuple[str | None, int]:
    with _STATE_LOCK:
        return active, _token_generation


def rate_limited(error: urllib.error.HTTPError) -> bool:
    """GitHub refused the call for a spent hour (429, or a 403 with Remaining 0), not for a permission."""
    headers = error.headers or {}
    return error.code == 429 or (error.code == 403 and headers.get("X-RateLimit-Remaining") == "0")


def next_spare(error: urllib.error.HTTPError, what: str, *, seen_generation: int | None = None,
               seen_active: str | None = None) -> bool:
    """Move to the next spare after a spent hour, or past a spare that cannot read (401, a 403 that is no limit)."""
    global active, job_refusal, _token_generation
    switched_left: int | None = None
    with _STATE_LOCK:
        on_spare = (active is not None) if seen_generation is None else (seen_active is not None)
        if not (rate_limited(error) or on_spare and error.code in (401, 403, 404)):
            return False
        if seen_generation is not None and _token_generation != seen_generation:
            return active is not None
        if not on_spare and rate_limited(error):
            job_refusal = error
        if spares:
            active = spares.pop(0)
            _token_generation += 1
            switched_left = len(spares)
    if switched_left is not None:
        print(f"{what}: HTTP {error.code}; the next try goes out on a spare token now ({switched_left} left)",
              file=sys.stderr)
        return True
    return False


# The job token's own spent-hour refusal, kept so a dead spare can hand back to it and wait for its reset.
job_refusal: urllib.error.HTTPError | None = None


def back_to_job_token(error: urllib.error.HTTPError, what: str, *, seen_generation: int | None = None,
                      seen_active: str | None = None) -> urllib.error.HTTPError:
    """Every spare is spent or cannot read: go back to the job's own token and wait for its hour's reset.
    2026-11-28 09:46Z (keep-published-dsyms, run 46125411693): github.token's hour was spent (403), both
    CI_POOL_TOKEN spares answered 401, and the 401 ended the download in 1 s with the reset under an hour away."""
    global active, _token_generation
    announced = False
    with _STATE_LOCK:
        if seen_generation is not None and _token_generation != seen_generation:
            if (active is None and seen_active is not None and job_refusal is not None and
                    error.code in (401, 403, 404) and not rate_limited(error)):
                return job_refusal
            return error
        if active is None:
            return error
        if job_refusal is None or error.code not in (401, 403, 404) or rate_limited(error):
            return error
        active = None
        _token_generation += 1
        refusal = job_refusal
        announced = True
    if announced:
        print(f"{what}: HTTP {error.code} on the last spare; back on the job's token until its hour resets",
              file=sys.stderr)
    return refusal


def with_retries(call, what: str):
    """Run call(); retry a refused or failed GitHub response until the shared deadline or MAX_ATTEMPTS."""
    global retry_deadline
    attempt = 0
    while True:
        _abort_if_orphaned(f"before {what}")
        attempt += 1
        seen_active, seen_generation = _snapshot_token()
        try:
            return call()
        except urllib.error.HTTPError as error:
            if next_spare(error, what, seen_generation=seen_generation, seen_active=seen_active):
                continue
            error = back_to_job_token(error, what, seen_generation=seen_generation, seen_active=seen_active)
            if not retryable(error.code) or attempt >= MAX_ATTEMPTS:
                explain(error, what)
                raise
            with _STATE_LOCK:
                if retry_deadline is None:
                    retry_deadline = clock() + RETRY_BUDGET_SECONDS
                deadline = retry_deadline
            wait = retry_wait(error, attempt)
            if clock() + wait > deadline:
                print(f"{what}: HTTP {error.code}; the next try ({wait:.0f}s away) is past this download's "
                      f"{RETRY_BUDGET_SECONDS:.0f}s retry budget (CMUX_ARTIFACT_RETRY_BUDGET_SECONDS)", file=sys.stderr)
                explain(error, what)
                raise
            _abort_if_orphaned(f"before retrying {what}")
            print(f"{what}: HTTP {error.code}; retrying in {wait:.0f}s (attempt {attempt})", file=sys.stderr)
            sleep(wait)
            _abort_if_orphaned(f"while waiting to retry {what}")
        except (OSError, urllib.error.URLError, http.client.HTTPException) as error:
            if attempt >= MAX_ATTEMPTS:
                print(f"{what}: gave up on transport error ({error})", file=sys.stderr)
                raise
            if retry_deadline is None:
                retry_deadline = clock() + RETRY_BUDGET_SECONDS
            wait = min(60.0, 2.0 * (2 ** (attempt - 1)))
            if clock() + wait > retry_deadline:
                print(f"{what}: {error}; the next try ({wait:.0f}s away) is past this download's "
                      f"{RETRY_BUDGET_SECONDS:.0f}s retry budget (CMUX_ARTIFACT_RETRY_BUDGET_SECONDS)", file=sys.stderr)
                raise
            _abort_if_orphaned(f"before retrying {what}")
            print(f"{what}: {error}; retrying in {wait:.0f}s (attempt {attempt})", file=sys.stderr)
            sleep(wait)
            _abort_if_orphaned(f"while waiting to retry {what}")


def api_json(path: str, token: str) -> dict:
    def call() -> dict:
        req = urllib.request.Request(
            f"{API}{path}",
            headers={"Authorization": f"Bearer {token_for(token)}", "Accept": "application/vnd.github+json"},
        )
        if deadline_http.request is _ORIG_DEADLINE_REQUEST:
            _, body, _ = _RANGE_POOL.request(req, 60, raise_errors=True)
        else:
            _, body, _ = deadline_http.request(req, 60, raise_errors=True)
        return json.loads(body)

    return with_retries(call, f"GET {path}")


def artifact_order(artifact: dict) -> tuple[str, int]:
    # REST timestamps have one-second resolution. Use the numeric artifact ID
    # to break a tie, as the runtime-token downloader does.
    return (artifact.get("created_at") or "", int(artifact.get("id") or 0))


def find_artifact(repo: str, run_id: str, name: str, token: str) -> dict:
    data = api_json(f"/repos/{repo}/actions/runs/{run_id}/artifacts?name={urllib.request.quote(name)}&per_page=100", token)
    listed = data.get("artifacts", [])
    if int(data.get("total_count", len(listed))) > len(listed):
        raise SystemExit(f"run {run_id} has {data.get('total_count')} artifacts matching {name!r}, more than one listing reads")
    matches = [a for a in listed if a.get("name") == name and not a.get("expired")]
    if not matches:
        raise SystemExit(f"artifact {name!r} not found in run {run_id}")
    # A re-run attempt can leave more than one; select the newest deterministically.
    return max(matches, key=artifact_order)


def find_artifacts(repo: str, run_id: str, pattern: str, token: str) -> list[dict]:
    """Every unexpired artifact of the run whose name matches PATTERN, the newest of each name. One listing of
    100: a run with more fails here, and download-artifact takes over (no page loop: a loop that reaches the
    API through with_retries' sleep reads as polling to tests/test_ci_no_github_token_polling.py)."""
    data = api_json(f"/repos/{repo}/actions/runs/{run_id}/artifacts?per_page=100", token)
    listed = data.get("artifacts", [])
    if int(data.get("total_count", len(listed))) > len(listed):
        raise SystemExit(f"run {run_id} has {data.get('total_count')} artifacts, more than one listing reads")
    newest: dict[str, dict] = {}
    for artifact in listed:
        name = artifact.get("name", "")
        if artifact.get("expired") or not fnmatch.fnmatchcase(name, pattern):
            continue
        if name not in newest or artifact_order(artifact) > artifact_order(newest[name]):
            newest[name] = artifact
    if not newest:
        raise SystemExit(f"no artifact matching {pattern!r} in run {run_id}")
    return [newest[name] for name in sorted(newest)]


def find_artifact_by_id(repo: str, run_id: str, artifact_id: str, token: str) -> dict:
    artifact = api_json(f"/repos/{repo}/actions/artifacts/{urllib.request.quote(artifact_id)}", token)
    owner = str((artifact.get("workflow_run") or {}).get("id") or "")
    if owner != str(run_id):
        raise SystemExit(f"artifact {artifact_id} belongs to run {owner or 'unknown'}, not {run_id}")
    if artifact.get("expired"):
        raise SystemExit(f"artifact {artifact_id} has expired")
    return artifact


def blob_url(artifact: dict, token: str) -> str:
    def call() -> str:
        opener = urllib.request.build_opener(NoRedirect)
        req = urllib.request.Request(artifact["archive_download_url"], headers={"Authorization": f"Bearer {token_for(token)}"})
        try:
            opener.open(req, timeout=60)
        except urllib.error.HTTPError as error:
            if error.code in (301, 302, 303, 307, 308) and error.headers.get("Location"):
                return error.headers["Location"]
            raise
        raise SystemExit("artifact download did not redirect to blob storage")

    return with_retries(call, "artifact redirect")


class RangeInterrupted(OSError):
    """A range failed after writing an exact prefix; retry from next_offset."""

    def __init__(self, next_offset: int, error: BaseException):
        super().__init__(str(error))
        self.next_offset = next_offset


def fetch_range(url: str, fd: int, lo: int, hi: int, size: int, wrote=None) -> None:
    _abort_if_orphaned(f"before range {lo}-{hi}")
    req = urllib.request.Request(url, headers={"Range": f"bytes={lo}-{hi}"})
    offset = lo
    stream_fn = (
        _RANGE_POOL.stream
        if deadline_http.stream is _ORIG_DEADLINE_STREAM
        else deadline_http.stream
    )
    try:
        with stream_fn(req, RANGE_DEADLINE_SECONDS, stall=RANGE_STALL_SECONDS, raise_errors=True) as resp:
            if resp.status != 206:
                raise OSError(f"range {lo}-{hi}: HTTP {resp.status}, expected 206")
            # A renewed signed URL must describe the same recorded archive and
            # exact interval. Never write a shifted response over another range.
            expected = f"bytes {lo}-{hi}/{size}"
            if resp.headers.get("content-range") != expected:
                raise OSError(f"range {lo}-{hi}: missing or incorrect Content-Range")
            while offset <= hi:
                _abort_if_orphaned(f"during range {lo}-{hi}")
                want = min(1 << 20, hi + 1 - offset)
                # read() returns only once WANT bytes are there, so a trickling connection looked like a silent one that
                # never stalls; read1() hands over what has come.
                chunk = resp.read(want) if wrote is None else resp.read1(want)
                if not chunk:
                    raise OSError(f"range {lo}-{hi}: short read ending at {offset}")
                if len(chunk) > hi + 1 - offset:
                    raise OSError(f"range {lo}-{hi}: response exceeds requested interval")
                view = memoryview(chunk)
                while view:
                    _abort_if_orphaned(f"writing range {lo}-{hi}")
                    written = os.pwrite(fd, view, offset)
                    if written <= 0 or written > len(view):
                        raise OSError(f"range {lo}-{hi}: incomplete positional write")
                    offset += written
                    view = view[written:]
                    if wrote is not None:
                        wrote(offset)  # may raise OSError to end this connection; the bytes so far count
    except (OSError, urllib.error.URLError, http.client.HTTPException) as error:
        # Only bytes successfully written under a matching Content-Range count.
        # The archive's recorded SHA-256 is still checked before extraction.
        if offset <= hi:
            raise RangeInterrupted(offset, error) from error
        raise


def download(artifact: dict, token: str, dest: str, connections: int, *, range_attempts: int = 3) -> None:
    if not 1 <= range_attempts <= 3:
        raise ValueError("range_attempts must be between 1 and 3")
    _abort_if_orphaned("before download")
    size = int(artifact["size_in_bytes"])
    url = blob_url(artifact, token)
    part = max(1, -(-size // connections))
    ranges = [(lo, min(size, lo + part) - 1) for lo in range(0, size, part)]
    fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        os.ftruncate(fd, size)
        pending = ranges
        for attempt in range(1, range_attempts + 1):
            _abort_if_orphaned(f"before attempt {attempt}")
            failed = []
            with concurrent.futures.ThreadPoolExecutor(len(pending)) as pool:
                futures = {pool.submit(fetch_range, url, fd, lo, hi, size): (lo, hi) for lo, hi in pending}
                for future in concurrent.futures.as_completed(futures):
                    try:
                        future.result()
                    except (OSError, urllib.error.URLError) as error:
                        lo, hi = futures[future]
                        resume = error.next_offset if isinstance(error, RangeInterrupted) else lo
                        print(f"attempt {attempt}: {error}; range {resume}-{hi} remains", file=sys.stderr)
                        failed.append((resume, hi))
            if not failed:
                return
            pending = failed
            if attempt < range_attempts:
                _abort_if_orphaned(f"before retry backoff after attempt {attempt}")
                sleep(2 * attempt)
                _abort_if_orphaned(f"before refreshing blob URL after attempt {attempt}")
                # The signed blob URL is short-lived; resolve a fresh one for retries.
                url = blob_url(artifact, token)
        raise SystemExit(f"{len(pending)} range(s) still incomplete after {range_attempts} attempt(s)")
    finally:
        os.close(fd)


# --resume-dir: the download goes on for as long as bytes arrive, and what arrived outlives this process. A connection
# that is silent for RANGE_STALL_SECONDS, or brings under SLOW_BYTES_PER_SECOND over that time, is replaced and its range
# goes on from its last byte. (12-16, runs 49797616842 and 49781451960: one range was reset, then nothing was logged for
# minutes until the caller's limit. Which connection hung was never seen; a trickling one passes the silence check.)
# With no byte on any connection for SILENCE_SECONDS the download ends.
SILENCE_SECONDS = float(os.environ.get("CMUX_ARTIFACT_SILENCE_SECONDS") or "90")
SLOW_BYTES_PER_SECOND = 32 << 10
RESUME_PART_BYTES = 16 << 20


def _kept_ranges(folder: Path, want: dict) -> list[list[int]] | None:
    """The ranges still missing from FOLDER's archive, or None when it holds nothing of this very artifact."""
    try:
        note = json.loads((folder / "artifact.json").read_text())
        left = [[int(lo), int(hi)] for lo, hi in note.pop("left")]
        if note != want or os.path.getsize(folder / "artifact.zip") != want["size"]:
            return None
        return left if all(0 <= lo <= hi < want["size"] for lo, hi in left) else None
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return None


def _drop_kept(folder: Path) -> None:
    for name in ("artifact.json", "artifact.zip"):
        (folder / name).unlink(missing_ok=True)


def download_resuming(artifact: dict, token: str, folder: Path, connections: int, deadline: float) -> Path:
    """Fetch the archive into FOLDER, going on from what an earlier call left there. DEADLINE is a clock() time."""
    size = int(artifact["size_in_bytes"])
    want = {"id": artifact.get("id"), "size": size, "digest": artifact.get("digest") or ""}
    archive, note = folder / "artifact.zip", folder / "artifact.json"
    left = _kept_ranges(folder, want)
    if left is None:
        _drop_kept(folder)
        with open(archive, "wb") as handle:
            handle.truncate(size)
        left = [[lo, min(size, lo + RESUME_PART_BYTES) - 1] for lo in range(0, size, RESUME_PART_BYTES)]
    else:
        print(f"going on with a kept download: {sum(hi + 1 - lo for lo, hi in left)} of {size} bytes missing",
              file=sys.stderr)
    lock, stop, failure = threading.Lock(), threading.Event(), []
    waiting, link, last_byte = list(left), [blob_url(artifact, token), 0], [clock()]
    fd = os.open(archive, os.O_WRONLY)

    def save() -> None:
        # A span moves on only after its bytes are written, so the note never claims more than the file has.
        text = json.dumps({**want, "left": [[lo, hi] for lo, hi in left if lo <= hi]})
        partial = note.with_suffix(".new")
        partial.write_text(text)
        os.replace(partial, note)

    def fetch(span: list[int]) -> None:
        idle = 0
        while span[0] <= span[1] and not stop.is_set():
            before, window = span[0], [clock(), span[0]]
            with lock:
                url, seen = link

            def wrote(offset: int) -> None:
                now = clock()
                span[0], last_byte[0] = offset, now
                if stop.is_set():
                    raise OSError("the download ended")
                if now - window[0] >= RANGE_STALL_SECONDS:
                    if offset - window[1] < SLOW_BYTES_PER_SECOND * (now - window[0]):
                        raise OSError(f"only {offset - window[1]} bytes in {now - window[0]:.0f} s")
                    window[:] = [now, offset]

            try:
                fetch_range(url, fd, span[0], span[1], size, wrote)
            except (OSError, urllib.error.URLError, http.client.HTTPException) as error:
                if stop.is_set() or span[0] > span[1]:
                    continue
                print(f"{error}; range {span[0]}-{span[1]} goes on over a new connection", file=sys.stderr)
                idle = 0 if span[0] > before else idle + 1
                stop.wait(min(10, 2 * idle))
                with lock:  # the signed URL is short-lived; one thread resolves a fresh one for all
                    if link[1] == seen and not stop.is_set():
                        link[:] = [blob_url(artifact, token), seen + 1]

    def work() -> None:
        try:
            while not stop.is_set():
                with lock:
                    if not waiting:
                        return
                    span = waiting.pop(0)
                fetch(span)
        except BaseException as error:  # noqa: BLE001 - handed to the caller's thread below
            failure.append(error)
            stop.set()

    # Daemon threads: a read that hangs must not hold the process past its deadline.
    threads = [threading.Thread(target=work, daemon=True) for _ in range(min(connections, len(left)))]
    last_byte[0] = clock()
    for thread in threads:
        thread.start()
    saved, why = clock(), ""
    while not failure and any(thread.is_alive() for thread in threads):
        _abort_if_orphaned("during the download")
        stop.wait(0.05)
        now = clock()
        if now >= deadline:
            why = "the deadline is over"
        elif now - last_byte[0] >= SILENCE_SECONDS:
            why = f"no data for {now - last_byte[0]:.0f} s"
        if why:
            break
        if now - saved >= 5:
            save()
            saved = now
    save()
    missing = sum(hi + 1 - lo for lo, hi in left if lo <= hi)
    if failure or missing:
        stop.set()
        # The descriptor stays open: a hanging thread may still write to it, and this process ends now.
        if failure:
            raise failure[0]
        raise SystemExit(f"{why or 'the download stopped'}; {size - missing} of {size} bytes are kept in {folder}")
    os.close(fd)
    return archive


def resume_artifact(artifact: dict, token: str, folder: Path, out: Path, connections: int, deadline: float) -> None:
    """download_resuming, then the whole archive's checksum. Wrong bytes are dropped and fetched once more."""
    if not (artifact.get("digest") or "").startswith("sha256:"):
        raise SystemExit("artifact has no recorded sha256 digest; refusing unverified input")
    folder.mkdir(parents=True, exist_ok=True)
    started = clock()
    for last in (False, True):
        archive = download_resuming(artifact, token, folder, connections, deadline)
        try:
            verify(str(archive), artifact)
            break
        except SystemExit as error:
            _drop_kept(folder)
            if last:
                raise
            print(f"{error}; dropped, downloading once more from zero", file=sys.stderr)
    print(f"downloaded {artifact['name']} ({artifact['size_in_bytes']} bytes) in {clock() - started:.1f}s")
    with _staging_dir(out) as tmp:
        staging = Path(tmp) / "extracted"
        staging.mkdir()
        with zipfile.ZipFile(archive) as bundle:
            bundle.extractall(staging)
        _abort_if_orphaned(f"before publishing {artifact['name']}")
        _publish_extracted(staging, out)
    _drop_kept(folder)


def verify(path: str, artifact: dict) -> None:
    size = os.path.getsize(path)
    if size != int(artifact["size_in_bytes"]):
        raise SystemExit(f"size {size} != recorded {artifact['size_in_bytes']}")
    digest = artifact.get("digest") or ""
    if not digest.startswith("sha256:"):
        raise SystemExit("artifact has no recorded sha256 digest; refusing unverified input")
    sha = hashlib.sha256()
    buf = bytearray(1 << 20)
    view = memoryview(buf)
    with open(path, "rb") as handle:
        while True:
            n = handle.readinto(buf)
            if not n:
                break
            _abort_if_orphaned("while verifying archive")
            sha.update(view[:n])
    if sha.hexdigest() != digest.removeprefix("sha256:"):
        raise SystemExit(f"sha256 {sha.hexdigest()} != recorded {digest}")
    print(f"verified {digest}")


def _staging_dir(out_dir: Path) -> tempfile.TemporaryDirectory[str]:
    parent = out_dir.resolve().parent
    try:
        return tempfile.TemporaryDirectory(prefix=f".{out_dir.name}.", dir=parent)
    except OSError:
        return tempfile.TemporaryDirectory(prefix=".download-run-artifact.")


def _publish_file_exclusive(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.link(src, dst)
        return
    except FileExistsError as error:
        raise SystemExit(f"destination file {dst} already exists; leaving it untouched") from error
    except OSError as error:
        if error.errno not in (errno.EXDEV, errno.EPERM, errno.ENOTSUP, errno.EMLINK):
            raise
    mode = stat.S_IMODE(src.lstat().st_mode)
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    try:
        fd = os.open(dst, flags, mode)
    except FileExistsError as error:
        raise SystemExit(f"destination file {dst} already exists; leaving it untouched") from error
    try:
        with os.fdopen(fd, "wb") as sink, open(src, "rb") as source:
            shutil.copyfileobj(source, sink, 1 << 20)
    except BaseException:
        try:
            os.unlink(dst)
        except OSError:
            pass
        raise


def _publish_extracted(staging: Path, out: Path) -> None:
    out.mkdir(parents=True, exist_ok=True)
    stack: list[tuple[str, Path]] = [(str(staging), out)]
    while stack:
        src_dir, dst_dir = stack.pop()
        with os.scandir(src_dir) as entries:
            for entry in entries:
                dst = dst_dir / entry.name
                if entry.is_symlink():
                    _abort_if_orphaned("while publishing extracted files")
                    dst_dir.mkdir(parents=True, exist_ok=True)
                    try:
                        os.symlink(os.readlink(entry.path), dst)
                    except FileExistsError as error:
                        raise SystemExit(f"destination file {dst} already exists; leaving it untouched") from error
                elif entry.is_dir(follow_symlinks=False):
                    _abort_if_orphaned("while publishing extracted directories")
                    dst.mkdir(parents=True, exist_ok=True)
                    stack.append((entry.path, dst))
                else:
                    _abort_if_orphaned("while publishing extracted files")
                    _publish_file_exclusive(Path(entry.path), dst)


def default_range_attempts(pattern: str | None) -> int:
    """Jobs with an immediate actions/download-artifact fallback try ranges once on stall.

    RC publish-nightly (pattern download) and build-nightly-deltas (all 3 variants can land on one
    host with 96 concurrent blob connections, causing Azure resets/stalls as on RC run 48912746720
    where every variant burned its 10m step timeout before download-artifact finished in 1.5-3m)
    hand off after one attempt instead of spending minutes retrying stalled ranges.
    """
    if os.environ.get("GITHUB_REPOSITORY") != "manaflow-ai/cmux":
        return 3
    job = os.environ.get("GITHUB_JOB")
    if pattern and job == "publish-nightly" and os.environ.get("NIGHTLY_TRACK") == "rc":
        return 1
    if job == "build-nightly-deltas":
        return 1
    return 3


def main() -> None:
    global PARENT_PID
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    which = parser.add_mutually_exclusive_group(required=True)
    which.add_argument("--name")
    which.add_argument("--pattern")
    which.add_argument("--artifact-id")
    parser.add_argument("--out", required=True)
    parser.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID"))
    parser.add_argument("--connections", type=int, default=16)
    parser.add_argument("--range-attempts", type=int, choices=(1, 2, 3),
                        help="Attempts per artifact (RC publisher variants: 1; otherwise: 3).")
    parser.add_argument("--resume-dir", type=Path,
                        help="With --name: keep what arrives here, and go on from what an earlier call left here.")
    parser.add_argument("--deadline", type=float, default=600.0, help="With --resume-dir: end after this many seconds.")
    args = parser.parse_args()
    if args.resume_dir is not None and not args.name:
        parser.error("--resume-dir takes one artifact, by --name")
    resume_until = clock() + args.deadline
    range_attempts = args.range_attempts if args.range_attempts is not None else default_range_attempts(args.pattern)
    if range_attempts != 3:
        print(f"parallel artifact download: {range_attempts} range attempt(s) per artifact", flush=True)
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    spares.extend(t for t in (os.environ.get("GH_TOKEN_SPARES") or "").split() if t != token)
    repo, run_id = os.environ.get("GITHUB_REPOSITORY"), args.run_id
    if not (token and repo and run_id):
        raise SystemExit("GH_TOKEN, GITHUB_REPOSITORY and GITHUB_RUN_ID (or --run-id) are required")

    previous_parent_pid = PARENT_PID
    PARENT_PID = os.getppid()
    try:
        if args.name:
            artifacts = [find_artifact(repo, run_id, args.name, token)]
        elif args.pattern:
            artifacts = find_artifacts(repo, run_id, args.pattern, token)
        else:
            # One id, or several comma-separated (dsyms-find-attempt.sh's `artifacts` output).
            artifacts = [find_artifact_by_id(repo, run_id, i.strip(), token) for i in args.artifact_id.split(",") if i.strip()]
        _abort_if_orphaned("before creating output directory")
        os.makedirs(args.out, exist_ok=True)
        if args.resume_dir is not None:
            resume_artifact(artifacts[0], token, args.resume_dir, Path(args.out), max(1, args.connections), resume_until)
            return
        for artifact in artifacts:
            _abort_if_orphaned(f"before downloading {artifact['name']}")
            # download-artifact puts an artifact-ids download (no name, no merge-multiple) in <path>/<name>/;
            # match it, so the files land where the fallback would put them.
            out = Path(os.path.join(args.out, artifact["name"]) if args.artifact_id else args.out)
            with _staging_dir(Path(args.out)) as tmp:
                archive = os.path.join(tmp, "artifact.zip")
                staging = Path(tmp) / "extracted"
                started = time.monotonic()
                download(artifact, token, archive, max(1, args.connections), range_attempts=range_attempts)
                elapsed = time.monotonic() - started
                print(f"downloaded {artifact['name']} ({artifact['size_in_bytes']} bytes) in {elapsed:.1f}s")
                verify(archive, artifact)
                _abort_if_orphaned(f"before extracting {artifact['name']}")
                staging.mkdir()
                with zipfile.ZipFile(archive) as bundle:
                    names = [info.filename for info in bundle.infolist()]
                    bundle.extractall(staging)
                _abort_if_orphaned(f"before publishing {artifact['name']}")
                _publish_extracted(staging, out)
                for filename in names:
                    print(f"extracted {filename}")
    finally:
        PARENT_PID = previous_parent_pid


if __name__ == "__main__":
    main()
