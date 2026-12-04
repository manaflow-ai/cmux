#!/usr/bin/env bash
# scripts/cmux-next/nightly-app-ffi-tip-pin.sh against a scratch repository and a file:// release store:
#  - a pin behind HEAD's FFI sources moves, in the tree only, to the release of the last FFI change (nothing committed);
#  - a tree that already pins that release is left as it is;
#  - a push whose head is a later commit published its tag from that commit: that release is taken;
#  - no release of HEAD's FFI sources within the wait exits 1 and leaves the pin alone;
#  - --probe REV answers release=<sha> for REV's own FFI sources (not HEAD's), once, with no rewrite, or exits 1.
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
run() { (cd "$repo" && CMUX_APP_FFI_RELEASE_BASE="file://$store" CMUX_NIGHTLY_APP_FFI_POLL_SECONDS=1 \
  bash scripts/cmux-next/nightly-app-ffi-tip-pin.sh 2>&1); }
pinned() { python3 -I "$repo/scripts/ci/app_ffi_pin.py" read-pin-file "$repo/Packages/macOS/CmuxNext/app-ffi-pin.json" \
  "$repo/Packages/macOS/CmuxNext/Package.swift"; }
probe() { (cd "$repo" && CMUX_APP_FFI_RELEASE_BASE="file://$store" bash scripts/cmux-next/nightly-app-ffi-tip-pin.sh --probe "$1" 2>&1); }
sum2="$(printf 'b%.0s' {1..64})"

# No release yet: exits 1 within the wait, the pin unchanged.
out="$(CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS=0 run)" && fail "no release, yet it succeeded: $out"
[[ "$(pinned)" == "$v1 "* ]] || fail "a failed wait moved the pin: $(pinned)"

out="$(probe HEAD)" && fail "the probe found a release where none is published: $out"

# The probe names the published release of REV's FFI sources and changes nothing.
publish "$u2" "$sum2"
out="$(probe "$u2")" || fail "the probe did not find the push head's release: $out"
[[ "$out" == "release=$u2" ]] || fail "the probe's answer is not release=$u2: $out"
[[ "$(pinned)" == "$v1 "* ]] || fail "the probe moved the pin: $(pinned)"
git -C "$repo" diff --quiet || fail "the probe changed the tree"
# REV, not HEAD: v2 has the same FFI sources but no release of its own, and u2 is not on v2's history.
out="$(probe "$v2")" && fail "the probe of v2 took a release that is not on its history: $out"

# The release of the push's later commit (same FFI sources) is taken when the change's own tag is absent.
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
echo "nightly-app-ffi-tip-pin: ok"
