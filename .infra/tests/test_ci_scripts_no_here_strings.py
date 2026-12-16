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

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HERE_STRING = re.compile(r"(?<!<)<<<(?!<)")
# Quoted text is data, not redirection: `end="# <<< block"` or `sed -n '/>>>/,/<<</p'` holds no here-string.
QUOTED = re.compile(r"'[^']*'|\"(?:[^\"\\]|\\.)*\"")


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


def here_strings(text: str) -> list[int]:
    return [
        n
        for n, line in enumerate(text.splitlines(), 1)
        if not line.lstrip().startswith("#") and HERE_STRING.search(QUOTED.sub("''", line))
    ]


class NoHereStrings(unittest.TestCase):
    def test_the_check_finds_here_strings_and_only_them(self) -> None:
        self.assertEqual(here_strings('done <<< "$x"\nwc -l <<<"$y"\n'), [1, 2])
        self.assertEqual(here_strings("cat <<EOF\nx\nEOF\n# a <<< in a comment\necho '<<<<'\n"), [])
        # scripts/measure (cmux's own tree): `<<<` inside quotes is data.
        self.assertEqual(here_strings('end="# <<< walk $$"\nsed -n \'/^# >>> f/,/^# <<< f/p\' x\n'), [])
        self.assertEqual(here_strings('grep -q x <<< "$y"\nread a <<<\'lit\'\n'), [1, 2])

    def test_no_here_strings_in_scripts(self) -> None:
        found = []
        for path in shell_files():
            for n in here_strings(path.read_text(errors="replace")):
                found.append(f"{path.relative_to(ROOT)}:{n}")
        self.assertEqual(found, [], "here-strings hang bash on macOS 27; use `< <(printf '%s\\n' \"$x\")`")


if __name__ == "__main__":
    unittest.main()
