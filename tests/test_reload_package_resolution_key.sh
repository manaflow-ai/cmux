#!/usr/bin/env bash
# Regression test: a Debug reload skips SwiftPM's resolve only while nothing it reads has changed
# (scripts/lib/package-resolution-key.sh). The key must move with every Package.swift, every
# Package.resolved and the project's package references, and must not move with a Swift source edit;
# the skip must need the stamp and the checkouts both.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
# shellcheck source=scripts/lib/package-resolution-key.sh
source "$ROOT_DIR/scripts/lib/package-resolution-key.sh"
grep -q 'package-resolution-key.sh' "$ROOT_DIR/scripts/reload.sh" || fail "reload.sh no longer uses the key"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
repo="$TMP_DIR/repo"
mkdir -p "$repo/cmux.xcodeproj" "$repo/Packages/A/Sources/A"
cd "$repo"
git init -q
printf '// swift-tools-version:5.9\n' > Packages/A/Package.swift
printf '{ "pins": [] }\n' > Packages/A/Package.resolved
printf 'let a = 1\n' > Packages/A/Sources/A/A.swift
cat > cmux.xcodeproj/project.pbxproj <<'EOF'
/* Begin PBXFileReference section */
		AAAA /* A.swift */ = {isa = PBXFileReference; path = A.swift; };
/* End PBXFileReference section */
/* Begin XCLocalSwiftPackageReference section */
		BBBB /* XCLocalSwiftPackageReference "Packages/A" */ = {isa = XCLocalSwiftPackageReference; relativePath = Packages/A; };
/* End XCLocalSwiftPackageReference section */
/* Begin XCSwiftPackageProductDependency section */
		CCCC /* A */ = {isa = XCSwiftPackageProductDependency; productName = A; };
/* End XCSwiftPackageProductDependency section */
EOF
git add -A

key0="$(cmux_package_resolution_key "$repo")"
[[ "$key0" =~ ^[0-9a-f]{64}$ ]] || fail "key is not a sha256: $key0"
[[ "$(cmux_package_resolution_key "$repo")" == "$key0" ]] || fail "key is not stable"

printf 'let a = 2\n' > Packages/A/Sources/A/A.swift
[[ "$(cmux_package_resolution_key "$repo")" == "$key0" ]] || fail "a Swift source edit moved the key"
sed -i.bak 's/A.swift; };/A.swift; name = A2; };/' cmux.xcodeproj/project.pbxproj && rm -f cmux.xcodeproj/project.pbxproj.bak
[[ "$(cmux_package_resolution_key "$repo")" == "$key0" ]] || fail "a file reference edit moved the key"

expect_moves() {
  local what="$1" before after
  before="$(cmux_package_resolution_key "$repo")"
  eval "$2"
  after="$(cmux_package_resolution_key "$repo")"
  [[ "$after" != "$before" ]] || fail "$what did not move the key"
}
expect_moves "a Package.resolved edit" 'printf "{ \"pins\": [1] }\n" > Packages/A/Package.resolved'
expect_moves "a Package.swift edit" 'printf "// swift-tools-version:6.0\n" > Packages/A/Package.swift'
expect_moves "a package reference edit" "sed -i.bak 's#relativePath = Packages/A#relativePath = Packages/B#' cmux.xcodeproj/project.pbxproj && rm -f cmux.xcodeproj/project.pbxproj.bak"
expect_moves "a new Package.swift" 'mkdir -p Packages/C && printf "// c\n" > Packages/C/Package.swift && git add Packages/C/Package.swift'

key="$(cmux_package_resolution_key "$repo")"
stamp="$TMP_DIR/stamp"
packages="$TMP_DIR/SourcePackages"
cmux_package_resolution_current "$stamp" "$key" "$packages" && fail "skipped with no stamp"
printf '%s\n' "$key" > "$stamp"
cmux_package_resolution_current "$stamp" "$key" "$packages" && fail "skipped with no checkouts"
mkdir -p "$packages/checkouts" && printf '{}\n' > "$packages/workspace-state.json"
cmux_package_resolution_current "$stamp" "$key" "$packages" || fail "did not skip with a current stamp and checkouts"
cmux_package_resolution_current "$stamp" "$key0" "$packages" && fail "skipped with a stale stamp"
cmux_package_resolution_current "$stamp" "" "$packages" && fail "skipped with an empty key"

echo "PASS: package resolution key"
