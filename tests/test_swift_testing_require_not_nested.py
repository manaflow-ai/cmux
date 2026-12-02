#!/usr/bin/env python3
"""Detect recursive #require and #expect expansions in Swift Testing arguments.

Some Swift toolchains reject a macro call inside the arguments of the same
macro. This includes calls inside closures passed to a function under test.
The Linux preflight checks the source before the Swift test targets compile.
"""

from __future__ import annotations

import re
import subprocess
import sys
from collections.abc import Iterator
from functools import cache
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
MACROS = ("#require", "#expect")
TOKEN = re.compile(
    r'//[^\n]*|/\*|(?P<hashes>\#*)(?P<quote>"""|")|(?P<regex_hashes>#+)/'
    r'|#(?:require|expect)\b|[()/\#]|[^\s\#"/()]+'
)
BLOCK = re.compile(r"/\*|\*/")
BARE_REGEX = re.compile(r"/(?![\s/*])(?:\\.|[^\n/\\\[]|\[(?:\\.|[^\n\]\\])*\])+(?<!\s)/")
REGEX_PREFIX_SYMBOLS = "([{,:;=!&|?+-*<>%^~"
REGEX_PREFIX_WORDS = {
    "return", "case", "in", "where", "throw", "try", "await", "if", "guard", "while", "else",
}


def tracked_swift_files() -> list[str]:
    return subprocess.run(
        ["git", "ls-files", "-z", "*.swift"],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.split("\0")[:-1]


@cache
def string_tokens(quote: str, hashes: str) -> re.Pattern[str]:
    return re.compile(
        re.escape(quote + hashes) + r"|\\" + re.escape(hashes) + r"(?:(?P<interpolation>\()|.)"
        + (r"|\n" if quote == '"' else "")
    )


@cache
def extended_regex_end(hashes: str) -> re.Pattern[str]:
    return re.compile(r"\\[\s\S]|(?P<end>/)" + re.escape(hashes))


class SwiftTokens:
    """Significant tokens with source offsets. String interpolation contains code."""

    def __init__(self, text: str):
        self.text = text
        self.index = 0

    def skip_block_comment(self) -> None:
        depth = 1
        for match in BLOCK.finditer(self.text, self.index):
            depth += 1 if match.group() == "/*" else -1
            if depth == 0:
                self.index = match.end()
                return
        self.index = len(self.text)

    def string(self, quote: str, hashes: str) -> Iterator[tuple[int, str]]:
        pattern = string_tokens(quote, hashes)
        while match := pattern.search(self.text, self.index):
            self.index = match.end()
            if match["interpolation"]:
                yield match.end() - 1, "("
                yield from self.code(interpolation=True)
            elif not match.group().startswith("\\"):
                return
        self.index = len(self.text)

    def code(self, *, interpolation: bool = False) -> Iterator[tuple[int, str]]:
        depth = 0
        previous = ""
        while match := TOKEN.search(self.text, self.index):
            token = match.group()
            offset = match.start()
            self.index = match.end()
            if token.startswith("//"):
                continue
            if token == "/*":
                self.skip_block_comment()
                continue
            if match["quote"]:
                yield offset, "<literal>"
                yield from self.string(match["quote"], match["hashes"])
                token = "<literal>"
            elif match["regex_hashes"]:
                for end in extended_regex_end(match["regex_hashes"]).finditer(self.text, self.index):
                    if end["end"]:
                        self.index = end.end()
                        break
                else:
                    self.index = len(self.text)
                token = "<literal>"
                yield offset, token
            elif (token == "/" and (previous[-1:] in REGEX_PREFIX_SYMBOLS or previous in REGEX_PREFIX_WORDS)
                  and (regex := BARE_REGEX.match(self.text, offset))):
                self.index = regex.end()
                token = "<literal>"
                yield offset, token
            else:
                yield offset, token
                if interpolation:
                    if token == ")" and depth == 0:
                        return
                    depth += (token == "(") - (token == ")")
            previous = token


SELF_CHECKS = (
    # (Swift source, lines the lint must report)
    ('let a = try #require(f(try #require(g())))\n', [1]),
    ('let a = try #require(s.range(of: "f(x"))\nlet b = try #require(s.range(of: "y"))\n', []),
    ('let a = try #require(s.range(of: "q\\"("))\nlet b = try #require(t)\n', []),
    ('let a = try #require(parse("""\n  {"a": "(", "b": 1}\n  """))\nlet b = try #require(t)\n', []),
    ('let a = try #require(parse("""\n  x\n  """, try #require(y)))\n', [1]),
    ('let id = try #require(s.firstMatch(of: /"id":"([^"]+)"/)).1\nlet b = try #require(t)\n', []),
    ('let a = try #require(x / 2 > 1 ? f(try #require(y)) : 0)\n', [1]),
    ('#expect(pages.defers("p1/chat") {\n'
     '    #expect(marks.last == "launch.deferred_pages_resume")\n'
     '    shown.append("chat")\n'
     '})\n', [1]),
    ('#expect(matches(#"bare " quote and (#expect(fake))"#))\n#expect(real)\n', []),
    ('#expect(matches(##"""\n "# and (#expect(fake))\n """##))\n#expect(real)\n', []),
    ('// #expect(fake\n#expect(real)\n#expect(other)\n', []),
    ('#expect(value /* ) /* nested */ #expect(fake) */)\n', []),
    ('#expect(/* ) */ f(#expect /* argument */ (real)))\n', [1]),
    ('#expect(try #require(value))\n', []),
    (r'#expect("literal #expect(fake) and \"quoted\"")', []),
    (r'#expect("\(format("x", #expect(real)))" == "x")', [1]),
    (r'#expect(#"\#(format("x", #expect(real)))"# == "x")', [1]),
    ('#expect(text.contains(#/#expect(fake)/#))\n#expect(real)\n', []),
    ('#expect(\n    f(#expect(\n        g(#expect(real)))))\n', [1, 2]),
    ('#expectation(#expect(real))\n#expect(other)\n', []),
)



def nested_macros(text: str) -> list[tuple[int, str]]:
    if all(text.count(macro) < 2 for macro in MACROS):
        return []

    scopes: list[str] = []
    active: dict[str, list[int]] = {macro: [] for macro in MACROS}
    offenders: set[tuple[int, str]] = set()
    previous_offset, previous = 0, ""
    for offset, token in SwiftTokens(text).code():
        if token == "(":
            macro = previous if previous in active else ""
            scopes.append(macro)
            if macro:
                if active[macro]:
                    offenders.add((active[macro][-1], macro))
                active[macro].append(previous_offset)
        elif token == ")" and scopes:
            macro = scopes.pop()
            if macro:
                active[macro].pop()
        previous_offset, previous = offset, token

    return [(text.count("\n", 0, offset) + 1, macro) for offset, macro in sorted(offenders)]


def main() -> int:
    for source, want in SELF_CHECKS:
        lines = [line for line, _ in nested_macros(source)]
        if lines != want:
            print(f"self-check failed: {source!r} reported {lines}, wanted {want}", file=sys.stderr)
            return 1
    offenders: list[str] = []
    for path in tracked_swift_files():
        try:
            text = (ROOT / path).read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        offenders.extend(f"{path}:{line}: {macro}" for line, macro in nested_macros(text))

    if offenders:
        print("Swift Testing macros nested inside arguments to the same macro:", file=sys.stderr)
        for offender in offenders:
            print(f"  - {offender}", file=sys.stderr)
        print(
            "\nMove the inner assertion outside the outer macro. For a #require value, "
            "bind it to a local first. For a closure, evaluate the call in a local "
            "before asserting on its result.",
            file=sys.stderr,
        )
        return 1

    print("no nested Swift Testing #require or #expect macros")
    return 0


if __name__ == "__main__":
    sys.exit(main())
