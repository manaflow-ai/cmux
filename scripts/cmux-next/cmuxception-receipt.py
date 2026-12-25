#!/usr/bin/env python3
"""Check completeness of a recorded Cmuxception dogfood run, without launching an app.

This checks the receipt, not the truth of its observations or the contents of media.
Keep the original hot-verify receipts, logs, screenshots and video beside it.
"""
import argparse
import json
import math
import re
from pathlib import Path

CASES = (
    "embedded_launch", "child_input", "grandchild", "switch_resize",
    "live_web", "live_swift", "live_rust", "detach_reattach", "child_crash",
    "cancel_launch", "reconnect", "parent_restart", "simultaneous_children",
    "resource_pressure", "state_isolation", "clean_close", "unrelated_unchanged",
)
SHA = re.compile(r"[0-9a-f]{40}")


def nonblank(value):
    return isinstance(value, str) and bool(value.strip())


def lifecycle_readback_errors(name, case, expected_parent):
    """Check declared identity readbacks, not the truth of the native observations."""
    errors = []
    readback = case.get("readback")
    snapshots = {}
    for phase in ("before", "after"):
        snapshot = readback.get(phase) if isinstance(readback, dict) else None
        if not isinstance(snapshot, dict):
            errors.append(f"{name}: {phase} readback required")
            continue
        roles = {}
        for role in ("parent", "child"):
            item = snapshot.get(role)
            if (not isinstance(item, dict) or not nonblank(item.get("instance_id"))
                    or not nonblank(item.get("generation")) or not isinstance(item.get("commit"), str)
                    or not SHA.fullmatch(item["commit"])):
                errors.append(f"{name}: {phase} {role} invalid identity")
                continue
            roles[role] = (item["instance_id"], item["generation"], item["commit"])
            if role == "parent" and item["commit"] != expected_parent:
                errors.append(f"{name}: {phase} parent commit mismatch")
        if len(roles) == 2:
            if roles["parent"][0] == roles["child"][0]:
                errors.append(f"{name}: {phase} roles share an instance_id")
            if roles["parent"][1] == roles["child"][1]:
                errors.append(f"{name}: {phase} roles share a generation")
            snapshots[phase] = roles
    if len(snapshots) != 2:
        return errors
    before, after = snapshots["before"], snapshots["after"]
    if before["parent"] != after["parent"]:
        errors.append(f"{name}: parent identity changed")
    old, new = before["child"], after["child"]
    if (old[0], old[2]) != (new[0], new[2]):
        errors.append(f"{name}: child identity or commit changed")
    if name == "detach_reattach" and old[1] != new[1]:
        errors.append(f"{name}: child generation changed")
    if name == "child_crash" and old[1] == new[1]:
        errors.append(f"{name}: child recovery generation unchanged")
    return errors


def validate(receipt, root, expected_parent):
    errors = []
    if not isinstance(receipt, dict):
        return ["receipt must be an object"]
    if type(receipt.get("schema")) is not int or receipt.get("schema") != 1 or receipt.get("run_kind") != "installed":
        errors.append("expected schema 1 installed-build receipt")
    if not SHA.fullmatch(expected_parent) or receipt.get("parent_commit") != expected_parent:
        errors.append("parent commit does not match the expected full SHA")
    if not nonblank(receipt.get("parent_tag")) or not nonblank(receipt.get("run_id")):
        errors.append("parent_tag and run_id are required")
    media = set()
    cases = receipt.get("cases")
    if not isinstance(cases, dict):
        return errors + ["cases must be an object"]
    for name in CASES:
        case = cases.get(name)
        if not isinstance(case, dict):
            errors.append(f"{name}: missing case")
            continue
        if case.get("outcome") != "pass":
            errors.append(f"{name}: outcome is not pass")
        if not nonblank(case.get("observation")):
            errors.append(f"{name}: observation required")
        duration = case.get("duration_s")
        if (type(duration) not in (int, float) or duration < 0
                or duration > 1e12 or not math.isfinite(duration)):
            errors.append(f"{name}: invalid duration_s")
        if name in ("detach_reattach", "child_crash"):
            errors.extend(lifecycle_readback_errors(name, case, expected_parent))
        paths = case.get("artifacts")
        if not isinstance(paths, list) or not paths:
            errors.append(f"{name}: artifacts required")
            continue
        for value in paths:
            if not nonblank(value):
                errors.append(f"{name}: invalid artifact path")
                continue
            path = Path(value)
            try:
                candidate = (root / path).resolve()
                if (path.is_absolute() or not candidate.is_relative_to(root.resolve())
                        or not candidate.is_file() or candidate.stat().st_size == 0):
                    errors.append(f"{name}: missing, empty or external artifact: {value}")
                else:
                    media.add(candidate.suffix.lower())
            except (OSError, RuntimeError, ValueError):
                errors.append(f"{name}: unreadable artifact: {value}")
    if not {".png", ".mp4"}.issubset(media):
        errors.append("a complete run requires a screenshot and video")
    return errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("--parent-commit", required=True)
    args = parser.parse_args()
    try:
        data = json.loads(args.receipt.read_text())
        errors = validate(data, args.receipt.parent, args.parent_commit)
    except (OSError, ValueError) as error:
        errors = [str(error)]
    print(json.dumps({"complete": not errors, "errors": errors}, indent=2))
    return int(bool(errors))


if __name__ == "__main__":
    raise SystemExit(main())
