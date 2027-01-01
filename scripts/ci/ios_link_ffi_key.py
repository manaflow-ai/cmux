#!/usr/bin/env python3
"""Cache key for CmuxMobileLinkFFI.xcframework: the git tree ids of every input its build reads.

cmux-next-ios/rust/scripts/build-xcframework.sh builds the cmux-mobile-link-ffi library for the iOS and simulator
slices, generates its Swift bindings, and typechecks them. What it reads, and so what the key names:

- every local package the library compiles: cmux-mobile-link-ffi and its path dependencies, which reach into
  cmux-tui/crates and cmux-tui/vendor, followed transitively through each Cargo.toml (normal, build and target
  dependencies, a `workspace = true` dependency by its name in the workspace's `[workspace.dependencies]`, and the
  workspace's `[patch]`); dev-dependencies are not built and stay out, and so do a workspace's other members;
- the building workspace's (cmux-tui, RFD 0240) Cargo.toml, Cargo.lock and .cargo/config.toml, and every other
  root's Cargo.toml (inherited fields), as files, not a root's whole tree;
- the pinned Rust toolchain (cmux-tui/rust-toolchain.toml), the build script itself, and the checked-in bindings
  (the workflow's drift check compares the generated ones with them, so a hit means that check passed too).

The selected Xcode is not in the tree; the workflow adds its version to the key. Every id comes from git objects at
REF (default HEAD), never the working tree, so a sparse checkout, the cargo cache's restored target/ or a build's
leftovers never change the key. A path the walk cannot read fails the key (exit 1): the workflow then builds.

  python3 scripts/ci/ios_link_ffi_key.py [--ref REF] [--list]
"""
from __future__ import annotations

import argparse
import hashlib
import posixpath
import subprocess
import sys

try:
    import tomllib  # 3.11+; the workflow's step falls back to a build when it is missing
except ModuleNotFoundError:
    tomllib = None

FFI = "cmux-next-ios/rust/crates/cmux-mobile-link-ffi"
FIXED = (
    "cmux-tui/rust-toolchain.toml",
    "cmux-next-ios/rust/scripts/build-xcframework.sh",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift",
)
BUILT_TABLES = ("dependencies", "build-dependencies")
_GIT_OBJ_TYPES = (b"blob", b"tree", b"commit", b"tag")


# The repository git reads; None is the current directory. ios_internal_builder.py sets it for its --repo.
REPO: str | None = None


def git(ref: str, *args: str) -> str:
    where = ["-C", REPO] if REPO else []
    return subprocess.run(["git", *where, *args], check=True, capture_output=True, text=True).stdout


class _GitCatBatch:
    """Single persistent `git cat-file --batch` reader for Cargo.toml closure traversal."""

    def __init__(self) -> None:
        where = ["-C", REPO] if REPO else []
        self._proc = subprocess.Popen(
            ["git", *where, "cat-file", "--batch"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )

    def __enter__(self) -> "_GitCatBatch":
        return self

    def __exit__(self, *_exc: object) -> None:
        self.close()

    def close(self) -> None:
        proc = self._proc
        if proc is None:
            return
        self._proc = None
        try:
            if proc.stdin is not None:
                proc.stdin.close()
        except OSError:
            pass
        try:
            if proc.stdout is not None:
                proc.stdout.close()
        except OSError:
            pass
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()

    def read_blob(self, spec: str) -> bytes | None:
        proc = self._proc
        if proc is None or proc.stdin is None or proc.stdout is None:
            return None
        try:
            proc.stdin.write((spec + "\n").encode("utf-8"))
            proc.stdin.flush()
            header = proc.stdout.readline()
        except OSError:
            return None
        if not header:
            return None
        parts = header.rstrip(b"\r\n").split(b" ")
        if len(parts) == 3 and parts[1] in _GIT_OBJ_TYPES and parts[2].isdigit():
            size = int(parts[2])
            need = size + 1
            chunks = bytearray()
            while len(chunks) < need:
                chunk = proc.stdout.read(need - len(chunks))
                if not chunk:
                    return None
                chunks.extend(chunk)
            if parts[1] == b"blob":
                return bytes(chunks[:size])
            return None
        return None


def _object_ids_batch(ref: str, paths: list[str]) -> dict[str, str | None]:
    """Resolve `<ref>:<path>` object IDs in one `git cat-file --batch-check` call."""
    unique = list(dict.fromkeys(paths))
    if not unique:
        return {}
    batch_paths = [p for p in unique if "\n" not in p and "\r" not in p]
    result: dict[str, str | None] = {}
    if batch_paths:
        where = ["-C", REPO] if REPO else []
        payload = "".join(f"{ref}:{p}\n" for p in batch_paths).encode("utf-8")
        proc = subprocess.run(
            ["git", *where, "cat-file", "--batch-check"],
            input=payload,
            capture_output=True,
        )
        if proc.returncode == 0:
            lines = proc.stdout.splitlines()
            if len(lines) == len(batch_paths):
                for p, line in zip(batch_paths, lines):
                    parts = line.split(b" ")
                    if len(parts) == 3 and parts[1] in _GIT_OBJ_TYPES and parts[2].isdigit():
                        result[p] = parts[0].decode("ascii")
                    else:
                        result[p] = None
    for p in unique:
        if p not in result:
            try:
                result[p] = object_id(ref, p)
            except subprocess.CalledProcessError:
                result[p] = None
    return result


def object_id(ref: str, path: str) -> str:
    return git(ref, "rev-parse", f"{ref}:{path}").strip()


def manifest(ref: str, directory: str) -> dict | None:
    try:
        text = git(ref, "show", f"{ref}:{directory}/Cargo.toml")
    except subprocess.CalledProcessError:
        return None
    return tomllib.loads(text)


def dep_tables(doc: dict) -> list[dict]:
    """The dependency tables a library build reads: normal, build, per-target, and [patch.*]."""
    tables = [doc.get(name) or {} for name in BUILT_TABLES]
    for target in (doc.get("target") or {}).values():
        tables += [(target or {}).get(name) or {} for name in BUILT_TABLES]
    tables += list((doc.get("patch") or {}).values())
    return tables


def _manifest_cached(
    ref: str,
    directory: str,
    batch: _GitCatBatch | None,
    cache: dict[str, dict | None],
) -> dict | None:
    if directory in cache:
        return cache[directory]
    spec = f"{ref}:{directory}/Cargo.toml"
    if batch is not None and "\n" not in spec and "\r" not in spec:
        raw = batch.read_blob(spec)
        doc = tomllib.loads(raw.decode("utf-8")) if raw is not None else None
    else:
        doc = manifest(ref, directory)
    cache[directory] = doc
    return doc


def _workspace_root_cached(
    ref: str,
    directory: str,
    batch: _GitCatBatch | None,
    manifest_cache: dict[str, dict | None],
    root_cache: dict[str, str | None],
) -> str | None:
    if directory in root_cache:
        return root_cache[directory]
    own = _manifest_cached(ref, directory, batch, manifest_cache)
    named = ((own or {}).get("package") or {}).get("workspace")
    if isinstance(named, str):
        resolved = posixpath.normpath(posixpath.join(directory, named))
        root_cache[directory] = resolved
        return resolved
    here = directory
    found: str | None = None
    while True:
        doc = _manifest_cached(ref, here, batch, manifest_cache)
        if doc is not None and "workspace" in doc:
            found = here
            break
        if here in ("", "."):
            break
        here = posixpath.dirname(here)
    root_cache[directory] = found
    return found


def workspace_root(ref: str, directory: str) -> str | None:
    """The workspace root of DIRECTORY: the one its [package] names, else the nearest directory above whose Cargo.toml has a [workspace] table."""
    here = directory
    own = manifest(ref, directory)
    named = ((own or {}).get("package") or {}).get("workspace")
    if isinstance(named, str):
        # `workspace = "DIR"` in [package]: the phone crates are members of cmux-tui's workspace (RFD 0240).
        return posixpath.normpath(posixpath.join(directory, named))
    while True:
        doc = manifest(ref, here)
        if doc is not None and "workspace" in doc:
            return here
        if here in ("", "."):
            return None
        here = posixpath.dirname(here)


def _closure_with_state(
    ref: str,
    batch: _GitCatBatch | None,
    manifest_cache: dict[str, dict | None],
    root_cache: dict[str, str | None],
) -> tuple[list[str], list[str]]:
    packages: set[str] = set()
    roots: set[str] = set()
    todo = [FFI]
    use_cached = batch is not None or (
        git is _DEFAULT_GIT and manifest is _DEFAULT_MANIFEST and workspace_root is _DEFAULT_WORKSPACE_ROOT
    )
    while todo:
        directory = posixpath.normpath(todo.pop())
        if directory in packages:
            continue
        doc = _manifest_cached(ref, directory, batch, manifest_cache) if use_cached else manifest(ref, directory)
        if doc is None:
            raise SystemExit(f"ios_link_ffi_key: no Cargo.toml at {ref}:{directory}")
        packages.add(directory)
        if use_cached:
            root = _workspace_root_cached(ref, directory, batch, manifest_cache, root_cache)
            root_doc = _manifest_cached(ref, root, batch, manifest_cache) if root is not None else None
        else:
            root = workspace_root(ref, directory)
            root_doc = manifest(ref, root) if root is not None else None
        tables = dep_tables(doc)
        if root is not None and root not in roots:
            roots.add(root)
            for patch in ((root_doc or {}).get("patch") or {}).values():
                todo += [posixpath.join(root, spec["path"]) for spec in (patch or {}).values()
                         if isinstance(spec, dict) and isinstance(spec.get("path"), str)]
        inherited = ((root_doc or {}).get("workspace") or {}).get("dependencies") or {}
        for table in tables:
            for name, spec in table.items():
                if not isinstance(spec, dict):
                    continue
                if isinstance(spec.get("path"), str):
                    todo.append(posixpath.join(directory, spec["path"]))
                elif spec.get("workspace") is True:
                    base = inherited.get(name)
                    if isinstance(base, dict) and isinstance(base.get("path"), str):
                        todo.append(posixpath.join(root, base["path"]))
    return sorted(packages), sorted(roots)


def closure(ref: str) -> tuple[list[str], list[str]]:
    """(every local package directory the library build compiles, every workspace root those packages sit in),
    repo-relative and sorted. A workspace root contributes its manifest and Cargo.lock, not its other members."""
    manifest_cache: dict[str, dict | None] = {}
    root_cache: dict[str, str | None] = {}
    if git is _DEFAULT_GIT and manifest is _DEFAULT_MANIFEST and workspace_root is _DEFAULT_WORKSPACE_ROOT:
        with _GitCatBatch() as batch:
            return _closure_with_state(ref, batch, manifest_cache, root_cache)
    return _closure_with_state(ref, None, manifest_cache, root_cache)


def identified_inputs(ref: str) -> list[tuple[str, str]]:
    """(path, git object id) of every input the library build reads at REF: the package directories, the workspace
    roots' files, then FIXED. ios_internal_builder.py reads the paths to tell whether the app's Rust changed."""
    packages, files = input_paths(ref)
    if git is _DEFAULT_GIT and object_id is _DEFAULT_OBJECT_ID:
        oids = _object_ids_batch(ref, [*packages, *files])
        inputs: list[tuple[str, str]] = []
        for directory in packages:
            oid = oids.get(directory)
            if oid is None:
                # Preserve exact CalledProcessError from git rev-parse on missing package directory.
                oid = object_id(ref, directory)
            inputs.append((directory, oid))
        for path in files:
            oid = oids.get(path)
            if oid is None:
                if path in FIXED:
                    oid = object_id(ref, path)
                else:
                    # no lock or config in this workspace: nothing to read
                    continue
            inputs.append((path, oid))
        return inputs
    inputs = [(directory, object_id(ref, directory)) for directory in packages]
    for path in files:
        try:
            inputs.append((path, object_id(ref, path)))
        except subprocess.CalledProcessError:
            if path in FIXED:
                raise
            # no lock or config in this workspace: nothing to read
    return inputs


def input_paths(ref: str) -> tuple[list[str], list[str]]:
    """(the package directories the library build compiles, the files it reads besides them) at REF. The files
    include a workspace's lock and config whether or not they exist."""
    if (
        closure is _DEFAULT_CLOSURE
        and workspace_root is _DEFAULT_WORKSPACE_ROOT
        and git is _DEFAULT_GIT
        and manifest is _DEFAULT_MANIFEST
    ):
        manifest_cache: dict[str, dict | None] = {}
        root_cache: dict[str, str | None] = {}
        with _GitCatBatch() as batch:
            packages, roots = _closure_with_state(ref, batch, manifest_cache, root_cache)
            building = _workspace_root_cached(ref, FFI, batch, manifest_cache, root_cache)
    else:
        packages, roots = closure(ref)
        building = workspace_root(ref, FFI)
    files = []
    for root in roots:
        # Cargo reads only the building workspace's lock and config; another root lends its manifest's inherited
        # fields and [workspace.dependencies] alone.
        names = ("Cargo.toml", "Cargo.lock", ".cargo/config.toml") if root == building else ("Cargo.toml",)
        files += [posixpath.join(root, name) for name in names]
    return packages, [*files, *FIXED]


_DEFAULT_GIT = git
_DEFAULT_OBJECT_ID = object_id
_DEFAULT_MANIFEST = manifest
_DEFAULT_WORKSPACE_ROOT = workspace_root
_DEFAULT_CLOSURE = closure


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--ref", default="HEAD")
    parser.add_argument("--list", action="store_true", help="print each input and its id, then the key")
    args = parser.parse_args()
    if tomllib is None:
        raise SystemExit("ios_link_ffi_key: needs Python 3.11+ (tomllib)")
    inputs = identified_inputs(args.ref)
    digest = hashlib.sha256("".join(f"{path} {oid}\n" for path, oid in inputs).encode()).hexdigest()[:32]
    if args.list:
        for path, oid in inputs:
            print(f"{oid} {path}")
    print(digest)
    return 0


if __name__ == "__main__":
    sys.exit(main())
