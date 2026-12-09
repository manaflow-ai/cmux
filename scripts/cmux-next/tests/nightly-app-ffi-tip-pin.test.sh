#!/usr/bin/env bash
# scripts/cmux-next/nightly-app-ffi-tip-pin.sh against a scratch repository and a file:// release store:
#  - a pin behind HEAD's FFI sources moves, in the tree only, to the release of the last FFI change (nothing committed);
#  - a tree that already pins that release is left as it is;
#  - a push whose head is a later commit published its tag from that commit: that release is taken;
#  - no release within the wait, with CMUX_NIGHTLY_APP_FFI_FROM_SOURCE=0, exits 1 and leaves the pin alone;
#  - --check-only with no release exits 1 and builds nothing (promotion still waits for the fast link);
#  - no release, on the nightly's default path, compiles the checkout, seeds SwiftPM's cache under the pin URL,
#    and rewrites the uncommitted pin to the last FFI-input commit, whose sources match HEAD (stale-in-pin cannot fire);
#  - a published release is linked without compiling;
#  - no release at the first poll starts the compile at once; the first of release and compile to finish is linked
#    (a winning release stops the compile, a failed compile leaves the wait), and CMUX_NIGHTLY_APP_FFI_RACE=0 keeps
#    the old order.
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
cp "$pin_reader" "$repo/scripts/ci/app_ffi_pin.py"
cp "$here/../ci/swiftpm_prefetch_binary_artifacts.py" "$repo/scripts/ci/"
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
printf 'built-from-checkout\n' > "$stubdir/CCmuxAppFFI.xcframework.zip"
git rev-parse HEAD > "$stubdir/built-head"
sum="\$(shasum -a 256 "$stubdir/CCmuxAppFFI.xcframework.zip" | awk '{print \$1}')"
printf 'zip %s\nchecksum %s\n' "$stubdir/CCmuxAppFFI.xcframework.zip" "\$sum"
EOF
chmod +x "$stub"
run() { # extra args go to the tip-pin script; a release path that compiles hits the failing stub
  (cd "$repo" && CMUX_APP_FFI_RELEASE_BASE="file://$store" CMUX_NIGHTLY_APP_FFI_POLL_SECONDS=1 \
    CMUX_SWIFTPM_ARTIFACT_CACHE="$cache" CMUX_SWIFTPM_ARTIFACT_STORE="$cache.store" CMUX_NIGHTLY_APP_FFI_BUILD="${CMUX_NIGHTLY_APP_FFI_BUILD:-$failbuild}" \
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

# The nightly's default: no release compiles this checkout, seeds SwiftPM, and pins the FFI-input commit.
# That commit's FFI sources match HEAD, so --check-modified cannot report stale-in-pin, and the linked zip is
# the one the stub just wrote. Nothing is committed.
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=0 CMUX_NIGHTLY_APP_FFI_BUILD="$stub" run)" \
  || fail "a missing release did not build from source: $out"
[[ "$(pinned)" == "$v2 "* ]] || fail "from-source pin is not the last FFI change: $(pinned)"
[[ "$out" == *"compiles CCmuxAppFFI from that commit and links it"* ]] || fail "no from-source notice: $out"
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

# The release of the push's later commit (same FFI sources) is taken when the change's own tag is absent.
publish "$u2" "$sum2"
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=5 run)" || fail "the push head's release was not taken: $out"
[[ "$(pinned)" == "$u2 $sum2" ]] || fail "pin is not the push head's release: $(pinned)"
grep -qF "app-ffi-pin-checksum: $sum2" "$repo/Packages/macOS/CmuxNext/Package.swift" || fail "Package.swift checksum line not rewritten"
[[ "$(git -C "$repo" rev-parse HEAD)" == "$u2" ]] || fail "the script committed"

# The change's own release is preferred, oldest candidate first.
git -C "$repo" checkout -q -- Packages
sum1="$(printf 'a%.0s' {1..64})"
publish "$v2" "$sum1"
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=5 run)" || fail "the pin did not move: $out"
[[ "$(pinned)" == "$v2 $sum1" ]] || fail "pin is not the release of the last FFI change: $(pinned)"
[[ "$out" == *"this build links cmux-app-ffi-$v2"* ]] || fail "no notice line: $out"

# Already pinned to HEAD's FFI sources: nothing to do.
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=0 run)" || fail "an already current tree failed: $out"
[[ "$out" == *"already pins cmux-app-ffi-$v2"* ]] || fail "no already line: $out"

# The race (run 48254467498 waited 20 min for a release that never came, then compiled 8.5 min).
git -C "$repo" checkout -q -- Packages
rm -rf "$store"/* "$tmp/from-source-ran" "$stubdir"
# No release: the compile starts at once and is linked as soon as it finishes, long before the wait ends.
start=$SECONDS
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=120 CMUX_NIGHTLY_APP_FFI_BUILD="$stub" run)" || fail "the raced compile failed: $out"
(( SECONDS - start < 30 )) || fail "the raced compile waited for the release window: $(( SECONDS - start )) s"
[[ "$out" == *"the from-source compile finished first"* ]] || fail "no race notice: $out"
[[ "$(pinned)" == "$v2 "* ]] || fail "the raced compile did not pin the FFI-input commit: $(pinned)"
git -C "$repo" checkout -q -- Packages
# A release that lands while the compile runs wins, and the compile is stopped.
slow="$tmp/slow-build.sh"
printf '%s\n' '#!/bin/bash' "echo started > '$tmp/slow-started'" 'sleep 60' "echo finished > '$tmp/slow-finished'" 'exit 0' > "$slow"
chmod +x "$slow"
( sleep 3; publish "$v2" "$sum1" ) &
start=$SECONDS
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=120 CMUX_NIGHTLY_APP_FFI_BUILD="$slow" run)" || fail "the release did not win the race: $out"
wait
(( SECONDS - start < 30 )) || fail "the release waited for the compile: $(( SECONDS - start )) s"
[[ -e "$tmp/slow-started" ]] || fail "the compile did not start while the release was awaited"
[[ "$out" == *"stopped the from-source compile"* ]] || fail "the compile was not stopped: $out"
[[ "$(pinned)" == "$v2 $sum1" ]] || fail "pin is not the release that won: $(pinned)"
sleep 1; [[ ! -e "$tmp/slow-finished" ]] || fail "the stopped compile kept running"
git -C "$repo" checkout -q -- Packages
rm -rf "$store"/*
# A compile that fails leaves the wait: a release that lands later is still taken.
( sleep 3; publish "$v2" "$sum1" ) &
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=30 run)" || fail "a failed compile ended the wait: $out"
wait
[[ "$out" == *"from-source CCmuxAppFFI compile failed"* ]] || fail "no failed-compile warning: $out"
[[ "$(pinned)" == "$v2 $sum1" ]] || fail "pin is not the later release: $(pinned)"
# CMUX_NIGHTLY_APP_FFI_RACE=0 keeps the old order: nothing compiles while the release is awaited.
git -C "$repo" checkout -q -- Packages
rm -rf "$store"/* "$tmp/from-source-ran"
( sleep 2; publish "$v2" "$sum1" ) &
out="$(CMUX_NIGHTLY_APP_FFI_RACE=0 CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=30 run)" || fail "race off: the release was not taken: $out"
wait
[[ ! -e "$tmp/from-source-ran" ]] || fail "race off still compiled"
echo "nightly-app-ffi-tip-pin: ok"
