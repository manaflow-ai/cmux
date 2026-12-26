#!/usr/bin/env python3
r"""Reuse both Android UniFFI builds between local worktrees. Requires Python 3.11+.

    python3 -IB cmux-next-android/scripts/dev_ffi.py key
    python3 -IB cmux-next-android/scripts/dev_ffi.py inspect
    python3 -IB cmux-next-android/scripts/dev_ffi.py seed --key SOURCE_SHA256 \
        --digest OUTPUT_SHA256 --provenance BUILD_ID
    python3 -IB cmux-next-android/scripts/dev_ffi.py restore

Run key at the source build, then inspect its known-good outputs. Seed only
with that build's recorded key, digest and public identifier. Inspection does
not prove origin. The cache trusts the local user who explicitly seeded it.
Restore never trusts the mere presence of .generated and never overwrites a
different file. Exit 0 for success, 1 for a miss, 2 for invalid inputs.

The key covers checkout inputs to the standard build scripts. A nonstandard
toolchain or build flags need a separate --cache directory. No network or
Rust toolchain is required.
"""
from __future__ import annotations

import argparse
import functools
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import tempfile
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCHEMA = "cmux-android-ffi-v1"
WORKSPACES = {"cmux-tui": "cmux-mobile-ffi", "cmux-next-ios/rust": "cmux-mobile-link-ffi"}
# Inputs outside the Cargo packages, including the NDK pins and cmux-motion/build.rs's input.
EXTRA = (
    ".github/workflows/cmux-mobile-ffi.yml",
    "cmux-next-android/scripts/build-shared-ffi.sh",
    "cmux-next-android/scripts/build-link-ffi.sh",
    "cmux-tui/crates/cmux-rd-core/include/cmux_screen_kit.h",
    "plans/cmux-next/spec-proposals/visuals/design-tokens.json",
)
LIBRARIES = {"ffi": "cmux_mobile_ffi", "link-ffi": "cmux_mobile_link_ffi"}
MACHINES = {"arm64-v8a": 183, "x86_64": 62}
BINDINGS = {
    "ffi/kotlin/com/cmuxterm/mobile/ffi/cmux_mobile_ffi.kt": "com.cmuxterm.mobile.ffi",
    "link-ffi/kotlin/uniffi/cmux_mobile_link_ffi/cmux_mobile_link_ffi.kt": "uniffi.cmux_mobile_link_ffi",
}
VERIFIER = "link-ffi/rustls-platform-verifier.aar"
FILES = (*BINDINGS, VERIFIER, *(
    f"{folder}/jni/{abi}/lib{lib}.so" for folder, lib in LIBRARIES.items() for abi in MACHINES
))


def digest(record: dict) -> str:
    return hashlib.sha256(json.dumps(record, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def file_hash(path: Path) -> str:
    if not path.is_file() or path.is_symlink():
        raise ValueError("Expected a regular file")
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def local(root: Path, path: Path) -> Path:
    """No symlink hops, absolute dependencies outside this worktree, or parent escapes."""
    normalized = Path(os.path.normpath(path))
    if not normalized.is_relative_to(root) or path.resolve() != normalized:
        raise ValueError("Path escapes its root or goes through a symlink")
    return normalized


def walk(directory: Path, exclude=()):
    excluded = {str(p) for p in exclude} if exclude else set()
    stack = [str(directory)]
    while stack:
        current = stack.pop()
        with os.scandir(current) as it:
            for entry in it:
                entry_path = entry.path
                if excluded and entry_path in excluded:
                    continue
                mode = entry.stat(follow_symlinks=False).st_mode
                if stat.S_ISLNK(mode):
                    raise ValueError("Unexpected symlink in source or generated files")
                if stat.S_ISDIR(mode):
                    stack.append(entry_path)
                elif stat.S_ISREG(mode):
                    yield Path(entry_path)
                else:
                    raise ValueError("Expected regular files")


def source_key(root: Path) -> str:
    """Hash the working tree, including uncommitted changes. No cargo metadata, Git IDs or mtimes."""
    files = {root / name for name in EXTRA}
    walked_files: set[Path] = set()
    pending = [root / ws / "crates" / package for ws, package in WORKSPACES.items()]

    @functools.cache
    def manifest(directory: Path) -> dict:
        path = local(root, directory / "Cargo.toml")
        files.add(path)
        return tomllib.loads(path.read_text(encoding="utf-8"))

    for ws in WORKSPACES:
        base = root / ws
        files.update((base / "Cargo.lock", base / "rust-toolchain.toml"))
        manifest(base)
        while base.is_relative_to(root):
            for name in (".cargo/config", ".cargo/config.toml", "rust-toolchain", "rust-toolchain.toml"):
                if (base / name).exists():
                    files.add(base / name)
            base = base.parent

    seen = set()
    while pending:
        crate = local(root, pending.pop())
        if crate in seen:
            continue
        seen.add(crate)
        doc = manifest(crate)
        # Follow inherited, renamed, optional, build and target dependencies from both
        # workspaces, including vendored patches. Test-only dependencies are not linked.
        owner = doc.get("package", {}).get("workspace")
        workspace = local(root, crate / owner) if owner else next(
            (d for d in (crate, *crate.parents) if d.is_relative_to(root) and
             (d / "Cargo.toml").exists() and "workspace" in manifest(d)), None
        )
        inherited = manifest(workspace) if workspace else {}
        for table in (doc, *doc.get("target", {}).values()):
            for field in ("dependencies", "build-dependencies", "build_dependencies"):
                for name, dep in table.get(field, {}).items():
                    base = crate
                    if isinstance(dep, dict) and dep.get("workspace"):
                        dep = inherited["workspace"]["dependencies"][name]
                        base = workspace
                    if isinstance(dep, dict) and "path" in dep:
                        pending.append(base / dep["path"])
        for table in (*inherited.get("patch", {}).values(), inherited.get("replace", {})):
            pending.extend(workspace / spec["path"] for spec in table.values()
                           if isinstance(spec, dict) and "path" in spec)
        # Cargo's output directory is at the package root. src/target/ may contain source.
        walked_files.update(walk(crate, {crate / name for name in (
            "target", ".git", "android/.gradle", "android/build", "swift/.build", "swift/build",
        )}))

    inputs = {
        path.relative_to(root).as_posix(): file_hash(local(root, path)) for path in files
    }
    for path in walked_files:
        if path in files:
            continue
        # `crate` was verified by `local(root, crate)` and `walk()` rejects every symlink
        # along its descent; `file_hash()` still opens with O_NOFOLLOW.
        inputs[path.relative_to(root).as_posix()] = file_hash(path)
    return digest({"schema": SCHEMA, "inputs": inputs})


def check_layout(folder: Path, cached: bool = False):
    """Never compile stale code alongside the cached bindings. Ignore unrelated ZIP downloads."""
    if folder.is_symlink():
        raise ValueError("Unexpected symlink at FFI root")
    if cached:
        if {p.relative_to(folder).as_posix() for p in walk(folder)} != {*FILES, "manifest.json"}:
            raise ValueError("Cache inventory mismatch")
        return
    for name in FILES:
        local(folder, folder / name)
    for lib in LIBRARIES:
        for sub in ("kotlin", "jni"):
            tree = folder / lib / sub
            if tree.exists() and any(p.relative_to(folder).as_posix() not in FILES for p in walk(tree)):
                raise ValueError("Unexpected generated inputs in Kotlin or JNI directory")


def inventory(root: Path, folder: Path, key: str, *, cached: bool = False) -> dict:
    check_layout(folder, cached)
    # Obtain the verifier pin from the same checked-in recipe that downloads it.
    recipe = (root / "cmux-next-android/scripts/build-link-ffi.sh").read_text()
    pin = re.search(r"'([a-f0-9]{64})  verifier\.aar\.tmp'", recipe)
    hashes = {}
    for name in FILES:
        path = folder / name
        if not path.is_file():
            raise ValueError(f"Missing generated output {name}")
        hashes[name] = file_hash(path)
        if name == VERIFIER:
            if not pin or hashes[name] != pin[1]:
                raise ValueError("Android verifier differs from the pinned AAR")
        elif name in BINDINGS:
            code = path.read_text(encoding="utf-8")
            if (f"package {BINDINGS[name]}" not in code.splitlines()
                    or f'componentName = "{path.stem}"' not in code):
                raise ValueError("Unexpected Kotlin package or native library")
        else:
            with path.open("rb") as stream:
                header = stream.read(64)
            if (len(header) != 64 or header[:7] != b"\x7fELF\x02\x01\x01" or header[16:18] != b"\x03\x00"
                    or int.from_bytes(header[18:20], "little") != MACHINES[path.parent.name]):
                raise ValueError("Wrong Android ELF type or architecture")
    return {"schema": SCHEMA, "key": key, "digest": digest(hashes), "files": hashes}


def provenance(value: str) -> str:
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,95}", value):
        raise ValueError("Provide a public build ID or commit, not a path or URL")
    return value


def verify(root: Path, entry: Path, key: str) -> dict:
    expected = inventory(root, entry, key, cached=True)
    manifest = entry / "manifest.json"
    if manifest.stat().st_size > 8192:
        raise ValueError("Oversized cache manifest")
    stored = json.loads(manifest.read_bytes())
    receipt = stored.pop("receipt", None) if isinstance(stored, dict) else None
    if not receipt or receipt != digest(stored):
        raise ValueError("Cache manifest checksum mismatch")
    if stored != {**expected, "provenance": provenance(stored.get("provenance"))}:
        raise ValueError("Cache digest, files or source key mismatch")
    return expected


def copy(source: Path, destination: Path, expected: str):
    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    shutil.copyfile(source, destination)
    if file_hash(destination) != expected:
        raise ValueError("File changed during transfer")


def seed(root: Path, outputs: Path, cache: Path, key: str, expected: str, build: str):
    if source_key(root) != key:
        raise ValueError("Source key differs from the supplied build")
    record = inventory(root, outputs, key)
    if record["digest"] != expected:
        raise ValueError("Outputs differ from the supplied build digest")
    build = provenance(build)
    entry = cache / key
    cache.mkdir(mode=0o700, parents=True, exist_ok=True)
    if entry.exists():
        if verify(root, entry, key) != record:
            raise ValueError("Different build already cached for these inputs")
        return
    # Atomic publication. Copy only the fixed inventory, never download folders or credentials.
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        staged = Path(tmp)
        for name, sha in record["files"].items():
            copy(outputs / name, staged / name, sha)
        manifest = {**record, "provenance": build}
        (staged / "manifest.json").write_text(json.dumps({**manifest, "receipt": digest(manifest)}, sort_keys=True))
        staged.rename(entry)


def restore(root: Path, outputs: Path, cache: Path, key: str) -> bool:
    entry = cache / key
    if not entry.exists():
        return False
    record = verify(root, entry, key)
    check_layout(outputs)
    missing = []
    for name, sha in record["files"].items():
        dest = outputs / name
        if not dest.exists():
            missing.append(name)
        elif file_hash(dest) != sha:
            raise ValueError("Different local FFI outputs present. Set them aside before restoring.")
    if missing:
        outputs.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=outputs) as tmp:
            for name in missing:
                copy(entry / name, Path(tmp) / name, record["files"][name])
            for name in missing:
                dest = outputs / name
                dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                # Atomic creation, no overwrite or hard link back to the shared cache.
                os.link(Path(tmp) / name, dest)
    return True


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=ROOT, type=Path, help="Repository root")
    parser.add_argument("--cache", default=Path.home() / ".cache/cmux-android/ffi", type=Path)
    actions = parser.add_subparsers(dest="action")
    actions.add_parser("key", help="Hash source inputs without inspecting generated outputs")
    actions.add_parser("inspect", help="Hash generated outputs without trusting or caching them")
    actions.add_parser("restore", help="Verify local outputs against the cache and restore missing files")
    store = actions.add_parser("seed", help="Cache explicitly verified outputs from this checkout")
    store.add_argument("--key", required=True)
    store.add_argument("--digest", required=True)
    store.add_argument("--provenance", required=True)
    args = parser.parse_args(argv)
    try:
        root = args.root.resolve()
        if args.action == "key":
            print(source_key(root))
            return 0
        outputs = local(root, root / "cmux-next-android/.generated")
        if args.action == "inspect":
            print(json.dumps(inventory(root, outputs, source_key(root)), indent=2))
            return 0
        if args.cache.is_symlink():
            raise ValueError("Unexpected cache symlink")
        cache = args.cache.resolve()
        if cache.exists() and (cache.stat().st_uid != os.geteuid() or cache.stat().st_mode & 0o022):
            raise ValueError("Use a private, locally owned cache")
        if args.action == "seed":
            seed(root, outputs, cache, args.key, args.digest, args.provenance)
            print(f"Seeded Android FFI {args.key}")
        else:
            key = source_key(root)
            if restore(root, outputs, cache, key):
                print(f"Verified Android FFI {key}")
            else:
                print(f"No Android FFI cache entry for {key}. See cmux-next-android/FFI.md.", file=sys.stderr)
                return 1
        return 0
    except (OSError, ValueError, RuntimeError, KeyError, TypeError, AttributeError) as error:
        # No command arguments, manifest contents, config values or source data in diagnostics.
        message = str(error) if type(error) is ValueError else type(error).__name__
        print(f"Android FFI verification failed. {message}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
