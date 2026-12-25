#!/usr/bin/env python3
"""Guard: no bash here-string (`<<<`) in the CI shell scripts cmux-infra ships to cmux.

cmux's tests/test_shell_no_here_strings.py refuses a here-string anywhere under cmux scripts/ (a here-string can hang
bash 5.x on macOS 27 when it meets a pipe). cmux reads scripts/ci/** from this repo through ci-stable, so a
here-string added here turns that cmux test red on every cmux pull request and on cmux's base, where no cmux change
can fix it. This copy catches it before ci-stable carries it over.

Write `cmd < <(printf '%s\\n' "$x")` instead (under `set -u`, `${x-}`), and keep a process substitution away from
the gap between `cmd &` and `$!`.
"""

from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def shell_files() -> list[Path]:
    out = []
    for path in sorted((ROOT / "scripts").rglob("*")):
        if not path.is_file():
            continue
        if path.suffix in {".sh", ".bash", ".bats"}:
            out.append(path)
            continue
        try:
            with path.open("rb") as f:
                first = f.readline(200)
        except OSError:
            continue
        if first.startswith(b"#!") and b"bash" in first:
            out.append(path)
    return out


# Quoted text is data, not redirection: `end="# <<< block"` or `sed -n '/>>>/,/<<</p'` holds no here-string. The
# `$( ... )` inside a double-quoted string is code again: `x="$(awk '...' <<<"$y")"` holds one.
def _code_hits(line: str, i: int, close: str) -> tuple[int, int]:
    """Here-strings in LINE from I up to the unquoted CLOSE (`)`, or "" for the line's end), and the index after it
    (-1: it never came). A quote with no end on this line closes one opened above, so it is stepped over."""
    hits = 0
    while i < len(line):
        c = line[i]
        if c == "\\":
            i += 2
        elif c == close:
            return hits, i + 1
        elif c == "'" and (end := line.find("'", i + 1)) >= 0:
            i = end + 1
        elif c == '"' and (inner := _string_hits(line, i + 1))[1] >= 0:
            hits, i = hits + inner[0], inner[1]
        elif c == "(" and (inner := _code_hits(line, i + 1, ")"))[1] >= 0:
            hits, i = hits + inner[0], inner[1]
        elif c == "<":
            run = len(line) - i - len(line[i:].lstrip("<"))
            hits, i = hits + (run == 3), i + run
        else:
            i += 1
    return hits, -1 if close else i


def _string_hits(line: str, i: int) -> tuple[int, int]:
    """Here-strings in the `$( ... )` parts of a double-quoted string, and the index after its end (-1: no end)."""
    hits = 0
    while i < len(line):
        if line[i] == "\\":
            i += 2
        elif line[i] == '"':
            return hits, i + 1
        elif line.startswith("$(", i) and (inner := _code_hits(line, i + 2, ")"))[1] >= 0:
            hits, i = hits + inner[0], inner[1]
        else:
            i += 1
    return hits, -1


def here_strings(text: str) -> list[int]:
    return [
        n
        for n, line in enumerate(text.splitlines(), 1)
        if "<<<" in line and not line.lstrip().startswith("#") and _code_hits(line, 0, "")[0]
    ]


class NoHereStrings(unittest.TestCase):
    def test_the_check_finds_here_strings_and_only_them(self) -> None:
        self.assertEqual(here_strings('done <<< "$x"\nwc -l <<<"$y"\n'), [1, 2])
        self.assertEqual(here_strings("cat <<EOF\nx\nEOF\n# a <<< in a comment\necho '<<<<'\n"), [])
        # scripts/measure (cmux's own tree): `<<<` inside quotes is data.
        self.assertEqual(here_strings('end="# <<< walk $$"\nsed -n \'/^# >>> f/,/^# <<< f/p\' x\n'), [])
        self.assertEqual(here_strings('grep -q x <<< "$y"\nread a <<<\'lit\'\n'), [1, 2])

    def test_a_command_substitution_in_a_string_is_code(self) -> None:
        # feat-parity-check.sh line 791 (2026-12-25): this guard passed it, and cmux's own test was red on every tip.
        self.assertEqual(here_strings('now="$(awk \'NR==1 { print $1 }\' <<<"$refs")"\n'), [1])
        self.assertEqual(here_strings('v="$(head -n1 <<<"$runs")"\ndiff <(sort <<<"$a") b\n'), [1, 2])
        self.assertEqual(here_strings('v="$(echo "a <<< b")"\nx="a \\" <<< b"\n'), [])
        # The end of a quote opened on a line above.
        self.assertEqual(here_strings("}' <<<\"$x\"\n"), [1])

    def test_no_here_strings_in_scripts(self) -> None:
        found = []
        for path in shell_files():
            for n in here_strings(path.read_text(errors="replace")):
                found.append(f"{path.relative_to(ROOT)}:{n}")
        self.assertEqual(found, [], "here-strings hang bash on macOS 27; use `< <(printf '%s\\n' \"$x\")`")


if __name__ == "__main__":
    unittest.main()
