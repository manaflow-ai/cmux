#!/usr/bin/env python3
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Coverage of the vendored directories of a Ghostty tree (pkg/*, vendor/*).

Ghostty keeps third-party code in its own tree too, not only in fetched Zig
packages: pkg/simdutf/vendor/ holds the simdutf amalgamation, vendor/glad the
generated glad loader. Such a directory has no license file, so the Zig package
collection never saw it and no notice shipped its terms. This module is the one
shared check (cmux-next and cmux-browser, through collect-ghostty-licenses.py):

A directory pkg/<name> or vendor/<name> that has a license file anywhere in it
is covered by that file (the collector ships it). Any other one needs an entry
under "vendored" in pinned-licenses/MANIFEST.json, keyed by its path:

  "pkg/simdutf": {
    "covered_by": "ghostty" | "zig-dependency:<name>" | "pinned:<packages key>",
    "files": {"<path in the directory>": "<sha256>" | ["<sha256>", ...] | "*"},
    "note": "why this coverage is right"
  }

- ghostty: Ghostty's own code (its MIT LICENSE ships with every tree).
- zig-dependency:<name>: files derived from a package that the directory's
  build.zig.zon declares as <name>; the collected license of that fetched
  package covers them.
- pinned:<key>: third-party code with no fetched package; the texts of
  "packages"."<key>" ship from pinned-licenses/.
"files" names every file of the directory except *.zig and *.zon, each with
the sha256 values reviewed (several versions may be listed). "*" (any content)
is allowed only for covered_by "ghostty" with a note that gives the reason.
An unlisted directory, an unlisted file, an unreviewed content or an
undeclared dependency is a problem: collection fails until the directory is
reviewed and pinned in pinned-licenses/MANIFEST.json.

CLI (no zig, no network): check one tree from a checkout or a git revision.
  ghostty_vendored.py --source <ghostty checkout>
  ghostty_vendored.py --git-dir <ghostty repo> --rev <commit>
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Callable, Iterable

HERE = Path(__file__).resolve().parent
VENDORED_ROOTS = ("pkg", "vendor")
# The collector's license file names (collect-ghostty-licenses.py LICENSE_NAME).
LICENSE_NAME = re.compile(
    r"^(license|licence|copying|copyright|notice|authors|ofl|unlicense)"
    r"([._-].*)?$",
    re.IGNORECASE,
)
SHA256 = re.compile(r"[0-9a-f]{64}")
ZON_DEPENDENCY = re.compile(r'\.(@"[^"\\]+"|[A-Za-z_][A-Za-z0-9_]*)\s*=\s*\.\{([^{}]*)\}')
ZON_SOURCE = re.compile(r'\.(url|path)\s*=\s*"')
PIN_HINT = (
    "review it and pin it under \"vendored\" in "
    "cmux-tui/build-support/notices/ghostty/pinned-licenses/MANIFEST.json"
)


class Tree:
    """Read-only view of a Ghostty tree: a checkout or a git revision."""

    def __init__(
        self,
        files: Iterable[str],
        read: Callable[[str], bytes],
        read_many: Callable[[Iterable[str]], dict[str, bytes]] | None = None,
    ) -> None:
        self.files = sorted(files)
        self.read = read
        self.read_many = read_many

    @classmethod
    def from_directory(cls, root: Path) -> "Tree":
        files: list[str] = []
        root_str = str(root)
        for top in VENDORED_ROOTS:
            base = root / top
            if not base.is_dir():
                continue
            stack = [(str(base), top)]
            while stack:
                cur_dir, rel_prefix = stack.pop()
                with os.scandir(cur_dir) as it:
                    for entry in it:
                        name = entry.name
                        if name == ".git":
                            continue
                        rel = f"{rel_prefix}/{name}"
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, rel))
                        elif entry.is_file(follow_symlinks=True):
                            files.append(rel)
        return cls(files, lambda path: (Path(root_str) / path).read_bytes())

    @classmethod
    def from_git(cls, git_dir: Path, revision: str) -> "Tree":
        if subprocess.run is _ORIG_SUBPROCESS_RUN:
            raw = subprocess.run(
                ["git", "-C", str(git_dir), "ls-tree", "-r", "-z", revision, "--", *VENDORED_ROOTS],
                check=True, capture_output=True,
            ).stdout
            path_to_oid: dict[str, str] = {}
            for entry in raw.split(b"\0"):
                if not entry:
                    continue
                meta, _, name_b = entry.partition(b"\t")
                parts = meta.split()
                if len(parts) < 3:
                    continue
                path_to_oid[name_b.decode("utf-8", "replace")] = parts[2].decode("ascii")

            def read(path: str) -> bytes:
                oid = path_to_oid.get(path)
                if oid is not None:
                    return _read_git_blobs_batch(git_dir, [oid])[0]
                return subprocess.run(
                    ["git", "-C", str(git_dir), "show", f"{revision}:{path}"],
                    check=True, capture_output=True,
                ).stdout

            def read_many(paths: Iterable[str]) -> dict[str, bytes]:
                ordered = list(dict.fromkeys(paths))
                oids = [path_to_oid[p] for p in ordered if p in path_to_oid]
                known = [p for p in ordered if p in path_to_oid]
                blobs = _read_git_blobs_batch(git_dir, oids)
                out = dict(zip(known, blobs))
                for p in ordered:
                    if p not in out:
                        out[p] = read(p)
                return out

            return cls(path_to_oid.keys(), read, read_many=read_many)

        listed = subprocess.run(
            ["git", "-C", str(git_dir), "ls-tree", "-r", "--name-only", revision, "--", *VENDORED_ROOTS],
            check=True, capture_output=True, text=True,
        ).stdout.splitlines()

        def read(path: str) -> bytes:
            return subprocess.run(
                ["git", "-C", str(git_dir), "show", f"{revision}:{path}"],
                check=True, capture_output=True,
            ).stdout

        return cls(listed, read)

    def directories(self) -> dict[str, list[str]]:
        """pkg/<name> and vendor/<name> -> the paths of their files."""
        found: dict[str, list[str]] = {}
        for path in self.files:
            parts = path.split("/")
            if len(parts) >= 3 and parts[0] in VENDORED_ROOTS:
                found.setdefault("/".join(parts[:2]), []).append("/".join(parts[2:]))
        return found


_ORIG_SUBPROCESS_RUN = subprocess.run
_ZON_COMMENT_RE = re.compile(r'"(?:\\.|[^"\\\n])*(?:"|$)|(?P<comment>//[^\n]*)')


def _read_git_blobs_batch(git_dir: Path, oids: list[str]) -> list[bytes]:
    if not oids:
        return []
    payload = ("\n".join(oids) + "\n").encode("ascii")
    out = subprocess.run(
        ["git", "-C", str(git_dir), "cat-file", "--batch"],
        input=payload, check=True, capture_output=True,
    ).stdout
    results: list[bytes] = []
    pos = 0
    for oid in oids:
        nl = out.index(b"\n", pos)
        header = out[pos:nl].decode("ascii").split()
        if len(header) < 3 or header[1] == "missing":
            raise subprocess.CalledProcessError(1, ["git", "cat-file", "--batch"], stderr=f"missing {oid}".encode())
        size = int(header[2])
        body_start = nl + 1
        body_end = body_start + size
        results.append(out[body_start:body_end])
        pos = body_end + 1
    return results


def _drop_zon_comment(match: re.Match[str]) -> str:
    return "" if match.lastgroup == "comment" else match.group()


def strip_zon_comments(text: str) -> str:
    if "//" not in text:
        return "\n".join(text.splitlines())
    return _ZON_COMMENT_RE.sub(_drop_zon_comment, "\n".join(text.splitlines()))


def declared_dependencies(zon: bytes) -> set[str]:
    text = strip_zon_comments(zon.decode("utf-8", errors="replace"))
    names = set()
    for raw, body in ZON_DEPENDENCY.findall(text):
        if ZON_SOURCE.search(body):
            names.add(raw[2:-1] if raw.startswith('@"') else raw)
    return names


def validate_entries(vendored: dict, packages: dict) -> None:
    """Raise ValueError for a malformed "vendored" section."""
    if not isinstance(vendored, dict):
        raise ValueError("\"vendored\" must be an object")
    for key, entry in vendored.items():
        parts = key.split("/")
        if len(parts) != 2 or parts[0] not in VENDORED_ROOTS or not parts[1]:
            raise ValueError(f"vendored key must be pkg/<name> or vendor/<name>: {key}")
        if not isinstance(entry, dict) or set(entry) != {"covered_by", "files", "note"}:
            raise ValueError(f"vendored {key}: expected covered_by, files and note")
        if not isinstance(entry["note"], str) or not entry["note"].strip():
            raise ValueError(f"vendored {key}: the note must give the reason")
        covered_by = entry["covered_by"]
        kind, _, value = covered_by.partition(":")
        if covered_by != "ghostty" and not (kind in ("zig-dependency", "pinned") and value):
            raise ValueError(f"vendored {key}: unknown covered_by {covered_by!r}")
        if kind == "pinned" and value not in packages:
            raise ValueError(f"vendored {key}: pinned:{value} names no \"packages\" entry")
        if not isinstance(entry["files"], dict):
            raise ValueError(f"vendored {key}: files must be an object")
        for name, digests in entry["files"].items():
            if digests == "*":
                if covered_by != "ghostty":
                    raise ValueError(
                        f"vendored {key}/{name}: \"*\" is allowed only for covered_by ghostty"
                    )
                continue
            values = [digests] if isinstance(digests, str) else digests
            if not isinstance(values, list) or not values or not all(
                isinstance(value, str) and SHA256.fullmatch(value) for value in values
            ):
                raise ValueError(f"vendored {key}/{name}: expected sha256 values")


def check_tree(tree: Tree, vendored: dict) -> tuple[list[str], list[tuple[str, str]]]:
    """(problems, [(directory, pinned packages key)]) for one Ghostty tree."""
    problems: list[str] = []
    pinned: list[tuple[str, str]] = []
    directories = sorted(tree.directories().items())
    prefetched: dict[str, bytes] = {}
    if tree.read_many is not None:
        needed: list[str] = []
        for directory, files in directories:
            entry = vendored.get(directory)
            if entry is None:
                continue
            for name in files:
                if name.endswith((".zig", ".zon")):
                    continue
                reviewed = entry["files"].get(name)
                if reviewed is not None and reviewed != "*":
                    needed.append(f"{directory}/{name}")
            kind, _, _ = entry["covered_by"].partition(":")
            if kind == "zig-dependency" and "build.zig.zon" in files:
                needed.append(f"{directory}/build.zig.zon")
        if needed:
            prefetched = tree.read_many(needed)

    def read_bytes(rel_path: str) -> bytes:
        if rel_path in prefetched:
            return prefetched[rel_path]
        return tree.read(rel_path)

    for directory, files in directories:
        entry = vendored.get(directory)
        # A reviewed directory stays reviewed when upstream adds a license file
        # to it (pkg/simdutf at vt-1.0.1): its pinned texts can carry more
        # than the new file (simdutf's PyTorch notice), so they keep shipping.
        if entry is None and any(LICENSE_NAME.match(name.rsplit("/", 1)[-1]) for name in files):
            continue
        if entry is None:
            problems.append(f"{directory}: no license file and no \"vendored\" entry; {PIN_HINT}")
            continue
        for name in files:
            if name.endswith((".zig", ".zon")):
                continue
            reviewed = entry["files"].get(name)
            if reviewed is None:
                problems.append(f"{directory}/{name}: file not reviewed; {PIN_HINT}")
                continue
            if reviewed == "*":
                continue
            digest = hashlib.sha256(read_bytes(f"{directory}/{name}")).hexdigest()
            if digest not in ([reviewed] if isinstance(reviewed, str) else reviewed):
                problems.append(
                    f"{directory}/{name}: content {digest} is not a reviewed version; {PIN_HINT}"
                )
        kind, _, value = entry["covered_by"].partition(":")
        if kind == "zig-dependency":
            zon = f"{directory}/build.zig.zon"
            declared = declared_dependencies(read_bytes(zon)) if zon[len(directory) + 1:] in files else set()
            if value not in declared:
                problems.append(f"{directory}: build.zig.zon declares no dependency {value!r}; {PIN_HINT}")
        elif kind == "pinned":
            pinned.append((directory, value))
    return problems, pinned


def load_manifest(path: Path) -> tuple[dict, dict]:
    manifest = json.loads(path.read_text(encoding="utf-8"))
    packages, vendored = manifest["packages"], manifest.get("vendored", {})
    validate_entries(vendored, packages)
    return packages, vendored


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--source", type=Path, help="a Ghostty checkout")
    parser.add_argument("--git-dir", type=Path, help="a Ghostty git repository (with --rev)")
    parser.add_argument("--rev", help="the Ghostty commit to check in --git-dir")
    parser.add_argument("--manifest", type=Path, default=HERE / "pinned-licenses/MANIFEST.json")
    args = parser.parse_args(argv)
    if (args.source is None) == (args.git_dir is None) or (args.git_dir is not None) != (args.rev is not None):
        parser.error("pass --source, or --git-dir with --rev")
    _, vendored = load_manifest(args.manifest)
    tree = Tree.from_directory(args.source) if args.source else Tree.from_git(args.git_dir, args.rev)
    problems, pinned = check_tree(tree, vendored)
    for problem in problems:
        print(f"error: {problem}", file=sys.stderr)
    if problems:
        return 1
    label = args.source or f"{args.git_dir}@{args.rev}"
    print(f"vendored Ghostty directories covered in {label} ({len(pinned)} with pinned texts)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
