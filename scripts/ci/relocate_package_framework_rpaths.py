#!/usr/bin/env python3
"""Point a restored product's package-framework rpath at its own frameworks.

Debug builds link every Mach-O with an absolute rpath to the DerivedData they
were compiled in, <root>/derived-data-compile-admission/Build/Products/Debug/
PackageFrameworks, ahead of the bundle-relative ones. A consumer restores the
product into its own DerivedData, but on an owned Mac that producer path often
still exists: it is the canonical root's kept build, from another commit. dyld
then loads that commit's package frameworks first and aborts on a missing
symbol (the bundled CLI failing every CLI test with status 6 on main, 09-26).

This rewrites that rpath, in every Mach-O under the products directory, to the
products directory's own PackageFrameworks as an @loader_path-relative path,
then re-signs ad hoc what it changed and every bundle around it, innermost
first so each bundle seals its already-signed nested code.
A product restored where it was compiled has nothing to rewrite.

usage: relocate_package_framework_rpaths.py <Build/Products/Debug>
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import os
import re
import struct
import subprocess
import sys
from pathlib import Path

PRODUCER_PACKAGE_FRAMEWORKS = re.compile(
    r"^(?:/private)?/tmp/cmux-ci(?:-[0-9]{1,2})?/derived-data-compile-admission/Build/Products/Debug/PackageFrameworks/?$"
)

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
LC_RPATH = 0x8000001C
# Directories that hold no code: skipping them keeps the walk to seconds.
SKIPPED_SUFFIXES = (".swiftmodule", ".dSYM", ".swiftdoc", ".swiftsourceinfo")
BUNDLE_SUFFIXES = (".app", ".appex", ".framework", ".plugin", ".systemextension", ".xctest", ".bundle")


def _thin_rpaths(data: bytes, offset: int) -> list[str]:
    magic, = struct.unpack_from("<I", data, offset)
    if magic != MH_MAGIC_64:
        return []
    ncmds, _sizeofcmds = struct.unpack_from("<II", data, offset + 16)
    cursor = offset + 32
    rpaths: list[str] = []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, cursor)
        if cmd == LC_RPATH:
            path_offset, = struct.unpack_from("<I", data, cursor + 8)
            raw = data[cursor + path_offset:cursor + cmdsize]
            rpaths.append(raw.split(b"\0", 1)[0].decode("utf-8", "replace"))
        cursor += cmdsize
    return rpaths


def rpaths(path: Path) -> list[str]:
    """LC_RPATH entries of a Mach-O (every slice of a fat one), else []."""
    try:
        with path.open("rb") as handle:
            head = handle.read(8192)
            if len(head) < 32:
                return []
            magic_le, = struct.unpack_from("<I", head, 0)
            if magic_le == MH_MAGIC_64:
                sizeofcmds, = struct.unpack_from("<I", head, 20)
                need = 32 + sizeofcmds
                if need <= len(head):
                    return _thin_rpaths(head, 0)
                return _thin_rpaths(head + handle.read(need - len(head)), 0)
            magic_be, = struct.unpack_from(">I", head, 0)
            if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
                found: list[str] = []
                nfat, = struct.unpack_from(">I", head, 4)
                wide = magic_be == FAT_MAGIC_64
                for index in range(nfat):
                    if wide:
                        _, _, slice_offset, _, _, _ = struct.unpack_from(">iiQQII", head, 8 + index * 32)
                    else:
                        _, _, slice_offset, _, _ = struct.unpack_from(">iiIII", head, 8 + index * 20)
                    if slice_offset + 32 <= len(head):
                        if struct.unpack_from("<I", head, slice_offset)[0] != MH_MAGIC_64:
                            continue
                        sizeofcmds, = struct.unpack_from("<I", head, slice_offset + 20)
                        if slice_offset + 32 + sizeofcmds <= len(head):
                            found += _thin_rpaths(head, slice_offset)
                            continue
                    handle.seek(slice_offset)
                    slice_head = handle.read(4096)
                    if len(slice_head) < 32 or struct.unpack_from("<I", slice_head, 0)[0] != MH_MAGIC_64:
                        continue
                    sizeofcmds, = struct.unpack_from("<I", slice_head, 20)
                    need = 32 + sizeofcmds
                    if need > len(slice_head):
                        slice_head += handle.read(need - len(slice_head))
                    found += _thin_rpaths(slice_head, 0)
                return found
    except (OSError, struct.error):
        return []
    return []


def stale_rpaths(entries: list[str], own: str, own_real: str | None = None) -> list[str]:
    """The producer package-framework rpaths that are not this product's own."""
    if own_real is None:
        own_real = os.path.realpath(own.rstrip("/"))
    return sorted({entry for entry in entries
                   if PRODUCER_PACKAGE_FRAMEWORKS.match(entry)
                   and os.path.realpath(entry.rstrip("/")) != own_real})


def loadable(path: Path) -> bool:
    """False for a framework's dereferenced copies of its binary.

    Staging copies PackageFrameworks with `rsync -aL`, so X.framework/X and
    Versions/Current/X become plain files beside Versions/A/X. Install names
    always say Versions/A, so dyld never loads the copies, and codesign cannot
    seal them as a framework.
    """
    parts = path.parts
    for index in range(len(parts) - 1, -1, -1):
        if parts[index].endswith(".framework"):
            inner = parts[index + 1:]
            return len(inner) >= 3 and inner[0] == "Versions" and inner[1] != "Current"
    return True


def signing_target(path: Path, _exec_cache: dict[Path, str | None] | None = None) -> Path:
    """The code object codesign seals for a Mach-O: its bundle when it is one's main executable."""
    parts = path.parts
    if len(parts) >= 4 and parts[-3] == "Versions" and parts[-4] == path.name + ".framework":
        return path.parent
    if len(parts) >= 3 and parts[-2] == "MacOS" and parts[-3] == "Contents":
        bundle = path.parent.parent.parent
        info = path.parent.parent / "Info.plist"
        if _exec_cache is not None and info in _exec_cache:
            executable = _exec_cache[info]
        elif info.is_file():
            executable = _bundle_executable(info)
            if _exec_cache is not None:
                _exec_cache[info] = executable
        else:
            executable = None
            if _exec_cache is not None:
                _exec_cache[info] = None
        if executable == path.name:
            return bundle
    return path


def _bundle_executable(info: Path) -> str | None:
    import plistlib
    try:
        with info.open("rb") as handle:
            return plistlib.load(handle).get("CFBundleExecutable")
    except Exception:
        return None


def loader_relative(own: str, path: Path) -> str:
    """`own` as seen from the directory holding `path`, for an @loader_path rpath.

    Shorter than any producer path (a deep test-bundle framework needs about
    55 bytes against the producer's 82 or more), so it always fits the load commands
    the linker padded, and it survives copying the whole products directory.
    """
    return "@loader_path/" + os.path.relpath(own, path.parent)


def enclosing_bundles(path: Path, products: Path) -> list[Path]:
    """Every bundle between `path` and `products` whose seal covers it."""
    bundles = []
    for parent in path.parents:
        if parent == products or products not in parent.parents:
            break
        if parent.suffix not in BUNDLE_SUFFIXES:
            continue
        code = parent / "Versions/A" if (parent / "Versions/A").is_dir() else parent
        # Only a directory codesign recognizes as a bundle has a seal to renew.
        if any((code / info).is_file() for info in ("Contents/Info.plist", "Resources/Info.plist", "Info.plist")):
            bundles.append(code)
    return bundles


def run(command: list[str]) -> None:
    result = subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if result.returncode != 0:
        print(f"relocate-package-rpaths: {' '.join(command)} failed:\n{result.stderr}", file=sys.stderr)
        raise SystemExit(result.returncode)


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 64
    products = Path(argv[1])
    own = str(products / "PackageFrameworks")
    own_real = os.path.realpath(own.rstrip("/"))
    pending: list[tuple[Path, list[str]]] = []
    stack = [os.fspath(products)]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    try:
                        if entry.is_symlink():
                            continue
                        if entry.is_dir(follow_symlinks=False):
                            if not entry.name.endswith(SKIPPED_SUFFIXES):
                                stack.append(entry.path)
                            continue
                        if not entry.is_file(follow_symlinks=False):
                            continue
                    except OSError:
                        continue
                    path = Path(entry.path)
                    if not loadable(path):
                        continue
                    stale = stale_rpaths(rpaths(path), own, own_real=own_real)
                    if not stale:
                        continue
                    pending.append((path, stale))
        except OSError:
            continue
    if not pending:
        print("relocate-package-rpaths: nothing to rewrite")
        return 0
    pending.sort(key=lambda item: str(item[0]))

    def _rewrite_one(item: tuple[Path, list[str]]) -> Path:
        path, stale = item
        # One replacement; a second producer spelling (/tmp and /private/tmp)
        # would otherwise become a duplicate rpath, which install_name_tool refuses.
        command = ["install_name_tool", "-rpath", stale[0], loader_relative(own, path)]
        for stale_entry in stale[1:]:
            command += ["-delete_rpath", stale_entry]
        run(command + [str(path)])
        return path

    workers = min(8, os.cpu_count() or 4, len(pending))
    if workers > 1:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            rewritten = list(pool.map(_rewrite_one, pending))
    else:
        rewritten = [_rewrite_one(item) for item in pending]

    exec_cache: dict[Path, str | None] = {}
    targets = {signing_target(path, _exec_cache=exec_cache) for path in rewritten}
    for path in rewritten:
        targets.update(enclosing_bundles(path, products))
    # Seal innermost bundles strictly before enclosing outer bundles; targets at the
    # same path depth cannot enclose each other so they can be signed concurrently.
    by_depth: dict[int, list[Path]] = {}
    for target in sorted(targets, key=str):
        by_depth.setdefault(len(target.parts), []).append(target)

    def _sign_one(target: Path) -> None:
        run(["codesign", "--force", "--sign", "-", "--preserve-metadata=identifier,entitlements,flags,runtime",
             str(target)])

    for depth in sorted(by_depth, reverse=True):
        level = by_depth[depth]
        sign_workers = min(8, os.cpu_count() or 4, len(level))
        if sign_workers > 1:
            with ThreadPoolExecutor(max_workers=sign_workers) as pool:
                list(pool.map(_sign_one, level))
        else:
            _sign_one(level[0])
    print(f"relocate-package-rpaths: pointed {len(rewritten)} Mach-O file(s) at {own}; re-signed {len(targets)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
