#!/usr/bin/env python3
"""Reuse nightly-next's compiled arm64 cmux.app on RC builds (packaging-only RC reuse).

nightly-next and rc compile identical arm64 Mach-O binaries:
  - Both compile with -DCMUX_BLOCKING_CHECKS (BlockingViolationTable gates runtime activation on
    CFBundleIdentifier so RC stays quiet while sharing the exact compiled binary).
  - App identity (bundle ID, app name, URL scheme, provisioning profile, entitlements) and channel
    icon (actool --app-icon "$CHANNEL_ICON_NAME" in inject-nightly-identities.sh) are applied during
    packaging/signing, never baked into the shared arm64 product key.

Producers (push runs of nightly.yml on refs/heads/nightly-next):
  - nightly-next-build / nightly-next-prebuild record a tiny manifest pointing to their already
    uploaded cmux-nightly-prebuilt-app-<run_id> artifact (no duplicate ~700 MB upload).
  - build-nightly-app (split path) may also record pointing to cmux-nightly-next-release-archive-<sha>.

Consumers (rc/* and rc-dry/* runs of nightly.yml):
  - Pin the checkout and look up its identity-neutral `nightly-arm64-product` fingerprint key.
    If no index is available, a matching key in the verified prebuild handoff also works.
  - Verify run, producer job, provenance (ref/clean_env/cache_trust), archive size, and SHA-256.
  - Safely unpack the arm64 cmux.app (+ dSYMs) into a staging directory so app-build-release.sh can
    compile ONLY x86_64 and lipo-merge into a universal app (falling back to a full universal build
    on any miss or merge problem).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import json
import os
import re
import sys
import tempfile
import time
import urllib.parse
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import dev_release_product_reuse as reuse  # noqa: E402
import nightly_prebuild as prebuild  # noqa: E402
import lipo_merge_app_bundles as merger  # noqa: E402
import nightly_release_product_reuse as nightly_pack  # noqa: E402

SCHEMA = "cmux-nightly-arm64-product/v1"
RECIPE = "nightly-arm64-product-v1"
RECORD_PREFIX = "cmux-nightly-arm64-product-"
WORKFLOW_PATH = ".github/workflows/nightly.yml"
PRODUCER_BRANCH = "nightly-next"
PRODUCER_REF = f"refs/heads/{PRODUCER_BRANCH}"
PRODUCER_EVENTS = ("push",)
PRODUCER_JOBS = ("nightly-next-build", "nightly-next-prebuild", "build-nightly-app")
CONSUMER_REF_PREFIXES = ("refs/heads/rc/", "refs/heads/rc-dry/")
CANDIDATES = 3


def compile_track(track: str) -> str:
    """Normalize tracks whose compiled arm64 binary is identical."""
    if track in ("nightly-next", "rc"):
        return "cmux-next"
    return track


def record_name(key: str) -> str:
    return RECORD_PREFIX + key


def consumer_guard(env: dict[str, str]) -> None:
    """Only nightly.yml running on rc/* or rc-dry/* may consume this arm64 product."""
    repo = env.get("GITHUB_REPOSITORY", "")
    workflow_ref = env.get("GITHUB_WORKFLOW_REF", "")
    prefix = f"{repo}/{WORKFLOW_PATH}@"
    if not repo or not workflow_ref.startswith(prefix):
        raise reuse.Miss(
            f"not an RC workflow run ({workflow_ref or 'no GITHUB_WORKFLOW_REF'}); "
            f"only {WORKFLOW_PATH} on rc/* or rc-dry/* reuses the arm64 product"
        )
    ref = workflow_ref[len(prefix):]
    if not ref.startswith(CONSUMER_REF_PREFIXES):
        raise reuse.Miss(f"ref {ref!r} is not rc/* or rc-dry/*")


def producer_provenance_problems(manifest: dict) -> list[str]:
    """Check build-anywhere provenance rules for a recorded nightly-next arm64 build."""
    problems: list[str] = []
    if manifest.get("ref") != PRODUCER_REF:
        problems.append(f"ref {manifest.get('ref')!r} is not {PRODUCER_REF}")
    if manifest.get("clean_env") not in prebuild.CLEAN_ENVS:
        problems.append(
            f"clean_env {manifest.get('clean_env')!r} is not one of {', '.join(prebuild.CLEAN_ENVS)}"
        )
    if manifest.get("cache_trust") not in prebuild.CACHE_TRUSTS:
        problems.append(
            f"cache_trust {manifest.get('cache_trust')!r} is not one of {', '.join(prebuild.CACHE_TRUSTS)}"
        )
    return problems


def check_run(run: dict, repo: str) -> None:
    if run.get("event") not in PRODUCER_EVENTS:
        raise reuse.Miss(f"run {run.get('id')} is a {run.get('event')} run, not push")
    if run.get("path") != WORKFLOW_PATH or run.get("head_branch") != PRODUCER_BRANCH:
        raise reuse.Miss(
            f"run {run.get('id')} is {run.get('path')} on {run.get('head_branch')}, "
            f"not {WORKFLOW_PATH} on {PRODUCER_BRANCH}"
        )
    if (run.get("repository") or {}).get("full_name") != repo or (run.get("head_repository") or {}).get("full_name") != repo:
        raise reuse.Miss(f"run {run.get('id')} is not this repository's own")


def check_manifest(manifest: dict, key: str, run_id: int) -> None:
    if manifest.get("schema") != SCHEMA:
        raise reuse.Miss(f"record schema {manifest.get('schema')!r} is not {SCHEMA}")
    if manifest.get("recipe") != RECIPE:
        raise reuse.Miss(f"record recipe {manifest.get('recipe')!r} is not {RECIPE}")
    if manifest.get("key") != key:
        raise reuse.Miss("the record names another key")
    if type(manifest.get("run_id")) is not int or manifest["run_id"] != run_id:
        raise reuse.Miss("the record names another run than the one that uploaded it")
    attempt = manifest.get("run_attempt")
    if type(attempt) is not int or attempt < 1:
        raise reuse.Miss("the record has no valid producer attempt")
    sha = str(manifest.get("source_sha", ""))
    if not reuse.SHA.match(sha):
        raise reuse.Miss("the record has no valid source_sha")
    # Only the split release job uploads a bare archive without a prebuilt handoff.
    if manifest.get("producer_job") == "build-nightly-app":
        expected_artifact = f"{reuse.NIGHTLY_NEXT.product_prefix}{sha}"
    else:
        expected_artifact = f"cmux-nightly-prebuilt-app-{run_id}"
    if manifest.get("product_artifact") != expected_artifact:
        raise reuse.Miss(f"expected product artifact {expected_artifact!r}")
    if not reuse.DIGEST.match(str(manifest.get("archive_sha256", ""))):
        raise reuse.Miss("the record has no valid archive_sha256")
    archive_name = str(manifest.get("archive_name", ""))
    if not archive_name or "/" in archive_name or archive_name.startswith(".") or not archive_name.endswith(".tar.gz"):
        raise reuse.Miss(f"invalid archive name {archive_name!r}")
    size = manifest.get("archive_bytes")
    if type(size) is not int or not 0 < size <= reuse.MAX_ARCHIVE_BYTES:
        raise reuse.Miss(f"archive size {size!r} is out of range")
    job_name = manifest.get("producer_job")
    if job_name not in PRODUCER_JOBS:
        raise reuse.Miss(f"producer job {job_name!r} is not one of {', '.join(PRODUCER_JOBS)}")
    problems = producer_provenance_problems(manifest)
    if problems:
        raise reuse.Miss("untrusted provenance: " + "; ".join(problems))


def check_producer_job(page: dict, manifest: dict, workflow_sha: str) -> dict:
    jobs = page.get("jobs")
    count = page.get("total_count")
    if type(count) is not int or count > 100 or not isinstance(jobs, list) or len(jobs) != count:
        raise reuse.Miss("incomplete or oversized producer attempt job list")
    expected_job = manifest["producer_job"]
    matched = [job for job in jobs if job.get("name") == expected_job]
    if len(matched) != 1:
        raise reuse.Miss(f"expected exactly one {expected_job} job")
    job = matched[0]
    for field in ("run_id", "run_attempt"):
        if type(job.get(field)) is not int or job[field] != manifest[field]:
            raise reuse.Miss(f"producer job has a different {field}")
    if job.get("head_sha") != workflow_sha:
        raise reuse.Miss("producer job has a different workflow revision")
    if job.get("status") != "completed" or job.get("conclusion") != "success":
        raise reuse.Miss(f"run {manifest['run_id']}'s {expected_job} did not succeed")
    return job


def check_handoff(handoff: dict, manifest: dict) -> None:
    # The artifact name is shared across reruns. Identical app bytes alone cannot
    # distinguish a replacement from the original producer's handoff.
    expected = {
        "schema": prebuild.HANDOFF_SCHEMA,
        "run_id": str(manifest["run_id"]),
        "run_attempt": str(manifest["run_attempt"]),
        "archive": manifest["archive_name"],
        "bytes": manifest["archive_bytes"],
        "sha256": manifest["archive_sha256"],
        **{k: manifest[k] for k in ("source_sha", "producer_job", "ref", "clean_env", "cache_trust")},
    }
    if not isinstance(handoff, dict):
        raise reuse.Miss("invalid prebuilt handoff")
    if "arm64_product_key" in handoff:
        expected["arm64_product_key"] = manifest["key"]
    for field, value in expected.items():
        if handoff.get(field) != value:
            raise reuse.Miss(f"prebuilt handoff disagrees with the record on {field}")


def read_handoff(bundle: Path) -> dict:
    try:
        with zipfile.ZipFile(bundle) as artifact:
            entries = [info for info in artifact.infolist() if info.filename == prebuild.MANIFEST_NAME]
            if len(entries) != 1 or entries[0].file_size > reuse.MAX_JSON_BYTES:
                raise reuse.Miss("expected one bounded prebuilt handoff manifest")
            if sum(info.filename == prebuild.ARCHIVE_NAME for info in artifact.infolist()) != 1:
                raise reuse.Miss("expected one prebuilt archive")
            handoff = json.loads(artifact.read(entries[0]))
            if not isinstance(handoff, dict):
                raise reuse.Miss("invalid prebuilt handoff")
            return handoff
    except (zipfile.BadZipFile, OSError, ValueError) as error:
        raise reuse.Miss("unreadable prebuilt handoff manifest") from error


def trusted_records(artifacts: list[dict], key: str, repository_id: str) -> list[dict]:
    trusted = []
    expected_name = record_name(key)
    for item in artifacts:
        run = item.get("workflow_run") or {}
        if item.get("name") != expected_name or item.get("expired"):
            continue
        if str(run.get("repository_id")) != repository_id or str(run.get("head_repository_id")) != repository_id:
            continue
        if run.get("head_branch") != PRODUCER_BRANCH or not run.get("id"):
            continue
        trusted.append(item)
    return sorted(trusted, key=lambda item: item.get("created_at") or "", reverse=True)


def try_record(api: reuse.Api, item: dict, key: str, source: str, env: dict[str, str],
               out_dir: Path, products: Path, scratch: Path) -> dict[str, str]:
    repo = env["GITHUB_REPOSITORY"]
    record_run = item["workflow_run"]
    run_id = int(record_run["id"])
    run = api.json(f"actions/runs/{run_id}")
    check_run(run, repo)
    # The workflow revision can differ from the resolved build source in the handoff.
    workflow_sha = run.get("head_sha", "")
    if run.get("id") != run_id or not reuse.SHA.fullmatch(workflow_sha) or record_run.get("head_sha") != workflow_sha:
        raise reuse.Miss("record and Nightly workflow run disagree")
    manifest = reuse.read_record(api, item, scratch)
    check_manifest(manifest, key, run_id)
    if manifest["source_sha"] != source:
        raise reuse.Miss("recorded build source differs from the RC checkout")
    # A later rerun must not erase a successful checkpoint or vouch for a failed
    # producer. The manifest's attempt is immutable; the latest jobs view is not.
    attempt = manifest["run_attempt"]
    query = urllib.parse.urlencode({"name": manifest["product_artifact"], "per_page": 10})
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        page_fut = pool.submit(api.json, f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
        arts_fut = pool.submit(api.json, f"actions/runs/{run_id}/artifacts?{query}")
        page = page_fut.result()
        check_producer_job(page, manifest, workflow_sha)
        artifacts = [
            a for a in arts_fut.result().get("artifacts", [])
            if a.get("name") == manifest["product_artifact"] and not a.get("expired")
        ]
    if len(artifacts) != 1:
        raise reuse.Miss(f"run {run_id} has no unexpired {manifest['product_artifact']}")
    product_run = artifacts[0].get("workflow_run") or {}
    for field in ("id", "repository_id", "head_repository_id", "head_branch", "head_sha"):
        if product_run.get(field) != record_run[field]:
            raise reuse.Miss(f"product and record disagree on workflow run {field}")
    bundle = scratch / f"product-{artifacts[0].get('id')}.zip"
    api.download(artifacts[0]["archive_download_url"], bundle)
    handoff = None
    if manifest["producer_job"] != "build-nightly-app":
        handoff = read_handoff(bundle)
        check_handoff(handoff, manifest)
    return restore(bundle, manifest, out_dir, products, env, handoff=handoff, api=api)


def _fetch_basis_via_api(api: reuse.Api, basis: dict, env: dict[str, str], scratch: Path) -> Path:
    basis_run_id = str(basis.get("run_id", "")).strip()
    basis_artifact = str(basis.get("artifact", "")).strip()
    expected_sha = str(basis.get("archive_sha256", "")).lower()
    if not basis_run_id.isdigit() or not basis_artifact or not prebuild.HEX64_RE.fullmatch(expected_sha):
        raise reuse.Miss("invalid delta basis metadata in Nightly handoff")
    query = urllib.parse.urlencode({"name": basis_artifact, "per_page": 10})
    artifacts = [
        a for a in api.json(f"actions/runs/{basis_run_id}/artifacts?{query}").get("artifacts", [])
        if a.get("name") == basis_artifact and not a.get("expired")
    ]
    if len(artifacts) != 1:
        raise reuse.Miss(f"basis run {basis_run_id} has no unexpired {basis_artifact}")
    basis_run = artifacts[0].get("workflow_run") or {}
    repo_id = env.get("GITHUB_REPOSITORY_ID", "").strip()
    if repo_id and (
        str(basis_run.get("repository_id")) != repo_id
        or basis_run.get("repository_id") != basis_run.get("head_repository_id")
    ):
        raise reuse.Miss("delta basis artifact does not belong to this repository")
    if basis_run.get("head_branch") and basis_run.get("head_branch") != PRODUCER_BRANCH:
        raise reuse.Miss(f"delta basis branch {basis_run.get('head_branch')!r} is not {PRODUCER_BRANCH}")
    zip_path = scratch / f"basis-{artifacts[0].get('id', basis_run_id)}.zip"
    api.download(artifacts[0]["archive_download_url"], zip_path)
    out_archive = scratch / prebuild.ARCHIVE_NAME
    try:
        with zipfile.ZipFile(zip_path) as zf:
            members = [info for info in zf.infolist() if info.filename == prebuild.ARCHIVE_NAME]
            if len(members) != 1:
                raise reuse.Miss(f"basis artifact {basis_artifact} lacks {prebuild.ARCHIVE_NAME}")
            with zf.open(members[0]) as src, out_archive.open("wb") as sink:
                while chunk := src.read(1 << 20):
                    sink.write(chunk)
    except (zipfile.BadZipFile, OSError) as error:
        raise reuse.Miss(f"unreadable delta basis artifact: {error}") from error
    finally:
        zip_path.unlink(missing_ok=True)
    actual = reuse.sha256_file(out_archive)
    if actual != expected_sha:
        out_archive.unlink(missing_ok=True)
        raise reuse.Miss(f"delta basis archive sha256 {actual} does not match expected {expected_sha}")
    return out_archive


def _unpack_arm64_archive(archive: Path, staged: Path, work: Path, env: dict[str, str],
                          handoff: dict | None, api: reuse.Api | None) -> None:
    fmt = (handoff or {}).get("format") or ""
    if fmt == prebuild.HANDOFF_FORMAT_ZSTD_FULL:
        prebuild.unpack_verified_handoff(
            archive, handoff, staged, workdir=work, cache=prebuild.BasisCache.from_env(env)
        )
        return
    if fmt != prebuild.HANDOFF_FORMAT_ZSTD_PATCH:
        nightly_pack.unpack(archive, staged)
        return

    import zstd_bundle_delta as delta_mod

    problems = prebuild._format_problems(handoff, nightly_pack.MAX_EXPANDED_BYTES)
    if problems:
        raise reuse.Miss("invalid zstd delta handoff: " + "; ".join(problems))
    target_sha = str(handoff["target_tar_sha256"]).lower()
    target_bytes = int(handoff["target_tar_bytes"])
    basis = handoff["basis"]
    basis_sha = str(basis["tar_sha256"]).lower()
    basis_bytes = int(basis["tar_bytes"])
    cache = prebuild.BasisCache.from_env(env)
    reconstructed = work / "reconstructed.tar"
    applied = None
    cached = cache.get(basis_sha, basis_bytes) if cache is not None else None
    if cached is not None:
        basis_tar, _ = cached
        try:
            applied = delta_mod.apply_delta(
                basis_tar, archive, reconstructed,
                expected_sha256=target_sha, expected_bytes=target_bytes,
            )
        except (delta_mod.DeltaError, OSError):
            if cache is not None:
                cache.evict(basis_sha)
            applied = None
    if applied is None:
        if api is None:
            raise reuse.Miss("delta handoff requires a cached basis or GitHub API client to fetch its basis")
        basis_scratch = work / "basis"
        basis_scratch.mkdir()
        basis_archive = _fetch_basis_via_api(api, basis, env, basis_scratch)
        basis_tar = basis_scratch / "basis.tar"
        try:
            prebuild._extract_basis_tar(basis_archive, basis_tar, basis_sha, basis_bytes)
            delta_mod.apply_delta(
                basis_tar, archive, reconstructed,
                expected_sha256=target_sha, expected_bytes=target_bytes,
            )
        except (delta_mod.DeltaError, OSError) as error:
            raise reuse.Miss(f"reconstructing RC arm64 delta handoff failed: {error}") from error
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
                    "contract": str(basis.get("contract") or prebuild.NIGHTLY_PRODUCT_CONTRACT),
                    "ref": str(basis.get("ref") or ""),
                    "repository": env.get("GITHUB_REPOSITORY", "").strip(),
                    "created_epoch": time.time(),
                    "confirmed": True,
                },
                move=True,
            )
    nightly_pack.unpack(reconstructed, staged)


def restore(bundle: Path, manifest: dict, out_dir: Path, products: Path, env: dict[str, str],
            *, handoff: dict | None = None, api: reuse.Api | None = None) -> dict[str, str]:
    products.parent.mkdir(parents=True, exist_ok=True)
    archive = reuse.extract_verified(bundle, manifest, out_dir)
    bundle.unlink()
    try:
        # Admit a thin ARM executable before the build switches to Intel only.
        with tempfile.TemporaryDirectory(dir=products.parent) as work:
            staged = Path(work) / "products"
            _unpack_arm64_archive(archive, staged, Path(work), env, handoff, api)
            main = staged / "cmux.app/Contents/MacOS/cmux"
            if (not merger.is_macho_magic(main)
                    or merger.lipo_archs(env.get("CMUX_LIPO_TOOL", "lipo"), main) != ["arm64"]):
                raise reuse.Miss("prebuild is not a thin arm64 app")
            staged.rename(products)
    finally:
        archive.unlink(missing_ok=True)
    return {
        "hit": "true",
        "products_dir": str(products),
        "source_run_id": str(manifest["run_id"]),
        "source_run_attempt": str(manifest["run_attempt"]),
        "source_sha": manifest["source_sha"],
        "archive_sha256": manifest["archive_sha256"],
        "producer_job": manifest["producer_job"],
    }


def try_handoff(api: reuse.Api, key: str, source: str, env: dict[str, str], out_dir: Path,
                products: Path, scratch: Path) -> dict[str, str]:
    """One exact-source prebuild, only when the normal product index is absent."""
    repo = env["GITHUB_REPOSITORY"]
    query = urllib.parse.urlencode({"branch": PRODUCER_BRANCH, "event": "push", "head_sha": source, "per_page": 2})
    runs = api.json(f"actions/workflows/nightly.yml/runs?{query}")
    if runs.get("total_count") != 1 or len(runs.get("workflow_runs", [])) != 1:
        raise reuse.Miss("no unique exact-source Nightly push")
    run = runs["workflow_runs"][0]
    check_run(run, repo)
    run_id = run["id"]
    if type(run_id) is not int or run_id <= 0 or run.get("head_sha") != source:
        raise reuse.Miss("wrong Nightly push identity")
    name = prebuild.artifact_name(str(run_id))
    page = api.json(f"actions/runs/{run_id}/artifacts?name={name}&per_page=2")
    if page.get("total_count") != 1 or len(page.get("artifacts", [])) != 1:
        raise reuse.Miss("no unique Nightly prebuild")
    artifact = page["artifacts"][0]
    identity = artifact.get("workflow_run") or {}
    artifact_id, size = artifact.get("id"), artifact.get("size_in_bytes")
    if (artifact.get("name") != name or artifact.get("expired") is not False
            or type(artifact_id) is not int or artifact_id <= 0
            or type(size) is not int or not 0 < size <= reuse.MAX_ARCHIVE_BYTES
            or not re.fullmatch(r"sha256:[0-9a-f]{64}", artifact.get("digest") or "")
            or identity.get("id") != run_id or identity.get("head_sha") != source
            or identity.get("head_branch") != PRODUCER_BRANCH
            or str(identity.get("repository_id")) != env["GITHUB_REPOSITORY_ID"]
            or identity.get("repository_id") != identity.get("head_repository_id")):
        raise reuse.Miss("invalid Nightly prebuild metadata")
    bundle = scratch / "handoff.zip"
    api.download(f"{api.base}/repos/{repo}/actions/artifacts/{artifact_id}/zip", bundle)
    if bundle.stat().st_size != size or f"sha256:{reuse.sha256_file(bundle)}" != artifact["digest"]:
        raise reuse.Miss("Nightly prebuild ZIP digest or size mismatch")
    handoff = read_handoff(bundle)
    if handoff.get("arm64_product_key") != key or handoff.get("source_sha") != source:
        raise reuse.Miss("no matching ARM compile inputs in Nightly handoff")
    if handoff.get("producer_job") not in prebuild.PRODUCER_JOBS or handoff.get("archive") != prebuild.ARCHIVE_NAME:
        raise reuse.Miss("not a Nightly compile handoff")
    attempt = int(handoff["run_attempt"])
    manifest = {
        **handoff, "schema": SCHEMA, "recipe": RECIPE, "key": key,
        "run_id": run_id, "run_attempt": attempt, "product_artifact": name,
        "archive_name": handoff["archive"], "archive_bytes": handoff["bytes"], "archive_sha256": handoff["sha256"],
    }
    check_manifest(manifest, key, run_id)
    check_handoff(handoff, manifest)
    jobs = api.json(f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
    job = check_producer_job(jobs, manifest, source)
    # A rerun may overwrite this run-scoped name. Bind this upload to its producer.
    uploads = [step for step in job.get("steps", [])
               if step.get("name") in ("Upload the prebuilt app", "Upload the prebuilt app (retry)")
               and step.get("conclusion") == "success"]
    if len(uploads) != 1 or not (job["started_at"] <= uploads[0]["started_at"] <= artifact["created_at"]
                                  <= uploads[0]["completed_at"] <= job["completed_at"]):
        raise reuse.Miss("prebuild does not match the recorded compile upload")
    return restore(bundle, manifest, out_dir, products, env, handoff=handoff, api=api)


def lookup(api: reuse.Api, key: str, source: str, env: dict[str, str], out_dir: Path, products: Path) -> dict[str, str]:
    consumer_guard(env)
    if not reuse.SHA.fullmatch(source):
        raise reuse.Miss("invalid RC source")
    if not reuse.KEY.fullmatch(key):
        raise reuse.Miss(f"{key!r} is not a 64-hex product key")
    repository_id = env.get("GITHUB_REPOSITORY_ID", "").strip()
    if not repository_id:
        raise reuse.Miss("GITHUB_REPOSITORY_ID is not set")
    query = urllib.parse.urlencode({"name": record_name(key), "per_page": 30})
    records = trusted_records(api.json(f"actions/artifacts?{query}").get("artifacts", []), key, repository_id)

    reasons: list[str] = []
    with tempfile.TemporaryDirectory(prefix="cmux-rc-arm64-product-") as scratch:
        if not records:
            return try_handoff(api, key, source, env, out_dir, products, Path(scratch))
        for item in records[:CANDIDATES]:
            try:
                return try_record(api, item, key, source, env, out_dir, products, Path(scratch))
            except (reuse.Miss, KeyError, TypeError, ValueError) as why:
                reasons.append(f"run {(item.get('workflow_run') or {}).get('id')}: {why}")
    raise reuse.Miss("; ".join(reasons))


def record(args: argparse.Namespace, env: dict[str, str]) -> dict:
    if not reuse.KEY.match(args.key) or not reuse.SHA.match(args.sha):
        raise SystemExit("record: --key must be 64 hex and --sha 40 hex")
    run_id = int(env["GITHUB_RUN_ID"])
    run_attempt = int(env.get("GITHUB_RUN_ATTEMPT", "1"))
    producer_job = args.producer_job or env.get("GITHUB_JOB", "")
    if producer_job not in PRODUCER_JOBS:
        raise SystemExit(f"record: producer_job {producer_job!r} is not one of {', '.join(PRODUCER_JOBS)}")
    if args.prebuilt_manifest:
        src = json.loads(Path(args.prebuilt_manifest).read_text())
        archive_name = str(src["archive"])
        archive_bytes = int(src["bytes"])
        archive_sha256 = str(src["sha256"])
        prov = {
            "ref": str(src.get("ref") or env.get("GITHUB_REF", "")),
            "clean_env": str(src.get("clean_env") or ""),
            "cache_trust": str(src.get("cache_trust") or ""),
        }
        producer_runner = str(src.get("producer_runner") or env.get("RUNNER_NAME", ""))
        product_artifact = args.product_artifact or f"cmux-nightly-prebuilt-app-{run_id}"
    else:
        archive = Path(args.archive)
        archive_name = archive.name
        archive_bytes = archive.stat().st_size
        archive_sha256 = reuse.sha256_file(archive)
        prov = prebuild.provenance(env)
        producer_runner = env.get("RUNNER_NAME", "")
        product_artifact = args.product_artifact or f"{reuse.NIGHTLY_NEXT.product_prefix}{args.sha}"
    manifest = {
        "schema": SCHEMA,
        "recipe": RECIPE,
        "key": args.key,
        "source_sha": args.sha,
        "run_id": run_id,
        "run_attempt": run_attempt,
        "producer_job": producer_job,
        "producer_runner": producer_runner,
        "product_artifact": product_artifact,
        "archive_name": archive_name,
        "archive_bytes": archive_bytes,
        "archive_sha256": archive_sha256,
        "recorded_at": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
        **prov,
    }
    check_manifest(manifest, args.key, run_id)
    if args.prebuilt_manifest:
        check_handoff(src, manifest)
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    return manifest


def summarize(outputs: dict[str, str], key: str, summary: str | None) -> None:
    server = os.environ.get("GITHUB_SERVER_URL", "https://github.com")
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    if outputs.get("hit") == "true":
        url = f"{server}/{repo}/actions/runs/{outputs['source_run_id']}"
        line = (
            f"RC arm64 product reuse: **hit**. Reusing arm64 `cmux.app` from {url} "
            f"(`{outputs['source_sha'][:12]}`, `{outputs['producer_job']}`, key `{key[:16]}`, "
            f"sha256 `{outputs['archive_sha256'][:16]}`); compiling `x86_64` only + `lipo`."
        )
        print(f"::notice title=RC arm64 product reused::{url} at {outputs['source_sha'][:12]}, key {key[:16]}", file=sys.stderr)
    else:
        line = f"RC arm64 product reuse: **miss** ({outputs.get('reason', 'unknown')}); compiling universal."
        print(f"::notice title=RC arm64 product miss::{outputs.get('reason', 'unknown')}", file=sys.stderr)
    if summary:
        try:
            with open(summary, "a", encoding="utf-8") as stream:
                stream.write(line + "\n")
        except OSError:
            pass


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    find = sub.add_parser("lookup")
    find.add_argument("--key", required=True)
    find.add_argument("--source-sha", required=True)
    find.add_argument("--out", required=True)
    find.add_argument("--products", required=True)
    find.add_argument("--timeout", type=float, default=240)
    find.add_argument("--skip", default="")
    find.add_argument("--summary", default=os.environ.get("GITHUB_STEP_SUMMARY"))
    rec = sub.add_parser("record")
    rec.add_argument("--key", required=True)
    rec.add_argument("--sha", required=True)
    rec.add_argument("--out", required=True)
    rec.add_argument("--prebuilt-manifest", default="")
    rec.add_argument("--archive", default="")
    rec.add_argument("--product-artifact", default="")
    rec.add_argument("--producer-job", default="")
    args = parser.parse_args(argv)
    env = dict(os.environ)
    if args.command == "record":
        manifest = record(args, env)
        print(f"record={record_name(args.key)}")
        print(f"archive_sha256={manifest['archive_sha256']}")
        return 0
    outputs: dict[str, str]
    try:
        if args.skip:
            raise reuse.Miss(args.skip)
        api = reuse.Api(
            env.get("GH_TOKEN") or env.get("GITHUB_TOKEN") or "",
            env.get("GITHUB_REPOSITORY", ""),
            env.get("GITHUB_API_URL", "https://api.github.com"),
            time.monotonic() + args.timeout,
        )
        if not api.token:
            raise reuse.Miss("no token to read artifacts with")
        outputs = lookup(api, args.key, args.source_sha, env, Path(args.out), Path(args.products))
    except reuse.Miss as why:
        outputs = {"hit": "false", "reason": " ".join(str(why).split())[:500]}
    except Exception as error:  # noqa: BLE001 - a lookup bug never fails the build
        outputs = {"hit": "false", "reason": f"lookup error: {type(error).__name__}: {error}"[:500]}
    summarize(outputs, args.key, args.summary)
    for name, value in outputs.items():
        print(f"{name}={value}")
    return 0


if __name__ == "__main__":
    os.umask(0o022)
    sys.exit(main())
