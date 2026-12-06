#!/usr/bin/env python3
"""Keep the seed's times on a rebuilt CmuxMobileLinkFFI.xcframework where its bytes are the seed's.

    ios_link_ffi_pin.py record XCFRAMEWORK MANIFEST
    ios_link_ffi_pin.py replay XCFRAMEWORK MANIFEST

The xcframework is gitignored, so e2e_warm_derived_data.py's input-time replay never covers it. On an FFI cache
miss the hosted verdict builds it fresh (scripts/ci/ios_link_ffi.sh), so every header, modulemap and
swiftinterface carries a new time. That made Xcode recompile every Swift module importing CmuxMobileLinkFFI
from the seeded DerivedData: the kit's 169 SwiftCompile warnings came back and the app took 280-300 s
(runs 46196460406, 46202123221). `record` writes each file's digest and time, and each folder's listing and
time, after the seed pins them. `replay` restores a recorded time only where the bytes (or, for a folder, the
names) are unchanged, so a header that really changed still rebuilds its importers and a relinked static
library still relinks.
"""
import hashlib
import json
import os
from pathlib import Path
import sys


def digest(path: Path) -> str:
    hasher = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def entries(root: Path):
    yield "./", root
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            continue
        relative = path.relative_to(root).as_posix()
        if path.is_dir():
            yield relative + "/", path
        elif path.is_file():
            yield relative, path


def fingerprint(relative: str, path: Path) -> str:
    if relative.endswith("/"):
        return "\n".join(sorted(child.name for child in path.iterdir()))
    return digest(path)


def record(root: Path) -> dict[str, list]:
    return {relative: [fingerprint(relative, path), path.stat().st_mtime_ns] for relative, path in entries(root)}


def replay(root: Path, recorded: dict[str, list]) -> tuple[int, int]:
    """Return (restored, changed) counts over files and folders."""
    restored = changed = 0
    # Deepest first: touching a file never moves its folder's time, but keep the order explicit anyway.
    for relative, path in sorted(entries(root), key=lambda item: -item[0].count("/")):
        entry = recorded.get(relative)
        if entry is None or entry[0] != fingerprint(relative, path):
            changed += 1
            continue
        os.utime(path, ns=(entry[1], entry[1]), follow_symlinks=False)
        restored += 1
    return restored, changed


def main(argv: list[str]) -> int:
    if len(argv) != 4 or argv[1] not in {"record", "replay"}:
        print("\n".join(__doc__.strip().splitlines()[2:4]), file=sys.stderr)
        return 2
    root, manifest = Path(argv[2]), Path(argv[3])
    if argv[1] == "record":
        manifest.write_text(json.dumps(record(root), sort_keys=True))
        return 0
    restored, changed = replay(root, json.loads(manifest.read_text()))
    print(f"CmuxMobileLinkFFI.xcframework: {restored} kept the seed's time, {changed} changed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
