#!/usr/bin/env python3
"""Rust test files no test binary holds: they never run, and nothing says so.

A crate with `autotests = false` builds only the `[[test]]` targets its Cargo.toml names, mostly one binary
(tests/it/main.rs) with a `#[path = "../NAME.rs"] mod NAME;` for each file. A new tests/NAME.rs without that line is
never compiled. Each such crate has a test for this, `every_test_file_in_tests_is_registered`, but it lives in that
same binary, which CI does not run for most of them: Native/OptChat/optchat-chief/tests/usage_limit_pause.rs (#87582)
sat unrun from 2026-12-21. This reads the files only, for every crate at once, and compiles nothing.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tomllib
from pathlib import Path

# A crate whose list a build script writes from the folder: it cannot miss a file.
GENERATED = {"cmux-tui/crates/cmux-tui": "tests/it/modules/build.rs"}
COMMENT = re.compile(r"/\*.*?\*/|//[^\n]*", re.S)
MOD = re.compile(r'((?:#\[[^\]]*\]\s*)*)(?:pub(?:\([^)]*\))?\s+)?mod\s+(\w+)\s*;|include!\(\s*"([^"]+)"\s*\)')
PATH = re.compile(r'#\[path\s*=\s*"([^"]+)"\]')


def missing(roots: list[Path], wanted: set[Path]) -> set[Path]:
    """The files of `wanted` that are in no test binary at `roots`. A binary's modules, and theirs, are read level by
    level, and only while a file is still missing: mostly the roots alone answer."""
    left, seen, level = wanted - set(roots), set(), set(roots)
    while level and left:
        seen |= level
        named: set[Path] = set()
        for path in level:
            if not path.is_file():
                continue
            here = path.parent
            bases = {here, here if path in roots or path.stem == "mod" else here / path.stem}
            for attributes, name, included in MOD.findall(COMMENT.sub("", path.read_text(encoding="utf-8", errors="replace"))):
                given = PATH.search(attributes)
                if given or included:
                    named.add(Path(os.path.normpath(here / (given[1] if given else included))))
                else:
                    named |= {base / tail for base in bases for tail in (f"{name}.rs", f"{name}/mod.rs")}
        left -= named
        level = named - seen
    return left


def problems(root: Path, tracked: list[str]) -> tuple[list[str], int, int]:
    """(what to fix, crates read, test files read) for the tracked Cargo.toml and tests/*.rs files under `root`."""
    tests: dict[str, list[str]] = {}
    for f in tracked:
        folder, _, name = f.rpartition("/")
        if name.endswith(".rs") and folder.endswith("/tests"):
            tests.setdefault(folder.removesuffix("/tests"), []).append(name)
    out, crates, files = [], 0, 0
    for crate, names in sorted(tests.items()):
        manifest = root / crate / "Cargo.toml"
        if not manifest.is_file():
            continue
        text = manifest.read_text(encoding="utf-8")
        if "autotests" not in text:
            continue
        data = tomllib.loads(text)
        if data.get("package", {}).get("autotests", True):
            continue
        crates, files = crates + 1, files + len(names)
        if crate in GENERATED and (root / crate / GENERATED[crate]).is_file():
            continue
        roots = [Path(os.path.normpath(root / crate / t.get("path", f"tests/{t['name']}.rs"))) for t in data.get("test", [])]
        main = f"{crate}/tests/it/main.rs"
        for name in sorted(p.name for p in missing(roots, {root / crate / "tests" / name for name in names})):
            stem = name.removesuffix(".rs")
            add = (f'add `#[path = "../{name}"] mod {stem};` to {main}' if (root / main).is_file()
                   else f'add `[[test]]` with `name = "{stem}"` and `path = "tests/{name}"` to {crate}/Cargo.toml')
            out.append(f"{crate}/tests/{name}: no test binary holds this file, so its tests never run: {add}")
    return out, crates, files


def main() -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n")[0])
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    root = parser.parse_args().repo.resolve()
    tracked = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", "*/tests/*.rs"],
                             check=True, capture_output=True, text=True).stdout.split("\0")
    out, crates, files = problems(root, tracked)
    for line in out:
        print(f"::error::{line}")
    if not crates:
        print("::error::unregistered-rust-tests: found no crate with `autotests = false`: the search is broken")
        return 1
    print(f"unregistered-rust-tests: {files} test files in {crates} crates, {len(out)} in no test binary")
    return 1 if out else 0


if __name__ == "__main__":
    sys.exit(main())
