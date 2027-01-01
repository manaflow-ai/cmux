#!/usr/bin/env python3
"""Prepare a commit's cmux-tui prefix from its published tree, with no build.

A cmux-tui artifacts run whose tree key another run owns builds nothing
(tree-owner-wait defers to that owner), and a run whose tree key is already
published skips its build. Neither used to write cmux-tui/<sha>/manifest.json,
so the commit answered 404: 14 of the 17 first-parent feat-cmux-next commits
from ed8510c8 to f8a39fdd had none (2026-11-13). This script prepares that
prefix from the bytes the tree's publishing commit already published: the
tree key covers every cmux-tui input, so those bytes are this commit's build.

It writes nothing unless every object it names answers 200 now: the tree's
completion.json and source.json, the publishing commit's manifest, and every
binary that manifest lists, each with the SHA-256 the manifest names. A
deferring run whose owner has not finished therefore writes no manifest that
points at missing objects; the owner re-runs it once the tree is published
(scripts/ci/cmux_tui_tree_handoff.py --published), and that attempt adopts.

The manifest is this commit's own: commit and sourceCommit are <sha>, and the
calling run attests it (installers verify the attestation against the commit
they expect, so only a run of <sha> can write it). adoptedFrom names the
publishing commit and tree key.

usage: adopt_cmux_tui_commit.py --sha SHA --tree-key KEY --out DIR
           --commit-time ISO --run-url URL [--source-repository URL]
exit 0: DIR holds manifest.json, source-manifest.json and every binary
exit 1: not published yet (a 404); DIR is left empty
exit 3: a read failure or bytes that do not match; DIR is left empty

usage: adopt_cmux_tui_commit.py same-publication OURS PUBLISHED
One commit pushed to two branches at once starts two runs that each adopt it
(the app FFI re-pin pushes its signed commit to its staging ref, then to
app-ffi-repin: runs 43596039910 and 43596045323, 2026-11-14). The two manifests
differ only in attestationUrl, the run that wrote them, so the later write-once
upload hit the earlier one, went red, and land-judge held the re-pin PR while
the base's FFI pin check went red past its 2 h. The later run keeps the
earlier publication when it is the same adoption by another run of this
repository.
exit 0: PUBLISHED is OURS written by another run; exit 1: it is not (named)
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.client
import json
import os
import re
import shutil
import sys
import tempfile
from datetime import datetime
from pathlib import Path
from typing import Callable
from urllib.error import URLError
from urllib.request import Request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import deadline_http  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=8)

BASE = "https://files.cmux.com/cmux-tui"
HEX40 = re.compile(r"[0-9a-f]{40}")
HEX64 = re.compile(r"[0-9a-f]{64}")
BINARY_NAME = re.compile(r"cmux-tui-[A-Za-z0-9._-]+")
# A whole read, a 100 MB binary included (the publisher's took about a second each from a runner).
READ_SECONDS = 300

Fetch = Callable[[str], bytes]


class NotPublished(Exception):
    """An object the manifest needs answers 404: the tree is not published yet."""


class AdoptError(Exception):
    """A read failed, or published bytes do not match what names them."""


def fetch_url(url: str) -> bytes:
    # deadline_http sends a User-Agent of its own: files.cmux.com answers urllib's default with 403.
    req = Request(url, headers={"Cache-Control": "no-cache"})
    try:
        if deadline_http.request is _ORIG_DEADLINE_REQUEST:
            status, body, _ = _HTTP_POOL.request(req, READ_SECONDS)
        else:
            status, body, _ = deadline_http.request(req, READ_SECONDS)
    except (URLError, http.client.HTTPException, OSError) as error:
        raise AdoptError(f"could not read {url}: {error}") from error
    if status == 404:
        raise NotPublished(f"{url} answers 404")
    if status != 200:
        raise AdoptError(f"could not read {url}: HTTP {status}")
    return body


def _json(url: str, fetch: Fetch) -> dict:
    try:
        value = json.loads(fetch(url))
    except json.JSONDecodeError as error:
        raise AdoptError(f"{url} is not JSON: {error}") from error
    if not isinstance(value, dict):
        raise AdoptError(f"{url} is not a JSON object")
    return value


def adopt(
    sha: str,
    tree_key: str,
    out: Path,
    *,
    commit_time: str,
    run_url: str,
    source_repository: str = "https://github.com/manaflow-ai/cmux",
    fetch: Fetch = fetch_url,
) -> dict:
    """Fill `out` with the commit prefix of `sha` and return its manifest.

    Raises NotPublished or AdoptError, and then `out` holds nothing new."""
    if not HEX40.fullmatch(sha) or not HEX40.fullmatch(tree_key):
        raise ValueError("sha and tree key must be 40 lowercase hex")
    tree = f"{BASE}/tree/{tree_key}"
    # completion.json is the tree's last object: the owner wrote every other one first.
    # Overlap completion.json and source.json reads (2 -> 1 RTT), checking completion first
    # so NotPublished / AdoptError precedence is unchanged.
    with ThreadPoolExecutor(max_workers=2) as pool:
        completion_fut = pool.submit(_json, f"{tree}/completion.json", fetch)
        source_fut = pool.submit(_json, f"{tree}/source.json", fetch)
        completion = completion_fut.result()
        if completion.get("key") != tree_key:
            raise AdoptError(f"{tree}/completion.json names key {completion.get('key')!r}")
        source = source_fut.result()
    publisher = source.get("commit")
    if source.get("key") != tree_key or not isinstance(publisher, str) or not HEX40.fullmatch(publisher):
        raise AdoptError(f"{tree}/source.json does not name key {tree_key} and a publishing commit")
    manifest_url = f"{BASE}/{publisher}/manifest.json"

    def _fetch_optional_addon() -> dict:
        try:
            return _json(f"{tree}/completion-linux-aarch64.json", fetch)
        except NotPublished:
            return {}

    with ThreadPoolExecutor(max_workers=2) as pool:
        manifest_fut = pool.submit(fetch, manifest_url)
        addon_fut = pool.submit(_fetch_optional_addon)
        raw_manifest = manifest_fut.result()
        try:
            published = json.loads(raw_manifest)
        except json.JSONDecodeError as error:
            raise AdoptError(f"{manifest_url} is not JSON: {error}") from error
        if not isinstance(published, dict) or published.get("commit") != publisher or published.get("sourceCommit") != publisher:
            raise AdoptError(f"{manifest_url} is not the manifest of {publisher}")
        binaries = published.get("binaries")
        if not isinstance(binaries, dict) or not binaries:
            raise AdoptError(f"{manifest_url} lists no binaries")
        for name, digest in binaries.items():
            if not BINARY_NAME.fullmatch(name) or not isinstance(digest, str) or not HEX64.fullmatch(digest):
                raise AdoptError(f"{manifest_url} has a malformed entry {name!r}")
        # The tree's own copies are the publisher's: a tree whose source.json names
        # other bytes than the publisher's manifest is not this commit's build.
        for name, digest in (source.get("binaries") or {}).items():
            if name in binaries and binaries[name] != digest:
                raise AdoptError(f"{tree}/source.json and {manifest_url} disagree on {name}")
        marker = addon_fut.result()

    # RFD 0200: a tree a lane published holds x86_64 Linux only; the trunk run that adopted it built aarch64 Linux
    # and attested it in completion-linux-aarch64.json (completion.json and completion-linux.json are write-once).
    # Those binaries live under the tree, not under the publisher's commit prefix, and join the manifest here.
    addon: dict[str, str] = {}
    if marker:
        if marker.get("key") != tree_key or not isinstance(marker.get("binaries"), dict):
            raise AdoptError(f"{tree}/completion-linux-aarch64.json names key {marker.get('key')!r}")
        for name, digest in marker["binaries"].items():
            if not BINARY_NAME.fullmatch(name) or not isinstance(digest, str) or not HEX64.fullmatch(digest):
                raise AdoptError(f"{tree}/completion-linux-aarch64.json has a malformed entry {name!r}")
            if name in binaries and binaries[name] != digest:
                raise AdoptError(f"{tree}/completion-linux-aarch64.json and {manifest_url} disagree on {name}")
            if name not in binaries:
                addon[name] = digest
    binaries = {**binaries, **addon}

    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent, prefix=f".{out.name}.") as staging_name:
        staging = Path(staging_name)
        ordered_items = sorted(binaries.items())

        def _stage_binary(item: tuple[str, str]) -> None:
            name, digest = item
            url = f"{tree}/{name}" if name in addon else f"{BASE}/{publisher}/{name}"
            data = fetch(url)
            actual = hashlib.sha256(data).hexdigest()
            if actual != digest:
                raise AdoptError(f"{url} has SHA-256 {actual}, its manifest names {digest}")
            path = staging / name
            path.write_bytes(data)
            path.chmod(0o755)

        if len(ordered_items) <= 1:
            for item in ordered_items:
                _stage_binary(item)
        else:
            with ThreadPoolExecutor(max_workers=min(6, len(ordered_items))) as pool:
                list(pool.map(_stage_binary, ordered_items))
        manifest = {
            "commit": sha,
            # As the publish job writes it: the commit time keeps a re-run's upload byte-identical.
            "builtAt": datetime.fromisoformat(commit_time).isoformat(),
            "sourceRepository": source_repository,
            "sourceCommit": sha,
            "attestationUrl": run_url,
            "releaseUrl": None,
            "license": published.get("license", "GPL-3.0-or-later"),
            "runtimeByBinary": published.get("runtimeByBinary", {}),
            "binaries": dict(sorted(binaries.items())),
            "adoptedFrom": {"commit": publisher, "treeKey": tree_key, "manifest": manifest_url},
        }
        (staging / "manifest.json").write_text(manifest_text(manifest))
        # The publisher's manifest bytes, for the caller's attestation check of the source.
        (staging / "source-manifest.json").write_bytes(raw_manifest)
        for path in staging.iterdir():
            shutil.move(str(path), out / path.name)
    return manifest


def manifest_text(manifest: dict) -> str:
    """The manifest as JSON whose text has one "commit" key: this commit's.

    cmux.com serves install-static.sh by its sha256 forever, and that script finds the commit with sed, line by line.
    A second one (adoptedFrom's) makes it stop with "manifest has no commit" on every Mac. The inner key is written
    with a JSON escape, so it is the same key to every JSON reader and no match for that sed.
    """
    text = json.dumps(manifest, indent=2)
    head, mark, tail = text.partition('"adoptedFrom"')
    text = head + mark + tail.replace('"commit"', '"\\u0063ommit"', 1)
    if json.loads(text) != manifest:
        raise AdoptError("the manifest's text does not read back as the manifest")
    return text + "\n"


def same_publication(ours: dict, published: dict) -> str | None:
    """None when `published` is `ours` as another run of the same repository wrote it, else why not."""
    source = ours.get("sourceRepository")
    run = re.compile(re.escape(f"{source}/actions/runs/") + r"[0-9]+")
    attestation = published.get("attestationUrl")
    if not isinstance(source, str) or not isinstance(attestation, str) or not run.fullmatch(attestation):
        return f"its attestationUrl {attestation!r} is not a run of {source}"
    if not ours.get("adoptedFrom"):
        return "this run's manifest is not an adoption"
    for field in sorted(set(ours) | set(published)):
        if field != "attestationUrl" and ours.get(field) != published.get(field):
            return f"{field} differs"
    return None


def main_same_publication(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: adopt_cmux_tui_commit.py same-publication OURS PUBLISHED", file=sys.stderr)
        return 2
    try:
        ours, published = (json.loads(Path(path).read_text()) for path in argv)
    except (OSError, json.JSONDecodeError) as error:
        print(f"could not read a manifest: {error}")
        return 1
    if not isinstance(ours, dict) or not isinstance(published, dict):
        print("a manifest is not a JSON object")
        return 1
    reason = same_publication(ours, published)
    if reason:
        print(f"the published manifest is another publication: {reason}")
        return 1
    print(f"the published manifest is this adoption, written by {published['attestationUrl']}")
    return 0


def main(argv: list[str]) -> int:
    if argv[:1] == ["same-publication"]:
        return main_same_publication(argv[1:])
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--tree-key", required=True)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--commit-time", required=True)
    parser.add_argument("--run-url", required=True)
    parser.add_argument("--source-repository", default="https://github.com/manaflow-ai/cmux")
    args = parser.parse_args(argv)
    try:
        manifest = adopt(args.sha, args.tree_key, args.out, commit_time=args.commit_time,
                         run_url=args.run_url, source_repository=args.source_repository)
    except NotPublished as error:
        print(f"tree {args.tree_key} is not published yet: {error}; nothing written")
        return 1
    except AdoptError as error:
        print(f"::error title=commit manifest not adopted::{error}; nothing written")
        return 3
    print(f"Prepared cmux-tui/{args.sha}/ from tree {args.tree_key} "
          f"(published by {manifest['adoptedFrom']['commit']}): {len(manifest['binaries'])} binaries")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
