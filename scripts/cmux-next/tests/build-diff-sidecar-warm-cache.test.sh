#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Verifies scripts/build-diff-sidecar.sh warm-build input-key cache, zero
# cargo/verify/codesign reruns when unchanged, Xcode stamp rewriting,
# invalidation on source/setting/identity/output changes, key isolation outside
# the app bundle, and parallel multi-arch cargo builds.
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
count_lines() { [[ -f "$1" ]] && wc -l < "$1" | tr -d ' ' || echo 0; }
inode_of() { python3 -I -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$1"; }

repo="$TMP/repo"
mkdir -p "$repo/scripts/lib" "$repo/Native/DiffSidecar/src"
cp "$ROOT/scripts/build-diff-sidecar.sh" "$repo/scripts/"
cp "$ROOT/scripts/build-phase-caller-path.sh" "$repo/scripts/"

printf 'channel = "1.98.1"\n' > "$repo/Native/DiffSidecar/rust-toolchain.toml"
printf '[package]\nname = "cmux-diff-sidecar"\n' > "$repo/Native/DiffSidecar/Cargo.toml"
printf 'version = 4\n' > "$repo/Native/DiffSidecar/Cargo.lock"
printf 'fn main() {}\n' > "$repo/Native/DiffSidecar/src/main.rs"

logs="$TMP/logs"
mkdir -p "$logs"

cat > "$repo/scripts/lib/rust-targets.sh" <<SH
ensure_rust_targets() {
  echo "\$*" >> "$logs/rust-targets.log"
}
SH

cat > "$repo/scripts/run-diff-sidecar-cargo.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
target=""
prev=""
for arg in "\$@"; do
  if [[ "\$prev" == "--target" ]]; then target="\$arg"; fi
  prev="\$arg"
done
echo "\$target" >> "$logs/cargo.log"
out="\${CARGO_TARGET_DIR}/\${target}/release/cmux-diff-sidecar"
mkdir -p "\$(dirname "\$out")"
cat "$repo/Native/DiffSidecar/src/main.rs" > "\$out"
printf '\n# target=%s min=%s\n' "\$target" "\${MACOSX_DEPLOYMENT_TARGET:-}" >> "\$out"
chmod +x "\$out"
SH

cat > "$repo/scripts/verify-diff-sidecar-artifact.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
echo "\$*" >> "$logs/verify.log"
SH

bin="$TMP/bin"
mkdir -p "$bin"
cat > "$bin/rustup" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$bin/lipo" <<SH
#!/usr/bin/env bash
set -euo pipefail
echo "\$*" >> "$logs/lipo.log"
out=""
inputs=()
while ((\$#)); do
  case "\$1" in
    -create) shift ;;
    -output) out="\$2"; shift 2 ;;
    *) inputs+=("\$1"); shift ;;
  esac
done
cat "\${inputs[@]}" > "\$out"
chmod +x "\$out"
SH
cat > "$bin/codesign" <<SH
#!/usr/bin/env bash
set -euo pipefail
echo "\$*" >> "$logs/codesign.log"
SH
chmod +x "$repo/scripts/build-diff-sidecar.sh" \
         "$repo/scripts/run-diff-sidecar-cargo.sh" \
         "$repo/scripts/verify-diff-sidecar-artifact.sh" \
         "$bin/rustup" "$bin/lipo" "$bin/codesign"

build_dir="$TMP/build"
temp_dir="$TMP/temp"
app_res="cmux.app/Contents/Resources"
dest="$build_dir/$app_res/bin/cmux-diff-sidecar"
stamp="$temp_dir/cmux-diff-sidecar.arch-arm64.min-14.0.stamp"
key_file="$temp_dir/cmux-diff-sidecar.input-key"

run_phase() {
  PATH="$bin:/usr/bin:/bin" \
    TARGET_BUILD_DIR="$build_dir" \
    TARGET_TEMP_DIR="$temp_dir" \
    UNLOCALIZED_RESOURCES_FOLDER_PATH="$app_res" \
    CMUX_DIFF_SIDECAR_ARCHS="${TEST_ARCHS:-arm64}" \
    CMUX_DIFF_SIDECAR_MIN_MACOS="${TEST_MIN:-14.0}" \
    CMUX_DIFF_SIDECAR_STAMP="$stamp" \
    EXPANDED_CODE_SIGN_IDENTITY="${TEST_SIGN_ID:-Apple Development: Test}" \
    CODE_SIGNING_ALLOWED="${TEST_SIGN_ALLOWED:-YES}" \
    bash "$repo/scripts/build-diff-sidecar.sh" 2>&1
}

# 1. Cold build runs rust-targets, cargo, verify, codesign, and writes stamp + key outside bundle.
out="$(run_phase)"
[[ -x "$dest" && -f "$stamp" && -f "$key_file" ]] || fail "cold build missing outputs" "$out"
[[ ! -e "$build_dir/$app_res/bin/cmux-diff-sidecar.input-key" ]] || fail "input key leaked into app bundle"
[[ "$(count_lines "$logs/cargo.log")" == 1 ]] || fail "expected 1 cargo call"
[[ "$(count_lines "$logs/verify.log")" == 1 ]] || fail "expected 1 verify call"
[[ "$(count_lines "$logs/codesign.log")" == 1 ]] || fail "expected 1 codesign call"
ino1="$(inode_of "$dest")"

# 2. Warm unchanged rerun (after deleting stamp, as Xcode phase does):
# skips rust-targets, cargo, verify, codesign; preserves binary inode; rewrites stamp!
rm -f "$stamp"
chmod a-w "$dest" "$build_dir/cmux-diff-sidecar"
out="$(run_phase)"
[[ "$out" == *"diff sidecar: unchanged"* ]] || fail "warm rerun did not hit cache" "$out"
[[ -f "$stamp" ]] || fail "warm rerun did not rewrite stamp"
[[ "$(inode_of "$dest")" == "$ino1" ]] || fail "warm rerun replaced destination inode"
[[ "$(count_lines "$logs/rust-targets.log")" == 1 ]] || fail "warm rerun ran ensure_rust_targets"
[[ "$(count_lines "$logs/cargo.log")" == 1 ]] || fail "warm rerun ran cargo"
[[ "$(count_lines "$logs/verify.log")" == 1 ]] || fail "warm rerun ran verify"
[[ "$(count_lines "$logs/codesign.log")" == 1 ]] || fail "warm rerun ran codesign"
chmod u+w "$dest" "$build_dir/cmux-diff-sidecar"

# 3. Source change invalidates cache and rebuilds.
printf 'fn main() { println!("v2"); }\n' > "$repo/Native/DiffSidecar/src/main.rs"
out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 2 && "$(count_lines "$logs/verify.log")" == 2 && "$(count_lines "$logs/codesign.log")" == 2 ]] \
  || fail "source edit did not rebuild" "$out"

# 4. Signing identity change invalidates cache and re-signs.
TEST_SIGN_ID="Developer ID Application: Test" out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 3 && "$(count_lines "$logs/codesign.log")" == 3 ]] \
  || fail "signing identity change did not rebuild/re-sign" "$out"

# 5. Output tampering invalidates output_sig even when sources are unchanged.
printf 'tampered' >> "$dest"
TEST_SIGN_ID="Developer ID Application: Test" out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 4 && "$(count_lines "$logs/codesign.log")" == 4 ]] \
  || fail "output tampering did not rebuild" "$out"

# 6. Universal build ("arm64 x86_64") builds both targets cleanly and lipos them, then caches warm rerun.
TEST_ARCHS="arm64 x86_64" TEST_SIGN_ID="Developer ID Application: Test" out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 6 ]] || fail "universal build did not run 2 cargo targets" "$out"
[[ "$(count_lines "$logs/lipo.log")" == 1 ]] || fail "universal build did not run lipo" "$out"
grep -q "target=aarch64-apple-darwin" "$dest" && grep -q "target=x86_64-apple-darwin" "$dest" \
  || fail "universal output missing arch slice" "$(cat "$dest")"

rm -f "$stamp"
TEST_ARCHS="arm64 x86_64" TEST_SIGN_ID="Developer ID Application: Test" out="$(run_phase)"
[[ "$out" == *"diff sidecar: unchanged"* && "$(count_lines "$logs/cargo.log")" == 6 && "$(count_lines "$logs/lipo.log")" == 1 && -f "$stamp" ]] \
  || fail "universal warm hit failed" "$out"

# 7. Direct (non-Xcode, no TARGET_BUILD_DIR) mode also caches cleanly and ignores Native/DiffSidecar/target/.
out="$(PATH="$bin:/usr/bin:/bin" CMUX_DIFF_SIDECAR_ARCHS="arm64" bash "$repo/scripts/build-diff-sidecar.sh" 2>&1)"
[[ "$out" == *"built "* && "$(count_lines "$logs/cargo.log")" == 7 ]] || fail "direct cold build failed" "$out"
out="$(PATH="$bin:/usr/bin:/bin" CMUX_DIFF_SIDECAR_ARCHS="arm64" bash "$repo/scripts/build-diff-sidecar.sh" 2>&1)"
[[ "$out" == *"diff sidecar: unchanged"* && "$(count_lines "$logs/cargo.log")" == 7 ]] || fail "direct warm hit failed" "$out"

echo "PASS: build-diff-sidecar.sh warm cache and parallel universal build"
