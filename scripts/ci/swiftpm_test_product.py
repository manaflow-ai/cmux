#!/usr/bin/env python3
"""Seal and restore a private, exact-run SwiftPM test scratch directory.

This is a transport helper, not a cross-revision build cache. A miss never
replaces an existing scratch directory (including a warm .build symlink).
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import gzip
import hashlib
import io
import json
import os
import platform
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path, PurePosixPath

# Reuse the existing bounded streaming reader/header parser. These imports
# have no network effects; they and their dependencies use the standard library.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from reuse_app_host_products import BoundedReader, BoundedTarInfo  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

SCHEMA = "cmux-next-swiftpm-test-product/v1"
MAX_ARCHIVE = 4 * 1024**3
MAX_EXPANDED = 16 * 1024**3
MAX_FILES = 100_000
MAX_MANIFEST = 64 * 1024**2
PACKAGE_ROOT = "Packages/macOS/CmuxNext"
# Includes local macOS/iOS packages and their transitive package dependencies.
# Start conservatively; narrowing this closure needs measured misses/proof.
INPUT_ROOTS = ("Packages",)
# RFD 0284 ci-stable overlays modify only scripts/ci/ and tests/; they are never
# SwiftPM package inputs and must not invalidate exact-source product identity.
OVERLAY_ROOTS = ("scripts/ci", "tests")
ENV_KEYS = ("DEVELOPER_DIR", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET",
            "SWIFT_EXEC", "CC", "CXX", "SWIFTFLAGS", "CFLAGS", "CXXFLAGS", "LDFLAGS",
            "TOOLCHAINS", "SWIFTPM_CUSTOM_LIBS_DIR", "SWIFTPM_CUSTOM_BIN_DIR")
PAYLOAD_SHAPE = "private-swiftpm-scratch-no-vcs/v1"


class Miss(ValueError):
    pass


def digest_file(path):
    with Path(path).open("rb") as stream:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(stream, "sha256").hexdigest()
        h = hashlib.sha256()
        buf = bytearray(256 * 1024)
        view = memoryview(buf)
        while True:
            n = stream.readinto(buf)
            if not n:
                break
            h.update(view[:n])
        return h.hexdigest()


def canonical(path):
    return str(Path(path).resolve())


def checked_name(name):
    p = PurePosixPath(name)
    if not name or p.is_absolute() or ".." in p.parts or str(p) != name or "\x00" in name:
        raise Miss("unsafe product path")
    return p


def checked_link(name, target):
    if not target or PurePosixPath(target).is_absolute() or "\x00" in target:
        raise Miss("external product symlink")
    parts = list(PurePosixPath(name).parent.parts)
    for part in PurePosixPath(target).parts:
        if part == "..":
            if not parts:
                raise Miss("escaping product symlink")
            parts.pop()
        elif part != ".":
            parts.append(part)
    return "/".join(parts)


def entries(root, excluded=(), excluded_roots=()):
    """Walk without following symlinks using single-pass os.scandir; retain modes needed by test executables."""
    root = Path(root)
    if not root.is_dir():
        raise Miss("missing input directory: " + str(root))
    excluded_set = frozenset(excluded)
    excluded_roots_set = frozenset(excluded_roots)
    found = []
    stack = [(os.fspath(root), "", True)]
    while stack:
        base, rel_prefix, is_root = stack.pop()
        with os.scandir(base) as it:
            for entry in it:
                name = entry.name
                if name in excluded_set:
                    continue
                info = entry.stat(follow_symlinks=False)
                mode = info.st_mode
                is_dir = stat.S_ISDIR(mode)
                if is_dir and is_root and name in excluded_roots_set:
                    continue
                rel = f"{rel_prefix}/{name}" if rel_prefix else name
                checked_name(rel)
                item = {"path": rel, "mode": stat.S_IMODE(mode) & 0o777}
                if stat.S_ISLNK(mode):
                    target = os.readlink(entry.path)
                    checked_link(rel, target)
                    item.update(kind="symlink", target=target)
                elif is_dir:
                    item.update(kind="directory")
                    stack.append((entry.path, rel, False))
                elif stat.S_ISREG(mode):
                    item.update(kind="file", size=info.st_size)
                else:
                    raise Miss("unsupported product entry: " + rel)
                found.append(item)
                if len(found) > MAX_FILES:
                    raise Miss("too many product entries")
    return sorted(found, key=lambda item: item["path"])


def check_links(items):
    seen = {item["path"] for item in items}
    links = {item["path"]: item["target"] for item in items if item["kind"] == "symlink"}
    for item in items:
        parents = PurePosixPath(item["path"]).parents
        if any(str(parent) in links for parent in parents):
            raise Miss("product member has a symlink parent")
    for name, link in links.items():
        resolved = checked_link(name, link)
        for _ in range(100):
            parts = PurePosixPath(resolved).parts
            prefix = next(("/".join(parts[:i]) for i in range(1, len(parts) + 1) if "/".join(parts[:i]) in links), None)
            if prefix is None:
                break
            suffix = parts[len(PurePosixPath(prefix).parts):]
            resolved = "/".join((checked_link(prefix, links[prefix]), *suffix))
        else:
            raise Miss("cyclic product symlink")
        if resolved not in seen:
            raise Miss("unresolved product symlink")


def _is_overlay_path(rel):
    if not rel or rel.startswith("/") or ".." in PurePosixPath(rel).parts:
        return False
    return any(rel == root or rel.startswith(root + "/") for root in OVERLAY_ROOTS)


def _non_overlay_dirty_paths(raw):
    """Return tracked dirty paths from `git status --porcelain -z --untracked-files=no` outside OVERLAY_ROOTS."""
    if not raw:
        return []
    dirty = []
    tokens = raw.split("\x00")
    idx = 0
    while idx < len(tokens):
        rec = tokens[idx]
        idx += 1
        if not rec:
            continue
        if len(rec) < 4 or rec[2] != " ":
            dirty.append(rec)
            continue
        xy, path = rec[:2], rec[3:]
        paths = [path]
        if "R" in xy or "C" in xy:
            if idx >= len(tokens) or not tokens[idx]:
                dirty.append(path or rec)
                continue
            paths.append(tokens[idx])
            idx += 1
        for p in paths:
            if not _is_overlay_path(p):
                dirty.append(p)
    return dirty


def _digest_item(pair):
    root_str, rel = pair
    return digest_file(os.path.join(root_str, rel))


def input_digest(root):
    # Includes ignored generated web/resources, not merely the Git tree. Nested
    # SwiftPM scratch directories are outputs, never source inputs.
    items = entries(root, excluded=(".build", ".git"))
    file_items = [item for item in items if item["kind"] == "file"]
    root_str = os.fspath(root)
    if len(file_items) >= 32:
        workers = min(8, os.cpu_count() or 4)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            digests = list(pool.map(_digest_item, ((root_str, item["path"]) for item in file_items)))
        for item, dig in zip(file_items, digests):
            item["sha256"] = dig
    else:
        for item in file_items:
            item["sha256"] = digest_file(os.path.join(root_str, item["path"]))
    return hashlib.sha256(json.dumps(items, sort_keys=True).encode()).hexdigest()


def identity(checkout, scratch, run_id, run_attempt, configuration, flags):
    checkout = Path(checkout).resolve()
    def read_raw(*argv):
        return run_bounded(argv, cwd=checkout, text=True, timeout=60, stdout=subprocess.PIPE, check=True).stdout
    def read(*argv):
        return read_raw(*argv).strip()
    if _non_overlay_dirty_paths(read_raw("git", "status", "--porcelain", "-z", "--untracked-files=no")):
        raise Miss("test products require a clean exact source revision")
    swift_path = shutil.which("swift")
    if not swift_path:
        raise Miss("Swift executable is unavailable")
    env_dev = os.environ.get("DEVELOPER_DIR")
    with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 4)) as pool:
        rev_fut = pool.submit(read, "git", "rev-parse", "HEAD", "HEAD^{tree}")
        repo_fut = pool.submit(read, "git", "remote", "get-url", "origin")
        xcode_fut = pool.submit(read, "xcodebuild", "-version")
        dev_fut = None if env_dev else pool.submit(read, "xcode-select", "-p")
        swift_fut = pool.submit(read, swift_path, "--version")
        sdk_fut = pool.submit(read, "xcrun", "--sdk", "macosx", "--show-sdk-path")
        sdk_ver_fut = pool.submit(read, "xcrun", "--sdk", "macosx", "--show-sdk-version")
        input_futs = {name: pool.submit(input_digest, checkout / name) for name in INPUT_ROOTS}
        revs = rev_fut.result().splitlines()
        if len(revs) != 2:
            raise Miss("source identity is not a clean exact commit")
        revision, tree = revs[0].strip(), revs[1].strip()
        repository = repo_fut.result()
        xcode = xcode_fut.result()
        developer = canonical(env_dev or dev_fut.result())
        swift_version = swift_fut.result()
        sdk = sdk_fut.result()
        sdk_version = sdk_ver_fut.result()
        inputs = {name: fut.result() for name, fut in input_futs.items()}
    value = {
        "schema": SCHEMA, "run_id": str(run_id), "run_attempt": str(run_attempt),
        "revision": revision,
        "tree": tree, "dirty": False,
        "repository": repository,
        "checkout": str(checkout), "scratch": canonical(scratch),
        "xcode": xcode,
        "developer": developer,
        "swift": swift_version,
        "swift_path": canonical(swift_path),
        "sdk": sdk,
        "sdk_version": sdk_version,
        "architecture": platform.machine(), "configuration": configuration,
        "flags": flags, "environment": {k: os.environ.get(k, "") for k in ENV_KEYS},
        "inputs": inputs,
    }
    validate_identity(value)
    return value


def validate_identity(value):
    required = {"schema", "run_id", "run_attempt", "revision", "tree", "dirty",
                "checkout", "scratch", "xcode", "swift", "swift_path", "sdk",
                "sdk_version", "architecture", "configuration", "flags", "environment", "inputs", "repository", "developer"}
    if not isinstance(value, dict) or set(value) != required or value["schema"] != SCHEMA:
        raise Miss("incomplete product identity")
    if value["dirty"] is not False or any(not isinstance(value[k], str) or not re.fullmatch(r"[0-9a-f]{40}", value[k]) for k in ("revision", "tree")):
        raise Miss("source identity is not a clean exact commit")
    for key in ("checkout", "scratch", "swift_path", "sdk", "developer"):
        if not isinstance(value[key], str) or not Path(value[key]).is_absolute() or os.path.normpath(value[key]) != value[key]:
            raise Miss("identity path must be absolute: " + key)
    for key in ("run_id", "run_attempt", "xcode", "swift", "sdk_version", "architecture", "configuration", "repository"):
        if not isinstance(value[key], str) or not value[key]:
            raise Miss("missing identity field: " + key)
    if re.search(r"https?://[^/]*@", value["repository"]):
        raise Miss("credential-bearing source URL is unsupported")
    if not isinstance(value["flags"], list) or not all(isinstance(s, str) for s in value["flags"]):
        raise Miss("flags must be an exact argument vector")
    if value["configuration"] not in ("debug", "release"):
        raise Miss("unsupported build configuration")
    if not isinstance(value["environment"], dict) or set(value["environment"]) != set(ENV_KEYS) or not all(isinstance(v, str) for v in value["environment"].values()):
        raise Miss("incomplete build environment")
    if not isinstance(value["inputs"], dict) or set(value["inputs"]) != set(INPUT_ROOTS) or not all(isinstance(v, str) and re.fullmatch(r"[0-9a-f]{64}", v) for v in value["inputs"].values()):
        raise Miss("missing materialized package input hashes")
    # Keep the first transport contract to the stock test build. Custom search
    # paths/toolchains/linker arguments can depend on files outside this snapshot.
    allowed = {"--build-tests": None, "-c": {value["configuration"]},
               "--configuration": {value["configuration"]},
               "--scratch-path": {value["scratch"]},
               "--package-path": {str(Path(value["checkout"]) / PACKAGE_ROOT)},
               "-debug-info-format": {"none", "dwarf"}}
    flags = iter(value["flags"])
    for flag in flags:
        if flag in ("--jobs", "-j"):
            if not re.fullmatch(r"[1-9][0-9]*", next(flags, "")):
                raise Miss("invalid job count")
        elif flag not in allowed or (allowed[flag] is not None and next(flags, "") not in allowed[flag]):
            raise Miss("unsupported test build flag: " + flag)
    if any(value["environment"][k] for k in ENV_KEYS if k not in ("DEVELOPER_DIR", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET")):
        raise Miss("custom compiler/linker environment is unsupported")


def verify_source(expected):
    """Do not let an old identity file hide a changed checkout or overlay."""
    def read_raw(*args):
        try:
            return run_bounded(["git", *args], cwd=expected["checkout"], text=True, stderr=subprocess.PIPE, timeout=60, stdout=subprocess.PIPE, check=True).stdout
        except (OSError, subprocess.SubprocessError) as error:
            raise Miss("source context unavailable") from error
    with ThreadPoolExecutor(max_workers=3 + len(INPUT_ROOTS)) as pool:
        status_fut = pool.submit(read_raw, "status", "--porcelain", "-z", "--untracked-files=no")
        rev_fut = pool.submit(read_raw, "rev-parse", "HEAD", "HEAD^{tree}")
        repo_fut = pool.submit(read_raw, "remote", "get-url", "origin")
        input_futs = {
            name: pool.submit(input_digest, Path(expected["checkout"]) / name)
            for name in INPUT_ROOTS
        }
        status_raw = status_fut.result()
        revs = rev_fut.result().strip().splitlines()
        repository = repo_fut.result().strip()
        if len(revs) != 2:
            raise Miss("source revision/context changed")
        current = {"revision": revs[0].strip(), "tree": revs[1].strip(), "repository": repository}
        if _non_overlay_dirty_paths(status_raw) or any(current[k] != expected[k] for k in current):
            raise Miss("source revision/context changed")
        current_inputs = {name: fut.result() for name, fut in input_futs.items()}
    if current_inputs != expected["inputs"]:
        raise Miss("materialized package inputs changed")


def require_test_bundle(items):
    bundles = [item["path"] for item in items if item["kind"] == "directory" and item["path"].endswith(".xctest")]
    if not bundles or any(not any(item["kind"] == "file" and item["mode"] & 0o111 and item["path"].startswith(bundle + "/Contents/MacOS/") for item in items) for bundle in bundles):
        raise Miss("scratch directory contains no built test executable or a partial test bundle")


class HashingReader:
    def __init__(self, source):
        self.source, self.hash = source, hashlib.sha256()

    def read(self, size=-1):
        chunk = self.source.read(size)
        self.hash.update(chunk)
        return chunk


class HashingWriter:
    def __init__(self, target):
        self.target, self.hash, self.size = target, hashlib.sha256(), 0

    def write(self, data):
        written = self.target.write(data)
        if written:
            self.hash.update(memoryview(data)[:written])
            self.size += written
        return written

    def flush(self):
        self.target.flush()

    def tell(self):
        return self.size


def seal(scratch, archive, expected):
    validate_identity(expected)
    verify_source(expected)
    root, archive = Path(scratch).resolve(), Path(archive)
    if str(root) != expected["scratch"]:
        raise Miss("scratch path mismatch")
    if archive.resolve().is_relative_to(root):
        raise Miss("archive cannot be inside the scratch directory")
    # Git repositories/configs and download caches are not test products. Keep
    # resolved source checkouts, binary artifacts and SwiftPM graph metadata for
    # the hosted --skip-build compatibility probe, without their VCS internals.
    items = entries(root, excluded=(".git",), excluded_roots=("repositories", "downloads"))
    check_links(items)
    require_test_bundle(items)
    if sum(item.get("size", 0) for item in items) > MAX_EXPANDED:
        raise Miss("product expansion limit exceeded")
    # Build the immutable archive beside its destination; publish only after
    # closing it. Stream through gzip level 1 + HashingWriter so we avoid
    # single-threaded level-9 compression and eliminate a second multi-GiB
    # disk pass to hash the archive.
    with tempfile.TemporaryDirectory(prefix=".swiftpm-seal-", dir=archive.parent) as temporary:
        output = Path(temporary) / "product.tar.gz"
        with output.open("wb") as raw_out:
            writer = HashingWriter(raw_out)
            with gzip.GzipFile(filename="", fileobj=writer, mode="wb", compresslevel=1) as gz:
                with tarfile.open(fileobj=gz, mode="w|", format=tarfile.PAX_FORMAT) as tar:
                    for item in items:
                        info = tarfile.TarInfo("scratch/" + item["path"])
                        info.mode = item["mode"]
                        if item["kind"] == "directory":
                            info.type = tarfile.DIRTYPE
                            tar.addfile(info)
                        elif item["kind"] == "symlink":
                            info.type, info.linkname = tarfile.SYMTYPE, item["target"]
                            raw = item["target"].encode()
                            item.update(size=len(raw), sha256=hashlib.sha256(raw).hexdigest())
                            tar.addfile(info)
                        else:
                            info.size = item["size"]
                            with os.fdopen(os.open(root / item["path"], os.O_RDONLY | os.O_NOFOLLOW), "rb") as source:
                                reader = HashingReader(source)
                                tar.addfile(info, reader)
                                if source.read(1):
                                    raise Miss("build output changed during sealing")
                            item["sha256"] = reader.hash.hexdigest()
                    manifest = json.dumps({"shape": PAYLOAD_SHAPE, "identity": expected, "entries": items}, sort_keys=True).encode()
                    if len(manifest) > MAX_MANIFEST:
                        raise Miss("manifest size limit exceeded")
                    info = tarfile.TarInfo("manifest.json")
                    info.size = len(manifest)
                    tar.addfile(info, io.BytesIO(manifest))
        archive_bytes = writer.size
        archive_sha256 = writer.hash.hexdigest()
        if archive_bytes > MAX_ARCHIVE:
            raise Miss("archive size limit exceeded")
        verify_source(expected)
        # Do not overwrite another producer's immutable publication.
        os.link(output, archive)
    return {"outcome": "sealed", "sha256": archive_sha256,
            "bytes": archive_bytes, "entries": len(items)}


def inspect(archive, expected, sha256, staging=None):
    if staging is None:
        with tempfile.TemporaryDirectory(prefix="swiftpm-validate-") as temporary:
            return inspect(archive, expected, sha256, Path(temporary))
    validate_identity(expected)
    verify_source(expected)
    archive = Path(archive)
    if archive.stat().st_size > MAX_ARCHIVE or not re.fullmatch(r"[0-9a-f]{64}", sha256):
        raise Miss("invalid archive size or digest")
    if digest_file(archive) != sha256:
        raise Miss("archive digest mismatch")
    actual, seen, links, manifest, expanded = [], set(), [], None, 0
    with gzip.open(archive, "rb") as gz:
        with tarfile.open(fileobj=BoundedReader(gz, MAX_EXPANDED + MAX_MANIFEST + MAX_FILES * 2048), mode="r|", tarinfo=BoundedTarInfo) as tar:
            for member in tar:
                if manifest is not None or len(seen) > MAX_FILES:
                    raise Miss("unexpected member after manifest or too many entries")
                if member.name == "manifest.json":
                    if not member.isfile() or member.size > MAX_MANIFEST:
                        raise Miss("invalid product manifest")
                    manifest = json.load(tar.extractfile(member))
                    continue
                if member.size < 0:
                    raise Miss("negative product member size")
                if not member.name.startswith("scratch/"):
                    raise Miss("unscoped product path")
                name = member.name[len("scratch/"):]
                parts = checked_name(name).parts
                if ".git" in parts or parts[0] in ("repositories", "downloads"):
                    raise Miss("VCS or download cache is not a test product")
                if name in seen:
                    raise Miss("duplicate product path")
                seen.add(name)
                if member.mode & ~0o777:
                    raise Miss("unsafe product mode")
                item = {"path": name, "mode": member.mode}
                target = Path(staging) / name if staging else None
                if member.isdir():
                    item.update(kind="directory")
                    if target:
                        target.mkdir(parents=True, exist_ok=True)
                elif member.issym():
                    checked_link(name, member.linkname)
                    raw = member.linkname.encode()
                    item.update(kind="symlink", target=member.linkname, size=len(raw), sha256=hashlib.sha256(raw).hexdigest())
                    links.append((name, member.linkname))
                elif member.isfile():
                    expanded += member.size
                    if member.size > 4 * 1024**3 or expanded > MAX_EXPANDED:
                        raise Miss("product expansion limit exceeded")
                    item.update(kind="file", size=member.size)
                    h = hashlib.sha256()
                    if target:
                        target.parent.mkdir(parents=True, exist_ok=True)
                    with tar.extractfile(member) as source:
                        output = target.open("xb") if target else None
                        try:
                            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                                h.update(chunk)
                                if output:
                                    output.write(chunk)
                        finally:
                            if output:
                                output.close()
                    item["sha256"] = h.hexdigest()
                else:
                    raise Miss("unsupported product entry")
                actual.append(item)
    if not isinstance(manifest, dict) or set(manifest) != {"shape", "identity", "entries"} or manifest["shape"] != PAYLOAD_SHAPE or manifest["identity"] != expected:
        raise Miss("product identity mismatch or missing manifest")
    if manifest["entries"] != sorted(actual, key=lambda item: item["path"]):
        raise Miss("product contents mismatch")
    require_test_bundle(actual)
    # Resolve framework chains against the archive index, never the host.
    check_links(actual)
    verify_source(expected)
    if staging:
        for name, link in links:
            target = Path(staging) / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.symlink_to(link)
        for item in reversed(actual):
            if item["kind"] != "symlink":
                (Path(staging) / item["path"]).chmod(item["mode"])
    return {"outcome": "validated", "sha256": sha256, "entries": len(actual), "expanded_bytes": expanded}


def restore(archive, expected, sha256, destination):
    validate_identity(expected)
    destination = Path(destination)
    # Reject existing dirs, dangling links and aliases before creating staging.
    if str(destination.absolute()) != expected["scratch"] or canonical(destination.parent) != str(destination.parent.absolute()):
        raise Miss("restore scratch path mismatch")
    if os.path.lexists(destination):
        raise Miss("restore destination already exists")
    with tempfile.TemporaryDirectory(prefix=".swiftpm-restore-", dir=destination.parent) as temporary:
        staged = Path(temporary) / "scratch"
        staged.mkdir()
        receipt = inspect(archive, expected, sha256, staged)
        # mkdir is the exclusive claim. Another consumer cannot acquire this
        # destination after our precheck, even on runners sharing one host.
        destination.mkdir()
        try:
            staged.rename(destination)
        except BaseException:
            try:
                destination.rmdir()  # Never delete another process's contents.
            except OSError:
                pass
            raise
    return dict(receipt, outcome="restored", scratch=str(destination))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("identity", "seal", "validate", "restore"))
    parser.add_argument("--identity", type=Path)
    parser.add_argument("--checkout", type=Path, default=Path.cwd())
    parser.add_argument("--scratch", type=Path, required=True)
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--sha256")
    parser.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID"))
    parser.add_argument("--run-attempt", default=os.environ.get("GITHUB_RUN_ATTEMPT"))
    parser.add_argument("--configuration", choices=("debug", "release"), default="debug")
    parser.add_argument("--flags-json", default="[]")
    args = parser.parse_args(argv)
    try:
        if args.operation == "identity":
            if not args.run_id or not args.run_attempt:
                raise Miss("run identity is required")
            result = identity(args.checkout, args.scratch, args.run_id, args.run_attempt, args.configuration, json.loads(args.flags_json))
        else:
            if args.identity is None or args.archive is None:
                raise Miss("identity and archive are required")
            expected = json.loads(args.identity.read_text())
            if args.operation == "seal":
                result = seal(args.scratch, args.archive, expected)
            elif args.operation == "validate":
                result = inspect(args.archive, expected, args.sha256 or "")
            else:
                result = restore(args.archive, expected, args.sha256 or "", args.scratch)
        print(json.dumps(result, sort_keys=True))
        return 0
    except (ValueError, OSError, tarfile.TarError, EOFError, subprocess.SubprocessError) as error:
        print(json.dumps({"outcome": "miss", "reason": str(error)}))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
