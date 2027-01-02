#!/usr/bin/env python3
"""Publish the bounded shipped-build window used by cross-version CI.

Publish jobs call this after a build is accepted.  The object is public so
headless pair runners can resolve it without credentials.  Updates use the
same compare-and-swap uploader as the other R2 publication paths, so concurrent
publish jobs never lose an entry or overwrite a newer snapshot.
"""
from __future__ import annotations

import argparse
import atexit
import datetime as datetime_module
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path
from typing import Any

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
import deadline_http  # noqa: E402

_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
atexit.register(_HTTP_POOL.close)
_ORIG_DEADLINE_REQUEST = deadline_http.request


DEFAULT_PUBLIC_BASE = "https://files.cmux.com"
DEFAULT_BUCKET = "cmux-binaries"
DEFAULT_MAX_ENTRIES = 10
CONFLICT_EXIT_CODE = 75
SURFACE_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,63}$")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")


class LedgerError(RuntimeError):
    """The shipped ledger cannot be read or written safely."""


def _now() -> str:
    return datetime_module.datetime.now(datetime_module.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def _public_url(public_base: str, surface: str) -> str:
    if not SURFACE_RE.fullmatch(surface):
        raise LedgerError(f"invalid shipped-window surface: {surface!r}")
    return f"{public_base.rstrip('/')}/shipped/{surface}.json"


def _fetch(url: str) -> bytes | None:
    # deadline_http bounds the whole read by 60 s, where urlopen(timeout=60) bounded each socket wait only.
    request = urllib.request.Request(url, headers={"User-Agent": "cmux-shipped-window/1"})
    try:
        if deadline_http.request is not _ORIG_DEADLINE_REQUEST:
            status, body, _headers = deadline_http.request(request, 60)
        else:
            status, body, _headers = _HTTP_POOL.request(request, 60)
    except (OSError, ValueError) as error:
        raise LedgerError(f"could not read shipped ledger {url}: {error}") from error
    if status == 404:
        return None
    if status >= 400:
        raise LedgerError(f"could not read shipped ledger {url}: HTTP {status}")
    return body


def _entry(entry: dict[str, Any]) -> dict[str, str]:
    required = ("commit", "build", "shipped_at", "source")
    if any(not isinstance(entry.get(key), str) or not entry[key] for key in required):
        raise LedgerError("each shipped-window entry needs non-empty commit, build, shipped_at and source strings")
    commit = entry["commit"].lower()
    if not COMMIT_RE.fullmatch(commit):
        raise LedgerError(f"invalid shipped-window commit: {entry['commit']!r}")
    return {key: entry[key] for key in required} | {"commit": commit}


def parse_ledger(raw: bytes | None, *, max_entries: int = DEFAULT_MAX_ENTRIES) -> list[dict[str, str]]:
    """Decode a ledger and return its bounded, newest-first entries."""
    if raw is None or not raw.strip():
        return []
    try:
        document = json.loads(raw)
    except json.JSONDecodeError as error:
        raise LedgerError(f"shipped ledger is not JSON: {error}") from error
    if document.get("version") != 1 or not isinstance(document.get("builds"), list):
        raise LedgerError("shipped ledger must be version 1 with a builds array")
    entries = [_entry(item) for item in document["builds"] if isinstance(item, dict)]
    if len(entries) != len(document["builds"]):
        raise LedgerError("shipped ledger builds must contain only objects")
    return entries[:max_entries]


def merge_entry(entries: list[dict[str, str]], new_entry: dict[str, str], *, max_entries: int = DEFAULT_MAX_ENTRIES) -> list[dict[str, str]]:
    """Put one successful publication first, deduplicating by commit and build."""
    candidate = _entry(new_entry)
    retained = [item for item in entries if item["commit"] != candidate["commit"] and item["build"] != candidate["build"]]
    return [candidate, *retained][:max_entries]


def encode_ledger(entries: list[dict[str, str]]) -> bytes:
    document = {"version": 1, "builds": entries}
    return (json.dumps(document, indent=2, sort_keys=False) + "\n").encode("utf-8")


def _uploader() -> Path:
    return Path(__file__).with_name("upload-r2-object.py")


def publish(
    *,
    surface: str,
    commit: str,
    build: str,
    source: str,
    shipped_at: str | None = None,
    public_base: str = DEFAULT_PUBLIC_BASE,
    endpoint: str,
    bucket: str = DEFAULT_BUCKET,
    max_entries: int = DEFAULT_MAX_ENTRIES,
    attempts: int = 5,
) -> dict[str, Any]:
    """Read, merge and atomically publish one surface ledger."""
    if not COMMIT_RE.fullmatch(commit.lower()):
        raise LedgerError(f"invalid shipped-window commit: {commit!r}")
    if not build or not source:
        raise LedgerError("build and source are required")
    if max_entries < 1:
        raise LedgerError("max_entries must be positive")
    entry = {"commit": commit.lower(), "build": build, "shipped_at": shipped_at or _now(), "source": source}
    url = _public_url(public_base, surface)
    key = f"shipped/{surface}.json"
    for attempt in range(1, attempts + 1):
        current = _fetch(url)
        entries = parse_ledger(current, max_entries=max_entries)
        merged = merge_entry(entries, entry, max_entries=max_entries)
        payload = encode_ledger(merged)
        with tempfile.NamedTemporaryFile(prefix="shipped-window-", suffix=".json", delete=False) as temporary:
            temporary.write(payload)
            path = temporary.name
        try:
            mode = ["--write-once"] if current is None else ["--replace-sha256", hashlib.sha256(current).hexdigest()]
            command = [
                sys.executable,
                str(_uploader()),
                "--file",
                path,
                "--endpoint-url",
                endpoint,
                "--bucket",
                bucket,
                "--key",
                key,
                "--content-type",
                "application/json",
                "--cache-control",
                "no-cache, no-store, must-revalidate",
                "--conflict-exit-code",
                str(CONFLICT_EXIT_CODE),
                *mode,
            ]
            environment = os.environ.copy()
            result = subprocess.run(command, text=True, capture_output=True, env=environment, check=False)
        finally:
            os.unlink(path)
        if result.returncode == 0:
            return {"surface": surface, "url": url, "entries": len(merged), "attempt": attempt}
        if result.returncode != CONFLICT_EXIT_CODE:
            detail = (result.stderr or result.stdout).strip()
            raise LedgerError(f"R2 shipped ledger upload failed with exit {result.returncode}: {detail}")
    raise LedgerError(f"R2 shipped ledger stayed busy after {attempts} compare-and-swap attempts")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    publish_parser = subparsers.add_parser("publish", help="append a shipped build and publish the ledger")
    publish_parser.add_argument("--surface", required=True)
    publish_parser.add_argument("--commit", required=True)
    publish_parser.add_argument("--build", required=True)
    publish_parser.add_argument("--source", required=True)
    publish_parser.add_argument("--shipped-at", default=None)
    publish_parser.add_argument("--public-base", default=os.environ.get("SHIPPED_WINDOW_PUBLIC_BASE", DEFAULT_PUBLIC_BASE))
    publish_parser.add_argument("--endpoint", default=os.environ.get("R2_ENDPOINT", ""))
    publish_parser.add_argument("--bucket", default=os.environ.get("SHIPPED_WINDOW_BUCKET", DEFAULT_BUCKET))
    publish_parser.add_argument("--max-entries", type=int, default=DEFAULT_MAX_ENTRIES)
    publish_parser.add_argument("--attempts", type=int, default=5)
    args = parser.parse_args(argv)
    try:
        if not args.endpoint:
            raise LedgerError("R2 endpoint is required")
        result = publish(
            surface=args.surface,
            commit=args.commit,
            build=args.build,
            source=args.source,
            shipped_at=args.shipped_at,
            public_base=args.public_base,
            endpoint=args.endpoint,
            bucket=args.bucket,
            max_entries=args.max_entries,
            attempts=args.attempts,
        )
    except LedgerError as error:
        print(f"shipped-window: {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
