#!/usr/bin/env python3
"""Print the one test product a `swift test --filter` can match, for `--test-product`; print nothing when unsure.

    swift_test_product.py PACKAGE_DIR FILTER

SwiftPM builds one bundle per test target, and `swift test --skip-build --filter X` starts every one of them to ask for
X. In CmuxNext that is about 35 processes per suite, 1 to 2.5 minutes for a suite whose tests take a second (2026-12-25: 47
of the 210 main-thread-heavy suites had started when their step's 60 minutes were over). With `--test-product` only the named
target's bundle starts.

FILTER is a suite filter as the lanes write it: Target, Target.Suite, Target.Suite/test, Suite or Suite/test, with or without
a leading ^ and escaped dots. `swift test` matches it unanchored, so a bare name is given a product only when the test
sources of exactly one target hold that name anywhere but in a comment line, which names no test (3 of 28 suites started
every bundle, about 100 s more each, because a comment of another target mentions them). The product must be built. In every other case nothing is
printed, and the caller runs every bundle, as before.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

PRODUCTS = Path(".build") / "out" / "Products" / "Debug"
WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
COMMENT_LINE = re.compile(r"^[ \t]*//.*$", re.M)


def holds(target: Path, word: str) -> bool:
    texts = (path.read_text(encoding="utf-8", errors="replace") for path in target.rglob("*.swift"))
    return any(word in text and word in COMMENT_LINE.sub("", text) for text in texts)


def product_of(package: Path, wanted: str) -> str | None:
    word = re.split(r"[./]", wanted.removeprefix("^").replace("\\", ""), maxsplit=1)[0]
    tests = package / "Tests"
    if not WORD.fullmatch(word) or not tests.is_dir():
        return None
    targets = sorted(path for path in tests.iterdir() if path.is_dir())
    found = [path.name for path in targets if word in path.name]
    if not found:
        found = [path.name for path in targets if holds(path, word)]
    elif word not in found:
        return None  # part of a target's name: it may be a suite's name elsewhere too
    if len(found) != 1 or not (package / PRODUCTS / f"{found[0]}.xctest").is_dir():
        return None
    return found[0]


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    if (product := product_of(Path(argv[0]), argv[1])) is not None:
        print(product)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
