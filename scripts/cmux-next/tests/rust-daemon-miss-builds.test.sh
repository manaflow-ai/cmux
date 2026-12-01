#!/usr/bin/env bash
# A build host compiles optchat-chief on a cache miss; it never
# stops with "not cached" (cx-t3e5: three lanes building tagged apps
# through nx-remote on cmux-lawrence-2 stopped there and copied a binary from
# another tag's build). Build hosts are CI, fleet builds (CMUX_FLEET_BUILD_TAG)
# and nx-remote jobs (NX_JOB_ID); a developer Mac still never runs Cargo.
# Fake cargo and rustup stand in for the toolchain.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { printf '%s\n' "$@" >&2; exit 1; }
# git_q, and no background git maintenance in the scratch repositories.
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"

src="$TMP/src"
mkdir -p "$src/scripts/ci" "$src/scripts/cmux-next" "$src/Native/OptChat/optchat-chief" "$TMP/bin"
cp "$ROOT/scripts/cmux-next/build-optchat-chief.sh" "$src/scripts/cmux-next/"
cp "$ROOT/scripts/ci/tailnet-go.sh" "$src/scripts/ci/"
mkdir -p "$src/scripts/lib"; cp "$ROOT/scripts/lib/rust-targets.sh" "$src/scripts/lib/"
# tailnet-go.sh reads the pinned Go version from cmux-tailnet's go-version.
mkdir -p "$src/cmux-tui/crates/cmux-tailnet"; cp "$ROOT/cmux-tui/crates/cmux-tailnet/go-version" "$src/cmux-tui/crates/cmux-tailnet/"
echo '[package]' > "$src/Native/OptChat/optchat-chief/Cargo.toml"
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

# An nx-remote job: builds, then the cache answers --cached-only.
run NX_JOB_ID=1008-1-x "$src/scripts/cmux-next/build-optchat-chief.sh" >/dev/null 2>"$TMP/err" || fail "an nx-remote job did not build optchat-chief: $(cat "$TMP/err")"
run "$src/scripts/cmux-next/build-optchat-chief.sh" --cached-only --print-path >/dev/null || fail "the built optchat-chief is not cached"

# A CI job whose checkout is cleaned (or recreated) every run keeps optchat-chief
# warm in a target dir outside the checkout: the media tour rebuilt it from
# scratch in ~100 s for each of its two apps (cmux-next-media.yml).
echo '// three' >> "$src/Native/OptChat/optchat-chief/Cargo.toml"; git_q -C "$src" commit -am three
run CI=1 CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR="$TMP/chief-target" "$src/scripts/cmux-next/build-optchat-chief.sh" >/dev/null 2>"$TMP/err" ||
  fail "a CI build with a target dir did not build optchat-chief: $(cat "$TMP/err")"
[[ "$(sed -n '$p' "$TMP/cargo.log")" == "$TMP/chief-target" ]] ||
  fail "optchat-chief did not build in CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR:" "$(cat "$TMP/cargo.log")"
echo "rust-daemon-miss-builds: ok"
