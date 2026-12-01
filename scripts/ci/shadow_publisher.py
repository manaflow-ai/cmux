#!/usr/bin/env python3
"""Shadow publisher (RFD 0217 part 6, hq#26225): what a release that is a pointer move would publish.

Reads only git and the write-once `builds/app/<digest>/manifest.json` store (public reads, no GitHub API):
walks the first-parent commits newest first, takes the newest one whose app-input digest has a manifest, and
writes that pointer to `<prefix>shadow-publisher/latest.json`. Then it compares the pointer with the real feed
(`appcast-arm64.xml`): the hash the feed build's manifest recorded must equal the SHA-256 of the DMG the feed
serves. It publishes nothing people receive and never fails the run: every error ends in a verdict of
"error" and exit 0.

Usage: shadow_publisher.py [--ref REV] [--limit N]
Environment: NIGHTLY_NEXT_FEED_BASE (public base, no secret needed); optional AWS_*, R2_ENDPOINT,
NIGHTLY_NEXT_R2_BUCKET, NIGHTLY_NEXT_R2_PREFIX to write the pointer; optional GITHUB_STEP_SUMMARY.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

HERE = Path(__file__).resolve().parent
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
CMUX = "{https://cmux.com/xml-namespaces/cmux}"
FEED_NAME = "appcast-arm64.xml"
POINTER_KEY = "shadow-publisher/latest.json"
TIMEOUT = 30


def fetch(url: str) -> str:
    request = urllib.request.Request(url, headers={"User-Agent": "cmux-shadow-publisher/1"})
    with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
        return response.read().decode("utf-8", "replace")


def fetch_optional(url: str):
    try:
        return fetch(url)
    except urllib.error.HTTPError as error:
        if error.code in (403, 404):
            return None
        raise


def newest_feed_item(xml_text: str) -> dict:
    """The feed's newest build: highest sparkle:version, with its DMG name and source commit."""
    best = None
    for item in ET.fromstring(xml_text).iter("item"):
        version = (item.findtext(f"{SPARKLE}version") or "").strip()
        enclosure = item.find("enclosure")
        if not version.isdigit() or enclosure is None:
            continue
        if best is None or int(version) > int(best["build"]):
            url = enclosure.get("url", "")
            best = {"build": version, "dmg_url": url, "dmg_name": url.rsplit("/", 1)[-1],
                    "length": int(enclosure.get("length", "0") or 0),
                    "source_commit": (item.findtext(f"{CMUX}sourceCommit") or "").strip() or None}
    if best is None:
        raise ValueError("the feed has no build")
    return best


def pick_pointer(commits, digest_of, manifest_of):
    """The newest commit (iterable, newest first) whose digest has a manifest: (commit, digest, manifest) or None."""
    for commit in commits:
        digest = digest_of(commit)
        if not digest:
            continue
        manifest = manifest_of(digest)
        if manifest:
            return commit, digest, manifest
    return None


def verdict(pointer, feed_item, live_manifest, live_sha256) -> dict:
    """Compare by bundle hash. 'match' needs the live DMG's hash to equal the hash the live build's manifest
    recorded; pointer_is_feed_build says whether the pointer already names that same bundle."""
    out = {"feed_build": feed_item["build"], "feed_bundle": feed_item["dmg_name"]}
    if live_manifest is None:
        out["verdict"] = "no-manifest-for-feed-build"
    elif live_sha256 is None:
        out["verdict"] = "feed-bundle-unreadable"
    elif live_manifest.get("bundle_sha256") != live_sha256:
        out["verdict"] = "MISMATCH"
        out["manifest_sha256"], out["feed_sha256"] = live_manifest.get("bundle_sha256"), live_sha256
    else:
        out["verdict"] = "match"
    if pointer and live_manifest is not None:
        out["pointer_is_feed_build"] = pointer[2].get("bundle_sha256") == live_manifest.get("bundle_sha256")
    return out


def sha256_url(url: str) -> str:
    digest = hashlib.sha256()
    request = urllib.request.Request(url, headers={"User-Agent": "cmux-shadow-publisher/1"})
    with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
        for chunk in iter(lambda: response.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def git_digest(commit: str):
    result = subprocess.run([sys.executable, str(HERE / "app_input_digest.py"), "--ref", commit],
                            capture_output=True, text=True, timeout=120, check=False)
    value = result.stdout.strip()
    return value if re.fullmatch(r"[0-9a-f]{64}", value) else None


def first_parent_commits(ref: str, limit: int) -> list[str]:
    out = subprocess.run(["git", "rev-list", "--first-parent", f"--max-count={limit}", ref],
                         capture_output=True, text=True, check=True).stdout
    return out.split()


def write_pointer(body: dict, environ) -> str:
    if not environ.get("AWS_ACCESS_KEY_ID") or not environ.get("NIGHTLY_NEXT_R2_BUCKET"):
        return "not written (no store credentials)"
    key = environ.get("NIGHTLY_NEXT_R2_PREFIX", "nightly-next/") + POINTER_KEY
    bucket = environ["NIGHTLY_NEXT_R2_BUCKET"]
    subprocess.run([sys.executable, str(HERE / "nightly-next-guard.py"), "r2-key", bucket, key], check=True, timeout=20)
    with tempfile.TemporaryDirectory(prefix="shadow-publisher-") as scratch:
        path = Path(scratch) / "latest.json"
        path.write_text(json.dumps(body, indent=2, sort_keys=True) + "\n")
        subprocess.run([sys.executable, str(HERE / "upload-r2-object.py"), "--file", str(path),
                        "--endpoint-url", environ["R2_ENDPOINT"], "--bucket", bucket, "--key", key,
                        "--content-type", "application/json", "--cache-control", "no-cache, no-store, must-revalidate"],
                       check=True, timeout=60)
    return f"written to {key}"


def run(ref: str, limit: int, environ) -> dict:
    base = environ["NIGHTLY_NEXT_FEED_BASE"].rstrip("/") + "/"

    def manifest_of(digest):
        text = fetch_optional(f"{base}builds/app/{digest}/manifest.json")
        return json.loads(text) if text else None

    feed_item = newest_feed_item(fetch(base + FEED_NAME))
    pointer = pick_pointer(first_parent_commits(ref, limit), git_digest, manifest_of)
    live_manifest = None
    if feed_item["source_commit"]:
        live_digest = git_digest(feed_item["source_commit"])
        live_manifest = manifest_of(live_digest) if live_digest else None
    live_sha = sha256_url(feed_item["dmg_url"]) if live_manifest is not None else None
    result = verdict(pointer, feed_item, live_manifest, live_sha)
    body = {"schema": "cmux-shadow-publisher/v1", "pointer": None, "compare": result}
    if pointer:
        commit, digest, manifest = pointer
        body["pointer"] = {"commit": commit, "app_input_digest": digest, "bundle_name": manifest.get("bundle_name"),
                           "bundle_sha256": manifest.get("bundle_sha256")}
    try:
        body["pointer_store"] = write_pointer(body, environ)
    except BaseException as error:
        body["pointer_store"] = f"not written: {type(error).__name__}"
    return body


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--ref", default="HEAD")
    parser.add_argument("--limit", type=int, default=20)
    args = parser.parse_args()
    try:
        body = run(args.ref, args.limit, os.environ)
    except BaseException as error:  # a shadow never fails the run
        body = {"compare": {"verdict": "error", "error": f"{type(error).__name__}: {error}"}}
    text = json.dumps(body, indent=2, sort_keys=True)
    print(text)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as handle:
            handle.write(f"### Shadow publisher (no behaviour change)\n```json\n{text}\n```\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
