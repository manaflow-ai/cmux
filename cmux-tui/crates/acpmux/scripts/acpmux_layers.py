#!/usr/bin/env python3
"""acpmux's module layers for the crate split (RFD 0280): list and ratchet references that point up.

cmux-tui/crates/acpmux/layers.toml names each top-level module's layer: base < hub < cli < top. A
module that the file does not name is base. A reference is a `crate::MODULE` path (or a name in a
`use crate::{...}` group) in a file under src/; the file's module is the first path component under
src/ (`hub/x.rs` is hub, `config.rs` and `config_tests.rs` are config). The reference points up when
MODULE's layer is above the file's.

    acpmux_layers.py list [--to LAYER] [--from LAYER] [--counts]
    acpmux_layers.py check --base-rev REV  # exit 1 when there are more than at REV (CI: HEAD^1)
    acpmux_layers.py of MODULE # print a module's layer

Each crate cut needs zero references from the layers it moves into the layers it leaves behind.

The ratchet is measured, not stored: `check` counts the references at the base revision (the base's own
layers.toml and src/) and at the working tree, and fails only when the tree has more. No file holds the
count, so the split's parallel cuts never conflict on it (RFD 0212); a cut that removes references
needs no edit to say so.
"""
from __future__ import annotations

import argparse
import collections
import os
import re
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
CRATE = ROOT / "cmux-tui/crates/acpmux"
SRC = CRATE / "src"
ORDER = ["base", "hub", "cli", "top"]
PATH_RE = re.compile(r"\bcrate::([a-z_][a-z0-9_]*)((?:::[A-Za-z_][A-Za-z0-9_]*)*)")
GROUP_RE = re.compile(r"\buse\s+crate::\{", re.S)
COMMENT_RE = re.compile(r"^\s*//")


def use_root(root: Path) -> None:
    """Point the module at another checkout's acpmux (the base revision's, extracted)."""
    global ROOT, CRATE, SRC
    ROOT = root
    CRATE = ROOT / "cmux-tui/crates/acpmux"
    SRC = CRATE / "src"


def load() -> dict[str, str]:
    data = tomllib.loads((CRATE / "layers.toml").read_text())
    layer = {}
    for name in ORDER[1:]:
        for module in data.get(name, []):
            layer[module] = name
    return layer


def modules() -> set[str]:
    return set(lib_modules())


DECL_RE = re.compile(
    r"(?P<attrs>(?:[ \t]*(?:///[^\n]*|//[^\n]*|#\[[^\n]*\])\n)*)"
    r"(?P<indent>[ \t]*)(?P<vis>pub(?:\([^)]*\))?\s+)?mod\s+(?P<name>\w+)\s*(?P<end>;|\{)",
)
PATH_ATTR_RE = re.compile(r'#\[path\s*=\s*"([^"]+)"\]')


def lib_modules() -> dict[str, str | None]:
    """lib.rs's top-level `mod` declarations: name -> its `#[path]`, if any (inline ones: None)."""
    out = {}
    for m in DECL_RE.finditer((SRC / "lib.rs").read_text()):
        if m.group("indent"):
            continue
        path = PATH_ATTR_RE.search(m.group("attrs"))
        out.setdefault(m.group("name"), path.group(1) if path else None)
    return out


def _path_closure(start: list[Path]) -> set[Path]:
    """`start` and every file their `#[path]`s name, transitively (inside src/ only)."""
    files: set[Path] = set()
    todo = list(start)
    src = SRC.resolve()
    while todo:
        f = todo.pop()
        if f in files:
            continue
        files.add(f)
        if f.suffix != ".rs":
            continue
        for m in PATH_ATTR_RE.finditer(f.read_text(errors="replace")):
            target = (f.parent / m.group(1)).resolve()
            if not target.exists() and f.name != "mod.rs":
                target = (f.with_suffix("") / m.group(1)).resolve()
            if target.exists() and src in target.parents:
                todo.append(target)
    return files


_CLAIMS: dict[str, dict[Path, set[str]]] = {}


def explicit_claims() -> dict[Path, set[str]]:
    """file -> the top-level modules that name it: their own file (lib.rs's `#[path]`, `m.rs` or
    `m/mod.rs`) and what its `#[path]`s name, transitively. A module promoted out of `cli`
    keeps its file in `cli/` (`#[path = "cli/place.rs"] pub mod place;`), and a server module
    can keep a file in `tailnet/`: those files are theirs, not the folder's module's."""
    key = str(SRC.resolve())
    if key not in _CLAIMS:
        claims: dict[Path, set[str]] = {}
        for name, path_attr in lib_modules().items():
            if path_attr:
                root = SRC / path_attr
            else:
                root = next((c for c in (SRC / f"{name}.rs", SRC / name / "mod.rs") if c.is_file()), None)
            if root is None or not root.is_file():
                continue
            for f in _path_closure([root.resolve()]):
                claims.setdefault(f, set()).add(name)
        _CLAIMS[key] = claims
    return _CLAIMS[key]


def module_files(name: str, path_attr: str | None) -> list[Path]:
    """Every file of top-level module `name`: its file, its folder, and what its `#[path]`s name.
    A file in the folder that another module names as its own ([`explicit_claims`]) is that
    module's, not this one's."""
    roots = []
    if path_attr:
        roots.append(SRC / path_attr)
        folder = (SRC / path_attr).with_suffix("")
        if folder.is_dir():
            roots.append(folder)
    else:
        roots += [c for c in (SRC / f"{name}.rs", SRC / name) if c.exists()]
    claims = explicit_claims()
    todo: list[Path] = []
    for r in roots:
        if r.is_file():
            todo.append(r.resolve())
            continue
        for p in r.rglob("*"):
            if not p.is_file():
                continue
            owners = claims.get(p.resolve(), set())
            if owners and name not in owners:
                continue
            todo.append(p.resolve())
    return sorted(_path_closure(todo))


def ownership() -> dict[str, str]:
    """src-relative file -> the top-level module whose tree it is in (lib.rs declarations, `#[path]`s followed)."""
    owners: dict[str, str] = {}
    src = SRC.resolve()
    for name, path_attr in lib_modules().items():
        for f in module_files(name, path_attr):
            owners.setdefault(f.relative_to(src).as_posix(), name)
    return owners


def owner(rel: str, owners: dict[str, str], known: set[str]) -> str:
    if rel in owners:
        return owners[rel]
    first = rel.split("/")[0]
    stem = first[:-3] if first.endswith(".rs") else first
    base = re.sub(r"_tests$", "", stem)
    return base if base in known else stem


def group_names(text: str, start: int) -> list[tuple[int, str]]:
    """Top-level names in the `use crate::{...}` group that opens at `start` (the `{`), with offsets."""
    depth, i, names, token_start = 0, start, [], None
    while i < len(text):
        ch = text[i]
        if ch == "{":
            depth += 1
            if depth == 1:
                token_start = i + 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                names.append(token_start)
                break
        elif ch == "," and depth == 1:
            names.append(token_start)
            token_start = i + 1
        i += 1
    out = []
    for offset in names:
        match = re.match(r"\s*([a-z_][a-z0-9_]*)", text[offset:])
        if match:
            out.append((offset + match.start(1), match.group(1)))
    return out


def upward() -> list[tuple[str, str, str, int, str]]:
    layer = load()
    known = modules()
    owners = ownership()
    level = {name: ORDER.index(layer.get(name, "base")) for name in known}
    rows = []
    for dirpath, _, files in os.walk(SRC):
        for file in files:
            if not file.endswith(".rs"):
                continue
            path = Path(dirpath) / file
            rel = path.relative_to(SRC).as_posix()
            mine = owner(rel, owners, known)
            if mine not in level:
                continue
            text = path.read_text(errors="replace")
            starts = [0] + [m.end() for m in re.finditer("\n", text)]

            def line_of(offset: int) -> int:
                lo, hi = 0, len(starts) - 1
                while lo < hi:
                    mid = (lo + hi + 1) // 2
                    if starts[mid] <= offset:
                        lo = mid
                    else:
                        hi = mid - 1
                return lo + 1

            hits = [(m.start(), m.group(1), m.group(1) + m.group(2)) for m in PATH_RE.finditer(text)]
            for group in GROUP_RE.finditer(text):
                for offset, name in group_names(text, group.end() - 1):
                    hits.append((offset, name, name + " (use group)"))
            for offset, target, item in hits:
                if target == mine or target not in level or level[target] <= level[mine]:
                    continue
                line_start = starts[line_of(offset) - 1]
                if COMMENT_RE.match(text[line_start:offset]):
                    continue
                rows.append((ORDER[level[mine]], ORDER[level[target]], rel, line_of(offset), item))
    rows.sort()
    return rows


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    listing = sub.add_parser("list")
    listing.add_argument("--to")
    listing.add_argument("--from", dest="from_")
    listing.add_argument("--counts", action="store_true")
    checking = sub.add_parser("check")
    checking.add_argument("--base-rev", required=True, help="the revision whose count this tree may not exceed (CI: HEAD^1)")
    of = sub.add_parser("of")
    of.add_argument("module")
    args = parser.parse_args()
    if args.cmd == "of":
        print(load().get(args.module, "base"))
        return 0
    rows = upward()
    if args.cmd == "list":
        rows = [r for r in rows if (not args.to or r[1] == args.to) and (not args.from_ or r[0] == args.from_)]
        if args.counts:
            for (a, b), n in sorted(collections.Counter((r[0], r[1]) for r in rows).items()):
                files = len({r[2] for r in rows if (r[0], r[1]) == (a, b)})
                print(f"{a} -> {b}: {n} references in {files} files")
            return 0
        for a, b, rel, line, item in rows:
            print(f"{a}->{b}\tsrc/{rel}:{line}\t{item}")
        return 0
    return check(rows, args.base_rev)


def key(row: tuple[str, str, str, int, str]) -> tuple[str, str, str, str]:
    """A reference without its line, so an edit above it does not make it new."""
    return row[0], row[1], row[2], row[4]


def rows_at(rev: str) -> list[tuple[str, str, str, int, str]]:
    """upward() over REV's acpmux src/ and layers.toml, read with `git archive` (no checkout)."""
    here = ROOT
    with tempfile.TemporaryDirectory(prefix="acpmux-layers-") as tmp:
        archive = subprocess.run(
            ["git", "-C", str(here), "archive", "--format=tar", rev, "--", "cmux-tui/crates/acpmux/src", "cmux-tui/crates/acpmux/layers.toml"],
            check=True,
            capture_output=True,
        ).stdout
        subprocess.run(["tar", "-x", "-C", tmp], input=archive, check=True)
        use_root(Path(tmp))
        try:
            return upward()
        finally:
            use_root(here)


def check(rows: list[tuple[str, str, str, int, str]], base_rev: str) -> int:
    base = rows_at(base_rev)
    count, allowed = len(rows), len(base)
    if count > allowed:
        new = collections.Counter(map(key, rows)) - collections.Counter(map(key, base))
        print(f"acpmux layers: {count} references point up, {count - allowed} more than {base_rev} has ({allowed}).", file=sys.stderr)
        print("A module uses its own layer and the layers below it (RFD 0280). The ones this change adds:", file=sys.stderr)
        for a, b, rel, item in sorted(new.elements()):
            print(f"  {a}->{b}\tsrc/{rel}\t{item}", file=sys.stderr)
        print("Move the item down to the module's layer (keep a `pub use` at the old path), or move the", file=sys.stderr)
        print("module up in cmux-tui/crates/acpmux/layers.toml if nothing below uses it.", file=sys.stderr)
        return 1
    print(f"acpmux layers: {count} upward references ({base_rev} has {allowed}).")
    return 0

if __name__ == "__main__":
    sys.exit(main())
