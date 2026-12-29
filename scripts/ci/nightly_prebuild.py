#!/usr/bin/env python3
"""Hand run N+1's unsigned Release app from the compile-only guest job to nightly-next-one on the same Mac.

    nightly_prebuild.py gate     the prebuild job: skip itself (LEFT_SLOT=1) when nightly-next-one has already passed its take step
    nightly_prebuild.py pack     the prebuild job: pack build-universal's products into the handoff archive
    nightly_prebuild.py publish  the prebuild job: publish the archive, manifest and digest to the CI-cache R2 bucket
    nightly_prebuild.py install  nightly-next-one: move the unpacked app into build-universal once that is cleared
    nightly_prebuild.py take     the signer job: wait, bounded, for the archive, check it against its hand-off manifest, unpack it
                                 (hit=true) or compile itself (hit=false); with nightly-next-build in the run it never compiles
                                 on the signer and fails instead

The hand-off contract (schema HANDOFF_SCHEMA), one artifact cmux-nightly-prebuilt-app-<run_id> holding:
    cmux-prebuilt-app.tar.gz          the unsigned Release products (build-universal/Build/Products/Release)
    cmux-prebuilt-app.tar.gz.sha256   "<sha256>  cmux-prebuilt-app.tar.gz"
    cmux-prebuilt-app.json            {schema, archive, sha256, bytes, source_sha, run_id, run_attempt, producer_job,
                                       producer_runner}
pack writes all three and prints sha256= to GITHUB_OUTPUT (the producer job's app_sha256 output). take refuses an
archive whose bytes, sha256, run or source commit differ from the manifest, from PREBUILT_APP_SHA256 (the producer's
job output, when the workflow passes it) or from this job's own build commit.

Leo, 2026-12-08: signer Macs do nothing but sign; builds and compiles go elsewhere, other Macs or Linux.

The build-anywhere rule (cmuxterm-hq docs/design/signer-service.md; Leo, 2026-12-09: "but it should be able to compile
anywhere. it's just a build. like a dev build."): the signer admits a build by its digest plus its provenance, never by
the host it ran on. The manifest also records the ref, where the build ran (clean_env) and the trust of the caches it
read (cache_trust); take refuses a build for another or an untrusted ref, from an environment that may hold pull request
state, or that read a cache pull request builds can write.

Why: nightly-next-one held its signing Mac for 31-35 min per run, 560 s of it compiling and 284 s bundling the tui client
(run 46210843601). Leo, 2026-11-25: "the publishing notarizing step, like that doesn't need to take over the entire
machine ... Just keep the train going like 24/7, constantly." Leo, 2026-11-12, against splitting a job across Macs: "Why
isn't it just like the single machine does the thing end to end?" So the compile runs on the same Mac, as the
non-admin guest user that cannot reach the signing keys, while the previous run signs.

Every wait here is a PATCH (root fix: a compile-only runner class with its own reserved units, so a guest job never
queues behind a signer); each ends in the same fallback, nightly-next-one compiling itself. Nothing here cancels a run.

The producer publishes an immutable run-and-attempt-scoped copy to CI_CACHE_R2_PUBLIC_URL. The signer checks that
copy before GitHub's artifact service or REST API, verifies the same manifest and SHA-256 contract, and falls back to
the GitHub artifact only when the public cache is absent or invalid.

take reads its own run without the REST API when it can (cmuxterm-hq
docs/handbook/own-run-state-read-over-the-shared-rest-bucket.md: "a job learns its own run's state without the REST
API"). Started from a JavaScript step (the workflow's actions/github-script), it has the job's runtime token, so it asks
the artifact service download-artifact uses whether the hand-off is there and downloads it from there (OwnRun,
fetch_run_artifact.py): no call on the repository's one installation bucket. Run 48530621169 (2026-12-10) waited 1503 s
on "API rate limit exceeded for installation" (X-RateLimit-Remaining 0, reset 12:03Z) for an archive its prebuild had
uploaded at 11:22Z, and failed. The producer job's status is still a REST read (a sibling job that is still running,
the handbook's patch case), asked at most once a JOBS_EVERY_SECONDS and never needed to see the archive; a refused one
keeps the last answer. Its tokens go by headroom (cmuxterm-hq docs/handbook/one-app-drained-while-others-idle.md: what is
left divided by the seconds until that bucket resets, floor 60 s), github.token last.
"""

from __future__ import annotations

import argparse
import base64
import concurrent.futures
import hashlib
import errno
import json
import os
import re
import random
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from contextlib import contextmanager
from dataclasses import replace
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
from github_refusal import describe, refusal  # noqa: E402
import gh_http  # noqa: E402
import nightly_prebuild_r2 as r2_http  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

CONSUMER_JOB = "nightly-next-one"
# Every job that takes the app: today's one job, and the signer visit once the publication leaves the signer.
CONSUMER_JOBS = (CONSUMER_JOB, "nightly-next-sign-app")
PREBUILD_JOB = "nightly-next-prebuild"
# The off-signer build (nightly-next-build, on the nightly-only pool). While it is in the run the signer never compiles.
BUILD_JOB = "nightly-next-build"
PRODUCER_JOBS = (BUILD_JOB, PREBUILD_JOB)
HANDOFF_SCHEMA = "cmux-signer-handoff/1"
HANDOFF_FORMAT_GZIP = "gzip-v1"
HANDOFF_FORMAT_ZSTD_FULL = "zstd-full-v1"
HANDOFF_FORMAT_ZSTD_PATCH = "zstd-patch-v1"
VALID_HANDOFF_FORMATS = ("", HANDOFF_FORMAT_GZIP, HANDOFF_FORMAT_ZSTD_FULL, HANDOFF_FORMAT_ZSTD_PATCH)
BASIS_SCHEMA = "cmux-prebuild-basis/1"
# Keep a basis well inside GitHub Actions' 24h artifact retention so cold signers can always fetch it.
BASIS_MAX_AGE_SECONDS = 12 * 60 * 60
BASIS_MAX_ENTRIES = 4
BASIS_MAX_BYTES = 8 * 1024**3
BASIS_MIN_FREE_BYTES = 10 * 1024**3
DELTA_MAX_RATIO = 0.65
DELTA_MAX_RAW_RATIO = 0.50
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
# The LAN cache identity is deliberately separate from app-host product
# receipts. The handoff manifest remains the signer-side source of truth.
NIGHTLY_PRODUCT_CONTRACT = "sha256:" + hashlib.sha256(b"cmux-nightly-prebuilt-app-v1").hexdigest()
ARCHIVE_NAME = "cmux-prebuilt-app.tar.gz"
MANIFEST_NAME = "cmux-prebuilt-app.json"
ARCHIVE_DIGEST_NAME = f"{ARCHIVE_NAME}.sha256"
R2_HANDOFF_PREFIX = "nightly-prebuild/v1"
TAKE_STEP = "Take the prebuilt app"
PRODUCTS = Path("build-universal/Build/Products/Release")
# The unpacked app waits here: the step after "Start Release DerivedData empty" moves it into PRODUCTS, because that step
# clears build-universal.
STAGING = Path("prebuilt-app-staging")
# PATCH (root fix: a start signal from the guest runner instead of a clock): a guest job that has not started this long
# after nightly-next-one reached its take step is not coming; compile here.
# Run 48731609268 (2026-12-11): the prebuild was queued 06:58:17Z for the xl builder label, whose runners were busy, and
# started 07:04:36Z (6.3 min) and finished in 2.3 min; the signer gave up at 90 s and failed nightly-next-one. A compile
# here costs 20+ min and is no faster than waiting for the guest, so wait for a queued guest 10 min.
START_WAIT_SECONDS = 600
# PATCH (root fix: the same): the longest a started prebuild may take before nightly-next-one compiles itself. The
# compile alone is 560 s plus the tui bundle 284 s.
RUN_WAIT_SECONDS = 25 * 60
# A ready app's download budget floor when the signer may still compile. The transfer normally takes seconds (see
# download-run-artifact.py), but compiling here costs about 30 min, so a ready app is downloaded again rather than
# recompiled: a download that failed outright (a reset range, a refused redirect) is tried again within this budget,
# and only one that spent it compiles. Run 48542727643 (2026-12-10): the prebuild was ready, the blob download's
# connection was reset 61 s in, the downloader's own retry was killed at the old 120 s budget, and nightly-next-one
# compiled the same commit for itself.
DOWNLOAD_WAIT_SECONDS = 10 * 60
# A delta basis download ends itself this long before its budget does, so it can note what it has; and the pause after a
# try that failed.
BASIS_SAVE_SECONDS = 5.0
BASIS_PAUSE_SECONDS = 5.0
# When the signer may not compile (the off-signer build, Leo 2026-12-08), a timed-out download fails the nightly, so
# there is no compile to leave time for: the download gets the mandatory artifacts' budget. Run 48486480319's
# nightly-next-one failed at 120 s on an archive its prebuild took 146 s to upload.
SIGN_ONLY_DOWNLOAD_WAIT_SECONDS = 15 * 60
# Both budgets also scale with the archive (CI review, 2026-12-10: "scale the download timeout with the archive's size,
# not a fixed 120 s", and log the bytes and time on a failure): the slack plus the size at the slowest rate still worth
# waiting for, never under the fixed floor. A 712 MB app (run 48486480319) needs 6 MB/s to land in 120 s.
# The floor is the slowest link still faster than compiling: run 48629897618's REST read of a 722 MB hand-off ran at
# 1.2 MB/s, had all 722 MB at the 600 s bound the old 2 MiB/s floor gave it, and nightly-next-one compiled for
# 20+ min instead. Run 48725806355 (2026-12-11): the signer read 703 of 723 MB at 0.8 MB/s and hit the 900 s floor 20 MB short,
# so nightly-next-one failed with a good app in the artifacts and the NIGHTLY fell 77 min behind main. At 0.5 MiB/s a
# 723 MB archive gets about 24 min, still under a 30 min compile.
DOWNLOAD_MIN_BYTES_PER_SECOND = float(os.environ.get("NIGHTLY_PREBUILD_MIN_BYTES_PER_SECOND", str(512 * 1024)))
DOWNLOAD_SLACK_SECONDS = 60
BASIS_KEPT = "basis-kept"  # under --workdir: a cut basis download, for the next try of the same take
# Within that budget a sign-only take downloads again after a download that failed outright (the downloader exited,
# say "range(s) failed after retries" or a refused redirect), since there is no compile to fall back on; a try that
# timed out has spent the budget. In run 48486480319, 3 of the download's 16 ranges were reset at 06:56:00, the
# downloader's range retry needed a fresh blob URL, and one failed try ended the run with a good app in its artifacts.
POLL_SECONDS = 15
# A failed API read (a 5xx, a spent token bucket's 403, a timeout) is asked again until reads have failed this long
# in a row; only then does nightly-next-one compile itself. One failed read used to end the wait at once: run
# 48230210811 (a 403, the bucket spent) and run 48234275559 (one 500) each compiled on the signer for 17 and 22 min
# while their prebuild uploaded its app 10 and 15 min into the wait.
API_ERROR_WAIT_SECONDS = 15 * 60
# With the artifact service answering whether the archive is there, the producer job's status (a REST read) is asked at
# most this often, and every poll while the producer has not started (START_WAIT_SECONDS decides on it).
JOBS_EVERY_SECONDS = 60
# The headroom rule's floor: an hour that resets sooner than this is worth its count over this many seconds.
HEADROOM_FLOOR_SECONDS = 60


# The build-anywhere rule: refs whose builds may be signed (and whose builds alone write the caches trusted builds read).
TRUSTED_REFS = ("refs/heads/nightly-next", "refs/heads/main", "refs/heads/feat-cmux-next")
TRUSTED_REF_PREFIXES = ("refs/heads/rc/",)
# Nothing from a pull request job is in the build's process or tree: a fresh warm-slot clone, an ephemeral VM, or a
# runner that never takes pull request jobs (the nightly-only pool, a signer's compile guest).
CLEAN_ENVS = ("fresh-clone", "ephemeral-vm", "trusted-only-runner")
# The caches the build read are written only by trusted refs' builds (pull request builds read, never write), or none.
CACHE_TRUSTS = ("trusted-writes-only", "off")


def trusted_ref(ref: str) -> bool:
    return ref in TRUSTED_REFS or ref.startswith(TRUSTED_REF_PREFIXES)


def provenance(env) -> dict:
    """Where and from what the build ran, as the producer records it in the manifest."""
    clean = env.get("CMUX_BUILD_CLEAN_ENV", "") or ("ephemeral-vm" if env.get("RUNNER_ENVIRONMENT") == "github-hosted"
                                                    else "unknown")
    cache = env.get("CMUX_CACHE_TRUST", "") or ("off" if env.get("CMUX_CI_FLEET_CACHE_OFF") == "1" else "unknown")
    return {"ref": env.get("GITHUB_REF", ""), "clean_env": clean, "cache_trust": cache}


def provenance_problems(manifest: dict, expected_ref: str) -> list[str]:
    """The build-anywhere rule against a manifest; [] when the signer may sign it."""
    problems = []
    ref = manifest.get("ref", "")
    if not trusted_ref(ref):
        problems.append(f"the build ran for {ref or 'no recorded ref'}, not a trusted ref")
    elif ref != expected_ref:
        problems.append(f"the build ran for {ref}, not this run's {expected_ref or '(unknown)'}")
    if manifest.get("clean_env") not in CLEAN_ENVS:
        problems.append(f"the build's environment is {manifest.get('clean_env') or 'unrecorded'}, not one of "
                        f"{', '.join(CLEAN_ENVS)}")
    if manifest.get("cache_trust") not in CACHE_TRUSTS:
        problems.append(f"the build read caches that are {manifest.get('cache_trust') or 'unrecorded'}, not one of "
                        f"{', '.join(CACHE_TRUSTS)}")
    return problems


def artifact_name(run_id: str) -> str:
    return f"cmux-nightly-prebuilt-app-{run_id}"


Fetch = Callable[[str], dict]


class R2Miss(RuntimeError):
    """The public R2 handoff is absent or could not be downloaded."""


class R2Absent(R2Miss):
    """R2 answered 404: the producer never published this object. Asking again cannot help."""


class R2Refused(OSError):
    """The take found no R2 handoff for a ready prebuild and never reads the GitHub artifact: it fails at once.
    Run 48782874544 (2026-12-11): its producer predated the R2 publish step, each try 404'd, and the take asked R2
    again every 15 s for the whole 24 min download budget before failing."""


def r2_handoff_prefix(repository: str, run_id: str, run_attempt: str | None = None) -> str:
    """The immutable public-cache prefix for one workflow attempt."""
    owner, _, name = repository.partition("/")
    if not owner or not name or not run_id:
        raise R2Miss("the R2 handoff has no repository or run id")
    attempt = run_attempt or os.environ.get("GITHUB_RUN_ATTEMPT", "1") or "1"
    if not attempt.isdigit() or int(attempt) < 1:
        raise R2Miss(f"the R2 handoff has an invalid run attempt {attempt!r}")
    return "/".join((os.environ.get("NIGHTLY_PREBUILD_R2_PREFIX", R2_HANDOFF_PREFIX), owner, name,
                      run_id, attempt))


def r2_publish_missing(env) -> list[str]:
    """The publish inputs that are empty. An endpoint built from an empty account id has the host
    `.r2.cloudflarestorage.com` and counts as empty. Run 48805536335 (2026-12-11): the prebuild ran in the
    ci-routing-agent environment, where the CI_CACHE_R2_* secrets (scoped to ci-cache-writer) expand empty, uploaded
    to https://.r2.cloudflarestorage.com and failed the build before the GitHub artifact and the LAN seed ran."""
    host = urllib.parse.urlsplit(env.get("CI_CACHE_R2_ENDPOINT", "").strip()).hostname or ""
    present = {"AWS_ACCESS_KEY_ID": bool(env.get("AWS_ACCESS_KEY_ID", "").strip()),
               "AWS_SECRET_ACCESS_KEY": bool(env.get("AWS_SECRET_ACCESS_KEY", "").strip()),
               "CI_CACHE_R2_ENDPOINT": bool(host) and not host.startswith(".")}
    return [name for name, ok in present.items() if not ok]


class R2Handoff:
    """Read or publish one run's handoff through the CI-cache R2 public URL."""

    def __init__(self, public_url: str, repository: str, run_id: str, run_attempt: str | None = None):
        self.public_url = public_url.rstrip("/")
        self.prefix = r2_handoff_prefix(repository, run_id, run_attempt)
        self._ready_size: int | None = None

    @classmethod
    def from_env(cls, repository: str, run_id: str, env=None) -> "R2Handoff | None":
        env = os.environ if env is None else env
        public_url = env.get("CI_CACHE_R2_PUBLIC_URL", "").strip()
        if not public_url:
            return None
        try:
            return cls(public_url, repository, run_id, env.get("GITHUB_RUN_ATTEMPT"))
        except R2Miss as error:
            print(f"::warning title=nightly prebuild::R2 handoff disabled ({error})", file=sys.stderr)
            return None

    def url(self, name: str) -> str:
        return f"{self.public_url}/{self.prefix}/{urllib.parse.quote(name, safe='.-_')}"

    def _head(self, name: str) -> int | None:
        request = urllib.request.Request(self.url(name), method="HEAD")
        try:
            headers = r2_http.head(request)
            value = headers.get("Content-Length")
            return int(value) if value and value.isdigit() else 0
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return None
            raise

    def size(self) -> int | None:
        # Readiness already obtained the size for this immutable run/attempt.
        # This is only a download budget hint; the downloaded bytes are still verified.
        return self._ready_size if self._ready_size is not None else self._head(ARCHIVE_NAME)

    def ready(self) -> bool:
        """Require all three immutable objects before the producer is considered ready."""
        self._ready_size = None
        # The producer publishes the manifest last. Avoid probing the other
        # objects while that publication marker is absent.
        if self._head(MANIFEST_NAME) is None or self._head(ARCHIVE_DIGEST_NAME) is None:
            return False
        size = self._head(ARCHIVE_NAME)
        if size is None:
            return False
        # Zero means Content-Length was unknown; allow size() to try again.
        if size > 0:
            self._ready_size = size
        return True

    def _download(self, name: str, destination: Path, timeout: float) -> None:
        request = urllib.request.Request(self.url(name))
        try:
            r2_http.download(request, destination, timeout)
        except urllib.error.HTTPError as error:
            if error.code == 404:
                raise R2Absent(f"R2 has no {name}") from error
            raise
        except (OSError, urllib.error.URLError) as error:
            raise R2Miss(f"R2 could not download {name}: {error}") from error

    def download(self, destination: Path, timeout: float) -> None:
        """Download manifest, digest, and archive into destination concurrently."""
        destination.mkdir(parents=True, exist_ok=True)
        started = time.monotonic()
        names = (MANIFEST_NAME, ARCHIVE_DIGEST_NAME, ARCHIVE_NAME)

        def _fetch_one(name: str) -> None:
            remaining = timeout - (time.monotonic() - started)
            if remaining <= 0:
                raise subprocess.TimeoutExpired(self.url(name), timeout)
            self._download(name, destination / name, remaining)

        with concurrent.futures.ThreadPoolExecutor(max_workers=len(names)) as pool:
            list(pool.map(_fetch_one, names))

    def publish(self, handoff: Path) -> None:
        """Publish the three handoff objects to the CI-cache bucket."""
        endpoint = os.environ.get("CI_CACHE_R2_ENDPOINT", "")
        bucket = os.environ.get("CI_CACHE_R2_BUCKET", "")
        if not endpoint or not bucket:
            raise R2Miss("CI_CACHE_R2_ENDPOINT and CI_CACHE_R2_BUCKET are required to publish the R2 handoff")
        uploader = Path(__file__).with_name("upload-r2-object.py")
        cache_control = "public, max-age=31536000, immutable"
        types = {ARCHIVE_NAME: "application/gzip", ARCHIVE_DIGEST_NAME: "text/plain",
                 MANIFEST_NAME: "application/json"}
        for name in (ARCHIVE_NAME, ARCHIVE_DIGEST_NAME, MANIFEST_NAME):
            path = handoff.parent / name
            if not path.is_file():
                raise R2Miss(f"the handoff has no {path}")
            run_bounded(
                [sys.executable, str(uploader), "--file", str(path), "--endpoint-url", endpoint,
                 "--bucket", bucket, "--key", f"{self.prefix}/{name}", "--cache-control", cache_control,
                 "--content-type", types[name], "--write-once"],
                check=True,
                timeout=max(60, int(os.environ.get("NIGHTLY_PREBUILD_R2_UPLOAD_TIMEOUT", "900"))),
                env=os.environ.copy(),
            )


class QuotaWait(Exception):
    """Every token's hour is spent (or GitHub is down): wait and poll again, never compile on it while time is left.

    Why: run 48218940652 (2026-12-09) compiled on the signer at 03:29Z because github.token answered "API rate limit
    exceeded for installation" (reset 04:02Z). github.token draws on the repository's one installation bucket that
    every workflow run in manaflow-ai/cmux shares, not on a per-run budget; the prebuild it was waiting for finished
    10 min later. Handbook: cmuxterm-hq docs/handbook/own-run-state-read-over-the-shared-rest-bucket.md."""

    def __init__(self, reset_at: float, why: str):
        super().__init__(why)
        self.reset_at = reset_at
        self.why = why


def rate_limited(code: int, headers, body: bytes) -> bool:
    """A spent hour (429, a 403 with Remaining 0) or a secondary limit (a 403 that says "rate limit")."""
    if code == 429:
        return True
    if code != 403:
        return False
    return (headers.get("X-RateLimit-Remaining") == "0") or b"rate limit" in (body or b"").lower()


def reset_at(headers, now: float) -> float:
    """When the refused token may try again: Retry-After, else X-RateLimit-Reset, else a minute."""
    retry_after = (headers.get("Retry-After") or "").strip()
    if retry_after.isdigit():
        return now + max(1, int(retry_after))
    reset = (headers.get("X-RateLimit-Reset") or "").strip()
    if reset.isdigit():
        return max(now + 1, float(reset) + 1)
    return now + 60


# What each token's last answer said of its hour: token -> (calls left, reset epoch). open_json and Tokens record it.
SEEN: dict[str, tuple[int, float]] = {}


def note_hour(token: str, headers) -> None:
    left, reset = (headers or {}).get("X-RateLimit-Remaining"), (headers or {}).get("X-RateLimit-Reset")
    if str(left or "").strip().isdigit() and str(reset or "").strip().isdigit():
        SEEN[token] = (int(left), float(reset))


def headroom(token: str, now: float) -> float | None:
    """Calls left per second until the token's hour resets (floor HEADROOM_FLOOR_SECONDS); None before any reading."""
    seen = SEEN.get(token)
    if seen is None:
        return None
    left, reset = seen
    if reset <= now:
        return None  # the hour has reset since: as good as a fresh token
    return left / max(float(HEADROOM_FLOOR_SECONDS), reset - now)


def open_json(path: str, token: str) -> dict:
    request = urllib.request.Request(
        os.environ.get("GITHUB_API_URL", "https://api.github.com") + path,
        headers={"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json"},
    )
    # One read a poll: the wait loop asks again, so gh_http does not (tries=1, budget_s=0).
    _, body, headers = gh_http.request(request, 30, raise_errors=True, tries=1, budget_s=0)
    note_hour(token, headers)
    return json.loads(body)


class Tokens:
    """The take's REST reads, spread over the CI pool App tokens first (each its own hourly bucket) and github.token
    last. A token refused for a spent hour sits out until its reset; one that cannot read (401, a 403 that is no
    limit) is dropped. When none is left to try, fetch raises QuotaWait with the earliest reset, and makes no call
    until then."""

    def __init__(self, tokens: list[str], opener=open_json, now=time.time, seed: int = 0):
        self.tokens = list(dict.fromkeys(t for t in tokens if t))
        self.opener = opener
        self.now = now
        self.seed = seed
        self.spent_until: dict[str, float] = {}
        self.dead: set[str] = set()
        self.last = "no token"

    @classmethod
    def from_env(cls) -> "Tokens":
        spares = (os.environ.get("GH_TOKEN_SPARES") or "").split()
        job = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
        run = os.environ.get("GITHUB_RUN_ID", "")
        return cls([*[t for t in spares if t != job], job], seed=int(run) if run.isdigit() else 0)

    def order(self, live: list[str]) -> list[str]:
        """The headroom rule (cmuxterm-hq docs/handbook/one-app-drained-while-others-idle.md): the pool tokens in a
        draw weighted by calls left per second until their reset, so concurrent runs spread over every App instead of
        herding onto the best one; before every token has a reading, a rotation by run id. The last token (github.token,
        the repository's shared hour) stays last."""
        if len(live) < 2:
            return live
        last = self.tokens[-1]
        pool = [t for t in live if t != last]
        tail = [last] if last in live else []
        if not pool:
            return tail
        now = self.now()
        rates = [headroom(t, now) for t in pool]
        if None in rates or len(set(rates)) == 1:
            start = self.seed % len(pool)
            return pool[start:] + pool[:start] + tail
        draw, rest, out = random.Random(self.seed + int(now)), list(zip(pool, rates)), []
        while rest:
            pick = draw.choices(range(len(rest)), weights=[max(rate, 1e-9) for _, rate in rest])[0]
            out.append(rest.pop(pick)[0])
        return out + tail

    def _waiting(self) -> QuotaWait | None:
        resets = [self.spent_until[t] for t in self.tokens if t not in self.dead and t in self.spent_until]
        if len(self.dead) == len(self.tokens):
            return None
        return QuotaWait(min(resets) if resets else self.now() + POLL_SECONDS, self.last)

    def __call__(self, path: str) -> dict:
        now = self.now()
        live = self.order([t for t in self.tokens if t not in self.dead and self.spent_until.get(t, 0) <= now])
        for token in live:
            try:
                return self.opener(path, token)
            except urllib.error.HTTPError as error:
                try:
                    body = error.read() or b""
                except Exception:  # noqa: BLE001 - an unreadable body still names the status and headers
                    body = b""
                headers = error.headers or {}
                note_hour(token, headers)
                self.last = f"HTTP {error.code} ({refusal(body, headers)})"
                if rate_limited(error.code, headers, body):
                    self.spent_until[token] = reset_at(headers, self.now())
                elif error.code in (401, 403):
                    self.dead.add(token)  # a pool token that expired or cannot read Actions: the next one tries
                elif error.code >= 500:
                    raise QuotaWait(self.now() + POLL_SECONDS, self.last) from error
                else:
                    raise
            except (urllib.error.URLError, TimeoutError, ConnectionError) as error:
                self.last = describe(error)
                raise QuotaWait(self.now() + POLL_SECONDS, self.last) from error
        waiting = self._waiting()
        if waiting is None:
            raise RuntimeError(f"every token was refused: {self.last}")
        raise waiting


_tokens: Tokens | None = None


def api_fetch(path: str) -> dict:
    """One Tokens for the whole step, so a spent token stays out until its reset across polls."""
    global _tokens
    if _tokens is None:
        _tokens = Tokens.from_env()
    return _tokens(path)


class OwnRun:
    """This run's artifacts over the artifact service download-artifact uses, on the job's runtime token: no REST call,
    so no call on the repository's shared installation hour. A run step has no runtime token; the workflow starts
    take from an actions/github-script step, which hands its environment to this process only."""

    def __init__(self, api):
        self.api = api
        self._listed_size: tuple[str, int] | None = None

    @classmethod
    def from_env(cls, env=None) -> "OwnRun | None":
        env = os.environ if env is None else env
        token, url = env.get("ACTIONS_RUNTIME_TOKEN", ""), env.get("ACTIONS_RESULTS_URL", "")
        if not (token and url):
            return None
        import fetch_run_artifact

        try:
            return cls(fetch_run_artifact.Api(url, token))
        except fetch_run_artifact.Failed as error:
            print(f"::warning title=nightly prebuild::the artifact service is unusable ({error}); reading the run over "
                  "REST", file=sys.stderr)
            return None

    def has(self, name: str) -> bool:
        """The artifact is finalized (listed with a size) and the by-name lookup download-artifact makes finds it
        (run 48125247813: the plain list showed an archive 0.5 s before the filtered lookup did)."""
        import fetch_run_artifact

        self._listed_size = None
        size = int(self.api.listed().get(name, 0))
        if size <= 0:
            return False
        try:
            self.api.artifact(name)
        except fetch_run_artifact.Failed:
            return False
        # Reuse the successful readiness listing only as a transfer budget hint.
        # The actual download still looks up and verifies the artifact.
        self._listed_size = (name, size)
        return True

    def size(self, name: str) -> int:
        if self._listed_size is not None and self._listed_size[0] == name:
            return self._listed_size[1]
        return int(self.api.listed().get(name, 0))


class OwnRunFetch:
    """take's Fetch with the artifact service in front: the archive read never goes to REST; the producer job's status
    (REST, the handbook's patch case) is read at most once a JOBS_EVERY_SECONDS, every poll while the producer has not
    started, and a refused read keeps the last answer. An artifact service that fails falls back to REST for that poll."""

    def __init__(self, fetch: Fetch, own: OwnRun, clock=time.monotonic, every: float = JOBS_EVERY_SECONDS):
        self.fetch, self.own, self.clock, self.every = fetch, own, clock, every
        self.cached: dict | None = None
        self.at = 0.0

    def _settled(self) -> bool:
        if self.cached is None:
            return False
        _, job = producer_job({j.get("name"): j for j in self.cached.get("jobs", [])})
        return job is not None and job.get("status") in ("in_progress", "completed")

    def __call__(self, path: str) -> dict:
        if "/artifacts?name=" in path:
            name = urllib.parse.unquote(path.split("/artifacts?name=", 1)[1].split("&", 1)[0])
            try:
                ready = self.own.has(name)
            except Exception as error:  # noqa: BLE001 - the service failed this poll: REST answers it instead
                print(f"::warning title=nightly prebuild::the artifact service failed ({describe(error)}); asking REST "
                      "this poll", file=sys.stderr)
                return self.fetch(path)
            return {"artifacts": [{"name": name, "expired": False}] if ready else []}
        if "/jobs?" in path:
            now = self.clock()
            if self._settled() and now - self.at < self.every:
                return self.cached
            try:
                self.cached, self.at = self.fetch(path), now
            except Exception as error:  # noqa: BLE001 - QuotaWait included: the archive's own read does not need it
                if self.cached is None:
                    raise
                self.at = now  # a refused read is not asked again each poll: that is what drained the hour
                print(f"::notice title=nightly prebuild::the producer's status read was refused ({describe(error)}); "
                      "keeping its last answer, the archive is still read from the artifact service", file=sys.stderr)
            return self.cached
        return self.fetch(path)


def jobs(fetch: Fetch, repo: str, run_id: str) -> dict[str, dict]:
    data = fetch(f"/repos/{repo}/actions/runs/{run_id}/jobs?per_page=100&filter=latest")
    return {job["name"]: job for job in data.get("jobs", [])}


def consumer_passed_take(job: dict | None) -> bool:
    """nightly-next-one finished its take step (or never will): a prebuild now could only be wasted."""
    if job is None:
        return False
    if job.get("status") == "completed":
        return True
    return any(step.get("name") == TAKE_STEP and step.get("status") == "completed" for step in job.get("steps", []))


def consumer_job(found: dict[str, dict]) -> dict | None:
    for name in CONSUMER_JOBS:
        if found.get(name) is not None and found[name].get("conclusion") != "skipped":
            return found[name]
    return None


def producer_job(found: dict[str, dict]) -> tuple[str, dict | None]:
    """The run's producer: the off-signer build when it runs, else the compile guest (None when neither runs)."""
    for name in PRODUCER_JOBS:
        job = found.get(name)
        if job is not None and job.get("conclusion") != "skipped":
            return name, job
    return "", None


def gate(fetch: Fetch, repo: str, run_id: str) -> str:
    """'skip' when the consumer already passed its take step, else 'go'."""
    try:
        found = jobs(fetch, repo, run_id)
    except Exception as error:  # noqa: BLE001 - PATCH: an unreadable API means build; a wasted compile is cheaper than a lost one
        # Name the refusal (a spent github.token bucket answers 403 even with actions: read), never swallow it.
        print(f"::warning title=nightly prebuild::the jobs read failed, building anyway: {describe(error)}", file=sys.stderr)
        return "go"
    return "skip" if consumer_passed_take(consumer_job(found)) else "go"


def has_artifact(fetch: Fetch, repo: str, run_id: str) -> bool:
    data = fetch(f"/repos/{repo}/actions/runs/{run_id}/artifacts?name={artifact_name(run_id)}")
    return any(a.get("name") == artifact_name(run_id) and not a.get("expired") for a in data.get("artifacts", []))


def decide(fetch: Fetch, repo: str, run_id: str, waited: float, saw_start: bool,
           r2: R2Handoff | None = None) -> tuple[str, bool]:
    """One poll: ('ready'|'wait'|'compile:<why>', saw_start)."""
    try:
        if r2 is not None:
            try:
                if r2.ready():
                    return "ready", saw_start
            except Exception as error:  # noqa: BLE001 - GitHub artifacts remain the fallback for this poll
                print(f"::warning title=nightly prebuild::R2 readiness check failed ({describe(error)}); "
                      "asking GitHub artifacts", file=sys.stderr)
        if has_artifact(fetch, repo, run_id):
            return "ready", saw_start
        _, job = producer_job(jobs(fetch, repo, run_id))
    except QuotaWait as wait:
        # A spent hour or a GitHub outage says nothing about the build: keep waiting for it, to the same bound.
        if waited >= RUN_WAIT_SECONDS:
            return f"compile:the API stayed refused for {int(waited)}s ({wait.why})", saw_start
        return "wait:quota", saw_start
    except Exception as error:  # noqa: BLE001 - take_wait asks again, bounded by API_ERROR_WAIT_SECONDS
        return f"error:the API failed ({describe(error)})", saw_start
    if job is None:
        return "compile:no prebuild job in this run", saw_start
    status = job.get("status")
    if status == "completed":
        return f"compile:the prebuild job ended {job.get('conclusion')} without an archive", saw_start
    started = status == "in_progress"
    if not started and waited >= START_WAIT_SECONDS:
        return f"compile:the prebuild job had not started after {int(waited)}s", saw_start
    if waited >= RUN_WAIT_SECONDS:
        return f"compile:the prebuild did not finish within {RUN_WAIT_SECONDS}s", saw_start
    return "wait", saw_start or started


def take_wait(fetch: Fetch, repo: str, run_id: str, sleep=time.sleep, clock=time.monotonic,
              r2: R2Handoff | None = None) -> tuple[str, str]:
    start = clock()
    last_read = start
    saw_start = False
    told = False
    while True:
        now = clock()
        verdict, saw_start = decide(fetch, repo, run_id, now - start, saw_start, r2)
        if verdict.startswith("error:"):
            why = verdict[len("error:"):]
            if now - last_read >= API_ERROR_WAIT_SECONDS or now - start >= RUN_WAIT_SECONDS:
                return "compile", f"{why}; no read for {int(now - last_read)}s"
            print(f"::warning title=nightly prebuild::{why}; asking again in {POLL_SECONDS}s", file=sys.stderr)
            sleep(POLL_SECONDS)
            continue
        last_read = now
        if verdict == "ready":
            return "ready", ""
        if verdict.startswith("compile:"):
            return "compile", verdict[len("compile:"):]
        if verdict == "wait:quota" and not told:
            told = True
            print("::notice title=nightly prebuild::GitHub refused the handoff read (spent hour or outage); "
                  f"waiting for its reset, at most {RUN_WAIT_SECONDS}s in all, before compiling here")
        sleep(POLL_SECONDS)


def sign_only(fetch: Fetch, repo: str, run_id: str) -> bool:
    """The run has the off-signer build: the signer must not compile (it fails instead). An unreadable API reads as
    sign-only too, since the build job is the default and a signer compile is what Leo ordered away."""
    may_compile = os.environ.get("NIGHTLY_NEXT_BUILD_OFF_SIGNER", "") == "off"
    try:
        name, _ = producer_job(jobs(fetch, repo, run_id))
    except Exception:  # noqa: BLE001
        return not may_compile
    # The off-signer build is the only producer that makes this job sign-only. The prebuild guest is the rollback path
    # where the signer may compile if its hand-off is unavailable.
    return name == BUILD_JOB


def sha256_file(path: Path | str) -> str:
    import hashlib

    with open(path, "rb") as handle:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(handle, "sha256").hexdigest()
        digest = hashlib.sha256()
        buf = bytearray(262144)
        view = memoryview(buf)
        while True:
            n = handle.readinto(buf)
            if not n:
                break
            digest.update(view[:n])
        return digest.hexdigest()


def source_sha() -> str:
    """The build commit this job's checkout holds (NIGHTLY_BUILD_SHA when the workflow passes it)."""
    sha = os.environ.get("NIGHTLY_BUILD_SHA", "").strip()
    if sha:
        return sha
    try:
        return run_bounded(["git", "rev-parse", "HEAD"], check=True, capture_output=True, text=True,
                              timeout=30).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def write_manifest(archive: Path, *, extra: dict | None = None, precomputed_sha256: str | None = None) -> dict:
    digest = precomputed_sha256.lower() if precomputed_sha256 else sha256_file(archive)
    manifest = {
        "schema": HANDOFF_SCHEMA,
        "archive": archive.name,
        "sha256": digest,
        "bytes": archive.stat().st_size,
        "source_sha": source_sha(),
        "run_id": os.environ.get("GITHUB_RUN_ID", ""),
        "run_attempt": os.environ.get("GITHUB_RUN_ATTEMPT", ""),
        "producer_job": os.environ.get("GITHUB_JOB", ""),
        "producer_runner": os.environ.get("RUNNER_NAME", ""),
        **provenance(os.environ),
    }
    if extra:
        manifest.update(extra)
    source, _, key = os.environ.get("CMUX_ARM64_COMPILE_KEY", "").partition(":")
    if source == manifest["source_sha"] and re.fullmatch(r"[0-9a-f]{64}", key):
        manifest["arm64_product_key"] = key
    (archive.parent / MANIFEST_NAME).write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    (archive.parent / f"{archive.name}.sha256").write_text(f"{manifest['sha256']}  {archive.name}\n")
    return manifest


def _format_problems(manifest: dict, max_expanded_bytes: int) -> list[str]:
    problems: list[str] = []
    fmt = manifest.get("format", "")
    if fmt is None:
        fmt = ""
    if not isinstance(fmt, str) or fmt not in VALID_HANDOFF_FORMATS:
        return [f"unknown handoff format {fmt!r}"]
    if fmt == HANDOFF_FORMAT_ZSTD_FULL:
        tar_sha = manifest.get("tar_sha256")
        if tar_sha is not None and (not isinstance(tar_sha, str) or not HEX64_RE.fullmatch(tar_sha)):
            problems.append("invalid tar_sha256")
        tar_bytes = manifest.get("tar_bytes")
        if tar_bytes is not None and (
            type(tar_bytes) is not int or tar_bytes <= 0 or tar_bytes > max_expanded_bytes
        ):
            problems.append("invalid tar_bytes")
    elif fmt == HANDOFF_FORMAT_ZSTD_PATCH:
        target_sha = manifest.get("target_tar_sha256")
        target_bytes = manifest.get("target_tar_bytes")
        if not isinstance(target_sha, str) or not HEX64_RE.fullmatch(target_sha):
            problems.append("invalid target_tar_sha256")
        if type(target_bytes) is not int or target_bytes <= 0 or target_bytes > max_expanded_bytes:
            problems.append("invalid target_tar_bytes")
        basis = manifest.get("basis")
        if not isinstance(basis, dict):
            problems.append("missing basis metadata")
        else:
            if not isinstance(basis.get("tar_sha256"), str) or not HEX64_RE.fullmatch(basis["tar_sha256"]):
                problems.append("invalid basis.tar_sha256")
            if type(basis.get("tar_bytes")) is not int or basis["tar_bytes"] <= 0 or basis["tar_bytes"] > max_expanded_bytes:
                problems.append("invalid basis.tar_bytes")
            if not isinstance(basis.get("archive_sha256"), str) or not HEX64_RE.fullmatch(basis["archive_sha256"]):
                problems.append("invalid basis.archive_sha256")
            if not str(basis.get("run_id", "")).isdigit():
                problems.append("invalid basis.run_id")
            if not isinstance(basis.get("artifact"), str) or not basis["artifact"]:
                problems.append("invalid basis.artifact")
    return problems


def check_handoff(download: Path, run_id: str, expected_source: str, expected_sha: str,
                  expected_ref: str | None = None) -> dict:
    """Raise Miss unless the downloaded archive is the one its manifest, the producer's job output and this job's
    build commit name."""
    import nightly_release_product_reuse as reuse

    path = download / MANIFEST_NAME
    archive = download / ARCHIVE_NAME
    if not path.exists():
        # PATCH (root fix: every producer uploads prebuilt-app-handoff/ whole, then this branch goes): a producer from
        # before the contract uploads the archive alone. Check what can be checked and say so.
        if not archive.is_file():
            raise reuse.reuse.Miss(f"the hand-off has no {ARCHIVE_NAME}")
        actual = sha256_file(archive)
        if expected_sha and actual != expected_sha:
            raise reuse.reuse.Miss(f"the archive's sha256 {actual} is not the producer job's {expected_sha}")
        print(f"::warning title=nightly prebuild::the hand-off has no {MANIFEST_NAME}; sha256 {actual} "
              f"{'matches the producer job output' if expected_sha else 'is unchecked'}, source commit unchecked")
        return {"sha256": actual, "source_sha": "(unrecorded)", "producer_job": "", "producer_runner": ""}
    try:
        manifest = json.loads(path.read_text())
    except (OSError, ValueError) as error:
        raise reuse.reuse.Miss(f"the hand-off's {MANIFEST_NAME} is unreadable ({error})") from error
    problems = []
    if manifest.get("schema") != HANDOFF_SCHEMA:
        problems.append(f"schema {manifest.get('schema')!r} is not {HANDOFF_SCHEMA}")
    if not archive.is_file():
        problems.append(f"no {ARCHIVE_NAME}")
    else:
        actual = sha256_file(archive)
        if actual != manifest.get("sha256"):
            problems.append(f"the archive's sha256 {actual} is not the manifest's {manifest.get('sha256')}")
        if expected_sha and actual != expected_sha:
            problems.append(f"the archive's sha256 {actual} is not the producer job's {expected_sha}")
        if archive.stat().st_size != manifest.get("bytes"):
            problems.append(f"the archive is {archive.stat().st_size} bytes, the manifest says {manifest.get('bytes')}")
    if str(manifest.get("run_id")) != str(run_id):
        problems.append(f"the manifest is for run {manifest.get('run_id')}, not {run_id}")
    if not expected_source or manifest.get("source_sha") != expected_source:
        problems.append(f"the manifest's source {manifest.get('source_sha')!r} is not this build's "
                        f"{expected_source or '(unknown)'}")
    problems += provenance_problems(manifest, os.environ.get("GITHUB_REF", "") if expected_ref is None else expected_ref)
    problems += _format_problems(manifest, reuse.MAX_EXPANDED_BYTES)
    if problems:
        raise reuse.reuse.Miss("the hand-off does not match: " + "; ".join(problems))
    return manifest


# Only the thin NIGHTLY NEXT job hands off its stripped helper. Keep it inside the
# app for all archive codecs and remove the temporary copy before releasing the
# builder's kept tree. The signer still runs its usual injection and signing.
HELPER = Path("nightly-helper/ghostty")
BUNDLED = PRODUCTS / "cmux.app/Contents/Resources/bin/ghostty"


def helper_source() -> str:
    source = os.environ.get("NIGHTLY_HELPER_SOURCE", "")
    if (os.environ.get("GITHUB_REF") == "refs/heads/nightly-next"
            and os.environ.get("NIGHTLY_COMPILE_ARCHS") == "arm64"
            and re.fullmatch("[0-9a-f]{40}", source) and source == source_sha()):
        return source
    return ""


def bundle_link() -> bool:
    return any(p.is_symlink() for p in BUNDLED.parents if PRODUCTS in p.parents)


def helper_digest(path: Path) -> str:
    try:
        if (path.is_symlink() or not path.is_file() or not os.access(path, os.X_OK)
                or not 0 < path.stat().st_size <= 128 * 1024**2):
            return ""
        archs = run_bounded(["/usr/bin/lipo", "-archs", str(path)], check=True, capture_output=True,
                            text=True, timeout=10).stdout.split()
        return sha256_file(path) if archs == ["arm64"] else ""
    except (OSError, subprocess.SubprocessError):
        return ""


@contextmanager
def pack_helper():
    if (os.environ.get("GITHUB_JOB") not in PRODUCER_JOBS or not helper_source()
            or HELPER.parent.is_symlink() or bundle_link()):
        yield ""
        return
    digest = helper_digest(HELPER)
    if not digest:
        yield ""
        return
    try:
        target = BUNDLED.open("xb")
    except OSError:
        # Never overwrite a kept product, or create a missing bundle directory.
        yield ""
        return
    try:
        with target, HELPER.open("rb") as source:
            shutil.copyfileobj(source, target)
        BUNDLED.chmod(0o755)
        if sha256_file(BUNDLED) != digest:
            raise RuntimeError("Ghostty helper changed while packing")
        yield digest
    finally:
        BUNDLED.unlink()


def install_helper() -> None:
    # The handoff already passed take. Require the same run's independent
    # producer outputs too, excluding legacy archives without a source or hash.
    digest = os.environ.get("PREBUILT_HELPER_SHA256", "")
    source = helper_source()
    if (os.environ.get("GITHUB_JOB") != CONSUMER_JOB or not HEX64_RE.fullmatch(digest)
            or not HEX64_RE.fullmatch(os.environ.get("PREBUILT_APP_SHA256", ""))
            or not source or os.environ.get("PREBUILT_APP_SOURCE_SHA") != source
            or bundle_link() or HELPER.parent.is_symlink() or helper_digest(BUNDLED) != digest):
        return
    HELPER.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=HELPER.parent) as tmp:
        candidate = Path(tmp) / "ghostty"
        shutil.copyfile(BUNDLED, candidate)
        if sha256_file(candidate) != digest:
            return
        candidate.chmod(0o755)
        candidate.replace(HELPER)
    with open(os.environ["GITHUB_ENV"], "a") as env:
        env.write("NIGHTLY_LOCAL_HELPER_HIT=true\n")
    print(f"::notice title=nightly prebuild::verified the builder's arm64 Ghostty helper {digest}")



# Only the thin NIGHTLY NEXT job hands off its verified Ghostty license trees (*-licenses
# under $RUNNER_TEMP/source-archive). Carry them temporarily inside the app bundle during
# packing so all archive codecs (gz and zstd --patch-from) transport them, then remove the
# temporary directory on both the builder (finally) and the signer (finally) before signing.
# prepare-inject-ghostty-licenses.sh still independently verifies each tree on the signer.
BUNDLED_LICENSES = PRODUCTS / "cmux.app/Contents/Resources/.cmux-nightly-licenses-handoff"
LICENSES_MAX_FILES = 4096
LICENSES_MAX_BYTES = 64 * 1024**2
LICENSE_DIR_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*-licenses$")


def licenses_source() -> str:
    source = os.environ.get("NIGHTLY_LICENSES_SOURCE", "") or os.environ.get("NIGHTLY_HELPER_SOURCE", "")
    if (os.environ.get("GITHUB_REF") == "refs/heads/nightly-next"
            and os.environ.get("NIGHTLY_COMPILE_ARCHS") == "arm64"
            and re.fullmatch("[0-9a-f]{40}", source) and source == source_sha()):
        return source
    return ""


def licenses_bundle_link() -> bool:
    return any(p.is_symlink() for p in (BUNDLED_LICENSES, *BUNDLED_LICENSES.parents) if PRODUCTS in p.parents or p == BUNDLED_LICENSES)


def _license_tree_names(root: Path) -> list[str]:
    if root.is_symlink() or not root.is_dir():
        return []
    names = sorted(
        entry.name for entry in root.iterdir()
        if not entry.is_symlink() and entry.is_dir() and LICENSE_DIR_RE.fullmatch(entry.name)
    )
    return names if "ghostty-licenses" in names else []


def licenses_digest(root: Path) -> str:
    """Canonical SHA-256 over all *-licenses trees under root; empty string on any invalid entry."""
    try:
        names = _license_tree_names(root)
        if not names:
            return ""
        hasher = hashlib.sha256()
        total_files = 0
        total_bytes = 0
        for tree_name in names:
            tree = root / tree_name
            if tree.is_symlink():
                return ""
            tree_files = 0
            stack: list[tuple[str, str]] = [(os.fspath(tree), f"{tree_name}/")]
            while stack:
                cur_dir, rel_prefix = stack.pop()
                dirs: list[tuple[str, str]] = []
                fnames: list[tuple[str, str, int]] = []
                with os.scandir(cur_dir) as it:
                    for entry in it:
                        if entry.is_symlink():
                            return ""
                        if entry.is_dir(follow_symlinks=False):
                            dirs.append((entry.name, entry.path))
                        elif entry.is_file(follow_symlinks=False):
                            fnames.append((entry.name, entry.path, entry.stat(follow_symlinks=False).st_size))
                        else:
                            return ""
                dirs.sort()
                fnames.sort()
                for fname, fpath, size in fnames:
                    total_files += 1
                    tree_files += 1
                    total_bytes += size
                    if total_files > LICENSES_MAX_FILES or total_bytes > LICENSES_MAX_BYTES:
                        return ""
                    fhash = sha256_file(fpath)
                    hasher.update(f"{rel_prefix}{fname}\0{size}\0{fhash}\n".encode("utf-8"))
                for dname, dpath in reversed(dirs):
                    stack.append((dpath, f"{rel_prefix}{dname}/"))
            if tree_files == 0:
                return ""
        return hasher.hexdigest()
    except OSError:
        return ""


def _copy_license_trees(src_root: Path, dst_root: Path) -> bool:
    names = _license_tree_names(src_root)
    if not names:
        return False
    for name in names:
        shutil.copytree(src_root / name, dst_root / name, symlinks=False)
    return True


@contextmanager
def pack_licenses():
    runner_temp = os.environ.get("RUNNER_TEMP", "").strip()
    if (os.environ.get("GITHUB_JOB") not in PRODUCER_JOBS or not licenses_source()
            or not runner_temp or licenses_bundle_link() or BUNDLED_LICENSES.exists()):
        yield ""
        return
    temp_root = Path(runner_temp)
    if temp_root.is_symlink():
        yield ""
        return
    src_root = temp_root / "source-archive"
    digest = licenses_digest(src_root)
    if not digest or not BUNDLED_LICENSES.parent.is_dir():
        yield ""
        return
    created = False
    try:
        BUNDLED_LICENSES.mkdir(exist_ok=False)
        created = True
        if not _copy_license_trees(src_root, BUNDLED_LICENSES):
            yield ""
            return
        if licenses_digest(BUNDLED_LICENSES) != digest:
            raise RuntimeError("Ghostty license trees changed while packing")
        yield digest
    except OSError:
        yield ""
    finally:
        if created and BUNDLED_LICENSES.exists() and not BUNDLED_LICENSES.is_symlink():
            shutil.rmtree(BUNDLED_LICENSES)


def install_licenses() -> None:
    try:
        digest = os.environ.get("PREBUILT_LICENSES_SHA256", "")
        source = licenses_source()
        runner_temp = os.environ.get("RUNNER_TEMP", "").strip()
        if (os.environ.get("GITHUB_JOB") != CONSUMER_JOB or not HEX64_RE.fullmatch(digest)
                or not HEX64_RE.fullmatch(os.environ.get("PREBUILT_APP_SHA256", ""))
                or not source or os.environ.get("PREBUILT_APP_SOURCE_SHA") != source
                or not runner_temp or Path(runner_temp).is_symlink()
                or licenses_bundle_link() or licenses_digest(BUNDLED_LICENSES) != digest):
            return
        dest_root = Path(runner_temp) / "source-archive"
        if dest_root.is_symlink():
            return
        dest_root.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".licenses-", dir=dest_root) as tmp:
            stage = Path(tmp)
            if not _copy_license_trees(BUNDLED_LICENSES, stage) or licenses_digest(stage) != digest:
                return
            for existing in _license_tree_names(dest_root):
                shutil.rmtree(dest_root / existing)
            for name in _license_tree_names(stage):
                (stage / name).replace(dest_root / name)
        if licenses_digest(dest_root) != digest:
            return
        with open(os.environ["GITHUB_ENV"], "a") as env:
            env.write("NIGHTLY_LOCAL_LICENSES_HIT=true\n")
        print(f"::notice title=nightly prebuild::verified the builder's Ghostty license trees {digest}")
    finally:
        if BUNDLED_LICENSES.exists() and not BUNDLED_LICENSES.is_symlink():
            shutil.rmtree(BUNDLED_LICENSES)


def emit(name: str, value: str) -> None:
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a") as handle:
            handle.write(f"{name}={value}\n")
    print(f"{name}={value}")


def _peer_identity(expected_sha: str, expected_source: str, run_id: str, producer_attempt: str | None = None):
    """Build the cache identity shared by the producer seed and signer fetch."""
    import node_product_cache as cache

    if not re.fullmatch(r"[a-fA-F0-9]{6,64}", expected_source or ""):
        return None
    try:
        artifact_id = int(os.environ.get("PREBUILT_APP_ARTIFACT_ID", "1") or "1")
        producer_run_id = int(run_id)
        producer_attempt = int(producer_attempt or os.environ.get("GITHUB_RUN_ATTEMPT", "1") or "1")
    except ValueError:
        return None
    provider_digest = (os.environ.get("PREBUILT_APP_PROVIDER_DIGEST", "") or expected_sha).removeprefix("sha256:")
    if not re.fullmatch(r"[a-fA-F0-9]{64}", provider_digest):
        provider_digest = expected_sha
    if not re.fullmatch(r"[a-fA-F0-9]{64}", expected_sha):
        return None
    contract = os.environ.get("CMUX_PRODUCT_CONTRACT", NIGHTLY_PRODUCT_CONTRACT).removeprefix("sha256:")
    if not re.fullmatch(r"[a-fA-F0-9]{64}", contract):
        contract = NIGHTLY_PRODUCT_CONTRACT.removeprefix("sha256:")
    return cache.Identity(
        repository=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"),
        artifact_id=artifact_id,
        provider_digest=provider_digest.lower(),
        archive_digest=expected_sha.lower(),
        product_contract=contract.lower(),
        source_revision=expected_source.lower(),
        producer_run_id=producer_run_id,
        producer_run_attempt=producer_attempt,
    )


def _manifest_from_env() -> dict | None:
    encoded = os.environ.get("PREBUILT_APP_MANIFEST", "").strip()
    if not encoded:
        return None
    try:
        padded = encoded + "=" * (-len(encoded) % 4)
        value = json.loads(base64.urlsafe_b64decode(padded).decode("utf-8"))
    except (ValueError, UnicodeDecodeError, json.JSONDecodeError):
        return None
    return value if isinstance(value, dict) else None


def retain_admitted_archive(download: Path, run_id: str, manifest: dict, source_class: str) -> None:
    """Seed the receiver's existing immutable fleet cache after canonical admission.

    The original producer output (not a peer's manifest alone) must name the
    exact bytes. No signed app, secrets or unrelated workspace files enter it.
    Cache publication is best effort; a miss never changes the signer's verdict.
    """
    if os.environ.get("NIGHTLY_PREBUILD_RELAY", "on") == "off":
        return
    expected = os.environ.get("PREBUILT_APP_SHA256", "").strip()
    source = manifest.get("source_sha")
    attempt = str(manifest.get("run_attempt", ""))
    if (not re.fullmatch(r"[a-f0-9]{64}", expected)
            or expected != manifest.get("sha256")
            or not isinstance(source, str) or not re.fullmatch(r"[a-f0-9]{40}", source)
            or str(manifest.get("run_id")) != str(run_id)
            or not attempt.isdecimal() or int(attempt) < 1
            or manifest.get("producer_job") not in PRODUCER_JOBS
            or provenance_problems(manifest, os.environ.get("GITHUB_REF", ""))):
        return
    try:
        import node_product_cache as cache

        identity = _peer_identity(expected, source, run_id, attempt)
        store = cache.configured_store()
        if identity is None or store is None:
            return
        result = cache.seed_nightly(store, identity, download / ARCHIVE_NAME,
                                    budget=cache.budget_bytes(), source_class=source_class)
        print(f"::notice title=nightly prebuild relay::receiver cache {result.get('status', 'unknown')}")
    except (OSError, ValueError, TypeError, KeyError, ImportError) as error:
        print(f"::warning title=nightly prebuild relay::cache unavailable ({type(error).__name__})")


def stage_direct_archive(workdir: Path, run_id: str) -> Path | None:
    """Try the exact local object before the Mac LAN cache, then allow remote fallback."""
    expected_sha = os.environ.get("PREBUILT_APP_SHA256", "").strip()
    manifest = _manifest_from_env()
    expected_source = str((manifest or {}).get("source_sha") or os.environ.get("PREBUILT_APP_SOURCE_SHA", "")).strip()
    if not expected_sha or manifest is None:
        return None
    identity = _peer_identity(expected_sha, expected_source, run_id, str(manifest.get("run_attempt", "")))
    if identity is None:
        return None
    try:
        import peer_product_source as peer
        import node_product_cache as cache

        workdir.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="nightly-peer-", dir=workdir.resolve()) as raw:
            destination = Path(raw) / "peer-product"
            local = False
            if os.environ.get("NIGHTLY_PREBUILD_RELAY", "on") != "off":
                store = cache.configured_existing_store()
                local = cache.materialize_nightly(store, identity, destination)
                if store is not None and not local:
                    # The producer seeds before GitHub assigns a transport ID and ZIP digest.
                    seeded = replace(identity, artifact_id=1, provider_digest=identity.archive_digest)
                    if seeded != identity:
                        seed_destination = Path(raw) / "producer-seed"
                        local = cache.materialize_nightly(store, seeded, seed_destination)
                        if local:
                            destination = seed_destination
            result = {}
            if not local:
                helper = peer.lan_helper()
                if helper is None:
                    helper_path = getattr(peer, "LAN_FETCH_HELPER", None)
                    detail = f"no trusted LAN helper at {helper_path}" if helper_path else "no trusted LAN helper on this runner"
                    # A warning, not a notice, on an owned Mac: there the helper is expected, and without it the
                    # signer silently reads the hand-off from GitHub's artifact service, minutes slower than the LAN.
                    owned = cache.OWNED_RUNNER.fullmatch(os.environ.get("RUNNER_NAME", "").strip())
                    level = "warning" if owned else "notice"
                    fix = (" (install it: glaeda scripts/glaeda-seed-lan helper-install HOST --apply, then fleet-sudo)"
                           if owned else "")
                    print(f"::{level} title=nightly prebuild::direct LAN handoff skipped ({detail}){fix}")
                    return None
                result = peer.lan_fetch_exact(identity, destination, helper)
                if not result.get("hit"):
                    detail = result.get("miss_detail")
                    suffix = f", {detail}" if detail else ""
                    print(f"::notice title=nightly prebuild::direct LAN handoff miss "
                          f"({result.get('lan_status') or 'miss'} in {result.get('lan_seconds', 0)} s{suffix})", flush=True)
                    return None
            source = destination / "app-host-products.tar.gz"
            if not source.is_file():
                return None
            download = Path(tempfile.mkdtemp(prefix="nightly-direct-", dir=workdir.resolve()))
            shutil.move(source, download / ARCHIVE_NAME)
            (download / MANIFEST_NAME).write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
            if local:
                print("::notice title=nightly prebuild::exact node-local handoff hit")
            else:
                print(f"::notice title=nightly prebuild::direct LAN handoff hit from {result.get('lan_peer') or 'peer'} "
                      f"({result.get('bytes_transferred', 0)} bytes in {result.get('lan_seconds', 0)} s)")
            return download
    except (OSError, ValueError, TypeError) as error:
        print(f"::warning title=nightly prebuild::direct LAN handoff unavailable ({type(error).__name__}: {error})",
              file=sys.stderr)
        return None


def download_bound(size: int | None) -> float:
    """Seconds the archive's download may take: DOWNLOAD_WAIT_SECONDS for an unknown size, else scaled with it."""
    if not size:
        return float(DOWNLOAD_WAIT_SECONDS)
    return max(float(DOWNLOAD_WAIT_SECONDS), DOWNLOAD_SLACK_SECONDS + size / DOWNLOAD_MIN_BYTES_PER_SECOND)


def archive_size(own: "OwnRun | None", fetch: Fetch, repo: str, run_id: str,
                 r2: R2Handoff | None = None) -> int | None:
    """The hand-off archive's size: the artifact service's listing (no REST read), else one REST read, else None (the
    bounds fall to their floors). Never waits for a spent hour."""
    if r2 is not None:
        try:
            size = r2.size()
            if size and size > 0:
                return size
        except Exception:  # noqa: BLE001 - GitHub artifact sizing remains the fallback
            pass
    name = artifact_name(run_id)
    if own is not None:
        try:
            size = own.size(name)
            if size > 0:
                return size
        except Exception:  # noqa: BLE001 - the REST read below, or the floor
            pass
    try:
        data = fetch(f"/repos/{repo}/actions/runs/{run_id}/artifacts?name={name}")
    except Exception:  # noqa: BLE001 - a refused or failed read keeps the floor bound
        return None
    sizes = [int(a.get("size_in_bytes") or 0) for a in data.get("artifacts", []) if a.get("name") == name
             and not a.get("expired")]
    return max(sizes) if sizes and max(sizes) > 0 else None


def received_bytes(path: Path) -> int:
    """Bytes a killed download wrote under path. The ranged downloaders preallocate a sparse file, so this counts
    allocated blocks, not the file's length."""
    total = 0
    for item in path.rglob("*"):
        try:
            if item.is_file():
                total += item.stat().st_blocks * 512
        except OSError:
            continue
    return total


def got(error, size: int | None) -> str:
    """What a failed try received: bytes, of how many, in how long, at what rate."""
    if not hasattr(error, "received") or not hasattr(error, "elapsed"):
        return "transfer progress unknown"
    mb = error.received / 1e6
    of = f" of {size / 1e6:.0f}" if size else ""
    secs = getattr(error, "elapsed", 0.0)
    return f"{mb:.0f}{of} MB received in {secs:.0f}s, {mb / secs if secs else 0:.1f} MB/s"


def service_download(run_id: str, download: Path, timeout: float) -> bool:
    """Download the hand-off from the artifact service on the runtime token (fetch_run_artifact.py: ranged, digest
    checked, no REST read); False when there is no runtime token or it failed, and download-run-artifact.py (REST)
    takes over with the same timeout."""
    if not (os.environ.get("ACTIONS_RUNTIME_TOKEN") and os.environ.get("ACTIONS_RESULTS_URL")):
        return False
    try:
        done = run_bounded(
            [sys.executable, str(Path(__file__).with_name("fetch_run_artifact.py")), "--name", artifact_name(run_id),
             "--dest", str(download), "--budget", str(max(30, int(timeout) - 10))],
            check=False, timeout=timeout, env={**os.environ, "TMPDIR": str(download)},
        )
    except subprocess.TimeoutExpired:
        print("::warning title=nightly prebuild::the artifact service download timed out; REST downloads it",
              file=sys.stderr)
        return False
    return done.returncode == 0




def basis_cache_dir(env: dict[str, str] | None = None) -> Path | None:
    """Persistent local directory storing uncompressed deterministic basis tars across runs."""
    source = os.environ if env is None else env
    override = source.get("NIGHTLY_PREBUILD_BASIS_CACHE_DIR")
    if override is not None:
        cleaned = override.strip()
        if not cleaned or cleaned.lower() in ("off", "none", "0"):
            return None
        return Path(cleaned)
    if sys.platform == "darwin":
        return Path.home() / "Library/Caches/cmux-nightly-next/prebuild-basis"
    xdg = source.get("XDG_CACHE_HOME", "").strip()
    base = Path(xdg) if xdg else Path.home() / ".cache"
    return base / "cmux-nightly-next/prebuild-basis"


class BasisCache:
    """Bounded, SHA-256-verified LRU cache of uncompressed deterministic PAX basis tars."""

    def __init__(self, root: Path, *, max_entries: int = BASIS_MAX_ENTRIES,
                 max_bytes: int = BASIS_MAX_BYTES, min_free_bytes: int | None = None):
        self.root = root
        self.max_entries = max(1, max_entries)
        self.max_bytes = max(1, max_bytes)
        if min_free_bytes is None:
            raw_min = os.environ.get("NIGHTLY_PREBUILD_BASIS_MIN_FREE_BYTES", "").strip()
            min_free_bytes = int(raw_min) if raw_min.isdigit() else BASIS_MIN_FREE_BYTES
        self.min_free_bytes = max(0, min_free_bytes)

    @classmethod
    def from_env(cls, env: dict[str, str] | None = None) -> "BasisCache | None":
        root = basis_cache_dir(env)
        return cls(root) if root is not None else None

    def tar_path(self, tar_sha256: str) -> Path:
        return self.root / f"{tar_sha256}.tar"

    def meta_path(self, tar_sha256: str) -> Path:
        return self.root / f"{tar_sha256}.json"

    def evict(self, tar_sha256: str) -> None:
        if not HEX64_RE.fullmatch(tar_sha256 or ""):
            return
        self.tar_path(tar_sha256).unlink(missing_ok=True)
        self.meta_path(tar_sha256).unlink(missing_ok=True)

    def _read_meta(self, tar_sha256: str) -> dict | None:
        mp = self.meta_path(tar_sha256)
        if not mp.is_file() or mp.is_symlink():
            return None
        try:
            meta = json.loads(mp.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return None
        if not isinstance(meta, dict) or meta.get("schema") != BASIS_SCHEMA:
            return None
        if meta.get("tar_sha256") != tar_sha256:
            return None
        return meta

    def get(self, tar_sha256: str, expected_bytes: int | None = None) -> tuple[Path, dict] | None:
        if not HEX64_RE.fullmatch(tar_sha256 or ""):
            return None
        tp = self.tar_path(tar_sha256)
        meta = self._read_meta(tar_sha256)
        if meta is None or not tp.is_file() or tp.is_symlink():
            return None
        try:
            actual_size = tp.stat().st_size
        except OSError:
            return None
        meta_size = meta.get("tar_bytes")
        if (expected_bytes is not None and actual_size != expected_bytes) or (
            isinstance(meta_size, int) and actual_size != meta_size
        ):
            self.evict(tar_sha256)
            return None
        try:
            actual_sha = sha256_file(tp)
        except OSError:
            self.evict(tar_sha256)
            return None
        if actual_sha != tar_sha256:
            print(f"::warning title=nightly prebuild::evicting corrupt cached basis {tar_sha256[:12]} "
                  f"(actual {actual_sha[:12]})", file=sys.stderr)
            self.evict(tar_sha256)
            return None
        try:
            os.utime(self.meta_path(tar_sha256), None)
        except OSError:
            pass
        return tp, meta

    def mark_confirmed(self, tar_sha256: str) -> None:
        meta = self._read_meta(tar_sha256)
        if meta is None or meta.get("confirmed") is True:
            return
        meta["confirmed"] = True
        mp = self.meta_path(tar_sha256)
        partial = mp.with_name(f".{mp.name}.partial.{os.getpid()}")
        try:
            partial.write_text(json.dumps(meta, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            partial.replace(mp)
        except OSError:
            partial.unlink(missing_ok=True)

    def put(self, tar_src: Path, meta: dict, *, move: bool = False) -> Path | None:
        tar_sha = str(meta.get("tar_sha256", "")).lower()
        if not HEX64_RE.fullmatch(tar_sha) or not tar_src.is_file():
            return None
        try:
            self.root.mkdir(parents=True, exist_ok=True)
            size = tar_src.stat().st_size
            free = shutil.disk_usage(self.root).free
            if not move and free - size < self.min_free_bytes:
                return None
            if move and free < self.min_free_bytes:
                return None
            tp = self.tar_path(tar_sha)
            mp = self.meta_path(tar_sha)
            if not tp.is_file():
                partial_tar = tp.with_name(f".{tp.name}.partial.{os.getpid()}")
                try:
                    if move:
                        try:
                            os.replace(tar_src, partial_tar)
                        except OSError as error:
                            if error.errno != errno.EXDEV:
                                raise
                            shutil.copy2(tar_src, partial_tar)
                            tar_src.unlink(missing_ok=True)
                    else:
                        shutil.copy2(tar_src, partial_tar)
                    partial_tar.replace(tp)
                finally:
                    partial_tar.unlink(missing_ok=True)
            elif move:
                tar_src.unlink(missing_ok=True)
            record = {**meta, "schema": BASIS_SCHEMA, "tar_sha256": tar_sha, "tar_bytes": size}
            partial_meta = mp.with_name(f".{mp.name}.partial.{os.getpid()}")
            try:
                partial_meta.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
                partial_meta.replace(mp)
            finally:
                partial_meta.unlink(missing_ok=True)
            self.prune(protect=tar_sha)
            return tp
        except OSError as error:
            print(f"::warning title=nightly prebuild::basis cache write skipped ({error})", file=sys.stderr)
            return None

    def prune(self, *, protect: str = "") -> None:
        if not self.root.is_dir():
            return
        entries: list[tuple[float, int, str]] = []
        for mp in self.root.glob("*.json"):
            if mp.name.startswith("."):
                continue
            sha = mp.stem
            if not HEX64_RE.fullmatch(sha):
                continue
            tp = self.tar_path(sha)
            if not tp.is_file():
                mp.unlink(missing_ok=True)
                continue
            try:
                entries.append((mp.stat().st_mtime, tp.stat().st_size, sha))
            except OSError:
                continue
        entries.sort(reverse=True)
        kept = 0
        total = 0
        for _, size, sha in entries:
            if sha == protect or (kept < self.max_entries and total + size <= self.max_bytes):
                kept += 1
                total += size
            else:
                self.evict(sha)

    def list_candidates(self, repo: str, ref: str, max_age_seconds: float,
                        now: float | None = None) -> list[dict]:
        if not self.root.is_dir():
            return []
        current = time.time() if now is None else now
        candidates: list[dict] = []
        for mp in self.root.glob("*.json"):
            if mp.name.startswith("."):
                continue
            sha = mp.stem
            if not HEX64_RE.fullmatch(sha):
                continue
            meta = self._read_meta(sha)
            if meta is None:
                continue
            if repo and meta.get("repository") and meta.get("repository") != repo:
                continue
            if ref and meta.get("ref") and meta.get("ref") != ref:
                continue
            created = meta.get("created_epoch")
            if not isinstance(created, (int, float)) or current - float(created) > max_age_seconds:
                continue
            if not str(meta.get("run_id", "")).isdigit() or not meta.get("artifact"):
                continue
            if not HEX64_RE.fullmatch(str(meta.get("archive_sha256", ""))):
                continue
            candidates.append(meta)
        candidates.sort(key=lambda item: float(item.get("created_epoch", 0)), reverse=True)
        return candidates


def _pool_tokens_from_env() -> Tokens:
    """Build a Tokens instance preferring CI pool App tokens over the shared github.token bucket."""
    pool_spares = (os.environ.get("CI_POOL_GH_TOKEN_SPARES") or "").split()
    pool_main = (os.environ.get("CI_POOL_GH_TOKEN") or "").strip()
    spares = (os.environ.get("GH_TOKEN_SPARES") or "").split()
    job = (os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or "").strip()
    ordered = [*pool_spares, pool_main, *spares, job]
    run = os.environ.get("GITHUB_RUN_ID", "")
    return Tokens([t for t in ordered if t], seed=int(run) if run.isdigit() else 0)


def _confirm_basis_available(meta: dict, repo: str) -> bool:
    """Confirm a cached basis run's full artifact is fetchable by cold signers (cached once per basis)."""
    if meta.get("confirmed") is True:
        return True
    if os.environ.get("NIGHTLY_PREBUILD_BASIS_TRUST_LOCAL", "").strip() == "1":
        return True
    basis_run_id = str(meta.get("run_id", "")).strip()
    basis_attempt = str(meta.get("run_attempt", "1")).strip() or "1"
    basis_artifact = str(meta.get("artifact", "")).strip()
    if not basis_run_id.isdigit() or not basis_artifact or not repo:
        return False
    # Check public R2 first (zero GitHub API quota).
    public_url = os.environ.get("CI_CACHE_R2_PUBLIC_URL", "").strip()
    if public_url:
        try:
            r2 = R2Handoff(public_url, repo, basis_run_id, basis_attempt)
            if r2.ready():
                return True
        except Exception:  # noqa: BLE001 - fall through to artifact check
            pass
    tokens = _pool_tokens_from_env()
    if not tokens.tokens:
        return False
    try:
        data = tokens(f"/repos/{repo}/actions/runs/{basis_run_id}/artifacts?name={urllib.parse.quote(basis_artifact)}")
    except Exception:  # noqa: BLE001 - safe fallback to full archive on API error
        return False
    return any(
        item.get("name") == basis_artifact and not item.get("expired")
        for item in data.get("artifacts", [])
    )


def _basis_held_by_store(meta: dict) -> bool | None:
    """Whether this host's node product store holds the basis archive, which LAN peers serve by digest.

    None when the host has no store (nothing to tell). A cold signer rebuilds a zstd-patch handoff from the basis
    archive; when the builder's store has evicted it and no peer holds it, the signer falls back to GitHub's artifact
    store, which stalled to the 600 s bound (2026-12-16: basis run 49784878368, "no peer has it" of 11 peers, while
    the builder still kept the basis tar in its BasisCache).
    """
    digest = str(meta.get("archive_sha256", "")).strip().lower()
    if not HEX64_RE.fullmatch(digest):
        return False
    try:
        import node_product_cache as cache

        store = cache.configured_existing_store()
        if store is None:
            return None
        for metadata_path in (store.root / "objects").glob(f"*/*/{cache.METADATA_NAME}"):
            try:
                metadata = json.loads(metadata_path.read_text())
            except (OSError, ValueError):
                continue
            if not isinstance(metadata, dict) or str(metadata.get("object_digest", "")).lower() != digest:
                continue
            obj = metadata_path.with_name(cache.OBJECT_NAME)
            if obj.is_file() and obj.stat().st_size == metadata.get("size"):
                return True
        return False
    except (OSError, ImportError, AttributeError):
        return None


def pack_handoff(products: Path, out: Path, *, cache: BasisCache | None = None) -> dict:
    """Pack unsigned Release products for builder->signer handoff.

    Default behavior (`NIGHTLY_PREBUILD_DELTA=on`, `NIGHTLY_PREBUILD_CODEC=zstd`):
      1. Build an uncompressed deterministic PAX tar (one-pass streaming SHA-256).
      2. If a fresh (<12h), confirmed local basis tar exists and the `zstd --patch-from` delta is
         materially smaller (<65% of basis archive and <50% of raw tar), emit `zstd-patch-v1`.
      3. Otherwise emit a multi-threaded `zstd -3 -T0` full archive (`zstd-full-v1`) and cache its
         deterministic tar locally as the fresh basis for subsequent builds.
      4. If `zstd` is unavailable or `NIGHTLY_PREBUILD_CODEC=gz`, fall back to legacy `.tar.gz`.
    """
    import nightly_release_product_reuse as reuse
    import zstd_bundle_delta as delta_mod

    codec = os.environ.get("NIGHTLY_PREBUILD_CODEC", "zstd").strip().lower()
    if codec == "gz" or reuse._zstd_binary() is None:
        outputs = reuse.pack(products, out)
        if not outputs["archive"]:
            raise RuntimeError(outputs["reason"])
        return write_manifest(out)

    delta_enabled = os.environ.get("NIGHTLY_PREBUILD_DELTA", "on").strip().lower() != "off"
    max_age_raw = os.environ.get("NIGHTLY_PREBUILD_BASIS_MAX_AGE_SECONDS", "").strip()
    max_age = float(max_age_raw) if max_age_raw.isdigit() else float(BASIS_MAX_AGE_SECONDS)
    repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
    ref = os.environ.get("GITHUB_REF", "").strip()
    if cache is None:
        cache = BasisCache.from_env()

    out.parent.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix=".nightly-pack-", dir=out.parent.resolve()) as raw:
        tmp = Path(raw)
        target_tar = tmp / "target.tar"
        target_tar_sha = delta_mod.write_deterministic_tar(products, target_tar)
        target_tar_bytes = target_tar.stat().st_size

        if delta_enabled and cache is not None:
            for meta in cache.list_candidates(repo, ref, max_age):
                basis_sha = str(meta["tar_sha256"])
                verified = cache.get(basis_sha, int(meta["tar_bytes"]))
                if verified is None:
                    continue
                basis_tar, basis_meta = verified
                if not _confirm_basis_available(basis_meta, repo):
                    continue
                if _basis_held_by_store(basis_meta) is False:
                    print(f"::notice title=nightly prebuild::basis run {basis_meta.get('run_id')} is no longer in this "
                          "host's node store, so no LAN peer can serve it; packing a full archive", flush=True)
                    continue
                cache.mark_confirmed(basis_sha)
                delta_tmp = tmp / "delta.zst"
                try:
                    result = delta_mod.create_delta(
                        basis_tar,
                        target_tar,
                        delta_tmp,
                        old_sha256=basis_sha,
                        new_sha256=target_tar_sha,
                    )
                except (delta_mod.DeltaError, OSError) as error:
                    print(f"::warning title=nightly prebuild::zstd --patch-from delta failed ({error}); "
                          "falling back to full zstd archive", file=sys.stderr)
                    break
                basis_archive_bytes = int(basis_meta.get("archive_bytes") or 0)
                too_big = (
                    (basis_archive_bytes > 0 and result.delta_bytes >= int(basis_archive_bytes * DELTA_MAX_RATIO))
                    or result.delta_bytes >= int(target_tar_bytes * DELTA_MAX_RAW_RATIO)
                )
                if too_big:
                    print(f"::notice title=nightly prebuild::zstd delta ({result.delta_bytes / 1e6:.1f} MB) exceeded "
                          f"ratio threshold against basis ({basis_archive_bytes / 1e6:.1f} MB); emitting fresh full zstd basis")
                    break
                delta_tmp.replace(out)
                basis_ref_meta = {
                    "tar_sha256": basis_sha,
                    "tar_bytes": int(basis_meta["tar_bytes"]),
                    "archive_sha256": str(basis_meta["archive_sha256"]),
                    "archive_bytes": basis_archive_bytes,
                    "run_id": str(basis_meta["run_id"]),
                    "run_attempt": str(basis_meta.get("run_attempt") or "1"),
                    "artifact": str(basis_meta["artifact"]),
                    "source_sha": str(basis_meta.get("source_sha") or ""),
                    "contract": str(basis_meta.get("contract") or NIGHTLY_PRODUCT_CONTRACT),
                    "ref": str(basis_meta.get("ref") or ""),
                }
                manifest = write_manifest(
                    out,
                    extra={
                        "format": HANDOFF_FORMAT_ZSTD_PATCH,
                        "target_tar_sha256": target_tar_sha,
                        "target_tar_bytes": target_tar_bytes,
                        "basis": basis_ref_meta,
                    },
                    precomputed_sha256=result.delta_sha256,
                )
                total_elapsed = time.monotonic() - started
                ratio = (basis_archive_bytes / result.delta_bytes) if (basis_archive_bytes and result.delta_bytes) else 0.0
                print(f"::notice title=nightly prebuild::packed zstd --patch-from delta: "
                      f"{result.delta_bytes / 1e6:.2f} MB vs {basis_archive_bytes / 1e6:.2f} MB basis "
                      f"({ratio:.1f}x smaller, basis run {basis_ref_meta['run_id']}) in {total_elapsed:.2f}s")
                return manifest

        zst_bytes, zst_sha = delta_mod.compress_tar_zst(target_tar, out)
        manifest = write_manifest(
            out,
            extra={
                "format": HANDOFF_FORMAT_ZSTD_FULL,
                "tar_sha256": target_tar_sha,
                "tar_bytes": target_tar_bytes,
            },
            precomputed_sha256=zst_sha,
        )
        run_id = str(manifest.get("run_id") or "")
        if cache is not None and run_id.isdigit():
            cache.put(
                target_tar,
                {
                    "tar_sha256": target_tar_sha,
                    "tar_bytes": target_tar_bytes,
                    "archive_sha256": zst_sha,
                    "archive_bytes": zst_bytes,
                    "run_id": run_id,
                    "run_attempt": str(manifest.get("run_attempt") or "1"),
                    "artifact": artifact_name(run_id),
                    "source_sha": str(manifest.get("source_sha") or ""),
                    "contract": NIGHTLY_PRODUCT_CONTRACT,
                    "ref": ref,
                    "repository": repo,
                    "created_epoch": time.time(),
                    "confirmed": False,
                },
                move=True,
            )
        total_elapsed = time.monotonic() - started
        print(f"::notice title=nightly prebuild::packed full zstd archive: "
              f"{zst_bytes / 1e6:.2f} MB (raw tar {target_tar_bytes / 1e6:.2f} MB) in {total_elapsed:.2f}s")
        return manifest


def _extract_basis_tar(basis_archive: Path, out_tar: Path, expected_tar_sha: str, expected_tar_bytes: int) -> None:
    """Decompress a verified full basis archive into an uncompressed deterministic tar and verify SHA-256."""
    import gzip
    import nightly_release_product_reuse as reuse
    import zstd_bundle_delta as delta_mod

    codec = reuse._archive_codec(basis_archive)
    if codec == "zst":
        delta_mod.decompress_tar_zst(
            basis_archive,
            out_tar,
            expected_sha256=expected_tar_sha,
            expected_bytes=expected_tar_bytes,
        )
        return
    if codec == "tar":
        size = basis_archive.stat().st_size
        if size != expected_tar_bytes:
            raise delta_mod.DeltaError(f"basis tar size {size} != expected {expected_tar_bytes}")
        actual = sha256_file(basis_archive)
        if actual != expected_tar_sha:
            raise delta_mod.DeltaError(f"basis tar sha256 {actual} != expected {expected_tar_sha}")
        shutil.copy2(basis_archive, out_tar)
        return
    out_tar.parent.mkdir(parents=True, exist_ok=True)
    partial = out_tar.with_name(f".{out_tar.name}.partial.{os.getpid()}")
    try:
        hasher = hashlib.sha256()
        written = 0
        with gzip.open(basis_archive, "rb") as src, partial.open("wb") as sink:
            while True:
                chunk = src.read(1 << 20)
                if not chunk:
                    break
                written += len(chunk)
                if written > expected_tar_bytes:
                    raise delta_mod.DeltaError(f"basis gzip tar exceeds expected {expected_tar_bytes} bytes")
                hasher.update(chunk)
                sink.write(chunk)
        if written != expected_tar_bytes:
            raise delta_mod.DeltaError(f"basis gzip tar size {written} != expected {expected_tar_bytes}")
        actual = hasher.hexdigest()
        if actual != expected_tar_sha:
            raise delta_mod.DeltaError(f"basis gzip tar sha256 {actual} != expected {expected_tar_sha}")
        partial.replace(out_tar)
    finally:
        partial.unlink(missing_ok=True)


def _fetch_basis_via_peer(basis: dict, dest: Path) -> Path | None:
    """Try node-local cache then LAN peer for the full basis archive (identical SHA-256 verified)."""
    basis_sha = str(basis.get("archive_sha256", "")).strip()
    basis_source = str(basis.get("source_sha", "")).strip()
    basis_run_id = str(basis.get("run_id", "")).strip()
    basis_attempt = str(basis.get("run_attempt", "1")).strip() or "1"
    if not basis_sha or not basis_source or not basis_run_id.isdigit():
        return None
    try:
        import node_product_cache as cache
        import peer_product_source as peer

        contract = str(basis.get("contract") or NIGHTLY_PRODUCT_CONTRACT).removeprefix("sha256:")
        if not HEX64_RE.fullmatch(contract):
            contract = NIGHTLY_PRODUCT_CONTRACT.removeprefix("sha256:")
        identity = cache.Identity(
            repository=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"),
            artifact_id=1,
            provider_digest=basis_sha.lower(),
            archive_digest=basis_sha.lower(),
            product_contract=contract.lower(),
            source_revision=basis_source.lower(),
            producer_run_id=int(basis_run_id),
            producer_run_attempt=int(basis_attempt),
        )
        # Only the parent exists: materialize_nightly and lan_fetch_exact each claim the destination themselves
        # and refuse one that is already there. Creating peer_dir here made every lookup a miss
        # ("destination-occupied"), so each cold signer of a zstd-patch handoff read its basis from GitHub's
        # artifact store, which stalled and failed the signer at 600 s (runs 49819472092, 49827796963, 2026-12-16).
        peer_dir = dest / "peer"
        dest.mkdir(parents=True, exist_ok=True)
        store = cache.configured_existing_store()
        local = store is not None and cache.materialize_nightly(store, identity, peer_dir)
        if not local:
            helper = peer.lan_helper()
            if helper is None:
                print(f"::notice title=nightly prebuild::cold delta basis run {basis_run_id}: no LAN helper", flush=True)
                return None
            result = peer.lan_fetch_exact(identity, peer_dir, helper)
            if not result.get("hit"):
                detail = result.get("miss_detail")
                print(f"::notice title=nightly prebuild::cold delta basis run {basis_run_id} LAN miss "
                      f"({result.get('lan_status') or 'miss'} in {result.get('lan_seconds', 0)} s"
                      f"{', ' + str(detail) if detail else ''})", flush=True)
                return None
        candidate = peer_dir / cache.ARCHIVE_NAME
        if candidate.is_file() and sha256_file(candidate) == basis_sha.lower():
            return candidate
    except (OSError, ValueError, TypeError, ImportError) as error:
        print(f"::warning title=nightly prebuild::cold delta basis LAN lookup failed ({type(error).__name__}: {error})",
              file=sys.stderr, flush=True)
        return None
    return None


def _basis_timeout(basis: dict, keep: Path, operation: str, tries: int) -> None:
    """One receipt per exhausted fetch. No exception text, commands, URLs or artifact names."""
    def identifier(key: str) -> str | None:
        value = str(basis.get(key, ""))
        return value if re.fullmatch(r"[1-9][0-9]{0,19}", value) else None

    # download-run-artifact.py fills one sparse ZIP in its --resume-dir.
    # Count its blocks, never the preallocated length or wire bytes.
    observed = None
    if operation == "github_download":
        try:
            archives = [*keep.glob("artifact.zip")]
            if archives:
                observed = sum(path.stat().st_blocks * 512 for path in archives)
        except OSError:
            pass
    receipt = {"event": "nightly_basis_timeout", "operation": operation, "github_tries": tries,
               "basis_run_id": identifier("run_id"), "basis_run_attempt": identifier("run_attempt"),
               "observed_bytes": observed, "measurement": "staged_zip_allocated_bytes" if tries else None}
    try:
        print(json.dumps(receipt, separators=(",", ":")), file=sys.stderr, flush=True)
    except OSError:
        pass  # Diagnostics cannot change the original timeout.


def _fetch_basis_archive(basis: dict, dest: Path, timeout: float, keep: Path | None = None) -> Path:
    """Fetch a cold signer's full basis archive from LAN peer, R2, or GitHub Actions artifact."""
    import nightly_release_product_reuse as reuse

    expected_sha = str(basis["archive_sha256"]).lower()
    basis_run_id = str(basis["run_id"])
    basis_attempt = str(basis.get("run_attempt") or "1")
    basis_artifact = str(basis["artifact"])
    repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
    started = time.monotonic()
    attempt = 0
    keep = keep if keep is not None else dest / "kept"
    keep.mkdir(parents=True, exist_ok=True)

    def remaining(phase: str) -> float:
        left = timeout - (time.monotonic() - started)
        if left <= 0:
            _basis_timeout(basis, keep, "github_download" if attempt else "basis_budget", attempt)
            raise subprocess.TimeoutExpired(phase, timeout)
        return left

    peer_archive = _fetch_basis_via_peer(basis, dest)
    if peer_archive is not None:
        print(f"::notice title=nightly prebuild::fetched cold delta basis run {basis_run_id} over local/LAN cache")
        return peer_archive

    public_url = os.environ.get("CI_CACHE_R2_PUBLIC_URL", "").strip()
    if public_url and repo:
        try:
            r2 = R2Handoff(public_url, repo, basis_run_id, basis_attempt)
            r2_dir = dest / "r2"
            left = remaining("R2 basis fetch")
            try:
                r2.download(r2_dir, left)
            except subprocess.TimeoutExpired:
                _basis_timeout(basis, keep, "r2_download", 0)
                raise
            candidate = r2_dir / ARCHIVE_NAME
            if candidate.is_file() and sha256_file(candidate) == expected_sha:
                print(f"::notice title=nightly prebuild::fetched cold delta basis run {basis_run_id} from R2")
                return candidate
        except (R2Miss, urllib.error.URLError, OSError):
            pass

    gh_dir = dest / "gh"
    gh_dir.mkdir(parents=True, exist_ok=True)
    dl_env = {**os.environ, "TMPDIR": str(gh_dir)}
    pool_token = (os.environ.get("CI_POOL_GH_TOKEN") or "").strip()
    if pool_token and not dl_env.get("GH_TOKEN"):
        dl_env["GH_TOKEN"] = pool_token
    # The basis is about 650 MB. Each try had 120 s and started from zero, so a line that brought 1.0 to 1.7 GB in 300 s
    # never finished one: 17 failed NIGHTLYs, 12-20..26. Now a try may use the whole budget: the downloader replaces a
    # connection that hangs, ends itself when nothing arrives at all, and leaves what it has in KEEP for the next try,
    # which take_direct's second take reads too.
    while True:
        left = remaining("GitHub basis artifact download")
        attempt += 1
        shutil.rmtree(gh_dir, ignore_errors=True)
        gh_dir.mkdir(parents=True, exist_ok=True)
        try:
            run_bounded(
                [sys.executable, str(Path(__file__).with_name("download-run-artifact.py")),
                 "--name", basis_artifact, "--run-id", basis_run_id, "--out", str(gh_dir),
                 "--resume-dir", str(keep), "--deadline", f"{max(1.0, left - BASIS_SAVE_SECONDS):.0f}"],
                check=True,
                timeout=left,
                env=dl_env,
            )
            break
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as error:
            print(f"::warning title=nightly prebuild::basis download try {attempt} failed "
                  f"({type(error).__name__}); the next one goes on from what arrived", file=sys.stderr)
            time.sleep(max(0.0, min(BASIS_PAUSE_SECONDS, timeout - (time.monotonic() - started))))
    candidate = gh_dir / ARCHIVE_NAME
    if not candidate.is_file():
        raise reuse.reuse.Miss(f"basis artifact {basis_artifact} (run {basis_run_id}) has no {ARCHIVE_NAME}")
    actual = sha256_file(candidate)
    if actual != expected_sha:
        raise reuse.reuse.Miss(
            f"basis artifact {basis_artifact} sha256 {actual} does not match expected {expected_sha}"
        )
    print(f"::notice title=nightly prebuild::fetched cold delta basis run {basis_run_id} from GitHub artifact")
    return candidate


def unpack_verified_handoff(archive: Path, manifest: dict, products: Path, *,
                            workdir: Path | None = None,
                            timeout: float = DOWNLOAD_WAIT_SECONDS,
                            cache: BasisCache | None = None) -> None:
    """Unpack a SHA-256-verified handoff (zstd-patch-v1 delta, zstd-full-v1, or legacy gzip) into products."""
    import nightly_release_product_reuse as reuse

    fmt = manifest.get("format") or ""
    if fmt not in (HANDOFF_FORMAT_ZSTD_FULL, HANDOFF_FORMAT_ZSTD_PATCH):
        reuse.unpack(archive, products)
        return

    import zstd_bundle_delta as delta_mod

    if cache is None:
        cache = BasisCache.from_env()
    scratch_parent = (workdir if workdir is not None else archive.parent).resolve()
    scratch_parent.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()

    if fmt == HANDOFF_FORMAT_ZSTD_FULL:
        expected_tar_sha = manifest.get("tar_sha256")
        expected_tar_bytes = manifest.get("tar_bytes")
        with tempfile.TemporaryDirectory(prefix="nightly-zstd-full-", dir=scratch_parent) as raw:
            raw_tar = Path(raw) / "full.tar"
            try:
                res = delta_mod.decompress_tar_zst(
                    archive,
                    raw_tar,
                    expected_sha256=expected_tar_sha,
                    expected_bytes=expected_tar_bytes,
                )
            except (delta_mod.DeltaError, OSError) as error:
                raise reuse.reuse.Miss(f"decompressing zstd full handoff failed: {error}") from error
            reuse.unpack(raw_tar, products)
            if cache is not None and HEX64_RE.fullmatch(res.output_sha256) and str(manifest.get("run_id", "")).isdigit():
                cache.put(
                    raw_tar,
                    {
                        "tar_sha256": res.output_sha256,
                        "tar_bytes": res.output_bytes,
                        "archive_sha256": str(manifest.get("sha256") or ""),
                        "archive_bytes": int(manifest.get("bytes") or archive.stat().st_size),
                        "run_id": str(manifest["run_id"]),
                        "run_attempt": str(manifest.get("run_attempt") or "1"),
                        "artifact": artifact_name(str(manifest["run_id"])),
                        "source_sha": str(manifest.get("source_sha") or ""),
                        "contract": NIGHTLY_PRODUCT_CONTRACT,
                        "ref": str(manifest.get("ref") or ""),
                        "repository": os.environ.get("GITHUB_REPOSITORY", "").strip(),
                        "created_epoch": time.time(),
                        "confirmed": True,
                    },
                    move=True,
                )
            print(f"::notice title=nightly prebuild::unpacked full zstd handoff "
                  f"({archive.stat().st_size / 1e6:.2f} MB -> {res.output_bytes / 1e6:.2f} MB tar, "
                  f"sha256 verified) in {time.monotonic() - started:.2f}s")
        return

    # HANDOFF_FORMAT_ZSTD_PATCH: reconstruct deterministic tar from basis + delta and verify exact SHA-256.
    problems = _format_problems(manifest, reuse.MAX_EXPANDED_BYTES)
    if problems:
        raise reuse.reuse.Miss("invalid zstd delta manifest: " + "; ".join(problems))
    target_sha = str(manifest["target_tar_sha256"]).lower()
    target_bytes = int(manifest["target_tar_bytes"])
    basis = manifest["basis"]
    basis_sha = str(basis["tar_sha256"]).lower()
    basis_bytes = int(basis["tar_bytes"])

    with tempfile.TemporaryDirectory(prefix="nightly-zstd-patch-", dir=scratch_parent) as raw:
        tmp = Path(raw)
        reconstructed = tmp / "reconstructed.tar"
        basis_source = "local-cache"
        applied = None

        cached = cache.get(basis_sha, basis_bytes) if cache is not None else None
        if cached is not None:
            basis_tar, _ = cached
            try:
                applied = delta_mod.apply_delta(
                    basis_tar,
                    archive,
                    reconstructed,
                    expected_sha256=target_sha,
                    expected_bytes=target_bytes,
                )
            except (delta_mod.DeltaError, OSError) as error:
                print(f"::warning title=nightly prebuild::delta apply failed against local basis {basis_sha[:12]} "
                      f"({error}); evicting and retrying with freshly fetched basis", file=sys.stderr)
                if cache is not None:
                    cache.evict(basis_sha)
                applied = None

        if applied is None:
            basis_source = "fetched"
            fetch_dir = tmp / "basis-fetch"
            fetch_dir.mkdir()
            basis_archive = _fetch_basis_archive(basis, fetch_dir, timeout, scratch_parent / BASIS_KEPT)
            basis_tar = tmp / "basis.tar"
            try:
                _extract_basis_tar(basis_archive, basis_tar, basis_sha, basis_bytes)
                applied = delta_mod.apply_delta(
                    basis_tar,
                    archive,
                    reconstructed,
                    expected_sha256=target_sha,
                    expected_bytes=target_bytes,
                )
            except (delta_mod.DeltaError, OSError) as error:
                raise reuse.reuse.Miss(f"reconstructing zstd delta handoff failed: {error}") from error
            if cache is not None:
                cache.put(
                    basis_tar,
                    {
                        "tar_sha256": basis_sha,
                        "tar_bytes": basis_bytes,
                        "archive_sha256": str(basis["archive_sha256"]).lower(),
                        "archive_bytes": int(basis.get("archive_bytes") or basis_archive.stat().st_size),
                        "run_id": str(basis["run_id"]),
                        "run_attempt": str(basis.get("run_attempt") or "1"),
                        "artifact": str(basis["artifact"]),
                        "source_sha": str(basis.get("source_sha") or ""),
                        "contract": str(basis.get("contract") or NIGHTLY_PRODUCT_CONTRACT),
                        "ref": str(basis.get("ref") or ""),
                        "repository": os.environ.get("GITHUB_REPOSITORY", "").strip(),
                        "created_epoch": time.time(),
                        "confirmed": True,
                    },
                    move=True,
                )

        reuse.unpack(reconstructed, products)
        print(f"::notice title=nightly prebuild::applied zstd --patch-from delta "
              f"({archive.stat().st_size / 1e6:.2f} MB -> {applied.output_bytes / 1e6:.2f} MB tar, "
              f"exact sha256 {applied.output_sha256[:12]} verified, basis={basis_source}) "
              f"in {time.monotonic() - started:.2f}s")


# The artifact service gets this share of the download budget (never under SERVICE_MIN_SECONDS); REST gets the rest.
# Runs 49810287745, 49816207490 and 49824104010 (2026-12-16 13:40Z-15:00Z): the service download stalled at 0 bytes,
# was given the whole 600 s, and left REST none, so the signer failed with a good app in the artifacts and the feed
# went 274 min without a publish (24 h p95 lag 115 min against a 90 min SLO). A stalled service now costs a third.
SERVICE_SHARE = 1 / 3
SERVICE_MIN_SECONDS = 120.0


def service_share(left: float) -> float:
    """The part of LEFT seconds the artifact service download may spend before REST takes over."""
    return min(left, max(SERVICE_MIN_SECONDS, left * SERVICE_SHARE))


def stage_archive(run_id: str, workdir: Path, timeout: float, r2: R2Handoff | None = None,
                  direct: Path | None = None) -> None:
    import nightly_release_product_reuse as reuse

    workdir.mkdir(parents=True, exist_ok=True)
    expected_source = os.environ.get("PREBUILT_APP_SOURCE_SHA", "").strip()
    if direct is None:
        direct = stage_direct_archive(workdir, run_id)
    if direct is not None:
        try:
            expected_source = expected_source or source_sha()
            manifest = check_handoff(direct, run_id, expected_source, os.environ.get("PREBUILT_APP_SHA256", "").strip())
            unpack_verified_handoff(direct / ARCHIVE_NAME, manifest, STAGING, workdir=workdir, timeout=timeout)
            retain_admitted_archive(direct, run_id, manifest, "peer")
            shutil.rmtree(direct, ignore_errors=True)
            print(f"::notice title=nightly prebuild::using the direct handoff for source {manifest['source_sha']}")
            return
        except (OSError, reuse.reuse.Miss) as error:
            print(f"::warning title=nightly prebuild::direct LAN handoff rejected, using GitHub fallback: {error}", file=sys.stderr)
            shutil.rmtree(direct, ignore_errors=True)
    # Own the downloader's temporary files too so a killed downloader cannot leave a partial archive on the signer.
    with tempfile.TemporaryDirectory(dir=workdir.resolve()) as download:
        started = time.monotonic()
        transfer_deadline = started + timeout
        verified_r2 = None

        def remaining(phase: str) -> float:
            left = transfer_deadline - time.monotonic()
            if left <= 0:
                raise subprocess.TimeoutExpired(phase, timeout)
            return left

        try:
            r2_ready = False
            if r2 is not None:
                try:
                    r2.download(Path(download), remaining("R2 handoff"))
                    identity = (source_sha(), os.environ.get("PREBUILT_APP_SHA256", "").strip(),
                                os.environ.get("GITHUB_REF", ""))
                    manifest = check_handoff(Path(download), run_id, *identity)
                    digest = (Path(download) / ARCHIVE_DIGEST_NAME).read_text().split()
                    if not digest or digest[0].lower() != manifest["sha256"].lower():
                        raise R2Miss("the R2 handoff digest does not match its manifest")
                    verified_r2 = (identity, manifest)
                    r2_ready = True
                    print("::notice title=nightly prebuild::using the R2 handoff before GitHub artifacts")
                except (R2Miss, urllib.error.URLError) as error:
                    # nightly-next has no R2 write credential (CI_CACHE_R2_* live in the main-only ci-cache-writer
                    # environment), so its prebuild cannot publish here: run 48793725119's publish step failed
                    # "AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY are required". The GitHub artifact stays the
                    # hand-off until the producer can write R2; refusing it failed run 48782874544's signer.
                    print(f"::warning title=nightly prebuild::R2 handoff unavailable ({describe(error)}); falling back "
                          "to GitHub artifacts", file=sys.stderr)
                    shutil.rmtree(download, ignore_errors=True)
                    Path(download).mkdir()
            if not r2_ready:
                if not service_download(run_id, Path(download), service_share(remaining("artifact service download"))):
                    if os.environ.get("ACTIONS_RUNTIME_TOKEN"):
                        shutil.rmtree(download, ignore_errors=True)
                        Path(download).mkdir()
                    run_bounded(
                        [sys.executable, str(Path(__file__).with_name("download-run-artifact.py")),
                         "--name", artifact_name(run_id), "--out", download],
                        check=True, timeout=remaining("REST artifact download"), env={**os.environ, "TMPDIR": download},
                    )
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as error:
            # What the failed transfer got, before the directory goes: the bytes and the time say slow link or stall.
            error.received = received_bytes(Path(download))  # type: ignore[attr-defined]
            error.elapsed = time.monotonic() - started  # type: ignore[attr-defined]
            raise
        identity = (expected_source or source_sha(), os.environ.get("PREBUILT_APP_SHA256", "").strip(),
                    os.environ.get("GITHUB_REF", ""))
        # The successful R2 download already verified its private directory.
        # Reuse that proof only for identical source, digest and ref expectations.
        if verified_r2 is not None and verified_r2[0] == identity:
            manifest = verified_r2[1]
        else:
            manifest = check_handoff(Path(download), run_id, *identity)
        print(f"::notice title=nightly prebuild::hand-off verified: sha256 {manifest['sha256']}, source "
              f"{manifest['source_sha']}, built by {manifest.get('producer_job')} on {manifest.get('producer_runner')} "
              f"({manifest.get('clean_env', 'unrecorded')}, caches {manifest.get('cache_trust', 'unrecorded')})")
        unpack_verified_handoff(Path(download) / ARCHIVE_NAME, manifest, STAGING,
                                workdir=workdir, timeout=remaining("basis fetch"))
        retain_admitted_archive(Path(download), run_id, manifest, "r2" if r2_ready else "github")


def download_until_verified(run_id: str, workdir: Path, size: int | None = None,
                            floor: float = SIGN_ONLY_DOWNLOAD_WAIT_SECONDS,
                            r2: R2Handoff | None = None) -> tuple[str, str]:
    """Take a ready app: each try gets what is left of the budget (floor, SIGN_ONLY_DOWNLOAD_WAIT_SECONDS for a
    sign-only take and DOWNLOAD_WAIT_SECONDS when the signer may compile, raised by download_bound for a big archive).
    A try that failed outright is tried again; one that timed out spent the budget; a hand-off that fails verification
    (Miss) is never tried again."""
    import nightly_release_product_reuse as reuse

    budget = max(float(floor), download_bound(size))
    end = time.monotonic() + budget
    attempt = 0
    while True:
        attempt += 1
        timeout = budget if attempt == 1 else end - time.monotonic()
        if timeout <= 0:
            return "compile", f"{why}; {attempt - 1} tries used the {budget:.0f}s download budget"
        shutil.rmtree(STAGING, ignore_errors=True)  # a try that died while unpacking leaves no half app behind
        try:
            stage_archive(run_id, workdir, timeout, r2)
            return "ready", ""
        except subprocess.TimeoutExpired as error:
            return "compile", f"downloading the archive timed out after {timeout:.0f}s ({got(error, size)})"
        except reuse.reuse.Miss as miss:
            return "compile", str(miss)
        except R2Refused as error:
            return "compile", str(error)
        except subprocess.CalledProcessError as error:
            why = f"downloading the archive exited {error.returncode} ({got(error, size)})"
        except OSError as error:
            why = str(error)
        print(f"::warning title=nightly prebuild::download try {attempt}: {why}; a ready app is downloaded again, "
              f"not compiled: next try in {POLL_SECONDS}s", file=sys.stderr)
        time.sleep(max(0.0, min(POLL_SECONDS, end - time.monotonic())))


def take_direct(run_id: str, workdir: Path, direct: Path, r2: R2Handoff | None = None) -> tuple[str, str]:
    """Take the LAN copy, each try capped at half the download budget. A try that stalls (a cold delta basis, a
    reset connection) or fails outright is replaced by download_until_verified (a fresh LAN lookup, then R2, then
    GitHub, each bounded, with its own whole budget) instead of going straight to a compile that a sign-only signer
    refuses. Run 49839665616 (2026-12-16): the LAN hit, then 600 s of one basis download, then no app."""
    import nightly_release_product_reuse as reuse

    try:
        stage_archive(run_id, workdir, download_bound(None) / 2, r2=r2, direct=direct)
        return "ready", ""
    except reuse.reuse.Miss as miss:
        return "compile", str(miss)
    except (subprocess.TimeoutExpired, subprocess.CalledProcessError, OSError) as error:
        print(f"::warning title=nightly prebuild::direct LAN take failed ({type(error).__name__}); "
              "taking the app again, bounded", file=sys.stderr, flush=True)
    shutil.rmtree(STAGING, ignore_errors=True)
    return download_until_verified(run_id, workdir, None, DOWNLOAD_WAIT_SECONDS, r2=r2)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="nightly_prebuild.py")
    parser.add_argument("command", choices=("gate", "pack", "publish", "take", "install"))
    parser.add_argument("--out", default=f"prebuilt-app-handoff/{ARCHIVE_NAME}")
    parser.add_argument("--workdir", default="prebuilt-app-download")
    args = parser.parse_args(argv)
    repo, run_id = os.environ.get("GITHUB_REPOSITORY", ""), os.environ.get("GITHUB_RUN_ID", "")
    if args.command == "gate":
        verdict = gate(api_fetch, repo, run_id)
        if verdict == "skip":
            print("::notice title=nightly prebuild::nightly-next-one already compiles this run itself; skipping the prebuild")
            with open(os.environ["GITHUB_ENV"], "a") as handle:
                handle.write("LEFT_SLOT=1\n")
        return 0
    if args.command == "install":
        PRODUCTS.parent.mkdir(parents=True, exist_ok=True)
        if PRODUCTS.exists():
            shutil.rmtree(PRODUCTS)  # a kept build tree leaves dSYMs and package products here: replace it whole, never merge
        try:
            STAGING.rename(PRODUCTS)
        except OSError as error:
            if error.errno != errno.EXDEV:
                raise
            # Xcode may keep build-universal on a cache volume while the checkout is on the runner volume.
            # The staged app is already complete and verified, so copy it across the volume boundary.
            shutil.copytree(STAGING, PRODUCTS, symlinks=True)
            shutil.rmtree(STAGING)
        install_helper()
        install_licenses()
        return 0
    import nightly_release_product_reuse as reuse

    if args.command == "pack":
        try:
            with pack_helper() as digest, pack_licenses() as licenses_sha:
                manifest = pack_handoff(PRODUCTS, Path(args.out))
            if digest:
                emit("helper_sha256", digest)
            if licenses_sha:
                emit("licenses_sha256", licenses_sha)
        except (OSError, RuntimeError) as error:
            print(f"::error title=nightly prebuild::{error}")
            return 1
        emit("sha256", manifest["sha256"])
        emit("source_sha", manifest["source_sha"])
        emit("contract", NIGHTLY_PRODUCT_CONTRACT)
        emit("manifest", base64.urlsafe_b64encode(json.dumps(manifest, sort_keys=True).encode()).decode())
        return 0
    if args.command == "publish":
        missing = r2_publish_missing(os.environ)
        if len(missing) == 3:
            print("::warning title=nightly prebuild R2 publish skipped::this job's environment has no CI_CACHE_R2_* "
                  "secrets; the hand-off goes by the GitHub artifact and the direct LAN seed only", file=sys.stderr)
            return 0
        if not os.environ.get("CI_CACHE_R2_BUCKET", "").strip():
            missing.append("CI_CACHE_R2_BUCKET")
        if missing:
            print(f"::error title=nightly prebuild R2 publish::empty: {', '.join(missing)}; the R2 credentials are "
                  "only partly configured", file=sys.stderr)
            return 1
        r2 = R2Handoff.from_env(repo, run_id)
        if r2 is None:
            print("::error title=nightly prebuild::CI-cache R2 is not configured", file=sys.stderr)
            return 1
        try:
            r2.publish(Path(args.out))
        except (R2Miss, OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            print(f"::error title=nightly prebuild::publishing the R2 handoff failed: {error}", file=sys.stderr)
            return 1
        print(f"::notice title=nightly prebuild::published the archive, manifest, and digest to {r2.prefix}")
        emit("r2_prefix", r2.prefix)
        return 0
    shutil.rmtree(STAGING, ignore_errors=True)  # a cancelled run's leftover would make install's rename fail
    fetch: Fetch = api_fetch
    own = OwnRun.from_env()
    r2 = R2Handoff.from_env(repo, run_id)
    if r2 is not None:
        print(f"::notice title=nightly prebuild::checking the R2 handoff at {r2.prefix} before GitHub artifacts")
    if own is not None:
        fetch = OwnRunFetch(api_fetch, own)
        print("::notice title=nightly prebuild::reading the hand-off from the artifact service on the runtime token "
              f"(no REST read); the producer's status over REST at most once a {JOBS_EVERY_SECONDS}s")
    else:
        print("::warning title=nightly prebuild::no runtime token (start take from an actions/github-script step): "
              "the hand-off is read over REST, on the repository's shared hour", file=sys.stderr)
    # What a cut basis download got, about 650 MB, serves the next try of this take and nothing after it. Dropped before
    # too: a killed run's `finally` never ran.
    kept = Path(args.workdir) / BASIS_KEPT
    shutil.rmtree(kept, ignore_errors=True)
    # The producer seeds the same archive on its Mac before the GitHub upload completes. A LAN hit is authoritative
    # after the manifest check and skips the GitHub API wait entirely. A LAN miss keeps the bounded API wait and the
    # artifact download as the fallback.
    direct = stage_direct_archive(Path(args.workdir), run_id)
    signer_only = None
    try:
        if direct is not None:
            verdict, why = take_direct(run_id, Path(args.workdir), direct, r2)
        else:
            verdict, why = take_wait(fetch, repo, run_id, r2=r2)
        if direct is None and verdict == "ready":
            signer_only = sign_only(fetch, repo, run_id)
            size = archive_size(own, api_fetch, repo, run_id, r2=r2)
            print(f"::notice title=nightly prebuild::the hand-off archive is {size or 'an unknown number of'} bytes; "
                  f"download bound {download_bound(size):.0f}s ({DOWNLOAD_MIN_BYTES_PER_SECOND / 1e6:.1f} MB/s floor)")
            if signer_only:
                verdict, why = download_until_verified(run_id, Path(args.workdir), size, r2=r2)
        if direct is None and verdict == "ready" and not signer_only:
            # A ready archive always gets the whole download budget, even when its prebuild finished at the end of the
            # wait: RUN_WAIT_SECONDS bounds the wait for the prebuild, not the download, and compiling here costs about
            # 30 min where the download costs seconds. Run 48510828754 (2026-12-10): the prebuild uploaded its app 24.5 min
            # into the wait, the download was given the 43 s left of it, timed out, and nightly-next-one compiled for 31 min.
            verdict, why = download_until_verified(run_id, Path(args.workdir), size, DOWNLOAD_WAIT_SECONDS, r2=r2)
    finally:
        shutil.rmtree(kept, ignore_errors=True)
    if verdict == "ready":
        print("::notice title=nightly prebuild::using the app compiled while the previous run signed")
        emit("hit", "true")
        with open(os.environ["GITHUB_ENV"], "a") as handle:
            handle.write("CMUX_PREBUILT_APP=1\n")
    elif signer_only if signer_only is not None else sign_only(fetch, repo, run_id):
        # Leo, 2026-12-08: signer Macs do nothing but sign. vars.NIGHTLY_NEXT_BUILD_OFF_SIGNER=off brings back the
        # signer compile.
        print(f"::error title=nightly prebuild::no verified app from {BUILD_JOB} ({why}); the signer does not compile. "
              f"Rerun the failed jobs, or set vars.NIGHTLY_NEXT_BUILD_OFF_SIGNER=off to compile on the signer.")
        emit("hit", "false")
        return 1
    else:
        print(f"::notice title=nightly prebuild::compiling here: {why}")
        emit("hit", "false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
