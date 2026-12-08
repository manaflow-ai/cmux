"""One loader for the JSON allowlists in tests/ (tests/*.json): it refuses a key given twice in one object.

json.loads keeps only the last copy of a key, so a duplicated row hides its first copy: an edit to that copy does
nothing, and the guard keeps reading the other one. tests/egress_seeded.json had cmux_relay::wake twice (#73325 and
#72626), tests/send-path-cap-allowlist.json 5 paths and tests/fleet-rule-allowlist.json 19. Every guard that reads
an allowlist in tests/ reads it with load(), and tests/test_allowlist_json.py loads every tests/*.json with it, so a
new allowlist is covered before its guard is wired.

A base copy read from git (the allowlist at the merge base, to compare against) is read with plain json: a branch
whose merge base still has a duplicate must not fail on a row it did not write.
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any


class DuplicateKey(ValueError):
    """A key given twice in one JSON object."""


def loads(text: str, source: str = "<json>") -> Any:
    """The JSON in `text`; raises DuplicateKey, naming `source`, when one object gives a key twice."""

    def unique_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        out: dict[str, Any] = {}
        for key, value in pairs:
            if key in out:
                raise DuplicateKey(f"{source}: the key {key!r} is listed twice in one object; keep one")
            out[key] = value
        return out

    return json.loads(text, object_pairs_hook=unique_keys)


def load(path: Path | str) -> Any:
    """The JSON file at `path`, read as UTF-8, refusing a key given twice."""
    return loads(Path(path).read_text(encoding="utf-8"), str(path))
