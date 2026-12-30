#!/usr/bin/env python3
"""Release publisher (clean-sheet CI RFD 0217, part 6): pick the release from git and the
manifest store, compare it with the current feed, and optionally publish the picked signed item.

After a feed write on nightly-next it walks the newest first-parent commits, computes each one's
app-input digest (app_input_digest.py), and picks the newest commit whose digest has a build
manifest (<prefix>builds/app/<digest>/manifest.json, written by app_build_manifest.py only after a
notarized publish). That pick is what a merge-event publisher would ship: a commit whose app
inputs match a notarized build needs no build of its own.

It always writes, under <prefix>shadow/ (NIGHTLY_NEXT_R2_PREFIX + "shadow/"):
  shadow/appcast.xml             the picked build's item for comparison
  shadow/compare/<run>.json      one comparison row: the shadow pick vs the build this run published
  shadow/attempts/<run>/<attempt>.json  first observation of each Actions attempt (write once)
  shadow/latest.json             the newest row
Reads only git and the artifact store: zero GitHub API calls. In live mode
(`PUBLISH_LIVE_FEED=true`), it writes the picked item to the real feed only when the current
feed contains that signed item, so an unsigned stub can never become live. Shadow failures remain
non-fatal while a live publication failure is reported to the workflow.

Environment: AWS_*, R2_ENDPOINT, NIGHTLY_NEXT_R2_BUCKET, NIGHTLY_NEXT_R2_PREFIX, RUN_ID, optional
SHADOW_HEAD (default HEAD), SHADOW_DEPTH (default 40), NIGHTLY_FEEDS (real feed name, default
appcast-arm64.xml), SHADOW_PUBLISHED_BUILD and SHADOW_PUBLISHED_SHA (the publishing job's
outputs, paired). Without these outputs a diagnostic run samples the current feed. PUBLISH_LIVE_FEED
(default false). Usage: shadow_release_publisher.py [--dry-run]
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import datetime as dt
import functools
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.error
from pathlib import Path
from typing import Callable, Optional

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import app_input_digest  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

UPLOADER = HERE / "upload-r2-object.py"
GUARD = HERE / "nightly-next-guard.py"
TIMEOUT = 30
SHADOW_DIR = "shadow/"
ITEM = re.compile(rb"<item\b.*?</item>", re.S)
ITEM_SOURCE = re.compile(rb"<cmux:sourceCommit\b[^>]*>\s*([0-9a-fA-F]{40})\s*</cmux:sourceCommit>")
ITEM_VERSION = re.compile(rb"<sparkle:version>\s*(\d+)\s*</sparkle:version>|sparkle:version=\"(\d+)\"")
BUNDLE_BUILD = re.compile(r"-(\d+)\.dmg$")
SHA = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"[0-9a-f]{64}")

Fetch = Callable[[str], Optional[bytes]]


def log(message: str) -> None:
    print(f"shadow-release-publisher: {message}")


def manifest_key(prefix: str, digest: str) -> str:
    return f"{prefix}builds/app/{digest}/manifest.json"


def read_manifest(fetch: Fetch, prefix: str, digest: str) -> dict | None:
    body = fetch(manifest_key(prefix, digest))
    if body is None:
        return None
    manifest = json.loads(body)
    usable = (manifest.get("app_input_digest") == digest and SHA.fullmatch(str(manifest.get("commit", "")))
              and DIGEST.fullmatch(str(manifest.get("bundle_sha256", ""))))
    return manifest if usable else None


def pick(commits: list[str], digest_of: Callable[[str], str], fetch: Fetch, prefix: str) -> dict | None:
    """The newest commit (commits are newest first) whose app-input digest has a usable manifest."""
    for behind, commit in enumerate(commits):
        digest = digest_of(commit)
        manifest = read_manifest(fetch, prefix, digest)
        if manifest is not None:
            return {"commit": commit, "behind": behind, "digest": digest, "built_commit": manifest["commit"],
                    "bundle_sha256": manifest["bundle_sha256"], "bundle_name": manifest.get("bundle_name"),
                    "notarization_submission_id": manifest.get("notarization_submission_id"),
                    "reused_build": manifest["commit"] != commit}
    return None


def items(feed: bytes) -> list[tuple[bytes, int | None, str | None]]:
    found = []
    for match in ITEM.finditer(feed):
        item = match.group(0)
        version = ITEM_VERSION.search(item)
        source = ITEM_SOURCE.search(item)
        build = int(version.group(1) or version.group(2)) if version else None
        found.append((item, build, source.group(1).decode().lower() if source else None))
    return found


def newest_item(feed: bytes | None) -> tuple[bytes, int | None, str | None] | None:
    listed = items(feed) if feed else []
    return max(listed, key=lambda entry: entry[1] or 0) if listed else None


def real_side(feed: bytes | None, digest_of: Callable[[str], str | None], fetch: Fetch, prefix: str,
              *, published: tuple[int, str] | None = None) -> dict:
    if published is not None:
        # The feed may already have rolled past this run, even past its retained items.
        build, source = published
    else:
        _, build, source = newest_item(feed) or (None, None, None)
    digest = digest_of(source) if source else None
    manifest = read_manifest(fetch, prefix, digest) if digest else None
    # A digest is write-once. A later build of the same inputs can have different bytes.
    if manifest and (build is None or bundle_build(manifest) != build):
        manifest = None
    return {"build": build, "source_commit": source, "digest": digest,
            "bundle_sha256": manifest["bundle_sha256"] if manifest else None}


def publication(environ) -> tuple[int, str] | None:
    if "SHADOW_PUBLISHED_BUILD" not in environ and "SHADOW_PUBLISHED_SHA" not in environ:
        return None
    build = environ.get("SHADOW_PUBLISHED_BUILD", "")
    source = environ.get("SHADOW_PUBLISHED_SHA", "")
    if not re.fullmatch(r"[1-9][0-9]*", build) or not SHA.fullmatch(source):
        raise ValueError("incomplete publication receipt")
    return int(build), source


def bundle_build(shadow: dict | None) -> int | None:
    """The build number in the picked bundle's name (<prefix>-<variant>-<run id><attempt>.dmg)."""
    found = BUNDLE_BUILD.search((shadow or {}).get("bundle_name") or "")
    return int(found.group(1)) if found else None


def compare(shadow: dict | None, real: dict, head: str, run_id: str, at: str) -> dict:
    # Without a manifest for this exact build, compare the version in the bundle name.
    shadow_build = bundle_build(shadow)
    if shadow is not None and real["bundle_sha256"] is not None:
        match, match_by = shadow["bundle_sha256"] == real["bundle_sha256"], "bundle_sha256"
    elif shadow_build is not None and real["build"] is not None:
        match, match_by = shadow_build == real["build"], "build"
    else:
        match, match_by = None, None  # unknown: nothing to compare on one side
    return {"schema": 1, "at": at, "run_id": run_id, "head": head, "shadow": shadow, "real": real,
            "shadow_build": shadow_build, "match": match, "match_by": match_by}


def release_plan(head: str, digest: str | None, candidate: dict | None, real: dict) -> dict:
    """Reconcile the requested source, manifest and publication receipt without authorizing work.

    This runs after publication. A missing write-once manifest can mean a dropped
    observation, and both sides can read the same manifest. Neither a miss nor
    agreement here authorizes a build, a skip or a feed update.
    """
    build = bundle_build(candidate)
    if not digest or not DIGEST.fullmatch(digest):
        action = "resolve_inputs"
    elif not candidate or candidate["commit"] != head or candidate["digest"] != digest:
        action = "locate_head_artifact"
    elif not build or not real["build"]:
        action = "resolve_build"
    elif build != real["build"]:
        action = "compare_rebuild" if real["digest"] == digest else "compare_sources"
    elif real["digest"] is None:
        action = "resolve_published_inputs"
    elif real["digest"] != digest:
        action = "compare_sources"
    elif candidate["bundle_sha256"] != real["bundle_sha256"]:
        action = "reconcile_manifest"
    elif not candidate.get("notarization_submission_id"):
        action = "locate_notarization"
    else:
        action = "verify_artifact"
    return {"schema": 1, "mode": "observe", "head": head, "app_input_digest": digest,
            "next": action, "candidate_build": build, "published_build": real["build"]}


def shadow_feed(shadow: dict, real_feed: bytes | None) -> bytes:
    """The real feed's own (signed) item for the picked build's commit if it is still listed; else a stub."""
    item = signed_item(shadow, real_feed)
    if item is None:
        item = (f"<item><title>shadow {shadow['commit'][:12]}</title>"
                f"<cmux:sourceCommit>{shadow['built_commit']}</cmux:sourceCommit>"
                f"<cmux:shadowUnsigned>{shadow['bundle_name'] or ''}</cmux:shadowUnsigned></item>").encode()
    head = (f"<!-- RFD 0217 shadow feed: no app reads this. pick {shadow['commit']} digest {shadow['digest']} "
            f"bundle {shadow['bundle_sha256']} -->\n").encode()
    return (b'<?xml version="1.0" encoding="utf-8"?>\n' + head +
            b'<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" '
            b'xmlns:cmux="https://cmux.com/xml-namespaces/cmux"><channel><title>cmux NEXT shadow</title>\n'
            + item + b"\n</channel></rss>\n")


def signed_item(shadow: dict | None, real_feed: bytes | None) -> bytes | None:
    """Return the picked item's signed XML, or None when the feed does not contain it."""
    if shadow is None:
        return None
    picked_build = bundle_build(shadow)
    def matches(entry: tuple[bytes, int | None, str | None]) -> bool:
        source_matches = entry[2] == shadow["built_commit"] and (picked_build is None or entry[1] == picked_build)
        build_matches = entry[2] is None and picked_build is not None and entry[1] == picked_build
        return source_matches or build_matches
    return next((entry[0] for entry in items(real_feed or b"") if matches(entry)), None)


# ---- git and the store (not unit-tested: thin wrappers) ----

def first_parent(head: str, depth: int) -> list[str]:
    return app_input_digest.git("rev-list", "--first-parent", f"--max-count={depth}", head).split()


def digest_or_none(commit: str) -> str | None:
    try:
        return app_input_digest.digest_for(commit)
    except subprocess.CalledProcessError:
        return None  # the commit (or a blob) is not in this clone


def _uploader():
    spec = importlib.util.spec_from_file_location("upload_r2_object", UPLOADER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def store_fetch(environ) -> Fetch:
    environ["R2_ENDPOINT"], environ["NIGHTLY_NEXT_R2_BUCKET"]  # fail before any git work when unset
    module = _uploader()

    def fetch(key: str) -> bytes | None:
        args = argparse.Namespace(endpoint_url=environ["R2_ENDPOINT"], bucket=environ["NIGHTLY_NEXT_R2_BUCKET"],
                                  key=key, cache_control="no-cache", content_type="application/octet-stream")
        amz_date = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        request = module._build_signed_request(args, b"", amz_date, method="GET")
        try:
            with module._open_signed_request(request, timeout=TIMEOUT) as response:
                return response.read()
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return None
            raise
    return fetch


def store_put(environ, key: str, body: bytes, content_type: str) -> None:
    bucket = environ["NIGHTLY_NEXT_R2_BUCKET"]
    run_bounded([sys.executable, str(GUARD), "r2-key", bucket, key], check=True, timeout=TIMEOUT)
    with tempfile.TemporaryDirectory(prefix="shadow-publisher-") as scratch:
        path = Path(scratch) / "body"
        path.write_bytes(body)
        run_bounded([sys.executable, str(UPLOADER), "--file", str(path), "--endpoint-url", environ["R2_ENDPOINT"],
                        "--bucket", bucket, "--key", key, "--content-type", content_type,
                        "--cache-control", "no-cache"], check=True, timeout=TIMEOUT)


def workflow_attempt(environ, run_id: str) -> int | None:
    """Join to the prebuild observation only when Actions confirms the run identity."""
    attempt = environ.get("GITHUB_RUN_ATTEMPT", "")
    if (re.fullmatch(r"[1-9][0-9]{0,19}", run_id) and re.fullmatch(r"[1-9][0-9]{0,8}", attempt)
            and environ.get("GITHUB_RUN_ID") == run_id):
        return int(attempt)
    return None


def record_attempt(environ, base: str, row: dict) -> None:
    """Retain the first comparison per Actions attempt, even after a later rerun replaces compare/<run>."""
    run_id = row["run_id"]
    attempt = workflow_attempt(environ, run_id)
    if attempt is None:
        return
    # Reuse the manifest writer's prefix guard and conditional create. Only
    # the existing shadow outputs above are required from this job.
    from app_build_manifest import put_if_absent
    key = f"{base}attempts/{run_id}/{attempt}.json"
    body = (json.dumps(dict(row, run_attempt=attempt), sort_keys=True) + "\n").encode()
    outcome = put_if_absent(key, body, {k: environ[k] for k in ("NIGHTLY_NEXT_R2_BUCKET", "R2_ENDPOINT")})
    log(f"attempt {key}: {outcome}")


def run(environ, dry_run: bool) -> dict:
    prefix = environ.get("NIGHTLY_NEXT_R2_PREFIX", "nightly-next/")
    if not prefix.startswith("nightly-next/"):
        raise ValueError(f"refusing prefix {prefix!r}")
    # Keep one observation per key per run, including misses on adjacent commits.
    fetch = functools.lru_cache(maxsize=128)(store_fetch(environ))
    digest = functools.lru_cache(maxsize=128)(digest_or_none)
    head = app_input_digest.git("rev-parse", environ.get("SHADOW_HEAD", "HEAD")).strip()
    commits = first_parent(head, int(environ.get("SHADOW_DEPTH", "40")))
    published = publication(environ)
    feeds = environ.get("NIGHTLY_FEEDS", "").split()
    feed_name = next((name for name in feeds if name == "appcast-arm64.xml"),
                     feeds[0] if feeds else "appcast-arm64.xml")
    with ThreadPoolExecutor(max_workers=2) as pool:
        shadow_fut = pool.submit(pick, commits, lambda c: digest(c) or "", fetch, prefix)
        feed_fut = pool.submit(fetch, prefix + feed_name)
        shadow = shadow_fut.result()
        real_feed = feed_fut.result()
    real = real_side(real_feed, digest, fetch, prefix, published=published)
    run_id = environ.get("RUN_ID", "") or "local"
    row = compare(shadow, real, head, run_id, dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
    live = environ.get("PUBLISH_LIVE_FEED", "").lower() == "true"
    row["comparison_target"] = "publication" if published else "current_feed"
    # This job can load a different overlay from decide. Its revision is diagnostic only.
    infra_sha = environ.get("CI_INFRA_SHA", "")
    if SHA.fullmatch(infra_sha):
        row["ci_infra_sha"] = infra_sha
    attempt = workflow_attempt(environ, run_id)
    if attempt is not None:
        row["run_attempt"] = attempt
    row["plan"] = release_plan(head, digest(head), shadow, real)
    log(json.dumps(row, sort_keys=True))
    if live and not dry_run:
        item = signed_item(shadow, real_feed)
        if item is None:
            raise RuntimeError("live publication refused: picked commit has no signed item in the current feed")
        store_put(environ, prefix + feed_name, shadow_feed(shadow, real_feed), "application/xml")
        log(f"published {prefix}{feed_name} from signed commit {shadow['built_commit']}")
    if dry_run:
        return row
    body = (json.dumps(row, indent=2, sort_keys=True) + "\n").encode()
    base = prefix + SHADOW_DIR
    try:
        puts = [
            (f"{base}compare/{run_id}.json", body, "application/json"),
            (f"{base}latest.json", body, "application/json"),
        ]
        if shadow is not None:
            puts.append((f"{base}{feed_name}", shadow_feed(shadow, real_feed), "application/xml"))
        with ThreadPoolExecutor(max_workers=len(puts)) as pool:
            futs = [pool.submit(store_put, environ, key, payload, content_type) for key, payload, content_type in puts]
            for fut in futs:
                fut.result()
        log(f"wrote {base}compare/{run_id}.json, {base}latest.json" + (f", {base}{feed_name}" if shadow else ""))
    finally:
        # The attempt records the comparison, independent of delivery to mutable shadow keys.
        try:
            record_attempt(environ, base, row)
        except Exception as error:
            log(f"attempt history unavailable: {type(error).__name__}")
    return row


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args(argv)
    try:
        run(os.environ, args.dry_run)
    except BaseException as error:
        log(f"skipped: {type(error).__name__}: {error}")
        if os.environ.get("PUBLISH_LIVE_FEED", "").lower() == "true" and not args.dry_run:
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
