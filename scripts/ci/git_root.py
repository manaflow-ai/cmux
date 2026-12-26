"""A commit's files read straight from git objects, shaped like the slice of pathlib.Path the CI selectors use.

`GitRoot(repo, rev)` stands where a checkout's `root` does: `root / "cmuxTests"`, `.is_dir()`, `.is_file()`, `.exists()`,
`.glob("**/*.swift")`, `.rglob("*.swift")`, `.read_text()`, `.relative_to(root)`, `.suffix`, `.name`. Nothing is written
to disk: the tree comes from one `git ls-tree -r`, and a file's bytes from `git cat-file --batch`.

Why: the selectors (choose_ci_suite.py, reverse_test_impact.py) took a `--root` checkout, so a caller replaying many
commits extracted a tree of thousands of files per commit, and fseventsd journals one event per file written
(cosmic-gray, 2026-12-01: 213k files in one session's tmp, ~2.3k events per commit). `--root` still works.
"""

from __future__ import annotations

import fnmatch
import posixpath
import subprocess
from pathlib import PurePosixPath


class _Repo:
    def __init__(self, repo: str, rev: str):
        self.repo, self.rev = str(repo), rev
        out = subprocess.run(["git", "-C", self.repo, "ls-tree", "-r", "-z", "--full-tree", rev],
                             capture_output=True, check=True).stdout
        self.blobs: dict[str, str] = {}
        for entry in out.split(b"\0"):
            if not entry:
                continue
            meta, _, name = entry.partition(b"\t")
            mode, kind, oid = meta.decode().split()
            if kind == "blob":
                self.blobs[name.decode("utf-8", "surrogateescape")] = oid
        self.dirs = {""}
        for name in self.blobs:
            parent = posixpath.dirname(name)
            while parent and parent not in self.dirs:
                self.dirs.add(parent)
                parent = posixpath.dirname(parent)
        self._cat: subprocess.Popen | None = None

    def read(self, rel: str) -> bytes:
        oid = self.blobs[rel]
        if self._cat is None or self._cat.poll() is not None:
            self._cat = subprocess.Popen(["git", "-C", self.repo, "cat-file", "--batch"], stdin=subprocess.PIPE,
                                         stdout=subprocess.PIPE)
        assert self._cat.stdin is not None and self._cat.stdout is not None
        self._cat.stdin.write(oid.encode() + b"\n")
        self._cat.stdin.flush()
        header = self._cat.stdout.readline().split()
        if len(header) != 3:
            raise FileNotFoundError(rel)
        data = self._cat.stdout.read(int(header[2]))
        self._cat.stdout.read(1)
        return data


class GitRoot:
    """A path inside REV's tree; `GitRoot(repo, rev)` is its root."""

    def __init__(self, repo: str, rev: str, *, _shared: _Repo | None = None, _rel: str = ""):
        self._git = _shared or _Repo(repo, rev)
        self._rel = _rel

    # -- pathlib surface
    def __truediv__(self, other: str) -> "GitRoot":
        return GitRoot("", "", _shared=self._git, _rel=posixpath.normpath(posixpath.join(self._rel, str(other)))
                       if str(other) not in ("", ".") else self._rel)

    def __str__(self) -> str:
        return f"{self._git.repo}@{self._git.rev}:{self._rel}"

    __repr__ = __str__

    def __eq__(self, other: object) -> bool:
        return isinstance(other, GitRoot) and (self._git is other._git or (self._git.repo, self._git.rev) ==
                                              (other._git.repo, other._git.rev)) and self._rel == other._rel

    def __hash__(self) -> int:
        return hash((self._git.repo, self._git.rev, self._rel))

    def __lt__(self, other: "GitRoot") -> bool:
        return self._rel < other._rel

    @property
    def name(self) -> str:
        return posixpath.basename(self._rel)

    @property
    def suffix(self) -> str:
        return PurePosixPath(self._rel).suffix

    @property
    def parent(self) -> "GitRoot":
        return GitRoot("", "", _shared=self._git, _rel=posixpath.dirname(self._rel))

    def as_posix(self) -> str:
        return self._rel

    def is_file(self) -> bool:
        return self._rel in self._git.blobs

    def is_dir(self) -> bool:
        return self._rel in self._git.dirs

    def exists(self) -> bool:
        return self.is_file() or self.is_dir()

    def read_bytes(self) -> bytes:
        if not self.is_file():
            raise FileNotFoundError(str(self))
        return self._git.read(self._rel)

    def read_text(self, encoding: str = "utf-8", errors: str = "strict") -> str:
        return self.read_bytes().decode(encoding, errors)

    def relative_to(self, other: "GitRoot") -> PurePosixPath:
        base = other._rel
        if base and not (self._rel == base or self._rel.startswith(base + "/")):
            raise ValueError(f"{self} is not under {other}")
        return PurePosixPath(self._rel[len(base):].lstrip("/"))

    def _below(self):
        prefix = self._rel + "/" if self._rel else ""
        return (n for n in self._git.blobs if n.startswith(prefix)), prefix

    def iterdir(self):
        names, prefix = self._below()
        seen = {n[len(prefix):].split("/", 1)[0] for n in names}
        return iter(sorted(self / s for s in seen))

    def glob(self, pattern: str):
        """`**/X` (any depth, X a name pattern), `X` (this folder's files), `A/*.x` forms: what the selectors use."""
        names, prefix = self._below()
        rest = [n[len(prefix):] for n in names]
        if pattern.startswith("**/"):
            leaf = pattern[3:]
            hits = [r for r in rest if fnmatch.fnmatchcase(posixpath.basename(r), leaf)] if "/" not in leaf else \
                [r for r in rest if fnmatch.fnmatchcase(r, "*" + leaf)]
        else:
            hits = [r for r in rest if fnmatch.fnmatchcase(r, pattern) and ("/" in pattern or "/" not in r)]
        return iter(sorted(self / h for h in hits))

    def rglob(self, pattern: str):
        return self.glob("**/" + pattern)
