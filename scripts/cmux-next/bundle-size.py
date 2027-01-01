#!/usr/bin/env python3
"""Measures the cmux NEXT app bundle and checks it against a size budget.

    bundle-size.py report APP [--dmg DMG] [--compressed] [--json OUT]
    bundle-size.py check  APP --budget BUDGET.json --variant arm64 [--dmg DMG]
    bundle-size.py summary APP --budget BUDGET.json --variant arm64 --dmg DMG
                           [--previous-dmg-bytes N] [--json OUT]
    bundle-size.py tree   APP [--dmg DMG] [--json OUT] [--top N]
    bundle-size.py breakdown APP [--dmg DMG] [--json OUT]
    bundle-size.py files  APP [--json OUT]
    bundle-size.py diff   OLD NEW [--top 20] [--json OUT] [--annotation]

`breakdown` is the installed app by what it is made of (CEF, cmux-tui, the
Swift app, other executables and frameworks, webviews, assets; every file in
one row, so they add up), then the symbols, unwind tables and identical copies
inside them. It hashes and reads load commands only, so it takes seconds; the
nightly's size step prints it and emits it as a `Bundle size breakdown`
annotation (one line of JSON) that cmuxterm-hq's NOW reads.

`files` writes every file's size, sorted by path (about 100 KB gzipped for a
nightly's 8,000 files; stable to diff). `diff` compares two of them, each a
`files` JSON (plain or .gz) or an app directory, and prints the top N growers
and shrinkers by bytes, per file and per component; a file that is added or
removed counts with its whole size. When both apps ship a symbol map for the
app framework or terminal CLI, it also ranks code growth in that binary by
Swift module and Rust crate. It is a report: it always exits 0. The
nightly's size step runs it against the previous nightly's DMG and emits the
top rows as a `Bundle size growers` annotation (--annotation, one line of JSON).

`report` prints the bundle by component: bytes on disk (file sizes, symlinks
not followed, so the CEF framework's top-level links count once) and, with
--compressed, an xz -6 estimate of what each component adds to the LZMA DMG.

`tree` is the full attribution (docs: cmuxterm-hq docs/perf/bundle-size.md):
each component, each Mach-O binary split into code, unwind tables, symbols and
signature, the bytes by kind (binaries, JS, CSS, HTML, fonts, images, wasm,
localizations, licenses), identical files shipped more than once, and the
largest files, and the app's code by language (Swift, Rust, C++,
Zig, C), read from the function map the app ships for in-app symbolication
(Contents/Resources/cmux-symbols.bin, written by scripts/write-app-symbol-map.py).
Its DMG column compresses every file on its own in 1 MiB LZMA
blocks, as a UDIF DMG does (its chunks are 1 MiB, so two copies of a file cost
twice in the DMG, unlike in `report --compressed`). It runs on Linux: get the
nightly's app with scripts/cmux-next/fetch-nightly-dmg.py.

`check` fails (exit 1) and names every rule that is broken:
  - a path that matches one of the variant's `forbidden` globs (files that a
    feature never reads, e.g. the x86_64 V8 snapshot in an arm64 app);
  - a component over its `components` cap;
  - the whole app over `app_max_bytes`, or the DMG over `dmg_max_bytes`.

`summary` prints the headline a nightly run shows: the DMG and app sizes, how
far each is over or under its cap, and the DMG's change since the previous
nightly (--previous-dmg-bytes, the published DMG's size). It always exits 0,
so it reports without gating.

The budget is a ratchet: when a cut lands, lower its caps to the new size
plus a little headroom, so the size never grows back unnoticed. See
plans/cmux-next/bundle-size-DESIGN.md.
"""

from __future__ import annotations

import argparse
import fnmatch
import gzip
import hashlib
import json
import lzma
import os
import plistlib
import re
import struct
import sys
import zlib
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

MIB = 1024 * 1024

# Components the report lists on their own; everything else in a listed
# parent folder is grouped under that parent. Paths are relative to the .app.
DEFAULT_COMPONENT_ROOTS = (
    "Contents/Frameworks",
    "Contents/Resources",
    "Contents/MacOS",
    "Contents/Library",
    "Contents/PlugIns",
    "Contents/Helpers",
    "Contents/XPCServices",
)


def walk_files(root: Path):
    """Yields (relative posix path, size) for every regular file under root."""
    def _walk(dirpath: str, rel_prefix: str):
        dirs: list[tuple[str, str]] = []
        files: list[tuple[str, os.DirEntry]] = []
        try:
            with os.scandir(dirpath) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            dirs.append((name, entry.path))
                        elif entry.is_file(follow_symlinks=False):
                            files.append((name, entry))
                    except OSError:
                        pass
        except OSError:
            return
        files.sort(key=lambda item: item[0])
        for name, entry in files:
            try:
                size = entry.stat(follow_symlinks=False).st_size
            except OSError:
                continue
            yield (f"{rel_prefix}{name}", size)
        dirs.sort(key=lambda item: item[0])
        for name, subpath in dirs:
            yield from _walk(subpath, f"{rel_prefix}{name}/")

    yield from _walk(os.fspath(root), "")


def all_paths(root: Path):
    """Every file, directory and symlink under root, relative, posix."""
    stack: list[tuple[str, str]] = [(os.fspath(root), "")]
    while stack:
        dirpath, rel_prefix = stack.pop()
        try:
            with os.scandir(dirpath) as it:
                for entry in it:
                    rel = f"{rel_prefix}{entry.name}"
                    yield rel
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, f"{rel}/"))
                    except OSError:
                        pass
        except OSError:
            pass


def component_of(rel: str, roots=DEFAULT_COMPONENT_ROOTS) -> str:
    """The component a file belongs to: <root>/<first child>, e.g.
    Contents/Frameworks/Chromium Embedded Framework.framework."""
    for r in roots:
        if rel == r or rel.startswith(r + "/"):
            rest = rel[len(r) + 1:]
            first = rest.split("/", 1)[0] if rest else ""
            return f"{r}/{first}" if first else r
    return rel.split("/", 2)[0] + "/" + (rel.split("/", 2)[1] if rel.count("/") else "")


def measure(app: Path) -> dict:
    """Sizes of the app by component, plus the file list."""
    if not (app / "Contents").is_dir():
        raise SystemExit(f"bundle-size: {app} is not an app bundle (no Contents/)")
    comps: dict[str, int] = {}
    files: dict[str, int] = {}
    for rel, size in walk_files(app):
        files[rel] = size
        c = component_of(rel)
        comps[c] = comps.get(c, 0) + size
    return {"app_bytes": sum(files.values()), "components": comps, "files": files}


def compressed_size(app: Path, rels: list[str]) -> int:
    """xz -6 size of the concatenated files: an estimate of DMG bytes."""
    comp = lzma.LZMACompressor(preset=6)
    n = 0
    for rel in rels:
        with open(app / rel, "rb") as f:
            while chunk := f.read(4 * MIB):
                n += len(comp.compress(chunk))
    return n + len(comp.flush())


def matches(rel: str, pattern: str) -> bool:
    """fnmatch where `**/` may also match nothing (top level)."""
    if fnmatch.fnmatchcase(rel, pattern):
        return True
    if pattern.startswith("**/"):
        return fnmatch.fnmatchcase(rel, pattern[3:])
    return False


def check(app: Path, budget: dict, variant: str, dmg: Path | None) -> list[str]:
    """The broken rules, empty when the app fits its budget."""
    try:
        rules = budget["variants"][variant]
    except KeyError:
        return [f"budget has no variant {variant!r}"]
    m = measure(app)
    problems: list[str] = []
    for pattern in rules.get("forbidden", []):
        hits = sorted(p for p in all_paths(app) if matches(p, pattern))
        for hit in hits[:5]:
            problems.append(f"forbidden: {hit} (rule {pattern})")
        if len(hits) > 5:
            problems.append(f"forbidden: {len(hits) - 5} more paths match {pattern}")
    for comp, cap in sorted(rules.get("components", {}).items()):
        size = m["components"].get(comp, 0)
        if size > cap:
            problems.append(
                f"component over budget: {comp} is {size} bytes ({size / MIB:.1f} MiB), cap {cap} ({cap / MIB:.1f} MiB)"
            )
    cap = rules.get("app_max_bytes")
    if cap is not None and m["app_bytes"] > cap:
        problems.append(f"app over budget: {m['app_bytes']} bytes ({m['app_bytes'] / MIB:.1f} MiB), cap {cap} ({cap / MIB:.1f} MiB)")
    cap = rules.get("dmg_max_bytes")
    if cap is not None:
        if dmg is None:
            problems.append("dmg_max_bytes is set but no --dmg was given")
        else:
            size = dmg.stat().st_size
            if size > cap:
                problems.append(f"DMG over budget: {dmg.name} is {size} bytes ({size / MIB:.1f} MiB), cap {cap} ({cap / MIB:.1f} MiB)")
    return problems


def report(app: Path, dmg: Path | None, compressed: bool) -> dict:
    m = measure(app)
    rows = []
    by_comp: dict[str, list[str]] = {}
    for rel in m["files"]:
        by_comp.setdefault(component_of(rel), []).append(rel)
    for comp, size in sorted(m["components"].items(), key=lambda kv: -kv[1]):
        row = {"component": comp, "bytes": size}
        if compressed:
            row["xz_bytes"] = compressed_size(app, by_comp[comp])
        rows.append(row)
    out = {"app": app.name, "app_bytes": m["app_bytes"], "components": rows}
    if dmg is not None:
        out["dmg"] = dmg.name
        out["dmg_bytes"] = dmg.stat().st_size
    return out


def print_report(r: dict) -> None:
    print(f"{r['app']}: {r['app_bytes'] / MIB:.1f} MiB on disk")
    if "dmg_bytes" in r:
        print(f"{r['dmg']}: {r['dmg_bytes'] / MIB:.1f} MiB")
    for row in r["components"]:
        if row["bytes"] < 512 * 1024:
            continue
        xz = f"  xz {row['xz_bytes'] / MIB:7.1f} MiB" if "xz_bytes" in row else ""
        print(f"  {row['bytes'] / MIB:8.1f} MiB{xz}  {row['component']}")


def mib(n: int) -> str:
    return f"{n / MIB:.1f} MiB"


def versus_cap(size: int, cap: int | None) -> str:
    if cap is None:
        return "no cap"
    if size > cap:
        return f"{mib(size - cap)} over its {mib(cap)} cap"
    return f"{mib(cap - size)} under its {mib(cap)} cap"


def summary(app: Path, budget: dict, variant: str, dmg: Path, previous_dmg_bytes: int | None) -> dict:
    """The sizes, caps and change a nightly run shows, and the rules it breaks."""
    rules = budget.get("variants", {}).get(variant, {})
    m = measure(app)
    dmg_bytes = dmg.stat().st_size
    out = {
        "variant": variant,
        "dmg": dmg.name,
        "dmg_bytes": dmg_bytes,
        "dmg_max_bytes": rules.get("dmg_max_bytes"),
        "app": app.name,
        "app_bytes": m["app_bytes"],
        "app_max_bytes": rules.get("app_max_bytes"),
        "previous_dmg_bytes": previous_dmg_bytes,
        "dmg_delta_bytes": None if previous_dmg_bytes is None else dmg_bytes - previous_dmg_bytes,
        "problems": check(app, budget, variant, dmg),
    }
    out["over_budget"] = bool(out["problems"])
    return out


def summary_lines(s: dict) -> list[str]:
    """Markdown for the run summary; the first line is the headline."""
    if s["dmg_delta_bytes"] is None:
        since = "no previous nightly to compare"
    else:
        d = s["dmg_delta_bytes"]
        sign = "+" if d >= 0 else "-"
        since = f"{sign}{mib(abs(d))} since the previous nightly ({mib(s['previous_dmg_bytes'])})"
    lines = [
        f"**DMG {mib(s['dmg_bytes'])}**: {versus_cap(s['dmg_bytes'], s['dmg_max_bytes'])} ({s['variant']}); {since}.",
        f"App {mib(s['app_bytes'])} on disk: {versus_cap(s['app_bytes'], s['app_max_bytes'])}.",
    ]
    if s["problems"]:
        lines.append("")
        lines.append("Over budget (cut the size, or raise the cap with a reason in the commit):")
        lines += [f"- {p}" for p in s["problems"]]
    return lines


# UDIF DMGs compress 1 MiB chunks (hdiutil ULMO), so a file's DMG cost is about
# its own 1 MiB blocks compressed one by one.
DMG_CHUNK = MIB
LZMA_RAW = [{"id": lzma.FILTER_LZMA2, "preset": 6}]

# Mach-O sections by what they are; anything else in __TEXT/__DATA counts as code and data.
UNWIND_SECTIONS = {"__eh_frame", "__gcc_except_tab", "__unwind_info"}
FONT_EXT = {".ttf", ".otf", ".woff", ".woff2"}
IMAGE_EXT = {".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp", ".icns", ".tiff", ".ico", ".car", ".pdf"}
KIND_BY_EXT = {
    ".js": "JS", ".mjs": "JS", ".cjs": "JS", ".css": "CSS", ".html": "HTML", ".htm": "HTML",
    ".wasm": "wasm", ".json": "JSON", ".pak": "Chromium .pak", ".dat": "ICU/V8 data", ".bin": "data .bin",
    ".ts": "TS source", ".md": "Markdown",
}


def dmg_estimate(path: str) -> int:
    """Bytes the file adds to an LZMA UDIF DMG: each 1 MiB block compressed on its own."""
    n = 0
    with open(path, "rb") as f:
        while block := f.read(DMG_CHUNK):
            n += len(lzma.compress(block, format=lzma.FORMAT_RAW, filters=LZMA_RAW))
    return n


def sha256_of(path: str) -> str:
    with open(path, "rb") as f:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(f, "sha256").hexdigest()
        h = hashlib.sha256()
        while chunk := f.read(4 * MIB):
            h.update(chunk)
        return h.hexdigest()


def _thin_macho_parts_from_header(buf: bytes, slice_size: int) -> dict[str, int] | None:
    if len(buf) < 32:
        return None
    magic = struct.unpack_from("<I", buf, 0)[0]
    if magic != 0xFEEDFACF:
        return None
    ncmds = struct.unpack_from("<I", buf, 16)[0]
    parts = {"code and data": 0, "unwind tables": 0, "symbols": 0, "export trie": 0, "code signature": 0}
    off = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack("<II", buf[off:off + 8])
        if cmd == 0x19:  # LC_SEGMENT_64
            seg = buf[off + 8: off + 24].rstrip(b"\0").decode(errors="replace")
            nsects = struct.unpack("<I", buf[off + 64: off + 68])[0]
            so = off + 72
            for _s in range(nsects):
                sect = buf[so: so + 16].rstrip(b"\0").decode(errors="replace")
                ssize = struct.unpack("<Q", buf[so + 40: so + 48])[0]
                stype = struct.unpack("<I", buf[so + 64: so + 68])[0] & 0xFF
                if stype not in (0x1, 0xC, 0x12):  # zerofill takes no file bytes
                    key = ("unwind tables" if sect in UNWIND_SECTIONS
                           else "debug info" if seg == "__DWARF" else "code and data")
                    parts[key] = parts.get(key, 0) + ssize
                so += 80
        elif cmd == 0x2:  # LC_SYMTAB
            _so, nsyms, _st, strsize = struct.unpack("<IIII", buf[off + 8: off + 24])
            parts["symbols"] += nsyms * 16 + strsize
        elif cmd == 0x80000033:  # LC_DYLD_EXPORTS_TRIE: dataoff, datasize
            parts["export trie"] += struct.unpack("<I", buf[off + 12: off + 16])[0]
        elif cmd in (0x22, 0x80000022):  # LC_DYLD_INFO(_ONLY): its last pair is export_off, export_size
            parts["export trie"] += struct.unpack("<I", buf[off + 44: off + 48])[0]
        elif cmd == 0x1D:  # LC_CODE_SIGNATURE
            parts["code signature"] += struct.unpack("<I", buf[off + 12: off + 16])[0]
        off += size
    parts["headers, link edit and padding"] = max(0, slice_size - sum(parts.values()))
    return parts


def macho_parts_file(path: str, total_size: int | None = None) -> dict[str, int] | None:
    """Like macho_parts(), reading only Mach-O headers and load commands from disk (0 heap copy of code/data)."""
    with open(path, "rb") as fh:
        if total_size is None:
            fh.seek(0, os.SEEK_END)
            total_size = fh.tell()
            fh.seek(0)
        if total_size < 32:
            return None
        head = fh.read(32)
        if len(head) < 32:
            return None
        magic_be = struct.unpack_from(">I", head, 0)[0]
        if magic_be in (0xCAFEBABE, 0xCAFEBABF):
            wide = magic_be == 0xCAFEBABF
            n = struct.unpack_from(">I", head, 4)[0]
            entry = 32 if wide else 20
            if n == 0 or n > 16 or 8 + n * entry > total_size:
                return None
            fh.seek(8)
            table = fh.read(n * entry)
            if len(table) < n * entry:
                return None
            parts: dict[str, int] = {}
            for i in range(n):
                e = table[entry * i: entry * (i + 1)]
                off, size = struct.unpack(">QQ", e[8:24]) if wide else struct.unpack(">II", e[8:16])
                if off >= total_size:
                    continue
                slice_len = min(size, total_size - off)
                if slice_len < 32:
                    continue
                fh.seek(off)
                shdr = fh.read(32)
                if len(shdr) < 32 or struct.unpack_from("<I", shdr, 0)[0] != 0xFEEDFACF:
                    continue
                ncmds = struct.unpack_from("<I", shdr, 16)[0]
                sizeofcmds = struct.unpack_from("<I", shdr, 20)[0]
                cmd_read = min(sizeofcmds if (sizeofcmds or ncmds == 0) else slice_len - 32, slice_len - 32)
                sbuf = shdr + fh.read(cmd_read)
                for k, v in (_thin_macho_parts_from_header(sbuf, slice_len) or {}).items():
                    parts[k] = parts.get(k, 0) + v
            if not parts:
                return None
            rest = "headers, link edit and padding"
            parts[rest] = parts.get(rest, 0) + max(0, total_size - sum(parts.values()))
            return parts
        if struct.unpack_from("<I", head, 0)[0] != 0xFEEDFACF:
            return None
        ncmds = struct.unpack_from("<I", head, 16)[0]
        sizeofcmds = struct.unpack_from("<I", head, 20)[0]
        cmd_read = min(sizeofcmds if (sizeofcmds or ncmds == 0) else total_size - 32, total_size - 32)
        buf = head + fh.read(cmd_read)
        return _thin_macho_parts_from_header(buf, total_size)


def macho_parts(data: bytes) -> dict[str, int] | None:
    """A Mach-O file's bytes split into code, unwind, symbols, export trie, signature and the rest;
    None when it is not a 64-bit Mach-O (thin or fat). The export trie is the names an executable
    exports to dlsym and to images loaded into it: no strip removes it, only a link flag
    (-no_exported_symbols, or an exported-symbols list)."""
    if len(data) < 32:
        return None
    magic = struct.unpack(">I", data[:4])[0]
    if magic in (0xCAFEBABE, 0xCAFEBABF):  # fat (32- or 64-bit offsets): each slice, plus the fat header and alignment
        wide = magic == 0xCAFEBABF
        n = struct.unpack(">I", data[4:8])[0]
        entry = 32 if wide else 20
        if n == 0 or n > 16 or 8 + n * entry > len(data):  # Java class files share 0xCAFEBABE
            return None
        parts: dict[str, int] = {}
        for i in range(n):
            e = data[8 + entry * i: 8 + entry * (i + 1)]
            off, size = struct.unpack(">QQ", e[8:24]) if wide else struct.unpack(">II", e[8:16])
            for k, v in (macho_parts(data[off:off + size]) or {}).items():
                parts[k] = parts.get(k, 0) + v
        if not parts:
            return None
        rest = "headers, link edit and padding"
        parts[rest] = parts.get(rest, 0) + max(0, len(data) - sum(parts.values()))
        return parts
    magic = struct.unpack("<I", data[:4])[0]
    if magic != 0xFEEDFACF:
        return None
    ncmds = struct.unpack("<I", data[16:20])[0]
    parts = {"code and data": 0, "unwind tables": 0, "symbols": 0, "export trie": 0, "code signature": 0}
    off = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack("<II", data[off:off + 8])
        if cmd == 0x19:  # LC_SEGMENT_64
            seg = data[off + 8: off + 24].rstrip(b"\0").decode(errors="replace")
            nsects = struct.unpack("<I", data[off + 64: off + 68])[0]
            so = off + 72
            for _s in range(nsects):
                sect = data[so: so + 16].rstrip(b"\0").decode(errors="replace")
                ssize = struct.unpack("<Q", data[so + 40: so + 48])[0]
                stype = struct.unpack("<I", data[so + 64: so + 68])[0] & 0xFF
                if stype not in (0x1, 0xC, 0x12):  # zerofill takes no file bytes
                    key = ("unwind tables" if sect in UNWIND_SECTIONS
                           else "debug info" if seg == "__DWARF" else "code and data")
                    parts[key] = parts.get(key, 0) + ssize
                so += 80
        elif cmd == 0x2:  # LC_SYMTAB
            _so, nsyms, _st, strsize = struct.unpack("<IIII", data[off + 8: off + 24])
            parts["symbols"] += nsyms * 16 + strsize
        elif cmd == 0x80000033:  # LC_DYLD_EXPORTS_TRIE: dataoff, datasize
            parts["export trie"] += struct.unpack("<I", data[off + 12: off + 16])[0]
        elif cmd in (0x22, 0x80000022):  # LC_DYLD_INFO(_ONLY): its last pair is export_off, export_size
            parts["export trie"] += struct.unpack("<I", data[off + 44: off + 48])[0]
        elif cmd == 0x1D:  # LC_CODE_SIGNATURE
            parts["code signature"] += struct.unpack("<I", data[off + 12: off + 16])[0]
        off += size
    parts["headers, link edit and padding"] = max(0, len(data) - sum(parts.values()))
    return parts


def kind_of(rel: str) -> str:
    """What a non-Mach-O file is, for the by-kind table."""
    low = rel.lower()
    name = low.rsplit("/", 1)[-1]
    ext = os.path.splitext(name)[1]
    if ".lproj/" in low or "/locales/" in low or "/_locales/" in low:
        return "localizations"
    if "licen" in low or name.startswith(("copying", "notice", "credits")):
        return "licenses"
    if ".dsym/" in low:
        return "debug info"
    if "/_codesignature/" in low or name in ("coderesources", "embedded.provisionprofile"):
        return "code signature"
    if ext in FONT_EXT:
        return "fonts"
    if ext in IMAGE_EXT:
        return "images"
    return KIND_BY_EXT.get(ext, "other")


def file_facts(job: tuple[str, str]) -> dict:
    """One file's size, DMG estimate, hash and, for Mach-O, its parts (runs in a worker)."""
    root, rel = job
    path = os.path.join(root, rel)
    with open(path, "rb") as f:
        head = f.read(4)
    size = os.path.getsize(path)
    facts = {"rel": rel, "bytes": size, "dmg": dmg_estimate(path), "sha256": sha256_of(path)}
    if head in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
        try:
            facts["macho"] = macho_parts_file(path, size)
        except struct.error:  # truncated load commands: counted as a plain file
            facts["macho"] = None
    return facts


SYMBOL_MAP = "Contents/Resources/cmux-symbols.bin"
TERMINAL_SYMBOL_MAP = "Contents/Resources/cmux-tui-symbols.bin"
# Unmangled names that are not C: Ghostty's C API is Zig, the app's Rust crates export C-ABI
# entry points, and Swift emits a few helpers without its mangling.
ZIG_PREFIXES = ("ghostty_",)
RUST_PREFIXES = ("cmux_", "uniffi_", "ffi_", "rust_")
SWIFT_PREFIXES = ("objectdestroy", "__swift_", "swift_")
RUST_LEGACY = re.compile(r"17h[0-9a-f]{16}E(?:\.[A-Za-z0-9_]+)*$")


def symbol_language(name: str) -> str:
    """The language a symbol map name was compiled from, by its mangling.

    The map drops Mach-O's leading underscore, as dladdr does: Swift's `_$s` reads `$s`, and the
    `__ZN` / `__RN` of C++ and Rust read `_ZN` / `_RN`.
    """
    if name.startswith(("$s", "_$s", "$S")) or name.startswith(SWIFT_PREFIXES):
        return "Swift"
    if name.startswith("_R") or (name.startswith("_ZN") and RUST_LEGACY.search(name)) or name.startswith(RUST_PREFIXES):
        return "Rust"
    if name.startswith("_Z"):
        return "C++"
    if name.startswith(("-[", "+[")):
        return "Objective-C"
    if name.startswith(ZIG_PREFIXES):
        return "Zig"
    return "C and other"


def expand_names(block: bytes, count: int) -> list[bytes]:
    """The names of a CMXSYM2 block; a legacy Rust hash reads back as 16 zeros."""
    shared, rests = block[:count], block[count:].split(b"\0")
    names, previous = [], b""
    for n, rest in zip(shared, rests):
        previous = previous[:n] + rest
        names.append(previous[:-1] + b"17h0000000000000000E" if previous[-1:] == b"\x01" else previous)
    return names


def symbol_map_functions(data: bytes) -> list[tuple[str, int]] | None:
    """(name, __TEXT,__text bytes) per function of a cmux-symbols.bin (its first slice), or None.

    The map names every function the linker kept a symbol for. A function with none (a static
    Zig or C function) counts toward the named one before it, so the Zig and C rows are close,
    not exact; Swift and Rust keep their names.
    """
    if data[:8] not in (b"CMXSYM1\0", b"CMXSYM2\0", b"CMXSYM3\0") or len(data) < 32:
        return None
    try:
        size, = struct.unpack_from("<I", data, 28)
        raw_payload = data[32:32 + size]
        payload = lzma.decompress(raw_payload) if data[:8] == b"CMXSYM3\0" else zlib.decompress(raw_payload, -15)
        count, = struct.unpack_from("<I", payload, 0)
        at, offsets, current = 4, [], 0
        for _ in range(count):
            value = shift = 0
            while True:
                byte = payload[at]
                at += 1
                value |= (byte & 0x7F) << shift
                shift += 7
                if not byte & 0x80:
                    break
            current += value
            offsets.append(current)
    except (struct.error, zlib.error, lzma.LZMAError, IndexError):
        return None
    names = expand_names(payload[at:], count) if data[:8] in (b"CMXSYM2\0", b"CMXSYM3\0") else payload[at:].split(b"\0")
    if len(names) < count:
        return None
    return [(names[i].decode("latin-1"), offsets[i + 1] - offsets[i]) for i in range(count - 1)]


def code_by_language(data: bytes) -> dict[str, int] | None:
    """__TEXT,__text bytes by language from a cmux-symbols.bin, or None (see symbol_map_functions)."""
    functions = symbol_map_functions(data)
    if functions is None:
        return None
    out: dict[str, int] = {}
    for name, size in functions:
        language = symbol_language(name)
        out[language] = out.get(language, 0) + size
    return dict(sorted(out.items(), key=lambda kv: -kv[1]))


SWIFT_MODULE = re.compile(r"_?\$[sS](\d+)")
RUST_LEGACY_CRATE = re.compile(r"_ZN(\d+)")
# Rust v0: the crate root is `C`, an optional `s<base62>_` disambiguator, then `<len>[_]<ident>`.
RUST_V0_CRATE = re.compile(r"C(?:s[0-9A-Za-z]*_)?(\d+)")


def code_module(name: str) -> str:
    """The Swift module or Rust crate a symbol map name belongs to, else its language.

    Swift code with no leading module, Rust paths starting with a qualified type, and Rust's
    unmangled C ABI exports each have their own row."""
    language = symbol_language(name)
    if language == "Swift":
        m = SWIFT_MODULE.match(name)
        if m:
            start, n = m.end(), int(m.group(1))
            return f"Swift {name[start:start + n]}"
        return "Swift (generic and standard library)"
    if language == "Rust":
        if not name.startswith(("_ZN", "_R")):
            return "Rust (C ABI exports)"
        m = RUST_LEGACY_CRATE.match(name) if name.startswith("_ZN") else RUST_V0_CRATE.search(name)
        if m:
            start, n = m.end(), int(m.group(1))
            if name.startswith("_R") and name[start:start + 1] == "_":
                start += 1
            crate = name[start:start + n]
            if len(crate) == n and crate.isidentifier():
                return f"Rust {crate}"
        return "Rust (qualified symbols)"
    return language


def code_by_module(data: bytes) -> dict[str, int] | None:
    """__TEXT,__text bytes by Swift module and Rust crate (code_module) from a cmux-symbols.bin, or None."""
    functions = symbol_map_functions(data)
    if functions is None:
        return None
    out: dict[str, int] = {}
    for name, size in functions:
        key = code_module(name)
        out[key] = out.get(key, 0) + size
    return dict(sorted(out.items()))


# cmux NEXT's code is this framework behind a stub executable (Packages/macOS/CmuxNext/Package.swift,
# CMUX-629); a live code build links it into the executable instead.
APP_CODE_FRAMEWORK = "Contents/Frameworks/CmuxNextApp.framework"
APP_CODE_BINARY = f"{APP_CODE_FRAMEWORK}/Versions/A/CmuxNextApp"


def app_code_binary(app: Path) -> str:
    """The binary that holds the app's code, which cmux-symbols.bin maps: the CmuxNextApp
    framework's, or the executable when the framework is absent (a static build)."""
    p = app / APP_CODE_BINARY
    return APP_CODE_BINARY if p.is_file() and not p.is_symlink() else app_executable(app)


def app_executable(app: Path) -> str:
    """Contents/MacOS/<CFBundleExecutable>, or the app's name when Info.plist does not say."""
    try:
        with open(app / "Contents/Info.plist", "rb") as f:
            name = plistlib.load(f).get("CFBundleExecutable")
    except (OSError, plistlib.InvalidFileException, ValueError):
        name = None
    return f"Contents/MacOS/{name if isinstance(name, str) and name else app.stem}"


def tree(app: Path, dmg: Path | None, top: int, jobs: int | None = None) -> dict:
    """The full attribution of the app (see `tree` in the module doc)."""
    if not (app / "Contents").is_dir():
        raise SystemExit(f"bundle-size: {app} is not an app bundle (no Contents/)")
    rels = [rel for rel, _ in walk_files(app)]
    with ProcessPoolExecutor(max_workers=jobs) as pool:
        facts = list(pool.map(file_facts, [(str(app), r) for r in rels], chunksize=16))
    comps: dict[str, dict] = {}
    kinds: dict[str, dict] = {}
    binaries = []
    by_hash: dict[str, list[dict]] = {}

    def add(table: dict, key: str, size: int, est: int) -> None:
        row = table.setdefault(key, {"bytes": 0, "dmg_bytes": 0, "files": 0})
        row["bytes"] += size
        row["dmg_bytes"] += est
        row["files"] += 1

    for f in facts:
        add(comps, component_of(f["rel"]), f["bytes"], f["dmg"])
        by_hash.setdefault(f["sha256"], []).append(f)
        parts = f.get("macho")
        if parts:
            binaries.append({"path": f["rel"], "bytes": f["bytes"], "dmg_bytes": f["dmg"], "parts": parts})
            # A binary's DMG bytes are shared out by its parts' sizes.
            for k, v in parts.items():
                share = round(f["dmg"] * v / f["bytes"]) if f["bytes"] else 0
                row = kinds.setdefault(f"Mach-O {k}", {"bytes": 0, "dmg_bytes": 0, "files": 0})
                row["bytes"] += v
                row["dmg_bytes"] += share
            kinds.setdefault("Mach-O code and data", {"bytes": 0, "dmg_bytes": 0, "files": 0})["files"] += 1
        else:
            add(kinds, kind_of(f["rel"]), f["bytes"], f["dmg"])
    dup_groups = []
    for group in by_hash.values():
        if len(group) > 1 and group[0]["bytes"] > 0:
            dup_groups.append({
                "bytes_each": group[0]["bytes"],
                "copies": len(group),
                "extra_bytes": group[0]["bytes"] * (len(group) - 1),
                "extra_dmg_bytes": group[0]["dmg"] * (len(group) - 1),
                "paths": sorted(g["rel"] for g in group),
            })
    dup_groups.sort(key=lambda g: -g["extra_bytes"])

    def rows(table: dict, label: str) -> list[dict]:
        return [{label: k, **v} for k, v in sorted(table.items(), key=lambda kv: -kv[1]["bytes"])]

    out = {
        "app": app.name,
        "app_bytes": sum(f["bytes"] for f in facts),
        "dmg_estimate_bytes": sum(f["dmg"] for f in facts),
        "files": len(facts),
        "components": rows(comps, "component"),
        "kinds": rows(kinds, "kind"),
        "binaries": sorted(binaries, key=lambda b: -b["bytes"]),
        "duplicates": {
            "extra_bytes": sum(g["extra_bytes"] for g in dup_groups),
            "extra_dmg_bytes": sum(g["extra_dmg_bytes"] for g in dup_groups),
            "groups": dup_groups[:top],
        },
        "largest_files": [{"path": f["rel"], "bytes": f["bytes"], "dmg_bytes": f["dmg"]}
                          for f in sorted(facts, key=lambda f: -f["bytes"])[:top]],
    }
    symbol_map = app / SYMBOL_MAP
    languages = code_by_language(symbol_map.read_bytes()) if symbol_map.is_file() else None
    if languages:
        out["code_by_language"] = {"binary": app_code_binary(app), "source": SYMBOL_MAP, "bytes": languages}
    if dmg is not None:
        out["dmg"] = dmg.name
        out["dmg_bytes"] = dmg.stat().st_size
    return out


def print_tree(t: dict, top: int) -> None:
    """The attribution as Markdown tables (MB = 10^6 bytes, as the doc uses)."""
    def mb(n: int) -> str:
        return f"{n / 1e6:.1f}"

    print(f"**{t['app']}**: {mb(t['app_bytes'])} MB on disk in {t['files']} files; "
          f"DMG estimate {mb(t['dmg_estimate_bytes'])} MB"
          + (f" (actual {t['dmg']}: {mb(t['dmg_bytes'])} MB)" if "dmg_bytes" in t else "") + ".")
    print("\n| Component | On disk (MB) | In DMG (MB) | Files |\n|---|---:|---:|---:|")
    for r in t["components"][:top]:
        print(f"| `{r['component']}` | {mb(r['bytes'])} | {mb(r['dmg_bytes'])} | {r['files']} |")
    print("\n| Kind | On disk (MB) | In DMG (MB) |\n|---|---:|---:|")
    for r in t["kinds"]:
        print(f"| {r['kind']} | {mb(r['bytes'])} | {mb(r['dmg_bytes'])} |")
    print("\n| Binary | On disk (MB) | In DMG (MB) | Code+data | Unwind | Symbols | Exports | Signature |"
          "\n|---|---:|---:|---:|---:|---:|---:|---:|")
    for b in t["binaries"][:top]:
        p = b["parts"]
        print(f"| `{b['path']}` | {mb(b['bytes'])} | {mb(b['dmg_bytes'])} | {mb(p.get('code and data', 0))} | "
              f"{mb(p.get('unwind tables', 0))} | {mb(p.get('symbols', 0))} | {mb(p.get('export trie', 0))} | "
              f"{mb(p.get('code signature', 0))} |")
    lang = t.get("code_by_language")
    if lang:
        total = sum(lang["bytes"].values()) or 1
        print(f"\n`{lang['binary']}` code (`__text`) by language, from `{lang['source']}`:")
        print("\n| Language | MB | Share |\n|---|---:|---:|")
        for name, n in lang["bytes"].items():
            print(f"| {name} | {mb(n)} | {100 * n / total:.1f}% |")
    d = t["duplicates"]
    print(f"\nIdentical files shipped more than once: {mb(d['extra_bytes'])} MB extra on disk, "
          f"{mb(d['extra_dmg_bytes'])} MB in the DMG.")
    for g in d["groups"][:10]:
        print(f"- {g['copies']}x {g['bytes_each']} bytes: `{g['paths'][0]}`, `{g['paths'][1]}`")


# The installed app split into what it is made of (CMUX-570, Leo: "what's the state of these"). Every file
# lands in exactly one category, so the rows add up to the app; the cross-cutting rows (symbols, unwind
# tables, identical copies) are parts of those files, shown again on their own.
CEF_FRAMEWORK = "Contents/Frameworks/Chromium Embedded Framework.framework"
WEBVIEW_ROOTS = ("Contents/Resources/markdown-viewer", "Contents/Resources/code-mode",
                 "Contents/Resources/code-mode.tar.xz")
CATEGORIES = (
    ("cef", "CEF (Chromium framework and its helper apps)"),
    ("cmux_tui", "cmux-tui (Resources/bin/cmux: cmux, acpmux, cmux-tui)"),
    ("swift_app", "Swift app (Contents/MacOS and CmuxNextApp.framework, Rust FFI linked in)"),
    ("other_executables", "Other executables (Rust helpers, Computer Use, remote browser host, ghostty)"),
    ("other_frameworks", "Other frameworks (WebRTC, Sentry, ...)"),
    ("webviews", "Webviews (React pages, agent pane, markdown viewer)"),
    ("assets", "Assets and data (images, fonts, localizations, themes, extensions, licenses)"),
)


def category_of(rel: str, is_macho: bool) -> str:
    if rel.startswith(CEF_FRAMEWORK + "/") or (rel.startswith("Contents/Frameworks/")
                                              and (" Helper" in rel.split("/")[2] or "cef" in rel.split("/")[2].lower())):
        return "cef"
    # Its function names, which the release strip moves out of it (strip-release-bundle.sh).
    if rel in ("Contents/Resources/bin/cmux", "Contents/Resources/cmux-tui-symbols.bin"):
        return "cmux_tui"
    if rel.startswith(("Contents/MacOS/", APP_CODE_FRAMEWORK + "/")):
        return "swift_app"
    if is_macho and rel.startswith(("Contents/Resources/", "Contents/Helpers/", "Contents/Library/",
                                    "Contents/PlugIns/", "Contents/XPCServices/")):
        return "other_executables"
    if rel.startswith(("Contents/Helpers/", "Contents/Library/", "Contents/PlugIns/", "Contents/XPCServices/")):
        return "other_executables"  # their plists, signatures and resources
    if rel.startswith("Contents/Frameworks/"):
        return "other_frameworks"
    top = "/".join(rel.split("/")[:3])
    if top.startswith("Contents/Resources/CmuxNext_") or top in WEBVIEW_ROOTS:
        return "webviews"
    return "assets"


def breakdown_facts(job: tuple[str, str]) -> dict:
    """A file's size, hash and Mach-O parts, without the DMG estimate (runs in a worker)."""
    root, rel = job
    path = os.path.join(root, rel)
    size = os.path.getsize(path)
    facts = {"rel": rel, "bytes": size, "sha256": sha256_of(path)}
    with open(path, "rb") as f:
        head = f.read(4)
    if head in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
        try:
            facts["macho"] = macho_parts_file(path, size)
        except struct.error:
            facts["macho"] = None
    return facts


def deferred_downloads(app: Path) -> dict:
    """Compressed payload bytes declared by the app's first-use pack pins.

    Missing pins mean that this build has no packs of that kind. An unreadable
    or invalid pin is unknown, never zero. No network requests are made.
    """
    result = {}
    for kind, filename, key in (("tools", "tool-packs.json", "tools"),
                                ("languages", "language-packs.json", "packs")):
        path = app / "Contents/Resources" / filename
        unknown = {"status": "invalid", "bytes": None, "packs": {}}
        try:
            if path.is_symlink():
                result[kind] = unknown
                continue
            pin = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            result[kind] = {"status": "absent", "bytes": 0, "packs": {}}
            continue
        except (OSError, UnicodeError, ValueError):
            result[kind] = unknown
            continue
        if (not isinstance(pin, dict) or type(pin.get("version")) is not int
                or pin["version"] != 1 or not isinstance(pin.get(key), dict)):
            result[kind] = unknown
            continue
        sizes = {}
        for name, entry in sorted(pin[key].items()):
            if not isinstance(entry, dict) or type(entry.get("size")) is not int or entry["size"] <= 0:
                result[kind] = unknown
                break
            sizes[name] = entry["size"]
        else:
            result[kind] = {"status": "ok", "bytes": sum(sizes.values()), "packs": sizes}
    return result


def add_download_totals(out: dict, app: Path) -> None:
    out["deferred_downloads"] = deferred_downloads(app)
    tools = out["deferred_downloads"]["tools"]["bytes"]
    languages = out["deferred_downloads"]["languages"]["bytes"]
    if "dmg_bytes" in out and tools is not None:
        out["dmg_plus_tools_bytes"] = out["dmg_bytes"] + tools
        if languages is not None:
            out["dmg_plus_all_packs_bytes"] = out["dmg_plus_tools_bytes"] + languages


def deferred_download_lines(b: dict) -> list[str]:
    def mb(n: int) -> str:
        return f"{n / 1e6:.1f} MB"

    lines = ["", "First-use downloads (compressed bytes declared by this build's pins):", ""]
    for kind in ("tools", "languages"):
        row = b["deferred_downloads"][kind]
        amount = "unknown (invalid pin)" if row["bytes"] is None else mb(row["bytes"])
        lines.append(f"- {kind.title()}: {amount} ({len(row['packs'])} packs)." if row["bytes"] is not None
                     else f"- {kind.title()}: {amount}.")
    for key, label in (("dmg_plus_tools_bytes", "DMG + all pinned tool packs"),
                       ("dmg_plus_all_packs_bytes", "DMG + all pinned tool and language packs")):
        if key in b:
            lines.append(f"- {label}: {mb(b[key])}.")
    return lines


def breakdown(app: Path, dmg: Path | None, jobs: int | None = None) -> dict:
    """The installed app by category, plus symbols, unwind tables and identical copies (see CATEGORIES).

    It reads sizes, hashes and Mach-O load commands only (no compression), so the nightly's size step
    runs it in seconds; `tree` is the deeper attribution."""
    if not (app / "Contents").is_dir():
        raise SystemExit(f"bundle-size: {app} is not an app bundle (no Contents/)")
    rels = [rel for rel, _ in walk_files(app)]
    with ProcessPoolExecutor(max_workers=jobs) as pool:
        facts = list(pool.map(breakdown_facts, [(str(app), r) for r in rels], chunksize=16))
    cats = {key: {"bytes": 0, "files": 0} for key, _ in CATEGORIES}
    symbols = unwind = debug_files = 0
    by_hash: dict[str, list[dict]] = {}
    for f in facts:
        parts = f.get("macho")
        row = cats[category_of(f["rel"], bool(parts))]
        row["bytes"] += f["bytes"]
        row["files"] += 1
        by_hash.setdefault(f["sha256"], []).append(f)
        if parts:
            symbols += parts.get("symbols", 0) + parts.get("debug info", 0)
            unwind += parts.get("unwind tables", 0)
        elif kind_of(f["rel"]) == "debug info":
            debug_files += f["bytes"]
    groups = sorted(([g for g in by_hash.values() if len(g) > 1 and g[0]["bytes"] > 0]),
                    key=lambda g: -g[0]["bytes"] * (len(g) - 1))
    out = {
        "schema": "cmux-bundle-breakdown/v1",
        "app": app.name,
        "app_bytes": sum(f["bytes"] for f in facts),
        "files": len(facts),
        "categories": [{"key": key, "title": title, **cats[key]} for key, title in CATEGORIES],
        "symbols_bytes": symbols,
        "debug_files_bytes": debug_files,
        "unwind_bytes": unwind,
        "duplicate_extra_bytes": sum(g[0]["bytes"] * (len(g) - 1) for g in groups),
        "duplicates": [{"bytes_each": g[0]["bytes"], "copies": len(g), "paths": sorted(x["rel"] for x in g)[:4]}
                       for g in groups[:10]],
    }
    try:
        with open(app / "Contents/Info.plist", "rb") as fh:
            info = plistlib.load(fh)
        out["version"] = str(info.get("CFBundleVersion", ""))
    except (OSError, plistlib.InvalidFileException, ValueError):
        pass
    if dmg is not None:
        out["dmg"] = dmg.name
        out["dmg_bytes"] = dmg.stat().st_size
    add_download_totals(out, app)
    return out


def breakdown_lines(b: dict) -> list[str]:
    """Markdown: one row per category (MB = 10^6 bytes), then the cross-cutting rows."""
    def mb(n: int) -> str:
        return f"{n / 1e6:.1f}"

    total = b["app_bytes"] or 1
    lines = [f"Installed **{mb(b['app_bytes'])} MB** in {b['files']} files"
             + (f"; DMG {mb(b['dmg_bytes'])} MB" if "dmg_bytes" in b else "") + ".", "",
             "| What | MB | Share | Files |", "|---|---:|---:|---:|"]
    for c in sorted(b["categories"], key=lambda c: -c["bytes"]):
        lines.append(f"| {c['title']} | {mb(c['bytes'])} | {100 * c['bytes'] / total:.1f}% | {c['files']} |")
    lines += ["", "Inside those files:", "",
              f"- Symbols and debug info in binaries: {mb(b['symbols_bytes'])} MB; dSYM files: {mb(b['debug_files_bytes'])} MB.",
              f"- Unwind tables in binaries: {mb(b['unwind_bytes'])} MB.",
              f"- Identical files shipped more than once: {mb(b['duplicate_extra_bytes'])} MB extra."]
    for g in b["duplicates"][:5]:
        lines.append(f"  - {g['copies']}x {mb(g['bytes_each'])} MB: " + ", ".join(f"`{p}`" for p in g["paths"][:2]))
    if "deferred_downloads" in b:
        lines.extend(deferred_download_lines(b))
    return lines


FILES_SCHEMA = 1


def files_manifest(app: Path) -> dict:
    """Every file's size by relative path: small, sorted, stable to diff."""
    m = measure(app)
    out = {"schema": FILES_SCHEMA, "kind": "bundle-files", "app": app.name, "app_bytes": m["app_bytes"],
           "files": dict(sorted(m["files"].items()))}
    for key, relative_path in (("code_modules", SYMBOL_MAP), ("terminal_code_modules", TERMINAL_SYMBOL_MAP)):
        symbol_map = app / relative_path
        modules = code_by_module(symbol_map.read_bytes()) if symbol_map.is_file() else None
        if modules:
            out[key] = modules
    return out


def load_manifest(path: Path) -> dict:
    """A `files` JSON (plain or gzipped) or an app directory, as a files manifest."""
    if path.is_dir():
        return files_manifest(path)
    raw = path.read_bytes()
    if raw[:2] == b"\x1f\x8b":
        raw = gzip.decompress(raw)
    m = json.loads(raw)
    if not isinstance(m, dict) or not isinstance(m.get("files"), dict):
        raise SystemExit(f"bundle-size: {path} is not a `files` JSON (no \"files\" table); make one with `files APP --json OUT`")
    return m


# The web bundles' content hash (esbuild: `chunk-T4FL3HZ4.js`) renames a file on every change, so a
# chunk that moved would be a removed row and an added row. Files that differ only in it are one row.
CONTENT_HASH = re.compile(r"-[A-Z0-9]{8}(?=\.[A-Za-z0-9.]+$)")


def diff_key(rel: str) -> str:
    return CONTENT_HASH.sub("-*", rel)


def diff_manifests(old: dict, new: dict, top: int = 20) -> dict:
    """Growers and shrinkers by bytes, per file and per component. Added and removed files count
    whole; an unchanged file is not a row. Files that differ only in a content hash are one row."""
    of, nf = old["files"], new["files"]
    groups: dict[str, list] = {}
    for i, table in enumerate((of, nf)):
        for rel, size in table.items():
            g = groups.setdefault(diff_key(rel), [None, None, 0, 0])
            g[i] = (g[i] or 0) + size
            g[2 + i] += 1
    rows = []
    for key in sorted(groups):
        a, b, na, nb = groups[key]
        if a == b:
            continue
        row = {"path": key, "old": a or 0, "new": b or 0, "delta": (b or 0) - (a or 0),
               "status": "added" if a is None else "removed" if b is None else "changed"}
        if max(na, nb) > 1:
            row["files"] = f"{na} to {nb} files"
        rows.append(row)
    comps: dict[str, list[int]] = {}
    for table, i in ((of, 0), (nf, 1)):
        for rel, size in table.items():
            comps.setdefault(component_of(rel), [0, 0])[i] += size
    crows = [{"component": c, "old": v[0], "new": v[1], "delta": v[1] - v[0]}
             for c, v in sorted(comps.items()) if v[0] != v[1]]

    def grow(rs):
        return sorted((r for r in rs if r["delta"] > 0), key=lambda r: (-r["delta"], r.get("path") or r.get("component") or r["module"]))[:top]

    def shrink(rs):
        return sorted((r for r in rs if r["delta"] < 0), key=lambda r: (r["delta"], r.get("path") or r.get("component") or r["module"]))[:top]

    # Compare each binary only when both builds ship its symbol map.
    mrows = []
    has_code_modules = False
    for key, prefix in (("code_modules", ""), ("terminal_code_modules", "Terminal CLI / ")):
        old_modules, new_modules = old.get(key), new.get(key)
        if not (isinstance(old_modules, dict) and old_modules and isinstance(new_modules, dict) and new_modules):
            continue
        has_code_modules = True
        for module in set(old_modules) | set(new_modules):
            old_size, new_size = old_modules.get(module, 0), new_modules.get(module, 0)
            if old_size != new_size:
                mrows.append({"module": prefix + module, "old": old_size, "new": new_size, "delta": new_size - old_size})
    old_total = sum(of.values())
    new_total = sum(nf.values())
    return {"old_app": old.get("app"), "new_app": new.get("app"), "old_bytes": old_total, "new_bytes": new_total,
            "delta": new_total - old_total, "files_changed": len(rows),
            "grew_bytes": sum(r["delta"] for r in rows if r["delta"] > 0),
            "shrank_bytes": -sum(r["delta"] for r in rows if r["delta"] < 0),
            "growers": grow(rows), "shrinkers": shrink(rows),
            "component_growers": grow(crows), "component_shrinkers": shrink(crows),
            "has_code_modules": has_code_modules, "module_growers": grow(mrows), "module_shrinkers": shrink(mrows)}


def diff_lines(d: dict, top: int = 20) -> list[str]:
    def mb(n: int) -> str:
        return f"{n / 1e6:+.2f} MB" if n else "0"

    def table(title: str, rows: list[dict], key: str) -> list[str]:
        if not rows:
            return []
        out = ["", f"**{title}**", "", f"| {key.capitalize()} | Old MB | New MB | Change |", "| --- | ---: | ---: | ---: |"]
        for r in rows[:top]:
            tag = " (" + ", ".join(x for x in (r["status"] if r.get("status") in ("added", "removed") else "", r.get("files", "")) if x) + ")"
            tag = "" if tag == " ()" else tag
            out.append(f"| `{r[key]}`{tag} | {r['old'] / 1e6:.2f} | {r['new'] / 1e6:.2f} | {mb(r['delta'])} |")
        return out

    lines = [f"App {d['old_bytes'] / 1e6:.1f} MB to {d['new_bytes'] / 1e6:.1f} MB ({mb(d['delta'])}); "
             f"{d['files_changed']} files changed, {d['grew_bytes'] / 1e6:.2f} MB grew, {d['shrank_bytes'] / 1e6:.2f} MB shrank."]
    lines += table(f"Top {top} growers, per file", d["growers"], "path")
    lines += table(f"Top {top} shrinkers, per file", d["shrinkers"], "path")
    lines += table("Growers, per component", d["component_growers"], "component")
    lines += table("Shrinkers, per component", d["component_shrinkers"], "component")
    lines += table("Code growers, per Swift module and Rust crate", d.get("module_growers", []), "module")
    lines += table("Code shrinkers, per Swift module and Rust crate", d.get("module_shrinkers", []), "module")
    if not d["growers"] and not d["shrinkers"]:
        lines.append("No file changed size.")
    return lines


def diff_annotation(d: dict, top: int = 20) -> str:
    """One line of JSON for a check-run annotation (GitHub keeps ~64 KB; this stays near 4 KB):
    [path, delta bytes] pairs. NOW reads `growers` and `shrinkers`."""
    def pairs(rows, key):
        return [[r[key][-120:], r["delta"]] for r in rows[:top]]

    keep = {"schema": 1, "old_bytes": d["old_bytes"], "new_bytes": d["new_bytes"], "delta": d["delta"],
            "files_changed": d["files_changed"], "growers": pairs(d["growers"], "path"),
            "shrinkers": pairs(d["shrinkers"], "path"),
            "component_growers": pairs(d["component_growers"], "component")[:5],
            "component_shrinkers": pairs(d["component_shrinkers"], "component")[:5],
            "module_growers": pairs(d.get("module_growers", []), "module")[:10],
            "module_shrinkers": pairs(d.get("module_shrinkers", []), "module")[:5]}
    return json.dumps(keep, separators=(",", ":")).replace("%", "%25")


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("report")
    r.add_argument("app", type=Path)
    r.add_argument("--dmg", type=Path)
    r.add_argument("--compressed", action="store_true")
    r.add_argument("--json", type=Path)
    c = sub.add_parser("check")
    c.add_argument("app", type=Path)
    c.add_argument("--budget", type=Path, required=True)
    c.add_argument("--variant", required=True)
    c.add_argument("--dmg", type=Path)
    s = sub.add_parser("summary")
    s.add_argument("app", type=Path)
    s.add_argument("--budget", type=Path, required=True)
    s.add_argument("--variant", required=True)
    s.add_argument("--dmg", type=Path, required=True)
    s.add_argument("--previous-dmg-bytes", type=int)
    s.add_argument("--json", type=Path)
    t = sub.add_parser("tree")
    t.add_argument("app", type=Path)
    t.add_argument("--dmg", type=Path)
    t.add_argument("--json", type=Path)
    t.add_argument("--top", type=int, default=30)
    t.add_argument("--jobs", type=int)
    b = sub.add_parser("breakdown")
    b.add_argument("app", type=Path)
    b.add_argument("--dmg", type=Path)
    b.add_argument("--json", type=Path)
    b.add_argument("--jobs", type=int)
    f = sub.add_parser("files")
    f.add_argument("app", type=Path)
    f.add_argument("--json", type=Path, help="write the manifest here (gzipped when it ends in .gz)")
    d = sub.add_parser("diff")
    d.add_argument("old", type=Path)
    d.add_argument("new", type=Path)
    d.add_argument("--top", type=int, default=20)
    d.add_argument("--json", type=Path)
    d.add_argument("--annotation", action="store_true", help="print the one-line annotation JSON instead of tables")
    a = ap.parse_args(argv)
    if a.cmd == "files":
        out = files_manifest(a.app)
        text = json.dumps(out, separators=(",", ":")) + "\n"
        if a.json:
            # mtime=0: the same files give the same bytes.
            a.json.write_bytes(gzip.compress(text.encode(), 9, mtime=0) if a.json.suffix == ".gz" else text.encode())
        print(f"{out['app']}: {len(out['files'])} files, {out['app_bytes']} bytes")
        return 0
    if a.cmd == "diff":
        out = diff_manifests(load_manifest(a.old), load_manifest(a.new), a.top)
        print(diff_annotation(out, a.top) if a.annotation else "\n".join(diff_lines(out, a.top)))
        if a.json:
            a.json.write_text(json.dumps(out, indent=2) + "\n")
        return 0
    if a.cmd == "breakdown":
        out = breakdown(a.app, a.dmg, a.jobs)
        print("\n".join(breakdown_lines(out)))
        if a.json:
            a.json.write_text(json.dumps(out, indent=2) + "\n")
        return 0
    if a.cmd == "tree":
        out = tree(a.app, a.dmg, a.top, a.jobs)
        print_tree(out, a.top)
        if a.json:
            a.json.write_text(json.dumps(out, indent=2) + "\n")
        return 0
    if a.cmd == "report":
        out = report(a.app, a.dmg, a.compressed)
        print_report(out)
        if a.json:
            a.json.write_text(json.dumps(out, indent=2) + "\n")
        return 0
    budget = json.loads(a.budget.read_text())
    if a.cmd == "summary":
        out = summary(a.app, budget, a.variant, a.dmg, a.previous_dmg_bytes)
        print("\n".join(summary_lines(out)))
        if a.json:
            a.json.write_text(json.dumps(out, indent=2) + "\n")
        return 0
    problems = check(a.app, budget, a.variant, a.dmg)
    for p in problems:
        print(f"bundle-size: {p}", file=sys.stderr)
    if problems:
        print("bundle-size: over budget; see plans/cmux-next/bundle-size-DESIGN.md", file=sys.stderr)
        return 1
    print(f"bundle-size: {a.app.name} fits the {a.variant} budget")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
