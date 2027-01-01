#!/usr/bin/env bash
# scripts/cmux-next/nightly-app-ffi-tip-pin.sh against a scratch repository and a file:// release store:
#  - a pin behind HEAD's FFI sources moves, in the tree only, to the release of the last FFI change (nothing committed);
#  - a tree that already pins that release is left as it is;
#  - a push whose head is a later commit published its tag from that commit: that release is taken;
#  - no release within the wait, with CMUX_NIGHTLY_APP_FFI_FROM_SOURCE=0, exits 1 and leaves the pin alone;
#  - --check-only with no release exits 1 and builds nothing (promotion still waits for the fast link);
#  - no release, on the nightly's default path, compiles the checkout, seeds SwiftPM's cache under the pin URL,
#    and rewrites the uncommitted pin to the last FFI-input commit, whose sources match HEAD (stale-in-pin cannot fire);
#  - a published release is linked without compiling.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pin_reader="$(cd "$here/../ci" && pwd)/app_ffi_pin.py"
tmp="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$tmp"'
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
fail() { echo "FAIL: $*" >&2; exit 1; }

repo="$tmp/repo"
store="$tmp/releases"
mkdir -p "$repo/scripts/cmux-next" "$repo/scripts/ci" "$repo/Packages/macOS/CmuxNext" "$store"
cp "$here/nightly-app-ffi-tip-pin.sh" "$here/check-app-ffi-pin.sh" "$here/repin-app-ffi.sh" "$repo/scripts/cmux-next/"
# Source-plan checks the selected commit carries a builder. It must never invoke it.
printf '%s\n' "#!/bin/bash" "exit 99" > "$repo/scripts/cmux-next/build-app-ffi.sh"
cp "$pin_reader" "$repo/scripts/ci/app_ffi_pin.py"
cp "$here/../ci/swiftpm_prefetch_binary_artifacts.py" "$here/../ci/ci_process_tree.py" "$repo/scripts/ci/"
mkdir -p "$repo/cmux-tui/crates/cmux-app-ffi/src" "$repo/cmux-tui/crates/cmux-unrelated/src"
printf '[package]\nname = "x"\n\n[lib]\npath = "src/lib.rs"\n' > "$repo/cmux-tui/crates/cmux-app-ffi/Cargo.toml"
printf '[package]\nname = "y"\n' > "$repo/cmux-tui/crates/cmux-unrelated/Cargo.toml"
echo "// v1" > "$repo/cmux-tui/crates/cmux-app-ffi/src/lib.rs"
echo "// u1" > "$repo/cmux-tui/crates/cmux-unrelated/src/lib.rs"
git -C "$repo" init -q
git -C "$repo" add -A
git -C "$repo" commit -qm sources
v1="$(git -C "$repo" rev-parse HEAD)"
python3 - "$pin_reader" "$repo/Packages/macOS/CmuxNext" "$v1" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("app_ffi_pin", sys.argv[1])
pin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pin)
package, sha = sys.argv[2], sys.argv[3]
open(f"{package}/Package.swift", "w").write("import Foundation\nimport PackageDescription\n\n" + pin.loader("0" * 64))
open(f"{package}/app-ffi-pin.json", "w").write(pin.render(sha, "0" * 64))
PY
git -C "$repo" add -A
git -C "$repo" commit -qm pin
echo "// v2" > "$repo/cmux-tui/crates/cmux-app-ffi/src/lib.rs"
git -C "$repo" commit -qam "ffi change"
v2="$(git -C "$repo" rev-parse HEAD)"
echo "// u2" > "$repo/cmux-tui/crates/cmux-unrelated/src/lib.rs"
git -C "$repo" commit -qam unrelated
u2="$(git -C "$repo" rev-parse HEAD)"

publish() { # publish SHA CHECKSUM
  mkdir -p "$store/cmux-app-ffi-$1"
  echo "$1" > "$store/cmux-app-ffi-$1/SOURCE_SHA"
  printf '%s  CCmuxAppFFI.xcframework.zip\n' "$2" > "$store/cmux-app-ffi-$1/SHA256SUMS"
}
cache="$tmp/swiftpm-artifacts"
mkdir -p "$cache"
failbuild="$tmp/fail-build.sh"
printf '%s\n' '#!/bin/bash' "echo from-source-ran > '$tmp/from-source-ran'" \
  'echo "from-source build ran when a release should have been linked" >&2' 'exit 9' > "$failbuild"
chmod +x "$failbuild"
stubdir="$tmp/stub"
stub="$tmp/build-stub.sh"
cat > "$stub" <<EOF
#!/bin/bash
set -euo pipefail
mkdir -p "$stubdir"
printf 'built-from-checkout %s\n' "\${CMUX_NIGHTLY_APP_FFI_ARCHS:-arm64}" > "$stubdir/CCmuxAppFFI.xcframework.zip"
echo build >> "$stubdir/builds"
git rev-parse HEAD > "$stubdir/built-head"
sum="\$(shasum -a 256 "$stubdir/CCmuxAppFFI.xcframework.zip" | awk '{print \$1}')"
printf 'zip %s\nchecksum %s\n' "$stubdir/CCmuxAppFFI.xcframework.zip" "\$sum"
EOF
chmod +x "$stub"
mkdir -p "$tmp/seed-source"
run() { # extra args go to the tip-pin script; a release path that compiles hits the failing stub
  (cd "$repo" && CMUX_APP_FFI_RELEASE_BASE="file://$store" CMUX_NIGHTLY_APP_FFI_POLL_SECONDS=1 \
    CMUX_SWIFTPM_ARTIFACT_CACHE="$cache" CMUX_SWIFTPM_ARTIFACT_STORE="$cache.store" \
    CMUX_APP_FFI_BUILT_INDEX="${CMUX_APP_FFI_BUILT_INDEX:-$cache.built}" \
    CMUX_APP_FFI_STORE="${CMUX_APP_FFI_STORE:-${CMUX_APP_FFI_BUILT_INDEX:-$cache.built}}" \
    CMUX_TOOLCHAIN_STORE="${CMUX_TOOLCHAIN_STORE:-$tmp/toolchain}" \
    CMUX_SEED_SRC_ROOT="$tmp/seed-source" \
    CMUX_NIGHTLY_APP_FFI_ARCHS="${CMUX_NIGHTLY_APP_FFI_ARCHS-arm64}" \
    CMUX_NIGHTLY_APP_FFI_BUILD="${CMUX_NIGHTLY_APP_FFI_BUILD:-$failbuild}" \
    bash scripts/cmux-next/nightly-app-ffi-tip-pin.sh "$@" 2>&1)
}
pinned() { python3 -I "$repo/scripts/ci/app_ffi_pin.py" read-pin-file "$repo/Packages/macOS/CmuxNext/app-ffi-pin.json" \
  "$repo/Packages/macOS/CmuxNext/Package.swift"; }
sum2="$(printf 'b%.0s' {1..64})"

# Opting out of the from-source build: no release exits 1 within the wait, the pin unchanged.
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=0 CMUX_NIGHTLY_APP_FFI_FROM_SOURCE=0 run)" && fail "no release, yet it succeeded: $out"
[[ "$(pinned)" == "$v1 "* ]] || fail "a failed wait moved the pin: $(pinned)"

# Promotion asks --check-only and must still refuse when nothing is published, without compiling.
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=0 run --check-only)" && fail "check-only passed with no release: $out"
[[ "$(pinned)" == "$v1 "* ]] || fail "check-only moved the pin: $(pinned)"
[[ ! -e "$tmp/from-source-ran" ]] || fail "check-only compiled"

# With the exact checkout available, admission can plan the existing source build without fetching a release,
# compiling, mutating the pin or claiming compile evidence. Older checkout and disabled fallback remain refusals.
out="$(run --rev "$u2" --check-source-plan)" || fail "exact source plan refused: $out"
[[ "$out" == *"exact source plan for $u2 (FFI inputs at $v2)"* ]] || fail "wrong source plan: $out"
[[ "$(pinned)" == "$v1 "* && ! -e "$tmp/from-source-ran" ]] || fail "source plan mutated the pin or compiled"
out="$(CMUX_NIGHTLY_APP_FFI_FROM_SOURCE=0 run --rev "$u2" --check-source-plan)" && fail "disabled source plan passed: $out"
out="$(run --rev "$v2" --check-source-plan)" && fail "different checkout source plan passed: $out"
# A partially printed inventory is not proof of the complete input closure.
cp "$repo/scripts/cmux-next/check-app-ffi-pin.sh" "$tmp/check-app-ffi-pin.saved"
printf '%s\n' "#!/bin/bash" "echo cmux-tui" "exit 1" > "$repo/scripts/cmux-next/check-app-ffi-pin.sh"
out="$(run --rev "$u2" --check-source-plan)" && fail "failed inventory accepted: $out"
[[ "$out" == *"cannot discover FFI inputs"* ]] || fail "missing inventory diagnostic: $out"
cp "$tmp/check-app-ffi-pin.saved" "$repo/scripts/cmux-next/check-app-ffi-pin.sh"

# The nightly's default: no release compiles this checkout, seeds SwiftPM, and pins the FFI-input commit.
# That commit's FFI sources match HEAD, so --check-modified cannot report stale-in-pin, and the linked zip is
# the one the stub just wrote. Nothing is committed.
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=0 CMUX_NIGHTLY_APP_FFI_BUILD="$stub" run)" \
  || fail "a missing release did not build from source: $out"
[[ "$(pinned)" == "$v2 "* ]] || fail "from-source pin is not the last FFI change: $(pinned)"
[[ "$out" == *"building CCmuxAppFFI from this checkout"* ]] || fail "no from-source notice: $out"
# The from-source zip is in the host's checksum-keyed store, which the Release build seeds its own
# -packageCachePath cache from (app-build-release.sh seed_build_root_package_cache; run 47487073551).
ls "$cache.store/sha256/"*.zip >/dev/null 2>&1 || fail "the from-source zip is not in the artifact store"
[[ "$(git -C "$repo" rev-parse HEAD)" == "$u2" ]] || fail "the script committed"
[[ "$(cat "$stubdir/built-head")" == "$u2" ]] || fail "the build did not compile the checkout at HEAD: $(cat "$stubdir/built-head")"
git -C "$repo" diff --quiet "$v2" HEAD -- cmux-tui/crates/cmux-app-ffi \
  || fail "pinning $v2 still leaves an FFI diff against HEAD, so stale-in-pin would still fire"
built_sum="$(pinned | awk '{print $2}')"
grep -qF "app-ffi-pin-checksum: $built_sum" "$repo/Packages/macOS/CmuxNext/Package.swift" || fail "Package.swift checksum line not rewritten"
cache_key="$(python3 -I -c '
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("seed", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
print(mod.swiftpm_cache_key(json.loads(open(sys.argv[2]).read())["url"]))
' "$repo/scripts/ci/swiftpm_prefetch_binary_artifacts.py" "$repo/Packages/macOS/CmuxNext/app-ffi-pin.json")"
[[ -f "$cache/$cache_key" ]] || fail "SwiftPM cache was not seeded at $cache/$cache_key"
[[ "$(shasum -a 256 "$cache/$cache_key" | awk '{print $1}')" == "$built_sum" ]] \
  || fail "the seeded artifact is not the zip the pin names"
git -C "$repo" checkout -q -- Packages

# BUILT_FFI_KEPT: a second nightly of the same FFI sources, release still missing, links the zip the first one built
# and compiles nothing (the failing stub would fail it); the default waits for no release (run 48254467498 waited 20 min).
out="$(run)" || fail "the kept from-source FFI was not reused: $out"
[[ "$out" == *"reusing this host's earlier from-source build of cmux-app-ffi-${v2:0:12}"* ]] || fail "no reuse line: $out"
[[ "$(pinned)" == "$v2 $built_sum" ]] || fail "the reused pin is not the kept build: $(pinned)"
[[ "$out" != *"waiting up to 1200"* ]] || fail "the default still waits for a release: $out"
git -C "$repo" checkout -q -- Packages

# The same source commit for a different architecture needs a distinct artifact.
out="$(CMUX_NIGHTLY_APP_FFI_ARCHS=x86_64 CMUX_NIGHTLY_APP_FFI_BUILD="$stub" run)" \
  || fail "a different architecture did not build: $out"
x86_sum="$(pinned | awk '{print $2}')"
[[ "$x86_sum" != "$built_sum" ]] || fail "x86_64 reused the arm64 artifact"
[[ "$(wc -l < "$stubdir/builds" | tr -d ' ')" == 2 ]] || fail "architecture change did not compile exactly once"
git -C "$repo" checkout -q -- Packages
out="$(CMUX_NIGHTLY_APP_FFI_ARCHS=x86_64 run)" || fail "x86_64 artifact was not kept: $out"
[[ "$(pinned)" == "$v2 $x86_sum" ]] || fail "wrong kept x86_64 artifact"
git -C "$repo" checkout -q -- Packages

# Architecture sets have a stable, space-free key even when their order differs.
out="$(CMUX_NIGHTLY_APP_FFI_ARCHS='arm64 x86_64' CMUX_NIGHTLY_APP_FFI_BUILD="$stub" run)" \
  || fail "a universal artifact did not build: $out"
universal_sum="$(pinned | awk '{print $2}')"
git -C "$repo" checkout -q -- Packages
out="$(CMUX_NIGHTLY_APP_FFI_ARCHS='x86_64 arm64 arm64' run)" || fail "reordered architecture set missed: $out"
git -C "$repo" checkout -q -- Packages
# An RC names no FFI set: its NIGHTLY_COMPILE_ARCHS "arm64 x86_64" picks the universal one (the failing stub proves
# no arm64-only build ran), as rc/v2.0.0 run 48504326134 needed.
out="$(CMUX_NIGHTLY_APP_FFI_ARCHS= NIGHTLY_COMPILE_ARCHS='arm64 x86_64' run)" || fail "an RC's compile set was not universal: $out"
[[ "$(pinned | awk '{print $2}')" == "$universal_sum" ]] || fail "an RC linked a non-universal FFI: $(pinned)"
[[ "$(pinned)" == "$v2 $universal_sum" ]] || fail "wrong universal artifact"
git -C "$repo" checkout -q -- Packages
out="$(CMUX_NIGHTLY_APP_FFI_ARCHS='x86_64,aarch64' run)" || fail "comma-separated architecture aliases missed: $out"
[[ "$(pinned)" == "$v2 $universal_sum" ]] || fail "wrong aliased universal artifact"
git -C "$repo" checkout -q -- Packages

# Another build user can read a complete shared entry without compiling or modifying it.
shared="$tmp/toolchain/app-ffi-store/$v2-arm64"
mkdir -p "$shared"
seed="$tmp/seed-source/app-ffi-store/$v2-arm64"
[[ "$(cat "$seed/checksum")" == "$built_sum" ]] || fail "built artifact checksum was not offered for promotion"
cp "$seed/CCmuxAppFFI.xcframework.zip" "$seed/checksum" "$shared/"
out="$(CMUX_APP_FFI_STORE="$tmp/another-user" run)" || fail "shared artifact was not reused: $out"
[[ "$(pinned)" == "$v2 $built_sum" ]] || fail "wrong shared artifact"
[[ "$(cat "$shared/checksum")" == "$built_sum" ]] || fail "shared checksum was changed"
git -C "$repo" checkout -q -- Packages

# A damaged shared seed falls back to the valid local entry; a damaged local entry rebuilds.
printf 'damaged\n' > "$shared/CCmuxAppFFI.xcframework.zip"
out="$(run)" || fail "damaged shared artifact prevented local reuse: $out"
[[ "$(pinned)" == "$v2 $built_sum" ]] || fail "damaged shared artifact was pinned"
git -C "$repo" checkout -q -- Packages
printf 'damaged\n' > "$cache.built/$v2-arm64/CCmuxAppFFI.xcframework.zip"
out="$(CMUX_NIGHTLY_APP_FFI_BUILD="$stub" run)" || fail "damaged local artifact did not rebuild: $out"
[[ "$(pinned)" == "$v2 $built_sum" ]] || fail "rebuilt artifact was not pinned"
[[ "$(wc -l < "$stubdir/builds" | tr -d ' ')" == 4 ]] || fail "unexpected builds after reuse and corruption cases"
git -C "$repo" checkout -q -- Packages

# The release of the push's later commit (same FFI sources) is taken when the change's own tag is absent.
publish "$u2" "$sum2"
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=5 run)" || fail "the push head's release was not taken: $out"
[[ "$(pinned)" == "$u2 $sum2" ]] || fail "pin is not the push head's release: $(pinned)"
grep -qF "app-ffi-pin-checksum: $sum2" "$repo/Packages/macOS/CmuxNext/Package.swift" || fail "Package.swift checksum line not rewritten"
[[ "$(git -C "$repo" rev-parse HEAD)" == "$u2" ]] || fail "the script committed"

# The change's own release is preferred, oldest candidate first.
git -C "$repo" checkout -q -- Packages
sum1="$(printf 'a%.0s' {1..64})"

# An earlier tag can have both metadata files and still be unusable. Its presence must not
# shadow a later compatible release, and check-only must never accept it in isolation.
for bad in source checksum duplicate; do
  publish "$v2" "$sum1"
  case "$bad" in
    source) printf '%s\n' "$v1" > "$store/cmux-app-ffi-$v2/SOURCE_SHA" ;;
    checksum) printf 'invalid  CCmuxAppFFI.xcframework.zip\n' > "$store/cmux-app-ffi-$v2/SHA256SUMS" ;;
    duplicate) printf '%s  CCmuxAppFFI.xcframework.zip\n' "$sum2" >> "$store/cmux-app-ffi-$v2/SHA256SUMS" ;;
  esac
  out="$(run --check-only --rev "$v2")" && fail "check-only accepted invalid $bad: $out"
  out="$(run --check-only)" || fail "invalid $bad shadowed the compatible release during admission: $out"
  [[ "$out" == *"cmux-app-ffi-$u2 (the release"* ]] || fail "wrong release selected: $out"
  [[ "$(pinned)" == "$v1 "* ]] || fail "check-only changed the pin"
  out="$(run)" || fail "invalid $bad shadowed the compatible release during pinning: $out"
  [[ "$(pinned)" == "$u2 $sum2" ]] || fail "invalid $bad changed the selected release: $(pinned)"
  git -C "$repo" checkout -q -- Packages
done

publish "$v2" "$sum1"
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=5 run)" || fail "the pin did not move: $out"
[[ "$(pinned)" == "$v2 $sum1" ]] || fail "pin is not the release of the last FFI change: $(pinned)"
[[ "$out" == *"this build links cmux-app-ffi-$v2"* ]] || fail "no notice line: $out"

# Already pinned to HEAD's FFI sources: nothing to do.
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=0 run)" || fail "an already current tree failed: $out"
[[ "$out" == *"already pins cmux-app-ffi-$v2"* ]] || fail "no already line: $out"

# A recovery publisher can release directly from a selected push outside the old ten-commit probe window.
git -C "$repo" checkout -q -- Packages
rm -rf "$store/cmux-app-ffi-$v2" "$store/cmux-app-ffi-$u2"
for n in {1..11}; do git -C "$repo" commit -q --allow-empty -m "later push $n"; done
latest="$(git -C "$repo" rev-parse HEAD)"
publish "$latest" "$sum2"
out="$(run)" || fail "the selected push's exact release was not tried: $out"
[[ "$(pinned)" == "$latest $sum2" ]] || fail "the selected push's release was not pinned: $(pinned)"
echo "nightly-app-ffi-tip-pin: ok"
