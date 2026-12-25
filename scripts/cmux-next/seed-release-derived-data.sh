#!/usr/bin/env bash
# Seed an empty release DerivedData Build directory by APFS-cloning the freshest
# warm sibling Build directory across channels (nightly-next, nightly, rc, release).
#
# Usage: seed-release-derived-data.sh SLOT_ROOT SLOT_DD
#
# Always removes Intermediates.noindex/XCBuildData and any prior *.app bundles
# from the cloned staging directory before moving it into SLOT_DD/Build so no
# earlier channel's app bundle or build database ever leaks across channels.
# Advisory: returns 0 even if no seed exists or cloning fails.
set -euo pipefail

slot_root="${1:?usage: seed-release-derived-data.sh SLOT_ROOT SLOT_DD}"
slot_dd="${2:?usage: seed-release-derived-data.sh SLOT_ROOT SLOT_DD}"
slot_root="${slot_root%/}"
slot_dd="${slot_dd%/}"

[[ ! -d "$slot_dd/Build" ]] || exit 0

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
apfs_clone="${CMUX_APFS_CLONE_BIN:-$repo_root/scripts/ci/apfs_clone.py}"
[[ -f "$apfs_clone" ]] || exit 0

slot_parent="$(dirname "$slot_root")"

# Pick the most recently modified candidate Build directory across this slot
# and sibling channel slots under slot_parent, excluding slot_dd/Build.
seed_build="$(python3 -I - "$slot_root" "$slot_dd" "$slot_parent" <<'PY'
import glob
import os
import sys

slot_root, slot_dd, slot_parent = sys.argv[1:4]
target = os.path.realpath(os.path.join(slot_dd, "Build"))

patterns = [
    os.path.join(slot_root, "Build"),
    os.path.join(slot_root, "release-*", "Build"),
    os.path.join(slot_parent, "nightly-next", "Build"),
    os.path.join(slot_parent, "nightly", "Build"),
    os.path.join(slot_parent, "rc", "Build"),
    os.path.join(slot_parent, "release-*", "Build"),
    os.path.join(slot_parent, "rc", "release-*", "Build"),
    os.path.join(slot_parent, "nightly-next", "release-*", "Build"),
]


def freshness(build_dir: str) -> float:
    best = os.path.getmtime(build_dir)
    for rel in (
        "Products",
        "Intermediates.noindex",
        os.path.join("Intermediates.noindex", "XCBuildData"),
    ):
        probe = os.path.join(build_dir, rel)
        try:
            mt = os.path.getmtime(probe)
            if mt > best:
                best = mt
        except OSError:
            pass
    return best


seen = set()
candidates = []
for pat in patterns:
    for path in glob.glob(pat):
        if not os.path.isdir(path):
            continue
        real = os.path.realpath(path)
        if real == target or real in seen:
            continue
        seen.add(real)
        try:
            mtime = freshness(real)
        except OSError:
            continue
        candidates.append((mtime, real))

if candidates:
    candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)
    print(candidates[0][1])
PY
)" || seed_build=""

[[ -n "$seed_build" && -d "$seed_build" ]] || exit 0

staging="$slot_dd/Build.seed.$$"
rm -rf "$staging"
if python3 -I "$apfs_clone" "$seed_build" "$staging" 2>/dev/null; then
  rm -rf "$staging/Intermediates.noindex/XCBuildData"
  find "$staging/Products" -maxdepth 2 -name '*.app' -exec rm -rf {} + 2>/dev/null || true
  if mv "$staging" "$slot_dd/Build" 2>/dev/null; then
    echo "seed-release-derived-data: cloned $seed_build -> $slot_dd/Build"
  else
    rm -rf "$staging"
  fi
else
  rm -rf "$staging"
fi
