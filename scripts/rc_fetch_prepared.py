"""Recover one pinned RC preparation archive off the signer. No admission or execution."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zipfile

REPO = "manaflow-ai/cmux"
REPO_ID = 1144115288
MEMBER = "cmux-prepared-app.tar.gz"
MAX_BYTES = 2 << 30


def require(ok, message):
    if not ok:
        raise ValueError(message)


def request(path, dest=None):
    phase, seconds = ("lookup", 20) if dest is None else ("transfer", 180)
    try:
        result = subprocess.run(
            ["gh", "api", "--hostname", "github.com", "--method", "GET", f"repos/{REPO}/{path}"],
            stdout=subprocess.PIPE if dest is None else dest, stderr=subprocess.PIPE, timeout=seconds,
        )
    except subprocess.TimeoutExpired:
        raise ValueError(f"{phase} {path}: timeout after {seconds}s") from None
    if result.returncode:
        # Never print a provider redirect or gh's raw error.
        http = re.search(rb"HTTP (\d{3})", result.stderr)
        reason = http.group().decode() if http else f"gh exit {result.returncode}"
        if not http and b"Forbidden" in result.stderr:
            reason = "access forbidden"
        raise ValueError(f"{phase} {path}: {reason}")
    if dest is None:
        return json.loads(result.stdout)


def download(path, destination):
    with destination.open("xb") as stream:
        request(path, stream)


def verify(stream, expected, phase, output=None):
    digest = hashlib.sha256()
    size = 0
    while chunk := stream.read(1 << 20):
        size += len(chunk)
        require(size <= MAX_BYTES, f"{phase}: too large")
        digest.update(chunk)
        if output is not None:
            output.write(chunk)
    require(size and digest.hexdigest() == expected, f"{phase}: SHA-256 mismatch")


def cache_context(pin):
    """Only use the existing owned Mac store. An archive is never its own authority."""
    if not getattr(pin, "lan_cache", False):
        return None
    sys.path.insert(0, str(Path(__file__).resolve().parent / "ci"))
    try:
        import node_product_cache as cache
        import peer_product_source as peer
    except ImportError:
        return None
    finally:
        sys.path.pop(0)
    if not cache.OWNED_RUNNER.fullmatch(os.environ.get("RUNNER_NAME", "")):
        return None
    store = cache.configured_existing_store()
    if store is None:
        return None
    contract = f"rc-prepared-zip-v1:{pin.branch}:{pin.arch}:{pin.tar_sha256}"
    identity = cache.Identity(repository=REPO, artifact_id=pin.artifact, provider_digest=pin.zip_sha256,
                              archive_digest=pin.zip_sha256, product_contract=hashlib.sha256(contract.encode()).hexdigest(),
                              source_revision=pin.source, producer_run_id=pin.run, producer_run_attempt=pin.attempt)
    return cache, peer, store, identity


def cached_zip(context, folder):
    cache, peer, store, identity = context
    for source in ("local", "lan"):
        dest = folder / source
        try:
            if source == "local":
                if not cache.materialize_nightly(store, identity, dest):
                    continue
            else:
                helper = peer.lan_helper()
                if not helper or not peer.lan_fetch_exact(identity, dest, helper, timeout=60)["hit"]:
                    continue
            archive = dest / cache.ARCHIVE_NAME
            if not archive.is_symlink() and archive.is_file() and 0 < archive.stat().st_size <= MAX_BYTES:
                with archive.open("rb") as stream:
                    verify(stream, identity.archive_digest, source)
                print(f"Found prepared ZIP in {source} cache")
                return archive
        except (OSError, ValueError, subprocess.TimeoutExpired):
            continue
    return None


def seed_zip(context, archive):
    # Isolate the optional cache fill from gh credentials and bound any lock wait.
    cache, _, store, identity = context
    env = dict(GITHUB_REPOSITORY=REPO, CMUX_NODE_PRODUCT_CACHE_ROOT=str(store.root),
               CMUX_NODE_PRODUCT_CACHE_MAX_BYTES=str(cache.budget_bytes()),
               CMUX_PRODUCT_SOURCE_REVISION=identity.source_revision, ARTIFACT_ID=str(identity.artifact_id),
               ARTIFACT_PROVIDER_DIGEST=identity.provider_digest, EXPECTED_SHA256=identity.archive_digest,
               CMUX_PRODUCT_CONTRACT=identity.product_contract, CMUX_PRODUCT_PRODUCER_RUN_ID=str(identity.producer_run_id),
               CMUX_PRODUCT_PRODUCER_RUN_ATTEMPT=str(identity.producer_run_attempt))
    try:
        subprocess.run([sys.executable, "-IB", cache.__file__, "seed-nightly", str(archive)],
                       env=env, check=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        print("Prepared ZIP cache fill unavailable", file=sys.stderr)


def validate_artifact(pin, artifact, name):
    origin = artifact["workflow_run"]
    require(artifact["id"] == pin.artifact and artifact["name"] == name and artifact["expired"] is False
            and origin["id"] == pin.run and origin["repository_id"] == origin["head_repository_id"] == REPO_ID
            and origin["head_sha"] == pin.source and origin["head_branch"] == pin.branch
            and 0 < artifact["size_in_bytes"] <= MAX_BYTES and artifact["digest"] == "sha256:" + pin.zip_sha256,
            "lookup: wrong, expired or mismatched artifact")


def extract_payload(pin, artifact, archive, payload):
    with archive.open("rb") as stream:
        require(os.fstat(stream.fileno()).st_size == artifact["size_in_bytes"], "archive: size mismatch")
        verify(stream, pin.zip_sha256, "archive")
        with zipfile.ZipFile(stream) as zipped:
            require(zipped.namelist() == [MEMBER] and zipped.getinfo(MEMBER).file_size <= MAX_BYTES,
                    "archive: expected only the prepared app")
            with zipped.open(MEMBER) as member, payload.open("xb") as out:
                verify(member, pin.tar_sha256, "payload", out)


def recover(pin, read=request, fetch=download):
    require(all(i > 0 for i in (pin.run, pin.attempt, pin.job, pin.artifact)), "invalid pin")
    require(re.fullmatch(r"rc/v[0-9]+(?:\.[0-9]+){2,3}", pin.branch)
            and re.fullmatch("[0-9a-f]{40}", pin.source)
            and all(re.fullmatch("[0-9a-f]{64}", h) for h in (pin.zip_sha256, pin.tar_sha256)),
            "invalid RC branch, source or digest")
    if pin.out.exists() or pin.out.is_symlink():
        raise FileExistsError(pin.out)

    def check_run():
        run = read(f"actions/runs/{pin.run}")
        require(run["id"] == pin.run and run["run_attempt"] == pin.attempt
                and run["repository"]["id"] == run["head_repository"]["id"] == REPO_ID
                and run["path"] == ".github/workflows/nightly.yml" and run["workflow_id"] == 234270400
                and run["event"] == "push" and run["head_branch"] == pin.branch and run["head_sha"] == pin.source
                and run["status"] == "completed" and run["conclusion"] == "failure",
                "lookup: wrong failed RC push or latest attempt")

    check_run()
    job = read(f"actions/jobs/{pin.job}")
    require(job["id"] == pin.job and job["run_id"] == pin.run and job["run_attempt"] == pin.attempt
            and job["head_sha"] == pin.source and job["head_branch"] == pin.branch
            and job["status"] == "completed" and job["conclusion"] == "success"
            and job["name"] in [f"prepare-nightly-variant{suffix} ({pin.arch})" for suffix in ("-primary", "")],
            "lookup: wrong preparation job, variant or attempt")
    name = f"cmux-rc-prepared-app-{pin.arch}-{pin.source[:7]}"
    notes = read(f"check-runs/{pin.job}/annotations?per_page=100")
    records = [n for n in notes if n["title"] == "nightly-prepared-app"]
    require(len(notes) < 100 and len(records) == 1 and records[0]["annotation_level"] == "notice"
            and records[0]["message"] == f"variant={pin.arch} artifact={name} sha256={pin.tar_sha256} publish=true fast=false",
            "lookup: missing, ambiguous or mismatched producer digest")
    artifact = read(f"actions/artifacts/{pin.artifact}")
    validate_artifact(pin, artifact, name)
    require(job["started_at"] <= artifact["created_at"] <= job["completed_at"], "lookup: wrong upload time")
    with tempfile.TemporaryDirectory(dir=pin.out.parent) as tmp:
        context = cache_context(pin)
        archive = pin.archive
        if context and not archive:
            archive = cached_zip(context, Path(tmp))
        if not archive:
            archive = Path(tmp) / "artifact.zip"
            fetch(f"actions/artifacts/{pin.artifact}/zip", archive)
        payload = Path(tmp) / MEMBER
        extract_payload(pin, artifact, archive, payload)
        check_run()
        if context and archive.parent != Path(tmp) / "local":
            seed_zip(context, archive)
            check_run()
        os.link(payload, pin.out)  # atomic no-replace, including two concurrent readers


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("run", "attempt", "job", "artifact"):
        parser.add_argument("--" + key, required=True, type=int)
    for key in ("branch", "source", "zip-sha256", "tar-sha256"):
        parser.add_argument("--" + key, required=True)
    parser.add_argument("--arch", choices=("arm64", "x86_64", "universal"), required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--archive", type=Path, help="Already downloaded ZIP. Still checks Actions metadata.")
    parser.add_argument("--lan-cache", action="store_true", help="Reuse and seed verified ZIPs on owned Macs")
    args = parser.parse_args()
    try:
        recover(args)
    except zipfile.BadZipFile:
        parser.exit(1, f"{args.arch} artifact {args.artifact}: invalid prepared app archive\n")
    except (KeyError, TypeError, OSError, ValueError, RuntimeError) as error:
        parser.exit(1, f"{args.arch} artifact {args.artifact}: {error}\n")
    print(f"{args.arch} verified {args.tar_sha256}  {args.out}")


if __name__ == "__main__":
    main()
