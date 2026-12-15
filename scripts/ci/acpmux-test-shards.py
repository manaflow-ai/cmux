#!/usr/bin/env python3
"""Print the acpmux lib test shards (crates/acpmux/build.rs `test_shards`) that hold the tests a
filter names, comma-separated, for ACPMUX_TEST_SHARD.

    acpmux-test-shards.py cmux_next_      ->  rest

Each in-crate test module of acpmux is declared under `#[cfg(all(test, acpmux_tests_<shard>))]`.
For every source file whose test functions' names contain the filter, this finds that gate: on the
inline `mod tests {` in the file itself, or on the `#[path = "..."]` declaration of the file in
another source file, or the `#![cfg(acpmux_tests_<shard>)]` a file opens with. Where it reads no
gate (a file declared from another test file, a seam), the file's place names the shard, as
tests/test_ci_acpmux_test_shards.py holds every module to: its top-level module (hub, server, cli),
everything else rest. A filter that names no test at all prints `none`.

    acpmux-test-shards.py --each A B   ->  one `FILTER<TAB>SHARDS` line per filter, one tree read

run-v2-gates.sh builds its acpmux-lib gates one shard at a time with --each: the unsharded lib
test rustc peaks past 19 GiB and a 16 GiB runner killed it (signal 9, run 46511824193).
"""

from __future__ import annotations

import pathlib
import re
import sys

# The shard cfg may follow other top-level cfgs: `#[cfg(all(test, unix, acpmux_tests_rest))]`.
# Requiring `, ` before `acpmux_tests_` ensures `not(acpmux_tests_...)` and `any(acpmux_tests_...)` do not match.
GATE = re.compile(r"#\[cfg\(all\(test,\s*(?:[^\n]*?,\s*)?acpmux_tests_(\w+)(?:,\s*[^\n]*)?\)\)\]")


INNER = re.compile(r"\A(?:\s*//[^\n]*\n)*\s*#!\[cfg\(acpmux_tests_(\w+)\)\]")
SHARDS = ("hub", "server", "cli")


def read_tree(src: pathlib.Path) -> dict[pathlib.Path, str]:
    return {f: f.read_text(encoding="utf-8", errors="replace") for f in sorted(src.rglob("*.rs"))}


def place_shard(src: pathlib.Path, f: pathlib.Path) -> str:
    top = f.relative_to(src).parts[0].removesuffix(".rs")
    return top if top in SHARDS else "rest"


def shards_for(src: pathlib.Path, needle: str, texts: dict[pathlib.Path, str] | None = None) -> set[str] | None:
    test_fn = re.compile(r"\bfn\s+\w*" + re.escape(needle) + r"\w*\s*\(")
    if texts is None:
        texts = read_tree(src)
    found: set[str] = set()
    for f, text in texts.items():
        if not test_fn.search(text):
            continue
        inner = INNER.match(text)
        if inner:
            found.add(inner.group(1))
            continue
        # An inline test module: the gate sits in this file, above a `mod ... {` before the test.
        first = test_fn.search(text).start()
        inline = [m for m in GATE.finditer(text) if m.start() < first]
        declared = []
        for other, other_text in texts.items():
            for m in re.finditer(r'#\[path\s*=\s*"([^"]+)"\]', other_text):
                if (other.parent / m.group(1)).resolve() == f.resolve() or (
                    other.parent / other.stem / m.group(1)
                ).resolve() == f.resolve():
                    gates = list(GATE.finditer(other_text[: m.start()]))
                    # The gate is the attribute line right above the #[path] (attributes stack).
                    if gates and other_text[gates[-1].end() : m.start()].strip() == "":
                        declared.append(gates[-1].group(1))
                    else:
                        declared.append(place_shard(src, f))
        # Declared by name (`mod persisted_format_tests;`) in its directory's module file.
        for parent in (f.parent / "mod.rs", f.parent / "lib.rs", f.parent.with_suffix(".rs")):
            if parent == f or parent not in texts:
                continue
            for m in re.finditer(
                r"((?:#\[[^\]]*\]\s*)*)(?:pub(?:\([^)]*\))?\s+)?mod\s+" + re.escape(f.stem) + r"\s*;",
                texts[parent],
            ):
                gate = GATE.search(m.group(1))
                declared.append(gate.group(1) if gate else place_shard(src, f))
        if declared:
            found.update(declared)
        elif inline:
            found.update(m.group(1) for m in inline)
        else:
            found.add(place_shard(src, f))
    return found


def main() -> int:
    args = sys.argv[1:]
    each = bool(args) and args[0] == "--each"
    if each:
        args = args[1:]
    if not args or (not each and len(args) != 1):
        print(__doc__, file=sys.stderr)
        return 2
    root = pathlib.Path(__file__).resolve().parents[2]
    src = root / "cmux-tui/crates/acpmux/src"
    texts = read_tree(src)
    for needle in args:
        shards = shards_for(src, needle, texts)
        # Keep the existing CI gate selection unchanged until the finer partition has inventory proof.
        legacy = {"rest" if shard == "harness" else shard for shard in shards} if shards else set()
        placed = ",".join(sorted(legacy)) if legacy else "none"
        print(f"{needle}\t{placed}" if each else placed)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
