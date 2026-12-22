#!/usr/bin/env python3
"""Stores the built app's lazy web chunks raw-deflated in the app (CMUX-570, app size).

    pack-webviews-chunks.py APP_DIR [--cache DIR | --no-cache]

`Resources/markdown-viewer/webviews-app` and `CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane`
carry code-split chunks under `chunks/` (Mermaid, KaTeX, emoji data, editors, ...) and root `pane.js`/`pane.css`
that are loaded when a page opens. The Xcode "Pack webviews-app chunks" phase replaces each eligible asset with
`<name>.deflate` (raw DEFLATE, level 9) when that takes fewer 4 KiB disk blocks.

Idempotent: an incremental build copies the raw assets again, and this packs them again (a raw file beside its
packed copy is the newer one). With `--cache DIR` (or Xcode's `TARGET_TEMP_DIR` by default), each packed file is
cached by SHA-256 of its raw bytes and verified on read via inflate, avoiding repeated level-9 DEFLATE work on
unchanged chunks, while cache misses compress in parallel across threads.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
import sys
import tempfile
import zlib
from pathlib import Path

SUFFIX = ".deflate"
# The file types the page handler serves from chunks/ (CEFShim cmux_page_path.h PageMimeType).
PACKED_EXTENSIONS = (".mjs", ".js", ".css", ".json", ".wasm")
ROOT_ASSETS = ("pane.js", "pane.css", "pane-copy.css", "highlight-worker.js", "main.mjs")
PACKED_DIRS = ("chunks", "assets", "locales", "pane-locales")
NESTED_LOCALE_DIRS = ("locales", "pane-locales")
BLOCK = 4096


def deflate_raw(raw: bytes) -> bytes:
    """Raw DEFLATE (RFC 1951, no zlib header), level 9; checks that it inflates back."""
    packer = zlib.compressobj(9, zlib.DEFLATED, -15, 9)
    packed = packer.compress(raw) + packer.flush()
    if zlib.decompress(packed, -15) != raw:
        raise SystemExit("pack-webviews-chunks: a packed chunk does not inflate to itself")
    return packed


def blocks(size: int) -> int:
    return (size + BLOCK - 1) // BLOCK


def write_atomic(path: Path, data: bytes) -> None:
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def _read_verified_cache(cached: Path, raw: bytes) -> bytes | None:
    if cached.is_symlink() or not cached.is_file():
        return None
    try:
        data = cached.read_bytes()
        # A cache entry is never trusted without verifying it inflates back to the exact raw bytes.
        if zlib.decompress(data, -15) == raw:
            return data
    except (OSError, zlib.error):
        return None
    return None


def pack_path(path: Path, app: Path, cache: Path | None = None) -> tuple[str, int, int] | None:
    """Pack one raw asset when it saves a disk block, or keep it raw."""
    if path.is_symlink() or not path.is_file():
        return None
    raw = path.read_bytes()
    cached = cache / f"{hashlib.sha256(raw).hexdigest()}{SUFFIX}" if cache is not None else None
    packed = _read_verified_cache(cached, raw) if cached is not None else None
    from_cache = packed is not None
    if packed is None:
        packed = deflate_raw(raw)
    target = path.with_name(path.name + SUFFIX)
    if blocks(len(packed)) >= blocks(len(raw)):
        # Kept raw; a packed copy an older build left would only be unread weight.
        if target.exists():
            target.unlink()
        return None
    if cached is not None and not from_cache:
        cache.mkdir(parents=True, exist_ok=True)
        write_atomic(cached, packed)
    write_atomic(target, packed)
    path.unlink()
    return (str(path.relative_to(app)), len(raw), len(packed))


def _collect_dir(directory: Path, candidates: list[Path]) -> None:
    if directory.is_symlink() or not directory.is_dir():
        return
    for path in sorted(directory.rglob("*")):
        if path.suffix not in PACKED_EXTENSIONS:
            continue
        if not path.is_symlink() and path.is_file():
            candidates.append(path)


def pack_folder(app: Path, cache: Path | None = None) -> list[tuple[str, int, int]]:
    """Packs eligible root assets, chunks/assets/locales dirs, and page locale dirs that pack into fewer blocks.

    Returns (path relative to `app`, raw bytes, packed bytes) for each packed file."""
    candidates: list[Path] = []
    for name in ROOT_ASSETS:
        p = app / name
        if not p.is_symlink() and p.is_file():
            candidates.append(p)
    for subdir in PACKED_DIRS:
        _collect_dir(app / subdir, candidates)
    # Pages bundle layout: pages/<page>/{locales,pane-locales}/*.js.
    for child in sorted(app.iterdir()):
        if child.is_symlink() or not child.is_dir() or child.name in PACKED_DIRS:
            continue
        for locale_dir in NESTED_LOCALE_DIRS:
            _collect_dir(child / locale_dir, candidates)
    if not candidates:
        return []
    if cache is not None:
        cache.mkdir(parents=True, exist_ok=True)
    if len(candidates) == 1:
        result = pack_path(candidates[0], app, cache=cache)
        return [result] if result is not None else []
    workers = min(len(candidates), os.cpu_count() or 1, 8)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(lambda p: pack_path(p, app, cache=cache), candidates))
    return [item for item in results if item is not None]


def _resolve_cache(args: argparse.Namespace) -> Path | None:
    if args.no_cache:
        return None
    if args.cache is not None:
        return args.cache
    temp_dir = os.environ.get("TARGET_TEMP_DIR", "").strip()
    if temp_dir:
        return Path(temp_dir) / "packed-webviews-chunks"
    return None


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("app", type=Path, help="the built app's markdown-viewer/webviews-app or agent-pane folder")
    parser.add_argument("--cache", type=Path, default=None, help="content-addressed cache directory for packed chunks")
    parser.add_argument("--no-cache", action="store_true", help="disable the default TARGET_TEMP_DIR cache")
    args = parser.parse_args(argv)
    if not args.app.is_dir():
        print(f"pack-webviews-chunks: no {args.app}; nothing to pack")
        return 0
    done = pack_folder(args.app, cache=_resolve_cache(args))
    raw = sum(item[1] for item in done)
    packed = sum(item[2] for item in done)
    print(f"pack-webviews-chunks: packed {len(done)} assets, {raw} -> {packed} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
