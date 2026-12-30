#!/usr/bin/env python3
"""Download one of this run's artifacts in parallel byte ranges, with stall detection.

actions/download-artifact reads the artifact's blob in one stream with no stall timeout. On the
nightly's Mac runners that stream ran 2 to 5 minutes for a 355 MB artifact (hosted Linux reads
the same blob in about 9 s), and in run 41478567483 both 5-minute attempts of signer-dmg-image's
"Download the signed app" ran out, so that tip was never published. This reads the blob in
parallel ranges instead: a range that sends nothing for --stall seconds is dropped and asked
for again from where it stopped, with a fresh signed URL. The zip's SHA-256 is checked against
the digest GitHub recorded at upload, then it is unpacked into --dest, as download-artifact does.

Download and extraction own a temporary sibling directory. A failure leaves --dest untouched,
so a fallback or another producer's completed output is never removed. The caller supplies a
fresh or empty destination; a nonempty destination is refused rather than overwritten.

It asks the artifact service download-artifact itself uses (ListArtifacts, GetSignedArtifactURL)
with the job's runtime token, so it needs no GITHUB_TOKEN permission. A run step does not get
that token: the workflow starts this from a pinned actions/github-script step, which hands its
own environment to this process only (never $GITHUB_ENV). The token goes to the artifact service
only, never to the blob host.

An opt-in --prepared-dir reads only the exact repository-scoped ZIP matching the
size and SHA-256 returned by the authorized runtime-token lookup. A cache miss
or invalid chunk uses the normal ranged transfer. No store is enabled by default.

An opt-in --lan-cache also tries verified local/peer ZIP bytes on owned Macs,
and retains a verified cold download for subsequent consumers.

Usage: fetch_run_artifact.py --name NAME --dest DIR [--prepared-dir PRIVATE_ROOT] [--lan-cache]
Env: ACTIONS_RUNTIME_TOKEN, ACTIONS_RESULTS_URL.
"""
from __future__ import annotations

import argparse
import atexit
import base64
import hashlib
import json
import math
import os
import re
import shutil
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

# The workflow runs this as `python3 -I` from a copy of scripts/, so its own folder is not on sys.path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
from prepared_artifact import prepared_archive  # noqa: E402
from runtime_artifact_lan import RuntimeLan, auto_local_cache  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
atexit.register(_HTTP_POOL.close)

CHUNK = 1 << 20
MIN_PART = 16 << 20
DEFAULT_BUDGET = 240.0
# Floor throughput assumed when auto-sizing the default download budget: 240 s covers single-arch
# artifacts up to ~480 MiB, while a ~1.3 GB universal RC DMG gets ~620 s instead of aborting at
# 240 s and handing off to single-stream download-artifact (run 48747967228).
BUDGET_BYTES_PER_SECOND = 2 << 20
MAX_AUTO_BUDGET = 900.0
setup_clock = time.monotonic
RESUME_PASSES = 3


def budget_for_size(total: int, budget: float | None = None) -> float:
    """Explicit --budget wins; otherwise keep the 240 s floor and scale at 2 MiB/s up to 900 s."""
    if budget is not None:
        return budget
    return min(MAX_AUTO_BUDGET, max(DEFAULT_BUDGET, total / BUDGET_BYTES_PER_SECOND))


class Failed(Exception):
    pass


SERVICE = "twirp/github.actions.results.api.v1.ArtifactService/"


def backend_ids(token: str) -> tuple[str, str]:
    """(workflow run, workflow job) backend ids from the runtime token's Actions.Results scope."""
    try:
        payload = token.split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
    except (IndexError, ValueError) as error:
        raise Failed("the runtime token is not a JWT") from error
    for scope in str(claims.get("scp") or "").split():
        parts = scope.split(":")
        if len(parts) == 3 and parts[0] == "Actions.Results":
            return parts[1], parts[2]
    raise Failed("the runtime token has no Actions.Results scope")


def unwrap(value):
    """A protobuf wrapper value as JSON: a bare value, or {"value": ...} from some encoders."""
    return value.get("value") if isinstance(value, dict) else value


class Api:
    """The artifact service download-artifact itself uses: the job's runtime token, no GITHUB_TOKEN scope."""

    def __init__(self, results_url: str, token: str, *, https_only: bool = True):
        self.base = results_url.rstrip("/") + "/"
        self.token, self.https_only = token, https_only
        self.run_id, self.job_id = backend_ids(token)

    def _call(self, method: str, body: dict, *, timeout: float = 30.0) -> dict:
        request = urllib.request.Request(self.base + SERVICE + method, data=json.dumps(body).encode(), method="POST",
                                         headers={"Authorization": f"Bearer {self.token}",
                                                  "Content-Type": "application/json",
                                                  "User-Agent": "cmux-fetch-run-artifact"})
        try:
            if deadline_http.request is _ORIG_DEADLINE_REQUEST:
                _, body, _ = _HTTP_POOL.request(request, timeout, raise_errors=True)
            else:
                _, body, _ = deadline_http.request(request, timeout, raise_errors=True)
            return json.loads(body)
        except urllib.error.HTTPError as error:
            raise Failed(f"artifact service {method} answered HTTP {error.code}") from error

    def listed(self) -> dict[str, int]:
        """Every artifact this run lists, name -> size in bytes (the largest when a name repeats)."""
        found = self._call("ListArtifacts", {"workflow_run_backend_id": self.run_id,
                                             "workflow_job_run_backend_id": self.job_id}).get("artifacts") or []
        sizes: dict[str, int] = {}
        for a in found:
            name = str(a.get("name") or "")
            sizes[name] = max(sizes.get(name, 0), int(unwrap(a.get("size")) or 0))
        return sizes

    def artifact(self, name: str, *, timeout: float = 30.0) -> dict:
        found = self._call("ListArtifacts", {"workflow_run_backend_id": self.run_id,
                                             "workflow_job_run_backend_id": self.job_id,
                                             "name_filter": name}, timeout=timeout).get("artifacts") or []
        found = [a for a in found if a.get("name") == name]
        if not found:
            raise Failed(f"this run has no artifact named {name}")
        def database_id(a: dict) -> int:
            return int(unwrap(a.get("database_id", a.get("databaseId"))) or 0)
        newest = max(found, key=database_id)
        return {"id": database_id(newest), "name": name,
                "run": newest.get("workflow_run_backend_id") or newest.get("workflowRunBackendId") or self.run_id,
                "job": newest.get("workflow_job_run_backend_id") or newest.get("workflowJobRunBackendId") or self.job_id,
                "digest": str(unwrap(newest.get("digest")) or ""),
                "size_in_bytes": unwrap(newest.get("size"))}

    def blob_url(self, artifact: dict, *, timeout: float = 30.0) -> str:
        answer = self._call("GetSignedArtifactURL", {"workflow_run_backend_id": artifact["run"],
                                                     "workflow_job_run_backend_id": artifact["job"],
                                                     "name": artifact["name"]}, timeout=timeout)
        url = str(answer.get("signed_url") or answer.get("signedUrl") or "")
        if not url.startswith("https://" if self.https_only else "http"):
            raise Failed("the artifact service gave no https signed URL")
        return url


def _parent_gone(parent_pid: int | None) -> bool:
    """Whether the step that spawned this process has exited."""
    return parent_pid is not None and os.getppid() != parent_pid


class Ranged:
    """Reads [start, end] of the blob into one file at the same offsets, resuming on a stall."""

    def __init__(self, api: Api, artifact: dict, url: str, out: Path, total: int, *, parts: int, stall: float,
                 attempts: int, deadline: float, parent_pid: int | None = None):
        self.api, self.artifact, self.url, self.out, self.total = api, artifact, url, out, total
        self.stall, self.attempts, self.deadline, self.parent_pid = stall, attempts, deadline, parent_pid
        self.lock = threading.Lock()
        if total <= 0:
            raise Failed("the artifact blob is empty")
        count = max(1, min(parts, -(-total // MIN_PART)))
        size = -(-total // count)
        self.ranges = [(i, min(i + size, total) - 1) for i in range(0, total, size)]
        self.errors: list[str] = []
        self.retries = 0
        # start -> the next byte to read: a later pass resumes a range where it stopped, never from its start.
        self.progress: dict[int, int] = {}

    def fresh_url(self, stale: str) -> str:
        with self.lock:
            if self.url == stale:
                left = self.deadline - time.monotonic()
                if left <= 0 or _parent_gone(self.parent_pid):
                    raise Failed("deadline passed or parent exited before refreshing the blob URL")
                self.url = self.api.blob_url(self.artifact, timeout=min(30.0, left))
            return self.url

    def part(self, fd: int, start: int, end: int) -> None:
        offset, url = self.progress.get(start, start), self.url
        if offset > end:
            return
        for attempt in range(1, self.attempts + 1):
            if time.monotonic() >= self.deadline or _parent_gone(self.parent_pid):
                break
            try:
                request = urllib.request.Request(url, headers={"Range": f"bytes={offset}-{end}",
                                                               "User-Agent": "cmux-fetch-run-artifact"})
                # Each wait ends after --stall seconds of silence, as urlopen(timeout=stall) did, and the
                # whole range ends by the --budget deadline, so a trickling range cannot outlast it.
                left = max(self.deadline - time.monotonic(), 0.0)
                with deadline_http.stream(request, left, stall=self.stall) as response:
                    if response.status != 206:
                        raise Failed(f"blob answered HTTP {response.status} to a range request")
                    expected = f"bytes {offset}-{end}/{self.total}"
                    if response.headers.get("Content-Range") != expected:
                        raise Failed("blob returned an incorrect Content-Range")
                    while offset <= end:
                        if time.monotonic() >= self.deadline or _parent_gone(self.parent_pid):
                            raise Failed("deadline passed")
                        data = response.read(min(CHUNK, end + 1 - offset))
                        if not data:
                            raise Failed(f"blob closed the range at byte {offset}")
                        if len(data) > end + 1 - offset:
                            raise Failed("blob exceeded the requested range")
                        view = memoryview(data)
                        while view:
                            if time.monotonic() >= self.deadline or _parent_gone(self.parent_pid):
                                raise Failed("deadline passed")
                            written = os.pwrite(fd, view, offset)
                            if written <= 0 or written > len(view):
                                raise Failed("incomplete positional write")
                            offset += written
                            view = view[written:]
                self.progress[start] = offset
                return
            except (OSError, Failed, urllib.error.URLError) as error:
                with self.lock:
                    self.retries += 1
                self.progress[start] = offset
                print(f"range {start}-{end}: attempt {attempt} stopped at byte {offset}: {error}", file=sys.stderr)
                # An exhausted range has no use for another signed URL. Keep
                # backoff and URL renewal inside the same range deadline.
                left = self.deadline - time.monotonic()
                if attempt == self.attempts or left <= 0 or _parent_gone(self.parent_pid):
                    break
                time.sleep(min(2 ** attempt, 8, left))
                if time.monotonic() >= self.deadline or _parent_gone(self.parent_pid):
                    break
                try:
                    url = self.fresh_url(url)
                except (OSError, Failed) as refresh:
                    print(f"range {start}-{end}: could not refresh the blob URL: {refresh}", file=sys.stderr)
        with self.lock:
            self.progress[start] = offset
            self.errors.append(f"range {start}-{end} stopped at byte {offset}")

    def run(self) -> None:
        resumed = bool(self.progress)
        self.errors = []
        worker_errors: list[str | None] = [None] * len(self.ranges)

        def worker(index: int, owned_fd: int, start: int, end: int) -> None:
            try:
                try:
                    self.part(owned_fd, start, end)
                finally:
                    os.close(owned_fd)
            except BaseException as error:
                # A thread exception must fail the download, even without an
                # artifact digest. Avoid logging arbitrary exception payloads.
                worker_errors[index] = f"range {start}-{end} worker failed: {type(error).__name__}"

        fd = os.open(self.out, os.O_RDWR | os.O_CREAT | (0 if resumed else os.O_TRUNC), 0o600)
        try:
            if not resumed:
                os.ftruncate(fd, self.total)
            threads = []
            for index, (start, end) in enumerate(self.ranges):
                if self.progress.get(start, start) > end:
                    continue  # finished in an earlier pass
                # If a worker outlives the join, its descriptor must never be
                # closed and recycled by the caller while the worker uses it.
                owned_fd = os.dup(fd)
                try:
                    thread = threading.Thread(target=worker, args=(index, owned_fd, start, end), daemon=True)
                    thread.start()
                except (OSError, RuntimeError) as error:
                    os.close(owned_fd)
                    raise Failed(f"could not start range {start}-{end}: {type(error).__name__}") from error
                threads.append(thread)
            join_deadline = self.deadline + self.stall + 5
            for thread in threads:
                thread.join(max(0.0, join_deadline - time.monotonic()))
            if any(thread.is_alive() for thread in threads):
                raise Failed("a range was still running past the deadline")
        finally:
            os.close(fd)
        errors = self.errors + [error for error in worker_errors if error is not None]
        if errors:
            raise Failed("; ".join(errors))


def blob_size(url: str, stall: float, deadline: float) -> int:
    """The blob's size from a one-byte range: each wait ends after STALL seconds of silence, the call by
    DEADLINE (the --budget deadline, a monotonic time)."""
    request = urllib.request.Request(url, headers={"Range": "bytes=0-0", "User-Agent": "cmux-fetch-run-artifact"})
    with deadline_http.stream(request, max(deadline - time.monotonic(), 0.0), stall=stall) as response:
        content_range = response.headers.get("Content-Range") or ""
        match = re.fullmatch(r"bytes 0-0/([1-9][0-9]*)", content_range)
        if response.status != 206 or not match:
            raise Failed(f"blob did not answer the one-byte range request (HTTP {response.status})")
        if len(response.read(2)) != 1:
            raise Failed("blob returned an invalid one-byte range body")
    return int(match.group(1))


def extract(archive: Path, dest: Path) -> list[str]:
    root = dest.resolve()
    names = []
    with zipfile.ZipFile(archive) as zf:
        for info in zf.infolist():
            target = (dest / info.filename).resolve()
            if info.filename.startswith("/") or (target != root and root not in target.parents):
                raise Failed(f"artifact member {info.filename!r} leaves the destination")
            if info.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with zf.open(info) as source, open(target, "wb") as sink:  # zipfile checks each member's CRC
                shutil.copyfileobj(source, sink, CHUNK)
            names.append(info.filename)
    return names


def setup_timeout(deadline: float, phase: str) -> float:
    remaining = deadline - setup_clock()
    if remaining <= 0:
        raise Failed(f"download budget exhausted before {phase}")
    return min(30.0, remaining)


def fetch(api: Api, name: str, dest: Path, *, parts: int, stall: float, attempts: int,
          budget: float | None = None, parent_pid: int | None = None,
          prepared_dir: Path | None = None, repo: str = "", lan_cache: bool = False,
          local_cache: bool = False) -> None:
    started = setup_clock()
    probe_budget = DEFAULT_BUDGET if budget is None else budget
    if not math.isfinite(probe_budget) or probe_budget <= 0:
        raise Failed("download budget must be positive and finite")
    if _parent_gone(parent_pid):
        raise Failed("parent process exited before download")
    if dest.is_symlink() or (dest.exists() and (not dest.is_dir() or any(dest.iterdir()))):
        raise Failed("destination already contains another producer's output")
    probe_deadline = started + probe_budget
    artifact = api.artifact(name, timeout=setup_timeout(probe_deadline, "artifact lookup"))
    digest = str(artifact.get("digest") or "")
    dest.parent.mkdir(parents=True, exist_ok=True)
    # Never remove or write into dest in an error path. A timed-out step can
    # outlive its parent and overlap download-artifact. Stage privately and use
    # the filesystem's directory rename: a nonempty competing dest is refused.
    with tempfile.TemporaryDirectory(prefix=f".{dest.name}.{artifact['id']}.", dir=dest.parent) as work:
        archive = Path(work) / "artifact.zip"
        staging = Path(work) / "payload"
        if _parent_gone(parent_pid):
            raise Failed("parent process exited before signed URL request")
        # The runtime token must authorize this run's exact artifact first.
        # On a verified hit the cache never needs a signed payload URL.
        used_prepared = prepared_dir is not None and prepared_archive(
            prepared_dir, repo, artifact, archive, cancelled=lambda: _parent_gone(parent_pid))
        lan = RuntimeLan.configured(artifact, repo) if lan_cache or local_cache else None
        lan_source = ""
        if lan is not None and not used_prepared:
            # Preserve most of the original transport budget for a remote
            # fallback. The helper runs without the Actions runtime token.
            remaining = probe_deadline - setup_clock()
            lan_source = lan.restore(archive, timeout=min(remaining, probe_budget / 4),
                                     cancelled=lambda: _parent_gone(parent_pid), allow_peer=lan_cache)
        if used_prepared or lan_source:
            total = archive.stat().st_size
        else:
            if _parent_gone(parent_pid):
                raise Failed("parent process exited before signed URL request")
            url = api.blob_url(artifact, timeout=setup_timeout(probe_deadline, "signed URL request"))
            setup_timeout(probe_deadline, "blob size probe")
            total = blob_size(url, stall, probe_deadline)
            effective_budget = budget_for_size(total, budget)
            ranged = Ranged(api, artifact, url, archive, total, parts=parts,
                            stall=stall, attempts=attempts, deadline=started + effective_budget, parent_pid=parent_pid)
            # A pass that ends with ranges unfinished (run 48966466187, 2026-12-12: one range stopped 22 MB short at
            # 656 MB of 724 MB and download-artifact then restarted the whole blob at 0.8 MB/s, 900 s, no app) is
            # resumed: only the unfinished bytes are asked for again, on a fresh signed URL, in the time left up to the
            # same MAX_AUTO_BUDGET cap (an explicit --budget stays the cap). The 900 s bound is not raised.
            hard_deadline = started + (budget if budget is not None else max(effective_budget, MAX_AUTO_BUDGET))
            passes = 0  # a local count: any Ranged-like runner works, the bound never rides on it
            while True:
                try:
                    ranged.run()
                    break
                except Failed as error:
                    left = hard_deadline - time.monotonic()
                    if left <= 5 or _parent_gone(parent_pid) or passes >= RESUME_PASSES:
                        raise
                    passes += 1
                    print(f"{name}: pass {passes} stopped ({error}); resuming the unfinished ranges", file=sys.stderr)
                    ranged.deadline = hard_deadline
                    ranged.url = api.blob_url(artifact, timeout=min(30.0, left))
            sha = hashlib.sha256()
            with open(archive, "rb") as handle:
                for block in iter(lambda: handle.read(CHUNK), b""):
                    if _parent_gone(parent_pid):
                        raise Failed("parent process exited while checking artifact")
                    sha.update(block)
            if digest.startswith("sha256:") and sha.hexdigest() != digest.split(":", 1)[1]:
                raise Failed(f"zip digest sha256:{sha.hexdigest()} is not the uploaded {digest}")
        staging.mkdir()
        names = extract(archive, staging)
        if lan is not None and lan_source != "local":
            lan.seed(archive, cancelled=lambda: _parent_gone(parent_pid))
        if _parent_gone(parent_pid):
            raise Failed("parent process exited; leaving destination untouched")
        # A competing producer can start between the parent check and rename.
        # In that case rename fails if its directory is nonempty. No rmtree(dest).
        staging.rename(dest)
    seconds = time.monotonic() - started
    mb = total / 1e6
    if used_prepared:
        transport = "from prepared cache, zero blob requests"
    elif lan_source:
        transport = f"from verified {lan_source} cache, zero blob requests"
    else:
        transport = f"over {len(ranged.ranges)} ranges, {ranged.retries} range retries"
    print(f"{name}: {mb:.0f} MB in {seconds:.1f} s ({mb / max(seconds, 0.001):.1f} MB/s) {transport}, digest "
          f"{'checked' if digest.startswith('sha256:') else 'not recorded'}; unpacked {', '.join(names)}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--name", required=True)
    parser.add_argument("--dest", required=True, type=Path)
    parser.add_argument("--prepared-dir", type=Path, help="trusted private cache root; opt-in only")
    parser.add_argument("--lan-cache", action="store_true", help="verified owned-Mac LAN artifact reuse; opt-in only")
    parser.add_argument("--parts", type=int, default=16)
    parser.add_argument("--stall", type=float, default=20.0, help="seconds a range may send nothing")
    parser.add_argument("--attempts", type=int, default=5, help="tries per range")
    parser.add_argument(
        "--budget",
        type=float,
        default=None,
        help="seconds for the whole download (default: 240 s, scaled at 2 MiB/s up to 900 s for large blobs)",
    )
    args = parser.parse_args(argv)
    token, results_url = os.environ.get("ACTIONS_RUNTIME_TOKEN", ""), os.environ.get("ACTIONS_RESULTS_URL", "")
    if not (token and results_url):
        print("::warning::fetch_run_artifact: no ACTIONS_RUNTIME_TOKEN or ACTIONS_RESULTS_URL (run it from a JavaScript "
              "action step); download-artifact takes over", file=sys.stderr)
        return 2
    start_ppid = os.getppid()
    try:
        api = Api(results_url, token)
        fetch(api, args.name, args.dest, parts=args.parts, stall=args.stall,
              attempts=args.attempts, budget=args.budget, parent_pid=start_ppid,
              prepared_dir=args.prepared_dir, repo=os.environ.get("GITHUB_REPOSITORY", ""),
              lan_cache=args.lan_cache, local_cache=auto_local_cache(args.name))
    except (Failed, OSError, ValueError, zipfile.BadZipFile, urllib.error.URLError) as error:
        print(f"::warning title=Ranged artifact download::{args.name}: {error}; download-artifact takes over",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
