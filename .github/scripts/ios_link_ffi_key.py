#!/usr/bin/env python3
"""The cache key for CmuxMobileLinkFFI.xcframework: what its build reads, by git object id.

cmux-next-ios/rust/scripts/build-xcframework.sh compiles the cmux-mobile-link-ffi
workspace and every crate it reaches through a `path =` dependency (most of them
under cmux-tui/crates and cmux-tui/vendor). The key hashes, at one commit:

- the git tree of the workspace and of every crate it reaches by path, followed
  transitively;
- every Cargo.toml, rust-toolchain(.toml) and .cargo/config(.toml) in a directory
  above one of those, up to the repository root (a crate's `workspace = true`
  fields, its toolchain and its cargo flags come from there);
- any extra inputs named with --extra (the Xcode build, the deployment target).

Two commits with the same key build the same framework, so a job may restore it
instead of building. Only git object ids are read, so it is the same on Linux and
on a Mac and costs no build.

  ios_link_ffi_key.py --repo . [--rev HEAD] [--workspace cmux-next-ios/rust] [--extra TEXT]...

prints `key=<hex>` and, with --explain, every input on stderr.
"""

from __future__ import annotations

import argparse
import hashlib
import posixpath
import re
import subprocess
import sys

# `path = "..."` in any form Cargo reads: an inline table, a [dependencies.x]
# table or a [patch] entry. Only relative paths inside the repository count.
PATH_DEP = re.compile(r"""(?m)^[^#\n]*?\bpath\s*=\s*["']([^"']+)["']""")
# A dependency inherited from the workspace: `name.workspace = true` or
# `name = { workspace = true, ... }`.
INHERITED = re.compile(r"""(?m)^\s*([A-Za-z0-9_-]+)\s*(?:\.\s*workspace\s*=\s*true|=\s*\{[^}\n]*\bworkspace\s*=\s*true)""")
ANCESTOR_FILES = ("Cargo.toml", "rust-toolchain", "rust-toolchain.toml", ".cargo/config", ".cargo/config.toml")
_WORKSPACE_RE = re.compile(r"(?m)^\s*\[workspace\]")
_SECTION_RE = re.compile(r"\s*\[([^\]]+)\]")
_WS_INLINE_DEP_RE = re.compile(r"""\s*([A-Za-z0-9_-]+)\s*=\s*\{[^}]*\bpath\s*=\s*["']([^"']+)["']""")
_WS_TABLE_PATH_RE = re.compile(r"""\s*path\s*=\s*["']([^"']+)["']""")
_ORIG_SUBPROCESS_RUN = subprocess.run


def _subprocess_run_is_real() -> bool:
    fn = subprocess.run
    return (
        fn is _ORIG_SUBPROCESS_RUN
        and getattr(fn, "__module__", None) == "subprocess"
        and getattr(fn, "__qualname__", None) == "run"
    )


def git(repo: str, *args: str) -> str:
    return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True).stdout


def object_id(repo: str, rev: str, path: str) -> str | None:
    out = subprocess.run(["git", "-C", repo, "rev-parse", "--verify", "--quiet", f"{rev}:{path}"],
                         capture_output=True, text=True)
    return out.stdout.strip() or None


_ORIG_GIT = git
_ORIG_OBJECT_ID = object_id


def _can_batch() -> bool:
    return _subprocess_run_is_real() and git is _ORIG_GIT and object_id is _ORIG_OBJECT_ID


def _read_exact(stream, n: int) -> bytes:
    chunks = []
    remaining = n
    while remaining > 0:
        chunk = stream.read(remaining)
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


class _GitBatch:
    def __init__(self, repo: str, rev: str) -> None:
        self.repo = repo
        self.rev = rev
        self._check_proc: subprocess.Popen[bytes] | None = None
        self._blob_proc: subprocess.Popen[bytes] | None = None
        self.oid_cache: dict[str, str | None] = {}
        self.blob_cache: dict[str, str] = {}
        self.ws_root_cache: dict[str, tuple[str, str] | None] = {}
        self.ws_deps_cache: dict[str, dict[str, str]] = {}

    def _ensure_check(self) -> subprocess.Popen[bytes]:
        if self._check_proc is None:
            self._check_proc = subprocess.Popen(
                ["git", "-C", self.repo, "cat-file", "--batch-check=%(objecttype) %(objectname)"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
            )
        return self._check_proc

    def _ensure_blob(self) -> subprocess.Popen[bytes]:
        if self._blob_proc is None:
            self._blob_proc = subprocess.Popen(
                ["git", "-C", self.repo, "cat-file", "--batch"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
            )
        return self._blob_proc

    def oid(self, path: str) -> str | None:
        if path in self.oid_cache:
            return self.oid_cache[path]
        proc = self._ensure_check()
        assert proc.stdin is not None and proc.stdout is not None
        proc.stdin.write(f"{self.rev}:{path}\n".encode())
        proc.stdin.flush()
        line = proc.stdout.readline().decode("utf-8", "replace").strip()
        parts = line.split()
        res = parts[1] if len(parts) == 2 and parts[0] in ("blob", "tree", "commit", "tag") else None
        self.oid_cache[path] = res
        return res

    def oids_many(self, paths: list[str]) -> None:
        missing = [p for p in paths if p not in self.oid_cache]
        if not missing:
            return
        proc = self._ensure_check()
        assert proc.stdin is not None and proc.stdout is not None
        payload = "".join(f"{self.rev}:{p}\n" for p in missing).encode()
        proc.stdin.write(payload)
        proc.stdin.flush()
        for p in missing:
            line = proc.stdout.readline().decode("utf-8", "replace").strip()
            parts = line.split()
            self.oid_cache[p] = parts[1] if len(parts) == 2 and parts[0] in ("blob", "tree", "commit", "tag") else None

    def blob(self, path: str) -> str:
        if path in self.blob_cache:
            return self.blob_cache[path]
        proc = self._ensure_blob()
        assert proc.stdin is not None and proc.stdout is not None
        proc.stdin.write(f"{self.rev}:{path}\n".encode())
        proc.stdin.flush()
        header = proc.stdout.readline().decode("utf-8", "replace").strip()
        parts = header.split()
        if len(parts) < 3 or parts[-1] == "missing":
            raise subprocess.CalledProcessError(128, ["git", "cat-file", "--batch", f"{self.rev}:{path}"])
        size = int(parts[2])
        raw = _read_exact(proc.stdout, size + 1)
        text = raw[:-1].decode("utf-8", "replace")
        self.blob_cache[path] = text
        return text

    def blobs_many(self, paths: list[str]) -> None:
        missing = [p for p in paths if p not in self.blob_cache]
        if not missing:
            return
        proc = self._ensure_blob()
        assert proc.stdin is not None and proc.stdout is not None
        proc.stdin.write("".join(f"{self.rev}:{p}\n" for p in missing).encode())
        proc.stdin.flush()
        for p in missing:
            header = proc.stdout.readline().decode("utf-8", "replace").strip()
            parts = header.split()
            if len(parts) < 3 or parts[-1] == "missing":
                raise subprocess.CalledProcessError(128, ["git", "cat-file", "--batch", f"{self.rev}:{p}"])
            size = int(parts[2])
            raw = _read_exact(proc.stdout, size + 1)
            self.blob_cache[p] = raw[:-1].decode("utf-8", "replace")

    def manifests_for_dirs(self, dirs: list[str]) -> list[str]:
        if not dirs:
            return []
        out = subprocess.run(
            ["git", "-C", self.repo, "ls-tree", "-r", "-z", "--name-only", self.rev, "--", *dirs],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        return [n for n in out.split("\0") if n and (n == "Cargo.toml" or n.endswith("/Cargo.toml"))]

    def workspace_root(self, manifest: str) -> tuple[str, str] | None:
        directory = posixpath.dirname(manifest)
        chain: list[str] = []
        result: tuple[str, str] | None = None
        while True:
            if directory in self.ws_root_cache:
                result = self.ws_root_cache[directory]
                break
            chain.append(directory)
            path = posixpath.join(directory, "Cargo.toml") if directory else "Cargo.toml"
            if self.oid(path) is not None:
                text = self.blob(path)
                if _WORKSPACE_RE.search(text):
                    result = (path, text)
                    break
            if not directory:
                result = None
                break
            directory = posixpath.dirname(directory)
        for d in chain:
            self.ws_root_cache[d] = result
        return result

    def workspace_path_deps(self, root_path: str, text: str) -> dict[str, str]:
        cached = self.ws_deps_cache.get(root_path)
        if cached is not None:
            return cached
        found = workspace_path_deps(text)
        self.ws_deps_cache[root_path] = found
        return found

    def close(self) -> None:
        for proc in (self._check_proc, self._blob_proc):
            if proc is None:
                continue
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
                proc.wait(timeout=5)
        self._check_proc = None
        self._blob_proc = None


def manifests_under(repo: str, rev: str, directory: str) -> list[str]:
    names = git(repo, "ls-tree", "-r", "--name-only", rev, "--", directory).splitlines()
    return [n for n in names if posixpath.basename(n) == "Cargo.toml"]


def workspace_root(repo: str, rev: str, manifest: str) -> tuple[str, str] | None:
    """The nearest manifest at or above `manifest` that declares [workspace], with its text."""
    directory = posixpath.dirname(manifest)
    while True:
        path = posixpath.join(directory, "Cargo.toml") if directory else "Cargo.toml"
        if object_id(repo, rev, path) is not None:
            text = git(repo, "show", f"{rev}:{path}")
            if _WORKSPACE_RE.search(text):
                return path, text
        if not directory:
            return None
        directory = posixpath.dirname(directory)


def workspace_path_deps(text: str) -> dict[str, str]:
    """[workspace.dependencies] entries that name a path: inline tables and
    [workspace.dependencies.name] tables."""
    found: dict[str, str] = {}
    section = None
    for line in text.splitlines():
        header = _SECTION_RE.match(line)
        if header:
            section = header.group(1).strip()
            continue
        if section == "workspace.dependencies":
            entry = _WS_INLINE_DEP_RE.match(line)
            if entry:
                found[entry.group(1)] = entry.group(2)
        elif section and section.startswith("workspace.dependencies."):
            entry = _WS_TABLE_PATH_RE.match(line)
            if entry:
                found[section[len("workspace.dependencies."):].strip()] = entry.group(1)
    return found


def crate_dirs(repo: str, rev: str, workspace: str, _batch: _GitBatch | None = None) -> list[str]:
    """The workspace and every directory it reaches by `path =`, transitively."""
    if _batch is None and _can_batch():
        batch = _GitBatch(repo, rev)
        try:
            return crate_dirs(repo, rev, workspace, _batch=batch)
        finally:
            batch.close()
    if _batch is not None:
        seen: set[str] = set()
        frontier = [workspace]
        while frontier:
            wave: list[str] = []
            for item in frontier:
                directory = posixpath.normpath(item)
                if directory in seen:
                    continue
                if directory.startswith("..") or directory.startswith("/"):
                    raise SystemExit(f"error: {directory} is outside the repository")
                wave.append(directory)
            frontier = []
            if not wave:
                break
            # Deduplicate within the wave while preserving order
            unique_wave = list(dict.fromkeys(wave))
            _batch.oids_many(unique_wave)
            for directory in unique_wave:
                if _batch.oid(directory) is None:
                    raise SystemExit(f"error: {directory} is not in {rev}")
                seen.add(directory)
            manifests = _batch.manifests_for_dirs(unique_wave)
            _batch.blobs_many(manifests)
            for manifest in manifests:
                text = _batch.blob(manifest)
                base = posixpath.dirname(manifest)
                targets = [posixpath.join(base, t) for t in PATH_DEP.findall(text)]
                inherited = INHERITED.findall(text)
                if inherited:
                    root = _batch.workspace_root(manifest)
                    if root is not None:
                        paths = _batch.workspace_path_deps(root[0], root[1])
                        root_dir = posixpath.dirname(root[0])
                        targets += [posixpath.join(root_dir, paths[n]) for n in inherited if n in paths]
                for target in targets:
                    dep = posixpath.normpath(target)
                    if dep.endswith(".rs"):
                        continue
                    if not any(dep == d or dep.startswith(d + "/") for d in seen):
                        frontier.append(dep)
        return sorted(d for d in seen if not any(d != o and d.startswith(o + "/") for o in seen))

    seen: set[str] = set()
    queue = [workspace]
    while queue:
        directory = posixpath.normpath(queue.pop())
        if directory in seen:
            continue
        if directory.startswith("..") or directory.startswith("/"):
            raise SystemExit(f"error: {directory} is outside the repository")
        if object_id(repo, rev, directory) is None:
            raise SystemExit(f"error: {directory} is not in {rev}")
        seen.add(directory)
        for manifest in manifests_under(repo, rev, directory):
            text = git(repo, "show", f"{rev}:{manifest}")
            base = posixpath.dirname(manifest)
            targets = [posixpath.join(base, t) for t in PATH_DEP.findall(text)]
            inherited = INHERITED.findall(text)
            if inherited:
                root = workspace_root(repo, rev, manifest)
                if root is not None:
                    paths = workspace_path_deps(root[1])
                    root_dir = posixpath.dirname(root[0])
                    targets += [posixpath.join(root_dir, paths[n]) for n in inherited if n in paths]
            for target in targets:
                dep = posixpath.normpath(target)
                # A [[bin]] or [lib] `path` names a source file inside the
                # crate, already in its tree.
                if dep.endswith(".rs"):
                    continue
                if not any(dep == d or dep.startswith(d + "/") for d in seen):
                    queue.append(dep)
    # Drop directories inside another one already hashed whole.
    return sorted(d for d in seen if not any(d != o and d.startswith(o + "/") for o in seen))


def ancestor_files(repo: str, rev: str, dirs: list[str], _batch: _GitBatch | None = None) -> list[str]:
    if _batch is not None:
        visited_parents: set[str] = set()
        candidates: list[str] = []
        for directory in dirs:
            parent = posixpath.dirname(directory)
            while parent not in visited_parents:
                visited_parents.add(parent)
                for name in ANCESTOR_FILES:
                    candidates.append(posixpath.join(parent, name) if parent else name)
                if not parent:
                    break
                parent = posixpath.dirname(parent)
        _batch.oids_many(candidates)
        return sorted(p for p in candidates if _batch.oid(p) is not None)
    found: set[str] = set()
    visited_parents: set[str] = set()
    for directory in dirs:
        parent = posixpath.dirname(directory)
        while parent not in visited_parents:
            visited_parents.add(parent)
            for name in ANCESTOR_FILES:
                path = posixpath.join(parent, name) if parent else name
                if object_id(repo, rev, path) is not None:
                    found.add(path)
            if not parent:
                break
            parent = posixpath.dirname(parent)
    return sorted(found)


def key(repo: str, rev: str, workspace: str, extra: list[str]) -> tuple[str, list[str]]:
    if _can_batch():
        batch = _GitBatch(repo, rev)
        try:
            dirs = crate_dirs(repo, rev, workspace, _batch=batch)
            ancestors = ancestor_files(repo, rev, dirs, _batch=batch)
            lines = [f"tree {d} {batch.oid(d)}" for d in dirs]
            lines += [f"file {f} {batch.oid(f)}" for f in ancestors]
            lines += [f"extra {e}" for e in extra]
            return hashlib.sha256("\n".join(lines).encode()).hexdigest(), lines
        finally:
            batch.close()
    dirs = crate_dirs(repo, rev, workspace)
    lines = [f"tree {d} {object_id(repo, rev, d)}" for d in dirs]
    lines += [f"file {f} {object_id(repo, rev, f)}" for f in ancestor_files(repo, rev, dirs)]
    lines += [f"extra {e}" for e in extra]
    return hashlib.sha256("\n".join(lines).encode()).hexdigest(), lines


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", default=".")
    parser.add_argument("--rev", default="HEAD")
    parser.add_argument("--workspace", default="cmux-next-ios/rust")
    parser.add_argument("--extra", action="append", default=[])
    parser.add_argument("--explain", action="store_true")
    args = parser.parse_args(argv)
    digest, lines = key(args.repo, args.rev, args.workspace, args.extra)
    if args.explain:
        print("\n".join(lines), file=sys.stderr)
    print(f"key={digest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
