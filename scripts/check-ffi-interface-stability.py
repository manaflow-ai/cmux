#!/usr/bin/env python3
"""Compare the public bytes of C FFI headers without building either language."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path


def interface(paths: list[Path]) -> dict[str, object]:
    entries: list[dict[str, object]] = []
    digest = hashlib.sha256()
    for path in sorted(paths, key=lambda item: item.as_posix()):
        data = path.read_bytes()
        name = path.as_posix()
        digest.update(name.encode())
        digest.update(b"\0")
        digest.update(data)
        entries.append({"path": name, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()})
    return {
        "schema": 1,
        "header_count": len(entries),
        "header_bytes": sum(int(entry["bytes"]) for entry in entries),
        "interface_sha256": digest.hexdigest(),
        "headers": entries,
    }


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Measure a C ABI and fail if it differs from a checked-in snapshot."
    )
    parser.add_argument("headers", nargs="+", type=Path)
    parser.add_argument("--snapshot", type=Path)
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    measured = interface(args.headers)
    rendered = json.dumps(measured, indent=2, sort_keys=True) + "\n"
    if args.write:
        if args.snapshot is None:
            parser.error("--write requires --snapshot")
        args.snapshot.write_text(rendered)
        return 0
    if args.snapshot is None:
        print(rendered, end="")
        return 0
    expected = args.snapshot.read_text()
    if expected != rendered:
        print("FFI interface changed; review the ABI and refresh with --write", flush=True)
        return 1
    print(
        f"stable FFI interface: {measured['header_count']} headers, "
        f"{measured['header_bytes']} bytes, {measured['interface_sha256']}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
