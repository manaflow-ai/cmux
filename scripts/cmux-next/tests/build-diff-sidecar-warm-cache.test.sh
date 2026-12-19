#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Verifies scripts/build-diff-sidecar.sh warm-build input-key cache, zero
# cargo/verify/codesign reruns when unchanged, Xcode stamp rewriting,
# invalidation on source/transitive-path-dep/workspace/setting/identity/output
# changes, key isolation outside the app bundle, and parallel multi-arch builds.
# Runs on Linux and macOS (Python 3.9+).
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
mkdir -p "$repo/scripts/lib" \
         "$repo/Native/DiffSidecar/src" \
         "$repo/cmux-tui/crates/cmux-git/src" \
         "$repo/cmux-tui/crates/cmux-file-lock/src"
cp "$ROOT/scripts/build-diff-sidecar.sh" "$repo/scripts/"
cp "$ROOT/scripts/build-phase-caller-path.sh" "$repo/scripts/"

printf 'channel = "1.98.1"\n' > "$repo/Native/DiffSidecar/rust-toolchain.toml"
cat > "$repo/Native/DiffSidecar/Cargo.toml" <<'TOML'
[package]
name = "cmux-diff-sidecar"
version = "0.1.0"

[dependencies]
cmux-git = { path = "../../cmux-tui/crates/cmux-git" }
TOML
printf 'version = 4\n' > "$repo/Native/DiffSidecar/Cargo.lock"
printf 'fn main() {}\n' > "$repo/Native/DiffSidecar/src/main.rs"

cat > "$repo/cmux-tui/Cargo.toml" <<'TOML'
[workspace]
members = ["crates/cmux-git", "crates/cmux-file-lock"]

[workspace.package]
edition = "2024"

[workspace.dependencies]
cmux-file-lock = { path = "crates/cmux-file-lock" }
TOML

cat > "$repo/cmux-tui/crates/cmux-git/Cargo.toml" <<'TOML'
[package]
name = "cmux-git"
edition.workspace = true

[target.'cfg(unix)'.dependencies]
cmux-file-lock.workspace = true
TOML
printf 'pub fn git_v1() {}\n' > "$repo/cmux-tui/crates/cmux-git/src/lib.rs"

cat > "$repo/cmux-tui/crates/cmux-file-lock/Cargo.toml" <<'TOML'
[package]
name = "cmux-file-lock"
edition.workspace = true
TOML
printf 'pub fn lock_v1() {}\n' > "$repo/cmux-tui/crates/cmux-file-lock/src/lib.rs"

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
cat "$repo/Native/DiffSidecar/src/main.rs" \
    "$repo/cmux-tui/crates/cmux-git/src/lib.rs" \
    "$repo/cmux-tui/crates/cmux-file-lock/src/lib.rs" > "\$out"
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

# 3. Source change in Native/DiffSidecar invalidates cache and rebuilds.
printf 'fn main() { println!("v2"); }\n' > "$repo/Native/DiffSidecar/src/main.rs"
out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 2 && "$(count_lines "$logs/verify.log")" == 2 && "$(count_lines "$logs/codesign.log")" == 2 ]] \
  || fail "source edit did not rebuild" "$out"

# 4. External local path dep edit (cmux-git) invalidates cache and rebuilds.
printf 'pub fn git_v2() {}\n' > "$repo/cmux-tui/crates/cmux-git/src/lib.rs"
out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 3 ]] || fail "cmux-git edit did not invalidate cache" "$out"
grep -q "git_v2" "$dest" || fail "rebuilt binary missing cmux-git edit"

# 5. Transitive workspace path dep edit (cmux-file-lock) invalidates cache and rebuilds.
printf 'pub fn lock_v2() {}\n' > "$repo/cmux-tui/crates/cmux-file-lock/src/lib.rs"
out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 4 ]] || fail "cmux-file-lock edit did not invalidate cache" "$out"
grep -q "lock_v2" "$dest" || fail "rebuilt binary missing cmux-file-lock edit"

# 6. Enclosing workspace manifest edit (cmux-tui/Cargo.toml) invalidates cache and rebuilds.
printf '\n# workspace metadata change\n' >> "$repo/cmux-tui/Cargo.toml"
out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 5 ]] || fail "cmux-tui/Cargo.toml edit did not invalidate cache" "$out"

# 7. Signing identity change invalidates cache and re-signs.
TEST_SIGN_ID="Developer ID Application: Test" out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 6 && "$(count_lines "$logs/codesign.log")" == 6 ]] \
  || fail "signing identity change did not rebuild/re-sign" "$out"

# 8. Output tampering invalidates output_sig even when sources are unchanged.
printf 'tampered' >> "$dest"
TEST_SIGN_ID="Developer ID Application: Test" out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 7 && "$(count_lines "$logs/codesign.log")" == 7 ]] \
  || fail "output tampering did not rebuild" "$out"

# 9. Universal build ("arm64 x86_64") builds both targets cleanly and lipos them, then caches warm rerun.
TEST_ARCHS="arm64 x86_64" TEST_SIGN_ID="Developer ID Application: Test" out="$(run_phase)"
[[ "$(count_lines "$logs/cargo.log")" == 9 ]] || fail "universal build did not run 2 cargo targets" "$out"
[[ "$(count_lines "$logs/lipo.log")" == 1 ]] || fail "universal build did not run lipo" "$out"
grep -q "target=aarch64-apple-darwin" "$dest" && grep -q "target=x86_64-apple-darwin" "$dest" \
  || fail "universal output missing arch slice" "$(cat "$dest")"

rm -f "$stamp"
TEST_ARCHS="arm64 x86_64" TEST_SIGN_ID="Developer ID Application: Test" out="$(run_phase)"
[[ "$out" == *"diff sidecar: unchanged"* && "$(count_lines "$logs/cargo.log")" == 9 && "$(count_lines "$logs/lipo.log")" == 1 && -f "$stamp" ]] \
  || fail "universal warm hit failed" "$out"

# 10. Direct (non-Xcode, no TARGET_BUILD_DIR) mode also caches cleanly and ignores target/.
out="$(PATH="$bin:/usr/bin:/bin" CMUX_DIFF_SIDECAR_ARCHS="arm64" bash "$repo/scripts/build-diff-sidecar.sh" 2>&1)"
[[ "$out" == *"built "* && "$(count_lines "$logs/cargo.log")" == 10 ]] || fail "direct cold build failed" "$out"
out="$(PATH="$bin:/usr/bin:/bin" CMUX_DIFF_SIDECAR_ARCHS="arm64" bash "$repo/scripts/build-diff-sidecar.sh" 2>&1)"
[[ "$out" == *"diff sidecar: unchanged"* && "$(count_lines "$logs/cargo.log")" == 10 ]] || fail "direct warm hit failed" "$out"

# 11. Real repository smoke check: verify Native/DiffSidecar's real manifests resolve
# cleanly with Python 3.9+ and include Native/DiffSidecar, cmux-git, cmux-file-lock,
# and cmux-tui/Cargo.toml.
python3 -I - "$ROOT" <<'PY'
import re, sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
script = (root / "scripts/build-diff-sidecar.sh").read_text(encoding="utf-8")
m = re.search(r"python3 -I - \"\$ROOT\" \"\$CRATE_DIR\" <<'PY'\n(.*?)\nPY\n", script, re.S)
assert m, "could not extract inline dependency resolver from build-diff-sidecar.sh"
ns = {}
old_argv = sys.argv
sys.argv = ["inline", str(root), str(root / "Native/DiffSidecar")]
try:
    exec(compile(m.group(1), "build-diff-sidecar-inline", "exec"), ns)
finally:
    sys.argv = old_argv

rel_dirs = {p.relative_to(root).as_posix() for p in ns["seen_dirs"]}
rel_extra = {p.relative_to(root).as_posix() for p in ns["extra_files"]}
for want in ("Native/DiffSidecar", "cmux-tui/crates/cmux-git", "cmux-tui/crates/cmux-file-lock"):
    assert want in rel_dirs, f"missing transitive crate dir {want} in {sorted(rel_dirs)}"
assert "cmux-tui/Cargo.toml" in rel_extra, f"missing cmux-tui/Cargo.toml in {sorted(rel_extra)}"
PY

echo "PASS: build-diff-sidecar.sh warm cache, transitive path deps, and parallel universal build"
