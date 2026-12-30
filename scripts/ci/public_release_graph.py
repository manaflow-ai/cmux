"""Offline public Release graph and unsigned assembly replay. No workflow or publication caller.

All names are relative to a private attempt directory. Inputs are local fixtures,
including the producer pins and normalized ABI and signing policy in the existing
offline planner. This cannot authenticate producers or authorize release reuse.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import uuid

# Its siblings are found from its own directory, so the file imports under `python3 -I` and tools/py-isolated too.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lipo_merge_app_bundles as merge  # noqa: E402
import nightly_release_product_reuse as products  # noqa: E402
import universal_reuse_plan as replay  # noqa: E402

digest = products.reuse.sha256_file
THIN = replay.ARCHS
ALL = (*THIN, "universal")
MODES = {"all": ALL, "split": THIN, **{v: (v,) for v in ALL}}
MAIN = "Contents/MacOS/cmux"
DWARF = "cmux.app.dSYM/Contents/Resources/DWARF/cmux"
VERSION = ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion")


def paths(variant):
    if variant not in ALL:
        raise ValueError(variant)
    suffix = "" if variant == "universal" else "-" + variant
    return (f"work/{variant}", f"unsigned-{variant}.tar.gz", f"cmux-release-variant-{variant}",
            f"cmux-macos{suffix}.dmg", f"appcast-{variant}.xml")


def graph(mode, *, hits=(), tested=(), fallback=False, deltas=()):
    """Dependencies of the next attempt. Only validated hits and tested outputs are reusable."""
    variants = MODES[mode]
    pair = (mode == "all" and not fallback and "universal" not in tested
            and all(a not in tested or a in hits for a in THIN))
    nodes = {}
    for v in variants:
        # A retained DMG can satisfy publish but never assembly.
        if v not in tested or (pair and v in THIN):
            if pair and v == "universal":
                build = "assemble/universal"
                nodes[build] = tuple(f"unsigned/{a}" for a in THIN)
            elif v in THIN and v in hits:
                build = f"restore/{v}"
                nodes[build] = ()
            else:
                build = f"compile/{v}"
                nodes[build] = ("resolve", "helper")
            nodes[f"unsigned/{v}"] = (build,)
        if v in tested:
            nodes[f"retain/{v}"] = ()
            continue
        nodes[f"bundle/{v}"] = (f"unsigned/{v}", "resolve", "helper")
        nodes[f"sign/{v}"] = (f"bundle/{v}",)
        nodes[f"notarize/{v}"] = (f"sign/{v}",)
        nodes[f"verify/{v}"] = (f"notarize/{v}",)
        nodes[f"retain/{v}"] = (f"verify/{v}",)
        if v in deltas:
            nodes[f"delta/{v}"] = (f"verify/{v}",)
    nodes["publish"] = tuple(f"retain/{v}" for v in variants)
    return nodes


_DEFAULT_CHECK_OUTPUT = subprocess.check_output
_UUID_RE = re.compile(r"^UUID: ([0-9a-fA-F-]{36}) [(](arm64|x86_64)[)]", re.MULTILINE)
_MAX_MACHO_LOAD_CMDS = 16 * 1024 * 1024


def _macho_slice_uuid(fh, offset: int) -> tuple[str, str] | None:
    """Read (UUID, arch) from one thin Mach-O slice at `offset`, or None to fall back to dwarfdump."""
    fh.seek(offset)
    hdr = fh.read(32)
    if len(hdr) < 28:
        return None
    magic = hdr[:4]
    if magic == b"\xcf\xfa\xed\xfe":
        endian, hdr_size = "<", 32
    elif magic == b"\xfe\xed\xfa\xcf":
        endian, hdr_size = ">", 32
    elif magic == b"\xce\xfa\xed\xfe":
        endian, hdr_size = "<", 28
    elif magic == b"\xfe\xed\xfa\xce":
        endian, hdr_size = ">", 28
    else:
        return None
    if len(hdr) < hdr_size:
        return None
    cputype, cpusubtype, _filetype, ncmds, sizeofcmds = struct.unpack_from(endian + "IIIII", hdr, 4)
    arch = merge._cpu_arch_name(cputype, cpusubtype)
    if arch is None:
        return None
    if sizeofcmds > _MAX_MACHO_LOAD_CMDS:
        return None
    fh.seek(offset + hdr_size)
    buf = fh.read(sizeofcmds)
    if len(buf) < sizeofcmds:
        return None
    pos = 0
    for _ in range(ncmds):
        if pos + 8 > sizeofcmds:
            return None
        cmd, cmdsize = struct.unpack_from(endian + "II", buf, pos)
        if cmdsize < 8 or pos + cmdsize > sizeofcmds:
            return None
        if cmd == 0x1B and cmdsize >= 24:  # LC_UUID
            if arch in ("arm64", "x86_64"):
                return (str(uuid.UUID(bytes=buf[pos + 8 : pos + 24])).upper(), arch)
            return ("", arch)
        pos += cmdsize
    return None


def _macho_uuids_fast(path) -> list[tuple[str, str]] | None:
    """Extract (UUID, arch) rows directly from Mach-O LC_UUID load commands (0 forks), or None to fall back."""
    try:
        with open(path, "rb") as fh:
            head = fh.read(8)
            if len(head) < 8:
                return None
            magic_be = struct.unpack(">I", head[:4])[0]
            if magic_be in (0xCAFEBABE, 0xCAFEBABF):
                count = struct.unpack(">I", head[4:8])[0]
                if count == 0 or count > 32:
                    return None
                stride = 32 if magic_be == 0xCAFEBABF else 20
                fat_buf = fh.read(count * stride)
                if len(fat_buf) < count * stride:
                    return None
                offsets = []
                for i in range(count):
                    if magic_be == 0xCAFEBABF:
                        _ct, _cst, off, _sz, _al, _res = struct.unpack_from(">IIQQII", fat_buf, i * stride)
                    else:
                        _ct, _cst, off, _sz, _al = struct.unpack_from(">IIIII", fat_buf, i * stride)
                    offsets.append(off)
                rows = []
                for off in offsets:
                    hit = _macho_slice_uuid(fh, off)
                    if hit is None:
                        return None
                    if hit[0]:
                        rows.append(hit)
                return rows if rows else None
            hit = _macho_slice_uuid(fh, 0)
            if hit is None:
                return None
            return [hit] if hit[0] else None
    except OSError:
        return None


def uuids(path, dwarfdump):
    if (os.path.basename(str(dwarfdump)) in ("dwarfdump", "llvm-dwarfdump")
            and subprocess.check_output is _DEFAULT_CHECK_OUTPUT):
        rows = _macho_uuids_fast(path)
        if rows is not None:
            replay.require(len(rows) == len(dict(rows)), "missing or duplicate UUID")
            return set(rows)
    text = subprocess.check_output([dwarfdump, "--uuid", path], text=True)
    rows = _UUID_RE.findall(text)
    replay.require(rows and len(rows) == len(dict(rows)), "missing or duplicate UUID")
    return set(rows)


_ORIG_UUIDS = uuids


def input_key(*, source_root, sdk, deployment, dependencies):
    """Fixture for the closure portion of inputs_sha256, separate from toolchain and flags."""
    replay.require(all(isinstance(v, str) and v for v in (source_root, sdk, deployment))
                   and isinstance(dependencies, dict) and bool(dependencies)
                   and all(replay.digest(v) for v in dependencies.values()), "missing build input")
    data = json.dumps([source_root, sdk, deployment, dependencies], sort_keys=True)
    return hashlib.sha256(data.encode()).hexdigest()


def check_product(root, files, target, arch, lipo):
    app_name = products.APP
    actual: dict[str, tuple[Path, int, tuple[str, ...]]] = {}
    symbols: set[Path] = set()
    stack: list[tuple[str, tuple[str, ...]]] = [(os.fspath(root), ())]
    while stack:
        cur_dir, parts = stack.pop()
        with os.scandir(cur_dir) as it:
            for entry in it:
                # Refuse unmodelled links, including links to other products, in this bounded replay.
                if entry.is_symlink():
                    replay.require(False, "link outside fixture contract")
                entry_parts = (*parts, entry.name)
                if entry.is_dir(follow_symlinks=False):
                    stack.append((entry.path, entry_parts))
                elif entry.is_file(follow_symlinks=False):
                    if entry_parts[0] == app_name and len(entry_parts) > 1:
                        app_parts = entry_parts[1:]
                        actual["/".join(app_parts)] = (
                            Path(entry.path),
                            entry.stat(follow_symlinks=False).st_size,
                            app_parts,
                        )
                    if "DWARF" in entry_parts:
                        symbols.add(Path(*entry_parts))
    replay.require(actual.keys() == files.keys(), "incomplete app inventory")
    def _check_entry(entry_item):
        name, (path, size, app_parts) = entry_item
        item = files[name]
        replay.require(item["bytes"] == size and digest(path) == item["sha256"], name)
        replay.require("_CodeSignature" not in app_parts and path.name != "embedded.provisionprofile",
                       "already packaged")
        macho = merge.is_macho_magic(path)
        replay.require(macho == (item["kind"] == "macho"), f"{name} kind")
        if macho:
            replay.require(sorted(merge.lipo_archs(lipo, path)) == item["archs"], f"{name} archs")

    ordered_actual = sorted(actual.items())
    if len(ordered_actual) > 1:
        with ThreadPoolExecutor(max_workers=min(8, len(ordered_actual))) as pool:
            for _ in pool.map(_check_entry, ordered_actual):
                pass
    else:
        for entry_item in ordered_actual:
            _check_entry(entry_item)
    replay.require(files[MAIN].get("archs") == [arch], "expected thin main")
    info = plistlib.loads(actual["Contents/Info.plist"][0].read_bytes())
    for field in VERSION:
        replay.require(isinstance(info.get(field), str) and info[field] and info[field] == target.get(field), field)
    if len(symbols) > 1:
        ordered_symbols = sorted(symbols)
        with ThreadPoolExecutor(max_workers=min(8, len(ordered_symbols))) as pool:
            sym_ok = all(archs == [arch] for archs in pool.map(lambda p: merge.lipo_archs(lipo, root / p), ordered_symbols))
    else:
        sym_ok = all(merge.lipo_archs(lipo, root / p) == [arch] for p in symbols)
    replay.require(Path(DWARF) in symbols and sym_ok, "missing or wrong dSYM")
    return symbols


def assemble(document, archives, attempt, *, lipo="lipo", dwarfdump="dwarfdump"):
    """Rehash, unpack and merge into a private copy. Promote a complete tar without replacement."""
    if attempt.is_symlink() or not attempt.is_dir():
        raise ValueError("expected a private attempt directory")
    decision = replay.plan(document)
    if decision["decision"] != "compatible-offline":
        return decision
    target = document["target"]
    try:
        with tempfile.TemporaryDirectory(dir=attempt, prefix=".assemble-") as directory:
            scratch = Path(directory)
            def _prepare_arch(arch):
                archive = archives[arch]
                copy = scratch / f"{arch}.tar.gz"
                shutil.copyfile(archive, copy)
                replay.require(digest(copy) == target["producers"][arch]["archive_sha256"], f"{arch} digest")
                root_dir = scratch / arch
                products.unpack(copy, root_dir)
                syms = check_product(root_dir, document[arch]["files"], target, arch, lipo)
                return arch, root_dir, syms

            roots = {}
            symbols = {}
            with ThreadPoolExecutor(max_workers=len(THIN)) as pool:
                for arch, root_dir, syms in pool.map(_prepare_arch, THIN):
                    roots[arch] = root_dir
                    symbols[arch] = syms
            replay.require(symbols["arm64"] == symbols["x86_64"], "unpaired dSYM")
            output = scratch / "universal"
            shutil.copytree(roots["x86_64"], output)
            stats = merge.merge_products(roots["arm64"], output, lipo=lipo)
            replay.require(stats["merged_dsyms"] == len(symbols["arm64"]), "partial dSYM merge")
            # Verify each merged slice against the actual input, including the merger's best-effort dSYMs.
            plain_checks = []
            slice_checks = []
            for arch in THIN:
                merged = set(symbols[arch])
                for name, item in document[arch]["files"].items():
                    rel = Path(products.APP) / name
                    if item["kind"] == "macho" and item["archs"] == [arch] and not name.startswith(replay.RBH):
                        merged.add(rel)
                    else:
                        plain_checks.append((rel, name, item["sha256"]))
                for idx, rel in enumerate(sorted(merged)):
                    slice_checks.append((arch, rel, f"slice-{arch}-{idx}"))

            def _check_plain(entry):
                rel, name, expected_sha = entry
                replay.require(digest(output / rel) == expected_sha, f"changed {name}")

            def _check_slice(entry):
                arch, rel, tag = entry
                piece = merge.thin_slice(lipo, output / rel, arch, scratch, tag)
                try:
                    replay.require(digest(piece) == digest(roots[arch] / rel), f"changed {arch} {rel}")
                finally:
                    piece.unlink(missing_ok=True)

            total_checks = len(plain_checks) + len(slice_checks)
            if total_checks > 1:
                with ThreadPoolExecutor(max_workers=min(8, total_checks)) as pool:
                    futs = [pool.submit(_check_plain, item) for item in plain_checks]
                    futs.extend(pool.submit(_check_slice, item) for item in slice_checks)
                    for fut in futs:
                        fut.result()
            else:
                for item in plain_checks:
                    _check_plain(item)
                for item in slice_checks:
                    _check_slice(item)
            if uuids is _ORIG_UUIDS:
                with ThreadPoolExecutor(max_workers=2) as pool:
                    f_main = pool.submit(uuids, output / products.APP / MAIN, dwarfdump)
                    f_dwarf = pool.submit(uuids, output / DWARF, dwarfdump)
                    ids = f_main.result()
                    dwarf_ids = f_dwarf.result()
            else:
                ids = uuids(output / products.APP / MAIN, dwarfdump)
                dwarf_ids = uuids(output / DWARF, dwarfdump)
            replay.require(len(ids) == 2 and {arch for _, arch in ids} == set(THIN)
                           and ids == dwarf_ids, "dSYM UUID mismatch")
            staged = scratch / "universal.tar.gz"
            packed = products.pack(output, staged)
            replay.require(packed["archive"], packed.get("reason", "packing failed"))
            checksum = digest(staged)
            os.link(staged, attempt / paths("universal")[1])
            return dict(decision="assembled-offline", live_verified=False, sha256=checksum, **stats)
    except FileExistsError:
        raise  # staging conflict: never clean, overwrite or compile into an occupied destination
    except (OSError, ValueError, KeyError, TypeError, plistlib.InvalidFileException, merge.MergeError,
            products.reuse.Miss, subprocess.SubprocessError) as exc:
        return dict(decision="fallback-full-universal", live_verified=False, reason=str(exc))
