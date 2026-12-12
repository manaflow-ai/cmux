#!/usr/bin/env bash
# A build host compiles acpmux and optchat-chief on a cache miss; it never
# stops with "no cached acpmux" (cx-t3e5: three lanes building tagged apps
# through nx-remote on cmux-lawrence-2 stopped there and copied a binary from
# another tag's build). Build hosts are CI, fleet builds (CMUX_FLEET_BUILD_TAG)
# and nx-remote jobs (NX_JOB_ID); a developer Mac still never runs Cargo.
# acpmux builds into a persistent target dir in the tree, so the next commit of
# the same tree compiles incrementally.
# Fake cargo and rustup stand in for the toolchain.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { printf '%s\n' "$@" >&2; exit 1; }
# git_q, and no background git maintenance in the scratch repositories.
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"

src="$TMP/src"
mkdir -p "$src/scripts/ci" "$src/scripts/cmux-next" "$src/cmux-tui/crates/acpmux" "$src/Native/OptChat/optchat-chief" "$TMP/bin"
cp "$ROOT/scripts/cmux-next/build-acpmux.sh" "$ROOT/scripts/cmux-next/build-optchat-chief.sh" "$src/scripts/cmux-next/"
# A stand-in for the inspector page generator, which a Chief build runs on a miss (RFD 0048).
printf '#!/bin/sh\n[ "$1" = --out ] || exit 2\nmkdir -p "$2" && echo page > "$2/index.html"\n' > "$src/scripts/cmux-next/build-optchat-inspector-web.sh"
chmod 755 "$src/scripts/cmux-next/build-optchat-inspector-web.sh"
cp "$ROOT/scripts/ci/acpmux-build-features.sh" "$ROOT/scripts/ci/tailnet-go.sh" "$src/scripts/ci/"
mkdir -p "$src/scripts/lib"; cp "$ROOT/scripts/lib/rust-targets.sh" "$ROOT/scripts/lib/cargo-heal.sh" "$src/scripts/lib/"
# tailnet-go.sh reads the pinned Go version from cmux-tailnet's go-version.
mkdir -p "$src/cmux-tui/crates/cmux-tailnet"; cp "$ROOT/cmux-tui/crates/cmux-tailnet/go-version" "$src/cmux-tui/crates/cmux-tailnet/"
echo '[package]' > "$src/cmux-tui/crates/acpmux/Cargo.toml"
echo '[package]' > "$src/Native/OptChat/optchat-chief/Cargo.toml"
# A checkout with no ghostty-next submodule: build-acpmux.sh initializes it before Cargo (#69122). The stub
# stands in for scripts/ci/init-submodule.sh (no network) and leaves the build.zig ghostty-vt-sys needs.
cat > "$src/scripts/ci/init-submodule.sh" <<'EOF'
#!/usr/bin/env bash
mkdir -p "$1" && : > "$1/build.zig"
EOF
printf '[toolchain]\nchannel = "1.95.0"\n' > "$src/cmux-tui/rust-toolchain.toml"
git_q init "$src"; git_q -C "$src" add -A; git_q -C "$src" commit -m one

# cargo [+toolchain] build ... --target T (--package P | --bin B): writes
# $CARGO_TARGET_DIR/T/release/<name> and logs the target dir it used.
cat > "$TMP/bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_CARGO_LOG.args"
target="" name=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) target="$2"; shift ;;
    --package|-p|--bin) name="$2"; shift ;;
  esac
  shift
done
mkdir -p "$CARGO_TARGET_DIR/$target/release"
printf '#!/bin/sh\n' > "$CARGO_TARGET_DIR/$target/release/$name"
chmod 755 "$CARGO_TARGET_DIR/$target/release/$name"
echo "$CARGO_TARGET_DIR" >> "$FAKE_CARGO_LOG"
EOF
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/rustup"
printf '#!/bin/sh\necho "go version go1.27.1 darwin/arm64"\n' > "$TMP/bin/go"
chmod 755 "$TMP/bin/go"
chmod 755 "$TMP/bin/cargo" "$TMP/bin/rustup"

run() { env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" FAKE_CARGO_LOG="$TMP/cargo.log" "$@"; }

# A developer Mac: no build, the old message.
if run "$src/scripts/cmux-next/build-acpmux.sh" 2>"$TMP/err"; then fail "a developer Mac built acpmux"; fi
grep -q "not cached" "$TMP/err" || fail "unexpected refusal: $(cat "$TMP/err")"
run "$src/scripts/cmux-next/build-acpmux.sh" --check-build-allowed && fail "a developer Mac may build acpmux"

# An nx-remote job: builds, then the cache answers --cached-only.
run NX_JOB_ID=1008-1-x "$src/scripts/cmux-next/build-acpmux.sh" --check-build-allowed || fail "an nx-remote job may not build acpmux"
run NX_JOB_ID=1008-1-x "$src/scripts/cmux-next/build-acpmux.sh" >/dev/null 2>"$TMP/err" || fail "an nx-remote job did not build acpmux: $(cat "$TMP/err")"
run "$src/scripts/cmux-next/build-acpmux.sh" --cached-only --print-path >/dev/null || fail "the built acpmux is not cached"
run NX_JOB_ID=1008-1-x "$src/scripts/cmux-next/build-optchat-chief.sh" >/dev/null 2>"$TMP/err" || fail "an nx-remote job did not build optchat-chief: $(cat "$TMP/err")"
run "$src/scripts/cmux-next/build-optchat-chief.sh" --cached-only --print-path >/dev/null || fail "the built optchat-chief is not cached"

# A developer Mac whose tree fetch brought acpmux (pin-cmux-tui.sh fetch puts
# the same-tree companion next to cmux-tui) reuses it for any commit of that
# tree, including a local merge commit no workflow published, instead of
# stopping with "no cached acpmux". A binary missing an architecture is not used.
dev="$TMP/dev"
mkdir -p "$dev/scripts/cmux-next" "$dev/cmux-tui/crates/acpmux" "$dev/tree"
cp "$ROOT/scripts/cmux-next/build-acpmux.sh" "$dev/scripts/cmux-next/"
mkdir -p "$dev/scripts/lib"; cp "$ROOT/scripts/lib/rust-targets.sh" "$dev/scripts/lib/"
echo '[package]' > "$dev/cmux-tui/crates/acpmux/Cargo.toml"
printf '#!/usr/bin/env bash\n[[ "$1" == acpmux-path ]] && echo %q\n' "$dev/tree/acpmux" > "$dev/scripts/cmux-next/pin-cmux-tui.sh"
printf '#!/bin/sh\necho "$FAKE_ARCHS"\n' > "$TMP/bin/lipo"
printf '#!/bin/sh\n' > "$dev/tree/acpmux"
chmod 755 "$dev/scripts/cmux-next/pin-cmux-tui.sh" "$TMP/bin/lipo" "$dev/tree/acpmux"
git_q init "$dev"; git_q -C "$dev" add -A; git_q -C "$dev" commit -m local-merge
if run FAKE_ARCHS=x86_64 CMUX_NEXT_ACPMUX_ARCHS=arm64 "$dev/scripts/cmux-next/build-acpmux.sh" --cached-only --print-path >/dev/null 2>&1; then
  fail "a same-tree acpmux without the requested architecture was used"
fi
got=$(run FAKE_ARCHS="arm64 x86_64" CMUX_NEXT_ACPMUX_ARCHS=arm64 "$dev/scripts/cmux-next/build-acpmux.sh" --cached-only --print-path 2>"$TMP/err") ||
  fail "a developer Mac did not reuse the fetched same-tree acpmux: $(cat "$TMP/err")"
cmp -s "$got" "$dev/tree/acpmux" || fail "the cached acpmux is not the same-tree binary: $got"

# The next commit of the same tree builds in the same target dir (warm).
printf '\n[features]\ntailnet = []\n' >> "$src/cmux-tui/crates/acpmux/Cargo.toml"; git_q -C "$src" commit -am two
run CMUX_FLEET_BUILD_TAG=x "$src/scripts/cmux-next/build-acpmux.sh" >/dev/null 2>&1 || fail "a fleet build did not build acpmux"
grep -q -- '--features=tailnet' "$TMP/cargo.log.args" || fail "shipping acpmux omitted tailnet"
head -1 "$TMP/cargo.log.args" | grep -q -- '--features' && fail "old source got an unsupported feature"
dirs=$(grep -c . "$TMP/cargo.log"); first=$(sed -n 1p "$TMP/cargo.log"); last=$(sed -n '$p' "$TMP/cargo.log")
[[ "$first" == "$last" && "$first" == "$src/"* ]] || fail "acpmux did not build in one persistent target dir in the tree:" "$(cat "$TMP/cargo.log")"

# A CI job whose checkout is cleaned (or recreated) every run keeps optchat-chief
# warm in a target dir outside the checkout: the media tour rebuilt it from
# scratch in ~100 s for each of its two apps (cmux-next-media.yml).
echo '// three' >> "$src/Native/OptChat/optchat-chief/Cargo.toml"; git_q -C "$src" commit -am three
run CI=1 CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR="$TMP/chief-target" "$src/scripts/cmux-next/build-optchat-chief.sh" >/dev/null 2>"$TMP/err" ||
  fail "a CI build with a target dir did not build optchat-chief: $(cat "$TMP/err")"
[[ "$(sed -n '$p' "$TMP/cargo.log")" == "$TMP/chief-target" ]] ||
  fail "optchat-chief did not build in CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR:" "$(cat "$TMP/cargo.log")"
echo "rust-daemon-miss-builds: ok ($dirs builds)"
