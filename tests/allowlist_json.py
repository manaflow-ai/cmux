"""One loader for the JSON allowlists in tests/ (tests/*.json): it refuses a key given twice in one object.

json.loads keeps only the last copy of a key, so a duplicated row hides its first copy: an edit to that copy does
nothing, and the guard keeps reading the other one. tests/egress_seeded.json had cmux_relay::wake twice (#73325 and
#72626), tests/send-path-cap-allowlist.json 5 paths and tests/fleet-rule-allowlist.json 19. The guards kept in this
repository read their allowlist with load(). Six readers stay on plain json, and tests/test_allowlist_json.py is the
check for their files: four are cmux-infra copies (test_ci_label_has_provider.py, validate_test_execution_registry.py,
check_short_timeouts.py, test_ci_upload_artifact_retention.py), and two are on the import path of the fast gates'
egress check (test_egress_gate.py, test_classic_cloud_routes.py), whose sparse checkout and import walk
(test_cmux_next_fast_gates.py) would otherwise need this module listed in the cmux-infra copy
scripts/ci/focused-tests-extra.json. test_allowlist_json.py loads every tests/*.json with load(), so a new file there
is covered before its guard is wired.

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
