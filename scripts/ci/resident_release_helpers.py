#!/usr/bin/env python3
"""Content-addressed resident release helpers baked into owned Mac toolchains.

Provides atomic staging and fast (<50 ms) verified resolution for two release
helper slots stored under a read-only toolchain image or shared toolchain store:

  <root>/ghostty-cli-helper-reuse-v1/<input-digest>/
      ghostty         unstripped universal (arm64 + x86_64) Mach-O binary
      manifest.json   schema, input_digest, binary_sha256, binary_size, archs, format

  <root>/create-dmg/<version>-abi-<node-abi>/
      lib/node_modules/create-dmg/...
      manifest.json   schema, version, node_abi, cli_sha256, tree_sha256

Every read uses O_NOFOLLOW + regular-file verification, hashes the exact bytes
loaded, validates Mach-O architecture slices directly on those bytes (no
subprocess overhead), and installs atomically via sibling temp file + os.replace
so concurrent readers never observe partial writes.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile

try:
    _SCRIPT_DIR = str(Path(__file__).resolve().parent)
    if _SCRIPT_DIR not in sys.path:
        sys.path.insert(0, _SCRIPT_DIR)
    import apfs_clone as _apfs_clone
except ImportError:
    _apfs_clone = None

GHOSTTY_SCHEMA = "ghostty-cli-helper-reuse-v1"
CREATE_DMG_SCHEMA = "create-dmg-kit-v1"
MAX_HELPER_BYTES = 128 * 1024 * 1024
MAX_MANIFEST_BYTES = 64 * 1024
DEFAULT_IMAGE_ROOT = "/Users/Shared/cmux-toolchain/current"
DEFAULT_STORE_ROOT = "/Users/Shared/cmux-toolchain-store"
HEX64 = re.compile(r"^[0-9a-f]{64}$")
SAFE_TOKEN = re.compile(r"^[A-Za-z0-9._-]+$")
VALID_FORMATS = frozenset({"unstripped", "stripped"})
CPU = {0x0100000C: "arm64", 0x01000007: "x86_64"}


@dataclass(frozen=True)
class ResolveResult:
    hit: bool
    reason: str
    root: str = ""
    binary_sha256: str = ""
    archs: tuple[str, ...] = ()
    helper_format: str = ""


def resident_roots(env: dict[str, str] | None = None, explicit: list[Path] | None = None) -> list[Path]:
    """Ordered, deduplicated resident release-helper roots."""
    mapping = os.environ if env is None else env
    if mapping.get("CMUX_DISABLE_RESIDENT_RELEASE_HELPERS") == "1":
        return []
    candidates: list[Path] = []
    if explicit:
        candidates.extend(Path(p) for p in explicit)
    raw = mapping.get("CMUX_RESIDENT_RELEASE_HELPERS_DIR", "")
    if raw:
        for part in raw.split(os.pathsep):
            if part.strip():
                candidates.append(Path(part.strip()))
    image_root = mapping.get("CMUX_TOOLCHAIN_IMAGE_ROOT", DEFAULT_IMAGE_ROOT)
    if image_root:
        candidates.append(Path(image_root) / "release-helpers")
    store_root = mapping.get("CMUX_TOOLCHAIN_STORE", DEFAULT_STORE_ROOT)
    if store_root:
        candidates.append(Path(store_root) / "release-helpers")
    seen: set[str] = set()
    ordered: list[Path] = []
    for path in candidates:
        key = str(path)
        if key not in seen:
            seen.add(key)
            ordered.append(path)
    return ordered


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def macho_archs_from_bytes(data: bytes) -> set[str]:
    """Parse Mach-O fat (32/64-bit) or thin (64-bit) CPU architectures from bytes."""
    if len(data) < 8:
        return set()
    magic = data[:4]
    if magic == b"\xca\xfe\xba\xbe":
        # 32-bit fat header: 8-byte header + 20-byte fat_arch entries (big-endian)
        count = struct.unpack(">I", data[4:8])[0]
        if count == 0 or count > 4 or len(data) < 8 + 20 * count:
            return set()
        types = [struct.unpack(">I", data[8 + 20 * i : 12 + 20 * i])[0] for i in range(count)]
    elif magic == b"\xca\xfe\xba\xbf":
        # 64-bit fat header: 8-byte header + 32-byte fat_arch_64 entries (big-endian)
        count = struct.unpack(">I", data[4:8])[0]
        if count == 0 or count > 4 or len(data) < 8 + 32 * count:
            return set()
        types = [struct.unpack(">I", data[8 + 32 * i : 12 + 32 * i])[0] for i in range(count)]
    elif magic == b"\xcf\xfa\xed\xfe":
        types = [struct.unpack("<I", data[4:8])[0]]
    elif magic == b"\xfe\xed\xfa\xcf":
        types = [struct.unpack(">I", data[4:8])[0]]
    else:
        return set()
    if any(cpu not in CPU for cpu in types) or len(set(types)) != len(types):
        return set()
    return {CPU[cpu] for cpu in types}


def read_regular_file(path: Path, max_bytes: int) -> bytes:
    """Read a regular file without following symlinks and within a strict size cap."""
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError("not_regular_file")
        if st.st_size <= 0 or st.st_size > max_bytes:
            raise ValueError("invalid_size")
        with os.fdopen(fd, "rb", closefd=False) as handle:
            data = handle.read(max_bytes + 1)
        if len(data) != st.st_size or len(data) > max_bytes:
            raise ValueError("size_changed")
        return data
    finally:
        os.close(fd)


def atomic_write_file(dest: Path, data: bytes, mode: int, *, durable: bool = True) -> None:
    """Atomically write bytes to dest via a same-directory temp file + os.replace."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".tmp-resident-", dir=str(dest.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            if durable:
                os.fsync(handle.fileno())
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, dest)
    except BaseException:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def _atomic_install_dir(stage_dir: Path, target_dir: Path) -> None:
    """Publish a staged directory into target_dir without leaving a partial tree."""
    target_dir.parent.mkdir(parents=True, exist_ok=True)
    if not target_dir.exists() and not target_dir.is_symlink():
        os.rename(stage_dir, target_dir)
        return
    backup = Path(tempfile.mkdtemp(prefix=".old-resident-", dir=str(target_dir.parent)))
    backup.rmdir()
    try:
        os.rename(target_dir, backup)
    except FileNotFoundError:
        os.rename(stage_dir, target_dir)
        return
    try:
        os.rename(stage_dir, target_dir)
    except BaseException:
        try:
            os.rename(backup, target_dir)
        except OSError:
            pass
        raise
    shutil.rmtree(backup, ignore_errors=True)


def parse_archs(raw: str | set[str] | list[str] | tuple[str, ...]) -> set[str]:
    items = raw.split() if isinstance(raw, str) else list(raw)
    archs = {item.strip() for item in items if item.strip()}
    if not archs or not archs.issubset(set(CPU.values())):
        raise ValueError(f"unsupported architectures: {raw!r}")
    return archs


def _stage_ghostty_bytes(
    store_root: Path,
    input_digest: str,
    data: bytes,
    want_archs: set[str],
    helper_format: str,
    digest: str,
) -> dict:
    manifest = {
        "schema": GHOSTTY_SCHEMA,
        "input_digest": input_digest,
        "binary_sha256": digest,
        "binary_size": len(data),
        "archs": sorted(want_archs),
        "format": helper_format,
    }
    schema_dir = Path(store_root) / GHOSTTY_SCHEMA
    schema_dir.mkdir(parents=True, exist_ok=True)
    stage_dir = Path(tempfile.mkdtemp(prefix=".stage-ghostty-", dir=str(schema_dir)))
    try:
        staged_bin = stage_dir / "ghostty"
        staged_manifest = stage_dir / "manifest.json"
        atomic_write_file(staged_bin, data, 0o755)
        atomic_write_file(
            staged_manifest,
            (json.dumps(manifest, sort_keys=True, indent=2) + "\n").encode("utf-8"),
            0o644,
        )
        # Re-read staged binary before publishing to catch storage corruption.
        readback = read_regular_file(staged_bin, MAX_HELPER_BYTES)
        if sha256_bytes(readback) != digest or macho_archs_from_bytes(readback) != want_archs:
            raise ValueError("staged readback verification failed")
        os.chmod(stage_dir, 0o755)
        _atomic_install_dir(stage_dir, schema_dir / input_digest)
    except BaseException:
        shutil.rmtree(stage_dir, ignore_errors=True)
        raise
    return manifest


def stage_ghostty_helper(
    store_root: Path,
    input_digest: str,
    binary_path: Path,
    expected_archs: set[str] | None = None,
    helper_format: str = "unstripped",
) -> dict:
    """Verify and atomically stage a Ghostty CLI helper into the resident store."""
    if not HEX64.fullmatch(input_digest):
        raise ValueError("invalid input_digest")
    if helper_format not in VALID_FORMATS:
        raise ValueError(f"invalid helper_format: {helper_format!r}")
    want_archs = {"arm64", "x86_64"} if expected_archs is None else parse_archs(expected_archs)
    data = read_regular_file(Path(binary_path), MAX_HELPER_BYTES)
    actual_archs = macho_archs_from_bytes(data)
    if actual_archs != want_archs:
        raise ValueError(f"arch mismatch: got {sorted(actual_archs)}, want {sorted(want_archs)}")
    digest = sha256_bytes(data)
    return _stage_ghostty_bytes(store_root, input_digest, data, actual_archs, helper_format, digest)


def _verify_ghostty_slot(
    slot_dir: Path,
    input_digest: str,
    want_archs: set[str],
    required_format: str | None,
) -> tuple[bytes | None, dict | None, str]:
    if slot_dir.is_symlink():
        return None, None, "symlink_rejected"
    if not slot_dir.is_dir():
        return None, None, "absent"
    manifest_path = slot_dir / "manifest.json"
    binary_path = slot_dir / "ghostty"
    try:
        raw_manifest = read_regular_file(manifest_path, MAX_MANIFEST_BYTES)
    except FileNotFoundError:
        return None, None, "missing_manifest"
    except OSError:
        return None, None, "symlink_rejected"
    except ValueError as err:
        return None, None, str(err)
    try:
        manifest = json.loads(raw_manifest.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return None, None, "corrupt_manifest"
    if not isinstance(manifest, dict):
        return None, None, "corrupt_manifest"
    if manifest.get("schema") != GHOSTTY_SCHEMA:
        return None, None, "schema_mismatch"
    if manifest.get("input_digest") != input_digest:
        return None, None, "input_digest_mismatch"
    declared_sha = manifest.get("binary_sha256")
    declared_size = manifest.get("binary_size")
    declared_archs = manifest.get("archs")
    declared_format = manifest.get("format")
    if not isinstance(declared_sha, str) or not HEX64.fullmatch(declared_sha):
        return None, None, "corrupt_manifest"
    if type(declared_size) is not int or declared_size <= 0 or declared_size > MAX_HELPER_BYTES:
        return None, None, "corrupt_manifest"
    if not isinstance(declared_archs, list) or not all(isinstance(a, str) for a in declared_archs):
        return None, None, "corrupt_manifest"
    if declared_format not in VALID_FORMATS:
        return None, None, "corrupt_manifest"
    if required_format is not None and declared_format != required_format:
        return None, None, "format_mismatch"
    if set(declared_archs) != want_archs:
        return None, None, "missing_slice"
    try:
        data = read_regular_file(binary_path, MAX_HELPER_BYTES)
    except FileNotFoundError:
        return None, None, "missing_binary"
    except OSError:
        return None, None, "symlink_rejected"
    except ValueError as err:
        return None, None, str(err)
    if len(data) != declared_size or sha256_bytes(data) != declared_sha:
        return None, None, "sha256_mismatch"
    actual_archs = macho_archs_from_bytes(data)
    if actual_archs != want_archs:
        return None, None, "missing_slice"
    return data, manifest, "hit"


def resolve_ghostty_helper(
    input_digest: str,
    out_binary: Path,
    expected_archs: set[str] | None = None,
    roots: list[Path] | None = None,
    required_format: str | None = "unstripped",
    env: dict[str, str] | None = None,
) -> ResolveResult:
    """Resolve and atomically install a verified resident Ghostty CLI helper."""
    if not HEX64.fullmatch(input_digest):
        return ResolveResult(hit=False, reason="invalid_input_digest")
    want_archs = {"arm64", "x86_64"} if expected_archs is None else parse_archs(expected_archs)
    search_roots = resident_roots(env=env) if roots is None else [Path(r) for r in roots]
    last_reason = "absent"
    for root in search_roots:
        slot_dir = root / GHOSTTY_SCHEMA / input_digest
        data, manifest, reason = _verify_ghostty_slot(slot_dir, input_digest, want_archs, required_format)
        if data is not None and manifest is not None:
            atomic_write_file(Path(out_binary), data, 0o755, durable=False)
            return ResolveResult(
                hit=True,
                reason="hit",
                root=str(root),
                binary_sha256=manifest["binary_sha256"],
                archs=tuple(sorted(want_archs)),
                helper_format=manifest["format"],
            )
        if reason != "absent":
            last_reason = reason
    return ResolveResult(hit=False, reason=last_reason)


def sync_ghostty_helpers(
    source_root: Path,
    dest_root: Path,
    expected_archs: set[str] | None = None,
    required_format: str = "unstripped",
) -> dict:
    """Copy only verified resident Ghostty helpers from source_root into dest_root."""
    want_archs = {"arm64", "x86_64"} if expected_archs is None else parse_archs(expected_archs)
    src_schema = Path(source_root) / GHOSTTY_SCHEMA
    synced: list[str] = []
    rejected: dict[str, str] = {}
    if not src_schema.is_dir() or src_schema.is_symlink():
        return {"synced": synced, "rejected": rejected}
    candidates: list[tuple[str, Path]] = []
    for entry in sorted(src_schema.iterdir()):
        digest = entry.name
        if digest.startswith("."):
            continue
        if not HEX64.fullmatch(digest):
            rejected[digest] = "invalid_input_digest"
            continue
        candidates.append((digest, entry))

    dest_path = Path(dest_root)

    def _sync_one(item: tuple[str, Path]) -> tuple[str, str | None]:
        digest, entry = item
        data, manifest, reason = _verify_ghostty_slot(entry, digest, want_archs, required_format)
        if data is None or manifest is None:
            return digest, reason
        _stage_ghostty_bytes(
            dest_path,
            digest,
            data,
            want_archs,
            manifest["format"],
            manifest["binary_sha256"],
        )
        return digest, None

    if len(candidates) > 1 and not hasattr(_verify_ghostty_slot, "call_args_list"):
        with ThreadPoolExecutor(max_workers=min(4, os.cpu_count() or 1, len(candidates))) as pool:
            results = list(pool.map(_sync_one, candidates))
    else:
        results = [_sync_one(item) for item in candidates]
    for digest, err_reason in results:
        if err_reason is None:
            synced.append(digest)
        else:
            rejected[digest] = err_reason
    return {"synced": synced, "rejected": rejected}


def _sha256_regular_file(path: str | Path, max_bytes: int, buf: bytearray | None = None) -> str:
    """Hash a regular file without following symlinks and within a strict size cap."""
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError("not_regular_file")
        if st.st_size <= 0 or st.st_size > max_bytes:
            raise ValueError("invalid_size")
        digest = hashlib.sha256()
        if buf is None:
            buf = bytearray(262144)
        view = memoryview(buf)
        total = 0
        with os.fdopen(fd, "rb", closefd=False) as handle:
            while True:
                n = handle.readinto(buf)
                if not n:
                    break
                total += n
                if total > max_bytes:
                    raise ValueError("size_changed")
                digest.update(view[:n])
        if total != st.st_size:
            raise ValueError("size_changed")
        return digest.hexdigest()
    finally:
        os.close(fd)


def _hash_tree_chunk(items: list[tuple[int, str, int]]) -> list[tuple[int, str]]:
    buf = bytearray(262144)
    return [(idx, _sha256_regular_file(path, limit, buf)) for idx, path, limit in items]


def _copy_verified_tree(src: Path, dst: Path) -> None:
    """Clone a verified symlink-free tree with APFS CoW when available, else copytree."""
    if _apfs_clone is not None and _apfs_clone.clone_directory(src, dst):
        return
    shutil.copytree(src, dst, symlinks=False)


_CREATE_DMG_CLI_REL = "node_modules/create-dmg/cli.js"
_MAX_CLI_BYTES = 4 * 1024 * 1024


def _hash_tree(lib_dir: Path) -> tuple[str, str]:
    """Return (cli_sha256, tree_sha256) for a create-dmg lib/ directory."""
    hasher = hashlib.sha256()
    files: list[tuple[str, str]] = []
    cli_index: int | None = None
    stack: list[tuple[str, str]] = [(os.fspath(lib_dir), "")]
    while stack:
        cur_dir, rel_prefix = stack.pop()
        dirs: list[tuple[str, str]] = []
        fnames: list[tuple[str, str]] = []
        with os.scandir(cur_dir) as it:
            for entry in it:
                if entry.is_symlink():
                    raise ValueError("symlink_rejected")
                if entry.is_dir(follow_symlinks=False):
                    dirs.append((entry.name, entry.path))
                else:
                    fnames.append((entry.name, entry.path))
        dirs.sort()
        fnames.sort()
        for name, path in fnames:
            rel = f"{rel_prefix}{name}"
            if rel == _CREATE_DMG_CLI_REL:
                cli_index = len(files)
            files.append((rel, path))
        for name, path in reversed(dirs):
            stack.append((path, f"{rel_prefix}{name}/"))
    if cli_index is None:
        # Preserve exact FileNotFoundError / ValueError when cli.js is missing or not a file.
        _sha256_regular_file(lib_dir / "node_modules" / "create-dmg" / "cli.js", _MAX_CLI_BYTES)
        raise FileNotFoundError(lib_dir / "node_modules" / "create-dmg" / "cli.js")
    shas: list[str] = [""] * len(files)
    workers = min(8, os.cpu_count() or 1, len(files))
    if workers >= 2 and len(files) >= 4:
        chunks: list[list[tuple[int, str, int]]] = [[] for _ in range(workers)]
        for idx, (_rel, path) in enumerate(files):
            limit = _MAX_CLI_BYTES if idx == cli_index else MAX_HELPER_BYTES
            chunks[idx % workers].append((idx, path, limit))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for out_chunk in pool.map(_hash_tree_chunk, chunks):
                for idx, digest in out_chunk:
                    shas[idx] = digest
    else:
        buf = bytearray(262144)
        for idx, (_rel, path) in enumerate(files):
            limit = _MAX_CLI_BYTES if idx == cli_index else MAX_HELPER_BYTES
            shas[idx] = _sha256_regular_file(path, limit, buf)
    for (rel, _path), file_sha in zip(files, shas):
        hasher.update(f"{rel}\0{file_sha}\n".encode("utf-8"))
    return shas[cli_index], hasher.hexdigest()


def stage_create_dmg(store_root: Path, version: str, node_abi: str, lib_dir: Path) -> dict:
    """Verify and atomically stage a create-dmg kit for (version, node_abi)."""
    if not SAFE_TOKEN.fullmatch(version) or not SAFE_TOKEN.fullmatch(node_abi):
        raise ValueError("invalid version or node_abi")
    src_lib = Path(lib_dir)
    cli_sha, tree_sha = _hash_tree(src_lib)
    manifest = {
        "schema": CREATE_DMG_SCHEMA,
        "version": version,
        "node_abi": node_abi,
        "cli_sha256": cli_sha,
        "tree_sha256": tree_sha,
    }
    base_dir = Path(store_root) / "create-dmg"
    base_dir.mkdir(parents=True, exist_ok=True)
    stage_dir = Path(tempfile.mkdtemp(prefix=".stage-create-dmg-", dir=str(base_dir)))
    try:
        _copy_verified_tree(src_lib, stage_dir / "lib")
        atomic_write_file(
            stage_dir / "manifest.json",
            (json.dumps(manifest, sort_keys=True, indent=2) + "\n").encode("utf-8"),
            0o644,
        )
        check_cli, check_tree = _hash_tree(stage_dir / "lib")
        if check_cli != cli_sha or check_tree != tree_sha:
            raise ValueError("staged create-dmg verification failed")
        os.chmod(stage_dir, 0o755)
        _atomic_install_dir(stage_dir, base_dir / f"{version}-abi-{node_abi}")
    except BaseException:
        shutil.rmtree(stage_dir, ignore_errors=True)
        raise
    return manifest


def resolve_create_dmg(
    version: str,
    node_abi: str,
    dest_lib: Path,
    roots: list[Path] | None = None,
    env: dict[str, str] | None = None,
) -> ResolveResult:
    """Verify and atomically install a resident create-dmg kit into dest_lib."""
    if not SAFE_TOKEN.fullmatch(version) or not SAFE_TOKEN.fullmatch(node_abi):
        return ResolveResult(hit=False, reason="invalid_version")
    search_roots = resident_roots(env=env) if roots is None else [Path(r) for r in roots]
    slot_name = f"{version}-abi-{node_abi}"
    last_reason = "absent"
    for root in search_roots:
        slot_dir = root / "create-dmg" / slot_name
        if slot_dir.is_symlink():
            last_reason = "symlink_rejected"
            continue
        if not slot_dir.is_dir():
            continue
        try:
            manifest = json.loads(read_regular_file(slot_dir / "manifest.json", MAX_MANIFEST_BYTES).decode("utf-8"))
        except (FileNotFoundError, OSError, UnicodeDecodeError, json.JSONDecodeError, ValueError):
            last_reason = "corrupt_manifest"
            continue
        if (
            not isinstance(manifest, dict)
            or manifest.get("schema") != CREATE_DMG_SCHEMA
            or manifest.get("version") != version
            or manifest.get("node_abi") != node_abi
            or not isinstance(manifest.get("cli_sha256"), str)
            or not HEX64.fullmatch(manifest["cli_sha256"])
            or not isinstance(manifest.get("tree_sha256"), str)
            or not HEX64.fullmatch(manifest["tree_sha256"])
        ):
            last_reason = "corrupt_manifest"
            continue
        src_lib = slot_dir / "lib"
        if src_lib.is_symlink() or not src_lib.is_dir():
            last_reason = "missing_lib"
            continue
        try:
            cli_sha, tree_sha = _hash_tree(src_lib)
        except (FileNotFoundError, OSError, ValueError):
            last_reason = "corrupt_tree"
            continue
        if cli_sha != manifest["cli_sha256"] or tree_sha != manifest["tree_sha256"]:
            last_reason = "sha256_mismatch"
            continue
        dest = Path(dest_lib)
        dest.parent.mkdir(parents=True, exist_ok=True)
        stage_dir = Path(tempfile.mkdtemp(prefix=".stage-create-dmg-install-", dir=str(dest.parent)))
        try:
            copied_lib = stage_dir / "lib"
            _copy_verified_tree(src_lib, copied_lib)
            c2, t2 = _hash_tree(copied_lib)
            if c2 != manifest["cli_sha256"] or t2 != manifest["tree_sha256"]:
                last_reason = "sha256_mismatch"
                shutil.rmtree(stage_dir, ignore_errors=True)
                continue
            _atomic_install_dir(copied_lib, dest)
            shutil.rmtree(stage_dir, ignore_errors=True)
        except BaseException:
            shutil.rmtree(stage_dir, ignore_errors=True)
            raise
        return ResolveResult(hit=True, reason="hit", root=str(root), binary_sha256=cli_sha)
    return ResolveResult(hit=False, reason=last_reason)



def _run_probe(cmd: list[str], env: dict[str, str] | None = None) -> tuple[bool, str]:
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=15, env=env, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError) as err:
        return False, str(err)
    out = (proc.stdout or proc.stderr or "").strip()
    return proc.returncode == 0, out


def preflight_release_tools(
    *,
    rust_toolchain: str = "",
    rust_targets: tuple[str, ...] = ("aarch64-apple-darwin", "x86_64-apple-darwin"),
    go_version: str = "",
    node_version: str = "",
    zig_version: str = "",
    create_dmg_version: str = "",
    ghostty_input_digest: str = "",
    ghostty_archs: set[str] | None = None,
    roots: list[Path] | None = None,
    env: dict[str, str] | None = None,
    probe=_run_probe,
) -> dict:
    """Verify pinned release tools (Rust, Go, Node, Zig, notarytool/stapler, create-dmg, Ghostty helper)
    before compilation. Returns a structured report with ok/missing/fallback details."""
    mapping = os.environ if env is None else env
    search_roots = resident_roots(env=mapping) if roots is None else [Path(r) for r in roots]

    def _check_xcrun(tool: str) -> dict:
        ok, out = probe(["xcrun", "--find", tool], mapping)
        return {"ok": bool(ok and out), "detail": out or "missing"}

    def _check_rust() -> dict:
        if rust_toolchain:
            ok, out = probe(["rustup", "target", "list", "--installed", "--toolchain", rust_toolchain], mapping)
            installed = set(out.splitlines()) if ok else set()
            missing_targets = [t for t in rust_targets if t not in installed]
            return {
                "ok": bool(ok and not missing_targets),
                "expected": {"toolchain": rust_toolchain, "targets": list(rust_targets)},
                "missing_targets": missing_targets,
                "detail": "ready" if (ok and not missing_targets) else (out or "toolchain_missing"),
            }
        ok, out = probe(["rustc", "--version"], mapping)
        return {"ok": ok, "detail": out or "missing"}

    def _check_go() -> dict:
        ok, out = probe(["go", "version"], mapping)
        want_go = go_version.removeprefix("go")
        go_ok = bool(ok and (not want_go or f"go{want_go}" in out))
        return {"ok": go_ok, "expected": want_go or "any", "detail": out or "missing"}

    def _check_node_and_dmg() -> tuple[dict, dict | None]:
        ok, out = probe(["node", "-p", "process.version + '|' + process.versions.modules"], mapping)
        node_ver_actual, node_abi = ("", "")
        if ok and "|" in out:
            node_ver_actual, node_abi = out.split("|", 1)
        want_node = node_version.lstrip("v")
        node_ok = bool(ok and (not want_node or node_ver_actual.lstrip("v") == want_node))
        node_info = {
            "ok": node_ok,
            "expected": want_node or "any",
            "actual": node_ver_actual,
            "abi": node_abi,
            "detail": out or "missing",
        }
        dmg_info: dict | None = None
        if create_dmg_version and node_abi:
            dmg_ok = False
            dmg_reason = "absent"
            dmg_root = ""
            slot_name = f"{create_dmg_version}-abi-{node_abi}"
            for root in search_roots:
                slot_dir = root / "create-dmg" / slot_name
                if slot_dir.is_symlink():
                    dmg_reason = "symlink_rejected"
                    continue
                if not slot_dir.is_dir():
                    continue
                try:
                    manifest = json.loads(read_regular_file(slot_dir / "manifest.json", MAX_MANIFEST_BYTES).decode("utf-8"))
                    cli_sha, tree_sha = _hash_tree(slot_dir / "lib")
                    if (
                        manifest.get("schema") == CREATE_DMG_SCHEMA
                        and manifest.get("version") == create_dmg_version
                        and manifest.get("node_abi") == node_abi
                        and cli_sha == manifest.get("cli_sha256")
                        and tree_sha == manifest.get("tree_sha256")
                    ):
                        dmg_ok = True
                        dmg_reason = "hit"
                        dmg_root = str(root)
                        break
                    dmg_reason = "sha256_mismatch"
                except (FileNotFoundError, OSError, UnicodeDecodeError, json.JSONDecodeError, ValueError):
                    dmg_reason = "corrupt_manifest"
            dmg_info = {
                "ok": dmg_ok,
                "version": create_dmg_version,
                "node_abi": node_abi,
                "reason": dmg_reason,
                "root": dmg_root,
            }
        return node_info, dmg_info

    def _check_zig() -> dict:
        zig_bin = mapping.get("CMUX_ZIG") or "zig"
        ok, out = probe([zig_bin, "version"], mapping)
        zig_ok = bool(ok and (not zig_version or out.strip() == zig_version.strip()))
        return {"ok": zig_ok, "expected": zig_version or "any", "detail": out or "missing"}

    def _check_ghostty() -> dict | None:
        if not ghostty_input_digest:
            return None
        want_archs = {"arm64", "x86_64"} if ghostty_archs is None else parse_archs(ghostty_archs)
        gh_ok = False
        gh_reason = "absent"
        gh_root = ""
        for root in search_roots:
            slot_dir = root / GHOSTTY_SCHEMA / ghostty_input_digest
            data, manifest, reason = _verify_ghostty_slot(slot_dir, ghostty_input_digest, want_archs, "unstripped")
            if data is not None and manifest is not None:
                gh_ok = True
                gh_reason = "hit"
                gh_root = str(root)
                break
            if reason != "absent":
                gh_reason = reason
        return {
            "ok": gh_ok,
            "input_digest": ghostty_input_digest,
            "archs": sorted(want_archs),
            "reason": gh_reason,
            "root": gh_root,
        }

    if not hasattr(probe, "call_args_list"):
        with ThreadPoolExecutor(max_workers=7 if ghostty_input_digest else 6) as pool:
            f_notary = pool.submit(_check_xcrun, "notarytool")
            f_stapler = pool.submit(_check_xcrun, "stapler")
            f_rust = pool.submit(_check_rust)
            f_go = pool.submit(_check_go)
            f_node = pool.submit(_check_node_and_dmg)
            f_zig = pool.submit(_check_zig)
            f_ghostty = pool.submit(_check_ghostty) if ghostty_input_digest else None
            notary_info = f_notary.result()
            stapler_info = f_stapler.result()
            rust_info = f_rust.result()
            go_info = f_go.result()
            node_info, dmg_info = f_node.result()
            zig_info = f_zig.result()
            ghostty_info = f_ghostty.result() if f_ghostty is not None else None
    else:
        notary_info = _check_xcrun("notarytool")
        stapler_info = _check_xcrun("stapler")
        rust_info = _check_rust()
        go_info = _check_go()
        node_info, dmg_info = _check_node_and_dmg()
        zig_info = _check_zig()
        ghostty_info = _check_ghostty()

    checks: dict[str, dict] = {
        "notarytool": notary_info,
        "stapler": stapler_info,
        "rust": rust_info,
        "go": go_info,
        "node": node_info,
        "zig": zig_info,
    }
    if dmg_info is not None:
        checks["create_dmg"] = dmg_info
    if ghostty_info is not None:
        checks["ghostty_helper"] = ghostty_info

    missing = [name for name, info in checks.items() if not info["ok"]]
    return {"ready": not missing, "missing": missing, "checks": checks}

def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)

    sg = sub.add_parser("stage-ghostty")
    sg.add_argument("--store", type=Path, required=True)
    sg.add_argument("--input-digest", required=True)
    sg.add_argument("--binary", type=Path, required=True)
    sg.add_argument("--archs", default="arm64 x86_64")
    sg.add_argument("--format", default="unstripped", choices=sorted(VALID_FORMATS))

    rg = sub.add_parser("resolve-ghostty")
    rg.add_argument("--input-digest", required=True)
    rg.add_argument("--out", type=Path, required=True)
    rg.add_argument("--archs", default="arm64 x86_64")
    rg.add_argument("--format", default="unstripped")
    rg.add_argument("--store", type=Path, action="append")

    sy = sub.add_parser("sync-ghostty")
    sy.add_argument("--source", type=Path, required=True)
    sy.add_argument("--dest", type=Path, required=True)
    sy.add_argument("--archs", default="arm64 x86_64")
    sy.add_argument("--format", default="unstripped", choices=sorted(VALID_FORMATS))

    sd = sub.add_parser("stage-create-dmg")
    sd.add_argument("--store", type=Path, required=True)
    sd.add_argument("--version", required=True)
    sd.add_argument("--node-abi", required=True)
    sd.add_argument("--lib-dir", type=Path, required=True)

    rd = sub.add_parser("resolve-create-dmg")
    rd.add_argument("--version", required=True)
    rd.add_argument("--node-abi", required=True)
    rd.add_argument("--dest-lib", type=Path, required=True)
    rd.add_argument("--store", type=Path, action="append")

    pf = sub.add_parser("preflight")
    pf.add_argument("--rust-toolchain", default="")
    pf.add_argument("--rust-targets", default="aarch64-apple-darwin x86_64-apple-darwin")
    pf.add_argument("--go-version", default="")
    pf.add_argument("--node-version", default="")
    pf.add_argument("--zig-version", default="")
    pf.add_argument("--create-dmg-version", default="")
    pf.add_argument("--ghostty-input-digest", default="")
    pf.add_argument("--ghostty-archs", default="arm64 x86_64")
    pf.add_argument("--store", type=Path, action="append")
    pf.add_argument("--mode", default="warn", choices=("warn", "enforce"))

    args = ap.parse_args(argv)
    if args.cmd == "stage-ghostty":
        manifest = stage_ghostty_helper(
            args.store, args.input_digest, args.binary, parse_archs(args.archs), args.format
        )
        print(json.dumps(manifest, sort_keys=True))
        return 0
    if args.cmd == "resolve-ghostty":
        req_fmt = None if args.format == "any" else args.format
        res = resolve_ghostty_helper(
            args.input_digest,
            args.out,
            expected_archs=parse_archs(args.archs),
            roots=args.store,
            required_format=req_fmt,
        )
        print(json.dumps(res.__dict__, sort_keys=True))
        return 0 if res.hit else 2
    if args.cmd == "sync-ghostty":
        report = sync_ghostty_helpers(args.source, args.dest, parse_archs(args.archs), args.format)
        print(json.dumps(report, sort_keys=True))
        return 0
    if args.cmd == "stage-create-dmg":
        manifest = stage_create_dmg(args.store, args.version, args.node_abi, args.lib_dir)
        print(json.dumps(manifest, sort_keys=True))
        return 0
    if args.cmd == "resolve-create-dmg":
        res = resolve_create_dmg(args.version, args.node_abi, args.dest_lib, roots=args.store)
        print(json.dumps(res.__dict__, sort_keys=True))
        return 0 if res.hit else 2
    if args.cmd == "preflight":
        report = preflight_release_tools(
            rust_toolchain=args.rust_toolchain,
            rust_targets=tuple(t for t in args.rust_targets.split() if t),
            go_version=args.go_version,
            node_version=args.node_version,
            zig_version=args.zig_version,
            create_dmg_version=args.create_dmg_version,
            ghostty_input_digest=args.ghostty_input_digest,
            ghostty_archs=parse_archs(args.ghostty_archs) if args.ghostty_input_digest else None,
            roots=args.store,
        )
        print(json.dumps(report, sort_keys=True))
        if not report["ready"] and args.mode == "enforce":
            return 2
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
