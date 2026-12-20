#!/bin/bash
# Builds and runs the helper's tests (PacingTests.swift with Helper/Pacing.swift) into OUT (default a temp dir).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$(mktemp -d)}"
mkdir -p "$out"
xcrun swiftc -swift-version 5 -target arm64-apple-macos14.0 -module-cache-path "$out/module-cache" \
  -o "$out/iphone-cable-pacing-tests" "$here/Tests/PacingTests.swift" "$here/Helper/Pacing.swift"
"$out/iphone-cable-pacing-tests"
