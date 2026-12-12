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
  - Look up the identity-neutral `nightly-arm64-product` fingerprint key.
  - Verify run, producer job, provenance (ref/clean_env/cache_trust), archive size, and SHA-256.
  - Safely unpack the arm64 cmux.app (+ dSYMs) into a staging directory so app-build-release.sh can
    compile ONLY x86_64 and lipo-merge into a universal app (falling back to a full universal build
    on any miss or merge problem).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sys
import tempfile
import time
import urllib.parse
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import dev_release_product_reuse as reuse  # noqa: E402
import nightly_prebuild as prebuild  # noqa: E402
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


def allowed_product_artifacts(run_id: int, source_sha: str) -> tuple[str, ...]:
    return (
        f"cmux-nightly-prebuilt-app-{run_id}",
        f"{reuse.NIGHTLY_NEXT.product_prefix}{source_sha}",
    )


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
    if manifest.get("run_id") != run_id:
        raise reuse.Miss("the record names another run than the one that uploaded it")
    sha = str(manifest.get("source_sha", ""))
    if not reuse.SHA.match(sha):
        raise reuse.Miss("the record has no valid source_sha")
    product_artifact = str(manifest.get("product_artifact", ""))
    if product_artifact not in allowed_product_artifacts(run_id, sha):
        raise reuse.Miss(f"unexpected product artifact {product_artifact!r}")
    if not reuse.DIGEST.match(str(manifest.get("archive_sha256", ""))):
        raise reuse.Miss("the record has no valid archive_sha256")
    archive_name = str(manifest.get("archive_name", ""))
    if not archive_name or "/" in archive_name or archive_name.startswith(".") or not archive_name.endswith(".tar.gz"):
        raise reuse.Miss(f"invalid archive name {archive_name!r}")
    size = manifest.get("archive_bytes")
    if not isinstance(size, int) or not 0 < size <= reuse.MAX_ARCHIVE_BYTES:
        raise reuse.Miss(f"archive size {size!r} is out of range")
    job_name = manifest.get("producer_job")
    if job_name not in PRODUCER_JOBS:
        raise reuse.Miss(f"producer job {job_name!r} is not one of {', '.join(PRODUCER_JOBS)}")
    problems = producer_provenance_problems(manifest)
    if problems:
        raise reuse.Miss("untrusted provenance: " + "; ".join(problems))


def check_producer_job(jobs: list[dict], run_id: int, expected_job: str) -> None:
    matched = [job for job in jobs if job.get("name") == expected_job]
    if not any(job.get("status") == "completed" and job.get("conclusion") == "success" for job in matched):
        states = ", ".join(f"{j.get('name')}: {j.get('conclusion') or j.get('status')}" for j in matched)
        raise reuse.Miss(f"run {run_id}'s {expected_job} did not succeed ({states or 'missing'})")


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


def try_record(api: reuse.Api, item: dict, key: str, repo: str, out_dir: Path, products: Path, scratch: Path) -> dict[str, str]:
    run_id = int(item["workflow_run"]["id"])
    check_run(api.json(f"actions/runs/{run_id}"), repo)
    jobs = api.json(f"actions/runs/{run_id}/jobs?filter=latest&per_page=100").get("jobs", [])
    manifest = reuse.read_record(api, item, scratch)
    check_manifest(manifest, key, run_id)
    check_producer_job(jobs, run_id, manifest["producer_job"])
    query = urllib.parse.urlencode({"name": manifest["product_artifact"], "per_page": 10})
    artifacts = [
        a for a in api.json(f"actions/runs/{run_id}/artifacts?{query}").get("artifacts", [])
        if a.get("name") == manifest["product_artifact"] and not a.get("expired")
    ]
    if len(artifacts) != 1:
        raise reuse.Miss(f"run {run_id} has no unexpired {manifest['product_artifact']}")
    bundle = scratch / f"product-{artifacts[0].get('id')}.zip"
    api.download(artifacts[0]["archive_download_url"], bundle)
    archive: Path | None = None
    try:
        archive = reuse.extract_verified(bundle, manifest, out_dir)
    finally:
        bundle.unlink(missing_ok=True)
    try:
        nightly_pack.unpack(archive, products)
    finally:
        if archive is not None:
            archive.unlink(missing_ok=True)
    return {
        "hit": "true",
        "products_dir": str(products),
        "source_run_id": str(run_id),
        "source_sha": manifest["source_sha"],
        "archive_sha256": manifest["archive_sha256"],
        "producer_job": manifest["producer_job"],
    }


def lookup(api: reuse.Api, key: str, env: dict[str, str], out_dir: Path, products: Path) -> dict[str, str]:
    consumer_guard(env)
    if not reuse.KEY.match(key):
        raise reuse.Miss(f"{key!r} is not a 64-hex product key")
    repository_id = env.get("GITHUB_REPOSITORY_ID", "").strip()
    if not repository_id:
        raise reuse.Miss("GITHUB_REPOSITORY_ID is not set")
    query = urllib.parse.urlencode({"name": record_name(key), "per_page": 30})
    records = trusted_records(api.json(f"actions/artifacts?{query}").get("artifacts", []), key, repository_id)
    if not records:
        raise reuse.Miss("no nightly-next arm64 product was recorded for these inputs")
    reasons: list[str] = []
    with tempfile.TemporaryDirectory(prefix="cmux-rc-arm64-product-") as scratch:
        for item in records[:CANDIDATES]:
            try:
                return try_record(api, item, key, env["GITHUB_REPOSITORY"], out_dir, products, Path(scratch))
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
        outputs = lookup(api, args.key, env, Path(args.out), Path(args.products))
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
