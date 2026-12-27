#!/usr/bin/env bash
# Proves swiftpm_binary_module_digest (single-process Python fast path) emits the
# exact byte-for-byte identical SHA-256 digest as swiftpm__binary_module_digest_shell.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin" "$WORK/repo/Packages/Core" "$WORK/repo/Packages/Dep" \
  "$WORK/repo/GhosttyKit.xcframework/Headers" \
  "$WORK/repo/Unused.xcframework/Headers" \
  "$WORK/repo/Packages/Core/LocalBin.xcframework/Headers" \
  "$WORK/repo/Packages/Core/.build/artifacts/CCmuxAppFFI/Headers"

cat > "$WORK/bin/swift" <<'EOF'
#!/bin/sh
echo "Apple Swift version 6.2 (swift-6.2-RELEASE)"
echo "Target: arm64-apple-macosx15.0"
EOF
chmod +x "$WORK/bin/swift"

git -C "$WORK/repo" init -q
cat > "$WORK/repo/Packages/Core/Package.swift" <<'EOF'
// swift-tools-version: 6.0
let targets = ["LocalBin.xcframework"]
EOF
cat > "$WORK/repo/Packages/Dep/Package.swift" <<'EOF'
// swift-tools-version: 6.0
let targets = ["GhosttyKit.xcframework"]
EOF
cat > "$WORK/repo/Packages/Core/.build/workspace-state.json" <<EOF
{"object":{"dependencies":[{"packageRef":{"kind":"fileSystem","location":"$WORK/repo/Packages/Dep"}}]}}
EOF

printf '#define A 1\n' > "$WORK/repo/GhosttyKit.xcframework/Headers/ghostty.h"
printf 'module Ghostty {}\n' > "$WORK/repo/GhosttyKit.xcframework/Headers/module.modulemap"
printf '#define UNUSED 1\n' > "$WORK/repo/Unused.xcframework/Headers/unused.h"
printf '#define LOCAL 2\n' > "$WORK/repo/Packages/Core/LocalBin.xcframework/Headers/local.hpp"
printf 'Name: FFI\n' > "$WORK/repo/Packages/Core/.build/artifacts/CCmuxAppFFI/Headers/ffi.apinotes"
printf '#define FFI 3\n' > "$WORK/repo/Packages/Core/.build/artifacts/CCmuxAppFFI/Headers/ffi.h"
printf 'ignored\n' > "$WORK/repo/Packages/Core/.build/artifacts/CCmuxAppFFI/Headers/README.txt"

export PATH="$WORK/bin:$PATH"
# shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
source "$ROOT/scripts/ci/swiftpm-binary-module-guard.sh"

d_fast="$(swiftpm_binary_module_digest "$WORK/repo/Packages/Core" "$WORK/repo/Packages/Core/.build")"
d_shell="$(swiftpm__binary_module_digest_shell "$WORK/repo/Packages/Core" "$WORK/repo/Packages/Core/.build")"
if [ -z "$d_fast" ] || [ "$d_fast" != "$d_shell" ]; then
  echo "FAIL: digest mismatch: fast=$d_fast shell=$d_shell" >&2
  exit 1
fi

# Editing an unreferenced xcframework MUST NOT change the digest.
printf '#define UNUSED 999\n' > "$WORK/repo/Unused.xcframework/Headers/unused.h"
d_after_unused="$(swiftpm_binary_module_digest "$WORK/repo/Packages/Core" "$WORK/repo/Packages/Core/.build")"
if [ "$d_after_unused" != "$d_fast" ]; then
  echo "FAIL: unreferenced xcframework changed digest: $d_fast -> $d_after_unused" >&2
  exit 1
fi

# Editing a referenced header MUST change the digest and STILL match the shell digest.
printf '#define FFI 4\n' > "$WORK/repo/Packages/Core/.build/artifacts/CCmuxAppFFI/Headers/ffi.h"
d_fast2="$(swiftpm_binary_module_digest "$WORK/repo/Packages/Core" "$WORK/repo/Packages/Core/.build")"
d_shell2="$(swiftpm__binary_module_digest_shell "$WORK/repo/Packages/Core" "$WORK/repo/Packages/Core/.build")"
if [ "$d_fast2" = "$d_fast" ] || [ "$d_fast2" != "$d_shell2" ]; then
  echo "FAIL: changed header digest mismatch: old=$d_fast fast2=$d_fast2 shell2=$d_shell2" >&2
  exit 1
fi

echo "PASS: swiftpm_binary_module_digest matches shell byte-for-byte ($d_fast -> $d_fast2)"
