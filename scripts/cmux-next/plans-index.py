#!/usr/bin/env python3
"""An index of plans/cmux-next: one line per doc and folder, from its title (CMUX-2259).

Each line links the doc and says its title (its first `# ` heading, else its first line of text), and names the
pointers it keeps: `Code` and `Tests` when it has a line that starts with them. A folder links its README.md or
INDEX.md when it has one.

  scripts/cmux-next/plans-index.py         # prints it
  scripts/cmux-next/plans-index.py write   # writes plans/cmux-next/INDEX.md (gitignored: made where it is read,
                                           # so it is never out of date and two branches never edit it)

Tests: scripts/tests/test_plans_index.py.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PLANS = ROOT / "plans" / "cmux-next"
INDEX = PLANS / "INDEX.md"
# The longest title a line keeps.
TITLE_LIMIT = 110
POINTER = re.compile(r"^(?:\*\*)?(Code|Tests)\b[:*]")
HEADER = """# plans/cmux-next index

Made by `scripts/cmux-next/plans-index.py` from the docs as they are now. One line per doc or folder: its title,
and `Code` or `Tests` when it points at them. Current state first: [STATUS.md](STATUS.md).

"""


def plain(text: str) -> str:
    """`text` as one plain line: no heading marks, quote marks, emphasis or links' targets."""
    text = re.sub(r"^[#>\s]+", "", text.strip())
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = text.replace("**", "").replace("`", "").replace("|", "/")
    return " ".join(text.split())


def title(text: str, fallback: str) -> str:
    """The doc's first `# ` heading, else its first line of text, cut to TITLE_LIMIT; `fallback` when it has none."""
    lines = text.splitlines()
    heading = next((line for line in lines if line.startswith("# ")), None)
    first = heading or next((line for line in lines if plain(line)), None)
    words = plain(first) if first else ""
    if not words:
        return fallback
    return words if len(words) <= TITLE_LIMIT else words[: TITLE_LIMIT - 1].rstrip() + "…"


def pointers(text: str) -> list[str]:
    """`Code` and `Tests`, in that order, for each that a line of `text` starts with."""
    found = {m.group(1) for line in text.splitlines() if (m := POINTER.match(line.strip()))}
    return [name for name in ("Code", "Tests") if name in found]


def line(name: str, link: str, text: str | None) -> str:
    if text is None:
        return f"- [{name}]({link})"
    named = pointers(text)
    suffix = f" ({', '.join(named)})" if named else ""
    return f"- [{name}]({link}): {title(text, name)}{suffix}"


def render(plans: Path = PLANS) -> str:
    """INDEX.md's text for the docs and folders in `plans`."""
    rows: list[str] = []
    for entry in sorted(plans.iterdir(), key=lambda p: p.name.lower()):
        if entry.name.startswith(".") or entry.name == INDEX.name:
            continue
        if entry.is_dir():
            readme = next((entry / n for n in ("README.md", "INDEX.md") if (entry / n).is_file()), None)
            link = f"{entry.name}/{readme.name}" if readme else f"{entry.name}/"
            text = readme.read_text(encoding="utf-8", errors="replace") if readme else None
            rows.append(line(entry.name + "/", link, text))
        elif entry.suffix == ".md":
            rows.append(line(entry.name, entry.name, entry.read_text(encoding="utf-8", errors="replace")))
    return HEADER + "\n".join(rows) + "\n"


def main(argv: list[str]) -> int:
    if len(argv) > 2 or argv[1:] not in ([], ["write"]):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    text = render()
    if argv[1:] == ["write"]:
        INDEX.write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
