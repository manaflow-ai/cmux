#!/usr/bin/env python3
"""Reserve a Nightly source before occupying a signer, then fence its handoff."""

from __future__ import annotations

import argparse
import concurrent.futures
from dataclasses import asdict, dataclass, replace
import http.client
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid

_STDLIB_BUILD_OPENER = urllib.request.build_opener
_PUBLIC_POOL = None
_PUBLIC_POOL_LOCK = threading.Lock()


def _public_pool():
    global _PUBLIC_POOL
    if _PUBLIC_POOL is None:
        with _PUBLIC_POOL_LOCK:
            if _PUBLIC_POOL is None:
                try:
                    ci_dir = os.path.dirname(os.path.abspath(__file__))
                    if ci_dir not in sys.path:
                        sys.path.insert(0, ci_dir)
                    import deadline_http  # noqa: PLC0415

                    _PUBLIC_POOL = deadline_http.ConnectionPool(max_per_host=4)
                except ImportError:
                    return None
    return _PUBLIC_POOL

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
import r2_cas  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402


# Small JSON handoffs, like r2_cas.lock. One GET per update attempt, never nested retries.
UPDATE_TIMEOUT = 15
UPDATE_DELAYS = (0, 1, 2, 4)
GUARD = Path(__file__).with_name("nightly-next-guard.py")
PUBLIC_API = "https://api.github.com"
PUBLIC_REPO = "manaflow-ai/cmux"
PUBLIC_PATH = f"repos/{PUBLIC_REPO}"
PUBLIC_STATUS_INTERVAL = 300
PUBLIC_MAX_JOB_PAGES = 3
PUBLIC_MAX_RESPONSE_BYTES = 2 * 1024 * 1024
ACTIVE_STATUSES = {"queued", "in_progress", "waiting", "requested", "pending"}
# The signer job of a run: while the reservation is unadopted (job_id None), its end ends the run's claim.
SIGNER_JOB = "nightly-next-one"
CONCLUSIONS = {
    "action_required", "cancelled", "failure", "neutral", "skipped", "stale",
    "startup_failure", "success", "timed_out",
}


class AdmissionError(Exception):
    pass


class Contended(AdmissionError):
    pass


class Duplicate(Contended):
    """Another live run holds this source's reservation: it builds and publishes this source."""


@dataclass(frozen=True)
class Owner:
    run_id: int
    attempt: int
    job_id: int | None = None


def positive_int(value):
    return type(value) is int and value > 0


def github_json(path, *, paginate=False):
    if not os.environ.get("GH_TOKEN"):
        raise AdmissionError("Checking the reservation owner requires GH_TOKEN")
    if paginate:
        # One bounded call per page, never `gh api --paginate` (one unbounded call the gh quota wrapper
        # refuses: tests/test_gh_pages.py). A page shorter than per_page=100 is the last one.
        first = github_json(f"{path}&page=1")
        pages = [first]
        if not isinstance(first, dict) or len(first.get("jobs") or []) < 100:
            return pages
        total = first.get("total_count")
        if isinstance(total, int) and total > 100:
            needed = math.ceil(total / 100)
            if needed > PUBLIC_MAX_JOB_PAGES:
                raise AdmissionError("GitHub owner jobs exceeded the page limit")
            rem_pages = list(range(2, needed + 1))
            if len(rem_pages) > 1:
                with concurrent.futures.ThreadPoolExecutor(max_workers=len(rem_pages)) as pool:
                    rest = list(pool.map(lambda p: github_json(f"{path}&page={p}"), rem_pages))
            else:
                rest = [github_json(f"{path}&page={rem_pages[0]}")]
            pages.extend(rest)
            if len(pages[-1].get("jobs") or []) >= 100 and needed == PUBLIC_MAX_JOB_PAGES:
                raise AdmissionError("GitHub owner jobs exceeded the page limit")
            return pages
        for page in range(2, PUBLIC_MAX_JOB_PAGES + 1):
            payload = github_json(f"{path}&page={page}")
            pages.append(payload)
            if not isinstance(payload, dict) or len(payload.get("jobs") or []) < 100:
                return pages
        raise AdmissionError("GitHub owner jobs exceeded the page limit")
    args = ["gh", "api", path]
    try:
        result = run_bounded(
            args, check=True, capture_output=True, timeout=15,
            env={**os.environ, "GH_BUDGET_WAIT_MAX_SECONDS": "0"},
        )
        return json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise AdmissionError("Cannot read the exact GitHub reservation owner") from error


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def job_token():
    """The job's GitHub token when its step passes one (GH_TOKEN or GITHUB_TOKEN), else ''."""
    for name in ("GH_TOKEN", "GITHUB_TOKEN"):
        value = os.environ.get(name, "").strip()
        if value:
            return value
    return ""


def public_owner_response(path, *, token=None):
    # The job's token, sent only to the fixed api.github.com origin with redirects refused: the anonymous budget is
    # 60 calls an hour per runner IP, shared by every job on the host (2026-12-10: 4 of 60 left during the
    # 3422f101ec28 stall). A token GitHub refuses (401/403) falls back to one anonymous read.
    if token is None:
        token = job_token()
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "nightly-signer-admission"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(f"{PUBLIC_API}/{path}", headers=headers)
    try:
        if urllib.request.build_opener is _STDLIB_BUILD_OPENER:
            pool = _public_pool()
            if pool is not None:
                status, body, resp_headers = pool.request(request, 5, follow_redirects=False)
                if status in (401, 403) and token:
                    return public_owner_response(path, token="")
                if status < 200 or status >= 300:
                    raise AdmissionError(f"Public GitHub owner status returned HTTP {status}")
                if len(body) > PUBLIC_MAX_RESPONSE_BYTES:
                    raise AdmissionError("Public GitHub owner response exceeds its size limit")
                return json.loads(body), (resp_headers.get("Link", "") if resp_headers is not None else "")
        with urllib.request.build_opener(NoRedirect()).open(request, timeout=5) as response:
            body = response.read(PUBLIC_MAX_RESPONSE_BYTES + 1)
            if len(body) > PUBLIC_MAX_RESPONSE_BYTES:
                raise AdmissionError("Public GitHub owner response exceeds its size limit")
            return json.loads(body), response.headers.get("Link", "")
    except urllib.error.HTTPError as error:
        error.close()
        if token and error.code in (401, 403):
            return public_owner_response(path, token="")
        raise AdmissionError(f"Public GitHub owner status returned HTTP {error.code}") from error
    except (OSError, ValueError, http.client.HTTPException) as error:
        raise AdmissionError("Cannot read the exact public GitHub reservation owner") from error


def public_owner_json(path, *, paginate=False, read_page=public_owner_response):
    attempt_path = rf"{PUBLIC_PATH}/actions/runs/[1-9][0-9]*/attempts/[1-9][0-9]*"
    if paginate:
        if not re.fullmatch(attempt_path + r"/jobs\?per_page=100", path):
            raise AdmissionError("Invalid public GitHub owner jobs path")
        pages = []
        for page in range(1, PUBLIC_MAX_JOB_PAGES + 1):
            payload, links = read_page(f"{path}&page={page}")
            pages.append(payload)
            if 'rel="next"' not in links:
                return pages
        raise AdmissionError("Public GitHub owner jobs exceeded the page limit")
    if not re.fullmatch(attempt_path, path):
        raise AdmissionError("Invalid public GitHub owner attempt path")
    payload, _links = read_page(path)
    return payload


def public_terminal(owner):
    try:
        return exact_status(PUBLIC_PATH, PUBLIC_API, owner, read_api=public_owner_json)
    except AdmissionError:
        # A rate limit, broken response, or unknown owner cannot free a key.
        # Keep observing R2 for release and retry this lookup on its own cadence.
        return None


def unadopted_signer_ended(attempt_path, owner, read_api):
    """True when the run that reserved this source (job_id None: its signer never adopted it) has a signer job
    that already ended: refused, failed, cancelled or skipped. The run stays live for minutes after (other jobs, the
    release-unadopted job), but it builds nothing, so the reservation is finished, not building.

    2026-12-10, source 3422f101ec28: owner run 48591556095's signer was refused at 16:55:32 by SIGNING_PACK ("waits
    for this mini to drain") and released only at 16:56:52; run 48597550271's admission at 16:56:07 saw the run live,
    ended as a duplicate, and nobody built the source until 17:38Z. An unreadable jobs list keeps the run's status."""
    try:
        pages = read_api(f"{attempt_path}/jobs?per_page=100", paginate=True)
        signers = [
            job for page in pages for job in page["jobs"]
            if isinstance(job, dict) and job.get("name") == SIGNER_JOB
        ]
    except (AdmissionError, KeyError, TypeError):
        return False
    return (
        len(signers) == 1
        and signers[0].get("run_id") == owner.run_id
        and signers[0].get("status") == "completed"
        and signers[0].get("conclusion") in CONCLUSIONS
    )


def exact_status(repos_path, api_url, owner, *, read_api=github_json):
    attempt_path = f"{repos_path}/actions/runs/{owner.run_id}/attempts/{owner.attempt}"
    if owner.job_id is None:
        entry = read_api(attempt_path)
        if (
            not isinstance(entry, dict)
            or not positive_int(entry.get("id"))
            or entry["id"] != owner.run_id
            or not positive_int(entry.get("run_attempt"))
            or entry["run_attempt"] != owner.attempt
        ):
            raise AdmissionError("GitHub returned a different workflow run attempt")
        if (
            entry.get("status") in ACTIVE_STATUSES and entry.get("conclusion") is None
            and unadopted_signer_ended(attempt_path, owner, read_api)
        ):
            return True
    else:
        # Actions jobs can be pinned to an attempt, and their check URL maps
        # directly to job.check_run_id without assuming equal numeric IDs.
        pages = read_api(f"{attempt_path}/jobs?per_page=100", paginate=True)
        if not isinstance(pages, list) or not pages or any(
            not isinstance(page, dict)
            or not isinstance(page.get("jobs"), list)
            or any(not isinstance(job, dict) for job in page["jobs"])
            for page in pages
        ):
            raise AdmissionError("GitHub returned unreadable jobs for the workflow attempt")
        check_url = f"{api_url}/{repos_path}/check-runs/{owner.job_id}"
        matches = [
            job for page in pages for job in page["jobs"]
            if job.get("check_run_url") == check_url
        ]
        if (
            len(matches) != 1
            or not positive_int(matches[0].get("run_id"))
            or matches[0]["run_id"] != owner.run_id
        ):
            raise AdmissionError("Cannot match the signer check run to its exact workflow attempt")
        entry = matches[0]

    status, conclusion = entry.get("status"), entry.get("conclusion")
    if status == "completed" and isinstance(conclusion, str) and conclusion in CONCLUSIONS:
        return True
    if isinstance(status, str) and status in ACTIVE_STATUSES and conclusion is None:
        return False
    raise AdmissionError("GitHub returned an unrecognized reservation-owner status")


def storage_failure(error):
    # Neither the request URL nor the exception message belongs in a signing job log.
    if isinstance(error, urllib.error.HTTPError):
        return f"HTTP {error.code}"
    if isinstance(error, urllib.error.URLError):
        error = error.reason
    return "timeout" if isinstance(error, TimeoutError) else "transport error"


class Reservation:
    def __init__(self, source, key, *, store=r2_cas):
        self.source = source
        self.key = key
        self.store = store

    def read(self, **options):
        etag, body, _age = self.store.read(self.key, **options)
        if etag is None and body == b"":
            return None, None
        try:
            record = json.loads(body)
            if (
                not etag or not isinstance(record, dict)
                or type(record.get("version")) is not int or record["version"] != 1
                or record.get("source") != self.source
                or not isinstance(record.get("nonce"), str)
                or not re.fullmatch(r"[0-9a-f]{32}", record["nonce"])
            ):
                raise ValueError
            data = record["owner"]
            if data is None:
                return etag, None
            owner = Owner(**data)
            if (
                not positive_int(owner.run_id) or not positive_int(owner.attempt)
                or (owner.job_id is not None and not positive_int(owner.job_id))
            ):
                raise ValueError
            return etag, owner
        except (KeyError, TypeError, ValueError) as error:
            raise AdmissionError("R2 returned an invalid signer reservation") from error

    def write(self, etag, owner, **options):
        body = json.dumps({
            "version": 1,
            "source": self.source,
            "owner": asdict(owner) if owner is not None else None,
            # Every CAS write changes the ETag, including release and reacquire.
            "nonce": uuid.uuid4().hex,
        }).encode()
        return self.store.put(
            self.key, body, etag=etag, cache_control="no-store",
            content_type="application/json", **options,
        )

    def acquire(
        self, owner, *, wait, terminal, status_interval=120,
        clock=time.monotonic, sleep=time.sleep, exit_if_building=False,
    ):
        deadline = clock() + wait
        delay = 5
        owner_status = {}
        first_probe = True
        while True:
            current, owner_terminal = None, None
            try:
                etag, current = self.read()
                if current is not None and replace(current, job_id=None) == owner:
                    return
                # Retained ownership survives queueing, handoff, and any
                # age. Normal release is the fastest signal. After a lost
                # owner, GitHub's exact terminal state permits CAS recovery.
                # A disconnected runner marked terminal may leave orphan
                # compute; publication remains guarded by its separate CAS.
                if current is None:
                    owner_terminal = True
                else:
                    owner_terminal, next_check = owner_status.get(current, (None, 0))
                    if clock() >= next_check and (first_probe or clock() < deadline):
                        owner_terminal = terminal(current)
                        owner_status[current] = (owner_terminal, clock() + status_interval)
                if owner_terminal is True and self.write(etag, owner):
                    return
                if owner_terminal is False and exit_if_building:
                    # Another run builds this same source; waiting for it only holds a runner and the
                    # feed alarm, then finds the source published (2026-12-09: 33 minutes).
                    raise Duplicate(f"Run {current.run_id} attempt {current.attempt} is building this source")
            except Duplicate:
                raise
            except Exception as error:
                if not r2_cas.transient(error):
                    raise
            first_probe = False
            remaining = deadline - clock()
            if remaining <= 0:
                if owner_terminal is False:
                    raise Contended("The exact signer reservation owner is still active")
                if current is not None and owner_terminal is None:
                    raise AdmissionError("Could not verify the exact signer reservation owner")
                raise AdmissionError("Could not resolve a signer reservation CAS conflict or storage failure")
            sleep(min(remaining, delay))
            delay = min(delay * 2, 30)

    def update(self, owner, *, adopt, sleep=time.sleep):
        operation = "adopt" if adopt else "release"
        for attempt, delay in enumerate(UPDATE_DELAYS, 1):
            sleep(delay)
            phase = "GET"
            ambiguous_write = False
            started = time.monotonic()
            try:
                etag, current = self.read(timeout=UPDATE_TIMEOUT, attempts=1)
                if adopt:
                    if current == owner:
                        return
                    if current != replace(owner, job_id=None):
                        raise AdmissionError("The signer cannot adopt this source reservation")
                elif current != owner:
                    return
                phase = "PUT"
                if self.write(etag, owner if adopt else None, timeout=UPDATE_TIMEOUT):
                    return
                reason = "conditional conflict (409/412)"
            except Exception as error:
                if not r2_cas.transient(error):
                    if isinstance(error, urllib.error.HTTPError):
                        raise AdmissionError(f"{operation} {phase} failed ({storage_failure(error)})") from error
                    raise
                ambiguous_write = phase == "PUT"
                reason = storage_failure(error)
            elapsed = time.monotonic() - started
            print(f"Signer reservation: {operation} attempt {attempt}/{len(UPDATE_DELAYS)} "
                  f"failed at {phase} ({reason}), attempt took {elapsed:.2f}s", file=sys.stderr)

        # Even the last conditional PUT may have committed before its reply was lost.
        # Only observe the exact source again. Never write against a replacement owner.
        if ambiguous_write:
            try:
                _, current = self.read(timeout=UPDATE_TIMEOUT, attempts=1)
            except Exception as error:
                if not r2_cas.transient(error):
                    raise
                raise AdmissionError(f"Final reservation GET failed ({storage_failure(error)})") from error
            if adopt and current == owner:
                print("Signer reservation: adoption confirmed by final GET", file=sys.stderr)
                return
            if not adopt and current != owner:
                print("Signer reservation: final GET confirmed this owner no longer holds the lease", file=sys.stderr)
                return
        raise AdmissionError(f"Could not {operation} the source reservation after CAS retries ({phase}: {reason})")


def env_id(name):
    value = os.environ.get(name, "")
    if not re.fullmatch(r"[1-9][0-9]*", value):
        raise AdmissionError(f"Invalid {name}")
    return int(value)


def r2_key(source):
    bucket = os.environ["NIGHTLY_NEXT_R2_BUCKET"]
    key = f"nightly-next/signer-admission/{source}.json"
    try:
        subprocess.run(
            [sys.executable, str(GUARD), "r2-key", bucket, key],
            check=True, capture_output=True,
            env={**os.environ, "NIGHTLY_NEXT_R2_PREFIX": "nightly-next/"},
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise AdmissionError("Cannot validate the source reservation's R2 key") from error
    return key


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    acquire = commands.add_parser("acquire")
    acquire.add_argument("--wait-seconds", type=int, required=True)
    acquire.add_argument("--public-owner-status", action="store_true")
    acquire.add_argument(
        "--exit-if-building", action="store_true",
        help="exit 4 at once when another live run holds this source, instead of waiting for it",
    )
    commands.add_parser("adopt").add_argument("--job-id", type=int, required=True)
    commands.add_parser("release").add_argument("--job-id", type=int)
    args = parser.parse_args()

    try:
        source = os.environ.get("BUILD_SHA", "")
        repo = os.environ.get("GITHUB_REPOSITORY", "")
        api_url = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
        if not re.fullmatch(r"[0-9a-f]{40}", source):
            raise AdmissionError("BUILD_SHA must be the resolved 40-character source SHA")
        if not re.fullmatch(r"[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+", repo):
            raise AdmissionError("Invalid GITHUB_REPOSITORY")
        if not all(os.environ.get(setting) for setting in (
            "R2_ENDPOINT", "NIGHTLY_NEXT_R2_BUCKET", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY",
        )):
            raise AdmissionError("Missing Nightly R2 credentials or configuration")
        os.environ["R2_BUCKET"] = os.environ["NIGHTLY_NEXT_R2_BUCKET"]
        reservation = Reservation(source, r2_key(source))
        run_id, attempt = env_id("GITHUB_RUN_ID"), env_id("GITHUB_RUN_ATTEMPT")
        if args.command == "acquire":
            if args.wait_seconds < 0:
                raise AdmissionError("--wait-seconds must be nonnegative")
            if args.public_owner_status:
                if repo != PUBLIC_REPO:
                    raise AdmissionError("Public owner status is restricted to manaflow-ai/cmux")
                reservation.acquire(
                    Owner(run_id, attempt), wait=args.wait_seconds, terminal=public_terminal,
                    status_interval=PUBLIC_STATUS_INTERVAL, exit_if_building=args.exit_if_building,
                )
            else:
                if args.wait_seconds != 0:
                    raise AdmissionError("Waiting for a signer requires --public-owner-status")
                reservation.acquire(
                    Owner(run_id, attempt), wait=0,
                    terminal=lambda owner: exact_status(f"repos/{repo}", api_url, owner),
                    exit_if_building=args.exit_if_building,
                )
        else:
            if args.job_id is not None and not positive_int(args.job_id):
                raise AdmissionError("--job-id must be positive")
            reservation.update(Owner(run_id, attempt, args.job_id), adopt=args.command == "adopt")
    except Duplicate as error:
        print(f"Signer reservation: {error}", file=sys.stderr)
        return 4
    except Contended as error:
        print(f"Signer reservation: {error}", file=sys.stderr)
        return 3
    except AdmissionError as error:
        print(f"Signer reservation: {error}", file=sys.stderr)
        return 1
    except Exception as error:
        print(f"Signer reservation unavailable ({type(error).__name__})", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
