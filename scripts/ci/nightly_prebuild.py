#!/usr/bin/env python3
"""Hand run N+1's unsigned Release app from the compile-only guest job to nightly-next-one on the same Mac.

    nightly_prebuild.py gate     the prebuild job: skip itself (LEFT_SLOT=1) when nightly-next-one has already passed its take step
    nightly_prebuild.py pack     the prebuild job: pack build-universal's products into the handoff archive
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
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
from github_refusal import describe, refusal  # noqa: E402
import gh_http  # noqa: E402

CONSUMER_JOB = "nightly-next-one"
# Every job that takes the app: today's one job, and the signer visit once the publication leaves the signer.
CONSUMER_JOBS = (CONSUMER_JOB, "nightly-next-sign-app")
PREBUILD_JOB = "nightly-next-prebuild"
# The off-signer build (nightly-next-build, on the nightly-only pool). While it is in the run the signer never compiles.
BUILD_JOB = "nightly-next-build"
PRODUCER_JOBS = (BUILD_JOB, PREBUILD_JOB)
HANDOFF_SCHEMA = "cmux-signer-handoff/1"
# The LAN cache identity is deliberately separate from app-host product
# receipts. The handoff manifest remains the signer-side source of truth.
NIGHTLY_PRODUCT_CONTRACT = "sha256:" + hashlib.sha256(b"cmux-nightly-prebuilt-app-v1").hexdigest()
ARCHIVE_NAME = "cmux-prebuilt-app.tar.gz"
MANIFEST_NAME = "cmux-prebuilt-app.json"
TAKE_STEP = "Take the prebuilt app"
PRODUCTS = Path("build-universal/Build/Products/Release")
# The unpacked app waits here: the step after "Start Release DerivedData empty" moves it into PRODUCTS, because that step
# clears build-universal.
STAGING = Path("prebuilt-app-staging")
# PATCH (root fix: a start signal from the guest runner instead of a clock): a guest job that has not started this long
# after nightly-next-one reached its take step is not coming; compile here.
START_WAIT_SECONDS = 90
# PATCH (root fix: the same): the longest a started prebuild may take before nightly-next-one compiles itself. The
# compile alone is 560 s plus the tui bundle 284 s.
RUN_WAIT_SECONDS = 25 * 60
# The shared downloader gives mandatory artifacts much longer retries. This optional transfer normally takes seconds
# (see download-run-artifact.py) and must leave time for the signer to compile if it stalls.
DOWNLOAD_WAIT_SECONDS = 120
POLL_SECONDS = 15
# A failed API read (a 5xx, a spent token bucket's 403, a timeout) is asked again until reads have failed this long
# in a row; only then does nightly-next-one compile itself. One failed read used to end the wait at once: run
# 48230210811 (a 403, the bucket spent) and run 48234275559 (one 500) each compiled on the signer for 17 and 22 min
# while their prebuild uploaded its app 10 and 15 min into the wait.
API_ERROR_WAIT_SECONDS = 15 * 60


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


def open_json(path: str, token: str) -> dict:
    request = urllib.request.Request(
        os.environ.get("GITHUB_API_URL", "https://api.github.com") + path,
        headers={"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json"},
    )
    # One read a poll: the wait loop asks again, so gh_http does not (tries=1, budget_s=0).
    return json.loads(gh_http.request(request, 30, raise_errors=True, tries=1, budget_s=0)[1])


class Tokens:
    """The take's REST reads, spread over the CI pool App tokens first (each its own hourly bucket) and github.token
    last. A token refused for a spent hour sits out until its reset; one that cannot read (401, a 403 that is no
    limit) is dropped. When none is left to try, fetch raises QuotaWait with the earliest reset, and makes no call
    until then."""

    def __init__(self, tokens: list[str], opener=open_json, now=time.time):
        self.tokens = list(dict.fromkeys(t for t in tokens if t))
        self.opener = opener
        self.now = now
        self.spent_until: dict[str, float] = {}
        self.dead: set[str] = set()
        self.last = "no token"

    @classmethod
    def from_env(cls) -> "Tokens":
        spares = (os.environ.get("GH_TOKEN_SPARES") or "").split()
        job = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
        return cls([*[t for t in spares if t != job], job])

    def _waiting(self) -> QuotaWait | None:
        resets = [self.spent_until[t] for t in self.tokens if t not in self.dead and t in self.spent_until]
        if len(self.dead) == len(self.tokens):
            return None
        return QuotaWait(min(resets) if resets else self.now() + POLL_SECONDS, self.last)

    def __call__(self, path: str) -> dict:
        now = self.now()
        live = [t for t in self.tokens if t not in self.dead and self.spent_until.get(t, 0) <= now]
        for token in live:
            try:
                return self.opener(path, token)
            except urllib.error.HTTPError as error:
                try:
                    body = error.read() or b""
                except Exception:  # noqa: BLE001 - an unreadable body still names the status and headers
                    body = b""
                headers = error.headers or {}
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


def decide(fetch: Fetch, repo: str, run_id: str, waited: float, saw_start: bool) -> tuple[str, bool]:
    """One poll: ('ready'|'wait'|'compile:<why>', saw_start)."""
    try:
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


def take_wait(fetch: Fetch, repo: str, run_id: str, sleep=time.sleep, clock=time.monotonic) -> tuple[str, str]:
    start = clock()
    last_read = start
    saw_start = False
    told = False
    while True:
        now = clock()
        verdict, saw_start = decide(fetch, repo, run_id, now - start, saw_start)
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
    try:
        name, _ = producer_job(jobs(fetch, repo, run_id))
    except Exception:  # noqa: BLE001
        return os.environ.get("NIGHTLY_NEXT_BUILD_OFF_SIGNER", "") != "off"
    return name == BUILD_JOB


def sha256_file(path: Path) -> str:
    import hashlib

    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def source_sha() -> str:
    """The build commit this job's checkout holds (NIGHTLY_BUILD_SHA when the workflow passes it)."""
    sha = os.environ.get("NIGHTLY_BUILD_SHA", "").strip()
    if sha:
        return sha
    try:
        return subprocess.run(["git", "rev-parse", "HEAD"], check=True, capture_output=True, text=True,
                              timeout=30).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def write_manifest(archive: Path) -> dict:
    manifest = {
        "schema": HANDOFF_SCHEMA,
        "archive": archive.name,
        "sha256": sha256_file(archive),
        "bytes": archive.stat().st_size,
        "source_sha": source_sha(),
        "run_id": os.environ.get("GITHUB_RUN_ID", ""),
        "run_attempt": os.environ.get("GITHUB_RUN_ATTEMPT", ""),
        "producer_job": os.environ.get("GITHUB_JOB", ""),
        "producer_runner": os.environ.get("RUNNER_NAME", ""),
        **provenance(os.environ),
    }
    (archive.parent / MANIFEST_NAME).write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    (archive.parent / f"{archive.name}.sha256").write_text(f"{manifest['sha256']}  {archive.name}\n")
    return manifest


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
    if problems:
        raise reuse.reuse.Miss("the hand-off does not match: " + "; ".join(problems))
    return manifest


def emit(name: str, value: str) -> None:
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a") as handle:
            handle.write(f"{name}={value}\n")
    print(f"{name}={value}")


def _peer_identity(expected_sha: str, expected_source: str, run_id: str):
    """Build the cache identity shared by the producer seed and signer fetch."""
    import node_product_cache as cache

    if not re.fullmatch(r"[a-fA-F0-9]{6,64}", expected_source or ""):
        return None
    try:
        artifact_id = int(os.environ.get("PREBUILT_APP_ARTIFACT_ID", "1") or "1")
        producer_run_id = int(run_id)
        producer_attempt = int(os.environ.get("GITHUB_RUN_ATTEMPT", "1") or "1")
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


def stage_direct_archive(workdir: Path, run_id: str) -> Path | None:
    """Fetch the producer's archive from the Mac LAN cache, when available."""
    expected_sha = os.environ.get("PREBUILT_APP_SHA256", "").strip()
    manifest = _manifest_from_env()
    expected_source = str((manifest or {}).get("source_sha") or os.environ.get("PREBUILT_APP_SOURCE_SHA", "")).strip()
    if not expected_sha or manifest is None:
        return None
    identity = _peer_identity(expected_sha, expected_source, run_id)
    if identity is None:
        return None
    try:
        import peer_product_source as peer

        helper = peer.lan_helper()
        if helper is None:
            return None
        workdir.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="nightly-peer-", dir=workdir.resolve()) as raw:
            destination = Path(raw) / "peer-product"
            result = peer.lan_fetch_exact(identity, destination, helper)
            if not result.get("hit"):
                return None
            source = destination / "app-host-products.tar.gz"
            if not source.is_file():
                return None
            download = Path(tempfile.mkdtemp(prefix="nightly-direct-", dir=workdir.resolve()))
            shutil.move(source, download / ARCHIVE_NAME)
            (download / MANIFEST_NAME).write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
            print(f"::notice title=nightly prebuild::direct LAN handoff hit from {result.get('lan_peer') or 'peer'} "
                  f"({result.get('bytes_transferred', 0)} bytes in {result.get('lan_seconds', 0)} s)")
            return download
    except (OSError, ValueError, TypeError):
        return None


def stage_archive(run_id: str, workdir: Path, timeout: float, direct: Path | None = None) -> None:
    import nightly_release_product_reuse as reuse

    workdir.mkdir(parents=True, exist_ok=True)
    expected_source = os.environ.get("PREBUILT_APP_SOURCE_SHA", "").strip()
    if direct is None:
        direct = stage_direct_archive(workdir, run_id)
    if direct is not None:
        try:
            expected_source = expected_source or source_sha()
            manifest = check_handoff(direct, run_id, expected_source, os.environ.get("PREBUILT_APP_SHA256", "").strip())
            reuse.unpack(direct / ARCHIVE_NAME, STAGING)
            shutil.rmtree(direct, ignore_errors=True)
            print(f"::notice title=nightly prebuild::using the direct LAN handoff for source {manifest['source_sha']}")
            return
        except (OSError, reuse.reuse.Miss) as error:
            print(f"::warning title=nightly prebuild::direct LAN handoff rejected, using GitHub fallback: {error}", file=sys.stderr)
            shutil.rmtree(direct, ignore_errors=True)
    # Own the downloader's temporary files too so a killed downloader cannot leave a partial archive on the signer.
    with tempfile.TemporaryDirectory(dir=workdir.resolve()) as download:
        subprocess.run(
            [sys.executable, str(Path(__file__).with_name("download-run-artifact.py")),
             "--name", artifact_name(run_id), "--out", download],
            check=True, timeout=timeout, env={**os.environ, "TMPDIR": download},
        )
        expected_source = expected_source or source_sha()
        manifest = check_handoff(Path(download), run_id, expected_source, os.environ.get("PREBUILT_APP_SHA256", "").strip())
        print(f"::notice title=nightly prebuild::hand-off verified: sha256 {manifest['sha256']}, source "
              f"{manifest['source_sha']}, built by {manifest.get('producer_job')} on {manifest.get('producer_runner')} "
              f"({manifest.get('clean_env', 'unrecorded')}, caches {manifest.get('cache_trust', 'unrecorded')})")
        reuse.unpack(Path(download) / ARCHIVE_NAME, STAGING)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="nightly_prebuild.py")
    parser.add_argument("command", choices=("gate", "pack", "take", "install"))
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
        STAGING.rename(PRODUCTS)
        return 0
    import nightly_release_product_reuse as reuse

    if args.command == "pack":
        outputs = reuse.pack(PRODUCTS, Path(args.out))
        if not outputs["archive"]:
            print(f"::error title=nightly prebuild::{outputs['reason']}")
            return 1
        manifest = write_manifest(Path(args.out))
        emit("sha256", manifest["sha256"])
        emit("source_sha", manifest["source_sha"])
        emit("contract", NIGHTLY_PRODUCT_CONTRACT)
        emit("manifest", base64.urlsafe_b64encode(json.dumps(manifest, sort_keys=True).encode()).decode())
        return 0
    shutil.rmtree(STAGING, ignore_errors=True)  # a cancelled run's leftover would make install's rename fail
    deadline = time.monotonic() + RUN_WAIT_SECONDS
    # The producer seeds the same archive on its Mac before the GitHub upload
    # completes. A LAN hit is authoritative after the manifest check and skips
    # the GitHub API wait entirely. A LAN miss keeps the bounded API wait and
    # the artifact download as the fallback.
    direct = stage_direct_archive(Path(args.workdir), run_id)
    verdict, why = ("ready", "") if direct is not None else take_wait(api_fetch, repo, run_id)
    if verdict == "ready":
        timeout = min(DOWNLOAD_WAIT_SECONDS, deadline - time.monotonic())
        try:
            if timeout <= 0:
                raise reuse.reuse.Miss("the handoff wait ended before downloading the archive")
            stage_archive(run_id, Path(args.workdir), timeout, direct=direct)
        except subprocess.TimeoutExpired:
            verdict, why = "compile", f"downloading the archive timed out after {timeout:.0f}s"
        except subprocess.CalledProcessError as error:
            verdict, why = "compile", f"downloading the archive exited {error.returncode}"
        except (OSError, reuse.reuse.Miss) as miss:
            verdict, why = "compile", str(miss)
    if verdict == "ready":
        print("::notice title=nightly prebuild::using the app compiled while the previous run signed")
        emit("hit", "true")
        with open(os.environ["GITHUB_ENV"], "a") as handle:
            handle.write("CMUX_PREBUILT_APP=1\n")
    elif sign_only(api_fetch, repo, run_id):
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
