#!/usr/bin/env python3
"""Whether a red CmuxMobileKit simulator run failed only on quarantined tests.

scripts/cmux-next/quarantine.json is the repo's one flake list (fast-tier.py reads it too). It holds kit
tests as `ios-kit:TARGET/SUITE/test()` entries, each with an owner, a bead, a `since`, an `expires` date (UTC) and a
root-cause `note`. Such a test still runs and reports; ci/steps.toml's ios-kit step asks this script whether its
failures are all quarantined, and only warns when they are.

    kit_quarantine.py held [--no-skipped] [--expect ID...] < TREE_JSON

TREE_JSON is `xcrun xcresulttool get test-results tests --compact` output. Exits 0 only when the tree has a failed
test and every failed test is quarantined (and, with --no-skipped, none was skipped: the measured-alone pass, where a
skipped test means its variable never reached the process; --expect names the ids, bare or as -only-testing:ID,
that must each have run). Prints each failure as QUARANTINED-FAIL or FAIL. An expired
entry, or one with no owner, gates again. $CMUX_KIT_QUARANTINE names another list (tests).

Guard: tests/test_cmux_next_kit_quarantine.py.
"""

from __future__ import annotations

import datetime
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
QUARANTINE = ROOT / "scripts" / "cmux-next" / "quarantine.json"
KIT = "ios-kit:"
REQUIRED = ("owner", "bead", "since", "expires", "note")


def quarantined(path: Path | None = None, today: str | None = None) -> list[str]:
    """The kit test ids the list holds: `ios-kit:` entries with every required field and an unexpired `expires`."""
    path = path or Path(os.environ.get("CMUX_KIT_QUARANTINE") or QUARANTINE)
    try:
        entries = json.loads(Path(path).read_text(encoding="utf-8")).get("entries") or []
    except (OSError, ValueError, AttributeError):
        return []
    today = today or datetime.datetime.now(datetime.timezone.utc).date().isoformat()
    held: list[str] = []
    for entry in entries:
        name = str(entry.get("name", "")) if isinstance(entry, dict) else ""
        if not name.startswith(KIT):
            continue
        missing = [key for key in REQUIRED if not entry.get(key)]
        if missing:
            print(f"kit quarantine: {name} has no {', '.join(missing)}; it gates", file=sys.stderr)
        elif str(entry["expires"]) < today:
            print(f"kit quarantine: {name} expired {entry['expires']}; it gates again (fix it or renew it)",
                  file=sys.stderr)
        else:
            held.append(name[len(KIT):])
    return held


def cases(tree: dict | None) -> list[tuple[str, str]]:
    """(TARGET/SUITE/test(), result) of every test case in an xcresulttool test tree."""
    found: list[tuple[str, str]] = []

    def walk(node: dict, target: str) -> None:
        if node.get("nodeType") in ("Unit test bundle", "UI test bundle"):
            target = node.get("name", "")
        if node.get("nodeType") == "Test Case":
            found.append((f"{target}/{node.get('nodeIdentifier') or node.get('name', '')}", node.get("result", "")))
            return
        for child in node.get("children") or []:
            walk(child, target)

    for root in (tree or {}).get("testNodes") or []:
        walk(root, "")
    return found


def stem(test_id: str) -> list[str]:
    return [part.split("(", 1)[0] for part in test_id.strip("/").split("/") if part]


def held_by(test_id: str, entry: str) -> bool:
    """The entry (TARGET, TARGET/SUITE, ..., a test) covers the test id."""
    want = stem(entry)
    return bool(want) and stem(test_id)[: len(want)] == want


def verdict(tree: dict | None, held: list[str], *, no_skipped: bool = False, expect: list[str] = (),
            say=print) -> bool:
    """True when there are failures and every one is quarantined (and, with no_skipped, nothing was skipped, and
    every expected id ran)."""
    found = cases(tree)
    failed = [test_id for test_id, result in found if result == "Failed"]
    ok = bool(failed)
    for test_id in failed:
        if any(held_by(test_id, entry) for entry in held):
            say(f"QUARANTINED-FAIL {test_id} (scripts/cmux-next/quarantine.json: it reports, it does not gate)")
        else:
            say(f"FAIL {test_id}")
            ok = False
    if no_skipped:
        for test_id, result in found:
            if result == "Skipped":
                say(f"SKIPPED {test_id}: it did not run")
                ok = False
    ran = [test_id for test_id, result in found if result in ("Passed", "Failed", "Expected Failure")]
    for want in expect:
        want = want.removeprefix("-only-testing:")
        if not any(held_by(test_id, want) for test_id in ran):
            say(f"MISSING {want}: it did not run")
            ok = False
    return ok


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[1] == "held":
        opts = argv[2:]
        expect = opts[opts.index("--expect") + 1 :] if "--expect" in opts else []
        flags = opts[: opts.index("--expect")] if "--expect" in opts else opts
        if not set(flags) <= {"--no-skipped"}:
            print(__doc__, file=sys.stderr)
            return 2
        try:
            tree = json.loads(sys.stdin.read())
        except ValueError:
            print("kit_quarantine.py held: no result tree on stdin", file=sys.stderr)
            return 1
        return 0 if verdict(tree, quarantined(), no_skipped="--no-skipped" in flags, expect=expect) else 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
