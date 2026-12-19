#!/usr/bin/env python3
"""Append one shipped build to the public cross-version ledger.

The ledger is a small JSON array at ``shipped/<surface>.json``.  Publishers
share the object, so updates use the existing R2 uploader's read/compare-and-
swap write support and retry when another publisher wins the race.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from typing import Any


MAX_ENTRIES = 10
FIELDS = ("commit", "build", "shipped_at", "source")
COMMIT = re.compile(r"[0-9a-f]{40}")
SURFACE = re.compile(r"[a-z0-9][a-z0-9._-]*")


class LedgerError(ValueError):
    """The ledger or the proposed entry does not meet the public schema."""


def _timestamp(value: Any, *, where: str) -> dt.datetime:
    if not isinstance(value, str) or not value:
        raise LedgerError(f"{where}.shipped_at must be a non-empty ISO-8601 timestamp")
    text = value[:-1] + "+00:00" if value.endswith("Z") else value
    try:
        parsed = dt.datetime.fromisoformat(text)
    except ValueError as error:
        raise LedgerError(f"{where}.shipped_at is not ISO-8601: {value!r}") from error
    if parsed.tzinfo is None:
        raise LedgerError(f"{where}.shipped_at must include a timezone")
    return parsed.astimezone(dt.timezone.utc)


def validate_entry(entry: Any, *, where: str = "entry") -> dict[str, str]:
    if not isinstance(entry, dict):
        raise LedgerError(f"{where} must be an object")
    if set(entry) != set(FIELDS):
        raise LedgerError(f"{where} must contain exactly {', '.join(FIELDS)}")
    commit = entry["commit"]
    if not isinstance(commit, str) or COMMIT.fullmatch(commit) is None:
        raise LedgerError(f"{where}.commit must be a 40-character lowercase commit")
    for field in ("build", "source"):
        if not isinstance(entry[field], str) or not entry[field].strip():
            raise LedgerError(f"{where}.{field} must be a non-empty string")
    _timestamp(entry["shipped_at"], where=where)
    return {field: entry[field] for field in FIELDS}


def parse_ledger(text: str | bytes | None) -> list[dict[str, str]]:
    if text is None or text == "":
        return []
    try:
        value = json.loads(text)
    except (TypeError, json.JSONDecodeError) as error:
        raise LedgerError("ledger is not valid JSON") from error
    if not isinstance(value, list):
        raise LedgerError("ledger must be a JSON array")
    return [validate_entry(entry, where=f"ledger[{index}]") for index, entry in enumerate(value)]


def merge_entries(existing: list[dict[str, str]], incoming: dict[str, str], *, limit: int = MAX_ENTRIES) -> list[dict[str, str]]:
    """Merge by ``(commit, build)``, newest first, retaining at most *limit*."""
    if limit < 1:
        raise LedgerError("ledger limit must be positive")
    entries = [validate_entry(entry, where=f"ledger[{index}]") for index, entry in enumerate(existing)]
    incoming = validate_entry(incoming)
    by_identity: dict[tuple[str, str], dict[str, str]] = {}
    for entry in [*entries, incoming]:
        identity = (entry["commit"], entry["build"])
        previous = by_identity.get(identity)
        if previous is None or _timestamp(entry["shipped_at"], where="entry") >= _timestamp(previous["shipped_at"], where="entry"):
            by_identity[identity] = entry
    return sorted(
        by_identity.values(),
        key=lambda entry: (_timestamp(entry["shipped_at"], where="entry"), entry["commit"], entry["build"]),
        reverse=True,
    )[:limit]


def render(entries: list[dict[str, str]]) -> bytes:
    return (json.dumps([validate_entry(entry) for entry in entries], indent=2) + "\n").encode("utf-8")


def _uploader_path() -> Path:
    return Path(__file__).parents[2] / "scripts" / "ci" / "upload-r2-object.py"


def _uploader_base(args: argparse.Namespace) -> list[str]:
    return [
        sys.executable,
        str(args.uploader),
        "--endpoint-url",
        args.endpoint_url,
        "--bucket",
        args.bucket,
        "--key",
        f"shipped/{args.surface}.json",
    ]


def _read(args: argparse.Namespace, path: Path) -> bytes | None:
    result = subprocess.run(
        [*_uploader_base(args), "--download-to", str(path)],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode == 22:
        return None
    if result.returncode:
        raise LedgerError(f"could not read shipped ledger: {result.stderr.strip() or result.stdout.strip()}")
    return path.read_bytes()


def _write(args: argparse.Namespace, path: Path, previous: bytes | None) -> int:
    digest_args = ["--write-once", "--conflict-exit-code", "3"] if previous is None else [
        "--replace-sha256",
        hashlib.sha256(previous).hexdigest(),
        "--conflict-exit-code",
        "3",
    ]
    result = subprocess.run(
        [*_uploader_base(args), "--file", str(path), "--cache-control", "public, max-age=60, must-revalidate",
         "--content-type", "application/json", *digest_args],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode:
        if result.returncode == 3:
            return 3
        raise LedgerError(f"could not write shipped ledger: {result.stderr.strip() or result.stdout.strip()}")
    return 0


def update(args: argparse.Namespace) -> dict[str, Any]:
    if SURFACE.fullmatch(args.surface) is None:
        raise LedgerError("surface must contain only lowercase letters, digits, '.', '_' or '-'")
    entry = validate_entry({
        "commit": args.commit,
        "build": args.build,
        "shipped_at": args.shipped_at,
        "source": args.source,
    })
    for attempt in range(1, args.attempts + 1):
        if attempt > 1:
            time.sleep(args.delay * (attempt - 1))
        with tempfile.TemporaryDirectory(prefix="shipped-ledger-") as directory:
            existing_path = Path(directory) / "existing.json"
            previous = _read(args, existing_path)
            entries = merge_entries(parse_ledger(previous), entry)
            body = render(entries)
            if previous is not None and body == previous:
                return {"surface": args.surface, "written": False, "attempts": attempt, "entries": entries}
            candidate = Path(directory) / "candidate.json"
            candidate.write_bytes(body)
            if _write(args, candidate, previous) == 0:
                return {"surface": args.surface, "written": True, "attempts": attempt, "entries": entries}
    raise LedgerError(f"shipped ledger changed during {args.attempts} compare-and-swap attempts")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--surface", required=True)
    parser.add_argument("--commit", default=os.environ.get("GITHUB_SHA"))
    parser.add_argument("--build", required=True)
    parser.add_argument("--shipped-at", default=dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"))
    parser.add_argument("--source", required=True)
    parser.add_argument("--endpoint-url", required=True)
    parser.add_argument("--bucket", required=True)
    parser.add_argument("--attempts", type=int, default=5)
    parser.add_argument("--delay", type=float, default=5.0)
    parser.add_argument("--uploader", type=Path, default=_uploader_path())
    args = parser.parse_args(argv)
    if not args.commit:
        parser.error("--commit or GITHUB_SHA is required")
    if args.attempts < 1 or args.delay < 0:
        parser.error("--attempts must be positive and --delay cannot be negative")
    try:
        print(json.dumps(update(args), separators=(",", ":"), sort_keys=True))
    except (LedgerError, OSError, subprocess.SubprocessError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
