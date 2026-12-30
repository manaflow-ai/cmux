#!/usr/bin/env python3
"""One commit's tree, read from git's object database and never from the working tree.

A check that reads declared or manifest paths "from this checkout" with `(root / path).is_file()` and
`read_text()` sees only what the working tree holds: a sparse checkout (`wt new`, `sparse-checkout: scripts/ci`)
leaves whole directories out, so a path the commit has reads as missing and the check fails with a reason that has
nothing to do with the file (cmux-next-ios/rust/Cargo.toml "is not a text file GitHub served", 2026-11-11). GitTree
reads the commit instead:

- `git ls-tree -r -t` lists every entry with its mode, so a sparse checkout lists the same paths a full one does;
- a symlink (mode 120000) is followed inside the tree, never read as the text of its target's name, and one that
  leaves the tree or loops is refused;
- a directory, a submodule (mode 160000), a binary blob (a NUL byte in its first 8000, git's own test) and a path the
  commit does not have are each refused by name;
- a blob a partial clone (`--filter=blob:none`) never fetched is refused as NeedsFullTree, never read as missing, and
  never fetched behind the caller's back.

Which blobs this clone lacks is asked first, once per tree, of `git rev-list --objects --no-walk --missing=print
--stdin` (a `?oid` line is missing), the probe leo-workspace's tools/git_missing.py uses (LW#4389). rev-list turns lazy
fetching off in-process on every git and does not scan the promisor packs for a miss. `cat-file` is then asked only
for blobs that are present: on a missing blob it lazily fetches where git ignores GIT_NO_LAZY_FETCH (before 2.44 and
its backports), scans every promisor pack where git honours it (976-5538 s on a blobless mirror), and on Git 2.43
answers an empty line, not `missing`. Present blobs are read through one `git cat-file --batch` process, so a scan of
thousands of files costs two processes.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import os
import posixpath
import signal
import subprocess
from pathlib import Path
from typing import Callable
import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

GIT_SECONDS = 120
# Which named objects this clone lacks, never fetching (leo-workspace tools/git_missing.py's ARGS): `?oid` lines are
# missing; --ignore-missing keeps a missing named object from failing the call; --no-walk reads only what is named.
MISSING_ARGS = ("rev-list", "--objects", "--no-walk", "--filter=tree:1", "--ignore-missing", "--missing=print",
                "--stdin")
SYMLINK_HOPS = 40
BINARY_PROBE = 8000  # bytes git reads for a NUL before calling a blob binary (buffer_is_binary)
REGULAR = ("100644", "100755")
SYMLINK = "120000"
SUBMODULE = "160000"
DIRECTORY = "040000"


class Unreadable(Exception):
    """PATH is not a text file of the tree: missing, a directory, a submodule, binary, or a symlink out of it."""


class NeedsFullTree(Unreadable):
    """The tree has PATH but this clone does not hold its blob (a partial clone): the answer needs a full tree."""


# Process-wide cache of git blob OIDs already verified present in a given git common-dir object store.
# Git blob OIDs are content-addressed and immutable, so an OID proven present in head_tree is also
# present in base_tree (same common-dir), avoiding a second rev-list over ~17k+ blobs.
_PRESENT_OIDS: dict[str, set[str]] = {}


def _env() -> dict[str, str]:
    return {**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "",
            "SSH_ASKPASS": "", "LC_ALL": "C"}


class GitTree:
    """The tree of REF (default HEAD) in the repository at ROOT."""

    def __init__(self, root: Path | str, ref: str = "HEAD", *, entries: dict[str, tuple[str, str]] | None = None,
                 read_blob: Callable[[str, str], bytes] | None = None):
        """ENTRIES, when given, is entries() already listed (a caller that keeps one listing per commit). READ_BLOB,
        when given, reads every blob (path, object id) -> bytes in place of cat-file: a promisor cache whose owner
        fetches blobs on demand (base_red_excuse.git_text). It raises NeedsFullTree when it cannot fetch one. Either
        way the path is resolved, followed and refused here, so every reader agrees on what a path names."""
        self.root = Path(root)
        self.ref = ref
        self._entries = entries
        self._from_git = False
        self._read_blob = read_blob
        self._missing: set[str] | None = None
        self._promisor: bool | None = None
        self._common_dir_resolved: bool = False
        self._common_dir: str | None = None
        self._batch: subprocess.Popen | None = None
        self._symlink_roots: frozenset[str] | None = None
        self._by_top: dict[str, list[tuple[str, str]]] | None = None
        self._resolve_cache: dict[str, tuple[str, str, str] | None] = {}

    def __enter__(self) -> "GitTree":
        return self

    def __exit__(self, *_exc) -> None:
        self.close()

    def __del__(self) -> None:
        try:
            self.close()
        except Exception:  # noqa: BLE001 - interpreter shutdown
            pass

    def close(self) -> None:
        batch, self._batch = self._batch, None
        if batch is not None:
            try:
                batch.stdin.close()
            finally:
                batch.wait(timeout=GIT_SECONDS)
                batch.stdout.close()

    def _git(self, *args: str) -> bytes:
        try:
            done = run_bounded(["git", "-C", str(self.root), *args], capture_output=True, env=_env(),
                                  stdin=subprocess.DEVNULL, timeout=GIT_SECONDS)
        except (OSError, subprocess.SubprocessError) as why:
            raise Unreadable(f"git {' '.join(args[:2])} failed in {self.root}: {why}") from None
        if done.returncode:
            raise Unreadable(f"git {' '.join(args[:2])} failed in {self.root}: "
                             + done.stderr.decode(errors="replace").strip()[:500])
        return done.stdout

    def entries(self) -> dict[str, tuple[str, str]]:
        """{path: (mode, object id)} of every entry of the tree, directories included."""
        if self._entries is None:
            out = self._git("ls-tree", "-r", "-t", "-z", "--full-tree", self.ref)
            entries: dict[str, tuple[str, str]] = {}
            symlink_roots: set[str] = set()
            for record in out.split(b"\0"):
                if not record:
                    continue
                meta, _, name = record.partition(b"\t")
                mode_b, _, rest = meta.partition(b" ")
                oid_b = rest.partition(b" ")[2]
                mode = mode_b.decode("ascii")
                path = name.decode("utf-8", "surrogateescape")
                entries[path] = (mode, oid_b.decode("ascii"))
                if mode == SYMLINK:
                    symlink_roots.add(path.split("/", 1)[0])
            self._entries = entries
            self._from_git = True
            self._symlink_roots = frozenset(symlink_roots)
        return self._entries

    def _ensure_symlink_roots(self) -> tuple[dict[str, tuple[str, str]], frozenset[str]]:
        entries = self.entries()
        if self._symlink_roots is None:
            self._symlink_roots = frozenset(
                p.split("/", 1)[0] for p, (m, _) in entries.items() if m == SYMLINK
            )
        return entries, self._symlink_roots

    def _repo_common_dir(self) -> str | None:
        """Resolved git common-dir path for process-wide present-OID caching, or None when unsafe."""
        if self._common_dir_resolved:
            return self._common_dir
        self._common_dir_resolved = True
        if os.environ.get("GIT_OBJECT_DIRECTORY") or os.environ.get("GIT_ALTERNATE_OBJECT_DIRECTORIES"):
            return None
        try:
            gd = run_bounded(
                ["git", "-C", str(self.root), "rev-parse", "--git-common-dir"],
                capture_output=True, env=_env(), stdin=subprocess.DEVNULL, timeout=GIT_SECONDS,
            )
        except (OSError, subprocess.SubprocessError):
            return None
        if gd.returncode != 0:
            return None
        raw_common = gd.stdout.decode("utf-8", "surrogateescape").strip()
        if not raw_common:
            return None
        common_dir = Path(raw_common)
        if not common_dir.is_absolute():
            common_dir = (self.root / common_dir).resolve()
        else:
            common_dir = common_dir.resolve()
        self._common_dir = str(common_dir)
        return self._common_dir

    def _has_promisor(self) -> bool:
        """True if this clone (or any alternate object store) may be a partial/promisor clone.
        Fails closed (returns True) on any error or unrecognized state."""
        if self._promisor is not None:
            return self._promisor
        if os.environ.get("GIT_OBJECT_DIRECTORY") or os.environ.get("GIT_ALTERNATE_OBJECT_DIRECTORIES"):
            self._promisor = True
            return True
        try:
            with ThreadPoolExecutor(max_workers=2) as pool:
                f_cfg = pool.submit(
                    run_bounded,
                    ["git", "-C", str(self.root), "config", "--get-regexp",
                     r"^(remote\..*\.promisor|extensions\.partialclone)$"],
                    capture_output=True, env=_env(), stdin=subprocess.DEVNULL, timeout=GIT_SECONDS,
                )
                f_common = pool.submit(self._repo_common_dir)
                cfg = f_cfg.result()
                raw_common_dir = f_common.result()
        except (OSError, subprocess.SubprocessError):
            self._promisor = True
            return True
        # exit 0 = matching config found; exit 1 = no match; anything else = error -> fail closed.
        if cfg.returncode != 1:
            self._promisor = True
            return True
        if raw_common_dir is None:
            self._promisor = True
            return True
        common_dir = Path(raw_common_dir)
        obj_dirs = [common_dir / "objects"]
        alt_file = common_dir / "objects" / "info" / "alternates"
        if alt_file.is_file():
            try:
                for line in alt_file.read_text(encoding="utf-8", errors="surrogateescape").splitlines():
                    line = line.strip()
                    if not line or line.startswith("#"):
                        continue
                    alt = Path(line)
                    if not alt.is_absolute():
                        alt = (common_dir / "objects" / alt).resolve()
                    obj_dirs.append(alt)
            except OSError:
                self._promisor = True
                return True
        for obj_dir in obj_dirs:
            pack_dir = obj_dir / "pack"
            if not pack_dir.is_dir():
                continue
            try:
                with os.scandir(pack_dir) as it:
                    for entry in it:
                        if entry.name.endswith(".promisor"):
                            self._promisor = True
                            return True
            except OSError:
                self._promisor = True
                return True
        self._promisor = False
        return False

    def check_missing_oids(self, oids) -> set[str]:
        """Return the subset of `oids` not present in this clone's object store, never fetching.
        Reuses `self._missing` when already computed, skips rev-list on non-promisor clones, and
        memoizes proven-present OIDs per git common-dir across GitTrees in the same process."""
        if self._missing is not None:
            return {oid for oid in oids if oid in self._missing}
        if not self._has_promisor():
            return set()
        common_dir = self._repo_common_dir()
        known_present = _PRESENT_OIDS.get(common_dir) if common_dir is not None else None
        if known_present is not None:
            unchecked = sorted({oid for oid in oids if oid not in known_present})
        else:
            unchecked = sorted(set(oids))
        if not unchecked:
            return set()
        try:
            proc = subprocess.Popen(
                ["git", "-C", str(self.root), *MISSING_ARGS],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                env=_env(), start_new_session=True,
            )
        except OSError as why:
            raise Unreadable(f"git rev-list failed in {self.root}: {why}") from None
        try:
            out, err = proc.communicate("".join(f"{oid}\n" for oid in unchecked).encode(), timeout=GIT_SECONDS)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            proc.communicate()
            raise Unreadable(
                f"git rev-list in {self.root} could not say within {GIT_SECONDS} s which of "
                f"{len(unchecked)} blobs this clone holds"
            ) from None
        if proc.returncode:
            raise Unreadable(
                f"git rev-list failed in {self.root}: " + err.decode(errors="replace").strip()[:500]
            )
        present = {line.split()[0] for line in out.decode(errors="replace").splitlines()
                   if line and not line.startswith("?")}
        if common_dir is not None and present:
            _PRESENT_OIDS.setdefault(common_dir, set()).update(present)
        return {oid for oid in unchecked if oid not in present}

    def missing(self) -> set[str]:
        """The object ids of the tree's blobs (files and symlinks) this clone does not hold, asked of rev-list once
        (MISSING_ARGS) so that nothing is fetched and no promisor pack is scanned, on any git. Raises Unreadable when
        git cannot say."""
        if self._missing is None:
            if not self._has_promisor():
                self._missing = set()
                return self._missing
            all_oids = {oid for mode, oid in self.entries().values() if mode in REGULAR or mode == SYMLINK}
            if not all_oids:
                self._missing = set()
                return self._missing
            common_dir = self._repo_common_dir()
            known_present = _PRESENT_OIDS.get(common_dir) if common_dir is not None else None
            oids = sorted(all_oids - known_present) if known_present is not None else sorted(all_oids)
            if not oids:
                self._missing = set()
                return self._missing
            try:
                proc = subprocess.Popen(["git", "-C", str(self.root), *MISSING_ARGS], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=_env(),
                                        start_new_session=True)
            except OSError as why:
                raise Unreadable(f"git rev-list failed in {self.root}: {why}") from None
            try:
                out, err = proc.communicate("".join(f"{oid}\n" for oid in oids).encode(), timeout=GIT_SECONDS)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
                proc.communicate()
                raise Unreadable(f"git rev-list in {self.root} could not say within {GIT_SECONDS} s which of "
                                 f"{len(oids)} blobs this clone holds") from None
            if proc.returncode:
                raise Unreadable(f"git rev-list failed in {self.root}: "
                                 + err.decode(errors="replace").strip()[:500])
            present = {line.split()[0] for line in out.decode(errors="replace").splitlines()
                       if line and not line.startswith("?")}
            if common_dir is not None and present:
                _PRESENT_OIDS.setdefault(common_dir, set()).update(present)
            self._missing = {oid for oid in oids if oid not in present}
        return self._missing

    def _needs_full_tree(self, path: str, oid: str) -> NeedsFullTree:
        return NeedsFullTree(
            f"{self.ref}: {path} (blob {oid[:12]}) is in the tree but not in this clone's objects, a partial clone "
            f"that never fetched it: this check needs a full tree (a clone without --filter, or "
            f"`git -C {self.root} fetch --refetch origin`), and reads nothing in its place")

    def _link(self, path: str, oid: str) -> str:
        target = self._blob(path, oid).decode("utf-8", "surrogateescape")
        if target.startswith("/"):
            raise Unreadable(f"{self.ref}: {path} is a symlink to the absolute path {target}, outside the tree")
        joined = posixpath.normpath(posixpath.join(posixpath.dirname(path), target))
        if joined == ".." or joined.startswith("../"):
            raise Unreadable(f"{self.ref}: {path} is a symlink to {target}, outside the tree")
        return "" if joined == "." else joined

    def real(self, path: str) -> str:
        """PATH with every symlink on the way followed (what Path.resolve gives in a full checkout), or PATH itself
        when the tree has no such path."""
        found = self.resolve(path)
        return path if found is None else found[0]

    def resolve(self, path: str) -> tuple[str, str, str] | None:
        """(path, mode, object id) of PATH with every symlink on the way followed inside the tree; None when the
        tree has no such path. Raises Unreadable for a symlink out of the tree or a loop."""
        entries, symlink_roots = self._ensure_symlink_roots()
        wanted = self._inside(path)
        if wanted in self._resolve_cache:
            return self._resolve_cache[wanted]
        if wanted in ("", "."):
            res: tuple[str, str, str] | None = ("", DIRECTORY, "")
            self._resolve_cache[wanted] = res
            return res
        top = wanted.split("/", 1)[0]
        if top not in symlink_roots:
            direct = entries.get(wanted)
            if direct is None:
                self._resolve_cache[wanted] = None
                return None
            if self._from_git:
                res = (wanted, direct[0], direct[1])
                self._resolve_cache[wanted] = res
                return res
        cur = wanted
        for _ in range(SYMLINK_HOPS):
            parts = [] if cur in ("", ".") else cur.split("/")
            for at in range(1, len(parts) + 1):
                prefix = "/".join(parts[:at])
                found = entries.get(prefix)
                if found is None:
                    self._resolve_cache[wanted] = None
                    return None
                mode, oid = found
                if mode == SYMLINK:
                    rest = parts[at:]
                    cur = posixpath.normpath(posixpath.join(self._link(prefix, oid), *rest)) if rest \
                        else self._link(prefix, oid)
                    break
                if at < len(parts) and mode != DIRECTORY:
                    self._resolve_cache[wanted] = None
                    return None  # a file or submodule with a path under it
            else:
                res = ("", DIRECTORY, "") if not parts else (cur, *entries[cur])
                self._resolve_cache[wanted] = res
                return res
        raise Unreadable(f"{self.ref}: {path} is a symlink loop (over {SYMLINK_HOPS} hops)")

    def _inside(self, path: str) -> str:
        """PATH as a path of the tree (normalized, no trailing "/"); raises Unreadable for one outside it. An absolute
        path is outside, never the tree path it would be with its leading "/" stripped: a Cargo `path = "/dep"` names
        the filesystem's /dep, which Path.resolve read as that, not the repository's dep/."""
        if path.startswith("/"):
            raise Unreadable(f"{self.ref}: {path} is an absolute path, outside the tree")
        wanted = posixpath.normpath(path.rstrip("/")) if path.rstrip("/") else "."
        if wanted == ".." or wanted.startswith("../"):
            raise Unreadable(f"{self.ref}: {path} is outside the tree")
        return wanted

    def is_file(self, path: str) -> bool:
        """Whether PATH is a regular file of the tree, through symlinks."""
        try:
            found = self.resolve(path)
        except NeedsFullTree:
            raise  # a link whose blob this clone lacks is unknown, never "not a file"
        except Unreadable:
            return False
        return found is not None and found[1] in REGULAR

    def files(self, under: str = "", suffix: str = "") -> list[str]:
        """Sorted paths of the regular files and file symlinks under UNDER (the whole tree when empty) whose names end
        in SUFFIX: what `(root / under).rglob("*" + suffix)` lists in a full checkout."""
        if self._by_top is None:
            by_top: dict[str, list[tuple[str, str]]] = {}
            for p, (m, _) in self.entries().items():
                if m in REGULAR or m == SYMLINK:
                    by_top.setdefault(p.split("/", 1)[0], []).append((p, m))
            for bucket in by_top.values():
                bucket.sort()
            self._by_top = by_top
        inside = self._inside(under) if under else "."
        if inside == ".":
            return sorted(
                path
                for bucket in self._by_top.values()
                for path, mode in bucket
                if path.endswith(suffix)
                and (mode in REGULAR or (mode == SYMLINK and self.is_file(path)))
            )
        prefix = inside + "/"
        bucket = self._by_top.get(inside.split("/", 1)[0], ())
        return [
            path
            for path, mode in bucket
            if path.startswith(prefix) and path.endswith(suffix)
            and (mode in REGULAR or (mode == SYMLINK and self.is_file(path)))
        ]

    def _blob(self, path: str, oid: str) -> bytes:
        if self._read_blob is not None:
            return self._read_blob(path, oid)
        if oid in self.missing():
            raise self._needs_full_tree(path, oid)  # never asked of cat-file (missing(), module docs)
        if self._batch is None:
            try:
                self._batch = subprocess.Popen(["git", "-C", str(self.root), "cat-file", "--batch"], env=_env(),
                                               stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                               stderr=subprocess.DEVNULL, start_new_session=True)
            except OSError as why:
                raise Unreadable(f"git cat-file failed in {self.root}: {why}") from None
        batch = self._batch
        try:
            batch.stdin.write(oid.encode() + b"\n")
            batch.stdin.flush()
            header = batch.stdout.readline().decode(errors="replace").split()
        except OSError as why:
            self._batch = None
            batch.kill()
            batch.wait()
            batch.stdout.close()
            raise Unreadable(f"git cat-file in {self.root} ended reading {path}: {why}") from None
        if not header:
            self._batch = None
            batch.kill()
            code = batch.wait()
            batch.stdout.close()
            raise Unreadable(f"git cat-file in {self.root} ended reading {path} (exit {code})")
        if len(header) == 2 and header[1] == "missing":  # gone since missing() asked
            raise self._needs_full_tree(path, oid)
        if len(header) != 3:
            raise Unreadable(f"git cat-file answered {' '.join(header)!r} for {path}")
        size = int(header[2])
        data = batch.stdout.read(size)
        batch.stdout.read(1)  # the newline after the content
        return data

    def data(self, path: str) -> bytes:
        """PATH's bytes, through symlinks; raises Unreadable (NeedsFullTree for a blob the clone lacks)."""
        found = self.resolve(path)
        if found is None:
            raise Unreadable(f"{self.ref}: {path} is not in the tree")
        where, mode, oid = found
        named = path if where == path else f"{path} (-> {where})"
        if mode == DIRECTORY:
            raise Unreadable(f"{self.ref}: {named} is a directory, not a file")
        if mode == SUBMODULE:
            raise Unreadable(f"{self.ref}: {named} is a submodule, not a file")
        return self._blob(where, oid)

    def text(self, path: str, errors: str = "strict") -> str:
        """PATH's text, through symlinks. Raises Unreadable for a missing path, a directory, a submodule or a binary
        blob, and NeedsFullTree for a blob a partial clone lacks."""
        data = self.data(path)
        if b"\0" in data[:BINARY_PROBE]:
            raise Unreadable(f"{self.ref}: {path} is binary, not text")
        try:
            return data.decode("utf-8", errors)
        except UnicodeDecodeError as why:
            raise Unreadable(f"{self.ref}: {path} is not UTF-8 text ({why})") from None

    def _blobs_many(self, items: list[tuple[str, str]]) -> dict[str, bytes]:
        """Read multiple (path, oid) blobs through cat-file --batch in pipelined chunks, checking only
        those OIDs against the clone's object store instead of probing every blob in the repository."""
        if not items:
            return {}
        unique: list[tuple[str, str]] = []
        seen: set[str] = set()
        for path, oid in items:
            if oid not in seen:
                seen.add(oid)
                unique.append((path, oid))
        if self._read_blob is not None:
            return {oid: self._read_blob(path, oid) for path, oid in unique}
        missing = self.check_missing_oids(oid for _, oid in unique)
        for path, oid in unique:
            if oid in missing:
                raise self._needs_full_tree(path, oid)
        if self._batch is None:
            try:
                self._batch = subprocess.Popen(
                    ["git", "-C", str(self.root), "cat-file", "--batch"],
                    env=_env(),
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                )
            except OSError as why:
                raise Unreadable(f"git cat-file failed in {self.root}: {why}") from None
        batch = self._batch
        result: dict[str, bytes] = {}
        chunk_size = 64
        for start in range(0, len(unique), chunk_size):
            chunk = unique[start : start + chunk_size]
            payload = "".join(f"{oid}\n" for _, oid in chunk).encode()
            try:
                batch.stdin.write(payload)
                batch.stdin.flush()
            except OSError as why:
                self._batch = None
                batch.kill()
                batch.wait()
                batch.stdout.close()
                raise Unreadable(f"git cat-file in {self.root} ended reading {chunk[0][0]}: {why}") from None
            for path, oid in chunk:
                try:
                    header = batch.stdout.readline().decode(errors="replace").split()
                except OSError as why:
                    self._batch = None
                    batch.kill()
                    batch.wait()
                    batch.stdout.close()
                    raise Unreadable(f"git cat-file in {self.root} ended reading {path}: {why}") from None
                if not header:
                    self._batch = None
                    batch.kill()
                    code = batch.wait()
                    batch.stdout.close()
                    raise Unreadable(f"git cat-file in {self.root} ended reading {path} (exit {code})")
                if len(header) == 2 and header[1] == "missing":
                    raise self._needs_full_tree(path, oid)
                if len(header) != 3:
                    raise Unreadable(f"git cat-file answered {' '.join(header)!r} for {path}")
                size = int(header[2])
                data = batch.stdout.read(size)
                batch.stdout.read(1)
                result[oid] = data
        return result

    def texts_many(self, paths, errors: str = "strict") -> dict[str, str]:
        """Read multiple paths as UTF-8 text in pipelined batches, with the same errors as text()."""
        path_list = list(paths)
        if not path_list:
            return {}
        if self._read_blob is not None:
            return {path: self.text(path, errors=errors) for path in path_list}
        resolved: list[tuple[str, str, str]] = []
        for path in path_list:
            found = self.resolve(path)
            if found is None:
                raise Unreadable(f"{self.ref}: {path} is not in the tree")
            where, mode, oid = found
            named = path if where == path else f"{path} (-> {where})"
            if mode == DIRECTORY:
                raise Unreadable(f"{self.ref}: {named} is a directory, not a file")
            if mode == SUBMODULE:
                raise Unreadable(f"{self.ref}: {named} is a submodule, not a file")
            resolved.append((path, where, oid))
        blobs = self._blobs_many([(where, oid) for _, where, oid in resolved])
        out: dict[str, str] = {}
        for path, _, oid in resolved:
            data = blobs[oid]
            if b"\0" in data[:BINARY_PROBE]:
                raise Unreadable(f"{self.ref}: {path} is binary, not text")
            try:
                out[path] = data.decode("utf-8", errors)
            except UnicodeDecodeError as why:
                raise Unreadable(f"{self.ref}: {path} is not UTF-8 text ({why})") from None
        return out
