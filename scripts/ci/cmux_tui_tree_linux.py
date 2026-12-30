#!/usr/bin/env python3
"""The Linux half of a cmux-tui tree's completeness (RFD 0200, tier 4: the cached verdict keyed by input tree).

A tree key never names its target set: a lane run builds and publishes x86_64 musl only, a trunk run both. The
tree's `completion-linux.json` records what that publication held, so a published tree is reused by any run whose
needs it covers: a subset hits, and a tree that lacks one target gets only that target built and added.
`completion.json` and `completion-linux.json` are write-once, so the addition is attested by
`completion-linux-aarch64.json` (publish-cmux-tui-tree.py --linux-targets aarch64); a reader merges the two.

  check --linux FILE --aarch64 FILE [--want-arm64]   prints ok | arm64-missing | x86-missing
  addon-manifest ASSETS_DIR COMMIT OUT               writes the manifest of the aarch64 binaries ASSETS_DIR holds

A marker file that does not exist is an absent marker. A tree with no completion-linux.json at all was published
before the Linux targets and stays "ok" (as the macOS-only completeness check always treated it).
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import importlib.util
import json
import sys
from pathlib import Path

X86_REQUIRED = (
    "cmux-tui-x86_64-unknown-linux-musl",
    "cmux-tui-app-host-x86_64-unknown-linux-musl",
)
ARM64_REQUIRED = (
    "cmux-tui-aarch64-unknown-linux-musl",
    "cmux-tui-app-host-aarch64-unknown-linux-musl",
)


def _binaries(path: Path | None) -> dict[str, str] | None:
    if path is None or not path.is_file():
        return None
    data = json.loads(path.read_text(encoding="utf-8"))
    binaries = data.get("binaries") if isinstance(data, dict) else None
    if not isinstance(binaries, dict):
        raise SystemExit(f"{path} has no binaries object")
    return binaries


def verdict(linux: dict[str, str] | None, aarch64: dict[str, str] | None, want_arm64: bool) -> str:
    """ok, arm64-missing (only the aarch64 target needs building) or x86-missing (the tree is not reusable)."""
    if linux is None:
        return "ok"
    if any(name not in linux for name in X86_REQUIRED):
        return "x86-missing"
    held = {**linux, **(aarch64 or {})}
    if want_arm64 and any(name not in held for name in ARM64_REQUIRED):
        return "arm64-missing"
    return "ok"


def _publisher():
    path = Path(__file__).with_name("publish-cmux-tui-tree.py")
    spec = importlib.util.spec_from_file_location("publish_cmux_tui_tree", path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _sha256_file(path: Path) -> str:
    """Stream SHA-256 without buffering multi-megabyte binaries wholly in RAM."""
    with path.open("rb") as handle:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(handle, "sha256").hexdigest()
        digest = hashlib.sha256()
        buf = bytearray(256 * 1024)
        view = memoryview(buf)
        while True:
            n = handle.readinto(buf)
            if not n:
                break
            digest.update(view[:n])
        return digest.hexdigest()


def addon_manifest(assets: Path, commit: str) -> dict:
    """A manifest naming the digest of each aarch64 Linux binary the publisher knows that `assets` holds."""
    publisher = _publisher()
    names = sorted(
        name
        for name in (*publisher.companion_names("aarch64"), *publisher.ACPMUX_NAMES, *publisher.RELEASE_NAMES)
        if "-aarch64-unknown-linux-" in name and (assets / name).is_file()
    )
    missing = [name for name in ARM64_REQUIRED if name not in names]
    if missing:
        raise SystemExit(f"the aarch64 build left no {', '.join(missing)} in {assets}")
    if len(names) <= 1:
        digests = [_sha256_file(assets / name) for name in names]
    else:
        with ThreadPoolExecutor(max_workers=min(4, len(names))) as pool:
            digests = list(pool.map(lambda name: _sha256_file(assets / name), names))
    binaries = dict(zip(names, digests))
    return {"commit": commit, "sourceCommit": commit, "binaries": binaries}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    check = sub.add_parser("check")
    check.add_argument("--linux", type=Path)
    check.add_argument("--aarch64", type=Path)
    check.add_argument("--want-arm64", action="store_true")
    add = sub.add_parser("addon-manifest")
    add.add_argument("assets", type=Path)
    add.add_argument("commit")
    add.add_argument("out", type=Path)
    args = parser.parse_args(argv)
    if args.command == "check":
        print(verdict(_binaries(args.linux), _binaries(args.aarch64), args.want_arm64))
        return 0
    args.out.write_text(json.dumps(addon_manifest(args.assets, args.commit), indent=2) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
