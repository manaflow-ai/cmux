#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Verifies parallel universal (arm64 + x86_64) Cargo builds, isolated per-target
# CARGO_TARGET_DIRs (while preserving single-arch target dir), failure handling,
# and symlink-safe / inode-preserving copy_output()/deliver() across:
#   - scripts/cmux-next/build-optchat-chief.sh
#   - scripts/cmux-next/build-mobile-host.sh
#   - scripts/cmux-next/build-screen-sharing-helper.sh
# Runs on Linux and macOS.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
cleanup() {
  chmod -R u+w "$TMP" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }
inode_of() { python3 -I -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$1"; }

# Build a minimal git fixture repo with all three scripts and their lightweight helpers.
repo="$TMP/repo"
mkdir -p "$repo/scripts/cmux-next" "$repo/scripts/lib" \
         "$repo/cmux-tui/crates/cmux-rd-host/src" \
         "$repo/cmux-next-ios/rust/crates/cmux-mobile-host/src" \
         "$repo/Native/OptChat/optchat-chief/src"
cp "$ROOT/scripts/cmux-next/build-optchat-chief.sh" \
   "$ROOT/scripts/cmux-next/build-mobile-host.sh" \
   "$ROOT/scripts/cmux-next/build-screen-sharing-helper.sh" \
   "$repo/scripts/cmux-next/"
cp "$ROOT/scripts/lib/cargo-heal.sh" "$repo/scripts/lib/"

cat > "$repo/scripts/lib/rust-targets.sh" <<'SH'
ensure_rust_targets() { return 0; }
SH

printf 'channel = "1.98.1"\n' > "$repo/cmux-tui/rust-toolchain.toml"
printf 'version = 4\n' > "$repo/cmux-tui/Cargo.lock"
printf '[workspace]\n' > "$repo/cmux-tui/Cargo.toml"
printf '[package]\nname = "cmux-rd-host"\n' > "$repo/cmux-tui/crates/cmux-rd-host/Cargo.toml"
printf 'fn main() {}\n' > "$repo/cmux-tui/crates/cmux-rd-host/src/main.rs"

printf 'channel = "1.98.1"\n' > "$repo/cmux-next-ios/rust/rust-toolchain.toml"
printf 'version = 4\n' > "$repo/cmux-next-ios/rust/Cargo.lock"
printf '[workspace]\n' > "$repo/cmux-next-ios/rust/Cargo.toml"
printf '[package]\nname = "cmux-mobile-host"\n' > "$repo/cmux-next-ios/rust/crates/cmux-mobile-host/Cargo.toml"
printf 'fn main() {}\n' > "$repo/cmux-next-ios/rust/crates/cmux-mobile-host/src/main.rs"

printf 'version = 4\n' > "$repo/Native/OptChat/optchat-chief/Cargo.lock"
printf '[package]\nname = "optchat-chief"\n' > "$repo/Native/OptChat/optchat-chief/Cargo.toml"
printf 'fn main() {}\n' > "$repo/Native/OptChat/optchat-chief/src/main.rs"

(
  cd "$repo"
  git init -q
  git config user.email "test@example.com"
  git config user.name "Test"
  git add -A
  git commit -q -m "fixture"
)

bin="$TMP/bin"
mkdir -p "$bin"
cat > "$bin/rustup" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$bin/lipo" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
out=""
inputs=()
while (($#)); do
  case "$1" in
    -create) shift ;;
    -output) out="$2"; shift 2 ;;
    *) inputs+=("$1"); shift ;;
  esac
done
: > "$out"
for f in "${inputs[@]}"; do cat "$f" >> "$out"; done
chmod 755 "$out"
SH
cat > "$bin/cargo" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
target="" bin_name="" prev=""
for arg in "$@"; do
  case "$prev" in
    --target) target="$arg" ;;
    --bin) bin_name="$arg" ;;
  esac
  prev="$arg"
done
printf '%s %s\n' "$target" "$CARGO_TARGET_DIR" >> "${CARGO_LOG:?}"

if [[ -n "${FAIL_TARGET:-}" && "$target" == "$FAIL_TARGET" ]]; then
  echo "stub cargo: forced failure for $target" >&2
  exit 7
fi

# When BARRIER_DIR is set, prove true concurrency: each arch writes its ready marker
# and waits up to 3s for the sibling arch marker to appear before finishing.
if [[ -n "${BARRIER_DIR:-}" ]]; then
  : > "$BARRIER_DIR/$target.started"
  other="x86_64-apple-darwin"
  [[ "$target" == "x86_64-apple-darwin" ]] && other="aarch64-apple-darwin"
  waited=0
  while [[ ! -f "$BARRIER_DIR/$other.started" ]]; do
    if (( waited >= 60 )); then
      echo "stub cargo: sibling target $other never started concurrently with $target" >&2
      exit 9
    fi
    sleep 0.05
    waited=$((waited + 1))
  done
fi

out="$CARGO_TARGET_DIR/$target/release/$bin_name"
mkdir -p "$(dirname "$out")"
printf 'slice:%s:%s:%s\n' "$bin_name" "$target" "$CARGO_TARGET_DIR" > "$out"
chmod 755 "$out"
SH
if ! command -v shasum >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\n[[ "${1:-}" == -a ]] && shift 2\nexec sha256sum "$@"\n' > "$bin/shasum"
fi
chmod 755 "$bin"/*

test_helper() {
  local name="$1" script="$2" arch_env="$3" cache_env="$4" target_env="$5" bin_name="$6"
  local work="$TMP/$name"
  mkdir -p "$work/cache" "$work/target" "$work/out" "$work/barrier"
  local cargo_log="$work/cargo.log"
  local out_bin="$work/out/$name"

  # 1. Single-arch build keeps exact target dir ($work/target).
  env -i PATH="$bin:/usr/bin:/bin" HOME="$work" TMPDIR="$work" \
    CI=true CARGO_LOG="$cargo_log" \
    "$arch_env=arm64" "$cache_env=$work/cache" "$target_env=$work/target" \
    bash "$repo/scripts/cmux-next/$script" --output "$out_bin" >"$work/single.out" 2>&1 \
    || fail "$name single-arch failed" "$(cat "$work/single.out")"
  grep -qx "aarch64-apple-darwin $work/target" "$cargo_log" \
    || fail "$name single-arch changed CARGO_TARGET_DIR" "$(cat "$cargo_log")"
  grep -Eq '^sha256=[0-9a-f]{64}$' "$out_bin.ref" \
    || fail "$name single-arch .ref missing 64-hex sha256" "$(cat "$out_bin.ref" 2>&1 || true)"

  # 2. Cached rerun preserves inode even when $out_bin is read-only.
  local ino1
  ino1="$(inode_of "$out_bin")"
  chmod a-w "$out_bin"
  [[ ! -f "$out_bin.ref" ]] || chmod a-w "$out_bin.ref"
  env -i PATH="$bin:/usr/bin:/bin" HOME="$work" TMPDIR="$work" \
    CI=true CARGO_LOG="$cargo_log" \
    "$arch_env=arm64" "$cache_env=$work/cache" "$target_env=$work/target" \
    bash "$repo/scripts/cmux-next/$script" --output "$out_bin" >"$work/cached.out" 2>&1 \
    || fail "$name cached read-only rerun failed" "$(cat "$work/cached.out")"
  [[ "$(inode_of "$out_bin")" == "$ino1" ]] || fail "$name cached rerun replaced output inode"
  chmod u+w "$out_bin"
  [[ ! -f "$out_bin.ref" ]] || chmod u+w "$out_bin.ref"

  # 3. Symlink at --output is replaced, never written through.
  printf 'victim\n' > "$work/victim"
  rm -f "$out_bin"
  ln -s "$work/victim" "$out_bin"
  env -i PATH="$bin:/usr/bin:/bin" HOME="$work" TMPDIR="$work" \
    CI=true CARGO_LOG="$cargo_log" \
    "$arch_env=arm64" "$cache_env=$work/cache" "$target_env=$work/target" \
    bash "$repo/scripts/cmux-next/$script" --output "$out_bin" >"$work/symlink.out" 2>&1 \
    || fail "$name symlink replace failed" "$(cat "$work/symlink.out")"
  [[ ! -L "$out_bin" && "$(cat "$work/victim")" == "victim" ]] \
    || fail "$name wrote through output symlink"

  # 4. Universal (arm64 x86_64) build runs BOTH targets concurrently in distinct target dirs.
  : > "$cargo_log"
  local uni_bin="$work/out/$name-universal"
  env -i PATH="$bin:/usr/bin:/bin" HOME="$work" TMPDIR="$work" \
    CI=true CARGO_LOG="$cargo_log" BARRIER_DIR="$work/barrier" \
    "$arch_env=arm64 x86_64" "$cache_env=$work/cache" "$target_env=$work/target" \
    bash "$repo/scripts/cmux-next/$script" --output "$uni_bin" >"$work/uni.out" 2>&1 \
    || fail "$name universal parallel build failed" "$(cat "$work/uni.out")"
  grep -qx "aarch64-apple-darwin $work/target/aarch64-apple-darwin" "$cargo_log" \
    || fail "$name universal missing arm64 isolated target dir" "$(cat "$cargo_log")"
  grep -qx "x86_64-apple-darwin $work/target/x86_64-apple-darwin" "$cargo_log" \
    || fail "$name universal missing x86_64 isolated target dir" "$(cat "$cargo_log")"
  local want_uni
  want_uni="$(printf 'slice:%s:aarch64-apple-darwin:%s/aarch64-apple-darwin\nslice:%s:x86_64-apple-darwin:%s/x86_64-apple-darwin\n' \
    "$bin_name" "$work/target" "$bin_name" "$work/target")"
  [[ "$(cat "$uni_bin")" == "$want_uni" ]] \
    || fail "$name universal output mismatch (order/content)" "$(cat "$uni_bin")"
  grep -Eq '^sha256=[0-9a-f]{64}$' "$uni_bin.ref" \
    || fail "$name universal .ref missing 64-hex sha256" "$(cat "$uni_bin.ref" 2>&1 || true)"

  # 5. A failing target in a parallel universal build fails and publishes no cache entry.
  local fail_cache="$work/fail-cache"
  mkdir -p "$fail_cache"
  set +e
  env -i PATH="$bin:/usr/bin:/bin" HOME="$work" TMPDIR="$work" \
    CI=true CARGO_LOG="$cargo_log" FAIL_TARGET="x86_64-apple-darwin" \
    "$arch_env=arm64 x86_64" "$cache_env=$fail_cache" "$target_env=$work/target" \
    bash "$repo/scripts/cmux-next/$script" >"$work/fail.out" 2>&1
  local rc=$?
  set -e
  [[ "$rc" != 0 ]] || fail "$name failing universal build unexpectedly succeeded" "$(cat "$work/fail.out")"
  if find "$fail_cache" -type f -name "$name" | grep -q .; then
    fail "$name failing universal build published incomplete cache binary"
  fi

  echo "ok $script"
}

test_helper "optchat-chief" "build-optchat-chief.sh" \
  "CMUX_NEXT_OPTCHAT_CHIEF_ARCHS" "CMUX_NEXT_OPTCHAT_CHIEF_CACHE" "CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR" "optchat-chief"
test_helper "cmux-mobile-host" "build-mobile-host.sh" \
  "CMUX_NEXT_MOBILE_HOST_ARCHS" "CMUX_NEXT_MOBILE_HOST_CACHE" "CMUX_NEXT_MOBILE_HOST_TARGET_DIR" "cmux-mobile-host"
test_helper "cmux-screen-sharing" "build-screen-sharing-helper.sh" \
  "CMUX_NEXT_SCREEN_HELPER_ARCHS" "CMUX_NEXT_SCREEN_HELPER_CACHE" "CMUX_NEXT_SCREEN_HELPER_TARGET_DIR" "cmux-rd"

echo "PASS: parallel universal Rust helper builds and output reuse"
