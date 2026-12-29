#!/usr/bin/env python3
"""Restore one historical nightly-next notes pair without rebuilding a release.

The caller supplies provenance for the original publication and signing artifacts.
An optional local pair must match the archived bytes.  This tool only writes the pair
under ``nightly-next/notes/`` through the existing release uploader.  Every
write is create-only, so a different object is a hard failure.

Unsigned source records are deliberately rejected.  The release owner must
first produce the original signature through the normal signing workflow.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402  (scripts/ci: every call ends by its deadline)

_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)


def _http_get(request: urllib.request.Request, timeout: float) -> bytes:
    fn = deadline_http.request
    if getattr(fn, "__module__", "") == deadline_http.__name__ and getattr(fn, "__name__", "") == "request":
        return _HTTP_POOL.request(request, timeout, follow_redirects=True, raise_errors=True)[1]
    return fn(request, timeout, raise_errors=True)[1]

HERE = Path(__file__).resolve().parent
NOTES = HERE.parent / "cmux-next" / "release-notes.py"
UPLOADER = HERE / "upload-r2-object.py"
BUILD = re.compile(r"^[0-9]+$")
SHA = re.compile(r"^[0-9a-f]{40}$")
CONTENT_PUBLIC_KEY = "AnrDI4vqN4lFGX2IpzeWPZsa/Hk7yQMkVIKppFwAst4="
R2_BUCKET = "cmux-nightly-next"
RELEASE_BRANCH = "nightly-next"
RELEASE_ENVIRONMENT = "release-next"
RELEASE_WORKFLOW = ".github/workflows/nightly.yml"
PUBLIC_FEED_BASE = "https://files-next.cmux.com/nightly-next"
PUBLIC_PULL_RECORD = f"{PUBLIC_FEED_BASE}/next/pulled.json"


def fail(message: str) -> "NoReturn":
    raise SystemExit(f"nightly-notes-restore: {message}")


HEX = re.compile(r"^[0-9a-f]{64}$")
PREFIX = "nightly-next/notes/"


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def load_provenance(path: Path) -> dict:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"invalid provenance {path}: {error}")
    if not isinstance(value, dict):
        fail("provenance must be a JSON object")
    required = ("source_run", "source_attempt", "source_sha", "build", "notes_sha256",
                "signature_sha256", "artifact_run", "artifact_attempt", "artifact_id",
                "artifact_sha256", "artifact_name", "source_record_artifact_id",
                "source_record_artifact_sha256", "source_record_artifact_name")
    missing = [key for key in required if key not in value]
    if missing:
        fail(f"provenance is missing {', '.join(missing)}")
    if not (str(value["source_run"]).isdigit() and str(value["source_attempt"]).isdigit()):
        fail("source_run and source_attempt must be numeric")
    if not SHA.fullmatch(str(value["source_sha"])):
        fail("source_sha must be a 40-character lowercase commit SHA")
    if not BUILD.fullmatch(str(value["build"])):
        fail("build must be numeric")
    expected_build = f"{value['source_run']}{int(value['source_attempt']):02d}"
    if str(value["build"]) != expected_build:
        fail(f"build {value['build']} does not encode source_run/attempt {value['source_run']}/{value['source_attempt']}")
    for key in ("notes_sha256", "signature_sha256"):
        if not HEX.fullmatch(str(value[key])):
            fail(f"{key} must be a 64-character lowercase SHA-256 digest")
    for key in ("artifact_run", "artifact_attempt", "artifact_id", "source_record_artifact_id"):
        if not str(value[key]).isdigit():
            fail(f"{key} must be numeric")
    for key in ("artifact_sha256", "source_record_artifact_sha256"):
        if not HEX.fullmatch(str(value[key])):
            fail(f"{key} must be a 64-character lowercase SHA-256 digest")
    for key in ("artifact_name", "source_record_artifact_name"):
        if not isinstance(value[key], str) or not value[key].strip():
            fail(f"{key} must be a non-empty string")
    return value


def verify(notes: bytes, signature: bytes, name: str, public_key: str) -> None:
    if not notes or not signature:
        fail("both notes JSON and notes JSON.sig are required; unsigned records need release-owner signing")
    # Keep the canonical verifier in release-notes.py so this tool cannot drift
    # from the nightly release gate's Ed25519 contract.
    with tempfile.TemporaryDirectory(prefix="nightly-notes-verify-") as scratch:
        copy = Path(scratch) / name
        sig = Path(str(copy) + ".sig")
        copy.write_bytes(notes)
        sig.write_bytes(signature)
        result = subprocess.run(
            [sys.executable, str(NOTES), "verify", "--public-key", public_key, str(copy)],
            text=True, capture_output=True,
        )
        if result.returncode:
            fail(f"signature verification failed: {result.stderr.strip() or result.stdout.strip()}")


def validate(notes_bytes: bytes, signature_bytes: bytes, provenance: dict, public_key: str) -> None:
    verify(notes_bytes, signature_bytes, f"{provenance['build']}.json", public_key)
    try:
        value = json.loads(notes_bytes.decode("utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"invalid notes JSON: {error}")
    build = str(provenance["build"])
    if not isinstance(value, dict) or str(value.get("build")) != build:
        fail(f"notes build {value.get('build') if isinstance(value, dict) else None} does not match provenance {build}")
    if value.get("head") != provenance["source_sha"]:
        fail("notes head does not match the original source_sha")
    notes_sha256 = digest(notes_bytes)
    signature_sha256 = digest(signature_bytes)
    if provenance["notes_sha256"] != notes_sha256:
        fail(f"notes SHA-256 {notes_sha256} does not match provenance {provenance['notes_sha256']}")
    if provenance["signature_sha256"] != signature_sha256:
        fail(f"signature SHA-256 {signature_sha256} does not match provenance {provenance['signature_sha256']}")


def verify_withdrawal_status(build: str) -> None:
    """Read the protected feed's pulled record, which is the withdrawal authority."""
    url = PUBLIC_PULL_RECORD
    if os.environ.get("GITHUB_ACTIONS") != "true":
        # Tests and offline dry-runs may point at a local fixture. Production
        # always uses the fixed public record above.
        url = os.environ.get("NIGHTLY_NEXT_PULLED_URL", url)
    try:
        request = urllib.request.Request(url, headers={"User-Agent": "cmux-nightly-notes-restore/1"})
        raw = _http_get(request, 20)
        value = json.loads(raw)
    except urllib.error.HTTPError as error:
        fail(f"withdrawal record read failed for {url}: HTTP {error.code}")
    except (OSError, json.JSONDecodeError) as error:
        fail(f"withdrawal record read failed for {url}: {error}")
    if not isinstance(value, list):
        fail(f"withdrawal record at {url} is not a JSON list")
    for index, entry in enumerate(value):
        if not isinstance(entry, dict) or not str(entry.get("build", "")).isdigit() \
                or not str(entry.get("serve", "")).isdigit() \
                or not isinstance(entry.get("reason"), str) or not entry["reason"].strip() \
                or not isinstance(entry.get("pulledAt"), str) or not entry["pulledAt"].strip():
            fail(f"withdrawal record at {url} has malformed entry {index}")
    if any(str(entry["build"]) == build for entry in value):
        fail(f"build {build} is withdrawn in the protected pulled.json record")


def _gh_json(path: str) -> dict:
    result = subprocess.run(["gh", "api", path], check=False, capture_output=True, text=True)
    if result.returncode:
        fail(f"GitHub source record read failed for {path}: {result.stderr.strip() or result.stdout.strip()}")
    try:
        value = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        fail(f"GitHub source record for {path} was not JSON: {error}")
    if not isinstance(value, dict):
        fail(f"GitHub source record for {path} was not an object")
    return value


def _download_artifact(repository: str, artifact_id: str, expected_sha256: str) -> bytes:
    result = subprocess.run(
        ["gh", "api", f"repos/{repository}/actions/artifacts/{artifact_id}/zip"],
        check=False, capture_output=True,
    )
    if result.returncode:
        fail(f"source artifact download failed: {result.stderr.decode(errors='replace').strip()}")
    if digest(result.stdout) != expected_sha256:
        fail("downloaded source artifact bytes do not match the trusted artifact digest")
    return result.stdout


def _check_artifact_metadata(artifact: dict, *, artifact_id: str, expected_name: str,
                             expected_sha256: str, expected_run: str, expected_sha: str) -> None:
    if artifact.get("digest") != f"sha256:{expected_sha256}":
        fail(f"artifact metadata digest {artifact.get('digest')} does not match provenance sha256:{expected_sha256}")
    if artifact.get("expired") is True or artifact.get("name") != expected_name:
        fail("source artifact is expired or has the wrong name")
    if str(artifact.get("id")) != artifact_id:
        fail("source artifact metadata has the wrong id")
    workflow_run = artifact.get("workflow_run") or {}
    if str(workflow_run.get("id")) != expected_run or workflow_run.get("head_sha") != expected_sha:
        fail("source artifact is not attached to the recorded artifact run and source SHA")


def verified_artifact_pair(provenance: dict) -> tuple[bytes, bytes]:
    """Read the signed pair from the verified original artifact."""
    required = ("artifact_run", "artifact_attempt", "artifact_id", "artifact_sha256", "artifact_name")
    missing = [key for key in required if key not in provenance]
    if missing:
        fail(f"production provenance is missing {', '.join(missing)}")
    artifact_run = str(provenance["artifact_run"])
    artifact_attempt = str(provenance["artifact_attempt"])
    artifact_id = str(provenance["artifact_id"])
    source_record_artifact_id = str(provenance["source_record_artifact_id"])
    if not artifact_run.isdigit() or not artifact_attempt.isdigit() or not artifact_id.isdigit() \
            or not source_record_artifact_id.isdigit() \
            or not HEX.fullmatch(str(provenance["artifact_sha256"])) \
            or not HEX.fullmatch(str(provenance["source_record_artifact_sha256"])):
        fail("artifact provenance must identify both the signed notes and publication record digests")
    repository = os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux")
    run_path = f"repos/{repository}/actions/runs/{provenance['source_run']}/attempts/{provenance['source_attempt']}"
    tail_path = f"repos/{repository}/actions/runs/{artifact_run}/attempts/{artifact_attempt}"

    def _safe_gh_json(path: str) -> tuple[dict | None, SystemExit | None]:
        try:
            return _gh_json(path), None
        except SystemExit as exc:
            return None, exc

    def _unwrap(pair: tuple[dict | None, SystemExit | None]) -> dict:
        value, err = pair
        if err is not None:
            raise err
        assert value is not None
        return value

    meta_paths = (
        run_path,
        f"{run_path}/jobs?per_page=100",
        f"repos/{repository}/actions/artifacts/{source_record_artifact_id}",
        tail_path,
        f"{tail_path}/jobs?per_page=100",
        f"repos/{repository}/actions/artifacts/{artifact_id}",
    )
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(meta_paths)) as pool:
        meta_results = list(pool.map(_safe_gh_json, meta_paths))

    run = _unwrap(meta_results[0])
    checks = {
        "workflow": run.get("path") == RELEASE_WORKFLOW,
        "branch": run.get("head_branch") == RELEASE_BRANCH,
        "source SHA": run.get("head_sha") == provenance["source_sha"],
        "attempt": str(run.get("run_attempt")) == str(provenance["source_attempt"]),
        "event": run.get("event") in ("push", "workflow_dispatch"),
        "repository": str((run.get("repository") or {}).get("full_name", "")).lower() == repository.lower(),
        "head repository": str((run.get("head_repository") or {}).get("full_name", "")).lower() == repository.lower(),
    }
    failed = [name for name, ok in checks.items() if not ok]
    if failed:
        fail(f"original source run failed trusted checks: {', '.join(failed)}")
    if run.get("status") != "completed":
        fail("original source run is not completed")
    source_jobs = _unwrap(meta_results[1])
    if not any(job.get("name") in {"nightly-next-one-publish", "nightly-next-one", "publish-nightly"}
               and job.get("conclusion") == "success" for job in source_jobs.get("jobs", [])):
        fail("original source run has no successful nightly publication job")
    source_artifact = _unwrap(meta_results[2])
    _check_artifact_metadata(
        source_artifact,
        artifact_id=source_record_artifact_id,
        expected_name=str(provenance["source_record_artifact_name"]),
        expected_sha256=str(provenance["source_record_artifact_sha256"]),
        expected_run=str(provenance["source_run"]),
        expected_sha=str(provenance["source_sha"]),
    )

    def _safe_download(args: tuple[str, str]) -> tuple[bytes | None, SystemExit | None]:
        art_id, expected_sha = args
        try:
            return _download_artifact(repository, art_id, expected_sha), None
        except SystemExit as exc:
            return None, exc

    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        dl_results = list(pool.map(_safe_download, (
            (source_record_artifact_id, str(provenance["source_record_artifact_sha256"])),
            (artifact_id, str(provenance["artifact_sha256"])),
        )))

    source_zip, source_dl_err = dl_results[0]
    if source_dl_err is not None:
        raise source_dl_err
    assert source_zip is not None
    try:
        with zipfile.ZipFile(io.BytesIO(source_zip)) as bundle:
            records = [name for name in bundle.namelist() if name.endswith(".json")]
            if len(records) != 1:
                fail("source publication artifact must contain exactly one JSON record")
            record = json.loads(bundle.read(records[0]))
    except (OSError, zipfile.BadZipFile, KeyError, json.JSONDecodeError) as error:
        fail(f"invalid source publication artifact: {error}")
    if not isinstance(record, dict):
        fail("source publication artifact record must be a JSON object")
    record_checks = {
        "source_run": str(record.get("source_run")) == str(provenance["source_run"]),
        "source_attempt": str(record.get("source_attempt")) == str(provenance["source_attempt"]),
        "source_sha": record.get("source_sha") == provenance["source_sha"],
        "build": record.get("publish_build") == provenance["build"],
        "build SHA": record.get("publish_build_sha") == provenance["source_sha"],
        "track": record.get("track") == "nightly-next",
        "publish result": record.get("publish_result") == "success",
        "publish refused": record.get("publish_refused") != "true",
        "no publish": record.get("no_publish") != "true",
    }
    failed = [name for name, ok in record_checks.items() if not ok]
    if failed:
        fail(f"source publication record failed trusted checks: {', '.join(failed)}")
    tail = _unwrap(meta_results[3])
    tail_checks = {
        "workflow": tail.get("path") == RELEASE_WORKFLOW,
        "branch": tail.get("head_branch") == RELEASE_BRANCH,
        "source SHA": tail.get("head_sha") == provenance["source_sha"],
        "repository": str((tail.get("repository") or {}).get("full_name", "")).lower() == repository.lower(),
        "head repository": str((tail.get("head_repository") or {}).get("full_name", "")).lower() == repository.lower(),
        "attempt": str(tail.get("run_attempt")) == artifact_attempt,
        "event": tail.get("event") == "workflow_dispatch",
        "completed": tail.get("status") == "completed",
    }
    failed = [name for name, ok in tail_checks.items() if not ok]
    if failed:
        fail(f"published tail failed trusted checks: {', '.join(failed)}")
    tail_jobs = _unwrap(meta_results[4])
    if not any(job.get("name") == "sign-release-notes" and job.get("conclusion") == "success"
               for job in tail_jobs.get("jobs", [])):
        fail("published tail has no successful sign-release-notes job")
    artifact = _unwrap(meta_results[5])
    _check_artifact_metadata(
        artifact,
        artifact_id=artifact_id,
        expected_name=str(provenance["artifact_name"]),
        expected_sha256=str(provenance["artifact_sha256"]),
        expected_run=artifact_run,
        expected_sha=str(provenance["source_sha"]),
    )
    art_zip, art_dl_err = dl_results[1]
    if art_dl_err is not None:
        raise art_dl_err
    assert art_zip is not None
    try:
        with zipfile.ZipFile(io.BytesIO(art_zip)) as bundle:
            name = f"{provenance['build']}.json"
            members = bundle.namelist()
            if any(members.count(key) != 1 for key in (name, name + ".sig")):
                fail("source artifact must contain exactly one copy of each signed notes object")
            return bundle.read(name), bundle.read(name + ".sig")
    except (OSError, zipfile.BadZipFile, KeyError) as error:
        fail(f"invalid source artifact: {error}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--notes", type=Path, help="optional local copy to compare with the signed artifact")
    parser.add_argument("--signature", type=Path, help="detached signature for the optional local copy")
    parser.add_argument("--provenance", required=True, type=Path)
    parser.add_argument("--public-key", help="dry-run fixture key; production always uses the pinned key")
    parser.add_argument("--endpoint-url", help=argparse.SUPPRESS)
    parser.add_argument("--bucket", help=argparse.SUPPRESS)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    provenance = load_provenance(args.provenance)
    if not args.dry_run and args.public_key:
        fail("--public-key is only allowed for dry-run fixtures")
    if not args.dry_run and (args.endpoint_url or args.bucket):
        fail("production endpoint and bucket are fixed by the release-owner environment")
    public_key = args.public_key or CONTENT_PUBLIC_KEY
    if bool(args.notes) != bool(args.signature):
        parser.error("--notes and --signature must be supplied together")
    build = str(provenance["build"])
    local_pair = None
    if args.notes:
        try:
            local_pair = args.notes.read_bytes(), args.signature.read_bytes()
        except OSError as error:
            fail(f"both notes JSON and notes JSON.sig are required; unsigned records need release-owner signing ({error})")
        validate(*local_pair, provenance, public_key)
    verify_withdrawal_status(build)
    notes_bytes, signature_bytes = verified_artifact_pair(provenance)
    if local_pair is None:
        validate(notes_bytes, signature_bytes, provenance, public_key)
    elif local_pair != (notes_bytes, signature_bytes):
        fail("local notes pair does not match the original signed artifact")
    if not args.dry_run:
        if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("GITHUB_REF") != "refs/heads/nightly-next":
            fail("upload requires the protected nightly-next GitHub Actions environment")
        if os.environ.get("RELEASE_ENVIRONMENT") != RELEASE_ENVIRONMENT:
            fail("upload requires RELEASE_ENVIRONMENT=release-next")
        endpoint_url = os.environ.get("R2_ENDPOINT", "")
        if not endpoint_url:
            fail("R2 endpoint is required for upload")
        if not os.environ.get("AWS_ACCESS_KEY_ID") or not os.environ.get("AWS_SECRET_ACCESS_KEY"):
            fail("use the established release-owner R2 credentials")
        if not re.fullmatch(r"https://[^/]+\.r2\.cloudflarestorage\.com/?", endpoint_url):
            fail("R2_ENDPOINT must be the protected Cloudflare R2 endpoint")
    else:
        endpoint_url = ""
    print(json.dumps({"build": build, "source_run": str(provenance["source_run"]),
                      "source_attempt": str(provenance["source_attempt"]),
                      "source_sha": provenance["source_sha"], "notes_sha256": digest(notes_bytes),
                      "signature_sha256": digest(signature_bytes),
                      "withdrawn": False, "objects": [f"{PREFIX}{build}.json", f"{PREFIX}{build}.json.sig"],
                      "create_only": True, "dry_run": args.dry_run,
                      "withdrawal_checked": True, "source_record_checked": True}, sort_keys=True))
    if args.dry_run:
        return 0
    # Keep the exact bytes that passed verification for the complete upload.
    # Reopening caller paths after verification would permit a swap in between.
    with tempfile.TemporaryDirectory(prefix="nightly-notes-upload-") as scratch:
        staged = ((Path(scratch) / f"{build}.json", f"{PREFIX}{build}.json", "application/json", notes_bytes),
                  (Path(scratch) / f"{build}.json.sig", f"{PREFIX}{build}.json.sig", "text/plain", signature_bytes))
        for path, _, _, content in staged:
            path.write_bytes(content)
        # Check both immutable keys before writing either one. The uploader repeats
        # this check on each write.
        def _preflight_one(item):
            path, key, content_type, content = item
            subprocess.run([sys.executable, str(UPLOADER), "--file", str(path),
                        "--endpoint-url", endpoint_url, "--bucket", R2_BUCKET,
                        "--key", key, "--content-type", content_type,
                        "--cache-control", "no-cache, no-store, must-revalidate",
                        "--preflight-only", "--expected-sha256", digest(content)], check=True)

        with concurrent.futures.ThreadPoolExecutor(max_workers=len(staged)) as pool:
            list(pool.map(_preflight_one, staged))
        # Publish the detached signature first. A reader cannot accept JSON
        # without its signed companion, and every key remains create-only.
        for path, key, content_type, _ in (staged[1], staged[0]):
            subprocess.run([sys.executable, str(UPLOADER), "--file", str(path),
                        "--endpoint-url", endpoint_url, "--bucket", R2_BUCKET,
                        "--key", key, "--content-type", content_type,
                        "--cache-control", "no-cache, no-store, must-revalidate", "--write-once"],
                        check=True)

        def _readback_one(item):
            path, _, _, content = item
            url = f"{PUBLIC_FEED_BASE}/notes/{path.name}"
            request = urllib.request.Request(url, headers={"User-Agent": "fleet-reconciler-now/1"})
            raw = _http_get(request, 30)
            return url, content, raw

        with concurrent.futures.ThreadPoolExecutor(max_workers=len(staged)) as pool:
            readbacks = list(pool.map(_readback_one, staged))
        for url, content, raw in readbacks:
            if raw != content:
                fail(f"public readback differs from signed artifact at {url}")
            print(f"{digest(content)}  {url}")
    return 0


if __name__ == "__main__":
    main()
