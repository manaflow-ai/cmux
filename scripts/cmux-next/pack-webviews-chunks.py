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
import lzma
import os
import struct
import sys
import tempfile
import zlib
from pathlib import Path

SUFFIX = ".deflate"
XZ_SUFFIX = ".xz"
XZ_MIN_RAW_BYTES = 4096
XZ_MIN_SAVINGS_BYTES = 256
XZ_MAX_DICT_BYTES = 4 << 20
XZ_SKIP_EXTENSIONS = (".woff2",)
ARCHIVE_NAME = "chunks.pack"
ARCHIVE_MAGIC = b"CMUXPK01"
ARCHIVE_HEADER = struct.Struct("<8sI")
ARCHIVE_ENTRY = struct.Struct("<4I")
ARCHIVE_V2_MAGIC = b"CMUXPK02"
ARCHIVE_V2_HEADER = struct.Struct("<8s2I")
ARCHIVE_V2_ENTRY = struct.Struct("<5I")
ARCHIVE_V2_BLOCK = struct.Struct("<2I")
ARCHIVE_V2_STANDALONE_DEFLATE = 0xFFFF_FFFF
ARCHIVE_V2_STANDALONE_XZ = 0xFFFF_FFFE
SOLID_BLOCK_MAX_BYTES = 1 << 20
SOLID_BLOCK_MIN_SAVINGS_BYTES = 256
# The file types the page handler serves from chunks/ (CEFShim cmux_page_path.h PageMimeType).
PACKED_EXTENSIONS = (".mjs", ".js", ".css", ".json", ".wasm", ".ttf")
ASSET_ARCHIVE_EXTENSIONS = PACKED_EXTENSIONS + (".woff2",)
# Directories consolidated into a single indexed `chunks.pack` (CMUXPK01) during --app-resources.
# Tuple fields: (rel_dir, include_raw_extensions, use_xz, xz_raw_entries).
# Non-empty include_raw_extensions folds remaining raw chunks/assets into chunks.pack to eliminate
# per-file 4 KiB APFS block slack and CodeResources entries. `use_xz=True` stores >= 4 KiB entries
# as `<name>.xz` (macOS libcompression LZMA2) when XZ saves >= 256 B over raw-DEFLATE; setting
# `xz_raw_entries=False` keeps raw first-window files (pages/__shared) raw-DEFLATE inside
# chunks.pack for fast first-window inflate while cold `.deflate` chunks still upgrade to `.xz`.
# Runs only in macOS Xcode app builds; Linux continues using raw-DEFLATE files from `pack-pages.mjs`.
CHUNK_ARCHIVE_DIRS: tuple[tuple[str, tuple[str, ...], bool, bool], ...] = (
    ("CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/__shared", (".js", ".css"), True, False),
    ("markdown-viewer/webviews-app/chunks", PACKED_EXTENSIONS, True, True),
    ("markdown-viewer/webviews-app/assets", ASSET_ARCHIVE_EXTENSIONS, True, True),
    ("CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane/chunks", PACKED_EXTENSIONS, True, True),
    ("CmuxAgentQuestion_CmuxAgentQuestion.bundle/Contents/Resources/Fixtures", (".json",), False, False),
)
# Mac-only root assets packed as `<name>.xz` when XZ saves at least one 4 KiB APFS block over deflate.
# `pane.js` stays raw-DEFLATE to preserve first-open JS inflate latency.
XZ_ROOT_FILES: dict[str, tuple[str, ...]] = {
    "CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane": (
        "pane.css",
        "highlight-worker.js",
        "pane-copy.css",
    ),
}
# First-window pages whose `index.html` stays raw (uncompressed) for zero-inflate initial paint.
HOT_PAGE_DIRS = frozenset({"__shared", "sidebar-chats", "home-channels"})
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


def xz_compress(raw: bytes) -> bytes:
    """XZ/LZMA2 stream compatible with macOS libcompression (COMPRESSION_LZMA); checks round-trip."""
    dict_size = 4096
    while dict_size < len(raw) and dict_size < XZ_MAX_DICT_BYTES:
        dict_size <<= 1
    filters = [{"id": lzma.FILTER_LZMA2, "preset": 6, "lc": 3, "lp": 0, "pb": 0, "dict_size": dict_size}]
    packed = lzma.compress(raw, format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC64, filters=filters)
    if lzma.decompress(packed) != raw:
        raise SystemExit("pack-webviews-chunks: an xz-packed chunk does not decompress to itself")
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


def _deflate_cached(raw: bytes, cache: Path | None = None) -> bytes:
    cached = cache / f"{hashlib.sha256(raw).hexdigest()}{SUFFIX}" if cache is not None else None
    packed = _read_verified_cache(cached, raw) if cached is not None else None
    if packed is not None:
        return packed
    packed = deflate_raw(raw)
    if cached is not None:
        cache.mkdir(parents=True, exist_ok=True)
        write_atomic(cached, packed)
    return packed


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


def _xz_cached(raw: bytes, cache: Path | None = None) -> bytes:
    cached = cache / f"{hashlib.sha256(raw).hexdigest()}{XZ_SUFFIX}" if cache is not None else None
    packed = _read_verified_xz_cache(cached, raw) if cached is not None else None
    if packed is not None:
        return packed
    packed = xz_compress(raw)
    if cached is not None:
        cache.mkdir(parents=True, exist_ok=True)
        write_atomic(cached, packed)
    return packed


def _read_verified_xz_cache(cached: Path, raw: bytes) -> bytes | None:
    if cached.is_symlink() or not cached.is_file():
        return None
    try:
        data = cached.read_bytes()
        if lzma.decompress(data) == raw:
            return data
    except (OSError, lzma.LZMAError):
        return None
    return None


def pack_path(
    path: Path,
    app: Path,
    cache: Path | None = None,
    *,
    prefer_xz: bool = False,
) -> tuple[str, int, int] | None:
    """Pack one raw asset when it saves a disk block, or keep it raw."""
    if path.is_symlink() or not path.is_file():
        return None
    raw = path.read_bytes()
    deflated = _deflate_cached(raw, cache=cache)
    packed = deflated
    chosen_suffix = SUFFIX
    stale_suffix = XZ_SUFFIX
    if prefer_xz and len(raw) >= XZ_MIN_RAW_BYTES and not path.name.endswith(XZ_SKIP_EXTENSIONS):
        xz_packed = _xz_cached(raw, cache=cache)
        if blocks(len(xz_packed)) < blocks(len(deflated)):
            packed = xz_packed
            chosen_suffix = XZ_SUFFIX
            stale_suffix = SUFFIX
    target = path.with_name(path.name + chosen_suffix)
    stale = path.with_name(path.name + stale_suffix)
    if stale.exists() and not stale.is_symlink():
        stale.unlink()
    if blocks(len(packed)) >= blocks(len(raw)):
        # Kept raw; a packed copy an older build left would only be unread weight.
        if target.exists() and not target.is_symlink():
            target.unlink()
        return None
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


def pack_folder(
    app: Path,
    cache: Path | None = None,
    *,
    xz_root_assets: tuple[str, ...] = (),
    pack_cold_subpage_html: bool = False,
) -> list[tuple[str, int, int]]:
    """Packs eligible root assets, chunks/assets/locales dirs, and page locale dirs that pack into fewer blocks.

    Returns (path relative to `app`, raw bytes, packed bytes) for each packed file."""
    candidates: list[Path] = []
    for name in ROOT_ASSETS:
        p = app / name
        if not p.is_symlink() and p.is_file():
            candidates.append(p)
    for subdir in PACKED_DIRS:
        _collect_dir(app / subdir, candidates)
    # Pages bundle layout: pages/<page>/{locales,pane-locales}/*.js and (in app builds) cold index.html.
    for child in sorted(app.iterdir()):
        if child.is_symlink() or not child.is_dir() or child.name in PACKED_DIRS:
            continue
        if pack_cold_subpage_html and child.name not in HOT_PAGE_DIRS:
            idx = child / "index.html"
            if not idx.is_symlink() and idx.is_file():
                candidates.append(idx)
        for locale_dir in NESTED_LOCALE_DIRS:
            _collect_dir(child / locale_dir, candidates)
    xz_set = {app / name for name in xz_root_assets}
    return _pack_candidates(candidates, app, cache=cache, xz_paths=xz_set)


def _pack_candidates(
    candidates: list[Path],
    base: Path,
    cache: Path | None = None,
    *,
    xz_paths: set[Path] | None = None,
) -> list[tuple[str, int, int]]:
    if not candidates:
        return []
    if cache is not None:
        cache.mkdir(parents=True, exist_ok=True)
    xz_set = xz_paths or set()
    if len(candidates) == 1:
        result = pack_path(candidates[0], base, cache=cache, prefer_xz=candidates[0] in xz_set)
        return [result] if result is not None else []
    workers = min(len(candidates), os.cpu_count() or 1, 8)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(lambda p: pack_path(p, base, cache=cache, prefer_xz=p in xz_set), candidates))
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
        xz_roots = XZ_ROOT_FILES.get(rel_folder, ())
        cold_html = rel_folder.endswith("/pages")
        for rel, raw, packed in pack_folder(
            folder, cache=cache, xz_root_assets=xz_roots, pack_cold_subpage_html=cold_html
        ):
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
    for rel_dir, raw_exts, use_xz, xz_raw_entries in CHUNK_ARCHIVE_DIRS:
        archive_dir = resources_dir / rel_dir
        archived = pack_deflate_archive(
            archive_dir,
            include_raw_extensions=raw_exts,
            cache=cache,
            use_xz=use_xz,
            xz_raw_entries=xz_raw_entries,
        )
        if archived is not None:
            _, before_bytes, after_bytes = archived
            done.append((f"{rel_dir}/{ARCHIVE_NAME}", before_bytes, after_bytes))
    return done


def _archive_entry_names(blob: bytes) -> list[bytes] | None:
    """Extract entry names from CMUXPK01 or CMUXPK02 without decompressing any payloads."""
    if blob.startswith(ARCHIVE_V2_MAGIC):
        if len(blob) < ARCHIVE_V2_HEADER.size:
            return None
        _, count, block_count = ARCHIVE_V2_HEADER.unpack_from(blob, 0)
        if count == 0:
            return None
        entries_end = ARCHIVE_V2_HEADER.size + count * ARCHIVE_V2_ENTRY.size
        tables_end = entries_end + block_count * ARCHIVE_V2_BLOCK.size
        if tables_end > len(blob):
            return None
        names: list[bytes] = []
        for idx in range(count):
            name_off, name_len, _, _, _ = ARCHIVE_V2_ENTRY.unpack_from(
                blob, ARCHIVE_V2_HEADER.size + idx * ARCHIVE_V2_ENTRY.size
            )
            if name_off < tables_end or name_off + name_len > len(blob):
                return None
            names.append(blob[name_off : name_off + name_len])
        return names
    if len(blob) < ARCHIVE_HEADER.size:
        return None
    magic, count = ARCHIVE_HEADER.unpack_from(blob, 0)
    if magic != ARCHIVE_MAGIC or count == 0:
        return None
    table_end = ARCHIVE_HEADER.size + count * ARCHIVE_ENTRY.size
    if table_end > len(blob):
        return None
    names = []
    for idx in range(count):
        name_off, name_len, _, _ = ARCHIVE_ENTRY.unpack_from(
            blob, ARCHIVE_HEADER.size + idx * ARCHIVE_ENTRY.size
        )
        if name_off < table_end or name_off + name_len > len(blob):
            return None
        names.append(blob[name_off : name_off + name_len])
    return names


def _archive_needs_prune(blob: bytes, directory: Path, raw_names: set[str]) -> bool:
    """Return True only when an existing archive has invalid names or entries shadowed on disk."""
    names = _archive_entry_names(blob)
    if names is None:
        return False
    is_v2 = blob.startswith(ARCHIVE_V2_MAGIC)
    for name_bytes in names:
        try:
            name_str = name_bytes.decode("utf-8")
        except UnicodeDecodeError:
            return True
        logical_str = name_str if is_v2 else (
            name_str[: -len(XZ_SUFFIX)] if name_str.endswith(XZ_SUFFIX) else name_str
        )
        if logical_str not in raw_names and (directory / logical_str).exists():
            return True
    return False


def _parse_deflate_archive(blob: bytes) -> dict[bytes, bytes] | None:
    """Parse a CMUXPK01 chunks.pack blob back into {utf8_name: stored_bytes}, or None if invalid."""
    if len(blob) < ARCHIVE_HEADER.size:
        return None
    magic, count = ARCHIVE_HEADER.unpack_from(blob, 0)
    if magic != ARCHIVE_MAGIC or count == 0:
        return None
    table_end = ARCHIVE_HEADER.size + count * ARCHIVE_ENTRY.size
    if table_end > len(blob):
        return None
    entries: dict[bytes, bytes] = {}
    prev_name: bytes | None = None
    for idx in range(count):
        name_off, name_len, data_off, data_len = ARCHIVE_ENTRY.unpack_from(
            blob, ARCHIVE_HEADER.size + idx * ARCHIVE_ENTRY.size
        )
        if (
            name_off < table_end
            or data_off < table_end
            or name_off + name_len > len(blob)
            or data_off + data_len > len(blob)
        ):
            return None
        name = blob[name_off : name_off + name_len]
        if prev_name is not None and name <= prev_name:
            return None
        prev_name = name
        entries[name] = blob[data_off : data_off + data_len]
    return entries


def _parse_solid_archive(blob: bytes) -> dict[bytes, tuple[bytes, bool]] | None:
    """Parse a CMUXPK02 archive into {logical_utf8_name: (raw_bytes, allow_xz)}, or None if invalid."""
    if len(blob) < ARCHIVE_V2_HEADER.size:
        return None
    magic, count, block_count = ARCHIVE_V2_HEADER.unpack_from(blob, 0)
    if magic != ARCHIVE_V2_MAGIC or count == 0:
        return None
    entries_end = ARCHIVE_V2_HEADER.size + count * ARCHIVE_V2_ENTRY.size
    tables_end = entries_end + block_count * ARCHIVE_V2_BLOCK.size
    if tables_end > len(blob):
        return None

    blocks_raw: list[bytes] = []
    for bidx in range(block_count):
        boff, blen = ARCHIVE_V2_BLOCK.unpack_from(blob, entries_end + bidx * ARCHIVE_V2_BLOCK.size)
        if boff < tables_end or blen == 0 or boff + blen > len(blob):
            return None
        try:
            blocks_raw.append(lzma.decompress(blob[boff : boff + blen]))
        except lzma.LZMAError:
            return None

    entries: dict[bytes, tuple[bytes, bool]] = {}
    prev_name: bytes | None = None
    for idx in range(count):
        name_off, name_len, block_idx, data_off, data_len = ARCHIVE_V2_ENTRY.unpack_from(
            blob, ARCHIVE_V2_HEADER.size + idx * ARCHIVE_V2_ENTRY.size
        )
        if name_off < tables_end or name_off + name_len > len(blob):
            return None
        name = blob[name_off : name_off + name_len]
        if prev_name is not None and name <= prev_name:
            return None
        prev_name = name
        if block_idx == ARCHIVE_V2_STANDALONE_DEFLATE:
            if data_off < tables_end or data_off + data_len > len(blob):
                return None
            try:
                raw = zlib.decompress(blob[data_off : data_off + data_len], -15)
            except zlib.error:
                return None
            entries[name] = (raw, False)
        elif block_idx == ARCHIVE_V2_STANDALONE_XZ:
            if data_off < tables_end or data_off + data_len > len(blob):
                return None
            try:
                raw = lzma.decompress(blob[data_off : data_off + data_len])
            except lzma.LZMAError:
                return None
            entries[name] = (raw, True)
        elif block_idx < block_count:
            blk = blocks_raw[block_idx]
            if data_off + data_len > len(blk):
                return None
            entries[name] = (blk[data_off : data_off + data_len], True)
        else:
            return None
    return entries


def read_archive_raw(blob: bytes) -> dict[bytes, bytes] | None:
    """Decode either a CMUXPK01 or CMUXPK02 archive into {logical_utf8_name: raw_bytes}."""
    if blob.startswith(ARCHIVE_V2_MAGIC):
        parsed_v2 = _parse_solid_archive(blob)
        if parsed_v2 is None:
            return None
        return {name: raw for name, (raw, _) in parsed_v2.items()}
    parsed_v1 = _parse_deflate_archive(blob)
    if parsed_v1 is None:
        return None
    out: dict[bytes, bytes] = {}
    xz_suffix_b = XZ_SUFFIX.encode("utf-8")
    for name, payload in parsed_v1.items():
        if name.endswith(xz_suffix_b):
            try:
                out[name[: -len(xz_suffix_b)]] = lzma.decompress(payload)
            except lzma.LZMAError:
                return None
        else:
            try:
                out[name] = zlib.decompress(payload, -15)
            except zlib.error:
                return None
    return out


def build_deflate_archive(entries: dict[bytes, bytes]) -> bytes:
    """Build a sorted CMUXPK01 binary archive for O(log N) lookup by PagePackedFile and page_files."""
    items = sorted(entries.items(), key=lambda kv: kv[0])
    if not items:
        raise ValueError("build_deflate_archive requires at least one entry")
    table_end = ARCHIVE_HEADER.size + len(items) * ARCHIVE_ENTRY.size
    names_total = sum(len(name) for name, _ in items)
    data_total = sum(len(payload) for _, payload in items)
    total_size = table_end + names_total + data_total
    if total_size > 0xFFFF_FFFF:
        raise ValueError(f"deflate archive exceeds 4 GiB limit: {total_size}")

    out = bytearray(total_size)
    ARCHIVE_HEADER.pack_into(out, 0, ARCHIVE_MAGIC, len(items))
    name_cursor = table_end
    data_cursor = table_end + names_total
    for idx, (name, payload) in enumerate(items):
        name_len = len(name)
        data_len = len(payload)
        ARCHIVE_ENTRY.pack_into(
            out,
            ARCHIVE_HEADER.size + idx * ARCHIVE_ENTRY.size,
            name_cursor,
            name_len,
            data_cursor,
            data_len,
        )
        out[name_cursor : name_cursor + name_len] = name
        out[data_cursor : data_cursor + data_len] = payload
        name_cursor += name_len
        data_cursor += data_len
    return bytes(out)


def build_solid_archive(
    standalone_entries: dict[bytes, tuple[int, bytes]],
    solid_blocks: list[tuple[bytes, list[tuple[bytes, int, int]]]],
) -> bytes:
    """Build a sorted CMUXPK02 archive combining standalone entries and solid XZ blocks."""
    # Gather every logical entry as (name_bytes, block_idx, data_off_or_none, data_len, standalone_payload_or_none)
    records: list[tuple[bytes, int, int, int, bytes | None]] = []
    for name, (mode, payload) in standalone_entries.items():
        records.append((name, mode, 0, len(payload), payload))
    for bidx, (_, members) in enumerate(solid_blocks):
        for name, off, length in members:
            records.append((name, bidx, off, length, None))
    records.sort(key=lambda r: r[0])
    if not records:
        raise ValueError("build_solid_archive requires at least one entry")

    entries_end = ARCHIVE_V2_HEADER.size + len(records) * ARCHIVE_V2_ENTRY.size
    tables_end = entries_end + len(solid_blocks) * ARCHIVE_V2_BLOCK.size
    names_total = sum(len(r[0]) for r in records)
    standalone_total = sum(len(r[4]) for r in records if r[4] is not None)
    blocks_total = sum(len(blk_xz) for blk_xz, _ in solid_blocks)
    total_size = tables_end + names_total + standalone_total + blocks_total
    if total_size > 0xFFFF_FFFF:
        raise ValueError(f"solid archive exceeds 4 GiB limit: {total_size}")

    out = bytearray(total_size)
    ARCHIVE_V2_HEADER.pack_into(out, 0, ARCHIVE_V2_MAGIC, len(records), len(solid_blocks))

    name_cursor = tables_end
    payload_cursor = tables_end + names_total
    for idx, (name, block_idx, data_off, data_len, payload) in enumerate(records):
        name_len = len(name)
        out[name_cursor : name_cursor + name_len] = name
        if payload is not None:
            stored_off = payload_cursor
            out[payload_cursor : payload_cursor + data_len] = payload
            payload_cursor += data_len
        else:
            stored_off = data_off
        ARCHIVE_V2_ENTRY.pack_into(
            out,
            ARCHIVE_V2_HEADER.size + idx * ARCHIVE_V2_ENTRY.size,
            name_cursor,
            name_len,
            block_idx,
            stored_off,
            data_len,
        )
        name_cursor += name_len

    for bidx, (blk_xz, _) in enumerate(solid_blocks):
        blen = len(blk_xz)
        out[payload_cursor : payload_cursor + blen] = blk_xz
        ARCHIVE_V2_BLOCK.pack_into(
            out,
            entries_end + bidx * ARCHIVE_V2_BLOCK.size,
            payload_cursor,
            blen,
        )
        payload_cursor += blen

    return bytes(out)


def _choose_archive_encoding(
    logical_name: str,
    raw: bytes,
    deflated: bytes,
    *,
    use_xz: bool,
    cache: Path | None,
) -> tuple[bytes, bytes]:
    """Select `<name>.xz` when XZ saves >= XZ_MIN_SAVINGS_BYTES over raw-DEFLATE, else `<name>`."""
    if use_xz and len(raw) >= XZ_MIN_RAW_BYTES and not logical_name.endswith(XZ_SKIP_EXTENSIONS):
        xz_blob = _xz_cached(raw, cache=cache)
        if len(deflated) - len(xz_blob) >= XZ_MIN_SAVINGS_BYTES:
            return ((logical_name + XZ_SUFFIX).encode("utf-8"), xz_blob)
    return (logical_name.encode("utf-8"), deflated)


def _build_best_archive(
    logical_entries: dict[str, tuple[bytes, bytes, bool]],
    *,
    use_xz: bool,
    cache: Path | None,
) -> bytes:
    """Build CMUXPK02 solid-block XZ when solid blocks beat per-entry encoding, else CMUXPK01."""
    if not use_xz:
        v1 = {name.encode("utf-8"): deflated for name, (_, deflated, _) in logical_entries.items()}
        return build_deflate_archive(v1)

    if cache is not None:
        cache.mkdir(parents=True, exist_ok=True)

    # First compute per-entry standalone baseline (XZ when >= 4 KiB & saves >= 256 B, else raw-DEFLATE).
    def _standalone_for(item: tuple[str, tuple[bytes, bytes, bool]]) -> tuple[str, int, bytes]:
        name, (raw, deflated, allow_xz) = item
        if allow_xz and len(raw) >= XZ_MIN_RAW_BYTES and not name.endswith(XZ_SKIP_EXTENSIONS):
            xz_blob = _xz_cached(raw, cache=cache)
            if len(deflated) - len(xz_blob) >= XZ_MIN_SAVINGS_BYTES:
                return (name, ARCHIVE_V2_STANDALONE_XZ, xz_blob)
        return (name, ARCHIVE_V2_STANDALONE_DEFLATE, deflated)

    items = list(logical_entries.items())
    if len(items) <= 1:
        standalone_results = [_standalone_for(items[0])]
    else:
        workers = min(len(items), os.cpu_count() or 1, 8)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            standalone_results = list(pool.map(_standalone_for, items))
    standalone: dict[str, tuple[int, bytes]] = {
        name: (mode, payload) for name, mode, payload in standalone_results
    }

    # Group solid-eligible cold entries (< 1 MiB, allow_xz, non-.woff2) by (ext, prefix, name)
    # so similar JS/CSS/Shiki chunks share an LZMA2 dictionary.
    cold: list[tuple[str, bytes]] = [
        (name, raw)
        for name, (raw, _, allow_xz) in logical_entries.items()
        if allow_xz and len(raw) < SOLID_BLOCK_MAX_BYTES and not name.endswith(XZ_SKIP_EXTENSIONS)
    ]
    cold.sort(key=lambda kv: (Path(kv[0]).suffix, kv[0][:12], kv[0]))

    candidate_blocks: list[list[tuple[str, bytes]]] = []
    cur: list[tuple[str, bytes]] = []
    cur_sz = 0
    for name, raw in cold:
        if cur and cur_sz + len(raw) > SOLID_BLOCK_MAX_BYTES:
            candidate_blocks.append(cur)
            cur = []
            cur_sz = 0
        cur.append((name, raw))
        cur_sz += len(raw)
    if cur:
        candidate_blocks.append(cur)

    multi_blocks = [blk for blk in candidate_blocks if len(blk) >= 2]
    solid_blocks: list[tuple[bytes, list[tuple[bytes, int, int]]]] = []
    in_solid: set[str] = set()
    if multi_blocks:
        def _compress_block(blk: list[tuple[str, bytes]]) -> tuple[bytes, int, list[tuple[bytes, int, int]], list[str]]:
            buf = bytearray()
            members: list[tuple[bytes, int, int]] = []
            names: list[str] = []
            st_sum = 0
            for name, raw in blk:
                off = len(buf)
                buf.extend(raw)
                members.append((name.encode("utf-8"), off, len(raw)))
                names.append(name)
                st_sum += len(standalone[name][1])
            blk_xz = _xz_cached(bytes(buf), cache=cache)
            return (blk_xz, st_sum, members, names)

        if len(multi_blocks) == 1:
            compressed_blks = [_compress_block(multi_blocks[0])]
        else:
            workers = min(len(multi_blocks), os.cpu_count() or 1, 8)
            with ThreadPoolExecutor(max_workers=workers) as pool:
                compressed_blks = list(pool.map(_compress_block, multi_blocks))

        for blk_xz, st_sum, members, names in compressed_blks:
            if len(blk_xz) + ARCHIVE_V2_BLOCK.size + SOLID_BLOCK_MIN_SAVINGS_BYTES <= st_sum:
                solid_blocks.append((blk_xz, members))
                in_solid.update(names)

    # Build CMUXPK01 baseline for comparison; only emit CMUXPK02 when solid blocks actually win.
    v1_entries: dict[bytes, bytes] = {}
    for name, (mode, payload) in standalone.items():
        key = (name + XZ_SUFFIX).encode("utf-8") if mode == ARCHIVE_V2_STANDALONE_XZ else name.encode("utf-8")
        v1_entries[key] = payload
    v1_blob = build_deflate_archive(v1_entries)

    if not solid_blocks:
        return v1_blob

    v2_standalone = {
        name.encode("utf-8"): standalone[name]
        for name in logical_entries
        if name not in in_solid
    }
    v2_blob = build_solid_archive(v2_standalone, solid_blocks)
    if len(v2_blob) + SOLID_BLOCK_MIN_SAVINGS_BYTES <= len(v1_blob):
        return v2_blob
    return v1_blob


def pack_deflate_archive(
    directory: Path,
    *,
    include_raw_extensions: tuple[str, ...] = (),
    cache: Path | None = None,
    use_xz: bool = False,
    xz_raw_entries: bool = True,
) -> tuple[int, int, int] | None:
    """Consolidate sibling packed chunks (and optional raw extensions) into one `chunks.pack`.

    Eliminates per-file 4 KiB APFS block slack (and CodeResources plist entries) for hundreds of
    small cold chunks while keeping O(log N) random-access serving with zero global state.
    When `use_xz=True`, cold entries are solid-packed into <= 1 MiB XZ blocks (CMUXPK02) whenever
    solid compression beats per-entry XZ/DEFLATE (CMUXPK01), while hot raw entries (when
    `xz_raw_entries=False`) and `.woff2` fonts stay standalone raw-DEFLATE. Idempotent across
    incremental builds.
    """
    if directory.is_symlink() or not directory.is_dir():
        return None
    deflate_files: list[Path] = []
    xz_files: list[Path] = []
    raw_files: list[Path] = []
    with os.scandir(directory) as it:
        for entry in it:
            if entry.name == ARCHIVE_NAME or entry.is_symlink() or not entry.is_file(follow_symlinks=False):
                continue
            if entry.name.endswith(SUFFIX):
                deflate_files.append(Path(entry.path))
            elif entry.name.endswith(XZ_SUFFIX):
                xz_files.append(Path(entry.path))
            elif include_raw_extensions and entry.name.endswith(include_raw_extensions):
                raw_files.append(Path(entry.path))
    deflate_files.sort(key=lambda p: p.name)
    xz_files.sort(key=lambda p: p.name)
    raw_files.sort(key=lambda p: p.name)
    raw_names = {p.name for p in raw_files}

    archive_path = directory / ARCHIVE_NAME
    had_existing_archive = False
    existing_archive_size = 0
    pruned_existing = False
    # logical_name -> (raw_bytes, deflated_bytes, allow_xz)
    logical_entries: dict[str, tuple[bytes, bytes, bool]] = {}
    if archive_path.is_file() and not archive_path.is_symlink():
        existing_blob = archive_path.read_bytes()
        if not deflate_files and not xz_files and not raw_files:
            if not _archive_needs_prune(existing_blob, directory, raw_names):
                return None
        if existing_blob.startswith(ARCHIVE_V2_MAGIC):
            parsed_v2 = _parse_solid_archive(existing_blob)
            if parsed_v2 is not None:
                had_existing_archive = True
                existing_archive_size = len(existing_blob)
                for name_bytes, (raw, allow_xz) in parsed_v2.items():
                    try:
                        logical_str = name_bytes.decode("utf-8")
                    except UnicodeDecodeError:
                        pruned_existing = True
                        continue
                    if logical_str not in raw_names and (directory / logical_str).exists():
                        pruned_existing = True
                    else:
                        logical_entries[logical_str] = (
                            raw,
                            _deflate_cached(raw, cache=cache),
                            allow_xz and use_xz,
                        )
        else:
            parsed_v1 = _parse_deflate_archive(existing_blob)
            if parsed_v1 is not None:
                had_existing_archive = True
                existing_archive_size = len(existing_blob)
                for name_bytes, payload in parsed_v1.items():
                    try:
                        name_str = name_bytes.decode("utf-8")
                    except UnicodeDecodeError:
                        pruned_existing = True
                        continue
                    is_xz = name_str.endswith(XZ_SUFFIX)
                    logical_str = name_str[: -len(XZ_SUFFIX)] if is_xz else name_str
                    if logical_str not in raw_names and (directory / logical_str).exists():
                        pruned_existing = True
                    else:
                        if is_xz:
                            raw = lzma.decompress(payload)
                            deflated = _deflate_cached(raw, cache=cache)
                            logical_entries[logical_str] = (raw, deflated, use_xz)
                        else:
                            raw = zlib.decompress(payload, -15)
                            logical_entries[logical_str] = (raw, payload, False)

    if not deflate_files and not xz_files and not raw_files and not pruned_existing:
        return None

    consumed: list[Path] = []
    consumed_bytes = 0
    consumed_blocks = 0
    for path in deflate_files:
        logical_name = path.name[: -len(SUFFIX)]
        if (
            not logical_name
            or logical_name == ARCHIVE_NAME
            or logical_name.endswith(SUFFIX)
            or logical_name.endswith(XZ_SUFFIX)
        ):
            continue
        if logical_name in raw_names:
            path.unlink()
            continue
        raw_sibling = directory / logical_name
        if raw_sibling.exists():
            logical_entries.pop(logical_name, None)
            path.unlink()
            continue
        deflated = path.read_bytes()
        try:
            raw = zlib.decompress(deflated, -15)
        except zlib.error as exc:
            raise SystemExit(f"pack-webviews-chunks: {path.name} does not inflate: {exc}") from exc
        logical_entries[logical_name] = (raw, deflated, use_xz)
        consumed.append(path)
        consumed_bytes += len(deflated)
        consumed_blocks += blocks(len(deflated))

    for path in xz_files:
        logical_name = path.name[: -len(XZ_SUFFIX)]
        if (
            not logical_name
            or logical_name == ARCHIVE_NAME
            or logical_name.endswith(SUFFIX)
            or logical_name.endswith(XZ_SUFFIX)
        ):
            continue
        if logical_name in raw_names:
            path.unlink()
            continue
        raw_sibling = directory / logical_name
        if raw_sibling.exists():
            logical_entries.pop(logical_name, None)
            path.unlink()
            continue
        xz_blob = path.read_bytes()
        try:
            raw = lzma.decompress(xz_blob)
        except lzma.LZMAError as exc:
            raise SystemExit(f"pack-webviews-chunks: {path.name} does not decompress: {exc}") from exc
        deflated = _deflate_cached(raw, cache=cache)
        logical_entries[logical_name] = (raw, deflated, use_xz)
        consumed.append(path)
        consumed_bytes += len(xz_blob)
        consumed_blocks += blocks(len(xz_blob))

    if raw_files:
        if cache is not None:
            cache.mkdir(parents=True, exist_ok=True)

        def _compress_raw(rp: Path) -> tuple[Path, bytes, bytes]:
            raw = rp.read_bytes()
            return (rp, raw, _deflate_cached(raw, cache=cache))

        if len(raw_files) <= 1:
            compressed_raws = [_compress_raw(raw_files[0])]
        else:
            workers = min(len(raw_files), os.cpu_count() or 1, 8)
            with ThreadPoolExecutor(max_workers=workers) as pool:
                compressed_raws = list(pool.map(_compress_raw, raw_files))
        for path, raw, deflated in compressed_raws:
            logical_entries[path.name] = (raw, deflated, use_xz and xz_raw_entries)
            consumed.append(path)
            consumed_bytes += len(raw)
            consumed_blocks += blocks(len(raw))

    if not logical_entries:
        if had_existing_archive:
            archive_path.unlink()
        return None

    blob = _build_best_archive(logical_entries, use_xz=use_xz, cache=cache)
    if not had_existing_archive and blocks(len(blob)) >= consumed_blocks:
        return None
    expected_raw = {name.encode("utf-8"): raw for name, (raw, _, _) in logical_entries.items()}
    if read_archive_raw(blob) != expected_raw:
        raise SystemExit("pack-webviews-chunks: archive failed round-trip verification")

    write_atomic(archive_path, blob)
    for path in consumed:
        path.unlink()
    return (len(logical_entries), existing_archive_size + consumed_bytes, len(blob))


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
