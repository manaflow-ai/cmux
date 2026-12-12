#!/usr/bin/env bash
# Exercise the actual local client build script with a fake Cargo executable.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
src="$TMP/src"
mkdir -p "$src/scripts/cmux-next" "$src/scripts/lib" "$src/cmux-tui" "$TMP/bin"
cp "$ROOT/scripts/cmux-next/build-cmux-tui-client.sh" "$src/scripts/cmux-next/"
cat > "$src/scripts/cmux-next/pin-cmux-tui.sh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  key) printf '%040d\n' 1 ;;
  local-build) [[ -x "$2" ]] ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$src/scripts/cmux-next/pin-cmux-tui.sh"
cat > "$src/scripts/lib/cargo-heal.sh" <<'EOF'
cargo_build_healing() { shift 2; [[ "$1" == -- ]] || return 2; shift; "$@"; }
EOF
cat > "$TMP/bin/cargo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
names=(); configs=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --bin) names+=("$2"); shift ;;
    --config) configs+=("$2"); shift ;;
  esac
  shift
done
if [[ -n "${CARGO_PROFILE_RELEASE_CODEGEN_UNITS:-}" ]]; then
  [[ "${#configs[@]}" == 4 ]]
  for pkg in acpmux cmux-tui-core cmux-tui-lib cmux-tui; do
    printf '%s\n' "${configs[@]}" | grep -Fxq "profile.release.package.$pkg.codegen-units=$CARGO_PROFILE_RELEASE_CODEGEN_UNITS"
  done
else
  [[ "${#configs[@]}" == 0 ]]
fi
mkdir -p "$CARGO_TARGET_DIR/release"
for name in "${names[@]}"; do
  printf '#!/bin/sh\n# %s %s\n' "${CARGO_PROFILE_RELEASE_LTO:-default}" "$(cat a)" > "$CARGO_TARGET_DIR/release/$name"
  chmod +x "$CARGO_TARGET_DIR/release/$name"
done
echo build >> "$FAKE_CARGO_LOG"
EOF
chmod +x "$TMP/bin/cargo"
echo clean > "$src/cmux-tui/a"
echo /cmux-tui/target/ > "$src/.gitignore"
git -C "$src" init -q
git -C "$src" add .
git -C "$src" -c user.name=Fixture -c user.email=fixture@example.com commit -qm fixture
run() {
  (cd "$src" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
    NX_JOB_ID=fixture FAKE_CARGO_LOG="$TMP/cargo.log" "$@" \
    bash scripts/cmux-next/build-cmux-tui-client.sh --print-path)
}
builds() { grep -c . "$TMP/cargo.log"; }
plain=$(run)
[[ "$(run)" == "$plain" && "$(builds)" == 1 ]]
nightly=$(run CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=256 CARGO_INCREMENTAL=1)
[[ "$nightly" != "$plain" && "$(builds)" == 2 ]]
[[ "$(run CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=256 CARGO_INCREMENTAL=1)" == "$nightly" ]]
[[ "$(run)" == "$plain" && "$(builds)" == 2 ]]
other=$(run CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 CARGO_INCREMENTAL=1)
[[ "$other" != "$nightly" && "$(builds)" == 3 ]]
echo dirty > "$src/cmux-tui/a"
dirty=$(run)
[[ "$dirty" != "$plain" && "$(builds)" == 4 ]]
grep -q 'default dirty' "$dirty"
grep -q 'default clean' "$plain"
[[ "$(run)" == "$dirty" && "$(builds)" == 5 ]]
git -C "$src" checkout -- cmux-tui/a
[[ "$(run)" == "$plain" && "$(builds)" == 5 ]]
grep -q 'default clean' "$plain"
grep -q 'off clean' "$nightly"
echo "build-cmux-tui-client-profile: ok"
