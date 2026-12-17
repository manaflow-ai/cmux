#!/usr/bin/env python3
"""Write-once build metadata per app-input digest (clean-sheet CI RFD hq#26225, step 5).

After a nightly-next build is published, writes
<NIGHTLY_NEXT_R2_PREFIX>builds/app/<digest>/manifest.json and the signed Sparkle item
beside it to the bucket the publish already writes, with the publish's own scoped
credentials, only if each key is absent. It cannot fail or change a publish: every
error is logged and the exit code is 0, and each external call has a short timeout.

Environment: APP_INPUT_DIGEST, HEAD_SHA (the commit the digest was computed for),
BUILD_SHA (the commit published), DMG (path of the published dmg), RUN_ID, optional
NOTARY_SUBMISSION_ID; AWS_*, R2_ENDPOINT, NIGHTLY_NEXT_R2_BUCKET, NIGHTLY_NEXT_R2_PREFIX
from the publish step. APPCAST or NIGHTLY_APPCAST optionally names the signed feed;
otherwise it is discovered beside DMG. MANIFEST_UPLOADER overrides the uploader command
(tests).
"""
from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

HERE = Path(__file__).resolve().parent
UPLOADER = HERE / "upload-r2-object.py"
GUARD = HERE / "nightly-next-guard.py"
EXISTS_CODE = 3
TIMEOUT = 20
ITEM = re.compile(rb"<item\b[^>]*>.*?</item\s*>", re.S)


def log(message: str) -> None:
    print(f"app-build-manifest: {message}")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def submission_for(environ, built: str, dmg: Path) -> str | None:
    """Record a lookup hint only. The ID alone cannot prove notarization of these bytes."""
    explicit = environ.get("NOTARY_SUBMISSION_ID", "").strip()
    if explicit:
        return explicit
    # nightly_state_machine.py records the accepted DMG submission in RUNNER_TEMP.
    # Use the same receipt as signed-checkpoint.cjs on the original one-job push.
    # Retries and republish jobs can be serving an artifact from a different run.
    run = environ.get("RUN_ID", "")
    build = run + "01"
    temp = environ.get("RUNNER_TEMP", "")
    if (environ.get("GITHUB_REPOSITORY") != "manaflow-ai/cmux"
            or environ.get("GITHUB_REF") != "refs/heads/nightly-next"
            or environ.get("GITHUB_EVENT_NAME") != "push"
            or environ.get("GITHUB_JOB") != "nightly-next-one"
            or environ.get("GITHUB_RUN_ATTEMPT") != "1"
            or not re.fullmatch(r"[1-9][0-9]{0,19}", run) or environ.get("GITHUB_RUN_ID") != run
            or environ.get("GITHUB_SHA") != built or environ.get("NIGHTLY_BUILD") != build
            or dmg.name != f"cmux-nightly-next-macos-arm64-{build}.dmg" or not os.path.isabs(temp)):
        return None
    receipt = Path(temp) / f"accepted-dmg-{build}"
    try:
        if receipt.is_symlink() or not receipt.is_file():
            return None
        with receipt.open("rb") as stream:
            value = stream.read(38)
    except OSError:
        return None
    if re.fullmatch(rb"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\n?", value, re.I):
        return value.decode("ascii").strip()
    return None


def build_manifest(environ) -> tuple[str, dict]:
    digest = environ.get("APP_INPUT_DIGEST", "").strip()
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise ValueError(f"no usable app-input digest ({digest!r})")
    head, built = environ.get("HEAD_SHA", "").strip(), environ.get("BUILD_SHA", "").strip()
    if not head or head != built:
        raise ValueError("published commit is not the commit the digest was computed for")
    dmg = Path(environ.get("DMG", ""))
    if not dmg.is_file():
        raise ValueError(f"no published artifact at {dmg}")
    return digest, {
        "schema": 1,
        "app_input_digest": digest,
        "commit": built,
        "bundle_sha256": sha256_file(dmg),
        "bundle_name": dmg.name,
        "notarization_submission_id": submission_for(environ, built, dmg),
        "built_at": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "run_id": environ.get("RUN_ID", "").strip() or None,
    }


def put_if_absent(key: str, body: bytes, environ, filename: str, content_type: str) -> str:
    """'written' or 'exists'; raises on any other failure."""
    with tempfile.TemporaryDirectory(prefix="app-build-manifest-") as scratch:
        path = Path(scratch) / filename
        path.write_bytes(body)
        override = environ.get("MANIFEST_UPLOADER")
        if override:
            command = override.split() + [str(path), key]
        else:
            bucket = environ["NIGHTLY_NEXT_R2_BUCKET"]
            run_bounded([sys.executable, str(GUARD), "r2-key", bucket, key], check=True, timeout=TIMEOUT)
            command = [sys.executable, str(UPLOADER), "--file", str(path), "--endpoint-url", environ["R2_ENDPOINT"],
                       "--bucket", bucket, "--key", key, "--content-type", content_type,
                       "--cache-control", "public, max-age=31536000, immutable",
                       "--write-once", "--conflict-exit-code", str(EXISTS_CODE)]
        result = run_bounded(command, timeout=TIMEOUT, check=False)
        if result.returncode == 0:
            return "written"
        if result.returncode == EXISTS_CODE:
            return "exists"
        raise RuntimeError(f"uploader exited {result.returncode}")


def signed_item(environ, dmg: Path) -> bytes:
    """Return this DMG's exact signed item from the local appcast."""
    configured = environ.get("APPCAST", "").strip() or environ.get("NIGHTLY_APPCAST", "").strip()
    if configured:
        candidates = [Path(configured)]
    else:
        candidates = []
        match = re.search(r"-(arm64|x86_64|universal)-[0-9]+\.dmg$", dmg.name)
        if match:
            candidates.append(dmg.parent / f"appcast-{match.group(1)}.xml")
        candidates.extend(sorted(dmg.parent.glob("appcast*.xml")))

    seen = set()
    names = {dmg.name, urllib.parse.quote(dmg.name)}
    for candidate in candidates:
        candidate = candidate.resolve()
        if candidate in seen or not candidate.is_file():
            continue
        seen.add(candidate)
        items = ITEM.findall(candidate.read_bytes())
        matching = [item for item in items if any(name.encode() in item for name in names)]
        if len(matching) == 1:
            return matching[0]
        if len(items) == 1 and not matching and configured:
            raise ValueError(f"signed item in {candidate} does not name {dmg.name}")
    raise ValueError(f"no signed appcast item for {dmg.name}")


def run(environ) -> None:
    digest, manifest = build_manifest(environ)
    key = f"{environ.get('NIGHTLY_NEXT_R2_PREFIX', 'nightly-next/')}builds/app/{digest}/manifest.json"
    body = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode()
    outcome = put_if_absent(key, body, environ, "manifest.json", "application/json")
    log(f"{key}: {outcome}" + (" (kept the first manifest)" if outcome == "exists" else ""))
    try:
        item = signed_item(environ, Path(environ["DMG"]))
        item_key = f"{environ.get('NIGHTLY_NEXT_R2_PREFIX', 'nightly-next/')}builds/app/{digest}/item.xml"
        item_outcome = put_if_absent(item_key, item, environ, "item.xml", "application/xml")
        log(f"{item_key}: {item_outcome}" + (" (kept the first item)" if item_outcome == "exists" else ""))
    except BaseException as error:
        log(f"item skipped: {type(error).__name__}: {error}")


def main() -> int:
    try:
        run(os.environ)
    except BaseException as error:  # never fail or change a publish
        log(f"skipped: {type(error).__name__}: {error}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
