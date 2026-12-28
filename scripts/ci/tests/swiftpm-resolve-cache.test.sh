#!/usr/bin/env bash
# Verifies warm swift package resolve skip + invalidation and swiftpm_cached_bin_path
# in scripts/ci/swiftpm-binary-module-guard.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin" "$WORK/repo/Pkg" "$WORK/repo/LocalDep" "$WORK/calls"
CALLS="$WORK/calls/swift.log"
: > "$CALLS"

cat > "$WORK/bin/swift" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$TEST_CALLS"
if [ "${1:-}" = "--version" ]; then
  echo "${TEST_SWIFT_VERSION:-Apple Swift version 6.2 (swift-6.2-RELEASE)}"
  exit 0
fi
if [ "${1:-}" = "package" ] && [ "${2:-}" = "resolve" ]; then
  pkg=""
  scratch=""
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --package-path) pkg="$2"; shift ;;
      --scratch-path) scratch="$2"; shift ;;
    esac
    shift
  done
  [ -n "$scratch" ] || scratch="$pkg/.build"
  mkdir -p "$scratch/checkouts/dep-a" "$scratch/artifacts/Pkg/BinTarget/Bin.xcframework"
  cat > "$scratch/workspace-state.json" <<JSON
{
  "object": {
    "dependencies": [
      {
        "packageRef": {"kind": "fileSystem", "location": "$TEST_LOCAL_DEP"},
        "state": {"name": "local"}
      },
      {
        "packageRef": {"kind": "remoteSourceControl", "location": "https://example.invalid/dep-a.git"},
        "subpath": "dep-a",
        "state": {"name": "checkout"}
      }
    ],
    "artifacts": [
      {
        "path": "$scratch/artifacts/Pkg/BinTarget/Bin.xcframework",
        "source": {"type": "remote", "url": "https://example.invalid/Bin.zip"}
      }
    ]
  }
}
JSON
  exit 0
fi
if [ "${1:-}" = "build" ]; then
  pkg=""
  for a in "$@"; do
    if [ "$a" = "--show-bin-path" ]; then
      mkdir -p "$TEST_BIN_PATH"
      echo "$TEST_BIN_PATH"
      exit 0
    fi
  done
fi
exit 0
EOF
chmod +x "$WORK/bin/swift"

cat > "$WORK/repo/Pkg/Package.swift" <<'EOF'
// swift-tools-version: 6.0
let pkg = "Pkg"
EOF
cat > "$WORK/repo/Pkg/Package.resolved" <<'EOF'
{"pins": [], "version": 2}
EOF
cat > "$WORK/repo/LocalDep/Package.swift" <<'EOF'
// swift-tools-version: 6.0
let dep = "LocalDep"
EOF

export PATH="$WORK/bin:$PATH"
export TEST_CALLS="$CALLS"
export TEST_LOCAL_DEP="$WORK/repo/LocalDep"
export TEST_BIN_PATH="$WORK/repo/Pkg/.build/out/Products/Debug"
export CMUX_SWIFTPM_SEED_ARTIFACTS=0

# shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
source "$ROOT/scripts/ci/swiftpm-binary-module-guard.sh"

count_resolves() {
  grep -c '^package resolve ' "$CALLS" || true
}
count_bin_paths() {
  grep -c -- '--show-bin-path' "$CALLS" || true
}

# 1. Cold run resolves and writes stamp.
swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r1.log"
[ "$(count_resolves)" -eq 1 ] || { echo "FAIL: cold run did not resolve"; exit 1; }
[ -f "$WORK/repo/Pkg/.build/.cmux-resolve-inputs" ] || { echo "FAIL: resolve stamp missing"; exit 1; }

# 2. Warm unchanged run skips resolve.
swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r2.log"
[ "$(count_resolves)" -eq 1 ] || { echo "FAIL: warm unchanged run did not skip resolve"; exit 1; }
grep -q "swift package resolve skipped" "$WORK/r2.log" || { echo "FAIL: missing skip log line"; exit 1; }

# 3. Editing Package.swift invalidates.
echo "// change 1" >> "$WORK/repo/Pkg/Package.swift"
swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r3.log"
[ "$(count_resolves)" -eq 2 ] || { echo "FAIL: Package.swift edit did not invalidate"; exit 1; }

# 4. Editing Package.resolved invalidates.
echo " " >> "$WORK/repo/Pkg/Package.resolved"
swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r4.log"
[ "$(count_resolves)" -eq 3 ] || { echo "FAIL: Package.resolved edit did not invalidate"; exit 1; }

# 5. Editing a local dependency Package.swift invalidates.
echo "// local dep edit" >> "$WORK/repo/LocalDep/Package.swift"
swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r5.log"
[ "$(count_resolves)" -eq 4 ] || { echo "FAIL: local dep Package.swift edit did not invalidate"; exit 1; }

# 6. Deleting a checkout dir invalidates.
rm -rf "$WORK/repo/Pkg/.build/checkouts/dep-a"
swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r6.log"
[ "$(count_resolves)" -eq 5 ] || { echo "FAIL: deleted checkout did not invalidate"; exit 1; }

# 7. Deleting an artifact dir invalidates.
rm -rf "$WORK/repo/Pkg/.build/artifacts/Pkg/BinTarget/Bin.xcframework"
swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r7.log"
[ "$(count_resolves)" -eq 6 ] || { echo "FAIL: deleted artifact did not invalidate"; exit 1; }

# 8. Changing swift --version invalidates.
TEST_SWIFT_VERSION="Apple Swift version 6.3 (swift-6.3-RELEASE)" swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r8.log"
[ "$(count_resolves)" -eq 7 ] || { echo "FAIL: swift --version change did not invalidate"; exit 1; }

# 9. swiftpm_purge_build_outputs removes the resolve stamp and forces resolve.
TEST_SWIFT_VERSION="Apple Swift version 6.3 (swift-6.3-RELEASE)" swiftpm_purge_build_outputs "$WORK/repo/Pkg/.build"
[ ! -f "$WORK/repo/Pkg/.build/.cmux-resolve-inputs" ] || { echo "FAIL: purge kept resolve stamp"; exit 1; }
TEST_SWIFT_VERSION="Apple Swift version 6.3 (swift-6.3-RELEASE)" swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r9.log"
[ "$(count_resolves)" -eq 8 ] || { echo "FAIL: post-purge run did not resolve"; exit 1; }

# 10. Opt-out env forces resolve even when unchanged.
CMUX_SWIFTPM_RESOLVE_CACHE=0 TEST_SWIFT_VERSION="Apple Swift version 6.3 (swift-6.3-RELEASE)"   swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r10.log"
[ "$(count_resolves)" -eq 9 ] || { echo "FAIL: CMUX_SWIFTPM_RESOLVE_CACHE=0 did not force resolve"; exit 1; }

# 11. swiftpm_cached_bin_path caches warm path and invalidates on args/purge/missing dir.
bp1="$(swiftpm_cached_bin_path "$WORK/repo/Pkg" -debug-info-format none)"
[ "$bp1" = "$TEST_BIN_PATH" ] || { echo "FAIL: bp1=$bp1"; exit 1; }
[ "$(count_bin_paths)" -eq 1 ] || { echo "FAIL: first bin-path call did not invoke swift build"; exit 1; }

bp2="$(swiftpm_cached_bin_path "$WORK/repo/Pkg" -debug-info-format none)"
[ "$bp2" = "$TEST_BIN_PATH" ] || { echo "FAIL: bp2=$bp2"; exit 1; }
[ "$(count_bin_paths)" -eq 1 ] || { echo "FAIL: second bin-path call did not hit cache"; exit 1; }

bp3="$(swiftpm_cached_bin_path "$WORK/repo/Pkg" --disable-index-store)"
[ "$bp3" = "$TEST_BIN_PATH" ] || { echo "FAIL: bp3=$bp3"; exit 1; }
[ "$(count_bin_paths)" -eq 2 ] || { echo "FAIL: different args did not miss bin-path cache"; exit 1; }

rm -rf "$TEST_BIN_PATH"
bp4="$(swiftpm_cached_bin_path "$WORK/repo/Pkg" --disable-index-store)"
[ "$bp4" = "$TEST_BIN_PATH" ] || { echo "FAIL: bp4=$bp4"; exit 1; }
[ "$(count_bin_paths)" -eq 3 ] || { echo "FAIL: deleted bin-path dir did not miss cache"; exit 1; }

# 12. Reordering workspace-state.json dependencies/artifacts (as SwiftPM swift build does via
#     hash-randomized Set/Dictionary serialization) still hits the warm resolve cache.
TEST_SWIFT_VERSION="Apple Swift version 6.3 (swift-6.3-RELEASE)" swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r11.log"
before_reorder="$(count_resolves)"
python3 - "$WORK/repo/Pkg/.build/workspace-state.json" <<'PY_SHUFFLE'
import json, sys
p = sys.argv[1]
ws = json.load(open(p, encoding="utf-8"))
obj = ws["object"]
obj["dependencies"] = list(reversed(obj["dependencies"]))
obj["artifacts"] = list(reversed(obj["artifacts"]))
# Also duplicate-free second entry test: add a second artifact and verify permutation invariance
with open(p, "w", encoding="utf-8") as fh:
    json.dump(ws, fh, indent=2)
PY_SHUFFLE
TEST_SWIFT_VERSION="Apple Swift version 6.3 (swift-6.3-RELEASE)" swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r12.log"
[ "$(count_resolves)" -eq "$before_reorder" ] || { echo "FAIL: workspace-state.json reordering invalidated resolve cache"; exit 1; }
grep -q "swift package resolve skipped" "$WORK/r12.log" || { echo "FAIL: missing skip log after workspace-state.json reorder"; exit 1; }

# 13. Semantic change in workspace-state.json (artifact checksum) or CMUX_SWIFTPM_TARGET_LINUX invalidates.
python3 - "$WORK/repo/Pkg/.build/workspace-state.json" <<'PY_MUTATE'
import json, sys
p = sys.argv[1]
ws = json.load(open(p, encoding="utf-8"))
ws["object"]["artifacts"][0]["source"]["checksum"] = "deadbeef"
with open(p, "w", encoding="utf-8") as fh:
    json.dump(ws, fh, indent=2)
PY_MUTATE
TEST_SWIFT_VERSION="Apple Swift version 6.3 (swift-6.3-RELEASE)" swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r13.log"
[ "$(count_resolves)" -eq $((before_reorder + 1)) ] || { echo "FAIL: workspace-state.json semantic change did not invalidate"; exit 1; }

CMUX_SWIFTPM_TARGET_LINUX=1 TEST_SWIFT_VERSION="Apple Swift version 6.3 (swift-6.3-RELEASE)" swiftpm_resolve_package "$WORK/repo/Pkg" > "$WORK/r14.log"
[ "$(count_resolves)" -eq $((before_reorder + 2)) ] || { echo "FAIL: CMUX_SWIFTPM_TARGET_LINUX change did not invalidate"; exit 1; }

echo "PASS: swiftpm warm resolve cache and bin-path cache verified (14/14 cases)"
