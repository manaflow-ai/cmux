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
PACKED_EXTENSIONS = (".mjs", ".js", ".css", ".json", ".wasm", ".ttf")
ROOT_ASSETS = ("pane.js", "pane.css", "pane-copy.css", "highlight-worker.js", "main.mjs", "agent-session.html")
PACKED_DIRS = ("chunks", "assets", "locales", "pane-locales")
NESTED_LOCALE_DIRS = ("locales", "pane-locales")
# App-level layout under Contents/Resources when invoked with --app-resources.
APP_RESOURCE_FOLDERS = (
    "markdown-viewer/webviews-app",
    "CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane",
    "CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages",
)
# Cold SwiftPM resource-bundle text files whose Swift readers inflate `<name>.deflate` on demand
# (NSData.decompressed(using: .zlib)) while falling back to the raw file in `swift test` and dev trees.
SWIFT_BUNDLE_ASSETS = (
    ("CmuxMessagesLab_MessagesLabHome.bundle/Contents/Resources", ("springs.json",)),
    (
        "CmuxAgentQuestion_CmuxAgentQuestion.bundle/Contents/Resources",
        ("Fixtures/pending-with-html-preview.request.json",),
    ),
    ("CmuxNext_CmuxNextIcons.bundle/Contents/Resources", ("cmux-icons.json", "icon-catalog.json", "cmux-icons-custom.json")),
    ("CmuxNext_CmuxNextAgentActivity.bundle/Contents/Resources", ("agent-activity/index.html",)),
    (
        "CmuxNext_CmuxNextBrowser.bundle/Contents/Resources",
        ("BrowserDesignModeRuntime.js", "PublicSuffixList.dat", "cmux_cef_shim.h", "TopLevelDomains.txt"),
    ),
    ("CmuxNext_CmuxNextBrowserImport.bundle/Contents/Resources", ("browser-sources.json",)),
    ("CmuxNext_CmuxNextServer.bundle/Contents/Resources", ("pairing-words.txt",)),
    ("CmuxNext_CmuxNextUpdater.bundle/Contents/Resources", ("web-update-keys.json",)),
)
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
    found: list[Path] = []
    stack = [os.fspath(directory)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif name.endswith(PACKED_EXTENSIONS) and entry.is_file(follow_symlinks=False):
                            found.append(Path(entry.path))
                    except OSError:
                        pass
        except OSError:
            pass
    found.sort()
    candidates.extend(found)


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
    return _pack_candidates(candidates, app, cache=cache)


def _pack_candidates(candidates: list[Path], base: Path, cache: Path | None = None) -> list[tuple[str, int, int]]:
    if not candidates:
        return []
    if cache is not None:
        cache.mkdir(parents=True, exist_ok=True)
    if len(candidates) == 1:
        result = pack_path(candidates[0], base, cache=cache)
        return [result] if result is not None else []
    workers = min(len(candidates), os.cpu_count() or 1, 8)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(lambda p: pack_path(p, base, cache=cache), candidates))
    return [item for item in results if item is not None]


def pack_files(root: Path, rel_paths: list[str] | tuple[str, ...], cache: Path | None = None) -> list[tuple[str, int, int]]:
    """Pack an explicit list of relative file paths under `root` when doing so saves a disk block."""
    if root.is_symlink() or not root.is_dir():
        return []
    resolved_root = root.resolve()
    candidates: list[Path] = []
    for rel in rel_paths:
        path = root / rel
        if path.is_symlink() or not path.is_file():
            continue
        try:
            path.resolve().relative_to(resolved_root)
        except ValueError:
            continue
        candidates.append(path)
    return _pack_candidates(candidates, root, cache=cache)


def pack_app_resources(resources_dir: Path, cache: Path | None = None) -> list[tuple[str, int, int]]:
    """Pack all webview chunk directories and eligible cold Swift bundle resources under Contents/Resources."""
    if resources_dir.is_symlink() or not resources_dir.is_dir():
        return []
    done: list[tuple[str, int, int]] = []
    for rel_folder in APP_RESOURCE_FOLDERS:
        folder = resources_dir / rel_folder
        if folder.is_symlink() or not folder.is_dir():
            continue
        for rel, raw, packed in pack_folder(folder, cache=cache):
            done.append((f"{rel_folder}/{rel}", raw, packed))
    resolved_root = resources_dir.resolve()
    swift_candidates: list[Path] = []
    for rel_bundle, rel_files in SWIFT_BUNDLE_ASSETS:
        bundle_dir = resources_dir / rel_bundle
        if bundle_dir.is_symlink() or not bundle_dir.is_dir():
            continue
        resolved_bundle = bundle_dir.resolve()
        for rel_file in rel_files:
            path = bundle_dir / rel_file
            if path.is_symlink() or not path.is_file():
                continue
            try:
                resolved = path.resolve()
                resolved.relative_to(resolved_bundle)
                resolved.relative_to(resolved_root)
            except ValueError:
                continue
            swift_candidates.append(path)
    done.extend(_pack_candidates(swift_candidates, resources_dir, cache=cache))
    return done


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
    parser.add_argument("app", type=Path, nargs="?", help="the built app's markdown-viewer/webviews-app or agent-pane folder")
    parser.add_argument("--app-resources", type=Path, default=None, help="pack all webview folders and cold Swift bundle resources under Contents/Resources")
    parser.add_argument("--files", nargs="+", default=None, help="explicit relative file paths inside APP to pack")
    parser.add_argument("--cache", type=Path, default=None, help="content-addressed cache directory for packed chunks")
    parser.add_argument("--no-cache", action="store_true", help="disable the default TARGET_TEMP_DIR cache")
    args = parser.parse_args(argv)
    cache = _resolve_cache(args)
    if args.app_resources is not None:
        if not args.app_resources.is_dir():
            print(f"pack-webviews-chunks: no {args.app_resources}; nothing to pack")
            return 0
        done = pack_app_resources(args.app_resources, cache=cache)
    elif args.app is not None:
        if not args.app.is_dir():
            print(f"pack-webviews-chunks: no {args.app}; nothing to pack")
            return 0
        if args.files:
            done = pack_files(args.app, args.files, cache=cache)
        else:
            done = pack_folder(args.app, cache=cache)
    else:
        parser.error("either APP or --app-resources is required")
    raw = sum(item[1] for item in done)
    packed = sum(item[2] for item in done)
    print(f"pack-webviews-chunks: packed {len(done)} assets, {raw} -> {packed} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
