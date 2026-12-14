#!/usr/bin/env python3
"""Point a copied SwiftPM SourcePackages seed at the tree it now lives in.

    swiftpm_seed_rebase.py SOURCE_PACKAGES

SwiftPM's workspace-state.json records each binary artifact by absolute path. A seed filed from another
SourcePackages tree (another job's RUNNER_TEMP, another derived-data path) still names that tree, and xcodebuild
stops on "There is no XCFramework found at '<old tree>/artifacts/...'" for every binary target once the old tree is
gone (golden compile run 49080853809). This rewrites the old tree's prefix to SOURCE_PACKAGES, then checks that every
artifact it names exists.

Exit 0: the state names this tree (or there is no state). Exit 3: an artifact is missing here; the caller drops the
copy and lets the resolve fetch.
"""
from __future__ import annotations

import json
import os
import sys
from pathlib import Path


def artifact_prefix(path: str) -> str | None:
    marker = "/artifacts/"
    at = path.find(marker)
    return path[:at] if at > 0 else None


def rewrite(value, old: str, new: str):
    if isinstance(value, str):
        if value == old or value.startswith(old + "/"):
            return new + value[len(old):]
        return value
    if isinstance(value, list):
        return [rewrite(v, old, new) for v in value]
    if isinstance(value, dict):
        return {k: rewrite(v, old, new) for k, v in value.items()}
    return value


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[2].strip(), file=sys.stderr)
        return 2
    # abspath, not resolve(): the caller passes the tree as it names it (pwd), symlinks kept.
    root = Path(os.path.abspath(argv[1]))
    state_path = root / "workspace-state.json"
    if not state_path.is_file():
        return 0
    data = json.loads(state_path.read_text())
    artifacts = (data.get("object") or {}).get("artifacts") or []
    olds = {p for a in artifacts if (p := artifact_prefix(str(a.get("path", ""))))}
    new = str(root)
    moved = sorted(o for o in olds if o != new)
    for old in moved:
        data = rewrite(data, old, new)
    if moved:
        tmp = state_path.with_name(state_path.name + ".rebase")
        tmp.write_text(json.dumps(data, indent=2) + "\n")
        os.replace(tmp, state_path)
        print(f"golden swiftpm: seed rebased from {', '.join(moved)} to {new}")
    missing = [a.get("path", "") for a in (data.get("object") or {}).get("artifacts") or [] if not Path(str(a.get("path", ""))).exists()]
    if missing:
        print(f"golden swiftpm: seed names {len(missing)} artifact(s) this tree lacks, first {missing[0]}")
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
