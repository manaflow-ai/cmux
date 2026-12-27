#!/usr/bin/env python3
"""APFS clone deduplication, cold transparent compression, and TTL/LRU housekeeping for cmux dev builds.

Dev builds (`~/Applications/cmux DEV*.app` and `DerivedData/cmux-*/Build/Products/*/*.app`)
each carry ~1.0-1.5 GiB, much of which is byte-identical across builds and against
`/Applications/cmux NIGHTLY.app` (`Chromium Embedded Framework.framework`, `WebRTC.framework`,
`Sentry.framework`, `Sparkle.framework`, `libcmux_app_ffi.dylib`, `cmux-cloud-v2-bridge`, etc.).

Subcommands:
    dedup       Replace uncloned byte-identical files (>= --min-bytes) in idle dev bundles
                with same-volume APFS clonefile(2) clones of a canonical copy (preferring
                read-only anchors like `/Applications/cmux NIGHTLY.app`). Never modifies
                running bundles or anchors, and atomically swaps via rename so Mach-O
                binaries are never mutated in place.
    compress    Transparently APFS-compress (`ditto --hfsCompression --noclone`) cold, idle
                dev `.app` bundles older than `--cold-hours`, verifying `codesign` before
                atomically swapping and preserving mtime so TTL aging is unaffected.
    housekeep   Safe TTL/LRU reaper + APFS dedup (+ optional cold compression), serialized
                with an exclusive non-blocking flock. Reaps idle dev bundles, tagged
                DerivedData dirs, and orphaned `.cmux DEV.app.previous.*` / `.cmux35-dev-*`
                staging directories older than `--ttl-hours` while always keeping:
                  - any bundle/tag with a running process (fail-closed if `ps` fails),
                  - shipped/system apps (`cmux.app`, `cmux NIGHTLY.app`, `cmux NEXT DEV.app`),
                  - any `warm-*` slot,
                  - `last-app-cli` / `/tmp/cmux-last-cli-path`,
                  - explicit `--keep` names/tags, and
                  - the `--keep-newest` most recently modified dev builds (LRU).

Defaults to dry-run. Pass `--apply` to mutate the filesystem.
"""
from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import errno
import fcntl
import hashlib
import importlib.util
import json
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Optional, Sequence, Set, Tuple

CLONE_NOFOLLOW = 0x0001
UF_COMPRESSED = 0x0020
F_LOG2PHYS_EXT = 65  # macOS Darwin fcntl(fd, F_LOG2PHYS_EXT, struct log2phys *)
DEFAULT_MIN_BYTES = 1024 * 1024  # 1 MiB
DEFAULT_TTL_HOURS = 72.0
DEFAULT_KEEP_NEWEST = 3
DEFAULT_COLD_HOURS = 24.0
ORPHAN_STAGE_MAX_HOURS = 2.0

PROTECTED_APP_NAMES = frozenset({
    "cmux.app",
    "cmux NIGHTLY.app",
    "cmux NEXT DEV.app",
    "cmux NEXT.app",
})

ORPHAN_BACKUP_PREFIXES = (
    ".cmux DEV.app.previous.",
    ".cmux DEV.app.failed.",
)

ORPHAN_STAGE_PREFIXES = (
    ".cmux35-dev-",
    ".cmux-dev-install-",
)

DEV_APP_RE = re.compile(r"^cmux DEV(?: .*)?\.app$")
TAG_IN_CLI_RE = re.compile(r"/cmux-([A-Za-z0-9._-]+)/")
DEV_TAG_IN_APP_RE = re.compile(r"cmux DEV ([A-Za-z0-9._-]+)\.app")

_LIBC: Optional[ctypes.CDLL] = None


def _get_libc() -> Optional[ctypes.CDLL]:
    global _LIBC
    if _LIBC is None and sys.platform == "darwin":
        try:
            _LIBC = ctypes.CDLL(ctypes.util.find_library("c") or "libc.dylib", use_errno=True)
            _LIBC.clonefile.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32)
            _LIBC.clonefile.restype = ctypes.c_int
        except (OSError, AttributeError):
            _LIBC = None
    return _LIBC


def clonefile_atomic_replace(src: Path, dst: Path) -> bool:
    """Atomically replace `dst` with a same-volume APFS clone of `src`.

    Stages the clone beside `dst`, preserves `dst`'s permissions/timestamps,
    verifies byte length, and swaps via `os.replace` so Mach-O binaries are
    never overwritten in place.
    """
    libc = _get_libc()
    if libc is None:
        return False
    try:
        src_st = os.lstat(src)
        dst_st = os.lstat(dst)
    except OSError:
        return False
    if not (stat.S_ISREG(src_st.st_mode) and stat.S_ISREG(dst_st.st_mode)):
        return False
    if src_st.st_dev != dst_st.st_dev or src_st.st_size != dst_st.st_size:
        return False
    if src_st.st_ino == dst_st.st_ino:
        return False

    tmp_path = dst.parent / f".cmux-dedup-{os.getpid()}-{time.monotonic_ns()}.tmp"
    try:
        rc = libc.clonefile(os.fsencode(src), os.fsencode(tmp_path), CLONE_NOFOLLOW)
        if rc != 0:
            return False
        tmp_st = os.lstat(tmp_path)
        if tmp_st.st_size != dst_st.st_size:
            return False
        os.chmod(tmp_path, stat.S_IMODE(dst_st.st_mode))
        try:
            os.utime(tmp_path, ns=(dst_st.st_atime_ns, dst_st.st_mtime_ns))
        except OSError:
            pass
        os.replace(tmp_path, dst)
        return True
    except OSError:
        return False
    finally:
        try:
            if tmp_path.exists() or tmp_path.is_symlink():
                tmp_path.unlink()
        except OSError:
            pass


def physical_extent_offset(path: Path, size: int) -> int:
    """Return the starting physical device offset on APFS via F_LOG2PHYS_EXT, or -1 if unavailable."""
    if sys.platform != "darwin" or size <= 0:
        return -1
    try:
        with open(path, "rb") as fh:
            # struct log2phys on Darwin uses #pragma pack(4): uint32 flags, int64 contigbytes, int64 devoffset.
            req = struct.pack("=Iqq", 0, size, 0)
            res = fcntl.fcntl(fh.fileno(), F_LOG2PHYS_EXT, req)
            _, _, devoff = struct.unpack("=Iqq", res)
            return devoff if devoff > 0 else -1
    except OSError:
        return -1


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        while True:
            chunk = fh.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def is_compressed_stat(st: os.stat_result) -> bool:
    return bool(getattr(st, "st_flags", 0) & UF_COMPRESSED)


def dir_allocated_bytes(path: Path) -> int:
    """Return allocated bytes via st_blocks * 512 for a path (file or directory tree)."""
    try:
        st = os.lstat(path)
    except OSError:
        return 0
    if not stat.S_ISDIR(st.st_mode):
        return st.st_blocks * 512
    use_entry_stat = os.lstat is _DEFAULT_OS_LSTAT
    total = 0
    stack = [os.fspath(path)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        else:
                            fst = entry.stat(follow_symlinks=False) if use_entry_stat else os.lstat(entry.path)
                            total += fst.st_blocks * 512
                    except OSError:
                        pass
        except OSError:
            pass
    return total


def human_bytes(n: int) -> str:
    val = float(n)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if val < 1024.0 or unit == "TiB":
            return f"{val:.1f} {unit}"
        val /= 1024.0
    return f"{val:.1f} TiB"


# ---- Safety probes ----------------------------------------------------------

_DEFAULT_SUBPROCESS_RUN = subprocess.run
_DEFAULT_OS_LSTAT = os.lstat


def _linux_snapshot_processes(proc: str = "/proc") -> Optional[List[Tuple[int, str, str]]]:
    rows: List[Tuple[int, str, str]] = []
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                pid = int(name)
                try:
                    with open(f"{proc}/{name}/cmdline", "rb") as fh:
                        cmd_raw = fh.read()
                except OSError:
                    continue
                cmd = cmd_raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", "replace")
                try:
                    comm = os.readlink(f"{proc}/{name}/exe").removesuffix(" (deleted)")
                except OSError:
                    try:
                        with open(f"{proc}/{name}/comm", "r", encoding="utf-8", errors="replace") as fh:
                            comm = fh.read().strip()
                    except OSError:
                        comm = ""
                if cmd or comm:
                    rows.append((pid, comm, cmd or comm))
    except OSError:
        return None
    return rows


def snapshot_running_processes() -> Optional[List[Tuple[int, str, str]]]:
    """Return [(pid, comm, command)] or None if process enumeration fails (fail-closed)."""
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        return _linux_snapshot_processes()
    try:
        cmds_out = subprocess.run(
            ["/bin/ps", "-axww", "-o", "pid=,command="],
            capture_output=True, text=True, check=True, timeout=15,
        ).stdout
        comms_out = subprocess.run(
            ["/bin/ps", "-axww", "-o", "pid=,comm="],
            capture_output=True, text=True, check=True, timeout=15,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    comms: Dict[int, str] = {}
    for line in comms_out.splitlines():
        parts = line.strip().split(None, 1)
        if parts and parts[0].isdigit():
            comms[int(parts[0])] = parts[1] if len(parts) > 1 else ""
    rows: List[Tuple[int, str, str]] = []
    for line in cmds_out.splitlines():
        parts = line.strip().split(None, 1)
        if not parts or not parts[0].isdigit():
            continue
        pid = int(parts[0])
        cmd = parts[1] if len(parts) > 1 else ""
        rows.append((pid, comms.get(pid, ""), cmd))
    return rows


def _sanitize_bundle_tag(tag: str) -> str:
    return re.sub(r"[^a-z0-9]+", ".", tag.lower()).strip(".") or "agent"


def bundle_has_running_process(
    bundle: Path,
    processes: Sequence[Tuple[int, str, str]],
    *,
    tag: Optional[str] = None,
    check_lsof: bool = True,
) -> bool:
    """True if any live process runs from or holds `bundle` or `tag`."""
    own_pid = os.getpid()
    raw = str(bundle).rstrip("/")
    prefixes: Set[str] = {raw + "/"}
    main_flags: Set[str] = {f"--main-bundle-path={raw}"}
    try:
        resolved = str(bundle.resolve()).rstrip("/")
        prefixes.add(resolved + "/")
        main_flags.add(f"--main-bundle-path={resolved}")
    except OSError:
        pass

    tag_marker = f"/cmux DEV {tag}.app/" if tag else None
    owner_marker = f"--owner com.cmuxterm.app.debug.{_sanitize_bundle_tag(tag)}:" if tag else None

    for pid, comm, cmd in processes:
        if pid == own_pid:
            continue
        for pref in prefixes:
            if pref in comm or pref in cmd:
                return True
        for flag in main_flags:
            if flag in cmd:
                return True
        if tag_marker and (tag_marker in comm or tag_marker in cmd):
            return True
        if owner_marker and owner_marker in cmd:
            return True

    if check_lsof and sys.platform == "darwin":
        macos_dir = bundle / "Contents" / "MacOS"
        if macos_dir.is_dir():
            try:
                res = subprocess.run(
                    ["/usr/sbin/lsof", "-nP", "+d", str(macos_dir)],
                    capture_output=True, text=True, timeout=5,
                )
                if res.returncode == 0 and len(res.stdout.strip().splitlines()) > 1:
                    return True
            except (OSError, subprocess.SubprocessError):
                pass
    return False


def is_protected_name(name: str) -> bool:
    if name in PROTECTED_APP_NAMES:
        return True
    lower = name.lower()
    if "warm-" in lower or lower.startswith("warm"):
        return True
    return False


def is_protected_path(path: Path) -> bool:
    if is_protected_name(path.name):
        return True
    try:
        s = str(path.resolve())
    except OSError:
        s = str(path)
    if s.startswith("/Applications/"):
        return True
    return False


def active_cli_pointers(home: Path) -> Tuple[Set[str], Set[str]]:
    """Return (active_tags, active_paths) referenced by last-app-cli / /tmp/cmux-last-cli-path."""
    tags: Set[str] = set()
    paths: Set[str] = set()
    pointers = [
        home / "Library/Application Support/cmux-next/last-app-cli",
        home / "Library/Application Support/cmux/last-app-cli",
        Path("/tmp/cmux-last-cli-path"),
    ]
    for pointer in pointers:
        try:
            if not pointer.is_file() or pointer.is_symlink():
                continue
            first_line = pointer.read_text(encoding="utf-8", errors="replace").splitlines()[:1]
            if not first_line:
                continue
            line = first_line[0].strip()
            if not line:
                continue
            paths.add(line)
            m = TAG_IN_CLI_RE.search(line)
            if m:
                tags.add(m.group(1))
            m2 = DEV_TAG_IN_APP_RE.search(line)
            if m2:
                tags.add(m2.group(1))
        except OSError:
            continue
    return tags, paths


def _tag_from_dev_app_name(name: str) -> Optional[str]:
    if name.startswith("cmux DEV ") and name.endswith(".app"):
        return name[len("cmux DEV "):-len(".app")]
    return None


def _path_matches_pointer(bundle: Path, pointer_paths: Set[str]) -> bool:
    raw = str(bundle).rstrip("/") + "/"
    try:
        resolved = str(bundle.resolve()).rstrip("/") + "/"
    except OSError:
        resolved = raw
    for p in pointer_paths:
        if p.startswith(raw) or p.startswith(resolved):
            return True
    return False


# ---- Discovery --------------------------------------------------------------

def default_reference_anchors(home: Path) -> List[Path]:
    candidates = [
        Path("/Applications/cmux NIGHTLY.app"),
        Path("/Applications/cmux NEXT DEV.app"),
        Path("/Applications/cmux.app"),
        home / "Applications/cmux NIGHTLY.app",
    ]
    seen: Set[str] = set()
    out: List[Path] = []
    for p in candidates:
        if p.is_dir() and not p.is_symlink():
            key = str(p.resolve())
            if key not in seen:
                seen.add(key)
                out.append(p)
    return out


def discover_dev_app_bundles(home: Path, include_derived: bool = True) -> List[Path]:
    """Find dev `.app` bundles in `~/Applications` and optionally `DerivedData/cmux-*`."""
    found: List[Path] = []
    user_apps = home / "Applications"
    if user_apps.is_dir():
        for entry in sorted(user_apps.iterdir()):
            if entry.is_symlink() or not entry.is_dir():
                continue
            if is_protected_name(entry.name):
                continue
            if DEV_APP_RE.match(entry.name):
                found.append(entry)

    if include_derived:
        derived = home / "Library/Developer/Xcode/DerivedData"
        if derived.is_dir():
            for d in sorted(derived.glob("cmux-*")):
                if d.is_symlink() or not d.is_dir() or is_protected_name(d.name):
                    continue
                products = d / "Build/Products"
                if not products.is_dir():
                    continue
                for cfg in ("Debug", "Release"):
                    cfg_dir = products / cfg
                    if not cfg_dir.is_dir():
                        continue
                    for app in sorted(cfg_dir.glob("*.app")):
                        if app.is_symlink() or not app.is_dir() or app.name.startswith("."):
                            continue
                        if is_protected_name(app.name):
                            continue
                        found.append(app)
    return found


def discover_orphan_app_entries(home: Path) -> Tuple[List[Path], List[Path]]:
    """Return (orphan_backups, orphan_staging_dirs) inside `~/Applications`."""
    backups: List[Path] = []
    staging: List[Path] = []
    user_apps = home / "Applications"
    if not user_apps.is_dir():
        return backups, staging
    for entry in sorted(user_apps.iterdir()):
        if entry.is_symlink():
            continue
        name = entry.name
        if any(name.startswith(p) for p in ORPHAN_BACKUP_PREFIXES):
            backups.append(entry)
        elif any(name.startswith(p) for p in ORPHAN_STAGE_PREFIXES):
            staging.append(entry)
    return backups, staging


# ---- APFS Clone Deduplication -----------------------------------------------

@dataclass
class FileEntry:
    path: Path
    bundle: Path
    size: int
    alloc: int
    dev: int
    ino: int
    compressed: bool
    is_anchor: bool


@dataclass
class DedupReport:
    apply: bool
    anchors_scanned: int = 0
    targets_scanned: int = 0
    targets_skipped_running: List[str] = field(default_factory=list)
    files_considered: int = 0
    already_cloned_files: int = 0
    duplicate_files: int = 0
    cloned_files: int = 0
    failed_clones: int = 0
    reclaimable_bytes: int = 0
    reclaimed_bytes: int = 0
    elapsed_seconds: float = 0.0
    aborted_reason: Optional[str] = None


def _collect_files(bundle: Path, min_bytes: int, is_anchor: bool) -> List[FileEntry]:
    use_entry_stat = os.lstat is _DEFAULT_OS_LSTAT
    entries: List[FileEntry] = []
    stack = [os.fspath(bundle)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if entry.name != ".git":
                                stack.append(entry.path)
                            continue
                        st = entry.stat(follow_symlinks=False) if use_entry_stat else os.lstat(entry.path)
                    except OSError:
                        continue
                    if not stat.S_ISREG(st.st_mode) or st.st_size < min_bytes:
                        continue
                    entries.append(FileEntry(
                        path=Path(entry.path),
                        bundle=bundle,
                        size=st.st_size,
                        alloc=st.st_blocks * 512,
                        dev=st.st_dev,
                        ino=st.st_ino,
                        compressed=is_compressed_stat(st),
                        is_anchor=is_anchor,
                    ))
        except OSError:
            pass
    return entries


def dedup_bundles(
    targets: Sequence[Path],
    anchors: Sequence[Path],
    *,
    apply: bool = False,
    min_bytes: int = DEFAULT_MIN_BYTES,
    processes: Optional[Sequence[Tuple[int, str, str]]] = None,
    check_lsof: bool = True,
    phys_fn: Callable[[Path, int], int] = physical_extent_offset,
    clone_fn: Callable[[Path, Path], bool] = clonefile_atomic_replace,
) -> DedupReport:
    t0 = time.monotonic()
    report = DedupReport(apply=apply)

    if processes is None:
        processes = snapshot_running_processes()
    if processes is None:
        report.aborted_reason = "could not enumerate running processes (ps failed); refusing to mutate bundles"
        report.elapsed_seconds = time.monotonic() - t0
        return report

    safe_targets: List[Path] = []
    seen_targets: Set[str] = set()
    for target in targets:
        if not target.is_dir() or target.is_symlink():
            continue
        if is_protected_path(target):
            continue
        key = str(target.resolve())
        if key in seen_targets:
            continue
        seen_targets.add(key)
        tag = _tag_from_dev_app_name(target.name)
        if bundle_has_running_process(target, processes, tag=tag, check_lsof=check_lsof):
            report.targets_skipped_running.append(str(target))
            continue
        safe_targets.append(target)

    # Newest targets first so newer builds serve as canonical copy over older ones when no anchor matches.
    safe_targets.sort(key=lambda p: p.stat().st_mtime, reverse=True)

    by_dev_size: Dict[Tuple[int, int], List[FileEntry]] = {}
    anchor_seen: Set[str] = set()
    for anchor in anchors:
        if not anchor.is_dir() or anchor.is_symlink():
            continue
        key = str(anchor.resolve())
        if key in anchor_seen:
            continue
        anchor_seen.add(key)
        report.anchors_scanned += 1
        for entry in _collect_files(anchor, min_bytes, is_anchor=True):
            by_dev_size.setdefault((entry.dev, entry.size), []).append(entry)

    for target in safe_targets:
        report.targets_scanned += 1
        for entry in _collect_files(target, min_bytes, is_anchor=False):
            by_dev_size.setdefault((entry.dev, entry.size), []).append(entry)

    for (_dev, _size), group in by_dev_size.items():
        if len(group) < 2:
            continue
        if all(e.is_anchor for e in group):
            continue
        report.files_considered += len(group)

        # Compute physical offsets first so already-cloned files skip SHA-256 hashing.
        phys_offsets: List[int] = [phys_fn(e.path, e.size) for e in group]
        phys_to_hash: Dict[int, str] = {}
        canonical_by_hash: Dict[str, Tuple[FileEntry, int]] = {}

        # Anchors appear before targets in `group`, so anchors naturally become canonical.
        for entry, phys in zip(group, phys_offsets):
            if phys > 0 and phys in phys_to_hash:
                digest = phys_to_hash[phys]
            else:
                try:
                    digest = sha256_file(entry.path)
                except OSError:
                    continue
                if phys > 0:
                    phys_to_hash[phys] = digest

            if digest not in canonical_by_hash:
                canonical_by_hash[digest] = (entry, phys)
                continue

            canon, canon_phys = canonical_by_hash[digest]
            if entry.is_anchor:
                continue
            if entry.ino == canon.ino:
                report.already_cloned_files += 1
                continue
            if phys > 0 and canon_phys > 0 and phys == canon_phys:
                report.already_cloned_files += 1
                continue

            report.duplicate_files += 1
            report.reclaimable_bytes += entry.alloc
            if apply:
                if clone_fn(canon.path, entry.path):
                    report.cloned_files += 1
                    report.reclaimed_bytes += entry.alloc
                else:
                    report.failed_clones += 1

    report.elapsed_seconds = time.monotonic() - t0
    return report


# ---- Transparent APFS Compression for Cold Dev Bundles ----------------------

@dataclass
class CompressResult:
    bundle: str
    status: str  # "would_compress" | "compressed" | "skipped_*" | "failed"
    before_bytes: int = 0
    after_bytes: int = 0
    saved_bytes: int = 0
    codesign_ok: Optional[bool] = None
    reason: str = ""


def _bundle_compression_ratio(bundle: Path, min_bytes: int = DEFAULT_MIN_BYTES) -> Tuple[int, int]:
    """Return (compressed_large_files, total_large_files)."""
    comp = 0
    total = 0
    for root, dirs, files in os.walk(bundle, followlinks=False):
        dirs[:] = [d for d in dirs if d != ".git"]
        for name in files:
            try:
                st = os.lstat(os.path.join(root, name))
            except OSError:
                continue
            if stat.S_ISREG(st.st_mode) and st.st_size >= min_bytes:
                total += 1
                if is_compressed_stat(st):
                    comp += 1
    return comp, total


def _codesign_verify(bundle: Path) -> bool:
    if sys.platform != "darwin":
        return True
    try:
        res = subprocess.run(
            ["/usr/bin/codesign", "--verify", "--deep", "--strict", str(bundle)],
            capture_output=True, text=True, timeout=120,
        )
        return res.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def compress_cold_bundles(
    targets: Sequence[Path],
    *,
    cold_hours: float = DEFAULT_COLD_HOURS,
    apply: bool = False,
    now: Optional[float] = None,
    processes: Optional[Sequence[Tuple[int, str, str]]] = None,
    check_lsof: bool = True,
) -> List[CompressResult]:
    results: List[CompressResult] = []
    if sys.platform != "darwin":
        return results

    if processes is None:
        processes = snapshot_running_processes()
    if processes is None:
        return [CompressResult(bundle="*", status="failed", reason="ps failed; refusing to compress")]

    now_ts = time.time() if now is None else now
    cutoff = now_ts - cold_hours * 3600.0

    for bundle in targets:
        if not bundle.is_dir() or bundle.is_symlink() or is_protected_path(bundle):
            continue
        tag = _tag_from_dev_app_name(bundle.name)
        if bundle_has_running_process(bundle, processes, tag=tag, check_lsof=check_lsof):
            results.append(CompressResult(bundle=str(bundle), status="skipped_running", reason="process running"))
            continue
        try:
            st = bundle.stat()
        except OSError:
            continue
        if st.st_mtime > cutoff:
            age_h = max(0.0, (now_ts - st.st_mtime) / 3600.0)
            results.append(CompressResult(
                bundle=str(bundle), status="skipped_young",
                reason=f"age {age_h:.1f}h < {cold_hours:.1f}h",
            ))
            continue

        comp_files, total_files = _bundle_compression_ratio(bundle)
        if total_files > 0 and (comp_files / total_files) >= 0.30:
            results.append(CompressResult(
                bundle=str(bundle), status="skipped_already_compressed",
                reason=f"{comp_files}/{total_files} large files already UF_COMPRESSED",
            ))
            continue

        before = dir_allocated_bytes(bundle)
        if not apply:
            results.append(CompressResult(
                bundle=str(bundle), status="would_compress", before_bytes=before,
            ))
            continue

        # Re-check liveness right before mutating.
        fresh_procs = snapshot_running_processes()
        if fresh_procs is None or bundle_has_running_process(bundle, fresh_procs, tag=tag, check_lsof=check_lsof):
            results.append(CompressResult(bundle=str(bundle), status="skipped_running", reason="became active"))
            continue

        orig_signed = _codesign_verify(bundle)
        stage_dir = Path(tempfile.mkdtemp(prefix=".cmux-compress-", dir=str(bundle.parent)))
        staged_app = stage_dir / bundle.name
        backup_app = bundle.parent / f".cmux-compress-old-{os.getpid()}-{bundle.name}"
        try:
            subprocess.run(
                ["/usr/bin/ditto", "--hfsCompression", "--noclone", str(bundle), str(staged_app)],
                check=True, capture_output=True, text=True, timeout=600,
            )
            after = dir_allocated_bytes(staged_app)
            if after >= before:
                results.append(CompressResult(
                    bundle=str(bundle), status="skipped_no_gain",
                    before_bytes=before, after_bytes=after, reason="no block savings",
                ))
                continue

            cs_ok = True
            if orig_signed:
                cs_ok = _codesign_verify(staged_app)
                if not cs_ok:
                    results.append(CompressResult(
                        bundle=str(bundle), status="failed",
                        before_bytes=before, after_bytes=after, codesign_ok=False,
                        reason="compressed bundle failed codesign --verify --deep --strict",
                    ))
                    continue

            # Preserve original mtime so TTL aging does not reset.
            try:
                os.utime(staged_app, ns=(st.st_atime_ns, st.st_mtime_ns))
            except OSError:
                pass

            # Atomic swap with rollback protection.
            if backup_app.exists():
                shutil.rmtree(backup_app, ignore_errors=True)
            os.rename(bundle, backup_app)
            try:
                os.rename(staged_app, bundle)
            except OSError as exc:
                os.rename(backup_app, bundle)
                raise exc
            shutil.rmtree(backup_app, ignore_errors=True)
            results.append(CompressResult(
                bundle=str(bundle), status="compressed",
                before_bytes=before, after_bytes=after,
                saved_bytes=max(0, before - after), codesign_ok=cs_ok,
            ))
        except (OSError, subprocess.SubprocessError) as exc:
            results.append(CompressResult(
                bundle=str(bundle), status="failed", before_bytes=before, reason=str(exc),
            ))
        finally:
            shutil.rmtree(stage_dir, ignore_errors=True)
    return results


# ---- Safe TTL / LRU Dev-Build Reaper ----------------------------------------

@dataclass
class PruneItem:
    kind: str  # "dev_app" | "orphan_backup" | "orphan_staging" | "derived_tag"
    path: str
    bytes: int
    action: str  # "delete" | "deleted" | "skip" | "failed"
    reason: str = ""


@dataclass
class HousekeepReport:
    apply: bool
    ttl_hours: float
    keep_newest: int
    pruned: List[PruneItem] = field(default_factory=list)
    skipped: List[PruneItem] = field(default_factory=list)
    reclaimable_prune_bytes: int = 0
    reclaimed_prune_bytes: int = 0
    superseded: Optional[Dict[str, Any]] = None
    dedup: Optional[DedupReport] = None
    compressed: List[CompressResult] = field(default_factory=list)
    aborted_reason: Optional[str] = None


def _load_sibling_module(filename: str, mod_name: str):
    path = Path(__file__).resolve().with_name(filename)
    if not path.is_file():
        return None
    spec = importlib.util.spec_from_file_location(mod_name, path)
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


def _tag_extra_artifacts(home: Path, tag: str) -> List[Path]:
    app_support = home / "Library/Application Support/cmux"
    return [
        Path(f"/tmp/cmux-{tag}"),
        Path(f"/tmp/cmux-{tag}.tar"),
        Path(f"/tmp/cmux-debug-{tag}.sock"),
        Path(f"/tmp/cmux-debug-{tag}.log"),
        Path(f"/tmp/cmux-reload-{tag}.log"),
        app_support / f"cmuxd-dev-{tag}.sock",
    ]


def housekeep(
    home: Path,
    *,
    apply: bool = False,
    ttl_hours: float = DEFAULT_TTL_HOURS,
    keep_newest: int = DEFAULT_KEEP_NEWEST,
    keep_names: Sequence[str] = (),
    run_dedup: bool = True,
    reap_superseded: bool = True,
    superseded_mode: str = "delete",
    repo: Optional[Path] = None,
    compress_cold_hours: float = 0.0,
    min_bytes: int = DEFAULT_MIN_BYTES,
    now: Optional[float] = None,
    processes: Optional[Sequence[Tuple[int, str, str]]] = None,
    check_lsof: bool = True,
    anchors: Optional[Sequence[Path]] = None,
) -> HousekeepReport:
    report = HousekeepReport(apply=apply, ttl_hours=ttl_hours, keep_newest=keep_newest)
    now_ts = time.time() if now is None else now
    ttl_cutoff = now_ts - ttl_hours * 3600.0
    stage_cutoff = now_ts - min(ttl_hours, ORPHAN_STAGE_MAX_HOURS) * 3600.0

    if processes is None:
        processes = snapshot_running_processes()
    if processes is None:
        report.aborted_reason = "could not enumerate running processes (ps failed); skipping housekeeping"
        return report

    active_tags, active_paths = active_cli_pointers(home)
    keep_set = set(keep_names)

    # 0. Automatic superseding pass: immediately reclaim/compress older idle dev builds
    # superseded by a newer build for the same branch/PR or merged into a newer base build.
    superseded_paths: Set[str] = set()
    if reap_superseded:
        reuse_mod = _load_sibling_module("dev-build-reuse.py", "cmux_dev_build_reuse")
        if reuse_mod is not None:
            sup_rep = reuse_mod.find_and_reap_superseded(
                home,
                repo=repo,
                apply=apply,
                mode=superseded_mode,
                keep_names=keep_names,
                processes=processes,
                check_lsof=check_lsof,
            )
            report.superseded = asdict(sup_rep)
            for e in sup_rep.superseded:
                if e.action in ("deleted", "would_delete"):
                    superseded_paths.add(e.app_path)
                    report.reclaimable_prune_bytes += e.bytes
                    if e.action == "deleted":
                        report.reclaimed_prune_bytes += e.bytes
                    report.pruned.append(PruneItem(
                        "superseded_app", e.app_path, e.bytes,
                        "deleted" if e.action == "deleted" else "delete",
                        f"{e.reason}: {e.detail}",
                    ))

    # 1. User ~/Applications/cmux DEV*.app (LRU + TTL)
    dev_apps = [p for p in discover_dev_app_bundles(home, include_derived=False) if str(p) not in superseded_paths]
    dev_apps_sorted = sorted(dev_apps, key=lambda p: p.stat().st_mtime, reverse=True)
    kept_apps: Set[Path] = set()
    kept_count = 0

    for app in dev_apps_sorted:
        tag = _tag_from_dev_app_name(app.name)
        reasons: List[str] = []
        if is_protected_path(app):
            reasons.append("protected")
        if bundle_has_running_process(app, processes, tag=tag, check_lsof=check_lsof):
            reasons.append("app running")
        if _path_matches_pointer(app, active_paths) or (tag and tag in active_tags):
            reasons.append("active (last-app-cli)")
        if app.name in keep_set or (tag and tag in keep_set):
            reasons.append("--keep")
        try:
            mtime = app.stat().st_mtime
        except OSError:
            continue
        if kept_count < keep_newest:
            reasons.append(f"within newest {keep_newest}")
            kept_count += 1
        elif mtime > ttl_cutoff:
            age_h = max(0.0, (now_ts - mtime) / 3600.0)
            reasons.append(f"age {age_h:.1f}h < {ttl_hours:.1f}h")

        size = dir_allocated_bytes(app)
        if reasons:
            kept_apps.add(app)
            report.skipped.append(PruneItem("dev_app", str(app), size, "skip", ", ".join(reasons)))
            continue

        report.reclaimable_prune_bytes += size
        if apply:
            try:
                shutil.rmtree(app)
                report.reclaimed_prune_bytes += size
                report.pruned.append(PruneItem("dev_app", str(app), size, "deleted"))
            except OSError as exc:
                kept_apps.add(app)
                report.pruned.append(PruneItem("dev_app", str(app), size, "failed", str(exc)))
        else:
            report.pruned.append(PruneItem("dev_app", str(app), size, "delete"))

    # 2. Orphaned backups (.cmux DEV.app.previous.* / .failed.*) and staging (.cmux35-dev-* / .cmux-dev-install-*)
    orphan_backups, orphan_staging = discover_orphan_app_entries(home)
    for kind, entries, cutoff in (
        ("orphan_backup", orphan_backups, ttl_cutoff),
        ("orphan_staging", orphan_staging, stage_cutoff),
    ):
        for entry in entries:
            reasons = []
            if bundle_has_running_process(entry, processes, check_lsof=check_lsof):
                reasons.append("process running")
            if _path_matches_pointer(entry, active_paths):
                reasons.append("active (last-app-cli)")
            if entry.name in keep_set:
                reasons.append("--keep")
            try:
                mtime = entry.stat().st_mtime
            except OSError:
                continue
            if mtime > cutoff:
                age_h = max(0.0, (now_ts - mtime) / 3600.0)
                limit_h = ttl_hours if kind == "orphan_backup" else min(ttl_hours, ORPHAN_STAGE_MAX_HOURS)
                reasons.append(f"age {age_h:.1f}h < {limit_h:.1f}h")

            size = dir_allocated_bytes(entry)
            if reasons:
                report.skipped.append(PruneItem(kind, str(entry), size, "skip", ", ".join(reasons)))
                continue

            report.reclaimable_prune_bytes += size
            if apply:
                try:
                    shutil.rmtree(entry)
                    report.reclaimed_prune_bytes += size
                    report.pruned.append(PruneItem(kind, str(entry), size, "deleted"))
                except OSError as exc:
                    report.pruned.append(PruneItem(kind, str(entry), size, "failed", str(exc)))
            else:
                report.pruned.append(PruneItem(kind, str(entry), size, "delete"))

    # 3. Tagged DerivedData/cmux-* dirs (LRU + TTL)
    derived_root = home / "Library/Developer/Xcode/DerivedData"
    if derived_root.is_dir():
        dd_dirs = [
            d for d in derived_root.glob("cmux-*")
            if d.is_dir() and not d.is_symlink()
        ]
        dd_dirs.sort(key=lambda p: p.stat().st_mtime, reverse=True)
        dd_kept = 0
        for d in dd_dirs:
            tag = d.name[len("cmux-"):]
            reasons = []
            if is_protected_name(tag):
                reasons.append("protected (warm slot)")
            if tag in active_tags or _path_matches_pointer(d, active_paths):
                reasons.append("active (last-app-cli)")
            if bundle_has_running_process(d, processes, tag=tag, check_lsof=False):
                reasons.append("app running")
            if tag in keep_set or d.name in keep_set:
                reasons.append("--keep")
            try:
                mtime = d.stat().st_mtime
            except OSError:
                continue
            if dd_kept < keep_newest:
                reasons.append(f"within newest {keep_newest}")
                dd_kept += 1
            elif mtime > ttl_cutoff:
                age_h = max(0.0, (now_ts - mtime) / 3600.0)
                reasons.append(f"age {age_h:.1f}h < {ttl_hours:.1f}h")

            size = dir_allocated_bytes(d)
            if reasons:
                report.skipped.append(PruneItem("derived_tag", str(d), size, "skip", ", ".join(reasons)))
                continue

            report.reclaimable_prune_bytes += size
            if apply:
                try:
                    shutil.rmtree(d)
                    for extra in _tag_extra_artifacts(home, tag):
                        if extra.exists() or extra.is_symlink():
                            if extra.is_dir() and not extra.is_symlink():
                                shutil.rmtree(extra, ignore_errors=True)
                            else:
                                try:
                                    extra.unlink()
                                except OSError:
                                    pass
                    report.reclaimed_prune_bytes += size
                    report.pruned.append(PruneItem("derived_tag", str(d), size, "deleted"))
                except OSError as exc:
                    report.pruned.append(PruneItem("derived_tag", str(d), size, "failed", str(exc)))
            else:
                report.pruned.append(PruneItem("derived_tag", str(d), size, "delete"))

    # 4. APFS clone dedup across remaining idle dev bundles + anchors
    if run_dedup:
        if apply:
            remaining = discover_dev_app_bundles(home, include_derived=True)
        else:
            pruned_paths = {item.path for item in report.pruned}
            remaining = [
                p for p in discover_dev_app_bundles(home, include_derived=True)
                if str(p) not in pruned_paths and not any(str(p).startswith(pp + "/") for pp in pruned_paths)
            ]
        ref_anchors = list(anchors) if anchors is not None else default_reference_anchors(home)
        report.dedup = dedup_bundles(
            remaining,
            ref_anchors,
            apply=apply,
            min_bytes=min_bytes,
            processes=processes,
            check_lsof=check_lsof,
        )

    # 5. Optional cold transparent APFS compression on kept-but-cold ~/Applications dev builds
    if compress_cold_hours > 0:
        cold_candidates = [p for p in discover_dev_app_bundles(home, include_derived=False) if p.exists()]
        report.compressed = compress_cold_bundles(
            cold_candidates,
            cold_hours=compress_cold_hours,
            apply=apply,
            now=now_ts,
            processes=processes,
            check_lsof=check_lsof,
        )

    return report


# ---- CLI & Detach / Locking -------------------------------------------------

def _try_flock(lock_path: Path):
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fh = open(lock_path, "a+", encoding="utf-8")
    try:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        fh.close()
        if exc.errno in (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK):
            return None
        raise
    return fh


def _detach_self(argv: Sequence[str], home: Path) -> int:
    log_path = home / ".local/state/cmux/dev-builds/housekeeping.log"
    log_path.parent.mkdir(parents=True, exist_ok=True)
    cmd = [sys.executable, str(Path(__file__).resolve())] + [a for a in argv if a != "--detach"]
    with open(log_path, "a", encoding="utf-8") as log_fh:
        log_fh.write(f"\n--- {time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {' '.join(cmd)} ---\n")
        log_fh.flush()
        subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=log_fh,
            stderr=log_fh,
            start_new_session=True,
            close_fds=True,
        )
    return 0


def _print_dedup_human(report: DedupReport) -> None:
    mode = "APPLY" if report.apply else "DRY-RUN"
    print(f"dev-build-dedup ({mode})")
    if report.aborted_reason:
        print(f"  aborted: {report.aborted_reason}")
        return
    print(f"  anchors: {report.anchors_scanned}, idle targets: {report.targets_scanned}, skipped running: {len(report.targets_skipped_running)}")
    print(f"  files considered (>=min): {report.files_considered}, already APFS-cloned: {report.already_cloned_files}")
    if report.apply:
        print(f"  cloned: {report.cloned_files}/{report.duplicate_files} files, reclaimed: {human_bytes(report.reclaimed_bytes)} (failed: {report.failed_clones}) in {report.elapsed_seconds:.2f}s")
    else:
        print(f"  reclaimable: {human_bytes(report.reclaimable_bytes)} across {report.duplicate_files} uncloned duplicate file(s) in {report.elapsed_seconds:.2f}s")


def _print_housekeep_human(report: HousekeepReport) -> None:
    mode = "APPLY" if report.apply else "DRY-RUN"
    print(f"dev-build-housekeep ({mode}; ttl={report.ttl_hours:g}h, keep-newest={report.keep_newest})")
    if report.aborted_reason:
        print(f"  aborted: {report.aborted_reason}")
        return
    if report.skipped:
        print("  keeping:")
        for item in report.skipped:
            print(f"    [{item.kind}] {item.path} ({human_bytes(item.bytes)}) — {item.reason}")
    if report.pruned:
        verb = "removed" if report.apply else "would remove"
        print(f"  {verb}:")
        for item in report.pruned:
            extra = f" ({item.reason})" if item.reason else ""
            print(f"    [{item.kind}] {item.path} ({human_bytes(item.bytes)}) [{item.action}]{extra}")
        total = report.reclaimed_prune_bytes if report.apply else report.reclaimable_prune_bytes
        print(f"  prune total: {human_bytes(total)}")
    else:
        print("  prune: nothing expired.")
    if report.dedup is not None:
        _print_dedup_human(report.dedup)
    if report.compressed:
        print("  cold compression:")
        for r in report.compressed:
            if r.status == "compressed":
                print(f"    compressed {r.bundle}: {human_bytes(r.before_bytes)} -> {human_bytes(r.after_bytes)} (saved {human_bytes(r.saved_bytes)}, codesign_ok={r.codesign_ok})")
            elif r.status == "would_compress":
                print(f"    would compress {r.bundle} ({human_bytes(r.before_bytes)})")
            else:
                print(f"    {r.status} {r.bundle}: {r.reason}")


def main(argv: Optional[Sequence[str]] = None) -> int:
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    parser = argparse.ArgumentParser(description="APFS dedup, compression, and TTL/LRU cleanup for cmux dev builds.")
    sub = parser.add_subparsers(dest="command")

    def add_common(p: argparse.ArgumentParser) -> None:
        p.add_argument("--apply", action="store_true", help="Apply changes (default is dry-run).")
        p.add_argument("--json", action="store_true", help="Emit JSON report.")
        p.add_argument("--home", type=Path, default=Path.home(), help="Home directory (default: $HOME).")

    p_dedup = sub.add_parser("dedup", help="APFS clone-deduplicate idle dev bundles.")
    add_common(p_dedup)
    p_dedup.add_argument("--target", action="append", type=Path, default=[], help="Explicit target .app bundle (repeatable).")
    p_dedup.add_argument("--ref", action="append", type=Path, default=[], help="Explicit read-only reference anchor (repeatable).")
    p_dedup.add_argument("--min-bytes", type=int, default=DEFAULT_MIN_BYTES, help="Minimum file size in bytes (default: 1 MiB).")
    p_dedup.add_argument("--no-derived", action="store_true", help="Do not scan DerivedData/cmux-* bundles.")

    p_comp = sub.add_parser("compress", help="Transparently APFS-compress cold idle dev bundles.")
    add_common(p_comp)
    p_comp.add_argument("--target", action="append", type=Path, default=[], help="Explicit target .app bundle (repeatable).")
    p_comp.add_argument("--cold-hours", type=float, default=DEFAULT_COLD_HOURS, help="Minimum bundle age in hours (default: 24).")

    p_hk = sub.add_parser("housekeep", help="Run superseding + TTL/LRU prune + APFS dedup + optional cold compression.")
    add_common(p_hk)
    p_hk.add_argument("--ttl-hours", type=float, default=float(os.environ.get("CMUX_DEV_BUILD_TTL_HOURS") or DEFAULT_TTL_HOURS))
    p_hk.add_argument("--keep-newest", type=int, default=int(os.environ.get("CMUX_DEV_BUILD_KEEP_NEWEST") or DEFAULT_KEEP_NEWEST))
    p_hk.add_argument("--keep", action="append", default=[], help="Protect a tag or app name (repeatable).")
    p_hk.add_argument("--no-dedup", action="store_true", help="Skip APFS clone deduplication.")
    p_hk.add_argument("--no-reap-superseded", action="store_true", help="Skip automatic superseding cleanup.")
    p_hk.add_argument("--superseded-mode", choices=("delete", "compress"), default="delete")
    p_hk.add_argument("--repo", type=Path, default=None, help="Optional git repo for commit-ancestry supersede checks.")
    p_hk.add_argument("--compress-cold-hours", type=float, default=float(os.environ.get("CMUX_DEV_BUILD_COMPRESS_COLD_HOURS") or 0.0))
    p_hk.add_argument("--min-bytes", type=int, default=DEFAULT_MIN_BYTES)
    p_hk.add_argument("--detach", action="store_true", help="Run in a detached background session and return immediately.")

    p_ls = sub.add_parser("list", help="List local dev builds with manifest branch/PR/superseded status.")
    p_ls.add_argument("--home", type=Path, default=Path.home())
    p_ls.add_argument("--json", action="store_true")

    p_ins = sub.add_parser("inspect", help="Inspect one dev `.app` bundle's build manifest.")
    p_ins.add_argument("app", type=Path)
    p_ins.add_argument("--json", action="store_true")

    args = parser.parse_args(raw_argv)
    if not args.command:
        parser.print_help()
        return 2

    home = args.home.expanduser() if hasattr(args, "home") else Path.home()

    if args.command == "list":
        manifest_mod = _load_sibling_module("cmux-dev-manifest.py", "cmux_dev_manifest")
        if manifest_mod is not None:
            recs = manifest_mod.list_dev_builds(home)
            print(json.dumps(recs, indent=2) if args.json else manifest_mod.format_list(recs))
            return 0
        reuse_mod = _load_sibling_module("dev-build-reuse.py", "cmux_dev_build_reuse")
        assert reuse_mod is not None
        bundles = reuse_mod.discover_dev_bundles(home, include_derived=True, include_system=True)
        out = [{"app_path": str(b), "manifest": reuse_mod.read_manifest(b)} for b in bundles]
        if args.json:
            print(json.dumps(out, indent=2))
        else:
            for item in out:
                m = item["manifest"] or {}
                print(f"{Path(item['app_path']).name:<38} {m.get('summary', '')}")
        return 0

    if args.command == "inspect":
        manifest_mod = _load_sibling_module("cmux-dev-manifest.py", "cmux_dev_manifest")
        if manifest_mod is not None:
            m = manifest_mod.read_bundle_manifest(args.app)
            if m is None:
                print(f"error: no manifest or Info.plist in {args.app}", file=sys.stderr)
                return 1
            print(json.dumps(m, indent=2) if args.json else manifest_mod.format_inspect(args.app, m))
            return 0
        reuse_mod = _load_sibling_module("dev-build-reuse.py", "cmux_dev_build_reuse")
        assert reuse_mod is not None
        m = reuse_mod.read_manifest(args.app)
        if m is None:
            print(f"error: no manifest or Info.plist in {args.app}", file=sys.stderr)
            return 1
        print(json.dumps(m, indent=2))
        return 0

    if args.command == "housekeep" and args.detach:
        return _detach_self(raw_argv, home)

    if args.command == "dedup":
        targets = args.target if args.target else discover_dev_app_bundles(home, include_derived=not args.no_derived)
        anchors = args.ref if args.ref else default_reference_anchors(home)
        report = dedup_bundles(targets, anchors, apply=args.apply, min_bytes=args.min_bytes)
        if args.json:
            print(json.dumps(asdict(report), indent=2))
        else:
            _print_dedup_human(report)
        return 1 if report.aborted_reason else 0

    if args.command == "compress":
        targets = args.target if args.target else discover_dev_app_bundles(home, include_derived=False)
        results = compress_cold_bundles(targets, cold_hours=args.cold_hours, apply=args.apply)
        if args.json:
            print(json.dumps([asdict(r) for r in results], indent=2))
        else:
            for r in results:
                print(f"{r.status}: {r.bundle} ({human_bytes(r.before_bytes)} -> {human_bytes(r.after_bytes)}) {r.reason}")
        return 0

    if args.command == "housekeep":
        lock_fh = _try_flock(home / ".local/state/cmux/dev-builds/housekeeping.lock")
        if lock_fh is None:
            if args.json:
                print(json.dumps({"skipped": "another housekeeping pass holds the lock"}))
            else:
                print("dev-build-housekeep: another housekeeping pass is already running; skipping.")
            return 0
        try:
            report = housekeep(
                home,
                apply=args.apply,
                ttl_hours=args.ttl_hours,
                keep_newest=args.keep_newest,
                keep_names=args.keep,
                run_dedup=not args.no_dedup,
                reap_superseded=not args.no_reap_superseded,
                superseded_mode=args.superseded_mode,
                repo=args.repo,
                compress_cold_hours=args.compress_cold_hours,
                min_bytes=args.min_bytes,
            )
            if args.json:
                print(json.dumps(asdict(report), indent=2))
            else:
                _print_housekeep_human(report)
            return 1 if report.aborted_reason else 0
        finally:
            lock_fh.close()

    return 2


if __name__ == "__main__":
    sys.exit(main())
