#!/usr/bin/env python3
"""Merge a reused arm64 cmux.app with a freshly compiled x86_64 cmux.app into a universal bundle.

Used by RC builds (app-build-release.sh) when nightly-next already compiled an identical-input arm64
cmux.app: RC compiles ONLY ARCHS=x86_64, then this script lipo-merges every Mach-O slice from the
reused arm64 bundle into the freshly compiled x86_64 bundle (in place) and carries over arm64-only
embedded payloads that an x86_64-only Xcode build intentionally skips:
  - Contents/Helpers/cmux-remote-browser-host.app (arm64-only by design; dropped for thin x86_64)
  - Arch-named CEF resources under Contents/Frameworks/Chromium Embedded Framework.framework/
    present only in the arm64 bundle (e.g. v8_context_snapshot.arm64.bin)

Matching .dSYM DWARF binaries beside cmux.app are lipo-merged too so Sentry receives universal dSYMs.
Every Mach-O inside cmux.app outside Iroh.framework (dropped right after the build),
cmux-remote-browser-host.app (arm64-only), and cmux-tui-ssh (cross-platform SSH payloads) is verified
to carry both arm64 and x86_64 slices; any unexpected mismatch exits non-zero so app-build-release.sh
falls back cleanly to a full universal build.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import filecmp
import hashlib
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

APP_NAME = "cmux.app"
MACHO_MAGICS = {
    b"\xcf\xfa\xed\xfe",  # MH_MAGIC_64 (little-endian)
    b"\xce\xfa\xed\xfe",  # MH_MAGIC (little-endian)
    b"\xfe\xed\xfa\xcf",  # MH_CIGAM_64
    b"\xfe\xed\xfa\xce",  # MH_CIGAM
    b"\xca\xfe\xba\xbe",  # FAT_MAGIC (big-endian)
    b"\xbe\xba\xfe\xca",  # FAT_CIGAM
    b"\xca\xfe\xba\xbf",  # FAT_MAGIC_64
    b"\xbf\xba\xfe\xca",  # FAT_CIGAM_64
}
REQUIRED_ARCHS = frozenset({"arm64", "x86_64"})
SKIP_PREFIXES = (
    "Contents/Resources/bin/cmux-tui-ssh/",
    "Contents/Frameworks/Iroh.framework/",
)
ARM64_ONLY_PREFIXES = (
    "Contents/Helpers/cmux-remote-browser-host.app/",
)
CEF_FRAMEWORK_REL = "Contents/Frameworks/Chromium Embedded Framework.framework"
RBH_REL = "Contents/Helpers/cmux-remote-browser-host.app"


class MergeError(RuntimeError):
    """Raised when the arm64 + x86_64 bundles cannot be merged cleanly."""


def is_macho_magic(path: Path) -> bool:
    if path.is_symlink() or not path.is_file():
        return False
    try:
        with path.open("rb") as handle:
            return handle.read(4) in MACHO_MAGICS
    except OSError:
        return False


_CPU_ARCH_NAMES = {
    0x01000007: {8: "x86_64h"},  # CPU_TYPE_X86_64 -> default x86_64
    0x0100000C: {2: "arm64e"},   # CPU_TYPE_ARM64 -> default arm64
}
_CPU_ARCH_DEFAULT = {
    0x01000007: "x86_64",
    0x0100000C: "arm64",
}


def _cpu_arch_name(cputype: int, cpusubtype: int) -> str | None:
    default = _CPU_ARCH_DEFAULT.get(cputype)
    if default is None:
        return None
    sub = cpusubtype & 0x00FFFFFF
    if sub in (0, 3):  # ALL / X86_64_ALL
        return default
    return _CPU_ARCH_NAMES[cputype].get(sub)


def _macho_archs_fast(path: Path) -> list[str] | None:
    """Parse thin/fat Mach-O architectures directly from the header (0 forks), or None to fall back to `lipo`."""
    try:
        with path.open("rb") as handle:
            head = handle.read(4096)
    except OSError:
        return []
    if len(head) < 12:
        return []
    magic_bytes = head[:4]
    if magic_bytes not in MACHO_MAGICS:
        return []
    magic_be = struct.unpack(">I", magic_bytes)[0]
    if magic_be in (0xCAFEBABE, 0xCAFEBABF):  # FAT_MAGIC / FAT_MAGIC_64
        count = struct.unpack(">I", head[4:8])[0]
        if count == 0 or count > 32:
            # Java .class files share 0xCAFEBABE magic.
            return []
        stride = 32 if magic_be == 0xCAFEBABF else 20
        if 8 + count * stride > len(head):
            return None
        archs: list[str] = []
        for i in range(count):
            off = 8 + i * stride
            cputype, cpusubtype = struct.unpack(">II", head[off : off + 8])
            name = _cpu_arch_name(cputype, cpusubtype)
            if name is None:
                return None
            archs.append(name)
        return archs
    if magic_bytes in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe"):
        cputype, cpusubtype = struct.unpack("<II", head[4:12])
    elif magic_bytes in (b"\xfe\xed\xfa\xcf", b"\xfe\xed\xfa\xce"):
        cputype, cpusubtype = struct.unpack(">II", head[4:12])
    else:
        return None
    name = _cpu_arch_name(cputype, cpusubtype)
    return [name] if name is not None else None


def lipo_archs(lipo: str, path: Path) -> list[str]:
    if os.path.basename(lipo) == "lipo":
        fast = _macho_archs_fast(path)
        if fast is not None:
            return fast
    result = subprocess.run([lipo, "-archs", str(path)], capture_output=True, text=True, check=False)
    if result.returncode != 0:
        return []
    return result.stdout.split()


def skip_macho(rel_posix: str) -> bool:
    return any(rel_posix.startswith(prefix) for prefix in SKIP_PREFIXES)


def is_arm64_only_path(rel_posix: str) -> bool:
    return any(rel_posix.startswith(prefix) for prefix in ARM64_ONLY_PREFIXES)


def thin_slice(lipo: str, src: Path, arch: str, scratch: Path, label: str) -> Path:
    dest = scratch / f"{label}.{arch}"
    result = subprocess.run([lipo, str(src), "-thin", arch, "-output", str(dest)], capture_output=True, text=True, check=False)
    if result.returncode != 0:
        raise MergeError(f"lipo -thin {arch} failed for {src}: {result.stderr.strip()}")
    return dest


def merge_macho_pair(
    lipo: str,
    arm_file: Path,
    x86_file: Path,
    scratch: Path,
    rel_posix: str,
    *,
    x_archs: set[str] | None = None,
) -> bool:
    """Merge arm_file (arm64) and x86_file (x86_64) in place at x86_file. Returns True if lipo ran."""
    if x_archs is None:
        x_archs = set(lipo_archs(lipo, x86_file))
    if not x_archs:
        # Not a Mach-O (e.g. a Java .class file sharing 0xCAFEBABE magic).
        return False
    if REQUIRED_ARCHS <= x_archs:
        return False
    if "x86_64" not in x_archs:
        raise MergeError(f"x86_64 bundle Mach-O {rel_posix} has unexpected archs: {sorted(x_archs)}")
    if not arm_file.is_file() or arm_file.is_symlink():
        raise MergeError(f"arm64 bundle is missing matching Mach-O for {rel_posix}")
    a_archs = set(lipo_archs(lipo, arm_file))
    if "arm64" not in a_archs:
        raise MergeError(f"arm64 bundle Mach-O {rel_posix} lacks arm64 slice (has {sorted(a_archs)})")

    tag = hashlib.sha1(rel_posix.encode("utf-8")).hexdigest()[:12]
    arm_input = arm_file if a_archs == {"arm64"} else thin_slice(lipo, arm_file, "arm64", scratch, f"arm-{tag}")
    x86_input = x86_file if x_archs == {"x86_64"} else thin_slice(lipo, x86_file, "x86_64", scratch, f"x86-{tag}")

    mode = x86_file.stat().st_mode
    tmp_out = x86_file.with_name(f".{x86_file.name}.lipo-tmp.{os.getpid()}.{threading.get_ident()}")
    try:
        result = subprocess.run(
            [lipo, "-create", str(arm_input), str(x86_input), "-output", str(tmp_out)],
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode != 0:
            raise MergeError(f"lipo -create failed for {rel_posix}: {result.stderr.strip()}")
        # Check the launcher while both inputs still exist. Architecture labels alone
        # cannot tell whether the merged executable contains the requested bytes.
        if rel_posix == "Contents/MacOS/cmux":
            def _verify_slice(arch_source: tuple[str, Path]) -> None:
                arch, source = arch_source
                piece = thin_slice(lipo, tmp_out, arch, scratch, f"verify-main-{tag}")
                if not filecmp.cmp(source, piece, shallow=False):
                    raise MergeError(f"changed {arch} slice in {rel_posix}")

            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                for fut in [pool.submit(_verify_slice, item) for item in (("arm64", arm_input), ("x86_64", x86_input))]:
                    fut.result()
        os.chmod(tmp_out, mode)
        os.replace(tmp_out, x86_file)
    except Exception:
        tmp_out.unlink(missing_ok=True)
        raise

    merged_archs = set(lipo_archs(lipo, x86_file))
    if not (REQUIRED_ARCHS <= merged_archs):
        raise MergeError(f"merged Mach-O {rel_posix} has archs {sorted(merged_archs)}, expected arm64 and x86_64")
    return True


def _clone_dir_or_copy(src: Path, dst: Path) -> None:
    try:
        here = str(Path(__file__).resolve().parent)
        if here not in sys.path:
            sys.path.insert(0, here)
        import apfs_clone  # noqa: PLC0415
        if apfs_clone.clone_directory(src, dst):
            return
    except Exception:
        pass
    shutil.copytree(src, dst, symlinks=True)


def copy_arm64_only_payloads(arm_app: Path, x86_app: Path) -> tuple[bool, int]:
    """Copy arm64-only payloads skipped by an x86_64-only Xcode build."""
    copied_rbh = False
    arm_rbh = arm_app / RBH_REL
    x86_rbh = x86_app / RBH_REL
    if arm_rbh.is_dir() and not x86_rbh.exists():
        x86_rbh.parent.mkdir(parents=True, exist_ok=True)
        _clone_dir_or_copy(arm_rbh, x86_rbh)
        copied_rbh = True

    copied_cef_files = 0
    arm_cef = arm_app / CEF_FRAMEWORK_REL
    x86_cef = x86_app / CEF_FRAMEWORK_REL
    if arm_cef.is_dir() and x86_cef.is_dir():
        stack = [(os.fspath(arm_cef), "")]
        while stack:
            cur_dir, rel_prefix = stack.pop()
            try:
                with os.scandir(cur_dir) as entries:
                    for entry in entries:
                        rel_name = f"{rel_prefix}{entry.name}"
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, rel_name + "/"))
                            continue
                        dst = x86_cef / rel_name
                        if not dst.exists() and not dst.is_symlink():
                            dst.parent.mkdir(parents=True, exist_ok=True)
                            shutil.copy2(entry.path, dst, follow_symlinks=False)
                            copied_cef_files += 1
            except OSError:
                continue
    return copied_rbh, copied_cef_files


def _find_dsym_dwarf_dirs(products: Path) -> list[Path]:
    found: list[Path] = []
    stack = [(os.fspath(products), True)]
    while stack:
        cur_dir, is_top = stack.pop()
        try:
            with os.scandir(cur_dir) as entries:
                for entry in entries:
                    if not entry.is_dir(follow_symlinks=False):
                        continue
                    if is_top and entry.name == APP_NAME:
                        continue
                    if entry.name.endswith(".dSYM"):
                        dwarf_dir = Path(entry.path) / "Contents" / "Resources" / "DWARF"
                        if dwarf_dir.is_dir():
                            found.append(dwarf_dir)
                        continue
                    stack.append((entry.path, False))
        except OSError:
            continue
    found.sort()
    return found


def merge_dsyms(lipo: str, arm_products: Path, x86_products: Path, scratch: Path) -> int:
    """Best-effort lipo merge of matching .dSYM DWARF Mach-O binaries beside cmux.app."""
    pairs: list[tuple[Path, Path, str]] = []
    for dwarf_dir in _find_dsym_dwarf_dirs(x86_products):
        for x86_dwarf in sorted(dwarf_dir.iterdir()):
            if not is_macho_magic(x86_dwarf):
                continue
            rel = x86_dwarf.relative_to(x86_products)
            arm_dwarf = arm_products / rel
            if not is_macho_magic(arm_dwarf):
                continue
            pairs.append((arm_dwarf, x86_dwarf, rel.as_posix()))
    if not pairs:
        return 0

    def _merge_one(item: tuple[Path, Path, str]) -> int:
        arm_dwarf, x86_dwarf, rel_posix = item
        try:
            return 1 if merge_macho_pair(lipo, arm_dwarf, x86_dwarf, scratch, rel_posix) else 0
        except MergeError as why:
            print(f"::warning title=RC dSYM lipo merge::skipping {rel_posix}: {why}", file=sys.stderr)
            return 0

    if len(pairs) == 1:
        return _merge_one(pairs[0])
    workers = min(4, len(pairs), max(2, os.cpu_count() or 2))
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        return sum(pool.map(_merge_one, pairs))


def _iter_bundle_files(app: Path):
    stack = [(os.fspath(app), "")]
    while stack:
        cur_dir, rel_prefix = stack.pop()
        if rel_prefix and (skip_macho(rel_prefix) or is_arm64_only_path(rel_prefix)):
            continue
        subdirs: list[tuple[str, str]] = []
        files: list[tuple[str, str]] = []
        try:
            with os.scandir(cur_dir) as entries:
                for entry in entries:
                    if entry.is_symlink():
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        sub_rel = f"{rel_prefix}{entry.name}/"
                        if not (skip_macho(sub_rel) or is_arm64_only_path(sub_rel)):
                            subdirs.append((entry.path, sub_rel))
                    elif entry.is_file(follow_symlinks=False):
                        rel_posix = f"{rel_prefix}{entry.name}"
                        if not (skip_macho(rel_posix) or is_arm64_only_path(rel_posix)):
                            files.append((entry.path, rel_posix))
        except OSError:
            continue
        files.sort(key=lambda item: item[1])
        for item in files:
            yield item
        subdirs.sort(key=lambda item: item[1], reverse=True)
        stack.extend(subdirs)


def verify_universal_app(lipo: str, app: Path) -> int:
    """Verify main binary and every non-exempt Mach-O in app carries both arm64 and x86_64."""
    main_bin = app / "Contents/MacOS/cmux"
    if not main_bin.is_file():
        raise MergeError(f"missing main executable {main_bin}")
    main_archs = set(lipo_archs(lipo, main_bin))
    if not (REQUIRED_ARCHS <= main_archs):
        raise MergeError(f"Contents/MacOS/cmux has archs {sorted(main_archs)}, expected arm64 and x86_64")

    verified = 0
    for path_str, rel_posix in _iter_bundle_files(app):
        path = Path(path_str)
        if not is_macho_magic(path):
            continue
        archs = set(lipo_archs(lipo, path))
        if not archs:
            continue
        if not (REQUIRED_ARCHS <= archs):
            raise MergeError(f"{rel_posix} has archs {sorted(archs)}, expected arm64 and x86_64")
        verified += 1
    return verified


def merge_products(arm_products: Path, x86_products: Path, lipo: str = "lipo") -> dict[str, int | bool]:
    arm_app = arm_products / APP_NAME
    x86_app = x86_products / APP_NAME
    if not (arm_app / "Contents/MacOS/cmux").is_file():
        raise MergeError(f"reused arm64 app not found at {arm_app}")
    if not (x86_app / "Contents/MacOS/cmux").is_file():
        raise MergeError(f"compiled x86_64 app not found at {x86_app}")

    merged_app = 0
    already_universal = 0
    fast_probe = os.path.basename(lipo) == "lipo"
    with tempfile.TemporaryDirectory(prefix="cmux-lipo-merge-") as raw_scratch:
        scratch = Path(raw_scratch)
        app_jobs: list[tuple[Path, Path, str, set[str]]] = []
        for path_str, rel_posix in _iter_bundle_files(x86_app):
            x86_file = Path(path_str)
            if not fast_probe and not is_macho_magic(x86_file):
                continue
            x_archs = set(lipo_archs(lipo, x86_file))
            if not x_archs:
                continue
            if REQUIRED_ARCHS <= x_archs:
                already_universal += 1
                continue
            app_jobs.append((arm_app / rel_posix, x86_file, rel_posix, x_archs))

        if len(app_jobs) == 1:
            arm_f, x86_f, rel_p, xa = app_jobs[0]
            if merge_macho_pair(lipo, arm_f, x86_f, scratch, rel_p, x_archs=xa):
                merged_app += 1
        elif app_jobs:
            workers = min(8, len(app_jobs), max(2, os.cpu_count() or 4))
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                futs = [
                    pool.submit(merge_macho_pair, lipo, arm_f, x86_f, scratch, rel_p, x_archs=xa)
                    for arm_f, x86_f, rel_p, xa in app_jobs
                ]
                for fut in futs:
                    if fut.result():
                        merged_app += 1

        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            payloads_fut = pool.submit(copy_arm64_only_payloads, arm_app, x86_app)
            dsyms_fut = pool.submit(merge_dsyms, lipo, arm_products, x86_products, scratch)
            copied_rbh, copied_cef_files = payloads_fut.result()
            merged_dsyms = dsyms_fut.result()
    verified = verify_universal_app(lipo, x86_app)
    return {
        "merged_macho": merged_app,
        "already_universal": already_universal,
        "copied_remote_browser_host": copied_rbh,
        "copied_cef_arm64_files": copied_cef_files,
        "merged_dsyms": merged_dsyms,
        "verified_macho": verified,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--arm64-products", required=True, help="reused arm64 Products/Release directory")
    parser.add_argument("--x86-64-products", required=True, help="compiled x86_64 Products/Release directory (updated in place)")
    parser.add_argument("--lipo", default=os.environ.get("CMUX_LIPO_TOOL", "lipo"))
    args = parser.parse_args(argv)
    try:
        stats = merge_products(Path(args.arm64_products), Path(args.x86_64_products), lipo=args.lipo)
    except MergeError as error:
        print(f"error: universal app merge failed: {error}", file=sys.stderr)
        return 1
    print(
        f"lipo_merge_app_bundles: merged {stats['merged_macho']} Mach-O files "
        f"({stats['already_universal']} already universal, {stats['verified_macho']} verified universal, "
        f"rbh={'copied' if stats['copied_remote_browser_host'] else 'unchanged'}, "
        f"cef_arm64_files={stats['copied_cef_arm64_files']}, dsyms={stats['merged_dsyms']})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
